import SwiftUI
import CanonTetherLib

/// Kills the gphoto2 shell on quit. Without this the child is reparented to launchd with its
/// PTP/IP session still open — the camera stays claimed by a ghost process, and neither a
/// relaunch of this app nor any other software can connect until it's manually killed.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        ChildProcessRegistry.shared.terminateAll()
    }

    /// Closing the main window quits. Leaving the app running windowless was a trap: the camera
    /// session belongs to the window's view model and kept running after the window closed, and a
    /// click on the Dock icon then built a *second* window with a second session. On the Dec 3 2026
    /// shoot two discovery loops ran for two hours, the spare one opening a PTP/IP connection to the
    /// camera every 100 s, being refused, and reporting "Reconnecting" over a link that was working.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct CanonTetherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // We talk to `gphoto2 --shell` over a pipe. When the camera drops the PTP/IP link the
        // shell process exits, and any write to that now-readerless pipe raises SIGPIPE — whose
        // default action silently kills our app (a signal, so `try?` can't catch it). Ignore it
        // process-wide so those writes fail as ordinary EPIPE errors we can recover from instead.
        signal(SIGPIPE, SIG_IGN)
        // A second copy would compete with the first for the camera's one connection. Hand over
        // to the copy already running and leave before anything here touches the network.
        if !SingleInstance.acquire() { exit(0) }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        // No window title in the toolbar: every control there now carries a text label, and the
        // title's width was what pushed Preferences into the overflow chevron.
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            // One window, one camera session: no File → New Window (see the app delegate).
            CommandGroup(replacing: .newItem) {}
            // The standard place for Preferences on a Mac (app menu, ⌘,) — always reachable,
            // whatever the toolbar has room for.
            CommandGroup(replacing: .appSettings) {
                Button("Preferences…") {
                    NotificationCenter.default.post(name: .showPreferences, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
