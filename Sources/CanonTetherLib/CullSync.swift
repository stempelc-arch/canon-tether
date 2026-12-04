import Foundation
import ImageIO
import CanonTetherCore

/// Finder tags read and written as stored, colours included.
///
/// `NSURL`'s `.tagNamesKey` setter writes every tag with colour 0 and strips any colour already
/// there (measured), so a green pick written through it is a plain grey tag. Every tag write in this
/// app goes through here instead.
enum FinderTags {
    static let attribute = "com.apple.metadata:_kMDItemUserTags"

    /// The stored entries, `"Name\n<colour>"`. Empty when the file has none.
    static func raw(_ url: URL) -> [String] {
        let size = getxattr(url.path, attribute, nil, 0, 0, 0)
        guard size > 0 else { return [] }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, attribute, $0.baseAddress, size, 0, 0) }
        guard read == size else { return [] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String] ?? []
    }

    static func names(_ url: URL) -> [String] {
        FinderTagCodec.decode(raw(url)).map(\.name)
    }

    /// Replaces the file's tags with `names`: picks green, rejects red, and every other tag keeps
    /// the colour it already had.
    static func write(_ names: [String], to url: URL) {
        setRaw(FinderTagCodec.encode(names, previous: raw(url)), on: url)
    }

    static func setRaw(_ entries: [String], on url: URL) {
        guard !entries.isEmpty else {
            removexattr(url.path, attribute, 0)
            return
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: entries, format: .binary,
                                                             options: 0) else { return }
        _ = data.withUnsafeBytes { setxattr(url.path, attribute, $0.baseAddress, data.count, 0, 0) }
    }
}

/// Carries a shot's cull state (pick, reject, stars) to everywhere it needs to be seen:
///
/// 1. **Finder** — tags on the file, picks green and rejects red.
/// 2. **Lightroom / Capture One / Bridge** — `xmp:Rating` for stars and `xmp:Label` Green/Red for
///    pick/reject: in a `.xmp` sidecar beside a RAW, embedded in a JPEG or TIFF. Finder tags are
///    invisible to all of those apps.
/// 3. **Backup drives** — the copy made when the shot landed predates the cull, and the backup
///    engine skips a file already there at the same size, so without this every pick made after
///    the shot landed would exist only on the working disk.
///
/// Every call runs on `FinderTagQueue`, so it can't interleave with the analysis store's own
/// read-modify-write of the same file's tags.
enum CullSync {

    /// Writes `state` everywhere. Only the XMP fields that changed from `previous` are written, so
    /// pressing F doesn't overwrite a rating set somewhere else, and vice versa.
    static func apply(_ state: CullState, previous: CullState, to url: URL, log: (String) -> Void = { _ in }) {
        // 1. Finder.
        let names = state.applied(to: FinderTags.names(url))
        FinderTags.write(names, to: url)

        // 2. XMP.
        let rewritten = writeXMP(state, rating: state.rating != previous.rating,
                                 label: state.xmpLabel != previous.xmpLabel, to: url, log: log)
        // An embedded rewrite swaps in a new file. Tags were seen to survive the swap, but they are
        // the photographer's picks: write them again rather than rely on it.
        if rewritten == url { FinderTags.write(names, to: url) }

        // 3. Backups.
        propagateToBackups(url, rewritten: rewritten)

        // 4. Google Drive. Only the file whose bytes changed goes up again: the sidecar for a RAW,
        // the image itself for an embed. Finder tags don't travel to Drive, so there is nothing else.
        if let rewritten { DriveSync.enqueue(rewritten, inProjectAt: CaptureLocation.directory) }
    }

    // MARK: XMP

    /// Returns the file it changed — the sidecar, or the image itself for an embed — or nil.
    @discardableResult
    static func writeXMP(_ state: CullState, rating: Bool, label: Bool, to url: URL,
                         log: (String) -> Void) -> URL? {
        guard rating || label else { return nil }
        if CaptureMetadataWriter.isRaw(url) {
            return writeSidecar(state, rating: rating, label: label, for: url, log: log)
        }
        return embed(state, rating: rating, label: label, in: url, log: log)
    }

