// Sources/AgentVMKit/Boxes/BoxSudo.swift
//
// Passwordless sudo for the user of one Linux box, for a while (`agent-vm box sudo`). The rule
// is the one `Recipes/linux-sudo` writes for a whole image, in a file of its own,
// /etc/sudoers.d/agent-vm-box, so that taking it away never touches the rule an image was
// built with (/etc/sudoers.d/agent-vm).
//
// The box's record says whether the rule is on (`BoxRecord.sudo`), and keeps `hadRoot` for
// good once it was: while sudo was on, any program in the box could have left a way back to
// root (a setuid program, a sudoers file of its own, a changed system file), and taking the
// rule away undoes none of that. `box recreate` makes a box with a clean record and disk.
//
// A rule given for one run goes when the box starts again: the supervisor removes the file
// before the box is ready, and clears the record. One given with `keep` stays across
// restarts. A file at the rule's path that the record does not account for, written by hand
// as root, is removed at start the same way.

import Darwin
import Foundation

/// A box's own sudo rule, as its record keeps it while it is on.
public struct BoxSudo: Codable, Equatable, Sendable {
    /// When `box sudo on` put the rule in place, in whole seconds.
    public var since: Date
    /// The rule stays when the box starts again; nil or false: it goes at the next start.
    public var keep: Bool?

    public init(since: Date, keep: Bool) {
        self.since = Date(timeIntervalSince1970: since.timeIntervalSince1970.rounded(.down))
        self.keep = keep ? true : nil
    }
}

/// What `box sudo`, `box list` and `box status` say about a Linux box's sudo.
public struct BoxSudoStatus: Codable, Equatable, Sendable {
    /// The box's own rule is in force: on, and the box runs, or it was kept across restarts.
    public var on: Bool
    public var since: Date?
    public var keep: Bool
    /// `box sudo on` was used on the box at some time (the record keeps it until recreate).
    public var hadRoot: Bool
    /// The box's image was built with `Recipes/linux-sudo`, so the box user has sudo whatever
    /// `box sudo` says. False when the image is gone or was built again after the box was made.
    public var image: Bool

    init(on: Bool, since: Date?, keep: Bool, hadRoot: Bool, image: Bool) {
        self.on = on
        self.since = since
        self.keep = keep
        self.hadRoot = hadRoot
        self.image = image
    }

    /// `image`: the box's image's record now, nil when it is gone.
    public init(_ record: BoxRecord, running: Bool, image: ImageRecord?) {
        let grant = record.sudo
        on = grant != nil && (grant?.keep == true || running)
        since = on ? grant?.since : nil
        keep = on && grant?.keep == true
        hadRoot = record.hadRoot == true
        self.image = BoxSudoRule.imageGrants(image, to: record)
    }
}

public enum BoxSudoRule {
    /// The box's own rule.
    public static let path = "/etc/sudoers.d/agent-vm-box"
    /// The rule `Recipes/linux-sudo` writes into an image.
    public static let imagePath = "/etc/sudoers.d/agent-vm"
    /// The recipe whose rule every box of an image has.
    public static let imageRecipeName = "linux-sudo"
    /// The variable that names the box user to `writeScript`, as recipes have it.
    public static let userVariable = "AGENT_VM_BOX_USER"

    /// The shell text that writes the rule for the user named by $AGENT_VM_BOX_USER to `path`,
    /// checked with visudo before and after it is put in place, and removed if either check
    /// fails. Run as root. `Recipes/linux-sudo` runs this very text with `imagePath` (a test
    /// holds the two together), so an image's rule and a box's are the same rule. sudo skips
    /// files whose names contain a dot, so the rule is not read while it is being written.
    public static func writeScript(path: String) -> String {
        return #"rule=\#(path); printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$AGENT_VM_BOX_USER" > "$rule.new" && chmod 440 "$rule.new" && visudo -c -q -f "$rule.new" && mv -f "$rule.new" "$rule" && visudo -c -q || { rm -f "$rule.new" "$rule"; echo 'the sudo rule was refused' >&2; exit 1; }"#
    }

    /// Takes the box's rule away, whatever is at its path (a folder or a link too); prints
    /// "removed" when something was there. Run as root.
    public static let removeScript = #"rule=\#(path); if [ -e "$rule" ] || [ -L "$rule" ]; then rm -rf -- "$rule" "$rule.new" && echo removed; else rm -rf -- "$rule.new"; fi"#

    /// Run as the box user: succeeds when sudo makes it root without asking for a password.
    public static let checkScript = #"[ "$(sudo -n id -u)" = 0 ]"#

    /// Whether `image` gives every box made from it sudo (`Recipes/linux-sudo`), for the box
    /// `record`: only when the image is the build the box was cloned from.
    public static func imageGrants(_ image: ImageRecord?, to record: BoxRecord) -> Bool {
        guard let image, record.effectiveGuest == .linux, let builtAt = record.imageCreatedAt, builtAt == image.createdAt else {
            return false
        }
        return (image.recipes ?? []).contains { $0.name == imageRecipeName }
    }
}

extension BoxStore {
    /// Sets the box's sudo rule in its record: `grant`, or nil for off. Any grant also sets
    /// `hadRoot`, for good. `stopped`: the caller found the box stopped, and the box's lock is
    /// held while saving, so no start can read the record halfway (a box that started since is
    /// refused); otherwise the box runs and its supervisor holds the lock. The change is noted
    /// in the box's events with `detail`.
    @discardableResult
    public func updateSudo(named name: String, to grant: BoxSudo?, stopped: Bool, detail: String) throws -> Box {
        // As for rule changes: not while account passwords are moved into the Keychain, which
        // writes the same record.
        guard let recordLock = try FolderLock.tryAcquire(AccountPasswordStore.lockPath(store: root), patience: AccountPasswordStore.lockPatience) else {
            throw AgentVMError.system(operation: "change the sudo rule of box \(name) while account passwords are moved into the Keychain", code: EBUSY)
        }
        defer { recordLock.release() }
        let current = try box(named: name)
        var lock: FolderLock?
        if stopped {
            lock = try FolderLock.tryAcquire(current.lockPath, patience: FolderLock.testPatience)
            guard lock != nil else {
                throw AgentVMError.boxRunning(name)
            }
        }
        defer { lock?.release() }
        var record = current.record
        record.sudo = grant
        if grant != nil {
            record.hadRoot = true
        }
        // An agent-vm that does not know these fields must not read the record and write it
        // back without them: `hadRoot` is meant to stay.
        if record.sudo != nil || record.hadRoot == true {
            record.formatVersion = max(record.formatVersion, BoxRecord.sudoFormatVersion)
        }
        let updated = Box(record: record, directory: current.directory)
        try save(updated)
        BoxEventLog(url: updated.eventsLogURL).append(.init(.sudo, detail: detail))
        return updated
    }
}
