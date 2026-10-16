import Foundation
import ImageIO
import UniformTypeIdentifiers
import CanonTetherCore

/// The filename template chosen in Preferences. Read at import time, so a change applies to the
/// very next shot.
enum NamingSettings {
    static let templateKey = "filenameTemplate"

    /// The saved template, or the timestamp default when none is set or the saved one is unusable —
    /// a bad pattern must never stop a frame from being saved.
    static var template: FilenameTemplate {
        guard let pattern = UserDefaults.standard.string(forKey: templateKey) else { return .timestamp }
        let template = FilenameTemplate(pattern)
        return template.problem == nil ? template : .timestamp
    }
}

/// The photographer's credit, as entered in Preferences.
enum CreditSettings {
    static let key = "captureCredit"

    static func load() -> CaptureCredit {
        guard let data = UserDefaults.standard.data(forKey: key),
              let credit = try? JSONDecoder().decode(CaptureCredit.self, from: data) else { return CaptureCredit() }
        return credit
    }

    static func save(_ credit: CaptureCredit) {
        guard let data = try? JSONEncoder().encode(credit) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

/// Writes the photographer's credit into a capture.
///
/// - JPEG and TIFF: merged into the file's own XMP with `CGImageDestinationCopyImageSource`, which
///   rewrites metadata without re-encoding a single pixel.
/// - RAW: a `.xmp` sidecar beside it. ImageIO cannot rewrite a CR2, and editing a RAW in place is
///   not a risk worth taking with a client's only copy; a sidecar is what Lightroom, Bridge and
///   Capture One read for RAW anyway.
///
/// Failures are logged and swallowed: credit is worth having, and never worth losing a shot over.
enum CaptureMetadataWriter {
    static let rawExtensions: Set<String> = ["cr2", "cr3", "crw"]

    /// The credit as ImageIO metadata, for writers that are producing a file anyway (merged stacks,
    /// HDR, developed timelapse frames). Nil when no credit has been entered.
    static func imageMetadata(capturedAt date: Date = Date()) -> CGImageMetadata? {
        guard let packet = CreditSettings.load().xmpPacket(capturedAt: date),
              let data = packet.data(using: .utf8) else { return nil }
        return CGImageMetadataCreateFromXMPData(data as CFData)
    }

    /// Adds a rendered image with the credit attached, for writers producing a file anyway (merged
    /// stacks and HDR, developed timelapse frames) — cheaper than rewriting the file afterwards.
    static func addImage(_ image: CGImage, to destination: CGImageDestination) {
        if let metadata = imageMetadata() {
            CGImageDestinationAddImageAndMetadata(destination, image, metadata, nil)
        } else {
            CGImageDestinationAddImage(destination, image, nil)
        }
    }

    /// Stamps one capture. Returns the sidecar's URL when one was written, so the caller can back
    /// it up alongside the image.
    @discardableResult
    static func stamp(_ url: URL, capturedAt date: Date = Date(), log: (String) -> Void = { _ in }) -> URL? {
        guard let packet = CreditSettings.load().xmpPacket(capturedAt: date) else { return nil }
        if isRaw(url) { return writeSidecar(packet, for: url, log: log) }
        embed(packet, in: url, log: log)
        return nil
    }

    /// Judged on the file's contents as well as its name: this folder has held CR2 data saved
    /// under a `.jpg` name, and that must still get a sidecar rather than a failed rewrite.
    static func isRaw(_ url: URL) -> Bool {
        if rawExtensions.contains(url.pathExtension.lowercased()) { return true }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source),
              let uti = UTType(type as String) else { return false }
        return uti.conforms(to: .rawImage)
    }

    static func sidecarURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("xmp")
    }

    private static func writeSidecar(_ packet: String, for url: URL, log: (String) -> Void) -> URL? {
        let sidecar = sidecarURL(for: url)
        // Never overwrite one: an existing sidecar may hold an editor's develop settings.
        guard !FileManager.default.fileExists(atPath: sidecar.path) else {
            log("credit: \(sidecar.lastPathComponent) already exists — left alone")
            return nil
        }
        do {
            try packet.write(to: sidecar, atomically: true, encoding: .utf8)
            return sidecar
        } catch {
            log("credit: couldn't write \(sidecar.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    private static func embed(_ packet: String, in url: URL, log: (String) -> Void) {
        guard let data = packet.data(using: .utf8),
              let metadata = CGImageMetadataCreateFromXMPData(data as CFData),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source) else {
            log("credit: couldn't read \(url.lastPathComponent) to add credit")
            return
        }
        // Hidden, beside the original: same volume so the swap is a rename, and invisible to the
        // gallery listing (which skips hidden files) for the moment it exists. It keeps the real
        // extension — ImageIO refuses to create a JPEG destination at a path not ending in one.
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".credit-" + url.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, type, 1, nil) else {
            log("credit: can't rewrite \(url.lastPathComponent)'s metadata")
            return
        }
        let options: [CFString: Any] = [
            kCGImageDestinationMetadata: metadata,
            kCGImageDestinationMergeMetadata: true,
        ]
        var error: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, &error) else {
            let reason = error?.takeRetainedValue().localizedDescription ?? "unknown error"
            log("credit: couldn't add credit to \(url.lastPathComponent): \(reason)")
            return
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } catch {
            log("credit: couldn't replace \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
