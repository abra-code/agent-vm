// Sources/agent-vm/AgentVMCommand.swift
//
// Entry point of the agent-vm command-line tool. Every subcommand is a thin layer over
// AgentVMKit: parse arguments, call the library, print for a person or (with --json) for a
// program such as Cadabra. Started under the name avm (a symlink), the tool is `agent-vm
// connect` (AVMCommand).

import AgentVMKit
import AppKit
import ArgumentParser
import Foundation

@main
enum Main {
    @MainActor
    static func main() async {
        // Before anything is opened: a closed standard stream must not lend its number to a file.
        StandardStream.openMissing()
        AskpassEntry.handleIfAskpass()
        // Progress lines (an image build's) appear as they happen also when stdout is a file
        // or a pipe, which stdio would otherwise fill in blocks until the program exits.
        setvbuf(stdout, nil, _IOLBF, 0)
        // A box supervisor in a login session runs AppKit's loop, so `box view` can show the
        // box's screen. The loop is entered here, in main itself: entered inside a main-actor
        // job (as a command's run() is), it would never drain the main queue again, and the
        // supervisor, which runs on the main actor, would never start (measured).
        if !isAVM && (BoxCommand.Serve.shouldRunAppKit(CommandLine.arguments) || ImageCommand.Setup.shouldRunAppKit(CommandLine.arguments)) {
            BoxCommand.Serve.runsAppKit = true
            let application = NSApplication.shared
            application.setActivationPolicy(.prohibited)
            Task { @MainActor in
                await run()
                exit(0)
            }
            application.run()
            // run() returns only after NSApp.stop, which nothing calls; the command must not run twice.
            return
        }
        await run()
    }

    /// Started as avm: the last component of argv[0], so a symlink named avm anywhere (or a
    /// symlink to one) is avm, and any other name is agent-vm. The supervisor and the session
    /// child are started with the resolved path, never as avm.
    static var isAVM: Bool {
        guard let first = CommandLine.arguments.first else {
            return false
        }
        return (first as NSString).lastPathComponent == "avm"
    }

    /// How connect names itself in messages and hints.
    static var invokedName: String {
        return isAVM ? "avm" : "agent-vm connect"
    }

    @MainActor
    static func run() async {
        if isAVM {
            await run(AVMCommand.self)
        } else {
            await run(AgentVMCommand.self)
        }
    }

    /// Root.main(), except that a refusal for want of a free VM slot exits with its own status
    /// (AgentVMError.noFreeVMSlotStatus), so a program such as Cadabra tells it from other
    /// failures without reading the message. Errors exit through the root that was parsed, so
    /// usage lines name avm when started as avm.
    @MainActor
    static func run<Root: AsyncParsableCommand>(_ root: Root.Type) async {
        do {
            var command = try await Root.asyncParseAsRoot()
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch let error as AgentVMError {
            guard case .noFreeVMSlot = error else {
                Root.exit(withError: error)
            }
            Stderr.write("Error: \(error)\n")
            exit(AgentVMError.noFreeVMSlotStatus)
        } catch {
            // As Root.exit(withError:) does it (help and versions to standard output, errors to
            // standard error), but through this program's own printing: an error of another
            // type may quote text that is not agent-vm's as well.
            let message = Root.fullMessage(for: error)
            let code = Root.exitCode(for: error)
            if !message.isEmpty {
                if code == .success {
                    print(message)
                } else {
                    Stderr.write(message + "\n")
                }
            }
            exit(code.rawValue)
        }
    }
}

struct AgentVMCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent-vm",
        abstract: "Run AI agents inside disposable macOS virtual machines, and undo what they did.",
        version: AgentVM.version,
        subcommands: [ExecCommand.self, ConnectCommand.self, StatusCommand.self, BoxCommand.self, ImageCommand.self, RecipeCommand.self, JobCommand.self, SessionCommand.self, SecretCommand.self, StoreCommand.self, DoctorCommand.self, VersionCommand.self]
    )
}

