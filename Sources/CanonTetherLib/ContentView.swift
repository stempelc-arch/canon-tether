import SwiftUI
import CanonTetherCore
import ImageIO
import AppKit

public struct ContentView: View {
    @StateObject private var viewModel = CameraViewModel()
    @StateObject private var reviewModel = ReviewModel()
    @StateObject private var analysis = ShotAnalysisStore()
    @StateObject private var assistant = ShotAssistant()
    @State private var keyMonitor: Any?
    @StateObject private var reviewWindow = ReviewWindowController()
    @StateObject private var sleepPreventer = SleepPreventer()
    @StateObject private var updateChecker = UpdateChecker()
    @StateObject private var focusStackWindow = FocusStackWindowController()
    @State private var showingPreferences = false
    @State private var showingTimelapse = false
    /// When on, the filmstrip hides shots with Soft/Borderline focus or Over/Under exposure, showing
    /// only the good ones — a fast triage pass so the photographer's picks come from shots worth
    /// looking at.
    /// Good Shots Only: hide (and reject) every shot the assistant wouldn't keep.
    @State private var goodShotsOnly = false
    /// Off by default: the app is a tethering tool first — capture, plus the assistant's and the
    /// client's review. Focus stacking, HDR and timelapse are specialist jobs, and every button for
    /// one is a button the everyday photographer has to read past.
    @AppStorage(AdvancedMode.key) private var advancedMode = false
    // Observed only so the column appears and disappears the moment a switch changes.
    @AppStorage(InspectorLayout.cameraSettingsKey) private var showCameraSettings = true
    @AppStorage(InspectorLayout.scopesKey) private var showScopes = true
    @AppStorage(ShotAssistant.enabledKey) private var showAssistant = true

    public init() {}

    public var body: some View {
        Group {
            if viewModel.gphotoInstalled {
                mainInterface
            } else {
                OnboardingView()
            }
        }
    }

    private var mainInterface: some View {
        VStack(spacing: 0) {
            HSplitView {
                captureColumn
                    .frame(minWidth: 600, maxWidth: .infinity)

                // With every part switched off there is no column at all: review only.
                if showCameraSettings || showScopes || showAssistant {
                InspectorPanel(viewModel: viewModel, analysis: analysis, assistant: assistant,
                               previewURL: reviewModel.mainViewerURL(in: viewModel.captures))
                    // HSplitView settles at one end of this range rather than at `idealWidth`, and
                    // the inspector is the one that expands — so it comes to rest at its *maximum*
                    // and grows with the window, which is what keeps the vectorscope (square, so
                    // bounded by this width) big enough to read. Drag the divider to hand the width
                    // back to the photo; 344 is the narrowest the settings rows still fit whole at.
                    .frame(minWidth: 344, idealWidth: 480, maxWidth: 560)
                }
            }

            Divider()

            SessionFilmstrip(viewModel: viewModel, reviewModel: reviewModel, analysis: analysis,
                             assistant: assistant, goodShotsOnly: goodShotsOnly)
        }
        // The width at which the simplified toolbar fits whole, labels and all — below it Keep Awake
        // and Preferences fall into the overflow chevron. 1220 was measured on screen with the one
        // "Good Shots Only" filter button the toolbar has again now (it was briefly two, at 1370).
        // Re-measure whenever a toolbar control changes. Advanced mode's extra buttons need a wider
        // window still; Preferences stays reachable via ⌘, then.
        .frame(minWidth: 1220, minHeight: 700)
        .task { viewModel.connect() }
        .onAppear {
            installKeyMonitor()
            reviewModel.sync(with: viewModel.captures)
            analysis.setOrder(viewModel.captures)
            assistant.attach(viewModel: viewModel, analysis: analysis)
        }
        .onDisappear(perform: removeKeyMonitor)
        .onAppear { updateSlideshowVisibility() }
        .onChange(of: goodShotsOnly) { _ in updateSlideshowVisibility() }
        .onChange(of: viewModel.captures) { newCaptures in
            reviewModel.sync(with: newCaptures)
            // Focus verdicts compare each shot with the ones before it.
            analysis.setOrder(newCaptures)
        }
        .toolbar { presenterToolbar }
        // New verdicts while the filter is on: reject what it now hides. The publisher fires before
        // the property changes, so the incoming grades are passed through.
        .onReceive(assistant.$grades.dropFirst()) { grades in
            if goodShotsOnly { rejectFailingShots(grades) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showPreferences)) { _ in
            showingPreferences = true
        }
        .sheet(isPresented: $showingTimelapse) {
            TimelapseSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showingPreferences) {
            PreferencesView(viewModel: viewModel, reviewModel: reviewModel, analysis: analysis,
                            updateChecker: updateChecker,
                            captureCount: viewModel.captures.count)
        }
        .task { await updateChecker.checkInBackground() }
        .task { DriveSync.shared.start() }
    }

    /// While the filter is on, the shots it hides are also marked rejected — red in Finder and
    /// Lightroom — so the verdict outlasts the session. See `ReviewModel.autoReject` for what is
    /// never rejected.
    private func rejectFailingShots(_ grades: [URL: ShotAdvisor.Grade]? = nil) {
        let grades = grades ?? assistant.grades
        let failing = viewModel.captures.filter { grades[$0]?.isBad == true }
        let count = reviewModel.autoReject(failing)
        if count > 0 {
            viewModel.report("Rejected \(count) shot\(count == 1 ? "" : "s") the assistant wouldn't keep "
                             + "— select one and press X to undo")
        }
    }

    /// Tells the client slideshow which shots the filmstrip is showing, so with nothing flagged it
    /// plays exactly what the photographer can see. Reads the assistant's grades live, so verdicts
    /// that arrive later are honoured without re-sending this.
    private func updateSlideshowVisibility() {
        let on = goodShotsOnly
        reviewModel.isVisibleInFilmstrip = { [assistant] url in
            !on || assistant.passesFilter(url)
        }
    }

    /// Switching the filter on analyses the session (cached verdicts come straight off the files)
    /// and rejects what it now hides.
    private func toggleGoodShotsOnly() {
        goodShotsOnly.toggle()
        guard goodShotsOnly else { return }
        rejectFailingShots()
        Task {
            await analysis.analyzeAll(viewModel.captures)
            rejectFailingShots()
        }
    }

