// Sources/AgentVMKit/Boxes/ControlChannel.swift
//
// The supervisor's control socket: a Unix socket in the box folder (mode 0600, and every
// connection's peer must be this user, checked with getpeereid). Messages are a 4-byte
// big-endian length and JSON, each sent with one sendmsg; the answer to `open` carries a vsock
// descriptor to the guest daemon (SCM_RIGHTS), so `agent-vm exec` talks to the guest directly
// and the supervisor is not in the data path. The supervisor keeps that vsock connection open
// until the client closes its control connection: closing it earlier would break the client's
// copy (measured).

import Darwin
import Foundation

public struct ControlRequest: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable {
        /// The supervisor's state.
        case status
        /// A new connection to the guest daemon, passed as a descriptor. With `path`, the
        /// project is shared first, and kept for this connection's lifetime.
        case open
        /// Shut the guest down and end the supervisor.
        case stop
        /// Reread the box's network rules (after `box network` changed them).
        case reload
        /// Share a project folder into the box at the same path (`path`, `readOnly`).
        case share
        /// Take the shared project folder at `path` (none: every one) away from the box; refused
        /// while programs run on it.
        case unshare
        /// Show the box's screen in a window on this Mac (`interactive`: keyboard and mouse too).
        case view
        /// Type into the open window's focused field in the guest: `text`, or the box password.
        case type
        /// Set the guest's clock to this Mac's now (`clockOffset` in the answer).
        case syncClock = "sync-clock"
        /// How much memory the box uses, in the guest and on this Mac (`memory` in the answer;
        /// supervisors from 0.8.12).
        case memory
    }

    public var v: Int
    public var op: Operation
    public var path: String?
    public var readOnly: Bool?
    public var interactive: Bool?
    public var text: String?

    public init(op: Operation, path: String? = nil, readOnly: Bool? = nil, interactive: Bool? = nil, text: String? = nil) {
        self.interactive = interactive
        self.text = text
        self.v = ControlChannel.version
        self.op = op
        self.path = path
        self.readOnly = readOnly
    }
}

public struct ControlResponse: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// The VM is booting; the guest daemon has not answered yet.
        case starting
        /// The guest daemon answers; exec works.
        case ready
        /// Shutting down.
        case stopping
    }

    public var ok: Bool
    public var error: String?
    public var state: State?
    public var guestVersion: String?
    public var pid: Int32?
    /// The first project folder shared into the box, if any, and whether read only: for readers
    /// that know of one folder per box.
    public var project: String?
    public var projectReadOnly: Bool?
    /// Every folder shared into the box, in the order they were shared (from 0.7.48; a Linux box
    /// shares several, a macOS box one).
    public var projects: [SharedFolder]?
    /// What the guest daemon announced beyond protocol 1 (GuestFeature), once ready.
    public var guestFeatures: [String]?
    /// The supervisor's agent-vm version and executable, and when it started; nil from
    /// supervisors older than 0.1.6.
    public var supervisorVersion: String?
    public var supervisorPath: String?
    public var startedAt: Date?
    /// Guest connections lent with `open` and not yet given back: programs run by exec or box
    /// shell, from any client.
    public var activeExecs: Int?
    /// The process whose exit stops the box (`box start --owner-pid`), if any.
    public var ownerPid: Int32?
    /// sync-clock: how far the guest's clock was behind, in seconds (negative: ahead).
    public var clockOffset: Double?
    /// memory: the box's memory figures.
    public var memory: BoxMemory?

    public init(ok: Bool, error: String? = nil, state: State? = nil, guestVersion: String? = nil, pid: Int32? = nil,
                project: String? = nil, projectReadOnly: Bool? = nil, projects: [SharedFolder]? = nil, guestFeatures: [String]? = nil,
                supervisorVersion: String? = nil, supervisorPath: String? = nil, startedAt: Date? = nil, activeExecs: Int? = nil,
                ownerPid: Int32? = nil) {
        self.ownerPid = ownerPid
        self.supervisorVersion = supervisorVersion
        self.supervisorPath = supervisorPath
        self.startedAt = startedAt
        self.activeExecs = activeExecs
        self.ok = ok
        self.error = error
        self.state = state
        self.guestVersion = guestVersion
        self.pid = pid
        self.project = project
        self.projectReadOnly = projectReadOnly
        self.projects = projects
        self.guestFeatures = guestFeatures
    }
}