extension RiskFlag.Severity: ExpressibleByArgument {}
extension BoxNetwork.Mode: ExpressibleByArgument {}

/// Options shared by commands that read or change the store.
struct StoreOptions: ParsableArguments {
    @Flag(name: .long, help: "Print machine-readable JSON instead of text.")
    var json = false

    var store: SessionStore {
        return SessionStore(root: SessionStore.defaultRoot())
    }

    var imageStore: ImageStore {
        return ImageStore(root: SessionStore.defaultRoot())
    }

    var boxStore: BoxStore {
        return BoxStore(root: SessionStore.defaultRoot())
    }
}

/// Where a long command's progress goes (ProgressEvent): each event's line on stdout for a
/// person, as before events existed; with --json one JSON object per line on stderr, so stdout
/// holds only the command's result.
enum Events {
    static func handler(json: Bool) -> @MainActor (ProgressEvent) -> Void {
        return { event in
            emit(event, json: json)
        }
    }

    static func emit(_ event: ProgressEvent, json: Bool) {
        if json {
            StandardStream.write(event.jsonLine + "\n", to: STDERR_FILENO)
        } else {
            print(event.text)
        }
    }
}

enum Output {
    static func json<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        // Characters JSON leaves as they are but a terminal acts on (C1, bidirectional marks)
        // as escapes: the same value for a JSON reader.
        let text = Printable.json(String(decoding: try encoder.encode(value), as: UTF8.self))
        StandardStream.write(text, to: STDOUT_FILENO)
        StandardStream.write("\n", to: STDOUT_FILENO)
    }

    /// A change report for a person: a summary, then one line per change, flagged ones marked.
    static func printReport(_ report: ChangeReport) {
        let summary = report.summary
        print("Session \(report.session): \(report.project)")
        if report.saved == true {
            print("  saved \(time(report.generatedAt)): what had changed by then; the snapshot is gone, so nothing can be compared or undone")
        }
        if report.scope == .gitFolders {
            print("  the git folders only (every .git under the project): what else changed is not listed")
        }
        if let excluded = report.excluded {
            print("  left out of the snapshot, so not compared, and undo cannot restore them: \(excluded.map { Printable.line($0) }.joined(separator: ", "))")
        }
        if let changed = report.summary.leftOutChanged, changed > 0 {
            print("  \(leftOutLine(report.summary, changed))")
        }
        print("  since \(time(report.startedAt)): \(summary.added) added, \(summary.deleted) deleted, \(summary.modified) modified, \(summary.typeChanged) changed type, \(summary.metadata) permission changes")
        if summary.flaggedHigh + summary.flaggedMedium > 0 {
            print("  review first: \(summary.flaggedHigh) high, \(summary.flaggedMedium) medium")
        }
        for warning in report.warnings {
            print("  warning: \(Printable.line(warning))")
        }
        if report.isEmpty {
            print("  no changes")
        } else {
            print("")
            for change in report.changes {
                for line in changeLines(change) {
                    print(line)
                }
            }
        }
        if let leftOut = report.leftOutChanges, !leftOut.isEmpty {
            let total = (report.summary.leftOutFlaggedHigh ?? 0) + (report.summary.leftOutFlaggedMedium ?? 0)
            print("")
            print("Changed in what the snapshot left out, which undo cannot restore\(leftOut.count < total ? " (the first \(leftOut.count) of \(total))" : ""):")
            for change in leftOut {
                for line in changeLines(change, mark: "C") {
                    print(line)
                }
            }
        }
    }

    /// One change as the report lists it: its line, then a line for each flag's reason.
    /// `mark` replaces the letter of the kind of change ("C" for a change in a left-out path,
    /// whose kind the snapshot cannot tell).
    static func changeLines(_ change: Change, mark: String? = nil) -> [String] {
        let marks: [ChangeKind: String] = [.added: "A", .deleted: "D", .modified: "M", .typeChanged: "T", .metadata: "P"]
        let severity: String
        switch change.highestSeverity {
        case .high?: severity = "HIGH  "
        case .medium?: severity = "medium"
        default: severity = "      "
        }
        // The names are the agent's: shown so that none can start a line of its own, erase the
        // lines above it or act on the terminal.
        var line = "\(severity) \(mark ?? marks[change.kind] ?? "?") \(Printable.line(change.path))"
        if change.type == .directory, change.kind != .metadata {
            line += "/"
        }
        if let inside = change.entriesInside, inside > 0 {
            line += " (\(inside) entries inside)"
        }
        if let target = change.symlinkTarget {
            line += " -> \(Printable.line(target))"
        }
        if change.coveredByAncestor {
            line += " (inside a changed folder)"
        }
        return [line] + change.flags.filter { $0.severity != .info }.map { "         \(Printable.line($0.reason))" }
    }

    /// What changed in the paths the snapshot left out, in one line (`session report`, avm).
    static func leftOutLine(_ summary: ChangeReport.Summary, _ changed: Int) -> String {
        var line = "in what was left out, \(changed) entr\(changed == 1 ? "y" : "ies") changed, which undo cannot restore"
        var review: [String] = []
        if let high = summary.leftOutFlaggedHigh, high > 0 {
            review.append("\(high) high")
        }
        if let medium = summary.leftOutFlaggedMedium, medium > 0 {
            review.append("\(medium) medium")
        }
        if !review.isEmpty {
            line += "; review: " + review.joined(separator: ", ")
        }
        return line
    }

    /// Bytes for a person, in decimal units as Finder shows them: "36.1 GB", "310 MB".
    static func size(_ bytes: Int64) -> String {
        if bytes >= 999_500_000 {
            return String(format: "%.1f GB", Double(bytes) / 1e9)
        }
        return "\((bytes + 500_000) / 1_000_000) MB"
    }

    /// What deleting `folder` (an image's or a box's) frees, measured against the other folders
    /// of the clone family of `image` (DiskUsage.of(_:sharingWith:)): the images linked to it by
    /// what they were built from, and their boxes. An image or box whose record cannot be read
    /// may be of the family, so its folder is measured against too; when the images or boxes
    /// cannot be listed at all, only the private sizes are read (DiskUsage.of(_:)). Either way
    /// the figure may read low, never high.
    static func diskUsage(of folder: URL, family image: String, options: StoreOptions) -> DiskUsage {
        guard let images = try? options.imageStore.list(), let boxes = try? options.boxStore.list() else {
            return DiskUsage.of(folder)
        }
        var family = DiskUsage.cloneFamily(of: image,
                                           images: images.images.map { ($0.name, $0.record.derivedFrom?.image, $0.directory) },
                                           boxes: boxes.boxes.map { ($0.record.image, $0.directory) })
        if !images.problems.isEmpty {
            family += unread(in: options.imageStore.imagesDirectory, listed: images.images.map(\.directory))
        }
        if !boxes.problems.isEmpty {
            family += unread(in: options.boxStore.boxesDirectory, listed: boxes.boxes.map(\.directory))
        }
        let own = folder.standardizedFileURL.path
        return DiskUsage.of(folder, sharingWith: family.filter { $0.standardizedFileURL.path != own })
    }

    /// The folders in a store's `directory` named as images and boxes are but not `listed`:
    /// those whose records could not be read.
    private static func unread(in directory: URL, listed: [URL]) -> [URL] {
        let known = Set(listed.map(\.lastPathComponent))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { ImageStore.isValidName($0) && !known.contains($0) }
            .map { directory.appendingPathComponent($0, isDirectory: true) }
    }

    /// The folder of an image or box and the space it takes, as indented lines under its entry
    /// in a list. `others` names what it may share blocks with; `delete` is the command that
    /// frees the unshared part.
    static func placeLines(_ folder: URL, _ usage: DiskUsage, others: String, delete: String) -> [String] {
        guard let unshared = usage.unsharedBytes else {
            return ["    \(folder.path)", "    \(size(usage.bytes)) (this volume does not report what is shared)"]
        }
        return ["    \(folder.path)", "    \(size(usage.bytes)), of which \(size(unshared)) not shared with \(others) (what \(delete) frees)"]
    }

    /// A session's programs and network, after its changes: `session report`.
    static func printActivity(_ activity: SessionActivity) {
        for note in activity.notes {
            print("  note: \(Printable.line(note))")
        }
        guard !activity.boxes.isEmpty else {
            return
        }
        let boxes = "box\(activity.boxes.count == 1 ? "" : "es") \(activity.boxes.joined(separator: ", "))"
        print("  programs in \(boxes): \(activity.programs.count)")
        for entry in activity.programs {
            let run = entry.program
            let outcome = run.status.map { "status \($0)" } ?? "no end recorded"
            let duration = run.seconds.map { String(format: "%.1f s", $0) } ?? "-"
            var line = "    \(time(run.started))  \(outcome)  \(duration)"
            if activity.boxes.count > 1 {
                line += "  \(entry.box)"
            }
            print(line + "  \(shellQuoted(run.argv))")
        }
        let network = activity.network
        let size = StoreCommand.Logs.size
        guard !network.hosts.isEmpty else {
            print("  network of \(boxes) meanwhile: nothing logged")
            return
        }
        var total = "  network of \(boxes) meanwhile: \(network.hosts.count) host\(network.hosts.count == 1 ? "" : "s"), \(network.connections) connection\(network.connections == 1 ? "" : "s"), "
        total += "\(size(Int64(network.bytesUp))) sent, \(size(Int64(network.bytesDown))) received, \(network.refused) refused, \(network.failed) failed"
        print(total)
        for host in network.hosts {
            var line = "    \(size(Int64(host.bytesUp))) sent, \(size(Int64(host.bytesDown))) received  \(Printable.line(host.host, limit: 260)):\(host.port)"
            line += "  \(host.connections) made"
            if host.refused > 0 {
                line += ", \(host.refused) refused"
            }
            if host.failed > 0 {
                line += ", \(host.failed) failed"
            }
            print(line)
        }
    }

    /// After a box was deleted: where its logs are now, on stdout; why some were not kept, as
    /// a warning.
    static func printKeptLogs(_ deleted: BoxStore.Deleted, indent: String = "  ") {
        if let kept = deleted.keptLogs {
            print("\(indent)its logs are kept for \(holdDays(of: kept)) days: \(kept.path)")
        }
        if let problem = deleted.logsProblem {
            Stderr.write("warning: not all of the box's logs were kept: \(problem)\n")
        }
    }

    /// For how many days the store of a kept folder (Logs/<id> in it) keeps logs.
    static func holdDays(of kept: URL) -> Int {
        return KeptLogs(root: kept.deletingLastPathComponent().deletingLastPathComponent()).holdDays
    }

    /// The same on stderr, for a command whose stdout is JSON or that is about to fail.
    static func noteKeptLogs(_ deleted: BoxStore.Deleted) {
        if let kept = deleted.keptLogs {
            Stderr.write("note: the deleted box's logs are kept for \(holdDays(of: kept)) days: \(kept.path)\n")
        }
        if let problem = deleted.logsProblem {
            Stderr.write("warning: not all of the box's logs were kept: \(problem)\n")
        }
    }

    static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    /// A command as a shell would take it back: words with anything but letters, digits and
    /// @%+=:,./_- single-quoted.
    static func shellQuoted(_ argv: [String]) -> String {
        let plain = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./_-")
        return argv.map { word in
            if !word.isEmpty && word.allSatisfy({ plain.contains($0) }) {
                return word
            }
            return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}
