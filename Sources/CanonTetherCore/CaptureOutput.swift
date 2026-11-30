import Foundation

/// Pure parsing of gphoto2 shell output. Kept in the Foundation-only core so it's unit-testable
/// without linking the SwiftUI/AppKit app.
public enum CaptureOutput {
    /// All "Saving file as X" filenames in a command's output, in order. A single `wait-event`
    /// window can download more than one frame, and the marker can appear mid-line (right after an
    /// answered "Overwrite? [y|n]" prompt), so this scans by marker position, not per line.
    public static func savedFilenames(in output: String) -> [String] {
        var names: [String] = []
        var cursor = output.startIndex
        while let range = output.range(of: "Saving file as ", range: cursor..<output.endIndex) {
            let rest = output[range.upperBound...]
            let name = String(rest.prefix(while: { !$0.isNewline })).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { names.append(name) }
            cursor = range.upperBound
        }
        return names
    }

    /// Files the camera reported that gphoto2 deliberately left on the card — RAWs, when the
    /// shell runs with `--keep-raw` (Preferences → send only JPEGs). Two spellings, one per command:
    ///
    ///     FILEADDED IMG_0001.CR3 /store_00020001/DCIM/100EOSR5         (wait-event-and-download)
    ///     Keeping file /store_00020001/DCIM/100EOSR5/IMG_0001.CR3 on the camera   (capture-image-and-download)
    ///
    /// `--keep` prints that same "Keeping file" line *after* downloading a file too, so a name that
    /// was also saved is excluded — only what never reached the Mac counts. JPEGs are excluded as
    /// well: `--keep-raw` always downloads them.
    public static func filesLeftOnCamera(in output: String) -> [String] {
        let saved = Set(savedFilenames(in: output).map { ($0 as NSString).lastPathComponent })
        var names: [String] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            var name: String?
            if line.hasPrefix("FILEADDED ") {
                let parts = line.split(separator: " ")
                if parts.count >= 2 { name = String(parts[1]) }
            } else if let start = line.range(of: "Keeping file "), let end = line.range(of: " on the camera", range: start.upperBound..<line.endIndex) {
                name = (String(line[start.upperBound..<end.lowerBound]) as NSString).lastPathComponent
            }
            guard let name, !name.isEmpty, !isJPEG(name), !saved.contains(name), !names.contains(name) else { continue }
            names.append(name)
        }
        return names
    }

    /// Whether gphoto2's `--keep-raw` treats this file as a JPEG (and so downloads it).
    public static func isJPEG(_ name: String) -> Bool {
        ["jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased())
    }
}

/// Notices a camera shooting **RAW only** while the app is set to receive only JPEGs — the one
/// configuration in which nothing at all reaches the Mac, silently. Each RAW left on the card is
/// expected to be followed by its JPEG sibling (same camera name, `IMG_0001`); a RAW still unmatched
/// after `grace` seconds means the body isn't writing JPEGs.
public struct RawOnlyDetector {
    public var grace: TimeInterval
    private var pending: [String: Date] = [:]
    /// JPEGs already received. The two files of a pair are separate camera events and can land in
    /// separate polls in either order, so a RAW whose JPEG came *first* must not be flagged.
    private var receivedJPEGs: [String] = []

    public init(grace: TimeInterval = 12) { self.grace = grace }

    public mutating func keptOnCamera(_ name: String, at date: Date = Date()) {
        let base = Self.base(name)
        guard !receivedJPEGs.contains(base) else { return }
        if pending[base] == nil { pending[base] = date }
    }

    public mutating func received(_ name: String) {
        let base = Self.base(name)
        pending[base] = nil
        receivedJPEGs.append(base)
        if receivedJPEGs.count > 64 { receivedJPEGs.removeFirst(receivedJPEGs.count - 64) }
    }

    /// RAWs whose JPEG never came, oldest first. Reported once each: they are forgotten here.
    public mutating func overdue(at now: Date = Date()) -> [String] {
        let late = pending.filter { now.timeIntervalSince($0.value) >= grace }
        for key in late.keys { pending[key] = nil }
        return late.sorted { $0.value < $1.value }.map(\.key)
    }

    public mutating func reset() { pending.removeAll(); receivedJPEGs.removeAll() }

    static func base(_ name: String) -> String {
        ((name as NSString).lastPathComponent as NSString).deletingPathExtension.uppercased()
    }
}

/// Reads the body's `imageformat` value for JPEG-only transfer, which needs **RAW+JPEG**: RAW only
/// sends nothing to the Mac, and JPEG only keeps no RAW on the card — and the second is invisible
/// until after the shoot. libgphoto2 decodes Canon's quality codes only partly (the 1DX II lists
/// "L", "RAW + 0x50", bare "0xff"), so anything it can't name returns `.unknown` rather than a guess.
public enum ImageQualityCheck: Equatable {
    case rawAndJPEG, rawOnly, jpegOnly, unknown

    public static func classify(_ value: String) -> ImageQualityCheck {
        let v = value.trimmingCharacters(in: .whitespaces).lowercased()
        guard !v.isEmpty, !v.hasPrefix("0x") else { return .unknown }
        let hasRAW = v.contains("raw")
        if hasRAW { return v.contains("+") ? .rawAndJPEG : .rawOnly }
        // No RAW named. Only call it JPEG when the value plainly is one: a size letter or a named
        // JPEG/fine/normal quality — never HEIF, never something unrecognised.
        if v.contains("heif") || v.contains("hif") { return .unknown }
        let jpegWords = ["jpeg", "jpg", "fine", "normal", "large", "medium", "small"]
        if jpegWords.contains(where: v.contains) || ["l", "m", "s", "s1", "s2", "s3", "m1", "m2"].contains(v) {
            return .jpegOnly
        }
        return .unknown
    }
}