/// A folder shared into a running box.
public struct SharedFolder: Codable, Equatable, Sendable {
    public var path: String
    public var readOnly: Bool
    /// Programs started on it (exec --project, box shell --project, avm) that still run.
    public var programs: Int

    public init(path: String, readOnly: Bool, programs: Int) {
        self.path = path
        self.readOnly = readOnly
        self.programs = programs
    }
}

/// A guest connection lent to a control client, with what to do once the client is done.
public struct LentConnection: Sendable {
    public var descriptor: Int32
    public var release: @Sendable () -> Void

    public init(descriptor: Int32, release: @escaping @Sendable () -> Void) {
        self.descriptor = descriptor
        self.release = release
    }
}

/// What the supervisor answers. Called on the control socket's threads.
public protocol ControlHandler: AnyObject, Sendable {
    func controlStatus() -> ControlResponse
    func controlOpenGuest(project: String?, readOnly: Bool) throws -> LentConnection
    func controlStop()
    func controlReload() throws
    func controlShare(path: String, readOnly: Bool) throws
    func controlUnshare(path: String?) throws
    func controlView(interactive: Bool) throws
    func controlType(text: String?) throws
    /// Sets the guest's clock; returns how far it was behind.
    func controlSyncClock() throws -> Double
    /// The box's memory figures.
    func controlMemory() throws -> BoxMemory
}

