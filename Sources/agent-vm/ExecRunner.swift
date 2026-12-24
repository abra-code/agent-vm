// Sources/agent-vm/ExecRunner.swift
//
// Runs one program in a running box, for `agent-vm exec` and `agent-vm box shell`: streams
// stdio (or, with a terminal, puts the local terminal in raw mode and relays it, window size
// included), forwards signals, records the run in the box's exec log, and exits with the
// program's status. A program that waits on a permission prompt nobody sees is reported at
// once (stderr, and a notice line in the exec log) and, with `--prompts stop`, stopped.

import AgentVMKit
import AppKit
import Darwin
import Foundation

/// What exec does when a program waits on a permission prompt nobody sees.
enum PromptPolicy: String, CaseIterable {
    /// Let it wait: someone answers the prompt in `box view --interactive`.
    case wait
    /// Stop the waiting program (only that one), so whoever runs exec is not left hanging.
    case stop

    /// Without --prompts: stop when stdin is not a terminal (no person is there to go and
    /// answer), wait when it is.
    static var `default`: PromptPolicy {
        return isatty(STDIN_FILENO) == 1 ? .wait : .stop
    }
}

struct ExecRunner {
    var store: BoxStore
    var box: String
    var user: String?
    var cwd: String?
    var project: String?
    var readOnly: Bool
    /// From --env-file and --env; the proxy settings and TERM are added here.
    var added: [String: String]
    /// The secrets among them, by their names in the secret store (--secret).
    var secretNames: [String] = []
    var argv: [String]
    var terminal: Bool
    var prompts: PromptPolicy = .wait
    /// On a terminal: text the program asks to put on the Mac's clipboard is put there while
    /// the person is using the session (ClipboardGate).
    var clipboard = false
    /// On a terminal: when the session ends, what is on the window goes up into the terminal's
    /// history, and what is printed next starts at the top of an empty window.
    var clearAfter = false

    /// agent-vm's own failures (box not running, connection lost), as docker exec uses it:
    /// distinct from any status the program itself returns.
    static let ownFailureStatus: Int32 = 125

    func run() -> Never {
        do {
            try runInBox()
        } catch {
            // The terminal first, so the message is not printed in raw mode.
            ExecExit.shared.restoreTerminal()
            Stderr.write("agent-vm: \(error)\n")
            ExecExit.shared.exit(Self.ownFailureStatus)
        }
    }

    /// What the box's console says went wrong with the box, as a second line; else nothing.
    private static func trouble(_ box: Box) -> String {
        return GuestTrouble.found(in: box).map { "\n\($0.words(for: box))" } ?? ""
    }

    /// Set by avm for its session's child, after avm gave `otherFoldersNotice` or
    /// `nestedSharesWarning` itself.
    static let foldersNotedVariable = "AGENT_VM_FOLDERS_NOTED"

    /// What a program started on `project` should know when the box shares other folders too:
    /// every program in the box runs as the same account and reaches them all. Nil when
    /// `project` is the only one.
    static func otherFoldersNotice(box: String, project: String, folders: [SharedFolder]) -> String? {
        let others = folders.map(\.path).filter { $0 != project }
        guard !others.isEmpty else {
            return nil
        }
        return "box \(box) also shares \(others.map(ConnectRunner.tilde).joined(separator: ", ")); every program in it can read all of "
            + "them and change those shared for writing. What a session's programs change in another session's folder shows in that "
            + "session's report, and its undo takes it back. A box of its own keeps a project apart."
    }

    /// What to say when another running box shares a folder above `project` for writing, or one
    /// inside it while `project` is shared for writing (`NestedShares`); nil when none does.
    static func nestedSharesWarning(box: String, project: String, readOnly: Bool, store: BoxStore) -> String? {
        guard let boxes = try? store.list().boxes, boxes.count > 1 else {
            return nil
        }
        let found = NestedShares.findings(project: project, readOnly: readOnly, box: box, among: boxes)
        // The names are those of folders on the Mac, which a box may have made: no terminal controls from them.
        return NestedShares.warning(found, project: project, box: box) { Printable.line(ConnectRunner.tilde($0), limit: 1024) }
    }

