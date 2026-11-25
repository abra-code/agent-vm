// Tests/AgentVMKitTests/SessionExclusionsTests.swift
//
// Saved exclusions (Sessions/exclusions.json): which paths are refused, how lists are kept
// (sorted, no duplicates, none inside another), that an empty list removes its project and the
// last one the file, and that a file that cannot be read, or a newer agent-vm wrote, is never
// overwritten.

import Foundation
import Testing
@testable import AgentVMKit

@Suite struct SessionExclusionsTests {
    @Test func pathsAreNormalizedOrRefused() throws {
        #expect(try SessionExclusions.normalized("./.build/") == ".build")
        #expect(try SessionExclusions.normalized("web//node_modules") == "web/node_modules")
        // A combining mark after "/" makes a different Character but not a relative path.
        #expect(try SessionExclusions.normalized("./\u{301}x") == "\u{301}x")
        for refused in ["/Users/x/project/.build", "/\u{301}x", "", ".", "./", "a/../b", "a/./b", "..", ".git", "sub/.git/objects", "sub/.GIT", "a\nb", String(repeating: "a", count: 1025)] {
            #expect(throws: AgentVMError.self, "\(refused)") {
                _ = try SessionExclusions.normalized(refused)
            }
        }
        // Names that only look like git's are fine.
        #expect(try SessionExclusions.normalized(".github") == ".github")
        #expect(try SessionExclusions.normalized("x.git") == "x.git")
    }

    @Test func listsAreSortedReducedAndKeptPerProject() throws {
        let scratch = try Scratch()
        let store = scratch.store
        let project = scratch.project.path
        let saved = try store.changeExclusions(for: project) { _ in ["web/node_modules", ".build", "web/node_modules/x", ".build", "web"] }
        #expect(saved == [".build", "web"])
        try store.changeExclusions(for: "/other/project") { _ in ["target"] }
        let all = try store.exclusions()
        #expect(all.paths(for: project) == [".build", "web"])
        #expect(all.paths(for: "/other/project") == ["target"])
        #expect(all.formatVersion == 1)

        // Removing, then emptying: the project goes, and with the last one the file.
        try store.changeExclusions(for: project) { $0.filter { $0 != "web" } }
        #expect(try store.exclusions().paths(for: project) == [".build"])
        try store.changeExclusions(for: project) { _ in [] }
        #expect(try store.exclusions().projects[project] == nil)
        try store.changeExclusions(for: "/other/project") { _ in [] }
        #expect(!FileManager.default.fileExists(atPath: store.exclusionsURL.path))
        #expect(try store.exclusions() == SessionExclusions())
    }

    @Test func aRefusedPathChangesNothing() throws {
        let scratch = try Scratch()
        let store = scratch.store
        try store.changeExclusions(for: scratch.project.path) { _ in [".build"] }
        #expect(throws: AgentVMError.invalidExclusion(".git", reason: "a git folder is what undo protects most")) {
            try store.changeExclusions(for: scratch.project.path) { $0 + ["node_modules", ".git"] }
        }
        #expect(try store.exclusions().paths(for: scratch.project.path) == [".build"])
        let tooMany = (0...SessionExclusions.maximumPaths).map { "d\($0)" }
        #expect(throws: AgentVMError.self) {
            try store.changeExclusions(for: scratch.project.path) { _ in tooMany }
        }
        #expect(try store.exclusions().paths(for: scratch.project.path) == [".build"])
    }

    @Test func anUnreadableOrNewerFileIsNeverOverwritten() throws {
        let scratch = try Scratch()
        let store = scratch.store
        try FileSystem.makeDirectories(store.sessionsDirectory.path)
        for text in ["not json", #"{"formatVersion": 2, "projects": {}}"#, #"{"formatVersion": 2, "projects": []}"#,
                     #"{"formatVersion": 1, "projects": {"/p": {"paths": ["../x"], "changedAt": "2026-11-25T00:00:00Z"}}}"#,
                     #"{"formatVersion": 1, "projects": {"/p": {"paths": ["sub/.git"], "changedAt": "2026-11-25T00:00:00Z"}}}"#] {
            try Data(text.utf8).write(to: store.exclusionsURL)
            #expect(throws: AgentVMError.self) {
                _ = try store.exclusions()
            }
            #expect(throws: AgentVMError.self) {
                try store.changeExclusions(for: scratch.project.path) { _ in [".build"] }
            }
            #expect(String(decoding: try Data(contentsOf: store.exclusionsURL), as: UTF8.self) == text)
        }
    }

    @Test func theScanMarksWhatIsLeftOut() throws {
        let scratch = try Scratch()
        try scratch.write("Package.swift", "// swift-tools-version:6.0\n")
        try scratch.write(".build/x.o", "x")
        try scratch.write("web/package.json", "{}\n")
        try scratch.write("web/node_modules/m.js", "x")
        var scan = SessionScan.scan(scratch.project.path)
        scan.mark(excluded: ["web"])
        #expect(scan.excluded == ["web"])
        #expect(scan.candidates.first { $0.path == "web/node_modules" }?.excluded == true)
        #expect(scan.candidates.first { $0.path == ".build" }?.excluded == false)
    }
}

extension SessionExclusionsTests {
    /// A hand-edited path that `session exclusions` would refuse makes the file unusable, for
    /// that reason; a newer format says so even when it no longer decodes as this one.
    @Test func theReasonIsSaid() throws {
        let scratch = try Scratch()
        let store = scratch.store
        try FileSystem.makeDirectories(store.sessionsDirectory.path)
        try Data(#"{"formatVersion": 1, "projects": {"/p": {"paths": ["../x"], "changedAt": "2026-11-25T00:00:00Z"}}}"#.utf8).write(to: store.exclusionsURL)
        #expect(throws: AgentVMError.unreadableExclusions(path: store.exclusionsURL.path, reason: "/p has a path that cannot be left out: ../x")) {
            _ = try store.exclusions()
        }
        try Data(#"{"formatVersion": 2, "projects": []}"#.utf8).write(to: store.exclusionsURL)
        #expect(throws: AgentVMError.unreadableExclusions(path: store.exclusionsURL.path, reason: "a newer agent-vm wrote it (format 2)")) {
            _ = try store.exclusions()
        }
    }
}