public enum ControlChannel {
    public static let version = 1
    static let maxMessage = 65536
    /// The longest socket path macOS allows: sun_path less its closing zero (103 bytes).
    static let maxPathBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    // MARK: - Sockets

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count <= maxPathBytes else {
            throw AgentVMError.hostNotReady("the control socket path \(path) is longer than macOS allows (\(maxPathBytes) bytes); use a shorter AGENT_VM_HOME")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    /// Binds a listening socket at `path` (replacing a stale one: the caller holds the box
    /// lock), readable and writable by this user only.
    public static func listen(_ path: String) throws -> Int32 {
        var address = try address(path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw AgentVMError.system(operation: "control socket", code: errno)
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else {
            let code = errno
            close(descriptor)
            throw AgentVMError.system(operation: "bind \(path)", code: code)
        }
        // Not umask: it is process-wide, and other threads create files meanwhile. The box
        // folder is 0700 already, and every peer's user is checked.
        guard chmod(path, 0o600) == 0 else {
            let code = errno
            close(descriptor)
            unlink(path)
            throw AgentVMError.system(operation: "chmod \(path)", code: code)
        }
        guard Darwin.listen(descriptor, 16) == 0 else {
            let code = errno
            close(descriptor)
            throw AgentVMError.system(operation: "listen on \(path)", code: code)
        }
        return descriptor
    }

    public static func connect(_ path: String) throws -> Int32 {
        var address = try address(path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw AgentVMError.system(operation: "control socket", code: errno)
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            let code = errno
            close(descriptor)
            throw AgentVMError.system(operation: "connect to \(path)", code: code)
        }
        return descriptor
    }

    /// Whether the peer of a connected Unix socket runs as this process's user.
    static func peerIsSameUser(_ descriptor: Int32, expected: uid_t = geteuid()) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(descriptor, &uid, &gid) == 0 && uid == expected
    }

    // MARK: - Messages

    /// Sends one message, with `descriptor` attached when given.
    public static func send(_ value: some Encodable, over socket: Int32, passing descriptor: Int32? = nil) throws {
        let json = try JSONEncoder().encode(value)
        guard json.count <= maxMessage else {
            throw GuestProtocolError.malformed("control message too long")
        }
        var bytes = Int32(json.count).bigEndianBytes
        bytes.append(contentsOf: json)
        let controlLength = MemoryLayout<cmsghdr>.size + MemoryLayout<Int32>.size
        let control = UnsafeMutableRawPointer.allocate(byteCount: controlLength, alignment: MemoryLayout<cmsghdr>.alignment)
        defer { control.deallocate() }
        memset(control, 0, controlLength)
        var sent = 0
        try bytes.withUnsafeMutableBytes { raw in
            var vector = iovec(iov_base: raw.baseAddress, iov_len: raw.count)
            var message = msghdr()
            try withUnsafeMutablePointer(to: &vector) { vectorPointer in
                message.msg_iov = vectorPointer
                message.msg_iovlen = 1
                if let descriptor {
                    let header = control.assumingMemoryBound(to: cmsghdr.self)
                    header.pointee.cmsg_len = socklen_t(controlLength)
                    header.pointee.cmsg_level = SOL_SOCKET
                    header.pointee.cmsg_type = SCM_RIGHTS
                    (control + MemoryLayout<cmsghdr>.size).storeBytes(of: descriptor, as: Int32.self)
                    message.msg_control = control
                    message.msg_controllen = socklen_t(controlLength)
                }
                let result = sendmsg(socket, &message, 0)
                guard result >= 0 else {
                    throw GuestProtocolError.io(operation: "sendmsg", code: errno)
                }
                sent = result
            }
        }
        // Control messages are small; a short send would mean the peer is gone.
        guard sent == bytes.count else {
            throw GuestProtocolError.disconnected
        }
    }

    /// Receives one message and any descriptor attached to it; nil at a clean end of file.
    public static func receive<T: Decodable>(_ type: T.Type, from socket: Int32) throws -> (T, Int32?)? {
        var buffer = [UInt8](repeating: 0, count: 4 + maxMessage)
        let controlLength = MemoryLayout<cmsghdr>.size + MemoryLayout<Int32>.size * 4
        let control = UnsafeMutableRawPointer.allocate(byteCount: controlLength, alignment: MemoryLayout<cmsghdr>.alignment)
        defer { control.deallocate() }
        var received = 0
        var passed: Int32?
        try buffer.withUnsafeMutableBytes { raw in
            var vector = iovec(iov_base: raw.baseAddress, iov_len: raw.count)
            var message = msghdr()
            try withUnsafeMutablePointer(to: &vector) { vectorPointer in
                message.msg_iov = vectorPointer
                message.msg_iovlen = 1
                message.msg_control = control
                message.msg_controllen = socklen_t(controlLength)
                var result: Int
                repeat {
                    result = recvmsg(socket, &message, 0)
                } while result < 0 && errno == EINTR
                guard result >= 0 else {
                    throw GuestProtocolError.io(operation: "recvmsg", code: errno)
                }
                received = result
                if message.msg_controllen >= socklen_t(MemoryLayout<cmsghdr>.size) {
                    let header = control.assumingMemoryBound(to: cmsghdr.self)
                    if header.pointee.cmsg_level == SOL_SOCKET && header.pointee.cmsg_type == SCM_RIGHTS {
                        // When a peer sends more descriptors than fit (MSG_CTRUNC), cmsg_len
                        // still counts them all (measured): read only what the buffer holds.
                        let filled = min(Int(header.pointee.cmsg_len), Int(message.msg_controllen), controlLength)
                        let count = max(0, filled - MemoryLayout<cmsghdr>.size) / MemoryLayout<Int32>.size
                        for index in 0..<count {
                            let descriptor = (control + MemoryLayout<cmsghdr>.size + index * MemoryLayout<Int32>.size).load(as: Int32.self)
                            // One descriptor is expected; close any extra a peer might send.
                            if passed == nil {
                                passed = descriptor
                                _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
                            } else {
                                close(descriptor)
                            }
                        }
                    }
                }
            }
        }
        if received == 0 {
            if let passed {
                close(passed)
            }
            return nil
        }
        do {
            // The rest of a message that arrived in pieces.
            while received < 4 {
                received += try readMore(socket, &buffer, from: received, upTo: 4)
            }
            guard let length = Int32(bigEndianBytes: Array(buffer[0..<4])), length >= 0, Int(length) <= maxMessage else {
                throw GuestProtocolError.malformed("bad control message length")
            }
            while received < 4 + Int(length) {
                received += try readMore(socket, &buffer, from: received, upTo: 4 + Int(length))
            }
            guard received == 4 + Int(length) else {
                throw GuestProtocolError.malformed("control message longer than announced")
            }
            let value = try JSONDecoder().decode(T.self, from: Data(buffer[4..<(4 + Int(length))]))
            return (value, passed)
        } catch {
            if let passed {
                close(passed)
            }
            throw error
        }
    }

    private static func readMore(_ socket: Int32, _ buffer: inout [UInt8], from offset: Int, upTo end: Int) throws -> Int {
        let got = buffer.withUnsafeMutableBytes { raw in
            read(socket, raw.baseAddress! + offset, end - offset)
        }
        if got < 0 {
            throw GuestProtocolError.io(operation: "read", code: errno)
        }
        if got == 0 {
            throw GuestProtocolError.disconnected
        }
        return got
    }
}

/// Serves the control socket on background threads: one thread accepts, one per connection.
public final class ControlServer: @unchecked Sendable {
    public let path: String
    private let handler: ControlHandler
    private let listener: Int32
    private let lock = NSLock()
    private var closed = false

