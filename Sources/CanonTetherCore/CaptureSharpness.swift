import Foundation

/// A single-channel luminance image in [0, 1], row-major, no padding. The input to
/// `CaptureSharpness` — a full-resolution crop of the subject, never a downsampled whole frame.
public struct LumaPlane: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let values: [Float]

    public init(width: Int, height: Int, values: [Float]) {
        self.width = width
        self.height = height
        self.values = values
    }
}

/// Judges whether a *capture* is sharp — missed focus **and** motion blur — from a full-resolution
/// crop of its subject.
///
/// This replaced `FocusAnalyzer` for still captures (2026-11-10) after a real shoot showed that
/// analyzer had no separating power at all: every frame of a dark, low-key session scored 86–93,
/// blurred or not. It failed three ways at once, and each is answered here:
///
/// - **It measured the wrong place.** "Sharpest 3% of tiles" on a dark frame is always a specular
///   highlight — chains, buckles, the floor at the frame edge — which stays contrasty even when
///   smeared. The caller now hands over the *subject* (the head, else the camera's in-focus AF
///   points), so a sharp chain cannot vouch for a blurred face.
/// - **It measured at the wrong scale.** A 1600 px sample of a 5472 px frame is a 3.4× downsample,
///   which erases exactly the few-pixel smear that motion at 1/125 s produces. The crop is taken at
///   the sensor's full resolution.
/// - **Its normalisation rewarded darkness.** Gradient ÷ mean² explodes as the mean falls, so an
///   underexposed frame read as exceptionally sharp. The measure here is a ratio of gradients to
///   gradients, which brightness and contrast cancel out of.
///
/// The measure is Crété-Roffet's no-reference blur metric (2007), taken **per direction**: blur the
/// image along a direction and ask how much of its edge variation survives. A sharp edge loses a lot
/// to the blur, an already-blurred one loses little. Motion blur smears along one direction only, so
/// its worst direction collapses while the others look fine — which is why the reading is the
/// *minimum* over four directions rather than an average. The spread between best and worst direction
/// marks motion — compared with neighbouring shots, since a subject's own edge directions spread it
/// too (a checkerboard under a perfectly round defocus reads 0.56).
///
/// The reading is **not** a verdict on its own: how sharp a sharp frame measures depends on the
/// subject's texture. `SharpnessBaseline` turns readings into verdicts by comparing shots.
public enum CaptureSharpness {
    public struct Reading: Equatable, Sendable {
        /// Fraction of edge variation that survives a directional blur, in the worst direction.
        /// Higher is sharper — but only *comparable between shots of the same subject*: smooth skin
        /// reads far lower than hard metal at identical focus. See `SharpnessBaseline`.
        public let sharpness: Double
        /// Worst direction ÷ best direction, in (0, 1]. Falls when blur runs one way (motion) — but
        /// it also depends on which way the subject's own edges run, so like `sharpness` it is only
        /// meaningful against other shots of the same subject.
        public let isotropy: Double
        /// Edge pixel pairs that contributed. Too few and the reading is noise.
        public let edgeSamples: Int
    }

    /// Half-width of the directional box blur (9 taps). Wide enough to swallow a few pixels of
    /// smear at full resolution, which is the regime that matters for motion at 1/125 s.
    static let blurRadius = 4
    /// Pixel differences below this (luma, [0, 1]) are skipped: at high ISO they are sensor noise,
    /// and noise is "sharp" by construction — counting it would pull a blurred dark frame up
    /// towards the reading of a sharp one.
    static let edgeFloor: Float = 0.02
    /// Below this many contributing edge pairs the region has no real detail to judge (a black
    /// silhouette, a plain backdrop) and `measure` returns nil rather than a confident guess.
    public static let minimumEdgeSamples = 2_000

