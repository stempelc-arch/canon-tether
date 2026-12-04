import XCTest
@testable import CanonTetherCore

final class CardCatchUpTests: XCTestCase {
    let folder = "/store_00010001/DCIM/101CANON"

    func testFileAndFolderNumbers() {
        XCTAssertEqual(CardCatchUp.fileNumber("DB4A0743.JPG"), 743)
        XCTAssertEqual(CardCatchUp.fileNumber("IMG_0001.CR3"), 1)
        // gphoto2's own name for a capture sent straight to RAM is not a card file.
        XCTAssertNil(CardCatchUp.fileNumber("capt0000.jpg"))
        XCTAssertNil(CardCatchUp.fileNumber("capture_preview.jpg"))
        XCTAssertEqual(CardCatchUp.folderNumber(folder), 101)
        XCTAssertEqual(CardCatchUp.folderNumber("100EOSR5"), 100)
        XCTAssertNil(CardCatchUp.folderNumber("MISC"))
        XCTAssertEqual(CardCatchUp.store(of: folder), "/store_00010001")
    }

    func testOrderAcrossFolderRollOver() {
        let mark = CardFile(folder: folder, name: "DB4A9998.JPG")
        XCTAssertTrue(CardCatchUp.isAtOrAfter(CardFile(folder: "/store_00010001/DCIM/102CANON", name: "DB4A0001.JPG"), mark))
        XCTAssertFalse(CardCatchUp.isAtOrAfter(CardFile(folder: folder, name: "DB4A9997.JPG"), mark))
        XCTAssertTrue(CardCatchUp.isAtOrAfter(CardFile(folder: folder, name: "DB4A9998.CR3"), mark))
    }

    // The two spellings the real 2.5.32 source prints (actions.c, main.c).
    func testCardFilesFromGphotoOutput() {
        let output = """
        FILEADDED DB4A0743.CR3 /store_00010001/DCIM/101CANON
        Saving file as DB4A0743.JPG
        Keeping file /store_00010001/DCIM/101CANON/DB4A0744.JPG on the camera
        """
        XCTAssertEqual(CardCatchUp.cardFiles(in: output), [
            CardFile(folder: folder, name: "DB4A0743.CR3"),
            CardFile(folder: folder, name: "DB4A0744.JPG"),
        ])
    }

    // `ls` pads names into 20-wide columns, four to a line; folders end in "/". The echoed command
    // and the prompt, as they appear in the app's log, must not be read as entries.
    func testParsesShellListing() {
        let command = "ls /store_00010001/DCIM"
        let output = "\r<ncoming} /> ls /store_00010001/DCIM\nls /store_00010001/DCIM\n"
            + "100CANON/           101CANON/           \n"
            + "gphoto2: {...s/CanonTether/incoming} /> "
        let parsed = CardCatchUp.parseListing(output, command: command)
        XCTAssertEqual(parsed.folders, ["100CANON", "101CANON"])
        XCTAssertEqual(parsed.files, [])

        let files = "DB4A0741.CR3        DB4A0741.JPG        DB4A0742.CR3        DB4A0742.JPG        \n"
            + "DB4A0743.CR3        \n"
        XCTAssertEqual(CardCatchUp.parseListing(files).files,
                       ["DB4A0741.CR3", "DB4A0741.JPG", "DB4A0742.CR3", "DB4A0742.JPG", "DB4A0743.CR3"])
    }

    func testFoldersToSearch() {
        let folders = ["100CANON", "101CANON", "102CANON", "MISC"]
        XCTAssertEqual(CardCatchUp.foldersToSearch(folders, mark: CardFile(folder: folder, name: "DB4A0743.JPG")),
                       ["101CANON", "102CANON"])
        XCTAssertEqual(CardCatchUp.foldersToSearch(folders, mark: CardFile(folder: nil, name: "DB4A0743.JPG")),
                       ["101CANON", "102CANON"])
    }

