// Tests/AgentVMKitTests/SessionScanTests.swift
//
// `session scan` (SessionScan): which folders of a project look like build output, which of
// them are suggested (a manifest beside them, or a .gitignore that ignores them), and which
// large or ignored folders are listed without being suggested. The .gitignore subset is tested
// on its own.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct SessionScanTests {
    private func candidate(_ scan: SessionScan, _ path: String) -> SessionScan.Candidate? {
        return scan.candidates.first { $0.path == path }
    }

    @Test func buildOutputIsSuggestedWithASecondSignal() throws {
        let scratch = try Scratch()
        try scratch.write("Package.swift", "// swift-tools-version:6.0\n")
        try scratch.write(".build/debug/app.o", String(repeating: "x", count: 10_000))
        try scratch.write("web/package.json", "{}\n")
        try scratch.write("web/node_modules/left-pad/index.js", "x")
        try scratch.write("loose/node_modules/thing.js", "x")
        try scratch.write("rust/.gitignore", "/target/\n")
        try scratch.write("rust/target/debug/app", "x")
        try scratch.write("src/a/b/__pycache__/m.pyc", "x")
        try scratch.write(".git/build/x", "x")
        symlink(scratch.path("web"), scratch.path("build"))

        let scan = SessionScan.scan(scratch.project.path)
        let build = try #require(candidate(scan, ".build"))
        #expect(build.suggested && build.kind == .build)
        #expect(build.reasons == ["named as build output", "Package.swift beside it"])
        #expect(build.files == 1 && build.bytes >= 10_000)
        #expect(candidate(scan, "web/node_modules")?.suggested == true)
        #expect(candidate(scan, "loose/node_modules")?.suggested == false)
        #expect(candidate(scan, "rust/target")?.reasons == ["named as build output", "ignored by .gitignore"])
        #expect(candidate(scan, "src/a/b/__pycache__")?.suggested == true)
        // Never inside .git, and a link named like build output is not followed or listed.
        #expect(candidate(scan, ".git/build") == nil)
        #expect(candidate(scan, "build") == nil)
        // Not looked into: what is under a candidate.
        #expect(!scan.candidates.contains { $0.path.hasPrefix(".build/") })
    }

    @Test func largeAndIgnoredFoldersAreListedButNotSuggested() throws {
        let scratch = try Scratch()
        try scratch.write(".gitignore", "Private/\n*.tmp\n")
        try scratch.write("Private/notes.md", String(repeating: "n", count: 20_000))
        try scratch.write("Sources/big.swift", String(repeating: "s", count: 40_000))
        try scratch.write("docs/small.md", "x")
        try scratch.write("Private/deeper/build/x", "x")

        let scan = SessionScan.scan(scratch.project.path, ignoredBytes: 10_000, largeBytes: 30_000)
        let ignored = try #require(candidate(scan, "Private"))
        #expect(ignored.kind == .ignored && !ignored.suggested && ignored.reasons == ["ignored by .gitignore"])
        let large = try #require(candidate(scan, "Sources"))
        #expect(large.kind == .large && !large.suggested)
        #expect(candidate(scan, "docs") == nil)
        // An ignored folder listed as a whole is not looked into.
        #expect(candidate(scan, "Private/deeper/build") == nil)
        // Largest first.
        #expect(scan.candidates.map(\.path) == ["Sources", "Private"])
        #expect(scan.candidates.allSatisfy { $0.inside == nil })
    }

    @Test func theGitignoreSubset() {
        let root = SessionScan.IgnoreFile(folder: "", patterns: ["/Private/", "*.log", "build", "docs/out", "**/node_modules", "cache/**", "t?mp", "[Dd]ist"])
        for path in ["Private", "x.log", "a/build", "build", "docs/out", "web/node_modules", "cache", "temp", "tmmp", "Dist", "dist"] {
            #expect(root.ignores(path), "\(path)")
        }
        for path in ["a/Private", "log", "builds", "a/docs/out", "out", "tmp", "tmmmp"] {
            #expect(!root.ignores(path), "\(path)")
        }
        let nested = SessionScan.IgnoreFile(folder: "rust", patterns: ["/target"])
        #expect(nested.ignores("rust/target"))
        #expect(!nested.ignores("rust/a/target"))
        // "x/**" has a slash in the middle: anchored to its .gitignore's folder.
        let inside = SessionScan.IgnoreFile(folder: "", patterns: ["build/**"])
        #expect(inside.ignores("build"))
        #expect(!inside.ignores("sub/build"))
    }

    @Test func aNegationMakesAFolderNotIgnored() throws {
        let scratch = try Scratch()
        // A whitelist .gitignore: everything at the top ignored but out/, which git tracks.
        try scratch.write(".gitignore", "/*\n!/out/\n!.gitignore\n")
        try scratch.write("out/f", "x")
        try scratch.write("dist/f", "x")
        let scan = SessionScan.scan(scratch.project.path)
        #expect(candidate(scan, "out")?.suggested == false)
        #expect(candidate(scan, "dist")?.suggested == true)
    }

    @Test func aProjectManifestMustBeAFolder() throws {
        let scratch = try Scratch()
        try scratch.write("a/App.xcodeproj", "not a project")
        try scratch.write("a/build/f", "x")
        try scratch.write("b/App.xcodeproj/project.pbxproj", "x")
        try scratch.write("b/build/f", "x")
        let scan = SessionScan.scan(scratch.project.path)
        #expect(candidate(scan, "a/build")?.suggested == false)
        #expect(candidate(scan, "b/build")?.reasons == ["named as build output", "a .xcodeproj project beside it"])
    }

    @Test func sizesDoNotFollowLinksAndCountEachFileOnce() throws {
        let scratch = try Scratch()
        try scratch.write("outside/big", String(repeating: "o", count: 50_000))
        try scratch.write("top/mid/node_modules/m.js", String(repeating: "m", count: 20_000))
        try scratch.write("top/mid/own", String(repeating: "x", count: 20_000))
        try scratch.write("top/.git/objects/o", String(repeating: "g", count: 20_000))
        symlink(scratch.path("outside"), scratch.path("top/mid/link"))
        let scan = SessionScan.scan(scratch.project.path, ignoredBytes: 1, largeBytes: 30_000)
        let top = try #require(candidate(scan, "top"))
        #expect(top.kind == .large && top.files == 3)
        let mid = try #require(candidate(scan, "top/mid"))
        #expect(mid.kind == .large && mid.files == 2 && mid.bytes < top.bytes)
        #expect(candidate(scan, "top/mid/node_modules")?.files == 1)
        #expect(candidate(scan, "outside")?.files == 1)
        #expect(top.bytes == SessionScan.Size.of(scratch.path("top")).bytes)
    }

    @Test func anUnreadableFolderIsNoted() throws {
        let scratch = try Scratch()
        try scratch.write("locked/f", "x")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: scratch.path("locked"))
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path("locked"))
        }
        let scan = SessionScan.scan(scratch.project.path)
        #expect(scan.candidates.isEmpty)
        #expect(scan.notes == ["1 folder could not be read and was not looked into"])
    }

    /// The project is the agent's to change, so a .gitignore is read only as a regular file of
    /// limited size, reached through no link, and a FIFO in its place is not waited on.
    @Test func aGitignoreIsReadOnlyAsASmallRegularFile() throws {
        let scratch = try Scratch()
        try scratch.write("outside.txt", "Private/\n")
        try scratch.write("real/.gitignore", "Private/\n")
        #expect(SessionScan.IgnoreFile.read(project: scratch.project.path, folder: "real")?.patterns == ["Private/"])
        #expect(SessionScan.IgnoreFile.read(project: scratch.project.path, folder: "missing") == nil)

        // A symbolic link at the name
        try FileManager.default.createDirectory(atPath: scratch.path("linked"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: scratch.path("linked/.gitignore"), withDestinationPath: scratch.path("outside.txt"))
        #expect(SessionScan.IgnoreFile.read(project: scratch.project.path, folder: "linked") == nil)

        // A symbolic link in place of its folder
        try FileManager.default.createSymbolicLink(atPath: scratch.path("alias"), withDestinationPath: scratch.path("real"))
        #expect(SessionScan.IgnoreFile.read(project: scratch.project.path, folder: "alias") == nil)

        // A FIFO: nobody writes to it, so a read that waited would never return. Read first on
        // a thread of its own, so that such a read fails this test and does not hang the run.
        let project = scratch.project.path
        let pipe = scratch.path("pipe/.gitignore")
        try FileManager.default.createDirectory(atPath: scratch.path("pipe"), withIntermediateDirectories: true)
        try #require(mkfifo(pipe, 0o600) == 0)
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = SessionScan.IgnoreFile.read(project: project, folder: "pipe")
            finished.signal()
        }
        let returned = finished.wait(timeout: .now() + 10) == .success
        if !returned {
            // A writer that comes and goes lets the waiting thread end.
            close(open(pipe, O_WRONLY | O_NONBLOCK))
        }
        try #require(returned, "reading a FIFO named .gitignore waits for a writer")
        #expect(SessionScan.IgnoreFile.read(project: project, folder: "pipe") == nil)

        // A folder with the name
        try FileManager.default.createDirectory(atPath: scratch.path("folder/.gitignore"), withIntermediateDirectories: true)
        #expect(SessionScan.IgnoreFile.read(project: scratch.project.path, folder: "folder") == nil)

        // The size limit: one byte below it is read, at it the file is left alone
        let line = "Private/\n"
        let limit = SessionScan.IgnoreFile.maximumBytes
        try scratch.write("fits/.gitignore", line + String(repeating: "#", count: limit - line.utf8.count - 1))
        try scratch.write("large/.gitignore", line + String(repeating: "#", count: limit - line.utf8.count))
        #expect(SessionScan.IgnoreFile.read(project: scratch.project.path, folder: "fits")?.patterns == ["Private/"])
        #expect(SessionScan.IgnoreFile.read(project: scratch.project.path, folder: "large") == nil)

        // The line limit: comments and blank lines do not count toward it
        let most = SessionScan.IgnoreFile.maximumLines
        try scratch.write("many/.gitignore", "# comment\n\n" + String(repeating: "a\n", count: most - 1) + "!b\n")
        try scratch.write("more/.gitignore", String(repeating: "a\n", count: most) + "!b\n")
        #expect(SessionScan.IgnoreFile.read(project: scratch.project.path, folder: "many")?.patterns.count == most - 1)
        #expect(SessionScan.IgnoreFile.read(project: scratch.project.path, folder: "more") == nil)

        // Not UTF-8
        try Data([0x50, 0xFF, 0xFE, 0x0A]).write(to: URL(fileURLWithPath: scratch.path("real/.gitignore")))
        #expect(SessionScan.IgnoreFile.read(project: scratch.project.path, folder: "real") == nil)

        // A scan of all of it ends, and suggests nothing from the unread files
        let scan = SessionScan.scan(scratch.project.path)
        #expect(scan.candidates.isEmpty)
    }

    @Test func nothingToSay() throws {
        let scratch = try Scratch()
        try scratch.write("README.md", "x")
        let scan = SessionScan.scan(scratch.project.path)
        #expect(scan.candidates.isEmpty && scan.notes.isEmpty)
    }
}

extension SessionScanTests {
    /// Build output inside a large folder names it, so the two sizes are not added together.
    @Test func aCandidateInsideAnotherNamesIt() throws {
        let scratch = try Scratch()
        try scratch.write("Sources/big.swift", String(repeating: "s", count: 40_000))
        try scratch.write("Sources/tool/Package.swift", "// swift-tools-version:6.0\n")
        try scratch.write("Sources/tool/.build/x.o", "x")
        let scan = SessionScan.scan(scratch.project.path, ignoredBytes: 10_000, largeBytes: 30_000)
        #expect(scan.candidates.first { $0.path == "Sources/tool/.build" }?.inside == "Sources")
        #expect(scan.candidates.first { $0.path == "Sources" }?.inside == nil)
    }
}
