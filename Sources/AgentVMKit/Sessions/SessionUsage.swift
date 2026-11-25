// Sources/AgentVMKit/Sessions/SessionUsage.swift
//
// What sessions cost on disk, and what discarding some of them frees. A snapshot is an APFS
// clone of the project: it costs nothing until the project's copy changes or goes, and then
// the old blocks stay with the snapshot, often with several snapshots at once. So a figure per
// session misleads: three sessions taken from the same state each hold nothing of their own
// and, together, everything the project has since deleted.
//
// The measurement is a holder table: for each set of sessions, the bytes held by exactly those
// sessions and not by the project. Discarding a set S frees the sum of the entries whose
// sessions are all in S, so any selection is a sum, without measuring again; and a discard
// keeps the table right by taking the session out of every entry.
//
// The APFS private size (ATTR_CMNEXT_PRIVATESIZE) cannot give these figures: it counts only
// bytes "not trapped inside a clone or snapshot", and a local Time Machine snapshot (hourly,
// kept a day) traps every block older than it, so it reads 0 for nearly every file (measured
// 2026-11-25). It is used only as proof that a file shares nothing (private == allocated).
// Clone ids and the files' physical extents do not see snapshots, so the table is built from
// them: it says what is freed once the local snapshots are gone.
//
// Which files can share a block with a session's file: in practice those at the same relative
// path in the project and in the other sessions of the project, since each snapshot clones the
// project's file at that path. A clone made under another path (a rename, a copy the user made
// with `cp -c`) is not seen, and makes a figure too high.
//
// The result is kept in Sessions/usage.json with the time it was measured; `status` reads it
// and measures nothing.

import Darwin
import Foundation

public struct SessionUsage: Codable, Equatable, Sendable {
    public static let currentFormatVersion = 1
    static let cacheName = "usage.json"

    /// One session as measured.
    public struct Entry: Codable, Equatable, Sendable {
        public var id: String
        public var project: String
        public var state: SessionRecord.State
        /// Allocated bytes of the session's trees, shared or not (what `du` counts).
        public var bytes: Int64
        /// What discarding this session alone frees: its holder table entry.
        public var ownBytes: Int64
    }

    /// Bytes held by exactly these sessions (ids sorted) and by nothing else that was seen.
    public struct Held: Codable, Equatable, Sendable {
        public var sessions: [String]
        public var bytes: Int64
    }

    /// A project's sessions, and what discarding all that can be discarded frees.
    public struct Project: Codable, Equatable, Sendable {
        public var project: String
        /// The ended and undone sessions, which can be discarded.
        public var sessions: [String]
        /// How many active sessions the project has; they hold blocks and cannot be discarded.
        public var active: Int
        /// What discarding all of `sessions` frees.
        public var freedBytes: Int64
    }

    public struct Totals: Codable, Equatable, Sendable {
        public var sessions: Int
        public var bytes: Int64
        /// What discarding every ended and undone session frees.
        public var freedIfAllDiscardedBytes: Int64
    }

    public var formatVersion: Int
    public var measuredAt: Date
    public var sessions: [Entry]
    public var held: [Held]
    public var projects: [Project]
    public var totals: Totals
    /// What was left out or could not be measured, for a person.
    public var notes: [String]

    init(measuredAt: Date, sessions: [Entry], held: [Held], notes: [String]) {
        formatVersion = Self.currentFormatVersion
        self.measuredAt = measuredAt
        self.sessions = sessions
        self.held = held
        self.notes = notes
        projects = []
        totals = Totals(sessions: 0, bytes: 0, freedIfAllDiscardedBytes: 0)
        summarize()
    }

    // MARK: - Figures from the table

    /// What discarding the sessions `ids` frees.
    public func freedBytes(discarding ids: Set<String>) -> Int64 {
        return held.reduce(0) { total, entry in
            entry.sessions.allSatisfy(ids.contains) ? total + entry.bytes : total
        }
    }

    /// The table after `ids` were discarded: their entries and their part in every holder set
    /// go; an entry no session holds any more was freed and goes too.
    public func dropping(_ ids: Set<String>) -> SessionUsage {
        var usage = self
        usage.sessions.removeAll { ids.contains($0.id) }
        var merged: [[String]: Int64] = [:]
        for entry in held {
            let rest = entry.sessions.filter { !ids.contains($0) }
            if !rest.isEmpty {
                merged[rest, default: 0] += entry.bytes
            }
        }
        usage.held = Self.sortedHeld(merged)
        usage.summarize()
        return usage
    }

