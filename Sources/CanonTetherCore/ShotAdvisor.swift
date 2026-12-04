import Foundation

/// Turns what is known about one capture — its EXIF and the app's own measurements of it — into
/// advice: a single combined change to the camera's settings, plus notes on what settings cannot
/// fix (the light itself, scene contrast, noise).
///
/// **The rules decide; nothing guesses.** Every number here is exposure arithmetic on values the
/// camera reported, and every proposed value is taken from the body's own choice list, so the camera
/// is never sent something it would refuse or snap to a different step. A language model may later
/// *explain* this advice, but never chooses a setting — a wrong setting ruins the next shot rather
/// than merely giving poor advice.
///
/// Foundation-only and side-effect-free so it is covered by unit tests.
public enum ShotAdvisor {

    // MARK: - Inputs

    /// The exposure the shot was actually taken at, from its EXIF.
    public struct ShotExposure: Equatable, Sendable {
        public var iso: Double
        public var shutterSeconds: Double
        public var fNumber: Double
        public var focalLength: Double?
        /// EXIF says a flash fired. Studio strobes on a radio trigger often do not report this, so
        /// absence proves nothing; see `syncSpeed` for how strobes are protected regardless.
        public var flashFired: Bool
        public init(iso: Double, shutterSeconds: Double, fNumber: Double, focalLength: Double? = nil,
                    flashFired: Bool = false) {
            self.iso = iso
            self.shutterSeconds = shutterSeconds
            self.fNumber = fNumber
            self.focalLength = focalLength
            self.flashFired = flashFired
        }

        /// Total exposure in stops (ISO 100, 1 s, f/1 = 0). Higher is brighter.
        public var stops: Double { log2(iso / 100) + log2(shutterSeconds) - 2 * log2(fNumber) }
    }

    /// The app's measurements of the shot. Any may be missing (a check switched off, focus still
    /// waiting for enough shots to compare against).
    public struct Measurements: Equatable, Sendable {
        /// Clipping — the objective part of exposure: lost highlights are lost data.
        public var exposure: ExposureResult?
        public var focus: FocusResult?
        /// The brightest 1% of the frame, sRGB-encoded [0, 1]. A low-key frame is mostly dark but
        /// its lit subject still reaches the upper tones; a frame whose *brightest* part is dark
        /// grey is underexposed whatever the look.
        public var brightestLevel: Double?
        /// Stops brighter (+) or darker (−) than the photographer's recent shots at the same
        /// settings — see `ExposureDrift`. Nil without enough history.
        public var drift: Double?
        public init(exposure: ExposureResult? = nil, focus: FocusResult? = nil,
                    brightestLevel: Double? = nil, drift: Double? = nil) {
            self.exposure = exposure
            self.focus = focus
            self.brightestLevel = brightestLevel
            self.drift = drift
        }
    }

    /// The camera as it is *now* — which may differ from how the shot was taken, if the
    /// photographer turned a dial in between. Advice is expressed relative to these values.
    public struct Camera: Equatable, Sendable {
        public var settings: [CameraSetting]
        /// The body's exposure mode as gphoto2 reports it ("Manual", "AV", "TV", "P", …). Nil when
        /// the body doesn't report one; treated as manual.
        public var mode: String?
        public init(settings: [CameraSetting], mode: String? = nil) {
            self.settings = settings
            self.mode = mode
        }
        public func setting(_ path: String) -> CameraSetting? { settings.first { $0.path == path } }
    }

    public struct Limits: Equatable, Sendable {
        /// Highest ISO the advisor will propose, and the effective ISO above which it warns about
        /// noise. ISO 6400 is where this body's measured shadow noise roughly doubles its ISO 1600
        /// figure; it was briefly a preference and was removed so the assistant is one switch.
        public var highestISO: Double
        /// Largest exposure change, in stops, proposed for one shot. Fixed, like the noise limit:
        /// the assistant has one switch and nothing to tune.
        public var maxCorrection: Double
        public init(highestISO: Double = 6400, maxCorrection: Double = 3) {
            self.highestISO = highestISO
            self.maxCorrection = maxCorrection
        }
    }

    // MARK: - Output

    public struct Change: Equatable, Sendable, Identifiable {
        public let path: String
        public let label: String
        public let from: String
        public let to: String
        public var id: String { path }
    }

