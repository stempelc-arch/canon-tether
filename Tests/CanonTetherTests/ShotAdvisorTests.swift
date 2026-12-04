import XCTest
import Foundation
@testable import CanonTetherCore

final class ShotAdvisorTests: XCTestCase {
    typealias A = ShotAdvisor

    // Third-stop lists as this body reports them.
    static let isos = ["Auto", "100", "125", "160", "200", "250", "320", "400", "500", "640", "800", "1000",
                       "1250", "1600", "2000", "2500", "3200", "4000", "5000", "6400", "8000", "10000",
                       "12800", "16000", "20000", "25600", "32000", "40000", "51200"]
    static let shutters = ["30", "25", "20", "15", "13", "10", "8", "6", "5", "4", "3.2", "2.5", "2", "1.6",
                           "1.3", "1", "0.8", "0.6", "0.5", "0.4", "0.3", "1/4", "1/5", "1/6", "1/8", "1/10",
                           "1/13", "1/15", "1/20", "1/25", "1/30", "1/40", "1/50", "1/60", "1/80", "1/100",
                           "1/125", "1/160", "1/200", "1/250", "1/320", "1/400", "1/500", "1/640", "1/800",
                           "1/1000", "1/1250", "1/1600", "1/2000", "1/2500", "1/3200", "1/4000", "1/5000",
                           "1/6400", "1/8000"]
    static let apertures = ["1.8", "2", "2.2", "2.5", "2.8", "3.2", "3.5", "4", "4.5", "5", "5.6", "6.3",
                            "7.1", "8", "9", "10", "11", "13", "14", "16", "18", "20", "22"]

    static func camera(iso: String, shutter: String, aperture: String, mode: String? = "Manual") -> A.Camera {
        A.Camera(settings: [
            CameraSetting(path: ExposureGrid.isoPath, label: "ISO Speed", current: iso, choices: isos, readOnly: false),
            CameraSetting(path: ExposureGrid.shutterPath, label: "Shutter Speed", current: shutter, choices: shutters, readOnly: false),
            CameraSetting(path: ExposureGrid.aperturePath, label: "Aperture", current: aperture, choices: apertures, readOnly: false),
            CameraSetting(path: A.exposureCompensationPath, label: "Exposure Compensation", current: "0",
                          choices: ["-3", "-2.6", "-2.3", "-2", "-1.6", "-1.3", "-1", "-0.6", "-0.3", "0",
                                    "0.3", "0.6", "1", "1.3", "1.6", "2", "2.3", "2.6", "3"], readOnly: false)
        ], mode: mode)
    }

    /// An exposure result whose median sits `stops` from middle grey.
    static func exposure(stops: Double, highlight: Double = 0, shadow: Double = 0, nearWhite: Double = 0) -> ExposureResult {
        // Inverse of ExposureAnalyzer.offset: linear 0.18·2^stops, sRGB-encoded.
        let linear = min(0.18 * pow(2, stops), 1)
        let encoded = linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
        return ExposureResult(cachedHighlightClip: highlight, shadowClip: shadow, nearWhite: nearWhite, median: encoded,
                              highlightClipLimit: 0.02, shadowClipLimit: 0.05, nearWhiteLimit: 0.10)
    }

    static func shot(_ iso: Double, _ t: Double, _ n: Double, focal: Double? = 85, flash: Bool = false) -> A.ShotExposure {
        A.ShotExposure(iso: iso, shutterSeconds: t, fNumber: n, focalLength: focal, flashFired: flash)
    }

    func value(_ advice: A.Advice, _ path: String) -> String? { advice.changes.first { $0.path == path }?.to }

    func testWellExposedSharpShotNeedsNothing() {
        let advice = A.advise(shot: Self.shot(800, 1.0 / 125, 4),
                              measured: .init(exposure: Self.exposure(stops: 0), focus: FocusResult(score: 98, verdict: .sharp, peak: nil)),
                              camera: Self.camera(iso: "800", shutter: "1/125", aperture: "4"))
        XCTAssertTrue(advice.changes.isEmpty)
        XCTAssertTrue(advice.notes.isEmpty)
    }

    /// A shot `stops` darker (−) or brighter (+) than the photographer's recent ones.
    static func drifted(_ stops: Double) -> A.Measurements { .init(exposure: exposure(stops: 0), drift: stops) }