    public static func measure(_ plane: LumaPlane) -> Reading? {
        let w = plane.width, h = plane.height, r = blurRadius
        guard w > 2 * r + 3, h > 2 * r + 3, plane.values.count == w * h else { return nil }
        let directions = [(1, 0), (0, 1), (1, 1), (1, -1)]
        var total = [Double](repeating: 0, count: 4)
        var surviving = [Double](repeating: 0, count: 4)
        var samples = 0
        let taps = Float(2 * r + 1)

        plane.values.withUnsafeBufferPointer { L in
            for (d, (dx, dy)) in directions.enumerated() {
                var sumI = 0.0, sumV = 0.0
                for y in (r + 1)..<(h - r - 1) {
                    for x in (r + 1)..<(w - r - 1) {
                        let i = y * w + x, j = (y - dy) * w + (x - dx)
                        let dI = abs(L[i] - L[j])
                        guard dI > edgeFloor else { continue }
                        // The same pair of pixels, after a box blur along this direction.
                        var bi: Float = 0, bj: Float = 0
                        for k in -r...r {
                            bi += L[i + k * (dy * w + dx)]
                            bj += L[j + k * (dy * w + dx)]
                        }
                        let dB = abs(bi - bj) / taps
                        sumI += Double(dI)
                        sumV += Double(max(0, dI - dB))
                        if d == 0 { samples += 1 }
                    }
                }
                total[d] = sumI
                surviving[d] = sumV
            }
        }
        guard samples >= minimumEdgeSamples, total.allSatisfy({ $0 > 0 }) else { return nil }
        let perDirection = (0..<4).map { surviving[$0] / total[$0] }
        let worst = perDirection.min()!, best = perDirection.max()!
        return Reading(sharpness: worst, isotropy: best > 0 ? worst / best : 1, edgeSamples: samples)
    }

}

extension CaptureSharpness.Reading {
    /// The single number compared between shots: worst-direction sharpness, pulled down further
    /// when the blur is directional. Motion blur is the commonest reason a shot is softer than its
    /// neighbours at the same focus, and the isotropy term is what separates it from a subject
    /// that simply has softer texture.
    public var value: Double { sharpness * isotropy.squareRoot() }
}

/// Turns raw sharpness readings into a verdict by comparing each shot with **the shots taken just
/// before it** — the way a photographer culls a burst.
///
/// No absolute threshold survives a change of subject. Measured 2026-11-10: a masked, metallic
/// subject (hard edges everywhere) and a client session of bare-skinned portraits (smooth shading,
/// few hard edges) differ by more in *raw* sharpness than a sharp frame and a motion-blurred one of
/// the same subject do. A threshold that caught the blurred frames of the first rejected a fifth of
/// the second, sharp frames included; the same check made relative — this frame against the median
/// of the previous 20 — caught 9 of 11 blurred frames of the first, rejected no sharp frame of it,
/// and marked under 9% of a contiguous run of the second, those mostly genuinely softer than the
/// frame before.
///
/// The score is "percent as sharp as your recent shots", capped at 100.
public enum SharpnessBaseline {
    /// What is known about one shot, in capture order.
    public enum Sample: Equatable, Sendable {
        /// Not measured yet — a baseline that includes it isn't final.
        case pending
        /// Measured, but the subject had no detail to judge (a silhouette, a black frame).
        case unmeasurable
        /// `value` is `Reading.value`; `isotropy` is kept to tell motion from missed focus.
        case value(Double, isotropy: Double)
    }

    /// Below this fraction of the recent shots' median isotropy, a shot that isn't sharp is called
    /// motion blur rather than missed focus. On the 2026-11-10 calibration shoot 10 of the 11
    /// smeared frames sat at 0.75–0.89 of their neighbours, and only one sharp frame below 0.90.
    public static let motionIsotropyRatio = 0.90

    /// How many earlier shots the baseline is drawn from. Long enough that a run of three or four
    /// blurred frames can't drag the median down to meet them; short enough to follow a change of
    /// set-up within a few minutes of shooting.
    public static let window = 20
    /// Fewer earlier readings than this and the baseline borrows the shots that follow, so the
    /// first frames of a project are judged against the project rather than against nothing. Until
    /// this many *other* readings exist the shot has no verdict at all (`awaitsMoreShots`).
    public static let minimumSamples = 4

    /// The 0–100 score of shot `i`, or nil while any shot its baseline depends on is unmeasured.
    public static func score(_ samples: [Sample], at i: Int) -> Int? {
        guard samples.indices.contains(i) else { return nil }
        let own: Double
        switch samples[i] {
        case .pending: return nil
        case .unmeasurable: return 0
        case .value(let v, _): own = v
        }
        guard case .ready(let baseline) = baseline(samples, at: i, \.value) else { return nil }
        guard baseline > 0 else { return 100 }
        let ratio = own / baseline
        guard ratio.isFinite else { return 0 }
        return min(max(Int((ratio * 100).rounded()), 0), 100)
    }

    /// Indices whose score can change when shot `i` is measured: itself, the `window` shots after
    /// it, and — near the start of a project — the early shots that borrow forwards.
    public static func dependents(of i: Int, count: Int) -> Range<Int> {
        let lower = i < window ? 0 : i
        return lower..<min(count, i + window + 1)
    }

    /// Whether shot `i`'s blur is directional compared with the shots around it. False while its
    /// baseline is incomplete, and for a shot with no reading.
    public static func isMotion(_ samples: [Sample], at i: Int) -> Bool {
        guard samples.indices.contains(i), case .value(_, let iso) = samples[i],
              case .ready(let baseline) = baseline(samples, at: i, \.isotropy), baseline > 0 else { return false }
        return iso / baseline < motionIsotropyRatio
    }

