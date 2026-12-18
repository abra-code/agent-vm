// Tests/AgentVMKitTests/BoxSudoTests.swift
//
// `box sudo`'s record and rule: the rule is the one Recipes/linux-sudo writes, in a file of
// its own; turning it on marks the box as having had root for good, in a record format an
// older agent-vm refuses; the status says on only while the rule is in force; and an image
// built with the recipe is told apart from the box's own rule.

import Darwin
import Foundation
import Testing
@testable import AgentVMKit

@Suite struct BoxSudoTests {
    /// A store with a ready Linux image, `recipes` in its record, and a box of it.
    final class LinuxScratch {
        let scratch: Scratch
        let images: ImageStore
        let boxes: BoxStore
        let image: GoldenImage
        let box: Box

        init(recipes: [String] = []) throws {
            scratch = try Scratch()
            let root = scratch.root.appendingPathComponent("store", isDirectory: true)
            images = ImageStore(root: root)
            boxes = BoxStore(root: root, builtInPacks: TestPacks.repository)
            var record = GuestRecordTests.linuxRecord()
            if !recipes.isEmpty {
                record.recipes = recipes.map { ImageRecord.RecipeInfo(description: nil, digest: String(repeating: "0", count: 64), name: $0) }
            }
            let (created, lock) = try images.create(record)
            lock.release()
            try Data("disk".utf8).write(to: created.diskURL)
            try Data("variables".utf8).write(to: created.efiVariableStoreURL)
            try LinuxMachineSpec.createIdentifier(created.machineIdentifierURL)
            image = created
            box = try boxes.create(name: "b1", from: created, imageStore: images)
        }
    }

    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func theRuleIsTheSudoRecipesRuleInAFileOfItsOwn() throws {
        let recipe = try ImageRecipe.load(from: Self.repository.appendingPathComponent("Recipes/linux-sudo/recipe.json"))
        #expect(recipe.steps.count == 1)
        guard case let .run(text) = try #require(recipe.steps.first).action else {
            Issue.record("the recipe's step is not a command")
            return
        }
        #expect(text == BoxSudoRule.writeScript(path: BoxSudoRule.imagePath))
        #expect(recipe.steps.first?.user == "root")
        #expect(BoxSudoRule.path != BoxSudoRule.imagePath)
        // sudo reads no file whose name has a dot; the box's rule must be read.
        #expect(!BoxSudoRule.path.split(separator: "/").last!.contains("."))
        for script in [BoxSudoRule.writeScript(path: BoxSudoRule.path), BoxSudoRule.removeScript, BoxSudoRule.checkScript] {
            #expect(BoxNetworkTests.isValidShell(script), "\(script)")
        }
    }

    /// The remove script, run against a scratch folder in place of /etc/sudoers.d.
    @Test func theRemoveScriptTakesAwayWhateverIsThereAndSaysSo() throws {
        let scratch = try Scratch()
        let rule = scratch.root.appendingPathComponent("agent-vm-box").path
        let script = BoxSudoRule.removeScript.replacingOccurrences(of: BoxSudoRule.path, with: rule)
        #expect(script != BoxSudoRule.removeScript)
        func run() throws -> String {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", script]
            let output = Pipe()
            shell.standardOutput = output
            try shell.run()
            shell.waitUntilExit()
            #expect(shell.terminationStatus == 0)
            return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        #expect(try run() == "")
        try Data("agent ALL=(ALL:ALL) NOPASSWD: ALL\n".utf8).write(to: URL(fileURLWithPath: rule))
        try Data("half".utf8).write(to: URL(fileURLWithPath: rule + ".new"))
        #expect(try run() == "removed\n")
        #expect(!FileSystem.exists(rule) && !FileSystem.exists(rule + ".new"))
        // A folder, and a link to nowhere, go too.
        try FileSystem.makeDirectories(rule + "/inside")
        #expect(try run() == "removed\n")
        #expect(symlink("/nowhere", rule) == 0)
        #expect(try run() == "removed\n")
        #expect(!FileSystem.exists(rule))
    }

    @Test func turningItOnMarksTheBoxForGoodInANewerFormat() throws {
        let fixture = try LinuxScratch()
        #expect(fixture.box.record.formatVersion == 3)
        #expect(fixture.box.record.sudo == nil && fixture.box.record.hadRoot == nil)
        // On a running box: its supervisor holds the lock.
        let lock = try #require(try FolderLock.tryAcquire(fixture.box.lockPath))
        let since = Date(timeIntervalSince1970: 1_900_000_000.7)
        let on = try fixture.boxes.updateSudo(named: "b1", to: BoxSudo(since: since, keep: false), stopped: false, detail: "on until the box stops")
        #expect(on.record.sudo == BoxSudo(since: Date(timeIntervalSince1970: 1_900_000_000), keep: false))
        #expect(on.record.sudo?.keep == nil)
        #expect(on.record.hadRoot == true && on.record.formatVersion == BoxRecord.sudoFormatVersion)
        // A stopped box's change holds its lock: refused while something holds it.
        #expect(throws: AgentVMError.boxRunning("b1")) {
            try fixture.boxes.updateSudo(named: "b1", to: nil, stopped: true, detail: "off")
        }
        lock.release()
        let off = try fixture.boxes.updateSudo(named: "b1", to: nil, stopped: true, detail: "off")
        #expect(off.record.sudo == nil && off.record.hadRoot == true && off.record.formatVersion == BoxRecord.sudoFormatVersion)
        // Read back as saved, with the dates the store keeps.
        let read = try fixture.boxes.box(named: "b1")
        #expect(read.record == off.record)
        #expect(BoxEventLog(url: read.eventsLogURL).events().map { "\($0.event.rawValue) \($0.detail ?? "")" } == ["sudo on until the box stops", "sudo off"])
        // An agent-vm that reads format 3 at most refuses the record instead of dropping hadRoot.
        let data = try Data(contentsOf: read.directory.appendingPathComponent("box.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["formatVersion"] as? Int == 4 && object["hadRoot"] as? Bool == true && object["sudo"] == nil)
        // A rename keeps it; a recreate writes a new record without it.
        _ = try fixture.boxes.rename("b1", to: "b2")
        #expect(try fixture.boxes.box(named: "b2").record.hadRoot == true)
        let recreated = try fixture.boxes.recreate(name: "b2", from: fixture.image, imageStore: fixture.images) { _ in }
        #expect(recreated.record.hadRoot == nil && recreated.record.sudo == nil && recreated.record.formatVersion == 3)
    }

    @Test func theStatusIsOnOnlyWhileTheRuleIsInForce() throws {
        let fixture = try LinuxScratch()
        var record = fixture.box.record
        let image = fixture.image.record
        #expect(BoxSudoStatus(record, running: true, image: image) == BoxSudoStatus(on: false, since: nil, keep: false, hadRoot: false, image: false))
        let since = Date(timeIntervalSince1970: 1_900_000_000)
        record.sudo = BoxSudo(since: since, keep: false)
        record.hadRoot = true
        #expect(BoxSudoStatus(record, running: true, image: image) == BoxSudoStatus(on: true, since: since, keep: false, hadRoot: true, image: false))
        // Stopped, a rule for one run is gone at the next start.
        #expect(BoxSudoStatus(record, running: false, image: image) == BoxSudoStatus(on: false, since: nil, keep: false, hadRoot: true, image: false))
        record.sudo = BoxSudo(since: since, keep: true)
        #expect(BoxSudoStatus(record, running: false, image: image) == BoxSudoStatus(on: true, since: since, keep: true, hadRoot: true, image: false))
    }

    @Test func anImageBuiltWithTheRecipeIsToldApart() throws {
        let fixture = try LinuxScratch(recipes: ["linux-node", BoxSudoRule.imageRecipeName])
        let record = fixture.box.record
        var image = fixture.image.record
        #expect(BoxSudoStatus(record, running: true, image: image).image)
        #expect(!BoxSudoStatus(record, running: true, image: image).on)
        #expect(!BoxSudoStatus(record, running: true, image: nil).image)
        // Built again since the box was made: what the box was cloned from is not known.
        image.createdAt = image.createdAt.addingTimeInterval(60)
        #expect(!BoxSudoStatus(record, running: true, image: image).image)
        let plain = try LinuxScratch(recipes: ["linux-node"])
        #expect(!BoxSudoStatus(plain.box.record, running: true, image: plain.image.record).image)
    }
}