    func testMissedJPEGsOnlyInJPEGOnlyTransfer() {
        // The R5 test: RAW 0743 left on the card, its JPEG received; then the link dropped and three
        // more shots were taken.
        let listing = [(folder: folder, files: [
            "DB4A0742.CR3", "DB4A0742.JPG", "DB4A0743.CR3", "DB4A0743.JPG",
            "DB4A0744.CR3", "DB4A0744.JPG", "DB4A0745.CR3", "DB4A0745.JPG", "DB4A0746.CR3", "DB4A0746.JPG",
        ])]
        let mark = CardFile(folder: folder, name: "DB4A0743.JPG")
        let missed = CardCatchUp.missed(in: listing, after: mark, received: ["DB4A0743.JPG"], jpegOnly: true)
        XCTAssertEqual(missed.map(\.name), ["DB4A0744.JPG", "DB4A0745.JPG", "DB4A0746.JPG"])
        XCTAssertEqual(missed.first?.path, folder + "/DB4A0744.JPG")

        let everything = CardCatchUp.missed(in: listing, after: mark, received: ["DB4A0743.JPG", "DB4A0743.CR3"],
                                            jpegOnly: false)
        XCTAssertEqual(everything.count, 6)
    }

    func testDropBetweenRAWAndItsJPEG() {
        // The RAW of 0743 was reported (it advanced the mark), then the link went before the JPEG.
        let listing = [(folder: folder, files: ["DB4A0743.CR3", "DB4A0743.JPG"])]
        let missed = CardCatchUp.missed(in: listing, after: CardFile(folder: folder, name: "DB4A0743.CR3"),
                                        received: [], jpegOnly: true)
        XCTAssertEqual(missed.map(\.name), ["DB4A0743.JPG"])
    }

    func testSecondCardSlotIsNotFetchedTwice() {
        let listing = [
            (folder: folder, files: ["DB4A0744.JPG"]),
            (folder: "/store_00020001/DCIM/101CANON", files: ["DB4A0744.JPG"]),
        ]
        let missed = CardCatchUp.missed(in: listing, after: CardFile(folder: nil, name: "DB4A0743.JPG"),
                                        received: [], jpegOnly: true)
        XCTAssertEqual(missed.count, 1)
    }

    func testStateKeepsFolderAndForgetsAnOldShoot() {
        var state = CardCatchUpState()
        let now = Date()
        state.note(CardFile(folder: folder, name: "DB4A0743.CR3"), wasReceived: false, now: now)
        state.note(CardFile(folder: nil, name: "DB4A0743.JPG"), wasReceived: true, now: now)
        state.note(CardFile(folder: nil, name: "DB4A0744.JPG"), wasReceived: true, now: now)
        XCTAssertEqual(state.mark, CardFile(folder: folder, name: "DB4A0744.JPG"))
        XCTAssertEqual(state.received, ["DB4A0743.JPG", "DB4A0744.JPG"])
        XCTAssertTrue(state.isFresh(now: now))
        // RAM captures never move the mark.
        state.note(CardFile(folder: nil, name: "capt0000.jpg"), wasReceived: true, now: now)
        XCTAssertEqual(state.mark?.name, "DB4A0744.JPG")
        // The next day's shoot starts again from its own first shot.
        let tomorrow = now.addingTimeInterval(20 * 3600)
        XCTAssertFalse(state.isFresh(now: tomorrow))
        state.note(CardFile(folder: folder, name: "DB4A0900.JPG"), wasReceived: true, now: tomorrow)
        XCTAssertEqual(state.received, ["DB4A0900.JPG"])
    }

    func testElapsedWording() {
        XCTAssertEqual(ElapsedText.ago(3), "just now")
        XCTAssertEqual(ElapsedText.ago(42), "42 s ago")
        XCTAssertEqual(ElapsedText.ago(180), "3 min ago")
        XCTAssertEqual(ElapsedText.ago(3900), "1 h 5 min ago")
        XCTAssertEqual(ElapsedText.clock(84), "1:24")
        XCTAssertEqual(ElapsedText.clock(3725), "1:02:05")
    }
}
