import SwiftUI
import AppKit
import CanonTetherCore

/// Preferences → Google Drive: sign in, choose where projects go, and make the project's folder.
struct DriveSettingsView: View {
    @ObservedObject private var drive = DriveSync.shared
    @State private var browsing = false
    @State private var showingClientID = false

    var body: some View {
        if !Rclone.isInstalled {
            notInstalled
        } else {
            VStack(alignment: .leading, spacing: 20) {
                accountSection
                Divider()
                foldersSection
                Divider()
                uploadsSection
            }
            .task {
                await drive.refreshAccounts()
                await drive.checkAccount()
                await drive.checkProjectFolder()
            }
        }
    }

    // MARK: Not installed

    private var notInstalled: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Google Drive").font(.headline)
            Text("Uploading to Google Drive uses rclone, a free tool that isn't installed on this Mac. Install it in Terminal, then reopen Preferences:")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("brew install rclone")
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("brew install rclone", forType: .string)
                }
            }
        }
    }

    // MARK: Account

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Google Account").font(.headline)

            if drive.accounts.isEmpty {
                Text("Not signed in.").font(.callout).foregroundStyle(.secondary)
                if !drive.isSigningIn {
                    Button("Sign In with Google…") { drive.signIn(newAccount: true) }
                }
            } else {
                HStack(spacing: 8) {
                    Picker("Account", selection: $drive.remote) {
                        if drive.remote.isEmpty { Text("Choose…").tag("") }
                        ForEach(drive.accounts) { account in Text(account.name).tag(account.name) }
                    }
                    .fixedSize()
                    .onChange(of: drive.remote) { _ in
                        Task {
                            await drive.checkAccount()
                            await drive.checkProjectFolder()
                        }
                    }
                    accountStatus
                    Spacer()
                }
                if !drive.isSigningIn {
                    HStack {
                        if !drive.remote.isEmpty {
                            Button("Sign In Again…") { drive.signIn(newAccount: false) }
                        }
                        Button("Add Account…") { drive.signIn(newAccount: true) }
                        if drive.canSignOut(drive.remote) {
                            Button("Sign Out") { Task { await drive.signOut() } }
                        }
                    }
                }
            }

            if drive.isSigningIn {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in your web browser…").font(.callout)
                    Button("Cancel") { drive.cancelSignIn() }
                }
            }
            if let error = drive.signInError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("Signing in opens Google's own sign-in page in your browser. The app never sees your password.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            clientIDSection
        }
    }

    @ViewBuilder
    private var accountStatus: some View {
        switch drive.accountState {
        case .unknown:
            EmptyView()
        case .checking:
            Text("Checking…").font(.caption).foregroundStyle(.secondary)
        case .signedIn(let free):
            Label(free.map { "Signed in · \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)) free" }
                  ?? "Signed in", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .signInNeeded:
            Label("Sign-in expired", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        case .unreachable(let message):
            Label("Can't reach Google Drive", systemImage: "wifi.exclamationmark")
                .font(.caption)
                .foregroundStyle(.orange)
                .help(message)
        }
    }

    private var selectedAccountUsesSharedClient: Bool {
        drive.accounts.first(where: { $0.name == drive.remote }).map { !$0.hasOwnClientID } ?? false
    }

    private var clientIDSection: some View {
        DisclosureGroup(isExpanded: $showingClientID) {
            VStack(alignment: .leading, spacing: 6) {
                Text("rclone's shared Google sign-in is being retired by Google. To keep uploads working, create your own free client ID in Google Cloud Console, paste it here, then press Sign In Again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("Client ID", text: $drive.clientID)
                    .textFieldStyle(.roundedBorder)
                SecureField("Client secret", text: $drive.clientSecret)
                    .textFieldStyle(.roundedBorder)
                Link("How to make a client ID (rclone docs)",
                     destination: URL(string: "https://rclone.org/drive/#making-your-own-client-id")!)
                    .font(.caption)
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 6) {
                Text("Your own Google client ID").font(.callout)
                if selectedAccountUsesSharedClient {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .help("This account uses rclone's shared client ID, which Google is retiring. Uploads may stop working until you set your own.")
                }
            }
        }
    }

    // MARK: Folders

    private var foldersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Folders").font(.headline)

            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Projects go in").font(.caption).foregroundStyle(.secondary)
                    Text(displayPath(drive.parentFolder)).font(.callout)
                        .lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Choose…") { browsing = true }
                    .disabled(browsing || drive.remote.isEmpty || drive.accountState == .signInNeeded)
            }

            // Inline, not a sheet: Preferences is itself a sheet, and on macOS 12 a `.sheet` inside it
            // dismissed Preferences the moment this tab was opened.
            if browsing {
                DriveFolderBrowser(remote: drive.remote, startPath: drive.parentFolder,
                                   onClose: { browsing = false }) { chosen in
                    drive.parentFolder = chosen
                    Task { await drive.checkProjectFolder() }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
            }

            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("This project").font(.caption).foregroundStyle(.secondary)
                    Text(displayPath(drive.projectFolderPath)).font(.callout)
                        .lineLimit(1).truncationMode(.middle)
                    projectFolderStatus
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(drive.projectFolderState == .exists ? "Folder Exists" : "Create Folder in Drive") {
                    Task { await drive.createProjectFolder() }
                }
                .disabled(drive.remote.isEmpty || drive.projectFolderState == .exists
                          || drive.projectFolderState == .creating || drive.projectFolderState == .checking)
            }

            Text("Each project gets a Drive folder with the same name as its folder on this Mac. With uploads on, the folder is made automatically whenever you switch projects.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var projectFolderStatus: some View {
        switch drive.projectFolderState {
        case .unknown: EmptyView()
        case .checking: Text("Checking Drive…").font(.caption).foregroundStyle(.secondary)
        case .creating: Text("Creating…").font(.caption).foregroundStyle(.secondary)
        case .exists:
            Label("In Drive", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
        case .missing:
            Label("Not in Drive yet", systemImage: "folder.badge.plus").font(.caption).foregroundStyle(.secondary)
        case .failed(let message):
            Text(message).font(.caption).foregroundStyle(.red).lineLimit(2).help(message)
        }
    }

    private func displayPath(_ path: String) -> String {
        path.isEmpty ? "My Drive" : "My Drive › " + path.split(separator: "/").joined(separator: " › ")
    }

    // MARK: Uploads

    private var uploadsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $drive.isEnabled) {
                Text("Upload shots to Google Drive").font(.headline)
            }
            .disabled(drive.remote.isEmpty)

            Text("Every shot (RAW, JPEG and its sidecar) and every merged stack or HDR goes to this project's Drive folder as it lands. Uploads wait in a queue, so a slow connection never holds up the camera, and anything not sent yet carries on after you reopen the app.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text(queueSummary).font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if drive.pendingCount > 0 {
                    Button("Retry Now") { drive.retryNow() }
                    Button("Clear Queue") { drive.clearQueue() }
                        .help("Stops sending the waiting shots. Nothing is deleted, here or in Drive.")
                }
            }
            if let problem = drive.problem {
                Text(problem).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button("Upload This Project's Existing Shots") { drive.uploadExistingShots() }
                .disabled(!drive.isConfigured)
                .help("Sends shots taken before uploads were turned on. Ones already in Drive are skipped.")
        }
    }

    private var queueSummary: String {
        if let name = drive.uploadingName {
            return "Uploading \(name)… \(drive.pendingCount) waiting"
        }
        if drive.pendingCount > 0 { return "\(drive.pendingCount) waiting to upload" }
        return drive.isEnabled ? "Everything is uploaded." : "Uploads are off."
    }
}

