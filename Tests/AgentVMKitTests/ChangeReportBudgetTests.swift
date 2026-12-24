// Tests/AgentVMKitTests/ChangeReportBudgetTests.swift
//
// The comparison of file contents under a change report is bounded: holes are not read,
// and a file that would take more than the budget is listed as modified, with a warning.
// Undo and discard read the project before they take the store lock.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct ChangeReportBudgetTests {
    /// Writes `bytes` at `offset` of a file made `size` bytes long: the rest is a hole.
    private func writeSparse(_ path: String, size: Int64, bytes: [UInt8] = [], at offset: Int64 = 0) throws {
        let file = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        try #require(file >= 0)
        defer { close(file) }
        try #require(ftruncate(file, size) == 0)
        if !bytes.isEmpty {
            try #require(pwrite(file, bytes, bytes.count, offset) == bytes.count)
        }
    }

    /// The bytes the file really occupies.
    private func allocated(_ path: String) -> Int64 {
        var info = stat()
        return lstat(path, &info) == 0 ? Int64(info.st_blocks) * 512 : -1
    }

    @Test func holesAreSkippedAndDataIsCompared() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let project = try #require(EntriesBelow(scratch.project.path))
        let size: Int64 = 64 << 30
        let first = scratch.root.appendingPathComponent("first.img").path
        try writeSparse(first, size: size, bytes: [1, 2, 3], at: 40 << 30)
        try writeSparse(scratch.path("same.img"), size: size, bytes: [1, 2, 3], at: 40 << 30)
        try writeSparse(scratch.path("other.img"), size: size, bytes: [1, 2, 4], at: 40 << 30)
        try writeSparse(scratch.path("empty.img"), size: size)
        try writeSparse(scratch.path("elsewhere.img"), size: size, bytes: [1, 2, 3], at: 50 << 30)
        // The file system keeps them sparse: otherwise this test would read 64 GiB five times.
        try #require(allocated(first) < 64 << 20)

        let clock = ContinuousClock()
        let began = clock.now
        #expect(try ChangeScanner.compareContents(first, project, "same.img") == .same)
        #expect(try ChangeScanner.compareContents(first, project, "other.img") == .different)
        #expect(try ChangeScanner.compareContents(first, project, "empty.img") == .different)
        #expect(try ChangeScanner.compareContents(first, project, "elsewhere.img") == .different)
        // Well within a budget of two megabytes: only the data was read.
        #expect(try ChangeScanner.compareContents(first, project, "same.img", maxBytes: 2 << 20) == .same)
        #expect(clock.now - began < .seconds(20))
    }

    @Test func zerosWrittenAndAHoleCompareEqual() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let project = try #require(EntriesBelow(scratch.project.path))
        let hole = scratch.root.appendingPathComponent("hole.bin").path
        try writeSparse(hole, size: 8 << 20)
        try Data(count: 8 << 20).write(to: URL(fileURLWithPath: scratch.path("zeros.bin")))
        #expect(try ChangeScanner.compareContents(hole, project, "zeros.bin", skipHolesFrom: 0) == .same)
        #expect(try ChangeScanner.compareContents(hole, project, "zeros.bin") == .same)
        var one = Data(count: 8 << 20)
        one[(8 << 20) - 1] = 1
        try one.write(to: URL(fileURLWithPath: scratch.path("one.bin")))
        #expect(try ChangeScanner.compareContents(hole, project, "one.bin", skipHolesFrom: 0) == .different)
        #expect(try ChangeScanner.compareContents(hole, project, "one.bin") == .different)
    }

    @Test func pastTheLimitNothingIsClaimed() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let project = try #require(EntriesBelow(scratch.project.path))
        var bytes = Data(repeating: 7, count: 3 << 20)
        let first = scratch.root.appendingPathComponent("first.bin").path
        try bytes.write(to: URL(fileURLWithPath: first))
        try bytes.write(to: URL(fileURLWithPath: scratch.path("same.bin")))
        bytes[100] = 8
        try bytes.write(to: URL(fileURLWithPath: scratch.path("early.bin")))

        #expect(try ChangeScanner.compareContents(first, project, "same.bin") == .same)
        #expect(try ChangeScanner.compareContents(first, project, "same.bin", maxBytes: 3 << 20) == .same)
        #expect(try ChangeScanner.compareContents(first, project, "same.bin", maxBytes: 1 << 20) == .notCompared)
        // A difference found before the limit is a difference.
        #expect(try ChangeScanner.compareContents(first, project, "early.bin", maxBytes: 1 << 20) == .different)
        #expect(try ChangeScanner.compareContents(first, project, "same.bin", deadline: ContinuousClock.now) == .notCompared)
        #expect(try ChangeScanner.compareContents(first, project, "same.bin", deadline: ContinuousClock.now.advanced(by: .seconds(60))) == .same)
        // The size is looked at first, whatever the limit.
        try Data(repeating: 7, count: 100).write(to: URL(fileURLWithPath: scratch.path("short.bin")))
        #expect(try ChangeScanner.compareContents(first, project, "short.bin", maxBytes: 0) == .different)
    }

    /// A store whose reports read at most one megabyte of a file.
    private func smallBudget(_ scratch: Scratch) -> SessionStore {
        var store = scratch.store
        store.compareBudget.bytesPerFile = 1 << 20
        store.compareBudget.smallFile = 0
        return store
    }

    @Test func aFileOverTheBudgetIsListedAsModifiedWithAWarning() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let bytes = Data(repeating: 7, count: 3 << 20)
        try bytes.write(to: URL(fileURLWithPath: scratch.path("big.bin")))
        let session = try scratch.store.start(project: scratch.project.path)
        // Written again with the same bytes: the same size, a new change time, no longer a clone.
        try bytes.write(to: URL(fileURLWithPath: scratch.path("big.bin")))
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: scratch.path("README.md")))

        // With room to read it, the file is seen to be unchanged.
        let whole = try scratch.store.report(id: session.id)
        #expect(whole.changes.map(\.path) == ["README.md"])
        #expect(whole.warnings.isEmpty)

        let bounded = try smallBudget(scratch).report(id: session.id)
        #expect(bounded.changes.map(\.path).sorted() == ["README.md", "big.bin"])
        #expect(bounded.changes.first { $0.path == "big.bin" }?.kind == .modified)
        #expect(bounded.warnings.count == 1)
        #expect(bounded.warnings.first?.contains("1 file changed during the session with the size unchanged") == true)
        #expect(bounded.warnings.first?.hasSuffix(": big.bin") == true)

        // No time left: the same answer, and nothing is read.
        var store = scratch.store
        store.compareBudget.seconds = 0
        store.compareBudget.smallFile = 0
        #expect(try store.report(id: session.id).changes.map(\.path).sorted() == ["README.md", "big.bin"])
    }

    @Test func undoCompletesForAFileOverTheBudget() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let bytes = Data(repeating: 7, count: 3 << 20)
        try bytes.write(to: URL(fileURLWithPath: scratch.path("big.bin")))
        let store = smallBudget(scratch)
        let session = try store.start(project: scratch.project.path)
        try bytes.write(to: URL(fileURLWithPath: scratch.path("big.bin")))
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: scratch.path("README.md")))

        let outcome = try store.undo(id: session.id)
        #expect(outcome.isComplete)
        #expect(outcome.session.record.state == .undone)
        #expect(outcome.restore?.restored.sorted() == ["README.md", "big.bin"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: scratch.path("big.bin"))) == bytes)
        // The report of the run was saved before anything was put back.
        #expect(store.savedReport(of: outcome.session)?.changes.count == 2)
    }

    @Test func aScanMadeBeforeTheLockCountsOnlyWhileTheSessionIsAsItWas() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let session = try scratch.store.start(project: scratch.project.path)
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: scratch.path("README.md")))

        let early = try #require(scratch.store.scanBeforeLock(id: session.id, always: true))
        #expect(early.report.changes.map(\.path) == ["README.md"])
        #expect(early.isCurrent(for: session.record, replacedNow: scratch.store.replacedTrees()))
        var ended = session.record
        ended.state = .ended
        #expect(!early.isCurrent(for: ended, replacedNow: [:]))
        // One that waited for the lock is not acted on: another command ran meanwhile.
        let old = SessionStore.EarlyScan(record: early.record, replaced: [:], report: early.report,
                                         finished: ContinuousClock.now.advanced(by: .seconds(-2)))
        #expect(!old.isCurrent(for: session.record, replacedNow: [:]))

        // Only for a report to save, a session that has one is not scanned.
        #expect(scratch.store.scanBeforeLock(id: session.id, always: false) != nil)
        let done = try scratch.store.end(id: session.id)
        #expect(scratch.store.savedReport(of: done) != nil)
        #expect(scratch.store.scanBeforeLock(id: session.id, always: false) == nil)
        #expect(scratch.store.scanBeforeLock(id: session.id, always: true) != nil)
        #expect(scratch.store.scanBeforeLock(id: "no-such-session", always: true) == nil)
    }

    /// An undo that ran and was done while the project was being scanned leaves no wait for the
    /// lock and this session's record as it was.
    @Test func aScanDuringWhichAnotherSessionWasUndoneIsNotActedOn() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let store = scratch.store
        let first = try store.start(project: scratch.project.path)
        try Data("one\n".utf8).write(to: URL(fileURLWithPath: scratch.path("README.md")))
        try store.end(id: first.id)
        let second = try store.start(project: scratch.project.path)
        try Data("two\n".utf8).write(to: URL(fileURLWithPath: scratch.path("build.sh")))

        let early = try #require(store.scanBeforeLock(id: second.id, always: true))
        #expect(early.isCurrent(for: second.record, replacedNow: store.replacedTrees()))
        try store.undo(id: first.id)
        let now = try store.session(id: second.id).record
        #expect(now == early.record)
        #expect(!early.isCurrent(for: now, replacedNow: store.replacedTrees()))
    }

    /// A file stored compressed, as `ditto --hfsCompression` leaves it: the bytes are in an
    /// attribute (type 3, here not packed: the marker 0xFF and then the bytes).
    private func writeCompressed(_ path: String, _ bytes: [UInt8]) throws {
        try Data().write(to: URL(fileURLWithPath: path))
        var attribute: [UInt8] = Array("fpmc".utf8) + [3, 0, 0, 0]
        attribute += withUnsafeBytes(of: UInt64(bytes.count).littleEndian) { Array($0) }
        attribute += [0xFF] + bytes
        try #require(setxattr(path, "com.apple.decmpfs", attribute, attribute.count, 0, XATTR_SHOWCOMPRESSION) == 0)
        try #require(chflags(path, UInt32(UF_COMPRESSED)) == 0)
    }

    /// lseek calls a compressed file one hole.
    @Test func compressedFilesAreRead() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let project = try #require(EntriesBelow(scratch.project.path))
        let bytes = [UInt8](repeating: 7, count: 1000)
        let first = scratch.root.appendingPathComponent("first.bin").path
        try writeCompressed(first, bytes)
        try #require(try Data(contentsOf: URL(fileURLWithPath: first)) == Data(bytes))
        try writeCompressed(scratch.path("same.bin"), bytes)
        try writeCompressed(scratch.path("other.bin"), bytes.dropLast() + [8])
        try writeSparse(scratch.path("hole.bin"), size: 1000)
        // Asked to look for holes even in files this small, where it otherwise would not.
        #expect(try ChangeScanner.compareContents(first, project, "same.bin", skipHolesFrom: 0) == .same)
        #expect(try ChangeScanner.compareContents(first, project, "other.bin", skipHolesFrom: 0) == .different)
        #expect(try ChangeScanner.compareContents(first, project, "hole.bin", skipHolesFrom: 0) == .different)
        #expect(try ChangeScanner.compareContents(first, project, "other.bin") == .different)
    }

    /// A file below the size where holes are looked for is read whole, and no limit of a
    /// report applies to it: an ordinary project's report is what it always was.
    @Test func smallFilesAreComparedWhateverTheLimits() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let bytes = Data(repeating: 7, count: 3 << 20)
        try bytes.write(to: URL(fileURLWithPath: scratch.path("big.bin")))
        var store = scratch.store
        store.compareBudget.seconds = 0
        store.compareBudget.bytesPerFile = 0
        let session = try store.start(project: scratch.project.path)
        try bytes.write(to: URL(fileURLWithPath: scratch.path("big.bin")))
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: scratch.path("README.md")))
        let report = try store.report(id: session.id)
        #expect(report.changes.map(\.path) == ["README.md"])
        #expect(report.warnings.isEmpty)
    }

    /// Putting back a folder's permissions alone does not lift the limit for what is in it.
    @Test func aFolderWithItsPermissionsPutBackIsNotReadWhole() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let bytes = Data(repeating: 7, count: 3 << 20)
        try scratch.write("data/big.bin", "")
        try bytes.write(to: URL(fileURLWithPath: scratch.path("data/big.bin")))
        let store = smallBudget(scratch)
        let session = try store.start(project: scratch.project.path)
        try bytes.write(to: URL(fileURLWithPath: scratch.path("data/big.bin")))
        try #require(chmod(scratch.path("data"), 0o700) == 0)

        let folder = try store.undo(id: session.id, paths: ["data"], exactPaths: true)
        #expect(folder.isComplete)
        #expect(folder.session.record.state == .active)
        #expect(try store.undo(id: session.id).session.record.state == .undone)
    }

    @Test func discardingAnActiveSessionKeepsItsLastReport() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let session = try scratch.store.start(project: scratch.project.path)
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: scratch.path("README.md")))
        let discarded = try scratch.store.discard(id: session.id)
        #expect(discarded.record.state == .discarded)
        let report = try scratch.store.report(id: session.id)
        #expect(report.saved == true)
        #expect(report.changes.map(\.path) == ["README.md"])
    }
}
