import AppKit
import Foundation

/// Only one CanonTether may run at a time.
///
/// Found in the log on 2026-12-01: two copies had been running side by side for days, each with
/// its own discovery loop hunting for a camera. A camera accepts one PTP/IP session, so on a shoot
/// two copies would compete for it — one connected, the other retrying against it, and frames
/// landing in whichever copy happened to win. A copy launched from a different place (a DMG, the
/// build folder, a debug binary) is just as much a second copy, so this is an advisory lock on a
/// file rather than a bundle-identifier check. The kernel releases it when the holder exits,
/// however it exits, so it can never go stale.
public enum SingleInstance {
    /// Held for the life of the process; closing it would release the lock.
    private static var lockDescriptor: Int32 = -1

    /// True if this process now holds the lock. False if another copy is running — in which case
    /// that copy has been brought to the front.
    public static func acquire() -> Bool {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CanonTether", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("instance.lock").path
        let fd = open(path, O_RDWR | O_CREAT, 0o644)
        // If the lock file can't even be opened, don't refuse to run over it.
        guard fd >= 0 else { return true }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            activateOtherCopy()
            return false
        }
        lockDescriptor = fd
        return true
    }

    private static func activateOtherCopy() {
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != me
                && ($0.bundleIdentifier == Bundle.main.bundleIdentifier || $0.localizedName == "CanonTether")
        }
        others.first?.activate(options: [.activateIgnoringOtherApps])
    }
}
