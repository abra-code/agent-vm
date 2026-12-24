// AgentVMKit/Boxes/ProjectHolders.swift
//
// The running boxes that still share a project folder, for an undo: what a box can still
// write to, an undo cannot put back for good. `release` takes the folder away from every
// box where no program runs on it and returns the boxes it had to leave it with; `refusal`
// turns those into the reason an undo does not go ahead.

import Darwin
import Foundation

public enum ProjectHolders {
    /// One running box that still shares a folder of the project, or may.
    public struct Holder: Equatable, Sendable {
        public let box: String
        /// The shared folder: the project, a folder around it or one inside it. nil: what the
        /// box shares is not known, since it did not answer (or for `reason`).
        public let folder: String?
        public let readOnly: Bool
        /// Programs started on the folder that still run.
        public let programs: Int
        /// With no program on it: why the folder could not be taken away (it may quote the
        /// box: print it with `Printable.line`). With no folder: why it is not known.
        public let reason: String?

        public init(box: String, folder: String?, readOnly: Bool = false, programs: Int = 0, reason: String? = nil) {
            self.box = box
            self.folder = folder
            self.readOnly = readOnly
            self.programs = programs
            self.reason = reason
        }

        /// The holder in a few words, for a message. `quoted`: how text from the box is made
        /// printable.
        public func described(quoted: (String) -> String = { $0 }) -> String {
            guard let folder else {
                return "box \(box) \(reason.map(quoted) ?? "did not answer"), so whether it shares the project is not known"
            }
            if programs > 0 {
                return "box \(box) runs \(programs == 1 ? "1 program" : "\(programs) programs") on \(quoted(folder))\(readOnly ? " (shared read only)" : "")"
            }
            return "box \(box) still shares \(quoted(folder))\(reason.map { " (\(quoted($0)))" } ?? "")"
        }
    }

