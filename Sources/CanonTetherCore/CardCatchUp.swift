import Foundation

/// A file on the camera's card: `/store_00010001/DCIM/101CANON` + `DB4A0743.JPG`.
public struct CardFile: Equatable, Hashable, Codable, Sendable {
    /// The card folder, when known. A downloaded JPEG's folder isn't printed by gphoto2's
    /// `wait-event-and-download`, so it can be missing.
    public var folder: String?
    public var name: String

    public init(folder: String?, name: String) {
        self.folder = folder
        self.name = name
    }

    public var path: String? { folder.map { ($0.hasSuffix("/") ? $0 : $0 + "/") + name } }
}

/// Fetching the shots taken while the connection was down.
///
/// The app receives a frame only when the camera reports it at the moment it is taken. Anything
/// shot while the link is down — the camera asleep, the Mac on another network — stays on the card
/// and would never reach the Mac. Canon numbers files sequentially (`DB4A0743`, `DB4A0744`, …,
/// rolling into the next `1xxCANON` folder after 9999), so the newest card file this app has seen
/// is a high-water mark: on reconnect, every file at or past it that hasn't been received is a
/// shot that was missed.
///
/// Only files at or past the mark are considered, never the whole card. A card can hold thousands
/// of earlier shots, and a review screen flooded with yesterday's work is worse than no catch-up.
public enum CardCatchUp {
    /// A mark older than this belongs to an earlier shoot: catching up from it would fetch a day of
    /// pictures nobody asked for.
    public static let markLifetime: TimeInterval = 12 * 3600
    /// Upper bound on one catch-up. Past this something is off (a reformatted card numbering from
    /// an old mark), and the newest shots are the ones worth having.
    public static let maximumFetch = 500

    /// The 4-digit number Canon ends a file name with (`DB4A0743.JPG` → 743). nil for names that
    /// aren't card files — notably gphoto2's own `capt0000.jpg` for captures sent straight to RAM.
    public static func fileNumber(_ name: String) -> Int? {
        let base = (name as NSString).deletingPathExtension
        guard base.count >= 5, !base.lowercased().hasPrefix("capt") else { return nil }
        let digits = base.suffix(4)
        guard digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
        return Int(digits)
    }

    /// The DCF folder number (`101CANON` → 101, `/store_00010001/DCIM/100EOSR5` → 100).
    public static func folderNumber(_ folder: String) -> Int? {
        let last = folder.split(separator: "/").last.map(String.init) ?? folder
        let digits = last.prefix(3)
        guard digits.count == 3, digits.allSatisfy(\.isNumber) else { return nil }
        return Int(digits)
    }

    /// The store a folder sits on: `/store_00010001/DCIM/101CANON` → `/store_00010001`.
    public static func store(of folder: String) -> String? {
        guard let first = folder.split(separator: "/").first, first.hasPrefix("store_") else { return nil }
        return "/" + first
    }

    /// Whether `file` was taken at or after `mark`, in camera order. When either folder is unknown
    /// only the file numbers are compared.
    public static func isAtOrAfter(_ file: CardFile, _ mark: CardFile) -> Bool {
        guard let number = fileNumber(file.name), let markNumber = fileNumber(mark.name) else { return false }
        if let folder = file.folder.flatMap(folderNumber), let markFolder = mark.folder.flatMap(folderNumber),
           folder != markFolder {
            return folder > markFolder
        }
        return number >= markNumber
    }

    /// Later of two files in camera order, keeping a known folder when the later one has none.
    public static func later(_ a: CardFile?, _ b: CardFile) -> CardFile {
        guard let a else { return b }
        if a.name.uppercased() == b.name.uppercased() { return b.folder == nil ? a : b }
        guard isAtOrAfter(b, a) else { return a }
        if b.folder == nil, let folder = a.folder {
            // Same folder is the only safe assumption for a JPEG whose folder wasn't printed: the
            // camera only changes folder at a roll-over, and the next kept RAW will correct it.
            return CardFile(folder: folder, name: b.name)
        }
        return b
    }

