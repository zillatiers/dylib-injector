import Foundation
import UIKit
import Vision
import CoreGraphics
import CoreVideo

// Turns three photographs of a person into a body profile: height, shoulder
// width, chest depth, and the dominant clothing colour front and back.
//
// This replaces the old AR feature-point scan. Vision's person segmentation
// gives a mask of the actual body; a row scan of that mask gives the widths at
// shoulder, chest, waist and hip; the camera intrinsics plus the known distance
// to the subject turn pixels into metres. No depth sensor required.
struct BodyAnalysis {
    var profile: BodyProfile
    var face: UIImage?
    var note: String
}

enum PhotoBodyAnalyzer {

    // MARK: entry

    /// - Parameter metresPerPixel: physical size of one pixel of `front` at the
    ///   subject's distance. Pass nil when the distance is unknown; the body is
    ///   then scaled to a standard 1.70 m and the photograph's proportions are
    ///   kept. Only the height loses absolute accuracy in that case.
    static func analyze(front: UIImage,
                        back: UIImage?,
                        face: UIImage?,
                        metresPerPixel: Float?) -> BodyAnalysis {
        guard let frontCG = front.cgImage else {
            return BodyAnalysis(profile: .standard, face: face, note: "no front image")
        }

        // Work at a sane resolution: Vision is accurate well below camera size,
        // and the row scan runs in a fraction of the time.
        let downscaled = downscale(frontCG, maxSide: 900) ?? frontCG
        let mpp = metresPerPixel.map {
            $0 * Float(frontCG.height) / Float(max(1, downscaled.height))
        }

        let frontMask = personMask(downscaled)
        var note = ""

        var height: Float = 1.70
        var shoulder: Float = 0.46
        var chest: Float = 0.26

        if let frontMask, let m = rowMetrics(frontMask) {
            // The segmentation mask has its own resolution, smaller than the
            // photograph. Every mask measurement is converted into photo
            // pixels before it meets metresPerPixel — mixing the two spaces
            // silently shrinks the body by the mask/downscale ratio.
            let k = Float(downscaled.width) / Float(max(1, frontMask.width))
            let personPx = Float(m.height) * k
            let shoulderPx = Float(m.shoulder) * k
            let scale = mpp ?? (1.70 / max(1, personPx * 1.04))
            height = min(2.05, max(1.25, personPx * scale * 1.04))
            shoulder = min(0.70, max(0.30, shoulderPx * scale * 1.06))
            // One silhouette cannot measure depth. Chest depth tracks shoulder
            // width for a human torso; the game only needs a plausible shell.
            chest = min(0.42, max(0.16, shoulder * 0.55))
            note = mpp == nil ? "height standardised" : "measured"
        } else {
            note = "no person mask · standard body"
        }

        let frontColor = frontMask.flatMap { mask -> ClothingColor? in
            guard let m = rowMetrics(mask) else { return nil }
            let k = Float(downscaled.width) / Float(max(1, mask.width))
            return dominantColor(downscaled, rect: torsoRect(m, in: downscaled, scale: k))
        } ?? dominantColor(downscaled, rect: centredTorsoRect(in: downscaled))

        var backColor: ClothingColor?
        if let back, let backCG = back.cgImage {
            let backWork = downscale(backCG, maxSide: 900) ?? backCG
            if let backMask = personMask(backWork), let m = rowMetrics(backMask) {
                let k = Float(backWork.width) / Float(max(1, backMask.width))
                backColor = dominantColor(backWork, rect: torsoRect(m, in: backWork, scale: k))
            } else {
                backColor = dominantColor(backWork, rect: centredTorsoRect(in: backWork))
            }
        }

        let faceImage = detectFace(in: downscaled) ?? face

        let profile = BodyProfile(
            height: height,
            shoulderWidth: shoulder,
            chestDepth: chest,
            scanned: true,
            frontColor: frontColor,
            backColor: backColor
        )
        return BodyAnalysis(profile: profile, face: faceImage, note: note)
    }

    // MARK: quick setup

    // One torso frame, no Vision. The setup screen frames the torso inside the
    // outline before CAPTURE, so a fixed centre crop is the shirt. Same
    // downscale and same 4-cluster k-means as the photograph scan — only the
    // person mask is gone, because it was the part that could fail.
    static func torsoColor(in image: UIImage) -> ClothingColor? {
        guard let cg = image.cgImage else { return nil }
        let work = downscale(cg, maxSide: 900) ?? cg
        return dominantColor(work, rect: centredTorsoRect(in: work))
    }

