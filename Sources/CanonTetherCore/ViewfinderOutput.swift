import Foundation

/// Where a Canon EOS body sends its live view (`output`, PTP property 0xD1B0 "EVF output device").
///
/// Over PTP/IP an EOS R5 defaults this to the rear screen alone ("TFT"), and in that state
/// `capture-preview` fails with 0xA102 "Camera Not Ready" — live view never starts, with nothing
/// on the wire to say why. "PC" alone fails the same way; "TFT + PC" works. Reported against an R5
/// on firmware 3-2.2.0 in gphoto/gphoto2#356 (2026), where `--set-config output=3` was the fix.
/// The same "Wi-Fi on screen blocks live view" symptom is documented for the R6 in
/// SharpAstro/FC.SDK#17. Over USB and the 1D X Mark II's wired LAN libgphoto2's own handling is
/// enough, so this is only applied to Wi-Fi connections.
public enum ViewfinderOutput {
    public static let configName = "output"

    /// The choice to switch to, or nil when nothing needs changing (the body already sends to the
    /// computer) or no choice is recognisable — never a guess at an unnamed value.
    public static func choiceSendingToComputer(current: String, choices: [String]) -> String? {
        if sendsToComputer(current) { return nil }
        // Keep the rear screen as well as the computer: the photographer may be looking at it, and
        // "TFT + PC" is the combination confirmed working on an R5.
        if let both = choices.first(where: { tokens($0) == ["pc", "tft"] }) { return both }
        return choices.first { sendsToComputer($0) && !tokens($0).contains("mobile") }
    }

    public static func sendsToComputer(_ value: String) -> Bool {
        tokens(value).contains("pc")
    }

    private static func tokens(_ value: String) -> Set<String> {
        Set(value.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init))
    }
}
