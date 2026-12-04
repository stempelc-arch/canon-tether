import Foundation

/// The culling state of one photo, held as macOS Finder tags on the file itself — the same scheme
/// the client-pick flag has always used, so star ratings and rejects survive project switches and
/// relaunches, and show (and filter) in Finder, with no sidecar to lose.
///
/// A pick and a reject are opposites, so setting one clears the other. A star rating is independent
/// of both, as in Lightroom: a rejected frame keeps its stars in case it is un-rejected.
public struct CullState: Equatable, Sendable {
    public var flagged = false
    public var rejected = false
    /// 0 = unrated, otherwise 1…5.
    public var rating = 0

    public init(flagged: Bool = false, rejected: Bool = false, rating: Int = 0) {
        self.flagged = flagged
        self.rejected = rejected
        self.rating = rating
    }

    public static let flagTag = "Flagged"
    public static let rejectTag = "Rejected"

    /// "1 Star" … "5 Stars": spelled out so they can be typed into a Finder search.
    public static func ratingTag(_ stars: Int) -> String { stars == 1 ? "1 Star" : "\(stars) Stars" }
    public static let ratingTags = (1...5).map(ratingTag)

    public init(tags: [String]) {
        flagged = tags.contains(Self.flagTag)
        rejected = tags.contains(Self.rejectTag)
        // Highest wins if a file somehow carries two (e.g. tagged by hand in Finder).
        rating = (1...5).last { tags.contains(Self.ratingTag($0)) } ?? 0
    }

    /// `tags` with this state's tags replaced, leaving every other tag (Sharp, Overexposed, a
    /// colour the photographer added in Finder) exactly where it was.
    public func applied(to tags: [String]) -> [String] {
        let owned = Set([Self.flagTag, Self.rejectTag] + Self.ratingTags)
        var result = tags.filter { !owned.contains($0) }
        if flagged { result.append(Self.flagTag) }
        if rejected { result.append(Self.rejectTag) }
        if rating > 0 { result.append(Self.ratingTag(rating)) }
        return result
    }

    public func togglingFlag() -> CullState {
        var next = self
        next.flagged.toggle()
        if next.flagged { next.rejected = false }
        return next
    }

    public func togglingReject() -> CullState {
        var next = self
        next.rejected.toggle()
        if next.rejected { next.flagged = false }
        return next
    }

    /// Pressing the rating a photo already has clears it, so one key both sets and undoes.
    public func rated(_ stars: Int) -> CullState {
        var next = self
        let clamped = min(max(stars, 0), 5)
        next.rating = clamped == rating ? 0 : clamped
        return next
    }
}

// MARK: - Colour: Finder and Lightroom

extension CullState {
    /// Finder's colour index for a tag this app owns: green for a pick, red for a reject, so they
    /// read at a glance in any Finder view. Nil for every other tag (ratings, Sharp, …), which keep
    /// whatever colour they already had.
    ///
    /// Finder's indices: 0 none, 1 grey, 2 green, 3 purple, 4 blue, 5 yellow, 6 red, 7 orange.
    public static func finderColor(for tag: String) -> Int? {
        switch tag {
        case flagTag: return 2
        case rejectTag: return 6
        default: return nil
        }
    }

    /// The Lightroom/Capture One colour label (`xmp:Label`) matching the Finder colour, so a pick is
    /// green and a reject red in both places. Nil when neither.
    ///
    /// Not `xmp:Rating = -1` for a reject, which is Bridge's convention: Lightroom would read it as
    /// the rating and the shot's stars would be lost.
    public var xmpLabel: String? {
        if flagged { return "Green" }
        if rejected { return "Red" }
        return nil
    }

    /// Labels this app writes, and so may remove. A label set some other way (a Blue from
    /// Lightroom, say) is never this app's to clear.
    public static let ownedXMPLabels: Set<String> = ["Green", "Red"]
}

/// Encodes Finder tags as they're stored on disk, colours included.
///
/// The `com.apple.metadata:_kMDItemUserTags` xattr holds each tag as `"Name\n<colour index>"`.
/// The public setter (`NSURL` + `.tagNamesKey`) takes names only and **writes every tag with colour
/// 0, stripping any colour already there** (measured), so the app writes this attribute itself.
public enum FinderTagCodec {
    public struct Tag: Equatable, Sendable {
        public var name: String
        public var color: Int
        public init(name: String, color: Int) { self.name = name; self.color = color }
    }

    public static func decode(_ raw: [String]) -> [Tag] {
        raw.map { entry in
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let color = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            return Tag(name: String(parts[0]), color: color)
        }
    }

    /// `names` as stored entries. Tags this app colours get their colour; every other tag keeps the
    /// colour it had in `previous` (one the photographer chose in Finder), or none.
    public static func encode(_ names: [String], previous: [String]) -> [String] {
        let before = Dictionary(decode(previous).map { ($0.name, $0.color) }, uniquingKeysWith: { a, _ in a })
        return names.map { name in
            let color = CullState.finderColor(for: name) ?? before[name] ?? 0
            return "\(name)\n\(color)"
        }
    }

    /// True when a pick or reject is stored without its colour — tagged before colours existed, or
    /// by another tool — so it should be rewritten.
    public static func needsRecolour(_ raw: [String]) -> Bool {
        decode(raw).contains { tag in
            CullState.finderColor(for: tag.name).map { $0 != tag.color } ?? false
        }
    }
}
