import Foundation
import CanonTetherCore

/// Sends every shot to Google Drive, into a folder named after the project folder on this Mac.
///
/// It sits beside the backup drives, not in place of them, and works differently. A backup drive
/// is fast and local, so a copy lands before the next frame. Drive is slow and remote: a 23 MB RAW
/// over ordinary Wi-Fi can take longer than the gap between two shots. So uploads go into a queue
/// that may fall behind and catch up later. The queue is saved to disk, so quitting mid-shoot or
/// losing the network costs only time. Nothing here can hold up the camera, and a failure never
/// costs the shot: it is already on this Mac and the backup drives.
@MainActor
final class DriveSync: ObservableObject {
    static let shared = DriveSync()

    // MARK: Settings

    private enum Keys {
        static let enabled = "driveSync.enabled"
        static let remote = "driveSync.remote"
        static let parent = "driveSync.parentFolder"
        static let clientID = "driveSync.clientID"
        static let clientSecret = "driveSync.clientSecret"
    }

    /// The account the app creates when someone signs in from Preferences. Accounts set up in
    /// rclone some other way are listed too, but are never deleted from here.
    static let appAccountPrefix = "canontether"

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.enabled)
            if isEnabled { kick() }
        }
    }
    @Published var remote: String {
        didSet {
            UserDefaults.standard.set(remote, forKey: Keys.remote)
            guard remote != oldValue else { return }
            accountState = .unknown
            projectFolderState = .unknown
        }
    }
    /// The Drive folder project folders are created inside. "" is the top level of My Drive.
    @Published var parentFolder: String {
        didSet {
            UserDefaults.standard.set(parentFolder, forKey: Keys.parent)
            if parentFolder != oldValue { projectFolderState = .unknown }
        }
    }
    @Published var clientID: String { didSet { UserDefaults.standard.set(clientID, forKey: Keys.clientID) } }
    @Published var clientSecret: String { didSet { UserDefaults.standard.set(clientSecret, forKey: Keys.clientSecret) } }

    // MARK: State

    enum AccountState: Equatable {
        case unknown, checking
        case signedIn(freeBytes: Int64?)
        case signInNeeded
        case unreachable(String)
    }

    enum FolderState: Equatable {
        case unknown, checking, exists, missing, creating
        case failed(String)
    }

    @Published private(set) var accounts: [Rclone.Account] = []
    @Published private(set) var accountState: AccountState = .unknown
    @Published private(set) var projectFolderState: FolderState = .unknown
    @Published private(set) var isSigningIn = false
    @Published private(set) var signInError: String?

    @Published private(set) var pendingCount = 0
    @Published private(set) var uploadingName: String?
    /// The latest problem worth showing, cleared as soon as an upload succeeds.
    @Published private(set) var problem: String?
    @Published private(set) var uploadedThisSession = 0

    private var queue = DriveUploadQueue()
    private var worker: Task<Void, Never>?
    private var uploadingPath: String?
    private var requeuedWhileUploading = false
    private var signInTask: Task<Void, Never>?

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.bool(forKey: Keys.enabled)
        remote = defaults.string(forKey: Keys.remote) ?? ""
        parentFolder = defaults.string(forKey: Keys.parent) ?? "Canon Tether"
        clientID = defaults.string(forKey: Keys.clientID) ?? ""
        clientSecret = defaults.string(forKey: Keys.clientSecret) ?? ""
        queue = Self.loadQueue()
        pendingCount = queue.count
    }

    /// Picks up uploads left over from the last run. Called once at launch.
    func start() {
        Task {
            await refreshAccounts()
            if remote.isEmpty, let only = accounts.first, accounts.count == 1 { remote = only.name }
            kick()
        }
    }

    var isConfigured: Bool { isEnabled && !remote.isEmpty && Rclone.isInstalled }

    /// The Drive folder the current project syncs to.
    var projectFolderPath: String {
        DrivePath.projectFolder(parent: parentFolder, project: CaptureLocation.directory)
    }

    // MARK: Queueing

    /// Queues a file from a project for upload. Safe to call from anywhere; does nothing while sync
    /// is off. The Drive path is fixed now, from the project the file belongs to, so switching
    /// projects later doesn't send a queued shot to the wrong folder.
    nonisolated static func enqueue(_ file: URL, inProjectAt project: URL) {
        Task { @MainActor in shared.enqueue(file, inProjectAt: project) }
    }

    func enqueue(_ file: URL, inProjectAt project: URL) {
        guard isConfigured else { return }
        let relative = CaptureBackup.relativePath(of: file, inProjectAt: project)
        let path = DrivePath.join(parentFolder, relative)
        queue.enqueue(DriveUpload(localPath: file.path, remote: remote, remotePath: path))
        // A file rewritten while it is uploading (a rating changing its sidecar) must go up again:
        // the upload in flight may have read the old version.
        if file.path == uploadingPath { requeuedWhileUploading = true }
        saveQueue()
        kick()
    }

    /// Queues everything already in the current project: the shots, their sidecars, and the merged
    /// image from each focus stack or HDR folder. Not the hidden bracket frames. Files already in
    /// Drive unchanged are skipped by rclone, so this is safe to press twice.
    func uploadExistingShots() {
        let project = CaptureLocation.directory
        for file in Self.deliverables(in: project) { enqueue(file, inProjectAt: project) }
    }

    nonisolated static func deliverables(in project: URL) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: project, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        var files = urls.filter {
            let ext = $0.pathExtension.lowercased()
            return (CaptureLocation.imageExtensions.contains(ext) || ext == "xmp")
                && !$0.lastPathComponent.hasPrefix(GPhotoSession.previewFilenamePrefix)
        }
        for url in urls where CaptureLocation.isStackFolder(url) {
            if let merged = CaptureLocation.mergedImage(inStackFolder: url) { files.append(merged) }
        }
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func retryNow() {
        queue.retryAllNow()
        saveQueue()
        problem = nil
        kick()
    }

    /// Empties the queue. Nothing on this Mac or already in Drive is touched.
    func clearQueue() {
        queue = DriveUploadQueue()
        saveQueue()
        pendingCount = 0
        problem = nil
    }

    // MARK: Worker

    private func kick() {
        guard worker == nil, isConfigured, !queue.isEmpty else { return }
        worker = Task { [weak self] in
            await self?.drain()
            self?.worker = nil
            // Something may have been queued just as the loop decided it was finished.
            self?.kick()
        }
    }

    private func drain() async {
        while !Task.isCancelled, isConfigured, !queue.isEmpty {
            if accountState == .signInNeeded { return } // resumes from signIn()
            let now = Date()
            guard let item = queue.next(at: now) else {
                // Everything is waiting out a retry delay. Sleep in short steps so Retry, a new
                // shot or sync being turned off is noticed promptly.
                let wait = min(5, max(0.5, (queue.earliestDue ?? now).timeIntervalSince(now)))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                continue
            }
            let file = URL(fileURLWithPath: item.localPath)
            guard FileManager.default.fileExists(atPath: file.path) else {
                // Deleted or moved to Trash before it went up: nothing left to send.
                queue.remove(item.localPath)
                saveQueue()
                continue
            }
            uploadingName = file.lastPathComponent
            uploadingPath = item.localPath
            requeuedWhileUploading = false
            let started = Date()
            let result = await Rclone.upload(file, remote: item.remote, path: item.remotePath)
            uploadingName = nil
            uploadingPath = nil

            if result.succeeded {
                // Only remove what was sent. If the file was re-queued while uploading (a rating
                // rewrote its sidecar), the entry now carries a fresh start and must go up again.
                if !requeuedWhileUploading { queue.remove(item.localPath) }
                uploadedThisSession += 1
                problem = nil
                if case .signedIn = accountState {} else { accountState = .signedIn(freeBytes: nil) }
                if projectFolderState == .missing { projectFolderState = .exists }
                FileHandle.appendLog(String(format: "drive: uploaded %@ -> %@:%@ in %.1fs",
                                            file.lastPathComponent, item.remote, item.remotePath,
                                            Date().timeIntervalSince(started)))
            } else {
                let error = result.errorText
                FileHandle.appendLog("drive: upload of \(file.lastPathComponent) FAILED — \(error)")
                switch DriveFailure.classify(error) {
                case .signInNeeded:
                    accountState = .signInNeeded
                    problem = "Google Drive sign-in has expired. Sign in again in Preferences → Google Drive."
                case .quotaExceeded:
                    problem = "Google Drive is full. Shots are waiting on this Mac."
                case .transient:
                    problem = "Can't reach Google Drive. Will keep retrying."
                }
                queue.markFailed(item.localPath, error: error, at: Date())
            }
            saveQueue()
        }
    }

    // MARK: Persistence

    private static var queueURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CanonTether", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("drive-upload-queue.json")
    }

    private static func loadQueue() -> DriveUploadQueue {
        guard let data = try? Data(contentsOf: queueURL),
              let queue = try? JSONDecoder().decode(DriveUploadQueue.self, from: data) else { return DriveUploadQueue() }
        return queue
    }

    private func saveQueue() {
        pendingCount = queue.count
        guard let data = try? JSONEncoder().encode(queue) else { return }
        try? data.write(to: Self.queueURL, options: .atomic)
    }

    // MARK: Accounts

    func refreshAccounts() async {
        guard Rclone.isInstalled else { accounts = []; return }
        accounts = (try? await Rclone.driveAccounts()) ?? []
        if !remote.isEmpty, !accounts.contains(where: { $0.name == remote }) {
            accountState = .signInNeeded
        }
    }

    /// Asks Drive for the account's storage, which only works with a valid sign-in.
    func checkAccount() async {
        guard !remote.isEmpty, accounts.contains(where: { $0.name == remote }) else { return }
        accountState = .checking
        let checking = remote
        do {
            // Listing the top level is quick and needs a live token, so it answers "is this sign-in
            // good?" in a second or two. Free space comes after, from a much slower call.
            _ = try await Rclone.folders(remote: checking, path: "")
            guard checking == remote else { return }
            accountState = .signedIn(freeBytes: nil)
            kick()
            if let free = try? await Rclone.storage(remote: checking).free,
               checking == remote, accountState == .signedIn(freeBytes: nil) {
                accountState = .signedIn(freeBytes: free)
            }
        } catch {
            let message = error.localizedDescription
            accountState = DriveFailure.classify(message) == .signInNeeded ? .signInNeeded : .unreachable(message)
        }
    }

    /// Signs in through the browser. Re-signs the selected account if there is one, keeping its
    /// name, so every upload already queued for it carries on. Otherwise creates the app's own
    /// account.
    func signIn(newAccount: Bool) {
        guard !isSigningIn else { return }
        isSigningIn = true
        signInError = nil
        let existing = newAccount ? nil : accounts.first(where: { $0.name == remote })
        let name = existing?.name ?? uniqueAccountName()
        let id = clientID.trimmingCharacters(in: .whitespaces)
        let secret = clientSecret.trimmingCharacters(in: .whitespaces)
        signInTask = Task {
            await performSignIn(name: name, exists: existing != nil, clientID: id, clientSecret: secret)
            isSigningIn = false
            signInTask = nil
        }
    }

    private func performSignIn(name: String, exists: Bool, clientID id: String, clientSecret secret: String) async {
        do {
            let token = try await Rclone.authorize(clientID: id, clientSecret: secret)
            try await Rclone.saveAccount(name: name, token: token, clientID: id, clientSecret: secret,
                                         exists: exists)
            FileHandle.appendLog("drive: signed in as rclone remote \(name)")
            await refreshAccounts()
            remote = name
            queue.retryAllNow()
            saveQueue()
            problem = nil
            await checkAccount()
            await checkProjectFolder()
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { signInError = error.localizedDescription }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
    }

    private func uniqueAccountName() -> String {
        let taken = Set(accounts.map(\.name))
        if !taken.contains(Self.appAccountPrefix) { return Self.appAccountPrefix }
        var n = 2
        while taken.contains("\(Self.appAccountPrefix)\(n)") { n += 1 }
        return "\(Self.appAccountPrefix)\(n)"
    }

    /// Only accounts this app created can be removed here. One set up in Terminal may be used for
    /// other things, and deleting it from a photo app would be a nasty surprise.
    func canSignOut(_ name: String) -> Bool { name.hasPrefix(Self.appAccountPrefix) }

    func signOut() async {
        guard canSignOut(remote) else { return }
        try? await Rclone.deleteAccount(remote)
        remote = ""
        await refreshAccounts()
    }

    // MARK: Project folder

    func checkProjectFolder() async {
        guard !remote.isEmpty else { projectFolderState = .unknown; return }
        let path = projectFolderPath
        projectFolderState = .checking
        do {
            let exists = try await Rclone.folderExists(remote: remote, path: path)
            guard path == projectFolderPath else { return } // project changed meanwhile
            projectFolderState = exists ? .exists : .missing
        } catch {
            projectFolderState = .failed(error.localizedDescription)
        }
    }

    /// Creates `<parent>/<project folder name>` in Drive. Harmless if it already exists.
    func createProjectFolder() async {
        guard !remote.isEmpty else { return }
        let path = projectFolderPath
        projectFolderState = .creating
        do {
            try await Rclone.makeFolder(remote: remote, path: path)
            FileHandle.appendLog("drive: created folder \(remote):\(path)")
            projectFolderState = .exists
        } catch {
            projectFolderState = .failed(error.localizedDescription)
        }
    }

    /// Called when the photographer switches project. With sync on, the matching Drive folder is
    /// made straight away, so it is there to share with a client before the first shot lands.
    func projectChanged() {
        projectFolderState = .unknown
        guard isConfigured else { return }
        Task { await createProjectFolder() }
    }
}
