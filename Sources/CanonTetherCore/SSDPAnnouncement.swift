import Foundation

/// A UPnP/SSDP datagram, as a Canon EOS body sends it while it is in "Remote control (EOS Utility)"
/// mode — over wired LAN (1D X Mark II) or Wi-Fi (EOS R5 and other mirrorless bodies).
///
/// This is how a camera on **Wi-Fi** is found. Wired discovery leans on the link being a direct
/// cable with self-assigned 169.254 addresses on both ends; on Wi-Fi the camera sits on the
/// router's subnet beside phones, printers and laptops, so "any neighbour that answers a ping" is
/// meaningless there. The camera's own announcement of Canon's EOS Utility service is unambiguous,
/// and its source address is where to connect.
public struct SSDPAnnouncement: Equatable {
    /// Canon's EOS Utility pairing service, seen on both the 1DX II's wired LAN and EOS R Wi-Fi.
    public static let canonServiceType = "urn:schemas-canon-com:service:ICPO-WFTEOSSystemService:1"

    public enum Kind: Equatable {
        /// `NOTIFY * HTTP/1.1` with `NTS: ssdp:alive` — the device is up.
        case alive
        /// `NOTIFY` with `NTS: ssdp:byebye` — the device is leaving (or about to re-announce).
        case byebye
        /// `HTTP/1.1 200 OK` — a reply to our own M-SEARCH.
        case searchResponse
        /// Another device's M-SEARCH, or anything else that parses but says nothing about a device.
        case other
    }

    public let kind: Kind
    /// Header names lower-cased; values trimmed.
    public let headers: [String: String]

    /// Parses one datagram. Returns nil for anything that is not an SSDP/HTTP-over-UDP message.
    public init?(_ text: String) {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        guard let start = lines.first?.trimmingCharacters(in: .whitespaces).uppercased() else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            headers[name] = value
        }
        self.headers = headers
        if start.hasPrefix("NOTIFY") {
            switch headers["nts"]?.lowercased() {
            case "ssdp:alive": kind = .alive
            case "ssdp:byebye": kind = .byebye
            default: kind = .other
            }
        } else if start.hasPrefix("HTTP/1.1 200") || start.hasPrefix("HTTP/1.0 200") {
            kind = .searchResponse
        } else if start.hasPrefix("M-SEARCH") {
            kind = .other
        } else {
            return nil
        }
    }

    /// Whether this message is a Canon camera describing its EOS Utility service.
    ///
    /// Matched on the service type (in `NT` for a NOTIFY, `ST` for a search reply, and always in
    /// `USN`). Deliberately *not* on "canon" anywhere in the message: Canon printers speak UPnP on
    /// the same networks, and connecting gphoto2 to a printer costs a 100-second timeout.
    ///
    /// Any `ICPO-…EOS…Service` counts, not only the exact `ICPO-WFTEOSSystemService` the 1DX II
    /// advertises: newer bodies (R5 Mark II, R5 C) may name a variant, and the camera-only `ICPO`
    /// prefix plus "EOS" is what separates a camera from everything else Canon puts on a network.
    public var isCanonCamera: Bool {
        guard kind != .other else { return false }
        return ["nt", "st", "usn"].contains { key in
            guard let value = headers[key]?.lowercased() else { return false }
            return value.contains("icpo-") && value.contains("eos")
        }
    }

    /// A Canon UPnP service that is *not* a camera by `isCanonCamera` — logged, never connected
    /// to, so a body advertising something unexpected shows up in the log on the day.
    public var isOtherCanonService: Bool {
        guard kind != .other, !isCanonCamera else { return false }
        return ["nt", "st", "usn"].contains { headers[$0]?.lowercased().contains("schemas-canon-com") == true }
    }

    /// The host named in `LOCATION` (the camera's UPnP description URL), if present.
    public var locationHost: String? {
        guard let location = headers["location"], let url = URL(string: location) else { return nil }
        return url.host
    }

    /// The M-SEARCH that asks Canon cameras on the network to identify themselves.
    /// `searchType` defaults to Canon's service; `"ssdp:all"` asks every device, which is how a
    /// body advertising a *variant* service name still answers a search.
    public static func searchRequest(mx: Int = 2, searchType: String = canonServiceType) -> String {
        "M-SEARCH * HTTP/1.1\r\n"
            + "HOST: 239.255.255.250:1900\r\n"
            + "MAN: \"ssdp:discover\"\r\n"
            + "MX: \(mx)\r\n"
            + "ST: \(searchType)\r\n"
            + "\r\n"
    }
}
