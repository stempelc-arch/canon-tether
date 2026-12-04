import Foundation
import Combine
import CanonTetherCore

/// The single serial queue every Finder-tag read-modify-write must go through. Tag persistence has
/// two writers — flag toggles (ReviewModel) and analysis verdicts (ShotAnalysisStore) — and each
/// does a read-modify-write of the same tag list; unserialized, an analysis persist that read the
/// list just before a flag toggle wrote it would clobber the pick right back off the file.
enum FinderTagQueue {
    static let queue = DispatchQueue(label: "com.canontether.finder-tags", qos: .userInitiated)
}

/// Scores each capture for **focus** and **exposure**, and remembers both verdicts *on the file* the
/// way flags are kept — native macOS **Finder tags** (visible/filterable in Finder and Spotlight)
/// plus the exact readings in custom **extended attributes**. No sidecar: the verdicts travel with
/// the photo and come back when a project (capture folder) is reopened, and the cached readings let a
/// revisited shot skip re-analysis.
///
/// Exposure is read off a downsampled grid (`ScopeSampler`, the scopes' ImageIO path). Focus is
/// not: it is measured on the *subject* at full resolution (`SubjectSharpness`), because blur of a
/// few pixels — motion at 1/125 s — vanishes in a downsample, and then judged against the shots
/// taken just before it (`SharpnessBaseline`). This type is the app-side glue: measure, compare,
/// publish, persist.
@MainActor
final class ShotAnalysisStore: ObservableObject {
    /// Focus verdict per capture, driving the focus badge. Populated lazily as shots are shown/scrolled.
    @Published private(set) var focus: [URL: FocusResult] = [:]
    /// Exposure verdict per capture, driving the exposure badge.
    @Published private(set) var exposure: [URL: ExposureResult] = [:]
    /// Shots measured but not yet judgeable for focus, because the project doesn't hold enough other
    /// shots to compare them with (`SharpnessBaseline.awaitsMoreShots`). The filmstrip keeps these
    /// in view with a grey badge rather than hiding them until the photographer shoots more.
    @Published private(set) var focusAwaitingShots: Set<URL> = []

    // MARK: - Preferences
    //
    // The sharp/clip cut-offs used to be photographer-adjustable sliders. That asked the user to
    // dial in a number with no ground truth to check it against, and a slider set wrong is *less*
    // reliable than a fixed, deliberately-calibrated value — so the checks now only expose an
    // on/off switch per CLAUDE.md's ExposureGrid precedent (detect, don't ask the user to tune).
    // The thresholds themselves stay fixed constants, tunable in code if real-camera calibration
    // ever calls for it, but never a runtime dial.


    /// Focus score at/above which a shot reads as sharp. The score is **percent as sharp as the
    /// previous 20 shots** (`SharpnessBaseline`), so 100 means "as sharp as you've been shooting".
    ///
    /// Calibrated 2026-11-10 against two real sets, every candidate checked at 1:1: a 92-frame
    /// session of a moving, masked model (ISO 3200, 1/125 s) where the old absolute check passed
    /// every blurred frame at 86–93, and a contiguous run of the `Aug 13 Tests` client session. At
    /// 78 the first loses 9 of its 11 clearly smeared frames and no sharp ones; the second marks
    /// under 9%, the ones inspected mostly genuinely softer than the frame before. Remember that
    /// "Check focus" counts as a failure for the filter, so *this* is the line that hides shots.
    static let focusThreshold = 78
    /// The soft band sits a fixed gap below the sharp cut-off; everything between is "borderline".
    /// Below 70% of recent shots, every frame inspected was visibly smeared.
    private static let focusSoftGap = 8
    static var focusSoftThreshold: Int { max(focusThreshold - focusSoftGap, 5) }