    func testDarkerThanRecentShotsBrightensShutterBeforeISO() {
        // Two stops dark at 1/500: shutter can slow to 1/125 (still faster than 1/85) before ISO moves.
        let advice = A.advise(shot: Self.shot(400, 1.0 / 500, 4), measured: Self.drifted(-2),
                              camera: Self.camera(iso: "400", shutter: "1/500", aperture: "4"))
        XCTAssertEqual(value(advice, ExposureGrid.shutterPath), "1/125")
        XCTAssertNil(value(advice, ExposureGrid.isoPath))
        XCTAssertNil(value(advice, ExposureGrid.aperturePath))
        XCTAssertEqual(advice.achievedShift, 2, accuracy: 0.1)
    }

    func testDarkerStopsAtHandheldLimitThenUsesISO() {
        let advice = A.advise(shot: Self.shot(400, 1.0 / 100, 4), measured: Self.drifted(-2),
                              camera: Self.camera(iso: "400", shutter: "1/100", aperture: "4"))
        // 1/85 handheld: 1/100 is already the slowest third-stop value at or faster than that.
        XCTAssertNil(value(advice, ExposureGrid.shutterPath))
        XCTAssertEqual(value(advice, ExposureGrid.isoPath), "1600")
    }

    func testSmallDriftIsIgnored() {
        let advice = A.advise(shot: Self.shot(400, 1.0 / 125, 4), measured: Self.drifted(-0.4),
                              camera: Self.camera(iso: "400", shutter: "1/125", aperture: "4"))
        XCTAssertTrue(advice.isEmpty)
    }

    func testLowKeyFrameIsNotCalledUnderexposed() {
        // The real failure: median near black, shadows crushed, lit subject reaching the upper tones.
        let lowKey = Self.exposure(stops: -5, shadow: 0.4)
        let advice = A.advise(shot: Self.shot(3200, 1.0 / 125, 5.6),
                              measured: .init(exposure: lowKey, brightestLevel: 0.7),
                              camera: Self.camera(iso: "3200", shutter: "1/125", aperture: "5.6"))
        XCTAssertTrue(advice.changes.isEmpty, "\(advice.changes)")
        XCTAssertFalse(advice.notes.contains { $0.topic == .noise })
    }

    func testFrameWithNothingLitIsBrightenedOneStop() {
        let advice = A.advise(shot: Self.shot(800, 1.0 / 125, 4),
                              measured: .init(exposure: Self.exposure(stops: -6, shadow: 0.8), brightestLevel: 0.12),
                              camera: Self.camera(iso: "800", shutter: "1/125", aperture: "4"))
        XCTAssertEqual(advice.requestedShift, 1, accuracy: 0.01)
        // Shutter first, as far as the 85 mm handheld limit allows, then ISO for the rest.
        XCTAssertEqual(value(advice, ExposureGrid.shutterPath), "1/100")
        XCTAssertEqual(value(advice, ExposureGrid.isoPath), "1250")
    }

    func testBlownHighlightsLowerISOFirst() {
        let advice = A.advise(shot: Self.shot(800, 1.0 / 125, 4),
                              measured: .init(exposure: Self.exposure(stops: 1, highlight: 0.12)),
                              camera: Self.camera(iso: "800", shutter: "1/125", aperture: "4"))
        XCTAssertEqual(value(advice, ExposureGrid.isoPath), "400")
        XCTAssertNil(value(advice, ExposureGrid.shutterPath))
    }

    func testMotionBlurBuysShutterSpeedWithISO() {
        let focus = FocusResult(score: 60, verdict: .soft, peak: nil, motionBlur: true)
        let advice = A.advise(shot: Self.shot(3200, 1.0 / 125, 2.8),
                              measured: .init(exposure: Self.exposure(stops: 0), focus: focus),
                              camera: Self.camera(iso: "3200", shutter: "1/125", aperture: "2.8"))
        XCTAssertEqual(value(advice, ExposureGrid.shutterPath), "1/250")
        XCTAssertEqual(value(advice, ExposureGrid.isoPath), "6400")
        XCTAssertTrue(advice.notes.contains { $0.topic == .motion })
    }

    func testShutterNeverPassesFlashSync() {
        let focus = FocusResult(score: 60, verdict: .soft, peak: nil, motionBlur: true)
        let advice = A.advise(shot: Self.shot(400, 1.0 / 200, 8),
                              measured: .init(exposure: Self.exposure(stops: 0), focus: focus),
                              camera: Self.camera(iso: "400", shutter: "1/200", aperture: "8"))
        XCTAssertEqual(value(advice, ExposureGrid.shutterPath), "1/250")
    }