    /// Divides the toolbar's groups.
    ///
    /// A plain `Divider()` renders in a toolbar as a very short, very faint dash — close to
    /// invisible against a dark toolbar, which defeats the point of grouping the controls at all.
    /// This is drawn explicitly: the height of the icon row, and a weight that reads as a
    /// deliberate boundary rather than an artefact.
    ///
    /// Pure SwiftUI shapes, deliberately — an AppKit-backed control pinned below its intrinsic
    /// size is the `SIGILL` trap documented in CLAUDE.md, and a separator is exactly the sort of
    /// thing one is tempted to force to a small fixed height.
    private var toolbarSeparator: some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(Color.primary.opacity(0.28))
            .frame(width: 2, height: 22)
            .padding(.horizontal, 7)
            .accessibilityHidden(true)
    }

    @ToolbarContentBuilder
    private var presenterToolbar: some ToolbarContent {
        // Grouped by what the control *acts on*, left to right: the camera, then the client
        // monitor in the centre, then this session's shots, then the app itself. Before, the nine
        // items sat in one undifferentiated row with related ones far apart — the client-monitor
        // mode picker was at the far left while the button that opens the client screen was five
        // icons away, next to Focus Stack.
        //
        // Everything stays in `.primaryAction` and `.principal`. Those are the two placements that
        // do not collapse into the overflow chevron, and a shooting control you have to go hunting
        // for is useless — which is how Live View came to be hidden once already.

        // MARK: The camera
        // Hidden entirely over Wi-Fi, which is review only: the photographer shoots on the body and
        // this window just receives the photos. Offering a shutter or live view there would be
        // offering control the connection is deliberately not used for.
        ToolbarItemGroup(placement: .primaryAction) {
          if !viewModel.isReviewOnly {
            Button {
                viewModel.toggleLiveView()
            } label: {
                ToolbarLabel("Live View", systemImage: viewModel.isLiveViewOn ? "video.fill" : "video",
                             tint: viewModel.isLiveViewOn ? .green : .primary)
            }
            .help(viewModel.isLiveViewOn
                  ? "Live view is on — click to go back to reviewing shots (⌘L)"
                  : "Show the camera's live view for composing (⌘L)")
            .keyboardShortcut("l", modifiers: .command)
            // Turning live view *off* must never need a connection: the wired link resets
            // routinely, and gating both directions left the canvas stuck on a frozen frame with
            // the only way back to reviewing shots greyed out.
            .disabled(!viewModel.isConnected && !viewModel.isLiveViewOn)

            // Advanced mode only (Preferences → General). The simplified app is for capture and
            // review; these are the specialist jobs layered on top.
            if advancedMode {
                Button {
                    focusStackWindow.toggle(viewModel: viewModel)
                } label: {
                    ToolbarLabel("Focus Stack", systemImage: "camera.metering.center.weighted")
                }
                .help("Shoot a focus bracket and merge it into one all-in-focus image")
                .disabled(!viewModel.isConnected)

                Button {
                    viewModel.captureHDR()
                } label: {
                    ToolbarLabel("HDR", systemImage: "camera.filters")
                }
                .help("Shoot an exposure bracket in RAW and blend it. Keeps shooting until nothing is "
                      + "clipped or buried in noise, then takes each part of the picture from whichever "
                      + "exposure rendered it well.")
                .disabled(!viewModel.isConnected || viewModel.isBusy)

                Button {
                    showingTimelapse = true
                } label: {
                    ToolbarLabel("Timelapse", systemImage: "timelapse")
                }
                .help("Shoot a timelapse, holding the exposure as the light changes")
                .disabled(!viewModel.isConnected || viewModel.isBusy)
            }

            toolbarSeparator
          }
        }

        // MARK: What the client sees
        ToolbarItem(placement: .principal) {
            // Text segments: "Latest / Selected / Slideshow" says what the client sees; three
            // glyphs had to be learned.
            Picker("Client shows", selection: $reviewModel.mode) {
                ForEach(ReviewMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .help("Choose what the client monitor displays")
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                reviewWindow.toggle(viewModel: viewModel, reviewModel: reviewModel)
            } label: {
                ToolbarLabel("Client Review", systemImage: "rectangle.on.rectangle.angled",
                             tint: reviewWindow.isPresented ? .green : .primary)
            }
            .help(reviewWindow.isPresented
                  ? "Client screen is on — click to turn it off (⌘R)"
                  : "Show the client screen, full-screen on the other monitor (⌘R)")
            .keyboardShortcut("r", modifiers: .command)

            // Only while the client monitor is actually running a slideshow. A speed control for
            // something that is not playing is a permanent slot spent on nothing.
            if reviewModel.mode == .slideshow {
                Menu {
                    Picker("Interval", selection: $reviewModel.slideshowInterval) {
                        Text("2 seconds").tag(2.0)
                        Text("3 seconds").tag(3.0)
                        Text("4 seconds").tag(4.0)
                        Text("6 seconds").tag(6.0)
                        Text("10 seconds").tag(10.0)
                    }
                } label: {
                    ToolbarLabel("Slideshow Speed", systemImage: "timer")
                }
                .help("How long each shot stays on the client screen")
            }

            toolbarSeparator
        }

        // MARK: This session's shots
        ToolbarItemGroup(placement: .primaryAction) {
            // One filter, judged by the shot assistant: the same rules that advise on each shot
            // decide which shots are worth keeping.
            Button {
                toggleGoodShotsOnly()
            } label: {
                ToolbarLabel("Good Shots Only",
                             systemImage: goodShotsOnly ? "checkmark.seal.fill" : "checkmark.seal",
                             tint: goodShotsOnly ? .green : .primary)
            }
            .help(goodShotsOnly
                  ? "Hiding shots the assistant wouldn't keep, and marking them rejected — click to show them again"
                  : "Show only shots the assistant would keep: no blown highlights, motion blur, missed focus, unlit frames, sudden jumps in exposure or excess noise. The rest are marked rejected (red in Finder and Lightroom); flagged shots never are, and X undoes a reject.")

            Button {
                viewModel.exportPicks(reviewModel.flaggedOrdered(in: viewModel.captures))
            } label: {
                ToolbarLabel("Export Flagged", systemImage: "square.and.arrow.up")
            }
            .help("Copy the flagged picks to a folder")
            // Just the emptiness check — building the full ordered list (filter + reverse over
            // every capture) twice per render was measurable steady-state work on big sessions.
            .disabled(reviewModel.flagged.isEmpty)

            toolbarSeparator
        }

        // MARK: The app
        ToolbarItemGroup(placement: .primaryAction) {
            CoffeeButton(isOn: sleepPreventer.isPreventingSleep) {
                sleepPreventer.toggle()
            }
            .help(sleepPreventer.isPreventingSleep
                  ? "Keeping the screens on — click to let them sleep again"
                  : "Keep the screens on during the session, including the client monitor")

            Button {
                showingPreferences = true
            } label: {
                // A badge rather than a toolbar item of its own: an update notice that claims a
                // permanent slot pushes shooting controls into the overflow chevron even when
                // there's no update to show, which is how Live View ended up hidden.
                ToolbarLabel("Preferences", systemImage: "gearshape")
                    .overlay(alignment: .topLeading) {
                        if updateChecker.availableVersion != nil {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 7, height: 7)
                                .offset(x: 10, y: -2)
                        }
                    }
            }
            .help(updateChecker.availableVersion.map { "Preferences (⌘,) — version \($0) is available" }
                  ?? "Preferences (⌘,)")
            // ⌘, lives on the app menu's Preferences… item, which is always reachable — a toolbar
            // button can be pushed into the overflow chevron by a narrow window.
        }
    }

    // MARK: - Capture column (preview + control bar)

    private var captureColumn: some View {
        // A running timelapse owns the viewer. Its frames never reach the gallery — a 300-frame
        // sequence is one piece of work, not 300 photographs — so without this the photographer
        // watches a stale picture for an hour with no idea whether the light has changed or someone
        // has walked into the shot.
        let url = viewModel.timelapsePreview ?? reviewModel.mainViewerURL(in: viewModel.captures)
        return VStack(spacing: 0) {
            if !viewModel.isConnected {
                ReconnectBanner(status: viewModel.statusText, link: viewModel.cameraLink)
            }
            if let problem = viewModel.imageQualityProblem {
                ImageQualityBanner(problem: problem)
            }
            if viewModel.isConnected, !viewModel.cameraNotices.isEmpty {
                CameraNoticeBanner(notices: viewModel.cameraNotices) { viewModel.dismissCameraNotices() }
            }
            if let warning = viewModel.diskWarning {
                DiskSpaceBanner(warning: warning)
            }

            PreviewCanvas(url: url, isConnected: viewModel.isConnected,
                          feed: viewModel.liveViewFeed,
                          isLiveViewOn: viewModel.isLiveViewOn)
                .overlay(alignment: .top) { mainViewerControl }
                // Bottom corner: the top centre holds the Latest/Hold picker, and on a narrow canvas a
                // top-corner pill would run into it.
                .overlay(alignment: .bottomTrailing) {
                    ConnectionPill(isConnected: viewModel.isConnected, link: viewModel.cameraLink,
                                   disconnectedSince: viewModel.disconnectedSince,
                                   lastShot: viewModel.lastShotArrivedAt,
                                   catchUp: viewModel.catchUp, catchUpFinishedAt: viewModel.catchUpFinishedAt)
                }

            if let operation = viewModel.operation {
                OperationBar(operation: operation) { viewModel.cancelOperation() }
            }

            Divider()

            MetaBar(url: url, errorMessage: viewModel.errorMessage)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.easeInOut(duration: 0.2), value: viewModel.isConnected)
    }

    /// Latest / Hold toggle for the assistant's own viewer — independent of what the client sees.
    /// "Hold" freezes the preview on the inspected shot so it can be studied and flagged while new
    /// frames keep arriving.
    private var mainViewerControl: some View {
        Picker("Main viewer", selection: $reviewModel.mainViewerMode) {
            ForEach(MainViewerMode.allCases) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .padding(6)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.top, 10)
        .help("Latest follows new shots; Hold stays on the selected shot so you can flag it")
    }

    // MARK: - Spacebar capture

    /// A local key-down monitor drives the shooting/reviewing shortcuts regardless of which control
    /// holds focus (a `Button` shortcut only works while the button is in the responder chain):
    /// Space captures, ←/→ scrub the selection cursor, F flags the current pick, and — as in
    /// Lightroom — 1–5 rate it, 0 clears the rating and X rejects it. Returning `nil`
    /// swallows the event so macOS doesn't play the "no first responder" beep.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Don't hijack keys while the user is typing into a text field.
            if event.window?.firstResponder is NSTextView { return event }
            // Never fire shooting shortcuts from the client review window — a stray Space while
            // presenting shouldn't trip the shutter.
            if event.window?.identifier?.rawValue == "clientReview" { return event }
            switch event.keyCode {
            case 49: // space
                guard !event.isARepeat else { return nil }
                viewModel.capture()
                return nil
            case 123: // left arrow
                reviewModel.step(-1, in: viewModel.captures)
                return nil
            case 124: // right arrow
                reviewModel.step(1, in: viewModel.captures)
                return nil
            case 53: // escape — ends a ⌘-click multi-selection
                guard !reviewModel.compareSet.isEmpty else { return event }
                reviewModel.clearCompareSet()
                return nil
            default:
                // Culling acts on whatever the main viewer is showing (latest or the held shot).
                let current = reviewModel.mainViewerURL(in: viewModel.captures)
                let key = event.charactersIgnoringModifiers?.lowercased()
                if key == "f", !event.isARepeat {
                    reviewModel.toggleFlag(current)
                    return nil
                }
                // ⌘X, ⌘1 and friends belong to the menus, not to culling.
                let modified = !event.modifierFlags.intersection([.command, .control, .option]).isEmpty
                guard !modified, !event.isARepeat, let key else { return event }
                if key == "x" {
                    reviewModel.toggleReject(current)
                    return nil
                }
                if let stars = Int(key), (0...5).contains(stars) {
                    reviewModel.rate(current, stars: stars)
                    return nil
                }
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

}

