// Sources/agent-vm/ImageCommand.swift
//
// `agent-vm image ...`: golden images, the installed and set-up macOS guests that boxes will
// be cloned from.

import AgentVMKit
import ArgumentParser
import Foundation

struct ImageCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image",
        abstract: "Build and manage golden macOS images.",
        discussion: """
            An image is macOS installed from a restore image (.ipsw) and set up with no clicks: \
            macOS 27's guest provisioning creates an administrator account, logs it in \
            automatically and turns on Remote Login. agent-vm then installs its guest daemon \
            (agent-vm-guest, found next to agent-vm), checks it over vsock, turns Remote Login \
            off again and shuts the guest down. Starting virtual machines needs the binaries \
            built by Scripts/build.sh (see `agent-vm doctor`).
            """,
        subcommands: [Create.self, List.self, Info.self, Rename.self, Delete.self, Setup.self, View.self, Update.self, Rebuild.self, UpdateGuest.self, FetchIPSW.self]
    )

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Build an image: install macOS from a restore image, build Linux from a cloud image, or start from another image.",
            discussion: """
                With --ipsw, macOS is installed and set up with no clicks (about 6 minutes). With \
                --linux, the distribution's own cloud image is downloaded (0.2 GB, kept in the \
                store's Cache/linux and checked against the distribution's checksum list every \
                time) and set up (about a minute). With \
                --from, a ready image (macOS or Linux) is cloned and the recipes applied to the \
                clone (minutes, or seconds for Linux). A recipe the base has already runs again and takes its place in the list. With no recipe the clone is a copy of the \
                image with nothing added: an image of its own to set up by hand (image setup, \
                image view), to give other processors, memory or a larger disk, or to try \
                something on, with the original left as it is. A copy is started once all the \
                same, to check that it runs and to give it its name. A recipe says which system it is for, and \
                one for the other system is refused before anything is built. \
                Several --recipe options put several tool sets into one image, in the order \
                given; --input and --set go to every recipe that declares the name. SIGINT or SIGTERM stops the build at \
                the next safe point, shuts the guest down and marks the image failed (canceled); \
                agent-vm then exits with 128 + the signal.
                """)

        @Argument(help: "Name of the new image (letters, digits, \".\", \"_\", \"-\"; case is kept).")
        var name: String

        @Option(name: .long, help: ArgumentHelp("The macOS restore image (.ipsw) to install: a path, the file name of one `image fetch-ipsw` downloaded (see `image fetch-ipsw --list`), or latest for the newest of those. A bare name is looked for in the current directory first.", valueName: "path|name|latest"))
        var ipsw: String?

        @Option(name: .long, help: ArgumentHelp("The Linux system to build an image of: \(LinuxBase.known.map(\.id).joined(separator: ", ")) (a distribution alone, as in debian or ubuntu, means its newest).", valueName: "release"))
        var linux: String?

        @Option(name: .customLong("cloud-image"), help: ArgumentHelp("With --linux: a cloud image file of your own (.tar.xz, .img, .qcow2 or .raw) in place of the download. It is trusted because you give it, and its SHA-512 is recorded.", valueName: "path"))
        var cloudImage: String?

        @Option(name: .customLong("page-size"), help: ArgumentHelp("With --linux: the size of the kernel's memory pages, 4k or 16k, of those the system packages a kernel for (Debian: 4k, 16k; Ubuntu: 4k). Default: 16k, the Mac's own page size, where there is one.", valueName: "size"))
        var pageSize: String?

        @Option(name: .long, help: "A ready image to start from instead of a restore image or a cloud image; the new image runs the system its base runs. Without --recipe: a copy of it with nothing added.")
        var from: String?

        @Option(name: .long, help: "Virtual CPUs (default \(ImageBuildOptions.defaultCPUCount), or the base image's).")
        var cpus: Int?

        @Option(name: .customLong("memory-gb"), help: "Memory in GB (default \(ImageBuildOptions.defaultMemoryBytes >> 30), \(LinuxImageBuildOptions.defaultMemoryBytes >> 30) for Linux, or the base image's).")
        var memoryGB: Int?

        @Option(name: .customLong("disk-gb"), help: "Disk size in GB (default \(ImageBuildOptions.defaultDiskBytes >> 30), \(LinuxImageBuildOptions.defaultDiskBytes >> 30) for Linux; a sparse file that takes only what the guest writes). With --from: a larger disk than the base's (default: the base's).")
        var diskGB: Int?

        @Option(name: .long, help: "Account name created in the guest (default agent). Not with --from.")
        var user: String?

        @Option(name: .customLong("guest-daemon"), help: "The agent-vm-guest executable to install (default: the one next to agent-vm). Not with --from.")
        var guestDaemon: String?

        @Flag(name: .customLong("command-line-tools"), inversion: .prefixedNo,
              help: "Install Xcode's Command Line Tools (clang, swift, git, python3; about 530 MB, needs the internet); for Linux, the compiler and make (build-essential). Default: yes for --ipsw and --linux, or what the recipe says; with --from, installed if the base lacks them, and for macOS otherwise updated when Apple offers a newer package.")
        var commandLineTools: Bool?

        @Option(name: .long, help: "A JSON recipe of steps to run in the image (see Docs/image-recipes.md); repeatable, applied in the order given.")
        var recipe: [String] = []

        @Option(name: .customLong("input"), help: ArgumentHelp("A file a recipe asks for, streamed into the image while it is built (repeatable).", valueName: "name=path"))
        var inputs: [String] = []

        @Option(name: .customLong("set"), help: ArgumentHelp("A value for a recipe's parameter (repeatable).", valueName: "name=value"))
        var settings: [String] = []

        @OptionGroup var options: StoreOptions

        func validate() throws {
            guard [ipsw, linux, from].compactMap({ $0 }).count == 1 else {
                throw ValidationError("give one of --ipsw (install macOS), --linux (a Linux cloud image) or --from (start from a ready image)")
            }
            guard cloudImage == nil || linux != nil else {
                throw ValidationError("--cloud-image is a Linux cloud image: give --linux <release> with it")
            }
            guard pageSize == nil || linux != nil else {
                throw ValidationError("--page-size chooses the kernel of a new Linux image: give --linux <release> with it (an image made with --from has its base's kernel; `image update --system --page-size` changes it)")
            }
            if let pageSize, LinuxPageSize.bytes(pageSize) == nil {
                throw ValidationError("--page-size takes 4k or 16k")
            }
            if recipe.isEmpty && !(inputs.isEmpty && settings.isEmpty) {
                throw ValidationError("--input and --set give values to a recipe's inputs and parameters; add --recipe")
            }
            for pair in inputs + settings where !pair.contains("=") || pair.hasPrefix("=") {
                throw ValidationError("\(pair): give name=value")
            }
            if from != nil {
                guard user == nil, guestDaemon == nil else {
                    throw ValidationError("--user and --guest-daemon come from the base image with --from")
                }
            }
            for (value, limit, option) in [(cpus, 256, "--cpus"), (memoryGB, 4096, "--memory-gb"), (diskGB, 65536, "--disk-gb")] {
                if let value, !(1...limit).contains(value) {
                    throw ValidationError("\(option) must be between 1 and \(limit)")
                }
            }
        }

        @MainActor
        func run() async throws {
            let json = options.json
            // Checked before anything is built: a bad recipe fails in a second, not after install.
            let recipes = try ImageRecipe.binding(
                try recipe.map { try ImageRecipe.load(from: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) },
                inputs: try Self.pairs(inputs, option: "--input"), parameters: try Self.pairs(settings, option: "--set"))
            // With --json, progress goes to stderr as JSON lines, so stdout holds only the record.
            let builder = ImageBuilder(store: options.imageStore, events: Events.handler(json: json))
            // SIGINT or SIGTERM stops the build at the next safe point, with the guest shut down.
            let signals = BuildCancellation.watchingSignals()
            defer { signals.stop() }
            builder.cancellation = signals.cancellation
            let image: GoldenImage
            do {
                image = try await build(builder, recipes: recipes)
            } catch let AgentVMError.canceled(signal) {
                ImageCommand.reportCanceled(name, signal: signal, store: options.imageStore, json: json)
                throw ExitCode(128 + signal)
            }
            if json {
                try Output.json(image.record)
                return
            }
            print("Image \(image.name) is ready: \(image.directory.path)")
            // A --recipe left off by mistake no longer stops the command: say what was made.
            if let from, recipes.isEmpty, commandLineTools != true {
                print("  a copy of image \(from) with nothing added")
            }
        }

        @MainActor
        private func build(_ builder: ImageBuilder, recipes: [ImageRecipe]) async throws -> GoldenImage {
            // The Command Line Tools: what the command line says, else yes when a recipe asks
            // for them, no when the recipes that say anything say no.
            let asked = recipes.compactMap(\.commandLineTools)
            let recipesWantTools: Bool? = asked.isEmpty ? nil : asked.contains(true)
            let image: GoldenImage
            if let linux {
                image = try await builder.buildLinux(LinuxImageBuildOptions(
                    name: name,
                    base: try LinuxBase.named(linux),
                    cloudImage: cloudImage,
                    cpuCount: cpus ?? LinuxImageBuildOptions.defaultCPUCount,
                    memoryBytes: memoryGB.map { UInt64($0) << 30 } ?? LinuxImageBuildOptions.defaultMemoryBytes,
                    diskBytes: diskGB.map { UInt64($0) << 30 } ?? LinuxImageBuildOptions.defaultDiskBytes,
                    userName: user ?? "agent",
                    guestDaemon: try guestDaemonURL(for: .linux),
                    commandLineTools: commandLineTools ?? recipesWantTools ?? true,
                    recipes: recipes,
                    pageBytes: pageSize.flatMap(LinuxPageSize.bytes)))
            } else if let from {
                // The new image runs what its base runs, and gets that guest's daemon. (A base
                // that is not there is refused by the build, in its own words.)
                let guest = (try? options.imageStore.image(named: from))?.record.effectiveGuest ?? .macOS
                image = try await builder.derive(ImageDeriveOptions(
                    name: name,
                    base: from,
                    recipes: recipes,
                    commandLineTools: commandLineTools ?? recipesWantTools ?? false,
                    cpuCount: cpus,
                    memoryBytes: memoryGB.map { UInt64($0) << 30 },
                    diskBytes: diskGB.map { UInt64($0) << 30 },
                    guestDaemon: try ImageCommand.localGuestDaemon(for: guest)))
            } else {
                // Before the downloaded restore images are read, for a build that is refused.
                try builder.checkNoOpenBox()
                image = try await builder.build(ImageBuildOptions(
                    name: name,
                    restoreImage: try await RestoreImageCache(root: SessionStore.defaultRoot()).resolve(ipsw ?? ""),
                    cpuCount: cpus ?? ImageBuildOptions.defaultCPUCount,
                    memoryBytes: memoryGB.map { UInt64($0) << 30 } ?? ImageBuildOptions.defaultMemoryBytes,
                    diskBytes: diskGB.map { UInt64($0) << 30 } ?? ImageBuildOptions.defaultDiskBytes,
                    userName: user ?? "agent",
                    askpassProgram: try AskpassEntry.executablePath(),
                    guestDaemon: try guestDaemonURL(),
                    commandLineTools: commandLineTools ?? recipesWantTools ?? true,
                    recipes: recipes))
            }
            return image
        }

        /// "name=value" pairs as a map; a name given twice is refused.
        static func pairs(_ list: [String], option: String) throws -> [String: String] {
            var result: [String: String] = [:]
            for pair in list {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(parts[0])
                guard result[name] == nil else {
                    throw ValidationError("\(option) \(name) is given twice")
                }
                result[name] = parts.count > 1 ? String(parts[1]) : ""
            }
            return result
        }

        private func guestDaemonURL(for kind: GuestKind = .macOS) throws -> URL {
            if let guestDaemon {
                return URL(fileURLWithPath: (guestDaemon as NSString).expandingTildeInPath)
            }
            return try ImageCommand.localGuestDaemon(for: kind)
        }
    }

    /// Says what a cancel left behind: the image failed (to delete), or unchanged.
    static func reportCanceled(_ name: String, signal: Int32, store: ImageStore, json: Bool) {
        let cause = AgentVMError.canceled(signal: signal).description
        let text: String
        if let image = try? store.image(named: name), image.record.state == .ready {
            text = "Image \(name) is unchanged: \(cause)"
        } else if (try? store.image(named: name)) != nil {
            text = "Image \(name) is marked failed (\(BuildCancellation.failure)): \(cause); delete it with `agent-vm image delete \(name)`"
        } else {
            text = "Image \(name) was not created: \(cause)"
        }
        if json {
            Events.emit(ProgressEvent(.notice, text, image: name), json: true)
        } else {
            Stderr.write((text + "\n"))
        }
    }

    /// The guest daemon built with this agent-vm, next to it: agent-vm-guest for a macOS guest,
    /// linux/agent-vm-guest for a Linux one.
    static func localGuestDaemon(for kind: GuestKind = .macOS) throws -> URL {
        let name = kind == .linux ? "linux/agent-vm-guest" : "agent-vm-guest"
        return URL(fileURLWithPath: try AskpassEntry.executablePath()).deletingLastPathComponent().appendingPathComponent(name)
    }

    struct Setup: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "setup",
            abstract: "Do an image's one-time steps in its own interface: Full Disk Access for the guest daemon.",
            discussion: """
                Boots the image with its screen in an interactive window on this Mac. System \
                Settings opens on Full Disk Access, and Finder shows agent-vm-guest: drag it into \
                the list, turn it on, and press Type Password when macOS asks for the \
                administrator password. The window notices the grant. Do any other one-time steps \
                the image needs, then close the window: the image shuts down, and boxes made from \
                it afterwards inherit what was done. Without Full Disk Access, a program in a box \
                that opens the account's Desktop, Documents or Downloads waits on a prompt that \
                nobody sees. Needs a login session on this Mac (not SSH).
                """)

        @Argument(help: "The image to set up.")
        var name: String

        @OptionGroup var options: StoreOptions

        /// `agent-vm image setup ...` and `image view ...` run AppKit's loop from main, for
        /// the window.
        static func shouldRunAppKit(_ arguments: [String]) -> Bool {
            let command = Array(arguments.dropFirst().prefix(2))
            return (command == ["image", "setup"] || command == ["image", "view"]) && BoxSupervisor.canShowWindows
        }

        @MainActor
        func run() async throws {
            let json = options.json
            let builder = ImageBuilder(store: options.imageStore, events: Events.handler(json: json))
            let image = try await builder.setUp(named: name)
            if json {
                try Output.json(image.record)
                return
            }
            let granted = image.record.fullDiskAccess?.granted == true
            print("Image \(image.name) is set up\(granted ? "" : "; agent-vm-guest has no Full Disk Access yet (run image setup again to grant it)")")
        }
    }

    struct View: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "view",
            abstract: "Open an image's screen in a window, to set something up by hand.",
            discussion: """
                Boots the image with its screen in an interactive window on this Mac, as \
                `image setup` does, but opens nothing in it: do whatever the image needs \
                (install an application, sign in, change a setting), then close the window. \
                The image shuts down and keeps what was done, and boxes made from it \
                afterwards inherit it; boxes made before keep what they have. The window has \
                Send, for copying files from this Mac into the image's Downloads folder, and \
                Type Password. Whether agent-vm-guest has Full Disk Access is looked at when \
                the window closes and recorded. A Linux image opens only when a recipe gave it \
                a desktop (such as linux-xfce); its window has no Type Password, and before it shuts \
                down the image is checked as its build sealed it: one that no longer passes is \
                marked failed. Needs a login session on this Mac (not SSH).
                """)

        @Argument(help: "The image to open.")
        var name: String

        @OptionGroup var options: StoreOptions

        @MainActor
        func run() async throws {
            let json = options.json
            let builder = ImageBuilder(store: options.imageStore, events: Events.handler(json: json))
            let image = try await builder.setUp(named: name, fullDiskAccess: false)
            if json {
                try Output.json(image.record)
                return
            }
            print("Image \(image.name) is shut down; what was done in its window is kept")
        }
    }

    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "update",
            abstract: "Bring ready images up to date in place: the system, the tools their recipes installed, and the guest daemon.",
            discussion: """
                System, for a macOS image: installs the update Apple offers within the image's major version \
                (softwareupdate in the guest, unattended; about 15 minutes, and about 15 GB \
                of disk the image then no longer shares with its older boxes), then a newer \
                Command Line Tools package when the image has the tools. For a Linux image: \
                the distribution's package updates (apt-get dist-upgrade, seconds to minutes); \
                when they bring a new kernel, the copy is booted once more to check it. Tools: runs the \
                `update` steps of the recipes the image keeps, in the order they were applied, \
                and each recipe's checks again, with the parameters the image recorded, then \
                the checks of the recipes that have no update steps; --set \
                changes one (a pinned version, say) and records it. A kept recipe that is an \
                older version of one that came with this agent-vm (the Recipes folder next to \
                it) is replaced by that one first: its update steps and checks run, and the \
                image keeps it when the update succeeds; a recipe of your own is never replaced \
                this way. --kept-recipes runs the recipes as the image keeps them, and \
                --recipe gives a newer version of any kept recipe, by the same folder name. \
                --input gives a recipe's input a new file (Xcode from a newer .xip): the last \
                kept recipe that has the input runs its steps and checks again with it, in its \
                place among the others, and the image records the new file. \
                Guest daemon: puts this \
                agent-vm's agent-vm-guest into the image when it has another one, and boots once \
                more to check it (what `image update-guest` does); with the system or the tools \
                asked for too, the daemon is updated first and put in place, so a later failure \
                leaves the image with the new daemon. With none of --system, --tools \
                and --guest, all three. Each update works on a copy of the image's disk and puts it in \
                place only when every step and check passed: a failure or a cancel leaves the \
                image as it was, still ready. Boxes made from the image earlier keep what they \
                have; `box list` says "needs recreate" for them. Several images are updated one \
                after another, in the order given; every name is checked before the first boot, \
                and the first failure stops the rest. With --json: the image's record, or an \
                array of them for several names (on a failure, the images updated before it). \
                SIGINT or SIGTERM stops at the next safe point; agent-vm exits with 128 + the signal.
                """)

        @Argument(help: ArgumentHelp("The images to update.", valueName: "image"))
        var names: [String]

        @Flag(name: .long, help: "Update the image's system: macOS (and the Command Line Tools), or a Linux image's packages.")
        var system = false

        @Option(name: .customLong("page-size"), help: ArgumentHelp("With --system, for Linux images: the size of the kernel's memory pages from now on (4k or 16k, of those the system packages a kernel for). Without it an image keeps the size it has; one built before agent-vm 0.7.30 gets its system's default (16k for Debian).", valueName: "size"))
        var pageSize: String?

        @Flag(name: .customLong("macos"), help: "The same as --system, for macOS images only.")
        var macOS = false

        @Flag(name: .long, help: "Run the update steps of the image's recipes.")
        var tools = false

        @Flag(name: .long, help: "Replace the image's agent-vm-guest with this agent-vm's, when they differ.")
        var guest = false

        @Option(name: .customLong("set"), help: ArgumentHelp("A new value for a parameter of the image's recipes, for the tools update (repeatable).", valueName: "name=value"))
        var settings: [String] = []

        @Option(name: .customLong("input"), help: ArgumentHelp("A new file for an input of the image's recipes (a newer Xcode .xip, say): the recipe that has it runs its steps again with it, in the tools update (repeatable).", valueName: "name=path"))
        var inputs: [String] = []

        @Option(name: .customLong("recipe"), help: ArgumentHelp("A newer version of a recipe the image keeps, by the same name (its folder's): the image runs its update steps and checks, and keeps it in the old one's place (repeatable).", valueName: "path"))
        var recipes: [String] = []

        @Flag(name: .customLong("kept-recipes"), help: "Run the recipes as the image keeps them: no newer version that came with this agent-vm takes a kept one's place by itself.")
        var keptRecipes = false

        @Option(name: .customLong("if-older-than"), help: ArgumentHelp("Skip an image when the parts asked for (the system, tools) were updated, or checked and found current, less than this many hours ago, and its guest daemon need not be replaced; nothing is booted for it.", valueName: "hours"))
        var ifOlderThan: Double?

        @OptionGroup var options: StoreOptions

        func validate() throws {
            for pair in settings + inputs where !pair.contains("=") || pair.hasPrefix("=") {
                throw ValidationError("\(pair): give name=value")
            }
            if let ifOlderThan, !(ifOlderThan >= 0 && ifOlderThan.isFinite) {
                throw ValidationError("--if-older-than takes a number of hours, 0 or more")
            }
            if (macOS || system || guest) && !tools && !settings.isEmpty {
                throw ValidationError("--set changes a recipe's parameter for the tools update; add --tools, or leave out --system and --guest")
            }
            if (macOS || system || guest) && !tools && !recipes.isEmpty {
                throw ValidationError("--recipe replaces a recipe the image keeps, for the tools update; add --tools, or leave out --system and --guest")
            }
            if ifOlderThan != nil && !recipes.isEmpty {
                throw ValidationError("--recipe replaces a recipe whatever the image's age; leave out --if-older-than")
            }
            if (macOS || system || guest) && !tools && !inputs.isEmpty {
                throw ValidationError("--input gives a recipe a new file, for the tools update; add --tools, or leave out --system and --guest")
            }
            if ifOlderThan != nil && !inputs.isEmpty {
                throw ValidationError("--input runs a recipe again whatever the image's age; leave out --if-older-than")
            }
            if let pageSize {
                guard LinuxPageSize.bytes(pageSize) != nil else {
                    throw ValidationError("--page-size takes 4k or 16k")
                }
                guard system, !macOS else {
                    throw ValidationError("--page-size changes a Linux image's kernel, with the system's update: add --system")
                }
            }
        }

        /// The guest daemon built with this agent-vm for each system, looked up once.
        private struct LocalDaemons {
            private var found: [GuestKind: (url: URL, digest: String?)] = [:]

            mutating func daemon(for kind: GuestKind) throws -> (url: URL, digest: String?) {
                if let known = found[kind] {
                    return known
                }
                let url = try ImageCommand.localGuestDaemon(for: kind)
                let entry = (url, try? ImageBuilder.sha256(of: url))
                found[kind] = entry
                return entry
            }
        }

        @MainActor
        func run() async throws {
            let json = options.json
            let builder = ImageBuilder(store: options.imageStore, events: Events.handler(json: json))
            let names = names.reduce(into: [String]()) { unique, name in
                if !unique.contains(name) {
                    unique.append(name)
                }
            }
            let parameters = try Create.pairs(settings, option: "--set")
            let files = try Create.pairs(inputs, option: "--input")
            let replacements = recipes.map { URL(fileURLWithPath: $0).standardizedFileURL }
            // No flag: everything.
            let both = !macOS && !system && !tools && !guest
            let system = system || macOS || both
            var daemons = LocalDaemons()
            // What one image's update is asked to do; its guest daemon is its own system's.
            func update(_ name: String) throws -> (options: ImageUpdateOptions, localDigest: String?) {
                let kind = (try? options.imageStore.image(named: name))?.record.effectiveGuest ?? .macOS
                let daemon = guest || both ? try daemons.daemon(for: kind) : nil
                return (ImageUpdateOptions(name: name, system: system, tools: tools || both, parameters: parameters, inputs: files, guestDaemon: daemon?.url, recipes: replacements, keptRecipes: keptRecipes,
                                           pageBytes: kind == .linux ? pageSize.flatMap(LinuxPageSize.bytes) : nil), daemon?.digest)
            }
            // A mistyped last name should not surface after the first images took minutes each.
            for name in names {
                try builder.checkUpdate(try update(name).options)
                // After the name was checked: an image that is not there is refused as that.
                if macOS, try options.imageStore.image(named: name).record.effectiveGuest == .linux {
                    throw ImageBuilder.macOSOptionRefusal(image: name)
                }
                if pageSize != nil, try options.imageStore.image(named: name).record.effectiveGuest == .macOS {
                    throw ValidationError("--page-size changes a Linux image's kernel, and \(name) is a macOS image")
                }
            }
            let signals = BuildCancellation.watchingSignals()
            defer { signals.stop() }
            builder.cancellation = signals.cancellation
            var records: [ImageRecord] = []
            for (index, name) in names.enumerated() {
                let asked = try update(name)
                // Skipped only when no part asked for is due; a guest daemon that differs is due,
                // and so is a page size asked for that the image's record does not name.
                if let ifOlderThan, let image = try? options.imageStore.image(named: name),
                   !image.record.isUpdateDue(system: system, tools: tools || both, olderThanHours: ifOlderThan),
                   asked.options.pageBytes == nil || image.record.linux?.pageSize == asked.options.pageBytes,
                   asked.options.guestDaemon == nil || (asked.localDigest != nil && image.record.guestDigest == asked.localDigest) {
                    records.append(image.record)
                    let systemName = image.record.effectiveGuest == .linux ? image.record.systemShort : "macOS"
                    let what = [system ? systemName : nil, tools || both ? "its tools" : nil].compactMap { $0 }.joined(separator: " and ")
                    let text = "Image \(name): \(what.isEmpty ? "its guest daemon is this agent-vm's" : "\(what) checked less than \(Self.hours(ifOlderThan)) ago"): not checked again"
                    if json {
                        Events.emit(ProgressEvent(.log, text, image: name), json: true)
                    } else {
                        print(text)
                    }
                    continue
                }
                let result: ImageUpdateResult
                do {
                    var rest = asked.options
                    // The guest daemon first, as an update of its own, when more was asked for:
                    // a system or tools update that then fails leaves the image with the new
                    // daemon, and the recipes run under it.
                    if rest.guestDaemon != nil, rest.system || rest.tools, let image = try? options.imageStore.image(named: name),
                       asked.localDigest == nil || image.record.guestDigest != asked.localDigest {
                        let daemon = try await builder.update(ImageUpdateOptions(name: name, system: false, tools: false, guestDaemon: rest.guestDaemon))
                        if !json, daemon.changed {
                            print(Self.summary(daemon))
                        }
                        rest.guestDaemon = nil
                    }
                    result = try await builder.update(rest)
                } catch {
                    var canceledBy: Int32?
                    if case let AgentVMError.canceled(signal) = error {
                        canceledBy = signal
                        ImageCommand.reportCanceled(name, signal: signal, store: options.imageStore, json: json)
                    }
                    let skipped = names[(index + 1)...]
                    if !skipped.isEmpty {
                        let text = "\(canceledBy == nil ? "Stopped" : "Canceled") at image \(name); not updated: \(skipped.joined(separator: ", "))"
                        if json {
                            Events.emit(ProgressEvent(.notice, text, image: name), json: true)
                        } else {
                            Stderr.write((text + "\n"))
                        }
                    }
                    if json && names.count > 1 {
                        try Output.json(records)
                    }
                    if let canceledBy {
                        throw ExitCode(128 + canceledBy)
                    }
                    throw error
                }
                records.append(result.image.record)
                if !json {
                    print(Self.summary(result))
                }
            }
            if json {
                if records.count == 1 {
                    try Output.json(records[0])
                } else {
                    try Output.json(records)
                }
            }
        }

        /// "1 hour", "24 hours", "0.5 hours".
        static func hours(_ value: Double) -> String {
            // Not Int(value): that traps on a number of hours too large for an Int.
            let number = Int(exactly: value).map { String($0) } ?? String(value)
            return "\(number) \(value == 1 ? "hour" : "hours")"
        }

        /// One line for a person: what changed, or that nothing did.
        static func summary(_ result: ImageUpdateResult) -> String {
            let record = result.image.record
            guard result.changed else {
                return "Image \(record.name) is up to date: \(record.systemDescription)"
            }
            var parts: [String] = []
            if let previous = result.previousMacOSBuild {
                parts.append("macOS \(record.macOSVersion ?? "?") (\(record.macOSBuild ?? "?"), was \(previous))")
            }
            if let packages = result.systemPackages {
                let kernel = result.previousKernel.map { ", kernel \(record.linux?.kernel ?? "?") (was \($0))" } ?? ""
                parts.append("\(record.systemShort): \(packages) \(packages == 1 ? "package" : "packages")\(kernel)")
            } else if let previous = result.previousKernel {
                parts.append("kernel \(record.linux?.kernel ?? "?") (was \(previous))")
            }
            if !result.recipes.isEmpty {
                parts.append("tools of \(result.recipes.joined(separator: ", "))")
            }
            for name in result.reinstalledRecipes {
                let files = (record.recipes ?? []).last { $0.name == name }?.inputs?.map(\.file) ?? []
                parts.append("\(name) from \(files.isEmpty ? "new files" : files.joined(separator: ", "))")
            }
            // Those without update steps are not among the tools above.
            let replaced = result.replacedRecipes.filter { !result.recipes.contains($0) && !result.reinstalledRecipes.contains($0) }
            if !replaced.isEmpty {
                parts.append("a newer recipe for \(replaced.joined(separator: ", "))")
            }
            if let previous = result.previousGuestVersion {
                parts.append("agent-vm-guest \(record.guestVersion ?? "?") (was \(previous))")
            }
            if parts.isEmpty {
                // A Linux image with nothing else to name was booted again for its kernel.
                parts.append(record.effectiveGuest == .linux ? "kernel \(record.linux?.kernel ?? "?")" : "the Command Line Tools")
            }
            return "Image \(record.name) is updated (revision \(record.revision ?? 0)): \(parts.joined(separator: "; ")). Boxes made from it before need `agent-vm box recreate`."
        }
    }

    struct UpdateGuest: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "update-guest",
            abstract: "Deprecated: use `image update --guest`. Put this agent-vm's guest daemon into ready images.",
            discussion: """
                Deprecated, and removed in a later version: `agent-vm image update <image> \
                --guest` does the same on a copy of the image, so a failure leaves the image as \
                it was, and `agent-vm image update <image>` updates macOS and the tools too. \
                Boots the image, replaces its agent-vm-guest with the one next to agent-vm when \
                they differ, and boots it once more to check the new one (a minute or two). \
                Needed when a newer agent-vm brings guest features (`image list` names what an \
                image lacks); boxes made from the image earlier keep their daemon, so create \
                them again. Images built with `--from` get the current daemon automatically. \
                Several images are updated one after another, in the order given; every name is \
                checked before the first boot, and the first failure stops the rest (a daemon \
                that does not start marks its image failed, and would mark the next one too). \
                With --json: the image's record, or an array of them for several names (on a failure, the images updated before it). \
                SIGINT or SIGTERM stops at the next safe point: the image is shut down, and stays \
                ready unless its daemon was already being replaced; agent-vm exits with 128 + the signal.
                """,
            shouldDisplay: false)

        @Argument(help: ArgumentHelp("The images to update.", valueName: "image"))
        var names: [String]

        @OptionGroup var options: StoreOptions

        static let deprecation = "note: image update-guest is deprecated and will be removed; use `agent-vm image update <image> --guest`"

        @MainActor
        func run() async throws {
            let json = options.json
            if json {
                Events.emit(ProgressEvent(.notice, Self.deprecation, image: nil), json: true)
            } else {
                Stderr.write((Self.deprecation + "\n"))
            }
            let builder = ImageBuilder(store: options.imageStore, events: Events.handler(json: json))
            let names = names.reduce(into: [String]()) { unique, name in
                if !unique.contains(name) {
                    unique.append(name)
                }
            }
            let guestDaemon = try ImageCommand.localGuestDaemon()
            // A mistyped last name should not surface after the first images took minutes each.
            for name in names {
                _ = try builder.updatableImage(named: name)
            }
            // SIGINT or SIGTERM stops at the next safe point: the image being updated is shut
            // down cleanly (and left as it was when its daemon was not replaced yet), the rest
            // are skipped.
            let signals = BuildCancellation.watchingSignals()
            defer { signals.stop() }
            builder.cancellation = signals.cancellation
            var records: [ImageRecord] = []
            for (index, name) in names.enumerated() {
                let image: GoldenImage
                do {
                    image = try await builder.updateGuest(named: name, guestDaemon: guestDaemon)
                } catch {
                    var canceledBy: Int32?
                    if case let AgentVMError.canceled(signal) = error {
                        canceledBy = signal
                        ImageCommand.reportCanceled(name, signal: signal, store: options.imageStore, json: json)
                    }
                    let skipped = names[(index + 1)...]
                    if !skipped.isEmpty {
                        let text = "\(canceledBy == nil ? "Stopped" : "Canceled") at image \(name); not updated: \(skipped.joined(separator: ", "))"
                        if json {
                            Events.emit(ProgressEvent(.notice, text, image: name), json: true)
                        } else {
                            Stderr.write((text + "\n"))
                        }
                    }
                    // The images before this one are updated; a program should not have to
                    // list the store to learn which.
                    if json && names.count > 1 {
                        try Output.json(records)
                    }
                    if let canceledBy {
                        throw ExitCode(128 + canceledBy)
                    }
                    throw error
                }
                records.append(image.record)
                if !json {
                    print("Image \(image.name) has agent-vm-guest \(image.record.guestVersion ?? "?") (\((image.record.guestFeatures ?? []).joined(separator: ", ")))")
                }
            }
            if json {
                if records.count == 1 {
                    try Output.json(records[0])
                } else {
                    try Output.json(records)
                }
            }
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List images.",
            discussion: """
                Quick: it reads each image's record and measures nothing. `agent-vm image info \
                <name>` adds the image's space on disk: all of it, what no box or other image \
                shares, and for an image built with --from what it added over its base.
                """)

        @OptionGroup var options: StoreOptions

        /// An image's record with its folder and what it lacks added as more keys, so a program
        /// reading the records as before sees no change; `image info` adds its space and its
        /// growth over its base. Those two measure the disk (a scan of the folder's files, and a
        /// map of two disks' extents, about 0.3 s each), which a list of every image should not.
        struct Entry: Encodable {
            var record: ImageRecord
            var path: String
            var diskUsage: DiskUsage?
            var addedOverBase: Added?
            /// A command is changing the image now (update, update-guest, setup).
            var updating = false
            /// A newer macOS the image can take, by what `status --check-updates` last learned.
            var macOSUpdate: NewestMacOS.Update?
            /// The record of the image it was made from, when that is still there: whether it
            /// changed since is a need (`ImageRecord.needs(base:)`).
            var base: ImageRecord? = nil

            /// What the image lacks, its base's changes included.
            var needs: [ImageNeed] {
                return record.needs(base: base)
            }

            private enum Keys: String, CodingKey {
                case path
                case diskUsage
                case addedOverBase
                case needs
                case updating
                case macOSUpdate
                case passwordStorage
                case guest
                case system
            }

            func encode(to encoder: Encoder) throws {
                try record.encode(to: encoder)
                var container = encoder.container(keyedBy: Keys.self)
                // Always there, whatever the record says or leaves out: `macos` or `linux`, and
                // the system in words ("macOS 27.0 (26A428)", "Debian GNU/Linux 13 (trixie)").
                try container.encode(record.effectiveGuest, forKey: .guest)
                try container.encode(record.systemDescription, forKey: .system)
                try container.encode(path, forKey: .path)
                try container.encodeIfPresent(diskUsage, forKey: .diskUsage)
                try container.encodeIfPresent(addedOverBase, forKey: .addedOverBase)
                try container.encode(needs, forKey: .needs)
                if updating {
                    try container.encode(true, forKey: .updating)
                }
                try container.encodeIfPresent(macOSUpdate, forKey: .macOSUpdate)
                // Where the account's password is: keychain or file. A Linux image's account
                // has none.
                if record.effectiveGuest == .macOS {
                    try container.encode(record.passwordID == nil ? AccountPassword.Storage.file : .keychain, forKey: .passwordStorage)
                }
            }

            /// The entry for a person: a line with the essentials, the folder (and with sizes,
            /// the space), then what the image lacks and why it failed.
            var lines: [String] {
                let record = self.record
                let state = record.state.rawValue.padding(toLength: 12, withPad: " ", startingAt: 0)
                var line = "\(record.name)  \(state)  \(record.systemDescription)  \(record.cpuCount) CPUs  \(record.memoryBytes >> 30) GB  created \(Output.time(record.createdAt))"
                if let updatedAt = record.updatedAt {
                    line += "  updated \(Output.time(updatedAt))"
                }
                if updating {
                    line += "  (being updated)"
                }
                if let base = record.derivedFrom {
                    line += "  from \"\(base.image)\" image"
                }
                if let recipe = record.recipe {
                    let own = (record.recipes ?? []).filter { $0.inheritedFrom == nil }
                    if own.count > 1 {
                        line += "  recipes \(own.map { $0.name ?? String($0.digest.prefix(12)) }.joined(separator: ", "))"
                    } else {
                        line += "  recipe \(recipe.description ?? String(recipe.digest.prefix(12)))"
                    }
                    if let parameters = recipe.parameters, !parameters.isEmpty {
                        line += " [\(parameters.keys.sorted().map { "\($0)=\(parameters[$0] ?? "")" }.joined(separator: ", "))]"
                    }
                }
                var lines = [line]
                if let diskUsage {
                    lines += Output.placeLines(URL(fileURLWithPath: path), diskUsage, others: "other images or boxes", delete: "image delete")
                } else {
                    lines.append("    \(path)")
                }
                if let added = addedOverBase {
                    lines.append("    \(Output.size(added.bytes)) added over base \"\(added.image)\" image")
                }
                for need in needs {
                    switch (need.kind, need.reason) {
                    case (.guestUpdate, _):
                        lines.append("    agent-vm-guest lacks \((need.missing ?? []).joined(separator: ", ")); `agent-vm image update \(record.name) --guest` adds it")
                    case (.fullDiskAccess, .notGranted?):
                        lines.append("    agent-vm-guest has no Full Disk Access: programs in boxes that open Desktop, Documents or Downloads wait on a hidden prompt; `agent-vm image setup \(record.name)`")
                    case (.fullDiskAccess, _):
                        lines.append("    Full Disk Access for agent-vm-guest is not checked\(record.fullDiskAccess == nil ? "" : " for its current version"); `agent-vm image setup \(record.name)`")
                    case (.rebuild, .baseRebuilt?):
                        lines.append("    image \(need.base ?? "?") was built again since this one was made from it; `agent-vm image rebuild \(record.name)` makes this one again from it")
                    case (.rebuild, _):
                        lines.append("    image \(need.base ?? "?") has other tools than when this one was made from it; `agent-vm image rebuild \(record.name)` makes this one again from it")
                    }
                }
                if let macOSUpdate {
                    lines.append("    macOS \(macOSUpdate.version) (\(macOSUpdate.build)) is available; `agent-vm image update \(record.name) --macos` installs it (about 15 minutes)")
                }
                if let failure = record.failure {
                    lines.append("    failed: \(failure)")
                }
                return lines
            }
        }

        /// The record of the image `record` was made from, among `images`; nil when it has none
        /// or that image is gone.
        static func base(of record: ImageRecord, among images: [GoldenImage]) -> ImageRecord? {
            guard let name = record.derivedFrom?.image else {
                return nil
            }
            return images.first { $0.name == name }?.record
        }

        /// What a derived image's disk holds that its base's does not.
        struct Added: Encodable {
            var image: String
            var bytes: Int64
        }

        /// The growth of a derived image over its base, when the base is still there and is the
        /// one it was built from: a base created after the image was rebuilt since, and shares
        /// nothing with it.
        static func added(_ image: GoldenImage, among images: [GoldenImage]) -> Added? {
            guard let name = image.record.derivedFrom?.image,
                  let base = images.first(where: { $0.name == name }), base.record.createdAt <= image.record.createdAt,
                  let bytes = DiskUsage.addedBytes(image.diskURL, over: base.diskURL) else {
                return nil
            }
            return Added(image: name, bytes: bytes)
        }

        func run() throws {
            let (images, problems) = try options.imageStore.list()
            for problem in problems {
                Stderr.write("warning: \(problem)\n")
            }
            let store = options.imageStore
            let newest = NewestMacOS.read(root: store.root)
            let entries = images.map { Entry(record: $0.record, path: $0.directory.path, updating: $0.record.state == .ready && store.isBeingChanged($0), macOSUpdate: newest?.update(for: $0.record),
                                             base: Self.base(of: $0.record, among: images)) }
            if options.json {
                try Output.json(entries)
                return
            }
            if entries.isEmpty {
                print("No images.")
                return
            }
            for entry in entries {
                for line in entry.lines {
                    print(line)
                }
            }
        }
    }

    struct Info: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show one image, with its space on disk.",
            discussion: """
                The image's `image list` entry, plus its space: all of it, and the part no box \
                or other image shares, which is what `image delete` frees. For an image built \
                with --from, also what its disk added over the image it was built from. With \
                --json, the list entry with `diskUsage` (`bytes`, and `unsharedBytes` unless the \
                volume does not report it) and `addedOverBase` (`image`, `bytes`). Measuring \
                takes a moment: about 0.1 to 0.3 s for each disk of the image's family (the \
                images linked to it by what they were built from, and their boxes), against \
                which the part no other shares is counted from the disks' blocks: what \
                deleting frees once macOS has removed its local Time Machine snapshots. The \
                growth over a base takes about 0.3 s more. A disk cloned from a raw file of \
                yours (`image create --cloud-image` with a raw disk) shares its blocks with \
                that file, which is not seen: deleting frees them only once the file is gone.
                """)

        @Argument(help: "The image name.")
        var name: String

        @OptionGroup var options: StoreOptions

        func run() throws {
            let image = try options.imageStore.image(named: name)
            var added: List.Added?
            var base: ImageRecord?
            if image.record.derivedFrom != nil {
                // The base is found among all images, as `image list` found it.
                let (images, _) = try options.imageStore.list()
                added = List.added(image, among: images)
                base = List.base(of: image.record, among: images)
            }
            let entry = List.Entry(record: image.record, path: image.directory.path,
                                   diskUsage: Output.diskUsage(of: image.directory, family: image.name, options: options), addedOverBase: added,
                                   updating: image.record.state == .ready && options.imageStore.isBeingChanged(image),
                                   macOSUpdate: NewestMacOS.read(root: options.imageStore.root)?.update(for: image.record), base: base)
            if options.json {
                try Output.json(entry)
                return
            }
            for line in entry.lines {
                print(line)
            }
        }
    }

    struct Rename: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Give an image another name.",
            discussion: """
                The image's folder and record get the new name, and so does everything that \
                names the image: the boxes made from it (running ones too; a box is a copy \
                and only notes its image's name), the images built from it, and what avm \
                remembers per folder. Refused while the image is being built, updated or \
                copied, while an image built from it is being built or updated, for a name \
                that is taken, and while a job that has not ended was started for it. If the \
                command is interrupted, give it again to finish.
                """)

        @Argument(help: "The image's name now.")
        var name: String

        @Argument(help: "Its new name.")
        var newName: String

        @OptionGroup var options: StoreOptions

        func run() throws {
            let renamed = try options.imageStore.rename(name, to: newName)
            if options.json {
                try Output.json(renamed.image.record)
                return
            }
            print("Renamed image \(name) to \(newName)")
            if !renamed.boxes.isEmpty {
                print("  its boxes name it so now: \(renamed.boxes.joined(separator: ", "))")
            }
            if !renamed.images.isEmpty {
                print("  the images built from it name it so now: \(renamed.images.joined(separator: ", "))")
            }
            if renamed.rememberedFolders > 0 {
                print("  avm remembered it for \(renamed.rememberedFolders) folder\(renamed.rememberedFolders == 1 ? "" : "s"), by its new name now")
            }
        }
    }

    struct Delete: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete an image and its disk. Refused while another agent-vm process uses it.")

        @Argument(help: "The image name.")
        var name: String

        @OptionGroup var options: StoreOptions

        func run() throws {
            try options.imageStore.delete(named: name)
            if !options.json {
                print("Deleted image \(name)")
            }
        }
    }
}

/// agent-vm doubles as ssh's askpass program while an image is built (see GuestSSH).
enum AskpassEntry {
    /// Answers ssh and exits when this process was started as askpass; returns otherwise.
    static func handleIfAskpass() {
        switch GuestSSH.askpassAnswer(arguments: CommandLine.arguments, environment: ProcessInfo.processInfo.environment) {
        case .notAskpass:
            return
        case .refuse:
            exit(1)
        case let .password(password):
            StandardStream.write(password + "\n", to: STDOUT_FILENO)
            exit(0)
        }
    }

    /// This executable's absolute path, for SSH_ASKPASS.
    static func executablePath() throws -> String {
        guard let url = Bundle.main.executableURL else {
            throw AgentVMError.system(operation: "find the agent-vm executable", code: ENOENT)
        }
        return url.resolvingSymlinksInPath().path
    }
}
