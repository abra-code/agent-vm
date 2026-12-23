// Sources/AgentVMKit/Sessions/SessionScan.swift
//
// What a project holds that a session's snapshot could leave out: `session scan`. A snapshot
// clones the whole project, build output included, and build output is what changes and goes
// most, so it is what makes old snapshots hold the most. The scan names the folders that look
// like build output, with their size and why, and suggests the ones that are plainly rebuildable;
// it also names large folders git ignores and very large folders of any kind, which it never
// suggests: they may hold work that exists nowhere else, which a snapshot is there to protect.
//
// Build output by name (`.build`, `node_modules`, ...) is suggested only with a second signal:
// the manifest that makes it beside it (Package.swift for .build, Cargo.toml for target, ...),
// or a .gitignore that ignores it. `__pycache__` and `DerivedData` need none.
//
// The project's .gitignore files are read here, the common subset of their patterns (names,
// a leading or trailing "/", "*", "?", "[...]"); git is never run: a project an agent worked
// on may set core.fsmonitor or other configuration that runs a program for every git command.

import Darwin
import Foundation

public struct SessionScan: Codable, Equatable, Sendable {
    public struct Candidate: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            /// A folder named as build output is.
            case build
            /// A folder git ignores, of `SessionScan.ignoredBytes` or more.
            case ignored
            /// Any other folder of `SessionScan.largeBytes` or more.
            case large
        }

        /// Relative to the project.
        public var path: String
        /// Allocated bytes of the files in it (what it can cost a snapshot, once the project's
        /// copy changes or goes).
        public var bytes: Int64
        public var files: Int
        public var kind: Kind
        /// Why it is listed, for a person: "named as build output", "Package.swift beside it",
        /// "ignored by .gitignore".
        public var reasons: [String]
        /// Plainly rebuildable: checked by default where exclusions are chosen.
        public var suggested: Bool
        /// The listed candidate this one is inside (a large folder can hold build output), so
        /// sizes are not added twice; absent for one inside no other.
        public var inside: String?
        /// Left out of the project's snapshots already (`session exclusions`), itself or a
        /// folder holding it.
        public var excluded = false
    }

    public var project: String
    public var candidates: [Candidate]
    public var notes: [String]
    /// The project's saved exclusions, as `mark(excluded:)` was given them.
    public var excluded: [String] = []

    /// Marks the candidates the saved exclusions `paths` already leave out.
    public mutating func mark(excluded paths: [String]) {
        excluded = paths
        for index in candidates.indices {
            candidates[index].excluded = paths.contains { RelativePath.isWithin(candidates[index].path, $0) }
        }
    }

    /// Build output's names, and the files beside it that say it is (a name ending in "/" is a
    /// folder, one starting with "*" a suffix).
    static let buildNames: [String: [String]] = [
        ".build": ["Package.swift"],
        ".swiftpm": ["Package.swift"],
        "build": ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts", "CMakeLists.txt", "*.xcodeproj/", "*.xcworkspace/", "package.json"],
        "DerivedData": [],
        "node_modules": ["package.json"],
        "target": ["Cargo.toml", "pom.xml"],
        "dist": ["package.json", "pyproject.toml", "setup.py"],
        "out": [],
        ".gradle": ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"],
        "__pycache__": [],
        ".venv": ["pyproject.toml", "setup.py", "requirements.txt"],
        "Pods": ["Podfile"],
    ]
    /// Suggested by their name alone.
    static let alwaysRebuildable: Set<String> = ["__pycache__", "DerivedData"]
    /// Folders git ignores are listed from this size on.
    public static let ignoredBytes: Int64 = 1_000_000_000
    /// Any folder is listed from this size on.
    public static let largeBytes: Int64 = 5_000_000_000
    /// How deep build output is looked for.
    static let maximumDepth = 6
    /// Folders git ignores, and large ones, are looked for this deep.
    static let sizedDepth = 2

    /// Scans `project` (a canonical folder path, as `SessionStore.validatedProject` gives it).
    public static func scan(_ project: String, ignoredBytes: Int64 = SessionScan.ignoredBytes, largeBytes: Int64 = SessionScan.largeBytes) -> SessionScan {
        var scanner = Scanner(project: project, ignoredBytes: ignoredBytes, largeBytes: largeBytes)
        scanner.run()
        var candidates = scanner.candidates
        for index in candidates.indices {
            let path = candidates[index].path
            candidates[index].inside = candidates.map(\.path).filter { path.hasPrefix($0 + "/") }.max { $0.count < $1.count }
        }
        return SessionScan(project: project, candidates: candidates.sorted { ($0.bytes, $1.path) > ($1.bytes, $0.path) },
                           notes: scanner.notes)
    }
}

