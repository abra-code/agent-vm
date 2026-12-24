// Tests/AgentVMKitTests/BoxTests.swift
//
// Box store, folder locks and the supervisor's control socket. Running a box needs the signed
// binary and a real image; that is covered end to end (see the commit note's Verification).

import Darwin
import Foundation
import Synchronization
import Testing
@testable import AgentVMKit
import Virtualization

/// Swaps two entries again and again on a thread of its own until `finish`, as a box racing a
/// check on the Mac would.
final class LinkSwapper: Sendable {
    private let stop = Atomic<Bool>(false)
    private let done = DispatchSemaphore(value: 0)

    init(_ first: String, _ second: String) {
        Thread.detachNewThread { [self] in
            while !stop.load(ordering: .relaxed) {
                _ = renamex_np(first, second, UInt32(RENAME_SWAP))
            }
            done.signal()
        }
    }

    func finish() {
        stop.store(true, ordering: .relaxed)
        done.wait()
    }
}

/// A scratch store with a fake "ready" image (small files standing in for the disk).
final class BoxScratch {
    let scratch: Scratch
    var images: ImageStore
    var boxes: BoxStore
    var image: GoldenImage

    init(state: ImageRecord.State = .ready) throws {
        scratch = try Scratch()
        let root = scratch.root.appendingPathComponent("store", isDirectory: true)
        images = ImageStore(root: root)
        boxes = BoxStore(root: root, builtInPacks: TestPacks.repository)
        let (created, lock) = try images.create(ImageStoreTests.record("dev", state: state))
        lock.release()
        for (url, text) in [(created.diskURL, "disk"), (created.auxiliaryStorageURL, "aux"),
                            (created.hardwareModelURL, "hw"), (created.machineIdentifierURL, "id")] {
            try Data(text.utf8).write(to: url)
        }
        try ImageBuilder.writePassword("secret", to: created.passwordURL)
        image = created
    }
}

@Suite struct BoxStoreTests {
    @Test func createClonesTheImageWithANewIdentity() throws {
        let fixture = try BoxScratch()
        let box = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        #expect(box.record.image == "dev")
        #expect(box.record.userName == "agent")
        #expect(box.record.cpuCount == 4)
        #expect(box.record.macAddress != fixture.image.record.macAddress)
        #expect(try String(contentsOf: box.diskURL, encoding: .utf8) == "disk")
        #expect(try String(contentsOf: box.auxiliaryStorageURL, encoding: .utf8) == "aux")
        #expect(try Data(contentsOf: box.machineIdentifierURL) != Data("id".utf8))
        #expect(try FileSystem.status(box.passwordURL.path).st_mode & 0o777 == 0o600)
        #expect(try fixture.boxes.box(named: "b1").record == box.record)
        #expect(!box.isRunning)
    }

