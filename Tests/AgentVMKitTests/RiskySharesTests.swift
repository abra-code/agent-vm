// Tests/AgentVMKitTests/RiskySharesTests.swift
//
// Two writable shares that are refused (a temporary folder itself, and the folder the running
// agent-vm is in), and the macOS image build that is refused while a box with an open network
// runs.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct RiskySharesTests {
    func reason(_ body: () throws -> String) -> String? {
        do {
            _ = try body()
            return nil
        } catch let AgentVMError.unsuitableProject(_, reason) {
            return reason
        } catch {
            return "another error: \(error)"
        }
    }

    @Test func aTemporaryFolderItselfIsNotSharedWritable() throws {
        // A store that is in none of the folders tried (one inside a project is its own refusal).
        let store = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("agent-vm-no-such-store-\(getpid())")
        // The user's temporary folder, the two folders above it, and /private/tmp by three names.
        let temporary = try FileSystem.canonicalPath(NSTemporaryDirectory())
        let above = (temporary as NSString).deletingLastPathComponent
        let roots = [temporary, above, (above as NSString).deletingLastPathComponent, "/private/tmp", "/tmp", "/System/Volumes/Data/private/tmp"]
        for folder in roots where FileManager.default.fileExists(atPath: folder) {
            let refused = reason { try ProjectShare.validated(folder, storeRoot: store) }
            #expect(refused?.contains("a temporary folder itself") == true, "\(folder): \(refused ?? "shared")")
            // Read only it can be looked at.
            #expect(reason { try ProjectShare.validated(folder, storeRoot: store, readOnly: true) } == nil, "\(folder) read only")
        }
        // A folder inside one is a project like any other.
        let inside = temporary + "/avm-risky-\(getpid())"
        try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: inside) }
        #expect(reason { try ProjectShare.validated(inside, storeRoot: store) } == nil)
        #expect(ProjectShare.temporaryRoot(of: "/private/var/folders/ab/cdef/T/work") == nil)
        #expect(ProjectShare.temporaryRoot(of: "/private/var/folders/ab/cdef/T") != nil)
        #expect(ProjectShare.temporaryRoot(of: "/System/Volumes/Data/private/var/folders/ab") != nil)
        #expect(ProjectShare.temporaryRoot(of: "/private/tmp/work") == nil)
    }

    @Test func theFolderAgentVMRunsFromIsNotSharedWritable() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        // A checkout with a built program in it, and a link to that program elsewhere.
        let checkout = scratch.root.appendingPathComponent("checkout", isDirectory: true)
        let build = checkout.appendingPathComponent(".build/release", isDirectory: true)
        let tools = scratch.root.appendingPathComponent("tools", isDirectory: true)
        let other = scratch.root.appendingPathComponent("other", isDirectory: true)
        for folder in [build, tools, other, checkout.appendingPathComponent("Sources", isDirectory: true)] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let program = build.appendingPathComponent("agent-vm")
        try Data("program".utf8).write(to: program)
        let link = tools.appendingPathComponent("agent-vm")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: program)

        // The checkout holds the program, started by its own name or through the link.
        for started in [program, link] {
            let refused = reason { try ProjectShare.validated(checkout.path, storeRoot: store, program: started) }
            #expect(refused?.contains("it holds the agent-vm that is running") == true, "\(started.path): \(refused ?? "shared")")
            #expect(refused?.contains("--read-only") == true)
            #expect(reason { try ProjectShare.validated(checkout.path, storeRoot: store, readOnly: true, program: started) } == nil)
        }
        // The folder of the link: a box could replace the link.
        #expect(reason { try ProjectShare.validated(tools.path, storeRoot: store, program: link) }?.contains("agent-vm that is running") == true)
        #expect(reason { try ProjectShare.validated(tools.path, storeRoot: store, program: program) } == nil)
        // By another name of the same folder.
        let alias = "/System/Volumes/Data" + (try FileSystem.canonicalPath(checkout.path))
        if FileSystem.identity(alias) == FileSystem.identity(checkout.path) {
            #expect(reason { try ProjectShare.validated(alias, storeRoot: store, program: program) }?.contains("agent-vm that is running") == true)
        }
        // A folder beside it, and one inside the checkout that does not hold the program.
        #expect(reason { try ProjectShare.validated(other.path, storeRoot: store, program: program) } == nil)
        #expect(reason { try ProjectShare.validated(checkout.appendingPathComponent("Sources").path, storeRoot: store, program: program) } == nil)
        // Started by a relative name from a project beside it: the project does not hold it.
        let relative = URL(fileURLWithPath: other.path + "/../checkout/.build/release/agent-vm")
        #expect(reason { try ProjectShare.validated(other.path, storeRoot: store, program: relative) } == nil)
        #expect(reason { try ProjectShare.validated(checkout.path, storeRoot: store, program: relative) }?.contains("agent-vm that is running") == true)
        // Through a link in a third folder, reached through a link to a folder in that one: a
        // box given it could change where the first name leads.
        let middle = scratch.root.appendingPathComponent("middle", isDirectory: true)
        try FileManager.default.createDirectory(at: middle.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: middle.appendingPathComponent("bin/agent-vm"), withDestinationURL: program)
        try FileManager.default.createSymbolicLink(at: other.appendingPathComponent("bin"), withDestinationURL: middle.appendingPathComponent("bin"))
        let chained = other.appendingPathComponent("bin/agent-vm")
        for folder in [other, middle, checkout] {
            #expect(reason { try ProjectShare.validated(folder.path, storeRoot: store, program: chained) }?.contains("agent-vm that is running") == true, "\(folder.path)")
        }
        // No program known: nothing to hold.
        #expect(reason { try ProjectShare.validated(checkout.path, storeRoot: store, program: nil) } == nil)
    }

    /// Another agent-vm (the installed one) may have given a box the checkout this one runs
    /// from, so a link in it is still one a box could have made.
    @Test func aLinkInTheFolderAgentVMRunsFromIsNotFollowed() throws {
        let scratch = try Scratch()
        let store = scratch.root.appendingPathComponent("store")
        let checkout = scratch.root.appendingPathComponent("checkout", isDirectory: true)
        let other = scratch.root.appendingPathComponent("other", isDirectory: true)
        for folder in [checkout, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let program = checkout.appendingPathComponent("agent-vm")
        try Data("program".utf8).write(to: program)
        let link = checkout.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        for readOnly in [false, true] {
            #expect(reason { try ProjectShare.validated(link.path, storeRoot: store, readOnly: readOnly, program: program) }?.contains("a link to") == true)
        }
    }

    @MainActor
    @Test func noMacOSImageIsBuiltWhileABoxWithAnOpenNetworkRuns() throws {
        let fixture = try BoxScratch()
        let builder = ImageBuilder(store: fixture.images) { (_: ProgressEvent) in }
        let open = try fixture.boxes.create(name: "wide", from: fixture.image, imageStore: fixture.images, network: BoxNetwork(mode: .open))
        let closed = try fixture.boxes.create(name: "narrow", from: fixture.image, imageStore: fixture.images)
        // Neither runs.
        #expect(try fixture.boxes.runningWithOpenNetwork().isEmpty)
        try builder.checkNoOpenBox()

        // A box with a closed network is not on the shared network.
        let closedLock = try #require(try FolderLock.tryAcquire(closed.lockPath))
        defer { closedLock.release() }
        #expect(try fixture.boxes.runningWithOpenNetwork().isEmpty)
        try builder.checkNoOpenBox()

        let openLock = try #require(try FolderLock.tryAcquire(open.lockPath))
        #expect(try fixture.boxes.runningWithOpenNetwork() == ["wide"])
        for beforeSignIn in [false, true] {
            do {
                try builder.checkNoOpenBox(beforeSignIn: beforeSignIn)
                Issue.record("a build must be refused while box wide runs")
            } catch let AgentVMError.hostNotReady(reason) {
                #expect(reason.contains("box wide runs with an open network") && reason.contains("agent-vm box stop wide"))
                #expect(reason.contains("delete the image and build again") == beforeSignIn)
            }
        }
        // A rebuild is run again; the image it was to replace is not to be deleted.
        builder.shownName = "dev"
        do {
            try builder.checkNoOpenBox(beforeSignIn: true)
            Issue.record("a rebuild must be refused while box wide runs")
        } catch let AgentVMError.hostNotReady(reason) {
            #expect(reason.contains("run the rebuild again") && !reason.contains("delete"))
        }
        builder.shownName = nil
        openLock.release()
        try builder.checkNoOpenBox()
    }
}