    // MARK: person mask

    private struct MaskData {
        let width: Int
        let height: Int
        let rowMin: [Int]
        let rowMax: [Int]
    }

    private struct MaskMetrics {
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int
        /// Widest row in the shoulder band, in pixels.
        let shoulder: Int

        var height: Int { maxY - minY + 1 }
        var width: Int { maxX - minX + 1 }
    }

    private static func personMask(_ cg: CGImage) -> MaskData? {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8

        do {
            try VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
                .perform([request])
        } catch {
            Diag.log("person mask failed \(error.localizedDescription)")
            return nil
        }
        guard let pb = request.results?.first?.pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb), w > 8, h > 8 else { return nil }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var rowMin = [Int](repeating: w, count: h)
        var rowMax = [Int](repeating: -1, count: h)

        for y in 0..<h {
            let row = ptr.advanced(by: y * stride)
            var lo = -1
            var hi = -1
            for x in 0..<w where row[x] > 127 {
                if lo < 0 { lo = x }
                hi = x
            }
            if lo >= 0 {
                rowMin[y] = lo
                rowMax[y] = hi
            }
        }
        return MaskData(width: w, height: h, rowMin: rowMin, rowMax: rowMax)
    }

    private static func rowMetrics(_ mask: MaskData) -> MaskMetrics? {
        var minX = mask.width
        var maxX = -1
        var minY = mask.height
        var maxY = -1

        for y in 0..<mask.height where mask.rowMax[y] >= mask.rowMin[y] {
            minX = min(minX, mask.rowMin[y])
            maxX = max(maxX, mask.rowMax[y])
            minY = min(minY, y)
            maxY = max(maxY, y)
        }
        guard maxX > minX, maxY > minY else { return nil }

        let span = Float(maxY - minY + 1)
        // Shoulders sit roughly 14–21% down from the top of a standing person.
        let bandStart = minY + Int(span * 0.13)
        let bandEnd = minY + Int(span * 0.22)
        var shoulder = 0
        for y in bandStart...max(bandStart, min(bandEnd, maxY)) {
            let w = mask.rowMax[y] - mask.rowMin[y]
            shoulder = max(shoulder, w)
        }
        if shoulder <= 0 {
            for y in minY...maxY {
                shoulder = max(shoulder, mask.rowMax[y] - mask.rowMin[y])
            }
        }
        return MaskMetrics(minX: minX, maxX: maxX, minY: minY, maxY: maxY, shoulder: shoulder)
    }

    // MARK: crops

    // Mask geometry in mask pixels → a rect in photograph pixels. `scale` is
    // photo width over mask width; without it the torso crop lands in the
    // upper-left third of the photograph and reads the wall's colour.
    private static func torsoRect(_ m: MaskMetrics, in cg: CGImage, scale: Float) -> CGRect {
        let k = CGFloat(max(0.0001, scale))
        let h = CGFloat(m.height) * k
        let w = CGFloat(m.width) * k
        let inset = w * 0.18
        let rect = CGRect(
            x: CGFloat(m.minX) * k + inset,
            y: CGFloat(m.minY) * k + h * 0.24,
            width: max(8, w - inset * 2),
            height: max(8, h * 0.34)
        )
        return rect.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
    }

    private static func centredTorsoRect(in cg: CGImage) -> CGRect {
        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        return CGRect(x: w * 0.34, y: h * 0.20, width: w * 0.32, height: h * 0.38)
    }

    // MARK: colour

    // k-means over a 40 x 40 crop of the torso. Four clusters is enough for
    // "shirt + skin/arms edges + shadow + highlight"; the largest cluster is
    // the clothing.
    private static func dominantColor(_ cg: CGImage, rect: CGRect) -> ClothingColor? {
        let bounded = rect.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height)).integral
        guard bounded.width >= 4, bounded.height >= 4, let crop = cg.cropping(to: bounded) else { return nil }

        let n = 40
        let bytes = n * n * 4
        let raw = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 4)
        defer { raw.deallocate() }
        memset(raw, 0, bytes)

        guard let ctx = CGContext(
            data: raw,
            width: n,
            height: n,
            bitsPerComponent: 8,
            bytesPerRow: n * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: n, height: n))

        let px = raw.assumingMemoryBound(to: UInt8.self)
        var samples: [(Float, Float, Float)] = []
        samples.reserveCapacity(n * n)
        for i in 0..<(n * n) {
            let o = i * 4
            samples.append((
                Float(px[o]) / 255,
                Float(px[o + 1]) / 255,
                Float(px[o + 2]) / 255
            ))
        }
        guard !samples.isEmpty else { return nil }

        let k = 4
        var centers: [(Float, Float, Float)] = [
            (0.10, 0.10, 0.10),
            (0.90, 0.88, 0.84),
            (0.75, 0.20, 0.18),
            (0.20, 0.35, 0.75),
        ]
        var counts = [Int](repeating: 0, count: k)
        var sums = [(Float, Float, Float)](repeating: (0, 0, 0), count: k)

        for _ in 0..<9 {
            counts = [Int](repeating: 0, count: k)
            sums = [(Float, Float, Float)](repeating: (0, 0, 0), count: k)
            for s in samples {
                var best = 0
                var bestD = Float.greatestFiniteMagnitude
                for c in 0..<k {
                    let d = distanceSquared(s, centers[c])
                    if d < bestD { bestD = d; best = c }
                }
                counts[best] += 1
                sums[best].0 += s.0
                sums[best].1 += s.1
                sums[best].2 += s.2
            }
            for c in 0..<k where counts[c] > 0 {
                let n = Float(counts[c])
                centers[c] = (sums[c].0 / n, sums[c].1 / n, sums[c].2 / n)
            }
        }

        guard let winner = counts.indices.max(by: { counts[$0] < counts[$1] }),
              counts[winner] > samples.count / 8 else { return nil }
        let c = centers[winner]
        let r = UInt8(min(255, max(0, (c.0 * 255).rounded())))
        let g = UInt8(min(255, max(0, (c.1 * 255).rounded())))
        let b = UInt8(min(255, max(0, (c.2 * 255).rounded())))
        let hex = String(format: "#%02X%02X%02X", r, g, b)
        return ClothingColor(hex: hex, name: colorName(c.0, c.1, c.2))
    }

    private static func distanceSquared(_ a: (Float, Float, Float), _ b: (Float, Float, Float)) -> Float {
        let dr = a.0 - b.0
        let dg = a.1 - b.1
        let db = a.2 - b.2
        return dr * dr + dg * dg + db * db
    }

    private static func colorName(_ r: Float, _ g: Float, _ b: Float) -> String {
        let maxc = max(r, max(g, b))
        let minc = min(r, min(g, b))
        let v = maxc
        let s = maxc > 0 ? (maxc - minc) / maxc : 0
        if v < 0.16 { return "black" }
        if s < 0.12 { return v > 0.82 ? "white" : (v > 0.45 ? "grey" : "charcoal") }

        let d = maxc - minc
        var h: Float = 0
        if d > 0.0001 {
            if maxc == r { h = (g - b) / d }
            else if maxc == g { h = 2 + (b - r) / d }
            else { h = 4 + (r - g) / d }
            h *= 60
            if h < 0 { h += 360 }
        }
        switch h {
        case ..<15, 345...: return v < 0.45 ? "maroon" : "red"
        case ..<40: return v < 0.55 ? "brown" : "orange"
        case ..<68: return "yellow"
        case ..<95: return "lime"
        case ..<150: return "green"
        case ..<190: return "teal"
        case ..<250: return (s < 0.3 && v < 0.5) ? "navy" : "blue"
        case ..<290: return "purple"
        default: return "pink"
        }
    }

    // MARK: face

    private static func detectFace(in cg: CGImage) -> UIImage? {
        let request = VNDetectFaceRectanglesRequest()
        do {
            try VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
                .perform([request])
        } catch {
            return nil
        }
        guard let face = request.results?.max(by: { $0.confidence < $1.confidence }) else { return nil }

        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        let bb = face.boundingBox
        // Vision's box is normalised with a bottom-left origin.
        var rect = CGRect(
            x: bb.minX * w,
            y: (1 - bb.maxY) * h,
            width: bb.width * w,
            height: bb.height * h
        )
        let padX = rect.width * 0.55
        let padY = rect.height * 0.55
        rect = rect.insetBy(dx: -padX, dy: -padY)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
            .integral
        guard rect.width > 16, rect.height > 16, let cropped = cg.cropping(to: rect) else { return nil }
        return UIImage(cgImage: cropped)
    }

    // MARK: helpers

    private static func downscale(_ cg: CGImage, maxSide: CGFloat) -> CGImage? {
        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        let factor = min(1, maxSide / max(w, h))
        guard factor < 1 else { return cg }
        let nw = max(1, Int(w * factor))
        let nh = max(1, Int(h * factor))
        guard let ctx = CGContext(
            data: nil,
            width: nw,
            height: nh,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return ctx.makeImage()
    }
}