    public enum Severity: Int, Comparable, Sendable {
        case info, warning, problem
        public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }

    public enum Topic: String, Sendable {
        case exposure, motion, focus, noise, light, contrast
    }

    public struct Note: Equatable, Sendable, Identifiable {
        public let topic: Topic
        public let severity: Severity
        public let title: String
        public let detail: String
        public var id: String { topic.rawValue + title }
    }

    public struct Advice: Equatable, Sendable {
        /// The settings change, as one unit: applying part of it would leave exposure wrong.
        public let changes: [Change]
        public let notes: [Note]
        /// Stops of brightness the shot asked for, and how much `changes` delivers.
        public let requestedShift: Double
        public let achievedShift: Double

        public var isEmpty: Bool { changes.isEmpty && notes.isEmpty }
        public var severity: Severity? { notes.map(\.severity).max() }

        public static let none = Advice(changes: [], notes: [], requestedShift: 0, achievedShift: 0)
    }

    // MARK: - Calibration

    /// Canon's maximum flash sync on the 1D X Mark II. A shutter faster than this with a strobe draws
    /// a black band across the frame, and strobes on radio triggers are invisible in EXIF — so the
    /// advisor never takes the shutter past it unless the photographer is already shooting faster
    /// (which proves no strobe is in use).
    public static let syncSpeed = 1.0 / 250
    /// Slowest shutter proposed when nothing else is known about the lens: the handheld rule of
    /// thumb at a normal focal length.
    static let defaultHandheld = 1.0 / 60
    /// A frame showing motion blur is moved this many stops faster.
    static let motionStops = 1.0
    /// Changes smaller than this are not worth making (and are below the camera's own step).
    static let minimumStep = 0.30

    // MARK: - Advice

    public static func advise(shot: ShotExposure, measured: Measurements, camera: Camera,
                              limits: Limits = Limits()) -> Advice {
        var notes: [Note] = []

        // 1. How much brighter or darker the shot wanted to be.
        let (wanted, exposureNotes) = exposureShift(measured)
        var shift = min(max(wanted, -limits.maxCorrection), limits.maxCorrection)
        notes += exposureNotes

        // 2. Motion blur forces the shutter faster.
        let motion = measured.focus?.motionBlur == true
        // 3. Noise: ISO, plus however far a dark frame will have to be lifted in editing.
        let lift = max(0, wanted)
        let effectiveISO = shot.iso * pow(2, lift)
        let noisy = effectiveISO > limits.highestISO * 1.05

        // Account for anything the photographer changed since the shot.
        let manual = isManual(camera)
        let current = currentExposure(camera)
        if manual, let current {
            shift -= current.stops - shot.stops
        }

        var plan = Plan(camera: camera, shot: shot, limits: limits)
        if manual {
            plan.solveManual(shift: shift, motion: motion, lowerISO: noisy)
        } else {
            plan.solveAuto(shift: shift, motion: motion)
        }

        // Notes for the parts settings could not deliver.
        if motion {
            let to = plan.proposed(ExposureGrid.shutterPath)
            notes.append(Note(topic: .motion, severity: .problem, title: "Motion blur",
                              detail: plan.shutterFasterBy > 0.1
                                ? "The subject or camera moved during the exposure. A faster shutter (\(to ?? "")) freezes it."
                                : "The subject or camera moved during the exposure, and the shutter can't go faster here — add light, or brace the camera."))
        }
        if let focus = measured.focus, !focus.motionBlur, focus.verdict != .sharp {
            notes.append(focusNote(focus, shot: shot))
        }
        if noisy {
            notes.append(Note(topic: .noise, severity: effectiveISO > limits.highestISO * 2 ? .problem : .warning,
                              title: "Noise",
                              detail: lift > 0.1
                                ? "Shot at ISO \(Int(shot.iso)) and needing \(stopsText(lift)) more — brightened in editing it will look like ISO \(roundISO(effectiveISO)). Getting the light right in camera is cleaner than lifting it later."
                                : "ISO \(Int(shot.iso)) is above your noise limit of \(Int(limits.highestISO))."))
        }
        let remaining = shift - plan.achieved
        if abs(remaining) >= minimumStep {
            notes.append(lightNote(remaining, limits: limits, flash: shot.flashFired))
        } else if plan.lightNeededForISO >= minimumStep {
            notes.append(Note(topic: .light, severity: .info, title: "More light would help",
                              detail: "About \(stopsText(plan.lightNeededForISO)) more light would bring ISO down to \(Int(limits.highestISO)) without a slower shutter."))
        }

        notes.sort { $0.severity > $1.severity }
        return Advice(changes: plan.changes, notes: notes, requestedShift: shift,
                      achievedShift: plan.achieved)
    }

