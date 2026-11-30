import XCTest
@testable import CanonTetherCore

/// Filename templates, culling tags and capture credit — the three pieces of "what a delivered
/// file carries" that don't need a camera to check.
final class CaptureNamingTests: XCTestCase {

    private let date: Date = {
        var parts = DateComponents()
        parts.year = 2026; parts.month = 9; parts.day = 16
        parts.hour = 14; parts.minute = 33; parts.second = 2
        return Calendar.current.date(from: parts)!
    }()

    // MARK: - FilenameTemplate

    func testDefaultTemplateMatchesTheOriginalTimestampNames() {
        let name = FilenameTemplate.timestamp.name(project: "x", sequence: 1, date: date, original: "IMG_1")
        XCTAssertEqual(name, "20260916-143302")
    }

    func testProjectAndSequence() {
        let template = FilenameTemplate("{project}_{seq}")
        XCTAssertEqual(template.name(project: "Client Shoot", sequence: 42, date: date, original: "IMG_1"),
                       "Client Shoot_0042")
        XCTAssertEqual(template.name(project: "A", sequence: 12345, date: date, original: ""), "A_12345")
    }

    func testOriginalAndSanitising() {
        let template = FilenameTemplate("{project}-{original}")
        XCTAssertEqual(template.name(project: "a/b:c", sequence: 1, date: date, original: "IMG_0001"),
                       "a-b-c-IMG_0001")
    }

    func testHighestSequenceReadsOnlyNamesTheTemplateProduced() {
        let template = FilenameTemplate("{project}_{seq}")
        let names = ["Client_0001", "Client_0007", "Client_0003-2", "Other_0099",
                     "20260916-143302", "Client_12", "Client_0010 extra"]
        XCTAssertEqual(template.highestSequence(among: names, project: "Client"), 7)
    }

    func testHighestSequenceEscapesRegexCharactersInProjectNames() {
        let template = FilenameTemplate("{project}_{seq}")
        XCTAssertEqual(template.highestSequence(among: ["Smith (2026)_0004", "Smith 2026_0009"],
                                                project: "Smith (2026)"), 4)
    }

    func testHighestSequenceWithDateTokens() {
        let template = FilenameTemplate("{date}_{seq}")
        XCTAssertEqual(template.highestSequence(among: ["20260916_0003", "2026_0050"], project: ""), 3)
        // Both the readable date and the older compact one count, so a folder keeps its numbering.
        XCTAssertEqual(template.highestSequence(among: ["Sep 16 2026_0005", "20260915_0002"], project: ""), 5)
    }

    func testDateIsReadable() {
        XCTAssertEqual(FilenameTemplate("King Iso_{date}_{seq}").name(project: "", sequence: 1, date: date, original: ""),
                       "King Iso_Sep 16 2026_0001")
    }

    func testTemplateWithoutSequenceReportsZero() {
        XCTAssertFalse(FilenameTemplate.timestamp.usesSequence)
        XCTAssertEqual(FilenameTemplate.timestamp.highestSequence(among: ["20260916-143302"], project: ""), 0)
    }

    func testProblems() {
        XCTAssertNil(FilenameTemplate("{project}_{seq}").problem)
        XCTAssertNotNil(FilenameTemplate("  ").problem)
        XCTAssertNotNil(FilenameTemplate("a/{seq}").problem)
        XCTAssertNotNil(FilenameTemplate("a:{seq}").problem)
        XCTAssertNotNil(FilenameTemplate(".{seq}").problem)
    }

    func testUnknownPlaceholderIsAProblemWithAFix() {
        let template = FilenameTemplate("{King Iso}_{seq}")
        XCTAssertEqual(template.unknownPlaceholders, ["{King Iso}"])
        XCTAssertEqual(template.withoutUnknownBraces, "King Iso_{seq}")
        XCTAssertNotNil(template.problem)
        XCTAssertNil(FilenameTemplate(template.withoutUnknownBraces).problem)
        // Known placeholders are left alone, and plain text has nothing to flag.
        XCTAssertEqual(FilenameTemplate("{project}_{date}-{time}_{original}").unknownPlaceholders, [])
        XCTAssertEqual(FilenameTemplate("{Project}_{seq}").withoutUnknownBraces, "Project_{seq}")
    }

    // MARK: - CullState

