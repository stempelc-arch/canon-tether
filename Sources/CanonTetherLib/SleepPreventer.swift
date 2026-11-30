import Foundation

/// Keeps the Mac awake — and its screens on — while enabled, using the standard `ProcessInfo` activity API
/// (the same mechanism behind `caffeinate`) rather than raw IOKit assertions.
final class SleepPreventer: ObservableObject {
    @Published private(set) var isPreventingSleep = false

    private var activityToken: NSObjectProtocol?

    func toggle() {
        isPreventingSleep ? disable() : enable()
    }

    private func enable() {
        guard activityToken == nil else { return }
        // `.idleDisplaySleepDisabled` is what makes this button do anything. The session already
        // holds `.userInitiated` for the app's whole lifetime (GPhotoSession's App Nap guard), and
        // that includes idle *system* sleep — so a button asking only for that changed nothing,
        // and the screen (and the client monitor) still went dark on the display-sleep timer.
        // Keeping the displays on is what "keep awake" means during a shoot.
        //
        // .background keeps the assertion honored under App Nap once the app
        // isn't frontmost (e.g. user tabs away mid-shoot) — without it macOS can
        // throttle the process and silently drop the sleep assertion.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated, .background],
            reason: "Tethered shooting session"
        )
        isPreventingSleep = true
    }

    private func disable() {
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        isPreventingSleep = false
    }
}
