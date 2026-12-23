// Tests/AgentVMKitTests/ControlClientTakeAwayTests.swift
//
// ControlClient.takeAway: a session's project is taken from a box that still runs before the
// session's report, and when that cannot be done the reason is returned for one line of warning.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

/// A supervisor that shares folders, counts the programs on each as a list of answers (the last
/// one repeats), and records what it was asked to unshare.
final class SharingHandler: ControlHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [[SharedFolder]]
    private var statusCount = 0
    private var taken: [String?] = []
    /// What an unshare is refused with; nil: it is done.
    private let refusal: String?
    /// True: answer as a supervisor before 0.7.48, with the first folder in `project` alone.
    private let oneFolderOnly: Bool
    private let activeExecs: Int
    /// The version answered with `oneFolderOnly`.
    private let olderVersion: String

    init(_ answers: [[SharedFolder]], refusal: String? = nil, oneFolderOnly: Bool = false, activeExecs: Int = 0, olderVersion: String = "0.7.30") {
        self.olderVersion = olderVersion
        self.answers = answers
        self.refusal = refusal
        self.oneFolderOnly = oneFolderOnly
        self.activeExecs = activeExecs
    }

    var statusRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return statusCount
    }

    var unshared: [String?] {
        lock.lock()
        defer { lock.unlock() }
        return taken
    }

    func controlStatus() -> ControlResponse {
        lock.lock()
        defer { lock.unlock() }
        statusCount += 1
        let folders = answers.count > 1 ? answers.removeFirst() : answers[0]
        if oneFolderOnly {
            return ControlResponse(ok: true, state: .ready, project: folders.first?.path, projectReadOnly: folders.first?.readOnly,
                                   supervisorVersion: olderVersion, activeExecs: activeExecs)
        }
        return ControlResponse(ok: true, state: .ready, project: folders.first?.path, projectReadOnly: folders.first?.readOnly,
                               projects: folders, supervisorVersion: "0.10.0", activeExecs: activeExecs)
    }

    func controlUnshare(path: String?) throws {
        lock.lock()
        defer { lock.unlock() }
        if let refusal {
            throw AgentVMError.supervisorRefused(refusal)
        }
        taken.append(path)
    }

    func controlOpenGuest(project: String?, readOnly: Bool) throws -> LentConnection { throw AgentVMError.guestRefused("not in tests") }
    func controlStop() {}
    func controlReload() throws {}
    func controlShare(path: String, readOnly: Bool) throws {}
    func controlView(interactive: Bool) throws {}
    func controlType(text: String?) throws {}
    func controlSyncClock() throws -> Double { throw AgentVMError.guestRefused("not in tests") }
    func controlMemory() throws -> BoxMemory { throw AgentVMError.supervisorRefused("no memory in tests") }
}

@Suite struct ControlClientTakeAwayTests {
    static let project = "/Users/me/src/app"

    /// A box whose folder is short enough for a control socket.
    func shortBox(_ folder: ShortFolder) throws -> (Box, BoxScratch) {
        let fixture = try BoxScratch()
        let created = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        return (Box(record: created.record, directory: URL(fileURLWithPath: folder.path, isDirectory: true)), fixture)
    }

    func shared(_ programs: Int, _ path: String = project) -> SharedFolder {
        return SharedFolder(path: path, readOnly: false, programs: programs)
    }

