// Tests/AgentVMKitTests/SessionExpiryTests.swift
//
// Sessions discarded on their own some days after they end (SessionExpiry): never unless the
// store is set to, then at every session start and end, and never an active session.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct SessionExpiryTests {
    /// A session started and ended, its end moved `days` days into the past.
    private func ended(_ scratch: Scratch, daysAgo days: Double) throws -> String {
        let id = try scratch.store.start(project: scratch.project.path).id
        try scratch.store.end(id: id)
        let path = scratch.store.sessionsDirectory.appendingPathComponent(id).appendingPathComponent(SessionStore.recordName)
        var record = try SessionStore.decoder.decode(SessionRecord.self, from: Data(contentsOf: path))
        record.endedAt = Date().addingTimeInterval(-days * 86400)
        try SessionStore.encoder.encode(record).write(to: path, options: .atomic)
        return id
    }

    private func state(_ scratch: Scratch, _ id: String) throws -> SessionRecord.State {
        return try scratch.store.session(id: id).record.state
    }

    @Test func nothingExpiresUnlessTheStoreIsSetTo() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let old = try ended(scratch, daysAgo: 400)
        #expect(scratch.store.discardAfterDays == 0)
        #expect(try scratch.store.discardExpired().discarded.isEmpty)
        let next = try scratch.store.start(project: scratch.project.path).id
        try scratch.store.end(id: next)
        #expect(try state(scratch, old) == .ended)
    }

    /// The end of a session discards what expired; a start does not (it would hold up the
    /// agent that is starting).
    @Test func anEndDiscardsWhatExpiredAndAStartDoesNot() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let old = try ended(scratch, daysAgo: 10)
        let recent = try ended(scratch, daysAgo: 2)
        try scratch.store.setDiscardAfterDays(7)
        #expect(scratch.store.discardAfterDays == 7)

        let active = try scratch.store.start(project: scratch.project.path).id
        #expect(try state(scratch, old) == .ended)
        try scratch.store.end(id: active)
        #expect(try state(scratch, old) == .discarded)
        #expect(try state(scratch, recent) == .ended)
        #expect(try state(scratch, active) == .ended)

        // Days later, by the clock: the recent one has expired too, the one just ended not.
        #expect(try scratch.store.discardExpired(now: Date().addingTimeInterval(6 * 86400)).discarded.map(\.id) == [recent])
        #expect(try state(scratch, active) == .ended)
    }

    /// An undo keeps the agent's work in the session: the expiry counts from the undo when it
    /// came after the end, while `--older-than` keeps counting from the end.
    @Test func anUndoneSessionExpiresCountingFromItsUndo() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let id = try ended(scratch, daysAgo: 10)
        try scratch.write("README.md", "changed by the agent\n")
        try scratch.store.undo(id: id)
        #expect(try state(scratch, id) == .undone)
        try scratch.store.setDiscardAfterDays(7)

        #expect(try scratch.store.discardExpired().discarded.isEmpty)
        #expect(try scratch.store.discardExpired(now: Date().addingTimeInterval(8 * 86400)).discarded.map(\.id) == [id])
    }

    @Test func olderThanStillCountsFromTheEnd() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let id = try ended(scratch, daysAgo: 10)
        try scratch.write("README.md", "changed by the agent\n")
        try scratch.store.undo(id: id)
        #expect(try scratch.store.discard(olderThan: 7 * 86400).discarded.map(\.id) == [id])
    }

    @Test func anActiveSessionNeverExpires() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let active = try scratch.store.start(project: scratch.project.path).id
        try scratch.store.setDiscardAfterDays(1)
        #expect(try scratch.store.discardExpired(now: Date().addingTimeInterval(100 * 86400)).discarded.isEmpty)
        #expect(try state(scratch, active) == .active)
    }

    @Test func theSettingIsCheckedAndABadOneMeansNever() throws {
        let scratch = try Scratch()
        #expect(throws: AgentVMError.self) { try scratch.store.setDiscardAfterDays(-1) }
        #expect(throws: AgentVMError.self) { try scratch.store.setDiscardAfterDays(SessionStore.maximumDiscardAfterDays + 1) }
        try scratch.store.setDiscardAfterDays(30)
        try Data("{\"discardAfterDays\": 99999}".utf8).write(to: scratch.store.settingsURL)
        #expect(scratch.store.discardAfterDays == 0)
        try Data("not json".utf8).write(to: scratch.store.settingsURL)
        #expect(scratch.store.discardAfterDays == 0)
        try scratch.store.setDiscardAfterDays(0)
        #expect(scratch.store.discardAfterDays == 0)
    }
}