    public init(path: String, handler: ControlHandler) throws {
        self.path = path
        self.handler = handler
        self.listener = try ControlChannel.listen(path)
        Thread.detachNewThread { [self] in
            acceptLoop()
        }
    }

    /// Stops accepting and removes the socket file. Connections in progress finish.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if !closed {
            closed = true
            unlink(path)
            Darwin.shutdown(listener, SHUT_RDWR)
            Darwin.close(listener)
        }
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    private func acceptLoop() {
        while !isClosed {
            let connection = accept(listener, nil, nil)
            if connection < 0 {
                if isClosed {
                    return
                }
                // Keep serving through transient failures (EMFILE, ENFILE): a dead control
                // socket would leave only signals to stop the box.
                if errno != EINTR && errno != ECONNABORTED {
                    usleep(100_000)
                }
                continue
            }
            _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
            var one: Int32 = 1
            _ = setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            guard ControlChannel.peerIsSameUser(connection) else {
                Darwin.close(connection)
                continue
            }
            Thread.detachNewThread { [self] in
                serve(connection)
            }
        }
    }

    /// Answers requests until the client closes; then gives back every lent guest connection.
    private func serve(_ connection: Int32) {
        var lent: [LentConnection] = []
        defer {
            for connection in lent {
                connection.release()
            }
            Darwin.close(connection)
        }
        // A connection that never completes its first request would hold a thread for good.
        // The limit covers only that first request: afterwards a client (exec) may keep the
        // connection open, idle, for as long as its lent guest connection is in use.
        ControlClient.setReceiveTimeout(connection, seconds: ControlClient.firstRequestTimeout)
        var awaitingFirstRequest = true
        while true {
            let request: ControlRequest
            do {
                guard let (received, stray) = try ControlChannel.receive(ControlRequest.self, from: connection) else {
                    return
                }
                if awaitingFirstRequest {
                    ControlClient.setReceiveTimeout(connection, seconds: 0)  // 0: no limit
                    awaitingFirstRequest = false
                }
                if let stray {
                    Darwin.close(stray)
                }
                request = received
            } catch {
                try? ControlChannel.send(ControlResponse(ok: false, error: "\(error)"), over: connection)
                return
            }
            guard request.v == ControlChannel.version else {
                try? ControlChannel.send(ControlResponse(ok: false, error: "control protocol \(request.v) is not supported; this agent-vm speaks \(ControlChannel.version)"), over: connection)
                return
            }
            switch request.op {
            case .status:
                try? ControlChannel.send(handler.controlStatus(), over: connection)
            case .open:
                do {
                    let guest = try handler.controlOpenGuest(project: request.path, readOnly: request.readOnly ?? false)
                    lent.append(guest)
                    // With the status, so the client knows what this guest daemon can do.
                    try ControlChannel.send(handler.controlStatus(), over: connection, passing: guest.descriptor)
                } catch {
                    try? ControlChannel.send(ControlResponse(ok: false, error: "\(error)"), over: connection)
                }
            case .stop:
                // Act, then acknowledge: a client that saw the answer can rely on the stop.
                handler.controlStop()
                try? ControlChannel.send(ControlResponse(ok: true, state: .stopping), over: connection)
            case .reload:
                do {
                    try handler.controlReload()
                    try? ControlChannel.send(handler.controlStatus(), over: connection)
                } catch {
                    try? ControlChannel.send(ControlResponse(ok: false, error: "\(error)"), over: connection)
                }
            case .share:
                do {
                    guard let path = request.path else {
                        throw AgentVMError.guestRefused("share needs a path")
                    }
                    try handler.controlShare(path: path, readOnly: request.readOnly ?? false)
                    try? ControlChannel.send(handler.controlStatus(), over: connection)
                } catch {
                    try? ControlChannel.send(ControlResponse(ok: false, error: "\(error)"), over: connection)
                }
            case .unshare:
                do {
                    try handler.controlUnshare(path: request.path)
                    try? ControlChannel.send(handler.controlStatus(), over: connection)
                } catch {
                    try? ControlChannel.send(ControlResponse(ok: false, error: "\(error)"), over: connection)
                }
            case .view:
                do {
                    try handler.controlView(interactive: request.interactive ?? false)
                    try? ControlChannel.send(handler.controlStatus(), over: connection)
                } catch {
                    try? ControlChannel.send(ControlResponse(ok: false, error: "\(error)"), over: connection)
                }
            case .type:
                do {
                    try handler.controlType(text: request.text)
                    try? ControlChannel.send(handler.controlStatus(), over: connection)
                } catch {
                    try? ControlChannel.send(ControlResponse(ok: false, error: "\(error)"), over: connection)
                }
            case .syncClock:
                do {
                    let offset = try handler.controlSyncClock()
                    var response = handler.controlStatus()
                    response.clockOffset = offset
                    try? ControlChannel.send(response, over: connection)
                } catch {
                    try? ControlChannel.send(ControlResponse(ok: false, error: "\(error)"), over: connection)
                }
            case .memory:
                do {
                    let memory = try handler.controlMemory()
                    var response = handler.controlStatus()
                    response.memory = memory
                    try? ControlChannel.send(response, over: connection)
                } catch {
                    try? ControlChannel.send(ControlResponse(ok: false, error: "\(error)"), over: connection)
                }
            }
        }
    }
}

