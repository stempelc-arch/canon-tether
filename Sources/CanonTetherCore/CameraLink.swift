import Foundation

/// How the camera is attached, read off the gphoto2 port it was opened on.
///
/// Wi-Fi is **review only**: on that path (an EOS R5 on its own access point) the photographer
/// shoots on the body and the app receives and shows the frames. Nothing is asked of the camera
/// beyond the downloads — no settings poll, no live view, no app shutter — because every command
/// holds the body for a moment, and over Wi-Fi there is nothing the app would do with the answer.
/// USB and the 1D X Mark II's wired LAN keep full tethering.
public enum CameraLink: String, Equatable, Sendable {
    case usb
    case wiredLAN
    case wifi

    /// `usb:020,004` → USB; `ptpip:169.254.x.x` → the direct Ethernet cable (both ends
    /// self-assign link-local addresses); any other `ptpip:` address → a Wi-Fi network.
    public static func classify(port: String) -> CameraLink {
        guard port.hasPrefix("ptpip:") else { return .usb }
        let address = port.dropFirst("ptpip:".count)
        return address.hasPrefix("169.254.") ? .wiredLAN : .wifi
    }

    public var isReviewOnly: Bool { self == .wifi }
}

/// Noticing that the Mac has left the camera's Wi-Fi network.
///
/// On the first real R5 test the session dropped and the Mac turned up on the venue network a few
/// seconds later, while the app said only "Waiting for camera". The likeliest cause is the camera
/// powering down (taking its access point with it) and macOS falling back to the next saved
/// network. This names what happened and what to do.
public enum WiFiDeparture {
    public enum Association: Equatable, Sendable {
        case joined(String)
        case notJoined
        /// Not a Wi-Fi interface, or the tool failed — no evidence either way.
        case unknown
    }

    /// Parses `networksetup -getairportnetwork <interface>`:
    /// `Current Wi-Fi Network: SM Guest`, or `You are not associated with an AirPort network.`
    public static func parseAssociation(_ output: String) -> Association {
        for line in output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if let range = text.range(of: "Current Wi-Fi Network: ") {
                let name = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
                return name.isEmpty ? .unknown : .joined(name)
            }
            if text.localizedCaseInsensitiveContains("not associated") { return .notJoined }
        }
        return .unknown
    }

    /// Parses `route -n get <ip>` for the `interface: en1` line.
    public static func parseRouteInterface(_ output: String) -> String? {
        for line in output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("interface:") {
                let name = text.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
                return name.isEmpty ? nil : name
            }
        }
        return nil
    }

    /// Whether `ssid` appears in `airport -s` output. SSIDs are right-aligned in a column ending
    /// where the header's "SSID" ends (and may contain spaces), so each row is cut at that column.
    /// nil when the output has no recognisable header — no evidence either way.
    public static func scanContains(_ ssid: String, scanOutput: String) -> Bool? {
        let lines = scanOutput.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard let headerIndex = lines.firstIndex(where: { $0.contains("SSID") && $0.contains("RSSI") }),
              let range = lines[headerIndex].range(of: "SSID") else { return nil }
        let column = lines[headerIndex].distance(from: lines[headerIndex].startIndex, to: range.upperBound)
        for line in lines[(headerIndex + 1)...] {
            let name = String(line.prefix(column)).trimmingCharacters(in: .whitespaces)
            if name == ssid { return true }
        }
        return false
    }

    /// What to tell the photographer about the camera's Wi-Fi, or nil to leave the ordinary
    /// waiting message alone.
    ///
    /// - `cameraNetwork`: the camera's access-point name, as recorded when it last connected.
    /// - `now`: what the Mac's Wi-Fi is joined to.
    /// - `cameraNetworkVisible`: whether a scan can see the camera's network (nil: no scan).
    /// - `hadSession`: whether the camera was connected over Wi-Fi earlier in this launch. Without
    ///   that, a camera network that isn't visible just means the camera is off — not news, and
    ///   on a wired 1D X day it would be nagging about the wrong camera.
    ///
    /// The camera's network outranks every other saved network on the photographer's Mac, so
    /// macOS doesn't leave it by choice: when the Mac is somewhere else, it is almost always because
    /// the camera's network went away (the camera slept or switched off) and macOS fell back.
    public static func advice(cameraNetwork: String?, now: Association,
                              cameraNetworkVisible: Bool? = nil, hadSession: Bool = true) -> String? {
        guard let cameraNetwork else { return nil }
        let elsewhere: String?
        switch now {
        case .joined(let name) where name == cameraNetwork: return nil
        case .unknown: return nil
        case .joined(let name): elsewhere = name
        case .notJoined: elsewhere = nil
        }
        let onWhat = elsewhere.map { "the Mac is on “\($0)”" } ?? "the Mac isn't on any Wi-Fi"
        switch cameraNetworkVisible {
        case true?:
            return "The camera's Wi-Fi “\(cameraNetwork)” is in range but \(onWhat) — choose “\(cameraNetwork)” in the Wi-Fi menu"
        case false?:
            guard hadSession else { return nil }
            return "The camera's Wi-Fi “\(cameraNetwork)” has gone — the camera may be asleep or off. Wake it, then choose “\(cameraNetwork)” in the Wi-Fi menu"
        case nil:
            guard hadSession else { return nil }
            return "The Mac's Wi-Fi left “\(cameraNetwork)” — \(onWhat). Choose “\(cameraNetwork)” in the Wi-Fi menu once the camera is on"
        }
    }
}

