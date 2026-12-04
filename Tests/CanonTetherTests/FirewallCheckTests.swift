import XCTest
@testable import CanonTetherCore

/// Strings as printed by macOS 12's `socketfilterfw`.
final class FirewallCheckTests: XCTestCase {
    let on = "Firewall is enabled. (State = 1)"

    func testPermittedAppHasNoAdvice() {
        let verdict = FirewallCheck.classify(globalState: on, appState: "Incoming connection to /Applications/CanonTether.app is permitted")
        XCTAssertEqual(verdict, .permitted)
        XCTAssertNil(verdict.advice)
    }

    func testBlockedAppIsReported() {
        let verdict = FirewallCheck.classify(globalState: on, appState: "Incoming connection to /Applications/CanonTether.app is blocked")
        XCTAssertEqual(verdict, .blocked)
        XCTAssertNotNil(verdict.advice)
    }

    func testUnlistedAppGetsTheAllowHint() {
        XCTAssertEqual(FirewallCheck.classify(globalState: on, appState: "The application is not part of the firewall"), .notListed)
    }

    func testFirewallOffNeedsNothing() {
        let verdict = FirewallCheck.classify(globalState: "Firewall is disabled. (State = 0)", appState: "The application is not part of the firewall")
        XCTAssertEqual(verdict, .off)
        XCTAssertNil(verdict.advice)
    }
}