    /// A record's sizes are added to and rounded all over; one no machine could have is a
    /// damaged record, not a number to do sums with.
    @Test func recordsWithImpossibleNumbersAreDamagedRecords() throws {
        let fixture = try BoxScratch()
        let box = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        func rewrite(_ url: URL, _ key: String, _ value: String) throws {
            let text = try String(contentsOf: url, encoding: .utf8)
            let changed = text.replacingOccurrences(of: #""\#(key)" : [0-9]+"#, with: "\"\(key)\" : \(value)", options: .regularExpression)
            #expect(changed != text)
            try Data(changed.utf8).write(to: url)
        }
        let boxRecord = box.directory.appendingPathComponent(BoxStore.recordName)
        let imageRecord = fixture.image.directory.appendingPathComponent(ImageStore.recordName)
        let good = (try Data(contentsOf: boxRecord), try Data(contentsOf: imageRecord))
        for (key, value) in [("memoryBytes", "18446744073709551615"), ("memoryBytes", "0"), ("cpuCount", "0"), ("cpuCount", "100000")] {
            try rewrite(boxRecord, key, value)
            try rewrite(imageRecord, key, value)
            #expect(throws: AgentVMError.self) { try fixture.boxes.box(named: "b1") }
            #expect(throws: AgentVMError.self) { try fixture.images.image(named: "dev") }
            try good.0.write(to: boxRecord)
            try good.1.write(to: imageRecord)
        }
        try rewrite(imageRecord, "diskBytes", "18446744073709551615")
        #expect(throws: AgentVMError.self) { try fixture.images.image(named: "dev") }
        try good.1.write(to: imageRecord)
        // The image's revision is counted up and its durations are shown as whole seconds.
        for extra in [#""revision" : 9223372036854775807"#, #""revision" : -1"#, #""updateSeconds" : 1e300"#, #""installSeconds" : -1"#] {
            let text = try #require(String(data: good.1, encoding: .utf8))
            let changed = text.replacingOccurrences(of: #""cpuCount" :"#, with: "\(extra),\n  \"cpuCount\" :")
            #expect(changed != text)
            try Data(changed.utf8).write(to: imageRecord)
            #expect(throws: AgentVMError.self) { try fixture.images.image(named: "dev") }
        }
        try Data(try #require(String(data: good.1, encoding: .utf8)).replacingOccurrences(of: #""cpuCount" :"#, with: "\"revision\" : 3,\n  \"updateSeconds\" : 41.5,\n  \"cpuCount\" :").utf8).write(to: imageRecord)
        #expect(try fixture.images.image(named: "dev").record.revision == 3)
        try good.1.write(to: imageRecord)
        #expect(try fixture.boxes.box(named: "b1").record == box.record)
        #expect(BoxStore.createCommand(name: "b1", image: "dev", record: box.record, network: BoxNetwork(mode: .off, allow: [])).contains("--memory-gb 8"))
    }

    @Test func resourcesCanBeOverridden() throws {
        let fixture = try BoxScratch()
        let box = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images, cpuCount: 2, memoryBytes: 4 << 30)
        #expect(box.record.cpuCount == 2)
        #expect(box.record.memoryBytes == 4 << 30)
    }

    @Test func onlyReadyAndIdleImagesAreCloned() throws {
        let unfinished = try BoxScratch(state: .provisioning)
        #expect(throws: AgentVMError.wrongImageState(name: "dev", state: "provisioning", operation: "create a box from")) {
            _ = try unfinished.boxes.create(name: "b1", from: unfinished.image, imageStore: unfinished.images)
        }

        let fixture = try BoxScratch()
        let lock = try #require(try fixture.images.tryLock(fixture.image))
        #expect(throws: AgentVMError.imageBusy("dev")) {
            _ = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        }
        lock.release()
        _ = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        #expect(throws: AgentVMError.boxExists("b1")) {
            _ = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        }
        #expect(throws: AgentVMError.invalidBoxName("../b")) {
            _ = try fixture.boxes.create(name: "../b", from: fixture.image, imageStore: fixture.images)
        }
    }

    @Test func aRunningBoxCannotBeDeleted() throws {
        let fixture = try BoxScratch()
        let box = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        #expect(box.isRunning)
        #expect(throws: AgentVMError.boxRunning("b1")) {
            try fixture.boxes.delete(named: "b1")
        }
        lock.release()
        #expect(!box.isRunning)
        try fixture.boxes.delete(named: "b1")
        #expect(throws: AgentVMError.boxNotFound("b1")) {
            _ = try fixture.boxes.box(named: "b1")
        }
        // The image is untouched.
        #expect(try String(contentsOf: fixture.image.diskURL, encoding: .utf8) == "disk")
    }

    @Test func listSortsAndReportsDamagedRecords() throws {
        let fixture = try BoxScratch()
        #expect(try fixture.boxes.list().boxes.isEmpty)
        for name in ["zz", "aa"] {
            _ = try fixture.boxes.create(name: name, from: fixture.image, imageStore: fixture.images)
        }
        let damaged = fixture.boxes.boxesDirectory.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)
        let (boxes, problems) = try fixture.boxes.list()
        #expect(boxes.map(\.name) == ["aa", "zz"])
        #expect(problems.count == 1)
    }

    /// box recreate: a fresh clone and identity with the box's own settings; the log goes.
    @Test func recreateKeepsTheSettingsAndStartsAfresh() throws {
        let fixture = try BoxScratch()
        let network = BoxNetwork(mode: .allowlist, allow: ["*.example.com", "pack:github"])
        let old = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images, cpuCount: 2,
                                           memoryBytes: 3 << 30, network: network, disposable: true)
        try Data("written in the box".utf8).write(to: old.diskURL)
        try Data("{}\n".utf8).write(to: old.execLogURL)
        let identity = try Data(contentsOf: old.machineIdentifierURL)
        let box = try fixture.boxes.recreate(name: "b1", from: fixture.image, imageStore: fixture.images)
        #expect(box.record.cpuCount == 2 && box.record.memoryBytes == 3 << 30)
        #expect(box.record.network == network && box.record.disposable == true)
        #expect(box.record.macAddress != old.record.macAddress)
        #expect(try Data(contentsOf: box.machineIdentifierURL) != identity)
        #expect(try String(contentsOf: box.diskURL, encoding: .utf8) == "disk")
        #expect(!FileManager.default.fileExists(atPath: box.execLogURL.path))
        #expect(try fixture.boxes.box(named: "b1").record == box.record)
    }

    /// box set: a stopped box takes other CPUs and memory and keeps everything else; a running
    /// one is refused and unchanged.
    @Test func aStoppedBoxTakesAnotherSize() throws {
        let fixture = try BoxScratch()
        let made = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images, cpuCount: 2, memoryBytes: 3 << 30)
        try Data("written in the box".utf8).write(to: made.diskURL)
        var box = try fixture.boxes.resize(named: "b1", memoryBytes: 5 << 30)
        #expect(box.record.cpuCount == 2 && box.record.memoryBytes == 5 << 30)
        box = try fixture.boxes.resize(named: "b1", cpuCount: 1)
        #expect(box.record.cpuCount == 1 && box.record.memoryBytes == 5 << 30)
        var expected = made.record
        expected.cpuCount = 1
        expected.memoryBytes = 5 << 30
        #expect(try fixture.boxes.box(named: "b1").record == expected)
        #expect(try String(contentsOf: box.diskURL, encoding: .utf8) == "written in the box")
        // What a supervisor does once it holds the lock: a box read before the change is read again.
        #expect(try BoxStore.reread(made).record == expected)
        // Nothing asked: nothing changed.
        #expect(try fixture.boxes.resize(named: "b1").record == expected)

        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        #expect(throws: AgentVMError.boxRunning("b1")) {
            _ = try fixture.boxes.resize(named: "b1", memoryBytes: 2 << 30)
        }
        lock.release()
        #expect(try fixture.boxes.box(named: "b1").record == expected)
        #expect(throws: AgentVMError.boxNotFound("nope")) {
            _ = try fixture.boxes.resize(named: "nope", cpuCount: 2)
        }
    }

    /// More than this Mac can give a machine is refused when it is asked for, by create and by
    /// set, and nothing is made or changed.
    @Test func aSizeThisMacCannotRunIsRefused() throws {
        let fixture = try BoxScratch()
        let tooMuch = VZVirtualMachineConfiguration.maximumAllowedMemorySize + (1 << 30)
        #expect(throws: AgentVMError.self) {
            _ = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images, memoryBytes: tooMuch)
        }
        #expect(throws: AgentVMError.boxNotFound("b1")) {
            _ = try fixture.boxes.box(named: "b1")
        }
        let box = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        #expect(throws: AgentVMError.self) {
            _ = try fixture.boxes.resize(named: "b1", memoryBytes: tooMuch)
        }
        #expect(throws: AgentVMError.self) {
            _ = try fixture.boxes.resize(named: "b1", cpuCount: VZVirtualMachineConfiguration.maximumAllowedCPUCount + 1)
        }
        #expect(try fixture.boxes.box(named: "b1").record == box.record)

        #expect(MachineSize.problem(cpuCount: nil, memoryBytes: nil, maximumCPUs: 8, maximumMemoryBytes: 16 << 30) == nil)
        #expect(MachineSize.problem(cpuCount: 8, memoryBytes: 16 << 30, maximumCPUs: 8, maximumMemoryBytes: 16 << 30) == nil)
        #expect(MachineSize.problem(cpuCount: 9, memoryBytes: nil, maximumCPUs: 8, maximumMemoryBytes: 16 << 30)?.contains("9 CPUs") == true)
        #expect(MachineSize.problem(cpuCount: nil, memoryBytes: 17 << 30, maximumCPUs: 8, maximumMemoryBytes: 16 << 30)?.contains("17 GB") == true)
    }

    /// The start's warning: said when the boxes that run together leave the Mac less than its
    /// reserve, with the numbers; not before.
    @Test func boxesThatLeaveTheMacTooLittleMemoryAreSaid() throws {
        let host: UInt64 = 24 << 30
        #expect(MachineSize.memoryWarning(starting: 8 << 30, running: [], hostBytes: host) == nil)
        #expect(MachineSize.memoryWarning(starting: 8 << 30, running: [8 << 30], hostBytes: host) == nil)
        #expect(MachineSize.memoryWarning(starting: 18 << 30, running: [], hostBytes: host) == nil)
        let alone = try #require(MachineSize.memoryWarning(starting: 20 << 30, running: [], hostBytes: host))
        #expect(alone.hasPrefix("this box has 20 GB of this Mac's 24 GB"))
        let beside = try #require(MachineSize.memoryWarning(starting: 12 << 30, running: [8 << 30], hostBytes: host))
        #expect(beside.hasPrefix("with this box (12 GB) and 1 already running, boxes have 20 GB of this Mac's 24 GB"))
        // A Mac smaller than the reserve, and sums that do not fit a number.
        #expect(MachineSize.memoryWarning(starting: 4 << 30, running: [], hostBytes: 4 << 30) != nil)
        #expect(MachineSize.memoryWarning(starting: UInt64.max, running: [UInt64.max], hostBytes: host) != nil)
        #expect(MachineSize.gigabytes(3 << 30) == 3 && MachineSize.gigabytes((3 << 30) + 1) == 4)

        // What a start adds to: the boxes whose lock is held, without the one that starts.
        let fixture = try BoxScratch()
        let first = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images, memoryBytes: 3 << 30)
        _ = try fixture.boxes.create(name: "b2", from: fixture.image, imageStore: fixture.images, memoryBytes: 4 << 30)
        #expect(fixture.boxes.runningMemory(except: "b2").isEmpty)
        let lock = try #require(try FolderLock.tryAcquire(first.lockPath))
        #expect(fixture.boxes.runningMemory(except: "b2") == [3 << 30])
        #expect(fixture.boxes.runningMemory(except: "b1").isEmpty)
        lock.release()
    }

    /// The least memory a box starts with: a macOS box under 3 GB is refused by create, set and
    /// start; one that starts but is small for its system gets a note, a Linux box from 1 GB.
    @Test func aBoxTooSmallToStartIsRefused() throws {
        #expect(MachineSize.memoryRefusal(memoryBytes: 3 << 30, guest: .macOS) == nil)
        #expect(MachineSize.memoryRefusal(memoryBytes: 2 << 30, guest: .macOS) == "a macOS box needs at least 3 GB of memory: with 2 GB, macOS does not finish starting")
        #expect(MachineSize.memoryRefusal(memoryBytes: 1 << 30, guest: .linux) == nil)
        #expect(MachineSize.smallMemoryNote(memoryBytes: 4 << 30, guest: .macOS, screen: false) == nil)
        #expect(MachineSize.smallMemoryNote(memoryBytes: 3 << 30, guest: .macOS, screen: false)?.hasPrefix("a macOS box of 3 GB starts, but macOS itself uses about 3 GB") == true)
        #expect(MachineSize.smallMemoryNote(memoryBytes: 2 << 30, guest: .linux, screen: false) == nil)
        #expect(MachineSize.smallMemoryNote(memoryBytes: 1 << 30, guest: .linux, screen: false)?.hasPrefix("a Linux box of 1 GB has only about half of it free and no swap") == true)
        // A Linux box with a desktop uses up to 1.9 GB: 4 GB suits it with an agent.
        #expect(MachineSize.smallMemoryNote(memoryBytes: 4 << 30, guest: .linux, screen: true) == nil)
        #expect(MachineSize.smallMemoryNote(memoryBytes: 2 << 30, guest: .linux, screen: true)?.hasPrefix("a Linux box of 2 GB with a desktop has little of it free and no swap") == true)
        #expect(MachineSize.smallMemoryNote(memoryBytes: 2 << 30, guest: .linux, screen: true)?.hasSuffix("4 GB or more suits a desktop and an agent") == true)
        // A size between whole GB is not rounded up to the limit it is under.
        #expect(MachineSize.memoryRefusal(memoryBytes: (3 << 30) - 1, guest: .macOS)?.contains("with 2.9 GB") == true)
        #expect(MachineSize.smallMemoryNote(memoryBytes: 7 << 29, guest: .macOS, screen: false)?.hasPrefix("a macOS box of 3.5 GB starts") == true)

        let fixture = try BoxScratch()
        #expect(throws: AgentVMError.self) {
            _ = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images, memoryBytes: 2 << 30)
        }
        #expect(throws: AgentVMError.boxNotFound("b1")) {
            _ = try fixture.boxes.box(named: "b1")
        }
        let box = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images, memoryBytes: 3 << 30)
        #expect(throws: AgentVMError.self) {
            _ = try fixture.boxes.resize(named: "b1", memoryBytes: 2 << 30)
        }
        #expect(try fixture.boxes.box(named: "b1").record == box.record)
        // A box too small from before the check: its start is refused before anything runs.
        var small = box.record
        small.memoryBytes = 2 << 30
        do {
            _ = try BoxLauncher.start(Box(record: small, directory: box.directory), executable: "/usr/bin/false") { _ in }
            Issue.record("a box of 2 GB was started")
        } catch {
            #expect("\(error)".contains("a macOS box needs at least 3 GB") && "\(error)".contains("agent-vm box set b1 --memory-gb 4"), "\(error)")
        }
        // Nor is it recreated: the refusal comes before the delete.
        try SessionStore.encoder.encode(small).write(to: box.directory.appendingPathComponent(BoxStore.recordName))
        #expect(throws: AgentVMError.self) {
            _ = try fixture.boxes.recreate(name: "b1", from: fixture.image, imageStore: fixture.images)
        }
        #expect(try fixture.boxes.box(named: "b1").record == small)
    }

    /// Refusals come before the delete and leave the box as it was.
    @Test func recreateRefusesBeforeDeleting() throws {
        let fixture = try BoxScratch()
        let box = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        let lock = try #require(try FolderLock.tryAcquire(box.lockPath))
        #expect(throws: AgentVMError.boxRunning("b1")) {
            _ = try fixture.boxes.recreate(name: "b1", from: fixture.image, imageStore: fixture.images)
        }
        lock.release()
        let busy = try #require(try fixture.images.tryLock(fixture.image))
        #expect(throws: AgentVMError.imageBusy("dev")) {
            _ = try fixture.boxes.recreate(name: "b1", from: fixture.image, imageStore: fixture.images)
        }
        busy.release()
        let unfinished = try fixture.images.update(fixture.image) { $0.state = .provisioning }
        #expect(throws: AgentVMError.self) {
            _ = try fixture.boxes.recreate(name: "b1", from: unfinished, imageStore: fixture.images)
        }
        #expect(try fixture.boxes.box(named: "b1").record == box.record)
        // Larger than this Mac allows (made on a larger Mac): `create` would refuse it after the delete.
        var large = box.record
        large.cpuCount = VZVirtualMachineConfiguration.maximumAllowedCPUCount + 1
        large.memoryBytes = VZVirtualMachineConfiguration.maximumAllowedMemorySize + (1 << 30)
        try SessionStore.encoder.encode(large).write(to: box.directory.appendingPathComponent(BoxStore.recordName))
        do {
            _ = try fixture.boxes.recreate(name: "b1", from: fixture.image, imageStore: fixture.images)
            Issue.record("a box larger than this Mac allows was recreated")
        } catch {
            let expected = MachineSize.fittingCommand(box: "b1", cpuCount: large.cpuCount, memoryBytes: large.memoryBytes)
            #expect("\(error)".contains("more than this Mac allows a box") && "\(error)".contains(expected), "\(error)")
        }
        #expect(try fixture.boxes.box(named: "b1").record == large)
    }

    /// A box's control socket, Boxes/<name>/control.sock, must fit 103 bytes: the longest name
    /// is what the store's path leaves, at most 63.
    @Test func theLongestBoxNameIsWhatTheSocketPathLeaves() throws {
        #expect(BoxStore.maxNameLength(boxes: "/s/Boxes") == 63)
        let deep = "/" + String(repeating: "d", count: 70) + "/Boxes"
        let limit = BoxStore.maxNameLength(boxes: deep)
        #expect(limit < 63)
        #expect((deep + "/" + String(repeating: "n", count: limit) + "/" + BoxStore.controlSocketName).utf8.count == ControlChannel.maxPathBytes)
        #expect(BoxStore.maxNameLength(boxes: "/" + String(repeating: "d", count: 100)) == 0)
        let fixture = try BoxScratch()
        #expect(fixture.boxes.maxBoxNameLength == BoxStore.maxNameLength(boxes: fixture.boxes.boxesDirectory.path))
    }

    /// A name longer than the store leaves is refused by create and rename, before anything is
    /// made; one exactly as long works.
    @Test func createAndRenameRefuseANameTooLongForTheStore() throws {
        let fixture = try BoxScratch()
        let limit = fixture.boxes.maxBoxNameLength
        try #require(limit >= 10 && limit < 63)
        let longest = "b" + String(repeating: "x", count: limit - 1)
        let tooLong = longest + "x"
        #expect(throws: AgentVMError.boxNameTooLong(name: tooLong, limit: limit, boxes: fixture.boxes.boxesDirectory.path, existing: false)) {
            _ = try fixture.boxes.create(name: tooLong, from: fixture.image, imageStore: fixture.images)
        }
        #expect(!FileSystem.exists(fixture.boxes.boxesDirectory.appendingPathComponent(tooLong).path))
        _ = try fixture.boxes.create(name: longest, from: fixture.image, imageStore: fixture.images)
        _ = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        #expect(throws: AgentVMError.boxNameTooLong(name: tooLong, limit: limit, boxes: fixture.boxes.boxesDirectory.path, existing: false)) {
            try fixture.boxes.rename("b1", to: tooLong)
        }
        #expect(try fixture.boxes.list().boxes.map(\.name) == [longest, "b1"].sorted())
    }

    /// A box whose name no longer fits (its store moved deeper, or it was made before the check)
    /// is refused by recreate before the delete and by start before a supervisor is spawned,
    /// each telling to rename it.
    @Test func aBoxWhoseNameNoLongerFitsIsRefusedBeforeAnythingHappens() throws {
        let fixture = try BoxScratch()
        let limit = fixture.boxes.maxBoxNameLength
        try #require(limit >= 10 && limit < 63)
        let name = "b" + String(repeating: "x", count: limit - 1)
        _ = try fixture.boxes.create(name: name, from: fixture.image, imageStore: fixture.images)
        let moved = fixture.scratch.root.appendingPathComponent("deeper", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        let root = moved.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.moveItem(at: fixture.boxes.root, to: root)
        let images = ImageStore(root: root)
        let boxes = BoxStore(root: root, builtInPacks: TestPacks.repository)
        let expected = AgentVMError.boxNameTooLong(name: name, limit: boxes.maxBoxNameLength, boxes: boxes.boxesDirectory.path, existing: true)
        #expect("\(expected)".contains("agent-vm box rename \(name)"))
        #expect(throws: expected) {
            _ = try boxes.recreate(name: name, from: try images.image(named: "dev"), imageStore: images)
        }
        let box = try boxes.box(named: name)
        #expect(throws: expected) {
            _ = try BoxLauncher.start(box, executable: "/usr/bin/false") { _ in }
        }
        #expect(!FileSystem.exists(box.logURL.path))
    }

    @Test func theFittingCommandChangesOnlyWhatIsOver() {
        #expect(MachineSize.fittingCommand(box: "b1", cpuCount: 12, memoryBytes: 8 << 30, maximumCPUs: 8, maximumMemoryBytes: 64 << 30)
            == "`agent-vm box set b1 --cpus 8`")
        // A limit between whole GB is rounded down, so the command is taken.
        #expect(MachineSize.fittingCommand(box: "b1", cpuCount: 4, memoryBytes: 64 << 30, maximumCPUs: 8, maximumMemoryBytes: (16 << 30) - (1 << 20))
            == "`agent-vm box set b1 --memory-gb 15`")
        #expect(MachineSize.fittingCommand(box: "b1", cpuCount: 12, memoryBytes: 64 << 30, maximumCPUs: 8, maximumMemoryBytes: 16 << 30)
            == "`agent-vm box set b1 --cpus 8 --memory-gb 16`")
    }

    /// A disposable box is not recreated while a collection runs: it could take the new box
    /// for the old one's garbage.
    @Test func recreateWaitsForACollection() throws {
        let fixture = try BoxScratch()
        let box = try fixture.boxes.create(name: "d1", from: fixture.image, imageStore: fixture.images, disposable: true)
        let collecting = try #require(try FolderLock.tryAcquire(fixture.boxes.boxesDirectory.appendingPathComponent(BoxStore.gcLockName).path))
        #expect(throws: AgentVMError.self) {
            _ = try fixture.boxes.recreate(name: "d1", from: fixture.image, imageStore: fixture.images, collectionPatience: .milliseconds(100))
        }
        #expect(try fixture.boxes.box(named: "d1").record == box.record)
        collecting.release()
        let recreated = try fixture.boxes.recreate(name: "d1", from: fixture.image, imageStore: fixture.images)
        #expect(recreated.record.disposable == true)
    }

    /// A box records when its image was built and how often it was updated; once `image
    /// update` changed the image, or another was built under its name, the box needs
    /// recreating. A box from before that was recorded says nothing.
    @Test func aBoxNeedsRecreatingAfterItsImageWasUpdatedOrRebuilt() throws {
        let fixture = try BoxScratch()
        let box = try fixture.boxes.create(name: "b1", from: fixture.image, imageStore: fixture.images)
        #expect(box.record.imageCreatedAt == fixture.image.record.createdAt)
        #expect(box.record.imageRevision == 0)
        #expect(box.record.needs(image: fixture.image.record).isEmpty)

        let updated = try fixture.images.update(fixture.image) {
            $0.revision = 1
            $0.macOSBuild = "26A434"
        }
        #expect(box.record.needs(image: updated.record) == [BoxNeed(kind: .recreate, reason: .imageUpdated, macOSBuild: "26A434", system: "macOS 26A434")])
        let recreated = try fixture.boxes.recreate(name: "b1", from: updated, imageStore: fixture.images)
        #expect(recreated.record.imageRevision == 1)
        #expect(recreated.record.needs(image: updated.record).isEmpty)

        var rebuilt = updated.record
        rebuilt.createdAt = rebuilt.createdAt.addingTimeInterval(60)
        rebuilt.revision = nil
        #expect(recreated.record.needs(image: rebuilt) == [BoxNeed(kind: .recreate, reason: .imageRebuilt, macOSBuild: "26A434", system: "macOS 26A434")])

        var old = recreated.record
        old.imageCreatedAt = nil
        old.imageRevision = nil
        #expect(old.needs(image: rebuilt).isEmpty)
        // Its JSON says why.
        let json = String(decoding: try SessionStore.encoder.encode(box.record.needs(image: updated.record)), as: UTF8.self)
        #expect(json.contains("\"reason\" : \"image-updated\""))
    }

    /// A box records the image's guest daemon; once the image's changes (image update-guest),
    /// the box needs recreating, and recreating it takes the new one.
    @Test func aBoxNeedsRecreatingAfterItsImagesGuestChanged() throws {
        let fixture = try BoxScratch()
        let image = try fixture.images.update(fixture.image) {
            $0.guestVersion = "0.4.2"
            $0.guestDigest = "aaaa"
        }
        let box = try fixture.boxes.create(name: "b1", from: image, imageStore: fixture.images)
        #expect(box.record.guestVersion == "0.4.2")
        #expect(box.record.guestDigest == "aaaa")
        #expect(box.record.needs(image: image.record).isEmpty)

        let updated = try fixture.images.update(image) {
            $0.guestVersion = "0.4.3"
            $0.guestDigest = "bbbb"
        }
        #expect(box.record.needs(image: updated.record) == [BoxNeed(kind: .recreate, guestVersion: "0.4.3", reason: .guestUpdate)])
        // Nothing to compare: the image is gone, or not ready, or either digest unknown.
        #expect(box.record.needs(image: nil).isEmpty)
        var building = updated.record
        building.state = .provisioning
        #expect(box.record.needs(image: building).isEmpty)
        var unknown = box.record
        unknown.guestDigest = nil
        #expect(unknown.needs(image: updated.record).isEmpty)

        let recreated = try fixture.boxes.recreate(name: "b1", from: updated, imageStore: fixture.images)
        #expect(recreated.record.guestDigest == "bbbb")
        #expect(recreated.record.needs(image: updated.record).isEmpty)

        // Given the image as it was before an update that ended since, create records the
        // image as it is under its lock, which is what it clones.
        let stale = try fixture.boxes.create(name: "b2", from: image, imageStore: fixture.images)
        #expect(stale.record.guestDigest == "bbbb")
    }

    /// The command given when the box was deleted but could not be created again.
    @Test func theCreateCommandReadsBackInAShell() {
        let record = BoxRecord(formatVersion: 1, name: "b1", image: "dev", macOSVersion: "27.0", macOSBuild: "26A428", guestProtocol: 1,
                               createdAt: Date(), cpuCount: 4, memoryBytes: 8 << 30, macAddress: "", userName: "agent",
                               network: nil, disposable: true)
        let network = BoxNetwork(mode: .allowlist, allow: ["*.example.com", "github.com:22", "it's"])
        #expect(BoxStore.createCommand(name: "b1", image: "dev", record: record, network: network)
                == "agent-vm box create b1 --image dev --cpus 4 --memory-gb 8 --net allowlist --allow '*.example.com' --allow github.com:22 --allow 'it'\\''s' --disposable")
    }

    /// A damaged box.json is named as a box record, not an image record.
    @Test func aDamagedRecordIsABoxRecord() throws {
        let fixture = try BoxScratch()
        let box = try fixture.boxes.create(name: "dmg", from: fixture.image, imageStore: fixture.images)
        try Data("{".utf8).write(to: box.directory.appendingPathComponent(BoxStore.recordName))
        do {
            _ = try fixture.boxes.box(named: "dmg")
            Issue.record("a damaged record was read")
        } catch {
            #expect("\(error)".hasPrefix("box record "), "\(error)")
            #expect("\(error)".contains("box.json is unusable"), "\(error)")
        }
    }
}

