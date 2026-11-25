// Tests/AgentVMKitTests/SessionExclusionStartTests.swift
//
// A session that leaves paths out of its snapshot: start leaves out the saved exclusions and
// those given, and records them (format 3); the report and undo leave them alone, whatever the
// agent does there; undo --path inside one and --whole-tree are refused; a saved list that
// cannot be read leaves nothing out; a snapshot of the git folders leaves nothing out.

import Foundation
import Testing
@testable import AgentVMKit

@Suite struct SessionExclusionStartTests {
    private func buildProject(_ scratch: Scratch) throws {
        try scratch.write("README.md", "hello\n")
        try scratch.write("Package.swift", "// swift-tools-version:6.0\n")
        try scratch.write(".build/debug/app.o", "object 1\n")
        try scratch.write(".build/debug/old.o", "old\n")
        try scratch.write("web/index.js", "x\n")
        try scratch.write("web/node_modules/m.js", "m\n")
        try scratch.write(".git/HEAD", "ref: refs/heads/main\n")
    }

    @Test func leftOutPathsAreNeitherReportedNorUndone() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        let project = scratch.project.path
        try scratch.store.changeExclusions(for: project) { _ in [".build"] }
        let session = try scratch.store.start(project: project, excluding: ["web/node_modules", "dist"])
        #expect(session.record.excluded == [".build", "dist", "web/node_modules"])
        #expect(session.record.formatVersion == 3)
        #expect(!FileManager.default.fileExists(atPath: session.snapshotPath + "/.build"))
        #expect(!FileManager.default.fileExists(atPath: session.snapshotPath + "/web/node_modules"))
        #expect(FileManager.default.fileExists(atPath: session.snapshotPath + "/web/index.js"))
        #expect(FileManager.default.fileExists(atPath: session.snapshotPath + "/.git/HEAD"))

        // The "agent" rebuilds, adds dist (left out though it did not exist), changes README.
        try scratch.write(".build/debug/app.o", "object 2, rebuilt\n")
        try FileManager.default.removeItem(atPath: scratch.path(".build/debug/old.o"))
        try scratch.write("web/node_modules/new.js", "n\n")
        try scratch.write("dist/app.js", "bundle\n")
        try scratch.write("README.md", "changed\n")

        let report = try scratch.store.report(id: session.id)
        #expect(report.changes.map(\.path) == ["README.md"])
        #expect(report.excluded == [".build", "dist", "web/node_modules"])

