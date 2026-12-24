// Sources/AgentVMKit/Sessions/SessionStore.swift
//
// Creates and manages Live-mode sessions. Layout under the store root
// (`$AGENT_VM_HOME`, default `~/Library/Application Support/agent-vm`):
//
//   Sessions/.lock                 flock serializing every state change
//   Sessions/<id>/session.json     the SessionRecord
//   Sessions/<id>/snapshot/        APFS clone of the project taken at start (or of its git
//                                  folders only: the record's `scope`)
//   Sessions/<id>/report.json      the change report, saved for when the snapshot is gone
//   Sessions/<id>/replaced-<ts>/   the tree `undo` swapped out (kept for recovery)
//
// The snapshot is a copy-on-write clone, so it costs almost no space until the agent changes
// files. Undo clones the snapshot again and swaps the clone with the project folder in one
// atomic rename, so the snapshot survives and the project is never half-restored.

import Darwin
import Foundation

public struct SessionStore: Sendable {
    static let snapshotName = "snapshot"
    static let recordName = "session.json"
    static let replacedPrefix = "replaced-"

    /// Root of all agent-vm state.
    public let root: URL
    /// What a change report may spend on comparing file contents (tests lower it).
    var compareBudget = CompareBudget()

    public init(root: URL) {
        self.root = FileSystem.canonicalRoot(root)
    }

