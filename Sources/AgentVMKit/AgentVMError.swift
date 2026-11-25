// Sources/AgentVMKit/AgentVMError.swift
//
// Every failure the library reports. Messages are written for the person at the terminal:
// they say what was refused or what failed, and what to do about it where there is an answer.

import Darwin
import Foundation
import Virtualization

public enum AgentVMError: Error, Equatable, CustomStringConvertible {
    /// A system call failed; `operation` names what was being attempted.
    case system(operation: String, code: Int32)
    /// The project path is not usable for a session (missing, not a folder, or too broad).
    case unsuitableProject(path: String, reason: String)
    /// The store's own folder is not one agent-vm may keep its state in.
    case unsuitableStore(path: String, reason: String)
    /// The project and the session store are on different volumes, so an instant snapshot is impossible.
    case differentVolume(project: String, store: String)
    /// Another session on the same project is still active.
    case sessionAlreadyActive(project: String, id: String)
    /// A session id that does not have the form this tool generates.
    case invalidSessionID(String)
    case sessionNotFound(String)
    /// The requested operation does not apply to a session in this state.
    case wrongSessionState(id: String, state: String, operation: String)
    /// The project folder changed identity since the session started (moved to another volume, or gone).
    case projectMissing(path: String)
    /// A session record on disk could not be read or written.
    case corruptSessionRecord(path: String, reason: String)
    /// A path given to `session undo --path` that cannot be undone on its own.
    case invalidUndoPath(String, reason: String)
    /// A path given to `session exclusions` that cannot be left out of snapshots.
    case invalidExclusion(String, reason: String)
    /// Sessions/exclusions.json could not be read, or was written by a newer agent-vm.
    case unreadableExclusions(path: String, reason: String)
    /// `session discard --older-than` could not discard these sessions (id and reason each).
    case sessionsNotDiscarded([String])
    /// An image name that is not letters, digits, ".", "_" or "-".
    case invalidImageName(String)
    case imageExists(name: String, state: String)
    case imageNotFound(String)
    /// Another agent-vm process holds the image's lock (it is being built or used).
    case imageBusy(String)
    /// The operation needs the image in another state.
    case wrongImageState(name: String, state: String, operation: String)
    /// An image record on disk could not be read or written.
    case corruptImageRecord(path: String, reason: String)
    /// A guest account name macOS would not accept, or one it reserves.
    case invalidUserName(String)
    /// This Mac or this binary cannot do what was asked (entitlement, free space).
    case hostNotReady(String)
    /// A command that has no meaning for the guest an image or box runs, or that this agent-vm
    /// does not do for it; the text says which.
    case notForThisGuest(String)
    /// A Linux system that is not known, or a cloud image that cannot be fetched or does not
    /// match its distribution's checksum; the text is the whole message.
    case linuxBase(String)
    /// An image recipe that cannot be used as it is.
    case invalidRecipe(path: String, reason: String)
    /// The guide to writing recipes is not where the installer puts it.
    case recipeGuideMissing(path: String, reason: String)
    /// A network rule that is not a host, wildcard, host:port or known pack.
    case invalidNetworkRule(String, reason: String)
    /// The host packs file, or a user pack file, cannot be used.
    case invalidPacks(path: String, reason: String)
    /// The agents file next to agent-vm, a user agent file, or the folder of user agents cannot
    /// be used.
    case invalidAgents(path: String, reason: String)
    /// An unusable --env entry or environment file (the message never includes a value).
    case invalidEnvironment(String)
    /// A box name that is not letters, digits, ".", "_" or "-".
    case invalidBoxName(String)
    /// A box name too long for this store: the path of the box's control socket would pass
    /// what macOS allows. `existing`: a box that has the name already, which a rename fixes.
    case boxNameTooLong(name: String, limit: Int, boxes: String, existing: Bool)
    /// A box or image (`what`) asked for by a name the store has only in other case.
    case nameDiffersInCase(what: String, name: String, existing: String)
    /// A new box or image name that another one has in other case: the Mac's disk would keep
    /// both in one folder.
    case nameTakenInOtherCase(what: String, name: String, existing: String)
    case boxExists(String)
    case boxNotFound(String)
    /// No folder of that name in Logs/ (KeptLogs).
    case keptLogsNotFound(String)
    /// No restore image of that name in Cache/ipsw/ (`image fetch-ipsw --remove`).
    case restoreImageNotFound(String)
    /// A download, or a job that names a restore image, would lose the file it reads.
    case restoreImageBusy(name: String, reason: String)
    /// The box's supervisor runs; stop the box first.
    case boxRunning(String)
    case boxNotRunning(String)
    /// A box record on disk could not be read or written.
    case corruptBoxRecord(path: String, reason: String)
    /// Virtualization refused or failed an operation; `message` is its explanation.
    case virtualMachine(operation: String, message: String)
    /// Virtualization refused to start another VM: macOS runs at most two macOS guests at once,
    /// whichever applications run them. `operation` names what needed the VM. The command
    /// exits with `noFreeVMSlotStatus`, and the message starts with "no free VM slot".
    case noFreeVMSlot(operation: String)
    /// The guest did not become reachable, or stopped answering.
    case guestUnreachable(String)
    /// The guest daemon turned a request down (unknown account, program not found, ...).
    case guestRefused(String)
    /// The box's supervisor turned a control request down; the message is complete as is.
    case supervisorRefused(String)
    /// A command run in the guest failed.
    case guestCommandFailed(command: String, status: Int32, output: String)
    /// An image build or guest update stopped by a signal (BuildCancellation).
    case canceled(signal: Int32)
    /// A download (the restore image) that failed or cannot start.
    case download(url: String, reason: String)
    /// A disposable box that stopped: it is deleted, never started again.
    case boxDisposed(String)
    /// Another agent-vm command is changing the box folder now (`reason`); nothing was done.
    case boxBusy(String, reason: String)
    /// A box or an image keeps its name (`what` is "box dev1" or "image dev"); nothing was done.
    case cannotRename(what: String, reason: String)
    /// `box recreate` deleted the box, and creating it again failed; `command` makes it by hand.
    case boxNotRecreated(name: String, reason: String, command: String)
    /// Secrets in the Keychain (SecretStore). Messages name a secret, never its value.
    case invalidSecret(name: String, reason: String)
    case secretNotFound(String)
    case secretUnreadable(name: String, reason: String)
    case keychain(operation: String, message: String)
    /// The account password of an image or box is nowhere to be had (`owner` names it).
    case accountPasswordMissing(owner: String, reason: String)
    /// It is there, and the Keychain did not give it.
    case accountPasswordUnreadable(owner: String, reason: String)
    /// A job id that is not the form `job start` makes ("20260929-101500-a1b2c3").
    case invalidJobID(String)
    case jobNotFound(String)
    case jobNotRunning(String)
    /// Running, but its runner has not recorded its process id yet.
    case jobNotStarted(String)
    /// A change that needs the job to have ended.
    case jobRunning(String)
    case corruptJobRecord(path: String, reason: String)
    /// A job that a queued job waits for, which must not be forgotten yet.
    case jobAwaited(String, by: String)
    /// A job started --after one that already ended without success.
    case jobWouldNeverRun(after: String, state: String)

