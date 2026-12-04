import Foundation

/// Who made a photograph and on what terms, written into every capture as XMP.
///
/// XMP rather than legacy IPTC-IIM because it is the one form that works for every file this app
/// produces: embedded in a JPEG or TIFF, and as a `.xmp` sidecar beside a RAW, which is how
/// Lightroom, Bridge and Capture One expect credit on a CR2 they won't rewrite.
public struct CaptureCredit: Equatable, Codable, Sendable {
    public var creator: String
    /// Left blank, the notice is built from the creator and the year the shot was taken — the
    /// usual form, and one less thing to remember to update every January.
    public var copyright: String
    public var email: String
    public var website: String
    public var usageTerms: String

    public init(creator: String = "", copyright: String = "", email: String = "",
                website: String = "", usageTerms: String = "") {
        self.creator = creator
        self.copyright = copyright
        self.email = email
        self.website = website
        self.usageTerms = usageTerms
    }

    /// Nothing to write. An all-blank credit must not produce a file stamped with empty fields.
    public var isEmpty: Bool {
        [creator, copyright, email, website, usageTerms].allSatisfy { $0.trimmed.isEmpty }
    }

    /// The copyright line for a shot taken in `year`.
    public func copyrightNotice(year: Int) -> String? {
        if !copyright.trimmed.isEmpty { return copyright.trimmed }
        if !creator.trimmed.isEmpty { return "© \(year) \(creator.trimmed)" }
        return nil
    }

    /// A complete XMP document, or nil when there is nothing to say.
    ///
    /// Deliberately without the `<?xpacket?>` wrapper: ImageIO's `CGImageMetadataCreateFromXMPData`
    /// refuses a document carrying one (measured — it returns nil), and Lightroom's own sidecars
    /// start at `<x:xmpmeta>` too.
    public func xmpPacket(capturedAt date: Date) -> String? {
        guard !isEmpty else { return nil }
        let year = Calendar(identifier: .gregorian).component(.year, from: date)

        var body: [String] = []
        if !creator.trimmed.isEmpty {
            body.append("<dc:creator><rdf:Seq><rdf:li>\(Self.escaped(creator.trimmed))</rdf:li></rdf:Seq></dc:creator>")
        }
        if let notice = copyrightNotice(year: year) {
            body.append("<dc:rights>\(Self.alternative(notice))</dc:rights>")
            // Marks the image as copyrighted (rather than public domain) for apps that show it.
            body.append("<xmpRights:Marked>True</xmpRights:Marked>")
        }
        if !usageTerms.trimmed.isEmpty {
            body.append("<xmpRights:UsageTerms>\(Self.alternative(usageTerms.trimmed))</xmpRights:UsageTerms>")
        }
        if !website.trimmed.isEmpty {
            body.append("<xmpRights:WebStatement>\(Self.escaped(website.trimmed))</xmpRights:WebStatement>")
        }
        if !email.trimmed.isEmpty || !website.trimmed.isEmpty {
            var contact = "<Iptc4xmpCore:CreatorContactInfo rdf:parseType=\"Resource\">"
            if !email.trimmed.isEmpty {
                contact += "<Iptc4xmpCore:CiEmailWork>\(Self.escaped(email.trimmed))</Iptc4xmpCore:CiEmailWork>"
            }
            if !website.trimmed.isEmpty {
                contact += "<Iptc4xmpCore:CiUrlWork>\(Self.escaped(website.trimmed))</Iptc4xmpCore:CiUrlWork>"
            }
            body.append(contact + "</Iptc4xmpCore:CreatorContactInfo>")
        }

        return """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:xmpRights="http://ns.adobe.com/xap/1.0/rights/"
            xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/">
           \(body.joined(separator: "\n   "))
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
    }

    private static func alternative(_ text: String) -> String {
        "<rdf:Alt><rdf:li xml:lang=\"x-default\">\(escaped(text))</rdf:li></rdf:Alt>"
    }

    static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
