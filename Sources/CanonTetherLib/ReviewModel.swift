import SwiftUI
import CanonTetherCore

/// What the client monitor is currently showing, chosen by the photographer in the main window.
enum ReviewMode: String, CaseIterable, Identifiable {
    case latest      // always the newest capture as it lands
    case selected    // one shot the photographer picked
    case slideshow   // rolling loop through the flagged shots, or every visible shot if none are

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
            let ordered = slideshowOrdered(in: captures)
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

    /// Whether the filmstrip is currently showing a shot — i.e. it passes whichever quality
    /// filters are on. Set by the main window, which owns the filters; until then everything counts.
    var isVisibleInFilmstrip: (URL) -> Bool = { _ in true } {
        didSet { objectWillChange.send() }   // the client screen's slideshow follows the filters
    }

    /// What the client slideshow plays, newest first.
    ///
    /// A multi-selection (⌘- or shift-click, two or more shots) comes first: it is the most
    /// deliberate "show these" there is, and it is temporary — clear it and the slideshow falls
    /// back to the flags. Everything selected plays, rejects included, because it was chosen.
    ///
    /// Otherwise, once anything is flagged, the picks and only the picks: flagging is the photographer saying
    /// "these are the ones to show". Before then, every shot currently visible in the filmstrip,
    /// so a slideshow is useful from the first frame of a shoot rather than a black screen waiting
    /// for a flag. Rejected shots never play, even while visible (dimmed) with the filters off:
    /// a reject is a shot the client shouldn't see.
    func slideshowOrdered(in captures: [URL]) -> [URL] {
        let selection = captures.filter(compareSet.contains)
        if selection.count >= 2 { return selection.reversed() }
        let picks = flaggedOrdered(in: captures)
        if !picks.isEmpty { return picks }
        return captures.filter { !rejected.contains($0) && isVisibleInFilmstrip($0) }.reversed()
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
        compareSet = []
        flagged = []
        ratings = [:]
        rejected = []
        flagKnown = []
        tagsLoaded = []
        autoJudged = []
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

    // MARK: - Multi-selection (⌘-click)

    /// Shots ⌘-clicked together to compare. With two or more, ←/→ move only between them (wrapping,
    /// so a pair flips back and forth), and in "Selected" mode the client follows each step.
    @Published private(set) var compareSet: Set<URL> = []

    func isInCompareSet(_ url: URL) -> Bool { compareSet.contains(url) }

    /// A plain click: inspect this one shot, ending any multi-selection.
    func select(_ url: URL) {
        compareSet = []
        hold(url)
    }

    /// ⌘-click: add the shot to the selection, or take it out. The first ⌘-click keeps the shot
    /// that was already selected, as Finder does, so "click one, ⌘-click another" selects two.
    func toggleInCompareSet(_ url: URL) {
        if compareSet.isEmpty, let current = selectedURL, current != url {
            compareSet.insert(current)
        }
        if compareSet.contains(url) {
            compareSet.remove(url)
            // Removing the shot on screen moves to one still selected, so the viewer never shows a
            // shot that is no longer part of what is being compared.
            if url == selectedURL, let remaining = lastKnownCaptures.last(where: compareSet.contains) {
                hold(remaining)
            }
        } else {
            compareSet.insert(url)
            hold(url)
        }
    }

    func clearCompareSet() { compareSet = [] }

    /// Shift-click: select every shot the filmstrip shows between the one already selected and
    /// this one, inclusive, added to anything ⌘-clicked. Shots hidden by Good Shots Only are
    /// skipped — a range is what you can see between the two ends.
    func selectRange(to url: URL) {
        let visible = lastKnownCaptures.filter { isVisibleInFilmstrip($0) || $0 == selectedURL || $0 == url }
        guard let anchor = selectedURL, let from = visible.firstIndex(of: anchor),
              let to = visible.firstIndex(of: url) else {
            select(url)
            return
        }
        compareSet.formUnion(visible[min(from, to)...max(from, to)])
        hold(url)
    }

    /// ←/→. Steps through the multi-selection when there is one, otherwise through the shots the
    /// filmstrip is showing — not ones Good Shots Only has hidden.
    func step(_ delta: Int, in captures: [URL]) {
        let comparing = captures.filter(compareSet.contains)
        if comparing.count >= 2 {
            let current = selectedURL.flatMap { comparing.firstIndex(of: $0) } ?? (delta > 0 ? -1 : 0)
            let next = ((current + delta) % comparing.count + comparing.count) % comparing.count
            hold(comparing[next])
            return
        }
        let visible = captures.filter { isVisibleInFilmstrip($0) || $0 == selectedURL }
        guard !visible.isEmpty else { return }
        let current = selectedURL.flatMap { visible.firstIndex(of: $0) } ?? visible.count - 1
        let next = min(max(current + delta, 0), visible.count - 1)
        hold(visible[next])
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
            // Shots the filter has already judged, so an undone reject stays undone across relaunches.
            let judged = unknown.filter { getxattr($0.path, ReviewModel.autoJudgedXattr, nil, 0, 0, 0) > 0 }
            let found: [(URL, CullState)] = unknown.compactMap { url in
                let raw = FinderTags.raw(url)
                let state = CullState(tags: FinderTagCodec.decode(raw).map(\.name))
                guard state != CullState() else { return nil }
                // Culled before picks were coloured and written for Lightroom: bring it up to date
                // once. Recognised by an uncoloured Flagged/Rejected tag, so it happens one time.
                if FinderTagCodec.needsRecolour(raw) {
                    FinderTagQueue.queue.async { CullSync.apply(state, previous: CullState(), to: url) }
                }
                return (url, state)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                for (url, state) in found { self.setInMemory(state, for: url) }
                self.autoJudged.formUnion(judged)
                self.tagsLoaded.formUnion(unknown)
            }
        }
    }

    // MARK: - Automatic reject (Good Shots Only)

    static let autoJudgedXattr = "com.canontether.autoJudged"
    /// Shots whose tags have been read, so a pick is known before anything decides to reject.
    private var tagsLoaded: Set<URL> = []
    /// Shots the filter has already judged. Each is judged once: undo a reject with X and it stays
    /// undone, rather than the filter re-rejecting it on its next pass.
    private var autoJudged: Set<URL> = []

    /// Rejects each of `urls` (shots the filter hides) unless it is flagged, already rejected, or
    /// judged before. Returns how many were newly rejected.
    ///
    /// A flagged shot is never rejected: the photographer has looked at it and chosen it, which
    /// outranks any automatic measurement.
    @discardableResult
    func autoReject(_ urls: [URL]) -> Int {
        var count = 0
        for url in urls where tagsLoaded.contains(url) && !autoJudged.contains(url) {
            autoJudged.insert(url)
            FinderTagQueue.queue.async {
                _ = setxattr(url.path, ReviewModel.autoJudgedXattr, "1", 1, 0, 0)
            }
            let state = cullState(of: url)
            guard !state.flagged, !state.rejected else { continue }
            var next = state
            next.rejected = true
            update(url, to: next)
            count += 1
        }
        return count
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
        let previous = cullState(of: url)
        setInMemory(state, for: url)
        // Finder tags (coloured), Lightroom's XMP and the backup copies — see `CullSync`.
        FinderTagQueue.queue.async {
            CullSync.apply(state, previous: previous, to: url)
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
                let count = self.slideshowOrdered(in: self.lastKnownCaptures).count
                self.slideshowIndex = count > 0 ? (self.slideshowIndex + 1) % count : 0
            }
        }
    }
}
