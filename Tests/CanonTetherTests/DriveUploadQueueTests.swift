import XCTest
@testable import CanonTetherCore

final class DriveUploadQueueTests: XCTestCase {
    func testJoinDropsEmptyPiecesAndSlashes() {
        XCTAssertEqual(DrivePath.join("Shoots/", "/Client A", "raw.cr2"), "Shoots/Client A/raw.cr2")
        XCTAssertEqual(DrivePath.join("", "Client A"), "Client A")
        XCTAssertEqual(DrivePath.join("  ", "/"), "")
    }

    func testProjectFolderMatchesTheLocalFolderName() {
        let project = URL(fileURLWithPath: "/Users/me/Pictures/Smith Wedding")
        XCTAssertEqual(DrivePath.projectFolder(parent: "Tether", project: project), "Tether/Smith Wedding")
        XCTAssertEqual(DrivePath.projectFolder(parent: "", project: project), "Smith Wedding")
    }

    func testFolderNameValidation() {
        XCTAssertTrue(DrivePath.isUsableFolderName("Client: Day 1"))
        XCTAssertFalse(DrivePath.isUsableFolderName("  "))
        XCTAssertFalse(DrivePath.isUsableFolderName(".."))
        XCTAssertFalse(DrivePath.isUsableFolderName("a/b"))
    }

    func testEnqueueReplacesAFileAlreadyWaiting() {
        var queue = DriveUploadQueue()
        queue.enqueue(DriveUpload(localPath: "/a.xmp", remote: "r", remotePath: "p/a.xmp", attempts: 3))
        queue.enqueue(DriveUpload(localPath: "/b.cr2", remote: "r", remotePath: "p/b.cr2"))
        queue.enqueue(DriveUpload(localPath: "/a.xmp", remote: "r", remotePath: "p/a.xmp"))
        XCTAssertEqual(queue.count, 2)
        XCTAssertEqual(queue.items.first?.localPath, "/a.xmp", "keeps its place in line")
        XCTAssertEqual(queue.items.first?.attempts, 0, "the new version gets a fresh start")
    }

    func testAFailingFileDoesNotHoldUpTheRest() {
        var queue = DriveUploadQueue()
        let now = Date(timeIntervalSince1970: 1000)
        queue.enqueue(DriveUpload(localPath: "/1", remote: "r", remotePath: "1"))
        queue.enqueue(DriveUpload(localPath: "/2", remote: "r", remotePath: "2"))
        queue.markFailed("/1", error: "network", at: now)
        XCTAssertEqual(queue.next(at: now)?.localPath, "/2")
        XCTAssertEqual(queue.next(at: now.addingTimeInterval(11))?.localPath, "/1")
        XCTAssertEqual(queue.count, 2, "failures are never dropped")
    }

    func testRetryDelayBacksOffAndCaps() {
        XCTAssertEqual(DriveUploadQueue.retryDelay(afterAttempts: 1), 10)
        XCTAssertEqual(DriveUploadQueue.retryDelay(afterAttempts: 2), 20)
        XCTAssertEqual(DriveUploadQueue.retryDelay(afterAttempts: 4), 80)
        XCTAssertEqual(DriveUploadQueue.retryDelay(afterAttempts: 50), DriveUploadQueue.maximumRetryDelay)
    }

    func testRetryAllNowMakesEverythingDue() {
        var queue = DriveUploadQueue()
        let now = Date()
        queue.enqueue(DriveUpload(localPath: "/1", remote: "r", remotePath: "1"))
        queue.markFailed("/1", error: "x", at: now)
        XCTAssertNil(queue.next(at: now))
        queue.retryAllNow()
        XCTAssertEqual(queue.next(at: now)?.localPath, "/1")
    }

    func testQueueSurvivesARoundTrip() throws {
        var queue = DriveUploadQueue()
        queue.enqueue(DriveUpload(localPath: "/1", remote: "r", remotePath: "a/1", lastError: "e"))
        let decoded = try JSONDecoder().decode(DriveUploadQueue.self, from: JSONEncoder().encode(queue))
        XCTAssertEqual(decoded, queue)
    }

    func testFailureClassification() {
        XCTAssertEqual(DriveFailure.classify("oauth2: cannot fetch token: 400 Bad Request {\"error\": \"invalid_grant\"}"),
                       .signInNeeded)
        XCTAssertEqual(DriveFailure.classify("googleapi: Error 403: The user's Drive storage quota has been exceeded., storageQuotaExceeded"),
                       .quotaExceeded)
        XCTAssertEqual(DriveFailure.classify("dial tcp: lookup www.googleapis.com: no such host"), .transient)
    }

    func testAuthorizeTokenParsing() {
        let output = """
        Paste the following into your remote machine --->
        {"access_token":"abc","token_type":"Bearer","refresh_token":"def","expiry":"2026-11-10T10:00:00Z"}
        <---End paste
        """
        XCTAssertEqual(RcloneAuthorizeOutput.token(in: output),
                       #"{"access_token":"abc","token_type":"Bearer","refresh_token":"def","expiry":"2026-11-10T10:00:00Z"}"#)
        XCTAssertNil(RcloneAuthorizeOutput.token(in: "Paste ---> not json <---End paste"))
        XCTAssertNil(RcloneAuthorizeOutput.token(in: "Error: failed to get token"))
    }
}
