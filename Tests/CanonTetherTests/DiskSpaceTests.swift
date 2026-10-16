import XCTest
@testable import CanonTetherCore

final class DiskSpaceTests: XCTestCase {
    private let gb = DiskSpace.gigabyte
    private let mb = DiskSpace.megabyte

    func testShotsLeftKeepsTheReserve() {
        XCTAssertEqual(DiskSpace.shotsLeft(freeBytes: gb + 300 * mb, bytesPerShot: 30 * mb), 10)
        XCTAssertEqual(DiskSpace.shotsLeft(freeBytes: gb, bytesPerShot: 30 * mb), 0)
        XCTAssertEqual(DiskSpace.shotsLeft(freeBytes: 0, bytesPerShot: 30 * mb), 0)
    }

    func testLevels() {
        let shot = 30 * mb
        XCTAssertEqual(DiskSpace.level(freeBytes: 500 * gb, bytesPerShot: shot), .ok)
        XCTAssertEqual(DiskSpace.level(freeBytes: 8 * gb, bytesPerShot: shot), .low)        // ~230 shots
        XCTAssertEqual(DiskSpace.level(freeBytes: gb + 900 * mb, bytesPerShot: shot), .critical)
        XCTAssertEqual(DiskSpace.level(freeBytes: gb + 10 * mb, bytesPerShot: shot), .full)
    }

    func testByteFloorAppliesToSmallFiles() {
        // 4 GB of 5 MB JPEGs is 600 shots — plenty by count, but too little disk to sit on.
        XCTAssertEqual(DiskSpace.level(freeBytes: 4 * gb, bytesPerShot: 5 * mb), .low)
        XCTAssertEqual(DiskSpace.level(freeBytes: gb + 900 * mb, bytesPerShot: 5 * mb), .critical)
    }

    func testBytesPerShotIsTheMedian() {
        XCTAssertEqual(DiskSpace.bytesPerShot(recent: []), DiskSpace.defaultBytesPerShot)
        XCTAssertEqual(DiskSpace.bytesPerShot(recent: [25 * mb, 26 * mb, 900 * mb]), 26 * mb)
        XCTAssertEqual(DiskSpace.bytesPerShot(recent: [0, 0]), DiskSpace.defaultBytesPerShot)
    }

    func testWarningListsOnlyDisksNeedingAttentionWorstFirst() throws {
        let volumes = [
            DiskSpace.Volume(role: "Capture disk “A”", freeBytes: 8 * gb),
            DiskSpace.Volume(role: "Backup “B”", freeBytes: 500 * gb),
            DiskSpace.Volume(role: "Backup “C”", freeBytes: gb),
        ]
        let warning = try XCTUnwrap(DiskSpace.warning(for: volumes, bytesPerShot: 30 * mb))
        XCTAssertEqual(warning.level, .full)
        let lines = warning.message.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasPrefix("Backup “C” is full"))
        XCTAssertTrue(lines[1].hasPrefix("Capture disk “A”"))
        XCTAssertNil(DiskSpace.warning(for: [volumes[1]], bytesPerShot: 30 * mb))
    }

    func testShortfall() {
        XCTAssertNil(DiskSpace.shortfall(job: "x", bytes: 5 * gb, role: "r", freeBytes: 10 * gb))
        XCTAssertNotNil(DiskSpace.shortfall(job: "x", bytes: 9_500 * mb, role: "r", freeBytes: 10 * gb))
    }
}
