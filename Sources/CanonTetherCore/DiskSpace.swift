import Foundation

/// How much room is left for a shoot, in the unit a photographer thinks in: shots.
///
/// A full disk fails silently mid-shoot — the download has nowhere to go, the backup copy is
/// truncated, the merge dies at the last strip — so the app watches every disk a frame touches and
/// warns well before that, and refuses to *start* a job it can already see won't fit.
public enum DiskSpace {
    public enum Level: Int, Comparable, Sendable {
        case ok, low, critical, full
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    /// Never planned into. macOS misbehaves badly when its disk reaches zero, and a write that
    /// fails at the very end leaves a truncated file rather than a clean error.
    public static let reserveBytes: Int64 = 1 * gigabyte

    /// Warn while there's still a comfortable session left to finish on; insist when there isn't.
    public static let lowShots = 300
    public static let criticalShots = 50
    /// Byte floors as well as shot counts: with small JPEGs, 300 shots is only a gigabyte or two,
    /// and a boot disk that low is a problem whatever the photographs weigh.
    public static let lowBytes: Int64 = 5 * gigabyte
    public static let criticalBytes: Int64 = 2 * gigabyte

    /// Used until the project has shots of its own to measure. A 1D X Mark II CR2 is 20–30 MB;
    /// erring large makes the first estimate cautious rather than optimistic.
    public static let defaultBytesPerShot: Int64 = 30 * megabyte
    /// A focus-stack frame is a large JPEG (`withJPEGCapture`).
    public static let stackFrameBytes: Int64 = 12 * megabyte
    /// One full-resolution 16-bit RGB image — a merged stack or HDR, a developed timelapse frame,
    /// or one frame of a stack's decode scratch. 5472 × 3648 × 3 channels × 2 bytes.
    public static let fullResolutionImageBytes: Int64 = 5472 * 3648 * 6

    public static let megabyte: Int64 = 1_000_000
    public static let gigabyte: Int64 = 1_000_000_000

    /// Shots that fit after the reserve.
    public static func shotsLeft(freeBytes: Int64, bytesPerShot: Int64) -> Int {
        let usable = freeBytes - reserveBytes
        guard usable > 0, bytesPerShot > 0 else { return 0 }
        return Int(usable / bytesPerShot)
    }

    public static func level(freeBytes: Int64, bytesPerShot: Int64) -> Level {
        let shots = shotsLeft(freeBytes: freeBytes, bytesPerShot: bytesPerShot)
        if shots < 1 { return .full }
        if shots < criticalShots || freeBytes < criticalBytes { return .critical }
        if shots < lowShots || freeBytes < lowBytes { return .low }
        return .ok
    }

    /// The typical size of one shot, from the sizes of recent shots. Each element is one shutter
    /// release — a RAW+JPEG pair already summed — so "shots left" counts releases, not files.
    /// The median, so one merged stack or a stray tiny JPEG doesn't swing the estimate.
    public static func bytesPerShot(recent: [Int64]) -> Int64 {
        let sizes = recent.filter { $0 > 0 }.sorted()
        guard !sizes.isEmpty else { return defaultBytesPerShot }
        return sizes[sizes.count / 2]
    }

    /// One disk, as the app sees it.
    public struct Volume: Equatable, Sendable {
        /// What the photographer would call it: "Capture disk “Shoot SSD”", "Backup “Archive”".
        public var role: String
        public var freeBytes: Int64
        public init(role: String, freeBytes: Int64) {
            self.role = role
            self.freeBytes = freeBytes
        }
    }

    public struct Warning: Equatable, Sendable {
        public let level: Level
        public let message: String
    }

    /// One line per disk that needs attention, worst first, or nil when every disk is fine.
    public static func warning(for volumes: [Volume], bytesPerShot: Int64) -> Warning? {
        let flagged = volumes
            .map { ($0, level(freeBytes: $0.freeBytes, bytesPerShot: bytesPerShot)) }
            .filter { $0.1 > .ok }
            .sorted { $0.1 > $1.1 }
        guard let worst = flagged.first?.1 else { return nil }
        let lines = flagged.map { volume, level -> String in
            let free = formatted(volume.freeBytes)
            if level == .full {
                return "\(volume.role) is full (\(free) free) — new shots can't be saved there."
            }
            let shots = shotsLeft(freeBytes: volume.freeBytes, bytesPerShot: bytesPerShot)
            return "\(volume.role): \(free) free — about \(shots) shot\(shots == 1 ? "" : "s") left."
        }
        return Warning(level: worst, message: lines.joined(separator: "\n"))
    }

    /// Why a job needing `bytes` can't start on a disk with `freeBytes`, or nil if it fits.
    public static func shortfall(job: String, bytes: Int64, role: String, freeBytes: Int64) -> String? {
        guard freeBytes - reserveBytes < bytes else { return nil }
        return "Not enough room for \(job) on \(role): it needs about \(formatted(bytes)) "
            + "and \(formatted(max(freeBytes, 0))) is free. Free some space or choose another capture folder."
    }

    public static func formatted(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = bytes >= gigabyte ? [.useGB] : [.useMB]
        return formatter.string(fromByteCount: bytes)
    }
}