    func testPicksAreGreenAndRejectsRedOtherColoursKept() {
        let previous = ["Sharp\n4", "Flagged\n0", "3 Stars\n0"]
        let encoded = FinderTagCodec.encode(["Sharp", "Flagged", "3 Stars", "Rejected"], previous: previous)
        XCTAssertEqual(encoded, ["Sharp\n4", "Flagged\n2", "3 Stars\n0", "Rejected\n6"])
        XCTAssertTrue(FinderTagCodec.needsRecolour(previous))
        XCTAssertFalse(FinderTagCodec.needsRecolour(encoded))
        XCTAssertEqual(FinderTagCodec.decode(["Flagged\n2", "Plain"]),
                       [.init(name: "Flagged", color: 2), .init(name: "Plain", color: 0)])
    }

    func testLightroomLabelsMatchTheFinderColours() {
        XCTAssertEqual(CullState(flagged: true).xmpLabel, "Green")
        XCTAssertEqual(CullState(rejected: true, rating: 3).xmpLabel, "Red")
        XCTAssertNil(CullState(rating: 5).xmpLabel)
        XCTAssertEqual(CullState.ownedXMPLabels, ["Green", "Red"])
    }

    func testParsesTags() {
        let state = CullState(tags: ["Sharp", "Flagged", "3 Stars"])
        XCTAssertEqual(state, CullState(flagged: true, rejected: false, rating: 3))
        XCTAssertEqual(CullState(tags: ["1 Star", "4 Stars"]).rating, 4)
        XCTAssertEqual(CullState(tags: []).rating, 0)
    }

    func testApplyingLeavesOtherTagsAlone() {
        let tags = ["Sharp", "Flagged", "2 Stars", "Red"]
        let updated = CullState(tags: tags).rated(5).applied(to: tags)
        XCTAssertEqual(Set(updated), ["Sharp", "Flagged", "5 Stars", "Red"])
    }

    func testPickAndRejectAreExclusive() {
        let rejected = CullState(flagged: true).togglingReject()
        XCTAssertTrue(rejected.rejected)
        XCTAssertFalse(rejected.flagged)
        let picked = rejected.togglingFlag()
        XCTAssertTrue(picked.flagged)
        XCTAssertFalse(picked.rejected)
    }

    func testRejectKeepsTheRating() {
        XCTAssertEqual(CullState(rating: 4).togglingReject().rating, 4)
    }

    func testSameRatingTwiceClearsIt() {
        XCTAssertEqual(CullState(rating: 3).rated(3).rating, 0)
        XCTAssertEqual(CullState(rating: 3).rated(5).rating, 5)
        XCTAssertEqual(CullState(rating: 3).rated(0).rating, 0)
    }

    func testOneStarIsSingular() {
        XCTAssertEqual(CullState.ratingTag(1), "1 Star")
        XCTAssertEqual(CullState.ratingTag(2), "2 Stars")
    }

    // MARK: - CaptureCredit

    func testBlankCreditWritesNothing() {
        XCTAssertNil(CaptureCredit().xmpPacket(capturedAt: date))
        XCTAssertNil(CaptureCredit(creator: "   ").xmpPacket(capturedAt: date))
    }

    func testCopyrightIsDerivedFromCreatorAndYear() {
        XCTAssertEqual(CaptureCredit(creator: "Jo Bloggs").copyrightNotice(year: 2026), "© 2026 Jo Bloggs")
        XCTAssertEqual(CaptureCredit(creator: "Jo", copyright: "Studio Ltd").copyrightNotice(year: 2026),
                       "Studio Ltd")
    }

    func testPacketCarriesEveryFieldEscaped() throws {
        let credit = CaptureCredit(creator: "Smith & Jones", email: "a@b.com",
                                   website: "https://x.com", usageTerms: "No <resale>")
        let packet = try XCTUnwrap(credit.xmpPacket(capturedAt: date))
        XCTAssertTrue(packet.contains("<rdf:li>Smith &amp; Jones</rdf:li>"))
        XCTAssertTrue(packet.contains("© 2026 Smith &amp; Jones"))
        XCTAssertTrue(packet.contains("<Iptc4xmpCore:CiEmailWork>a@b.com</Iptc4xmpCore:CiEmailWork>"))
        XCTAssertTrue(packet.contains("<Iptc4xmpCore:CiUrlWork>https://x.com</Iptc4xmpCore:CiUrlWork>"))
        XCTAssertTrue(packet.contains("No &lt;resale&gt;"))
        // Well-formed: the packet must parse as XML or every reader rejects it outright.
        XCTAssertNoThrow(try XMLDocument(xmlString: packet))
        // ImageIO refuses a document wrapped in <?xpacket?>, so it must not carry one.
        XCTAssertFalse(packet.contains("xpacket"))
    }
}