    // MARK: - Grade

    /// The "Good Shots Only" verdict.
    public enum Grade: Equatable, Sendable {
        case good
        /// A reading it depends on hasn't arrived yet.
        case pending
        /// Why, in the assistant's own words ("Motion blur", "Highlights blown").
        case bad([String])

        public var isBad: Bool { if case .bad = self { return true } else { return false } }
    }

    /// Whether a shot is one the assistant would keep: the same rules as `advise`, asked about the
    /// shot itself rather than about the camera. It deliberately takes no `Camera` — whether a
    /// photograph is good can't depend on what the body is set to now, or on whether it's connected.
    ///
    /// A shot fails on anything the assistant rates a warning or worse: blown highlights, motion
    /// blur, focus that isn't clearly sharp, a frame with nothing lit, a jump of 1½ stops or more
    /// against the shots around it, and noise past the limit once the shot is brightened. Notices
    /// (a small drift, deep shadows on a low-key set) don't fail it.
    ///
    /// `bad` as soon as any check has failed, even with another still outstanding; `pending` while a
    /// check that could still fail has no reading. `focusAwaitingShots` — the project's first few
    /// shots, which have nothing to be compared with yet — doesn't hold a shot back.
    public static func grade(shot: ShotExposure?, measured: Measurements, limits: Limits = Limits(),
                             focusAwaitingShots: Bool = false) -> Grade {
        var reasons: [String] = []
        var pending = false

        var wanted = 0.0
        if measured.exposure == nil || measured.brightestLevel == nil {
            pending = true
        } else {
            let (shift, notes) = exposureShift(measured)
            wanted = shift
            reasons += notes.filter { $0.severity >= .warning }.map(\.title)
        }
        if let focus = measured.focus {
            if focus.motionBlur { reasons.append("Motion blur") }
            else if focus.verdict != .sharp { reasons.append(focus.verdict == .soft ? "Missed focus" : "Focus slightly soft") }
        } else if !focusAwaitingShots {
            pending = true
        }
        if let shot, shot.iso * pow(2, max(0, wanted)) > limits.highestISO * 1.05 {
            reasons.append("Noise")
        }
        if !reasons.isEmpty { return .bad(reasons) }
        return pending ? .pending : .good
    }

    // MARK: - Exposure reading

    /// Below this, the brightest part of the frame is dark grey (linear ≈ 0.05, nearly two stops
    /// under middle grey) — nothing in the picture is lit. Measured on real shoots: lit low-key
    /// portraits put their brightest 1% at 0.42–0.86. The frames under this line were silhouettes
    /// against coloured gels, which *can* be the intended picture — so this is a question, never
    /// acted on automatically.
    static let darkFrameLevel = 0.25
    /// Drift smaller than this is framing and subject movement, not the light changing. Replayed on
    /// a real shoot, recomposing alone moved the reading ±0.6–0.8 stop; a missed ⅔-stop change is
    /// well within what a RAW absorbs, a nag on every reframe is not.
    static let driftTolerance = 0.95