@Suite struct FolderLockTests {
    @Test func oneHolderAtATime() throws {
        let scratch = try Scratch()
        let path = scratch.root.appendingPathComponent(".lock").path
        #expect(!FolderLock.isHeld(path))
        let first = try #require(try FolderLock.tryAcquire(path))
        #expect(try FolderLock.tryAcquire(path) == nil)
        #expect(FolderLock.isHeld(path))
        first.release()
        #expect(!FolderLock.isHeld(path))
    }

    /// A holder that lets go within the patience (an isHeld test) does not make a taker fail.
    @Test func patienceOutlastsABriefHolder() throws {
        let scratch = try Scratch()
        let path = scratch.root.appendingPathComponent(".lock").path
        let brief = try #require(try FolderLock.tryAcquire(path))
        // A thread of its own: under a full parallel test run, a global queue can be kept
        // busy for longer than the patience.
        Thread.detachNewThread {
            usleep(50_000)
            brief.release()
        }
        let taken = try #require(try FolderLock.tryAcquire(path, patience: .seconds(2)))
        let clock = ContinuousClock()
        let began = clock.now
        #expect(try FolderLock.tryAcquire(path, patience: .milliseconds(100)) == nil)
        #expect(clock.now - began >= .milliseconds(100))
        taken.release()
    }
}

/// A stand-in supervisor: lends one end of a socket pair per open.
final class FakeHandler: ControlHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var releasedCount = 0
    private var stops = 0
    private var views: [Bool] = []
    private(set) var typed: [String] = []
    var ready = true
    /// The far ends of lent pairs, to check what the client received.
    private(set) var farEnds: [Int32] = []

    var released: Int {
        lock.lock()
        defer { lock.unlock() }
        return releasedCount
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stops
    }

    func controlStatus() -> ControlResponse {
        return ControlResponse(ok: true, state: ready ? .ready : .starting, guestVersion: "9.9.9", pid: getpid())
    }

    func controlOpenGuest(project: String?, readOnly: Bool) throws -> LentConnection {
        if let project {
            try controlShare(path: project, readOnly: readOnly)
        }
        guard ready else {
            throw AgentVMError.guestRefused("not ready")
        }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AgentVMError.system(operation: "socketpair", code: errno)
        }
        lock.lock()
        farEnds.append(pair[1])
        lock.unlock()
        let near = pair[0]
        return LentConnection(descriptor: near, release: { [self] in
            close(near)
            lock.lock()
            releasedCount += 1
            lock.unlock()
        })
    }

    func controlReload() throws {}

    func controlMemory() throws -> BoxMemory {
        throw AgentVMError.supervisorRefused("no memory in tests")
    }

    private(set) var sharedPaths: [String] = []

    private(set) var unsharedPaths: [String?] = []

    func controlUnshare(path: String?) throws {
        lock.lock()
        unsharedPaths.append(path)
        lock.unlock()
    }

    func controlShare(path: String, readOnly: Bool) throws {
        lock.lock()
        sharedPaths.append(path)
        lock.unlock()
    }

    var viewRequests: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return views
    }

    func controlView(interactive: Bool) throws {
        lock.lock()
        views.append(interactive)
        lock.unlock()
        throw AgentVMError.supervisorRefused("no screen in tests")
    }

    func controlSyncClock() throws -> Double {
        return 2.5
    }

    func controlType(text: String?) throws {
        lock.lock()
        typed.append(text ?? "<password>")
        lock.unlock()
        throw AgentVMError.supervisorRefused("no screen in tests")
    }

    func controlStop() {
        lock.lock()
        stops += 1
        lock.unlock()
    }
}

