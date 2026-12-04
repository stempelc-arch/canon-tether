import XCTest
@testable import CanonTetherCore

final class CaptureSharpnessTests: XCTestCase {
    // MARK: Synthetic subjects

    /// A field of hard-edged squares in two tones — plenty of edges in every direction.
    static func pattern(size: Int = 160, low: Float = 0.2, high: Float = 0.8) -> LumaPlane {
        var v = [Float](repeating: 0, count: size * size)
        for y in 0..<size { for x in 0..<size {
            v[y * size + x] = ((x / 8 + y / 8) % 2 == 0) ? low : high
        } }
        return LumaPlane(width: size, height: size, values: v)
    }

    /// Box blur of `radius` along (dx, dy): motion blur when one-directional, defocus-ish when both.
    static func blurred(_ p: LumaPlane, radius: Int, dx: Int, dy: Int) -> LumaPlane {
        var out = p.values
        for y in 0..<p.height { for x in 0..<p.width {
            var sum: Float = 0, n: Float = 0
            for k in -radius...radius {
                let xx = x + k * dx, yy = y + k * dy
                guard xx >= 0, xx < p.width, yy >= 0, yy < p.height else { continue }
                sum += p.values[yy * p.width + xx]; n += 1
            }
            out[y * p.width + x] = sum / n
        } }
        return LumaPlane(width: p.width, height: p.height, values: out)
    }

    /// A lens's defocus is a disc. (A square box blur is not isotropic — it smears diagonals further
    /// than axes — and reads as directional, i.e. as motion.)
    static func defocused(_ p: LumaPlane, radius: Int) -> LumaPlane {
        var out = p.values
        for y in 0..<p.height { for x in 0..<p.width {
            var sum: Float = 0, n: Float = 0
            for dy in -radius...radius { for dx in -radius...radius where dx * dx + dy * dy <= radius * radius {
                let xx = x + dx, yy = y + dy
                guard xx >= 0, xx < p.width, yy >= 0, yy < p.height else { continue }
                sum += p.values[yy * p.width + xx]; n += 1
            } }
            out[y * p.width + x] = sum / n
        } }
        return LumaPlane(width: p.width, height: p.height, values: out)
    }

    // MARK: CaptureSharpness

    func testSharpBeatsDefocusedAndSmeared() throws {
        let sharp = try XCTUnwrap(CaptureSharpness.measure(Self.pattern()))
        let soft = try XCTUnwrap(CaptureSharpness.measure(Self.defocused(Self.pattern(), radius: 2)))
        let smeared = try XCTUnwrap(CaptureSharpness.measure(Self.blurred(Self.pattern(), radius: 3, dx: 1, dy: 0)))
        XCTAssertGreaterThan(sharp.value, soft.value)
        XCTAssertGreaterThan(sharp.value, smeared.value)
    }

    /// Smearing one way collapses that direction and leaves the others: isotropy falls well below
    /// the same subject's sharp reading. (Absolute isotropy also depends on the subject's own edge
    /// directions, which is why motion is judged against neighbouring shots, not a fixed number.)
    func testSmearLowersIsotropyAgainstTheSameSubject() throws {
        let sharp = try XCTUnwrap(CaptureSharpness.measure(Self.pattern()))
        let smeared = try XCTUnwrap(CaptureSharpness.measure(Self.blurred(Self.pattern(), radius: 3, dx: 1, dy: 0)))
        XCTAssertLessThan(smeared.isotropy / sharp.isotropy, SharpnessBaseline.motionIsotropyRatio)
    }

    /// The point of the measure being a ratio: a dim copy of the same sharp subject reads the same.
    /// (The old analyzer divided by mean², which made dark frames read *sharper*.)
    func testBrightnessDoesNotChangeTheReading() throws {
        let bright = try XCTUnwrap(CaptureSharpness.measure(Self.pattern(low: 0.2, high: 0.8)))
        let dim = try XCTUnwrap(CaptureSharpness.measure(Self.pattern(low: 0.05, high: 0.2)))
        XCTAssertEqual(bright.sharpness, dim.sharpness, accuracy: 0.03)
    }

    func testFlatRegionIsUnmeasurable() {
        let flat = LumaPlane(width: 100, height: 100, values: [Float](repeating: 0.4, count: 10_000))
        XCTAssertNil(CaptureSharpness.measure(flat))
    }

    // MARK: SharpnessBaseline

    typealias S = SharpnessBaseline.Sample

