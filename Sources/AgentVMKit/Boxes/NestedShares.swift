// AgentVMKit/Boxes/NestedShares.swift
//
// Two running boxes that hold folders one inside the other, the outer one for writing. macOS
// opens a shared folder by its path, so a program in the box with the outer folder can put a
// link in the inner folder's place at the moment that folder is shared, and the other box then
// gets what the link names. The share is looked at again after it is attached and after it is
// mounted (`ProjectShare.attachUnchanged`), which narrows this and does not rule it out. So
// the arrangement is said, with what ends it; the share goes ahead.

import Foundation

public enum NestedShares {
    /// Another running box's folder that is above or inside a project being shared.
    public struct Finding: Equatable, Sendable {
        /// The other box.
        public let box: String
        /// What it shares.
        public let folder: String
        /// True: `folder` is above the project, and that box has it for writing. False:
        /// `folder` is inside the project, which is being shared for writing.
        public let above: Bool

        public init(box: String, folder: String, above: Bool) {
            self.box = box
            self.folder = folder
            self.above = above
        }
    }

    /// The folders of `others` (each box's name and what it shares) that make such a pair with
    /// `project` (canonical), shared in mode `readOnly`: a folder above it that its box has
    /// for writing, and, unless `readOnly`, a folder inside it in either mode. The same folder
    /// in two boxes is no pair: a box cannot replace a folder it has, only what is in it.
    /// `isAbove` says whether the first folder is strictly above the second.
    static func findings(project: String, readOnly: Bool, others: [(box: String, folders: [SharedFolder])],
                         isAbove: (String, String) -> Bool = isAbove) -> [Finding] {
        var found: [Finding] = []
        for other in others {
            for folder in other.folders {
                if !folder.readOnly, isAbove(folder.path, project) {
                    found.append(Finding(box: other.box, folder: folder.path, above: true))
                } else if !readOnly, isAbove(project, folder.path) {
                    found.append(Finding(box: other.box, folder: folder.path, above: false))
                }
            }
        }
        return found
    }

    /// Whether folder `outer` is strictly above `inner`, by name or by identity: two boxes may
    /// each have been given another name of the same place, which realpath keeps
    /// (/System/Volumes/Data/Users/..., see `FileSystem.identity`).
    static func isAbove(_ outer: String, _ inner: String) -> Bool {
        guard outer != inner else {
            return false
        }
        if inner.hasPrefix(outer.hasSuffix("/") ? outer : outer + "/") {
            return true
        }
        guard let outerID = FileSystem.identity(outer), let innerID = FileSystem.identity(inner), outerID != innerID else {
            return false
        }
        return SessionStore.isAtOrAbove(outerID, inner)
    }

    /// The pairs `project` (canonical), shared into `box` in mode `readOnly`, makes with what
    /// the other running boxes of `boxes` share now. A box that does not answer is left out, as
    /// this is a notice: one still starting at once, one whose supervisor hangs after
    /// `answerWait` seconds (the boxes are asked one after another, before a program starts).
    public static func findings(project: String, readOnly: Bool, box: String, among boxes: [Box], answerWait: Int = 1) -> [Finding] {
        var others: [(box: String, folders: [SharedFolder])] = []
        for other in boxes where other.name != box && other.isRunning {
            guard let response = try? ControlClient.request(ControlRequest(op: .status), path: other.controlSocketPath, timeout: answerWait) else {
                continue
            }
            let folders = BoxStatus.from(response).sharedFolders
            if !folders.isEmpty {
                others.append((other.name, folders))
            }
        }
        return findings(project: project, readOnly: readOnly, others: others)
    }

    /// The findings as one warning, or nil without any. `shown`: how a path is written for the
    /// reader (shortened, made printable).
    public static func warning(_ findings: [Finding], project: String, box: String, shown: (String) -> String = { $0 }) -> String? {
        guard !findings.isEmpty else {
            return nil
        }
        var parts: [String] = []
        let above = findings.filter(\.above)
        if !above.isEmpty {
            let holders = above.map { "box \($0.box) has \(shown($0.folder)) for writing" }.joined(separator: ", and ")
            let several = above.count > 1
            parts.append("\(holders), \(several ? "folders" : "a folder") above \(shown(project)). A program there can put a link in the "
                + "project's place at the moment it is shared, and box \(box) then gets the folder the link names. To rule that out "
                + "the next time it is shared, share the outer \(several ? "folders" : "folder") read only (--read-only), or stop "
                + "\(several ? "those boxes" : "that box").")
        }
        let inside = findings.filter { !$0.above }
        if !inside.isEmpty {
            let holders = inside.map { "box \($0.box) shares \(shown($0.folder))" }.joined(separator: ", and ")
            parts.append("\(holders), inside \(shown(project)), which box \(box) gets for writing. A program in box \(box) can put a link "
                + "in that folder's place at the moment it is shared again, and the other box then gets the folder the link names. To rule "
                + "that out, share \(shown(project)) read only (--read-only), or stop box \(box).")
        }
        return parts.joined(separator: " ") + " agent-vm looks at a shared folder again after sharing it and takes such a share away, "
            + "which makes this unlikely and does not rule it out."
    }
}
