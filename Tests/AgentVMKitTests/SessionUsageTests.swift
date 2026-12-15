// Tests/AgentVMKitTests/SessionUsageTests.swift
//
// The holder table of sessions (SessionUsage): which sessions hold which bytes, against real
// APFS clones in the scratch folder. The figures come from clone ids and extents, so they do
// not change when a local Time Machine snapshot is taken during a test.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct SessionUsageTests {
    private static let block = 4096
    private static let megabyte = 1 << 20

    /// Writes `count` random bytes at `offset` in the project's file and flushes them, so the
    /// blocks are allocated and cannot be shared by chance.
    private func write(_ scratch: Scratch, _ relative: String, count: Int, at offset: UInt64 = 0) throws {
        let path = scratch.path(relative)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data((0..<count).map { _ in UInt8.random(in: 0...255) }))
        try handle.synchronize()
    }

    /// A session started and ended at once.
    @discardableResult
    private func session(_ scratch: Scratch) throws -> String {
        let id = try scratch.store.start(project: scratch.project.path).id
        try scratch.store.end(id: id)
        return id
    }

    private func held(_ usage: SessionUsage, _ ids: [String]) -> Int64 {
        return usage.held.first { $0.sessions == ids.sorted() }?.bytes ?? 0
    }

    @Test func aSnapshotTheProjectStillMatchesFreesNothing() throws {
        let scratch = try Scratch()
        try write(scratch, "Private/disk.img", count: Self.megabyte)
        let id = try session(scratch)

        let usage = try SessionUsage.measure(scratch.store)
        let entry = try #require(usage.sessions.first)
        #expect(entry.id == id)
        #expect(entry.bytes >= Int64(Self.megabyte))
        #expect(entry.ownBytes == 0)
        #expect(usage.held.isEmpty)
        #expect(usage.totals.freedIfAllDiscardedBytes == 0)
    }

    /// The request's Oct 8 case: sessions taken from one state hold what the project deleted
    /// together, and nothing alone.
    @Test func aFileTheProjectDeletedIsHeldByAllItsSessionsTogether() throws {
        let scratch = try Scratch()
        try write(scratch, "Private/big.img", count: Self.megabyte)
        let first = try session(scratch)
        let second = try session(scratch)
        try FileManager.default.removeItem(atPath: scratch.path("Private/big.img"))

        let usage = try SessionUsage.measure(scratch.store)
        #expect(held(usage, [first, second]) == Int64(Self.megabyte))
        #expect(usage.sessions.allSatisfy { $0.ownBytes == 0 })
        #expect(usage.freedBytes(discarding: [first]) == 0)
        #expect(usage.freedBytes(discarding: [first, second]) == Int64(Self.megabyte))
        #expect(usage.projects.first?.freedBytes == Int64(Self.megabyte))
        #expect(usage.totals.freedIfAllDiscardedBytes == Int64(Self.megabyte))
    }

    /// A file rewritten in part keeps a new clone id and shares its other blocks: only the
    /// blocks the project replaced are the session's.
    @Test func aFileRewrittenInPartIsSplitByBlocks() throws {
        let scratch = try Scratch()
        try write(scratch, "Private/disk.img", count: Self.megabyte)
        let id = try session(scratch)
        try write(scratch, "Private/disk.img", count: Self.megabyte / 4, at: UInt64(Self.megabyte / 2))

        let usage = try SessionUsage.measure(scratch.store)
        #expect(held(usage, [id]) == Int64(Self.megabyte / 4))
        #expect(usage.sessions.first?.ownBytes == Int64(Self.megabyte / 4))
    }

    /// A partial last block counts whole: the extents give its logical length. (A file of a
    /// few blocks would not do: APFS gives a small clone a whole new copy when it is written.)
    @Test func aPartialBlockCountsWhole() throws {
        let scratch = try Scratch()
        try write(scratch, "Private/tail.bin", count: Self.megabyte + 100)
        let id = try session(scratch)
        try write(scratch, "Private/tail.bin", count: 50, at: UInt64(Self.megabyte))

        let usage = try SessionUsage.measure(scratch.store)
        #expect(held(usage, [id]) == Int64(Self.block))
    }

    /// Build output rebuilt between sessions: new small files at the same paths share nothing.
    @Test func rebuiltSmallFilesAreEachSessionsOwn() throws {
        let scratch = try Scratch()
        for index in 0..<20 {
            try write(scratch, ".build/obj\(index).o", count: 4000)
        }
        let first = try session(scratch)
        try FileManager.default.removeItem(atPath: scratch.path(".build"))
        for index in 0..<20 {
            try write(scratch, ".build/obj\(index).o", count: 4000)
        }
        let second = try session(scratch)
        try FileManager.default.removeItem(atPath: scratch.path(".build"))
        for index in 0..<20 {
            try write(scratch, ".build/obj\(index).o", count: 4000)
        }

        let usage = try SessionUsage.measure(scratch.store)
        #expect(held(usage, [first]) == Int64(20 * Self.block))
        #expect(held(usage, [second]) == Int64(20 * Self.block))
        #expect(held(usage, [first, second]) == 0)
    }

    /// The known blind spot: a clone under another path is not seen, so the session is said
    /// to hold what the project still holds under the new name. Pinned, so a change is noticed.
    @Test func aRenameInTheProjectIsNotSeen() throws {
        let scratch = try Scratch()
        try write(scratch, "Private/old.img", count: Self.megabyte)
        let id = try session(scratch)
        try FileManager.default.moveItem(atPath: scratch.path("Private/old.img"), toPath: scratch.path("Private/new.img"))

        let usage = try SessionUsage.measure(scratch.store)
        #expect(held(usage, [id]) == Int64(Self.megabyte))
    }

    /// After an undo, the agent's version kept in replaced-* is the session's; the snapshot's
    /// version is back in the project and frees nothing.
    @Test func aReplacedTreeCounts() throws {
        let scratch = try Scratch()
        try write(scratch, "data.bin", count: Self.megabyte)
        let id = try scratch.store.start(project: scratch.project.path).id
        try FileManager.default.removeItem(atPath: scratch.path("data.bin"))
        try write(scratch, "data.bin", count: Self.megabyte / 2)
        try scratch.store.end(id: id)
        try scratch.store.undo(id: id)

        let usage = try SessionUsage.measure(scratch.store)
        #expect(held(usage, [id]) == Int64(Self.megabyte / 2))
    }

    /// An active session holds blocks but cannot be discarded: its entries are in no total.
    @Test func anActiveSessionIsNotCountedAsFreeable() throws {
        let scratch = try Scratch()
        try write(scratch, "Private/big.img", count: Self.megabyte)
        let ended = try session(scratch)
        let active = try scratch.store.start(project: scratch.project.path).id
        try FileManager.default.removeItem(atPath: scratch.path("Private/big.img"))

        let usage = try SessionUsage.measure(scratch.store)
        #expect(held(usage, [ended, active]) == Int64(Self.megabyte))
        #expect(usage.totals.freedIfAllDiscardedBytes == 0)
        let project = try #require(usage.projects.first)
        #expect(project.sessions == [ended])
        #expect(project.active == 1)
        #expect(project.freedBytes == 0)
    }

    /// A discard keeps the kept table right: the discarded session leaves every entry, and
    /// what the others still hold is theirs alone.
    @Test func aDiscardUpdatesTheKeptTable() throws {
        let scratch = try Scratch()
        try write(scratch, "Private/big.img", count: Self.megabyte)
        let first = try session(scratch)
        let second = try session(scratch)
        try FileManager.default.removeItem(atPath: scratch.path("Private/big.img"))
        let measured = try SessionUsage.measureAndKeep(scratch.store)
        #expect(held(measured, [first, second]) == Int64(Self.megabyte))
        #expect(SessionUsage.cached(scratch.store) == measured)

        try scratch.store.discard(id: first)
        let kept = try #require(SessionUsage.cached(scratch.store))
        #expect(kept.sessions.map(\.id) == [second])
        #expect(held(kept, [second]) == Int64(Self.megabyte))
        #expect(kept.sessions.first?.ownBytes == Int64(Self.megabyte))
        #expect(kept.measuredAt == measured.measuredAt)
        // And it agrees with a new measurement.
        #expect(held(try SessionUsage.measure(scratch.store), [second]) == Int64(Self.megabyte))
    }

    /// A file that cannot be mapped leaves its path out: the other sessions' copies would
    /// otherwise seem to hold alone the blocks they share with it.
    @Test func anUnmappedFileCountsNothingAtItsPath() throws {
        let scratch = try Scratch()
        try write(scratch, "Private/disk.img", count: Self.megabyte)
        let first = try session(scratch)
        try write(scratch, "Private/disk.img", count: Self.megabyte / 4, at: UInt64(Self.megabyte / 2))
        // Unreadable in the second session's snapshot, so its extents cannot be had.
        #expect(chmod(scratch.path("Private/disk.img"), 0) == 0)
        let second = try session(scratch)
        try FileManager.default.removeItem(atPath: scratch.path("Private/disk.img"))

        let usage = try SessionUsage.measure(scratch.store)
        #expect(usage.freedBytes(discarding: [first]) == 0)
        #expect(usage.freedBytes(discarding: [second]) == 0)
        #expect(usage.notes.contains { $0.contains("could not be mapped") })
    }

    /// A project file that is there but cannot be examined may share anything with the
    /// session: none of its path is counted, rather than all of it.
    @Test func anUnreadableProjectFileCountsNothingAtItsPath() throws {
        let scratch = try Scratch()
        try write(scratch, "Private/disk.img", count: Self.megabyte)
        let id = try session(scratch)
        try write(scratch, "Private/disk.img", count: Self.megabyte / 4, at: UInt64(Self.megabyte / 2))
        #expect(chmod(scratch.path("Private"), 0) == 0)
        defer { chmod(scratch.path("Private"), 0o755) }

        let usage = try SessionUsage.measure(scratch.store)
        #expect(usage.freedBytes(discarding: [id]) == 0)
        #expect(usage.notes.contains { $0.contains("could not be mapped") })
    }

    /// A session that ends while the store is measured is kept with its state of now, so it
    /// counts as one that can be discarded.
    @Test func aSessionEndedWhileMeasuringIsKeptAsEnded() throws {
        let scratch = try Scratch()
        for index in 0..<4200 {
            try scratch.write("src/f\(index).txt", "\(index)")
        }
        try write(scratch, "Private/big.img", count: Self.megabyte)
        let id = try scratch.store.start(project: scratch.project.path).id
        try FileManager.default.removeItem(atPath: scratch.path("Private/big.img"))

        var ended = false
        let kept = try SessionUsage.measureAndKeep(scratch.store) { _ in
            if !ended {
                ended = true
                try scratch.store.end(id: id)
            }
        }
        #expect(ended)
        #expect(kept.sessions.first?.state == .ended)
        #expect(kept.totals.freedIfAllDiscardedBytes >= Int64(Self.megabyte))
        #expect(SessionUsage.cached(scratch.store) == kept)
    }

    /// What `status` shows: counts from the records, and the kept figures with the states of
    /// now, without measuring.
    @Test func theSummaryTakesTheStatesOfNow() throws {
        let scratch = try Scratch()
        try write(scratch, "Private/big.img", count: Self.megabyte)
        _ = try session(scratch)   // ended: counted in the summary below
        let discarded = try session(scratch)
        try scratch.store.discard(id: discarded)
        let active = try scratch.store.start(project: scratch.project.path).id
        try FileManager.default.removeItem(atPath: scratch.path("Private/big.img"))

        let none = SessionUsage.summary(of: try scratch.store.list(), usage: nil)
        #expect((none.active, none.ended, none.undone, none.discarded, none.unmeasured) == (1, 1, 0, 1, 2))
        #expect(none.measuredAt == nil && none.bytes == nil && none.freedIfAllDiscardedBytes == nil)

        let kept = try SessionUsage.measureAndKeep(scratch.store)
        let before = SessionUsage.summary(of: try scratch.store.list(), usage: kept)
        // The file is held by the ended and the active session together: not freeable yet.
        #expect(before.freedIfAllDiscardedBytes == 0)
        #expect(before.unmeasured == 0)
        #expect(before.measuredAt == kept.measuredAt)

        // Ended since the measurement: now it can be discarded, and the figure says so.
        try scratch.store.end(id: active)
        _ = try scratch.store.start(project: scratch.project.path)
        let after = SessionUsage.summary(of: try scratch.store.list(), usage: SessionUsage.cached(scratch.store))
        #expect((after.active, after.ended, after.discarded, after.unmeasured) == (1, 2, 1, 1))
        #expect(after.freedIfAllDiscardedBytes == Int64(Self.megabyte))
    }

    /// An undo puts the snapshot's files back and keeps the agent's in a replaced tree: the
    /// kept table no longer holds, and is removed until the next measurement.
    @Test func anUndoRemovesTheKeptTable() throws {
        let scratch = try Scratch()
        try write(scratch, "data.bin", count: Self.megabyte)
        let id = try scratch.store.start(project: scratch.project.path).id
        try write(scratch, "data.bin", count: Self.megabyte / 4)
        try scratch.store.end(id: id)
        _ = try SessionUsage.measureAndKeep(scratch.store)
        #expect(SessionUsage.cached(scratch.store) != nil)

        try scratch.store.undo(id: id)
        #expect(SessionUsage.cached(scratch.store) == nil)
        let summary = SessionUsage.summary(of: try scratch.store.list(), usage: SessionUsage.cached(scratch.store))
        #expect(summary.undone == 1 && summary.unmeasured == 1 && summary.measuredAt == nil)
    }

    @Test func discardedSessionsAreLeftOut() throws {
        let scratch = try Scratch()
        try write(scratch, "file.bin", count: Self.block)
        let id = try session(scratch)
        try scratch.store.discard(id: id)
        let usage = try SessionUsage.measure(scratch.store)
        #expect(usage.sessions.isEmpty)
        #expect(usage.held.isEmpty)
    }

    /// The table alone: sums over sets inside a selection, and dropping sessions merges
    /// entries that end up with the same holders.
    @Test func selectionsAreSumsOfTheTable() {
        let entry = { (id: String) in SessionUsage.Entry(id: id, project: "/p", state: .ended, bytes: 0, ownBytes: 0) }
        let usage = SessionUsage(measuredAt: Date(timeIntervalSince1970: 0),
                                 sessions: [entry("a"), entry("b"), entry("c")],
                                 held: [.init(sessions: ["a", "b", "c"], bytes: 27), .init(sessions: ["a"], bytes: 4),
                                        .init(sessions: ["b", "c"], bytes: 2), .init(sessions: ["c"], bytes: 1)],
                                 notes: [])
        #expect(usage.freedBytes(discarding: ["a"]) == 4)
        #expect(usage.freedBytes(discarding: ["b", "c"]) == 3)
        #expect(usage.freedBytes(discarding: ["a", "b", "c"]) == 34)
        #expect(usage.sessions.map(\.ownBytes) == [4, 0, 1])
        let dropped = usage.dropping(["b"])
        #expect(dropped.held == [.init(sessions: ["a", "c"], bytes: 27), .init(sessions: ["a"], bytes: 4), .init(sessions: ["c"], bytes: 3)])
        #expect(dropped.totals.freedIfAllDiscardedBytes == 34)
    }

    @Test func blocksAreWholeAndMerged() {
        let blocks = SessionUsage.blocks([(8192, 100), (0, 4001), (4096, 10), (-1, 50)], size: 4096)
        #expect(blocks.map(\.start) == [0])
        #expect(blocks.map(\.end) == [12288])
        #expect(SessionUsage.blocks([(0, 4096), (8192, 1)], size: 4096).map { $0.end - $0.start } == [4096, 4096])
    }
}
