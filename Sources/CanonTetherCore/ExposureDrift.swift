import Foundation

/// How much brighter or darker a shot came out than the photographer's own recent shots — the
/// relative half of exposure advice.
///
/// An absolute "is this exposed right?" can't be answered from pixels: a low-key portrait and an
/// underexposed one have the same histogram shape, and on a real 226-frame low-key shoot a
/// median-based meter called 220 correct frames "4–6 stops under". What *can* be answered is whether
/// the light changed: the photographer chose a look, and a shot that comes out a stop away from it
/// with the dials untouched means the light (or where the subject stands in it) moved.
///
/// **This is a notice, never a reason to act alone.** A strobe misfire, a cloud and a light moved
/// on purpose all look the same here; only the photographer knows which it was, so the assistant
/// never applies a drift correction automatically.
///
/// **The photographer's dials define the baseline.** A shot taken after they changed a setting
/// themselves starts a new segment, so the advice never argues with a deliberate change. Changes the
/// assistant made don't reset it — those were made to hold the look, and the shots after them
/// should come back to it.
public enum ExposureDrift {
    public struct Sample: Equatable, Sendable {
        /// log2 of the frame's bright-tone level (linear light). Nil when unmeasurable (clipped).
        public let key: Double?
        /// True when the photographer changed exposure themselves since the previous shot.
        public let reset: Bool
        public init(key: Double?, reset: Bool) {
            self.key = key
            self.reset = reset
        }
    }

    /// The look is the median of the shots just before this one. *Rolling*, not anchored to the
    /// first shots after a reset: on a real shoot the photographer brightened the lights with the
    /// dials untouched, and an anchored baseline called the next 45 frames "a stop too bright".
    /// A light moved on purpose and a light that drifted read identically, so a new level has to
    /// become the norm after a few frames rather than be argued with indefinitely.
    static let window = 5
    /// Fewer measured shots than this in the current segment and there is nothing to compare with.
    static let minimumHistory = 2

    /// Stops brighter (+) or darker (−) than the look, or nil without enough history.
    public static func drift(_ samples: [Sample], at i: Int) -> Double? {
        guard samples.indices.contains(i), let key = samples[i].key, !samples[i].reset else { return nil }
        var start = i
        while start > 0 && !samples[start].reset { start -= 1 }
        // `start` is the first shot of the segment, whether it was a reset or the session's first.
        let history = samples[start..<i].compactMap(\.key)
        guard history.count >= minimumHistory else { return nil }
        let anchor = Array(history.suffix(window)).sorted()
        return key - anchor[anchor.count / 2]
    }

    /// Bright-tone level in stops from a luma histogram already in linear light: the 95th
    /// percentile, which on a low-key set lands on the lit subject rather than the backdrop, and on
    /// a bright set still sits below clipping. Nil if that percentile is itself clipped — then the
    /// frame can't say how bright it really was.
    public static func key(percentile95 encoded: Double) -> Double? {
        guard encoded > 0.004, encoded < 0.97 else { return nil }
        let linear = encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
        return log2(linear)
    }
}