    private func runInBox() throws -> Never {
        signal(SIGPIPE, SIG_IGN)
        let box = try store.box(named: self.box)
        guard box.isRunning else {
            throw AgentVMError.boxNotRunning(box.name)
        }
        // A proxied box reaches out only through its proxy: tell the tools that ignore the
        // system proxy (curl, git, SwiftPM, Node). --env-file and --env override.
        var environment = box.record.effectiveNetwork.usesProxy ? GuestNetworkSetup.proxyEnvironment : [:]
        environment.merge(added) { _, new in new }
        if terminal {
            // The terminal's identity, so programs in the box draw as they would here. TERM
            // comes once the box is known to take a terminal (it may install a definition).
            let host = ProcessInfo.processInfo.environment
            for name in ExecEnvironment.terminalIdentity where environment[name] == nil {
                environment[name] = host[name]
            }
        }

        // The project appears in the box at the same absolute path, and the program starts
        // there. Sharing and opening the connection are one request: the supervisor keeps the
        // share unchanged until this process ends.
        var directory = cwd
        var projectPath: String?
        if let project {
            projectPath = try ProjectShare.validated(project, storeRoot: store.root, readOnly: readOnly)
            directory = directory ?? projectPath
        }

        // The control connection stays open for the whole run: the supervisor keeps the vsock
        // connection alive until it closes (and closes it if this process dies).
        let control: Int32
        let guest: Int32
        let status: ControlResponse
        do {
            (control, guest, status) = try ControlClient.openGuest(path: box.controlSocketPath, project: projectPath, readOnly: readOnly)
        } catch let AgentVMError.supervisorRefused(message) where message.hasPrefix("\(AgentVMError.guestUnreachable(""))") {
            // The supervisor could not reach the guest: its error arrives as the refusal's text.
            throw AgentVMError.supervisorRefused("\(message)\(Self.trouble(box))")
        }
        var size: TerminalSize?
        // Whether the guest takes the size in pixels too (resize frames of 8 bytes).
        let pixels = status.guestFeatures?.contains(GuestFeature.terminalPixels) == true
        if terminal {
            guard status.guestFeatures?.contains(GuestFeature.terminal) == true else {
                close(guest)
                close(control)
                // No list at all: a supervisor from an agent-vm before features, still running.
                guard status.guestFeatures != nil else {
                    throw AgentVMError.guestRefused("box \(box.name) was started by an older agent-vm; restart it (`agent-vm box stop \(box.name)`, then `box start`) to use a terminal")
                }
                throw AgentVMError.guestRefused("box \(box.name) was made from an image whose agent-vm-guest has no terminal support; update the image with `agent-vm image update \(box.record.image) --guest`, then `agent-vm box recreate \(box.name)`")
            }
            size = Self.localTerminalSize(pixels: pixels)
            if environment["TERM"] == nil {
                environment["TERM"] = Self.terminalType(host: ProcessInfo.processInfo.environment["TERM"], box: box, user: user)
            }
        }

        // Several folders in one box are not kept apart from each other: say so, once (avm,
        // which starts this as its session's child, said it already).
        if let projectPath, ProcessInfo.processInfo.environment[Self.foldersNotedVariable] == nil,
           let notice = Self.otherFoldersNotice(box: box.name, project: projectPath, folders: BoxStatus.from(status).sharedFolders) {
            Stderr.write("agent-vm: note: \(notice)\n")
        }
        // Another running box with a folder around or inside this one, the outer one for
        // writing: said the same way, once.
        if let projectPath, ProcessInfo.processInfo.environment[Self.foldersNotedVariable] == nil,
           let warning = Self.nestedSharesWarning(box: box.name, project: projectPath, readOnly: readOnly, store: store) {
            Stderr.write("agent-vm: warning: \(warning)\n")
        }

        let log = ExecLog(url: box.execLogURL)
        let id = ExecLog.newID()
        // A program started for a project while a session is active for it is of that session.
        let sessions = SessionStore(root: store.root)
        let projectSession = projectPath.flatMap { sessions.activeSession(project: $0) }
        let failure = log.append(ExecLog.Entry(id: id, event: .start, time: Date(), argv: argv, user: user ?? box.record.userName, cwd: directory,
                                               project: projectPath, readOnly: projectPath == nil ? nil : readOnly, terminal: terminal ? true : nil,
                                               hostPid: getpid(), session: projectSession?.id,
                                               envNames: ExecLog.names(added.keys), secretNames: ExecLog.names(secretNames)))
        if let failure {
            // The program still runs, but its audit trail is missing (for example under a
            // sandbox profile that does not let agent-vm write the box's folder): say so.
            Stderr.write("agent-vm: warning: cannot write the exec log \(log.url.path) (\(failure)); this run is not recorded in box execlog\n")
        }
        if let projectSession, failure == nil,
           let problem = sessions.noteRun(SessionRun(box: box.name, exec: id, time: Date()), in: projectSession) {
            Stderr.write("agent-vm: warning: cannot note this run for session \(projectSession.id) (\(problem)); agent-vm session report may not list it\n")
        }
        ExecExit.shared.record(log: log, id: id, box: box.name)

        let session: ExecSession
        do {
            session = try ExecSession(descriptor: guest, request: GuestRequest(
                op: .exec, argv: argv, env: environment.isEmpty ? nil : environment, cwd: directory, user: user, terminal: size,
                notices: status.guestFeatures?.contains(GuestFeature.promptNotices) == true ? true : nil,
                // What this command writes to may stop taking it (a pager, a paused terminal):
                // with a window the program waits then, and the box's connections do not.
                window: status.guestFeatures?.contains(GuestFeature.flowControl) == true ? GuestFlow.window : nil))
        } catch let refusal as ExecRefusal {
            // Like env(1) and shells: 127 when the program is not found, 126 when it cannot run.
            Stderr.write("agent-vm: \(refusal.message)\n")
            // No account can be looked up on a disk that went read-only on its own errors.
            if refusal.message.hasPrefix("no such account"), let trouble = GuestTrouble.found(in: box), trouble == .damagedDisk {
                Stderr.write("agent-vm: \(trouble.words(for: box))\n")
            }
            ExecExit.shared.exit(refusal.status)
        }
        ExecExit.shared.started(guestPid: session.pid)

        var sources: [DispatchSourceSignal] = []
        let patience = SignalPatience()
        let boxName = box.name
        for signalNumber in [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGUSR1, SIGUSR2] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global())
            source.setEventHandler {
                // On a terminal, SIGHUP and SIGTERM end the session, as for ssh: closing the
                // connection hangs up the program's terminal (a shell at its prompt ignores
                // SIGTERM itself). Everything else is forwarded.
                if terminal && (signalNumber == SIGHUP || signalNumber == SIGTERM) {
                    ExecExit.shared.exit(128 + signalNumber)
                }
                // Without a terminal, a program that ignored the first request to end is given
                // up on at the second: closing the connection (with the process) makes the
                // guest daemon hang it up and kill it. On a terminal Control-C is a key, and
                // the two signals above end the session.
                if !terminal && patience.givesUp(on: signalNumber) {
                    // One plain write, errors ignored: whoever signals twice may have closed
                    // the other end, and FileHandle's write ends the process on a failure,
                    // without the exec log's end line.
                    let text = "agent-vm: the program in box \(boxName) did not end; closing the connection, which ends it\n"
                    _ = Array(text.utf8).withUnsafeBytes { write(STDERR_FILENO, $0.baseAddress!, $0.count) }
                    ExecExit.shared.exit(128 + signalNumber)
                }
                try? session.sendSignal(signalNumber)
            }
            source.resume()
            sources.append(source)
        }
        if terminal {
            signal(SIGWINCH, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global())
            source.setEventHandler {
                try? session.sendResize(Self.localTerminalSize(pixels: pixels))
            }
            source.resume()
            sources.append(source)
            // Keys go to the box as typed (Control-C included); the guest's terminal echoes
            // and edits lines. Restored on every exit.
            ExecExit.shared.enterRawMode()
        }
        let gate = terminal && clipboard ? ClipboardGate() : nil
        if let gate {
            ExecExit.shared.clipboard(gate)
        }
        var observe: (@Sendable ([UInt8], Bool) -> Void)?
        if let gate {
            observe = { bytes, late in gate.sawInput(bytes, late: late) }
        }
        session.forwardStdin(from: STDIN_FILENO, observe: observe)

        // On a terminal, the program's output goes through a filter: only what draws in the
        // window reaches the Mac's terminal (TerminalOutputFilter). A clipboard request never
        // does: with --clipboard the gate takes it or not, and the text is put there from here,
        // whatever the terminal itself would do with such a request.
        var taker: (([UInt8]) -> Void)?
        if let gate {
            taker = { request in
                if let text = gate.take(request) {
                    Self.copy(text)
                }
            }
        }
        // Without a terminal of its own, the program's output is bytes for a pipe or a file and
        // is passed on as it is. A stream that is this Mac's terminal instead (exec run by
        // hand) shows it, and acts on its escape sequences as in a terminal session: so that
        // stream goes through the same filter, with no clipboard. One filter for both streams,
        // as the terminal reads them as one.
        let filtered = (stdout: terminal || isatty(STDOUT_FILENO) == 1, stderr: terminal || isatty(STDERR_FILENO) == 1)
        let filter = terminal ? TerminalOutputFilter(clipboard: taker) : filtered.stdout || filtered.stderr ? TerminalOutputFilter() : nil
        if let filter {
            ExecExit.shared.filter(filter, clearAfter: clearAfter, resetOn: terminal || filtered.stdout ? STDOUT_FILENO : STDERR_FILENO)
        }
        let report: ExitReport
        do {
            let terminal = self.terminal
            let prompts = self.prompts
            // A guest daemon sends no stderr on a terminal (it is the terminal), but a replaced
            // one could: the same filter, read on the same thread as stdout.
            report = try session.run(stdout: { Self.writeAll(STDOUT_FILENO, filtered.stdout ? filter?.filter($0) ?? $0 : $0) },
                                     stderr: { Self.writeAll(STDERR_FILENO, filtered.stderr ? filter?.filter($0) ?? $0 : $0) }, notice: { notice in
                Self.report(notice, box: box, terminal: terminal, prompts: prompts)
            })
        } catch {
            // The supervisor stops a box whose kernel panicked; say so, not only that it ended.
            throw AgentVMError.guestUnreachable("the connection to box \(box.name) ended: \(error)\(Self.trouble(box))")
        }
        withExtendedLifetime(sources) {}
        // Exit at once: the stdin thread may still be blocked reading a terminal. Closing the
        // control connection (with the process) returns the guest connection.
        _ = control
        ExecExit.shared.exit(report.shellStatus)
    }

    /// Clipboard writes, one after another, and off the thread that relays the output: the
    /// pasteboard is another process, and the request arrives while the filter is locked.
    static let pasteboardQueue = DispatchQueue(label: "com.abracode.agent-vm.clipboard")

    /// Puts `text` on the Mac's clipboard as plain text, marked with where it came from
    /// (org.nspasteboard.source, which clipboard managers read).
    static func copy(_ text: String) {
        pasteboardQueue.async {
            GuestClipboard.putOnMac(text)
        }
    }

    /// Waits, but not for long, until the writes asked for so far are done: text copied just
    /// before the session ends is still wanted.
    static func finishCopying() {
        let done = DispatchSemaphore(value: 0)
        pasteboardQueue.async {
            done.signal()
        }
        _ = done.wait(timeout: .now() + .seconds(1))
    }

    /// Says on stderr what the program waits on, and records it in the exec log at once. With
    /// `.stop`, stops the waiting program (only it: the exec'd program sees it fail, as if
    /// access had been refused). On a terminal in raw mode, lines need a carriage return.
    static func report(_ notice: GuestNotice, box: Box, terminal: Bool, prompts: PromptPolicy) {
        guard notice.kind == .permissionPrompt || notice.kind == .keychainPrompt else {
            return
        }
        // Process ids 0 and 1 (and negative ones, process groups) are never the program's.
        let stopping = prompts == .stop && (notice.pid ?? 0) > 1
        ExecExit.shared.prompted(notice, stopped: stopping)
        let program = notice.program.map { ($0 as NSString).lastPathComponent } ?? "the program"
        let end = terminal ? "\r\n" : "\n"
        // A Keychain dialog is answered in the box (Always Allow keeps the answer); a privacy
        // prompt is better avoided with Full Disk Access.
        let setup = notice.kind == .keychainPrompt
            ? "log in with the program itself (`agent-vm box shell \(box.name)`), so the Keychain item is its own and it is not asked"
            : "give the image Full Disk Access with `agent-vm image setup \(box.record.image)` (boxes made afterwards inherit it)"
        if stopping, let pid = notice.pid {
            let message = "agent-vm: \(program) was waiting for permission to use \(notice.serviceDescription), which macOS asks on the box's screen where nobody sees it, so agent-vm stopped it. "
                + "To answer such prompts instead, run exec with `--prompts wait` and use `agent-vm box view \(box.name) --interactive`; or \(setup).\(end)"
            writeAll(STDERR_FILENO, Array(message.utf8))
            // After the message, so a failure to stop it is always printed after it.
            stop(pid, in: box, end: end)
        } else {
            let message = "agent-vm: \(program) is waiting for permission to use \(notice.serviceDescription): macOS asks on the box's screen, where nobody sees it. "
                + "Answer it with `agent-vm box view \(box.name) --interactive`, or \(setup).\(end)"
            writeAll(STDERR_FILENO, Array(message.utf8))
        }
    }

    /// Kills the program with process id `pid` in the box, through a guest connection of its
    /// own (as root: the program may run as another account). In the background: the notice
    /// arrives on the thread that relays the exec's output, which must keep going.
    static func stop(_ pid: Int32, in box: Box, end: String) {
        DispatchQueue.global().async {
            do {
                let (control, guest, _) = try ControlClient.openGuest(path: box.controlSocketPath)
                defer {
                    close(guest)
                    close(control)
                }
                var timeout = timeval(tv_sec: 30, tv_usec: 0)
                _ = setsockopt(guest, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                // A limit on the whole answer too: a read's alone is met by a byte now and then.
                let result = try GuestClient.capture(guest, GuestRequest(op: .exec, argv: ["/bin/kill", "-KILL", String(pid)], cwd: "/", user: "root"),
                                                     within: .seconds(60))
                if result.report != ExitReport(status: 0) {
                    let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    writeAll(STDERR_FILENO, Array("agent-vm: could not stop process \(pid) in box \(box.name): \(Printable.line(reason, limit: 500))\(end)".utf8))
                }
            } catch {
                writeAll(STDERR_FILENO, Array("agent-vm: could not stop process \(pid) in box \(box.name): \(Printable.line("\(error)", limit: 500))\(end)".utf8))
            }
        }
    }

    /// The terminal type for the box: this Mac's when macOS itself knows it (the guest has the
    /// same terminfo), or when this Mac's entry (`infocmp -x`, which finds a terminal's own,
    /// such as Ghostty's or kitty's) could be installed in the account's ~/.terminfo in the box;
    /// else xterm-256color.
    static func terminalType(host: String?, box: Box, user: String?) -> String {
        let guestKind = box.record.effectiveGuest
        let known = ExecEnvironment.terminalType(host: host, guest: guestKind)
        guard let host, known != host, let script = ExecEnvironment.terminfoInstallScript(name: host, guest: guestKind),
              let entry = localTerminfo(host) else {
            return known
        }
        do {
            let (control, guest, _) = try ControlClient.openGuest(path: box.controlSocketPath)
            defer {
                close(guest)
                close(control)
            }
            var timeout = timeval(tv_sec: 10, tv_usec: 0)
            _ = setsockopt(guest, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            // A limit on the whole exchange too: a read's alone is met by a byte now and then,
            // and a guest that does not read holds the write, so the session would never start.
            let installed = try GuestClient.capture(guest, GuestRequest(op: .exec, argv: ["/bin/sh", "-c", script], user: user), input: entry,
                                                    within: .seconds(30))
            return installed.report == ExitReport(status: 0) ? host : known
        } catch {
            return known
        }
    }

    /// This Mac's terminfo entry for `name`, as source; nil when there is none.
    static func localTerminfo(_ name: String) -> Data? {
        let infocmp = Process()
        infocmp.executableURL = URL(fileURLWithPath: "/usr/bin/infocmp")
        infocmp.arguments = ["-x", name]
        let output = Pipe()
        infocmp.standardOutput = output
        infocmp.standardError = FileHandle.nullDevice
        do {
            try infocmp.run()
        } catch {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        infocmp.waitUntilExit()
        return infocmp.terminationStatus == 0 && !data.isEmpty ? data : nil
    }

    /// The local terminal's size (stdin's, else stdout's), 24 x 80 when neither is a terminal.
    /// With `pixels`, its size in pixels too, when the terminal gives one.
    static func localTerminalSize(pixels: Bool = false) -> TerminalSize {
        var cells = winsize()
        for descriptor in [STDIN_FILENO, STDOUT_FILENO] where ioctl(descriptor, TIOCGWINSZ, &cells) == 0 && cells.ws_row > 0 && cells.ws_col > 0 {
            let known = pixels && cells.ws_xpixel > 0 && cells.ws_ypixel > 0
            return TerminalSize(rows: cells.ws_row, columns: cells.ws_col, xpixels: known ? cells.ws_xpixel : nil, ypixels: known ? cells.ws_ypixel : nil)
        }
        return TerminalSize(rows: 24, columns: 80)
    }

    /// Writes everything. A closed output (EPIPE, as in `exec ... | head -1`) ends us the way
    /// SIGPIPE would end the program run locally; closing the connection on exit hangs the
    /// program up. Other errors drop the rest.
    static func writeAll(_ descriptor: Int32, _ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress! + offset, bytes.count - offset) }
            if written < 0 {
                let code = errno
                if code == EINTR {
                    continue
                }
                if code == EPIPE {
                    ExecExit.shared.exit(128 + SIGPIPE)
                }
                return
            }
            offset += written
        }
    }
}

