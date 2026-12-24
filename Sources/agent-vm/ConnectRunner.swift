// Sources/agent-vm/ConnectRunner.swift
//
// The work of `agent-vm connect` (avm). Checks come in a fixed order, so the same mistake
// always gives the same status: the options (ArgumentParser, 64), then what the command line
// names (the box, the agent), then the folder, then what there is to offer, then the terminal.
// Then the box is chosen (or taken): an existing one, or a new one from an image, temporary or
// kept. What to run is chosen (or taken; ConnectAgents), the questions asked (an agent's
// secret, its hosts), the steps planned (ConnectPlanner), and each performed with a line
// saying so: create a new box, start the box when it is not running, check the agent is
// installed, share the folder, snapshot it when shared read-write, run the session as a child
// `agent-vm exec --tty` (SessionChild), stop and delete a temporary box, then report what
// changed and keep or undo it (ConnectReport). connect stops and deletes only the temporary box
// it created in this run.

import AgentVMKit
import Darwin
import Foundation
import TerminalUI

/// Why connect ends before or instead of a session; each says what to do about it.
enum ConnectError: Error, CustomStringConvertible {
    /// A picker was needed and stdin or stdout is not a terminal.
    case pickerNeedsTerminal(name: String)
    /// The launch picker was needed and stdin or stdout is not a terminal.
    case launchNeedsTerminal
    /// --agent names no usable agent.
    case unknownAgent(id: String, known: [String], problem: AgentCatalog.Problem?, name: String)
    /// The agent's command is not in the box.
    case agentNotInstalled(agent: AgentEntry, box: Box, name: String)
    /// The person said no to their own agent entry.
    case agentDeclined(agent: AgentEntry)
    /// A session was asked for and stdin or stdout is not a terminal.
    case sessionNeedsTerminal
    /// No box and no usable image to offer.
    case nothingToOffer
    /// No VM slot for the start; the running boxes are named.
    case noFreeSlot(String)
    /// --refresh: the image's tools update failed; the image is as it was.
    case refreshFailed(image: String, message: String, status: Int32)
    /// The image's guest daemon cannot run a terminal session.
    case imageNeedsUpdate(String)
    /// A named temporary box that is not running.
    case temporaryNotRunning(box: String, name: String)
    /// The folder cannot be shared.
    case unsuitableFolder(AgentVMError)
    /// The box's supervisor refused the share (another folder is in use there).
    case shareRefused(message: String, box: String)
    /// No snapshot could be taken, and the person did not go on without one.
    case noSnapshot(project: String)
    /// Escape or Control-C in a picker or a question.
    case canceled
    /// A signal ended a picker or a question.
    case interrupted(Int32)
    /// Anything else, with the library's message.
    case failed(Error)

    var description: String {
        switch self {
        case let .pickerNeedsTerminal(name):
            let words = name == "avm" ? "avm" : "agent-vm connect"
            return "choosing needs a terminal; name a box (\(words) <box>) or an image (\(words) new <image>); \(words) list shows them"
        case .launchNeedsTerminal:
            return "choosing what to run needs a terminal; name it: --agent <id>, --shell, or a command after --"
        case let .unknownAgent(id, known, problem, name):
            let words = name == "avm" ? "avm" : "agent-vm connect"
            if let problem {
                return "agent \(id) cannot be used: \(problem.path): \(problem.reason)"
            }
            return "no agent \(id); \(words) agents lists them\(known.isEmpty ? "" : ": " + known.joined(separator: ", "))"
        case let .agentNotInstalled(agent, box, name):
            let words = name == "avm" ? "avm" : "agent-vm connect"
            var text = "\(agent.name) (\(agent.command[0])) is not installed in box \(box.name) (image \(box.record.image)); use an image built with Recipes/agent-clis, or install it in a kept box (\(words) \(box.name) --shell"
            if let install = agent.install {
                text += ", then \(install)"
            }
            text += ")\nwhen it is installed outside the login shell's PATH, run it by its path: \(words) \(box.name) -- /path/to/\(agent.command[0])"
            return text
        case .sessionNeedsTerminal:
            return "the session runs on this terminal, and stdin or stdout is not one; from a script use agent-vm exec --box <box> -- <program>"
        case .nothingToOffer:
            return "no boxes and no ready images; build an image first (agent-vm image create, see the README)"
        case let .noFreeSlot(message):
            return message
        case let .refreshFailed(image, _, status) where status > 128:
            // A cancel: the update said so itself.
            return "the tools update of image \(image) was canceled: the image is as it was, and no box was made"
        case let .refreshFailed(image, message, _):
            // The update's own words (they begin with "Error:"), then what it means here.
            let said = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(said.isEmpty ? "the tools update of image \(image) failed" : said)\nimage \(image) is as it was, and no box was made; without --refresh the box is made from it as it is"
        case let .agentDeclined(agent):
            return "nothing was run: \(agent.name) (\(agent.path)) was not agreed to"
        case let .imageNeedsUpdate(image):
            return "image \(image)'s agent-vm-guest cannot run terminal sessions; update it with agent-vm image update \(image) --guest"
        case let .temporaryNotRunning(box, name):
            let words = name == "avm" ? "avm" : "agent-vm connect"
            return "box \(box) is a temporary box that is not running, so it is not started again; make a new one with \(words) new <image>"
        case let .unsuitableFolder(error):
            return "\(error); share another folder with --project, or none with --no-project"
        case let .shareRefused(message, box):
            // A second line: a session left running (a terminal window closed without ending
            // it, for example) is found in the exec log.
            return "\(message)\nprograms with no end recorded in agent-vm box execlog \(box) may still be running"
        case let .noSnapshot(project):
            return "nothing was run: no snapshot of \(ConnectRunner.tilde(project)); --no-snapshot runs without one"
        case .canceled, .interrupted:
            return ""
        case let .failed(error):
            return "\(error)"
        }
    }