    /// Fraction of the frame [0, 1] that may blow out before exposure reads as overexposed.
    /// Calibrated 2026-08-13 against the same real session as the focus threshold: the old single
    /// 5% limit shared by both highlights and shadows let visibly blown-out fabric/skin through as
    /// "good" — real examples (`IMG_1117`, `IMG_1123`, `IMG_1473` in that session) had only 1.7–3.3%
    /// highlight clip yet showed clearly flat, textureless blown-out shirts, because a bust portrait
    /// against a dark backdrop needs only a small fraction of blown subject pixels to look wrong.
    /// 99% of real shots in that session had under ~1.8% highlight clip, so 2% sits just above the
    /// normal noise floor while catching the blown examples found by inspection.
    static let exposureHighlightClipLimit = 0.02
    /// Shadow tolerance stays looser than highlight: crushed blacks from a dark/moody backdrop are
    /// often the deliberate look (over half of the same real session sat above 2% shadow clip, most
    /// of it clearly intentional low-key lighting), where blown highlights on the subject never are.
    static let exposureShadowClipLimit = 0.05
    /// Fraction of the frame that may sit in the near-white band (see `ExposureAnalyzer.nearWhiteLevel`)
    /// before exposure reads as overexposed, independent of hard clipping. Added 2026-08-13 after a
    /// dedicated exposure-bracket test set (`Aug 13 Tests/FIlter Tests/`) showed the hard-clip-only
    /// check missing a genuinely blown sky: two shots had 23–25% of the frame at ≥93% luma — a washed-
    /// out, textureless sky — yet under 0.1% at the hard ≥98% cutoff, so `exposureHighlightClipLimit`
    /// alone never saw it. Re-ran the near-white measurement across the full 1,510-file real session:
    /// p99 there was 12.6%, far below the 23–25% in the blown-sky shots, so 10% separates the two
    /// cleanly without flagging normal specular highlights (skin, jewelry, fabric sheen).
    static let exposureNearWhiteLimit = 0.10


    /// Long edge the photo is decoded to for both reads. Larger than the scopes' sample: focus lives
    /// in the high-frequency detail a heavier downsample would smear away, and the extra resolution
    /// only sharpens the exposure histogram.
    private static let sampleSize = 1600

    /// The raw subject-sharpness reading, "sharpness,isotropy" or "none". Not a score: a score
    /// depends on the shots around it, so only the measurement is worth caching. The old
    /// `com.canontether.focusScore` key held the previous analyzer's scores and is deliberately
    /// never read — it passed motion-blurred frames as sharp.
    private static let sharpnessXattr = "com.canontether.sharpness.v2"
    private static let exposureXattr = "com.canontether.exposure"
    private static let sharpTag = "Sharp", softTag = "Soft"
    private static let overTag = "Overexposed", underTag = "Underexposed"

    // MARK: - Scoring

    /// Analyses `url` for whichever checks are enabled and not already done (or `force` for a
    /// recompute), publishing and persisting the results. Cached readings in the file's xattrs
    /// short-circuit the pixel work; the photo is sampled only if some enabled check still needs it.
    func analyze(_ url: URL, force: Bool = false) {
        Task { await performAnalysis(url, force: force) }
    }

    /// Same checks as `analyze`, but for a whole folder at once (e.g. opening a project or toggling
    /// switching on Good Shots Only): runs with a small bounded concurrency instead of firing one
    /// unstructured `Task` per photo. An uncapped fan-out over a big session — real sessions here run
    /// into the thousands of files (see the calibration notes above) — starts that many simultaneous
    /// ImageIO decodes at once, which thrashes disk/CPU and floods the main actor with per-photo
    /// published updates; capping keeps decode work steady instead of bursty.
    private static let maxConcurrentAnalyses = 4

