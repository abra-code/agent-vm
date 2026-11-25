// Tests/AgentVMKitTests/RestoreImageCacheTests.swift
//
// What `status` says of the restore images kept in Cache/ipsw/, and `image fetch-ipsw
// --remove`: the file with its partial download, a link without its target, and the
// refusals (a name that is not a plain one, one that is not there, a download running).

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct RestoreImageCacheTests {
    private static let megabyte = 1 << 20

    private func file(_ path: String, bytes: Int) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).write(to: URL(fileURLWithPath: path))
    }

    private func cache(_ scratch: Scratch) -> RestoreImageCache {
        return RestoreImageCache(root: scratch.root)
    }

    @Test func totalsCountFilesAndLinksAndPartialDownloads() throws {
        let scratch = try Scratch()
        let cache = cache(scratch)
        #expect(cache.totals() == .init(count: 0, bytes: 0, partialBytes: 0, directory: cache.directory.path))

        try file(cache.directory.appendingPathComponent("A.ipsw").path, bytes: Self.megabyte)
        try file(cache.directory.appendingPathComponent("B.ipsw.part").path, bytes: Self.megabyte / 2)
        try file(scratch.root.appendingPathComponent("elsewhere.ipsw").path, bytes: Self.megabyte)
        #expect(symlink(scratch.root.appendingPathComponent("elsewhere.ipsw").path, cache.directory.appendingPathComponent("C.ipsw").path) == 0)

        let totals = cache.totals()
        #expect(totals.count == 2)
        #expect(totals.bytes == Int64(Self.megabyte))
        #expect(totals.partialBytes == Int64(Self.megabyte / 2))
    }

    @Test func removeTakesTheFileAndItsPartialDownload() throws {
        let scratch = try Scratch()
        let cache = cache(scratch)
        let image = cache.directory.appendingPathComponent("A.ipsw")
        try file(image.path, bytes: Self.megabyte)
        try file(image.path + ".part", bytes: 4096)
        try file(image.path + ".part.json", bytes: 10)
        try file(cache.directory.appendingPathComponent("B.ipsw").path, bytes: 4096)

        let removal = try cache.remove("A.ipsw")
        #expect(removal.removed == [image.path, image.path + ".part", image.path + ".part.json"])
        #expect(removal.bytes >= Int64(Self.megabyte))
        #expect(!FileSystem.exists(image.path) && !FileSystem.exists(image.path + ".part"))
        #expect(FileSystem.exists(cache.directory.appendingPathComponent("B.ipsw").path))
    }

    @Test func removeTakesALinkButNotItsTarget() throws {
        let scratch = try Scratch()
        let cache = cache(scratch)
        let target = scratch.root.appendingPathComponent("elsewhere.ipsw").path
        try file(target, bytes: Self.megabyte)
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        #expect(symlink(target, cache.directory.appendingPathComponent("C.ipsw").path) == 0)

        let removal = try cache.remove("C.ipsw")
        #expect(removal.bytes == 0)
        #expect(FileSystem.exists(target))
    }

    @Test func removeRefusesWhatIsNotAPlainNameInTheCache() throws {
        let scratch = try Scratch()
        let cache = cache(scratch)
        try file(scratch.root.appendingPathComponent("outside.ipsw").path, bytes: 4096)
        #expect(throws: AgentVMError.restoreImageNotFound("missing.ipsw")) { try cache.remove("missing.ipsw") }
        try file(cache.directory.appendingPathComponent("A.ipsw").path, bytes: 4096)
        for name in ["../../outside.ipsw", "missing.ipsw", "A.txt", ".ipsw", "A.ipsw/"] {
            #expect(throws: AgentVMError.restoreImageNotFound(name)) { try cache.remove(name) }
        }
        #expect(FileSystem.exists(scratch.root.appendingPathComponent("outside.ipsw").path))
    }

    @Test func removeWaitsForNoDownload() throws {
        let scratch = try Scratch()
        let cache = cache(scratch)
        try file(cache.directory.appendingPathComponent("A.ipsw").path, bytes: 4096)
        let download = try #require(try FolderLock.tryAcquire(cache.lockPath))
        #expect(throws: AgentVMError.self) { try cache.remove("A.ipsw") }
        #expect(FileSystem.exists(cache.directory.appendingPathComponent("A.ipsw").path))
        withExtendedLifetime(download) {}
    }
}