// MARK: - Coffee (sleep prevention) toolbar button

public extension Notification.Name {
    /// Posted by the app menu's Preferences… item; the main window opens its Preferences sheet.
    static let showPreferences = Notification.Name("CanonTether.showPreferences")
}

/// The preference that shows the specialist tools (focus stacking, HDR, timelapse). Shared by the
/// toolbar and Preferences, so the key lives in one place.
enum AdvancedMode {
    static let key = "advancedMode"
}

/// Icon *and* title, always. A plain `Label` in a macOS toolbar draws only its icon (the title
/// appears solely if the user customises the toolbar to "Icon and Text"), which left every control
/// as a glyph to memorise. Built from an explicit `HStack` rather than `.labelStyle(.titleAndIcon)`
/// so the title cannot be collapsed away by the toolbar.
private struct ToolbarLabel: View {
    let title: String
    let systemImage: String
    var tint: Color = .primary

    init(_ title: String, systemImage: String, tint: Color = .primary) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .accessibilityHidden(true)
            Text(title)
        }
        .foregroundStyle(tint)
    }
}

private struct CoffeeButton: View {
    let isOn: Bool
    let action: () -> Void

    @State private var steaming = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                ZStack {
                    SteamWisp(visible: isOn).offset(x: -3, y: steaming ? -12 : -6)
                    SteamWisp(visible: isOn).offset(x: 3, y: steaming ? -14 : -8)
                    Image(systemName: "cup.and.saucer.fill")
                        .font(.system(size: 14))
                }
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
                Text("Keep Awake")
            }
        }
        .foregroundStyle(isOn ? Color.orange : Color.primary)
        .animation(.easeInOut(duration: 0.2), value: isOn)
        .onAppear { updateAnimation() }
        .onChange(of: isOn) { _ in updateAnimation() }
    }

    private func updateAnimation() {
        if isOn {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                steaming = true
            }
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                steaming = false
            }
        }
    }
}

/// A small wavy steam wisp drawn above the coffee cup, visible only while sleep is being prevented.
private struct SteamWisp: View {
    let visible: Bool

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 6))
            path.addCurve(to: CGPoint(x: 0, y: 0),
                           control1: CGPoint(x: 2, y: 4),
                           control2: CGPoint(x: -2, y: 2))
        }
        .stroke(style: StrokeStyle(lineWidth: 1, lineCap: .round))
        .frame(width: 4, height: 6)
        .opacity(visible ? 0.7 : 0)
    }
}

// MARK: - Preview canvas

private struct PreviewCanvas: View {
    let url: URL?
    let isConnected: Bool
    /// When live view is on this takes over the canvas: composing needs the *current* framing, not
    /// the last shot. Observed here and nowhere else, so an arriving frame redraws only this view.
    @ObservedObject var feed: LiveViewFeed
    var isLiveViewOn: Bool = false

    var body: some View {
        ZStack {
            // A neutral, slightly-recessed canvas so photos read accurately (like Preview/Photos).
            LinearGradient(
                colors: [Color(white: 0.11), Color(white: 0.07)],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()

            if isLiveViewOn {
                liveView
            } else if let url {
                ZoomableImageView(url: url)
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var liveView: some View {
        if let liveViewImage = feed.image {
            Image(nsImage: liveViewImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                // No .animation and no .id here on purpose: frames replace each other many times a
                // second, and any transition would smear the feed rather than update it.
                .overlay(alignment: .topLeading) { liveBadge }
        } else {
            VStack(spacing: 14) {
                ProgressView()
                Text("Starting live view…")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var liveBadge: some View {
        Label("LIVE", systemImage: "dot.radiowaves.left.and.right")
            .font(.caption.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Color.red.opacity(0.85), in: Capsule())
            .padding(14)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: isConnected ? "camera.aperture" : "cable.connector")
                .font(.system(size: 46, weight: .thin))
                .foregroundStyle(.secondary)
            Text(isConnected ? "Ready — press Space to capture" : "Waiting for camera…")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
    }
}

/// A pill wrapper shared by the focus and exposure badges so they read as one system.
private struct BadgeChrome<Content: View>: View {
    let compact: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .font(compact ? .system(size: 11, weight: .bold) : .callout.monospacedDigit().weight(.semibold))
            .padding(.horizontal, compact ? 5 : 9)
            .padding(.vertical, compact ? 3 : 5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.1)))
    }
}

/// Grey counterpart of `FocusBadge` for a shot with no focus verdict yet. A missing badge read as
/// "passed", and the first shot of a project once showed green before the comparison existed.
private struct PendingFocusBadge: View {
    /// True when the shot is measured and waiting for more shots to compare with; false while it
    /// is still being measured.
    let awaitingShots: Bool

    var body: some View {
        BadgeChrome(compact: true) {
            Image(systemName: "dot.viewfinder").foregroundStyle(.secondary)
        }
        .help(awaitingShots
              ? "Focus not judged yet. Focus is judged against your other shots in this project, so the first few wait until there are enough to compare with."
              : "Checking focus…")
    }
}

/// The focus-confidence read: a constant viewfinder glyph, tinted green/amber/red by verdict, plus
/// the 0–100 score. It's a sharpness *estimate* (see `FocusAnalyzer`), not a guarantee — the tooltip
/// says so and the middle "check focus" band keeps it from over-claiming. `compact` drops the number
/// for the tiny filmstrip badge.
private struct FocusBadge: View {
    let result: FocusResult
    var compact: Bool = false

    private var tint: Color {
        switch result.verdict {
        case .sharp: return .green
        case .borderline: return .yellow
        case .soft: return .red
        }
    }

    var body: some View {
        BadgeChrome(compact: compact) {
            HStack(spacing: 4) {
                Image(systemName: "dot.viewfinder")
                    .foregroundStyle(tint)
                if !compact {
                    Text("\(result.score)%").foregroundStyle(.primary)
                }
            }
        }
        .help("Focus \(result.score)% — \(result.label). How sharp the subject is compared with your recent shots, where 100% is as sharp as you've been getting; an estimate, not a guarantee.")
    }
}

/// The exposure read: a constant metering glyph, tinted green (good) or red (under/over), with a
/// ↓/↑ chevron pointing the way to correct. Backed by clipping + brightness (see `ExposureAnalyzer`).
private struct ExposureBadge: View {
    let result: ExposureResult
    var compact: Bool = false

    private var tint: Color { result.verdict == .good ? .green : .red }

    /// The correction direction: down when underexposed, up when over; none when good.
    private var chevron: String? {
        switch result.verdict {
        case .good: return nil
        case .under: return "chevron.down"
        case .over: return "chevron.up"
        }
    }

    private var tooltip: String {
        ExposureExplanation.text(for: result,
                                  highlightClipLimit: ShotAnalysisStore.exposureHighlightClipLimit,
                                  shadowClipLimit: ShotAnalysisStore.exposureShadowClipLimit,
                                  nearWhiteLimit: ShotAnalysisStore.exposureNearWhiteLimit)
    }

    var body: some View {
        BadgeChrome(compact: compact) {
            HStack(spacing: compact ? 1 : 3) {
                Image(systemName: "camera.metering.center.weighted")
                    .foregroundStyle(tint)
                if let chevron {
                    Image(systemName: chevron)
                        .font(.system(size: compact ? 8 : 10, weight: .bold))
                        .foregroundStyle(tint)
                }
            }
        }
        .help(tooltip)
    }
}

/// A fit-to-window image that the photographer can pinch or double-click to zoom into for a focus
/// check, then drag to pan. Loads a fast fit-size preview first, then a full-resolution version in
/// the background so zoomed pixels are crisp. Resets when the displayed photo changes.
///
/// Press-and-hold (while at the default fit scale) instead shows a floating 1:1 loupe under the
/// cursor — a quick pixel check without committing to the pinch-zoom/pan mode above. It tracks the
/// cursor while the mouse button is down and disappears on release.
private struct ZoomableImageView: View {
    let url: URL

    @State private var fitImage: NSImage?
    @State private var fullImage: NSImage?
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var loupeCursor: CGPoint?

    private var isZoomed: Bool { scale > 1.01 }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomTrailing) {
                Color.clear
                if let image = isZoomed ? (fullImage ?? fitImage) : fitImage {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .offset(offset)
                        .clipped()
                        .contentShape(Rectangle())
                        .gesture(magnification(in: geo.size))
                        .simultaneousGesture(pan(in: geo.size))
                        .simultaneousGesture(loupePress(in: geo.size))
                        .onTapGesture(count: 2) { toggleZoom() }
                        .animation(.easeInOut(duration: 0.18), value: scale)
                        .animation(.easeInOut(duration: 0.25), value: fitImage)
                } else {
                    ProgressView().tint(.white)
                }

                if isZoomed {
                    Text("\(Int(scale * 100))%")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.5), in: Capsule())
                        .padding(14)
                }

                if !isZoomed, let loupeCursor, let fitImage {
                    Loupe(image: fullImage ?? fitImage,
                          fitSize: fitImage.size,
                          cursor: loupeCursor,
                          containerSize: geo.size)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task(id: url) { await load() }
    }

    /// Tracks press-and-hold at the default (unzoomed) scale to drive the loupe; a no-op once zoomed,
    /// where dragging already pans instead.
    private func loupePress(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !isZoomed else { return }
                ensureFullImage()
                loupeCursor = value.location
            }
            .onEnded { _ in loupeCursor = nil }
    }

    private func magnification(in size: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                ensureFullImage()
                scale = clampScale(lastScale * value)
            }
            .onEnded { _ in
                lastScale = scale
                if !isZoomed { resetPan() } else { offset = clampOffset(offset, in: size); lastOffset = offset }
            }
    }

