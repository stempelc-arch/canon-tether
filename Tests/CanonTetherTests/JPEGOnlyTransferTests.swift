import XCTest
@testable import CanonTetherCore

/// `--keep-raw` output, as printed by gphoto2 2.5.32 (`main.c` `save_captured_file`, `actions.c`
/// wait-event loop), for Preferences → "Send only JPEGs to the Mac".
final class JPEGOnlyTransferTests: XCTestCase {
    func testAppShutterKeepsRAWDownloadsJPEG() {
        let output = """
        New file is in location /store_00020001/DCIM/100EOSR5/IMG_0001.CR3 on the camera
        Keeping file /store_00020001/DCIM/100EOSR5/IMG_0001.CR3 on the camera
        New file is in location /store_00020001/DCIM/100EOSR5/IMG_0001.JPG on the camera
        Saving file as IMG_0001.JPG
        Keeping file /store_00020001/DCIM/100EOSR5/IMG_0001.JPG on the camera
        """
        XCTAssertEqual(CaptureOutput.savedFilenames(in: output), ["IMG_0001.JPG"])
        XCTAssertEqual(CaptureOutput.filesLeftOnCamera(in: output), ["IMG_0001.CR3"])
    }

    func testTetherWatchReportsRAWAsFileAdded() {
        let output = """
        FILEADDED IMG_0002.CR3 /store_00020001/DCIM/100EOSR5
        Saving file as IMG_0002.JPG
        """
        XCTAssertEqual(CaptureOutput.savedFilenames(in: output), ["IMG_0002.JPG"])
        XCTAssertEqual(CaptureOutput.filesLeftOnCamera(in: output), ["IMG_0002.CR3"])
    }

    /// The 1DX II's ordinary RAM capture with `--keep`: the RAW *was* downloaded, and the
    /// "Keeping file" line after it must not be mistaken for a RAW left behind.
    func testDownloadedRAWIsNotLeftOnCamera() {
        let output = """
        New file is in location /capt0000.cr2 on the camera
        Saving file as capt0000.cr2
        Keeping file /capt0000.cr2 on the camera
        """
        XCTAssertEqual(CaptureOutput.filesLeftOnCamera(in: output), [])
    }

    func testJPEGIsNeverLeftOnCamera() {
        XCTAssertEqual(CaptureOutput.filesLeftOnCamera(in: "FILEADDED IMG_0003.JPG /store_00020001/DCIM/100EOSR5"), [])
        XCTAssertTrue(CaptureOutput.isJPEG("IMG_0003.jpg"))
        XCTAssertFalse(CaptureOutput.isJPEG("IMG_0003.HIF"))
    }

    func testRawOnlyDetectorStaysQuietWhenJPEGArrives() {
        var detector = RawOnlyDetector(grace: 10)
        let t0 = Date(timeIntervalSince1970: 1000)
        detector.keptOnCamera("IMG_0001.CR3", at: t0)
        detector.received("IMG_0001.JPG")
        XCTAssertEqual(detector.overdue(at: t0.addingTimeInterval(60)), [])
    }

    func testRawOnlyDetectorFlagsRAWWithoutJPEG() {
        var detector = RawOnlyDetector(grace: 10)
        let t0 = Date(timeIntervalSince1970: 1000)
        detector.keptOnCamera("IMG_0001.CR3", at: t0)
        XCTAssertEqual(detector.overdue(at: t0.addingTimeInterval(5)), [], "still within grace")
        XCTAssertEqual(detector.overdue(at: t0.addingTimeInterval(11)), ["IMG_0001"])
        XCTAssertEqual(detector.overdue(at: t0.addingTimeInterval(30)), [], "reported once")
    }

    /// The JPEG can land before its RAW's FILEADDED (two events, either order).
    func testJPEGBeforeRAWIsNotFlagged() {
        var detector = RawOnlyDetector(grace: 10)
        let t0 = Date(timeIntervalSince1970: 1000)
        detector.received("IMG_0004.JPG")
        detector.keptOnCamera("IMG_0004.CR3", at: t0)
        XCTAssertEqual(detector.overdue(at: t0.addingTimeInterval(30)), [])
    }
}

final class ImageQualityCheckTests: XCTestCase {
    func testClassifiesCanonQualityStrings() {
        XCTAssertEqual(ImageQualityCheck.classify("RAW + Large Fine JPEG"), .rawAndJPEG)
        XCTAssertEqual(ImageQualityCheck.classify("cRAW + Large Fine JPEG"), .rawAndJPEG)
        XCTAssertEqual(ImageQualityCheck.classify("RAW + 0x50"), .rawAndJPEG)
        XCTAssertEqual(ImageQualityCheck.classify("RAW"), .rawOnly)
        XCTAssertEqual(ImageQualityCheck.classify("cRAW"), .rawOnly)
        XCTAssertEqual(ImageQualityCheck.classify("Large Fine JPEG"), .jpegOnly)
        XCTAssertEqual(ImageQualityCheck.classify("L"), .jpegOnly)
        XCTAssertEqual(ImageQualityCheck.classify("0xff"), .unknown)
        XCTAssertEqual(ImageQualityCheck.classify(""), .unknown)
        XCTAssertEqual(ImageQualityCheck.classify("HEIF Large"), .unknown)
    }
}
