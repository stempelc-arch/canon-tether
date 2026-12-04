import XCTest
@testable import CanonTetherCore

final class CameraLinkTests: XCTestCase {
    func testPortsClassify() {
        XCTAssertEqual(CameraLink.classify(port: "usb:020,004"), .usb)
        XCTAssertEqual(CameraLink.classify(port: "ptpip:169.254.76.171"), .wiredLAN)
        XCTAssertEqual(CameraLink.classify(port: "ptpip:192.168.1.2"), .wifi)
        XCTAssertEqual(CameraLink.classify(port: "ptpip:10.1.0.40"), .wifi)
    }

    func testOnlyWiFiIsReviewOnly() {
        XCTAssertTrue(CameraLink.wifi.isReviewOnly)
        XCTAssertFalse(CameraLink.wiredLAN.isReviewOnly)
        XCTAssertFalse(CameraLink.usb.isReviewOnly)
    }

    // Real `networksetup -getairportnetwork` output on this Mac (macOS 12.7).
    func testParsesNetworkSetupOutput() {
        XCTAssertEqual(WiFiDeparture.parseAssociation("Current Wi-Fi Network: SM Guest\n"), .joined("SM Guest"))
        XCTAssertEqual(WiFiDeparture.parseAssociation("You are not associated with an AirPort network.\n"), .notJoined)
        XCTAssertEqual(WiFiDeparture.parseAssociation("en0 is not a Wi-Fi interface.\n** Error: Error obtaining wireless information."), .unknown)
        XCTAssertEqual(WiFiDeparture.parseAssociation(""), .unknown)
    }

    func testParsesRouteInterface() {
        let route = """
           route to: 192.168.1.2
        destination: default
               mask: default
            gateway: 10.1.0.1
          interface: en1
              flags: <UP,GATEWAY,DONE,STATIC,PRCLONING>
        """
        XCTAssertEqual(WiFiDeparture.parseRouteInterface(route), "en1")
        XCTAssertNil(WiFiDeparture.parseRouteInterface("route: writing to routing socket: not in table"))
    }

    func testAdviceNamesWhereTheMacWent() {
        let switched = WiFiDeparture.advice(cameraNetwork: "EOSR5-123_Canon0A", now: .joined("SM Guest"))
        XCTAssertTrue(switched?.contains("SM Guest") == true)
        XCTAssertTrue(switched?.contains("EOSR5-123_Canon0A") == true)
        XCTAssertTrue(WiFiDeparture.advice(cameraNetwork: "EOSR5-123_Canon0A", now: .notJoined)?.contains("EOSR5-123_Canon0A") == true)
    }

    func testNoAdviceWithoutEvidence() {
        // Still on the camera's network: the camera is off or out of range, not the Mac's doing.
        XCTAssertNil(WiFiDeparture.advice(cameraNetwork: "EOSR5", now: .joined("EOSR5")))
        XCTAssertNil(WiFiDeparture.advice(cameraNetwork: "EOSR5", now: .unknown))
        XCTAssertNil(WiFiDeparture.advice(cameraNetwork: nil, now: .joined("SM Guest")))
    }

    // Real `airport -s` output on this Mac (macOS 12.7): SSIDs right-aligned, BSSIDs redacted.
    let scan = """
                                SSID BSSID             RSSI CHANNEL HT CC SECURITY (auth/unicast/group)
                            SM Guest                   -58  6       Y  -- RSN(PSK/AES/AES)
                               SM SL                   -59  6       Y  -- RSN(PSK/AES/AES)
                              SM Cam                   -58  6       Y  -- RSN(PSK/AES/AES)
            EOSR5_922F58-784_Canon0A                   -41  1       Y  -- RSN(PSK/AES/AES)
    """

    func testScanFindsNetworksWithSpacesAndDoesNotMatchPartially() {
        XCTAssertEqual(WiFiDeparture.scanContains("SM Guest", scanOutput: scan), true)
        XCTAssertEqual(WiFiDeparture.scanContains("EOSR5_922F58-784_Canon0A", scanOutput: scan), true)
        XCTAssertEqual(WiFiDeparture.scanContains("SM", scanOutput: scan), false)
        XCTAssertEqual(WiFiDeparture.scanContains("Guest", scanOutput: scan), false)
        XCTAssertNil(WiFiDeparture.scanContains("SM Guest", scanOutput: "No networks found or error"))
    }

    func testAdviceFollowsWhatTheScanSaw() {
        let camera = "EOSR5_922F58-784_Canon0A"
        let inRange = WiFiDeparture.advice(cameraNetwork: camera, now: .joined("SM Guest"), cameraNetworkVisible: true)
        XCTAssertTrue(inRange?.contains("is in range") == true)
        XCTAssertTrue(inRange?.contains("SM Guest") == true)
        let gone = WiFiDeparture.advice(cameraNetwork: camera, now: .joined("SM Guest"), cameraNetworkVisible: false)
        XCTAssertTrue(gone?.contains("asleep or off") == true)
    }

    func testBeforeAnyWiFiSessionOnlyAVisibleCameraNetworkIsNews() {
        let camera = "EOSR5_922F58-784_Canon0A"
        // Start of the day, Mac on the venue Wi-Fi, camera already broadcasting: worth saying.
        XCTAssertNotNil(WiFiDeparture.advice(cameraNetwork: camera, now: .joined("SM Guest"),
                                             cameraNetworkVisible: true, hadSession: false))
        // Camera not broadcasting (off, or a wired 1D X day): say nothing.
        XCTAssertNil(WiFiDeparture.advice(cameraNetwork: camera, now: .joined("SM Guest"),
                                          cameraNetworkVisible: false, hadSession: false))
        XCTAssertNil(WiFiDeparture.advice(cameraNetwork: camera, now: .joined("SM Guest"),
                                          cameraNetworkVisible: nil, hadSession: false))
    }
}
