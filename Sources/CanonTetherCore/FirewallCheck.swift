import Foundation

/// What macOS's application firewall says about this app, from
/// `socketfilterfw --getglobalstate` and `--getappblocked <app>` (no admin rights needed).
///
/// Wi-Fi discovery *listens* — for the camera's announcements and the replies to the app's own
/// search — and the firewall silently drops incoming traffic for an app that hasn't been allowed.
/// Every rebuild of this unsigned app changes its signature, so macOS can ask again; until someone
/// clicks Allow, discovery hears nothing and nothing says why. The R5 rehearsal reproduced exactly
/// that: 2½ minutes of silence, then a connection the instant the prompt was answered.
public enum FirewallCheck: Equatable {
    case off, permitted, blocked, notListed, unknown

    public static func classify(globalState: String, appState: String) -> FirewallCheck {
        let global = globalState.lowercased()
        if global.contains("disabled") || global.contains("state = 0") { return .off }
        let app = appState.lowercased()
        if app.contains("is permitted") { return .permitted }
        if app.contains("is blocked") { return .blocked }
        if app.contains("not part of the firewall") { return .notListed }
        return .unknown
    }

    /// What to tell the photographer, or nil when discovery can hear the camera.
    public var advice: String? {
        switch self {
        case .blocked:
            return "The Mac's firewall is blocking camera discovery — allow CanonTether in System Preferences → Security & Privacy → Firewall Options, or type the camera's IP address in Preferences"
        case .notListed:
            return "If macOS asks whether CanonTether may accept incoming connections, click Allow — the app needs it to find the camera over Wi-Fi"
        case .off, .permitted, .unknown:
            return nil
        }
    }
}
