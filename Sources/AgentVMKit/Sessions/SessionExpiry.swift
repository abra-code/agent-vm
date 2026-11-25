// Sources/AgentVMKit/Sessions/SessionExpiry.swift
//
// Sessions discarded on their own some days after they end, when the store says so:
//
//   Sessions/settings.json   {"discardAfterDays": N}; absent or 0: never (the default)
//
// A session is kept for undo, and an automatic discard ends that, so nothing expires unless
// the person asked for it (`store sessions --discard-after DAYS`, or a client that sets it).
// When it is set, every session end (agent-vm, avm, and Cadabra through them) discards the
// ended and undone sessions that ended, or were undone, that many days ago or earlier, as
// `session discard --older-than` would. Never an active one. Not at a start: removing large
// snapshots there would hold up the agent that is starting.

import Darwin
import Foundation

extension SessionStore {
    /// The most days `store sessions --discard-after` takes.
    public static let maximumDiscardAfterDays = 3650
    static let settingsName = "settings.json"

    struct Settings: Codable {
        var discardAfterDays: Int
    }

    var settingsURL: URL {
        return sessionsDirectory.appendingPathComponent(Self.settingsName)
    }

    /// After how many days an ended or undone session is discarded on its own; 0: never. A
    /// setting that cannot be read, or is out of range, is 0: nothing is discarded by mistake.
    public var discardAfterDays: Int {
        guard let data = try? Data(contentsOf: settingsURL), let settings = try? JSONDecoder().decode(Settings.self, from: data),
              (0...Self.maximumDiscardAfterDays).contains(settings.discardAfterDays) else {
            return 0
        }
        return settings.discardAfterDays
    }

    /// Changes `discardAfterDays` for this store. Nothing is discarded now; the next end of a
    /// session (or `session discard --expired`) applies it.
    public func setDiscardAfterDays(_ days: Int) throws {
        guard (0...Self.maximumDiscardAfterDays).contains(days) else {
            throw AgentVMError.system(operation: "discard sessions after \(days) days", code: EINVAL)
        }
        try StoreRoot.prepare(root)
        try FileSystem.makeDirectories(sessionsDirectory.path)
        do {
            try JSONEncoder().encode(Settings(discardAfterDays: days)).write(to: settingsURL, options: .atomic)
        } catch {
            throw AgentVMError.system(operation: "write \(settingsURL.path)", code: FileSystem.posixCode(error))
        }
    }

    /// Discards the sessions the setting says have expired; nothing when it is 0. The caller
    /// must not hold the store's lock (each discard takes it).
    @discardableResult
    public func discardExpired(now: Date = Date()) throws -> (discarded: [Session], failures: [String], unreadable: [String]) {
        let days = discardAfterDays
        guard days > 0 else {
            return ([], [], [])
        }
        return try discard(olderThan: TimeInterval(days) * 86400, now: now, countingFromUndo: true)
    }
}