/// Every way an exec ends goes through here: the local terminal gets its settings back and the
/// exec log its end line, once, whichever thread gets here first.
final class ExecExit: @unchecked Sendable {
    static let shared = ExecExit()

    private let lock = NSLock()
    private var savedTerminal: termios?
    private var log: ExecLog?
    private var id: String?
    private var guestPid: Int32?
    /// The run's notices: the prompts named (for the end of the run) and which get a line.
    private var notices = ExecLog.NoticeTally()
    private var box: String?
    private var outputFilter: TerminalOutputFilter?
    /// Where the filter's reset is written: the stream that is the terminal.
    private var resetDescriptor = STDOUT_FILENO
    private var clearAfter = false
    private var clipboardGate: ClipboardGate?
    private let began = ContinuousClock.now

    func record(log: ExecLog, id: String, box: String) {
        lock.lock()
        defer { lock.unlock() }
        self.log = log
        self.id = id
        self.box = box
    }

    /// The output filter of a terminal session, or of a plain exec that prints on this Mac's
    /// terminal: its reset is written when the program ends (to `resetOn`, when that is a
    /// terminal), and with `clearAfter` the window is cleared after it.
    func filter(_ filter: TerminalOutputFilter, clearAfter: Bool = false, resetOn descriptor: Int32 = STDOUT_FILENO) {
        lock.lock()
        defer { lock.unlock() }
        outputFilter = filter
        resetDescriptor = descriptor
        self.clearAfter = clearAfter
    }