    /// Whether shot `i` is measured but has no verdict only because the project doesn't yet hold
    /// enough other shots to compare it with. Distinct from a baseline still being *measured*: that
    /// resolves in a moment, while this one waits for the photographer to take more pictures.
    public static func awaitsMoreShots(_ samples: [Sample], at i: Int) -> Bool {
        guard samples.indices.contains(i), case .value = samples[i] else { return false }
        if case .tooFew = baseline(samples, at: i, \.value) { return true }
        return false
    }

    struct Parts { let value: Double; let isotropy: Double }

    enum Baseline: Equatable {
        /// A shot the baseline depends on hasn't been measured yet.
        case pending
        /// Every shot is measured, but fewer than `minimumSamples` of them can be compared with.
        case tooFew
        case ready(Double)
    }

    static func baseline(_ samples: [Sample], at i: Int, _ field: KeyPath<Parts, Double>) -> Baseline {
        func part(_ s: Sample) -> Double? {
            if case .value(let v, let iso) = s { return Parts(value: v, isotropy: iso)[keyPath: field] }
            return nil
        }
        var values: [Double] = []
        for j in max(0, i - window)..<i {
            switch samples[j] {
            case .pending: return .pending
            case .unmeasurable: continue
            case .value: values.append(part(samples[j])!)
            }
        }
        // Early in a project: borrow the shots after this one until there are enough to call a
        // median, and give no verdict until there are. The shot itself is never part of its own
        // baseline — a lone first shot compared with itself scores 100% and reads Sharp, then
        // flips to Soft once real comparisons arrive, which looks like the filter changing its mind.
        var j = i + 1
        while values.count < minimumSamples, j < samples.count {
            switch samples[j] {
            case .pending: return .pending
            case .unmeasurable: break
            case .value: values.append(part(samples[j])!)
            }
            j += 1
        }
        guard values.count >= minimumSamples else { return .tooFew }
        values.sort()
        let mid = values.count / 2
        return .ready(values.count % 2 == 1 ? values[mid] : (values[mid - 1] + values[mid]) / 2)
    }
}

/// Where a Canon body actually focused, read from the capture's own MakerNote (`AFInfo2`, tag
/// 0x0026). The camera knows what it focused on; for a subject that isn't a person this is the
/// best available answer to "which part of the frame has to be sharp?".
///
/// Coordinates are the sensor's, **unrotated**, in pixels from the frame centre with Y pointing up
/// — Canon's convention. `normalisedRects(orientation:)` turns them into the displayed frame.
public struct CanonAFInfo: Equatable, Sendable {
    public struct Point: Equatable, Sendable {
        public let x: Int, y: Int, width: Int, height: Int
    }

    public let sensorWidth: Int
    public let sensorHeight: Int
    /// The points the camera reports as in focus; if it reports none, the selected points.
    public let points: [Point]

    /// Parses a CR2 (a TIFF) or a JPEG (TIFF inside its EXIF APP1 segment). Returns nil for
    /// anything without a Canon `AFInfo2` — other makes, edited files, or a body that writes none.
    public static func parse(_ data: Data) -> CanonAFInfo? {
        guard let tiff = tiffStart(in: data) else { return nil }
        return Reader(data: data, base: tiff)?.afInfo()
    }

    /// Each point as a rect in [0, 1] of the *displayed* (orientation-applied) frame, origin top-left.
    /// `orientation` is the EXIF value (1, 3, 6, 8; mirrored variants are treated as their rotation).
    public func normalisedRects(orientation: Int) -> [(x: Double, y: Double, w: Double, h: Double)] {
        points.map { p in
            var cx = (Double(sensorWidth) / 2 + Double(p.x)) / Double(sensorWidth)
            var cy = (Double(sensorHeight) / 2 - Double(p.y)) / Double(sensorHeight)
            var w = Double(p.width) / Double(sensorWidth), h = Double(p.height) / Double(sensorHeight)
            switch orientation {
            case 6, 5: (cx, cy) = (1 - cy, cx); (w, h) = (h, w)   // rotated 90° clockwise to display
            case 8, 7: (cx, cy) = (cy, 1 - cx); (w, h) = (h, w)   // rotated 90° anticlockwise
            case 3, 4: (cx, cy) = (1 - cx, 1 - cy)
            default: break
            }
            return (cx - w / 2, cy - h / 2, w, h)
        }
    }

