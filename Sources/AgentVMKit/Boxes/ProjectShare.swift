// Sources/AgentVMKit/Boxes/ProjectShare.swift
//
// A project folder shared into a box at the same absolute path it has on the Mac, so paths in
// build logs, error messages and editor links mean the same thing on both sides. One virtio
// file system device per folder a box can share at once (`slots(for:)`), empty at start; the
// supervisor fills one on the running machine and the guest daemon mounts it (as root). A
// macOS box has one, so a new project replaces the previous one, which fails while programs
// in the box still use it; a Linux box has several, and its projects are not kept apart.
//
// Measured on macOS 27 guests (the reasons for the details below):
// - The device uses Apple's automount tag. With any other tag the guest treats the mount as a
//   network volume: every program not run as root waits on a privacy (TCC) prompt nobody can
//   see, and system binaries are refused outright. With the automount tag the volume is
//   local, file owners map to the box user, and no prompt appears.
// - A local volume gets .fseventsd and .Trashes at its root. So the share is a synthetic,
//   read-only root holding one entry named after the project, mounted on the project's parent
//   folder: the project keeps its exact path (pwd -P is the same), and nothing is written
//   into it.
// - Large files are fast (1 GB written in 0.7 s), many small files are 6-30 times slower
//   than the guest's own disk: keep build products inside the box.

import Foundation

public enum ProjectShare {
    /// Apple's automount tag (`VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag`);
    /// see above for why.
    public static let tag = "com.apple.virtio-fs.automount"

    /// The tag of a Linux box's first device. Apple's automount tag means nothing to Linux, and
    /// a name of its own says whose device it is in the guest's mount table.
    public static let linuxTag = "agent-vm-project"

    /// The tag of the project share device in a guest of this kind (the first, for Linux).
    public static func tag(for guest: GuestKind) -> String {
        return guest == .linux ? linuxTag : tag
    }

    /// How many folders a box of this kind shares at once: one device each, and the device set
    /// is fixed when the machine starts. A macOS guest has one: only Apple's automount tag
    /// gives a local volume (see above), and a device's share cannot change while the guest
    /// has it mounted. A Linux guest has several, so sessions on different folders can share
    /// one box; nothing in the box keeps them apart (they run as the same account).
    public static func slots(for guest: GuestKind) -> Int {
        return guest == .linux ? 8 : 1
    }

    /// The tags of every project share device in a guest of this kind, in slot order:
    /// "agent-vm-project", "agent-vm-project-2", ... for Linux.
    public static func tags(for guest: GuestKind) -> [String] {
        guard guest == .linux else {
            return [tag]
        }
        return (0..<slots(for: guest)).map { $0 == 0 ? linuxTag : "\(linuxTag)-\($0 + 1)" }
    }

