import Foundation
import Combine
import ImageIO
import CoreGraphics
import CanonTetherCore

/// Watches each new capture, asks `ShotAdvisor` what it needs, and offers the camera change behind
/// an Apply button; also grades every shot in the project for Good Shots Only.
///
/// The advisor is pure arithmetic; this is the glue: it reads the shot's EXIF, waits for the
/// analysis store's verdicts, reads the camera's exposure mode, and applies a change with read-back
/// and an undo. There is nothing to configure: one switch turns it on or off.
@MainActor
final class ShotAssistant: ObservableObject {
    static let enabledKey = "assistantEnabled"

    /// Advice for the newest shot. Nil until it has been measured.
    @Published private(set) var advice: ShotAdvisor.Advice?
    /// The shot `advice` is about.
    @Published private(set) var shotURL: URL?
    @Published private(set) var shotSummary: String?
    /// The last thing the assistant did to the camera, for the card and for undo.
    @Published private(set) var lastAction: Action?
    @Published private(set) var isApplying = false

    struct Action: Equatable {
        let message: String
        let undo: [(path: String, value: String)]
        let failed: Bool
        static func == (a: Action, b: Action) -> Bool { a.message == b.message && a.failed == b.failed }
    }

    /// The "Good Shots Only" verdict for every shot in the project (`ShotAdvisor.grade`). Drives the
    /// filmstrip filter, the client slideshow's idea of "visible", and the automatic reject.
    @Published private(set) var grades: [URL: ShotAdvisor.Grade] = [:]

