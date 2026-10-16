import SwiftUI
import CanonTetherCore

/// What the client monitor is currently showing, chosen by the photographer in the main window.
enum ReviewMode: String, CaseIterable, Identifiable {
    case latest      // always the newest capture as it lands
    case selected    // one shot the photographer picked
    case slideshow   // rolling loop through flagged shots

    var id: String { rawValue }

    var label: String {
        switch self {
        case .latest: return "Latest"
        case .selected: return "Selected"
        case .slideshow: return "Slideshow"
        }
    }

    var symbol: String {
        switch self {
        case .latest: return "bolt.fill"
        case .selected: return "hand.point.up.left.fill"
        case .slideshow: return "play.rectangle.fill"
        }
    }
}

/// What the assistant's MAIN viewer shows, chosen independently of the client monitor.
enum MainViewerMode: String, CaseIterable, Identifiable {
    case latest   // follow the newest capture as it lands
    case held     // stay on the inspected shot so it can be studied/flagged

    var id: String { rawValue }
    var label: String { self == .latest ? "Latest" : "Hold" }
    var symbol: String { self == .latest ? "bolt.fill" : "hand.raised.fill" }
}

/// Shared state bridging the photographer's controls (main window) and the client monitor (review
/// window). Both observe this object, so changing the mode/selection here is reflected live on the
/// client's screen. Flags are persisted as native macOS Finder tags, so picks also show up (and can
/// be filtered) in Finder and survive app restarts.
@MainActor
final class ReviewModel: ObservableObject {
    /// The Finder tag used to mark a photo as a client pick. Visible in Finder's sidebar/columns.
    static let flagTag = CullState.flagTag

    static let slideshowIntervalKey = "slideshowInterval"

    @Published var mode: ReviewMode = .latest {
        didSet {
            // Switching the picker to "Selected" puts the shot the assistant is currently inspecting
            // on the client screen right away — otherwise the mode reads as a no-op until they
            // happen to use "Show on Client Monitor". `showOnClient` relies on setting the mode
            // *before* the pin so its explicit choice wins over this seed.
            if mode == .selected, let selectedURL { clientPinnedURL = selectedURL }
            restartSlideshow()
        }
    }
    /// The assistant's inspect cursor in the MAIN window — what "Hold" shows and what F flags.
    /// Deliberately independent of the client monitor's pinned photo (`clientPinnedURL`).
    @Published var selectedURL: URL?
    /// Whether the main viewer follows the newest capture ("Latest") or stays on `selectedURL`
    /// ("Hold") so the assistant can inspect/flag a shot while new frames keep coming in.
    @Published var mainViewerMode: MainViewerMode = .latest {
        didSet {
            // Toggling back to Latest should snap the cursor (and so the filmstrip, which follows
            // `selectedURL`) to the newest shot right away — otherwise it only catches up once the
            // next capture lands and `sync` runs.
            if mainViewerMode == .latest { selectedURL = lastKnownCaptures.last }
        }
    }
    /// What the client monitor shows in its "Selected" mode. While that mode is active it tracks the
    /// assistant's inspect cursor; in Latest/Slideshow the cursor moves freely without disturbing
    /// the client's screen.
    @Published var clientPinnedURL: URL?
    @Published private(set) var flagged: Set<URL> = []
    /// Star ratings (1…5) and rejects, kept as Finder tags exactly like flags. See `CullState`.
    @Published private(set) var ratings: [URL: Int] = [:]
    @Published private(set) var rejected: Set<URL> = []
    @Published var slideshowInterval: Double = (UserDefaults.standard.object(forKey: slideshowIntervalKey) as? Double) ?? 4 {
        didSet {
            UserDefaults.standard.set(slideshowInterval, forKey: Self.slideshowIntervalKey)
            if mode == .slideshow { restartSlideshow() }
        }
    }
    @Published private(set) var slideshowIndex = 0

    private var slideshowTask: Task<Void, Never>?
    private var lastKnownCaptures: [URL] = []

    /// The single image the CLIENT monitor should display right now, given the session's captures.
    func displayedURL(in captures: [URL]) -> URL? {
        switch mode {
        case .latest:
            return captures.last
        case .selected:
            return clientPinnedURL ?? captures.last
        case .slideshow:
            let ordered = flaggedOrdered(in: captures)
            guard !ordered.isEmpty else { return nil }
            return ordered[slideshowIndex % ordered.count]
        }
    }

    /// The image the MAIN viewer (assistant's window) should show: the newest capture in Latest
    /// mode, or the held/inspected shot in Hold mode.
    func mainViewerURL(in captures: [URL]) -> URL? {
        switch mainViewerMode {
        case .latest: return captures.last
        case .held: return selectedURL ?? captures.last
        }
    }

    func flaggedOrdered(in captures: [URL]) -> [URL] {
        captures.filter { flagged.contains($0) }.reversed()
    }

    func isFlagged(_ url: URL) -> Bool { flagged.contains(url) }
    func rating(of url: URL) -> Int { ratings[url] ?? 0 }
    func isRejected(_ url: URL) -> Bool { rejected.contains(url) }

    func cullState(of url: URL) -> CullState {
        CullState(flagged: flagged.contains(url), rejected: rejected.contains(url), rating: rating(of: url))
    }