/// Browses the folders in Google Drive and picks one, with a way to make a new folder on the spot.
struct DriveFolderBrowser: View {
    let remote: String
    let onClose: () -> Void
    let onChoose: (String) -> Void

    @State private var path: String
    @State private var folders: [String] = []
    @State private var loading = false
    @State private var error: String?
    /// The folder being shown doesn't exist in Drive yet. That's the normal first-run state: the
    /// default "Canon Tether" folder is only made when something first goes into it.
    @State private var missing = false
    @State private var newFolderName = ""
    @State private var selection: String?

    init(remote: String, startPath: String, onClose: @escaping () -> Void,
         onChoose: @escaping (String) -> Void) {
        self.remote = remote
        self.onClose = onClose
        self.onChoose = onChoose
        _path = State(initialValue: startPath)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a Google Drive Folder").font(.callout.weight(.semibold))

            HStack(spacing: 6) {
                Button { goUp() } label: { Image(systemName: "chevron.left") }
                    .disabled(path.isEmpty)
                    .help("Up one folder")
                Text(path.isEmpty ? "My Drive" : "My Drive › " + path.split(separator: "/").joined(separator: " › "))
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
            }

            List(folders, id: \.self, selection: $selection) { name in
                Label(name, systemImage: "folder")
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { open(name) }
                    .onTapGesture { selection = name }
            }
            .frame(height: 220)
            .overlay {
                if missing {
                    VStack(spacing: 8) {
                        Text("“\(path.split(separator: "/").last.map(String.init) ?? path)” isn't in your Google Drive yet.")
                            .font(.callout)
                        Button("Create It") { createCurrentFolder() }
                    }
                    .padding()
                } else if let error {
                    Text(error).font(.caption).foregroundStyle(.red).padding()
                } else if !loading && folders.isEmpty {
                    Text("No folders here").font(.callout).foregroundStyle(.secondary)
                }
            }

            HStack {
                TextField("New folder name", text: $newFolderName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { createFolder() }
                Button("New Folder") { createFolder() }
                    .disabled(!DrivePath.isUsableFolderName(newFolderName))
            }

            HStack {
                Text("Double-click a folder to open it.").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button("Cancel") { onClose() }
                Button(chooseTitle) {
                    onChoose(selection.map { DrivePath.join(path, $0) } ?? path)
                    onClose()
                }
            }
        }
        .task(id: path) { await load() }
    }

