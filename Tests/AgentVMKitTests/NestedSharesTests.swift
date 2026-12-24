// Tests/AgentVMKitTests/NestedSharesTests.swift
//
// Two running boxes with folders one inside the other, the outer one for writing: found, and
// said as one warning.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct NestedSharesTests {
    static let project = "/Users/me/src/app"

    func shared(_ path: String, readOnly: Bool = false) -> SharedFolder {
        return SharedFolder(path: path, readOnly: readOnly, programs: 0)
    }

    /// By name alone, as the folders here do not exist.
    func found(_ others: [(box: String, folders: [SharedFolder])], project: String = project, readOnly: Bool = false) -> [NestedShares.Finding] {
        return NestedShares.findings(project: project, readOnly: readOnly, others: others)
    }

    @Test func aWritableFolderAboveTheProjectIsFound() {
        let above = NestedShares.Finding(box: "b2", folder: "/Users/me/src", above: true)
        #expect(found([("b2", [shared("/Users/me/src")])]) == [above])
        // Whatever the mode the project is shared in: the other box does the swapping.
        #expect(found([("b2", [shared("/Users/me/src")])], readOnly: true) == [above])
        // Read only there, nothing in it can be replaced from that box.
        #expect(found([("b2", [shared("/Users/me/src", readOnly: true)])]).isEmpty)
        // Several levels up, and several boxes.
        #expect(found([("b2", [shared("/Users/me")]), ("b3", [shared("/Users/me/src"), shared("/Users/me/other")])])
            == [NestedShares.Finding(box: "b2", folder: "/Users/me", above: true), above.with(box: "b3")])
    }

    @Test func aFolderInsideAWritableProjectIsFound() {
        let inside = NestedShares.Finding(box: "b2", folder: "/Users/me/src/app/vendor/lib", above: false)
        #expect(found([("b2", [shared("/Users/me/src/app/vendor/lib")])]) == [inside])
        // Read only in the other box too: it is this box that could replace it.
        #expect(found([("b2", [shared("/Users/me/src/app/vendor/lib", readOnly: true)])]) == [inside])
        // A project shared read only replaces nothing.
        #expect(found([("b2", [shared("/Users/me/src/app/vendor/lib")])], readOnly: true).isEmpty)
    }

    @Test func otherFoldersAreNoPair() {
        // The same folder, a folder beside it, and one whose name only begins the same way.
        #expect(found([("b2", [shared(Self.project), shared("/Users/me/src/doc"), shared("/Users/me/src/app2"), shared("/Users/me/sr")])]).isEmpty)
        #expect(found([]).isEmpty)
        #expect(found([("b2", [])]).isEmpty)
    }

    /// Another name of the same place is the same place: realpath keeps /System/Volumes/Data.
    @Test func aFolderAboveByItsOtherNameIsFound() throws {
        let scratch = try Scratch()
        let outer = scratch.root.appendingPathComponent("outer").path
        let inner = outer + "/inner"
        try FileManager.default.createDirectory(atPath: inner, withIntermediateDirectories: true)
        let other = "/System/Volumes/Data" + outer
        guard FileSystem.identity(other) == FileSystem.identity(outer), !other.hasPrefix(outer) else {
            return
        }
        #expect(NestedShares.isAbove(other, inner))
        #expect(NestedShares.isAbove(outer, "/System/Volumes/Data" + inner))
        // The same folder by two names is not above itself, and nothing is above its parent.
        #expect(!NestedShares.isAbove(other, outer))
        #expect(!NestedShares.isAbove(inner, other))
        #expect(!NestedShares.isAbove("/", "/") && NestedShares.isAbove("/", inner))
        #expect(found([("b2", [shared(other)])], project: inner) == [NestedShares.Finding(box: "b2", folder: other, above: true)])
    }

    /// The other running boxes are asked what they share; the box itself and stopped boxes are not.
    @Test func runningBoxesAreAsked() throws {
        let fixture = try BoxScratch()
        let own = try ProjectHoldersTests.RunningBox("b1", in: fixture, SharingHandler([[shared("/Users/me")]]))
        let outer = try ProjectHoldersTests.RunningBox("b2", in: fixture, SharingHandler([[shared("/Users/me/src"), shared("/Users/me/doc")]]))
        let beside = try ProjectHoldersTests.RunningBox("b3", in: fixture, SharingHandler([[shared("/Users/me/src/other")]]))
        let stopped = try fixture.boxes.create(name: "b4", from: fixture.image, imageStore: fixture.images)
        let boxes = [own.box, outer.box, beside.box, stopped]
        #expect(NestedShares.findings(project: Self.project, readOnly: false, box: "b1", among: boxes)
            == [NestedShares.Finding(box: "b2", folder: "/Users/me/src", above: true)])
        #expect(own.handler.statusRequests == 0)
        #expect(outer.handler.statusRequests == 1 && beside.handler.statusRequests == 1)
        // A running box that does not answer is left out, within the wait given.
        // Its control socket is listened on and never answered, as a supervisor that hangs.
        let folder = try ShortFolder()
        let created = try fixture.boxes.create(name: "b5", from: fixture.image, imageStore: fixture.images)
        let silent = Box(record: created.record, directory: URL(fileURLWithPath: folder.path, isDirectory: true))
        let lock = try #require(try FolderLock.tryAcquire(silent.lockPath))
        defer { lock.release() }
        let listener = try ControlChannel.listen(silent.controlSocketPath)
        defer { close(listener) }
        let began = ContinuousClock.now
        #expect(NestedShares.findings(project: Self.project, readOnly: false, box: "b1", among: boxes + [silent], answerWait: 1).map(\.box) == ["b2"])
        let waited = ContinuousClock.now - began
        #expect(waited > .milliseconds(500) && waited < .seconds(4), "waited \(waited)")
        // Asked for another box, this one's folder counts.
        #expect(NestedShares.findings(project: Self.project, readOnly: false, box: "b3", among: boxes).map(\.box) == ["b1", "b2"])
    }

    @Test func theWarningNamesBoxesFoldersAndTheWayOut() {
        #expect(NestedShares.warning([], project: Self.project, box: "b1") == nil)
        let above = NestedShares.warning([NestedShares.Finding(box: "b2", folder: "/Users/me/src", above: true)], project: Self.project, box: "b1")
        #expect(above?.hasPrefix("box b2 has /Users/me/src for writing, a folder above /Users/me/src/app.") == true)
        #expect(above?.contains("share the outer folder read only (--read-only), or stop that box.") == true)
        #expect(above?.contains("the next time it is shared") == true)
        let two = NestedShares.warning([NestedShares.Finding(box: "b2", folder: "/Users/me/src", above: true),
                                        NestedShares.Finding(box: "b3", folder: "/Users/me", above: true)], project: Self.project, box: "b1")
        #expect(two?.hasPrefix("box b2 has /Users/me/src for writing, and box b3 has /Users/me for writing, folders above /Users/me/src/app.") == true)
        #expect(two?.contains("share the outer folders read only (--read-only), or stop those boxes.") == true)
        #expect(above?.contains("inside") == false)
        let inside = NestedShares.warning([NestedShares.Finding(box: "b2", folder: "/Users/me/src/app/lib", above: false)], project: Self.project, box: "b1")
        #expect(inside?.hasPrefix("box b2 shares /Users/me/src/app/lib, inside /Users/me/src/app, which box b1 gets for writing.") == true)
        #expect(inside?.contains("a folder above") == false)
        #expect(inside?.contains("share /Users/me/src/app read only (--read-only), or stop box b1.") == true)
        // Paths are written as the caller shows them.
        let shown = NestedShares.warning([NestedShares.Finding(box: "b2", folder: "/Users/me/src", above: true)], project: Self.project, box: "b1") {
            $0.replacingOccurrences(of: "/Users/me", with: "~")
        }
        #expect(shown?.hasPrefix("box b2 has ~/src for writing, a folder above ~/src/app.") == true)
        #expect(shown?.contains("/Users/me") == false)
    }
}

private extension NestedShares.Finding {
    func with(box: String) -> NestedShares.Finding {
        return NestedShares.Finding(box: box, folder: folder, above: above)
    }
}