    private func pan(in size: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { value in
                guard isZoomed else { return }
                offset = clampOffset(
                    CGSize(width: lastOffset.width + value.translation.width,
                           height: lastOffset.height + value.translation.height),
                    in: size)
            }
            .onEnded { _ in lastOffset = offset }
    }

    private func toggleZoom() {
        if isZoomed {
            scale = 1; lastScale = 1; resetPan()
        } else {
            ensureFullImage()
            scale = 2.5; lastScale = 2.5
        }
    }

    private func clampScale(_ s: CGFloat) -> CGFloat { s.clamped(to: 1...8) }
    private func resetPan() { offset = .zero; lastOffset = .zero }

    /// Keeps the zoomed image from being dragged completely out of view.
    private func clampOffset(_ proposed: CGSize, in size: CGSize) -> CGSize {
        let maxX = max(0, size.width * (scale - 1) / 2)
        let maxY = max(0, size.height * (scale - 1) / 2)
        return CGSize(width: proposed.width.clamped(to: -maxX...maxX),
                      height: proposed.height.clamped(to: -maxY...maxY))
    }

    private func load() async {
        let target = url
        scale = 1; lastScale = 1; resetPan()
        fullImage = nil
        let fit = await PreviewLoader.load(target, maxPixel: 2200)
        // Rapid scrubbing/bursts restart this task with a new url; a stale load resuming later
        // must not overwrite the current photo with the previous one.
        guard target == url else { return }
        fitImage = fit
        // The full-resolution copy is NOT loaded here: decoding ~6000px (~100MB RGBA) on every
        // displayed shot — zoomed or not — stacked hundred-MB decodes during bursts for pixels
        // nobody looked at. It loads on demand the moment zoom or the loupe is engaged.
    }

    /// Kicks off the full-resolution load the first time zoom or the loupe actually needs it.
    private func ensureFullImage() {
        guard fullImage == nil else { return }
        let target = url
        Task {
            let image = await PreviewLoader.load(target, maxPixel: 6000)
            guard target == url else { return }
            fullImage = image
        }
    }
}

/// A floating circular 1:1 pixel-peek that tracks the cursor while the mouse is held down over the
/// (unzoomed) preview. `fitSize` is the aspect-fit preview's point size — used only to work out the
/// letterboxed rect the image actually occupies within `containerSize`, since `.aspectRatio(.fit)`
/// centers the image rather than filling the frame. `image` is the highest-resolution copy loaded so
/// far (`fullImage` once it lands, `fitImage` before that) and is drawn at its native pixel size, so
/// one image pixel maps to one point inside the loupe — actual detail, not an interpolated zoom.
private struct Loupe: View {
    let image: NSImage
    let fitSize: CGSize
    let cursor: CGPoint
    let containerSize: CGSize

    private let diameter: CGFloat = 440