    /// Recomputes `ownBytes`, `projects` and `totals` from `sessions` and `held`.
    mutating func summarize() {
        let discardable = Set(sessions.filter { $0.state != .active }.map(\.id))
        for index in sessions.indices {
            sessions[index].ownBytes = held.first { $0.sessions == [sessions[index].id] }?.bytes ?? 0
        }
        var byProject: [String: [Entry]] = [:]
        for entry in sessions {
            byProject[entry.project, default: []].append(entry)
        }
        projects = byProject.map { project, entries in
            let ids = entries.filter { $0.state != .active }.map(\.id)
            return Project(project: project, sessions: ids, active: entries.count - ids.count, freedBytes: freedBytes(discarding: Set(ids)))
        }.sorted { ($0.freedBytes, $1.project) > ($1.freedBytes, $0.project) }
        totals = Totals(sessions: sessions.count, bytes: sessions.reduce(0) { $0 + $1.bytes },
                        freedIfAllDiscardedBytes: freedBytes(discarding: discardable))
    }

    static func sortedHeld(_ table: [[String]: Int64]) -> [Held] {
        return table.map { Held(sessions: $0.key, bytes: $0.value) }
            .sorted { ($0.bytes, $1.sessions.joined(separator: ",")) > ($1.bytes, $0.sessions.joined(separator: ",")) }
    }

    // MARK: - Measuring

    /// Measures every session of `store` that is not discarded. `progress` is called now and
    /// then with the number of files examined so far; what it throws stops the measurement.
    public static func measure(_ store: SessionStore, now: Date = Date(), progress: ((Int) throws -> Void)? = nil) throws -> SessionUsage {
        let (all, problems) = try store.listWithProblems()
        var notes = problems.map { "a session record could not be read, so its session is not counted: \($0)" }
        let sessions = all.filter { $0.record.state != .discarded }
        let blockSize = Self.blockSize(store.sessionsDirectory.path)
        // An offloaded (iCloud) file must not be downloaded to be measured: opening one fails
        // instead, and it is counted as unmapped.
        let previousPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer {
            if previousPolicy >= 0 {
                _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previousPolicy)
            }
        }
        var storeInfo = stat()
        let storeDevice = stat(store.sessionsDirectory.path, &storeInfo) == 0 ? storeInfo.st_dev : nil
        var counter = Counter(progress: progress)

        var entries: [Entry] = []
        var trees: [String: [Tree]] = [:]
        var unreadable = 0
        for session in sessions {
            var bytes: Int64 = 0
            var mine: [Tree] = []
            for root in treeRoots(of: session) {
                var walk = Walk()
                try walk.run(root, counter: &counter)
                unreadable += walk.unreadable
                bytes += walk.files.values.reduce(0) { $0 + $1.allocated }
                mine.append(Tree(session: session.id, root: root, files: walk.files))
            }
            entries.append(Entry(id: session.id, project: session.record.project, state: session.record.state, bytes: bytes, ownBytes: 0))
            trees[session.record.project, default: []] += mine
        }
        if unreadable > 0 {
            notes.append("\(unreadable) folder\(unreadable == 1 ? "" : "s") in snapshots could not be read; the files in \(unreadable == 1 ? "it are" : "them are") not counted")
        }