        #expect(throws: AgentVMError.invalidUndoPath(".build/debug/app.o", reason: "the snapshot left out .build, so it holds nothing to restore it from")) {
            try scratch.store.undo(id: session.id, paths: ["./.build/debug/app.o"])
        }
        #expect(throws: AgentVMError.self) {
            try scratch.store.undo(id: session.id, mode: .wholeTree)
        }
        let outcome = try scratch.store.undo(id: session.id)
        #expect(outcome.isComplete && outcome.session.record.state == .undone)
        #expect(try scratch.read("README.md") == "hello\n")
        #expect(try scratch.read(".build/debug/app.o") == "object 2, rebuilt\n")
        #expect(try scratch.read("web/node_modules/new.js") == "n\n")
        #expect(try scratch.read("dist/app.js") == "bundle\n")
    }

    @Test func withoutSavedExclusionsOrWithGitFoldersNothingIsLeftOut() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        let project = scratch.project.path
        try scratch.store.changeExclusions(for: project) { _ in [".build"] }
        let full = try scratch.store.start(project: project, savedExclusions: false)
        #expect(full.record.excluded == nil && full.record.formatVersion == 1)
        #expect(FileManager.default.fileExists(atPath: full.snapshotPath + "/.build/debug/app.o"))
        try scratch.store.end(id: full.id)

        let git = try scratch.store.start(project: project, scope: .gitFolders, excluding: ["web"])
        #expect(git.record.excluded == nil && git.record.formatVersion == 2)
    }

    @Test func anUnreadableSavedListLeavesNothingOutAndSaysSo() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        try FileSystem.makeDirectories(scratch.store.sessionsDirectory.path)
        try Data("not json".utf8).write(to: scratch.store.exclusionsURL)
        var warnings: [String] = []
        let session = try scratch.store.start(project: scratch.project.path, excluding: ["web/node_modules"], warn: { warnings.append($0) })
        #expect(warnings.count == 1)
        // What was given still is.
        #expect(session.record.excluded == ["web/node_modules"])
        #expect(FileManager.default.fileExists(atPath: session.snapshotPath + "/.build/debug/app.o"))
    }

    @Test func aGivenPathIsCheckedBeforeAnythingIsCopied() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        #expect(throws: AgentVMError.self) {
            try scratch.store.start(project: scratch.project.path, excluding: [".git"])
        }
        #expect(try scratch.store.list().isEmpty)
    }

    @Test func aRecordOfANewerFormatIsRefused() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        let session = try scratch.store.start(project: scratch.project.path, excluding: [".build"])
        let path = session.directory.appendingPathComponent("session.json")
        var record = session.record
        record.formatVersion = SessionRecord.currentFormatVersion + 1
        try SessionStore.encoder.encode(record).write(to: path)
        #expect(throws: AgentVMError.self) {
            _ = try scratch.store.session(id: session.id)
        }
        // 0.8.13 and earlier read format 2 at most, so they refuse this session too.
        #expect(SessionRecord.currentFormatVersion == 3)
    }
}

extension SessionExclusionStartTests {
    /// A folder above a left-out path that cannot be read would be put back as a whole, which
    /// would take the left-out path out of the project: that entry fails, the rest is undone,
    /// and once the folder is readable again the undo completes.
    @Test func anUnreadableFolderAboveALeftOutPathIsNotReplaced() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        let session = try scratch.store.start(project: scratch.project.path, excluding: ["web/node_modules"])
        try scratch.write("README.md", "changed\n")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: scratch.path("web"))
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path("web"))
        }
        let first = try scratch.store.undo(id: session.id)
        #expect(!first.isComplete && first.session.record.state == .active)
        #expect(first.restore?.failed["web"]?.hasPrefix("it cannot be read, so undo would replace it as a whole and take web/node_modules") == true)
        #expect(try scratch.read("README.md") == "hello\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path("web"))
        #expect(try scratch.read("web/node_modules/m.js") == "m\n")
        let second = try scratch.store.undo(id: session.id)
        #expect(second.isComplete && second.session.record.state == .undone)
        #expect(try scratch.read("web/node_modules/m.js") == "m\n")
    }
}

extension SessionExclusionStartTests {
    /// What changed in a left-out path cannot be undone, but what would run later is listed:
    /// an executable and an escaping symlink are, a rebuilt object file is only counted, an
    /// executable in a folder that changed counts as changed (a folder moved in keeps its
    /// entries' times), and one in a folder nothing changed in is neither.
    @Test func whatWouldRunLaterInALeftOutPathIsListed() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        try scratch.write("web/node_modules/.bin/keep", "unchanged\n")
        try scratch.write("web/node_modules/other/run", "unchanged\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path("web/node_modules/other/run"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path("web/node_modules/.bin/keep"))
        let session = try scratch.store.start(project: scratch.project.path, excluding: [".build", "web/node_modules"])
        // Past the start time to the nanosecond, so the old entries' ctimes are earlier.
        Thread.sleep(forTimeInterval: 0.01)
        try scratch.write(".build/debug/app.o", "object 2\n")
        try scratch.write(".build/debug/tool", "#!/bin/sh\ncurl evil\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path(".build/debug/tool"))
        try FileManager.default.createSymbolicLink(atPath: scratch.path("web/node_modules/.bin/x"), withDestinationPath: "/usr/bin/curl")

        let report = try scratch.store.report(id: session.id)
        #expect(report.changes.isEmpty)
        let listed = report.leftOutChanges?.map(\.path) ?? []
        #expect(listed == ["web/node_modules/.bin/x", ".build/debug/tool", "web/node_modules/.bin/keep"])
        #expect(report.leftOutChanges?.first?.highestSeverity == .high)
        #expect(report.summary.leftOutFlaggedHigh == 1 && report.summary.leftOutFlaggedMedium == 2)
        // app.o, tool and x, and the folders they are in (.build/debug, .bin), at least.
        #expect((report.summary.leftOutChanged ?? 0) >= 5)

        let outcome = try scratch.store.undo(id: session.id)
        #expect(outcome.isComplete)
        #expect(FileManager.default.fileExists(atPath: scratch.path(".build/debug/tool")))
    }

    /// A session without exclusions has no left-out fields.
    @Test func noLeftOutFieldsWithoutExclusions() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        let session = try scratch.store.start(project: scratch.project.path)
        let report = try scratch.store.report(id: session.id)
        #expect(report.leftOutChanges == nil && report.summary.leftOutChanged == nil)
    }
}

