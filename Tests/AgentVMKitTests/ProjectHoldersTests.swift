// Tests/AgentVMKitTests/ProjectHoldersTests.swift
//
// ProjectHolders: before an undo, a project is taken away from the running boxes where no
// program runs on it, and the boxes that still share it stop the undo (or, forced, are named).

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct ProjectHoldersTests {
    static let project = "/Users/me/src/app"

    /// A running box (its lock is held) with a fake supervisor, until `stop`.
    final class RunningBox {
        let box: Box
        let handler: SharingHandler
        private let folder: ShortFolder
        private let lock: FolderLock
        private let server: ControlServer

        init(_ name: String, in fixture: BoxScratch, _ handler: SharingHandler) throws {
            folder = try ShortFolder()
            let created = try fixture.boxes.create(name: name, from: fixture.image, imageStore: fixture.images)
            box = Box(record: created.record, directory: URL(fileURLWithPath: folder.path, isDirectory: true))
            lock = try #require(try FolderLock.tryAcquire(box.lockPath))
            self.handler = handler
            server = try ControlServer(path: box.controlSocketPath, handler: handler)
        }

        deinit {
            server.close()
            lock.release()
        }
    }

    func shared(_ programs: Int, _ path: String = project, readOnly: Bool = false) -> SharedFolder {
        return SharedFolder(path: path, readOnly: readOnly, programs: programs)
    }

    @Test func aFolderNoProgramRunsOnIsTakenFromEveryBox() throws {
        let fixture = try BoxScratch()
        let one = try RunningBox("b1", in: fixture, SharingHandler([[shared(0), shared(1, "/Users/me/src/doc")]]))
        let two = try RunningBox("b2", in: fixture, SharingHandler([[shared(0)]]))
        // Asked only: nothing is taken, and nothing would be left.
        #expect(ProjectHolders.release(Self.project, from: [one.box, two.box], take: false, pause: 1000).isEmpty)
        #expect(one.handler.unshared.isEmpty && two.handler.unshared.isEmpty)
        var taken: [String] = []
        let holders = ProjectHolders.release(Self.project, from: [one.box, two.box], pause: 1000, taken: { taken.append("\($0) \($1)") })
        #expect(holders.isEmpty)
        #expect(taken == ["b1 \(Self.project)", "b2 \(Self.project)"])
        // Only the project, never another folder the box shares.
        #expect(one.handler.unshared == [Self.project])
        #expect(two.handler.unshared == [Self.project])
        #expect(ProjectHolders.refusal(holders, wholeTree: false, forced: false) == nil)
        #expect(ProjectHolders.refusal(holders, wholeTree: true, forced: false) == nil)
    }

    @Test func aBoxWithAProgramOnTheProjectHoldsIt() throws {
        let fixture = try BoxScratch()
        let busy = try RunningBox("b1", in: fixture, SharingHandler([[shared(2)]]))
        let idle = try RunningBox("b2", in: fixture, SharingHandler([[shared(0)]]))
        // Asked first, the answer is the same and the box without a program keeps the folder.
        let asked = ProjectHolders.release(Self.project, from: [busy.box, idle.box], take: false, attempts: 2, pause: 1000)
        #expect(asked == [ProjectHolders.Holder(box: "b1", folder: Self.project, programs: 2)])
        #expect(idle.handler.unshared.isEmpty)
        let holders = ProjectHolders.release(Self.project, from: [busy.box, idle.box], attempts: 2, pause: 1000)
        #expect(holders == asked)
        #expect(busy.handler.unshared.isEmpty)
        #expect(idle.handler.unshared == [Self.project])

        let refusal = try #require(ProjectHolders.refusal(holders, wholeTree: false, forced: false))
        #expect(refusal.contains("box b1 runs 2 programs on /Users/me/src/app"))
        #expect(refusal.contains("agent-vm box stop b1") && refusal.contains("--force"))
        // Forced, the undo goes ahead; a whole-tree undo does not.
        #expect(ProjectHolders.refusal(holders, wholeTree: false, forced: true) == nil)
        let whole = try #require(ProjectHolders.refusal(holders, wholeTree: true, forced: true))
        #expect(whole.contains("swaps the folder under that box") && !whole.contains("--force"))
    }

    /// The supervisor may count a program for a moment after it exited.
    @Test func aCountThatDropsToZeroIsWaitedFor() throws {
        let fixture = try BoxScratch()
        let box = try RunningBox("b1", in: fixture, SharingHandler([[shared(1)], [shared(1)], [shared(0)]]))
        #expect(ProjectHolders.release(Self.project, from: [box.box], pause: 1000).isEmpty)
        #expect(box.handler.unshared == [Self.project])
    }

    /// A share of a folder around the project, or inside it, reaches the project's files too.
    @Test func foldersAroundAndInsideTheProjectCount() throws {
        let fixture = try BoxScratch()
        let around = try RunningBox("b1", in: fixture, SharingHandler([[shared(0, "/Users/me/src")]]))
        let inside = try RunningBox("b2", in: fixture, SharingHandler([[shared(1, "/Users/me/src/app/sub")]]))
        let beside = try RunningBox("b3", in: fixture, SharingHandler([[shared(1, "/Users/me/src/application")]]))
        let holders = ProjectHolders.release(Self.project, from: [around.box, inside.box, beside.box], attempts: 1, pause: 1000)
        #expect(holders == [ProjectHolders.Holder(box: "b2", folder: "/Users/me/src/app/sub", programs: 1)])
        #expect(around.handler.unshared == ["/Users/me/src"])
        #expect(inside.handler.unshared.isEmpty)
        // A folder that only begins with the same letters is another folder.
        #expect(beside.handler.unshared.isEmpty && beside.handler.statusRequests == 1)
    }

    /// realpath keeps /System/Volumes/Data in front of a folder's other name.
    @Test func aFolderSharedByItsOtherNameCounts() throws {
        let fixture = try BoxScratch()
        let folder = try ShortFolder()
        let project = folder.path + "/app"
        for path in [project + "/sub", folder.path + "/application"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let other = "/System/Volumes/Data" + folder.path
        try #require(FileSystem.identity(other) == FileSystem.identity(folder.path))
        for path in [other, other + "/app", other + "/app/sub"] {
            let box = try RunningBox("b\(path.count)", in: fixture, SharingHandler([[shared(0, path), shared(0, other + "/application")]]))
            #expect(ProjectHolders.release(project, from: [box.box], pause: 1000).isEmpty)
            #expect(box.handler.unshared == [path])
        }
    }

    /// A box a newer agent-vm runs, say: it holds its lock, and its record cannot be read here.
    @Test func aRunningBoxWithAnUnreadableRecordHoldsTheUndo() throws {
        let fixture = try BoxScratch()
        for name in ["b1", "b2", "b3"] {
            _ = try fixture.boxes.create(name: name, from: fixture.image, imageStore: fixture.images)
        }
        let listed = try fixture.boxes.list().boxes
        #expect(listed.count == 3)
        // b1 is readable and b2 damaged, both running; b3 is damaged and stopped.
        let locks = try listed.prefix(2).map { try #require(try FolderLock.tryAcquire($0.lockPath)) }
        defer { locks.forEach { $0.release() } }
        for box in listed.dropFirst() {
            try Data("{".utf8).write(to: box.directory.appendingPathComponent(BoxStore.recordName))
        }
        let holders = ProjectHolders.unreadable(in: fixture.boxes, listed: try fixture.boxes.list().boxes)
        #expect(holders.map(\.box) == ["b2"] && holders.first?.folder == nil)
        let refusal = try #require(ProjectHolders.refusal(holders, wholeTree: false, forced: false))
        #expect(refusal.contains("box b2 runs with a record this agent-vm cannot read, so whether it shares the project is not known"))
        // Without its record the box is being deleted.
        try FileManager.default.removeItem(at: listed[1].directory.appendingPathComponent(BoxStore.recordName))
        #expect(ProjectHolders.unreadable(in: fixture.boxes, listed: try fixture.boxes.list().boxes).isEmpty)
    }

    @Test func aReadOnlyShareCountsOnlyForAWholeTreeUndo() throws {
        let fixture = try BoxScratch()
        let idle = try RunningBox("b1", in: fixture, SharingHandler([[shared(0, readOnly: true)]]))
        let busy = try RunningBox("b2", in: fixture, SharingHandler([[shared(1, readOnly: true)]]))
        // The box cannot change the files: nothing is taken and nothing holds the undo.
        #expect(ProjectHolders.release(Self.project, from: [idle.box, busy.box], attempts: 1, pause: 1000).isEmpty)
        #expect(idle.handler.unshared.isEmpty && busy.handler.unshared.isEmpty)

        let holders = ProjectHolders.release(Self.project, from: [idle.box, busy.box], readOnlyToo: true, attempts: 1, pause: 1000)
        #expect(holders == [ProjectHolders.Holder(box: "b2", folder: Self.project, readOnly: true, programs: 1)])
        #expect(idle.handler.unshared == [Self.project])
        let refusal = try #require(ProjectHolders.refusal(holders, wholeTree: true, forced: true))
        #expect(refusal.contains("box b2 runs 1 program on /Users/me/src/app (shared read only)"))
    }

    @Test func aBoxThatIsNotRunningIsNotAsked() throws {
        let fixture = try BoxScratch()
        let folder = try ShortFolder()
        let created = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        let box = Box(record: created.record, directory: URL(fileURLWithPath: folder.path, isDirectory: true))
        // No lock held: no supervisor runs the box, whatever answers on its socket.
        let handler = SharingHandler([[shared(1)]])
        let server = try ControlServer(path: box.controlSocketPath, handler: handler)
        defer { server.close() }
        #expect(ProjectHolders.release(Self.project, from: [box], pause: 1000).isEmpty)
        #expect(handler.statusRequests == 0)
    }

    /// Held, and no control socket: what the box shares is not known, so it counts.
    @Test func aRunningBoxThatDoesNotAnswerHoldsTheUndo() throws {
        let fixture = try BoxScratch()
        let folder = try ShortFolder()
        let created = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        let box = Box(record: created.record, directory: URL(fileURLWithPath: folder.path, isDirectory: true))
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        defer { lock.release() }
        let holders = ProjectHolders.release(Self.project, from: [box], pause: 1000)
        #expect(holders == [ProjectHolders.Holder(box: "b1", folder: nil)])
        let refusal = try #require(ProjectHolders.refusal(holders, wholeTree: false, forced: false))
        #expect(refusal.contains("box b1 did not answer"))
        #expect(ProjectHolders.refusal(holders, wholeTree: false, forced: true) == nil)
        // Not known to share the project: a whole-tree undo can be forced past it too.
        #expect(ProjectHolders.refusal(holders, wholeTree: true, forced: false)?.contains("--force") == true)
        #expect(ProjectHolders.refusal(holders, wholeTree: true, forced: true) == nil)
    }

    @Test func aRefusedUnshareIsSaidWithItsReasonMadePrintable() throws {
        let fixture = try BoxScratch()
        let box = try RunningBox("b1", in: fixture, SharingHandler([[shared(0)]], refusal: "the guest said \u{1B}[31mno"))
        let holders = ProjectHolders.release(Self.project, from: [box.box], pause: 1000)
        #expect(holders.count == 1 && holders.first?.programs == 0 && holders.first?.reason?.contains("the guest said") == true)
        let refusal = try #require(ProjectHolders.refusal(holders, wholeTree: false, forced: false, quoted: { $0.replacingOccurrences(of: "\u{1B}", with: "?") }))
        #expect(refusal.contains("box b1 still shares /Users/me/src/app (") && !refusal.contains("\u{1B}"))
    }

    /// A supervisor before 0.7.48 names one folder and counts every program it runs; one
    /// before 0.7.27 cannot take a folder away.
    @Test func olderSupervisorsAreJudgedByWhatTheyCanSayAndDo() throws {
        let fixture = try BoxScratch()
        let busy = try RunningBox("b1", in: fixture, SharingHandler([[shared(0)]], oneFolderOnly: true, activeExecs: 1))
        let idle = try RunningBox("b2", in: fixture, SharingHandler([[shared(0)]], oneFolderOnly: true))
        let old = try RunningBox("b3", in: fixture, SharingHandler([[shared(0)]], oneFolderOnly: true, olderVersion: "0.7.20"))
        let holders = ProjectHolders.release(Self.project, from: [busy.box, idle.box, old.box], attempts: 1, pause: 1000)
        #expect(holders.map(\.box) == ["b1", "b3"])
        #expect(holders.first?.programs == 1)
        #expect(holders.last?.reason?.contains("older than 0.7.27") == true)
        #expect(idle.handler.unshared == [Self.project] && old.handler.unshared.isEmpty)
    }

    /// Collects what `waiting` is told, from the thread it is told on.
    final class Waits: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [String] = []
        func add(_ line: String) {
            lock.lock()
            said.append(line)
            lock.unlock()
        }
        var lines: [String] {
            lock.lock()
            defer { lock.unlock() }
            return said
        }
    }

    /// No waiting in this test: it is handed each notice and decides when it comes due.
    @Test func aBoxSlowToGiveAFolderUpIsNamedOnceMeanwhile() throws {
        let fixture = try BoxScratch()
        let slow = try RunningBox("b1", in: fixture, SharingHandler([[shared(0)]]))
        let quick = try RunningBox("b2", in: fixture, SharingHandler([[shared(0)]]))
        let waits = Waits()

        // Due before the box has answered: the box and the folder are named, once.
        var delays: [Double] = []
        var taken: [String] = []
        var holders = ProjectHolders.release(Self.project, from: [slow.box], pause: 1000, waitNoticeAfter: 3,
                                             waiting: { waits.add("\($0) \($1)") },
                                             later: { seconds, notice in
                                                 delays.append(seconds)
                                                 notice.perform()
                                             },
                                             taken: { box, _ in taken.append(box) })
        #expect(holders.isEmpty)
        #expect(delays == [3])
        #expect(taken == ["b1"])
        #expect(waits.lines == ["b1 \(Self.project)"])

        // Due only after the box answered, while `taken` still runs: nothing is said.
        var pending: [DispatchWorkItem] = []
        holders = ProjectHolders.release(Self.project, from: [quick.box], pause: 1000,
                                         waiting: { waits.add("\($0) \($1)") },
                                         later: { _, notice in pending.append(notice) },
                                         taken: { box, _ in
                                             taken.append(box)
                                             pending.forEach { $0.perform() }
                                         })
        #expect(holders.isEmpty)
        #expect(taken == ["b1", "b2"])
        #expect(pending.count == 1)
        pending.forEach { $0.perform() }
        #expect(waits.lines == ["b1 \(Self.project)"])

        // Asked only, nothing is waited for.
        var asked = 0
        let left = ProjectHolders.release(Self.project, from: [slow.box, quick.box], take: false, pause: 1000,
                                          waiting: { waits.add("\($0) \($1)") }, later: { _, _ in asked += 1 })
        #expect(left.isEmpty && asked == 0)
        #expect(waits.lines.count == 1)
    }
}