    var status: Int32 {
        switch self {
        case .pickerNeedsTerminal, .sessionNeedsTerminal, .launchNeedsTerminal, .unknownAgent:
            return 64
        case .canceled:
            return 130
        case .noFreeSlot:
            return AgentVMError.noFreeVMSlotStatus
        case let .refreshFailed(_, _, status):
            // A cancel of the update (Control-C reaches it too) ends connect the same way.
            return status > 128 ? status : 1
        case let .interrupted(signal):
            return 128 + signal
        case let .failed(error):
            if case AgentVMError.noFreeVMSlot? = error as? AgentVMError {
                return AgentVMError.noFreeVMSlotStatus
            }
            return 1
        default:
            return 1
        }
    }
}

struct ConnectRunner {
    var options: ConnectOptions
    var root: URL
    /// "avm" or "agent-vm connect": the prefix of messages and the words in hints.
    var invokedAs: String
    /// `connect new`: the new box; nil for `connect to`.
    var newBox: NewBox?

    /// What `connect new` names: the image, the kept box's name (nil: temporary), and the new
    /// box's rules, CPUs and memory.
    struct NewBox {
        var image: String
        var name: String?
        var allow: [String]
        var cpus: Int?
        var memoryBytes: UInt64?
        /// Update the image's tools first (--refresh).
        var refresh = false
    }

    /// Where the session runs.
    enum Place {
        case existing(Box, BoxStatus)
        /// A new box from `image`; `name` nil: temporary.
        case new(image: GoldenImage, name: String?)
    }

    var boxStore: BoxStore {
        return BoxStore(root: root)
    }

    var imageStore: ImageStore {
        return ImageStore(root: root)
    }

    /// Connects and exits with the session's status, or with the status of what stopped it.
    func run(boxName: String?) -> Never {
        let status: Int32
        do {
            status = try connect(boxName: boxName)
        } catch let error as ConnectError {
            say(error)
            status = error.status
        } catch let error as TerminalUIError {
            let mapped = Self.connectError(error)
            say(mapped)
            status = mapped.status
        } catch {
            let wrapped = ConnectError.failed(error)
            say(wrapped)
            status = wrapped.status
        }
        exit(status)
    }

    /// `connect list`: what the picker would offer, and the choice remembered for the folder.
    func list(json: Bool, project path: String?) throws {
        var project: String?
        var problem: String?
        do {
            project = try ProjectShare.validated(path ?? ProjectShare.currentFolder(), storeRoot: root, readOnly: options.readOnly)
        } catch let error as AgentVMError {
            guard case let .unsuitableProject(_, reason) = error else {
                throw error
            }
            problem = reason
        }
        BoxCommand.GC.collect(boxStore)
        let offers = try self.offers()
        let images = try imageOffers()
        let remembered = project.flatMap { ConnectChoices(store: root).choice(for: $0) }
        if json {
            try Output.json(ConnectPickers.ListJSON(project: project, projectProblem: problem, remembered: remembered,
                                                    boxes: offers.map(ConnectPickers.BoxEntry.init),
                                                    images: images.map(ConnectPickers.ImageEntry.init)))
            return
        }
        for line in ConnectPickers.listLines(offers, images: images, project: project, projectProblem: problem, remembered: remembered) {
            print(line)
        }
    }