/// The client side, used by `agent-vm box start|stop|list` and `agent-vm exec`.
public enum ControlClient {
    /// How long a client waits for the supervisor's answer; a wedged supervisor must not hang
    /// `box stop` or `exec`.
    public static let answerTimeout = 30
    /// Sharing or unsharing: the supervisor waits up to 300 s for either (`SupervisorControl.shareLimit`, `unshareLimit`).
    public static let shareTimeout = 310

    /// One request on a fresh connection; the connection is closed afterwards.
    public static func request(_ op: ControlRequest.Operation, path: String) throws -> ControlResponse {
        return try request(ControlRequest(op: op), path: path)
    }

    public static func request(_ request: ControlRequest, path: String, timeout: Int = answerTimeout) throws -> ControlResponse {
        let socket = try ControlChannel.connect(path)
        defer { close(socket) }
        setReceiveTimeout(socket, seconds: timeout)
        try ControlChannel.send(request, over: socket)
        guard let (response, stray) = try ControlChannel.receive(ControlResponse.self, from: socket) else {
            throw GuestProtocolError.disconnected
        }
        if let stray {
            close(stray)
        }
        return response
    }

    /// Takes the shared folder `project` (as the supervisor records it) away from a box that
    /// still runs, at once and not after the supervisor's own delay, so that nothing in the box
    /// can change it from here on: for a session's report, which is of no use when what the
    /// session left running in the box changes a file after it. Returns why the box still
    /// shares the folder, for one line of warning (it may quote the box: print it with
    /// `Printable.line`); nil when it no longer does, or the box no longer runs. The next
    /// program started on the folder shares it again.
    ///
    /// The supervisor refuses to take a folder a program runs on, and may still count the
    /// caller's own program for a moment after it exited: a count above 0 is asked again
    /// (`attempts` times in all, `pause` microseconds apart) before it is believed.
    public static func takeAway(project: String, from box: Box, attempts: Int = 4, pause: useconds_t = 300_000) -> String? {
        var programs = 0
        for attempt in 0..<max(attempts, 1) {
            if attempt > 0 {
                usleep(pause)
            }
            guard box.isRunning else {
                return nil
            }
            guard let status = try? request(.status, path: box.controlSocketPath), status.ok else {
                return box.isRunning ? "the box did not answer" : nil
            }
            // A supervisor before 0.7.48 names its one folder in `project` alone, and counts
            // every program it runs.
            let shared = status.projects ?? status.project.map { [SharedFolder(path: $0, readOnly: status.projectReadOnly ?? false, programs: status.activeExecs ?? 0)] } ?? []
            guard let folder = shared.first(where: { $0.path == project }) else {
                // A program started since on a folder around the project, or inside it, took the
                // place of the project's share. That folder is not the caller's to take.
                return shared.first { !$0.readOnly && ProjectShare.overlaps($0.path, project) }.map { "it shares \($0.path)" }
            }
            // Shared again read only: the box cannot change it.
            guard !folder.readOnly else {
                return nil
            }
            programs = folder.programs
            if programs == 0 {
                // An older supervisor cannot decode the unshare.
                guard let version = status.supervisorVersion, !BoxStatus.isOlder(version, than: "0.7.27") else {
                    return "it was started by an agent-vm older than 0.7.27, which cannot take a folder away"
                }
                break
            }
        }
        guard programs == 0 else {
            return programs == 1 ? "a program still runs on it there" : "\(programs) programs still run on it there"
        }
        do {
            let response = try request(ControlRequest(op: .unshare, path: project), path: box.controlSocketPath, timeout: shareTimeout)
            return response.ok ? nil : response.error ?? "the box gave no reason"
        } catch {
            return box.isRunning ? "\(error)" : nil
        }
    }

