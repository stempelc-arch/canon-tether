import Foundation
import Darwin
import CanonTetherCore

/// Finds Canon cameras by listening for their SSDP announcements — the discovery path for **Wi-Fi**
/// (EOS R5 and friends), where the ARP-and-link-local heuristics in `GPhotoSession` don't apply.
///
/// Passive listening on 239.255.255.250:1900 can't disturb a pairing camera: the documented
/// footgun is a TCP connect-then-close on 15740, and nothing here opens a TCP connection at all.
/// Announcements alone aren't enough, though: a camera announces when it enters EOS Utility mode
/// and then only every few minutes, so an app launched after that moment would wait. So it also
/// sends an M-SEARCH for Canon's service now and then — but **only out of non-link-local
/// interfaces**. The wired 1DX II path (169.254.x) is proven and touchy, and keeping every new
/// packet off it means this feature cannot regress it.
final class CameraAnnouncementListener: @unchecked Sendable {
    static let shared = CameraAnnouncementListener()

    private static let groupAddress = "239.255.255.250"
    private static let port: UInt16 = 1900
    /// An announcement older than this no longer vouches for its address (DHCP may have moved on).
    private static let freshness: TimeInterval = 15 * 60
    private static let searchInterval: TimeInterval = 8

    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var joined: Set<String> = []
    private var seen: [String: Date] = [:]
    private var lastSearch = Date.distantPast
    private var searchCount = 0
    private var thread: Thread?
    private var logger: (@Sendable (String) -> Void)?

    /// Opens the socket and starts the receive thread. Safe to call repeatedly.
    func start(log: @escaping @Sendable (String) -> Void) {
        lock.lock(); defer { lock.unlock() }
        logger = log
        guard socketFD < 0 else { return }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { log("ssdp: socket() failed, errno \(errno)"); return }
        var yes: Int32 = 1
        // Other processes (EOS Utility, media apps) may hold 1900 too — share it.
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            log("ssdp: bind to :1900 failed, errno \(errno) — Wi-Fi discovery unavailable")
            close(fd)
            return
        }
        socketFD = fd
        let thread = Thread { [weak self] in self?.receiveLoop(fd) }
        thread.name = "CanonTether SSDP"
        thread.qualityOfService = .utility
        thread.start()
        self.thread = thread
        log("ssdp: listening for Canon cameras on :1900")
    }

    /// Joins the multicast group on any interface that has appeared since the last call (Wi-Fi
    /// coming up, joining the camera's own access point), and sends a search if one is due.
    /// Called from the discovery loop, so it costs nothing to call often.
    func poll() {
        lock.lock(); defer { lock.unlock() }
        guard socketFD >= 0 else { return }
        let interfaces = NetworkInterfaceScanner.ipv4Interfaces()
        for interface in interfaces where !joined.contains(interface.ipAddress) {
            var request = ip_mreq()
            inet_pton(AF_INET, Self.groupAddress, &request.imr_multiaddr)
            inet_pton(AF_INET, interface.ipAddress, &request.imr_interface)
            let result = setsockopt(socketFD, IPPROTO_IP, IP_ADD_MEMBERSHIP, &request,
                                    socklen_t(MemoryLayout<ip_mreq>.size))
            // EADDRINUSE: already a member (e.g. the address was re-added) — that's success.
            if result == 0 || errno == EADDRINUSE {
                joined.insert(interface.ipAddress)
                logger?("ssdp: joined multicast on \(interface.name) (\(interface.ipAddress))")
            }
        }
        // Forget addresses that went away, so a returning interface is joined again.
        joined.formIntersection(interfaces.map(\.ipAddress))

        guard Date().timeIntervalSince(lastSearch) >= Self.searchInterval else { return }
        lastSearch = Date()
        // Alternate the exact Canon service with a search of everything: an R5 Mark II or R5 C
        // advertising a variant name only answers the second. Replies are filtered on arrival.
        searchCount += 1
        let searchType = searchCount % 2 == 0 ? "ssdp:all" : SSDPAnnouncement.canonServiceType
        let message = Array(SSDPAnnouncement.searchRequest(searchType: searchType).utf8)
        for interface in interfaces where !interface.ipAddress.hasPrefix("169.254.") {
            var outgoing = in_addr()
            inet_pton(AF_INET, interface.ipAddress, &outgoing)
            setsockopt(socketFD, IPPROTO_IP, IP_MULTICAST_IF, &outgoing, socklen_t(MemoryLayout<in_addr>.size))
            var destination = sockaddr_in()
            destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            destination.sin_family = sa_family_t(AF_INET)
            destination.sin_port = Self.port.bigEndian
            inet_pton(AF_INET, Self.groupAddress, &destination.sin_addr)
            _ = withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(socketFD, message, message.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// Addresses that announced Canon's EOS Utility service recently, newest first.
    func recentCameras() -> [String] {
        lock.lock(); defer { lock.unlock() }
        let cutoff = Date().addingTimeInterval(-Self.freshness)
        return seen.filter { $0.value > cutoff }.sorted { $0.value > $1.value }.map(\.key)
    }

    private func receiveLoop(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var from = sockaddr_in()
            var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLength)
                }
            }
            guard count > 0 else {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                logger?("ssdp: receive stopped, errno \(errno)")
                return
            }
            guard let text = String(bytes: buffer[0..<count], encoding: .utf8),
                  let message = SSDPAnnouncement(text) else { continue }
            var raw = from.sin_addr
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &raw, &host, socklen_t(host.count))
            let source = String(cString: host)
            if message.isCanonCamera {
                record(source, message)
            } else if message.isOtherCanonService {
                noteOtherCanon(source, message)
            }
        }
    }

    private var otherCanonLogged: Set<String> = []

    private func noteOtherCanon(_ source: String, _ message: SSDPAnnouncement) {
        lock.lock()
        let isNew = otherCanonLogged.insert(source).inserted
        let log = logger
        lock.unlock()
        guard isNew else { return }
        let type = message.headers["nt"] ?? message.headers["st"] ?? message.headers["usn"] ?? "?"
        log?("ssdp: non-camera Canon service from \(source): \(type) — ignored")
    }

    private func record(_ source: String, _ message: SSDPAnnouncement) {
        lock.lock()
        let isNew = seen[source] == nil
        switch message.kind {
        case .byebye:
            // The 1DX II says byebye and then alive again ~5 s later as part of pairing, so a
            // byebye is not "gone" — just don't let it count as fresh evidence.
            break
        default:
            seen[source] = Date()
        }
        let log = logger
        lock.unlock()
        if isNew || message.kind == .byebye {
            log?("ssdp: Canon camera \(message.kind) from \(source) (location host \(message.locationHost ?? "none"))")
        }
    }
}
