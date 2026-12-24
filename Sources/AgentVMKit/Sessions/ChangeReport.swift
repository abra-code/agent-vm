// Sources/AgentVMKit/Sessions/ChangeReport.swift
//
// What changed in a project since its session snapshot. Both trees are walked without
// following symlinks; the status-change time (ctime) is the fast path: an entry whose ctime,
// and that of every folder above it up to the project folder, is earlier than the session start
// is unchanged, because a process cannot set ctime (APFS ignores attempts to backdate it). The
// folders matter because moving or renaming a folder gives the folder a new ctime but leaves
// the entries inside with their old one. Every other file is compared with its snapshot copy:
// equal when both are still clones of the same data (same APFS clone id), otherwise byte for
// byte, so a touched-but-identical file is not reported. Deletions and additions come from
// comparing the two trees, since a deleted file has no ctime.
//
// A session whose snapshot holds only the git folders is compared in those alone: every entry
// named `.git` under the project and what is in it. Nothing else is walked, on either side.
//
// An agent may still be running while a report is made, and can exchange a folder for a symlink
// at any moment. So nothing below the project folder is reached through a path that could be
// pointed elsewhere: the walk opens each folder from its open parent by name, and what is
// compared afterwards is opened from the open project folder with a rule that no part of the
// path below it may be a symlink (`EntriesBelow`).

import Darwin
import Foundation

public enum ChangeKind: String, Codable, Sendable {
    case added
    case deleted
    /// Content (or symlink target) differs.
    case modified
    /// A file became a folder, a symlink became a file, and so on.
    case typeChanged
    /// Same content, different permissions or file flags.
    case metadata
}

public enum EntryType: String, Codable, Sendable {
    case file, directory, symlink, other
}

public struct Change: Codable, Equatable, Sendable {
    /// Path relative to the project root.
    public let path: String
    public let kind: ChangeKind
    /// The entry's type now (for `deleted`: before).
    public let type: EntryType
    /// The type in the snapshot, when it differs (`typeChanged`).
    public let previousType: EntryType?
    public let size: Int64?
    public let previousSize: Int64?
    public let symlinkTarget: String?
    /// For an added, deleted or retyped folder: how many entries inside it are covered by this
    /// one change.
    public let entriesInside: Int?
    /// True when a change to an ancestor folder already covers this entry (it is listed only
    /// because it carries a flag). Undo skips it.
    public let coveredByAncestor: Bool
    public let flags: [RiskFlag]

    public var highestSeverity: RiskFlag.Severity? {
        return flags.map(\.severity).max()
    }
}

public struct ChangeReport: Codable, Sendable {
    public struct Summary: Codable, Equatable, Sendable {
        public var added = 0
        public var deleted = 0
        public var modified = 0
        public var typeChanged = 0
        public var metadata = 0
        public var flaggedHigh = 0
        public var flaggedMedium = 0
        /// With paths left out of the snapshot: how many entries in them changed during the
        /// session, and how many of those carry a high or a medium flag (`leftOutChanges`).
        /// They cannot be undone, and are not in the counts above.
        public var leftOutChanged: Int?
        public var leftOutFlaggedHigh: Int?
        public var leftOutFlaggedMedium: Int?
    }

    public let session: String
    public let project: String
    /// The snapshot folder: the project as it was when the session started, to compare with.
    public var snapshotPath: String?
    public let startedAt: Date
    public let generatedAt: Date
    public let summary: Summary
    /// Sorted by path.
    public let changes: [Change]
    /// Things the walk could not fully examine.
    public let warnings: [String]
    /// True on a report read back from the session's folder (`report.json`), where it was saved
    /// when the session ended or just before it was discarded: what had changed by then
    /// (`generatedAt`), not what differs now. Absent on a report made from the snapshot.
    public var saved: Bool?
    /// Set when the snapshot holds only a part of the project: the changes are those of that
    /// part, and what else changed in the project is not here.
    public var scope: SessionRecord.Scope?

    /// What the snapshot left out (relative paths): not reported, and undo cannot restore it.
    public var excluded: [String]?

    /// What changed during the session in the paths the snapshot left out and carries a
    /// medium or high flag, judged as if the agent added it (the snapshot cannot tell), high
    /// first, at most `ChangeScanner.leftOutListed`: to review, since none of it can be undone.
    /// Absent when nothing was left out.
    public var leftOutChanges: [Change]?

    public var isEmpty: Bool { changes.isEmpty }
}

/// One entry found by a tree walk.
struct TreeEntryInfo {
    let type: EntryType
    let mode: UInt16
    let size: Int64
    let flags: UInt32
    let linkCount: UInt16
    let changeSeconds: Int64
    let changeNanoseconds: Int64
    /// The folder could not be read (the agent may have removed permissions), so its contents are unknown.
    var unreadable: Bool
}

/// Paths relative to the project root, split on "/" by Unicode scalar. The Character-based
/// String operations would miss a "/" followed by a combining mark (one grapheme cluster), and a
/// file name may start with one.
enum RelativePath {
    static func components(_ path: String) -> [Substring] {
        return path.unicodeScalars.split(separator: "/").map { Substring($0) }
    }

    /// The path without its last component, or nil for a top-level entry.
    static func parent(_ path: String) -> String? {
        guard let slash = path.unicodeScalars.lastIndex(of: "/") else {
            return nil
        }
        return String(path.unicodeScalars[..<slash])
    }

    /// True when `path` is `folder` itself or inside it.
    static func isWithin(_ path: String, _ folder: String) -> Bool {
        return path == folder || path.unicodeScalars.starts(with: (folder + "/").unicodeScalars)
    }

    static func depth(_ path: String) -> Int {
        return components(path).count
    }

    /// True when `path` is an entry named `.git` or inside one.
    static func isInGitFolder(_ path: String) -> Bool {
        return components(path).contains(where: FileSystem.isGitName)
    }
}

/// Reaches entries below a folder that an agent may be rearranging, without following a
/// symlink anywhere below it. The folder's own path is the host's and is opened as it is.
final class EntriesBelow {
    private let root: Int32

    /// How a folder is opened to reach entries in it by name: that needs the permission to
    /// search it, as a path through it does, and not the one to list it.
    static let folderFlags = O_SEARCH | O_CLOEXEC

    /// nil when `path` cannot be opened as a folder.
    init?(_ path: String) {
        let descriptor = Darwin.open(path, Self.folderFlags)
        guard descriptor >= 0 else {
            return nil
        }
        root = descriptor
    }

    deinit {
        close(root)
    }