    func testScoreIsPercentOfTheRecentMedian() {
        let samples: [S] = Array(repeating: .value(0.6, isotropy: 0.9), count: 10) + [.value(0.45, isotropy: 0.9)]
        XCTAssertEqual(SharpnessBaseline.score(samples, at: 10), 75)
        XCTAssertEqual(SharpnessBaseline.score(samples, at: 9), 100)
    }

    func testSharperThanUsualCapsAt100() {
        let samples: [S] = Array(repeating: .value(0.5, isotropy: 0.9), count: 6) + [.value(0.9, isotropy: 0.9)]
        XCTAssertEqual(SharpnessBaseline.score(samples, at: 6), 100)
    }

    /// A run of blurred frames must not become the new normal: the median ignores them while they
    /// are a minority of the window.
    func testABurstOfBlurDoesNotMoveTheBaseline() {
        var samples: [S] = Array(repeating: .value(0.6, isotropy: 0.9), count: 12)
        samples += Array(repeating: .value(0.4, isotropy: 0.9), count: 4)
        XCTAssertEqual(SharpnessBaseline.score(samples, at: 15), 67)
    }

    func testNoVerdictWhileTheWindowIsUnmeasured() {
        let samples: [S] = [.value(0.6, isotropy: 0.9), .value(0.6, isotropy: 0.9), .pending, .value(0.6, isotropy: 0.9), .value(0.6, isotropy: 0.9), .value(0.6, isotropy: 0.9), .value(0.4, isotropy: 0.9)]
        XCTAssertNil(SharpnessBaseline.score(samples, at: 6))
        XCTAssertNil(SharpnessBaseline.score(samples, at: 2))
    }

    func testUnmeasurableShotScoresZeroAndIsSkippedInBaselines() {
        let samples: [S] = [.value(0.6, isotropy: 0.9), .unmeasurable, .value(0.6, isotropy: 0.9), .value(0.6, isotropy: 0.9), .value(0.6, isotropy: 0.9), .value(0.3, isotropy: 0.9)]
        XCTAssertEqual(SharpnessBaseline.score(samples, at: 1), 0)
        XCTAssertEqual(SharpnessBaseline.score(samples, at: 5), 50)
    }

    /// The first shots of a project borrow the ones after them rather than judging against nothing.
    func testEarlyShotsBorrowForwards() {
        let samples: [S] = [.value(0.3, isotropy: 0.9), .value(0.6, isotropy: 0.9), .value(0.6, isotropy: 0.9), .value(0.6, isotropy: 0.9), .value(0.6, isotropy: 0.9)]
        XCTAssertEqual(SharpnessBaseline.score(samples, at: 0), 50)
        XCTAssertFalse(SharpnessBaseline.awaitsMoreShots(samples, at: 0))
    }

    /// A shot is never its own baseline: a lone first shot compared with itself read 100% (Sharp),
    /// then flipped to Soft when the next shots arrived. It waits for real comparisons instead.
    func testEarlyShotsWaitForEnoughOthersInsteadOfJudgingThemselves() {
        let soft: S = .value(0.3, isotropy: 0.9), sharp: S = .value(0.6, isotropy: 0.9)
        XCTAssertNil(SharpnessBaseline.score([soft], at: 0))
        XCTAssertTrue(SharpnessBaseline.awaitsMoreShots([soft], at: 0))
        // Three others aren't enough; every shot in a four-shot project waits.
        let four: [S] = [soft, sharp, sharp, sharp]
        for i in four.indices {
            XCTAssertNil(SharpnessBaseline.score(four, at: i))
            XCTAssertTrue(SharpnessBaseline.awaitsMoreShots(four, at: i))
            XCTAssertFalse(SharpnessBaseline.isMotion(four, at: i))
        }
        // The fifth shot gives everyone four others, and the first verdict is the real one.
        XCTAssertEqual(SharpnessBaseline.score(four + [sharp], at: 0), 50)
        // Still being measured is not "waiting for more shots".
        XCTAssertFalse(SharpnessBaseline.awaitsMoreShots([soft, .pending, sharp, sharp, sharp], at: 0))
        XCTAssertFalse(SharpnessBaseline.awaitsMoreShots([.pending], at: 0))
    }

