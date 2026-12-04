import XCTest
@testable import CanonTetherCore

final class SSDPAnnouncementTests: XCTestCase {
    static let alive = """
    NOTIFY * HTTP/1.1\r
    HOST: 239.255.255.250:1900\r
    CACHE-CONTROL: max-age=1800\r
    LOCATION: http://192.168.1.42:49152/upnp/CameraDevDesc.xml\r
    NT: urn:schemas-canon-com:service:ICPO-WFTEOSSystemService:1\r
    NTS: ssdp:alive\r
    SERVER: Camera OS/1.0 UPnP/1.0 Canon Device Discovery/1.0\r
    USN: uuid:00000000-0000-0000-0001-9C32CE5170 1C::urn:schemas-canon-com:service:ICPO-WFTEOSSystemService:1\r
    \r

    """

    func testCameraAliveIsRecognised() throws {
        let message = try XCTUnwrap(SSDPAnnouncement(Self.alive))
        XCTAssertEqual(message.kind, .alive)
        XCTAssertTrue(message.isCanonCamera)
        XCTAssertEqual(message.locationHost, "192.168.1.42")
    }

    func testByebyeIsRecognisedAsLeaving() throws {
        let text = Self.alive.replacingOccurrences(of: "ssdp:alive", with: "ssdp:byebye")
        let message = try XCTUnwrap(SSDPAnnouncement(text))
        XCTAssertEqual(message.kind, .byebye)
        XCTAssertTrue(message.isCanonCamera)
    }

    func testSearchResponseUsesST() throws {
        let text = "HTTP/1.1 200 OK\r\nST: urn:schemas-canon-com:service:ICPO-WFTEOSSystemService:1\r\nLOCATION: http://10.1.0.77:49152/desc.xml\r\n\r\n"
        let message = try XCTUnwrap(SSDPAnnouncement(text))
        XCTAssertEqual(message.kind, .searchResponse)
        XCTAssertTrue(message.isCanonCamera)
        XCTAssertEqual(message.locationHost, "10.1.0.77")
    }

    func testCanonPrinterIsNotACamera() throws {
        let text = "NOTIFY * HTTP/1.1\r\nNT: urn:schemas-upnp-org:device:Printer:1\r\nNTS: ssdp:alive\r\nSERVER: Canon MF Series UPnP/1.0\r\nUSN: uuid:canon-printer::urn:schemas-upnp-org:device:Printer:1\r\n\r\n"
        let message = try XCTUnwrap(SSDPAnnouncement(text))
        XCTAssertFalse(message.isCanonCamera)
    }

    func testOtherDevicesSearchIsIgnored() throws {
        // Our own M-SEARCH loops back to us, and names the Canon service in ST.
        let message = try XCTUnwrap(SSDPAnnouncement(SSDPAnnouncement.searchRequest()))
        XCTAssertEqual(message.kind, .other)
        XCTAssertFalse(message.isCanonCamera)
    }

    func testNonSSDPIsRejected() {
        XCTAssertNil(SSDPAnnouncement("garbage"))
        XCTAssertNil(SSDPAnnouncement(""))
    }

    func testHeaderCaseAndLineEndingsDoNotMatter() throws {
        let text = "notify * HTTP/1.1\nnt: URN:SCHEMAS-CANON-COM:SERVICE:ICPO-WFTEOSSYSTEMSERVICE:1\nnts: SSDP:ALIVE\n\n"
        let message = try XCTUnwrap(SSDPAnnouncement(text))
        XCTAssertEqual(message.kind, .alive)
        XCTAssertTrue(message.isCanonCamera)
    }
}

final class SSDPVariantTests: XCTestCase {
    func testVariantEOSServiceIsACamera() throws {
        let text = "NOTIFY * HTTP/1.1\r\nNT: urn:schemas-canon-com:service:ICPO-WFTEOSSystemService:2\r\nNTS: ssdp:alive\r\n\r\n"
        XCTAssertTrue(try XCTUnwrap(SSDPAnnouncement(text)).isCanonCamera)
    }

    func testCanonPrinterServiceIsLoggedNotConnected() throws {
        let text = "NOTIFY * HTTP/1.1\r\nNT: urn:schemas-canon-com:service:CanonBJNPService:1\r\nNTS: ssdp:alive\r\n\r\n"
        let message = try XCTUnwrap(SSDPAnnouncement(text))
        XCTAssertFalse(message.isCanonCamera)
        XCTAssertTrue(message.isOtherCanonService)
    }

    func testSearchAllRequestStillIgnoredAsOurOwnSearch() throws {
        let message = try XCTUnwrap(SSDPAnnouncement(SSDPAnnouncement.searchRequest(searchType: "ssdp:all")))
        XCTAssertFalse(message.isCanonCamera)
        XCTAssertFalse(message.isOtherCanonService)
    }
}