    /// Whether one of the two folders (canonical paths) is the other or inside it: a mount on
    /// one would cover the other, or be made inside the Mac's copy of it.
    static func overlaps(_ a: String, _ b: String) -> Bool {
        return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    /// What sharing a folder beside the shared ones takes.
    enum Room: Equatable {
        /// It is shared already, in that mode.
        case shared
        /// Take these away first (none: there is room).
        case remove([SharedProject])
        /// Programs run on this one, which is in the way.
        case blocked(by: SharedProject)
    }

    /// What sharing `project` (canonical) in mode `readOnly` beside `shared` (oldest first)
    /// takes in a box with `slots` devices. In its way: the same folder in the other mode, a
    /// folder inside it or around it, and, when every device is in use, the project shared
    /// longest ago that no program runs on. Any of those with programs on it blocks it, as
    /// does a box whose every device holds a project with programs on it.
    static func room(for project: String, readOnly: Bool, among shared: [SharedProject], slots: Int) -> Room {
        if shared.contains(where: { $0.path == project && $0.readOnly == readOnly }) {
            return .shared
        }
        var inTheWay = shared.filter { overlaps($0.path, project) }
        if shared.count - inTheWay.count >= slots,
           let oldest = shared.first(where: { $0.programs == 0 && !overlaps($0.path, project) }) {
            inTheWay.append(oldest)
        }
        if let busy = inTheWay.first(where: { $0.programs > 0 }) {
            return .blocked(by: busy)
        }
        if shared.count - inTheWay.count >= slots, let busy = shared.first {
            return .blocked(by: busy)
        }
        return .remove(inTheWay)
    }

    /// The canonical folder for `path`, or why it cannot be shared: the session rules (exists,
    /// a folder, not the disk or the home folder or a folder containing it, clear of the
    /// agent-vm store), with `checkLinks` a folder whose place on its volume can be found (the
    /// rules after it go by that place), nothing inside ~/Library or a hidden folder of the home folder
    /// (keychains, keys, application data), nothing in the folders of programs the Mac runs
    /// or holding one unless `readOnly` (`systemFolder(of:)`, `systemFolder(heldBy:)`, ~/bin,
    /// ~/Applications), never /dev or /cores, not a temporary folder itself or the folder
    /// `program` (this agent-vm) runs from unless `readOnly` (`temporaryRoot(of:)`,
    /// `programFolder(heldBy:program:)`),
    /// and, with `checkLinks`, no way there through a link a box could have made
    /// (`linkCrossed`). A relative path is taken from `currentFolder()`.
    public static func validated(_ path: String, storeRoot: URL, readOnly: Bool = false, checkLinks: Bool = true,
                                 program: URL? = Bundle.main.executableURL) throws -> String {
        let given = absolute(path)
        var walked: Walk?
        if checkLinks {
            // Where a box can write: folders that can be shared writable. A read-only share
            // gives it none, so a link in one is not the box's. Without `program`: another
            // agent-vm (the installed one) may have shared the folder this one runs from.
            let found = walk(given, isShareable: { couldBeGiven($0, storeRoot: storeRoot) })
            if case let .crossed(link, target) = found {
                // The names are the box's to choose: no terminal controls from them.
                let (link, target) = (Printable.line(link, limit: 1024), Printable.line(target, limit: 1024))
                throw AgentVMError.unsuitableProject(path: given, reason: "it goes through \(link), a link to \(target) in a folder a box can be given, so a program in a box could have made it; name \(target) itself to share it")
            }
            walked = found
        }
        let project = try SessionStore(root: storeRoot).validatedProject(given)
        // A box can swap a folder on the path with a link between the walk and realpath, so
        // realpath must have ended where the walk did (names compared as the disk does).
        if let walked {
            guard case let .resolved(folder) = walked, folder.caseInsensitiveCompare(project) == .orderedSame else {
                throw AgentVMError.unsuitableProject(path: given, reason: "its path changed while it was being checked; a program in a box may be changing it")
            }
        }
        // The share is mounted on the parent folder, which cannot be the guest's root.
        guard (project as NSString).deletingLastPathComponent != "/" else {
            throw AgentVMError.unsuitableProject(path: project, reason: "a folder directly in / cannot be shared; move it one level down")
        }
        // Several rules below go by where the folder is on its volume (`FileSystem.physicalPath`),
        // and each is skipped without that place. A folder that cannot be opened even to enter
        // it has none, so it is refused here: a rule that could not be checked has not passed.
        // Not without `checkLinks`, where nothing is shared: the walk above must still take a
        // folder a box shuts for a moment for one a box can be given (or it would follow the
        // box's link there), and a folder shut since it was shared must still be unshared.
        guard !checkLinks || FileSystem.physicalPath(project) != nil else {
            throw AgentVMError.unsuitableProject(path: project, reason: "it cannot be opened, so the sharing rules cannot be checked for it; give yourself permission to enter it (chmod u+x) or, if macOS keeps it private, allow the app you run agent-vm from to use it (System Settings, Privacy & Security), and share it again")
        }
        // By file identity, not by path (see FileSystem.identity); the home folder and the
        // folders above it are refused by the session rules already.
        let home = (try? FileSystem.canonicalPath(NSHomeDirectory())) ?? NSHomeDirectory()
        guard let homeID = FileSystem.identity(home) else {
            throw AgentVMError.unsuitableProject(path: project, reason: "your home folder cannot be examined")
        }
        var folder = project
        var first = ""
        while folder != "/" {
            if FileSystem.identity(folder) == homeID {
                if first.lowercased() == "library" || first.hasPrefix(".") {
                    throw AgentVMError.unsuitableProject(path: project, reason: "it is inside ~/\(first), which holds keys and application data; share a project folder")
                }
                if !readOnly, homeProgramFolders.contains(first.lowercased()) {
                    throw AgentVMError.unsuitableProject(path: project, reason: Self.programsReason("~/\(first)"))
                }
                break
            }
            first = (folder as NSString).lastPathComponent
            folder = (folder as NSString).deletingLastPathComponent
        }
        // The walk above goes by name. Check the same two rules by where the folder is on its
        // volume as well, as the system-folder rules below do, so no other name for a folder
        // inside ~/Library or a hidden home folder gets past them.
        if let place = FileSystem.physicalPath(project), let homePlace = FileSystem.physicalPath(home),
           SessionStore.isInside(place.lowercased(), homePlace.lowercased()) {
            let inside = String(place.dropFirst(homePlace.count + 1))
            let top = inside.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            if top.lowercased() == "library" || top.hasPrefix(".") {
                throw AgentVMError.unsuitableProject(path: project, reason: "it is inside ~/\(top), which holds keys and application data; share a project folder")
            }
            if !readOnly, homeProgramFolders.contains(top.lowercased()) {
                throw AgentVMError.unsuitableProject(path: project, reason: Self.programsReason("~/\(top)"))
            }
        }
        if let system = systemFolder(of: project, among: neverShared) {
            throw AgentVMError.unsuitableProject(path: project, reason: "it is in \(system), which is not shared even read only: \(system == "/dev" ? "it holds this Mac's devices" : "it holds crashed programs' memory")")
        }
        if !readOnly, let system = systemFolder(of: project) {
            throw AgentVMError.unsuitableProject(path: project, reason: Self.programsReason(system))
        }
        // A folder holding one of them by a name not directly in / (/System/Volumes/Data/private
        // holds /private/etc and /private/var).
        if !readOnly, let system = systemFolder(heldBy: project) {
            throw AgentVMError.unsuitableProject(path: project, reason: Self.programsReason(system, holds: true))
        }
        if !readOnly, let temporary = temporaryRoot(of: project) {
            throw AgentVMError.unsuitableProject(path: project, reason: "it is \(temporary), a temporary folder itself, where other programs keep their working files; share a folder inside it, or share it read only (--read-only)")
        }
        if !readOnly, let folder = programFolder(heldBy: project, program: program) {
            throw AgentVMError.unsuitableProject(path: project, reason: "it holds the agent-vm that is running (in \(Printable.line(folder, limit: 1024))) with the files it reads beside itself; a box that could change them could change what this Mac runs next. Share it read only (--read-only), or run an installed agent-vm, which is outside the folder")
        }
        return project
    }

    /// Gives `project` (canonical, checked by `validated` just before) to a box with `attach`,
    /// and takes it away again with `detach` unless the folder at that path is afterwards
    /// still the one that was there before; returns that folder's identity for `unchanged`.
    /// The framework opens the folder by its path, a moment after the checks or when the
    /// guest mounts it, and something that can write above the project (a box holding a
    /// folder above it) can put a link on the path in between. The folder is identified
    /// before `attach` and again after it, both times by a walk that refuses any link, and
    /// checked once more by the rules: a link still there, or another folder in the project's
    /// place, refuses the share before the box mounts anything. A link that comes and goes
    /// exactly while the framework opens the path is not seen: this narrows the time for a
    /// swap and makes most tries visible; it does not say which folder the framework opened.
    @discardableResult
    static func attachUnchanged(_ project: String, storeRoot: URL, readOnly: Bool, program: URL? = Bundle.main.executableURL,
                                attach: () throws -> Void, detach: () -> Void) throws -> [UInt64] {
        guard let before = FileSystem.folderIdentityWithoutLinks(project) else {
            throw changedWhileShared(project)
        }
        try attach()
        do {
            guard unchanged(project, since: before),
                  try validated(project, storeRoot: storeRoot, readOnly: readOnly, program: program) == project,
                  unchanged(project, since: before) else {
                throw changedWhileShared(project)
            }
        } catch {
            detach()
            throw error
        }
        return before
    }

    /// Whether `project` still names the folder `attachUnchanged` identified, with no link on
    /// the way to it.
    static func unchanged(_ project: String, since identity: [UInt64]) -> Bool {
        FileSystem.folderIdentityWithoutLinks(project) == identity
    }

    static func changedWhileShared(_ project: String) -> AgentVMError {
        .unsuitableProject(path: project, reason: "its path changed while it was being shared; a program in a box may be changing it")
    }

    /// `project` (canonical) as the error names it when it is a temporary folder itself:
    /// /private/tmp, or a per-user root in /private/var/folders (the folder of a user's
    /// temporary items, caches or other per-user data, and the two folders above it). Other
    /// programs keep their working files there; a folder inside one is a project like any
    /// other. By both names of the folder, as for `systemFolder(of:)`.
    static func temporaryRoot(of project: String) -> String? {
        var names = [project]
        if let place = FileSystem.physicalPath(project) {
            names.append(place)
        }
        for name in names {
            let plain = withoutVolumePrefixes(name.lowercased())
            if plain == "/private/tmp" {
                return "/private/tmp"
            }
            let users = "/private/var/folders/"
            if plain.hasPrefix(users), plain.dropFirst(users.count).split(separator: "/").count <= 3 {
                return project
            }
        }
        return nil
    }

    /// The folder `program` runs from, when `project` (canonical) is that folder or holds it:
    /// the program itself, and the recipes, packs.json and agents.json it reads from the
    /// folder beside it, would be the box's to change. The folder of the file counts, and
    /// that of every link on the way to it from the name the program was started by (a box
    /// could replace a link as well as the file). Compared as files, whatever names lead
    /// there; the name may hold ".." (a start as ../checkout/agent-vm), so it is resolved as
    /// the kernel does. An installed agent-vm is in a hidden folder of the home folder, which is not
    /// shared anyway; this is for one run from the folder it was built in.
    static func programFolder(heldBy project: String, program: URL?) -> String? {
        guard let program, let projectID = FileSystem.identity(project) else {
            return nil
        }
        var folders: [String] = []
        let found = walk(program.path, isShareable: {
            folders.append($0)
            return false
        })
        // A program whose file is gone (a build replacing it) is known by its name alone.
        var file = program.standardizedFileURL.path
        if case let .resolved(path) = found {
            file = path
        }
        folders.append((file as NSString).deletingLastPathComponent)
        return folders.first { SessionStore.isAtOrAbove(projectID, $0) }
    }

    /// Why a folder of programs is not shared writable, and what to do instead; `holds`: the
    /// folder asked for holds it rather than being in it.
    static func programsReason(_ folder: String, holds: Bool = false) -> String {
        return "it \(holds ? "holds" : "is in") \(folder), which holds programs and settings this Mac uses; a box that could change them could change what the Mac runs. Share it read only (--read-only), or share a project folder"
    }

    /// Folders of the home folder that hold programs the Mac runs, in lowercase: shared read
    /// only, as the system's are.
    static let homeProgramFolders: Set<String> = ["bin", "applications"]

    /// Never shared, not even read only: the Mac's devices, and crashed programs' memory.
    static let neverShared = ["/dev", "/cores"]

    /// The Mac's own folders: programs it runs (Homebrew's in /opt/homebrew and /usr/local
    /// too, Nix's in /nix), its settings, applications. A box given one writable could replace
    /// a program the Mac runs later, so they are shared read only or not at all; read only,
    /// a box can run the Mac's tools without installing them. Compared in lowercase, as the
    /// default volume does not tell case apart; named as the Mac spells them.
    static let systemFolders = ["/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/opt", "/nix", "/cores", "/dev",
                                "/private/etc", "/private/var"]
    /// Inside a system folder, but each user's temporary folders: scratch work is done there.
    static let systemExceptions = ["/private/var/folders"]

    /// The folder of `folders` (the system folders unless told) that `project` (canonical) is or is inside, as the error names it; nil for
    /// any other folder. By both names the folder has (realpath's and its path on its volume,
    /// `FileSystem.physicalPath`), each without the prefixes that lead to the same place
    /// (/System/Volumes/Data, /.nofollow), so neither /System/Volumes/Data/opt/homebrew nor
    /// /.nofollow/usr/local gets past it.
    static func systemFolder(of project: String, among folders: [String] = systemFolders) -> String? {
        var names = [project]
        if let place = FileSystem.physicalPath(project) {
            names.append(place)
        }
        for name in names {
            let plain = withoutVolumePrefixes(name.lowercased())
            if systemExceptions.contains(where: { plain.hasPrefix($0 + "/") }) {
                continue
            }
            if let folder = folders.first(where: { plain == $0.lowercased() || plain.hasPrefix($0.lowercased() + "/") }) {
                return folder
            }
        }
        return nil
    }

    /// The system folder inside `project` (canonical), by both of its names as for
    /// `systemFolder(of:)`; nil when it holds none.
    static func systemFolder(heldBy project: String) -> String? {
        var names = [project]
        if let place = FileSystem.physicalPath(project) {
            names.append(place)
        }
        for name in names {
            let plain = withoutVolumePrefixes(name.lowercased())
            if let folder = systemFolders.first(where: { $0.lowercased().hasPrefix(plain + "/") }) {
                return folder
            }
        }
        return nil
    }

    /// `path` (lowercase) without the leading names that lead to the same folders as the path
    /// after them: the data volume's (/system/volumes/data) and /.nofollow, in any order.
    static func withoutVolumePrefixes(_ path: String) -> String {
        var plain = path
        var changed = true
        while changed {
            changed = false
            for prefix in ["/system/volumes/data", "/.nofollow"] where plain.hasPrefix(prefix + "/") {
                plain = String(plain.dropFirst(prefix.count))
                changed = true
            }
        }
        return plain
    }

    /// The folder this process runs in, by the name the shell gave it when that is the same
    /// folder ($PWD): after `cd project/link`, getcwd names the link's target, and only $PWD
    /// still shows the link for `linkCrossed` to check.
    public static func currentFolder(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let physical = FileManager.default.currentDirectoryPath
        if let pwd = environment["PWD"], pwd.hasPrefix("/"), let named = FileSystem.identity(pwd), named == FileSystem.identity(physical) {
            return pwd
        }
        return physical
    }

    /// `path` with ~ expanded and, when relative, taken from `currentFolder()`. An empty path
    /// stays empty, so it is refused as missing rather than taken for the current folder.
    static func absolute(_ path: String) -> String {
        guard !path.isEmpty else {
            return path
        }
        let expanded = (path as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? expanded : (currentFolder() as NSString).appendingPathComponent(expanded)
    }

    /// The first link on the way to `path` (absolute) that sits in a folder `isShareable`
    /// accepts, with where it leads; nil when there is none. A box can write only in folders
    /// that can be shared, so a link anywhere else (/tmp and /var in /, a link in the home
    /// folder itself) was not made by one; a link in a project may have been, and following
    /// it would give a box whatever folder it chose. Resolved one name at a time as the
    /// kernel does, links inside a link's target included; a name that does not exist ends
    /// the walk (the session rules then say so).
    static func linkCrossed(_ path: String, isShareable: (String) -> Bool) -> (link: String, target: String)? {
        if case let .crossed(link, target) = walk(path, isShareable: isShareable) {
            return (link, target)
        }
        return nil
    }

    /// How the walk to a path ends (`walk`).
    enum Walk: Equatable {
        /// Through `link`, in a folder a box can be given, which leads to `target`.
        case crossed(link: String, target: String)
        /// At this folder, through no link a box could have made: the path as the kernel
        /// resolves it, with the names as given (realpath gives them as they are on the disk).
        case resolved(String)
        /// At a name that does not exist or a link that cannot be followed.
        case unresolved
    }

    /// Whether a box could have been given `folder`, the folder the walk found a link in (a
    /// path through no link at the moment the walk looked). "No" only when a sharing rule
    /// refused that very folder. A program in a box can change what is at a path between the
    /// walk's look and this one, so every other outcome counts as "yes" and the link is not
    /// followed:
    /// - the folder could not be looked at (gone, shut from above, no longer a folder): no
    ///   rule was asked;
    /// - a rule refused another folder than the one named (the name now leads through a link
    ///   to a folder that cannot be shared): the answer is about where the link leads;
    /// - a folder on the path was moved, replaced or shut while the rules looked (the rules
    ///   look the folder up by its path several times, and a link put in its place for one of
    ///   those looks gives them another folder under the same name).
    /// `rules`: the sharing rules, `validated` unless a test puts something in their place.
    static func couldBeGiven(_ folder: String, storeRoot: URL, rules: ((String) throws -> String)? = nil) -> Bool {
        let rules = rules ?? { try validated($0, storeRoot: storeRoot, checkLinks: false, program: nil) }
        // Something else may touch a folder on the path at the same moment (a file made in the
        // home folder changes it): look again a few times before taking it for a box's doing.
        for _ in 0..<3 {
            guard let before = foldersOnPath(folder) else {
                return true
            }
            do {
                _ = try rules(folder)
                return true
            } catch let AgentVMError.unsuitableProject(refused, reason) {
                if SessionStore.lookupFailureReasons.contains(reason) {
                    return true
                }
                // The rules name the folder as realpath gives it. The walk's name for it has
                // no link in it, so the two differ at most by case and by the prefixes that
                // lead to the same place.
                guard withoutVolumePrefixes(refused.lowercased()) == withoutVolumePrefixes(folder.lowercased()) else {
                    return true
                }
            } catch {
                return true
            }
            if foldersOnPath(folder) == before {
                return false
            }
        }
        return true
    }

    /// Every folder from / down to `folder`, as `lstat` finds it: its volume, its number there
    /// and when it last changed. Two equal answers mean none of them was renamed, replaced or
    /// given other permissions in between, so the path named the same folders all that time:
    /// each of those changes sets the change time, which nothing can set back (measured on
    /// APFS: a rename away and back, an exchange of two names, chmod). nil when one of them is
    /// not a folder (a link, a file, nothing) or is on a volume that is not APFS, where the
    /// change time is too coarse or not kept to tell.
    static func foldersOnPath(_ folder: String) -> [[Int64]]? {
        var found: [[Int64]] = []
        var path = "/"
        for name in [""] + folder.split(separator: "/").map(String.init) {
            path = (path as NSString).appendingPathComponent(name)
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                return nil
            }
            var volume = statfs()
            guard statfs(path, &volume) == 0 else {
                return nil
            }
            let kind = withUnsafeBytes(of: &volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard kind == "apfs" else {
                return nil
            }
            found.append([Int64(info.st_dev), Int64(bitPattern: info.st_ino), Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)])
        }
        return found
    }

    /// The walk `linkCrossed` makes, and where it ends.
    static func walk(_ path: String, isShareable: (String) -> Bool) -> Walk {
        var pending = path.split(separator: "/").map(String.init)
        var resolved = "/"
        var hops = 0
        while !pending.isEmpty {
            let name = pending.removeFirst()
            if name == "." {
                continue
            }
            if name == ".." {
                resolved = (resolved as NSString).deletingLastPathComponent
                continue
            }
            let candidate = (resolved as NSString).appendingPathComponent(name)
            var info = stat()
            guard lstat(candidate, &info) == 0 else {
                return .unresolved
            }
            guard (info.st_mode & S_IFMT) == S_IFLNK else {
                resolved = candidate
                continue
            }
            hops += 1
            guard hops <= 40, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) else {
                // A loop, or a link that cannot be read: realpath fails on it too.
                return .unresolved
            }
            if isShareable(resolved) {
                let leads = (try? FileSystem.canonicalPath(candidate)) ?? (target.hasPrefix("/") ? target : (resolved as NSString).appendingPathComponent(target))
                return .crossed(link: candidate, target: leads)
            }
            pending = target.split(separator: "/").map(String.init) + pending
            if target.hasPrefix("/") {
                resolved = "/"
            }
        }
        return .resolved(resolved)
    }