    /// What lstat reports for the entry, or nil with errno set (ELOOP when a folder above it
    /// is a symlink by now).
    func status(_ relative: String) -> stat? {
        var info = stat()
        guard fstatat(root, relative, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
            return nil
        }
        return info
    }

    /// A descriptor for the entry, never for what a symlink at its name or above it points to;
    /// -1 with errno set.
    func open(_ relative: String, _ flags: Int32) -> Int32 {
        return openat(root, relative, flags | O_NOFOLLOW_ANY | O_CLOEXEC)
    }

    /// Where the symlink at `relative` points.
    func symlinkTarget(_ relative: String) -> String? {
        // readlinkat has no rule against symlinks above the entry, so the folder holding it
        // is opened under that rule first.
        var holder = root
        var name = relative
        if let parent = RelativePath.parent(relative) {
            holder = openat(root, parent, Self.folderFlags | O_NOFOLLOW_ANY)
            guard holder >= 0 else {
                return nil
            }
            name = String(decoding: relative.utf8.dropFirst(parent.utf8.count + 1), as: UTF8.self)
        }
        defer {
            if holder != root {
                close(holder)
            }
        }
        return ChangeScanner.symlinkTarget(at: holder, name)
    }

    /// The extended attribute `name` of the file or folder at `relative`; `unreadable` also
    /// when the entry cannot be opened.
    func attribute(_ relative: String, _ name: String, isFolder: Bool) -> ChangeScanner.AttributeValue {
        // O_EVTONLY reads no content, and still needs read permission: a folder that may only
        // be entered is opened for that. O_NONBLOCK: an agent still running could swap the
        // entry for a FIFO, on which even this open waits.
        var descriptor = open(relative, O_EVTONLY | O_NONBLOCK)
        if descriptor < 0, isFolder {
            descriptor = open(relative, Self.folderFlags | O_DIRECTORY)
        }
        guard descriptor >= 0 else {
            return .unreadable
        }
        defer { close(descriptor) }
        return ChangeScanner.attribute { buffer, size in fgetxattr(descriptor, name, buffer, size, 0, 0) }
    }

    /// The APFS clone id of the file at `relative`.
    func cloneID(_ relative: String) -> UInt64? {
        return ChangeScanner.cloneID { request, buffer, size in
            getattrlistat(root, relative, request, buffer, size, UInt(FSOPT_NOFOLLOW | FSOPT_NOFOLLOW_ANY | FSOPT_ATTR_CMN_EXTENDED))
        }
    }
}

/// How much reading one report may spend on telling whether files of the same size hold the
/// same bytes. A file that would take more is listed as modified without the answer, and
/// the report says so in a warning: an undo then puts back a file it may not have needed
/// to, which costs a clone. Without a limit one very large file an agent touched (a disk
/// image, say) holds every caller for as long as reading it twice takes.
struct CompareBudget: Sendable {
    /// The most bytes read from each file of one pair. Parts that are holes in both files
    /// are not read and do not count.
    var bytesPerFile: Int64 = 4 << 30
    /// The most seconds one report spends reading file contents in all.
    var seconds: Double = 30
    /// Files no larger than this are compared whole whatever the limits, as every report
    /// did before there were any: they are not what holds a report up, and listing them as
    /// modified for lack of time would hang risk flags on files nobody changed.
    var smallFile: Int64 = ChangeScanner.largeFile
    /// Entries at or under these paths (relative to the project) are compared whatever it
    /// takes: what an undo just put back has to be known to match.
    var unlimitedUnder: [String] = []

    static let unlimited = CompareBudget(bytesPerFile: .max, seconds: .infinity)
}

enum ChangeScanner {
    /// The most changes in left-out paths a report lists.
    static let leftOutListed = 200
    /// The most paths the warning about files that were not compared names.
    static let notComparedNamed = 5
    /// From this size on a file counts as large: only then is it worth asking the file
    /// system where the file's holes are, and only then do the limits of a report apply.
    static let largeFile: Int64 = 16 << 20

    /// Compares `snapshot` with `project` and produces the report for `session`.
    /// `leftOut` false skips the walk of the paths the snapshot left out (`leftOutChanges`),
    /// for a caller that only needs `changes` (undo).
    static func report(session: Session, now: Date = Date(), leftOut: Bool = true,
                       budget: CompareBudget = CompareBudget()) throws -> ChangeReport {
        let record = session.record
        var warnings: [String] = []
        // Files listed as modified because comparing them would pass the budget.
        var notCompared: [String] = []
        let clock = ContinuousClock()
        var compareSpent = Duration.zero
        let gitOnly = record.scope == .gitFolders
        // What the snapshot left out is in neither walk: it was never in the snapshot, and what
        // the project holds there now is neither reported nor undone.
        let excluded = Set(record.excluded ?? [])
        var before = try walk(session.snapshotPath, warnings: &warnings, excluding: excluded)
        let after: [String: TreeEntryInfo]
        if gitOnly {
            // The snapshot also has the plain folders above its git folders.
            before = before.filter { RelativePath.isInGitFolder($0.key) }
            after = try walkGitFolders(record.project, warnings: &warnings)
            if let count = record.unsearchedCount, count > 0 {
                let named = (record.unsearched ?? []).joined(separator: ", ")
                warnings.append("\(count) folder\(count == 1 ? "" : "s") could not be read when the snapshot was taken, so git folders inside \(count == 1 ? "it" : "them") are not in it: \(named)\(count > (record.unsearched ?? []).count ? ", ..." : "")")
            }
        } else {
            after = try walk(record.project, warnings: &warnings, excluding: excluded)
        }
        let repositories = repositories(in: after)
        let nowSeconds = Int64(now.timeIntervalSince1970)
        // nil when the project folder is gone or cannot be opened (by now: an agent can take
        // its permissions away after the walk). Nothing is shown to be unchanged then.
        let project = EntriesBelow(record.project)

        var changes: [Change] = []
        // Paths whose whole subtree one change already covers, with the count of entries inside.
        var coveringRoots: [String: Int] = [:]

        func coveringAncestor(of path: String) -> String? {
            var current = path
            while let parent = RelativePath.parent(current) {
                current = parent
                if coveringRoots[current] != nil {
                    return current
                }
            }
            return nil
        }

        // An old ctime proves nothing for an entry inside a folder that changed during the
        // session: the folder may have been moved in with everything inside it. That includes
        // the project folder itself, which could have been swapped for another folder.
        func changedSinceStart(_ seconds: Int64, _ nanoseconds: Int64) -> Bool {
            return (seconds, nanoseconds) >= (record.startSeconds, record.startNanoseconds)
        }
        let rootNow = try? FileSystem.statusRemovingUnreadableACL(record.project)
        let rootChanged = rootNow.map {
            changedSinceStart(Int64($0.st_ctimespec.tv_sec), Int64($0.st_ctimespec.tv_nsec))
        } ?? true
        // With git folders only, the folders above a git folder are not in the walk: each is
        // examined here, once.
        var aboveGitFolders: [String: Bool] = [:]
        func insideChangedFolder(_ path: String) -> Bool {
            if rootChanged {
                return true
            }
            var current = path
            while let parent = RelativePath.parent(current) {
                current = parent
                if let folder = after[current] {
                    if changedSinceStart(folder.changeSeconds, folder.changeNanoseconds) {
                        return true
                    }
                } else if gitOnly {
                    let changed: Bool
                    if let known = aboveGitFolders[current] {
                        changed = known
                    } else {
                        // One that cannot be examined proves nothing.
                        if let info = project?.status(current) {
                            changed = changedSinceStart(Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec))
                        } else {
                            changed = true
                        }
                        aboveGitFolders[current] = changed
                    }
                    if changed {
                        return true
                    }
                }
            }
            return false
        }