    private static func tiffStart(in d: Data) -> Int? {
        guard d.count > 16 else { return nil }
        let b0 = d[d.startIndex], b1 = d[d.startIndex + 1]
        if (b0 == 0x49 && b1 == 0x49) || (b0 == 0x4D && b1 == 0x4D) { return 0 }
        guard b0 == 0xFF, b1 == 0xD8 else { return nil }
        // JPEG: walk the segments to APP1 "Exif\0\0".
        var o = 2
        while o + 4 <= d.count {
            guard d[d.startIndex + o] == 0xFF else { return nil }
            let marker = d[d.startIndex + o + 1]
            let length = Int(d[d.startIndex + o + 2]) << 8 | Int(d[d.startIndex + o + 3])
            if marker == 0xE1, o + 10 < d.count,
               d[(d.startIndex + o + 4)..<(d.startIndex + o + 10)].elementsEqual([0x45, 0x78, 0x69, 0x66, 0, 0]) {
                return o + 10
            }
            if marker == 0xDA { return nil }   // start of scan: no EXIF before the image data
            o += 2 + length
        }
        return nil
    }

    /// Minimal bounds-checked TIFF/IFD reader. Offsets inside a Canon MakerNote are relative to the
    /// enclosing TIFF header, as in every Canon body since the 20D.
    private struct Reader {
        let data: Data
        let base: Int
        let little: Bool

        init?(data: Data, base: Int) {
            self.data = data
            self.base = base
            guard base + 8 <= data.count else { return nil }
            little = data[data.startIndex + base] == 0x49
        }

        func u16(_ o: Int) -> Int? {
            let a = base + o
            guard o >= 0, a + 2 <= data.count else { return nil }
            let x = Int(data[data.startIndex + a]), y = Int(data[data.startIndex + a + 1])
            return little ? x | y << 8 : x << 8 | y
        }
        func u32(_ o: Int) -> Int? {
            guard let lo = u16(little ? o : o + 2), let hi = u16(little ? o + 2 : o) else { return nil }
            return lo | hi << 16
        }
        func entries(_ ifd: Int) -> [Int: (count: Int, value: Int)]? {
            guard let n = u16(ifd), n < 1000 else { return nil }
            var out: [Int: (Int, Int)] = [:]
            for i in 0..<n {
                let e = ifd + 2 + i * 12
                guard let tag = u16(e), let count = u32(e + 4), let value = u32(e + 8) else { return nil }
                out[tag] = (count, value)
            }
            return out
        }

        func afInfo() -> CanonAFInfo? {
            guard let ifd0 = u32(4), let root = entries(ifd0),
                  let exif = root[0x8769], let exifEntries = entries(exif.value),
                  let maker = exifEntries[0x927C], let makerEntries = entries(maker.value),
                  let af = makerEntries[0x0026], af.count > 8, af.count < 4096 else { return nil }
            let v: [Int] = (0..<af.count).compactMap { i in
                u16(af.value + 2 * i).map { $0 >= 0x8000 ? $0 - 0x10000 : $0 }
            }
            guard v.count == af.count else { return nil }
            let n = v[2]
            let words = (n + 15) / 16
            guard n > 0, v.count >= 8 + 4 * n + 2 * words else { return nil }
            let sensorW = v[4], sensorH = v[5]
            guard sensorW > 0, sensorH > 0 else { return nil }
            let widths = v[(8)..<(8 + n)], heights = v[(8 + n)..<(8 + 2 * n)]
            let xs = v[(8 + 2 * n)..<(8 + 3 * n)], ys = v[(8 + 3 * n)..<(8 + 4 * n)]
            let inFocusWords = Array(v[(8 + 4 * n)..<(8 + 4 * n + words)])
            let selectedWords = Array(v[(8 + 4 * n + words)..<(8 + 4 * n + 2 * words)])
            func set(_ w: [Int]) -> [Int] { (0..<n).filter { (w[$0 / 16] >> ($0 % 16)) & 1 == 1 } }
            var chosen = set(inFocusWords)
            if chosen.isEmpty { chosen = set(selectedWords) }
            // "Selected" in an automatic mode is every point on the sensor, which says nothing about
            // the subject — no better than measuring the whole frame.
            if chosen.count > n / 2 { return nil }
            let pts = chosen.map {
                Point(x: xs[xs.startIndex + $0], y: ys[ys.startIndex + $0],
                      width: widths[widths.startIndex + $0], height: heights[heights.startIndex + $0])
            }.filter { $0.width > 0 && $0.height > 0 }
            guard !pts.isEmpty else { return nil }
            return CanonAFInfo(sensorWidth: sensorW, sensorHeight: sensorH, points: pts)
        }
    }
}
