import Foundation

/// Where a project's files go in Google Drive, and the rules for the upload queue that gets them
/// there. Foundation-only so the tests run in CI; the rclone process work lives in the Lib target.
///
/// Drive is an *offsite* copy, not a backup drive: a 23 MB RAW over ordinary Wi-Fi can take longer
/// to upload than the gap between two shots, so the queue is allowed to fall behind and catch up.
/// It is persisted, so quitting mid-shoot (or the network dropping) costs nothing but time.
public enum DrivePath {
    /// Joins Drive folder components into one rclone path, dropping empty pieces and stray slashes,
    /// so "Shoots/", "/Shoots" and "Shoots" all mean the same folder.
    public static func join(_ components: String...) -> String { join(components) }

    public static func join(_ components: [String]) -> String {
        components
            .flatMap { $0.split(separator: "/", omittingEmptySubsequences: true) }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "/")
    }

    /// The Drive folder a project syncs to: `<parent>/<project folder name>`, so it carries the same
    /// name as the folder on this Mac.
    public static func projectFolder(parent: String, project: URL) -> String {
        join(parent, project.lastPathComponent)
    }

    /// The `remote:path` argument rclone takes.
    public static func spec(remote: String, path: String) -> String {
        "\(remote):\(path)"
    }

    /// A Drive folder name this Mac's folder name can't express without help. Drive folders may hold
    /// a "/", which rclone shows as the full-width "／"; a local folder never contains one, so the
    /// only thing to reject is an empty or dot-only name.
    public static func isUsableFolderName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && trimmed != "." && trimmed != ".." && !trimmed.contains("/")
    }
}

/// One file waiting to go to Drive.
public struct DriveUpload: Codable, Equatable, Identifiable {
    public var id: String { localPath }
    public let localPath: String
    /// rclone remote name, e.g. "canontether".
    public let remote: String
    /// Full Drive path of the file, folders included.
    public let remotePath: String
    public var attempts: Int
    public var notBefore: Date
    public var lastError: String?

    public init(localPath: String, remote: String, remotePath: String,
                attempts: Int = 0, notBefore: Date = .distantPast, lastError: String? = nil) {
        self.localPath = localPath
        self.remote = remote
        self.remotePath = remotePath
        self.attempts = attempts
        self.notBefore = notBefore
        self.lastError = lastError
    }
}

public struct DriveUploadQueue: Codable, Equatable {
    public private(set) var items: [DriveUpload] = []

    public init(items: [DriveUpload] = []) { self.items = items }

    public var isEmpty: Bool { items.isEmpty }
    public var count: Int { items.count }

    /// Adds a file. A file already waiting is replaced rather than queued twice. That happens when a
    /// rating rewrites a sidecar that hasn't gone up yet, and the newest version is the only one
    /// worth sending. Its retry delay resets, since the new version deserves a prompt attempt.
    public mutating func enqueue(_ upload: DriveUpload) {
        if let index = items.firstIndex(where: { $0.localPath == upload.localPath }) {
            items[index] = upload
        } else {
            items.append(upload)
        }
    }

    /// The oldest file whose retry delay has passed. Oldest first, so shots reach Drive in the
    /// order they were taken; a file that keeps failing waits out its delay without holding up the
    /// files behind it.
    public func next(at now: Date) -> DriveUpload? {
        items.first { $0.notBefore <= now }
    }

    /// When the earliest waiting file becomes due, for sleeping until then.
    public var earliestDue: Date? { items.map(\.notBefore).min() }

    public mutating func remove(_ localPath: String) {
        items.removeAll { $0.localPath == localPath }
    }

    /// Records a failed attempt and pushes the file back by an exponential delay: 10 s, 20 s, 40 s…
    /// capped at five minutes. Never dropped for failing: a dead network is the normal reason, and
    /// it comes back.
    public mutating func markFailed(_ localPath: String, error: String, at now: Date) {
        guard let index = items.firstIndex(where: { $0.localPath == localPath }) else { return }
        items[index].attempts += 1
        items[index].lastError = error
        items[index].notBefore = now.addingTimeInterval(Self.retryDelay(afterAttempts: items[index].attempts))
    }

    /// Makes every waiting file due now, e.g. after signing in again or the photographer pressing
    /// Retry.
    public mutating func retryAllNow() {
        for index in items.indices { items[index].notBefore = .distantPast }
    }

    public static let maximumRetryDelay: TimeInterval = 300

    public static func retryDelay(afterAttempts attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        return min(maximumRetryDelay, 10 * pow(2, Double(min(attempts - 1, 10))))
    }
}

/// What kind of trouble an rclone failure is, judged from its error output. It decides whether the
/// queue keeps retrying by itself or needs the photographer.
public enum DriveFailure: Equatable {
    /// The sign-in has expired or been revoked. Retrying won't help; signing in again will.
    case signInNeeded
    /// The Drive account is out of space.
    case quotaExceeded
    /// Everything else: usually the network, which comes back on its own.
    case transient

    public static func classify(_ output: String) -> DriveFailure {
        let text = output.lowercased()
        let auth = ["invalid_grant", "unauthorized_client", "invalid_client", "token expired",
                    "couldn't fetch token", "empty token", "didn't find section in config file",
                    "oauth2: cannot fetch token"]
        if auth.contains(where: text.contains) { return .signInNeeded }
        if text.contains("storagequotaexceeded") || text.contains("quota exceeded")
            || text.contains("insufficient storage") {
            return .quotaExceeded
        }
        return .transient
    }
}

/// Reading what `rclone authorize` prints. It brackets the token between two markers, after
/// telling the user to paste it on a remote machine.
public enum RcloneAuthorizeOutput {
    public static func token(in output: String) -> String? {
        guard let start = output.range(of: "--->"),
              let end = output.range(of: "<---End paste", range: start.upperBound..<output.endIndex)
        else { return nil }
        let token = output[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        // A token is a JSON object. Anything else means the format changed, and storing it would
        // leave a remote that fails on first use with an unhelpful error.
        guard token.hasPrefix("{"), token.hasSuffix("}") else { return nil }
        return token
    }
}