/// A short folder for sockets: the temporary folder's path is too long for a Unix socket.
final class ShortFolder {
    let path: String

    init() throws {
        var template = Array("/private/tmp/avm-XXXXXX".utf8CString)
        guard let created = mkdtemp(&template) else {
            throw AgentVMError.system(operation: "mkdtemp", code: errno)
        }
        path = String(cString: created)
    }

    deinit {
        try? FileSystem.removeTree(path)
    }
}

@Suite struct ControlChannelTests {
    func socketPath(_ folder: ShortFolder) -> String {
        return folder.path + "/control.sock"
    }

    @Test func statusAndStop() throws {
        let scratch = try ShortFolder()
        let handler = FakeHandler()
        let server = try ControlServer(path: socketPath(scratch), handler: handler)
        defer { server.close() }
        let status = try ControlClient.request(.status, path: socketPath(scratch))
        #expect(status == ControlResponse(ok: true, state: .ready, guestVersion: "9.9.9", pid: getpid()))
        let stop = try ControlClient.request(.stop, path: socketPath(scratch))
        #expect(stop.state == .stopping)
        #expect(handler.stopCount == 1)
    }

    /// sync-clock answers with the status and how far the guest's clock was off.
    @Test func syncClockReturnsTheOffset() throws {
        let scratch = try ShortFolder()
        let server = try ControlServer(path: socketPath(scratch), handler: FakeHandler())
        defer { server.close() }
        let response = try ControlClient.request(ControlRequest(op: .syncClock), path: socketPath(scratch))
        #expect(response.ok)
        #expect(response.clockOffset == 2.5)
    }

    /// A view request reaches the handler with its mode; the handler's refusal comes back.
    @Test func viewRequestsReachTheHandler() throws {
        let scratch = try ShortFolder()
        let handler = FakeHandler()
        let server = try ControlServer(path: socketPath(scratch), handler: handler)
        defer { server.close() }
        let response = try ControlClient.request(ControlRequest(op: .view, interactive: true), path: socketPath(scratch))
        #expect(!response.ok)
        #expect(response.error?.contains("no screen in tests") == true)
        #expect(handler.viewRequests == [true])
    }

    @Test func theSocketIsPrivateAndRemovedOnClose() throws {
        let scratch = try ShortFolder()
        let server = try ControlServer(path: socketPath(scratch), handler: FakeHandler())
        #expect(try FileSystem.status(socketPath(scratch)).st_mode & 0o777 == 0o600)
        server.close()
        #expect(!FileSystem.exists(socketPath(scratch)))
        #expect(throws: (any Error).self) {
            _ = try ControlClient.request(.status, path: socketPath(scratch))
        }
    }

    @Test func openPassesAWorkingDescriptorUntilTheClientCloses() throws {
        let scratch = try ShortFolder()
        let handler = FakeHandler()
        let server = try ControlServer(path: socketPath(scratch), handler: handler)
        defer { server.close() }
        let (control, guest, _) = try ControlClient.openGuest(path: socketPath(scratch))
        // What the client writes on the passed descriptor arrives at the far end.
        #expect(write(guest, "ping", 4) == 4)
        var buffer = [UInt8](repeating: 0, count: 4)
        let far = try #require(handler.farEnds.first)
        #expect(read(far, &buffer, 4) == 4)
        #expect(String(decoding: buffer, as: UTF8.self) == "ping")
        #expect(handler.released == 0)
        close(guest)
        close(control)
        var released = false
        for _ in 0..<50 where !released {
            released = handler.released == 1
            Thread.sleep(forTimeInterval: 0.05)
        }
        #expect(released)
        close(far)
    }

    @Test func openIsRefusedWhileStarting() throws {
        let scratch = try ShortFolder()
        let handler = FakeHandler()
        handler.ready = false
        let server = try ControlServer(path: socketPath(scratch), handler: handler)
        defer { server.close() }
        #expect(throws: AgentVMError.self) {
            _ = try ControlClient.openGuest(path: socketPath(scratch))
        }
    }

    @Test func anotherVersionIsRefused() throws {
        let scratch = try ShortFolder()
        let server = try ControlServer(path: socketPath(scratch), handler: FakeHandler())
        defer { server.close() }
        let socket = try ControlChannel.connect(socketPath(scratch))
        defer { close(socket) }
        struct Future: Encodable { var v = 7; var op = "status" }
        try ControlChannel.send(Future(), over: socket)
        let (response, _) = try #require(try ControlChannel.receive(ControlResponse.self, from: socket))
        #expect(!response.ok)
        #expect(response.error?.contains("7") == true)
    }

    /// What no agent-vm sends: a length below zero or past the limit, text that is not a
    /// request, nothing but nesting, two messages in one write. Each gets a refusal and its
    /// connection is closed; the server goes on answering.
    @Test(.timeLimit(.minutes(1)))
    func messagesOfTheWrongShapeAreRefusedAndTheServerGoesOn() throws {
        let scratch = try ShortFolder()
        let handler = FakeHandler()
        let server = try ControlServer(path: socketPath(scratch), handler: handler)
        defer { server.close() }
        func framed(_ text: String) -> [UInt8] {
            return Int32(text.utf8.count).bigEndianBytes + Array(text.utf8)
        }
        let status = "{\"v\":\(ControlChannel.version),\"op\":\"status\"}"
        let stop = "{\"v\":\(ControlChannel.version),\"op\":\"stop\"}"
        let cases: [(String, [UInt8])] = [
            ("a length below zero", Int32(-1).bigEndianBytes),
            ("the smallest length", Int32.min.bigEndianBytes),
            ("a length past the limit", Int32(ControlChannel.maxMessage + 1).bigEndianBytes),
            ("the largest length", Int32.max.bigEndianBytes),
            ("not JSON", framed("status")),
            ("no operation", framed("{\"v\":\(ControlChannel.version)}")),
            ("an unknown operation", framed("{\"v\":\(ControlChannel.version),\"op\":\"format\"}")),
            ("nothing but nesting", framed(String(repeating: "[", count: 60_000))),
            ("nested objects", framed(String(repeating: "{\"a\":", count: 12_000))),
            ("two messages in one write", framed(status) + framed(stop)),
        ]
        for (name, bytes) in cases {
            let socket = try ControlChannel.connect(socketPath(scratch))
            defer { close(socket) }
            let written = bytes.withUnsafeBytes { write(socket, $0.baseAddress, $0.count) }
            #expect(written == bytes.count, "\(name)")
            let (response, _) = try #require(try ControlChannel.receive(ControlResponse.self, from: socket), "\(name)")
            #expect(!response.ok, "\(name)")
            // Nothing more comes: the connection is closed, not served further.
            #expect(try ControlChannel.receive(ControlResponse.self, from: socket) == nil, "\(name)")
        }
        // The second message of the pair was not acted on.
        #expect(handler.stopCount == 0)
        #expect(try ControlClient.request(.status, path: socketPath(scratch)).ok)
    }

    /// Connections that say nothing, half a length, or half a message, and stay: each holds
    /// one thread of the server and nothing else, so a request beside them is answered.
    @Test(.timeLimit(.minutes(1)))
    func stalledConnectionsDoNotStopTheServer() throws {
        let scratch = try ShortFolder()
        let server = try ControlServer(path: socketPath(scratch), handler: FakeHandler())
        defer { server.close() }
        // 60, not hundreds: both ends of each are descriptors of this test process.
        var stalled: [Int32] = []
        defer { stalled.forEach { close($0) } }
        for index in 0..<60 {
            // The server's queue of connections not yet accepted is short: one made while it
            // is full is refused, and made again.
            var connected = try? ControlChannel.connect(socketPath(scratch))
            for _ in 0..<200 where connected == nil {
                usleep(10_000)
                connected = try? ControlChannel.connect(socketPath(scratch))
            }
            let socket = try #require(connected)
            stalled.append(socket)
            let bytes: [UInt8]
            switch index % 3 {
            case 0: bytes = []
            case 1: bytes = [0, 0]
            default: bytes = Int32(40).bigEndianBytes + Array("{\"v\":".utf8)
            }
            #expect(bytes.withUnsafeBytes { write(socket, $0.baseAddress, $0.count) } == bytes.count)
        }
        #expect(try ControlClient.request(.status, path: socketPath(scratch)).ok)
        // They are let go when their clients close, and the server still answers.
        stalled.forEach { close($0) }
        stalled = []
        #expect(try ControlClient.request(.status, path: socketPath(scratch)).ok)
    }

    /// The server serves only its own user. Another user cannot be played here, so the check
    /// is asked about a user this process is not.
    @Test func thePeerMustBeTheSameUser() throws {
        var pair: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer {
            close(pair[0])
            close(pair[1])
        }
        #expect(ControlChannel.peerIsSameUser(pair[0]))
        #expect(ControlChannel.peerIsSameUser(pair[0], expected: geteuid()))
        #expect(!ControlChannel.peerIsSameUser(pair[0], expected: geteuid() + 1))
        #expect(!ControlChannel.peerIsSameUser(pair[0], expected: 0) || geteuid() == 0)
        // Not a socket at all: no peer, no service.
        let file = open("/dev/null", O_RDONLY)
        defer { close(file) }
        #expect(!ControlChannel.peerIsSameUser(file))
    }

    /// More descriptors than the receive buffer holds: the kernel still reports all of them in
    /// cmsg_len, so a count taken from it alone would read past the buffer and close whatever
    /// numbers it found there.
    @Test func tooManyPassedDescriptorsAreNotReadPastTheBuffer() throws {
        var pair: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer {
            close(pair[0])
            close(pair[1])
        }
        let sentinel = open("/dev/null", O_RDONLY)
        defer { close(sentinel) }
        let passed = (0..<6).map { _ in open("/dev/null", O_RDONLY) }
        defer { passed.forEach { close($0) } }

        let json = try JSONEncoder().encode(ControlResponse(ok: true))
        var bytes = Int32(json.count).bigEndianBytes
        bytes.append(contentsOf: json)
        let controlLength = MemoryLayout<cmsghdr>.size + MemoryLayout<Int32>.size * passed.count
        let control = UnsafeMutableRawPointer.allocate(byteCount: controlLength, alignment: MemoryLayout<cmsghdr>.alignment)
        defer { control.deallocate() }
        let header = control.assumingMemoryBound(to: cmsghdr.self)
        header.pointee.cmsg_len = socklen_t(controlLength)
        header.pointee.cmsg_level = SOL_SOCKET
        header.pointee.cmsg_type = SCM_RIGHTS
        for (index, descriptor) in passed.enumerated() {
            (control + MemoryLayout<cmsghdr>.size + index * MemoryLayout<Int32>.size).storeBytes(of: descriptor, as: Int32.self)
        }
        let sent = bytes.withUnsafeMutableBytes { raw -> Int in
            var vector = iovec(iov_base: raw.baseAddress, iov_len: raw.count)
            return withUnsafeMutablePointer(to: &vector) { vectorPointer in
                var message = msghdr()
                message.msg_iov = vectorPointer
                message.msg_iovlen = 1
                message.msg_control = control
                message.msg_controllen = socklen_t(controlLength)
                return sendmsg(pair[0], &message, 0)
            }
        }
        #expect(sent == bytes.count)

        let (response, received) = try #require(try ControlChannel.receive(ControlResponse.self, from: pair[1]))
        #expect(response.ok)
        let descriptor = try #require(received)
        #expect(fcntl(descriptor, F_GETFD) >= 0)
        close(descriptor)
        #expect(fcntl(sentinel, F_GETFD) >= 0)
    }

    @Test func tooLongASocketPathIsExplained() throws {
        let path = "/tmp/" + String(repeating: "x", count: 120) + "/control.sock"
        #expect(throws: (any Error).self) {
            _ = try ControlChannel.listen(path)
        }
    }
}