    /// The exit status of a command refused for want of a VM slot: EX_TEMPFAIL of sysexits(3)
    /// ("try again later"), so a program tells that refusal from other failures without
    /// reading the message. A box supervisor exits with it too, which is how box start knows.
    public static let noFreeVMSlotStatus: Int32 = 75

    /// Maps Virtualization's refusal to start another VM to `noFreeVMSlot`, any other error to
    /// `virtualMachine`. The installer wraps the refusal in an installation error, so the
    /// underlying errors are looked through too.
    static func virtualMachine(operation: String, error: Error) -> AgentVMError {
        var pending = [error as NSError]
        var seen = 0
        while let next = pending.popLast(), seen < 16 {
            seen += 1
            if next.domain == VZErrorDomain && next.code == VZError.Code.virtualMachineLimitExceeded.rawValue {
                return .noFreeVMSlot(operation: operation)
            }
            pending += next.underlyingErrors.map { $0 as NSError }
        }
        return .virtualMachine(operation: operation, message: error.localizedDescription)
    }

    /// What a person reads. Much of it is not agent-vm's own text (a guest's answer, a program's
    /// output, a file's name), so it is made printable here, once, for every place that shows
    /// an error: the command line, the supervisor's log, a control client.
    public var description: String {
        return Printable.lines(text, limit: 8000)
    }