    private func connect(boxName: String?) throws -> Int32 {
        let terminal = Terminal()
        // What the command line names: the box, or the image and the new box's name.
        var named: Box?
        if let boxName {
            let box = try boxStore.box(named: boxName)
            if box.record.disposable == true && !box.isRunning {
                throw ConnectError.temporaryNotRunning(box: box.name, name: invokedAs)
            }
            named = box
        }
        var namedImage: GoldenImage?
        if let newBox {
            let image = try imageStore.image(named: newBox.image)
            try Self.checkUsable(image)
            if let name = newBox.name {
                if (try? boxStore.box(named: name)) != nil {
                    throw AgentVMError.boxExists(name)
                }
                try boxStore.checkNewName(name)
            }
            // Rules and packs checked before anything is made.
            let network = BoxNetwork(mode: .allowlist, allow: newBox.allow)
            _ = try CompiledPolicy(network, packs: try NetworkPacks.needed(for: network, store: root))
            namedImage = image
        }
        let catalog = AgentCatalog.load(store: root)
        var namedAgent: AgentEntry?
        if let id = options.agent {
            guard let agent = catalog.entry(id: id) else {
                if catalog.problems[id] == nil {
                    // An unusable built-in file or user folder may be why: said above the error.
                    warnAbout(catalog)
                }
                throw ConnectError.unknownAgent(id: id, known: catalog.entries.map(\.id), problem: catalog.problems[id], name: invokedAs)
            }
            namedAgent = agent
        }
        let project = try resolveProject(terminal)
        BoxCommand.GC.collect(boxStore)
        let choices = ConnectChoices(store: root)
        let remembered = project.flatMap { choices.choice(for: $0) }
        if options.namedLaunch == nil && namedAgent == nil {
            warnAbout(catalog)
        }
        // What to snapshot: the command line's word, else what is remembered for the folder,
        // which the box list shows and Tab changes there.
        var snapshot = options.namedSnapshot ?? remembered?.snapshot ?? .whole
        var snapshotSeen = options.namedSnapshot != nil

        boxes: while true {
            var place: Place
            let chosenInPicker: Bool
            if let named {
                place = .existing(named, BoxStatus.of(named))
                chosenInPicker = false
            } else if let namedImage {
                place = .new(image: namedImage, name: newBox?.name)
                chosenInPicker = false
            } else {
                guard let chosen = try choosePlace(project: project, remembered: remembered, snapshot: &snapshot, terminal: terminal) else {
                    continue
                }
                place = chosen
                chosenInPicker = true
                snapshotSeen = true
            }
            // A new temporary box's name, chosen once and free now.
            var temporaryName: String?
            if case .new(let image, nil) = place {
                temporaryName = try freeTemporaryName(image: image.name)
            }

            // What to run; an agent found missing after it was chosen in the launch picker
            // shows that picker again, with what the probe found.
            var probed: Set<String>?
            while true {
                let boxName: String
                let temporary: Bool
                var runningBox: Box?
                switch place {
                case let .existing(box, status):
                    boxName = box.name
                    temporary = box.record.disposable == true
                    runningBox = status.state == .running ? box : nil
                case let .new(_, name):
                    boxName = name ?? temporaryName ?? ""
                    temporary = name == nil
                }
                // A named box skipped the list of boxes, so the list of what to run has the
                // snapshot setting.
                var shown: SnapshotChoice? = chosenInPicker || project == nil ? nil : snapshot
                let (launch, launchChosenInPicker) = try chooseLaunch(boxName: boxName, temporary: temporary, runningBox: runningBox,
                                                                      catalog: catalog, namedAgent: namedAgent,
                                                                      remembered: remembered?.launch, probed: &probed, project: project,
                                                                      snapshot: &shown, terminal: terminal)
                if let shown, launchChosenInPicker {
                    snapshot = shown
                    snapshotSeen = true
                }
                if !options.dryRun && !terminal.isInteractive {
                    throw ConnectError.sessionNeedsTerminal
                }
                let target: ConnectTarget
                var existing: Box?
                switch place {
                case let .existing(box, _):
                    target = .box(box.name)
                    existing = box
                case let .new(image, name):
                    target = name.map { .newKept(image: image.name, name: $0) } ?? .newTemporary(image: image.name)
                }
                let request = ConnectRequest(target: target, launch: launch, project: project, readOnly: options.readOnly,
                                             snapshot: snapshot != .none, secrets: options.secrets, env: options.env,
                                             extraAllow: newBox?.allow ?? [], cpus: newBox?.cpus, memoryBytes: newBox?.memoryBytes,
                                             refresh: newBox?.refresh ?? false, clipboard: !options.noClipboard,
                                             gitSnapshot: snapshot == .git, stop: options.stop)
                // A remembered choice that was neither named nor shown in the list is said:
                // less than the whole folder must never be a surprise.
                if !snapshotSeen, snapshot != .whole, let project, !options.readOnly {
                    snapshotSeen = true
                    print("Snapshot of \(Self.tilde(project)): \(snapshot.words), as remembered for this folder (--whole-snapshot\(snapshot == .git ? ", --no-snapshot" : ", --git-snapshot") or Tab in the list of boxes changes it)")
                }
                var (facts, secretEntries) = try self.facts(for: launch, box: existing, running: runningBox != nil, probed: probed)
                facts.temporaryName = temporaryName
                let steps = ConnectPlanner.steps(for: request, facts: facts)
                if options.dryRun {
                    print("\(invokedAs) would:")
                    for step in steps {
                        // One line each: an agent's words may hold line ends.
                        print("  " + Printable.line(step.text))
                    }
                    return 0
                }
                do {
                    // The questions first (a secret, the hosts); then the steps again, with
                    // what the answers changed.
                    let answered = try ask(steps, launch: launch, facts: facts, secretEntries: secretEntries, boxName: boxName, terminal: terminal)
                    let rest = ConnectPlanner.steps(for: request, facts: answered).filter { !$0.isQuestion }
                    return try perform(rest, existing: existing, request: request, remembered: remembered, terminal: terminal)
                } catch let error as ConnectError {
                    switch error {
                    case .agentDeclined where launchChosenInPicker:
                        // The list of what to run again.
                        say(error)
                        continue
                    case .agentNotInstalled where launchChosenInPicker:
                        say(error)
                        // A kept box made meanwhile is an existing box now; a temporary one
                        // was deleted, and is made again.
                        if let box = try? boxStore.box(named: boxName) {
                            place = .existing(box, BoxStatus.of(box))
                        }
                        probed = nil
                        continue
                    case .shareRefused where chosenInPicker, .noFreeSlot where chosenInPicker:
                        // Another box may do; the list again, with the reason above it.
                        say(error)
                        continue boxes
                    default:
                        throw error
                    }
                } catch AgentVMError.boxDisposed(let name) where chosenInPicker {
                    BoxCommand.GC.collect(boxStore)
                    say(ConnectError.failed(AgentVMError.boxDisposed(name)))
                    continue boxes
                }
            }
        }
    }

