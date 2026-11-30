import Foundation

/// Preferences → "Camera IP address": an optional address typed in from the camera's own Wi-Fi
/// info screen, tried before automatic discovery. The backstop for any network where discovery
/// can't work (multicast filtered, an unfamiliar body advertising differently).
public enum CameraAddress {
    public static let userDefaultsKey = "manualCameraIP"

    /// A dotted-quad IPv4 address, whitespace trimmed; nil for anything else (including empty,
    /// which means "discover automatically"). gphoto2 takes it verbatim as `ptpip:<address>`, so a
    /// hostname or stray text is refused here rather than costing a 100-second connect timeout.
    public static func parse(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  let value = Int(part), value <= 255 else { return nil }
        }
        let octets = parts.compactMap { Int($0) }
        guard octets[0] != 0, octets[0] < 224, octets != [255, 255, 255, 255] else { return nil }
        return octets.map(String.init).joined(separator: ".")
    }
}