/// Image-quality problems that stop shots reaching the Mac, or stop RAWs being kept, in JPEG-only
/// transfer. Shown as a banner rather than a status line: the status line is overwritten by the
/// next event, and "nothing will arrive" has to still be on screen when the photographer looks up.
public enum ImageQualityProblem: Equatable, Sendable {
    /// RAW only with JPEG-only transfer: nothing is sent to the Mac at all.
    case rawOnly
    /// JPEG only: frames arrive, but no RAW is being kept on the card.
    case jpegOnly

    public var title: String {
        switch self {
        case .rawOnly: return "No photos are coming to the Mac"
        case .jpegOnly: return "No RAW files are being kept"
        }
    }

    public var message: String {
        switch self {
        case .rawOnly:
            return "The camera is saving RAW only, and only JPEGs are sent to the Mac. On the camera, set image quality to RAW+JPEG."
        case .jpegOnly:
            return "The camera is saving JPEG only, so there will be no RAW files on the card. On the camera, set image quality to RAW+JPEG."
        }
    }
}

/// The camera's own Auto power off (`autopoweroff`, PTP 0xD114 on EOS bodies).
///
/// Over Wi-Fi the camera *is* the network: when it powers itself down its access point goes with
/// it, the Mac falls back to another saved network, and the photographer is left with an app
/// waiting for a camera that is asleep in their hand. The first real R5 test lost its connection
/// ~40 s after the last shot in exactly that shape. libgphoto2 reports this as a bare number, and
/// what each number means differs by body, so the only reading trusted here is 0 / "Disable".
public enum AutoPowerOff {
    public static let configName = "autopoweroff"

    /// false: disabled. true: some timeout is set. nil: unrecognised — say nothing.
    public static func isEnabled(_ value: String) -> Bool? {
        let text = value.trimmingCharacters(in: .whitespaces).lowercased()
        if text.isEmpty { return nil }
        if text.contains("disable") || text == "off" || text == "none" { return false }
        if let number = Int(text) { return number != 0 }
        if let number = Double(text) { return number != 0 }
        return nil
    }

    public static let advice = "The camera's Auto power off is on, so it may switch itself off — and its Wi-Fi with it — when left alone. On the camera: Set-up menu → Power saving → Auto power off → Disable"
}

/// Wording for the connection pill's times, kept here so it can be tested.
public enum ElapsedText {
    /// "just now", "40 s ago", "3 min ago", "1 h 5 min ago".
    public static func ago(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 10 { return "just now" }
        if s < 60 { return "\(s) s ago" }
        let minutes = s / 60
        if minutes < 60 { return "\(minutes) min ago" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60) h ago" : "\(minutes / 60) h \(rest) min ago"
    }

    /// A running clock: "0:07", "12:30", "1:02:05".
    public static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}