    /// The box list: an existing box, or a new temporary or kept box (then the image list, and
    /// for a kept box its name). Nil: choose again.
    private func choosePlace(project: String?, remembered: ConnectChoice?, snapshot: inout SnapshotChoice, terminal: Terminal) throws -> Place? {
        let offers = try self.offers()
        let images = try imageOffers()
        let usable = images.filter { $0.reason == nil }
        if offers.isEmpty && usable.isEmpty {
            throw ConnectError.nothingToOffer
        }
        guard terminal.isInteractive else {
            for line in ConnectPickers.listLines(offers, images: images, project: project, projectProblem: nil, remembered: remembered) {
                print(line)
            }
            throw ConnectError.pickerNeedsTerminal(name: invokedAs)
        }
        let (sections, selected) = ConnectPickers.boxSections(offers, newBoxes: !usable.isEmpty, project: project, remembered: remembered)
        let context = ConnectScreen.context(project: project)
        let setting = project.map { _ in
            ConnectPickers.snapshotSetting(named: options.namedSnapshot, readOnly: options.readOnly, current: snapshot)
        }
        let (id, settingIndex) = try ConnectScreen.picker("Choose a box", plainTitle: "AgentVM - " + context, context: context, sections: sections,
                                                          selected: selected, setting: setting, terminal: terminal).choose(on: terminal)
        snapshot = chosenSnapshot(settingIndex, of: setting, current: snapshot)
        switch id {
        case ConnectPickers.newTemporaryID, ConnectPickers.newKeptID:
            // Escape in the image list or at the name goes back to the box list.
            do {
                return try chooseNewBox(temporary: id == ConnectPickers.newTemporaryID, project: project, remembered: remembered,
                                        terminal: terminal)
            } catch TerminalUIError.canceled {
                return nil
            }
        default:
            guard let offer = offers.first(where: { $0.box.name == id }) else {
                return nil
            }
            print("Box \(offer.box.name)")
            return .existing(offer.box, offer.status)
        }
    }

    /// What a list's snapshot setting was left at (`current` when the list had none, or one
    /// that could not be changed). The list is erased: what is left says a change, and anything
    /// less than the whole folder.
    func chosenSnapshot(_ index: Int?, of setting: PickerSetting?, current: SnapshotChoice) -> SnapshotChoice {
        guard let index, let setting, setting.values.count > 1 else {
            return current
        }
        let chosen = SnapshotChoice.allCases[index]
        if chosen != current || chosen != .whole {
            print("Snapshot: \(chosen.words)")
        }
        return chosen
    }

    /// The image list, and for a kept box its name. Nil: choose again.
    private func chooseNewBox(temporary: Bool, project: String?, remembered: ConnectChoice?, terminal: Terminal) throws -> Place? {
        let images = try imageOffers()
        let (imageSections, imageSelected) = ConnectPickers.imageSections(images, remembered: remembered?.image)
        let title = temporary ? "New temporary box (deleted when you leave) from an image" : "New kept box from an image"
        let name = try ConnectScreen.picker(title, context: ConnectScreen.context(project: project), sections: imageSections,
                                            selected: imageSelected, escape: "back", terminal: terminal).run(on: terminal)
        guard let image = images.first(where: { $0.image.name == name })?.image else {
            return nil
        }
        print("Image \(image.name)")
        if temporary {
            return .new(image: image, name: nil)
        }
        let existing = Set(((try? boxStore.list().boxes) ?? []).map(\.name))
        let limit = boxStore.maxBoxNameLength
        let suggested = ConnectPlanner.suggestedBoxName(project: project, image: image.name, existing: existing, maxLength: limit)
        let boxName = try LineInput(prompt: "Name of the new box: ", initial: suggested) { name in
            guard ImageStore.isValidName(name) else {
                return "a box name is letters, digits, \".\", \"_\" and \"-\", starting with a letter or digit, at most 63"
            }
            guard name.utf8.count <= limit else {
                return "a box name can have at most \(limit) characters in this store (the path of the box's control socket is limited)"
            }
            // The disk ignores case: another box's name in other case is taken too.
            guard let other = existing.first(where: { $0.lowercased() == name.lowercased() }) else {
                return nil
            }
            return other == name ? "box \(name) already exists" : "box \(other) already exists, and \(name) differs from it in case only"
        }.run(on: terminal)
        return .new(image: image, name: boxName)
    }

    /// A new box can be made from `image`: it is ready, and its guest daemon runs terminal
    /// sessions.
    static func checkUsable(_ image: GoldenImage) throws {
        guard image.record.state == .ready else {
            throw AgentVMError.wrongImageState(name: image.name, state: image.record.state.rawValue, operation: "create a box from")
        }
        guard (image.record.guestFeatures ?? []).contains(GuestFeature.terminal) else {
            throw ConnectError.imageNeedsUpdate(image.name)
        }
    }

    /// A temporary box's name no box has: three tries with random hex.
    private func freeTemporaryName(image: String) throws -> String {
        let existing = Set(((try? boxStore.list().boxes) ?? []).map(\.name))
        let limit = boxStore.maxBoxNameLength
        for _ in 0..<3 {
            let name = ConnectPlanner.temporaryName(image: image, random: UInt32.random(in: 0...0xFF_FFFF), maxLength: limit)
            if !existing.contains(name) {
                // A store that leaves fewer than 12 characters: refused now, not after --refresh.
                try boxStore.checkNameLength(name)
                return name
            }
        }
        throw AgentVMError.boxExists(ConnectPlanner.temporaryName(image: image, random: 0, maxLength: limit))
    }

