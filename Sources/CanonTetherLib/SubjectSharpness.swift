import CanonTetherCore
import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Finds a capture's subject and judges its sharpness at full resolution (`CaptureSharpness`).
///
/// "Is this shot sharp?" only means something about the part of the frame that matters. Measuring
/// the sharpest region *anywhere* — the old approach — lets a static chain or a floor texture vouch
/// for a face that moved. So the region is chosen, in order of how much it knows about intent:
///
/// 1. **The head**, from Vision's body-pose detector. On a portrait the head is what a photographer
///    culls on. Pose works where face detection doesn't: it found the head on 85 of 92 frames of a
///    masked, low-key shoot where face detection found almost none.
/// 2. **The camera's in-focus AF points** (`CanonAFInfo`), for anything that isn't a person — the
///    body knows what it focused on.
/// 3. **The whole frame**, downsampled, when neither is available.
///
/// A region with too little detail to judge (a silhouette's black head) falls through to the next.
enum SubjectSharpness {
    /// Longest side of the full-resolution crop that is measured. Bounds the cost on a close-up
    /// where the head fills the frame. Not smaller: at 1024 a tight portrait's crop kept only the
    /// nose and mouth and cut the eyes off, which are what focus is judged on.
    static let maxCrop = 2048
    /// Long edge of the copy Vision looks at. Pose needs the figure, not the pores: measured on 30
    /// real frames, 480 px found the same heads as 1024 (29/30, centres within 1% of a head width)
    /// in 85 ms instead of 148.
    static let detectionSize = 480
    /// The head box is this many times the ear-to-ear span: forehead to chin with a margin.
    static let headScale = 1.6
    /// AF points are small; the union is widened by this so it covers the surface they sit on.
    static let afExpand = 2.0
    /// Fallback long edge for a whole-frame read.
    static let wholeFrameSize = 2048

    enum Region: String { case head, autofocus = "AF points", frame = "whole frame" }

    struct Measurement {
        /// Nil when nothing in the frame had enough detail to judge (a silhouette, a black frame).
        let reading: CaptureSharpness.Reading?
        let region: Region?
    }

    /// Nil only when the file can't be decoded at all.
    static func measure(_ url: URL) -> Measurement? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let pw = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let ph = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        // For a CR2 this decodes the embedded full-size JPEG, not the RAW — cheap, and the same
        // pixels the photographer sees.
        guard let full = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(pw, ph, 1),
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as CFDictionary) else { return nil }

        for region in [Region.head, .autofocus] {
            let rect: CGRect?
            switch region {
            case .head: rect = headRect(in: full)
            case .autofocus: rect = afRect(url: url, orientation: orientation, in: full)
            case .frame: rect = nil
            }
            guard let rect, let plane = luma(full, crop: rect, maxSide: nil),
                  let reading = CaptureSharpness.measure(plane) else { continue }
            return Measurement(reading: reading, region: region)
        }
        let whole = CGRect(x: 0, y: 0, width: full.width, height: full.height)
        if let plane = luma(full, crop: whole, maxSide: wholeFrameSize),
           let reading = CaptureSharpness.measure(plane) {
            return Measurement(reading: reading, region: .frame)
        }
        return Measurement(reading: nil, region: nil)
    }

    // MARK: - Regions (pixel rects in the displayed, full-resolution image)

    static func headRect(in image: CGImage) -> CGRect? {
        guard let small = scaled(image, longEdge: detectionSize) else { return nil }
        let request = VNDetectHumanBodyPoseRequest()
        try? VNImageRequestHandler(cgImage: small).perform([request])
        // Several people: the largest head is the subject.
        var best: CGRect?
        for body in request.results ?? [] {
            guard let pts = try? body.recognizedPoints(.all) else { continue }
            func point(_ j: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
                guard let p = pts[j], p.confidence > 0.1 else { return nil }
                // Vision's origin is bottom-left.
                return CGPoint(x: p.location.x * Double(image.width), y: (1 - p.location.y) * Double(image.height))
            }
            let head = [point(.nose), point(.leftEye), point(.rightEye), point(.leftEar), point(.rightEar)].compactMap { $0 }
            guard !head.isEmpty else { continue }
            let cx = head.map(\.x).reduce(0, +) / Double(head.count)
            let cy = head.map(\.y).reduce(0, +) / Double(head.count)
            var span = 0.0
            if let l = point(.leftEar), let r = point(.rightEar) { span = hypot(l.x - r.x, l.y - r.y) }
            if span < 1, let l = point(.leftEye), let r = point(.rightEye) { span = hypot(l.x - r.x, l.y - r.y) * 2.5 }
            if span < 1, let n = point(.neck) { span = hypot(n.x - cx, n.y - cy) * 1.5 }
            let side = max(span * headScale, 256)
            let rect = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side)
            if best == nil || rect.width > best!.width { best = rect }
        }
        return best.map(clampedCrop(image))
    }

    static func afRect(url: URL, orientation: Int, in image: CGImage) -> CGRect? {
        // The MakerNote sits in the first few tens of KB; mapped, so this reads only those pages.
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped),
              let af = CanonAFInfo.parse(data) else { return nil }
        let rects = af.normalisedRects(orientation: orientation)
        guard !rects.isEmpty else { return nil }
        let W = Double(image.width), H = Double(image.height)
        var union = CGRect.null
        for r in rects {
            let w = r.w * W, h = r.h * H
            let cx = (r.x + r.w / 2) * W, cy = (r.y + r.h / 2) * H
            union = union.union(CGRect(x: cx - w * afExpand / 2, y: cy - h * afExpand / 2,
                                       width: w * afExpand, height: h * afExpand))
        }
        return clampedCrop(image)(union)
    }

    /// Clips to the image and, past `maxCrop`, keeps the centre — measured at full resolution
    /// rather than downsampled, since the downsample is what would hide a few pixels of smear.
    static func clampedCrop(_ image: CGImage) -> (CGRect) -> CGRect {
        { rect in
            var r = rect.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            if r.width > Double(maxCrop) { r = r.insetBy(dx: (r.width - Double(maxCrop)) / 2, dy: 0) }
            if r.height > Double(maxCrop) { r = r.insetBy(dx: 0, dy: (r.height - Double(maxCrop)) / 2) }
            return r.integral
        }
    }

    // MARK: - Pixels

    /// The crop as 8-bit grey → [0, 1]. 8-bit device grey is deliberate: it is what the thresholds
    /// were calibrated on, and the measure is a ratio, so gamma and colour space cancel.
    static func luma(_ image: CGImage, crop: CGRect, maxSide: Int?) -> LumaPlane? {
        guard !crop.isNull, crop.width >= 32, crop.height >= 32, let cropped = image.cropping(to: crop) else { return nil }
        var w = cropped.width, h = cropped.height
        if let maxSide, max(w, h) > maxSide {
            let s = Double(maxSide) / Double(max(w, h))
            w = max(1, Int(Double(w) * s)); h = max(1, Int(Double(h) * s))
        }
        var bytes = [UInt8](repeating: 0, count: w * h)
        let drawn: Bool = bytes.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        return LumaPlane(width: w, height: h, values: bytes.map { Float($0) / 255 })
    }

    static func scaled(_ image: CGImage, longEdge: Int) -> CGImage? {
        let s = min(1, Double(longEdge) / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * s)), h = max(1, Int(Double(image.height) * s))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