    /// Where the aspect-fit image is actually drawn within `containerSize` (letterboxed, centered).
    private var displayRect: CGRect {
        guard fitSize.width > 0, fitSize.height > 0 else {
            return CGRect(origin: .zero, size: containerSize)
        }
        let imageAspect = fitSize.width / fitSize.height
        let containerAspect = containerSize.width / containerSize.height
        var size = containerSize
        if imageAspect > containerAspect {
            size.height = containerSize.width / imageAspect
        } else {
            size.width = containerSize.height * imageAspect
        }
        return CGRect(x: (containerSize.width - size.width) / 2,
                      y: (containerSize.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// The cursor's position in the full-resolution image's own pixel coordinates.
    private var centerPixel: CGPoint {
        let rect = displayRect
        let nx = ((cursor.x - rect.minX) / rect.width).clamped(to: 0...1)
        let ny = ((cursor.y - rect.minY) / rect.height).clamped(to: 0...1)
        return CGPoint(x: nx * image.size.width, y: ny * image.size.height)
    }

    /// What's *magnified* is always centered on the cursor (`centerPixel`, above) — this only decides
    /// where the loupe widget itself is drawn on screen. It deliberately sits off to the side (above
    /// the cursor by default, flipping below if that would run off the top of the canvas) so it never
    /// covers the exact spot being inspected: with the loupe parked on top of the cursor, there's
    /// nothing left on screen to visually cross-check it against.
    private var loupeCenter: CGPoint {
        let half = diameter / 2
        let gap: CGFloat = 40
        let x = min(max(cursor.x, half), containerSize.width - half)
        let preferredY = cursor.y - half - gap
        let y = preferredY > half ? preferredY : min(cursor.y + half + gap, containerSize.height - half)
        return CGPoint(x: x, y: y)
    }

    /// Where to crop *from* — `centerPixel` pulled in from the image edges by at least `diameter/2`,
    /// so the crop is always a full `diameter`×`diameter` square and the circle is always completely
    /// filled. Cropping a *smaller* square near an edge (the previous approach) left the uncropped
    /// remainder of the circle showing bare background, which read as a square glitch cutting across
    /// the circle rather than a loupe reaching the edge of the photo. The crosshair (in `body`) makes
    /// up the difference: it shifts off-center by exactly how far this pulled the crop, so it still
    /// marks the true cursor pixel even though the crop itself is no longer centered on it.
    private var cropCenter: CGPoint {
        let half = diameter / 2
        let center = centerPixel
        let maxX = max(half, image.size.width - half)
        let maxY = max(half, image.size.height - half)
        return CGPoint(x: center.x.clamped(to: half...maxX), y: center.y.clamped(to: half...maxY))
    }

    /// A `diameter`×`diameter` crop cut with CoreGraphics.
    ///
    /// Earlier this laid out the *entire* full-resolution `Image` (up to ~3648×5472 **points** — not
    /// pixels) and used `.offset` to slide it behind a small clipped circle. That's the kind of view
    /// SwiftUI/Core Animation doesn't reliably rasterize: verified by sampling a source file directly
    /// with CoreGraphics and comparing to what the loupe rendered for that exact cursor position — the
    /// math (`centerPixel`) was correct, but the rendered content was wrong, consistent with the giant
    /// backing layer breaking down. Cropping to a handful of pixels *before* handing it to SwiftUI
    /// sidesteps the giant-layer case entirely, and is cheap since it runs on the already-decoded image.
    private func crop(center: CGPoint) -> NSImage? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let half = diameter / 2
        let rect = CGRect(x: center.x - half, y: center.y - half, width: diameter, height: diameter)
            .intersection(CGRect(x: 0, y: 0, width: CGFloat(cgImage.width), height: CGFloat(cgImage.height)))
        guard rect.width > 0, rect.height > 0, let cropped = cgImage.cropping(to: rect) else { return nil }
        return NSImage(cgImage: cropped, size: rect.size)
    }

    var body: some View {
        let center = centerPixel
        let cropAt = cropCenter
        let cropped = crop(center: cropAt)
        // How far the crosshair sits from the loupe's visual center — zero away from edges, shifting
        // outward near them since the crop itself can no longer follow the cursor past the edge.
        let crosshairOffset = CGSize(width: center.x - cropAt.x, height: center.y - cropAt.y)

        ZStack {
            Group {
                if let cropped {
                    Image(nsImage: cropped)
                }
            }
            .frame(width: diameter, height: diameter)
            .background(Color.black.opacity(0.6))
            .clipShape(Circle())

            // Crosshair marking the exact pixel under the cursor.
            ZStack {
                Rectangle().fill(.white.opacity(0.8)).frame(width: 1, height: 10)
                Rectangle().fill(.white.opacity(0.8)).frame(width: 10, height: 1)
            }
            .offset(crosshairOffset)
        }
        .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 2))
        .overlay(Circle().strokeBorder(.black.opacity(0.35), lineWidth: 1).padding(1))
        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
        .frame(width: diameter, height: diameter)
        .position(loupeCenter)
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

// MARK: - Control bar (status + shutter)

/// The bar between the preview canvas and the filmstrip: this shot's EXIF readout, plus any error.
private struct MetaBar: View {
    let url: URL?
    let errorMessage: String?
    @State private var metadata = PhotoMetadata()

    var body: some View {
        HStack {
            DriveSyncIndicator()
            Spacer()
            if !metadata.isEmpty {
                MetadataBar(metadata: metadata)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .background(.regularMaterial)
        .overlay(alignment: .top) {
            if let errorMessage {
                ErrorBanner(text: errorMessage)
                    .padding(.horizontal, 20)
                    .offset(y: -8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: errorMessage)
        .task(id: url) {
            metadata = PhotoMetadata()
            if let url { metadata = await PhotoMetadata.load(url) }
        }
    }
}

/// Shown whenever the camera link is down. The 1DX II resets its wired-LAN connection every couple
/// of minutes and drops off the network, so this makes the state obvious and tells the operator the
/// one action that brings it back — re-entering pairing mode — while the app auto-reconnects.
/// Whether the camera is connected, readable from across the room: green and when the last photo
/// arrived, or red and how long it has been gone. Also reports fetching the shots taken while it
/// was gone. Hidden until the first connection, when the waiting banner already says everything.
private struct ConnectionPill: View {
    let isConnected: Bool
    let link: CameraLink?
    let disconnectedSince: Date?
    let lastShot: Date?
    let catchUp: CatchUpProgress?
    let catchUpFinishedAt: Date?

    /// How long a finished catch-up's result stays up.
    private static let resultLifetime: TimeInterval = 120

    private var linkName: String {
        switch link {
        case .wifi: return "Wi-Fi"
        case .usb: return "USB"
        case .wiredLAN: return "Ethernet"
        case nil: return ""
        }
    }

    var body: some View {
        if isConnected || disconnectedSince != nil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                content(now: context.date)
            }
            .padding(10)
        }
    }

    private func content(now: Date) -> some View {
        let lines = text(now: now)
        return HStack(spacing: 8) {
            Circle()
                .fill(isConnected ? Color.green : Color.red)
                .frame(width: 12, height: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(lines.title)
                    .font(.headline)
                Text(lines.detail)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(isConnected ? Color.clear : Color.red.opacity(0.7), lineWidth: 2))
        .accessibilityElement(children: .combine)
    }

    private func text(now: Date) -> (title: String, detail: String) {
        guard isConnected else {
            let gone = disconnectedSince.map { now.timeIntervalSince($0) } ?? 0
            return ("Camera disconnected", "for \(ElapsedText.clock(gone))")
        }
        let title = linkName.isEmpty ? "Camera connected" : "Camera connected · \(linkName)"
        if let catchUp, !catchUp.finished {
            return (title, "Fetching missed shots — \(catchUp.done) of \(catchUp.total)")
        }
        if let catchUp, catchUp.finished, catchUp.total > 0, let at = catchUpFinishedAt,
           now.timeIntervalSince(at) < Self.resultLifetime {
            let fetched = catchUp.done == catchUp.total
                ? "Fetched \(catchUp.total) shot\(catchUp.total == 1 ? "" : "s") taken while disconnected"
                : "Fetched \(catchUp.done) of \(catchUp.total) missed shots"
            return (title, fetched)
        }
        guard let lastShot else { return (title, "No photos yet") }
        return (title, "Last photo \(ElapsedText.ago(now.timeIntervalSince(lastShot)))")
    }
}

private struct ReconnectBanner: View {
    let status: String
    /// How the camera was attached when it went. Wi-Fi gets Wi-Fi advice and no cable setup.
    let link: CameraLink?
    @State private var showingNetworkSetup = false

    private var hint: String {
        link == .wifi
            ? "On the camera, open Remote control (EOS Utility) again if it says it's disconnected."
            : "On the camera, re-enter the EOS Utility (wired-LAN) pairing screen."
    }

    // `status` already carries the live wait/connect wording ("Waiting for camera…",
    // "Connecting to camera…"); using it as the title (instead of a fixed "Waiting for camera")
    // avoids saying the same thing twice in one banner.
    private var title: String {
        status.isEmpty || status == "Not connected" ? "Waiting for camera" : status
    }

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            // A camera set to require DHCP over a direct Mac-to-camera cable (no DHCP server on that
            // link) waits indefinitely for an address it will never get. Manual settings skip that
            // negotiation entirely — this surfaces the exact values to type in, computed from the
            // Mac's own self-assigned address on the same cable.
            if link != .wifi {
                Button("Manual Setup…") { showingNetworkSetup = true }
                    .controlSize(.small)
            }
            Image(systemName: link == .wifi ? "wifi.exclamationmark" : "cable.connector.slash")
                .foregroundStyle(.orange)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
        .sheet(isPresented: $showingNetworkSetup) {
            CameraNetworkSetupView()
        }
    }
}

/// A camera image-quality setting that stops photos reaching the Mac (RAW only, with JPEG-only
/// transfer) or stops RAWs being kept (JPEG only). A banner for the same reason as the disk one:
/// the status line is overwritten by the next event, and with RAW only there *is* no next event —
/// the window just stays empty, which looks exactly like nobody shooting.
private struct ImageQualityBanner: View {
    let problem: ImageQualityProblem

    private var tint: Color { problem == .rawOnly ? .red : .orange }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(problem.title)
                    .font(.callout.weight(.semibold))
                Text(problem.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(tint.opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
        .help("Checked when the camera connects and on every shot. Clears itself once the camera is on RAW+JPEG.")
    }
}

/// Things found while setting the camera up on connect that the photographer should fix on the
/// body. Dismissable, unlike the image-quality banner: these are risks, not "nothing is arriving".
private struct CameraNoticeBanner: View {
    let notices: [String]
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("Check the camera")
                    .font(.callout.weight(.semibold))
                ForEach(notices, id: \.self) { notice in
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Button("Dismiss", action: dismiss)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// Stays up for as long as any disk a shot touches is low. A banner rather than a status message:
/// the status line is overwritten by the next capture, and this has to still be there when the
/// photographer next looks up.
private struct DiskSpaceBanner: View {
    let warning: DiskSpace.Warning

    private var title: String {
        switch warning.level {
        case .full: return "Disk full"
        case .critical: return "Almost out of disk space"
        default: return "Disk space running low"
        }
    }

    private var tint: Color { warning.level >= .critical ? .red : .orange }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: warning.level == .full ? "externaldrive.fill.badge.xmark"
                                                     : "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(warning.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(tint.opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
        .help("Checked every 30 seconds and after every shot. Bracket, HDR and timelapse won't start if they can't fit.")
    }
}

private struct ErrorBanner: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            ScrollView {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 90)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.orange.opacity(0.4)))
    }
}

// MARK: - Session filmstrip (photographer's select + flag controls)

/// The photographer-facing strip of this session's shots. Clicking a shot selects it (and switches
/// the client to "Selected"); the flag button toggles the macOS "Flagged" tag that feeds the
/// client slideshow. Auto-scrolls to keep the current selection in view as ←/→ scrub through it.
private struct SessionFilmstrip: View {
    @ObservedObject var viewModel: CameraViewModel
    @ObservedObject var reviewModel: ReviewModel
    @ObservedObject var analysis: ShotAnalysisStore
    @ObservedObject var assistant: ShotAssistant
    let goodShotsOnly: Bool

    /// Shots the assistant grades good (`ShotAdvisor.grade`). A capture still being analyzed is
    /// kept out rather than assumed good, so the filter never shows an unscored bad shot — it
    /// settles in as analysis catches up (triggered eagerly when the filter is switched on). The
    /// exception is a project's first few shots, which can't be judged for focus until there are
    /// more to compare them with: those show with a grey focus badge.
    private var displayedCaptures: [URL] {
        guard goodShotsOnly else { return viewModel.captures }
        return viewModel.captures.filter { assistant.passesFilter($0) }
    }

    /// Split out of `body`: inline, the lookup pushed the filmstrip past the type checker's limit.
    private func awaitsMoreShots(_ url: URL) -> Bool { analysis.focusAwaitingShots.contains(url) }

    var body: some View {
        Group {
            if viewModel.captures.isEmpty {
                HStack {
                    Image(systemName: "photo.stack")
                    Text("No captures yet — press Space to shoot")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 24)
            } else if goodShotsOnly && displayedCaptures.isEmpty {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                    Text("No good shots yet")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 24)
            } else {
                // Computed once per render, not once per thumbnail: in slideshow mode
                // displayedURL filters the whole capture array, so evaluating it inside the
                // ForEach made every published change O(captures × visible thumbs).
                let clientURL = reviewModel.displayedURL(in: viewModel.captures)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 10) {
                            ForEach(displayedCaptures, id: \.self) { url in
                                SessionThumb(
                                    url: url,
                                    isSelected: url == reviewModel.selectedURL,
                                    isInCompareSet: reviewModel.isInCompareSet(url),
                                    isFlagged: reviewModel.isFlagged(url),
                                    rating: reviewModel.rating(of: url),
                                    isRejected: reviewModel.isRejected(url),
                                    isOnClient: url == clientURL,
                                    focusResult: analysis.focus[url],
                                    focusAwaitingShots: awaitsMoreShots(url),
                                    exposureResult: analysis.exposure[url],
                                    onSelect: {
                                        // ⌘-click builds a multi-selection to flip through with ←/→;
                                        // shift-click selects the range up to here.
                                        let modifiers = NSEvent.modifierFlags
                                        if modifiers.contains(.shift) {
                                            reviewModel.selectRange(to: url)
                                        } else if modifiers.contains(.command) {
                                            reviewModel.toggleInCompareSet(url)
                                        } else {
                                            reviewModel.select(url)
                                        }
                                    },
                                    onToggleFlag: { reviewModel.toggleFlag(url) },
                                    onAppear: { analysis.analyze(url) }
                                )
                                .id(url)
                                .contextMenu {
                                    Button(reviewModel.isFlagged(url) ? "Remove Flag" : "Flag for Slideshow") {
                                        reviewModel.toggleFlag(url)
                                    }
                                    Menu("Rating") {
                                        ForEach(1...5, id: \.self) { stars in
                                            Button(String(repeating: "★", count: stars) + "  (\(stars))") {
                                                reviewModel.rate(url, stars: stars)
                                            }
                                        }
                                        Divider()
                                        Button("No Rating  (0)") { reviewModel.rate(url, stars: 0) }
                                            .disabled(reviewModel.rating(of: url) == 0)
                                    }
                                    Button(reviewModel.isRejected(url) ? "Remove Reject  (X)" : "Reject  (X)") {
                                        reviewModel.toggleReject(url)
                                    }
                                    Button("Show on Client Monitor") { reviewModel.showOnClient(url) }
                                    Divider()
                                    Button("Reveal in Finder") { viewModel.revealInFinder(url) }
                                    Button("Move to Trash", role: .destructive) { viewModel.moveToTrash(url) }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                    .onChange(of: reviewModel.selectedURL) { newSelection in
                        guard let newSelection else { return }
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(newSelection, anchor: .center) }
                    }
                }
            }
        }
        .frame(height: 132)
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

private struct SessionThumb: View {
    let url: URL
    let isSelected: Bool
    /// Part of a ⌘-click multi-selection (the one on screen is also `isSelected`).
    let isInCompareSet: Bool
    let isFlagged: Bool
    let rating: Int
    let isRejected: Bool
    let isOnClient: Bool
    let focusResult: FocusResult?
    /// Measured, but no focus verdict until the project holds more shots to compare it with.
    let focusAwaitingShots: Bool
    let exposureResult: ExposureResult?
    let onSelect: () -> Void
    let onToggleFlag: () -> Void
    let onAppear: () -> Void

    /// No focus verdict yet, with the check switched on: draw a grey badge rather than nothing, so
    /// an undecided shot never reads as one that passed.
    private var focusUndecided: Bool { focusResult == nil }

    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                thumbnail
                    .frame(width: 140, height: 94)
                    // A reject stays visible — it may be un-rejected — but recedes from the picks.
                    .opacity(isRejected ? 0.35 : 1)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(isSelected || isInCompareSet ? Color.accentColor
                                                                       : Color.black.opacity(0.15),
                                          lineWidth: isSelected ? 3 : isInCompareSet ? 2 : 1)
                    )
                    // The others in a multi-selection get a lighter wash too, so the set reads at a
                    // glance as a group with one of them on screen.
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.accentColor.opacity(isInCompareSet && !isSelected ? 0.12 : 0))
                            .allowsHitTesting(false)
                    )
                    .onTapGesture(perform: onSelect)