    /// The session's clipboard gate: the end line says how many requests it took and refused.
    func clipboard(_ gate: ClipboardGate) {
        lock.lock()
        defer { lock.unlock() }
        clipboardGate = gate
    }

    func started(guestPid: Int32) {
        lock.lock()
        defer { lock.unlock() }
        self.guestPid = guestPid
    }

    /// A program of the run waits on a permission prompt: a notice line in the exec log now,
    /// and the prompt again in the end line.
    func prompted(_ notice: GuestNotice, stopped: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let what = notice.serviceDescription
        guard notices.admit(what, stopped: stopped) else {
            return
        }
        if let log, let id {
            log.append(ExecLog.Entry(id: id, event: .notice, time: Date(), guestPid: notice.pid, prompt: what, service: notice.service,
                                     program: notice.program, stopped: stopped ? true : nil))
        }
    }

    /// Raw mode on stdin, when it is a terminal: no echo, no line editing, no signals from keys,
    /// no output processing (the guest's terminal does all that).
    func enterRawMode() {
        lock.lock()
        defer { lock.unlock() }
        var settings = termios()
        guard isatty(STDIN_FILENO) == 1, tcgetattr(STDIN_FILENO, &settings) == 0 else {
            return
        }
        savedTerminal = settings
        cfmakeraw(&settings)
        _ = tcsetattr(STDIN_FILENO, TCSADRAIN, &settings)
    }