        var table: [[String]: Int64] = [:]
        var unmapped = 0
        for (project, projectTrees) in trees.sorted(by: { $0.key < $1.key }) {
            // A project now on another volume (a mount in its place) shares no block with the
            // snapshots, and its clone ids are another volume's: its files count as absent.
            var projectInfo = stat()
            let projectStatus = stat(project, &projectInfo)
            let onVolume = projectStatus != 0 || storeDevice == nil || projectInfo.st_dev == storeDevice
            if !onVolume {
                notes.append("\(project) is now on another volume, so nothing in it is counted as sharing with its sessions")
            }
            var holders = Holders(project: project, trees: projectTrees, blockSize: blockSize, projectOnVolume: onVolume)
            try holders.run(into: &table, counter: &counter)
            unmapped += holders.unmapped
        }
        if unmapped > 0 {
            notes.append("\(unmapped) file\(unmapped == 1 ? "" : "s") could not be mapped and \(unmapped == 1 ? "is" : "are") counted as shared with the project, so the figures may be low")
        }
        // Whole seconds: the kept JSON has no more, and a kept table must read back equal.
        let measuredAt = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        return SessionUsage(measuredAt: measuredAt, sessions: entries, held: sortedHeld(table), notes: notes)
    }

    /// The folders of a session that hold files: its snapshot and every tree an undo replaced
    /// (all `replaced-*`, as discard deletes them).
    static func treeRoots(of session: Session) -> [String] {
        var roots: [String] = []
        if FileSystem.exists(session.snapshotPath) {
            roots.append(session.snapshotPath)
        }
        let children = (try? FileManager.default.contentsOfDirectory(atPath: session.directory.path)) ?? []
        for name in children.sorted() where name.hasPrefix(SessionStore.replacedPrefix) && !name.contains("/") {
            roots.append(session.directory.appendingPathComponent(name).path)
        }
        return roots
    }

    static func blockSize(_ path: String) -> Int64 {
        var info = statfs()
        guard statfs(path, &info) == 0, info.f_bsize > 0 else {
            return 4096
        }
        return Int64(info.f_bsize)
    }

    // MARK: - The cache

    static func cacheURL(_ store: SessionStore) -> URL {
        return store.sessionsDirectory.appendingPathComponent(cacheName)
    }

    /// Sessions at a glance, for `status`: how many there are in each state, from the records,
    /// and the figures of the last measurement with the states of now (a session that ended
    /// since counts as one that can be discarded). Nothing is measured.
    public struct Summary: Encodable, Equatable, Sendable {
        public var active = 0
        public var ended = 0
        public var undone = 0
        public var discarded = 0
        /// Sessions not discarded that the last measurement does not have (started since).
        public var unmeasured = 0
        /// Absent when nothing was ever measured, with the two figures below.
        public var measuredAt: Date?
        /// Allocated bytes of the measured sessions' trees (what `du` counts).
        public var bytes: Int64?
        /// After how many days ended and undone sessions are discarded on their own (0: never;
        /// `store sessions --discard-after`).
        public var discardAfterDays = 0
        /// What discarding every ended and undone measured session frees.
        public var freedIfAllDiscardedBytes: Int64?
    }

    public static func summary(of sessions: [Session], usage: SessionUsage?) -> Summary {
        var summary = Summary()
        var states: [String: SessionRecord.State] = [:]
        for session in sessions {
            states[session.id] = session.record.state
            switch session.record.state {
            case .active: summary.active += 1
            case .ended: summary.ended += 1
            case .undone: summary.undone += 1
            case .discarded: summary.discarded += 1
            }
        }
        guard var usage else {
            summary.unmeasured = sessions.count - summary.discarded
            return summary
        }
        // Sessions gone or discarded since leave the table; the others take their state of now.
        let gone = Set(usage.sessions.map(\.id).filter { states[$0] == nil || states[$0] == .discarded })
        usage = usage.dropping(gone)
        for index in usage.sessions.indices {
            usage.sessions[index].state = states[usage.sessions[index].id] ?? usage.sessions[index].state
        }
        usage.summarize()
        let measured = Set(usage.sessions.map(\.id))
        summary.unmeasured = sessions.filter { $0.record.state != .discarded && !measured.contains($0.id) }.count
        summary.measuredAt = usage.measuredAt
        summary.bytes = usage.totals.bytes
        summary.freedIfAllDiscardedBytes = usage.totals.freedIfAllDiscardedBytes
        return summary
    }

    /// The last measurement, or nil when there is none or it cannot be read.
    public static func cached(_ store: SessionStore) -> SessionUsage? {
        guard let data = try? Data(contentsOf: cacheURL(store)),
              let usage = try? SessionStore.decoder.decode(SessionUsage.self, from: data),
              usage.formatVersion <= currentFormatVersion else {
            return nil
        }
        return usage
    }

    /// Measures, and keeps the result for `status` and later selections. A session discarded
    /// while it measured is taken out before the result is kept.
    public static func measureAndKeep(_ store: SessionStore, progress: ((Int) throws -> Void)? = nil) throws -> SessionUsage {
        let usage = try measure(store, progress: progress)
        return try store.withLock {
            // States as they are now: a session that ended or was undone meanwhile.
            let now = try store.list()
            let states = Dictionary(now.map { ($0.id, $0.record.state) }, uniquingKeysWith: { first, _ in first })
            var usage = usage
            for index in usage.sessions.indices {
                usage.sessions[index].state = states[usage.sessions[index].id] ?? usage.sessions[index].state
            }
            usage.summarize()
            let measured = Set(usage.sessions.map(\.id))
            let discarded = Set(now.filter { $0.record.state == .discarded }.map(\.id))
            let current = usage.dropping(measured.intersection(discarded))
            try current.write(store)
            return current
        }
    }

    /// After `ids` were discarded, with the store's lock held: the kept table without them.
    /// Best effort: a table that cannot be updated is removed rather than left wrong.
    static func forget(_ ids: Set<String>, in store: SessionStore) {
        guard let usage = cached(store), usage.sessions.contains(where: { ids.contains($0.id) }) else {
            return
        }
        if (try? usage.dropping(ids).write(store)) == nil {
            try? FileManager.default.removeItem(at: cacheURL(store))
        }
    }

    /// After an undo, with the store's lock held: the project got the snapshot's files back and
    /// the session a replaced tree, so the kept table may be wrong both ways. It is removed;
    /// `status` then says the sessions are not measured, and `session usage` measures again.
    static func invalidate(in store: SessionStore) {
        try? FileManager.default.removeItem(at: cacheURL(store))
    }

    func write(_ store: SessionStore) throws {
        let url = Self.cacheURL(store)
        do {
            try SessionStore.encoder.encode(self).write(to: url, options: .atomic)
        } catch {
            throw AgentVMError.system(operation: "write \(url.path)", code: FileSystem.posixCode(error))
        }
    }
}