                Button(action: onToggleFlag) {
                    Image(systemName: isFlagged ? "flag.fill" : "flag")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(isFlagged ? Color.orange : .white)
                        .padding(5)
                        .background(.black.opacity(0.45), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(5)
                .help(isFlagged ? "Remove flag (F)" : "Flag for slideshow (F)")

                // Reject and star rating, top-leading (the flag owns top-trailing).
                if isRejected || rating > 0 {
                    HStack(spacing: 3) {
                        if isRejected {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundStyle(.red)
                        }
                        if rating > 0 {
                            Text(String(repeating: "★", count: rating))
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.yellow)
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .help(isRejected ? "Rejected (X)" : "\(rating) star\(rating == 1 ? "" : "s") (1–5, 0 clears)")
                }

                // Badge marking the shot currently on the client monitor.
                if isOnClient {
                    Label("On Client", systemImage: "tv")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(Color.green.opacity(0.9), in: Circle())
                        .padding(5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .help("Currently shown on the client monitor")
                }

                // At-a-glance focus + exposure read, bottom-trailing (clears the flag and On-Client badges).
                if focusResult != nil || focusUndecided || exposureResult != nil {
                    HStack(spacing: 3) {
                        if let focusResult {
                            FocusBadge(result: focusResult, compact: true)
                        } else if focusUndecided {
                            PendingFocusBadge(awaitingShots: focusAwaitingShots)
                        }
                        if let exposureResult { ExposureBadge(result: exposureResult, compact: true) }
                    }
                    .padding(5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
            }
        }
        .task(id: url) {
            onAppear()
            image = await PreviewLoader.load(url, maxPixel: 300)
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let image {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                Color(white: 0.2)
                ProgressView().controlSize(.small)
            }
        }
    }
}

// MARK: - Onboarding (gphoto2 not installed)

/// Shown on first run when the gphoto2 CLI is missing, so the app explains the one setup step
/// instead of silently sitting on "waiting for camera".
private struct OnboardingView: View {
    private let installCommand = "brew install libgphoto2 gphoto2"
    @State private var copied = false

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "camera.aperture")
                .font(.system(size: 56, weight: .thin))
                .foregroundStyle(.secondary)

            Text("One-time setup")
                .font(.title.weight(.semibold))
            Text("Canon Tether drives the camera through gphoto2, which isn't installed yet.\nInstall it with Homebrew, then relaunch this app.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Text(installCommand)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(installCommand, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
            }

            Text("Don't have Homebrew? Install it from brew.sh first.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(48)
        .frame(minWidth: 560, minHeight: 460)
    }
}

// MARK: - Preferences

/// Progress for a long job: what it is doing, how far through, and roughly how much longer.
///
/// The "how much longer" matters more than it looks. A focus-stack merge or a 300-frame timelapse is
/// minutes of apparently nothing happening, and without a number the photographer cannot tell a slow
/// step from a hung one — which is a question that came up repeatedly while building these features,
/// usually answered by reading a log.
private struct OperationBar: View {
    let operation: CameraViewModel.Operation
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            // Determinate where the length is known, indeterminate where it genuinely is not —
            // an automatic bracket cannot know how many exposures it needs until it has measured.
            if let fraction = operation.fraction {
                ProgressView(value: min(max(fraction, 0), 1))
                    .frame(width: 160)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(operation.label)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            if let remaining = operation.remaining, remaining > 2 {
                Text(Self.readable(remaining))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if operation.isCancellable {
                Button("Stop", action: cancel)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.4))
    }

    /// Rounded, never false-precise: "about 4 min" is honest where "4:07 remaining" is not, given
    /// the estimate comes from an average that is still moving.
    static func readable(_ seconds: TimeInterval) -> String {
        if seconds < 90 { return "about \(Int((seconds / 5).rounded()) * 5)s left" }
        return "about \(Int((seconds / 60).rounded())) min left"
    }
}

private struct TimelapseSheet: View {
    @ObservedObject var viewModel: CameraViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Timelapse").font(.title2.weight(.semibold))

            // Plain rows rather than `Grid`: the deployment target is older than macOS 13.
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Interval").frame(width: 92, alignment: .leading)
                    Stepper(value: $viewModel.timelapseInterval, in: 2...120, step: 1) {
                        Text("\(Int(viewModel.timelapseInterval)) seconds").monospacedDigit()
                    }
                }
                HStack {
                    Text("Frames").frame(width: 92, alignment: .leading)
                    Stepper(value: $viewModel.timelapseFrames, in: 10...5000, step: 10) {
                        Text("\(viewModel.timelapseFrames)").monospacedDigit()
                    }
                }
                HStack {
                    Text("ISO ceiling").frame(width: 92, alignment: .leading)
                    Picker("", selection: $viewModel.timelapseHighestISO) {
                        ForEach([800.0, 1600, 3200, 6400, 12800], id: \.self) { iso in
                            Text("ISO \(Int(iso))").tag(iso)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }

            Text(runtimeSummary)
                .font(.callout)
                .foregroundStyle(.secondary)

            Text("Exposure is held as the light changes, moving in the camera's own 1/3-stop "
                 + "clicks — shutter first, then ISO once the shutter reaches the interval. Every "
                 + "frame is then developed with the correction that makes those steps invisible, "
                 + "into a Developed folder beside the RAWs.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Start") {
                    viewModel.captureTimelapse()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private var runtimeSummary: String {
        let seconds = viewModel.timelapseInterval * Double(viewModel.timelapseFrames)
        let hours = Int(seconds) / 3600, minutes = (Int(seconds) % 3600) / 60
        let shooting = hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
        // 24 fps is the usual delivery rate; saying it in seconds of footage is what the
        // photographer is actually deciding.
        let footage = Double(viewModel.timelapseFrames) / 24
        return String(format: "%@ of shooting — about %.0f seconds of footage at 24 fps",
                      shooting, footage)
    }
}

private struct PreferencesView: View {
    @ObservedObject var viewModel: CameraViewModel
    @ObservedObject var reviewModel: ReviewModel
    @ObservedObject var analysis: ShotAnalysisStore
    @ObservedObject var updateChecker: UpdateChecker
    let captureCount: Int
    @Environment(\.dismiss) private var dismiss
    @State private var captureFolder = CaptureLocation.directory
    // Keys mirror ShotAnalysisStore's key constants (string literals so they can key @AppStorage).
    @AppStorage("checkForUpdates") private var updatesEnabled = true
    @AppStorage(AdvancedMode.key) private var advancedMode = false
    @AppStorage(CameraReviewSetting.key) private var showShotsOnCamera = false
    @AppStorage(CameraTransferSetting.jpegOnlyKey) private var jpegOnlyTransfer = false
    @AppStorage(CameraAddress.userDefaultsKey) private var typedCameraIP = ""
    @AppStorage(ShotAssistant.enabledKey) private var assistantEnabled = true
    @AppStorage(InspectorLayout.cameraSettingsKey) private var showCameraSettings = true
    @AppStorage(InspectorLayout.scopesKey) private var showScopes = true
    @State private var backups: [CaptureBackup.Destination] = BackupSettings.load()

    @State private var namingPattern = UserDefaults.standard.string(forKey: NamingSettings.templateKey)
        ?? FilenameTemplate.timestamp.pattern
    @State private var credit = CreditSettings.load()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Preferences")
                .font(.title2.weight(.semibold))

            // Tabs because one long sheet had outgrown a laptop screen. Each tab scrolls so a long
            // backup list can never push the Done button out of reach.
            TabView {
                tab { generalTab }.tabItem { Text("General") }
                tab { reviewTab }.tabItem { Text("Review") }
                tab { DriveSettingsView() }.tabItem { Text("Google Drive") }
                tab { updatesTab }.tabItem { Text("Updates") }
            }

            HStack {
                Text("\(captureCount) photo\(captureCount == 1 ? "" : "s") in this session")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 580, height: 640)
    }

    private func tab<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) { content() }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var captureFolderSection: some View {
        // Capture folder
        VStack(alignment: .leading, spacing: 8) {
            Text("Capture Folder").font(.headline)
            HStack {
                Text(captureFolder.path)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([captureFolder]) }
                Button("Choose…") { chooseFolder() }
            }
            Text("The current project. Choosing a folder switches projects right away — the gallery clears and repopulates from that folder, and your flags and ratings come back with it.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var cameraReviewSection: some View {
        // Camera review — applied to the camera immediately, mid-session, without reconnecting.
        VStack(alignment: .leading, spacing: 8) {
            Text("Camera").font(.headline)
            HStack {
                Text("Camera IP address")
                TextField("Find automatically", text: $typedCameraIP)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 160)
            }
            Text(typedCameraIP.trimmingCharacters(in: .whitespaces).isEmpty
                 ? "Leave empty and the app finds the camera on its own. If it doesn't, type the address shown on the camera's Wi-Fi info screen."
                 : CameraAddress.parse(typedCameraIP) == nil
                 ? "That isn't an IP address — it should look like 10.1.0.52. Until it is, the camera is found automatically."
                 : "The app tries this address first. If the camera isn't answering there, it falls back to finding it automatically.")
                .font(.caption)
                .foregroundStyle(CameraAddress.parse(typedCameraIP) == nil && !typedCameraIP.trimmingCharacters(in: .whitespaces).isEmpty
                                 ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.tertiary))
                .fixedSize(horizontal: false, vertical: true)

            Toggle("Send only JPEGs to the Mac — keep RAW on the card", isOn: $jpegOnlyTransfer)
                .onChange(of: jpegOnlyTransfer) { _ in viewModel.cameraReviewPreferenceChanged() }
            Text(jpegOnlyTransfer
                 ? "Set the camera to RAW+JPEG (JPEG, not HEIF). Each shot is saved to the card; only the JPEG comes to the Mac, so shots arrive much faster over Wi-Fi, and the RAW files stay on the card for later. Needs a card with free space. Changing this reconnects the camera."
                 : "Every file the camera writes comes to the Mac, RAW included.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            // JPEG-only transfer always saves to the card, so this toggle is moot while it's on.
            Toggle("Show shots on the camera's screen", isOn: jpegOnlyTransfer ? .constant(true) : $showShotsOnCamera)
                .disabled(jpegOnlyTransfer)
                .onChange(of: showShotsOnCamera) { _ in viewModel.cameraReviewPreferenceChanged() }
            Text(jpegOnlyTransfer
                 ? "Always on while only JPEGs are sent: shots are saved to the card, so the camera shows them."
                 : showShotsOnCamera
                 ? "Each shot is saved to the camera's card and shown on its screen, then copied to the Mac. The card keeps a copy of every shot. Needs a card with free space, and shots reach the Mac slightly later."
                 : "Shots go straight to the Mac without touching the card. Fastest, but the camera's screen stays blank after each shot.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var generalTab: some View {
        // Mode — first, because it changes what the rest of the app shows.
        VStack(alignment: .leading, spacing: 8) {
            Text("Mode").font(.headline)
            Toggle("Advanced mode", isOn: $advancedMode)
            Text(advancedMode
                 ? "Focus Stack, HDR and Timelapse are in the toolbar. Turn this off to go back to the simplified tethering app."
                 : "Simplified tethering: capture, live view, and reviewing shots with your assistant and the client. Turn this on to add Focus Stack, HDR and Timelapse to the toolbar.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }

        // Grouped only to stay under the view builder's ten-child limit.
        Group {
            Divider()
            sidePanelSection
            Divider()
            cameraReviewSection
            Divider()
            captureFolderSection
        }

        Divider()

        namingSection

        Divider()

        metadataSection

        Divider()

        // Backup drives
        VStack(alignment: .leading, spacing: 8) {
            Text("Backup Drives").font(.headline)
            ForEach(backups) { destination in
                HStack(spacing: 8) {
                    // Connected or not, checked as the list is drawn: an external that has been
                    // unplugged is the normal case, not an error, and the photographer needs to
                    // see it here rather than discover it from a warning mid-shoot.
                    Image(systemName: isConnected(destination) ? "externaldrive.fill.badge.checkmark"
                                                               : "externaldrive.badge.xmark")
                        .foregroundStyle(isConnected(destination) ? Color.green : Color.orange)
                        .help(isConnected(destination) ? "Connected" : "Not connected — copies to this drive are skipped")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(destination.label).font(.callout)
                        Text(destination.root.path)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Remove") { remove(destination) }
                }
            }
            Button("Add Drive…") { addBackup() }
            Text(backupExplanation)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: File naming

    private static let namingPresets: [(label: String, pattern: String)] = [
        ("Project and number — Client Shoot_0042", "{project}_{seq}"),
        ("Date and number — Nov 6 2026_0042", "{date}_{seq}"),
        ("Date and time — 20261106-143302", FilenameTemplate.timestamp.pattern),
        ("Camera's own name — IMG_1234", "{original}"),
    ]

    private var namingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("File Naming").font(.headline)
                Spacer()
                Menu("Presets") {
                    ForEach(Self.namingPresets, id: \.pattern) { preset in
                        Button(preset.label) { setNaming(preset.pattern) }
                    }
                }
                .fixedSize()
            }
            TextField("{project}_{seq}", text: Binding(get: { namingPattern }, set: setNaming))
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
            if let problem = FilenameTemplate(namingPattern).problem {
                Label(problem + " Shots keep the date-and-time name until it's fixed.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                let template = FilenameTemplate(namingPattern)
                if !template.unknownPlaceholders.isEmpty {
                    Button("Use “\(template.withoutUnknownBraces)”") {
                        setNaming(template.withoutUnknownBraces)
                    }
                    .controlSize(.small)
                }
            } else {
                (Text("Next shot: ") + Text(namingExample).font(.caption.monospaced()).foregroundColor(.primary))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(FilenameTemplate.Token.allCases.map { "\($0.placeholder) \($0.explanation)" }
                    .joined(separator: " · ")
                 + ". Numbering carries on from the highest number already in the folder, and a RAW+JPEG pair shares one. Focus stacks, HDR and timelapses take a number too.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var namingExample: String {
        let template = FilenameTemplate(namingPattern)
        let project = captureFolder.lastPathComponent
        let next = template.highestSequence(among: GPhotoSession.baseNames(in: captureFolder), project: project) + 1
        return template.name(project: project, sequence: next, date: Date(), original: "IMG_1234") + ".CR2"
    }

    private func setNaming(_ pattern: String) {
        namingPattern = pattern
        UserDefaults.standard.set(pattern, forKey: NamingSettings.templateKey)
    }

    // MARK: Metadata

    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Metadata").font(.headline)
            creditField("Creator", "Your name", \.creator)
            creditField("Copyright", copyrightPlaceholder, \.copyright)
            creditField("Email", "you@example.com", \.email)
            creditField("Website", "https://example.com", \.website)
            creditField("Usage terms", "e.g. Licensed to the client for editorial use", \.usageTerms)
            Text("Written into every new shot as it lands, and into merged stacks and HDRs: embedded in JPEG and TIFF, and as a .xmp sidecar beside each RAW — which is what Lightroom, Bridge and Capture One read on import. Leave Copyright blank to have it written as “© year Creator”. Shots already in the folder are left as they are.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var copyrightPlaceholder: String {
        let year = Calendar.current.component(.year, from: Date())
        return CaptureCredit(creator: credit.creator).copyrightNotice(year: year) ?? "© \(year) Your name"
    }

    private func creditField(_ label: String, _ placeholder: String,
                             _ field: WritableKeyPath<CaptureCredit, String>) -> some View {
        HStack {
            Text(label)
                .frame(width: 90, alignment: .trailing)
            TextField(placeholder, text: Binding(
                get: { credit[keyPath: field] },
                set: { credit[keyPath: field] = $0; CreditSettings.save(credit) }))
                .textFieldStyle(.roundedBorder)
        }
    }

    // MARK: Review

    /// The right-hand column, part by part. All three off is the stripped-down review-only window.
    private var sidePanelSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Side Panel").font(.headline)
            Toggle("Camera settings", isOn: $showCameraSettings)
            Toggle("Shot Assistant", isOn: $assistantEnabled)
            Toggle("Scopes", isOn: $showScopes)
            Text(sidePanelCaption)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sidePanelCaption: String {
        if !showCameraSettings && !assistantEnabled && !showScopes {
            return "Review only: the side panel is hidden and the photo gets the whole window. Shooting, live view, downloads and the client screen all work as usual, and settings are changed on the camera itself."
        }
        var text = "Hiding a part only hides it — the camera's own dials and buttons always work, and shots keep downloading as usual."
        if assistantEnabled {
            text += " The Shot Assistant checks focus, motion blur, exposure and noise after each shot and tells you what to change."
        }
        text += " Good Shots Only in the toolbar keeps working whichever parts are shown."
        return text
    }

    @ViewBuilder
    private var reviewTab: some View {
        // Slideshow default
        VStack(alignment: .leading, spacing: 8) {
            Text("Client Slideshow").font(.headline)
            HStack {
                Text("Interval")
                Slider(value: $reviewModel.slideshowInterval, in: 2...15, step: 1)
                Text("\(Int(reviewModel.slideshowInterval))s")
                    .font(.callout.monospacedDigit())
                    .frame(width: 32, alignment: .trailing)
            }
        }

        Divider()

        // Culling keys
        VStack(alignment: .leading, spacing: 8) {
            Text("Culling").font(.headline)
            Text("F flags a pick for the client slideshow, 1–5 set a star rating (pressing the same number again clears it, as does 0) and X rejects. While Good Shots Only is on, the shots it hides are rejected for you — never a flagged one, and X undoes it. Picks show green and rejects red, in Finder and as Lightroom colour labels; stars become Lightroom ratings. ⌘-click shots in the filmstrip to select them, or shift-click to select a range: ← → then flip between just those, the client follows in Selected mode, and the slideshow plays only them. Click once or press Esc to end it.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }

    }

    // MARK: Updates

    private var updatesTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $updatesEnabled) {
                Text("Check for Updates").font(.headline)
            }
            HStack(spacing: 8) {
                Text(updateStatusText)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let url = updateChecker.releaseURL {
                    Button("Download…") { NSWorkspace.shared.open(url) }
                } else {
                    Button("Check Now") { Task { await updateChecker.check(userInitiated: true) } }
                        .disabled(updateChecker.isChecking)
                }
            }
        }
    }

    private var updateStatusText: String {
        if updateChecker.isChecking { return "Checking…" }
        if let available = updateChecker.availableVersion {
            return "Version \(available) is available — you have \(UpdateChecker.currentVersion)."
        }
        if updateChecker.lastCheckFailed { return "Couldn't reach the update server." }
        return "You're on version \(UpdateChecker.currentVersion), the latest."
    }

    private func isConnected(_ destination: CaptureBackup.Destination) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: destination.root.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private var backupExplanation: String {
        switch backups.count {
        case 0:
            return "Every shot is written here as it lands, as well as to the capture folder. With none set, the only copy of a shoot is on this Mac. Standard practice is two separate external drives."
        case 1:
            return "Shots are copied here as they land. One more external drive would match standard practice — two backups plus the working copy on this Mac."
        default:
            return "Shots are written to all of these as they land, at the same time as the capture folder. A drive that isn't connected is skipped and reported; plug it back in and the next shots resume copying to it."
        }
    }

    private func addBackup() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use for Backup"
        panel.message = "Choose a folder on a backup drive"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let resolved = url.resolvingSymlinksInPath()
        // Backing up into the capture folder is not a backup — it is the same disk and, if nested,
        // the same folder tree the app is writing into.
        guard resolved != CaptureLocation.directory else { return }
        guard !backups.contains(where: { $0.root == resolved }) else { return }
        backups.append(CaptureBackup.Destination(root: resolved, label: BackupSettings.label(for: resolved)))
        BackupSettings.save(backups)
    }

    private func remove(_ destination: CaptureBackup.Destination) {
        backups.removeAll { $0.id == destination.id }
        BackupSettings.save(backups)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = captureFolder
        panel.prompt = "Use This Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard url != captureFolder else { return }
        captureFolder = url
        // Order matters: drop the old project's pointers first (so the client monitor doesn't linger
        // on an old-folder photo), then repoint and reload — the reload's `captures` change drives
        // `reviewModel.sync`, which reloads the new folder's flags from Finder tags.
        reviewModel.resetForNewProject()
        analysis.resetForNewProject()
        viewModel.changeCaptureFolder(url)
    }
}