@Suite struct ProjectShareTests {
    @Test func theAutomountTagIsApples() {
        #expect(ProjectShare.tag == VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
    }

    @Test func projectsAreMountedOnTheirParent() {
        let mount = ProjectShare.mountRequests("/Users/me/src/app")
        #expect(mount.map(\.argv) == [["/bin/mkdir", "-p", "/Users/me/src"], ["/sbin/mount_virtiofs", ProjectShare.tag, "/Users/me/src"]])
        #expect(mount.allSatisfy { $0.user == "root" })
        let unmount = ProjectShare.unmountRequest("/Users/me/src/app")
        #expect(unmount.argv?.first == "/bin/sh" && unmount.argv?.last == "/Users/me/src" && unmount.user == "root")
        #expect(ProjectShare.parentContentsRequest("/Users/me/src/app").argv?[1] == "/Users/me/src")
    }

    @Test func linuxMountsThePathItself() {
        let path = "/Users/me/src/app"
        let mount = ProjectShare.mountRequests(path, guest: .linux, readOnly: false)
        #expect(mount.map(\.argv) == [["/usr/bin/mkdir", "-p", path],
                                      ["/usr/bin/mount", "-t", "virtiofs", "-o", "nosuid,nodev", "agent-vm-project", path]])
        #expect(mount.allSatisfy { $0.user == "root" && $0.cwd == "/" })
        // What the share would hide is anything in the path itself that is not a folder.
        #expect(ProjectShare.hiddenContentsRequest(path, guest: .linux).argv == ["/usr/bin/find", path, "-mindepth", "1", "!", "-type", "d", "-print", "-quit"])
        #expect(ProjectShare.mountPoint(path, guest: .linux) == path)
        // A macOS guest is sent what it always was: its parent, its own tag.
        #expect(ProjectShare.mountRequests(path, guest: .macOS, readOnly: true).map(\.argv) == ProjectShare.mountRequests(path).map(\.argv))
        #expect(ProjectShare.hiddenContentsRequest(path, guest: .macOS).argv == ProjectShare.parentContentsRequest(path).argv)
        #expect(ProjectShare.unmountRequest(path, guest: .macOS).argv == ProjectShare.unmountRequest(path).argv)
        #expect(ProjectShare.mountPoint(path, guest: .macOS) == "/Users/me/src")
    }

    @Test func aReadOnlyShareIsMountedReadOnly() {
        let mount = ProjectShare.mountRequests("/Users/me/src/app", guest: .linux, readOnly: true)
        #expect(mount[1].argv?[4] == "nosuid,nodev,ro")
    }

    @Test func theTagsDiffer() {
        #expect(ProjectShare.tag(for: .linux) == "agent-vm-project")
        #expect(ProjectShare.tag(for: .macOS) == ProjectShare.tag)
        #expect(ProjectShare.tag(for: .linux) != ProjectShare.tag(for: .macOS))
    }

    @Test func aLinuxBoxHasADeviceForEachFolder() {
        let tags = ProjectShare.tags(for: .linux)
        #expect(tags.count == ProjectShare.slots(for: .linux) && tags.count > 1)
        // The first keeps the tag of one-folder boxes; every tag is its own.
        #expect(tags.first == "agent-vm-project" && tags[1] == "agent-vm-project-2")
        #expect(Set(tags).count == tags.count)
        // A macOS box has one device, with Apple's automount tag.
        #expect(ProjectShare.tags(for: .macOS) == [ProjectShare.tag] && ProjectShare.slots(for: .macOS) == 1)
        let mount = ProjectShare.mountRequests("/Users/me/src/app", guest: .linux, readOnly: false, tag: tags[3])
        #expect(mount[1].argv?[5] == tags[3])
    }

    @Test func foldersOverlapWhenOneIsInsideTheOther() {
        #expect(ProjectShare.overlaps("/Users/me/src", "/Users/me/src"))
        #expect(ProjectShare.overlaps("/Users/me/src", "/Users/me/src/app"))
        #expect(ProjectShare.overlaps("/Users/me/src/app", "/Users/me/src"))
        // A shared start of the name is not a folder inside the other.
        #expect(!ProjectShare.overlaps("/Users/me/src/app", "/Users/me/src/app2"))
        #expect(!ProjectShare.overlaps("/Users/me/a", "/Users/me/b"))
    }

    @Test func aNewFolderGoesBesideTheOthers() {
        let a = SharedProject(path: "/p/a", readOnly: false, tag: "t1", programs: 1)
        let b = SharedProject(path: "/p/b", readOnly: true, tag: "t2", programs: 0)
        #expect(ProjectShare.room(for: "/p/c", readOnly: false, among: [a, b], slots: 8) == .remove([]))
        #expect(ProjectShare.room(for: "/p/a", readOnly: false, among: [a, b], slots: 8) == .shared)
        #expect(ProjectShare.room(for: "/p/b", readOnly: true, among: [a, b], slots: 8) == .shared)
    }

    @Test func whatIsInTheWayGoesUnlessProgramsRunOnIt() {
        let busy = SharedProject(path: "/p/a", readOnly: false, tag: "t1", programs: 2)
        let idle = SharedProject(path: "/p/b", readOnly: false, tag: "t2", programs: 0)
        // The same folder in the other mode.
        #expect(ProjectShare.room(for: "/p/a", readOnly: true, among: [busy, idle], slots: 8) == .blocked(by: busy))
        #expect(ProjectShare.room(for: "/p/b", readOnly: true, among: [busy, idle], slots: 8) == .remove([idle]))
        // A folder inside a shared one, and one around it.
        #expect(ProjectShare.room(for: "/p/a/sub", readOnly: false, among: [busy, idle], slots: 8) == .blocked(by: busy))
        #expect(ProjectShare.room(for: "/p/b/sub", readOnly: false, among: [busy, idle], slots: 8) == .remove([idle]))
        #expect(ProjectShare.room(for: "/p", readOnly: false, among: [idle], slots: 8) == .remove([idle]))
        #expect(ProjectShare.room(for: "/p", readOnly: false, among: [busy, idle], slots: 8) == .blocked(by: busy))
    }

    @Test func aFullBoxMakesRoomFromTheOldestIdleFolder() {
        let busy = SharedProject(path: "/p/a", readOnly: false, tag: "t1", programs: 1)
        let idle1 = SharedProject(path: "/p/b", readOnly: false, tag: "t2", programs: 0)
        let idle2 = SharedProject(path: "/p/c", readOnly: false, tag: "t3", programs: 0)
        #expect(ProjectShare.room(for: "/p/d", readOnly: false, among: [busy, idle1, idle2], slots: 3) == .remove([idle1]))
        // Every device holds a folder with programs on it.
        #expect(ProjectShare.room(for: "/p/d", readOnly: false, among: [busy], slots: 1) == .blocked(by: busy))
        // A folder in its way already makes the room it needs.
        #expect(ProjectShare.room(for: "/p/b", readOnly: true, among: [busy, idle1, idle2], slots: 3) == .remove([idle1]))
    }

    @Test func aMacOSBoxStillReplacesAnIdleFolder() {
        let idle = SharedProject(path: "/p/a", readOnly: false, tag: ProjectShare.tag, programs: 0)
        let busy = SharedProject(path: "/p/a", readOnly: false, tag: ProjectShare.tag, programs: 1)
        let slots = ProjectShare.slots(for: .macOS)
        #expect(ProjectShare.room(for: "/p/b", readOnly: false, among: [idle], slots: slots) == .remove([idle]))
        #expect(ProjectShare.room(for: "/p/b", readOnly: false, among: [busy], slots: slots) == .blocked(by: busy))
    }

    @Test func thePathIsAnArgumentNeverScriptText() {
        let odd = "/Users/me/my app/it's $(x) `y`; z"
        let requests = ProjectShare.mountRequests(odd, guest: .linux, readOnly: false)
            + [ProjectShare.hiddenContentsRequest(odd, guest: .linux), ProjectShare.unmountRequest(odd, guest: .linux), ProjectShare.safeDirectoryRequest([odd])]
        for request in requests {
            let argv = request.argv ?? []
            // Whole, as one argument; and where a shell runs, never inside its script.
            #expect(argv.contains(odd), "\(argv)")
            if argv.first == "/bin/sh" {
                #expect(argv[1] == "-c" && !argv[2].contains("my app") && !argv[2].contains("$(x)"), "\(argv[2])")
                #expect(argv.last == odd)
                #expect(BoxNetworkTests.isValidShell(argv[2]))
            }
        }
    }

    @Test func linuxUnmountCountsNotMountedAsDone() {
        let request = ProjectShare.unmountRequest("/Users/me/src/app", guest: .linux)
        let script = request.argv?[2] ?? ""
        // umount alone, in a fixed language, with no look at the folder before it.
        #expect(script.hasPrefix(#"out=$(LC_ALL=C /usr/bin/umount "$1" 2>&1) && exit 0;"#))
        // The words are looked for after the path: a busy folder named "not mounted" is not done.
        #expect(script.contains(#"case "${out#*"$1"}" in *"not mounted"*|*"no mount point specified"*) exit 0;;"#))
        #expect(!script.contains("stat") && !script.contains("[ -d"))
        #expect(script.hasSuffix("exit 1"))
        #expect(request.user == "root" && request.argv?.last == "/Users/me/src/app")
    }

    @Test func gitIsToldTheProjectsAreSafeAndNothingElse() {
        let told = ProjectShare.safeDirectoryRequest(["/Users/me/src/app", "/Users/me/src/other"])
        let script = told.argv?[2] ?? ""
        // The old values go first, so only the projects that are shared now are named.
        #expect(script.contains("--file /etc/agent-vm/gitconfig --unset-all safe.directory; "))
        #expect(script.contains(#"for p in "$@"; do "#))
        #expect(script.contains(#"--add safe.directory "$p" && "#) && script.contains(#"--add safe.directory "$p/*" || exit 1; done"#))
        #expect(Array(told.argv?.suffix(2) ?? []) == ["/Users/me/src/app", "/Users/me/src/other"] && told.user == "root")
        // With no project, the file names none.
        let cleared = ProjectShare.safeDirectoryRequest([])
        #expect(cleared.argv?.count == 4 && cleared.argv?[2].contains("--add") == false)
        #expect(BoxNetworkTests.isValidShell(script) && BoxNetworkTests.isValidShell(cleared.argv?[2] ?? "("))
    }

    @Test func sessionsRefuseAliasesOfTheHomeFolder() throws {
        let scratch = try Scratch()
        let home = try FileSystem.canonicalPath(NSHomeDirectory())
        // The last three hold the home folder without being above it by name: the volume it is
        // on, that volume's folder, and the volume again under another name.
        for alias in ["/System/Volumes/Data" + home, "/System/Volumes/Data" + (home as NSString).deletingLastPathComponent,
                      "/System/Volumes/Data", "/System/Volumes", "/.nofollow/System/Volumes/Data"] where FileManager.default.fileExists(atPath: alias) {
            #expect(throws: AgentVMError.self, "\(alias)") {
                _ = try scratch.store.validatedProject(alias)
            }
        }
    }

    @Test func sensitiveFoldersAreNotShared() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        #expect(try ProjectShare.validated(scratch.project.path, storeRoot: store) == scratch.project.path)
        let home = NSHomeDirectory()
        for folder in ["\(home)/Library/Caches", "\(home)/.Trash", home, "/"] where FileManager.default.fileExists(atPath: folder) {
            #expect(throws: AgentVMError.self, "\(folder)") {
                _ = try ProjectShare.validated(folder, storeRoot: store)
            }
        }
        // Other names realpath keeps for the same folders are recognized too.
        // And the volume the home folder is on, with the folder that volume is in: everything
        // above is inside them.
        for folder in ["/System/Volumes/Data\(home)/Library/Caches", "/System/Volumes/Data\(home)", "/.nofollow\(home)/Library",
                       "/System/Volumes/Data", "/System/Volumes", "/.nofollow/System/Volumes/Data"]
            where FileManager.default.fileExists(atPath: folder) {
            #expect(throws: AgentVMError.self, "\(folder)") {
                _ = try ProjectShare.validated(folder, storeRoot: store)
            }
        }
        // Directly in /: nothing to mount the share on.
        #expect(throws: AgentVMError.self) {
            _ = try ProjectShare.validated("/Applications", storeRoot: store)
        }
    }

    /// The Mac's own folders are not projects, and a box given one writable could replace a
    /// program the Mac runs (Homebrew's in /opt/homebrew or /usr/local): refused by any name.
    @Test func systemFoldersAreNotShared() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let folders = ["/opt/homebrew", "/opt/homebrew/bin", "/usr/local", "/usr/local/bin", "/usr/share", "/private/etc", "/etc/ssh",
                       "/private/var/db", "/Library/Developer", "/System/Library", "/Applications/Utilities",
                       "/System/Volumes/Data/opt/homebrew", "/System/Volumes/Data/private/etc", "/.nofollow/usr/local", "/OPT/homebrew"]
        var tried = 0
        for folder in folders where FileManager.default.fileExists(atPath: folder) {
            tried += 1
            #expect(throws: AgentVMError.self, "\(folder)") {
                _ = try ProjectShare.validated(folder, storeRoot: store)
            }
            // Read only, a box can run the Mac's tools without installing them, and change none.
            #expect(throws: Never.self, "\(folder) read only") {
                _ = try ProjectShare.validated(folder, storeRoot: store, readOnly: true)
            }
        }
        #expect(tried >= 5)
        // A folder holding one of them, by a name that is not directly in / (/private is): the
        // box would get /private/etc and /private/var writable.
        for folder in ["/System/Volumes/Data/private", "/.nofollow/private", "/.nofollow/System/Volumes/Data/private"]
            where FileManager.default.fileExists(atPath: folder) {
            #expect(throws: AgentVMError.self, "\(folder)") {
                _ = try ProjectShare.validated(folder, storeRoot: store)
            }
        }
        #expect(ProjectShare.systemFolder(heldBy: "/System/Volumes/Data/private") == "/private/etc")
        #expect(ProjectShare.systemFolder(heldBy: "/.nofollow/private") == "/private/etc")
        #expect(ProjectShare.systemFolder(heldBy: "/private/var/folders/ab") == nil)
        #expect(ProjectShare.systemFolder(heldBy: "/opt/homebrew") == nil)
        // The writable refusal says how to share it instead.
        if FileManager.default.fileExists(atPath: "/usr/local") {
            do {
                _ = try ProjectShare.validated("/usr/local", storeRoot: store)
                Issue.record("/usr/local was accepted for writing")
            } catch let AgentVMError.unsuitableProject(_, reason) {
                #expect(reason.contains("--read-only"), "\(reason)")
            }
        }
        // The home folder's own folders of programs, the same way.
        let home = try FileSystem.canonicalPath(NSHomeDirectory())
        for folder in ["\(home)/bin", "\(home)/Applications"] where FileManager.default.fileExists(atPath: folder) {
            #expect(throws: AgentVMError.self, "\(folder)") {
                _ = try ProjectShare.validated(folder, storeRoot: store)
            }
            #expect(throws: Never.self, "\(folder) read only") {
                _ = try ProjectShare.validated(folder, storeRoot: store, readOnly: true)
            }
        }
        // Devices and crashed programs' memory: not even read only.
        for folder in ["/dev/fd", "/cores"] where FileManager.default.fileExists(atPath: folder) {
            #expect(throws: AgentVMError.self, "\(folder) read only") {
                _ = try ProjectShare.validated(folder, storeRoot: store, readOnly: true)
            }
        }
        #expect(ProjectShare.systemFolder(of: "/cores/core.123", among: ProjectShare.neverShared) == "/cores")
        #expect(ProjectShare.systemFolder(of: "/usr/local", among: ProjectShare.neverShared) == nil)
        #expect(ProjectShare.systemFolder(of: "/nix/store") == "/nix")
        // Named as the Mac spells it.
        #expect(ProjectShare.systemFolder(of: "/Library/Developer") == "/Library")
        #expect(ProjectShare.systemFolder(of: "/private/var/folders/ab/cd/T") == nil)
        // An empty path is no folder, not the current one.
        #expect(throws: AgentVMError.self) {
            _ = try ProjectShare.validated("", storeRoot: store)
        }
        // Each user's temporary folders are not the system's, nor is /private/tmp: a folder in
        // one is a project (the temporary folder itself is not, see RiskySharesTests).
        let temporary = try FileSystem.canonicalPath(NSTemporaryDirectory())
        #expect(try ProjectShare.validated(temporary, storeRoot: store, readOnly: true) == temporary)
        #expect(try ProjectShare.validated(scratch.project.path, storeRoot: store) == scratch.project.path)
        // The prefixes that lead to the same folders, however they are stacked.
        #expect(ProjectShare.withoutVolumePrefixes("/.nofollow/system/volumes/data/opt/homebrew") == "/opt/homebrew")
        #expect(ProjectShare.withoutVolumePrefixes("/system/volumes/data/users/me") == "/users/me")
        #expect(ProjectShare.withoutVolumePrefixes("/system/volumes/preboot") == "/system/volumes/preboot")
    }

    /// A link in a folder a box can be given may be the box's: following it would share the
    /// folder the box chose. Refused, naming where it leads; a link nowhere a box can write
    /// (/tmp in /) is followed as before.
    @Test func linksABoxCouldHaveMadeAreNotFollowed() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let other = scratch.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let project = scratch.project.path
        try FileManager.default.createSymbolicLink(atPath: project + "/absolute", withDestinationPath: other.path)
        try FileManager.default.createSymbolicLink(atPath: project + "/relative", withDestinationPath: "../other")
        try FileManager.default.createDirectory(atPath: project + "/real", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: project + "/inside", withDestinationPath: "real")
        for path in [project + "/absolute", project + "/relative", project + "/absolute/sub", project + "/real/../relative/sub", project + "/inside"] {
            do {
                _ = try ProjectShare.validated(path, storeRoot: store)
                Issue.record("\(path) was shared")
            } catch let AgentVMError.unsuitableProject(_, reason) {
                #expect(reason.contains("a link to"), "\(path): \(reason)")
            }
        }
        // Where the link leads is the box's to name: no terminal controls reach the message.
        let escape = String(Character(Unicode.Scalar(27)))
        let odd = other.appendingPathComponent("odd" + escape + "]0;title")
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: project + "/odd", withDestinationPath: odd.path)
        do {
            _ = try ProjectShare.validated(project + "/odd", storeRoot: store)
            Issue.record("the odd link was shared")
        } catch let AgentVMError.unsuitableProject(_, reason) {
            #expect(reason.contains("a link to") && !reason.contains(escape), "\(reason)")
        }
        // The target itself, named, is shared; so is the link's way when links are not asked
        // about (unsharing a folder grants nothing).
        #expect(try ProjectShare.validated(other.path, storeRoot: store) == other.path)
        #expect(try ProjectShare.validated(project + "/absolute", storeRoot: store, checkLinks: false) == other.path)
        // /tmp is a link in /, which no box can be given.
        let viaTmp = "/tmp/" + scratch.root.lastPathComponent + "/project"
        #expect(try ProjectShare.validated(viaTmp, storeRoot: store) == project)
        // A link chain that loops ends the walk; realpath then refuses the path.
        try FileManager.default.createSymbolicLink(atPath: scratch.root.path + "/loop", withDestinationPath: "loop")
        #expect(ProjectShare.linkCrossed(scratch.root.path + "/loop", isShareable: { _ in false }) == nil)
    }

    /// A box that keeps swapping a folder on the named path with a link gets nothing: what
    /// realpath found must be the folder the walk found free of links.
    @Test func aLinkSwappedInWhileCheckedIsRefused() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let other = scratch.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let project = scratch.project.path
        let sub = project + "/sub"
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: project + "/swap", withDestinationPath: other.path)
        let swapper = LinkSwapper(sub, project + "/swap")
        var given = 0
        for _ in 0..<3000 {
            if (try? ProjectShare.validated(sub, storeRoot: store)) == other.path {
                given += 1
            }
        }
        swapper.finish()
        #expect(given == 0)
    }

    /// The folder is looked at again once the framework has its path: unchanged, it stays
    /// attached, and an attach that fails has nothing to take away.
    @Test func anUnchangedFolderStaysAttached() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let sub = scratch.project.path + "/sub"
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        var attached = 0
        var detached = 0
        let identity = try ProjectShare.attachUnchanged(sub, storeRoot: store, readOnly: false, attach: { attached += 1 }, detach: { detached += 1 })
        #expect(identity == FileSystem.identity(sub))
        #expect(ProjectShare.unchanged(sub, since: identity))
        try ProjectShare.attachUnchanged(sub, storeRoot: store, readOnly: true, attach: { attached += 1 }, detach: { detached += 1 })
        #expect(attached == 2 && detached == 0)
        #expect(throws: AgentVMError.self) {
            try ProjectShare.attachUnchanged(sub, storeRoot: store, readOnly: false, attach: {
                throw AgentVMError.virtualMachine(operation: "share a folder", message: "no device")
            }, detach: { detached += 1 })
        }
        #expect(detached == 0)
        // A folder that is gone is never attached.
        try FileManager.default.removeItem(atPath: sub)
        #expect(throws: AgentVMError.self) {
            try ProjectShare.attachUnchanged(sub, storeRoot: store, readOnly: false, attach: { attached += 1 }, detach: { detached += 1 })
        }
        #expect(attached == 2 && detached == 0)
        #expect(!ProjectShare.unchanged(sub, since: identity))
        // A folder its owner may not list is looked at all the same.
        try FileSystem.makeDirectory(sub, mode: 0o311)
        try ProjectShare.attachUnchanged(sub, storeRoot: store, readOnly: false, attach: { attached += 1 }, detach: { detached += 1 })
        #expect(attached == 3 && detached == 0)
    }

    /// What a box holding a folder above the project could do between the last check and the
    /// framework opening the path: each change that is still there afterwards is taken away
    /// again and refused.
    @Test func aFolderChangedWhileAttachingIsTakenAwayAgain() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let other = scratch.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let middle = scratch.project.path + "/middle"
        let sub = middle + "/sub"
        let aside = scratch.project.path + "/aside"
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        let changed = "its path changed while it was being shared"
        func refusal(readOnly: Bool = false, _ change: () throws -> Void) -> (reason: String, attached: Int, detached: Int) {
            var attached = 0
            var detached = 0
            do {
                try ProjectShare.attachUnchanged(sub, storeRoot: store, readOnly: readOnly, attach: {
                    attached += 1
                    try change()
                }, detach: { detached += 1 })
            } catch let AgentVMError.unsuitableProject(_, reason) {
                return (reason, attached, detached)
            } catch {
                return ("\(error)", attached, detached)
            }
            return ("", attached, detached)
        }

        // A link is put in the folder's place and stays.
        var found = refusal {
            try FileManager.default.moveItem(atPath: sub, toPath: aside)
            try FileManager.default.createSymbolicLink(atPath: sub, withDestinationPath: other.path)
        }
        #expect(found.reason.contains(changed) && found.attached == 1 && found.detached == 1)
        // A link there before is never attached, for a read-only share too: it is another
        // box's link, whatever this one may do.
        found = refusal {}
        #expect(found.reason.contains(changed) && found.attached == 0 && found.detached == 0)
        found = refusal(readOnly: true) {}
        #expect(found.reason.contains(changed) && found.attached == 0 && found.detached == 0)
        try FileManager.default.removeItem(atPath: sub)
        try FileManager.default.moveItem(atPath: aside, toPath: sub)
        #expect(refusal {}.reason.isEmpty)

        // A folder above it becomes a link to a folder that holds one of the same name.
        found = refusal {
            try FileManager.default.moveItem(atPath: middle, toPath: aside)
            try FileManager.default.createSymbolicLink(atPath: middle, withDestinationPath: other.path)
        }
        #expect(found.reason.contains(changed) && found.attached == 1 && found.detached == 1)
        try FileManager.default.removeItem(atPath: middle)
        try FileManager.default.moveItem(atPath: aside, toPath: middle)
        #expect(refusal {}.reason.isEmpty)

        // Another real folder is put in its place.
        found = refusal {
            try FileManager.default.moveItem(atPath: sub, toPath: aside)
            try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: false)
        }
        #expect(found.reason.contains(changed) && found.attached == 1 && found.detached == 1)

        // The folder is gone when it is looked at again.
        found = refusal {
            try FileManager.default.removeItem(atPath: sub)
        }
        #expect(found.reason.contains(changed) && found.attached == 1 && found.detached == 1)
    }

    /// With a box swapping the folder and a link the whole time, every attach is either kept
    /// or taken away again, and a kept one found the real folder before and after: the
    /// identity it returns is never the link's folder.
    @Test func attachingDuringSwapsKeepsOnlyTheRealFolder() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let other = scratch.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let project = scratch.project.path
        let sub = project + "/sub"
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: project + "/swap", withDestinationPath: other.path)
        let real = FileSystem.identity(sub)
        let swapper = LinkSwapper(sub, project + "/swap")
        var attached = 0
        var detached = 0
        var kept = 0
        var keptOther = 0
        for _ in 0..<3000 {
            if let identity = try? ProjectShare.attachUnchanged(sub, storeRoot: store, readOnly: false, attach: { attached += 1 }, detach: { detached += 1 }) {
                kept += 1
                if identity != real {
                    keptOther += 1
                }
            }
        }
        swapper.finish()
        #expect(attached == kept + detached)
        // About half of the tries meet a swap after the attach.
        #expect(detached > 0)
        #expect(keptOther == 0)
    }

    /// The rules that go by where a folder is on its volume need that place for a folder its
    /// owner may enter and not list, too: such a folder can be shared.
    @Test func aFolderThatCannotBeListedStillHasItsPlace() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let above = try #require(FileSystem.physicalPath(scratch.project.path))
        for mode in [mode_t(0o311), mode_t(0o111)] {
            let folder = scratch.project.path + "/closed-\(String(mode, radix: 8))"
            try FileSystem.makeDirectory(folder, mode: mode)
            #expect(FileSystem.physicalPath(folder) == above + "/" + (folder as NSString).lastPathComponent)
        }
        // By another name of the same place as well.
        #expect(FileSystem.physicalPath("/System/Volumes/Data" + scratch.project.path + "/closed-311") == above + "/closed-311")
        #expect(try ProjectShare.validated(scratch.project.path + "/closed-311", storeRoot: store) == scratch.project.path + "/closed-311")
        // A file, and what is not there, as before.
        let file = scratch.project.path + "/file"
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))
        #expect(FileSystem.physicalPath(file) == above + "/file")
        #expect(FileSystem.physicalPath(scratch.project.path + "/missing") == nil)
    }

    /// A folder that cannot even be entered has no place the rules could go by: it is refused,
    /// in either mode, and shared once it can be entered.
    @Test func aFolderWithoutAPlaceIsNotShared() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        for mode in [mode_t(0o000), mode_t(0o200)] {
            let folder = scratch.project.path + "/shut-\(String(mode, radix: 8))"
            try FileSystem.makeDirectory(folder, mode: mode)
            defer { chmod(folder, 0o700) }
            // Root opens anything, and then there is nothing to refuse.
            #expect(geteuid() == 0 || FileSystem.physicalPath(folder) == nil)
            guard FileSystem.physicalPath(folder) == nil else {
                continue
            }
            for readOnly in [false, true] {
                do {
                    _ = try ProjectShare.validated(folder, storeRoot: store, readOnly: readOnly)
                    Issue.record("mode \(String(mode, radix: 8)) was shared (read only: \(readOnly))")
                } catch let AgentVMError.unsuitableProject(path, reason) {
                    #expect(path == folder)
                    #expect(reason.contains("the sharing rules cannot be checked") && reason.contains("chmod u+x"), "\(reason)")
                }
            }
            // Unsharing one that was shared before still finds it, by any name (/tmp here).
            let viaTmp = "/tmp/" + scratch.root.lastPathComponent + "/project/" + (folder as NSString).lastPathComponent
            #expect(try ProjectShare.validated(viaTmp, storeRoot: store, readOnly: true, checkLinks: false) == folder)
            #expect(chmod(folder, 0o311) == 0)
            #expect(try ProjectShare.validated(folder, storeRoot: store) == folder)
        }
    }

    /// A box that keeps shutting and opening the folder its link is in gets nothing: without a
    /// place, the folder still counts as one a box could have been given.
    @Test func aLinkInAFolderShutWhileCheckedIsRefused() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let other = scratch.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let project = scratch.project.path
        try FileManager.default.createSymbolicLink(atPath: project + "/link", withDestinationPath: other.path)
        let stop = Atomic<Bool>(false)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while !stop.load(ordering: .relaxed) {
                chmod(project, 0o000)
                chmod(project, 0o700)
            }
            done.signal()
        }
        var given = 0
        for _ in 0..<400 {
            if (try? ProjectShare.validated(project + "/link", storeRoot: store)) != nil {
                given += 1
            }
        }
        stop.store(true, ordering: .relaxed)
        done.wait()
        #expect(given == 0)
    }

    /// The question the link walk asks about the folder a link is in has "no" for an answer
    /// only when a rule refused that very folder. A folder that could not be looked up, or
    /// that was something else when it was looked at, counts as one a box could have been given.
    @Test func onlyARuleOnTheFolderItselfSaysABoxCannotHaveIt() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let project = scratch.project.path
        #expect(ProjectShare.couldBeGiven(project, storeRoot: store))
        #expect(!ProjectShare.couldBeGiven("/", storeRoot: store))
        #expect(!ProjectShare.couldBeGiven("/usr", storeRoot: store))
        #expect(!ProjectShare.couldBeGiven("/usr/lib", storeRoot: store))
        #expect(!ProjectShare.couldBeGiven("/private/tmp", storeRoot: store))
        #expect(!ProjectShare.couldBeGiven(NSHomeDirectory(), storeRoot: store))
        #expect(!ProjectShare.couldBeGiven(NSHomeDirectory() + "/Library", storeRoot: store))
        // By another spelling of a refused folder, the answer is still the rule's.
        #expect(!ProjectShare.couldBeGiven("/USR/lib", storeRoot: store))
        #expect(!ProjectShare.couldBeGiven("/System/Volumes/Data" + NSHomeDirectory() + "/Library", storeRoot: store))
        // Not there, not a folder, shut from above: no rule looked at it.
        #expect(ProjectShare.couldBeGiven(project + "/missing", storeRoot: store))
        try Data("x".utf8).write(to: URL(fileURLWithPath: project + "/file"))
        #expect(ProjectShare.couldBeGiven(project + "/file", storeRoot: store))
        try FileSystem.makeDirectory(project + "/sub", mode: 0o700)
        #expect(chmod(project, 0o000) == 0)
        if geteuid() != 0 {
            #expect(ProjectShare.couldBeGiven(project + "/sub", storeRoot: store))
        }
        #expect(chmod(project, 0o700) == 0)
        // A name that leads to a refused folder is not that folder: the rule's answer is about
        // where it leads.
        try FileManager.default.createSymbolicLink(atPath: project + "/system", withDestinationPath: "/usr/lib")
        #expect(ProjectShare.couldBeGiven(project + "/system", storeRoot: store))
        try FileManager.default.createSymbolicLink(atPath: project + "/disk", withDestinationPath: "/")
        #expect(ProjectShare.couldBeGiven(project + "/disk", storeRoot: store))
    }

    /// Each reason for not taking a refusal as the rule's word on the folder, by itself: the
    /// real rules answer too fast for a test to change a path at a chosen moment.
    @Test func aRefusalCountsOnlyWhenNothingMovedMeanwhile() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let sub = scratch.project.path + "/sub"
        let kept = scratch.project.path + "/kept"
        try FileSystem.makeDirectory(sub, mode: 0o700)
        try FileSystem.makeDirectory(kept, mode: 0o700)
        let rule = "a rule"
        #expect(!ProjectShare.couldBeGiven(sub, storeRoot: store, rules: { throw AgentVMError.unsuitableProject(path: $0, reason: rule) }))
        // No rule was asked, another folder was refused, or something else failed.
        for reason in SessionStore.lookupFailureReasons {
            #expect(ProjectShare.couldBeGiven(sub, storeRoot: store, rules: { throw AgentVMError.unsuitableProject(path: $0, reason: reason) }), "\(reason)")
        }
        #expect(ProjectShare.couldBeGiven(sub, storeRoot: store, rules: { _ in throw AgentVMError.unsuitableProject(path: "/usr/lib", reason: rule) }))
        #expect(ProjectShare.couldBeGiven(sub, storeRoot: store, rules: { throw AgentVMError.system(operation: "stat \($0)", code: ENOENT) }))
        // Away and back while the rules look: every time, and only the first time.
        var looks = 0
        let everyTime = ProjectShare.couldBeGiven(sub, storeRoot: store, rules: {
            looks += 1
            try FileSystem.swapEntries(sub, kept)
            try FileSystem.swapEntries(sub, kept)
            throw AgentVMError.unsuitableProject(path: $0, reason: rule)
        })
        #expect(everyTime && looks == 3)
        looks = 0
        let once = ProjectShare.couldBeGiven(sub, storeRoot: store, rules: {
            looks += 1
            if looks == 1 {
                try FileSystem.swapEntries(sub, kept)
                try FileSystem.swapEntries(sub, kept)
            }
            throw AgentVMError.unsuitableProject(path: $0, reason: rule)
        })
        #expect(!once && looks > 1)
    }

    /// What tells that nothing on a path was renamed, replaced or shut between two looks.
    @Test func theFoldersOfAPathChangeWhenOneIsMovedOrShut() throws {
        let scratch = try Scratch()
        let project = scratch.project.path
        try FileSystem.makeDirectory(project + "/sub", mode: 0o700)
        try FileSystem.makeDirectory(project + "/sub/deep", mode: 0o700)
        let first = try #require(ProjectShare.foldersOnPath(project + "/sub/deep"))
        #expect(first.count == project.split(separator: "/").count + 3)
        // From the scratch folder down: other tests make their folders in /private/tmp meanwhile.
        #expect(ProjectShare.foldersOnPath(project + "/sub/deep")?.suffix(4) == first.suffix(4))
        // Moved away and back: the same folder under the same name, and still not the same.
        #expect(rename(project + "/sub", project + "/kept") == 0 && rename(project + "/kept", project + "/sub") == 0)
        let moved = try #require(ProjectShare.foldersOnPath(project + "/sub/deep"))
        #expect(moved[moved.count - 2] != first[first.count - 2])
        #expect(chmod(project + "/sub", 0o000) == 0 && chmod(project + "/sub", 0o700) == 0)
        let shut = try #require(ProjectShare.foldersOnPath(project + "/sub/deep"))
        #expect(shut[shut.count - 2] != moved[moved.count - 2])
        // A link on the way, a file at the end, nothing there: no answer.
        try FileManager.default.createSymbolicLink(atPath: project + "/via", withDestinationPath: project + "/sub")
        #expect(ProjectShare.foldersOnPath(project + "/via/deep") == nil)
        #expect(ProjectShare.foldersOnPath(project + "/via") == nil)
        try Data("x".utf8).write(to: URL(fileURLWithPath: project + "/file"))
        #expect(ProjectShare.foldersOnPath(project + "/file") == nil)
        #expect(ProjectShare.foldersOnPath(project + "/missing") == nil)
        #expect(ProjectShare.foldersOnPath("/")?.count == 1)
    }

    /// A box that keeps changing what is above its link while the path is checked gets
    /// nothing: neither by shutting a folder above the link, nor by putting a link to a
    /// folder that cannot be shared in the place of the folder its link is in (made there, or
    /// exchanged with it and left for a moment, long enough for the rules to finish on it).
    @Test(arguments: ["shut", "swap", "exchange"])
    func aLinkIsRefusedWhateverABoxDoesAboveIt(way: String) throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let other = scratch.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let project = scratch.project.path
        try FileSystem.makeDirectory(project + "/sub", mode: 0o700)
        try FileManager.default.createSymbolicLink(atPath: project + "/sub/link", withDestinationPath: other.path)
        try FileManager.default.createSymbolicLink(atPath: project + "/system", withDestinationPath: "/usr/lib")
        let stop = Atomic<Bool>(false)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while !stop.load(ordering: .relaxed) {
                if way == "shut" {
                    chmod(project, 0o000)
                    chmod(project, 0o700)
                } else if way == "exchange" {
                    for _ in 0..<2 {
                        renamex_np(project + "/sub", project + "/system", UInt32(RENAME_SWAP))
                        usleep(UInt32.random(in: 0...60))
                    }
                } else {
                    rename(project + "/sub", project + "/kept")
                    symlink("/usr/lib", project + "/sub")
                    unlink(project + "/sub")
                    rename(project + "/kept", project + "/sub")
                }
            }
            done.signal()
        }
        var given = 0
        // An exchange gets through often without the look at the folders: fewer tries tell.
        let tries = way == "exchange" ? 500 : 2000
        for _ in 0..<tries {
            if (try? ProjectShare.validated(project + "/sub/link", storeRoot: store)) != nil {
                given += 1
            }
        }
        stop.store(true, ordering: .relaxed)
        done.wait()
        chmod(project, 0o700)
        #expect(given == 0, "given \(given) times of \(tries)")
    }

    /// Where the walk ends is what realpath says, for paths through links nobody in a box can
    /// make and names written in another case.
    @Test func theWalkEndsWhereRealpathDoes() throws {
        let scratch = try Scratch()
        let viaTmp = "/tmp/" + scratch.root.lastPathComponent + "/./project/"
        #expect(ProjectShare.walk(viaTmp, isShareable: { _ in false }) == .resolved(scratch.project.path))
        let upper = scratch.project.path.uppercased()
        if case let .resolved(found) = ProjectShare.walk(upper, isShareable: { _ in false }) {
            #expect(found.caseInsensitiveCompare(scratch.project.path) == .orderedSame)
        } else {
            Issue.record("\(upper) was not walked")
        }
        #expect(ProjectShare.walk(scratch.root.path + "/missing", isShareable: { _ in false }) == .unresolved)
    }

    /// $PWD names the current folder only when it is that folder.
    @Test func theCurrentFolderIsTakenFromPWDOnlyWhenItIsTheSame() throws {
        let scratch = try Scratch()
        let physical = FileManager.default.currentDirectoryPath
        #expect(ProjectShare.currentFolder(environment: [:]) == physical)
        #expect(ProjectShare.currentFolder(environment: ["PWD": scratch.project.path]) == physical)
        #expect(ProjectShare.currentFolder(environment: ["PWD": "relative/path"]) == physical)
        #expect(ProjectShare.currentFolder(environment: ["PWD": physical]) == physical)
        // Another name for the same folder is the shell's, and kept.
        #expect(ProjectShare.currentFolder(environment: ["PWD": physical + "/."]) == physical + "/.")
    }

    /// The store is refused by what it is, not by how its path is written: realpath keeps
    /// /System/Volumes/Data/... and /.nofollow/... as they are, and a store outside ~/Library
    /// (AGENT_VM_HOME) is kept out of a box by this rule alone.
    @Test func theStoreIsNotSharedUnderAnotherName() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let box = store.appendingPathComponent("Boxes/dev")
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        var tried = 0
        for prefix in ["/System/Volumes/Data", "/.nofollow"] where FileManager.default.fileExists(atPath: prefix + box.path) {
            tried += 1
            // A folder in the store, the store itself, and a folder that holds it.
            for folder in [box.path, store.path, scratch.root.path] {
                #expect(throws: AgentVMError.self, "\(prefix)\(folder)") {
                    _ = try ProjectShare.validated(prefix + folder, storeRoot: store)
                }
                #expect(throws: AgentVMError.self, "\(prefix)\(folder)") {
                    _ = try scratch.store.validatedProject(prefix + folder)
                }
            }
            // A project beside the store is still one, under that name too.
            #expect(throws: Never.self, "\(prefix)\(scratch.project.path)") {
                _ = try ProjectShare.validated(prefix + scratch.project.path, storeRoot: store)
            }
        }
        #expect(tried > 0, "this Mac has neither /System/Volumes/Data nor /.nofollow")
    }

    @Test func theControlSocketCarriesShareRequests() throws {
        let folder = try ShortFolder()
        let handler = FakeHandler()
        let server = try ControlServer(path: folder.path + "/control.sock", handler: handler)
        defer { server.close() }
        let response = try ControlClient.request(ControlRequest(op: .share, path: "/Users/me/src/app", readOnly: true), path: folder.path + "/control.sock")
        #expect(response.ok)
        #expect(handler.sharedPaths == ["/Users/me/src/app"])
        let missing = try ControlClient.request(ControlRequest(op: .share), path: folder.path + "/control.sock")
        #expect(!missing.ok)

        // An exec's project travels with its open request: one step on the supervisor.
        let (control, guest, _) = try ControlClient.openGuest(path: folder.path + "/control.sock", project: "/Users/me/src/other", readOnly: false)
        #expect(handler.sharedPaths == ["/Users/me/src/app", "/Users/me/src/other"])
        close(guest)
        close(control)

        // An unshare names its folder, or none for every one.
        #expect(try ControlClient.request(ControlRequest(op: .unshare, path: "/Users/me/src/app"), path: folder.path + "/control.sock").ok)
        #expect(try ControlClient.request(ControlRequest(op: .unshare), path: folder.path + "/control.sock").ok)
        #expect(handler.unsharedPaths == ["/Users/me/src/app", nil])
    }
}