    func testMotionIsJudgedAgainstNeighbours() {
        let steady: [S] = Array(repeating: .value(0.6, isotropy: 0.6), count: 8)
        // Same low isotropy as its neighbours: that is the subject, not motion.
        XCTAssertFalse(SharpnessBaseline.isMotion(steady + [.value(0.4, isotropy: 0.6)], at: 8))
        XCTAssertTrue(SharpnessBaseline.isMotion(steady + [.value(0.4, isotropy: 0.45)], at: 8))
    }

    func testDependentsCoverTheWindowAfterAShot() {
        XCTAssertEqual(SharpnessBaseline.dependents(of: 50, count: 100), 50..<71)
        XCTAssertEqual(SharpnessBaseline.dependents(of: 3, count: 100), 0..<24)
        XCTAssertEqual(SharpnessBaseline.dependents(of: 95, count: 100), 95..<100)
    }

    // MARK: CanonAFInfo

    /// A minimal little-endian TIFF: IFD0 → Exif IFD → MakerNote IFD → AFInfo2 (tag 0x0026).
    static func tiff(afValues: [Int]) -> Data {
        var d = [UInt8](repeating: 0, count: 8)
        d[0] = 0x49; d[1] = 0x49; d[2] = 42; d[4] = 8
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        func u32(_ v: Int) -> [UInt8] { u16(v & 0xFFFF) + u16(v >> 16) }
        func ifd(_ tag: Int, type: Int, count: Int, value: Int) -> [UInt8] {
            u16(1) + u16(tag) + u16(type) + u32(count) + u32(value) + u32(0)
        }
        let ifd0 = 8, exif = ifd0 + 18, maker = exif + 18, af = maker + 18
        d += ifd(0x8769, type: 4, count: 1, value: exif)
        d += ifd(0x927C, type: 7, count: 2 * afValues.count, value: maker)
        d += ifd(0x0026, type: 3, count: afValues.count, value: af)
        for v in afValues { d += u16(v < 0 ? v + 0x10000 : v) }
        return Data(d)
    }

    /// Three points on a 6000×4000 sensor; the middle one in focus.
    static let threePoints: [Int] = {
        let n = 3
        var v = [0, 2, n, n, 6000, 4000, 6000, 4000]
        v += [200, 200, 200]           // widths
        v += [200, 200, 200]           // heights
        v += [-1000, 0, 1000]          // x from centre
        v += [500, 0, -500]            // y from centre, up positive
        v += [0b010]                   // in focus: point 1
        v += [0b111]                   // selected
        return v
    }()

    func testParsesInFocusPoints() throws {
        let info = try XCTUnwrap(CanonAFInfo.parse(Self.tiff(afValues: Self.threePoints)))
        XCTAssertEqual(info.sensorWidth, 6000)
        XCTAssertEqual(info.points, [CanonAFInfo.Point(x: 0, y: 0, width: 200, height: 200)])
    }

    /// Canon's Y points up; the displayed frame's points down. A point above centre on the sensor
    /// must land in the top half, and rotate correctly for a portrait frame.
    func testNormalisedRectsFollowOrientation() throws {
        var v = Self.threePoints
        v[v.count - 2] = 0b001  // in focus: point 0, at (-1000, +500) — up and to the left
        let info = try XCTUnwrap(CanonAFInfo.parse(Self.tiff(afValues: v)))
        let landscape = try XCTUnwrap(info.normalisedRects(orientation: 1).first)
        XCTAssertEqual(landscape.x + landscape.w / 2, 2000.0 / 6000, accuracy: 1e-9)
        XCTAssertEqual(landscape.y + landscape.h / 2, 1500.0 / 4000, accuracy: 1e-9)
        // Orientation 8: the camera was turned so its left edge is at the bottom.
        let portrait = try XCTUnwrap(info.normalisedRects(orientation: 8).first)
        XCTAssertEqual(portrait.x + portrait.w / 2, 1500.0 / 4000, accuracy: 1e-9)
        XCTAssertEqual(portrait.y + portrait.h / 2, 1 - 2000.0 / 6000, accuracy: 1e-9)
    }

    /// In an automatic AF mode with nothing reported in focus, "selected" is every point — no
    /// information about the subject, so no AF region.
    func testAllPointsSelectedMeansNoSubject() {
        var v = Self.threePoints
        v[v.count - 2] = 0
        XCTAssertNil(CanonAFInfo.parse(Self.tiff(afValues: v)))
    }

    func testGarbageIsNil() {
        XCTAssertNil(CanonAFInfo.parse(Data([1, 2, 3])))
        XCTAssertNil(CanonAFInfo.parse(Data(repeating: 0x49, count: 64)))
    }
}
