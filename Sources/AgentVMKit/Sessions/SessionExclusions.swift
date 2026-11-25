// Sources/AgentVMKit/Sessions/SessionExclusions.swift
//
// What each project's sessions leave out of their snapshots, kept in the store, not in the
// project (a project gains no file of agent-vm's):
//
//   Sessions/exclusions.json   {"formatVersion": 1, "projects": {"<canonical project path>":
//                               {"paths": [".build", "web/node_modules"], "changedAt": ...}}}
//
// Paths are relative to the project, sorted, none inside another. Refused: absolute paths, "."
// and "..", the project itself, and `.git` or anything in a git folder, which is what undo
// protects most. A path need not exist: build output may not have been built yet.
//
// A file that cannot be read, or that a newer agent-vm wrote, is never overwritten: every
// change is refused until it is removed, and nothing is left out of a snapshot meanwhile (a
// full snapshot costs disk, a missing folder costs work).

import Foundation

public struct SessionExclusions: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var paths: [String]
        public var changedAt: Date
    }

    static let fileName = "exclusions.json"
    static let currentFormatVersion = 1
    /// The most paths one project can leave out.
    public static let maximumPaths = 256
    /// The longest relative path, in bytes.
    static let maximumPathBytes = 1024

    public var formatVersion = SessionExclusions.currentFormatVersion
    public var projects: [String: Entry] = [:]

    /// A project's saved paths, sorted; empty when it has none.
    public func paths(for project: String) -> [String] {
        return projects[project]?.paths ?? []
    }

    /// `path` as it is saved: relative, without "./", repeated or trailing slashes. Throws
    /// `invalidExclusion` for what can never be left out.
    public static func normalized(_ path: String) throws -> String {
        // Unicode scalars, not characters: "/" followed by a combining mark is still absolute.
        guard path.unicodeScalars.first != "/" else {
            throw AgentVMError.invalidExclusion(path, reason: "give it relative to the project, as `session scan` lists it")
        }
        var relative = path
        while relative.unicodeScalars.starts(with: "./".unicodeScalars) {
            relative = String(relative.unicodeScalars.dropFirst(2))
        }
        let components = RelativePath.components(relative)
        guard !components.isEmpty, components != ["."] else {
            throw AgentVMError.invalidExclusion(path, reason: "it is the project itself")
        }
        guard !components.contains(where: { $0 == "." || $0 == ".." }) else {
            throw AgentVMError.invalidExclusion(path, reason: "use a path without . or .. components")
        }
        guard !components.contains(where: FileSystem.isGitName) else {
            throw AgentVMError.invalidExclusion(path, reason: "a git folder is what undo protects most")
        }
        let joined = components.joined(separator: "/")
        guard joined.utf8.count <= maximumPathBytes, !joined.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            throw AgentVMError.invalidExclusion(path, reason: "it is too long or holds control characters")
        }
        return joined
    }

    /// `paths` sorted, without duplicates or paths inside another of them.
    static func reduced(_ paths: [String]) -> [String] {
        let sorted = Set(paths).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var kept: [String] = []
        for path in sorted where !kept.contains(where: { RelativePath.isWithin(path, $0) }) {
            kept.append(path)
        }
        return kept
    }
}

extension SessionStore {
    var exclusionsURL: URL {
        return sessionsDirectory.appendingPathComponent(SessionExclusions.fileName)
    }

    /// Every project's saved exclusions; none when the file is absent. Throws
    /// `unreadableExclusions` when it cannot be read or is of a newer format.
    public func exclusions() throws -> SessionExclusions {
        let url = exclusionsURL
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return SessionExclusions()
        } catch {
            var reason = error.localizedDescription
            while reason.hasSuffix(".") {
                reason.removeLast()
            }
            throw AgentVMError.unreadableExclusions(path: url.path, reason: reason)
        }
        // The format first: a newer one may not decode as this one, and says why.
        struct Format: Decodable {
            var formatVersion: Int
        }
        if let format = try? Self.decoder.decode(Format.self, from: data), format.formatVersion > SessionExclusions.currentFormatVersion {
            throw AgentVMError.unreadableExclusions(path: url.path, reason: "a newer agent-vm wrote it (format \(format.formatVersion))")
        }
        let saved: SessionExclusions
        do {
            saved = try Self.decoder.decode(SessionExclusions.self, from: data)
        } catch {
            throw AgentVMError.unreadableExclusions(path: url.path, reason: "it is not a list of exclusions")
        }
        // A file edited by hand is held to what `session exclusions` accepts: a path a session
        // start must never leave out (a git folder, "..") makes the whole file unusable.
        for (project, entry) in saved.projects {
            for path in entry.paths where (try? SessionExclusions.normalized(path)) != path {
                throw AgentVMError.unreadableExclusions(path: url.path, reason: "\(project) has a path that cannot be left out: \(path)")
            }
        }
        return saved
    }

    /// Changes `project`'s saved paths (`project` canonical, as `validatedProject` gives it):
    /// `change` gets the current list and returns the new one, which is normalized, reduced
    /// and saved under the store's lock. An empty list removes the project. Returns the saved
    /// list.
    @discardableResult
    public func changeExclusions(for project: String, now: Date = Date(), _ change: ([String]) throws -> [String]) throws -> [String] {
        return try withLock {
            var all = try exclusions()
            let new = SessionExclusions.reduced(try change(all.paths(for: project)).map(SessionExclusions.normalized))
            guard new.count <= SessionExclusions.maximumPaths else {
                throw AgentVMError.invalidExclusion(new[SessionExclusions.maximumPaths], reason: "a project can leave out at most \(SessionExclusions.maximumPaths) paths")
            }
            guard new != all.paths(for: project) else {
                return new
            }
            all.formatVersion = SessionExclusions.currentFormatVersion
            all.projects[project] = new.isEmpty ? nil : SessionExclusions.Entry(paths: new, changedAt: now)
            let url = exclusionsURL
            do {
                if all.projects.isEmpty {
                    do {
                        try FileManager.default.removeItem(at: url)
                    } catch CocoaError.fileNoSuchFile {
                    }
                } else {
                    try Self.encoder.encode(all).write(to: url, options: .atomic)
                }
            } catch {
                throw AgentVMError.system(operation: "write \(url.path)", code: FileSystem.posixCode(error))
            }
            return new
        }
    }
}
