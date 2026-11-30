import Foundation
import CanonTetherCore

/// Thin wrapper around the `rclone` command-line tool, which is how this app reaches Google Drive.
///
/// rclone rather than the Drive API directly: it needs no Google Cloud project to get started, it
/// runs on macOS releases Google's own Drive app no longer supports, and it already does resumable
/// chunked uploads and token refresh. It reads the user's normal rclone config
/// (`~/.config/rclone/rclone.conf`), so an account already set up in a terminal shows up here too.
enum Rclone {
    struct Result {
        let status: Int32
        let stdout: String
        let stderr: String
        var succeeded: Bool { status == 0 }
        /// stderr with rclone's notice about its shared Google client ID filtered out — it is printed
        /// on every command and would otherwise be the "error" shown for any failure.
        var errorText: String {
            let lines = stderr.split(separator: "\n")
                .filter { !$0.contains("shared Google Drive client_id") }
                .map { Self.stripLogPrefix(String($0)) }
            let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "rclone exited with status \(status)" : text
        }

        /// "2026/11/10 09:58:52 ERROR : error listing: …" → "error listing: …".
        static func stripLogPrefix(_ line: String) -> String {
            guard let range = line.range(of: #"^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} [A-Z]+\s*:\s*"#,
                                         options: .regularExpression) else { return line }
            return String(line[range.upperBound...])
        }
    }