@Suite struct LastBootTests {
    @Test func theLastReadyLineCounts() {
        let log = """
            2026-09-27T19:04:46Z Starting box b (4 CPUs, 4 GB, image dev, network allowlist)
            2026-09-27T19:05:12Z Ready in 26 s: agent-vm-guest 0.2.18
            2026-09-27T19:26:14Z Starting box b (4 CPUs, 4 GB, image dev, network allowlist)
            2026-09-27T19:26:43Z Ready in 29 s: agent-vm-guest 0.2.18
            2026-09-27T19:26:45Z Shared /Users/me/src/app
            """
        #expect(BoxLauncher.lastBootSeconds(inLog: log) == 29)
        #expect(BoxLauncher.lastBootSeconds(inLog: "2026-09-27T19:04:46Z Starting box b\n") == nil)
        #expect(BoxLauncher.lastBootSeconds(inLog: "") == nil)
        // Not a boot line: no number, or no " s" after it.
        #expect(BoxLauncher.lastBootSeconds(inLog: "Ready in no time\nReady in 12 minutes\n") == nil)
    }

    /// What a start that saw its supervisor exit says: the last "Error: " line, cleaned.
    @Test func theLastErrorExplainsAnExit() {
        let log = """
            2026-10-16T06:49:39Z Starting box b (4 CPUs, 4 GB, image dev, network allowlist)
            Error: host packs /x/packs.json: cannot read it
            2026-10-16T06:50:52Z Starting box b (4 CPUs, 4 GB, image dev, network allowlist)
            Error: the guest is unreachable: the guest daemon did not answer within 60.0 seconds; the console's last lines: \u{1B}[0;32m  OK
            """
        #expect(BoxLauncher.lastError(inLog: log) == "the guest daemon did not answer within 60.0 seconds; the console's last lines: ?[0;32m  OK")
        #expect(BoxLauncher.lastError(inLog: "2026-10-16T06:49:39Z Starting box b\n") == nil)
        #expect(BoxLauncher.lastError(inLog: "") == nil)
        #expect(BoxLauncher.lastError(inLog: "Error: \n") == nil)
        // Only a line that starts with it.
        #expect(BoxLauncher.lastError(inLog: "2026-10-16T06:49:39Z Shared: Error: in a name\n") == nil)
        #expect(BoxLauncher.lastError(inLog: "Error: " + String(repeating: "x", count: 5000)) == String(repeating: "x", count: 1000) + "...")
    }
}
