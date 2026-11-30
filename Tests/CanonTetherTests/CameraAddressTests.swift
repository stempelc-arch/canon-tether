import XCTest
@testable import CanonTetherCore

final class CameraAddressTests: XCTestCase {
    func testAcceptsAddressesFromTheCameraScreen() {
        XCTAssertEqual(CameraAddress.parse("10.1.0.52"), "10.1.0.52")
        XCTAssertEqual(CameraAddress.parse("  192.168.1.2 \n"), "192.168.1.2")
        XCTAssertEqual(CameraAddress.parse("169.254.76.171"), "169.254.76.171")
        XCTAssertEqual(CameraAddress.parse("010.001.000.052"), "10.1.0.52", "leading zeros normalised")
    }

    func testRejectsAnythingGphoto2CannotUse() {
        for bad in ["", "   ", "10.1.0", "10.1.0.256", "10.1.0.5.6", "camera.local", "10.1.0.-1",
                    "10..0.1", "0.1.2.3", "239.255.255.250", "255.255.255.255", "１０.1.0.5", "10.1.0.5:15740"] {
            XCTAssertNil(CameraAddress.parse(bad), bad)
        }
    }
}