    enum Failure: LocalizedError {
        case notInstalled
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled: return "rclone isn't installed. Install it with: brew install rclone"
            case .failed(let message): return message
            }
        }
    }

    /// Bundled first (if a future build ships it inside the app), then Homebrew on Intel and Apple
    /// Silicon.
    private static var candidatePaths: [String] {
        [Bundle.main.resourceURL?.appendingPathComponent("rclone/rclone").path,
         "/usr/local/bin/rclone",
         "/opt/homebrew/bin/rclone"].compactMap { $0 }
    }

    static var binary: String? {
        candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isInstalled: Bool { binary != nil }

    /// Runs rclone off the calling thread. Cancelling the task terminates the process, which is how a
    /// sign-in waiting on the browser is abandoned.
    static func run(_ arguments: [String], timeout: TimeInterval? = 120) async throws -> Result {
        guard let binary else { throw Failure.notInstalled }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    do { try process.run() } catch {
                        continuation.resume(throwing: Failure.failed("Couldn't start rclone: \(error.localizedDescription)"))
                        return
                    }
                    let timedOut = DataBox()
                    if let timeout {
                        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                            if process.isRunning { timedOut.data = Data([1]); process.terminate() }
                        }
                    }
                    // Both pipes drained concurrently: a process that fills one pipe's buffer while
                    // we block reading the other would never exit.
                    let errData = DataBox()
                    let group = DispatchGroup()
                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        errData.data = err.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }
                    let outData = out.fileHandleForReading.readDataToEndOfFile()
                    group.wait()
                    process.waitUntilExit()
                    if !timedOut.data.isEmpty {
                        continuation.resume(returning: Result(status: -1, stdout: "",
                                                              stderr: "Google Drive didn't answer in time."))
                        return
                    }
                    continuation.resume(returning: Result(status: process.terminationStatus,
                                                          stdout: String(decoding: outData, as: UTF8.self),
                                                          stderr: String(decoding: errData.data, as: UTF8.self)))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    /// Written by one reader thread, read only after `group.wait()`.
    private final class DataBox: @unchecked Sendable { var data = Data() }

    private static func require(_ arguments: [String], timeout: TimeInterval? = 120) async throws -> Result {
        let result = try await run(arguments, timeout: timeout)
        guard result.succeeded else { throw Failure.failed(result.errorText) }
        return result
    }

    // MARK: Accounts

    /// Google Drive accounts in the rclone config. Read from `config dump`, which also holds the
    /// tokens; only names and whether a private client ID is set are kept.
    struct Account: Identifiable, Equatable {
        let name: String
        let hasOwnClientID: Bool
        var id: String { name }
    }

    static func driveAccounts() async throws -> [Account] {
        let result = try await require(["config", "dump"], timeout: 20)
        guard let data = result.stdout.data(using: .utf8),
              let dump = try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return [] }
        return dump.compactMap { name, options in
            guard options["type"] as? String == "drive" else { return nil }
            let clientID = (options["client_id"] as? String) ?? ""
            return Account(name: name, hasOwnClientID: !clientID.isEmpty)
        }
        .sorted { $0.name < $1.name }
    }

    /// Opens Google's sign-in page in the browser and waits for the photographer to finish there.
    /// Returns the token. No timeout, because people take their time with sign-in pages; the caller
    /// cancels the task to give up.
    static func authorize(clientID: String?, clientSecret: String?) async throws -> String {
        var arguments = ["authorize", "drive"]
        if let clientID, let clientSecret, !clientID.isEmpty, !clientSecret.isEmpty {
            arguments += [clientID, clientSecret]
        }
        let result = try await run(arguments, timeout: nil)
        guard result.succeeded else { throw Failure.failed(result.errorText) }
        guard let token = RcloneAuthorizeOutput.token(in: result.stdout) else {
            throw Failure.failed("Google sign-in finished, but rclone didn't return a token.")
        }
        return token
    }

    /// Saves a signed-in account, creating it or replacing the token of one that already exists.
    ///
    /// `--non-interactive` because there is no terminal to answer rclone's questions. With a token
    /// supplied, rclone writes the remote and then asks whether to refresh that token. That question
    /// is printed as JSON and left unanswered, which is fine: the remote is already saved and works.
    static func saveAccount(name: String, token: String, clientID: String?, clientSecret: String?,
                            exists: Bool) async throws {
        var options = ["token", token]
        if let clientID, let clientSecret, !clientID.isEmpty, !clientSecret.isEmpty {
            options += ["client_id", clientID, "client_secret", clientSecret]
        }
        if exists {
            _ = try await require(["config", "update", name] + options + ["--non-interactive"], timeout: 30)
        } else {
            _ = try await require(["config", "create", name, "drive", "scope", "drive"] + options
                                  + ["--non-interactive"], timeout: 30)
        }
    }

    static func deleteAccount(_ name: String) async throws {
        _ = try await require(["config", "delete", name], timeout: 20)
    }

    struct Storage {
        let total: Int64?
        let used: Int64?
        let free: Int64?
    }

    /// Account storage.
    static func storage(remote: String) async throws -> Storage {
        // Slow on Drive (measured ~35 s), so it is never what decides whether sign-in works.
        let result = try await require(["about", "\(remote):", "--json"], timeout: 120)
        let json = (try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8))) as? [String: Any] ?? [:]
        func number(_ key: String) -> Int64? { (json[key] as? NSNumber)?.int64Value }
        return Storage(total: number("total"), used: number("used"), free: number("free"))
    }

    // MARK: Folders

    /// The folders directly inside `path` ("" is My Drive's top level), sorted by name.
    static func folders(remote: String, path: String) async throws -> [String] {
        let result = try await require(["lsjson", DrivePath.spec(remote: remote, path: path),
                                        "--dirs-only", "--no-modtime", "--no-mimetype"], timeout: 60)
        let entries = (try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8))) as? [[String: Any]] ?? []
        return entries.compactMap { $0["Name"] as? String }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Whether a folder exists. Looked up in its parent, because `lsjson` of a missing path errors in
    /// a way that can't be told apart from a network failure.
    static func folderExists(remote: String, path: String) async throws -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { return true } // My Drive itself
        let parent = parts.dropLast().joined(separator: "/")
        if !parent.isEmpty, !(try await folderExists(remote: remote, path: parent)) { return false }
        return try await folders(remote: remote, path: parent).contains(name)
    }

    /// Creates a folder and any missing parents. Does nothing if it already exists: Drive allows two
    /// folders with one name, and rclone checks first so a second press doesn't make a duplicate.
    static func makeFolder(remote: String, path: String) async throws {
        _ = try await require(["mkdir", DrivePath.spec(remote: remote, path: path)], timeout: 60)
    }

    // MARK: Upload

    /// Uploads one file to an exact Drive path. rclone skips the upload if an identical file (same
    /// size and modification time) is already there, so re-sending is cheap; a rewritten sidecar
    /// has a new modification time and goes up again.
    static func upload(_ local: URL, remote: String, path: String) async -> Result {
        let arguments = ["copyto", local.path, DrivePath.spec(remote: remote, path: path),
                         "--retries", "1", "--low-level-retries", "3",
                         "--drive-chunk-size", "32M", "--stats", "0", "--log-level", "ERROR"]
        do {
            // Generous, because a RAW over slow hotel Wi-Fi can take minutes. Bounded, because a
            // stalled connection must eventually come back as a failure the queue can retry.
            return try await run(arguments, timeout: 30 * 60)
        } catch {
            return Result(status: -1, stdout: "", stderr: error.localizedDescription)
        }
    }
}