    func analyzeAll(_ urls: [URL], force: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            var iterator = urls.makeIterator()
            for _ in 0..<Self.maxConcurrentAnalyses {
                guard let url = iterator.next() else { break }
                group.addTask { await self.performAnalysis(url, force: force) }
            }
            while await group.next() != nil {
                if let url = iterator.next() {
                    group.addTask { await self.performAnalysis(url, force: force) }
                }
            }
        }
    }

    // MARK: - Batched publishing
    //
    // Results are staged here and published in windows rather than one photo at a time. Every
    // publish of these dictionaries re-runs the filmstrip's "good shots only" filter across the
    // whole capture list and re-diffs its ForEach, so publishing per photo made a bulk scan of a
    // 1,000-shot folder O(n²) main-thread work — the filmstrip visibly churned for the duration.
    // A flush window well under human reaction time costs nothing perceptible.

    private var pendingFocus: [URL: FocusResult] = [:]
    private var pendingExposure: [URL: ExposureResult] = [:]
    private var flushTask: Task<Void, Never>?
    private static let flushInterval: UInt64 = 250_000_000

    /// Current verdicts including results staged but not yet published, so an in-flight batch
    /// doesn't make `performAnalysis` redo work it has already done.
    private func knownFocus(_ url: URL) -> FocusResult? { focus[url] ?? pendingFocus[url] }
    private func knownExposure(_ url: URL) -> ExposureResult? { exposure[url] ?? pendingExposure[url] }

    private func stage(focus newFocus: FocusResult?, exposure newExposure: ExposureResult?, for url: URL) {
        if let newFocus { pendingFocus[url] = newFocus }
        if let newExposure { pendingExposure[url] = newExposure }
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.flushInterval)
            // `try?` swallows cancellation, so without this a cancelled flush still runs and
            // clears `flushTask` — orphaning a newer flush task that is still pending and letting
            // a third be scheduled alongside it.
            guard !Task.isCancelled else { return }
            self?.flushPending()
        }
    }

    private func flushPending() {
        flushTask = nil
        guard !pendingFocus.isEmpty || !pendingExposure.isEmpty else { return }
        focus.merge(pendingFocus) { _, new in new }
        exposure.merge(pendingExposure) { _, new in new }
        pendingFocus.removeAll()
        pendingExposure.removeAll()
    }

    private func performAnalysis(_ url: URL, force: Bool) async {
        let wantFocus = force || sharpness[url] == nil
        let wantExposure = force || knownExposure(url) == nil
        guard wantFocus || wantExposure else { return }

        if wantFocus {
            // A focus verdict compares this shot with the ones before it, so they must be measured
            // too. Usually they already are (cheap cache hits); on a freshly opened project they
            // are measured here, nearest first.
            if let i = orderIndex[url] {
                for j in stride(from: i - 1, through: max(0, i - SharpnessBaseline.window), by: -1)
                where sharpness[order[j]] == nil {
                    measureSharpnessInBackground(order[j])
                }
            }
            await measureSharpness(url, force: force, urgent: true)
        }
        guard wantExposure else { return }

        let highlightLimit = Self.exposureHighlightClipLimit, shadowLimit = Self.exposureShadowClipLimit
        let nearWhiteLimit = Self.exposureNearWhiteLimit

        var needExposure = wantExposure
        if needExposure, !force, let cached = Self.readExposure(url) {
            stage(focus: nil,
                  exposure: ExposureResult(cachedHighlightClip: cached.0, shadowClip: cached.1,
                                           nearWhite: cached.2, median: cached.3,
                                           highlightClipLimit: highlightLimit,
                                           shadowClipLimit: shadowLimit, nearWhiteLimit: nearWhiteLimit),
                  for: url)
            needExposure = false
        }
        guard needExposure else { return }

        guard let frame = await ScopeSampler.sample(url, maxPixel: Self.sampleSize) else { return }
        let exposureResult = ExposureAnalyzer.evaluate(frame, highlightClipLimit: highlightLimit,
                                                       shadowClipLimit: shadowLimit, nearWhiteLimit: nearWhiteLimit)
        stage(focus: nil, exposure: exposureResult, for: url)
        await Self.persist(focus: nil, exposure: exposureResult, to: url)
    }

    // MARK: - Focus: subject sharpness, judged against the shots before it

    /// Measured readings by shot. Absent = not measured yet.
    private var sharpness: [URL: SharpnessBaseline.Sample] = [:]
    /// Shots currently being measured, so a predecessor isn't decoded twice at once.
    private var measuring: Set<URL> = []
    /// Capture order — what "the shots before it" means. Set from the view model's captures.
    private var order: [URL] = []
    private var orderIndex: [URL: Int] = [:]

    /// Gives the store the session's capture order. Verdicts are recomputed for every shot whose
    /// window changed; a shot appended at the end changes nothing before it.
    func setOrder(_ captures: [URL]) {
        guard captures != order else { return }
        order = captures
        orderIndex = Dictionary(captures.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        rescoreFocus(captures.indices)
    }

    private func measureSharpnessInBackground(_ url: URL) {
        Task { await measureSharpness(url, force: false, urgent: false) }
    }

    // MARK: Measurement slots
    //
    // A measurement is a full-resolution decode (~80 MB, ~230 ms) plus body-pose detection. Every
    // shot asks for up to 20 predecessors too, so without a cap, opening a project or switching the
    // filter on started dozens of decodes at once — which made *everything* slow, the tether and
    // uploads included, and delayed the very verdict being waited on. Half the cores leaves the
    // rest for the tether, the UI and Drive. The shot someone is looking at, or the one just shot,
    // jumps the queue; back-filling earlier shots waits behind it.
    private static let maxConcurrentMeasurements = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
    private var activeMeasurements = 0
    private var measurementQueue: [CheckedContinuation<Void, Never>] = []

    private func acquireMeasurementSlot(urgent: Bool) async {
        if activeMeasurements < Self.maxConcurrentMeasurements {
            activeMeasurements += 1
            return
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            if urgent { measurementQueue.insert(c, at: 0) } else { measurementQueue.append(c) }
        }
    }

    private func releaseMeasurementSlot() {
        // Hand the slot straight to the next waiter, so the count never dips and lets a newcomer in.
        if measurementQueue.isEmpty { activeMeasurements -= 1 } else { measurementQueue.removeFirst().resume() }
    }

    private func measureSharpness(_ url: URL, force: Bool, urgent: Bool) async {
        guard force || sharpness[url] == nil, !measuring.contains(url) else { return }
        measuring.insert(url)
        defer { measuring.remove(url) }

        let cached = force ? nil : await Self.offMain { Self.readSharpness(url) }
        let measured: SharpnessBaseline.Sample?
        if let cached {
            measured = cached
        } else {
            await acquireMeasurementSlot(urgent: urgent)
            measured = await Self.offMain { () -> SharpnessBaseline.Sample? in
                guard let m = SubjectSharpness.measure(url) else { return nil }
                guard let r = m.reading else { return .unmeasurable }
                return .value(r.value, isotropy: r.isotropy)
            }
            releaseMeasurementSlot()
            if let measured { await Self.offMain { Self.writeSharpness(measured, to: url) } }
        }
        guard let measured else { return }
        sharpness[url] = measured
        if let i = orderIndex[url] {
            rescoreFocus(SharpnessBaseline.dependents(of: i, count: order.count))
        }
    }

    /// Recomputes the verdicts of `indices` from the readings now known, publishing (and tagging)
    /// any that changed. A shot whose baseline still has unmeasured shots in it gets no verdict yet.
    private func rescoreFocus(_ indices: Range<Int>) {
        guard !indices.isEmpty else { return }
        let samples = order.map { sharpness[$0] ?? .pending }
        let sharp = Self.focusThreshold, soft = Self.focusSoftThreshold
        var awaiting = focusAwaitingShots
        for i in indices {
            let url = order[i]
            if SharpnessBaseline.awaitsMoreShots(samples, at: i) { awaiting.insert(url) } else { awaiting.remove(url) }
            guard let score = SharpnessBaseline.score(samples, at: i) else { continue }
            let verdict = FocusAnalyzer.verdict(for: score, sharpThreshold: sharp, softThreshold: soft)
            let result = FocusResult(score: score, verdict: verdict, peak: nil,
                                     motionBlur: SharpnessBaseline.isMotion(samples, at: i))
            guard knownFocus(url) != result else { continue }
            stage(focus: result, exposure: nil, for: url)
            Task { await Self.persist(focus: result, exposure: nil, to: url) }
        }
        // Drop entries for shots no longer in the session (a project switch, a trashed shot).
        awaiting.formIntersection(orderIndex.keys)
        if awaiting != focusAwaitingShots { focusAwaitingShots = awaiting }
    }

    nonisolated private static func offMain<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    /// Drops every remembered result for a project (capture-folder) switch, mirroring
    /// `ReviewModel.resetForNewProject`. Tags/xattrs stay on the files, so revisiting the folder
    /// reloads them from cache.
    func resetForNewProject() {
        flushTask?.cancel()
        flushTask = nil
        pendingFocus.removeAll()
        pendingExposure.removeAll()
        focus = [:]
        exposure = [:]
        sharpness = [:]
        focusAwaitingShots = []
        order = []
        orderIndex = [:]
    }

    // MARK: - Persistence (off the main actor — file I/O)

    nonisolated private static func persist(focus: FocusResult?, exposure: ExposureResult?, to url: URL) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            FinderTagQueue.queue.async {
                if let exposure { writeExposure(exposure, to: url) }
                // Tags share one read/write of the file's tag set so focus and exposure don't clobber
                // each other's tag.
                writeTags(focus: focus, exposure: exposure, to: url)
                continuation.resume()
            }
        }
    }

    // MARK: xattr — subject sharpness reading

    /// "value,isotropy", or "none" for a shot with nothing to judge.
    nonisolated private static func readSharpness(_ url: URL) -> SharpnessBaseline.Sample? {
        guard let text = readXattr(sharpnessXattr, from: url) else { return nil }
        if text == "none" { return .unmeasurable }
        let parts = text.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2, parts.allSatisfy(\.isFinite) else { return nil }
        return .value(parts[0], isotropy: parts[1])
    }

    nonisolated private static func writeSharpness(_ sample: SharpnessBaseline.Sample, to url: URL) {
        let text: String
        switch sample {
        case .value(let v, let iso): text = "\(v),\(iso)"
        case .unmeasurable, .pending: text = "none"
        }
        writeXattr(sharpnessXattr, text, to: url)
    }

    // MARK: xattr — exposure readings

    /// Stored as "highlightClip,shadowClip,nearWhite,median" so the verdict can be re-bucketed
    /// without pixels.
    nonisolated private static func readExposure(_ url: URL) -> (Double, Double, Double, Double)? {
        guard let text = readXattr(exposureXattr, from: url) else { return nil }
        let parts = text.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 4 else { return nil }
        return (parts[0], parts[1], parts[2], parts[3])
    }

    nonisolated private static func writeExposure(_ result: ExposureResult, to url: URL) {
        writeXattr(exposureXattr, "\(result.highlightClip),\(result.shadowClip),\(result.nearWhite),\(result.median)", to: url)
    }

    // MARK: xattr helpers

    nonisolated private static func readXattr(_ name: String, from url: URL) -> String? {
        let path = url.path
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        let read = getxattr(path, name, &buffer, size, 0, 0)
        guard read > 0 else { return nil }
        return String(bytes: buffer[0..<read], encoding: .utf8)
    }

    nonisolated private static func writeXattr(_ name: String, _ value: String, to url: URL) {
        let bytes = Array(value.utf8)
        bytes.withUnsafeBufferPointer { buffer in
            _ = setxattr(url.path, name, buffer.baseAddress, buffer.count, 0, 0)
        }
    }

    // MARK: Finder tags

    /// Sets the focus (Sharp/Soft) and/or exposure (Overexposed/Underexposed) Finder tags to match
    /// the given verdicts in a single read-modify-write, leaving other tags (e.g. Flagged) untouched.
    /// Only decisive states get a tag — a borderline focus or a good exposure carries none — so
    /// filtering Finder for "Soft" or "Overexposed" surfaces exactly the shots to review.
    nonisolated private static func writeTags(focus: FocusResult?, exposure: ExposureResult?, to url: URL) {
        var tags = FinderTags.names(url)
        if let focus {
            tags.removeAll { $0 == sharpTag || $0 == softTag }
            switch focus.verdict {
            case .sharp: tags.append(sharpTag)
            case .soft: tags.append(softTag)
            case .borderline: break
            }
        }
        if let exposure {
            tags.removeAll { $0 == overTag || $0 == underTag }
            switch exposure.verdict {
            case .over: tags.append(overTag)
            case .under: tags.append(underTag)
            case .good: break
            }
        }
        // Not NSURL's `.tagNamesKey` setter: it strips every tag's colour, which would turn a green
        // pick grey the moment the shot was analysed.
        FinderTags.write(tags, to: url)
    }
}