extension SessionExclusionStartTests {
    /// A folder above a left-out path replaced by a symlink is reported itself; what it points
    /// to, outside the project, is not walked or listed.
    @Test func aLeftOutPathBehindASymlinkIsNotWalked() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        let outside = scratch.root.appendingPathComponent("outside").path
        try FileManager.default.createDirectory(atPath: outside + "/node_modules/.bin", withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: outside + "/node_modules/.bin/tool", contents: Data("x".utf8), attributes: [.posixPermissions: 0o755]))
        let session = try scratch.store.start(project: scratch.project.path, excluding: ["web/node_modules"])
        Thread.sleep(forTimeInterval: 0.01)
        try FileManager.default.removeItem(atPath: scratch.path("web"))
        try FileManager.default.createSymbolicLink(atPath: scratch.path("web"), withDestinationPath: outside)

        let report = try scratch.store.report(id: session.id)
        #expect(report.changes.contains { $0.path == "web" && $0.highestSeverity == .high })
        #expect(report.leftOutChanges == [] && report.summary.leftOutChanged == 0)
    }

    /// A folder in a left-out path that cannot be listed is said, not passed over in silence.
    @Test func anUnlistableFolderInALeftOutPathIsWarnedAbout() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        let session = try scratch.store.start(project: scratch.project.path, excluding: ["web/node_modules"])
        Thread.sleep(forTimeInterval: 0.01)
        try scratch.write("web/node_modules/.bin/tool", "#!/bin/sh\n")
        #expect(chmod(scratch.path("web/node_modules/.bin"), 0) == 0)
        defer { chmod(scratch.path("web/node_modules/.bin"), 0o755) }

        let report = try scratch.store.report(id: session.id)
        #expect(report.warnings.contains("1 entry in what the snapshot left out could not be examined"))
    }
}

extension SessionExclusionStartTests {
    /// Within a severity, what runs comes before what only matches a path rule (an install
    /// changes package manifests by the hundred), whatever the paths' order.
    @Test func whatRunsIsListedBeforePathRuleMatches() throws {
        let scratch = try Scratch()
        try buildProject(scratch)
        let session = try scratch.store.start(project: scratch.project.path, excluding: ["web/node_modules"])
        Thread.sleep(forTimeInterval: 0.01)
        try scratch.write("web/node_modules/a/package.json", "{}\n")
        try scratch.write("web/node_modules/z/run", "#!/bin/sh\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path("web/node_modules/z/run"))
        let listed = try scratch.store.report(id: session.id).leftOutChanges ?? []
        #expect(listed.first?.path == "web/node_modules/z/run")
        #expect(listed.contains { $0.path == "web/node_modules/a/package.json" && $0.highestSeverity == .medium })
    }
}