    /// The ready images, each usable or with why not.
    private func imageOffers() throws -> [ConnectPickers.ImageOffer] {
        let (images, problems) = try imageStore.list()
        for problem in problems {
            warn(problem)
        }
        return images.filter { $0.record.state == .ready }.map { image in
            let terminal = (image.record.guestFeatures ?? []).contains(GuestFeature.terminal)
            return ConnectPickers.ImageOffer(image: image, reason: terminal ? nil : "needs agent-vm image update \(image.name) --guest")
        }
    }

    /// The message when no VM slot is free: the running boxes, and how to stop one.
    private func noSlotMessage() -> String {
        let limit = HostReport.macOSGuestLimit
        var running: [String] = []
        // Linux boxes take no slot: the limit is on macOS guests.
        for box in ((try? boxStore.list().boxes) ?? []) where box.isRunning && box.record.effectiveGuest == .macOS {
            let status = BoxStatus.of(box)
            var notes: [String] = []
            if let execs = status.activeExecs, execs > 0 {
                notes.append("\(execs) program\(execs == 1 ? "" : "s") running")
            }
            if let owner = status.ownerPid {
                notes.append("stops when process \(owner) exits")
            }
            running.append(box.name + (notes.isEmpty ? "" : " (" + notes.joined(separator: ", ") + ")"))
        }
        var text = "no free VM slot: macOS runs at most \(limit) macOS virtual machines at once; running now: "
        text += running.isEmpty ? "none of your boxes" : running.joined(separator: ", ")
        if running.count < limit {
            text += running.isEmpty ? ", so \(limit) in another application" : ", and \(limit - running.count) in another application"
        }
        return text + "; stop one (agent-vm box stop <name>) and try again"
    }

    /// The folder to share, canonical; nil with --no-project, or when the person agreed to go
    /// on without the current folder, which cannot be shared.
    private func resolveProject(_ terminal: Terminal) throws -> String? {
        if options.noProject {
            return nil
        }
        do {
            return try ProjectShare.validated(options.project ?? ProjectShare.currentFolder(), storeRoot: root, readOnly: options.readOnly)
        } catch let error as AgentVMError {
            guard case let .unsuitableProject(path, reason) = error else {
                throw ConnectError.failed(error)
            }
            // Asked only for the current folder: a folder named with --project is what the
            // person wants shared, and nothing else will do.
            if options.project == nil && !options.dryRun && terminal.isInteractive {
                // The reason on a line of its own: the question stays short enough for its keys to
                // show on a narrow terminal.
                print("\(Self.tilde(path)) cannot be shared: \(reason)")
                if try Confirm("Connect without sharing a folder?", defaultAnswer: true).run(on: terminal) {
                    return nil
                }
            }
            throw ConnectError.unsuitableFolder(error)
        }
    }

    /// Every box with its status (one question per running box), as offered.
    private func offers() throws -> [ConnectPickers.Offer] {
        let (boxes, problems) = try boxStore.list()
        for problem in problems {
            warn(problem)
        }
        return ConnectPickers.offers(boxes.map { ($0, BoxStatus.of($0)) })
    }

