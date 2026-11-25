// Tests/AgentVMKitTests/DiskUsageTests.swift
//
// The space `image list` and `box list` report: everything allocated, and the part no APFS
// clone shares. The scratch folder is on the temporary folder's volume, APFS on macOS 27.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct DiskUsageTests {
    private static let megabyte = 1 << 20

    /// Writes `count` random bytes at `offset` and flushes them, so the blocks are allocated
    /// (APFS allocates written data lazily) and cannot be shared by chance.
    private func write(_ path: String, count: Int, at offset: UInt64 = 0) throws {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data((0..<count).map { _ in UInt8.random(in: 0...255) }))
        try handle.synchronize()
    }

    @Test func aFileOfItsOwnIsUnshared() throws {
        let scratch = try Scratch()
        try write(scratch.path("disk"), count: Self.megabyte)
        let usage = DiskUsage.of(scratch.project)
        #expect(usage.bytes >= Int64(Self.megabyte))
        #expect(usage.unsharedBytes == usage.bytes)
    }

    @Test func aCloneSharesUntilItIsWritten() throws {
        let scratch = try Scratch()
        let image = scratch.project.appendingPathComponent("image")
        let box = scratch.project.appendingPathComponent("box")
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        try write(image.appendingPathComponent("Disk.img").path, count: Self.megabyte)
        try BoxStore.cloneFile(image.appendingPathComponent("Disk.img"), to: box.appendingPathComponent("Disk.img"))

        let cloned = DiskUsage.of(box)
        #expect(cloned.bytes >= Int64(Self.megabyte))
        #expect(cloned.unsharedBytes == 0)
        #expect(DiskUsage.of(image).unsharedBytes == 0)

        try write(box.appendingPathComponent("Disk.img").path, count: Self.megabyte / 4)
        let written = try #require(DiskUsage.of(box).unsharedBytes)
        #expect(written >= Int64(Self.megabyte / 4))
        #expect(written < Int64(Self.megabyte))
        // The blocks the box replaced are now the image's alone.
        #expect(try #require(DiskUsage.of(image).unsharedBytes) >= Int64(Self.megabyte / 4))
    }

    @Test func subfoldersCountAndLinksDoNot() throws {
        let scratch = try Scratch()
        try FileManager.default.createDirectory(atPath: scratch.path("nested"), withIntermediateDirectories: true)
        try write(scratch.path("nested/log"), count: Self.megabyte)
        try write(scratch.root.appendingPathComponent("outside").path, count: 4 * Self.megabyte)
        try FileManager.default.createSymbolicLink(atPath: scratch.path("link"), withDestinationPath: scratch.root.appendingPathComponent("outside").path)
        let usage = DiskUsage.of(scratch.project)
        #expect(usage.bytes >= Int64(Self.megabyte))
        #expect(usage.bytes < Int64(2 * Self.megabyte))
    }

    /// The part of some ranges no other range covers: gaps before, between and after, and
    /// overlapping or touching covers merged.
    @Test func uncoveredCountsOnlyTheGaps() {
        let covers: [(start: Int64, length: Int64)] = [(10, 10), (15, 10), (40, 5), (45, 5), (100, 0)]
        #expect(DiskUsage.uncovered([(0, 100)], by: covers) == 100 - 15 - 10)
        #expect(DiskUsage.uncovered([(12, 5), (22, 3)], by: covers) == 0)
        #expect(DiskUsage.uncovered([(0, 5), (24, 10), (49, 2)], by: covers) == 5 + 9 + 1)
        #expect(DiskUsage.uncovered([(0, 5)], by: []) == 5)
        #expect(DiskUsage.uncovered([], by: covers) == 0)
        // Unflushed data (device offset -1) is added, and a base's unflushed data covers nothing.
        #expect(DiskUsage.uncovered([(-1, 30), (-1, 8), (12, 5)], by: covers) == 30 + 8)
        #expect(DiskUsage.uncovered([(0, 5)], by: [(-1, 10)]) == 5)
    }

    /// A clone adds nothing over its original until it is written, then exactly what was
    /// written; an unrelated file adds all of its data, and a missing one cannot be measured.
    @Test func aCloneAddsWhatItWrites() throws {
        let scratch = try Scratch()
        let base = scratch.path("base.img")
        let clone = scratch.project.appendingPathComponent("clone.img")
        try write(base, count: 4 * Self.megabyte)
        try BoxStore.cloneFile(URL(fileURLWithPath: base), to: clone)
        #expect(DiskUsage.addedBytes(clone, over: URL(fileURLWithPath: base)) == 0)

        try write(clone.path, count: Self.megabyte, at: UInt64(Self.megabyte))
        let added = try #require(DiskUsage.addedBytes(clone, over: URL(fileURLWithPath: base)))
        #expect(added == Int64(Self.megabyte))

        let unrelated = scratch.path("other.img")
        try write(unrelated, count: 2 * Self.megabyte)
        #expect(DiskUsage.addedBytes(URL(fileURLWithPath: unrelated), over: URL(fileURLWithPath: base)) == Int64(2 * Self.megabyte))
        #expect(DiskUsage.addedBytes(URL(fileURLWithPath: scratch.path("missing")), over: URL(fileURLWithPath: base)) == nil)
    }

    // MARK: - Against the clone family

    /// An image, two boxes cloned from it, then the image rewrites part of its disk (an update):
    /// the old blocks are the two boxes' together. Measured against the whole family, neither
    /// box frees them alone; against the image only, each would seem to.
    private func family(_ scratch: Scratch) throws -> (image: URL, first: URL, second: URL) {
        let image = scratch.project.appendingPathComponent("image")
        let first = scratch.project.appendingPathComponent("first")
        let second = scratch.project.appendingPathComponent("second")
        for folder in [image, first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try write(image.appendingPathComponent("Disk.img").path, count: Self.megabyte)
        try BoxStore.cloneFile(image.appendingPathComponent("Disk.img"), to: first.appendingPathComponent("Disk.img"))
        try BoxStore.cloneFile(image.appendingPathComponent("Disk.img"), to: second.appendingPathComponent("Disk.img"))
        try write(image.appendingPathComponent("Disk.img").path, count: Self.megabyte / 4, at: UInt64(Self.megabyte / 2))
        return (image, first, second)
    }

    @Test func blocksTwoBoxesHoldAreNeitherBoxsOwn() throws {
        let scratch = try Scratch()
        let (image, first, second) = try family(scratch)
        #expect(DiskUsage.of(first, sharingWith: [image, second]).unsharedBytes == 0)
        #expect(DiskUsage.of(first, sharingWith: [image]).unsharedBytes == Int64(Self.megabyte / 4))
        // What the image wrote is its own.
        #expect(DiskUsage.of(image, sharingWith: [first, second]).unsharedBytes == Int64(Self.megabyte / 4))
    }

    @Test func whatABoxWroteIsItsOwn() throws {
        let scratch = try Scratch()
        let (image, first, second) = try family(scratch)
        try write(first.appendingPathComponent("Disk.img").path, count: Self.megabyte / 8)
        let usage = DiskUsage.of(first, sharingWith: [image, second])
        #expect(usage.unsharedBytes == Int64(Self.megabyte / 8))
        #expect(usage.bytes >= Int64(Self.megabyte))
        // A file of its own beside the disk counts whole.
        try write(first.appendingPathComponent("NVRAM").path, count: 4096)
        #expect(DiskUsage.of(first, sharingWith: [image, second]).unsharedBytes == Int64(Self.megabyte / 8 + 4096))
    }

    @Test func theCloneFamilyFollowsWhatImagesWereBuiltFrom() {
        let folder = { (name: String) in URL(fileURLWithPath: "/store/\(name)") }
        let images: [(name: String, base: String?, folder: URL)] = [
            ("A", nil, folder("A")), ("B", "A", folder("B")), ("C", nil, folder("C")), ("D", "B", folder("D")), ("E", "gone", folder("E")),
        ]
        let boxes: [(image: String, folder: URL)] = [("A", folder("a1")), ("C", folder("c1")), ("D", folder("d1")), ("gone", folder("g1"))]
        let paths = { (urls: [URL]) in Set(urls.map(\.lastPathComponent)) }
        #expect(paths(DiskUsage.cloneFamily(of: "B", images: images, boxes: boxes)) == ["A", "B", "D", "a1", "d1"])
        #expect(paths(DiskUsage.cloneFamily(of: "C", images: images, boxes: boxes)) == ["C", "c1"])
        // A box whose image is gone, and an image built from it, are still one family.
        #expect(paths(DiskUsage.cloneFamily(of: "gone", images: images, boxes: boxes)) == ["E", "g1"])
    }
}