// MARK: - Walking a tree

extension SessionUsage {
    /// A regular file as the walk saw it.
    struct FileInfo: Equatable {
        var allocated: Int64
        /// Bytes no clone or snapshot shares; nil when the volume does not say.
        var privateSize: Int64?
        var cloneID: UInt64?

        /// Certainly shares no block with any other file.
        var isWhollyPrivate: Bool { privateSize == allocated }
    }

    struct Tree {
        let session: String
        let root: String
        let files: [String: FileInfo]
    }

    /// Calls `progress` every 4,096 files.
    struct Counter {
        let progress: ((Int) throws -> Void)?
        var count = 0

        mutating func add() throws {
            count += 1
            if let progress, count % 4096 == 0 {
                try progress(count)
            }
        }
    }

    /// The regular files under a folder, by relative path, with one getattrlistbulk call per
    /// batch of entries: about 1 s per 100,000 files (measured). Symbolic links are neither
    /// followed nor counted; folders that cannot be opened are counted in `unreadable`.
    struct Walk {
        var files: [String: FileInfo] = [:]
        var unreadable = 0

        mutating func run(_ root: String, counter: inout Counter) throws {
            var pending = [""]
            var buffer = [UInt8](repeating: 0, count: 128 * 1024)
            while let relative = pending.popLast() {
                let folder = relative.isEmpty ? root : root + "/" + relative
                let descriptor = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard descriptor >= 0 else {
                    unreadable += 1
                    continue
                }
                defer { close(descriptor) }
                var request = SessionUsage.request(name: true)
                while true {
                    let count = buffer.withUnsafeMutableBytes { raw in
                        getattrlistbulk(descriptor, &request, raw.baseAddress!, raw.count, UInt64(FSOPT_ATTR_CMN_EXTENDED | FSOPT_PACK_INVAL_ATTRS))
                    }
                    guard count > 0 else {
                        if count < 0 {
                            unreadable += 1
                        }
                        break
                    }
                    var offset = 0
                    for _ in 0..<count {
                        let (length, name, type, info) = buffer.withUnsafeBytes { SessionUsage.parse($0, at: offset, named: true) }
                        offset += length
                        guard let name, !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
                            continue
                        }
                        let path = relative.isEmpty ? name : relative + "/" + name
                        if type == VDIR.rawValue {
                            pending.append(path)
                        } else if type == VREG.rawValue, let info {
                            files[path] = info
                            try counter.add()
                        }
                    }
                }
            }
        }
    }

    /// The attributes asked for: type, allocated size, private size and clone id, and with
    /// `name` the entry's name (getattrlistbulk).
    static func request(name: Bool) -> attrlist {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_OBJTYPE)
        if name {
            request.commonattr |= attrgroup_t(ATTR_CMN_NAME)
        }
        request.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE)
        // With FSOPT_ATTR_CMN_EXTENDED, forkattr holds extended common attributes.
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) | attrgroup_t(ATTR_CMNEXT_CLONEID)
        return request
    }

    /// One reply of `request`, packed with FSOPT_PACK_INVAL_ATTRS so every field has its place:
    /// the length, the returned set, the name (when asked), the type, the allocated size, the
    /// private size, the clone id. Fields are 4-byte aligned, so 8-byte ones are read unaligned.
    /// The FileInfo is nil unless the entry is a regular file whose allocated size was returned.
    static func parse(_ raw: UnsafeRawBufferPointer, at offset: Int, named: Bool) -> (length: Int, name: String?, type: UInt32, info: FileInfo?) {
        let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        var field = offset + 4
        let returned = raw.loadUnaligned(fromByteOffset: field, as: attribute_set_t.self)
        field += MemoryLayout<attribute_set_t>.size
        var name: String?
        if named {
            let reference = raw.loadUnaligned(fromByteOffset: field, as: attrreference_t.self)
            let start = field + Int(reference.attr_dataoffset)
            // attr_length counts the terminating NUL.
            let end = start + max(Int(reference.attr_length) - 1, 0)
            if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0, start >= offset, end <= offset + length, end <= raw.count {
                name = String(decoding: UnsafeRawBufferPointer(rebasing: raw[start..<end]), as: UTF8.self)
            }
            field += MemoryLayout<attrreference_t>.size
        }
        let type = raw.loadUnaligned(fromByteOffset: field, as: UInt32.self)
        field += 4
        guard type == VREG.rawValue, returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 else {
            return (length, name, type, nil)
        }
        let allocated = raw.loadUnaligned(fromByteOffset: field, as: Int64.self)
        let privateSize = raw.loadUnaligned(fromByteOffset: field + 8, as: Int64.self)
        let clone = raw.loadUnaligned(fromByteOffset: field + 16, as: UInt64.self)
        let info = FileInfo(allocated: allocated,
                            privateSize: returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0 ? privateSize : nil,
                            cloneID: returned.forkattr & attrgroup_t(ATTR_CMNEXT_CLONEID) != 0 ? clone : nil)
        return (length, name, type, info)
    }

    /// The project's file at a path: its attributes, or nil when nothing regular is there.
    /// `unreadable` when something is there that could not be examined (no permission, a
    /// symbolic link in the path): the caller then cannot tell what it shares. No symbolic link
    /// is followed anywhere in the path: the project's folders are the agent's to change.
    static func projectFileInfo(_ path: String) -> (info: FileInfo?, unreadable: Bool) {
        var request = request(name: false)
        var reply = [UInt8](repeating: 0, count: 128)
        let status = reply.withUnsafeMutableBytes { raw in
            getattrlist(path, &request, raw.baseAddress, raw.count, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW_ANY | FSOPT_PACK_INVAL_ATTRS))
        }
        guard status == 0 else {
            return (nil, errno != ENOENT && errno != ENOTDIR)
        }
        return (reply.withUnsafeBytes { parse($0, at: 0, named: false).info }, false)
    }

    /// The physical extents of a regular file, or nil when it cannot be opened as one. Opened
    /// without following any symbolic link and without blocking (a FIFO put in its place).
    static func extents(_ path: String) -> [(start: Int64, length: Int64)]? {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else {
            return nil
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return nil
        }
        return DiskUsage.physicalExtents(descriptor: descriptor)
    }
}