    /// Card paths printed in gphoto2 output:
    ///
    ///     FILEADDED DB4A0743.CR3 /store_00010001/DCIM/101CANON                (wait-event)
    ///     Keeping file /store_00010001/DCIM/101CANON/DB4A0743.JPG on the camera (capture, --keep)
    public static func cardFiles(in output: String) -> [CardFile] {
        var files: [CardFile] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if let start = line.range(of: "FILEADDED ") {
                let parts = line[start.upperBound...].split(separator: " ")
                if parts.count >= 2 { files.append(CardFile(folder: String(parts[1]), name: String(parts[0]))) }
            } else if let start = line.range(of: "Keeping file "),
                      let end = line.range(of: " on the camera", range: start.upperBound..<line.endIndex) {
                let path = String(line[start.upperBound..<end.lowerBound]) as NSString
                files.append(CardFile(folder: path.deletingLastPathComponent, name: path.lastPathComponent))
            }
        }
        return files
    }

    /// Parses the gphoto2 shell's `ls`: folders end in `/`, files don't, padded into columns. Card
    /// names never contain spaces. The echoed command and the shell's prompt are skipped.
    public static func parseListing(_ output: String, command: String = "") -> (folders: [String], files: [String]) {
        let skip = Set(command.split(separator: " ").map(String.init))
        var folders: [String] = []
        var files: [String] = []
        for token in output.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
            if skip.contains(token) || token.hasPrefix("/") || token.contains("{") || token.contains("}")
                || token.contains(">") || token.contains("<") || token.hasPrefix("gphoto2") || token.hasPrefix("*") {
                continue
            }
            if token.hasSuffix("/"), token.count > 1 {
                let name = String(token.dropLast())
                if !folders.contains(name) { folders.append(name) }
            } else if (token as NSString).pathExtension.count >= 2, !files.contains(token) {
                files.append(token)
            }
        }
        return (folders, files)
    }

    /// The DCIM folders to look in: the mark's own and every later one. With no folder known,
    /// the two newest — enough for a roll-over during the gap.
    public static func foldersToSearch(_ folders: [String], mark: CardFile) -> [String] {
        let numbered = folders.compactMap { name in folderNumber(name).map { (name, $0) } }
            .sorted { $0.1 < $1.1 }
        if let markFolder = mark.folder.flatMap(folderNumber) {
            return numbered.filter { $0.1 >= markFolder }.map(\.0)
        }
        return numbered.suffix(2).map(\.0)
    }

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "cr2", "cr3", "crw", "heif", "hif", "tif", "tiff"]

    /// The shots taken at or after `mark` that haven't been received, oldest first.
    ///
    /// - `jpegOnly`: the session sends only JPEGs (RAWs stay on the card by design), so only JPEGs
    ///   count as missed. Otherwise every image the normal path would have downloaded.
    /// - `received`: card names already brought in, upper-cased.
    public static func missed(in listing: [(folder: String, files: [String])], after mark: CardFile,
                              received: Set<String>, jpegOnly: Bool) -> [CardFile] {
        var found: [CardFile] = []
        var seen = Set<String>()
        for (folder, files) in listing {
            for name in files {
                let ext = (name as NSString).pathExtension.lowercased()
                guard imageExtensions.contains(ext) else { continue }
                if jpegOnly, !["jpg", "jpeg"].contains(ext) { continue }
                let key = name.uppercased()
                // A second card slot recording a backup holds the same names: fetch each once.
                guard !received.contains(key), !seen.contains(key) else { continue }
                let file = CardFile(folder: folder, name: name)
                guard isAtOrAfter(file, mark) else { continue }
                seen.insert(key)
                found.append(file)
            }
        }
        found.sort { lhs, rhs in
            let lf = lhs.folder.flatMap(folderNumber) ?? 0, rf = rhs.folder.flatMap(folderNumber) ?? 0
            if lf != rf { return lf < rf }
            let ln = fileNumber(lhs.name) ?? 0, rn = fileNumber(rhs.name) ?? 0
            if ln != rn { return ln < rn }
            return lhs.name < rhs.name
        }
        return Array(found.suffix(maximumFetch))
    }
}

/// The newest card file seen and the names received, persisted so a relaunch mid-shoot can still
/// catch up.
public struct CardCatchUpState: Codable, Equatable, Sendable {
    public var mark: CardFile?
    public var updated: Date
    /// Upper-cased card names received since the mark was set; bounded.
    public var received: [String]

    public static let receivedLimit = 3000

    public init(mark: CardFile? = nil, updated: Date = .distantPast, received: [String] = []) {
        self.mark = mark
        self.updated = updated
        self.received = received
    }

    public func isFresh(now: Date = Date()) -> Bool {
        mark != nil && now.timeIntervalSince(updated) < CardCatchUp.markLifetime
    }

    /// Records a card file as seen. `wasReceived`: it reached the Mac (as opposed to a RAW left on
    /// the card by design, which only advances the mark).
    public mutating func note(_ file: CardFile, wasReceived: Bool, now: Date = Date()) {
        guard CardCatchUp.fileNumber(file.name) != nil else { return }
        if !isFresh(now: now) { received.removeAll(); mark = nil }
        mark = CardCatchUp.later(mark, file)
        updated = now
        if wasReceived {
            let key = file.name.uppercased()
            if !received.contains(key) { received.append(key) }
            if received.count > Self.receivedLimit { received.removeFirst(received.count - Self.receivedLimit) }
        }
    }
}

/// A catch-up in progress (`finished == false`: `done` of `total` fetched so far) or just ended.
public struct CatchUpProgress: Equatable, Sendable {
    public var done: Int
    public var total: Int
    public var finished: Bool

    public init(done: Int, total: Int, finished: Bool) {
        self.done = done
        self.total = total
        self.finished = finished
    }
}
