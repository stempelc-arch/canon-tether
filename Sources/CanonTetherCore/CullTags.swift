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