    private weak var viewModel: CameraViewModel?
    private weak var analysis: ShotAnalysisStore?
    private var cancellables: Set<AnyCancellable> = []
    /// Per-shot readings, loaded once (levels are cached on the file). A shot whose EXIF can't be
    /// read (a merged TIFF) is recorded as loaded with no exposure.
    private var exifCache: [URL: ShotAdvisor.ShotExposure] = [:]
    /// Each shot's brightness levels: (95th, 99th percentile of encoded luma).
    private var levels: [URL: (p95: Double, p99: Double)] = [:]
    private var loaded: Set<URL> = []
    private var loading: Set<URL> = []
    /// The project's shots in capture order — the history `ExposureDrift` judges against.
    private var order: [URL] = []
    /// Shots taken right after the assistant changed exposure. The change between them and the shot
    /// before is the assistant's doing, not the photographer's, so it doesn't start a new baseline.
    private var assistantChanged: Set<URL> = []
    /// Exposure (in stops) the assistant's last change left the camera at; the next shot taken at
    /// it goes into `assistantChanged`.
    private var assistantStops: Double?
    /// The camera's mode and exposure compensation, which the inspector doesn't poll. Read once per
    /// shot, because a mode dial can turn between shots.
    private var extraSettings: [CameraSetting] = []

    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    func attach(viewModel: CameraViewModel, analysis: ShotAnalysisStore) {
        guard self.viewModel == nil else { return }
        self.viewModel = viewModel
        self.analysis = analysis
        viewModel.$captures
            .removeDuplicates()
            .sink { [weak self] captures in self?.sync(captures) }
            .store(in: &cancellables)
        viewModel.$lastCaptureURL
            .compactMap { $0 }
            .removeDuplicates()
            .sink { [weak self] url in self?.newShot(url) }
            .store(in: &cancellables)
        // Verdicts land asynchronously (focus waits for enough shots to compare against), so
        // re-evaluate whenever they change — and when the assistant is switched on.
        analysis.$focus.combineLatest(analysis.$exposure, analysis.$focusAwaitingShots)
            .map { _ in () }
            .merge(with: NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).map { _ in () })
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.evaluate() }
            .store(in: &cancellables)
    }

    /// The project's shots changed: a new one landed, or a project was opened. Loads the readings
    /// for any shot not seen yet, newest first, so the shot being taken right now is never waiting
    /// behind a back-catalogue.
    private func sync(_ captures: [URL]) {
        order = captures
        let known = Set(captures)
        grades = grades.filter { known.contains($0.key) }
        let missing = captures.reversed().filter { !loaded.contains($0) && !loading.contains($0) }
        guard !missing.isEmpty else { evaluate(); return }
        loading.formUnion(missing)
        Task {
            // A few at a time: each is a small decode, but a project can hold hundreds.
            for chunk in stride(from: 0, to: missing.count, by: 4).map({ Array(missing[$0..<min($0 + 4, missing.count)]) }) {
                let results = await withTaskGroup(of: (URL, ShotAdvisor.ShotExposure?, (p95: Double, p99: Double)?).self) { group in
                    for url in chunk {
                        group.addTask(priority: .utility) { (url, Self.readExposure(url), Self.cachedLevels(url)) }
                    }
                    var out: [(URL, ShotAdvisor.ShotExposure?, (p95: Double, p99: Double)?)] = []
                    for await r in group { out.append(r) }
                    return out
                }
                for (url, shot, level) in results {
                    exifCache[url] = shot
                    levels[url] = level
                    loaded.insert(url)
                    loading.remove(url)
                }
                evaluate()
            }
        }
    }

    private func newShot(_ url: URL) {
        guard Self.isEnabled, Self.isAdvisable(url) else { return }
        shotURL = url
        advice = nil
        shotSummary = nil
        analysis?.analyze(url)
        Task {
            let (shot, level) = await Task.detached(priority: .userInitiated) {
                (Self.readExposure(url), Self.cachedLevels(url))
            }.value
            exifCache[url] = shot
            levels[url] = level
            loaded.insert(url)
            if let shot {
                shotSummary = Self.summary(shot)
                if let expected = assistantStops, abs(expected - shot.stops) <= 0.17 { assistantChanged.insert(url) }
                assistantStops = nil
            }
            await refreshExtraSettings()
            evaluate()
        }
    }

    /// Whether the photographer changed exposure themselves between shot `i - 1` and shot `i`.
    private func isReset(_ i: Int) -> Bool {
        guard i > 0, let now = exifCache[order[i]], let before = exifCache[order[i - 1]] else { return false }
        return abs(now.stops - before.stops) > 0.17 && !assistantChanged.contains(order[i])
    }

    private func driftSamples() -> [ExposureDrift.Sample] {
        order.indices.map { i in
            ExposureDrift.Sample(key: levels[order[i]].flatMap { ExposureDrift.key(percentile95: $0.p95) },
                                 reset: isReset(i))
        }
    }

    /// Merged stacks and HDRs are rendered files, not exposures the camera can be corrected from.
    static func isAdvisable(_ url: URL) -> Bool {
        !["tif", "tiff"].contains(url.pathExtension.lowercased())
    }

    private func refreshExtraSettings() async {
        guard let viewModel, viewModel.isConnected, !viewModel.isBusy else { return }
        if let read = try? await viewModel.session.fetchSettings(paths: [ShotAdvisor.modePath,
                                                                          ShotAdvisor.exposureCompensationPath]) {
            extraSettings = read
        }
    }

    private func camera() -> ShotAdvisor.Camera? {
        guard let viewModel else { return nil }
        let settings = viewModel.settings.filter { $0.path != ShotAdvisor.exposureCompensationPath } + extraSettings
        let mode = extraSettings.first { $0.path == ShotAdvisor.modePath }?.current
        return ShotAdvisor.Camera(settings: settings, mode: mode)
    }

    private func measurements(_ url: URL, drift: Double?) -> ShotAdvisor.Measurements {
        ShotAdvisor.Measurements(exposure: analysis?.exposure[url], focus: analysis?.focus[url],
                                 brightestLevel: levels[url]?.p99, drift: drift)
    }

    func evaluate() {
        regrade()
        guard Self.isEnabled, let url = shotURL, let shot = exifCache[url], let camera = camera() else { return }
        let samples = driftSamples()
        let drift = order.lastIndex(of: url).flatMap { ExposureDrift.drift(samples, at: $0) }
        let measured = measurements(url, drift: drift)
        guard measured.exposure != nil || measured.focus != nil else { return }
        let fresh = ShotAdvisor.advise(shot: shot, measured: measured, camera: camera)
        if fresh != advice { advice = fresh }
    }

    /// Re-judges every loaded shot. Cheap — arithmetic over cached readings — so it simply runs in
    /// full whenever any reading changes, which keeps drift (which depends on neighbours) right.
    private func regrade() {
        guard let analysis else { return }
        let samples = driftSamples()
        var next: [URL: ShotAdvisor.Grade] = [:]
        for (i, url) in order.enumerated() where loaded.contains(url) {
            next[url] = ShotAdvisor.grade(shot: exifCache[url],
                                          measured: measurements(url, drift: ExposureDrift.drift(samples, at: i)),
                                          focusAwaitingShots: analysis.focusAwaitingShots.contains(url))
        }
        if next != grades { grades = next }
    }

    /// Whether the filmstrip shows `url` under Good Shots Only. A shot still being judged stays
    /// hidden — its verdict is moments away, and showing it first would make a bad one blink out.
    func passesFilter(_ url: URL) -> Bool { grades[url] == .good }

    // MARK: - Applying

    func apply() {
        guard let advice, !advice.changes.isEmpty else { return }
        Task { await perform(advice.changes) }
    }

    func undo() {
        guard let action = lastAction, !action.undo.isEmpty, let viewModel else { return }
        Task {
            isApplying = true
            let failed = (try? await viewModel.applySettings(action.undo, reason: "undo")) ?? action.undo.map(\.path)
            isApplying = false
            lastAction = Action(message: failed.isEmpty ? "Undone — settings restored" : "Couldn't restore every setting",
                                undo: [], failed: !failed.isEmpty)
            evaluate()
        }
    }

    private func perform(_ changes: [ShotAdvisor.Change]) async {
        guard let viewModel else { return }
        isApplying = true
        defer { isApplying = false }
        let summary = changes.map { "\(Self.shortLabel($0.path)) \(Self.display($0.to, $0.path))" }.joined(separator: ", ")
        do {
            let failed = try await viewModel.applySettings(changes.map { ($0.path, $0.to) },
                                                           reason: "applied by photographer")
            // Exposure compensation isn't in the inspector's list, so refresh the local copy.
            if changes.contains(where: { $0.path == ShotAdvisor.exposureCompensationPath }) {
                await refreshExtraSettings()
            }
            if failed.isEmpty, let now = ShotAdvisor.currentExposure(ShotAdvisor.Camera(settings: viewModel.settings)) {
                assistantStops = now.stops
            }
            let message: String
            if failed.isEmpty {
                message = "Set \(summary)"
            } else {
                message = "The camera didn't take \(failed.map(Self.shortLabel).joined(separator: ", ")) — check it isn't locked by the mode dial"
            }
            lastAction = Action(message: message, undo: changes.map { ($0.path, $0.from) },
                                failed: !failed.isEmpty)
        } catch {
            lastAction = Action(message: error.localizedDescription, undo: [], failed: true)
        }
        evaluate()
    }

    // MARK: - EXIF

    private static let levelsXattr = "com.canontether.levels"

    /// `readLevels`, cached on the file as "p95,p99" so reopening a project doesn't decode it again.
    nonisolated static func cachedLevels(_ url: URL) -> (p95: Double, p99: Double)? {
        let size = getxattr(url.path, levelsXattr, nil, 0, 0, 0)
        if size > 0 {
            var buffer = [UInt8](repeating: 0, count: size)
            getxattr(url.path, levelsXattr, &buffer, size, 0, 0)
            let parts = String(decoding: buffer, as: UTF8.self).split(separator: ",").compactMap { Double($0) }
            if parts.count == 2 { return (parts[0], parts[1]) }
        }
        guard let fresh = readLevels(url) else { return nil }
        let text = "\(fresh.p95),\(fresh.p99)"
        _ = text.withCString { setxattr(url.path, levelsXattr, $0, strlen($0), 0, 0) }
        return fresh
    }

    /// Bright-tone levels off a small decode. 400 px is plenty for percentiles, and costs a few
    /// milliseconds against the shot's embedded preview.
    nonisolated static func readLevels(_ url: URL) -> (p95: Double, p99: Double)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 400
              ] as CFDictionary),
              let plane = SubjectSharpness.luma(image, crop: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                maxSide: 400) else { return nil }
        let sorted = plane.values.sorted()
        guard !sorted.isEmpty else { return nil }
        func at(_ p: Double) -> Double { Double(sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]) }
        return (at(0.95), at(0.99))
    }

    nonisolated static func readExposure(_ url: URL) -> ShotAdvisor.ShotExposure? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Double])?.first, iso > 0,
              let t = exif[kCGImagePropertyExifExposureTime] as? Double, t > 0,
              let n = exif[kCGImagePropertyExifFNumber] as? Double, n > 0 else { return nil }
        let flash = (exif[kCGImagePropertyExifFlash] as? Int).map { $0 & 1 == 1 } ?? false
        return ShotAdvisor.ShotExposure(iso: iso, shutterSeconds: t, fNumber: n,
                                        focalLength: exif[kCGImagePropertyExifFocalLength] as? Double,
                                        flashFired: flash)
    }

    static func summary(_ shot: ShotAdvisor.ShotExposure) -> String {
        let t = shot.shutterSeconds >= 1 ? String(format: "%.0f\"", shot.shutterSeconds)
                                         : "1/\(Int((1 / shot.shutterSeconds).rounded()))"
        let n = shot.fNumber == shot.fNumber.rounded() ? "\(Int(shot.fNumber))" : String(format: "%.1f", shot.fNumber)
        return "ISO \(Int(shot.iso)) · \(t) · f/\(n)\(shot.flashFired ? " · flash" : "")"
    }

    static func shortLabel(_ path: String) -> String {
        switch path {
        case ExposureGrid.isoPath: return "ISO"
        case ExposureGrid.shutterPath: return "shutter"
        case ExposureGrid.aperturePath: return "aperture"
        case ShotAdvisor.exposureCompensationPath: return "exposure comp"
        default: return path.split(separator: "/").last.map(String.init) ?? path
        }
    }

    static func display(_ value: String, _ path: String) -> String {
        switch path {
        case ExposureGrid.aperturePath: return value.hasPrefix("f/") ? value : "f/\(value)"
        case ExposureGrid.shutterPath: return value.contains("/") ? value : "\(value)\""
        case ShotAdvisor.exposureCompensationPath: return (Double(value) ?? 0) > 0 && !value.hasPrefix("+") ? "+\(value)" : value
        default: return value
        }
    }
}
