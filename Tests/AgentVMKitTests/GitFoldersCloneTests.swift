// Tests/AgentVMKitTests/GitFoldersCloneTests.swift
//
// The clone of a project's git folders while something still changes the project: each git
// folder is reached from the open project with no symlink followed, so a folder exchanged for a
// symlink after the search brings nothing from outside the project into the snapshot.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct GitFoldersCloneTests {
    private func paths(_ root: String) throws -> [String] {
        return try describeTree(root).map(\.path).sorted()
    }

    /// The open descriptors of this process whose entry is below `folder`: other tests run at
    /// the same time, so a plain count says nothing.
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

    /// A project with a large git folder that is cloned first and a second one below `z`, and
    /// a folder outside with a git folder at the same place below it.
    private func populate(_ scratch: Scratch) throws -> String {
        for index in 0..<300 {
            try scratch.write("a/.git/objects/object\(index)", "x\n")
        }
        try scratch.write("z/repo/.git/HEAD", "ref: refs/heads/main\n")
        try scratch.write("z/repo/notes.txt", "inside\n")
        let outside = scratch.root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("repo/.git"), withIntermediateDirectories: true)
        try Data("secret\n".utf8).write(to: outside.appendingPathComponent("repo/.git/OUTSIDE-MARKER"))
        return outside.path
    }

    // The exchange happens at a known moment: after the search found both git folders, while
    // the first is being cloned. A clone that goes by path then follows the symlink and takes
    // the git folder from outside.
    @Test func aFolderExchangedForASymlinkAfterTheSearchBringsNothingFromOutside() throws {
        let scratch = try Scratch()
        let outside = try populate(scratch)
        let snapshot = scratch.root.appendingPathComponent("snapshot").path
        var exchanged = false
        let entries = try FileSystem.cloneGitFolders(scratch.project.path, to: snapshot) { _ in
            guard !exchanged else {
                return
            }
            exchanged = true
            #expect(rename(scratch.path("z"), scratch.path("z.real")) == 0)
            #expect(symlink(outside, scratch.path("z")) == 0)
        }
        #expect(exchanged)
        #expect(entries.found == ["a/.git"])
        // Named, so the report can say that a git folder was not taken.
        #expect(entries.unsearched == ["z/repo/.git"])
        let cloned = try paths(snapshot)
        #expect(cloned.contains("a/.git/objects/object299"))
        #expect(!cloned.contains { $0.contains("OUTSIDE") || $0.hasPrefix("z/repo/.git") }, "\(cloned.filter { $0.hasPrefix("z") })")
        #expect(openDescriptors(below: scratch.root.path) == [])
    }

    // The same through a session: the record names what the snapshot does not hold.
    @Test func aSessionStartedDuringAnExchangeRecordsOnlyWhatItHolds() throws {
        let scratch = try Scratch()
        let outside = try populate(scratch)
        var exchanged = false
        let session = try scratch.store.start(project: scratch.project.path, scope: .gitFolders) { _ in
            guard !exchanged else {
                return
            }
            exchanged = true
            _ = rename(scratch.path("z"), scratch.path("z.real"))
            _ = symlink(outside, scratch.path("z"))
        }
        #expect(exchanged)
        let cloned = try paths(session.snapshotPath)
        #expect(!cloned.contains { $0.contains("OUTSIDE") })
        #expect(cloned.contains("a/.git/objects/object0"))
        #expect(session.record.unsearched == ["z/repo/.git"])
    }

    // A git folder that vanished after the search is left out without a word, as before.
    @Test func aGitFolderThatIsGoneIsLeftOutSilently() throws {
        let scratch = try Scratch()
        _ = try populate(scratch)
        let snapshot = scratch.root.appendingPathComponent("snapshot").path
        var removed = false
        let entries = try FileSystem.cloneGitFolders(scratch.project.path, to: snapshot) { _ in
            guard !removed else {
                return
            }
            removed = true
            try FileSystem.removeTree(scratch.path("z"))
        }
        #expect(removed)
        #expect(entries.found == ["a/.git"])
        #expect(entries.unsearched.isEmpty)
    }

    // The snapshot's path is longer than the project's: a git folder that fits a path in the
    // project but not in the snapshot is named, and the others are still taken.
    @Test func aGitFolderTooDeepForTheSnapshotIsNamed() throws {
        let scratch = try Scratch()
        try scratch.write("near/.git/HEAD", "ref: refs/heads/main\n")
        let snapshot = scratch.root.appendingPathComponent("store/a-longer-place-than-the-project/snapshot").path
        try FileManager.default.createDirectory(atPath: (snapshot as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // Folders of 100 characters until the git folder's path in the project is a few bytes
        // under the limit, which puts its path in the snapshot over it.
        var relative = "far"
        let room = Int(PATH_MAX) - scratch.project.path.utf8.count - "/.git".utf8.count - 6
        while relative.utf8.count + 101 <= room {
            relative += "/" + String(repeating: "d", count: 100)
        }
        relative += "/" + String(repeating: "e", count: room - relative.utf8.count - 1)
        #expect(scratch.project.path.utf8.count + 1 + relative.utf8.count + 5 < Int(PATH_MAX))
        #expect(snapshot.utf8.count + 1 + relative.utf8.count + 5 >= Int(PATH_MAX))
        // A worktree's `.git` file: a folder with a file in it would not fit the project either.
        try scratch.write(relative + "/.git", "gitdir: elsewhere\n")

        let entries = try FileSystem.cloneGitFolders(scratch.project.path, to: snapshot)
        #expect(entries.found == ["near/.git"])
        #expect(entries.unsearched == [relative + "/.git"])
        #expect(FileManager.default.fileExists(atPath: snapshot + "/near/.git/HEAD"))
    }

    // A git folder whose status an access control list denies is found by the listing of its
    // folder and opened up by its identity. (A list that denies reading the list itself cannot
    // be saved and stays removed, as in a whole snapshot.)
    @Test func aGitFolderWhoseStatusIsDeniedIsStillCloned() throws {
        let scratch = try Scratch()
        try scratch.write("one/.git/HEAD", "ref: refs/heads/main\n")
        try scratch.write("deep/two/.git/config", "[core]\n")
        try addACL("everyone deny readattr,readsecurity", to: scratch.path("one/.git"), itself: false)
        try addACL("everyone deny readattr,readsecurity", to: scratch.path("deep/two/.git"), itself: false)
        let snapshot = scratch.root.appendingPathComponent("snapshot").path

        let entries = try FileSystem.cloneGitFolders(scratch.project.path, to: snapshot)
        #expect(entries.found == ["deep/two/.git", "one/.git"])
        #expect(entries.unsearched.isEmpty)
        #expect(try paths(snapshot) == ["deep", "deep/two", "deep/two/.git", "deep/two/.git/config", "one", "one/.git", "one/.git/HEAD"])
    }

    // A `.git` that is a file (a worktree) or a symlink is taken as it is, and one at the top
    // of the project is reached without opening a folder below it.
    @Test func filesSymlinksAndTheTopLevelAreClonedAsBefore() throws {
        let scratch = try Scratch()
        try scratch.write(".git/HEAD", "ref: refs/heads/main\n")
        try scratch.write("tree/.git", "gitdir: ../.git/worktrees/tree\n")
        try FileManager.default.createDirectory(atPath: scratch.path("linked"), withIntermediateDirectories: true)
        symlink("../.git", scratch.path("linked/.git"))
        let snapshot = scratch.root.appendingPathComponent("snapshot").path

        let entries = try FileSystem.cloneGitFolders(scratch.project.path, to: snapshot)
        #expect(entries.found == [".git", "linked/.git", "tree/.git"])
        #expect(try paths(snapshot) == [".git", ".git/HEAD", "linked", "linked/.git", "tree", "tree/.git"])
        var info = stat()
        #expect(lstat(snapshot + "/linked/.git", &info) == 0 && info.st_mode & S_IFMT == S_IFLNK)
        #expect(lstat(snapshot + "/tree/.git", &info) == 0 && info.st_mode & S_IFMT == S_IFREG)
    }
}