    /// Drops every pointer into the current project's photos, for a project (capture-folder) switch.
    /// Without this the client monitor's `clientPinnedURL` — which `displayedURL` falls back to —
    /// would keep showing a photo from the old folder after the gallery has cleared. Flags aren't
    /// restored here; the `sync` that follows the new folder's `captures` reloads them from the
    /// files' Finder tags.
    func resetForNewProject() {
        selectedURL = nil
        clientPinnedURL = nil
        flagged = []
        ratings = [:]
        rejected = []
        flagKnown = []
        slideshowIndex = 0
        lastKnownCaptures = []
        restartSlideshow()
    }

    /// Keeps flags and the inspect cursor in sync as new shots arrive. While following Latest, the
    /// cursor tracks the newest frame so F flags the shot currently on screen.
    func sync(with captures: [URL]) {
        lastKnownCaptures = captures
        loadTags(from: captures)
        if selectedURL == nil || mainViewerMode == .latest {
            selectedURL = captures.last
        }
        // Deliberately NOT restarting the slideshow here: restart zeroes the index, and during
        // active shooting every arriving frame triggers a sync — the client slideshow would snap
        // back to the first flagged shot forever, never advancing. The timer keeps its own pace
        // and re-reads the flagged list live each tick, so it needs no nudge from capture churn.
    }

    /// The assistant taps/scrubs to a shot to inspect and flag it: holds the main viewer on it. In
    /// Latest/Slideshow this leaves the client monitor untouched; in "Selected" the client is
    /// following the cursor by definition, so it moves with them.
    func hold(_ url: URL?) {
        guard let url else { return }
        selectedURL = url
        mainViewerMode = .held
        if mode == .selected { clientPinnedURL = url }
    }

    /// Explicitly pushes a shot to the client monitor's "Selected" mode — the deliberate "show the
    /// client this one" action, which doesn't move the assistant's own inspect cursor.
    func showOnClient(_ url: URL?) {
        guard let url else { return }
        // Order matters: entering `.selected` seeds the pin from `selectedURL`, so pin afterwards.
        mode = .selected
        clientPinnedURL = url
    }

    func step(_ delta: Int, in captures: [URL]) {
        guard !captures.isEmpty else { return }
        let current = selectedURL.flatMap { captures.firstIndex(of: $0) } ?? captures.count - 1
        let next = min(max(current + delta, 0), captures.count - 1)
        hold(captures[next])
    }

    // MARK: - Finder tags

    /// Reads the culling tags (flag, rating, reject) off each *newly seen* capture.
    /// `sync` only ever appends to the capture list within a project (a project switch clears
    /// `flagged`/`flagKnown` via `resetForNewProject` first), so this does O(1) filesystem reads per
    /// new capture rather than re-reading every shot in the session on every arrival.
    private var flagKnown: Set<URL> = []

    func loadTags(from captures: [URL]) {
        let unknown = captures.filter { !flagKnown.contains($0) }
        guard !unknown.isEmpty else { return }
        flagKnown.formUnion(unknown)
        // The xattr reads run off the main actor: opening a 1,000+-file project would otherwise do
        // that many synchronous filesystem reads in one main-thread pass — a visible UI freeze.
        Task.detached(priority: .userInitiated) { [weak self] in
            let found: [(URL, CullState)] = unknown.compactMap { url in
                let tags = (try? url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
                let state = CullState(tags: tags)
                return state == CullState() ? nil : (url, state)
            }
            guard !found.isEmpty else { return }
            await MainActor.run { [weak self] in
                for (url, state) in found { self?.setInMemory(state, for: url) }
            }
        }
    }

    /// Toggles the client-pick flag. Flagging a rejected shot un-rejects it.
    func toggleFlag(_ url: URL?) {
        guard let url else { return }
        update(url, to: cullState(of: url).togglingFlag())
    }

    /// Toggles reject (X). Rejecting a flagged shot also takes it out of the client slideshow.
    func toggleReject(_ url: URL?) {
        guard let url else { return }
        update(url, to: cullState(of: url).togglingReject())
    }

    /// Sets a 1…5 star rating, or clears it with 0 or by repeating the rating it already has.
    func rate(_ url: URL?, stars: Int) {
        guard let url else { return }
        update(url, to: cullState(of: url).rated(stars))
    }

    /// Mirrors the new state in memory at once, then writes it to the file's Finder tags. The
    /// on-disk read-modify-write goes through `FinderTagQueue` so it can't interleave with an
    /// analysis persist touching the same file's tag list (which would silently drop the change).
    private func update(_ url: URL, to state: CullState) {
        setInMemory(state, for: url)
        FinderTagQueue.queue.async {
            let tags = (try? url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
            // `URLResourceValues.tagNames` is read-only; the writable path is NSURL's key setter.
            try? (url as NSURL).setResourceValue(state.applied(to: tags), forKey: .tagNamesKey)
        }
    }

    private func setInMemory(_ state: CullState, for url: URL) {
        if state.flagged { flagged.insert(url) } else { flagged.remove(url) }
        if state.rejected { rejected.insert(url) } else { rejected.remove(url) }
        ratings[url] = state.rating > 0 ? state.rating : nil
    }

    // MARK: - Slideshow

    func restartSlideshow() {
        slideshowTask?.cancel()
        guard mode == .slideshow else { return }

        slideshowIndex = 0

        let interval = max(1, slideshowInterval)
        slideshowTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                // Wrap against the *current* ordered count rather than letting the index grow
                // unbounded — otherwise this is a theoretical Int overflow after a very long
                // session, since only `% ordered.count` at display time was ever bounding it.
                let count = self.flaggedOrdered(in: self.lastKnownCaptures).count
                self.slideshowIndex = count > 0 ? (self.slideshowIndex + 1) % count : 0
            }
        }
    }
}