    /// What the guest runs, as root, to mount the share for the project at `path`: the
    /// synthetic root goes on the project's parent, so the project has its own path.
    static func mountRequests(_ path: String) -> [GuestRequest] {
        let parent = (path as NSString).deletingLastPathComponent
        return [
            GuestRequest(op: .exec, argv: ["/bin/mkdir", "-p", parent], cwd: "/", user: "root"),
            GuestRequest(op: .exec, argv: ["/sbin/mount_virtiofs", tag, parent], cwd: "/", user: "root"),
        ]
    }

    /// What the guest runs, as root, after creating the parent: prints the first thing in it
    /// that is not a folder. The mount would hide it (the box's /tmp, a home folder, ...);
    /// folders alone are left over from earlier mounts.
    static func parentContentsRequest(_ path: String) -> GuestRequest {
        let parent = (path as NSString).deletingLastPathComponent
        return GuestRequest(op: .exec, argv: ["/usr/bin/find", parent, "-mindepth", "1", "!", "-type", "d", "-print", "-quit"], cwd: "/", user: "root")
    }

    // MARK: - Linux
    //
    // A Linux guest mounts the folder itself at its own path: there is no privacy system that
    // treats the mount as a network volume, and nothing writes into a volume's root, so the
    // synthetic root and the mount on the parent are not needed.
    //
    // Measured on Debian 13 guests: Apple's virtiofs reports every file as owned by whoever
    // asks, and remembers the answer for about a second. So nothing here looks at the mounted
    // folder as root: after root's look the box user would see root's files for a second, and
    // git would refuse the repository ("dubious ownership"). The mount itself does not
    // disturb it. git is told, besides, that the project is a safe place (`safeDirectoryRequest`),
    // for when a person runs something as root in the project and git as the user right after.