// MARK: - The holder table of one project

extension SessionUsage {
    struct Holders {
        let project: String
        let trees: [Tree]
        let blockSize: Int64
        /// False when the project is now on another volume: its files then count as absent.
        let projectOnVolume: Bool
        /// Files whose extents could not be had: their bytes count as the project's.
        var unmapped = 0

        /// Adds this project's entries to `table`.
        mutating func run(into table: inout [[String]: Int64], counter: inout Counter) throws {
            var paths = Set<String>()
            for tree in trees {
                paths.formUnion(tree.files.keys)
            }
            for path in paths.sorted() {
                try counter.add()
                try add(path, into: &table)
            }
        }

        /// A group of files with one clone id (or one file without a clone id): the same blocks.
        struct Group {
            var holders: Set<String>
            let file: String
            let info: FileInfo
        }

        mutating func add(_ path: String, into table: inout [[String]: Int64]) throws {
            func credit(_ holders: Set<String>, _ bytes: Int64) {
                if bytes > 0 && !holders.isEmpty {
                    table[holders.sorted(), default: 0] += bytes
                }
            }
            // 1. A file wholly its own is its session's alone.
            var clones: [UInt64: Group] = [:]
            var loose: [Group] = []
            for tree in trees {
                guard let info = tree.files[path] else {
                    continue
                }
                if info.isWhollyPrivate {
                    credit([tree.session], info.allocated)
                } else if let clone = info.cloneID {
                    if clones[clone] == nil {
                        clones[clone] = Group(holders: [tree.session], file: tree.root + "/" + path, info: info)
                    } else {
                        clones[clone]!.holders.insert(tree.session)
                    }
                } else {
                    loose.append(Group(holders: [tree.session], file: tree.root + "/" + path, info: info))
                }
            }
            if clones.isEmpty && loose.isEmpty {
                return
            }
            // 2. A group with the project's clone id is the project's: nothing to free.
            let projectFile = project + "/" + path
            var current: FileInfo?
            if projectOnVolume {
                let found = SessionUsage.projectFileInfo(projectFile)
                // A file that is there but cannot be read may hold any of it: count none.
                if found.unreadable {
                    unmapped += 1
                    return
                }
                current = found.info
            }
            if let clone = current?.cloneID {
                clones[clone] = nil
            }
            // A project file wholly its own shares nothing.
            if current?.isWhollyPrivate == true {
                current = nil
            }
            let groups = clones.keys.sorted().map { clones[$0]! } + loose
            if groups.isEmpty {
                return
            }
            // 3. One group, and nothing that may share with it: all of it is the group's.
            //    Files of one block each with different clone ids cannot share part of a
            //    block: a write to a clone gives it a new block and a new clone id. So each
            //    group is its own.
            let candidates = groups.map(\.info.allocated) + (current.map { [$0.allocated] } ?? [])
            let oneBlockEach = loose.isEmpty && (current == nil || current?.cloneID != nil) && candidates.allSatisfy { $0 <= blockSize }
            if (groups.count == 1 && current == nil) || oneBlockEach {
                for group in groups {
                    credit(group.holders, group.info.allocated)
                }
                return
            }
            // 4. Sweep the extents: each piece goes to the groups covering it, unless the
            //    project covers it. One file unmapped and the others would seem to hold alone
            //    what they share with it: then none of the path counts, as for the project.
            let mapped = groups.map { SessionUsage.extents($0.file) }
            let missing = mapped.filter { $0 == nil }.count
            if missing > 0 {
                unmapped += missing
                return
            }
            var events: [(position: Int64, delta: Int, owner: Int)] = []
            for (index, extents) in mapped.enumerated() {
                for range in SessionUsage.blocks(extents!, size: blockSize) {
                    events.append((range.start, 1, index))
                    events.append((range.end, -1, index))
                }
            }
            if current != nil {
                if let extents = SessionUsage.extents(projectFile) {
                    for range in SessionUsage.blocks(extents, size: blockSize) {
                        events.append((range.start, 1, -1))
                        events.append((range.end, -1, -1))
                    }
                } else {
                    // Unmapped, the project may hold all of it: count none of it as freeable.
                    unmapped += 1
                    return
                }
            }
            events.sort { ($0.position, $0.delta) < ($1.position, $1.delta) }
            var covering: [Int: Int] = [:]
            var last: Int64 = 0
            for event in events {
                if event.position > last && !covering.isEmpty && covering[-1] == nil {
                    var holders = Set<String>()
                    for owner in covering.keys {
                        holders.formUnion(groups[owner].holders)
                    }
                    credit(holders, event.position - last)
                }
                last = event.position
                covering[event.owner, default: 0] += event.delta
                if covering[event.owner] == 0 {
                    covering[event.owner] = nil
                }
            }
        }
    }

    /// Extents as whole blocks, sorted and merged: a file of 4,001 bytes holds one block of
    /// 4,096. Data not yet given blocks (a negative start) is left out: it is no one's yet.
    static func blocks(_ extents: [(start: Int64, length: Int64)], size: Int64) -> [(start: Int64, end: Int64)] {
        var result: [(start: Int64, end: Int64)] = []
        for extent in extents.sorted(by: { $0.start < $1.start }) where extent.length > 0 && extent.start >= 0 {
            let start = extent.start / size * size
            let end = (extent.start + extent.length + size - 1) / size * size
            if let last = result.last, start <= last.end {
                result[result.count - 1].end = max(last.end, end)
            } else {
                result.append((start, end))
            }
        }
        return result
    }
}