    /// Stops of correction the measurements ask for, and what to say about it.
    ///
    /// Deliberately *not* driven by the frame's median: on a low-key set the median sits near black
    /// on a correctly exposed frame, and a replay of a real 226-frame shoot read 220 of them as
    /// "4–6 stops under". Only three things move exposure: lost highlights (objective), a frame with
    /// nothing lit in it at all (objective), and a change against the photographer's own recent
    /// shots (relative, so it respects whatever look they chose).
    static func exposureShift(_ m: Measurements) -> (Double, [Note]) {
        if let e = m.exposure {
            let blown = e.highlightClip > 0.02 || e.nearWhite > 0.10
            if blown {
                let lost = max(e.highlightClip, e.nearWhite)
                // The clipped amount is unmeasurable by definition, so step by how much is gone.
                let stops = e.highlightClip > 0.10 || e.nearWhite > 0.30 ? 1.0
                    : (e.highlightClip > 0.05 || e.nearWhite > 0.20 ? 2.0 / 3 : 1.0 / 3)
                var notes = [Note(topic: .exposure, severity: .problem, title: "Highlights blown",
                                  detail: "\(pct(lost)) of the frame has lost all detail at the bright end. Darker by \(stopsText(stops)).")]
                if e.shadowClip > 0.05 {
                    notes.append(Note(topic: .contrast, severity: .info, title: "High contrast",
                                      detail: "Shadows are clipping too (\(pct(e.shadowClip))). Darkening protects the highlights and deepens the shadows — add fill light if you want detail there."))
                }
                return (-stops, notes)
            }
        }
        if let level = m.brightestLevel, level < darkFrameLevel {
            // How far the brightest part is from where a lit subject would put it, at most a stop
            // at a time: a frame this dark gives no reliable measure of how far off it is.
            return (1, [Note(topic: .exposure, severity: .warning, title: "Very dark",
                             detail: "Even the brightest part of the frame is only \(pct(level)) grey — nothing is lit. If it isn't a silhouette you meant, go 1 stop brighter and check again.")])
        }
        if let drift = m.drift, abs(drift) >= driftTolerance {
            let stops = (drift * 3).rounded() / 3
            return (-stops, [Note(topic: .light, severity: abs(stops) >= 1.5 ? .warning : .info,
                                  title: stops < 0 ? "Darker than your last shots" : "Brighter than your last shots",
                                  detail: "\(stopsText(abs(stops))) \(stops < 0 ? "darker" : "brighter") than the shots before it at the same settings — the light or the subject's position changed. \(stops < 0 ? "Brighter" : "Darker") by \(stopsText(abs(stops))) to match.")])
        }
        return (0, [])
    }

    static func focusNote(_ focus: FocusResult, shot: ShotExposure) -> Note {
        var detail = "Sharpness is \(focus.score)% of your recent shots."
        if shot.fNumber <= 2.8 {
            detail += " At f/\(fString(shot.fNumber)) depth of field is very shallow — check the AF point is on the eye, or stop down."
        } else {
            detail += " Check the AF point landed on the subject."
        }
        return Note(topic: .focus, severity: focus.verdict == .soft ? .problem : .warning,
                    title: focus.verdict == .soft ? "Missed focus" : "Focus slightly soft", detail: detail)
    }

    static func lightNote(_ remaining: Double, limits: Limits, flash: Bool) -> Note {
        if remaining > 0 {
            return Note(topic: .light, severity: .warning, title: "Add light",
                        detail: "Still about \(stopsText(remaining)) too dark with the settings at their limits (ISO \(Int(limits.highestISO)), handheld shutter, widest aperture). \(flash ? "Raise flash power" : "Bring the light closer or add a light") by \(stopsText(remaining)).")
        }
        return Note(topic: .light, severity: .warning, title: "Reduce light",
                    detail: "Still about \(stopsText(-remaining)) too bright with the settings at their limits. \(flash ? "Lower flash power" : "Move the light back, dim it, or add an ND filter") by \(stopsText(-remaining)).")
    }

    // MARK: - Camera state

    static func isManual(_ camera: Camera) -> Bool {
        if let iso = camera.setting(ExposureGrid.isoPath), ExposureGrid.stops(of: iso.current, path: ExposureGrid.isoPath) == nil {
            return false // Auto ISO: the camera owns exposure even in M.
        }
        guard let mode = camera.mode?.lowercased() else { return true }
        return mode == "manual" || mode == "m"
    }

    public static func currentExposure(_ camera: Camera) -> ShotExposure? {
        guard let iso = camera.setting(ExposureGrid.isoPath).flatMap({ Double($0.current) }),
              let t = camera.setting(ExposureGrid.shutterPath).flatMap({ ExposureGrid.seconds(from: $0.current) }),
              let n = camera.setting(ExposureGrid.aperturePath).flatMap({ ExposureGrid.stops(of: $0.current, path: ExposureGrid.aperturePath) })
        else { return nil }
        return ShotExposure(iso: iso, shutterSeconds: t, fNumber: pow(2, n / 2))
    }

    public static let exposureCompensationPath = "/main/capturesettings/exposurecompensation"
    public static let modePath = "/main/capturesettings/autoexposuremode"

