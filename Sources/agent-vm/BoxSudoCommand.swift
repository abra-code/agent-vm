// Sources/agent-vm/BoxSudoCommand.swift
//
// `agent-vm box sudo <name> [status|on|off]`: passwordless sudo for the user of one Linux box,
// until it stops or, with --keep, until it is turned off (BoxSudo). For setting a box up by
// hand, and for testing an installer that runs sudo itself, as a Linux user with sudo runs it.

import AgentVMKit
import ArgumentParser
import Darwin
import Foundation

extension BoxCommand {
    struct Sudo: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Give a Linux box's user sudo without a password for a while, or take it away.",
            discussion: """
                on puts the rule of Recipes/linux-sudo in place in a running box, in a file of \
                its own (\(BoxSudoRule.path)): every program in the box can then become root. \
                It lasts until the box stops; with --keep, until `box sudo <name> off`. off takes \
                the rule away, at once in a running box, at its next start in a stopped one. \
                status (the default) says whether it is on. `box list` and `box status` show it too.

                Turning sudo off does not make the box trustworthy again: while it was on, any \
                program could have left a way back to root. So the box's record keeps "had root" \
                until `box recreate`, which makes the box again from its image. Each change is in \
                `box events`. A box whose image was built with Recipes/linux-sudo has sudo from \
                its image whatever this command says. Linux boxes only: a macOS box's user is an \
                administrator whose password never enters the box.
                """)

        enum Action: String, ExpressibleByArgument, CaseIterable {
            case status
            case on
            case off
        }

        @Argument(help: "The box name.")
        var name: String

        @Argument(help: "status, on or off.")
        var action: Action = .status

        @Flag(name: .long, help: "With on: keep the rule when the box starts again.")
        var keep = false

        @OptionGroup var options: StoreOptions

        func validate() throws {
            if keep && action != .on {
                throw ValidationError("--keep applies to on")
            }
        }

        /// What --json prints: the box's name and its sudo status.
        struct Result: Encodable {
            var box: String
            var sudo: BoxSudoStatus
        }

        func run() throws {
            var box = try options.boxStore.box(named: name)
            guard box.record.effectiveGuest == .linux else {
                throw ValidationError("box \(name) is a macOS box: its user is an administrator whose password never enters the box, and box sudo is for Linux boxes")
            }
            switch action {
            case .status:
                break
            case .on:
                box = try turnOn(box)
            case .off:
                box = try turnOff(box)
            }
            let image = List.Entry.image(of: box, in: options.imageStore)
            let status = BoxSudoStatus(box.record, running: box.isRunning, image: image)
            if options.json {
                try Output.json(Result(box: box.name, sudo: status))
                return
            }
            for line in Self.lines(box, status, action: action) {
                print(line)
            }
        }

        /// The rule in place, the record first: a run that ends halfway leaves "had root" said.
        private func turnOn(_ box: Box) throws -> Box {
            guard box.isRunning else {
                throw AgentVMError.boxNotRunning(box.name)
            }
            // Only once it is ready: a starting box's supervisor settles the rule from the
            // record it read at its start (BoxSupervisor.settleSudo), and could clear a grant
            // written now while the rule written after it stays.
            let state = BoxStatus.of(box).state
            guard state == .running else {
                if state == .stopped {
                    throw AgentVMError.boxNotRunning(box.name)
                }
                throw AgentVMError.boxBusy(box.name, reason: "it is \(state.rawValue), and sudo can be turned on once it runs")
            }
            let detail = keep ? "on, kept across restarts" : "on until the box stops"
            let previous = box.record.sudo
            let updated = try options.boxStore.updateSudo(named: box.name, to: BoxSudo(since: previous?.since ?? Date(), keep: keep),
                                                          stopped: false, detail: detail)
            do {
                let request = GuestRequest(op: .exec, argv: ["/bin/sh", "-c", BoxSudoRule.writeScript(path: BoxSudoRule.path)],
                                           env: [BoxSudoRule.userVariable: box.record.userName], cwd: "/", user: "root")
                try Self.guestRun(box, request, what: "put the sudo rule in place")
                try Self.guestRun(box, GuestRequest(op: .exec, argv: ["/bin/sh", "-c", BoxSudoRule.checkScript], cwd: "/", user: box.record.userName),
                                  what: "check that \(box.record.userName) is root through sudo without a password")
            } catch {
                // A rule the write refused is gone already (the script removes it, a rule that
                // was there before too), and one that does not work is taken away: the record
                // says off, and still says "had root".
                if (try? Self.guestRun(box, GuestRequest(op: .exec, argv: ["/bin/sh", "-c", BoxSudoRule.removeScript], cwd: "/", user: "root"), what: "take the rule away")) == nil {
                    Stderr.write("warning: the sudo rule may still be in box \(box.name); its next start takes it away (`agent-vm box stop \(box.name)`, then `box start`)\n")
                }
                _ = try? options.boxStore.updateSudo(named: box.name, to: nil, stopped: false, detail: "off: turning it on failed")
                throw error
            }
            return updated
        }

        /// The rule away from a running box at once; a stopped box's goes at its next start.
        /// A rule at its path that the record does not name (written by hand) goes too.
        private func turnOff(_ box: Box) throws -> Box {
            if !box.isRunning {
                // Off already: its start takes away anything at the rule's path.
                guard box.record.sudo != nil else {
                    return box
                }
                do {
                    return try options.boxStore.updateSudo(named: box.name, to: nil, stopped: true, detail: "off (the box was stopped; the rule goes at its start)")
                } catch AgentVMError.boxRunning {
                    // It started meanwhile: taken away from the running box below.
                }
            }
            let removed = try Self.guestRun(box, GuestRequest(op: .exec, argv: ["/bin/sh", "-c", BoxSudoRule.removeScript], cwd: "/", user: "root"),
                                            what: "take the sudo rule away")
            let current = try options.boxStore.box(named: box.name)
            if current.record.sudo != nil {
                return try options.boxStore.updateSudo(named: box.name, to: nil, stopped: false, detail: "off")
            }
            if removed.trimmingCharacters(in: .whitespacesAndNewlines) == "removed" {
                BoxEventLog(url: current.eventsLogURL).append(.init(.sudo, detail: "off: removed \(BoxSudoRule.path), which the record did not name"))
            }
            return current
        }

        /// Runs `request` in the running box through its supervisor; throws unless it exits 0.
        /// Returns what it printed.
        @discardableResult
        static func guestRun(_ box: Box, _ request: GuestRequest, what: String) throws -> String {
            let (control, guest, _) = try ControlClient.openGuest(path: box.controlSocketPath)
            defer {
                close(guest)
                close(control)
            }
            var timeout = timeval(tv_sec: 30, tv_usec: 0)
            _ = setsockopt(guest, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            // A limit on the whole answer too: a read's alone is met by a byte now and then.
            let result = try GuestClient.capture(guest, request, within: .seconds(60))
            guard result.report == ExitReport(status: 0) else {
                throw AgentVMError.guestCommandFailed(command: what, status: result.report.shellStatus,
                                                      output: Printable.line((result.stderr + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines), limit: 500))
            }
            return result.stdout
        }

        /// The status for a person, after `action`.
        static func lines(_ box: Box, _ status: BoxSudoStatus, action: Action) -> [String] {
            let user = box.record.userName
            var lines: [String] = []
            if status.on {
                let until = status.keep ? "kept across restarts" : "until the box stops"
                lines.append("Box \(box.name): sudo without a password for \(user)\(status.since.map { " since \(Output.time($0))" } ?? ""), \(until).")
                if action == .on {
                    lines.append("  Every program in the box can now become root. `agent-vm box sudo \(box.name) off` takes the rule away;")
                    lines.append("  only `agent-vm box recreate \(box.name)` makes the box clean again.")
                }
            } else if box.record.sudo != nil && !box.isRunning {
                lines.append("Box \(box.name): sudo is off; the rule from its last run goes when it starts.")
            } else {
                lines.append("Box \(box.name): sudo is off\(action == .off && !box.isRunning ? "; a rule left in it goes when it starts" : "").")
            }
            if status.image {
                lines.append("  Its image \(box.record.image) was built with Recipes/\(BoxSudoRule.imageRecipeName): \(user) has sudo from it, whatever box sudo says.")
            }
            if status.hadRoot && !status.on {
                lines.append("  It had root through box sudo: what a program left then may still be there; `agent-vm box recreate \(box.name)` makes it clean.")
            }
            return lines
        }
    }
}