extension SessionScan {
    /// One .gitignore's patterns, as the folder it is in sees them.
    struct IgnoreFile {
        /// Relative path of its folder ("" for the project).
        let folder: String
        let patterns: [String]
        /// The negated patterns, without their "!". Not weighed against the others in git's
        /// order: a folder one of them matches is taken as not ignored, which can only make
        /// fewer things ignored.
        var negations: [String] = []

        /// Reads the .gitignore of `folder` (relative), if there is one: its patterns, without
        /// comments and blank lines, and its negations apart.
        static func read(project: String, folder: String) -> IgnoreFile? {
            let path = (folder.isEmpty ? project : project + "/" + folder) + "/.gitignore"
            guard let text = text(path, below: maximumBytes) else {
                return nil
            }
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            // Each folder looked at is matched against every line, so a file of half a million
            // one-letter lines made a scan of twenty folders take seconds, and of a large
            // project hours. Past the limit the file is left out, as one too large is.
            guard lines.count <= maximumLines else {
                return nil
            }
            let patterns = lines.filter { !$0.hasPrefix("!") }
            let negations = lines.filter { $0.hasPrefix("!") }.map { String($0.dropFirst()) }
            return lines.isEmpty ? nil : IgnoreFile(folder: folder, patterns: patterns, negations: negations)
        }

        /// A .gitignore of this size or more is not read.
        static let maximumBytes = 1 << 20
        /// A .gitignore with more patterns and negations than this is not used.
        static let maximumLines = 4096