    private func perform(_ steps: [ConnectStep], existing: Box?, request: ConnectRequest, remembered: ConnectChoice?,
                         terminal: Terminal) throws -> Int32 {
        let sessions = SessionStore(root: root)
        var box = existing
        // The temporary box this run created, until it is stopped and deleted; `started` once
        // its start succeeded.
        var temporary: Box?
        var started = false
        var session: Session?
        var outcome: SessionChild.Outcome?
        // The kept box was stopped after the session, or the reason it runs on was said.
        var boxSettled = false
        do {
            for step in steps {
                switch step {
                case let .refresh(image):
                    // Asked for by the person, so a failure stops here: the box they wanted
                    // is one with the tools updated.
                    // Signals are held meanwhile and passed on to the update (RefreshProgress),
                    // which shuts its virtual machine down and says so. Were connect to exit
                    // first, the update's next line would find its pipe closed and SIGPIPE
                    // would end it halfway.
                    let executable = try AskpassEntry.executablePath()
                    let (result, signal) = SignalHold.around {
                        try RefreshProgress.run(image: image, executable: executable, terminal: terminal)
                    }
                    let ended = try result.get()
                    if ended.status == AgentVMError.noFreeVMSlotStatus {
                        throw ConnectError.noFreeSlot(noSlotMessage())
                    }
                    guard ended.status == 0 else {
                        throw ConnectError.refreshFailed(image: image, message: ended.error, status: ended.status)
                    }
                    if let signal {
                        // The update was done before the signal could stop it: no box.
                        return 128 + signal
                    }
                case let .create(name, image, allow, isTemporary, cpus, memoryBytes):
                    print(isTemporary ? "Creating box \(name) from \(image) (temporary: deleted when you leave)" : "Creating box \(name) from \(image)")
                    // What the new box may reach is decided here, by the agent's entry and
                    // --allow, with no question: said every time.
                    print(allow.isEmpty ? "  it allows no hosts (agent-vm box network \(name) --allow <rule> adds one)" : "  it allows: \(allow.joined(separator: ", "))")
                    let golden = try imageStore.image(named: image)
                    let created = try boxStore.create(name: name, from: golden, imageStore: imageStore, cpuCount: cpus, memoryBytes: memoryBytes,
                                                      network: BoxNetwork(mode: .allowlist, allow: allow), disposable: isTemporary)
                    box = created
                    if isTemporary {
                        temporary = created
                    }
                    if memoryBytes != nil, let note = MachineSize.smallMemoryNote(memoryBytes: created.record.memoryBytes, guest: created.record.effectiveGuest, screen: created.record.screen == true) {
                        warn(note)
                    }
                case let .start(name, ownerPid):
                    guard let current = box else {
                        continue
                    }
                    if let warning = MachineSize.memoryWarning(starting: current.record.memoryBytes, running: boxStore.runningMemory(except: name)) {
                        warn(warning)
                    }
                    let shown = StartProgress(box: name, estimate: BoxLauncher.lastBootSeconds(of: current), terminal: terminal)
                    shown.begin()
                    do {
                        defer { shown.end() }
                        _ = try BoxLauncher.start(current, executable: try AskpassEntry.executablePath(), ownerPid: ownerPid,
                                                  tick: { shown.tick() }) { state in
                            if state == ControlResponse.State.stopping.rawValue {
                                shown.note("  waiting for the box to stop")
                            }
                        }
                    } catch AgentVMError.boxDisposed(let name) {
                        throw AgentVMError.boxDisposed(name)
                    } catch AgentVMError.noFreeVMSlot {
                        var message = noSlotMessage()
                        if case .newKept = request.target {
                            // Made in this run and kept, as a kept box is.
                            let words = invokedAs == "avm" ? "avm" : "agent-vm connect"
                            message += "\nbox \(name) was made and is kept: \(words) \(name) starts it later"
                        }
                        throw ConnectError.noFreeSlot(message)
                    } catch {
                        throw ConnectError.failed(error)
                    }
                    started = true
                    print("Box \(name) is running (\(shown.elapsedSeconds) s)")
                case let .probe(_, command):
                    guard case .agent(let agent) = request.launch, let current = box else {
                        continue
                    }
                    // A probe that fails (an old guest, no answer) says nothing: exec reports
                    // 127 if the command is missing.
                    if let found = AgentProbe.run(box: current, commands: [command]), !found.contains(command) {
                        throw ConnectError.agentNotInstalled(agent: agent, box: current, name: invokedAs)
                    }
                case .askAgent, .offerSecret, .askRules:
                    // Asked before the steps (ask).
                    continue
                case let .share(name, project, readOnly):
                    guard let current = box else {
                        continue
                    }
                    print("Sharing \(Self.tilde(project)) (\(readOnly ? "read only" : "read-write"))")
                    let response: ControlResponse
                    do {
                        response = try ControlClient.request(ControlRequest(op: .share, path: project, readOnly: readOnly),
                                                             path: current.controlSocketPath, timeout: ControlClient.shareTimeout)
                    } catch {
                        throw ConnectError.failed(error)
                    }
                    guard response.ok else {
                        throw ConnectError.shareRefused(message: response.error ?? "box \(name) did not share \(project)", box: name)
                    }
                    if let notice = ExecRunner.otherFoldersNotice(box: name, project: project, folders: BoxStatus.from(response).sharedFolders) {
                        print("Note: \(notice)")
                        // The session's exec need not say it again.
                        setenv(ExecRunner.foldersNotedVariable, "1", 1)
                    }
                    if let warning = ExecRunner.nestedSharesWarning(box: name, project: project, readOnly: readOnly, store: boxStore) {
                        print("Warning: \(warning)")
                        setenv(ExecRunner.foldersNotedVariable, "1", 1)
                    }
                case let .snapshot(project, gitOnly):
                    let (taken, signal) = try snapshot(project, gitOnly: gitOnly, store: sessions, terminal: terminal)
                    session = taken
                    if let signal {
                        // A temporary box is left to its owner lease: it stops when this exits.
                        return 128 + signal
                    }
                case let .run(arguments):
                    guard let current = box else {
                        continue
                    }
                    if let project = request.project {
                        remember(request: request, box: current.name, project: project, previous: remembered)
                    }
                    switch request.launch {
                    case .shell:
                        print("Login shell in box \(current.name); exit it to come back here")
                    case .command(let words):
                        print("Running \(ConnectPlanner.shellQuoted(words)) in box \(current.name)")
                    case .agent(let agent):
                        print("\(agent.name) in box \(current.name); exit it to come back here")
                    }
                    let ended: SessionChild.Outcome
                    do {
                        ended = try SessionChild.run(executable: try AskpassEntry.executablePath(), arguments: arguments)
                    } catch {
                        if let session {
                            ConnectReport.end(session, store: sessions, warn: warn)
                        }
                        throw ConnectError.failed(error)
                    }
                    restoreTerminal(after: ended, terminal: terminal)
                    if let signal = ended.signal {
                        // The terminal closed or the session was ended from outside: no one to
                        // talk to. The session is ended, kept for undo; a temporary box is left
                        // to its owner lease.
                        if let session {
                            ConnectReport.end(session, store: sessions, warn: warn)
                        }
                        return 128 + signal
                    }
                    if case .agent(let agent) = request.launch, ended.status != 0, ended.status != ExecRunner.ownFailureStatus {
                        // The window was cleared (exec --clear-after), and with it whatever the
                        // agent said as it failed. exec's own failures are said after the clear.
                        print("\(agent.name) ended with status \(ended.status); what it printed last is in the terminal's history, above this window")
                    }
                    outcome = ended
                case .stopAndDelete:
                    guard let current = temporary else {
                        continue
                    }
                    temporary = nil
                    if let signal = stopAndDelete(current) {
                        if let session {
                            ConnectReport.end(session, store: sessions, warn: warn)
                        }
                        return 128 + signal
                    }
                case let .offerStop(_, stop):
                    guard let current = box, outcome != nil else {
                        continue
                    }
                    let (settled, signal) = offerStop(current, named: stop, project: request.project, terminal: terminal)
                    boxSettled = settled
                    if let signal {
                        if let session {
                            ConnectReport.end(session, store: sessions, warn: warn)
                        }
                        return 128 + signal
                    }
                case .report:
                    guard let session, let current = box else {
                        // The person went on without a snapshot.
                        continue
                    }
                    if let signal = ConnectReport.run(session: session, store: sessions, box: current, terminal: terminal, warn: warn) {
                        return 128 + signal
                    }
                }
            }
        } catch {
            // A temporary box this run created goes with the failure: stopped and deleted once
            // it started; deleted when it never ran; left to its owner lease while a start that
            // failed may still be going (it stops when this exits, and box gc deletes it).
            if let current = temporary {
                if started {
                    _ = stopAndDelete(current)
                } else if !current.isRunning {
                    _ = try? boxStore.delete(named: current.name)
                }
            }
            throw error
        }
        if let current = box, current.record.disposable != true, !boxSettled {
            print("Box \(current.name) keeps running; stop it with: agent-vm box stop \(current.name)")
        }
        return outcome?.status ?? 0
    }