    func testAlreadyPastSyncMayGoFaster() {
        let focus = FocusResult(score: 60, verdict: .soft, peak: nil, motionBlur: true)
        let advice = A.advise(shot: Self.shot(400, 1.0 / 500, 8),
                              measured: .init(exposure: Self.exposure(stops: 0), focus: focus),
                              camera: Self.camera(iso: "400", shutter: "1/500", aperture: "8"))
        XCTAssertEqual(value(advice, ExposureGrid.shutterPath), "1/1000")
    }

    func testOutOfRangeAsksForLight() {
        // Three stops darker than the look, already at the handheld limit, the ISO limit and wide open.
        let advice = A.advise(shot: Self.shot(6400, 1.0 / 100, 1.8), measured: Self.drifted(-3),
                              camera: Self.camera(iso: "6400", shutter: "1/100", aperture: "1.8"))
        XCTAssertTrue(advice.changes.isEmpty)
        XCTAssertTrue(advice.notes.contains { $0.topic == .light && $0.title == "Add light" })
        XCTAssertTrue(advice.notes.contains { $0.topic == .noise })
    }

    func testDarkHighISOShotWarnsAboutNoiseAfterLift() {
        let advice = A.advise(shot: Self.shot(3200, 1.0 / 125, 2.8), measured: Self.drifted(-2),
                              camera: Self.camera(iso: "3200", shutter: "1/125", aperture: "2.8"))
        let noise = advice.notes.first { $0.topic == .noise }
        XCTAssertNotNil(noise)
        XCTAssertTrue(noise!.detail.contains("12800"), noise!.detail)
    }

    func testDialTurnedSinceTheShotIsCredited() {
        // Shot two stops dark at ISO 400; the photographer has since gone to ISO 1600.
        let advice = A.advise(shot: Self.shot(400, 1.0 / 125, 4), measured: Self.drifted(-2),
                              camera: Self.camera(iso: "1600", shutter: "1/125", aperture: "4"))
        XCTAssertTrue(advice.changes.isEmpty, "\(advice.changes)")
    }

    func testAperturePriorityUsesExposureCompensation() {
        let advice = A.advise(shot: Self.shot(400, 1.0 / 125, 4), measured: Self.drifted(-1),
                              camera: Self.camera(iso: "400", shutter: "1/125", aperture: "4", mode: "AV"))
        XCTAssertEqual(advice.changes.map(\.path), [A.exposureCompensationPath])
        XCTAssertEqual(value(advice, A.exposureCompensationPath), "1")
    }

    func testAutoISOInManualUsesExposureCompensation() {
        let advice = A.advise(shot: Self.shot(400, 1.0 / 125, 4), measured: Self.drifted(1),
                              camera: Self.camera(iso: "Auto", shutter: "1/125", aperture: "4"))
        XCTAssertEqual(value(advice, A.exposureCompensationPath), "-1")
    }

    // MARK: ExposureDrift

    func testDriftNeedsHistoryAndRespectsResets() {
        typealias S = ExposureDrift.Sample
        let k = -3.0
        var samples = [S(key: k, reset: false), S(key: k + 0.1, reset: false), S(key: k - 1, reset: false)]
        XCTAssertNil(ExposureDrift.drift(samples, at: 1))
        XCTAssertEqual(ExposureDrift.drift(samples, at: 2)!, -1.05, accuracy: 0.06)
        // The photographer brightens a stop: a new look, no complaint, and the next shot is judged
        // against it rather than against the old one.
        samples += [S(key: k + 1, reset: true), S(key: k + 1, reset: false), S(key: k + 1.05, reset: false)]
        XCTAssertNil(ExposureDrift.drift(samples, at: 3))
        XCTAssertNil(ExposureDrift.drift(samples, at: 4))
        XCTAssertEqual(ExposureDrift.drift(samples, at: 5)!, 0.05, accuracy: 0.01)
    }

    func testDriftAnchorIgnoresOneOddFrame() {
        typealias S = ExposureDrift.Sample
        let samples = [S(key: -3, reset: false), S(key: -6, reset: false), S(key: -3, reset: false), S(key: -3, reset: false)]
        XCTAssertEqual(ExposureDrift.drift(samples, at: 3)!, 0, accuracy: 0.01)
    }