    /// What the guest runs, as root, to mount the share for the project at `path`: for Linux,
    /// on the path itself, from the device tagged `tag` (one of `tags(for:)`).
    static func mountRequests(_ path: String, guest: GuestKind, readOnly: Bool, tag: String = linuxTag) -> [GuestRequest] {
        guard guest == .linux else {
            return mountRequests(path)
        }
        // nosuid and nodev: a file on the Mac must not become a way to root in the box.
        let options = "nosuid,nodev" + (readOnly ? ",ro" : "")
        return [
            GuestRequest(op: .exec, argv: ["/usr/bin/mkdir", "-p", path], cwd: "/", user: "root"),
            GuestRequest(op: .exec, argv: ["/usr/bin/mount", "-t", "virtiofs", "-o", options, tag, path], cwd: "/", user: "root"),
        ]
    }

    /// What the guest runs, as root, before the mount: prints the first thing the share would
    /// hide. For Linux that is anything but a folder in the path itself: folders alone are
    /// what earlier mounts left (a project inside this one that was shared before).
    static func hiddenContentsRequest(_ path: String, guest: GuestKind) -> GuestRequest {
        guard guest == .linux else {
            return parentContentsRequest(path)
        }
        return GuestRequest(op: .exec, argv: ["/usr/bin/find", path, "-mindepth", "1", "!", "-type", "d", "-print", "-quit"], cwd: "/", user: "root")
    }