    /// Gives the local terminal its settings back (also done by `exit`).
    func restoreTerminal() {
        lock.lock()
        defer { lock.unlock() }
        restoreLocked()
    }

    /// Turns off what the program left on in the Mac's terminal (mouse reports, the alternate
    /// screen, a hidden cursor), clears the window when asked to (after the reset, so on the
    /// main screen, and before anything is said about the session: an error or the notices of
    /// `exit` are the first lines of the empty window), then gives the terminal its settings
    /// back. TCSAFLUSH: input not read yet is discarded, so an answer the terminal typed to a
    /// query the program sent just before it ended does not land in the Mac's shell.
    private func restoreLocked() {
        if var reset = outputFilter?.resetSequence(), isatty(resetDescriptor) == 1 {
            if clearAfter {
                reset += TerminalOutputFilter.clearSequence(rows: Int(ExecRunner.localTerminalSize().rows))
            }
            // One plain write, errors ignored: writeAll comes back to `exit` on EPIPE.
            _ = reset.withUnsafeBytes { write(resetDescriptor, $0.baseAddress!, $0.count) }
        }
        outputFilter = nil
        if var saved = savedTerminal {
            _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved)
            savedTerminal = nil
        }
    }

    func exit(_ status: Int32) -> Never {
        // Never unlocked: a second thread arriving here waits for the process to end.
        lock.lock()
        let wasRaw = savedTerminal != nil
        restoreLocked()
        if wasRaw {
            // A full-screen program may have drawn over the notices: say it again, now that the
            // terminal is ours.
            if !notices.prompts.isEmpty {
                // One plain write, errors ignored: writeAll would come back here on EPIPE and
                // wait forever on the lock this thread holds.
                let text = "agent-vm: while it ran, a program waited on \(notices.prompts.joined(separator: ", ")) (see `agent-vm box execlog \(box ?? "<box>")`)\n"
                _ = Array(text.utf8).withUnsafeBytes { write(STDERR_FILENO, $0.baseAddress!, $0.count) }
            }
            if let refusals = clipboardGate?.refusals, refusals > 0 {
                let text = "agent-vm: \(refusals == 1 ? "1 request" : "\(refusals) requests") from the box to put text on the clipboard "
                    + "\(refusals == 1 ? "was" : "were") refused: nothing had been typed or clicked in the session just before, or too many came at once\n"
                _ = Array(text.utf8).withUnsafeBytes { write(STDERR_FILENO, $0.baseAddress!, $0.count) }
            }
        }
        if clipboardGate != nil {
            ExecRunner.finishCopying()
        }
        if let log, let id {
            let elapsed = (ContinuousClock.now - began).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            log.append(ExecLog.Entry(id: id, event: .end, time: Date(), guestPid: guestPid, status: status,
                                     seconds: (seconds * 1000).rounded() / 1000, prompts: notices.prompts.isEmpty ? nil : notices.prompts,
                                     clipboardWrites: clipboardGate.flatMap { $0.count > 0 ? $0.count : nil },
                                     clipboardRefusals: clipboardGate.flatMap { $0.refusals > 0 ? $0.refusals : nil },
                                     noticesNotLogged: notices.notLogged > 0 ? notices.notLogged : nil))
        }
        Darwin.exit(status)
    }
}
