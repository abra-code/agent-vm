// Sources/agent-vm/SessionCommand.swift
//
// `agent-vm session ...`: Live-mode sessions. A session snapshots a project folder before an
// agent works on it, reports what the agent changed (flagging what would run later on the
// host), and can undo the run.

import AgentVMKit
import ArgumentParser
import Foundation

struct SessionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "session",
        abstract: "Snapshot a project before an agent works on it, and undo the run.",
        discussion: """
            A session takes an instant copy-on-write snapshot of the project folder (an APFS \
            clone of every file). The agent then edits the real folder; `report` lists what \
            changed and flags files that run code later on this Mac; `undo` puts back what \
            changed and keeps what the agent left behind for recovery.
            `start --git-only` snapshots only the git folders (every .git under the project): \
            seconds for a huge tree, with a report and an undo of those folders alone.
            State lives in $AGENT_VM_HOME (default ~/Library/Application Support/agent-vm); the \
            project must be on the same APFS volume.
            """,
        subcommands: [Start.self, List.self, Usage.self, Scan.self, Exclusions.self, Report.self, End.self, Undo.self, Discard.self]
    )

    struct Start: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Snapshot a project and start a session.")

        @Option(name: .long, help: "The project folder the agent will work on.")
        var project: String

        @Flag(name: .customLong("git-only"), help: "Snapshot only the git folders (every .git under the project). Fast for a huge tree; working files are then neither reported nor undone.")
        var gitOnly = false

        @Option(name: .long, help: "Leave this path (relative to the project) out of the snapshot too, this time (repeatable). Undo cannot restore what is left out.")
        var exclude: [String] = []

        @Flag(name: .customLong("no-exclusions"), help: "Do not leave out the project's saved exclusions (`session exclusions`) this time.")
        var noExclusions = false

        func validate() throws {
            guard !(gitOnly && (!exclude.isEmpty || noExclusions)) else {
                throw ValidationError("--git-only leaves nothing out: use --exclude and --no-exclusions without it")
            }
        }

        @OptionGroup var options: StoreOptions

        func run() throws {
            let clock = ContinuousClock()
            let began = clock.now
            // With --json nothing but the answer is written; a program has its own way to wait.
            var pacer = ProgressPacer()
            let json = options.json
            let session = try options.store.start(project: project, scope: gitOnly ? .gitFolders : nil, savedExclusions: !noExclusions, excluding: exclude, progress: { met in
                if !json && pacer.isDue() {
                    Stderr.write("still copying: \(met) files and folders so far\n")
                }
            }, warn: { Stderr.write("warning: \($0)\n") })
            let elapsed = clock.now - began
            if options.json {
                try Output.json(SessionOutput(session))
                return
            }
            print("Started session \(session.id) for \(session.record.project)")
            print("  snapshot: \(session.snapshotPath) (\(elapsed.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow))))")
            if session.record.scope == .gitFolders {
                print("  the git folders only: what changes in them is reported and can be undone, working files are not covered")
                if let count = session.record.unsearchedCount {
                    print("  \(count) folder\(count == 1 ? "" : "s") could not be read and \(count == 1 ? "was" : "were") not searched for git folders: \((session.record.unsearched ?? []).joined(separator: ", "))\(count > (session.record.unsearched ?? []).count ? ", ..." : "")")
                }
                print("  put the git folders back with: agent-vm session undo \(session.id)")
            } else {
                if let excluded = session.record.excluded {
                    print("  left out of the snapshot: \(excluded.map { Printable.line($0) }.joined(separator: ", ")); undo will not restore them")
                }
                print("  undo everything with: agent-vm session undo \(session.id)")
            }
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List sessions, oldest first.")

        @OptionGroup var options: StoreOptions

        func run() throws {
            let (sessions, problems) = try options.store.listWithProblems()
            for problem in problems {
                Stderr.write("warning: \(problem)\n")
            }
            if options.json {
                let usage = SessionUsage.cached(options.store)
                try Output.json(sessions.map { SessionOutput($0, usage: usage) })
                return
            }
            if sessions.isEmpty {
                print("No sessions.")
                return
            }
            for session in sessions {
                let record = session.record
                let state = record.state.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)
                print("\(record.id)  \(state)  \(Output.time(record.startedAt))  \(record.project)")
            }
        }
    }

    struct Usage: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Measure what sessions take on disk, and what discarding them frees.",
            discussion: """
                A snapshot is a copy-on-write clone of the project: it costs nothing until the \
                project's copy of a file changes or goes, and then the old data stays with the \
                snapshot, often with several snapshots at once. So `du` overstates what sessions \
                take, and a figure per session misleads: sessions taken from one state of a \
                project each hold nothing of their own and, together, all the project has since \
                deleted or rewritten. This measures, for each set of sessions, the data held by \
                exactly those sessions and not by the project, and from it each project's figure \
                (all its ended and undone sessions), each session's own (it alone) and the total.

                The figures are what discarding frees once macOS has removed its local Time \
                Machine snapshots, which keep deleted data for up to a day (sooner when space \
                runs short). A copy of a file under another name (a file renamed in the project, \
                a `cp -c` copy) is not seen and makes a figure too high. It takes about a second \
                per 100,000 files in the snapshots, longer on a Mac with local snapshots.

                The result is kept in the store: `session list --json` gives each session's \
                figures from it (`usage`), and a discard updates it. With --json: `measuredAt`, \
                `sessions` (each with `bytes` on disk and `ownBytes`), `held` (each set of \
                sessions with the bytes only they hold: discarding a selection frees the sum of \
                the entries whose sessions are all selected), `projects` (with `freedBytes`), \
                `totals` and `notes`.
                """)

        @OptionGroup var options: StoreOptions

        func run() throws {
            // With --json nothing but the answer is written, as for `session start`.
            var pacer = ProgressPacer()
            let json = options.json
            let usage = try SessionUsage.measureAndKeep(options.store) { met in
                if !json && pacer.isDue() {
                    Stderr.write("still measuring: \(met) files so far\n")
                }
            }
            if json {
                try Output.json(usage)
                return
            }
            for line in Self.lines(usage) {
                print(line)
            }
        }

        static func size(_ bytes: Int64) -> String {
            return StoreCommand.Logs.size(bytes)
        }

        /// The measurement for a person: the total, then each project, largest first, with its
        /// sessions oldest first.
        static func lines(_ usage: SessionUsage) -> [String] {
            guard !usage.sessions.isEmpty else {
                return ["No sessions to measure (discarded ones keep only their records)."] + usage.notes.map { "  note: \(Printable.line($0))" }
            }
            let totals = usage.totals
            var lines = ["Sessions: \(totals.sessions), \(size(totals.bytes)) on disk as du counts it (data they share counted once for each); about \(size(totals.freedIfAllDiscardedBytes)) freed if every ended and undone one is discarded"]
            for project in usage.projects {
                let entries = usage.sessions.filter { $0.project == project.project }
                var line = "  \(Printable.line(project.project)): about \(size(project.freedBytes)) freed if its \(project.sessions.count) ended and undone session\(project.sessions.count == 1 ? " is" : "s are") discarded"
                if project.sessions.isEmpty {
                    line = "  \(Printable.line(project.project)): no ended or undone sessions to discard (\(project.active) active)"
                } else if project.active > 0 {
                    line += " (\(project.active) active, not counted)"
                }
                lines.append(line)
                for entry in entries {
                    var row = "    \(entry.id)  \(entry.state.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0))  \(size(entry.ownBytes)) its own"
                    let shared = usage.held.filter { $0.sessions.count > 1 && $0.sessions.contains(entry.id) }
                    let bytes = shared.reduce(0) { $0 + $1.bytes }
                    if bytes > 0 {
                        let others = Set(shared.flatMap(\.sessions)).subtracting([entry.id]).count
                        row += ", \(size(bytes)) shared with \(others) other session\(others == 1 ? "" : "s")"
                    }
                    row += " (\(size(entry.bytes)) on disk)"
                    lines.append(row)
                }
            }
            for note in usage.notes {
                lines.append("  note: \(Printable.line(note))")
            }
            lines.append("Measured \(Output.time(usage.measuredAt)); figures count what is freed once macOS has removed its local Time Machine snapshots.")
            lines.append("Discard with: agent-vm session discard <id>, or --older-than DAYS")
            return lines
        }
    }

    struct Scan: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List what a project holds that a session's snapshot could leave out.",
            discussion: """
                A snapshot clones the whole project, build output included, and build output is \
                what changes and goes most: it is what makes old snapshots hold the most. This \
                lists the folders that look like build output (.build, build, DerivedData, \
                node_modules, target, dist, out, .gradle, __pycache__, .venv, Pods, .swiftpm), \
                with their size and why, and marks as suggested those that are plainly \
                rebuildable: named so and with the file that makes them beside them \
                (Package.swift, Cargo.toml, package.json...) or ignored by a .gitignore. It also \
                lists, never suggested, folders git ignores of 1 GB or more and any folder of \
                5 GB or more near the top of the project: they may hold work that exists \
                nowhere else. The .gitignore files are read here; git is never run. Nothing is \
                changed. With --json: `project`, `candidates` (`path`, `bytes`, `files`, `kind`: \
                build, ignored or large, `reasons`, `suggested`, `inside`, `excluded`), `excluded` (the saved exclusions, `session exclusions`) and `notes`.
                """)

        @Option(name: .long, help: "The project folder.")
        var project: String

        @OptionGroup var options: StoreOptions

        func run() throws {
            let path = try options.store.validatedProject(project)
            var scan = SessionScan.scan(path)
            do {
                scan.mark(excluded: try options.store.exclusions().paths(for: path))
            } catch {
                scan.notes.append("what is left out already is not known: \(error)")
            }
            if options.json {
                try Output.json(scan)
                return
            }
            if scan.candidates.isEmpty {
                print("Nothing in \(Printable.line(path)) looks like build output, and no folder is large.")
            } else {
                print("In \(Printable.line(path)):")
                for candidate in scan.candidates {
                    let mark = candidate.excluded ? "left out " : candidate.suggested ? "suggested" : "         "
                    print("  \(mark)  \(Printable.line(candidate.path))  \(StoreCommand.Logs.size(candidate.bytes)), \(candidate.files) file\(candidate.files == 1 ? "" : "s")  (\(candidate.reasons.joined(separator: "; ")))\(candidate.inside.map { ", inside \(Printable.line($0))" } ?? "")")
                }
            }
            for note in scan.notes {
                print("  note: \(Printable.line(note))")
            }
        }
    }

    struct Exclusions: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show or change what a project's sessions leave out of their snapshots.",
            discussion: """
                The paths are relative to the project, as `session scan` lists them, and are \
                kept in agent-vm's store, not in the project. `session start` leaves them out \
                of the snapshot, so a session's undo can never restore them: give only what can \
                be made again, such as build output. Refused: absolute paths, . and .., the \
                project itself, and .git or anything in a git folder. A path need not exist yet. \
                Without a change, shows the list; without --project, every project's. With \
                --json: `project`, `paths` and `changedAt` (absent when the list is empty), or \
                `projects` with one of those for each project.
                """)

        @Option(name: .long, help: "The project folder.")
        var project: String?

        @Option(name: .long, help: "Replace the list with these paths (repeatable).")
        var set: [String] = []

        @Option(name: .long, help: "Add a path to the list (repeatable).")
        var add: [String] = []

        @Option(name: .long, help: "Take a path off the list (repeatable).")
        var remove: [String] = []

        @Flag(name: .long, help: "Empty the list.")
        var clear = false

        @OptionGroup var options: StoreOptions

        struct Listed: Encodable {
            var project: String
            var paths: [String]
            var changedAt: Date?
        }

        struct All: Encodable {
            var projects: [Listed]
        }

        func validate() throws {
            let replacing = !set.isEmpty || clear
            guard !(replacing && (!add.isEmpty || !remove.isEmpty)), !(clear && !set.isEmpty) else {
                throw ValidationError("--set and --clear replace the whole list: use them alone, not with --add or --remove, nor with each other")
            }
            guard project != nil || (!replacing && add.isEmpty && remove.isEmpty) else {
                throw ValidationError("a change needs --project")
            }
        }

        func run() throws {
            let store = options.store
            guard let project else {
                let all = try store.exclusions()
                let listed = all.projects.keys.sorted().map { Listed(project: $0, paths: all.projects[$0]!.paths, changedAt: all.projects[$0]!.changedAt) }
                if options.json {
                    try Output.json(All(projects: listed))
                } else if listed.isEmpty {
                    print("No project leaves anything out of its snapshots.")
                } else {
                    for entry in listed {
                        print("\(Printable.line(entry.project)): \(entry.paths.map { Printable.line($0) }.joined(separator: ", "))")
                    }
                }
                return
            }
            let path = try store.validatedProject(project)
            let changing = clear || !set.isEmpty || !add.isEmpty || !remove.isEmpty
            if changing {
                try store.changeExclusions(for: path) { current in
                    if clear {
                        return []
                    }
                    if !set.isEmpty {
                        return set
                    }
                    let removed = Set(try remove.map(SessionExclusions.normalized))
                    return current.filter { !removed.contains($0) } + add
                }
            }
            let all = try store.exclusions()
            let listed = Listed(project: path, paths: all.paths(for: path), changedAt: all.projects[path]?.changedAt)
            if options.json {
                try Output.json(listed)
            } else if listed.paths.isEmpty {
                print("Nothing is left out of the snapshots of \(Printable.line(path)).")
            } else {
                print("Left out of the snapshots of \(Printable.line(path)), so undo cannot restore them:")
                for entry in listed.paths {
                    print("  \(Printable.line(entry))")
                }
            }
        }
    }

    struct End: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Mark a session as ended. The snapshot is kept for undo.")

        @Argument(help: "The session id.")
        var id: String

        @OptionGroup var options: StoreOptions

        func run() throws {
            let session = try options.store.end(id: id)
            if options.json {
                try Output.json(SessionOutput(session))
                return
            }
            print("Ended session \(session.id). Undo is still available: agent-vm session undo \(session.id)")
        }
    }

    struct Report: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show what changed in the project since the session started.",
            discussion: """
                Flags mark changes that run code later on this Mac (git hooks and config, agent \
                configuration such as .mcp.json or AGENTS.md, build scripts, package manifests, \
                editor tasks, executables, symlinks leaving the project). They are a review aid, \
                not a security boundary.

                A discarded session, whose snapshot is gone, prints the report saved when it \
                ended (or when it was undone or discarded without having ended), marked as \
                saved: what the run had changed, not what differs now.

                After the changes come the programs agent-vm started for the project while \
                the session was active (`exec --project`, `box shell --project`, avm), and the \
                network of the boxes they ran in over the session's time, by host, the host \
                most was sent to first. The network is the box's: what else ran in the same \
                box meanwhile is counted too. With --json: boxes, programs, network and \
                activityNotes beside the report's keys. A session whose snapshot left paths out (`session exclusions`) lists, after the changes and under `leftOutChanges`, what changed in them during the session and carries a medium or high flag, judged as if the agent added it, since none of it can be undone.
                """)

        @Argument(help: "The session id.")
        var id: String

        @Option(name: .long, help: "Exit with status 2 if any change is flagged at this severity or above (high or medium), in what the snapshot left out too.")
        var failOn: RiskFlag.Severity?

        @OptionGroup var options: StoreOptions

        /// The change report with the session's programs and network as more keys.
        struct Full: Encodable {
            var report: ChangeReport
            var activity: SessionActivity

            enum Keys: String, CodingKey {
                case boxes, programs, network, activityNotes
            }

            func encode(to encoder: Encoder) throws {
                try report.encode(to: encoder)
                var more = encoder.container(keyedBy: Keys.self)
                try more.encode(activity.boxes, forKey: .boxes)
                try more.encode(activity.programs, forKey: .programs)
                try more.encode(activity.network, forKey: .network)
                try more.encode(activity.notes, forKey: .activityNotes)
            }
        }

        func run() throws {
            let report = try options.store.report(id: id)
            let activity = SessionActivity.of(try options.store.session(id: id), root: options.store.root)
            if options.json {
                try Output.json(Full(report: report, activity: activity))
            } else {
                Output.printReport(report)
                Output.printActivity(activity)
            }
            if let failOn, (report.changes + (report.leftOutChanges ?? [])).contains(where: { ($0.highestSeverity ?? .info) >= failOn }) {
                throw ExitCode(2)
            }
        }
    }

    struct Undo: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Restore the project to its state when the session started.",
            discussion: """
                Stop the agent first. By default only what changed is put back, so editors and \
                shells with the project open stay attached; the agent's versions are moved into \
                the session folder, never deleted. --path restores only the entries given (as \
                `session report` lists them, or absolute inside the project) and what is under \
                them; the rest stays undoable. --whole-tree instead swaps the whole folder with a \
                copy of the snapshot in one atomic step (programs with the project open then keep \
                seeing the replaced copy until they reopen it).

                A session started with --git-only puts back the git folders alone; working \
                files stay as the agent left them (git can then restore tracked files from \
                the last commit), and --whole-tree is refused.

                What the snapshot left out (`session exclusions`, `session start --exclude`) is \
                not restored: it stays as the agent left it, --path inside it is refused, and \
                so is --whole-tree, which would take it out of the project.

                A running box that still shares the project has it taken away first, when no \
                program runs on it there. While one does, the undo is refused: what the box \
                changes afterwards would not be put back. --force undoes regardless and says \
                which box still has the folder. --whole-tree is refused while any box shares \
                the project, read only too, forced or not: the swap would pull the folder from \
                under the box's programs. A running box that does not answer stops the undo \
                too, unless --force.
                """)

        @Argument(help: "The session id.")
        var id: String

        @Option(name: .long, help: "Restore only this changed entry and what is under it (repeatable).")
        var path: [String] = []

        @Flag(name: .long, help: "Swap the whole project folder instead of restoring changed files.")
        var wholeTree = false

        @Flag(name: .long, help: "Undo although a running box still shares the project for writing.")
        var force = false

        @OptionGroup var options: StoreOptions

        func validate() throws {
            if wholeTree && !path.isEmpty {
                throw ValidationError("--path and --whole-tree cannot be combined: a whole-tree undo restores everything")
            }
        }

        func run() throws {
            try releaseFromBoxes()
            let outcome = try options.store.undo(id: id, mode: wholeTree ? .wholeTree : .changedFiles, paths: path.isEmpty ? nil : path)
            let session = outcome.session
            if options.json {
                try Output.json(UndoJSON(session: SessionOutput(session), restore: outcome.restore))
            } else if !path.isEmpty, outcome.isComplete {
                for line in Self.selectionLines(outcome) {
                    print(line)
                }
            } else {
                for line in Self.lines(outcome) {
                    print(line)
                }
            }
            if !outcome.isComplete {
                throw ExitCode(1)
            }
        }

        /// Takes the session's project away from the running boxes that share it with no
        /// program on it, and refuses the undo while a box still has it (ProjectHolders).
        /// A session that cannot be undone anyway is left to `undo`, which says why.
        private func releaseFromBoxes() throws {
            guard let session = try? options.store.session(id: id), session.record.state == .active || session.record.state == .ended else {
                return
            }
            // Nor is a folder taken away for a swap that `undo` refuses for this kind of session.
            if wholeTree, session.record.scope != nil || session.record.excluded?.isEmpty == false {
                return
            }
            let project = session.record.project
            let boxes = try options.boxStore.list().boxes
            let unreadable = ProjectHolders.unreadable(in: options.boxStore, listed: boxes)
            let quoted: (String) -> String = { Printable.line($0, limit: 1024) }
            // Asked first, taken second: an undo that is refused has taken no folder away.
            let asked = ProjectHolders.release(project, from: boxes, readOnlyToo: wholeTree, take: false) + unreadable
            if let refusal = ProjectHolders.refusal(asked, wholeTree: wholeTree, forced: force, quoted: quoted) {
                throw AgentVMError.supervisorRefused("session \(id) is not undone: \(refusal)")
            }
            let holders = ProjectHolders.release(project, from: boxes, readOnlyToo: wholeTree, waiting: { box, folder in
                Stderr.write("Waiting for box \(box) to give up \(Printable.line(folder, limit: 1024)); it can take up to \(ControlClient.shareTimeout / 60) minutes\n")
            }, taken: { box, folder in
                Stderr.write("Took \(quoted(folder)) away from box \(box), where no program ran on it\n")
            }) + unreadable
            // A program started meanwhile, or a box that would not give the folder up.
            if let refusal = ProjectHolders.refusal(holders, wholeTree: wholeTree, forced: force, quoted: quoted) {
                throw AgentVMError.supervisorRefused("session \(id) is not undone: \(refusal)")
            }
            for holder in holders {
                Stderr.write("warning: \(holder.described(quoted: quoted)); what it changes from now on is not put back\n")
            }
        }

        /// What a complete undo of chosen entries did, for a person (connect prints the same).
        static func selectionLines(_ outcome: SessionStore.UndoOutcome) -> [String] {
            let session = outcome.session
            let count = outcome.restore?.restored.count ?? 0
            var lines = ["Restored \(count) changed \(count == 1 ? "entry" : "entries") of \(subject(session)) to \(count == 1 ? "its" : "their") state at \(Output.time(session.record.startedAt))."]
            if let replaced = session.replacedTreePath {
                lines.append("  what the agent left there is kept at: \(replaced)")
            }
            if session.record.state == .undone {
                lines.append("  nothing else changed; delete the snapshot and kept files with: agent-vm session discard \(session.id)")
            } else {
                lines.append("  the rest of the session can still be undone: agent-vm session undo \(session.id)")
            }
            return lines
        }

        /// What an undo of the whole session did, for a person (connect prints the same).
        static func lines(_ outcome: SessionStore.UndoOutcome) -> [String] {
            let session = outcome.session
            var lines: [String] = []
            if outcome.isComplete {
                lines.append("Restored \(subject(session)) to \(session.record.scope == nil ? "its" : "their") state at \(Output.time(session.record.startedAt)).")
                if session.record.scope != nil {
                    lines.append("  working files are as the agent left them: the snapshot held the git folders only")
                }
                if let excluded = session.record.excluded {
                    lines.append("  left out of the snapshot, so not restored: \(excluded.map { Printable.line($0) }.joined(separator: ", "))")
                }
                if let restore = outcome.restore {
                    lines.append("  \(restore.restored.count) changed entries put back")
                } else {
                    lines.append("  editors or shells with the project open should reopen it")
                }
                if let replaced = session.replacedTreePath {
                    lines.append("  what the agent left is kept at: \(replaced)")
                }
                lines.append("  delete the snapshot and kept files with: agent-vm session discard \(session.id)")
            } else if let restore = outcome.restore {
                lines.append("Could not restore everything in \(session.record.project):")
                for (path, reason) in restore.failed.sorted(by: { $0.key < $1.key }) {
                    lines.append("  \(Printable.line(path)): \(Printable.line(reason))")
                }
                lines.append("  \(restore.remaining) changes remain; the session can still be undone.")
                if session.record.scope == nil && session.record.excluded == nil {
                    lines.append("  Retry, or swap the whole folder: agent-vm session undo \(session.id) --whole-tree")
                } else {
                    lines.append("  Retry with: agent-vm session undo \(session.id)")
                }
            }
            return lines
        }

        /// What an undo of the session puts back, in words.
        static func subject(_ session: Session) -> String {
            return session.record.scope == nil ? session.record.project : "the git folders of \(session.record.project)"
        }

        struct UndoJSON: Encodable {
            let session: SessionOutput
            let restore: RestoreResult?
        }
    }

    struct Discard: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete sessions' snapshots and replaced trees. Undo is no longer possible.",
            discussion: """
                Several ids discard those sessions in one call: every id is checked first (it must \
                name a session that is not discarded yet), and if one is refused nothing is \
                discarded. One id prints that session (an object with --json); several print each \
                one discarded (an array with --json); an id given twice counts once.

                --older-than DAYS discards every ended or undone session that ended at least that \
                many days ago (fractions allowed; 0 means all of them). Active sessions are never \
                discarded by age. --expired does the same for the days the store is set to \
                (`store sessions --discard-after DAYS`), an undone session counting from its \
                undo when that came later, and nothing when the store is set to none.

                `session usage` says what discarding frees; a discard keeps its figures right.
                """)

        @Argument(help: "The session ids.")
        var ids: [String] = []

        @Option(name: .customLong("older-than"), help: ArgumentHelp("Discard every ended or undone session this old or older, instead of the ids given.", valueName: "days"))
        var olderThan: Double?

        @Flag(name: .long, help: "Discard the sessions that expired by the store's setting (`store sessions --discard-after`).")
        var expired = false

        @OptionGroup var options: StoreOptions

        func validate() throws {
            guard [!ids.isEmpty, olderThan != nil, expired].filter({ $0 }).count == 1 else {
                throw ValidationError("give either session ids, --older-than DAYS or --expired")
            }
            if let olderThan, !(olderThan.isFinite && olderThan >= 0) {
                throw ValidationError("--older-than takes a number of days, 0 or more")
            }
        }

        func run() throws {
            // An id given twice counts once, also for the shape of the output.
            var unique: [String] = []
            for id in ids where !unique.contains(id) {
                unique.append(id)
            }
            if expired {
                let days = options.store.discardAfterDays
                guard days > 0 else {
                    if options.json {
                        try Output.json([SessionOutput]())
                    } else {
                        print("No expiry is set: sessions are kept until they are discarded (agent-vm store sessions --discard-after DAYS).")
                    }
                    return
                }
                try discardOld(Double(days))
            } else if let olderThan {
                try discardOld(olderThan)
            } else if unique.count == 1 {
                let session = try options.store.discard(id: unique[0])
                if options.json {
                    try Output.json(SessionOutput(session))
                    return
                }
                print("Discarded session \(session.id): snapshot deleted; the record remains in `agent-vm session list`.")
            } else {
                try discardSeveral(unique)
            }
        }

        /// Every id checked before any is discarded, so a mistyped or already discarded one
        /// leaves all the others as they were. One that fails while being discarded does not
        /// stop the others; each failure is named.
        private func discardSeveral(_ unique: [String]) throws {
            for id in unique {
                let session = try options.store.session(id: id)
                guard session.record.state != .discarded else {
                    throw AgentVMError.wrongSessionState(id: id, state: session.record.state.rawValue, operation: "discard")
                }
            }
            var discarded: [Session] = []
            var failures: [String] = []
            for id in unique {
                do {
                    discarded.append(try options.store.discard(id: id))
                } catch {
                    failures.append("\(id): \(error)")
                }
            }
            if options.json {
                try Output.json(discarded.map { SessionOutput($0) })
            } else {
                for session in discarded {
                    print("Discarded session \(session.id) (\(Printable.line(session.record.project)))")
                }
            }
            if !failures.isEmpty {
                throw AgentVMError.sessionsNotDiscarded(failures)
            }
        }

        private func discardOld(_ days: Double) throws {
            let outcome = try options.store.discard(olderThan: days * 86400)
            for problem in outcome.unreadable {
                Stderr.write("warning: \(problem)\n")
            }
            if options.json {
                try Output.json(outcome.discarded.map { SessionOutput($0) })
            } else if outcome.discarded.isEmpty {
                print("No ended or undone sessions that old.")
            } else {
                for session in outcome.discarded {
                    print("Discarded session \(session.id) (\(Printable.line(session.record.project)))")
                }
            }
            if !outcome.failures.isEmpty {
                throw AgentVMError.sessionsNotDiscarded(outcome.failures)
            }
        }
    }
}