    private var chooseTitle: String {
        if let selection { return "Use “\(selection)”" }
        return path.isEmpty ? "Use My Drive" : "Use This Folder"
    }

    private func open(_ name: String) {
        path = DrivePath.join(path, name)
    }

    private func goUp() {
        path = path.split(separator: "/").dropLast().joined(separator: "/")
    }

    private func load() async {
        loading = true
        error = nil
        missing = false
        selection = nil
        defer { loading = false }
        do {
            folders = try await Rclone.folders(remote: remote, path: path)
        } catch {
            folders = []
            let message = error.localizedDescription
            if message.localizedCaseInsensitiveContains("directory not found") {
                missing = true
            } else {
                self.error = message
            }
        }
    }

    private func createCurrentFolder() {
        Task {
            loading = true
            do {
                try await Rclone.makeFolder(remote: remote, path: path)
                await load()
            } catch {
                self.error = error.localizedDescription
                loading = false
            }
        }
    }

    private func createFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespaces)
        guard DrivePath.isUsableFolderName(name) else { return }
        Task {
            loading = true
            do {
                try await Rclone.makeFolder(remote: remote, path: DrivePath.join(path, name))
                newFolderName = ""
                await load()
                selection = name
            } catch {
                self.error = error.localizedDescription
                loading = false
            }
        }
    }
}

/// A one-line upload status for the bar under the viewer. Only shown while uploads are on.
struct DriveSyncIndicator: View {
    @ObservedObject private var drive = DriveSync.shared

    var body: some View {
        if drive.isEnabled && !drive.remote.isEmpty {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .foregroundStyle(drive.problem == nil ? Color.secondary : Color.orange)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(drive.problem == nil ? Color.secondary : Color.orange)
            }
            .help(drive.problem ?? "Shots are uploaded to Google Drive › \(drive.projectFolderPath)")
        }
    }

    private var icon: String {
        if drive.problem != nil { return "exclamationmark.icloud" }
        return drive.pendingCount > 0 ? "icloud.and.arrow.up" : "checkmark.icloud"
    }

    private var text: String {
        if drive.problem != nil { return "Drive: \(drive.pendingCount) waiting" }
        if drive.pendingCount > 0 { return "Uploading to Drive · \(drive.pendingCount) left" }
        return "Drive up to date"
    }
}