    /// Applies the changed fields to `metadata` in place.
    ///
    /// `removal` is what clearing a field writes: removing the tag when editing a whole document
    /// (sidecar), or `kCFNull` when the metadata is a merge onto an image, which is ImageIO's
    /// documented way to delete a tag during a lossless merge.
    private static func edit(_ metadata: CGMutableImageMetadata, state: CullState, rating: Bool,
                             label: Bool, existingLabel: String?, mergeOnly: Bool) {
        func clear(_ path: String) {
            if mergeOnly {
                CGImageMetadataSetValueWithPath(metadata, nil, path as CFString, kCFNull)
            } else {
                CGImageMetadataRemoveTagWithPath(metadata, nil, path as CFString)
            }
        }
        if rating {
            if state.rating > 0 {
                CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Rating" as CFString,
                                                "\(state.rating)" as CFString)
            } else {
                clear("xmp:Rating")
            }
        }
        if label {
            if let value = state.xmpLabel {
                CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Label" as CFString, value as CFString)
            } else if let existingLabel, CullState.ownedXMPLabels.contains(existingLabel) {
                // Only a Green/Red this app would have written. A label chosen in Lightroom stays.
                clear("xmp:Label")
            }
        }
    }

    private static func writeSidecar(_ state: CullState, rating: Bool, label: Bool, for url: URL,
                                     log: (String) -> Void) -> URL? {
        let sidecar = CaptureMetadataWriter.sidecarURL(for: url)
        let metadata: CGMutableImageMetadata
        var originalTagCount = 0
        if FileManager.default.fileExists(atPath: sidecar.path) {
            // An existing sidecar may hold an editor's develop settings, so it is edited, never
            // replaced — and if it can't be read, it is left exactly as it is.
            guard let data = try? Data(contentsOf: sidecar),
                  let existing = parseXMP(data) else {
                log("cull: \(sidecar.lastPathComponent) couldn't be read — left alone, rating not written")
                return nil
            }
            originalTagCount = tagCount(existing)
            metadata = CGImageMetadataCreateMutableCopy(existing) ?? CGImageMetadataCreateMutable()
        } else {
            metadata = CGImageMetadataCreateMutable()
        }
        let existingLabel = CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Label" as CFString) as String?
        edit(metadata, state: state, rating: rating, label: label, existingLabel: existingLabel, mergeOnly: false)

        guard let output = CGImageMetadataCreateXMPData(metadata, nil) as Data?,
              let check = parseXMP(output) else {
            log("cull: couldn't build \(sidecar.lastPathComponent)")
            return nil
        }
        // Belt and braces for a sidecar someone else wrote: the result must still hold everything
        // it held before, give or take the two fields edited here.
        guard tagCount(check) >= originalTagCount - 2 else {
            log("cull: rewriting \(sidecar.lastPathComponent) would drop metadata — left alone")
            return nil
        }
        do {
            try output.write(to: sidecar, options: .atomic)
            return sidecar
        } catch {
            log("cull: couldn't write \(sidecar.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    private static func embed(_ state: CullState, rating: Bool, label: Bool, in url: URL,
                              log: (String) -> Void) -> URL? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source) else {
            log("cull: couldn't read \(url.lastPathComponent) to write its rating")
            return nil
        }
        let current = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        let existingLabel = current.flatMap {
            CGImageMetadataCopyStringValueWithPath($0, nil, "xmp:Label" as CFString) as String?
        }
        let changes = CGImageMetadataCreateMutable()
        edit(changes, state: state, rating: rating, label: label, existingLabel: existingLabel, mergeOnly: true)

        // Same lossless swap as the credit embed: hidden temporary beside the original, keeping its
        // extension (ImageIO won't create a JPEG at a path not ending in one).
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".cull-" + url.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, type, 1, nil) else {
            log("cull: can't rewrite \(url.lastPathComponent)'s metadata")
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationMetadata: changes,
            kCGImageDestinationMergeMetadata: true,
        ]
        var error: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, &error) else {
            log("cull: couldn't write \(url.lastPathComponent)'s rating: "
                + (error?.takeRetainedValue().localizedDescription ?? "unknown error"))
            return nil
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            return url
        } catch {
            log("cull: couldn't replace \(url.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    /// `CGImageMetadataCreateFromXMPData` returns nil for a document wrapped in `<?xpacket?>`
    /// (the trap noted for credit sidecars), so parse just the `<x:xmpmeta>` element.
    static func parseXMP(_ data: Data) -> CGImageMetadata? {
        if let direct = CGImageMetadataCreateFromXMPData(data as CFData) { return direct }
        guard let text = String(data: data, encoding: .utf8),
              let start = text.range(of: "<x:xmpmeta"),
              let end = text.range(of: "</x:xmpmeta>", range: start.upperBound..<text.endIndex),
              let inner = String(text[start.lowerBound..<end.upperBound]).data(using: .utf8) else { return nil }
        return CGImageMetadataCreateFromXMPData(inner as CFData)
    }

    private static func tagCount(_ metadata: CGImageMetadata) -> Int {
        (CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag])?.count ?? 0
    }

    // MARK: Backups

    /// Brings every mounted backup's copy of this shot up to date with its cull state.
    ///
    /// Detached: a sleeping USB drive must not hold up the tag queue, and through it the next press
    /// of F. Each step reads the *current* source when it runs, so if presses race the last one to
    /// run still writes the latest state.
    private static func propagateToBackups(_ url: URL, rewritten: URL?) {
        let destinations = BackupSettings.load()
        guard !destinations.isEmpty else { return }
        let project = CaptureLocation.directory
        Task.detached(priority: .utility) {
            if let rewritten {
                // Same size is no proof of same content here — a rating of 3 → 4 changes no length —
                // so the changed file replaces the backup's copy outright.
                _ = await CaptureBackup.mirror(rewritten, inProjectAt: project, to: destinations,
                                               replacingExisting: true)
            }
            let tags = FinderTags.raw(url)
            let relative = CaptureBackup.relativePath(of: url, inProjectAt: project)
            for destination in destinations {
                var isDirectory: ObjCBool = false
                // The `/Volumes` trap: an unmounted drive's root is absent, never something to write
                // under. Only an existing copy is tagged.
                guard FileManager.default.fileExists(atPath: destination.root.path, isDirectory: &isDirectory),
                      isDirectory.boolValue else { continue }
                let target = destination.root.appendingPathComponent(relative)
                guard FileManager.default.fileExists(atPath: target.path) else { continue }
                FinderTags.setRaw(tags, on: target)
            }
        }
    }
}