    /// After the session in a kept box: stops it when asked to (`named`, or the answer to the
    /// question, whose default is the last answer for the folder), unless other programs run in
    /// it. Escape or Control-C at the question leaves the box running and the last answer as it
    /// was. True when the box was stopped or the reason it runs on was said; and a signal that
    /// arrived at the question or during the stop. A box that has stopped on its own is only
    /// said to have.
    private func offerStop(_ box: Box, named: Bool?, project: String?, terminal: Terminal) -> (settled: Bool, signal: Int32?) {
        // It stopped on its own (a shutdown from inside): nothing to ask.
        guard box.isRunning else {
            print("Box \(box.name) has stopped")
            return (true, nil)
        }
        // Another terminal or an application may be using the box (exec counts their programs).
        let (counted, countSignal) = SignalHold.around { ConnectReport.otherPrograms(in: box) }
        if let countSignal {
            return (false, countSignal)
        }
        let others = (try? counted.get()) ?? 0
        if others > 0 {
            print("Box \(box.name) keeps running: \(others == 1 ? "1 other program runs" : "\(others) other programs run") in it; stop it with: agent-vm box stop \(box.name)")
            return (true, nil)
        }
        let choices = ConnectChoices(store: root)
        var stop = named ?? false
        if named == nil {
            do {
                stop = try Confirm("Stop box \(box.name)?", defaultAnswer: choices.stop(for: project) ?? false).run(on: terminal)
            } catch TerminalUIError.interrupted(let signal) {
                return (false, signal)
            } catch {
                return (false, nil)
            }
        }
        do {
            try choices.rememberStop(stop, for: project)
        } catch {
            warn("cannot remember this choice: \(error)")
        }
        guard stop else {
            return (false, nil)
        }
        print("Stopping box \(box.name)")
        let clock = ContinuousClock()
        let began = clock.now
        let (result, signal) = SignalHold.around { () -> Void in
            do {
                try BoxLauncher.stop(box)
            } catch AgentVMError.boxNotRunning {
                // It stopped on its own (the guest shut down).
            }
        }
        switch result {
        case .success:
            print("  stopped (\((clock.now - began).components.seconds) s); start it again with: \(invokedAs == "avm" ? "avm" : "agent-vm connect") \(box.name)")
            return (true, signal)
        case .failure(let error):
            warn("could not stop box \(box.name): \(error); stop it with: agent-vm box stop \(box.name)")
            return (true, signal)
        }
    }

    /// Stops the temporary box and deletes it, with signals held; a signal that arrived
    /// meanwhile comes back. A box that stopped on its own (the guest shut down) counts as
    /// stopped.
    private func stopAndDelete(_ box: Box) -> Int32? {
        print("Stopping box \(box.name) (temporary)")
        let clock = ContinuousClock()
        let began = clock.now
        let (result, signal) = SignalHold.around { () -> BoxStore.Deleted in
            do {
                try BoxLauncher.stop(box)
            } catch AgentVMError.boxNotRunning {
            }
            do {
                return try boxStore.delete(named: box.name)
            } catch AgentVMError.boxNotFound {
                // Stopped, it had a tombstone: another client's box gc deleted it meanwhile.
                return BoxStore.Deleted()
            }
        }
        switch result {
        case .success(let deleted):
            print("  stopped and deleted (\((clock.now - began).components.seconds) s)")
            Output.printKeptLogs(deleted)
        case .failure(let error):
            warn("could not stop and delete box \(box.name): \(error); it stops when this \(invokedAs) exits, and agent-vm box gc deletes it")
        }
        return signal
    }

