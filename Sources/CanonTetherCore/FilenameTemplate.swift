import Foundation

/// How a capture is named on disk, e.g. `{project}_{seq}` → "Smith Wedding_0042.CR2".
///
/// The sequence number is never stored anywhere: it is read back off the folder's own filenames
/// (`highestSequence`), so it survives relaunches, project switches and files deleted in Finder
/// without a counter that can drift out of step with what is actually there.
public struct FilenameTemplate: Equatable, Sendable {
    public let pattern: String

    public init(_ pattern: String) { self.pattern = pattern }

    /// The app's original naming, kept as the default so existing projects don't change style.
    /// `{stamp}` rather than `{date}-{time}`: `{date}` is now written for reading ("Nov 6 2026"),
    /// and the default has to stay the compact form that sorts in shooting order.
    public static let timestamp = FilenameTemplate("{stamp}")

    public enum Token: String, CaseIterable, Sendable {
        case project, seq, date, time, stamp, original

        public var placeholder: String { "{\(rawValue)}" }

        public var explanation: String {
            switch self {
            case .project: return "the capture folder's name"
            case .seq: return "a running number, 0001, 0002, …"
            case .date: return "date, Nov 6 2026"
            case .time: return "time, 143302"
            case .stamp: return "date and time, 20261106-143302"
            case .original: return "the camera's own name, IMG_1234"
            }
        }
    }

    /// Digits a sequence number is padded to. Wider numbers are written in full rather than wrapped.
    public static let sequenceDigits = 4

    public var usesSequence: Bool { pattern.contains(Token.seq.placeholder) }

    /// Why this pattern can't be used, or nil. A `/` would create subfolders and `:` is shown as `/`
    /// by Finder; a pattern that renders to nothing would name every shot ".CR2".
    public var problem: String? {
        if pattern.trimmingCharacters(in: .whitespaces).isEmpty { return "The name can't be empty." }
        if pattern.contains("/") || pattern.contains(":") { return "Names can't contain / or :." }
        if pattern.hasPrefix(".") { return "A name starting with . would be hidden in Finder." }
        // Braces mean "fill this in". Anything else in them used to be copied into the filename
        // literally, braces included — typing a project name as `{King Iso}` gave
        // "{King Iso}_0001.CR2" with no hint why. Point at the fix instead.
        if let unknown = unknownPlaceholders.first {
            return "\(unknown) isn't a placeholder. For your own text, type it without braces: "
                + "\(withoutUnknownBraces)."
        }
        return nil
    }

    /// `{…}` groups in the pattern that aren't one of the `Token` placeholders, in order.
    public var unknownPlaceholders: [String] {
        guard let regex = try? NSRegularExpression(pattern: "\\{[^{}]*\\}") else { return [] }
        let known = Set(Token.allCases.map(\.placeholder))
        return regex.matches(in: pattern, range: NSRange(pattern.startIndex..., in: pattern))
            .compactMap { Range($0.range, in: pattern).map { String(pattern[$0]) } }
            .filter { !known.contains($0) }
    }

    /// The pattern with the braces stripped from every unknown placeholder — what the photographer
    /// almost certainly meant (`{King Iso}_{seq}` → `King Iso_{seq}`).
    public var withoutUnknownBraces: String {
        var result = pattern
        for unknown in Set(unknownPlaceholders) {
            result = result.replacingOccurrences(of: unknown, with: String(unknown.dropFirst().dropLast()))
        }
        return result
    }

    /// The base name (no extension) for one capture.
    public func name(project: String, sequence: Int, date: Date, original: String) -> String {
        var result = pattern
        result = result.replacingOccurrences(of: Token.project.placeholder, with: Self.sanitized(project))
        result = result.replacingOccurrences(of: Token.seq.placeholder, with: Self.padded(sequence))
        result = result.replacingOccurrences(of: Token.date.placeholder, with: Self.dateFormatter.string(from: date))
        result = result.replacingOccurrences(of: Token.time.placeholder, with: Self.timeFormatter.string(from: date))
        result = result.replacingOccurrences(of: Token.stamp.placeholder,
                                             with: Self.compactDateFormatter.string(from: date) + "-"
                                                + Self.timeFormatter.string(from: date))
        result = result.replacingOccurrences(of: Token.original.placeholder, with: Self.sanitized(original))
        return result
    }

    /// The largest sequence number already used by names this template produced, or 0.
    ///
    /// `baseNames` are names with extensions (and any group-folder suffix) already removed. A name
    /// the template couldn't have produced is ignored, so a folder that switched templates part-way
    /// — or holds files from elsewhere — doesn't throw the numbering off.
    public func highestSequence(among baseNames: [String], project: String) -> Int {
        guard usesSequence, let regex = matcher(project: project) else { return 0 }
        var highest = 0
        for name in baseNames {
            let range = NSRange(name.startIndex..., in: name)
            guard let match = regex.firstMatch(in: name, range: range),
                  let seqRange = Range(match.range(withName: "seq"), in: name),
                  let value = Int(name[seqRange]) else { continue }
            highest = max(highest, value)
        }
        return highest
    }

    /// A regex matching this template's output, capturing the sequence. Literal text is escaped;
    /// the first `{seq}` is captured and any repeat must equal it.
    private func matcher(project: String) -> NSRegularExpression? {
        var regex = "^"
        var remaining = Substring(pattern)
        var capturedSequence = false
        while !remaining.isEmpty {
            if let token = Token.allCases.first(where: { remaining.hasPrefix($0.placeholder) }) {
                switch token {
                case .project: regex += NSRegularExpression.escapedPattern(for: Self.sanitized(project))
                case .seq:
                    regex += capturedSequence ? "\\k<seq>" : "(?<seq>\\d{\(Self.sequenceDigits),})"
                    capturedSequence = true
                // Either date style, so a folder shot before the change keeps its numbering.
                case .date: regex += "(?:\\d{8}|[A-Z][a-z]{2} \\d{1,2} \\d{4})"
                case .time: regex += "\\d{6}"
                case .stamp: regex += "\\d{8}-\\d{6}"
                case .original: regex += ".+?"
                }
                remaining = remaining.dropFirst(token.placeholder.count)
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(remaining.first!))
                remaining = remaining.dropFirst()
            }
        }
        // A collision suffix ("-2") may follow; it doesn't change which number the shot holds.
        regex += "(?:-\\d+)?$"
        return try? NSRegularExpression(pattern: regex)
    }

    static func padded(_ sequence: Int) -> String {
        let digits = String(max(sequence, 0))
        return String(repeating: "0", count: max(0, sequenceDigits - digits.count)) + digits
    }

    /// Folder names and camera names go into a filename, so they lose the two characters that
    /// can't appear in one.
    static func sanitized(_ text: String) -> String {
        text.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    /// "Nov 6 2026": readable at a glance in a filename. Doesn't sort by date — `{stamp}` does.
    private static let dateFormatter = formatter("MMM d yyyy")
    private static let compactDateFormatter = formatter("yyyyMMdd")
    private static let timeFormatter = formatter("HHmmss")

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }
}