    /// `$AGENT_VM_HOME` if set and non-empty, otherwise `~/Library/Application Support/agent-vm`.
    public static func defaultRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["AGENT_VM_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Application Support/agent-vm", isDirectory: true)
    }

    public var sessionsDirectory: URL {
        return root.appendingPathComponent("Sessions", isDirectory: true)
    }

    // MARK: - Operations

    /// At most this many of the folders a search for git folders could not read are named in
    /// a session's record.
    static let unsearchedLimit = 20

    /// Takes a snapshot of `projectPath` and records a new active session. `progress` is
    /// called now and then while the project is copied, with the number of files and folders
    /// met so far; what it throws stops the copy, and no session is made.
    ///
    /// With `scope` `gitFolders` the snapshot holds only the entries named `.git` under the
    /// project and what is in them: fast for a huge tree, and the report and undo then cover
    /// those alone. A project without any is refused.
    ///
    /// A whole snapshot leaves out the project's saved exclusions (`session exclusions`) unless
    /// `savedExclusions` is false, and the paths in `excluding` (relative to the project) as
    /// well; the record names what was left out, and the report and undo leave it alone. A
    /// saved list that cannot be read leaves nothing out, and `warn` is told why. A snapshot
    /// of the git folders leaves nothing out.
    @discardableResult
    public func start(project projectPath: String, scope: SessionRecord.Scope? = nil, savedExclusions: Bool = true,
                      excluding: [String] = [],
                      progress: ((Int) throws -> Void)? = nil, warn: ((String) -> Void)? = nil) throws -> Session {
        try StoreRoot.prepare(root)
        try FileSystem.makeDirectories(sessionsDirectory.path)
        let project = try validatedProject(projectPath)
        let extra = try excluding.map(SessionExclusions.normalized)
        let projectInfo = try FileSystem.status(project)
        let storeInfo = try FileSystem.status(sessionsDirectory.path)
        guard projectInfo.st_dev == storeInfo.st_dev else {
            throw AgentVMError.differentVolume(project: project, store: sessionsDirectory.path)
        }

        return try withLock {
            if let active = try list().first(where: { $0.record.state == .active && $0.record.project == project }) {
                throw AgentVMError.sessionAlreadyActive(project: project, id: active.id)
            }
            let id = Self.newID()
            let directory = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
            try FileSystem.makeDirectory(directory.path)

            var excluded: [String] = []
            if scope == nil {
                var paths = extra
                if savedExclusions {
                    do {
                        paths += try exclusions().paths(for: project)
                    } catch {
                        warn?("\(error)")
                    }
                }
                excluded = SessionExclusions.reduced(paths)
            }

            // Taken BEFORE the clone: anything that changes from here on has a later ctime.
            let start = FileSystem.now()
            var unsearched: [String]?
            do {
                let snapshot = directory.appendingPathComponent(Self.snapshotName).path
                switch scope {
                case nil:
                    try FileSystem.cloneTree(project, to: snapshot, excluding: Set(excluded), progress: progress)
                case .gitFolders:
                    let entries = try FileSystem.cloneGitFolders(project, to: snapshot, progress: progress)
                    guard !entries.found.isEmpty else {
                        throw AgentVMError.unsuitableProject(path: project, reason: "no git folder (.git) was found in it, so a snapshot of the git folders would hold nothing")
                    }
                    unsearched = entries.unsearched.isEmpty ? nil : entries.unsearched
                }
            } catch {
                try? FileSystem.removeTree(directory.path)
                throw error
            }

            let record = SessionRecord(
                formatVersion: !excluded.isEmpty ? 3 : scope != nil ? 2 : 1,
                id: id,
                project: project,
                projectDevice: Int64(projectInfo.st_dev),
                startSeconds: Int64(start.tv_sec),
                startNanoseconds: Int64(start.tv_nsec),
                state: .active,
                endedAt: nil,
                undoneAt: nil,
                replacedTree: nil,
                scope: scope,
                unsearched: unsearched.map { Array($0.prefix(Self.unsearchedLimit)) },
                unsearchedCount: unsearched?.count,
                excluded: excluded.isEmpty ? nil : excluded)
            let session = Session(record: record, directory: directory)
            do {
                try save(session)
            } catch {
                try? FileSystem.removeTree(directory.path)
                throw error
            }
            return session
        }
    }

    /// Loads one session by id.
    public func session(id: String) throws -> Session {
        guard Self.isValidID(id) else {
            throw AgentVMError.invalidSessionID(id)
        }
        let directory = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
        let recordPath = directory.appendingPathComponent(Self.recordName).path
        guard FileSystem.exists(recordPath) else {
            throw AgentVMError.sessionNotFound(id)
        }
        return Session(record: try loadRecord(at: recordPath, expectedID: id), directory: directory)
    }

    /// All sessions, oldest first. Folders that are not sessions are ignored, and so are sessions
    /// whose record cannot be read (see `listWithProblems` for those).
    public func list() throws -> [Session] {
        return try listWithProblems().sessions
    }

    /// All readable sessions, oldest first, plus one message per session record that could not
    /// be read. One damaged record must not block every other session.
    public func listWithProblems() throws -> (sessions: [Session], problems: [String]) {
        guard FileSystem.exists(sessionsDirectory.path) else {
            return ([], [])
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: sessionsDirectory.path)
        } catch {
            throw AgentVMError.system(operation: "list \(sessionsDirectory.path)", code: FileSystem.posixCode(error))
        }
        var sessions: [Session] = []
        var problems: [String] = []
        for id in names.filter(Self.isValidID) {
            let directory = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
            let recordPath = directory.appendingPathComponent(Self.recordName).path
            guard FileSystem.exists(recordPath) else {
                continue
            }
            do {
                sessions.append(Session(record: try loadRecord(at: recordPath, expectedID: id), directory: directory))
            } catch {
                problems.append("\(error)")
            }
        }
        // By recorded start time (nanoseconds), then id: ids alone only have one-second resolution.
        sessions.sort {
            ($0.record.startSeconds, $0.record.startNanoseconds, $0.id) < ($1.record.startSeconds, $1.record.startNanoseconds, $1.id)
        }
        return (sessions, problems)
    }

    /// Marks an active session as ended. The snapshot is kept.
    @discardableResult
    public func end(id: String) throws -> Session {
        let ended = try withLock { () throws -> Session in
            let current = try session(id: id)
            guard current.record.state == .active else {
                throw AgentVMError.wrongSessionState(id: id, state: current.record.state.rawValue, operation: "end")
            }
            var record = current.record
            record.state = .ended
            record.endedAt = Date()
            let updated = Session(record: record, directory: current.directory)
            try save(updated)
            return updated
        }
        // What the run changed, kept for when the snapshot is gone. The project is read
        // outside the lock (seconds for a large one, and starting a session on any project
        // waits on it), and the report is written only if the session is still as it was: an
        // undo or a discard meanwhile saved its own, of a project and a snapshot it had whole.
        if (try? requireProject(of: ended)) != nil, let report = try? ChangeScanner.report(session: ended, budget: compareBudget) {
            try? withLock {
                if let now = try? session(id: id), now.record.state == .ended, savedReport(of: now) == nil {
                    writeReport(report, of: ended)
                }
            }
        }
        // An expiry the store asked for (SessionExpiry): the session just ended is too new.
        _ = try? discardExpired()
        return ended
    }

    /// A change report made before the store lock was taken, with what tells whether it can
    /// still be acted on once the lock is held.
    struct EarlyScan {
        let record: SessionRecord
        /// `replacedTrees` when the scan began.
        let replaced: [String: String]
        let report: ChangeReport
        let finished: ContinuousClock.Instant

        /// The longest wait for the lock after which the report still counts as current.
        /// Longer, and another command held the lock meanwhile: it may have changed this
        /// project (an undo of another session on it), whatever this session's record says.
        static let longestWait = Duration.milliseconds(500)

        /// `replacedNow`: `replacedTrees` under the lock. An undo that ran while the project
        /// was scanned and was done before the scan was leaves no wait, only its mark there.
        func isCurrent(for now: SessionRecord, replacedNow: [String: String]) -> Bool {
            return now == record && replacedNow == replaced && ContinuousClock.now - finished <= Self.longestWait
        }
    }

    /// The tree the last undo of each session replaced, by session id. Every undo that changed
    /// a project saves a new name, so an equal answer later means that none ran in between.
    func replacedTrees() -> [String: String] {
        let sessions = (try? list()) ?? []
        return Dictionary(sessions.compactMap { session in session.record.replacedTree.map { (session.id, $0) } }) { first, _ in first }
    }

    /// The change report of a session that can still be undone or discarded, read without the lock.
    /// `always` false: only when none is saved yet (the report is wanted to be saved, not
    /// to act on). Nil when there is nothing to scan or the scan fails: an undo then scans
    /// under the lock and reports the error from there, and a discard saves no report.
    func scanBeforeLock(id: String, always: Bool) -> EarlyScan? {
        // An undone session can still be discarded, and is scanned only for a report to save.
        guard let before = try? session(id: id),
              before.record.state == .active || before.record.state == .ended || (!always && before.record.state == .undone) else {
            return nil
        }
        let unsaved = savedReport(of: before) == nil
        let replaced = replacedTrees()
        guard always || unsaved, (try? requireProject(of: before)) != nil, FileSystem.exists(before.snapshotPath),
              let report = try? ChangeScanner.report(session: before, leftOut: unsaved, budget: compareBudget) else {
            return nil
        }
        return EarlyScan(record: before.record, replaced: replaced, report: report, finished: ContinuousClock.now)
    }

    static let reportName = "report.json"
    /// A report larger than this is not saved: a session with it has none once discarded.
    static let savedReportLimit = 32 << 20

    /// Saves the session's change report in its folder, replacing an earlier one; the caller
    /// holds the lock. Nothing is saved, and an earlier one stays, when the report cannot be
    /// made (the project is gone) or written.
    func saveReport(of session: Session) {
        guard (try? requireProject(of: session)) != nil, let report = try? ChangeScanner.report(session: session, budget: compareBudget) else {
            return
        }
        writeReport(report, of: session)
    }

    private func writeReport(_ report: ChangeReport, of session: Session) {
        guard let data = try? Self.encoder.encode(report), data.count <= Self.savedReportLimit else {
            return
        }
        try? data.write(to: session.directory.appendingPathComponent(Self.reportName), options: .atomic)
    }

    /// The report saved for the session, marked as saved; nil when there is none to read. Its
    /// snapshot path is nil when the snapshot is gone.
    public func savedReport(of session: Session) -> ChangeReport? {
        let url = session.directory.appendingPathComponent(Self.reportName)
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= Int64(Self.savedReportLimit),
              let data = try? Data(contentsOf: url), var report = try? Self.decoder.decode(ChangeReport.self, from: data),
              report.session == session.id, report.project == session.record.project else {
            return nil
        }
        report.saved = true
        // Where the snapshot is, is the session's to say, not the file's.
        report.snapshotPath = FileSystem.exists(session.snapshotPath) ? session.snapshotPath : nil
        return report
    }

    /// What changed in the project since the session's snapshot. For a discarded session,
    /// whose snapshot is gone: the report saved before that (`saved` is true), when there is one.
    public func report(id: String) throws -> ChangeReport {
        let current = try session(id: id)
        guard current.record.state != .discarded else {
            if let saved = savedReport(of: current) {
                return saved
            }
            throw AgentVMError.wrongSessionState(id: id, state: current.record.state.rawValue, operation: "report on")
        }
        try requireProject(of: current)
        return try ChangeScanner.report(session: current, budget: compareBudget)
    }

    public enum UndoMode: String, Sendable {
        /// Restore only the entries the change report lists; the project folder keeps its identity.
        case changedFiles
        /// Swap the whole project folder with a copy of the snapshot in one atomic step.
        case wholeTree
    }

    public struct UndoOutcome: Sendable {
        public let session: Session
        /// Details of a file-by-file undo (nil for a whole-tree undo).
        public let restore: RestoreResult?

        /// True when the project now matches the snapshot.
        public var isComplete: Bool {
            return restore.map { $0.failed.isEmpty && $0.remaining == 0 } ?? true
        }
    }

    /// Restores the project folder to its state at session start. What the agent left is moved
    /// into the session folder (`replaced-<ts>/`, never deleted) and the snapshot stays.
    ///
    /// - `changedFiles` (default) touches only what changed, so editors and shells with the
    ///   project open stay attached. If some entry cannot be restored, the session stays
    ///   undoable: retry, or use `wholeTree`.
    /// - `wholeTree` swaps folder identities: programs that still have the project open keep
    ///   seeing the replaced tree until they reopen it.
    ///
    /// `paths` (changed files only) restores just those entries of the change report and what
    /// is under them, relative to the project or absolute inside it; the rest of the session
    /// stays undoable. The session becomes `undone` only once nothing changed remains.
    ///
    /// A session whose snapshot holds only the git folders puts back those: `wholeTree` is
    /// refused for it, since the swap would replace the project with the git folders alone.
    ///
    /// Stop the agent first either way.
    ///
    /// `exactPaths` (with `paths`): each path is one listed change, restored as the report
    /// lists it and no more. A folder whose own permissions changed is then put back without
    /// the changes under it, which have entries of their own (a list where each is chosen).
    @discardableResult
    public func undo(id: String, mode: UndoMode = .changedFiles, paths: [String]? = nil, exactPaths: Bool = false) throws -> UndoOutcome {
        // What changed is read before the lock is taken, as `end` does: the scan reads the
        // whole project, and every session command on any project waits on the lock. It is
        // used under the lock only when the session is still as it was scanned, no undo of any
        // session ran meanwhile and the lock came at once; otherwise the scan is made again there, as it always was.
        let scanned = scanBeforeLock(id: id, always: mode == .changedFiles)
        return try withLock {
            let current = try session(id: id)
            let early = scanned.flatMap { $0.isCurrent(for: current.record, replacedNow: replacedTrees()) ? $0.report : nil }
            let state = current.record.state
            guard state == .active || state == .ended else {
                throw AgentVMError.wrongSessionState(id: id, state: state.rawValue, operation: "undo")
            }
            try requireProject(of: current)
            guard FileSystem.exists(current.snapshotPath) else {
                throw AgentVMError.corruptSessionRecord(path: current.directory.path, reason: "the snapshot folder is missing")
            }
            if mode == .wholeTree, current.record.scope != nil {
                throw AgentVMError.wrongSessionState(id: id, state: "a snapshot of the git folders only, which undo without --whole-tree puts back",
                                                     operation: "swap the whole project folder for the snapshot of")
            }
            // The swap would take what the snapshot left out (build output, say) out of the project.
            if mode == .wholeTree, let excluded = current.record.excluded, !excluded.isEmpty {
                throw AgentVMError.wrongSessionState(id: id, state: "a snapshot that left out \(excluded.joined(separator: ", ")), which the swap would take out of the project; undo without --whole-tree puts back what changed",
                                                     operation: "swap the whole project folder for the snapshot of")
            }
            if mode == .wholeTree, let paths {
                throw AgentVMError.invalidUndoPath(paths.first ?? "", reason: "a whole-tree undo restores everything")
            }
            // An empty selection is a caller's mistake, not "everything".
            if let paths, paths.isEmpty {
                throw AgentVMError.invalidUndoPath("", reason: "no paths given; undo without paths restores everything")
            }
            // Saved below when no report was saved yet: then with what changed in left-out paths.
            let report = mode == .changedFiles ? try early ?? ChangeScanner.report(session: current, leftOut: savedReport(of: current) == nil, budget: compareBudget) : nil
            // Paths are checked before anything moves.
            let selected = try paths.map { given in
                let relative = try given.map { try relativeUndoPath($0, project: current.record.project) }
                for path in relative {
                    if let left = current.record.excluded?.first(where: { RelativePath.isWithin(path, $0) }) {
                        throw AgentVMError.invalidUndoPath(path, reason: "the snapshot left out \(left), so it holds nothing to restore it from")
                    }
                }
                return try Self.undoSelection(relative, in: report?.changes ?? [], exact: exactPaths)
            }
            // A session undone while active (as avm undoes one) never ended, so no report was
            // saved: this is the last look at what the run changed, before it is put back.
            if savedReport(of: current) == nil {
                if let report = report ?? early {
                    writeReport(report, of: current)
                } else {
                    saveReport(of: current)
                }
            }
            let replacedName = try unusedReplacedName(in: current.directory)
            let replacedPath = current.directory.appendingPathComponent(replacedName).path
            switch mode {
            case .wholeTree:
                return UndoOutcome(session: try swapWholeTree(current, replacedName: replacedName, replacedPath: replacedPath),
                                   restore: nil)
            case .changedFiles:
                let changes = selected?.changes ?? report!.changes.filter { !$0.coveredByAncestor }
                // A folder that cannot be read is put back as a whole (a "modified" folder): the
                // project's copy is moved aside and the snapshot's put in its place. Holding a
                // path the snapshot left out, that would take it out of the project, so the
                // entry fails instead and the session stays undoable.
                let excluded = current.record.excluded ?? []
                var blocked: [String: String] = [:]
                let restorable = changes.filter { change in
                    guard change.kind == .modified, change.type == .directory,
                          let left = excluded.first(where: { RelativePath.isWithin($0, change.path) }) else {
                        return true
                    }
                    blocked[change.path] = "it cannot be read, so undo would replace it as a whole and take \(left), which the snapshot left out, out of the project; make it readable and undo again"
                    return false
                }
                var restore = try ProjectRestorer.restore(session: current, changes: restorable, replacedPath: replacedPath)
                restore.failed.merge(blocked) { first, _ in first }
                // The project has already changed: a failed check must not abort before the
                // record (and the replaced folder's name) is saved.
                var nothingLeft = false
                do {
                    // What was just put back is compared whatever it takes: "undone" is said
                    // of it only when it is known to match. Not what is in a folder of which only
                    // the permissions were put back.
                    var budget = compareBudget
                    let folderMetadata = Set(restorable.filter { $0.kind == .metadata && $0.type == .directory }.map(\.path))
                    budget.unlimitedUnder = restore.restored.filter { !folderMetadata.contains($0) }
                    // The files the first scan found equal are read again. When that took all of
                    // its time, a slightly slower second reading must not call one changed.
                    budget.seconds *= 2
                    let left = try ChangeScanner.report(session: current, leftOut: false, budget: budget).changes.filter { !$0.coveredByAncestor }
                    nothingLeft = left.isEmpty
                    // For a selection, what is left of it.
                    restore.remaining = selected.map { selection in left.filter { selection.includes($0.path) }.count } ?? left.count
                } catch {
                    restore.failed["."] = "could not verify the result: \(error)"
                }
                var record = current.record
                record.replacedTree = replacedName
                if restore.failed.isEmpty && nothingLeft {
                    record.state = .undone
                    record.undoneAt = Date()
                    if record.endedAt == nil {
                        record.endedAt = record.undoneAt
                    }
                }
                let updated = Session(record: record, directory: current.directory)
                try save(updated)
                // The project and the session's trees changed: the measured table no longer holds.
                SessionUsage.invalidate(in: self)
                return UndoOutcome(session: updated, restore: restore)
            }
        }
    }

    /// The entries `session undo --path` restores.
    struct UndoSelection {
        /// The paths asked for, relative to the project.
        let paths: [String]
        /// The changes to restore, none inside another one of them that covers it.
        let changes: [Change]
        /// Each path is one change, not that and what is under it.
        var exact = false

        func includes(_ path: String) -> Bool {
            if exact {
                // What a restored folder covered went with it and is not listed afterwards.
                return paths.contains(path)
            }
            return paths.contains { RelativePath.isWithin(path, $0) }
        }
    }

    /// The listed changes at or under `paths`. A path must be a change or hold changes. An
    /// entry inside a folder the agent deleted or replaced cannot come back without that
    /// folder, so it is refused, naming the folder; inside a folder the agent added, an entry
    /// the report lists (it carries a flag) is moved aside on its own.
    ///
    /// `exact`: a path stands for the change listed at it alone. Changes under a folder that
    /// are entries of their own in the report (the folder's own permissions changed, and so
    /// did a file in it) are not taken with it.
    static func undoSelection(_ paths: [String], in changes: [Change], exact: Bool = false) throws -> UndoSelection {
        var chosen: [Change] = []
        for path in paths {
            let under = changes.filter { exact ? $0.path == path : RelativePath.isWithin($0.path, path) }
            // The nearest change that covers `path` as a whole: an added, deleted or retyped folder.
            let enclosing = changes.filter { $0.path != path && RelativePath.isWithin(path, $0.path) && !$0.coveredByAncestor && $0.entriesInside != nil }
                .max { RelativePath.depth($0.path) < RelativePath.depth($1.path) }
            if let enclosing, enclosing.kind != .added {
                throw AgentVMError.invalidUndoPath(path, reason: "it is inside \(enclosing.path), which the agent \(enclosing.kind == .deleted ? "deleted" : "replaced") as a whole; undo --path \(enclosing.path)")
            }
            // Inside an added folder, only what the report lists: an unlisted folder there would
            // lose only its flagged entries and look undone.
            guard !under.isEmpty, enclosing == nil || under.contains(where: { $0.path == path }) else {
                let reason = enclosing.map { "it is inside \($0.path), which the agent added as a whole; undo --path \($0.path) to remove it all" }
                    ?? "it did not change in this session (`agent-vm session report` lists what did)"
                throw AgentVMError.invalidUndoPath(path, reason: reason)
            }
            for change in under where !chosen.contains(where: { $0.path == change.path }) {
                chosen.append(change)
            }
        }
        // A covered entry goes only when no folder holding it is restored too: neither the
        // change covering it nor a listed added folder above it (moved aside as one).
        let covering = chosen.filter { $0.entriesInside != nil || ($0.kind == .added && $0.type == .directory) }
        let changes = chosen.filter { change in
            !change.coveredByAncestor || !covering.contains { $0.path != change.path && RelativePath.isWithin(change.path, $0.path) }
        }
        return UndoSelection(paths: paths, changes: changes.sorted { $0.path < $1.path }, exact: exact)
    }

    /// `path` relative to the project: given relative, or absolute inside the project. No "."
    /// or ".." components; "." alone (or the project's path) is the project folder's own
    /// permissions and flags, as the report lists them.
    func relativeUndoPath(_ path: String, project: String) throws -> String {
        var relative = path
        if path == "." || path == project || path == project + "/" {
            return "."
        }
        if path.hasPrefix("/") {
            let prefix = project + "/"
            guard path.unicodeScalars.starts(with: prefix.unicodeScalars) else {
                throw AgentVMError.invalidUndoPath(path, reason: "it is not inside the project \(project)")
            }
            relative = String(path.unicodeScalars.dropFirst(prefix.unicodeScalars.count))
        }
        // "./README.md", as shell completion writes it.
        while relative.hasPrefix("./") {
            relative = String(relative.unicodeScalars.dropFirst(2))
        }
        let components = RelativePath.components(relative)
        guard !components.isEmpty else {
            throw AgentVMError.invalidUndoPath(path, reason: "it names no entry")
        }
        guard !components.contains(where: { $0 == "." || $0 == ".." }) else {
            throw AgentVMError.invalidUndoPath(path, reason: "use a path without . or .. components, as `session report` lists them")
        }
        return components.joined(separator: "/")
    }

    /// Throws unless the recorded project folder is still there, a folder, on the same volume.
    private func requireProject(of session: Session) throws {
        let project = session.record.project
        guard let projectInfo = try? FileSystem.statusRemovingUnreadableACL(project),
              FileSystem.isDirectory(projectInfo),
              Int64(projectInfo.st_dev) == session.record.projectDevice else {
            throw AgentVMError.projectMissing(path: project)
        }
    }

    /// `replaced-<timestamp>`, with a counter if an earlier undo attempt used the same second.
    private func unusedReplacedName(in directory: URL) throws -> String {
        let base = Self.replacedPrefix + Self.timestamp(Date())
        var name = base
        var counter = 1
        while FileSystem.exists(directory.appendingPathComponent(name).path) {
            counter += 1
            guard counter < 100 else {
                throw AgentVMError.system(operation: "prepare \(directory.appendingPathComponent(base).path)", code: EEXIST)
            }
            name = base + "-\(counter)"
        }
        return name
    }

    private func swapWholeTree(_ current: Session, replacedName: String, replacedPath: String) throws -> Session {
        let project = current.record.project
        do {
            // Clone the snapshot under its final "replaced" name, then swap it with the project:
            // afterwards the project holds the snapshot's content and this name holds what the
            // agent left behind.
            try FileSystem.cloneTree(current.snapshotPath, to: replacedPath)
            do {
                try FileSystem.swapEntries(replacedPath, project)
            } catch {
                try? FileSystem.removeTree(replacedPath)
                throw error
            }
        }

        var record = current.record
        record.state = .undone
        record.undoneAt = Date()
        if record.endedAt == nil {
            record.endedAt = record.undoneAt
        }
        record.replacedTree = replacedName
        let updated = Session(record: record, directory: current.directory)
        do {
            try save(updated)
        } catch {
            // Keep disk and record consistent: swap back and drop the restored copy.
            if (try? FileSystem.swapEntries(replacedPath, project)) != nil {
                try? FileSystem.removeTree(replacedPath)
            }
            throw error
        }
        SessionUsage.invalidate(in: self)
        return updated
    }

    /// Deletes the snapshot and any replaced tree. The record stays, marked discarded, so the
    /// history of what ran remains visible.
    @discardableResult
    public func discard(id: String) throws -> Session {
        // A session discarded while active has no report yet: this is the last look, taken
        // before the lock (see `undo`). One that ended or was undone keeps the report saved
        // then, which is of the run; the project may have gone on changing since, or been
        // undone back to the snapshot.
        let scanned = scanBeforeLock(id: id, always: false)
        return try withLock {
            let current = try session(id: id)
            guard current.record.state != .discarded else {
                throw AgentVMError.wrongSessionState(id: id, state: current.record.state.rawValue, operation: "discard")
            }
            // Still none saved (an `end` meanwhile saves its own): the look taken before the
            // lock is of this session and this snapshot.
            if savedReport(of: current) == nil, let scanned {
                writeReport(scanned.report, of: current)
            }
            try FileSystem.removeTree(current.snapshotPath)
            // Every replaced tree, including those of undo attempts that did not complete: only
            // direct children of the session folder named the way this tool names them.
            let children: [String]
            do {
                children = try FileManager.default.contentsOfDirectory(atPath: current.directory.path)
            } catch {
                throw AgentVMError.system(operation: "list \(current.directory.path)", code: FileSystem.posixCode(error))
            }
            for name in children where name.hasPrefix(Self.replacedPrefix) && !name.contains("/") {
                try FileSystem.removeTree(current.directory.appendingPathComponent(name).path)
            }
            var record = current.record
            record.state = .discarded
            if record.endedAt == nil {
                record.endedAt = Date()
            }
            let updated = Session(record: record, directory: current.directory)
            try save(updated)
            // The measured table stays right without measuring again (SessionUsage).
            SessionUsage.forget([id], in: self)
            return updated
        }
    }

    /// Discards every ended or undone session that ended at least `age` seconds before `now`
    /// (sessions from before `endedAt` existed count from their start). Active sessions are
    /// left alone, however old: an agent may still be working. One failure does not stop the
    /// others; each is returned with its reason. `unreadable` are the records that could not be
    /// read, as `listWithProblems` reports them. With `countingFromUndo`, an undone session
    /// counts from its undo when that is later than its end (the expiry: what an undo just kept
    /// of the agent's work is not taken away the next day).
    public func discard(olderThan age: TimeInterval, now: Date = Date(), countingFromUndo: Bool = false) throws -> (discarded: [Session], failures: [String], unreadable: [String]) {
        let cutoff = now.addingTimeInterval(-age)
        let (sessions, unreadable) = try listWithProblems()
        var discarded: [Session] = []
        var failures: [String] = []
        for session in sessions {
            let record = session.record
            var since = record.endedAt ?? record.startedAt
            if countingFromUndo, let undone = record.undoneAt, undone > since {
                since = undone
            }
            guard record.state == .ended || record.state == .undone, since <= cutoff else {
                continue
            }
            do {
                discarded.append(try discard(id: session.id))
            } catch AgentVMError.wrongSessionState {
                // Discarded meanwhile by another agent-vm.
                continue
            } catch {
                failures.append("\(session.id): \(error)")
            }
        }
        return (discarded, failures, unreadable)
    }

    // MARK: - Validation

    /// Why `validatedProject` refuses a path it could not look at: no rule was asked about
    /// the folder. `ProjectShare.couldBeGiven` tells these from a rule's answer.
    static let notFoundReason = "it does not exist"
    static let notAFolderReason = "it is not a folder"
    static let notExaminedReason = "it cannot be examined"
    static let lookupFailureReasons: Set<String> = [notFoundReason, notAFolderReason, notExaminedReason]

    /// Resolves and checks a project path: an existing folder, not `/`, not the home folder or
    /// one of its ancestors, and not overlapping the session store.
    /// The canonical project folder for `path`, or why it cannot be one: it must exist, be a
    /// folder, and be neither the whole disk, the home folder or a folder containing it, nor
    /// overlap the agent-vm store.
    public func validatedProject(_ path: String) throws -> String {
        let expanded = (path as NSString).expandingTildeInPath
        // A path that names a folder by its identity on its volume (/.vol/<volume>/<file>)
        // has only /.vol and / above it, so the rules below that walk up a path could not
        // see what the folder is inside. Nobody needs it for a project: name the folder.
        // Checked before realpath, which may or may not resolve such a name, and after it.
        if Self.isIdentityPath(expanded) {
            throw AgentVMError.unsuitableProject(path: expanded, reason: "it names a folder by its identity (/.vol); give its path instead")
        }
        let project: String
        do {
            project = try FileSystem.canonicalPath(expanded)
        } catch {
            throw AgentVMError.unsuitableProject(path: path, reason: Self.notFoundReason)
        }
        guard FileSystem.isDirectory(try FileSystem.status(project)) else {
            throw AgentVMError.unsuitableProject(path: project, reason: Self.notAFolderReason)
        }
        guard project != "/" else {
            throw AgentVMError.unsuitableProject(path: project, reason: "the whole disk cannot be a project")
        }
        if Self.isIdentityPath(project) {
            throw AgentVMError.unsuitableProject(path: project, reason: "it names a folder by its identity (/.vol); give its path instead")
        }
        // By identity, walking up from the home folder: an alias path for the home folder or a
        // folder above it (/System/Volumes/Data/Users/<me>) must not pass.
        let home = (try? FileSystem.canonicalPath(NSHomeDirectory())) ?? NSHomeDirectory()
        guard let projectID = FileSystem.identity(project) else {
            throw AgentVMError.unsuitableProject(path: project, reason: Self.notExaminedReason)
        }
        var ancestor = home
        while true {
            if FileSystem.identity(ancestor) == projectID {
                throw AgentVMError.unsuitableProject(path: project, reason: "it is your home folder or contains it; choose the project folder itself")
            }
            if ancestor == "/" {
                break
            }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        // The walk up from the home folder goes from /Users to / and never meets the volume
        // the home folder is on (/System/Volumes/Data) or the folder that volume is in, which
        // hold it all the same: those are known by where the folders are on their volumes.
        let projectPlace = FileSystem.physicalPath(project)
        if let projectPlace, let homePlace = FileSystem.physicalPath(home), homePlace == projectPlace || Self.isInside(homePlace, projectPlace) {
            throw AgentVMError.unsuitableProject(path: project, reason: "it is your home folder or contains it; choose the project folder itself")
        }
        let store = (try? FileSystem.canonicalPath(root.path)) ?? root.path
        if project == store || Self.isInside(store, project) || Self.isInside(project, store) {
            throw AgentVMError.unsuitableProject(path: project, reason: "it overlaps the agent-vm store \(store)")
        }
        // By identity too, as for the home folder: realpath keeps other names for the same
        // folder (/System/Volumes/Data/..., /.nofollow/...), which the path prefixes above miss,
        // and a store outside ~/Library (AGENT_VM_HOME) has no other rule in its way.
        if let storeID = FileSystem.identity(store), Self.isAtOrAbove(storeID, project) || Self.isAtOrAbove(projectID, store) {
            throw AgentVMError.unsuitableProject(path: project, reason: "it overlaps the agent-vm store \(store)")
        }
        // And a store that the volume's own folder holds, as above for the home folder; or a
        // project inside the store by that name.
        if let projectPlace, let storePlace = FileSystem.physicalPath(store),
           Self.isInside(storePlace, projectPlace) || storePlace == projectPlace || Self.isInside(projectPlace, storePlace) {
            throw AgentVMError.unsuitableProject(path: project, reason: "it overlaps the agent-vm store \(store)")
        }
        return project
    }

    /// True when the folder with identity `folderID` is `path` or one of the folders above it,
    /// compared as files (`FileSystem.identity`), whatever names lead there.
    static func isAtOrAbove(_ folderID: [UInt64], _ path: String) -> Bool {
        var ancestor = path
        while true {
            if FileSystem.identity(ancestor) == folderID {
                return true
            }
            if ancestor == "/" || ancestor.isEmpty {
                return false
            }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
    }

    /// True for a path that names a file by its identity (/.vol/<volume>/<file>), in any case.
    static func isIdentityPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower == "/.vol" || lower.hasPrefix("/.vol/")
    }

    /// True when `path` is strictly inside `folder` (both canonical).
    static func isInside(_ path: String, _ folder: String) -> Bool {
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        return path.hasPrefix(prefix)
    }

    // MARK: - Ids

    /// `YYYYMMDD-HHMMSS-xxxx`: sortable by start time, unique enough with the random suffix and
    /// the exclusive `mkdir` that creates the folder.
    static func newID(now: Date = Date()) -> String {
        let suffix = String(format: "%04x", UInt16.random(in: 0...UInt16.max))
        return timestamp(now) + "-" + suffix
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    /// Ids are used as folder names, so only the exact generated shape is accepted.
    static func isValidID(_ id: String) -> Bool {
        return id.range(of: #"^[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$"#, options: .regularExpression) != nil
    }

    // MARK: - Persistence

    func withLock<T>(_ body: () throws -> T) throws -> T {
        try StoreRoot.prepare(root)
        try FileSystem.makeDirectories(sessionsDirectory.path)
        return try FileSystem.withExclusiveLock(at: sessionsDirectory.appendingPathComponent(".lock").path, body)
    }

    private func save(_ session: Session) throws {
        let path = session.directory.appendingPathComponent(Self.recordName)
        do {
            try Self.encoder.encode(session.record).write(to: path, options: .atomic)
        } catch {
            throw AgentVMError.corruptSessionRecord(path: path.path, reason: "cannot write: \(error.localizedDescription)")
        }
    }

    private func loadRecord(at path: String, expectedID: String) throws -> SessionRecord {
        let record: SessionRecord
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            record = try Self.decoder.decode(SessionRecord.self, from: data)
        } catch {
            throw AgentVMError.corruptSessionRecord(path: path, reason: error.localizedDescription)
        }
        guard record.id == expectedID else {
            throw AgentVMError.corruptSessionRecord(path: path, reason: "it names session \(record.id)")
        }
        guard record.formatVersion <= SessionRecord.currentFormatVersion else {
            throw AgentVMError.corruptSessionRecord(path: path, reason: "written by a newer agent-vm (format \(record.formatVersion))")
        }
        return record
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