    /// Takes `project` (a canonical path), and every shared folder around or inside it, away
    /// from each running box of `boxes` where no program runs on it, and returns the boxes
    /// that still share one. A folder shared read only cannot be changed by the box, so it is
    /// left alone and not counted, unless `readOnlyToo` (an undo that swaps the whole folder
    /// pulls it from under the box's programs whatever the mode).
    ///
    /// A supervisor may still count a program for a moment after it exited: a count above 0
    /// is asked again (`attempts` times in all, `pause` microseconds apart) before it is
    /// believed.
    ///
    /// With `take` false nothing is taken away: the answer is the boxes that would be left
    /// with the project, as far as can be told before trying. An undo asks that way first,
    /// so that one that is refused has changed nothing in any box. `taken` is called for each
    /// folder a box gave up. `waiting` is called, on another thread and at most once for a
    /// folder, when a box has not answered within `waitNoticeAfter` seconds: giving a folder
    /// up can take minutes. `later` is what runs the notice after that time (tests pass
    /// their own, to decide when it comes due).
    public static func release(_ project: String, from boxes: [Box], readOnlyToo: Bool = false, take: Bool = true,
                               attempts: Int = 4, pause: useconds_t = 300_000,
                               waitNoticeAfter: Double = 3,
                               waiting: @escaping @Sendable (_ box: String, _ folder: String) -> Void = { _, _ in },
                               later: (_ seconds: Double, _ notice: DispatchWorkItem) -> Void = { seconds, notice in
                                   DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: notice)
                               },
                               taken: (_ box: String, _ folder: String) -> Void = { _, _ in }) -> [Holder] {
        var holders: [Holder] = []
        for box in boxes where box.isRunning {
            var status = BoxStatus.of(box)
            var held = folders(of: status, on: project, readOnlyToo: readOnlyToo)
            var attempt = 1
            while attempt < attempts, status.state != .stopped, status.state != .unresponsive, held.contains(where: { $0.programs > 0 }) {
                usleep(pause)
                status = BoxStatus.of(box)
                held = folders(of: status, on: project, readOnlyToo: readOnlyToo)
                attempt += 1
            }
            if status.state == .stopped {
                continue
            }
            if status.state == .unresponsive {
                holders.append(Holder(box: box.name, folder: nil))
                continue
            }
            // An older supervisor cannot decode the unshare.
            let canUnshare = status.supervisorVersion.map { !BoxStatus.isOlder($0, than: "0.7.27") } ?? false
            for folder in held {
                if folder.programs > 0 {
                    holders.append(Holder(box: box.name, folder: folder.path, readOnly: folder.readOnly, programs: folder.programs))
                    continue
                }
                guard canUnshare else {
                    holders.append(Holder(box: box.name, folder: folder.path, readOnly: folder.readOnly,
                                          reason: "it was started by an agent-vm older than 0.7.27, which cannot take a folder away"))
                    continue
                }
                guard take else {
                    continue
                }
                do {
                    // A box can take minutes to give a folder up (its guest has to let go of
                    // it first). `waiting` is told once when the answer is slow, from another
                    // thread, so the caller can say what it is waiting for.
                    let boxName = box.name
                    let folderPath = folder.path
                    let slow = DispatchWorkItem { waiting(boxName, folderPath) }
                    later(waitNoticeAfter, slow)
                    defer { slow.cancel() }
                    let response = try ControlClient.request(ControlRequest(op: .unshare, path: folder.path), path: box.controlSocketPath,
                                                             timeout: ControlClient.shareTimeout)
                    // Answered: not left to come due while `taken` runs.
                    slow.cancel()
                    if response.ok {
                        taken(box.name, folder.path)
                    } else {
                        holders.append(Holder(box: box.name, folder: folder.path, readOnly: folder.readOnly,
                                              reason: response.error ?? "the box gave no reason"))
                    }
                } catch {
                    // A box that stopped meanwhile shares nothing.
                    if box.isRunning {
                        holders.append(Holder(box: box.name, folder: folder.path, readOnly: folder.readOnly, reason: "\(error)"))
                    }
                }
            }
        }
        return holders
    }

    /// The folders of `status` that an undo of `project` has to care about.
    private static func folders(of status: BoxStatus, on project: String, readOnlyToo: Bool) -> [SharedFolder] {
        return status.sharedFolders.filter { (readOnlyToo || !$0.readOnly) && overlaps($0.path, project) }
    }

    /// Whether one of the two folders is the other or inside it, by name or by identity: a
    /// session and a box may each have been given another name of the same folder, which
    /// realpath keeps (/System/Volumes/Data/Users/..., see `FileSystem.identity`).
    private static func overlaps(_ a: String, _ b: String) -> Bool {
        if ProjectShare.overlaps(a, b) {
            return true
        }
        guard let first = FileSystem.identity(a), let second = FileSystem.identity(b) else {
            return false
        }
        return SessionStore.isAtOrAbove(first, b) || SessionStore.isAtOrAbove(second, a)
    }

    /// The boxes of `store` that run but are not in `listed` (what `BoxStore.list` could read):
    /// their record was damaged, or written by a newer agent-vm, whose supervisor runs them.
    /// What they share is not known. A folder without a record is a box being deleted.
    public static func unreadable(in store: BoxStore, listed: [Box]) -> [Holder] {
        let known = Set(listed.map(\.name))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: store.boxesDirectory.path)) ?? []
        return names.sorted().filter { name in
            guard ImageStore.isValidName(name), !known.contains(name) else {
                return false
            }
            let directory = store.boxesDirectory.appendingPathComponent(name, isDirectory: true)
            let lock = directory.appendingPathComponent(BoxStore.lockName).path
            guard FileSystem.exists(directory.appendingPathComponent(BoxStore.recordName).path), FolderLock.isHeld(lock) else {
                return false
            }
            // Another command may only be testing the lock.
            usleep(100_000)
            return FolderLock.isHeld(lock)
        }.map { Holder(box: $0, folder: nil, reason: "runs with a record this agent-vm cannot read") }
    }

    /// Why an undo does not go ahead with `holders` left, or nil when it does.
    ///
    /// An undo that swaps the whole folder (`wholeTree`) is refused while a box is known to
    /// share the project, forced or not: the folders the box's programs hold open stop working
    /// under them, and the box then shares the restored copy and can write into it. Otherwise
    /// a box that can still change the project, or whose shares are not known, stops the undo
    /// unless it is `forced`.
    public static func refusal(_ holders: [Holder], wholeTree: Bool, forced: Bool, quoted: (String) -> String = { $0 }) -> String? {
        guard !holders.isEmpty else {
            return nil
        }
        let list = holders.map { $0.described(quoted: quoted) }.joined(separator: "; ")
        let boxes = Set(holders.map(\.box)).sorted()
        let stop = boxes.map { "agent-vm box stop \($0)" }.joined(separator: ", ")
        if wholeTree, holders.contains(where: { $0.folder != nil }) {
            return "\(list). A whole-tree undo swaps the folder under \(boxes.count == 1 ? "that box" : "those boxes"): programs there lose the folders they hold open, "
                + "and the box then shares the restored copy; end the programs or stop the box first (\(stop)), or undo without --whole-tree"
        }
        if forced {
            return nil
        }
        return "\(list). What a box changes after the undo is not put back; "
            + "end what runs there or stop the box first (\(stop)), or undo regardless with --force"
    }
}