        // In the snapshot, which no agent can reach, a path does. Read the same way as in the
        // project, so that the two compare equal whatever bytes a target holds.
        func snapshotSymlinkTarget(_ relative: String) -> String? {
            return symlinkTarget(at: AT_FDCWD, session.snapshotPath + "/" + relative)
        }

        // Entries present now: added, retyped, modified, metadata changes.
        for path in after.keys.sorted() {
            let new = after[path]!
            if let root = coveringAncestor(of: path) {
                coveringRoots[root, default: 0] += 1
                // Still surface flagged entries inside an added or replaced folder.
                let target = new.type == .symlink ? project?.symlinkTarget(path) : nil
                let flags = RiskRules.flags(for: path, kind: .added, type: new.type, mode: new.mode, previousMode: nil,
                                            symlinkTarget: target, linkCount: new.linkCount, repositories: repositories)
                if flags.contains(where: { $0.severity != .info }) {
                    changes.append(Change(path: path, kind: .added, type: new.type, previousType: nil, size: new.size,
                                          previousSize: nil, symlinkTarget: target, entriesInside: nil,
                                          coveredByAncestor: true, flags: flags))
                }
                continue
            }

            if new.changeSeconds > nowSeconds + 1 {
                warnings.append("\(path) has a status-change time in the future; the clock may have been changed")
            }

            guard let old = before[path] else {
                let target = new.type == .symlink ? project?.symlinkTarget(path) : nil
                if new.type == .directory {
                    coveringRoots[path] = 0
                }
                changes.append(makeChange(repositories, path, .added, new: new, old: nil, target: target))
                continue
            }

            if old.type != new.type || new.unreadable || old.unreadable {
                let target = new.type == .symlink ? project?.symlinkTarget(path) : nil
                if new.type == .directory || old.type == .directory {
                    coveringRoots[path] = 0
                }
                if new.unreadable || old.unreadable {
                    warnings.append("\(path) is a folder that cannot be read; undo replaces it as a whole")
                }
                changes.append(makeChange(repositories, path, old.type != new.type ? .typeChanged : .modified, new: new, old: old, target: target))
                continue
            }

            // Same type from here on.
            let changedDuringSession = changedSinceStart(new.changeSeconds, new.changeNanoseconds) || insideChangedFolder(path)
            if !changedDuringSession {
                continue
            }
            let metadataDiffers = new.mode != old.mode || (new.flags & FileSystem.comparedFlags) != (old.flags & FileSystem.comparedFlags)
            // Taking the attribute off sets the entry's change time, so only these are asked.
            let unquarantined = (new.type == .file || new.type == .directory)
                && quarantineRemoved(session.snapshotPath + "/" + path, project, path, isFolder: new.type == .directory)
            switch new.type {
            case .directory:
                if metadataDiffers || unquarantined {
                    changes.append(makeChange(repositories, path, .metadata, new: new, old: old, target: nil, quarantineRemoved: unquarantined))
                }
            case .symlink:
                let newTarget = project?.symlinkTarget(path)
                if newTarget != snapshotSymlinkTarget(path) {
                    changes.append(makeChange(repositories, path, .modified, new: new, old: old, target: newTarget))
                }
            case .other:
                // FIFOs and devices have no content to compare (and opening a FIFO blocks).
                if metadataDiffers {
                    changes.append(makeChange(repositories, path, .metadata, new: new, old: old, target: nil))
                }
            case .file:
                let snapshotFile = session.snapshotPath + "/" + path
                var contentDiffers = new.size != old.size
                if !contentDiffers {
                    if let project {
                        if !sameClone(snapshotFile, project, path) {
                            let exempt = new.size <= budget.smallFile || budget.unlimitedUnder.contains { RelativePath.isWithin(path, $0) }
                            let left = budget.seconds - Double(compareSpent.components.seconds)
                                - Double(compareSpent.components.attoseconds) / 1e18
                            let began = clock.now
                            let result = try compareContents(snapshotFile, project, path,
                                                             maxBytes: exempt ? .max : budget.bytesPerFile,
                                                             deadline: exempt || left == .infinity ? nil : began.advanced(by: .seconds(max(left, 0))))
                            // Not for an exempt file, which would leave the others no time.
                            if !exempt {
                                compareSpent += clock.now - began
                            }
                            if result == .notCompared {
                                notCompared.append(path)
                            }
                            contentDiffers = result != .same
                        }
                    } else {
                        contentDiffers = true
                    }
                }
                if contentDiffers {
                    changes.append(makeChange(repositories, path, .modified, new: new, old: old, target: nil, quarantineRemoved: unquarantined))
                } else if metadataDiffers || unquarantined {
                    changes.append(makeChange(repositories, path, .metadata, new: new, old: old, target: nil, quarantineRemoved: unquarantined))
                }
            }
        }

        // Entries gone now: deletions (a deleted folder covers its contents).
        var deletedRoots: [String: Int] = [:]
        for path in before.keys.sorted() where after[path] == nil {
            if coveringAncestor(of: path) != nil {
                continue // inside a folder that was replaced by something else
            }
            if let root = deletedRoots.keys.first(where: { RelativePath.isWithin(path, $0) }) {
                deletedRoots[root, default: 0] += 1
                continue
            }
            let old = before[path]!
            if old.type == .directory {
                deletedRoots[path] = 0
            }
            changes.append(makeChange(repositories, path, .deleted, new: nil, old: old, target: nil))
        }

