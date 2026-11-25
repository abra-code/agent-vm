// Sources/AgentVMKit/Sessions/Session.swift
//
// A session is one agent run against one project folder in Live mode: the agent edits the real
// folder, and a copy-on-write snapshot taken at the start makes the whole run inspectable and
// undoable. The record below is what `session.json` holds; the snapshot itself is the folder
// `snapshot` next to it.

import Foundation

public struct SessionRecord: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Snapshot taken; the agent may still be working on the project.
        case active
        /// The run is over; the snapshot is kept for reports and undo.
        case ended
        /// The project was restored from the snapshot; the replaced tree is kept for recovery.
        case undone
        /// Snapshot and replaced tree deleted; only this record remains.
        case discarded
    }

    /// What of the project the snapshot holds.
    public enum Scope: String, Codable, Sendable {
        /// Only the git folders: every entry named `.git` under the project, with what is in
        /// it. Working files are not in the snapshot, so they are neither reported nor undone.
        case gitFolders
    }

    /// Bumped on incompatible changes to this record. A record that an older agent-vm reads
    /// right keeps the older number: 2 is written only for a session with a `scope`, which an
    /// agent-vm that knows only whole snapshots would report and undo wrongly, and 3 only for
    /// one with `excluded` paths, whose report would list everything in them as added and
    /// whose undo would move them out of the project.
    public static let currentFormatVersion = 3

    public var formatVersion: Int
    public var id: String
    /// Canonical absolute path of the project folder.
    public var project: String
    /// `st_dev` of the project folder at start; undo refuses if the folder moved volumes.
    public var projectDevice: Int64
    /// Host wall-clock time taken just before the snapshot, to the nanosecond. Anything in the
    /// project whose status-change time (ctime) is not earlier than this changed during the session.
    public var startSeconds: Int64
    public var startNanoseconds: Int64
    public var state: State
    public var endedAt: Date?
    public var undoneAt: Date?
    /// Name (inside the session folder) of the tree that `undo` replaced, if any.
    public var replacedTree: String?
    /// Absent: the snapshot holds the whole project.
    public var scope: Scope?
    /// With `scope` `gitFolders`: folders that could not be read when the snapshot was taken,
    /// so git folders inside them are not in it (at most `SessionStore.unsearchedLimit` are
    /// named; `unsearchedCount` is how many there were).
    public var unsearched: [String]?
    public var unsearchedCount: Int?
    /// Paths (relative to the project) left out of the snapshot (`session exclusions`,
    /// `session start --exclude`): the report and undo leave them alone, and undo cannot
    /// restore them. Absent: nothing was left out.
    public var excluded: [String]?

    public var startedAt: Date {
        return Date(timeIntervalSince1970: Double(startSeconds) + Double(startNanoseconds) / 1_000_000_000)
    }
}

public struct Session: Sendable {
    public let record: SessionRecord
    /// The session's folder in the store.
    public let directory: URL

    public var id: String { record.id }

    public var snapshotPath: String {
        return directory.appendingPathComponent(SessionStore.snapshotName).path
    }

    public var replacedTreePath: String? {
        return record.replacedTree.map { directory.appendingPathComponent($0).path }
    }
}

/// A session as the command line prints it: the record's fields, plus `snapshotPath` while the
/// snapshot exists, and `usage` when the session is in the last measurement (`session usage`).
/// The path is not saved in session.json, where it would go stale if the store moved.
public struct SessionOutput: Encodable, Sendable {
    public let record: SessionRecord
    public let snapshotPath: String?
    public let usage: Usage?

    /// What the last measurement found for this session.
    public struct Usage: Encodable, Sendable {
        /// Allocated bytes of its trees, shared or not.
        public let bytes: Int64
        /// What discarding it alone frees.
        public let ownBytes: Int64
        public let measuredAt: Date
    }

    public init(_ session: Session, usage measured: SessionUsage? = nil) {
        record = session.record
        snapshotPath = session.record.state == .discarded ? nil : session.snapshotPath
        if session.record.state != .discarded, let measured, let entry = measured.sessions.first(where: { $0.id == session.id }) {
            usage = Usage(bytes: entry.bytes, ownBytes: entry.ownBytes, measuredAt: measured.measuredAt)
        } else {
            usage = nil
        }
    }

    enum Keys: String, CodingKey {
        case snapshotPath, usage
    }

    public func encode(to encoder: Encoder) throws {
        try record.encode(to: encoder)
        var container = encoder.container(keyedBy: Keys.self)
        try container.encodeIfPresent(snapshotPath, forKey: .snapshotPath)
        try container.encodeIfPresent(usage, forKey: .usage)
    }
}
