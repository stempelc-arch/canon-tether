import Foundation
import CanonTetherCore

/// Reads free space off the disks a shoot touches. Blocking filesystem calls — a sleeping USB drive
/// can take a second to answer — so every entry point here is called off the main actor.
enum DiskSpaceProbe {
    /// A job's estimated footprint on one location.
    struct Need {
        let location: URL
        let bytes: Int64
    }

    struct DiskSpaceError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The Mac's own disk: staging downloads (`~/Library/Caches`) and a focus stack's decode
    /// scratch (the temporary directory) both land here whatever the capture folder is.
    static var localScratch: URL { FileManager.default.temporaryDirectory }

    private struct Disk {
        let root: URL
        let name: String
        let freeBytes: Int64
    }

    private static func disk(containing url: URL) -> Disk? {
        let keys: Set<URLResourceKey> = [.volumeURLKey, .volumeLocalizedNameKey,
                                         .volumeAvailableCapacityForImportantUsageKey,
                                         .volumeAvailableCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys), let root = values.volume else { return nil }
        // "Important usage" counts space macOS will purge on demand, which is what a write gets on
        // the boot disk. But it reads **zero** on other volumes — measured on an empty APFS disk
        // image, which reported "Zero KB free" and would have put every backup drive in a "Disk
        // full" banner. So take the larger of the two; on a purging boot disk that is still the
        // important-usage figure, and elsewhere it is the real free space.
        let important = values.volumeAvailableCapacityForImportantUsage ?? 0
        let available = values.volumeAvailableCapacity.map(Int64.init) ?? 0
        let free = max(important, available)
        guard values.volumeAvailableCapacityForImportantUsage != nil
                || values.volumeAvailableCapacity != nil else { return nil }
        return Disk(root: root.standardizedFileURL, name: values.volumeLocalizedName ?? root.lastPathComponent,
                    freeBytes: free)
    }

    /// Every disk a frame passes through, each listed once under its most important role. A backup
    /// drive that isn't plugged in is skipped — the backup itself already reports that, and an
    /// absent `/Volumes/<name>` would otherwise resolve to the boot disk.
    static func survey(captureFolder: URL, backups: [CaptureBackup.Destination]) -> [DiskSpace.Volume] {
        var seen: Set<URL> = []
        var volumes: [DiskSpace.Volume] = []
        func add(_ url: URL, role: (String) -> String) {
            guard let disk = disk(containing: url), seen.insert(disk.root).inserted else { return }
            volumes.append(DiskSpace.Volume(role: role(disk.name), freeBytes: disk.freeBytes))
        }
        add(captureFolder) { "Capture disk “\($0)”" }
        add(localScratch) { "This Mac’s disk “\($0)”" }
        for backup in backups where FileManager.default.fileExists(atPath: backup.root.path) {
            add(backup.root) { _ in "Backup “\(backup.label)”" }
        }
        return volumes
    }

    /// Typical bytes per shutter release, from the project's most recent shots. Files sharing a
    /// base name (RAW+JPEG, plus its sidecar) are one release.
    static func bytesPerShot(recentCaptures: [URL], in folder: URL) -> Int64 {
        let recent = recentCaptures.suffix(40).filter { $0.deletingLastPathComponent() == folder }
        var releases: [String: Int64] = [:]
        for url in recent {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            let base = url.deletingPathExtension().lastPathComponent
            releases[base, default: 0] += size
        }
        return DiskSpace.bytesPerShot(recent: Array(releases.values))
    }

    /// Throws if any disk can't hold its share of a job. Needs on the same disk are added up first:
    /// a timelapse's RAWs and its developed TIFFs compete for the one capture disk.
    static func requireRoom(for job: String, needs: [Need]) throws {
        var byDisk: [URL: (disk: Disk, bytes: Int64)] = [:]
        for need in needs {
            guard let disk = disk(containing: need.location) else { continue }
            byDisk[disk.root, default: (disk, 0)].bytes += need.bytes
        }
        for (_, entry) in byDisk.sorted(by: { $0.key.path < $1.key.path }) {
            if let problem = DiskSpace.shortfall(job: job, bytes: entry.bytes,
                                                 role: "“\(entry.disk.name)”",
                                                 freeBytes: entry.disk.freeBytes) {
                FileHandle.appendLog("disk space: refused \(job) — \(problem)")
                throw DiskSpaceError(message: problem)
            }
        }
    }
}