    /// The folder the share hides in a guest of this kind, for messages.
    static func mountPoint(_ path: String, guest: GuestKind) -> String {
        return guest == .linux ? path : (path as NSString).deletingLastPathComponent
    }

    /// What the guest runs, as root, to unmount the share for the project at `path`.
    static func unmountRequest(_ path: String, guest: GuestKind) -> GuestRequest {
        guard guest == .linux else {
            return unmountRequest(path)
        }
        // umount alone, with no look at the folder first. What it says when nothing is mounted
        // there, or the folder is gone, counts as done: a lost mount must not block every
        // later share. Its words are looked for after the path, which may hold the same words
        // (a folder named "not mounted", busy, must not count as done). The path is an
        // argument, never text of the script.
        let script = #"out=$(LC_ALL=C /usr/bin/umount "$1" 2>&1) && exit 0; case "${out#*"$1"}" in *"not mounted"*|*"no mount point specified"*) exit 0;; esac; /usr/bin/printf '%s\n' "$out" >&2; exit 1"#
        return GuestRequest(op: .exec, argv: ["/bin/sh", "-c", script, "sh", path], cwd: "/", user: "root")
    }

    /// The file of agent-vm's own that a Linux image's git reads (see LinuxSetup).
    static let linuxGitConfig = "/etc/agent-vm/gitconfig"