    @Test func aFolderNoProgramRunsOnIsTakenAtOnce() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        let handler = SharingHandler([[shared(0), shared(1, "/Users/me/src/doc")]])
        let server = try ControlServer(path: box.controlSocketPath, handler: handler)
        defer { server.close() }
        #expect(ControlClient.takeAway(project: Self.project, from: box, pause: 1000) == nil)
        // Only the session's folder, never every folder the box shares.
        #expect(handler.unshared == [Self.project])
        // Asked once; the answer to the unshare is a status too.
        #expect(handler.statusRequests == 2)
    }

    /// The supervisor may count the session's own program for a moment after it exited.
    @Test func aCountThatDropsToZeroIsWaitedFor() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        let handler = SharingHandler([[shared(1)], [shared(1)], [shared(0)]])
        let server = try ControlServer(path: box.controlSocketPath, handler: handler)
        defer { server.close() }
        #expect(ControlClient.takeAway(project: Self.project, from: box, pause: 1000) == nil)
        #expect(handler.unshared == [Self.project])
        // Asked three times; the answer to the unshare is a status too.
        #expect(handler.statusRequests == 4)
    }

    @Test func aFolderAnotherProgramRunsOnStaysAndTheReasonIsSaid() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        let handler = SharingHandler([[shared(2)]])
        let server = try ControlServer(path: box.controlSocketPath, handler: handler)
        defer { server.close() }
        #expect(ControlClient.takeAway(project: Self.project, from: box, pause: 1000) == "2 programs still run on it there")
        #expect(handler.unshared.isEmpty)
        #expect(handler.statusRequests == 4)

        let one = SharingHandler([[shared(1)]])
        server.close()
        let second = try ControlServer(path: box.controlSocketPath, handler: one)
        defer { second.close() }
        #expect(ControlClient.takeAway(project: Self.project, from: box, attempts: 2, pause: 1000) == "a program still runs on it there")
        #expect(one.unshared.isEmpty && one.statusRequests == 2)
    }

    @Test func aFolderTheBoxNoLongerSharesNeedsNothing() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        let handler = SharingHandler([[shared(0, "/Users/me/src/doc")]])
        let server = try ControlServer(path: box.controlSocketPath, handler: handler)
        defer { server.close() }
        #expect(ControlClient.takeAway(project: Self.project, from: box, pause: 1000) == nil)
        #expect(handler.unshared.isEmpty)
    }

    /// Once the session's program has ended, a program started on a folder around the project,
    /// or inside it, replaces the project's share: what is in both can still change.
    @Test func aFolderAroundOrInsideTheProjectIsSaid() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        for other in ["/Users/me/src", Self.project + "/lib"] {
            let handler = SharingHandler([[shared(1, "/Users/me/src/app2"), shared(1, other)]])
            let server = try ControlServer(path: box.controlSocketPath, handler: handler)
            defer { server.close() }
            #expect(ControlClient.takeAway(project: Self.project, from: box, pause: 1000) == "it shares \(other)")
            // Not the session's folder: left alone.
            #expect(handler.unshared.isEmpty)
        }
    }

    /// The box cannot change a folder it has read only, whatever runs on it.
    @Test func aReadOnlyFolderNeedsNothing() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        for path in [Self.project, "/Users/me/src"] {
            let handler = SharingHandler([[SharedFolder(path: path, readOnly: true, programs: 1)]])
            let server = try ControlServer(path: box.controlSocketPath, handler: handler)
            defer { server.close() }
            #expect(ControlClient.takeAway(project: Self.project, from: box, pause: 1000) == nil)
            #expect(handler.unshared.isEmpty)
        }
    }

    /// A supervisor before 0.7.27 cannot decode the unshare: said in words, and not asked.
    @Test func aSupervisorThatCannotUnshareIsSaid() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        let handler = SharingHandler([[shared(0)]], oneFolderOnly: true, olderVersion: "0.7.26")
        let server = try ControlServer(path: box.controlSocketPath, handler: handler)
        defer { server.close() }
        let reason = try #require(ControlClient.takeAway(project: Self.project, from: box, pause: 1000))
        #expect(reason.contains("older than 0.7.27"))
        #expect(handler.unshared.isEmpty)
    }

    @Test func aRefusalIsTheReason() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        let handler = SharingHandler([[shared(0)]], refusal: "box b1 is running programs on /Users/me/src/app; wait until they end")
        let server = try ControlServer(path: box.controlSocketPath, handler: handler)
        defer { server.close() }
        let reason = try #require(ControlClient.takeAway(project: Self.project, from: box, pause: 1000))
        #expect(reason.contains("is running programs on /Users/me/src/app"))
    }

    @Test func aStoppedBoxNeedsNothingAndIsNotAsked() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        // No lock held: no supervisor runs the box, whatever answers on its socket.
        let handler = SharingHandler([[shared(0)]])
        let server = try ControlServer(path: box.controlSocketPath, handler: handler)
        defer { server.close() }
        #expect(ControlClient.takeAway(project: Self.project, from: box, pause: 1000) == nil)
        #expect(handler.statusRequests == 0 && handler.unshared.isEmpty)
    }

    @Test func aRunningBoxThatDoesNotAnswerIsSaid() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        // Held, and no control socket.
        #expect(ControlClient.takeAway(project: Self.project, from: box, pause: 1000) == "the box did not answer")
    }

    /// A supervisor before 0.7.48 names one folder and counts every program it runs.
    @Test func anOlderSupervisorsFolderIsJudgedByEveryProgramItRuns() throws {
        let folder = try ShortFolder()
        let (box, _) = try shortBox(folder)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        let busy = SharingHandler([[shared(0)]], oneFolderOnly: true, activeExecs: 1)
        let server = try ControlServer(path: box.controlSocketPath, handler: busy)
        #expect(ControlClient.takeAway(project: Self.project, from: box, attempts: 2, pause: 1000) == "a program still runs on it there")
        #expect(busy.unshared.isEmpty)
        server.close()

        let idle = SharingHandler([[shared(0)]], oneFolderOnly: true)
        let second = try ControlServer(path: box.controlSocketPath, handler: idle)
        defer { second.close() }
        #expect(ControlClient.takeAway(project: Self.project, from: box, pause: 1000) == nil)
        #expect(idle.unshared == [Self.project])
    }
}