        /// The text of the regular file at `path`, when it is UTF-8 of fewer than `limit` bytes.
        /// The project's files are the agent's to change while this runs, so nothing is checked
        /// by name first: the file is opened without following a symbolic link anywhere in the
        /// path and without waiting (a FIFO put in its place), is checked once open, and no more
        /// than `limit` bytes are read from it, whatever size it reported.
        static func text(_ path: String, below limit: Int) -> String? {
            let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard descriptor >= 0 else {
                return nil
            }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size < Int64(limit) else {
                return nil
            }
            var bytes = [UInt8](repeating: 0, count: limit)
            var count = 0
            while count < limit {
                let got = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress! + count, limit - count) }
                if got < 0 && errno == EINTR {
                    continue
                }
                guard got >= 0 else {
                    return nil
                }
                if got == 0 {
                    break
                }
                count += got
            }
            // Full to the limit: the file grew after its size was read.
            guard count < limit else {
                return nil
            }
            return String(bytes: bytes[0..<count], encoding: .utf8)
        }

        /// Whether it ignores the folder at `path` (relative to the project, below `folder`),
        /// leaving its negations aside.
        func ignores(_ path: String) -> Bool {
            return matches(patterns, path)
        }

        /// Whether one of its negations matches the folder at `path`.
        func reincludes(_ path: String) -> Bool {
            return matches(negations, path)
        }

        private func matches(_ patterns: [String], _ path: String) -> Bool {
            let relative = folder.isEmpty ? path : String(path.dropFirst(folder.count + 1))
            let name = (relative as NSString).lastPathComponent
            for raw in patterns {
                var pattern = raw
                if pattern.hasSuffix("/") {
                    pattern.removeLast()
                }
                if pattern.hasPrefix("**/") {
                    pattern.removeFirst(3)
                }
                // Before "/**" goes: "x/**" is anchored as "/x" is.
                let anchored = pattern.hasPrefix("/") || pattern.dropLast().contains("/")
                if pattern.hasSuffix("/**") {
                    pattern.removeLast(3)
                }
                if pattern.hasPrefix("/") {
                    pattern.removeFirst()
                }
                guard !pattern.isEmpty else {
                    continue
                }
                if anchored {
                    if fnmatch(pattern, relative, FNM_PATHNAME) == 0 {
                        return true
                    }
                } else if fnmatch(pattern, name, 0) == 0 {
                    return true
                }
            }
            return false
        }
    }

    struct Scanner {
        let project: String
        var candidates: [Candidate] = []
        var notes: [String] = []
        var unreadable = 0

        let ignoredBytes: Int64
        let largeBytes: Int64

        init(project: String, ignoredBytes: Int64, largeBytes: Int64) {
            self.ignoredBytes = ignoredBytes
            self.largeBytes = largeBytes
            self.project = project
        }

        mutating func run() {
            var ignoreFiles: [IgnoreFile] = []
            if let root = IgnoreFile.read(project: project, folder: "") {
                ignoreFiles.append(root)
            }
            visit("", depth: 0, ignoreFiles: ignoreFiles)
            if unreadable > 0 {
                notes.append("\(unreadable) folder\(unreadable == 1 ? "" : "s") could not be read and \(unreadable == 1 ? "was" : "were") not looked into")
            }
        }

        /// The names in a folder that are folders (not links), sorted, all its names, and the
        /// size of the regular files in it.
        mutating func folders(in relative: String) -> (folders: [String], names: Set<String>, size: Size) {
            let path = relative.isEmpty ? project : project + "/" + relative
            guard let names = autoreleasepool(invoking: { try? FileManager.default.contentsOfDirectory(atPath: path) }) else {
                unreadable += 1
                return ([], [], Size())
            }
            var folders: [String] = []
            var size = Size()
            for name in names {
                var info = stat()
                guard lstat(path + "/" + name, &info) == 0 else {
                    continue
                }
                if info.st_mode & S_IFMT == S_IFDIR {
                    folders.append(name)
                } else if info.st_mode & S_IFMT == S_IFREG {
                    size.add(info)
                }
            }
            return (folders.sorted(), Set(names), size)
        }

        /// Lists what is in the folder at `relative` and returns its size. Each file is read
        /// once: a folder's size is the sum of what is below it, so the folders sized for being
        /// large or ignored are not walked again.
        @discardableResult
        mutating func visit(_ relative: String, depth: Int, ignoreFiles: [IgnoreFile]) -> Size {
            guard depth < SessionScan.maximumDepth else {
                return Size.of(project + "/" + relative)
            }
            let (subfolders, names, own) = folders(in: relative)
            var total = own
            var files = ignoreFiles
            if !relative.isEmpty, let own = IgnoreFile.read(project: project, folder: relative) {
                files.append(own)
            }
            for name in subfolders {
                let path = relative.isEmpty ? name : relative + "/" + name
                if name == ".git" {
                    // Never looked into, only sized for what holds it (the project's own is not).
                    if !relative.isEmpty {
                        total.add(Size.of(project + "/" + path))
                    }
                    continue
                }
                let ignored = files.contains { $0.ignores(path) } && !files.contains { $0.reincludes(path) }
                if let manifests = SessionScan.buildNames[name] {
                    var reasons = ["named as build output"]
                    let beside = manifests.first { manifest in
                        if manifest.hasPrefix("*") {
                            let folder = manifest.hasSuffix("/")
                            let suffix = String(manifest.dropFirst().dropLast(folder ? 1 : 0))
                            return (folder ? Set(subfolders) : names).contains { $0.hasSuffix(suffix) && $0.count > suffix.count }
                        }
                        return names.contains(manifest)
                    }
                    if let beside {
                        reasons.append("\(beside.hasPrefix("*") ? "a " + String(beside.dropFirst().dropLast(beside.hasSuffix("/") ? 1 : 0)) + " project" : beside) beside it")
                    }
                    if ignored {
                        reasons.append("ignored by .gitignore")
                    }
                    let suggested = SessionScan.alwaysRebuildable.contains(name) || beside != nil || ignored
                    let size = Size.of(project + "/" + path)
                    total.add(size)
                    candidates.append(Candidate(path: path, bytes: size.bytes, files: size.files, kind: .build, reasons: reasons, suggested: suggested))
                    continue
                }
                let (found, unread) = (candidates.count, unreadable)
                let size = visit(path, depth: depth + 1, ignoreFiles: files)
                total.add(size)
                guard depth < SessionScan.sizedDepth else {
                    continue
                }
                if ignored && size.bytes >= ignoredBytes {
                    // Listed as a whole: what was found in it is not.
                    candidates.removeSubrange(found...)
                    unreadable = unread
                    candidates.append(Candidate(path: path, bytes: size.bytes, files: size.files, kind: .ignored,
                                                reasons: ["ignored by .gitignore"], suggested: false))
                } else if size.bytes >= largeBytes {
                    candidates.append(Candidate(path: path, bytes: size.bytes, files: size.files, kind: .large,
                                                reasons: ["large"], suggested: false))
                }
            }
            return total
        }
    }

    /// The allocated bytes and the number of regular files under a folder; links are not
    /// followed, and what cannot be read is left out.
    struct Size {
        var bytes: Int64 = 0
        var files = 0

        mutating func add(_ info: stat) {
            bytes += Int64(info.st_blocks) * 512
            files += 1
        }

        mutating func add(_ other: Size) {
            bytes += other.bytes
            files += other.files
        }

        static func of(_ folder: String) -> Size {
            var size = Size()
            let paths = FileManager.default.enumerator(atPath: folder)
            // A pool per entry: the enumerator's objects otherwise pile up until the process
            // ends (hundreds of MB for a large tree).
            while let relative = autoreleasepool(invoking: { paths?.nextObject() as? String }) {
                var info = stat()
                guard lstat(folder + "/" + relative, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                    continue
                }
                size.add(info)
            }
            return size
        }
    }
}