    func testANewLightLevelBecomesTheNorm() {
        typealias S = ExposureDrift.Sample
        var samples = Array(repeating: S(key: -4, reset: false), count: 5)
        samples += Array(repeating: S(key: -3, reset: false), count: 5)
        XCTAssertEqual(ExposureDrift.drift(samples, at: 5)!, 1, accuracy: 0.01)
        XCTAssertEqual(ExposureDrift.drift(samples, at: 6)!, 1, accuracy: 0.01)
        XCTAssertEqual(ExposureDrift.drift(samples, at: 8)!, 0, accuracy: 0.01)
    }

    func testClippedKeyIsUnmeasurable() {
        XCTAssertNil(ExposureDrift.key(percentile95: 0.99))
        XCTAssertEqual(ExposureDrift.key(percentile95: 0.4613)!, log2(0.18), accuracy: 0.02)
    }

    // MARK: Grade (Good Shots Only)

    static func levelled(_ e: ExposureResult, focus: FocusResult? = FocusResult(score: 95, verdict: .sharp, peak: nil),
                         brightest: Double = 0.7, drift: Double? = nil) -> A.Measurements {
        .init(exposure: e, focus: focus, brightestLevel: brightest, drift: drift)
    }

    func testGradeGoodShot() {
        XCTAssertEqual(A.grade(shot: Self.shot(800, 1.0 / 125, 4), measured: Self.levelled(Self.exposure(stops: 0))), .good)
    }

    func testGradeLowKeyShotIsGood() {
        XCTAssertEqual(A.grade(shot: Self.shot(3200, 1.0 / 125, 5.6),
                               measured: Self.levelled(Self.exposure(stops: -5, shadow: 0.4))), .good)
    }

    func testGradeFailures() {
        let shot = Self.shot(800, 1.0 / 125, 4)
        XCTAssertEqual(A.grade(shot: shot, measured: Self.levelled(Self.exposure(stops: 0, highlight: 0.08))), .bad(["Highlights blown"]))
        XCTAssertEqual(A.grade(shot: shot, measured: Self.levelled(Self.exposure(stops: 0),
                                                                   focus: FocusResult(score: 60, verdict: .soft, peak: nil, motionBlur: true))),
                       .bad(["Motion blur"]))
        XCTAssertEqual(A.grade(shot: shot, measured: Self.levelled(Self.exposure(stops: 0),
                                                                   focus: FocusResult(score: 74, verdict: .borderline, peak: nil))),
                       .bad(["Focus slightly soft"]))
        XCTAssertEqual(A.grade(shot: shot, measured: Self.levelled(Self.exposure(stops: -6), brightest: 0.1)), .bad(["Very dark"]))
        XCTAssertEqual(A.grade(shot: shot, measured: Self.levelled(Self.exposure(stops: 0), drift: -1.7)),
                       .bad(["Darker than your last shots"]))
        XCTAssertEqual(A.grade(shot: Self.shot(12800, 1.0 / 125, 4), measured: Self.levelled(Self.exposure(stops: 0))), .bad(["Noise"]))
    }

    func testGradeSmallDriftIsOnlyANotice() {
        XCTAssertEqual(A.grade(shot: Self.shot(800, 1.0 / 125, 4), measured: Self.levelled(Self.exposure(stops: 0), drift: 1.1)), .good)
    }

    func testGradePending() {
        let shot = Self.shot(800, 1.0 / 125, 4)
        XCTAssertEqual(A.grade(shot: shot, measured: .init(exposure: Self.exposure(stops: 0), brightestLevel: 0.7)), .pending)
        XCTAssertEqual(A.grade(shot: shot, measured: .init(exposure: Self.exposure(stops: 0), brightestLevel: 0.7),
                               focusAwaitingShots: true), .good)
        // A failure is enough; the outstanding focus reading needn't arrive first.
        XCTAssertTrue(A.grade(shot: shot, measured: .init(exposure: Self.exposure(stops: 0, highlight: 0.2), brightestLevel: 0.9)).isBad)
    }

    func testEveryProposedValueIsACameraChoice() {
        for stops in stride(from: -3.0, through: 3.0, by: 1.0 / 3) {
            let advice = A.advise(shot: Self.shot(800, 1.0 / 160, 4),
                                  measured: Self.drifted(stops),
                                  camera: Self.camera(iso: "800", shutter: "1/160", aperture: "4"))
            for change in advice.changes {
                let choices = Self.camera(iso: "800", shutter: "1/160", aperture: "4").setting(change.path)!.choices
                XCTAssertTrue(choices.contains(change.to), "\(change.to) not offered for \(change.path)")
            }
        }
    }
}
