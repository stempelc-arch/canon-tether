import XCTest
@testable import CanonTetherCore

final class ViewfinderOutputTests: XCTestCase {
    // libgphoto2's spelling of the EVF output device choices.
    let choices = ["TFT", "PC", "TFT + PC", "MOBILE", "TFT + MOBILE", "PC + MOBILE", "TFT + PC + MOBILE", "MOBILE2"]

    func testRearScreenOnlySwitchesToScreenPlusComputer() {
        XCTAssertEqual(ViewfinderOutput.choiceSendingToComputer(current: "TFT", choices: choices), "TFT + PC")
    }

    func testAlreadySendingToComputerChangesNothing() {
        XCTAssertNil(ViewfinderOutput.choiceSendingToComputer(current: "TFT + PC", choices: choices))
        XCTAssertNil(ViewfinderOutput.choiceSendingToComputer(current: "PC", choices: choices))
        XCTAssertNil(ViewfinderOutput.choiceSendingToComputer(current: "TFT + PC + MOBILE", choices: choices))
    }

    func testFallsBackToAnyComputerChoiceWithoutMobile() {
        XCTAssertEqual(ViewfinderOutput.choiceSendingToComputer(current: "TFT", choices: ["TFT", "PC + MOBILE", "PC"]), "PC")
    }

    func testNeverGuessesAnUnnamedValue() {
        XCTAssertNil(ViewfinderOutput.choiceSendingToComputer(current: "TFT", choices: ["TFT", "0x3", "Unknown value 0009"]))
        XCTAssertNil(ViewfinderOutput.choiceSendingToComputer(current: "TFT", choices: []))
    }

    func testMobileIsNotMistakenForComputer() {
        XCTAssertFalse(ViewfinderOutput.sendsToComputer("MOBILE2"))
        XCTAssertFalse(ViewfinderOutput.sendsToComputer("TFT + MOBILE"))
        XCTAssertTrue(ViewfinderOutput.sendsToComputer("tft+pc"))
    }
}