    /// Takes the snapshot, with signals held. When it cannot be taken, says why and asks
    /// whether to go on without one (the session is nil then); no is `noSnapshot`. A signal
    /// during the step comes back with it, the session already ended. A large project takes
    /// minutes to copy: after a few seconds a line says how far the copy is, and a signal
    /// stops it, leaving no snapshot.
    private func snapshot(_ project: String, gitOnly: Bool, store: SessionStore, terminal: Terminal) throws -> (Session?, Int32?) {
        var pacer = ProgressPacer()
        let (result, signal) = SignalHold.watched { hold in
            try store.start(project: project, scope: gitOnly ? .gitFolders : nil, progress: { met in
                if let arrived = hold.arrived() {
                    // Removing what was copied takes a while too (10 s for 240000 entries).
                    print("  stopping; removing what was copied")
                    throw ConnectError.interrupted(arrived)
                }
                if pacer.isDue() {
                    let faster = gitOnly ? "; it is then remembered for this folder" : "; --git-snapshot copies only the git folders; either is then remembered for this folder"
                    print("  still copying \(Self.tilde(project)): \(met) files and folders so far (Control-C stops; --no-snapshot runs without a snapshot\(faster))")
                }
            }, warn: { warning in
                print("  \(warning)")
            })
        }
        switch result {
        case .success(let session):
            if session.record.scope == .gitFolders {
                print("Snapshot of the git folders of \(Self.tilde(project)) taken (session \(session.id)); working files are not covered")
                if let count = session.record.unsearchedCount {
                    print("  \(count) folder\(count == 1 ? "" : "s") could not be read and \(count == 1 ? "was" : "were") not searched for git folders")
                }
            } else {
                print("Snapshot of \(Self.tilde(project)) taken (session \(session.id))")
                if let excluded = session.record.excluded {
                    print("  left out of the snapshot: \(excluded.map { Printable.line($0) }.joined(separator: ", ")); undo will not restore them")
                }
            }
            if let signal {
                ConnectReport.end(session, store: store, warn: warn)
                return (session, signal)
            }
            return (session, nil)
        case .failure(let error):
            if let signal {
                if case ConnectError.interrupted = error {
                    print("  stopped; no snapshot was taken")
                }
                return (nil, signal)
            }
            let question: Confirm
            switch error {
            case AgentVMError.sessionAlreadyActive(_, let id):
                print("Session \(id) is already active for \(Self.tilde(project)) (another avm, or an application using agent-vm), so this run gets no snapshot or report of its own: "
                    + "what it changes shows in session \(id)'s report, and an undo of that session takes it back too.")
                question = Confirm("Go on without a new snapshot?", defaultAnswer: true)
            case AgentVMError.differentVolume:
                print("\(Self.tilde(project)) is on another volume than the agent-vm store, so no snapshot can be taken and nothing can be undone.")
                question = Confirm("Go on without a snapshot?", defaultAnswer: false)
            default:
                print("No snapshot: \(error).")
                question = Confirm("Go on without a snapshot?", defaultAnswer: false)
            }
            guard try question.run(on: terminal) else {
                throw ConnectError.noSnapshot(project: project)
            }
            return (nil, nil)
        }
    }

    /// The terminal as it was (SessionChild put its settings back).
    private func restoreTerminal(after outcome: SessionChild.Outcome, terminal: Terminal) {
        guard terminal.style.cursorControl else {
            return
        }
        // Attributes off, the cursor shown. When the child did not end normally, also the
        // modes a full-screen program may have left on: mouse reports, bracketed paste, kitty
        // keyboard flags. Never "leave the alternate screen": when not in it, some terminals
        // move the cursor.
        var text = "\u{1B}[0m\u{1B}[?25h"
        if outcome.status == ExecRunner.ownFailureStatus || outcome.status >= 128 {
            text += "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l\u{1B}[?2004l\u{1B}[<u"
        }
        terminal.write(text)
    }

    /// Right before the session, so one that ends with a closed terminal is remembered too. A
    /// command run leaves the remembered launch as it was. A temporary box is remembered as
    /// its image, a kept box by its name.
    private func remember(request: ConnectRequest, box: String, project: String, previous: ConnectChoice?) {
        let launchID: String?
        switch request.launch {
        case .shell:
            launchID = "shell"
        case .command:
            launchID = previous?.launch
        case .agent(let agent):
            launchID = agent.id
        }
        // A read-only share takes no snapshot whatever the choice is: it stays as it was.
        let snapshot: SnapshotChoice? = request.readOnly ? previous?.snapshot : !request.snapshot ? SnapshotChoice.none : request.gitSnapshot ? .git : .whole
        // Whether the box is stopped afterwards is answered after the session: as it was.
        let choice: ConnectChoice
        if case .newTemporary(let image) = request.target {
            choice = ConnectChoice(target: .temporary, image: image, launch: launchID, readOnly: request.readOnly, snapshot: snapshot,
                                   stop: previous?.stop)
        } else {
            choice = ConnectChoice(target: .box, box: box, launch: launchID, readOnly: request.readOnly, snapshot: snapshot,
                                   stop: previous?.stop)
        }
        do {
            try ConnectChoices(store: root).remember(choice, for: project)
        } catch {
            warn("cannot remember this choice: \(error)")
        }
    }

    static func connectError(_ error: TerminalUIError) -> ConnectError {
        switch error {
        case .notInteractive:
            return .sessionNeedsTerminal
        case .canceled:
            return .canceled
        case .interrupted(let signal):
            return .interrupted(signal)
        }
    }

    /// Each line of the error's text, prefixed with the name connect was started as.
    func say(_ error: ConnectError) {
        let text = error.description
        if !text.isEmpty {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { "\(invokedAs): \($0)\n" }
            Stderr.write(lines.joined())
        }
    }

    func warn(_ text: String) {
        Stderr.write("\(invokedAs): warning: \(text)\n")
    }

    /// `path` with the home folder as "~".
    static func tilde(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