    /// A connection to the guest daemon. Keep `control` open for as long as `guest` is in
    /// use: the supervisor closes the guest connection when `control` closes.
    /// With `project`, the supervisor shares it first (as `share` does) and keeps it shared,
    /// unchanged, until `control` closes - one step, so another client cannot switch it in
    /// between.
    /// `status` is the supervisor's status as the connection was lent (the guest's features).
    public static func openGuest(path: String, project: String? = nil, readOnly: Bool = false) throws -> (control: Int32, guest: Int32, status: ControlResponse) {
        let socket = try ControlChannel.connect(path)
        do {
            setReceiveTimeout(socket, seconds: project == nil ? answerTimeout : shareTimeout)
            try ControlChannel.send(ControlRequest(op: .open, path: project, readOnly: project == nil ? nil : readOnly), over: socket)
            guard let (response, passed) = try ControlChannel.receive(ControlResponse.self, from: socket) else {
                throw GuestProtocolError.disconnected
            }
            guard response.ok, let passed else {
                if let passed {
                    close(passed)
                }
                throw AgentVMError.supervisorRefused(response.error ?? "the supervisor sent no connection")
            }
            // The control connection now only has to stay open; nothing more is read.
            setReceiveTimeout(socket, seconds: 0)
            return (socket, passed, response)
        } catch {
            close(socket)
            throw error
        }
    }

    /// Seconds a new control connection has to send its first complete request.
    static let firstRequestTimeout = 60

    static func setReceiveTimeout(_ socket: Int32, seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        _ = setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
}