        // The project folder itself (the walks skip their roots): permissions, flags or a
        // quarantine attribute the agent changed on it are reported as ".", which undo puts back.
        // Not with git folders only: the snapshot's own folder is not a copy of it then.
        if !gitOnly, let rootBefore = try? FileSystem.status(session.snapshotPath),
           let rootAfter = rootNow {
            var flags: [RiskFlag] = []
            if rootBefore.st_mode & 0o7777 != rootAfter.st_mode & 0o7777
                || (rootBefore.st_flags & FileSystem.comparedFlags) != (rootAfter.st_flags & FileSystem.comparedFlags) {
                flags.append(RiskFlag(rule: "project-folder", severity: .medium,
                                      reason: "permissions or flags of the project folder itself changed"))
            }
            if rootChanged, quarantineRemoved(session.snapshotPath, project, ".", isFolder: true) {
                flags.append(RiskRules.quarantineFlag)
            }
            if !flags.isEmpty {
                changes.append(Change(path: ".", kind: .metadata, type: .directory, previousType: nil, size: nil,
                                      previousSize: nil, symlinkTarget: nil, entriesInside: nil, coveredByAncestor: false,
                                      flags: flags))
            }
        }

        // Fill in how many entries each covering change stands for.
        changes = changes.map { change in
            let count = coveringRoots[change.path] ?? deletedRoots[change.path]
            guard let count, !change.coveredByAncestor else {
                return change
            }
            return Change(path: change.path, kind: change.kind, type: change.type, previousType: change.previousType,
                          size: change.size, previousSize: change.previousSize, symlinkTarget: change.symlinkTarget,
                          entriesInside: count, coveredByAncestor: false, flags: change.flags)
        }.sorted { $0.path < $1.path }

        var summary = ChangeReport.Summary()
        for change in changes where !change.coveredByAncestor {
            switch change.kind {
            case .added: summary.added += 1
            case .deleted: summary.deleted += 1
            case .modified: summary.modified += 1
            case .typeChanged: summary.typeChanged += 1
            case .metadata: summary.metadata += 1
            }
        }
        for change in changes {
            switch change.highestSeverity {
            case .high?: summary.flaggedHigh += 1
            case .medium?: summary.flaggedMedium += 1
            default: break
            }
        }

        // What changed in the left-out paths cannot be undone, but what would run later on the
        // Mac (a script in node_modules/.bin, a binary in .build) should still be seen. An entry
        // counts when it, or a folder holding it, changed during the session; it is judged as
        // if the agent added it (the snapshot cannot tell), and listed when that gives it a
        // medium or high flag: a rebuild changes thousands of entries, which would bury those.
        var leftOutChanges: [Change] = []
        if leftOut, !excluded.isEmpty {
            summary.leftOutFlaggedHigh = 0
            summary.leftOutFlaggedMedium = 0
            var changedCount = 0
            var unexamined = 0
            for root in excluded.sorted() {
                // A folder above it that is no longer a folder (a symlink, say) is reported
                // above; following it would walk, and list, what is outside the project.
                var above = root
                var throughFolders = true
                while let parent = RelativePath.parent(above) {
                    above = parent
                    if after[parent]?.type != .directory {
                        throughFolders = false
                        break
                    }
                }
                guard throughFolders, let info = project?.status(root), let own = entryInfo(info, unreadable: false) else {
                    continue
                }
                var entries = [root: own]
                if own.type == .directory {
                    var inside: [String] = []
                    var rootUnreadable = false
                    entries.merge(try walk(record.project, inside: root, warnings: &inside, prefix: root + "/", rootUnreadable: &rootUnreadable)) { first, _ in first }
                    // Folders that could not be listed hide what is in them.
                    unexamined += inside.count + (rootUnreadable ? 1 : 0) + entries.values.filter(\.unreadable).count
                }
                for (path, entry) in entries {
                    var changed = changedSinceStart(entry.changeSeconds, entry.changeNanoseconds) || insideChangedFolder(root)
                        || (path != root && changedSinceStart(own.changeSeconds, own.changeNanoseconds))
                    var current = path
                    while !changed, let parent = RelativePath.parent(current), parent != root {
                        current = parent
                        if let folder = entries[parent], changedSinceStart(folder.changeSeconds, folder.changeNanoseconds) {
                            changed = true
                        }
                    }
                    guard changed else {
                        continue
                    }
                    changedCount += 1
                    let change = makeChange(repositories, path, .added, new: entry, old: nil,
                                            target: entry.type == .symlink ? project?.symlinkTarget(path) : nil)
                    switch change.highestSeverity {
                    case .high?: summary.leftOutFlaggedHigh = (summary.leftOutFlaggedHigh ?? 0) + 1
                    case .medium?: summary.leftOutFlaggedMedium = (summary.leftOutFlaggedMedium ?? 0) + 1
                    default: continue
                    }
                    leftOutChanges.append(change)
                }
            }
            summary.leftOutChanged = changedCount
            if unexamined > 0 {
                warnings.append("\(unexamined) entr\(unexamined == 1 ? "y" : "ies") in what the snapshot left out could not be examined")
            }
            // High first; within a severity what runs (an executable, a setuid file, a link out of
            // the project, a new hard link) before what only matches a path rule, which an
            // install makes by the hundred; then by path. At most `leftOutListed`.
            func rank(_ change: Change) -> Int {
                return change.flags.contains { ["setuid", "symlink-escape", "executable", "hard-link", "quarantine-removed"].contains($0.rule) } ? 1 : 0
            }
            leftOutChanges.sort { ($0.highestSeverity ?? .info, rank($0), $1.path) > ($1.highestSeverity ?? .info, rank($1), $0.path) }
            leftOutChanges = Array(leftOutChanges.prefix(Self.leftOutListed))
        }