    /// What a Linux guest runs, as root, whenever the shared projects change: git is told that
    /// each project, and every repository under it (a submodule, a workspace of several), is a
    /// safe place, and no other. With no paths, the file is emptied.
    static func safeDirectoryRequest(_ paths: [String]) -> GuestRequest {
        var script = "/usr/bin/mkdir -p /etc/agent-vm && /usr/bin/git config --file \(linuxGitConfig) --unset-all safe.directory; "
        if paths.isEmpty {
            script += "exit 0"
        } else {
            // The paths are arguments, never text of the script.
            script += #"for p in "$@"; do /usr/bin/git config --file \#(linuxGitConfig) --add safe.directory "$p" && /usr/bin/git config --file \#(linuxGitConfig) --add safe.directory "$p/*" || exit 1; done"#
        }
        return GuestRequest(op: .exec, argv: ["/bin/sh", "-c", script, "sh"] + paths, cwd: "/", user: "root")
    }

    /// What the guest runs, as root, after an unmount that was refused because the folder is in
    /// use, when the folder is taken away regardless. Its result is not waited on for anything:
    /// the Mac stops sharing either way.
    ///
    /// In a Linux guest the programs that hold the folder are ended first (those whose working
    /// folder, root, program file or an open file is in it), then it is unmounted, lazily if
    /// that still fails. Ending them is not for the Mac's sake: a virtiofs mount that lives on
    /// in a program is the one the next share of this box would get, and it answers every call
    /// with an I/O error once the Mac stopped sharing (measured: the next exec could not enter
    /// the project). A macOS guest unmounts by force.
    static func forcedUnmountRequest(_ path: String, guest: GuestKind) -> GuestRequest {
        guard guest == .linux else {
            return GuestRequest(op: .exec, argv: ["/sbin/umount", "-f", (path as NSString).deletingLastPathComponent], cwd: "/", user: "root")
        }
        let script = #"for p in /proc/[0-9]*; do hit=; for l in "$p/cwd" "$p/root" "$p/exe" "$p"/fd/*; do t=$(/usr/bin/readlink "$l" 2>/dev/null) || continue; case "$t" in "$1"|"$1"/*) hit=1; break;; esac; done; [ -n "$hit" ] && kill -9 "${p#/proc/}" 2>/dev/null; done; /usr/bin/sleep 0.3; /usr/bin/umount "$1" 2>/dev/null || /usr/bin/umount -l "$1""#
        return GuestRequest(op: .exec, argv: ["/bin/sh", "-c", script, "sh", path], cwd: "/", user: "root")
    }

    /// What the guest runs, as root, to unmount the share for the project at `path`. Succeeds
    /// when nothing is mounted there any more (the guest unmounted it, or a failed share never
    /// mounted it), so a lost mount cannot block every later share.
    static func unmountRequest(_ path: String) -> GuestRequest {
        let script = #"[ -d "$1" ] || exit 0; a=$(/usr/bin/stat -f %d "$1") && b=$(/usr/bin/stat -f %d "$1/..") || exit 1; [ "$a" = "$b" ] && exit 0; exec /sbin/umount "$1""#
        return GuestRequest(op: .exec, argv: ["/bin/sh", "-c", script, "sh", (path as NSString).deletingLastPathComponent], cwd: "/", user: "root")
    }
}