    // MARK: - The solver

    /// Distributes an exposure change across the camera's settings, one lever at a time, in the
    /// order that costs the picture least.
    struct Plan {
        let camera: Camera
        let shot: ShotExposure
        let limits: Limits
        private(set) var targets: [String: (value: String, brightness: Double)] = [:]
        private(set) var achieved = 0.0
        private(set) var shutterFasterBy = 0.0
        private(set) var lightNeededForISO = 0.0

        init(camera: Camera, shot: ShotExposure, limits: Limits) {
            self.camera = camera
            self.shot = shot
            self.limits = limits
        }

        var changes: [Change] {
            [ExposureGrid.isoPath, ExposureGrid.shutterPath, ExposureGrid.aperturePath, exposureCompensationPath]
                .compactMap { path in
                    guard let target = targets[path], let setting = camera.setting(path),
                          target.value != setting.current else { return nil }
                    return Change(path: path, label: setting.label, from: setting.current, to: target.value)
                }
        }

        func proposed(_ path: String) -> String? { targets[path]?.value ?? camera.setting(path)?.current }

        /// Brightness of `path` at its current/target value: higher is brighter on every lever.
        func brightness(_ path: String) -> Double? {
            if let t = targets[path] { return t.brightness }
            guard let s = camera.setting(path) else { return nil }
            return Plan.brightness(of: s.current, path: path)
        }

        static func brightness(of value: String, path: String) -> Double? {
            guard let stops = ExposureGrid.stops(of: value, path: path) else { return nil }
            // ExposureGrid measures shutter and aperture so that rising means *less* light.
            return path == ExposureGrid.isoPath ? stops : -stops
        }

        /// The usable range of a lever, in brightness.
        func range(_ path: String) -> ClosedRange<Double>? {
            guard let setting = camera.setting(path), !setting.readOnly,
                  let now = brightness(path) else { return nil }
            let values = setting.choices.compactMap { Plan.brightness(of: $0, path: path) }
            guard var lo = values.min(), var hi = values.max() else { return nil }
            switch path {
            case ExposureGrid.isoPath:
                lo = max(lo, 0) // ISO 100: expanded "L" settings cost dynamic range.
                hi = min(hi, log2(limits.highestISO / 100))
            case ExposureGrid.shutterPath:
                // Slowest: the handheld limit for this lens, unless already slower (a tripod).
                let handheld = shot.focalLength.map { 1 / max($0, 30) } ?? ShotAdvisor.defaultHandheld
                hi = min(hi, max(log2(handheld), now))
                // Fastest: flash sync, unless already past it (which proves there is no strobe).
                if !(now < -log2(1 / ShotAdvisor.syncSpeed) - 0.05) {
                    lo = max(lo, log2(ShotAdvisor.syncSpeed))
                }
            default: break
            }
            // Never force a lever that is already outside its range further outside.
            return min(lo, now)...max(hi, now)
        }

        /// Moves `path` by up to `stops` (signed brightness), snapping to the camera's own values.
        /// Returns how far it actually moved.
        @discardableResult
        mutating func move(_ path: String, by stops: Double, within override: ClosedRange<Double>? = nil) -> Double {
            guard abs(stops) > 0.01, let setting = camera.setting(path), let now = brightness(path),
                  let allowed = override ?? range(path) else { return 0 }
            let goal = min(max(now + stops, allowed.lowerBound), allowed.upperBound)
            // The nearest available value to the goal that doesn't overshoot the request.
            var best: (String, Double)?
            for choice in setting.choices {
                guard let b = Plan.brightness(of: choice, path: path), allowed.contains(b) else { continue }
                let moved = b - now
                guard stops > 0 ? moved >= -0.01 && moved <= stops + 0.17 : moved <= 0.01 && moved >= stops - 0.17 else { continue }
                if best == nil || abs(b - goal) < abs(best!.1 - goal) { best = (choice, b) }
            }
            guard let (value, b) = best, abs(b - now) > 0.1 else { return 0 }
            targets[path] = (value, b)
            return b - now
        }