        if !notCompared.isEmpty {
            let named = notCompared.prefix(Self.notComparedNamed).joined(separator: ", ")
            let more = notCompared.count > Self.notComparedNamed ? " and \(notCompared.count - Self.notComparedNamed) more" : ""
            warnings.append("\(notCompared.count) file\(notCompared.count == 1 ? "" : "s") changed during the session with the size unchanged, and "
                + "\(notCompared.count == 1 ? "is" : "are") listed as modified without the contents being compared, which would take too long: \(named)\(more)")
        }
        var report = ChangeReport(session: record.id, project: record.project, snapshotPath: session.snapshotPath, startedAt: record.startedAt, generatedAt: now,
                                  summary: summary, changes: changes, warnings: warnings)
        report.scope = record.scope
        report.excluded = record.excluded
        report.leftOutChanges = leftOut && !excluded.isEmpty ? leftOutChanges : nil
        return report
    }

    private static func makeChange(_ repositories: Set<String>, _ path: String, _ kind: ChangeKind, new: TreeEntryInfo?,
                                   old: TreeEntryInfo?, target: String?, quarantineRemoved: Bool = false) -> Change {
        let type = (new ?? old)!.type
        let flags = RiskRules.flags(for: path, kind: kind, type: type, mode: new?.mode ?? old?.mode,
                                    previousMode: old?.mode, symlinkTarget: target, linkCount: new?.linkCount,
                                    repositories: repositories, quarantineRemoved: quarantineRemoved)
        return Change(path: path, kind: kind, type: type,
                      previousType: kind == .typeChanged ? old?.type : nil,
                      size: new?.size, previousSize: old?.size, symlinkTarget: target,
                      entriesInside: nil, coveredByAncestor: false, flags: flags)
    }

    /// The folders that hold a git repository without being named `.git`: a bare repository, or
    /// one made with `--separate-git-dir`. Recognized the way git recognizes one, by `HEAD` next
    /// to `objects/` and `refs/`; its hooks and configuration run like any other repository's.
    /// Paths are folded (`RiskRules.folded`); the project folder itself is "".
    static func repositories(in entries: [String: TreeEntryInfo]) -> Set<String> {
        var result = Set<String>()
        // Only when a candidate turns up: every folder of the tree, folded.
        var folders: Set<String>?
        for (path, info) in entries where info.type != .directory {
            let components = RelativePath.components(path)
            guard let last = components.last, last.utf8.count == 4, last.lowercased() == "head" else {
                continue
            }
            let folder = RiskRules.folded(components.dropLast().joined(separator: "/"))
            // Inside a `.git` folder the rules apply already.
            guard !RelativePath.components(folder).contains(".git") else {
                continue
            }
            if folders == nil {
                folders = Set(entries.filter { $0.value.type == .directory }.keys.map(RiskRules.folded))
            }
            let prefix = folder.isEmpty ? "" : folder + "/"
            if folders!.contains(prefix + "objects"), folders!.contains(prefix + "refs") {
                result.insert(folder)
            }
        }
        return result
    }

    /// Every entry named `.git` under `root` and every entry inside one, keyed by path relative
    /// to `root`: what a snapshot of the git folders holds of a project.
    static func walkGitFolders(_ root: String, warnings: inout [String]) throws -> [String: TreeEntryInfo] {
        var entries: [String: TreeEntryInfo] = [:]
        let found = try FileSystem.gitEntries(under: root)
        for folder in found.unsearched {
            warnings.append("\(folder) cannot be read, so git folders inside it were not examined")
        }
        let below = EntriesBelow(root)
        for relative in found.found {
            guard let status = below?.status(relative) else {
                // Gone since it was found; anything else (its folder lists its entries but
                // does not let them be examined) is said, since it then looks deleted.
                if errno != ENOENT {
                    warnings.append("\(relative) could not be examined: \(String(cString: strerror(errno)))")
                }
                continue
            }
            guard var entry = entryInfo(status, unreadable: false) else {
                continue
            }
            if entry.type == .directory {
                var inside: [String: TreeEntryInfo] = [:]
                do {
                    // A git folder that cannot be listed or searched is replaced as a whole,
                    // like any unreadable folder; otherwise its entries would look deleted.
                    inside = try walk(root, inside: relative, warnings: &warnings, prefix: relative + "/", rootUnreadable: &entry.unreadable)
                } catch {
                    warnings.append("\(relative) could not be examined: \(error)")
                    entry.unreadable = true
                }
                entries.merge(inside) { first, _ in first }
            }
            entries[relative] = entry
        }
        return entries
    }

    /// One entry as a walk records it; nil for what holds no content (a socket, FIFO or device).
    private static func entryInfo(_ status: stat, unreadable: Bool) -> TreeEntryInfo? {
        let type: EntryType
        switch status.st_mode & S_IFMT {
        case S_IFREG: type = .file
        case S_IFDIR: type = .directory
        case S_IFLNK: type = .symlink
        case S_IFSOCK, S_IFIFO, S_IFCHR, S_IFBLK:
            // Left out of the snapshot (they hold no content), so left out here too: a live
            // socket such as git's fsmonitor must not show up as added, or be moved by undo.
            return nil
        default: type = .other
        }
        return TreeEntryInfo(
            type: type,
            mode: UInt16(status.st_mode & 0o7777),
            size: Int64(status.st_size),
            flags: status.st_flags,
            linkCount: UInt16(truncatingIfNeeded: status.st_nlink),
            changeSeconds: Int64(status.st_ctimespec.tv_sec),
            changeNanoseconds: Int64(status.st_ctimespec.tv_nsec),
            unreadable: unreadable)
    }

    /// Every entry under `root` keyed by path relative to it, with `prefix` before each key.
    /// Symlinks are not followed and the walk does not enter other mounted volumes.
    static func walk(_ root: String, warnings: inout [String], prefix: String = "", excluding: Set<String> = []) throws -> [String: TreeEntryInfo] {
        var rootUnreadable = false
        return try walk(root, warnings: &warnings, prefix: prefix, excluding: excluding, rootUnreadable: &rootUnreadable)
    }

    /// Where the symlink `name` in the open folder `folder` points (AT_FDCWD for a path).
    static func symlinkTarget(at folder: Int32, _ name: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = readlinkat(folder, name, &buffer, buffer.count)
        guard length >= 0 else {
            return nil
        }
        return String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// One entry of a folder a walk reads, as the folder's listing describes it.
    private struct WalkEntry {
        let name: String
        /// nil when the listing does not say (enough): the entry itself is asked then.
        let status: stat?
    }

    /// A folder of a walk whose entries are not all visited yet.
    private struct WalkFrame {
        /// -1 while the walk is below it and it is too deep to be held open (`walkFoldersOpen`).
        var folder: Int32
        let device: dev_t
        let inode: UInt64
        /// Its path below the walk's root; "" for the root.
        let relative: String
        let entries: [WalkEntry]
        var index = 0
    }

    private static let walkFolderFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC

    /// How many folders above the one being read a walk holds open, from its root down. A
    /// deeper one is opened again when the walk is back at it, which costs time and fails when
    /// it was moved meanwhile, so this covers what a project usually has.
    private static let walkFoldersOpen = 16

    /// The same, and sets `rootUnreadable` when the walk's root cannot be listed or does not
    /// let its entries be examined (the walk records no entry for its root). An entry whose
    /// path is in `excluding` is left out, and so is what is in it.
    ///
    /// The walk's root is `root`, or with `inside` the folder at that path below `root`,
    /// which is then reached without following a symlink in `inside`. Every folder is opened
    /// from its open parent by name and never through a symlink, so a folder exchanged for a
    /// symlink while the walk runs is recorded as what it is by then and not entered: the
    /// result never holds an entry from outside the root. The number of folders held open is
    /// limited (`walkFoldersOpen`), so the depth of the tree does not matter.
    ///
    /// An entry whose path is longer than a path may be (PATH_MAX) is not examined, and its
    /// folder is marked as one that could not be read, as when the walk went by full paths:
    /// what the report compares afterwards is reached by path.
    static func walk(_ root: String, inside: String = "", warnings: inout [String], prefix: String, excluding: Set<String> = [], rootUnreadable: inout Bool) throws -> [String: TreeEntryInfo] {
        var entries: [String: TreeEntryInfo] = [:]
        let top: Int32
        if inside.isEmpty {
            top = open(root, walkFolderFlags | O_NOFOLLOW)
        } else {
            let base = open(root, EntriesBelow.folderFlags)
            guard base >= 0 else {
                return entries
            }
            top = openat(base, inside, walkFolderFlags | O_NOFOLLOW_ANY)
            let code = errno
            close(base)
            errno = code
        }
        guard top >= 0 else {
            // A root that is not there, or is no folder, has no entries. One that is there and
            // cannot be opened, whatever the reason, may have some.
            if errno != ENOENT, errno != ENOTDIR, errno != ELOOP {
                rootUnreadable = true
            }
            return entries
        }
        defer { close(top) }
        var info = stat()
        guard fstat(top, &info) == 0 else {
            throw AgentVMError.system(operation: "walk \(root)", code: errno)
        }
        let device = info.st_dev
        let rootLength = root.utf8.count + (inside.isEmpty ? 0 : 1 + inside.utf8.count)
        guard let listed = try? walkEntries(of: top, name: root) else {
            rootUnreadable = true
            return entries
        }
        var frames = [WalkFrame(folder: top, device: device, inode: info.st_ino, relative: "", entries: listed)]
        defer {
            for frame in frames.dropFirst() where frame.folder >= 0 {
                close(frame.folder)
            }
        }

        // The folder holding an entry that cannot be examined is replaced as a whole, like an
        // unreadable one; otherwise its entries would look deleted.
        func markUnreadable(_ frame: WalkFrame) {
            if frame.relative.isEmpty {
                rootUnreadable = true
            } else {
                entries[prefix + frame.relative]?.unreadable = true
            }
        }

        while let last = frames.indices.last {
            guard frames[last].index < frames[last].entries.count else {
                // This folder is done: back to the one it is in.
                let done = frames.removeLast()
                guard !frames.isEmpty else {
                    break
                }
                var from = done.folder
                while let parent = frames.indices.last, frames[parent].folder < 0 {
                    let reopened = reopen(frames[parent], from: from, root: top)
                    if reopened >= 0 {
                        frames[parent].folder = reopened
                        break
                    }
                    // Moved or removed while the walk was below it: what else it holds
                    // cannot be read any more.
                    let lost = frames.removeLast()
                    warnings.append("\(prefix + lost.relative) was moved or removed while it was examined")
                    entries[prefix + lost.relative]?.unreadable = true
                    from = -1
                }
                close(done.folder)
                continue
            }
            let frame = frames[last]
            let name = frame.entries[frame.index].name
            let listed = frame.entries[frame.index].status
            frames[last].index += 1
            let below = frame.relative.isEmpty ? name : frame.relative + "/" + name
            let relative = prefix + below
            if !excluding.isEmpty, excluding.contains(relative) {
                continue
            }
            guard rootLength + 1 + below.utf8.count < Int(PATH_MAX) else {
                warnings.append("\(relative) could not be examined: \(String(cString: strerror(ENAMETOOLONG)))")
                markUnreadable(frame)
                continue
            }
            var status = listed ?? stat()
            if listed == nil, fstatat(frame.folder, name, &status, AT_SYMLINK_NOFOLLOW) != 0 {
                let code = errno
                // Gone since the folder was listed: not an entry any more.
                if code != ENOENT {
                    warnings.append("\(relative) could not be examined: \(String(cString: strerror(code)))")
                    markUnreadable(frame)
                }
                continue
            }
            // A folder on another mounted volume is recorded and not entered.
            guard status.st_mode & S_IFMT == S_IFDIR, status.st_dev == device else {
                if let found = entryInfo(status, unreadable: false) {
                    entries[relative] = found
                }
                continue
            }
            let child = openat(frame.folder, name, walkFolderFlags | O_NOFOLLOW)
            var inside: [WalkEntry]?
            var opened = stat()
            // What was opened is what is listed, whatever sat at the name a moment ago. (fstat
            // on an open folder works even when an ACL on it makes lstat fail.)
            if child >= 0, fstat(child, &opened) == 0 {
                status = opened
                inside = opened.st_dev == device ? try? walkEntries(of: child, name: relative) : []
            }
            entries[relative] = entryInfo(status, unreadable: inside == nil)
            guard let inside, !inside.isEmpty else {
                if child >= 0 {
                    close(child)
                }
                continue
            }
            if last >= walkFoldersOpen {
                close(frames[last].folder)
                frames[last].folder = -1
            }
            frames.append(WalkFrame(folder: child, device: status.st_dev, inode: status.st_ino, relative: below, entries: inside))
        }
        return entries
    }

    /// The entries of the open folder, which must not have been read from yet: with their status
    /// from getattrlistbulk(2), as fts(3) gets it. That is one call for many entries; it says
    /// what an entry was when it was listed, so one removed a moment later is no error; and it
    /// needs no permission from the entry, so one whose ACL denies reading its attributes or its
    /// security (lstat fails on it, and an agent can plant it) is described like any other. It
    /// does need the permission to search the folder: without that, only the names are listed.
    private static func walkEntries(of folder: Int32, name: String) throws -> [WalkEntry] {
        if let entries = entriesWithStatus(of: folder) {
            return entries
        }
        lseek(folder, 0, SEEK_SET)
        return try FileSystem.entries(of: folder, name: name).map { WalkEntry(name: $0.name, status: nil) }
    }

    /// nil when getattrlistbulk does not list the whole folder.
    private static func entriesWithStatus(of folder: Int32) -> [WalkEntry]? {
        var result: [WalkEntry] = []
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(bitPattern: ATTR_CMN_ERROR) | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_CHGTIME)
            | attrgroup_t(ATTR_CMN_ACCESSMASK) | attrgroup_t(ATTR_CMN_FLAGS)
        request.dirattr = attrgroup_t(ATTR_DIR_LINKCOUNT) | attrgroup_t(ATTR_DIR_MOUNTSTATUS) | attrgroup_t(ATTR_DIR_DATALENGTH)
        request.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_DATALENGTH)
        let size = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { buffer.deallocate() }
        while true {
            let count = getattrlistbulk(folder, &request, buffer, size, 0)
            guard count > 0 else {
                return count == 0 ? result : nil
            }
            var record = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                guard let entry = walkEntry(record) else {
                    return nil
                }
                result.append(entry)
                record += Int(record.loadUnaligned(as: UInt32.self))
            }
        }
    }

    /// One record of getattrlistbulk: its length, which attributes were returned, then those
    /// attributes in the order of their bits (but the error first), each 4-byte aligned. nil
    /// when it does not even name its entry.
    private static func walkEntry(_ record: UnsafeRawPointer) -> WalkEntry? {
        var field = record + MemoryLayout<UInt32>.size
        func take<Value>(_ type: Value.Type) -> Value {
            defer { field += MemoryLayout<Value>.size }
            return field.loadUnaligned(as: type)
        }
        let returned = take(attribute_set_t.self)
        func has(_ attribute: Int32) -> Bool {
            return returned.commonattr & attrgroup_t(bitPattern: attribute) != 0
        }
        let failed = has(ATTR_CMN_ERROR) && take(UInt32.self) != 0
        guard has(ATTR_CMN_NAME) else {
            return nil
        }
        let nameField = field
        let name = String(cString: (nameField + Int(take(attrreference_t.self).attr_dataoffset)).assumingMemoryBound(to: CChar.self))
        guard !failed, has(ATTR_CMN_DEVID), has(ATTR_CMN_OBJTYPE), has(ATTR_CMN_CHGTIME), has(ATTR_CMN_ACCESSMASK), has(ATTR_CMN_FLAGS) else {
            return WalkEntry(name: name, status: nil)
        }
        var info = stat()
        info.st_dev = take(dev_t.self)
        let type: mode_t
        switch take(UInt32.self) {
        case UInt32(VREG.rawValue): type = S_IFREG
        case UInt32(VDIR.rawValue): type = S_IFDIR
        case UInt32(VLNK.rawValue): type = S_IFLNK
        case UInt32(VSOCK.rawValue): type = S_IFSOCK
        case UInt32(VFIFO.rawValue): type = S_IFIFO
        case UInt32(VCHR.rawValue): type = S_IFCHR
        case UInt32(VBLK.rawValue): type = S_IFBLK
        default: return WalkEntry(name: name, status: nil)
        }
        info.st_ctimespec = take(timespec.self)
        info.st_mode = type | mode_t(truncatingIfNeeded: take(UInt32.self) & 0o7777)
        info.st_flags = take(UInt32.self)
        if type == S_IFDIR {
            let wanted = attrgroup_t(ATTR_DIR_LINKCOUNT) | attrgroup_t(ATTR_DIR_MOUNTSTATUS) | attrgroup_t(ATTR_DIR_DATALENGTH)
            guard returned.dirattr & wanted == wanted else {
                return WalkEntry(name: name, status: nil)
            }
            info.st_nlink = nlink_t(truncatingIfNeeded: take(UInt32.self))
            // The listing describes the folder under a mounted volume, not the volume.
            guard take(UInt32.self) & UInt32(DIR_MNTSTATUS_MNTPOINT) == 0 else {
                return WalkEntry(name: name, status: nil)
            }
            info.st_size = take(off_t.self)
        } else {
            let wanted = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_DATALENGTH)
            guard returned.fileattr & wanted == wanted else {
                return WalkEntry(name: name, status: nil)
            }
            info.st_nlink = nlink_t(truncatingIfNeeded: take(UInt32.self))
            info.st_size = take(off_t.self)
        }
        return WalkEntry(name: name, status: info)
    }

    /// Opens the folder of `frame` again after the walk of a folder in it: through ".." of
    /// that folder (`from`, or -1 when there is none), or failing that by its path below the
    /// walk's root with no symlink followed. Either way it must be the same folder as before:
    /// the tree may have been rearranged meanwhile, and the walk must not go on somewhere
    /// else. -1 when it cannot be had.
    private static func reopen(_ frame: WalkFrame, from: Int32, root: Int32) -> Int32 {
        var info = stat()
        if from >= 0 {
            let above = openat(from, "..", walkFolderFlags)
            if above >= 0 {
                if fstat(above, &info) == 0, info.st_dev == frame.device, info.st_ino == frame.inode {
                    return above
                }
                close(above)
            }
        }
        let again = openat(root, frame.relative, walkFolderFlags | O_NOFOLLOW_ANY)
        if again >= 0 {
            if fstat(again, &info) == 0, info.st_dev == frame.device, info.st_ino == frame.inode {
                return again
            }
            close(again)
        }
        return -1
    }

    /// Byte-for-byte comparison of the snapshot's regular file at the path `first` with the
    /// project's at `relative`, without following symlinks.
    static func sameContents(_ first: String, _ project: EntriesBelow, _ relative: String) throws -> Bool {
        return try compareContents(first, project, relative) == .same
    }

    enum ContentComparison: Equatable {
        case same
        case different
        /// The limit was reached before a difference was found: not known.
        case notCompared
    }

    /// `sameContents` within limits: at most `maxBytes` read from each file, and nothing
    /// read past `deadline`. In a file of `skipHolesFrom` bytes or more, parts that are holes
    /// in both files hold zeros in both and are skipped without reading (lseek(2) SEEK_DATA),
    /// so a sparse file costs what its data takes, not its size. A smaller file is read
    /// whole, and so is any file for which what was skipped does not add up.
    static func compareContents(_ first: String, _ project: EntriesBelow, _ relative: String,
                                maxBytes: Int64 = .max, deadline: ContinuousClock.Instant? = nil,
                                skipHolesFrom: Int64 = ChangeScanner.largeFile) throws -> ContentComparison {
        let a = open(first, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard a >= 0 else {
            // The snapshot keeps a file nobody can read as it was, unreadable.
            if errno == EACCES {
                return .different
            }
            throw AgentVMError.system(operation: "open \(first)", code: errno)
        }
        defer { close(a) }
        // O_NONBLOCK: an agent still running could swap the file for a FIFO, whose open blocks.
        let b = project.open(relative, O_RDONLY | O_NONBLOCK)
        guard b >= 0 else {
            // An unreadable file cannot be shown to be unchanged.
            return .different
        }
        defer { close(b) }
        var info = stat()
        guard fstat(b, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return .different
        }
        var snapshotInfo = stat()
        // The sizes as they are now: the project's file may have changed since the walk.
        guard fstat(a, &snapshotInfo) == 0, snapshotInfo.st_size == info.st_size else {
            return .different
        }
        let size = info.st_size
        // The data of a compressed file is not where lseek looks, which calls the whole file a
        // hole; one whose contents are elsewhere (in iCloud) is read throughout too.
        let elsewhere = UInt32(UF_COMPRESSED) | UInt32(SF_DATALESS)
        var mayHaveHoles = size >= skipHolesFrom && (info.st_flags | snapshotInfo.st_flags) & elsewhere == 0
        // What the two files take on disk. Skipping holes must still have read at least that
        // much (short of the last, partly used piece): less, and the file system's account
        // of the holes is not one to rely on for this file.
        let allocated = max(Int64(info.st_blocks), Int64(snapshotInfo.st_blocks)) * 512

        let chunk = 1 << 20
        let bufferA = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        let bufferB = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer {
            bufferA.deallocate()
            bufferB.deallocate()
        }
        var position: off_t = 0
        var compared: Int64 = 0
        while true {
            if position >= size {
                if mayHaveHoles && compared + Int64(chunk) < min(allocated, Int64(size)) {
                    // Again from the start, reading everything.
                    mayHaveHoles = false
                    position = 0
                    compared = 0
                    continue
                }
                break
            }
            if mayHaveHoles {
                position = min(nextData(a, from: position, size: size), nextData(b, from: position, size: size))
                if position >= size {
                    continue
                }
            }
            if compared >= maxBytes {
                return .notCompared
            }
            if let deadline, ContinuousClock.now >= deadline {
                return .notCompared
            }
            let want = Int(min(Int64(chunk), size - position))
            // Fewer bytes than the size promised: a file that changed under the comparison.
            guard readFully(a, bufferA, want, at: position) == want, readFully(b, bufferB, want, at: position) == want,
                  memcmp(bufferA, bufferB, want) == 0 else {
                return .different
            }
            position += off_t(want)
            compared += Int64(want)
        }
        // One that shrank meanwhile looks like a hole from its new end on, and what was
        // added to one that grew was not read.
        guard fstat(b, &info) == 0, info.st_size == size else {
            return .different
        }
        return .same
    }

    /// Where the file's next data is, at or after `position`; `size` when the rest is a hole.
    /// A file system that cannot say counts as data throughout.
    private static func nextData(_ descriptor: Int32, from position: off_t, size: off_t) -> off_t {
        let found = lseek(descriptor, position, SEEK_DATA)
        if found >= 0 {
            return min(max(found, position), size)
        }
        return errno == ENXIO ? size : position
    }

    /// The extended attribute macOS puts on what a browser, a mail program or AirDrop saved,
    /// and on what an archive of such a file unpacks to. Gatekeeper checks a program that has
    /// it when the program is first opened, and one without it not at all.
    static let quarantineAttribute = "com.apple.quarantine"

    /// True when the snapshot's file or folder has the quarantine attribute and the project's
    /// does not have the same one: taken off, or rewritten (its value also says whether the
    /// user already agreed to open the item). Also when the project's cannot be read: nothing
    /// is shown to be unchanged then. An entry that had none is not asked about; a new file
    /// without one is what the "executable" flag is about.
    static func quarantineRemoved(_ snapshot: String, _ project: EntriesBelow?, _ relative: String, isFolder: Bool) -> Bool {
        let kept = quarantine(at: snapshot)
        guard case .value = kept else {
            // None in the snapshot, or one that cannot be read there: nothing to compare with.
            return false
        }
        guard let project else {
            return true
        }
        return project.attribute(relative, quarantineAttribute, isFolder: isFolder) != kept
    }

    /// The quarantine attribute of the entry at `path` itself (a symlink is not followed).
    static func quarantine(at path: String) -> AttributeValue {
        return attribute { buffer, size in getxattr(path, quarantineAttribute, buffer, size, 0, XATTR_NOFOLLOW) }
    }

    /// One extended attribute of one entry, as far as it can be told.
    enum AttributeValue: Equatable {
        case value([UInt8])
        /// The entry has no attribute by that name.
        case none
        /// It cannot be read, or is longer than 4096 bytes (the quarantine attribute is
        /// under 100).
        case unreadable
    }

    /// What `fetch` (getxattr or fgetxattr for one attribute, into a buffer of the size
    /// given) returned.
    static func attribute(_ fetch: (UnsafeMutableRawPointer, Int) -> Int) -> AttributeValue {
        var value = [UInt8](repeating: 0, count: 4096)
        let length = value.withUnsafeMutableBytes { fetch($0.baseAddress!, $0.count) }
        if length < 0 {
            return errno == ENOATTR ? .none : .unreadable
        }
        return .value(Array(value.prefix(length)))
    }

    /// True when both regular files are clones sharing the same data (the same APFS clone id):
    /// then their contents are equal without reading them. Writing to either clone gives it a
    /// new clone id.
    static func sameClone(_ first: String, _ project: EntriesBelow, _ relative: String) -> Bool {
        let snapshot = cloneID { request, buffer, size in
            getattrlist(first, request, buffer, size, UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED))
        }
        guard let a = snapshot, let b = project.cloneID(relative) else {
            return false
        }
        return a == b
    }

    /// The clone id that `fetch` (getattrlist or getattrlistat on one file) returns.
    static func cloneID(_ fetch: (UnsafeMutableRawPointer, UnsafeMutableRawPointer, Int) -> Int32) -> UInt64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID)
        // u_int32_t length, attribute_set_t returned (5 x u_int32_t), then the u_int64_t clone id.
        var buffer = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        let status = withUnsafeMutableBytes(of: &buffer) { raw in
            withUnsafeMutablePointer(to: &request) { fetch(UnsafeMutableRawPointer($0), raw.baseAddress!, raw.count) }
        }
        guard status == 0 else {
            return nil
        }
        return withUnsafeBytes(of: &buffer) { raw -> UInt64? in
            let returnedExtended = raw.loadUnaligned(fromByteOffset: 4 + 16, as: UInt32.self)
            guard returnedExtended & UInt32(ATTR_CMNEXT_CLONEID) != 0 else {
                return nil
            }
            return raw.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
        }
    }

    /// Reads up to `count` bytes at `position`, retrying short reads; returns the byte count
    /// (less than `count` only at the end of the file), or -1 on error.
    private static func readFully(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, at position: off_t) -> Int {
        var total = 0
        while total < count {
            let got = pread(descriptor, buffer + total, count - total, position + off_t(total))
            if got < 0 {
                if errno == EINTR {
                    continue
                }
                return -1
            }
            if got == 0 {
                break
            }
            total += got
        }
        return total
    }
}
