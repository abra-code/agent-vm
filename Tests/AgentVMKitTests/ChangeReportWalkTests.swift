// Tests/AgentVMKitTests/ChangeReportWalkTests.swift
//
// The walk under the change report, and the way the report reaches what it compares, against
// an agent that rearranges the project while the report is made: nothing may be listed, read
// or compared outside the project because a folder was exchanged for a symlink.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct ChangeReportWalkTests {
    /// A folder beside the project, with a file an escaping walk would list.
    private func makeOutside(_ scratch: Scratch, _ name: String = "outside") throws -> String {
        let outside = scratch.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("App"), withIntermediateDirectories: true)
        try Data("secret\n".utf8).write(to: outside.appendingPathComponent("OUTSIDE-MARKER"))
        try Data("secret\n".utf8).write(to: outside.appendingPathComponent("App/main.swift"))
        symlink("main.swift", outside.appendingPathComponent("App/link").path)
        return outside.path
    }

    @Test func theWalkRecordsEveryEntryAndFollowsNoSymlink() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let outside = try makeOutside(scratch)
        symlink(outside, scratch.path("escape"))
        #expect(mkfifo(scratch.path("pipe"), 0o600) == 0)

        var warnings: [String] = []
        let entries = try ChangeScanner.walk(scratch.project.path, warnings: &warnings)
        #expect(warnings.isEmpty)
        #expect(entries["README.md"]?.type == .file)
        #expect(entries["README.md"]?.size == 6)
        #expect(entries["Sources"]?.type == .directory)
        #expect(entries["Sources/App"]?.type == .directory)
        #expect(entries["Sources/App/main.swift"]?.type == .file)
        #expect(entries[".git/hooks/pre-commit.sample"]?.type == .file)
        #expect(entries["build.sh"]?.mode == 0o755)
        #expect(entries["link-to-readme"]?.type == .symlink)
        #expect(entries["escape"]?.type == .symlink)
        // Holds no content, so it is left out.
        #expect(entries["pipe"] == nil)
        #expect(entries.keys.filter { $0.hasPrefix("escape/") }.isEmpty)
        #expect(entries.values.filter(\.unreadable).isEmpty)
        #expect(entries.count == 11, "\(entries.keys.sorted())")
    }

    @Test func excludedPathsAreLeftOutWithWhatIsInThem() throws {
        let scratch = try Scratch()
        try scratch.populate()
        try scratch.write("node_modules/pkg/index.js", "x\n")
        try scratch.write("Sources/App/generated/a.swift", "x\n")

        var warnings: [String] = []
        let entries = try ChangeScanner.walk(scratch.project.path, warnings: &warnings, excluding: ["node_modules", "Sources/App/generated"])
        #expect(entries["node_modules"] == nil)
        #expect(entries.keys.filter { $0.hasPrefix("node_modules/") || $0.hasPrefix("Sources/App/generated") }.isEmpty)
        #expect(entries["Sources/App/main.swift"] != nil)
    }

    @Test func aFolderThatCannotBeReadIsMarkedAndNotEntered() throws {
        let scratch = try Scratch()
        try scratch.populate()
        try scratch.write("locked/inside.txt", "x\n")
        try scratch.write("listed/inside.txt", "x\n")
        chmod(scratch.path("locked"), 0o000)
        // Lists its names but does not let them be examined.
        chmod(scratch.path("listed"), 0o400)
        defer {
            chmod(scratch.path("locked"), 0o755)
            chmod(scratch.path("listed"), 0o755)
        }

        var warnings: [String] = []
        let entries = try ChangeScanner.walk(scratch.project.path, warnings: &warnings)
        #expect(entries["locked"]?.unreadable == true)
        #expect(entries["locked/inside.txt"] == nil)
        #expect(entries["listed"]?.unreadable == true)
        #expect(entries["listed/inside.txt"] == nil)
        #expect(warnings.count == 1)
        #expect(warnings.first?.hasPrefix("listed/inside.txt could not be examined") == true)
        #expect(entries["Sources/App/main.swift"]?.unreadable == false)
    }

    @Test func aMissingRootHasNoEntriesAndALockedOneIsUnreadable() throws {
        let scratch = try Scratch()
        try scratch.write("locked/inside.txt", "x\n")
        var warnings: [String] = []
        var unreadable = false
        let missing = try ChangeScanner.walk(scratch.path("nothing-here"), warnings: &warnings, prefix: "", rootUnreadable: &unreadable)
        #expect(missing.isEmpty && !unreadable)

        // A root that is a symlink is not followed, as before.
        symlink(scratch.path("locked"), scratch.path("link"))
        let linked = try ChangeScanner.walk(scratch.path("link"), warnings: &warnings, prefix: "", rootUnreadable: &unreadable)
        #expect(linked.isEmpty && !unreadable)

        chmod(scratch.path("locked"), 0o000)
        defer { chmod(scratch.path("locked"), 0o755) }
        let locked = try ChangeScanner.walk(scratch.path("locked"), warnings: &warnings, prefix: "", rootUnreadable: &unreadable)
        #expect(locked.isEmpty && unreadable)
        #expect(warnings.isEmpty)
    }

    @Test func aTreeDeeperThanTheFoldersHeldOpenIsWalkedWhole() throws {
        let scratch = try Scratch()
        var expected = Set<String>()
        var folder = ""
        for level in 0..<40 {
            // Something to come back to on both sides of the folder that leads on.
            for name in ["a/x", "z/x", "b.txt", "y.txt"] {
                try scratch.write(folder + name, "x\n")
                expected.insert(folder + name)
            }
            expected.formUnion([folder + "a", folder + "z", folder + "m\(level)"])
            folder += "m\(level)/"
        }
        try scratch.write(folder + "bottom.txt", "x\n")
        expected.insert(folder + "bottom.txt")

        var warnings: [String] = []
        let entries = try ChangeScanner.walk(scratch.project.path, warnings: &warnings)
        #expect(warnings.isEmpty && entries.values.filter(\.unreadable).isEmpty)
        #expect(Set(entries.keys) == expected)
        #expect(openDescriptors(below: scratch.root.path) == [])
    }

    // What the report compares afterwards is reached by path, so the walk stops where a path
    // gets longer than a path may be, as it did when it went by full paths: the folder there
    // is marked as one that could not be read, and undo replaces it as a whole.
    @Test func anEntryWhosePathIsTooLongMarksItsFolder() throws {
        let scratch = try Scratch()
        let name = String(repeating: "d", count: 40)
        var folder = open(scratch.project.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(folder >= 0)
        let levels = 60
        for _ in 0..<levels {
            #expect(mkdirat(folder, name, 0o755) == 0)
            let next = openat(folder, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            close(folder)
            folder = next
            try #require(folder >= 0)
        }
        close(folder)

        var warnings: [String] = []
        let entries = try ChangeScanner.walk(scratch.project.path, warnings: &warnings)
        #expect(warnings.count == 1)
        #expect(warnings.first?.hasSuffix("could not be examined: File name too long") == true)
        // Every recorded entry can be reached by its path; the deepest holds the one that
        // cannot, and is the only one marked.
        #expect(entries.count > 10 && entries.count < levels)
        let longest = try #require(entries.keys.max { $0.utf8.count < $1.utf8.count })
        #expect(scratch.project.path.utf8.count + 1 + longest.utf8.count < Int(PATH_MAX))
        #expect(scratch.project.path.utf8.count + 1 + longest.utf8.count + 1 + name.utf8.count >= Int(PATH_MAX))
        #expect(entries[longest]?.unreadable == true)
        #expect(entries.values.filter(\.unreadable).count == 1)
    }

    @Test func aSubtreeIsReachedOnlyThroughRealFolders() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let outside = try makeOutside(scratch)

        var warnings: [String] = []
        var unreadable = false
        var entries = try ChangeScanner.walk(scratch.project.path, inside: "Sources/App", warnings: &warnings, prefix: "Sources/App/", rootUnreadable: &unreadable)
        #expect(Set(entries.keys) == ["Sources/App/main.swift"])

        // The folder above it is a symlink now: what it leads to is not walked.
        try FileSystem.removeTree(scratch.path("Sources"))
        symlink(outside, scratch.path("Sources"))
        #expect(FileManager.default.fileExists(atPath: scratch.path("Sources/App/main.swift")))
        entries = try ChangeScanner.walk(scratch.project.path, inside: "Sources/App", warnings: &warnings, prefix: "Sources/App/", rootUnreadable: &unreadable)
        #expect(entries.isEmpty && !unreadable)
        // And so is the subtree itself when it is the symlink.
        entries = try ChangeScanner.walk(scratch.project.path, inside: "Sources", warnings: &warnings, prefix: "Sources/", rootUnreadable: &unreadable)
        #expect(entries.isEmpty && !unreadable)
        #expect(warnings.isEmpty)
    }

    @Test func whatIsComparedIsReachedOnlyThroughRealFolders() throws {
        let scratch = try Scratch()
        try scratch.populate()
        symlink("main.swift", scratch.path("Sources/App/link"))
        let outside = try makeOutside(scratch)
        // The project folder's own path may hold a symlink: it is the host's.
        let viaLink = scratch.root.appendingPathComponent("via").path
        symlink(scratch.root.path, viaLink)
        let project = try #require(EntriesBelow(viaLink + "/project"))

        #expect(project.status("Sources/App/main.swift").map { $0.st_mode & S_IFMT } == S_IFREG)
        #expect(project.status("link-to-readme").map { $0.st_mode & S_IFMT } == S_IFLNK)
        #expect(project.symlinkTarget("link-to-readme") == "README.md")
        #expect(project.symlinkTarget("Sources/App/link") == "main.swift")
        #expect(project.symlinkTarget("README.md") == nil)
        var descriptor = project.open("Sources/App/main.swift", O_RDONLY)
        #expect(descriptor >= 0)
        close(descriptor)
        // A symlink at the name itself is not opened either.
        #expect(project.open("link-to-readme", O_RDONLY) < 0)
        #expect(project.cloneID("Sources/App/main.swift") != nil)

        try FileSystem.removeTree(scratch.path("Sources"))
        symlink(outside, scratch.path("Sources"))
        // By path, all of these now lead outside the project.
        #expect(FileManager.default.fileExists(atPath: scratch.path("Sources/App/main.swift")))
        let behindTheLink = project.status("Sources/App/main.swift")
        let code = errno
        #expect(behindTheLink == nil && code == ELOOP)
        descriptor = project.open("Sources/App/main.swift", O_RDONLY)
        #expect(descriptor < 0)
        #expect(project.symlinkTarget("Sources/App/link") == nil)
        #expect(project.cloneID("Sources/App/main.swift") == nil)
        // The symlink itself is still seen for what it is.
        #expect(project.status("Sources").map { $0.st_mode & S_IFMT } == S_IFLNK)
        #expect(project.symlinkTarget("Sources") == outside)

        #expect(EntriesBelow(scratch.path("nothing-here")) == nil)
        #expect(EntriesBelow(scratch.path("README.md")) == nil)
    }

    @Test func aFileBehindASwappedFolderIsNotComparedWithWhatIsOutside() throws {
        let scratch = try Scratch()
        try scratch.populate()
        let session = try scratch.store.start(project: scratch.project.path)
        // Outside, a file equal to the snapshot's: by path the two would compare equal.
        let outside = scratch.root.appendingPathComponent("copy", isDirectory: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("App"), withIntermediateDirectories: true)
        try Data("print(\"hi\")\n".utf8).write(to: outside.appendingPathComponent("App/main.swift"))
        try FileSystem.removeTree(scratch.path("Sources"))
        symlink(outside.path, scratch.path("Sources"))

        let project = try #require(EntriesBelow(scratch.project.path))
        let snapshotFile = session.snapshotPath + "/Sources/App/main.swift"
        #expect(try !ChangeScanner.sameContents(snapshotFile, project, "Sources/App/main.swift"))
        #expect(!ChangeScanner.sameClone(snapshotFile, project, "Sources/App/main.swift"))
        // An unchanged file still compares equal, by clone id and byte for byte.
        #expect(ChangeScanner.sameClone(session.snapshotPath + "/README.md", project, "README.md"))
        #expect(try ChangeScanner.sameContents(session.snapshotPath + "/README.md", project, "README.md"))
    }

    // An agent exchanging a folder for a symlink, and back, as fast as it can while the walk
    // runs. Whatever the walk catches it at, no entry from outside may be in the result. Also
    // at a depth where the walk closes a folder it is below and opens it again afterwards.
    @Test(.timeLimit(.minutes(2)), arguments: [0, 20])
    func aFolderSwappedForASymlinkDuringTheWalkNeverLeadsOutside(depth: Int) throws {
        let scratch = try Scratch()
        try scratch.populate()
        let above = String(repeating: "deep/", count: depth)
        for index in 0..<40 {
            try scratch.write(above + "work/part\(index)/file.txt", "x\n")
        }
        // Folders of the same names outside: a walk that goes by path gets into them when the
        // folder above is exchanged after it was listed.
        let outside = try makeOutside(scratch)
        for index in 0..<40 {
            let part = outside + "/part\(index)"
            try FileManager.default.createDirectory(atPath: part + "/OUTSIDE-FOLDER/.git", withIntermediateDirectories: true)
            try Data("secret\n".utf8).write(to: URL(fileURLWithPath: part + "/OUTSIDE-MARKER"))
        }
        let work = scratch.path(above + "work")
        let aside = scratch.path(above + "work.real")

        let stop = SwapStop()
        let swapper = Thread {
            while !stop.isSet {
                if rename(work, aside) == 0 {
                    symlink(outside, work)
                    usleep(20)
                    unlink(work)
                    rename(aside, work)
                }
            }
            stop.finished.signal()
        }
        swapper.start()
        defer {
            stop.set()
            stop.finished.wait()
        }

        var escaped: [String] = []
        for _ in 0..<400 {
            var warnings: [String] = []
            let entries = try ChangeScanner.walk(scratch.project.path, warnings: &warnings)
            escaped += entries.keys.filter { $0.contains("OUTSIDE") || $0.contains("work/App") }
            #expect(entries["README.md"] != nil)
            // The search for git folders goes no further.
            let git = try FileSystem.gitEntries(under: scratch.project.path)
            escaped += (git.found + git.unsearched).filter { $0.contains("OUTSIDE") }
        }
        #expect(escaped.isEmpty, "\(escaped.prefix(5))")
        #expect(openDescriptors(below: scratch.root.path) == [])
    }

    // A build that makes and removes files while the report is made must not make the folder
    // they are in one that "cannot be read": undo would replace it as a whole.
    @Test(.timeLimit(.minutes(2)))
    func filesThatComeAndGoDoNotMakeTheirFolderUnreadable() throws {
        let scratch = try Scratch()
        for index in 0..<200 {
            try scratch.write("work/file\(index).txt", "x\n")
        }
        let work = scratch.path("work")
        let stop = SwapStop()
        let churner = Thread {
            var count = 0
            while !stop.isSet {
                count += 1
                let path = work + "/temporary\(count)"
                close(open(path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o644))
                usleep(50)
                unlink(path)
            }
            stop.finished.signal()
        }
        churner.start()
        defer {
            stop.set()
            stop.finished.wait()
        }

        for _ in 0..<300 {
            var warnings: [String] = []
            let entries = try ChangeScanner.walk(scratch.project.path, warnings: &warnings)
            #expect(warnings.isEmpty && entries["work"]?.unreadable == false, "\(warnings)")
            #expect(entries.keys.filter { $0.hasPrefix("work/file") }.count == 200)
        }
    }

    // The listing of a folder is parsed by hand: it must say what lstat says, for more entries
    // than one call returns, and also for an entry whose ACL makes lstat fail.
    @Test func theWalkRecordsWhatLstatReports() throws {
        let scratch = try Scratch()
        try scratch.populate()
        for index in 0..<2000 {
            try scratch.write("many/a name long enough to fill the buffer sooner \(index) \u{E9}\u{1F600}", String(repeating: "x", count: index % 7))
        }
        try scratch.write("odd/setuid", "abc\n")
        chmod(scratch.path("odd/setuid"), 0o4751)
        try scratch.write("odd/hidden", "abcd\n")
        chflags(scratch.path("odd/hidden"), UInt32(UF_HIDDEN))
        link(scratch.path("odd/hidden"), scratch.path("odd/hard"))
        try scratch.write("odd/folder/inside/x.txt", "x\n")
        try scratch.write("odd/folder/y.txt", "y\n")
        try FileManager.default.createDirectory(atPath: scratch.path("odd/empty"), withIntermediateDirectories: true)
        symlink("../README.md", scratch.path("odd/link"))
        let denied = ["odd/setuid", "odd/folder", "odd/link"]
        for path in denied {
            try addACL("everyone deny readattr,readsecurity", to: scratch.path(path))
            #expect((try? FileSystem.status(scratch.path(path))) == nil)
        }

        var warnings: [String] = []
        let entries = try ChangeScanner.walk(scratch.project.path, warnings: &warnings)
        #expect(warnings.isEmpty)
        #expect(entries.values.filter(\.unreadable).isEmpty)
        #expect(entries["many"] != nil && entries.keys.filter { $0.hasPrefix("many/") }.count == 2000)
        #expect(entries["odd/folder/inside/x.txt"] != nil && entries["odd/folder/y.txt"] != nil)
        #expect(entries["odd/setuid"]?.mode == 0o4751 && entries["odd/setuid"]?.size == 4)
        #expect(entries["odd/link"]?.type == .symlink)
        for (path, entry) in entries where !denied.contains(path) {
            let info = try FileSystem.status(scratch.path(path))
            #expect(entry.mode == info.st_mode & 0o7777 && entry.size == info.st_size && entry.flags == info.st_flags
                && entry.linkCount == info.st_nlink && entry.changeSeconds == Int64(info.st_ctimespec.tv_sec)
                && entry.changeNanoseconds == Int64(info.st_ctimespec.tv_nsec), "\(path)")
        }
        #expect(openDescriptors(below: scratch.root.path) == [])
    }

    // Reaching an entry by name needs the permission to search the folders above it, not the
    // one to list them: what sits in a left-out path below such a folder is still reported.
    @Test func aFolderThatCanOnlyBeSearchedDoesNotHideALeftOutPath() throws {
        let scratch = try Scratch()
        try scratch.populate()
        try scratch.write("web/node_modules/m.js", "m\n")
        let session = try scratch.store.start(project: scratch.project.path, excluding: ["web/node_modules"])
        Thread.sleep(forTimeInterval: 0.01)
        try FileSystem.removeTree(scratch.path("web/node_modules"))
        symlink("/usr/bin", scratch.path("web/node_modules"))
        chmod(scratch.path("web"), 0o311)
        chmod(scratch.project.path, 0o311)
        defer {
            chmod(scratch.project.path, 0o755)
            chmod(scratch.path("web"), 0o755)
        }

        let project = try #require(EntriesBelow(scratch.project.path))
        #expect(project.symlinkTarget("web/node_modules") == "/usr/bin")
        chmod(scratch.project.path, 0o755)
        let report = try scratch.store.report(id: session.id)
        #expect(report.leftOutChanges?.first?.symlinkTarget == "/usr/bin")
        #expect(report.leftOutChanges?.first?.highestSeverity == .high)
    }
}

/// The open descriptors of this process whose entry is below `folder`: other tests run at the
/// same time, so a plain count says nothing.
private func openDescriptors(below folder: String) -> [String] {
    var result: [String] = []
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    for descriptor in 0..<getdtablesize() where fcntl(descriptor, F_GETPATH, &buffer) == 0 {
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if path.hasPrefix(folder + "/") {
            result.append(path)
        }
    }
    return result
}

/// A flag one thread sets and another reads.
private final class SwapStop: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    let finished = DispatchSemaphore(value: 0)

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