        mutating func solveManual(shift: Double, motion: Bool, lowerISO: Bool) {
            var need = shift
            let iso = ExposureGrid.isoPath, shutter = ExposureGrid.shutterPath, aperture = ExposureGrid.aperturePath
            var shutterLocked = false

            if motion {
                // Faster shutter, by at least a stop and to at least twice the reciprocal of the
                // focal length — the shot already proved the current speed too slow.
                let now = brightness(shutter) ?? 0
                var faster = ShotAdvisor.motionStops
                if let f = shot.focalLength {
                    faster = max(faster, now - log2(1 / (2 * f)))
                }
                let range = self.range(shutter).map { $0.lowerBound...now } // only faster
                let moved = move(shutter, by: -faster, within: range)
                shutterFasterBy = -moved
                // A strobe-lit frame doesn't get darker from a faster shutter (only the ambient
                // does), so there is nothing to compensate.
                if !shot.flashFired { need -= moved }
                shutterLocked = true
            }

            if lowerISO, let now = brightness(iso) {
                // Bring ISO down to the limit and buy the light back elsewhere.
                let cap = log2(limits.highestISO / 100)
                if now > cap {
                    let moved = move(iso, by: cap - now)
                    need -= moved
                }
            }

            if need > 0 {
                // Brighter: shutter (if not frozen for motion), then ISO, then aperture — opening up
                // last because it changes depth of field, the most visible side effect.
                if !shotFlash, !shutterLocked { need -= move(shutter, by: need) }
                if !lowerISO { need -= move(iso, by: need) }
                need -= move(aperture, by: need)
            } else if need < 0 {
                // Darker: ISO back towards base first (cleaner), then a faster shutter (sharper),
                // then stop down.
                need -= move(iso, by: need)
                if !shotFlash { need -= move(shutter, by: need) }
                need -= move(aperture, by: need)
            }
            if lowerISO, let isoNow = brightness(iso) {
                lightNeededForISO = max(0, isoNow - log2(limits.highestISO / 100))
            }
            achieved = shift - need
        }

        /// In P/Av/Tv the camera sets exposure itself, so brightness goes through exposure
        /// compensation and motion through whichever lever this mode leaves to the photographer.
        mutating func solveAuto(shift: Double, motion: Bool) {
            var need = shift
            let comp = exposureCompensationPath
            if abs(need) >= ShotAdvisor.minimumStep, let setting = camera.setting(comp), !setting.readOnly {
                let values = setting.choices.compactMap { c in Double(c.replacingOccurrences(of: "+", with: "")).map { (c, $0) } }
                if let now = Double(setting.current.replacingOccurrences(of: "+", with: "")),
                   let best = values.min(by: { abs($0.1 - (now + need)) < abs($1.1 - (now + need)) }),
                   abs(best.1 - now) > 0.1 {
                    targets[comp] = (best.0, best.1)
                    need -= best.1 - now
                }
            }
            if motion {
                let mode = camera.mode?.lowercased() ?? ""
                if mode == "tv" {
                    let now = brightness(ExposureGrid.shutterPath) ?? 0
                    shutterFasterBy = -move(ExposureGrid.shutterPath, by: -ShotAdvisor.motionStops,
                                            within: range(ExposureGrid.shutterPath).map { $0.lowerBound...now })
                } else {
                    // Av / P choose the shutter from the light: a stop more ISO buys a stop of speed.
                    if move(ExposureGrid.isoPath, by: ShotAdvisor.motionStops) > 0.1 { shutterFasterBy = 1 }
                }
            }
            achieved = shift - need
        }

        private var shotFlash: Bool { shot.flashFired }
    }

    // MARK: - Text

    static func stopsText(_ stops: Double) -> String {
        let label = ExposureOffset(stops: (stops * 3).rounded() / 3, isAtLeast: false).label
        return "\(label) stop\(label == "1" ? "" : "s")"
    }

    static func pct(_ fraction: Double) -> String { "\(max(1, Int((fraction * 100).rounded())))%" }

    static func fString(_ n: Double) -> String { n == n.rounded() ? "\(Int(n))" : String(format: "%.1f", n) }

    static func roundISO(_ iso: Double) -> Int {
        let standard = [100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600, 2000, 2500, 3200,
                        4000, 5000, 6400, 8000, 10000, 12800, 16000, 20000, 25600, 32000, 40000, 51200,
                        64000, 80000, 102400, 204800, 409600]
        return standard.min { abs(log2(Double($0) / iso)) < abs(log2(Double($1) / iso)) } ?? Int(iso)
    }
}