    private var text: String {
        switch self {
        case let .system(operation, code):
            return "\(operation) failed: \(String(cString: strerror(code))) (errno \(code))"
        case let .unsuitableProject(path, reason):
            return "cannot use \(path) as a project: \(reason)"
        case let .unsuitableStore(path, reason):
            return "cannot use \(path) as the agent-vm store: \(reason). Set AGENT_VM_HOME to a folder of your own"
        case let .differentVolume(project, store):
            return "\(project) is on a different volume than the session store \(store); an instant snapshot needs both on the same APFS volume. Set AGENT_VM_HOME to a folder on the project's volume."
        case let .sessionAlreadyActive(project, id):
            return "session \(id) is still active for \(project); end it with `agent-vm session end \(id)` or discard it first"
        case let .invalidSessionID(id):
            return "\(id) is not a session id (expected the form YYYYMMDD-HHMMSS-xxxx)"
        case let .sessionNotFound(id):
            return "no session \(id); `agent-vm session list` shows the existing ones"
        case let .wrongSessionState(id, state, operation):
            return "cannot \(operation) session \(id): it is \(state)"
        case let .projectMissing(path):
            return "the project folder \(path) is missing or was moved to another volume since the session started"
        case let .corruptSessionRecord(path, reason):
            return "session record \(path) is unusable: \(reason)"
        case let .invalidExclusion(path, reason):
            return "cannot leave \(path) out of snapshots: \(reason)"
        case let .unreadableExclusions(path, reason):
            return "the saved exclusions \(path) cannot be used: \(reason); until it is removed (which forgets every project's list) nothing is left out of snapshots and no list can be changed"
        case let .invalidUndoPath(path, reason):
            return "cannot undo \(path) on its own: \(reason)"
        case let .sessionsNotDiscarded(failures):
            return "could not discard every session: \(failures.joined(separator: "; "))"
        case let .invalidImageName(name):
            return "\(name) is not a usable image name (letters, digits, \".\", \"_\" and \"-\", starting with a letter or digit, at most 63)"
        case let .imageExists(name, state):
            return "image \(name) already exists (\(state)); delete it first with `agent-vm image delete \(name)`"
        case let .imageNotFound(name):
            return "no image \(name); `agent-vm image list` shows the existing ones"
        case let .imageBusy(name):
            return "image \(name) is in use by another agent-vm process"
        case let .wrongImageState(name, state, operation):
            return "cannot \(operation) image \(name): it is \(state)"
        case let .corruptImageRecord(path, reason):
            return "image record \(path) is unusable: \(reason)"
        case let .invalidUserName(name):
            return "\(name) is not a usable account name (lower-case letters, digits and \"_\", starting with a letter; not a name macOS reserves)"
        case let .hostNotReady(reason):
            return "cannot build here: \(reason)"
        case let .notForThisGuest(reason):
            return reason
        case let .linuxBase(reason):
            return reason
        case let .invalidRecipe(path, reason):
            return "recipe \(path): \(reason)"
        case let .recipeGuideMissing(path, reason):
            return "cannot read the guide to writing recipes, \(path): \(reason). It is installed with agent-vm, in the Recipes folder next to the program; install agent-vm again"
        case let .invalidNetworkRule(rule, reason):
            return "\(rule) is not a usable network rule: \(reason)"
        case let .invalidPacks(path, reason):
            return "host packs \(path): \(reason)"
        case let .invalidAgents(path, reason):
            return "agents \(path): \(reason)"
        case let .invalidEnvironment(message):
            return message
        case let .invalidBoxName(name):
            return "\(name) is not a usable box name (letters, digits, \".\", \"_\" and \"-\", starting with a letter or digit, at most 63)"
        case let .boxNameTooLong(name, limit, boxes, existing):
            let socket = "\(boxes)/<name>/\(BoxStore.controlSocketName)"
            guard limit >= 1 else {
                return "box \(name) cannot be made or started in this store: a box's control socket, \(socket), must fit the \(ControlChannel.maxPathBytes) bytes macOS allows a socket's path, and the store's folder leaves no room for a name; use a shorter AGENT_VM_HOME"
            }
            let fix = existing ? "; `agent-vm box rename \(name) <name of at most \(limit) characters>` lets it start" : ""
            return "box name \(name) has \(name.utf8.count) characters, and in this store a box name can have at most \(limit): the box's control socket, \(socket), must fit the \(ControlChannel.maxPathBytes) bytes macOS allows a socket's path\(fix)"
        case let .nameDiffersInCase(what, name, existing):
            return "no \(what) \(name), but there is \(what) \(existing): names are matched with their case"
        case let .nameTakenInOtherCase(what, name, existing):
            return "\(what) \(existing) already exists, and \(name) differs from it in case only: the Mac's disk would keep both in one folder"
        case let .boxExists(name):
            return "box \(name) already exists; delete it first with `agent-vm box delete \(name)`"
        case let .boxNotFound(name):
            return "no box \(name); `agent-vm box list` shows the existing ones"
        case let .keptLogsNotFound(id):
            return "no kept logs \(Printable.line(id, limit: 100)); `agent-vm store logs` lists them"
        case let .restoreImageNotFound(name):
            return "no restore image \(Printable.line(name, limit: 100)) in the store; `agent-vm image fetch-ipsw --list` lists them"
        case let .restoreImageBusy(name, reason):
            return "cannot remove the restore image \(Printable.line(name, limit: 100)): \(reason)"
        case let .boxRunning(name):
            return "box \(name) is running; stop it first with `agent-vm box stop \(name)`"
        case let .boxNotRunning(name):
            return "box \(name) is not running; start it with `agent-vm box start \(name)`"
        case let .corruptBoxRecord(path, reason):
            return "box record \(path) is unusable: \(reason)"
        case let .virtualMachine(operation, message):
            return "\(operation) failed: \(message)"
        case let .noFreeVMSlot(operation):
            return "no free VM slot: cannot \(operation), because macOS runs at most \(HostReport.macOSGuestLimit) macOS virtual machines at once and that many are running; stop a box (`agent-vm box list` shows the running ones) or a VM in another application, then try again"
        case let .guestUnreachable(reason):
            return "the guest is unreachable: \(reason)"
        case let .guestRefused(reason):
            return "the guest refused: \(reason)"
        case let .supervisorRefused(message):
            return message
        case let .guestCommandFailed(command, status, output):
            let detail = output.isEmpty ? "" : ": \(output)"
            return "`\(command)` failed in the guest (status \(status))\(detail)"
        case let .invalidSecret(name, reason):
            return "secret \(name): \(reason)"
        case let .accountPasswordMissing(owner, reason):
            return "the account password of \(owner) is missing: \(reason). Boxes still start and run programs; what needs the password (the Type Password button, `image setup`, `image view`, a macOS update, building from it) works again once the image is rebuilt from a restore file, which makes a new password (`agent-vm image rebuild <image> --ipsw latest`), and its boxes are made again (`agent-vm box recreate`)"
        case let .accountPasswordUnreadable(owner, reason):
            return "the account password of \(owner) could not be read: \(reason)"
        case let .secretNotFound(name):
            return "no secret \(name) in the Keychain; store it with `agent-vm secret set \(name)` (the value is read from stdin)"
        case let .secretUnreadable(name, reason):
            return "secret \(name) cannot be read from the Keychain (\(reason)); allow agent-vm when macOS asks, or store it again with `agent-vm secret set \(name)`"
        case let .keychain(operation, message):
            return "\(operation) failed: \(message)"
        case let .boxBusy(name, reason):
            return "box \(name) was left as it was: \(reason); try again in a moment"
        case let .cannotRename(what, reason):
            return "\(what) keeps its name: \(reason)"
        case let .boxNotRecreated(name, reason, command):
            return "box \(name) was deleted, but creating it again failed: \(reason); create it with: \(command)"
        case let .boxDisposed(name):
            return "box \(name) is disposable and has stopped, so it is not started again (box gc deletes it, and box list, box start and doctor run box gc); create a new box"
        case let .canceled(signal):
            return "canceled by \(signal == SIGINT ? "SIGINT" : signal == SIGTERM ? "SIGTERM" : "signal \(signal)")"
        case let .download(url, reason):
            return "cannot download \(url): \(reason)"
        case let .invalidJobID(id):
            return "\(id) is not a job id (`agent-vm job list` shows them)"
        case let .jobNotFound(id):
            return "no job \(id); `agent-vm job list` shows the jobs kept (finished ones for a week)"
        case let .jobNotRunning(id):
            return "job \(id) is not running"
        case let .jobNotStarted(id):
            return "job \(id) has not started yet; try again in a moment"
        case let .jobRunning(id):
            return "job \(id) has not ended; cancel it first with `agent-vm job cancel \(id)`"
        case let .jobAwaited(id, other):
            return "job \(other) waits for job \(id) to learn how it ended; forget \(id) once \(other) has started"
        case let .corruptJobRecord(path, reason):
            return "job record \(path) is unusable: \(reason)"
        case let .jobWouldNeverRun(after, state):
            return "job \(after) \(state == "failed" ? "failed" : "was \(state)"), so a job after it would never run"
        }
    }
}
