import Foundation
import Vision
import CoreImage
import CoreVideo
import UIKit
import ImageIO

// Camera person re-identification, Phase E.
//
// The frame is searched in three zoom levels centred on the crosshair, smallest
// useful region last. A tight ROI is what makes a distant person large enough
// for Vision; the old whole-frame downscale is why range died at a few metres.
//
// What leaves this file is one Reading: whether a person instance contains the
// aim pixel, whether that instance passed the whole-person gate, the isolated
// crop, the three distance components against every enrolled player, and the
// measured threshold verdict. Nothing here returns "the closest player" as a
// hit. A gate that cannot be met says so.
enum PersonReID {
    // MARK: constants

    static let padFraction: CGFloat = 0.08
    static let torsoTop: CGFloat = 0.15
    static let torsoBottom: CGFloat = 0.55
    static let torsoInset: CGFloat = 0.15
    static let aimToleranceFraction: CGFloat = 0.04
    static let minAspect: CGFloat = 1.2
    static let maxAspect: CGFloat = 5.0
    static let poseConfidence: Float = 0.3
    static let rectangleIoU: CGFloat = 0.5
    static let minLongSide: CGFloat = 512
    static let pipelineVersion = 4

    static var minPersonPixels: CGFloat {
        get {
            let value = UserDefaults.standard.double(forKey: "reid.minPersonPx")
            return value > 10 ? CGFloat(value) : 80
        }
        set {
            UserDefaults.standard.set(Double(newValue), forKey: "reid.minPersonPx")
        }
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    static var featurePrintRevision: Int { VNGenerateImageFeaturePrintRequest.currentRevision }

    // MARK: - orientation and aim

    // ARKit's buffer is landscape-native. The window scene knows which
    // landscape side the interface is on. UIKit swaps the two landscape enums,
    // and landscapeLeft is the buffer-upright side, so UI.landscapeRight maps
    // to .up. Portrait is kept for completeness, not used by this app.
    static func visionOrientation(for interface: UIInterfaceOrientation) -> CGImagePropertyOrientation {
        switch interface {
        case .landscapeLeft:
            return .down
        case .portraitUpsideDown:
            return .left
        case .landscapeRight:
            return .up
        default:
            return .right
        }
    }

    // The one crosshair -> image pixel mapping. The camera feed is drawn
    // aspect-fill, so the visible image is larger than the view and centred;
    // this inverts that scale and offset. The result lives in the rectified
    // (upright) image, which is the only coordinate space the rest of this
    // file uses.
    static func aimPixel(
        viewSize: CGSize,
        imageSize: CGSize,
        viewPoint: CGPoint
    ) -> CGPoint {
        guard viewSize.width > 1, viewSize.height > 1,
              imageSize.width > 1, imageSize.height > 1 else {
            return CGPoint(x: imageSize.width * 0.5, y: imageSize.height * 0.5)
        }
        let scale = max(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let drawn = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let offset = CGPoint(
            x: (viewSize.width - drawn.width) * 0.5,
            y: (viewSize.height - drawn.height) * 0.5
        )
        let x = (viewPoint.x - offset.x) / scale
        let y = (viewPoint.y - offset.y) / scale
        return CGPoint(
            x: max(0, min(imageSize.width - 1, x)),
            y: max(0, min(imageSize.height - 1, y))
        )
    }

    // MARK: - upright image

    static func uprightImage(
        _ pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation
    ) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        guard let upright = context.createCGImage(ci, from: ci.extent) else {
            Diag.log("reid upright failed")
            return nil
        }
        return upright
    }

    // A circular magnified cut of the aim point for the AIM scope. The HUD
    // draws the ring and the lock name; this is just the glass.
    static func scopeImage(_ image: CGImage, aim: CGPoint) -> UIImage? {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let side = min(width, height) * 0.16
        guard side > 8 else { return nil }
        let rect = CGRect(x: aim.x - side * 0.5, y: aim.y - side * 0.5, width: side, height: side)
            .integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard rect.width > 8, rect.height > 8, let crop = image.cropping(to: rect) else { return nil }

        let out = 360
        guard let ctx = CGContext(
            data: nil,
            width: out,
            height: out,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.addEllipse(in: CGRect(x: 0, y: 0, width: out, height: out))
        ctx.clip()
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: out, height: out))
        guard let cg = ctx.makeImage() else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - reading

    struct Row: Identifiable {
        let id: String
        let whole: Float
        let torso: Float
        let colour: Float
        let norm: Float
        let passes: Bool
    }

    struct Reading {
        let accepted: Bool
        let reason: String          // ok | small | aspect | pose | no person | between | not player | low res | unsure
        let bucket: ReIDBucket
        let pixelHeight: CGFloat    // gate pixels (processed ROI)
        let framePixelHeight: CGFloat
        let instanceID: String
        let aimInside: Bool
        let people: Int
        let ms: Double
        let rows: [Row]
        let best: Row?
        let margin: Float
        let confidence: Float
        let instanceBox: CGRect     // upright image pixels
        let imageSize: CGSize
        let fy: Float
        let isolated: CGImage?
        let torso: CGImage?
    }

    // MARK: - read (live camera)

    static func read(
        upright image: CGImage,
        aim: CGPoint,
        enrolled: [Enrolled],
        calibration: ReIDCalibration,
        minPixels: CGFloat = PersonReID.minPersonPixels,
        fy: Float = 0,
        embedder: PersonEmbedder = FeaturePrintEmbedder()
    ) -> Reading {
        let started = CACurrentMediaTime()
        let imageSize = CGSize(width: image.width, height: image.height)
        let widths: [CGFloat] = [0.40, 0.20, 0.10]

        var lastReason = "no person"
        var people = 0
        var between = false
        var lastBox = CGRect.zero
        var lastID = ""
        var lastFramePx: CGFloat = 0
        var lastBucket = ReIDBucket.of(minPixels)

        for (roiIndex, fraction) in widths.enumerated() {
            let side = min(imageSize.width * fraction, min(imageSize.width, imageSize.height))
            guard side > 24 else { continue }
            let roi = roiRect(centre: aim, side: side, in: imageSize)
            guard let roiImage = image.cropping(to: roi) else { continue }
            let scaled = upscale(roiImage, minLongSide: minLongSide)
            guard let layer = instances(in: scaled) else { continue }

            people = max(people, layer.instances.count)
            if layer.ambiguous {
                return failure(
                    reason: "unsure", bucket: lastBucket, px: lastFramePx, framePx: lastFramePx,
                    instanceID: lastID, aimInside: false, people: people, box: lastBox,
                    imageSize: imageSize, fy: fy, started: started
                )
            }
            guard !layer.instances.isEmpty else { continue }

            let sx = CGFloat(scaled.width) / CGFloat(layer.width)
            let sy = CGFloat(scaled.height) / CGFloat(layer.height)
            let aimRoi = CGPoint(x: aim.x - roi.minX, y: aim.y - roi.minY)
            let aimScaled = CGPoint(
                x: aimRoi.x * CGFloat(scaled.width) / roi.width,
                y: aimRoi.y * CGFloat(scaled.height) / roi.height
            )
            let aimMask = CGPoint(
                x: aimScaled.x / max(0.0001, sx),
                y: aimScaled.y / max(0.0001, sy)
            )

            var hits: [(Instance, CGFloat)] = []
            for instance in layer.instances {
                let tolerance = max(1, instance.box.height * aimToleranceFraction)
                if let distance = nearestDistance(layer, label: instance.label, point: aimMask, maxRadius: tolerance) {
                    hits.append((instance, distance))
                }
            }

            if hits.isEmpty {
                var near = 0
                for instance in layer.instances {
                    let tolerance = instance.box.height * aimToleranceFraction * 2
                    if nearestDistance(layer, label: instance.label, point: aimMask, maxRadius: tolerance) != nil {
                        near += 1
                    }
                }
                if near >= 2 { between = true }
                continue
            }

            hits.sort { $0.1 < $1.1 }
            if hits.count >= 2 {
                // Two instances within the tolerance of the same pixel cannot
                // be told apart by geometry. Refuse rather than pick a side.
                return failure(
                    reason: "unsure", bucket: lastBucket, px: lastFramePx, framePx: lastFramePx,
                    instanceID: lastID, aimInside: false, people: people, box: lastBox,
                    imageSize: imageSize, fy: fy, started: started
                )
            }

            let chosen = hits[0].0
            let boxScaled = CGRect(
                x: CGFloat(chosen.box.minX) * sx,
                y: CGFloat(chosen.box.minY) * sy,
                width: CGFloat(chosen.box.width) * sx,
                height: CGFloat(chosen.box.height) * sy
            )
            let k = roi.width / CGFloat(scaled.width)
            let boxImage = CGRect(
                x: roi.minX + boxScaled.minX * k,
                y: roi.minY + boxScaled.minY * k,
                width: boxScaled.width * k,
                height: boxScaled.height * k
            )

            lastBox = boxImage
            lastID = "\(roiIndex)-\(chosen.label)"
            lastFramePx = boxImage.height
            lastBucket = ReIDBucket.of(boxScaled.height)

            let gate = gateCheck(
                image: scaled,
                layer: layer,
                label: chosen.label,
                box: boxScaled,
                imageBox: boxImage,
                imageSize: imageSize,
                minPixels: minPixels
            )
            if !gate.ok {
                lastReason = gate.reason
                // A small box is the range problem. A tighter ROI upscales the
                // same person and may clear the gate; anything else is final.
                if gate.reason == "small" { continue }
                return failure(
                    reason: gate.reason, bucket: lastBucket, px: boxScaled.height,
                    framePx: boxImage.height, instanceID: lastID, aimInside: true,
                    people: people, box: boxImage, imageSize: imageSize, fy: fy,
                    started: started
                )
            }

            guard let isolated = isolatedImage(scaled, layer: layer, label: chosen.label, box: boxScaled),
                  let torso = torsoCrop(isolated),
                  let wholeEmbedding = embedder.embed(isolated),
                  let torsoEmbedding = embedder.embed(torso) else {
                return failure(
                    reason: "pose", bucket: lastBucket, px: boxScaled.height,
                    framePx: boxImage.height, instanceID: lastID, aimInside: true,
                    people: people, box: boxImage, imageSize: imageSize, fy: fy,
                    started: started
                )
            }

            let colour = clothingHistogram(torso)
            let thresholds = calibration.thresholds(for: lastBucket)
            let rows = matchRows(
                whole: wholeEmbedding,
                torso: torsoEmbedding,
                colour: colour,
                enrolled: enrolled,
                thresholds: thresholds,
                embedder: embedder
            )
            let passing = rows.filter { $0.passes }
            let best = passing.first ?? rows.first
            let second = passing.count > 1 ? passing[1] : nil
            let margin = calibration.marginValue

            var accepted = false
            var reason = "not player"
            if thresholds == nil {
                reason = "low res"
            } else if let best, best.passes,
                      second == nil || (second!.norm - best.norm) >= margin {
                accepted = true
                reason = "ok"
            } else if best != nil {
                reason = "unsure"
            }

            let confidence: Float
            if accepted, let best {
                confidence = max(0.05, min(1, 1 - best.norm * 0.5))
            } else {
                confidence = 0
            }

            let ms = (CACurrentMediaTime() - started) * 1000
            return Reading(
                accepted: accepted,
                reason: reason,
                bucket: lastBucket,
                pixelHeight: boxScaled.height,
                framePixelHeight: boxImage.height,
                instanceID: lastID,
                aimInside: true,
                people: people,
                ms: ms,
                rows: rows,
                best: best,
                margin: margin,
                confidence: confidence,
                instanceBox: boxImage,
                imageSize: imageSize,
                fy: fy,
                isolated: isolated,
                torso: torso
            )
        }

        return failure(
            reason: between ? "between" : lastReason,
            bucket: lastBucket,
            px: lastFramePx,
            framePx: lastFramePx,
            instanceID: lastID,
            aimInside: false,
            people: people,
            box: lastBox,
            imageSize: imageSize,
            fy: fy,
            started: started
        )
    }

    private static func failure(
        reason: String,
        bucket: ReIDBucket,
        px: CGFloat,
        framePx: CGFloat,
        instanceID: String,
        aimInside: Bool,
        people: Int,
        box: CGRect,
        imageSize: CGSize,
        fy: Float,
        started: CFTimeInterval
    ) -> Reading {
        Reading(
            accepted: false,
            reason: reason,
            bucket: bucket,
            pixelHeight: px,
            framePixelHeight: framePx,
            instanceID: instanceID,
            aimInside: aimInside,
            people: people,
            ms: (CACurrentMediaTime() - started) * 1000,
            rows: [],
            best: nil,
            margin: ReIDCalibrationStore.shared.current.marginValue,
            confidence: 0,
            instanceBox: box,
            imageSize: imageSize,
            fy: fy,
            isolated: nil,
            torso: nil
        )
    }

    // MARK: - ROI

    private static func roiRect(centre: CGPoint, side: CGFloat, in size: CGSize) -> CGRect {
        let width = min(side, size.width)
        let height = min(side, size.height)
        let x = min(max(centre.x - width * 0.5, 0), max(0, size.width - width))
        let y = min(max(centre.y - height * 0.5, 0), max(0, size.height - height))
        return CGRect(x: x, y: y, width: width, height: height).integral
    }

    // Lanczos, not a plain resize: the ROI is evidence for both segmentation
    // and the embedding, and bilinear mush costs range.
    private static func upscale(_ image: CGImage, minLongSide side: CGFloat) -> CGImage {
        let long = CGFloat(max(image.width, image.height))
        guard long < side else { return image }
        let scale = side / max(1, long)
        let ci = CIImage(cgImage: image)
        guard let filter = CIFilter(name: "CILanczosScaleTransform") else { return image }
        filter.setValue(ci, forKey: kCIInputImageKey)
        filter.setValue(scale, forKey: kCIInputScaleKey)
        filter.setValue(1.0, forKey: kCIInputAspectRatioKey)
        guard let out = filter.outputImage,
              let cg = context.createCGImage(out, from: out.extent) else { return image }
        return cg
    }

    // MARK: - person instances

    private struct Instance {
        let label: UInt8
        let box: CGRect      // mask pixels, origin top-left
        let count: Int
    }

    private struct InstanceLayer {
        let width: Int
        let height: Int
        let labels: [UInt8]
        let instances: [Instance]
        let ambiguous: Bool
    }

    private static func instances(in image: CGImage) -> InstanceLayer? {
        if #available(iOS 17.0, *) {
            let request = VNGeneratePersonInstanceMaskRequest()
            do {
                try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
                    .perform([request])
            } catch {
                Diag.log("reid instance fail \(error.localizedDescription)")
                return fallbackInstances(in: image)
            }
            guard let observation = request.results?.first else {
                return fallbackInstances(in: image)
            }
            let buffer = observation.instanceMask
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            guard let base = CVPixelBufferGetBaseAddress(buffer), width > 8, height > 8 else {
                return nil
            }
            let pointer = base.assumingMemoryBound(to: UInt8.self)
            var labels = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                let row = pointer.advanced(by: y * stride)
                for x in 0..<width {
                    labels[y * width + x] = row[x]
                }
            }
            return layer(from: labels, width: width, height: height, ambiguous: false)
        } else {
            return fallbackInstances(in: image)
        }
    }

    // iOS 16: segmentation gives blobs, human rectangles give people. A
    // rectangle selects the blob it overlaps most; two rectangles on one blob
    // means the people could not be split, and the caller refuses.
    private static func fallbackInstances(in image: CGImage) -> InstanceLayer? {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let human = VNDetectHumanRectanglesRequest()
        human.upperBodyOnly = false
        do {
            try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
                .perform([request, human])
        } catch {
            Diag.log("reid fallback fail \(error.localizedDescription)")
            return nil
        }
        guard let maskBuffer = request.results?.first?.pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(maskBuffer, .readOnly)
        let width = CVPixelBufferGetWidth(maskBuffer)
        let height = CVPixelBufferGetHeight(maskBuffer)
        let stride = CVPixelBufferGetBytesPerRow(maskBuffer)
        guard let base = CVPixelBufferGetBaseAddress(maskBuffer), width > 8, height > 8 else {
            CVPixelBufferUnlockBaseAddress(maskBuffer, .readOnly)
            return nil
        }
        let pointer = base.assumingMemoryBound(to: UInt8.self)
        var foreground = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            let row = pointer.advanced(by: y * stride)
            for x in 0..<width where row[x] > 127 {
                foreground[y * width + x] = true
            }
        }
        CVPixelBufferUnlockBaseAddress(maskBuffer, .readOnly)

        let components = connectedComponents(foreground, width: width, height: height)
        guard !components.instances.isEmpty else { return nil }

        let rectangles = (human.results ?? []).filter { $0.confidence > 0.3 }
        guard !rectangles.isEmpty else {
            return layer(from: components.labels, width: width, height: height, ambiguous: false)
        }

        var assigned: [Int: [CGRect]] = [:]
        var out: [Instance] = []
        for rectangle in rectangles {
            let bb = rectangle.boundingBox
            let box = CGRect(
                x: bb.minX * CGFloat(width),
                y: (1 - bb.maxY) * CGFloat(height),
                width: bb.width * CGFloat(width),
                height: bb.height * CGFloat(height)
            )
            var bestIndex = -1
            var bestIoU: CGFloat = 0
            for (index, component) in components.instances.enumerated() {
                let iou = intersectionOverUnion(box, component.box)
                if iou > bestIoU {
                    bestIoU = iou
                    bestIndex = index
                }
            }
            guard bestIndex >= 0, bestIoU > 0.05 else { continue }
            assigned[bestIndex, default: []].append(box)
            out.append(Instance(
                label: components.instances[bestIndex].label,
                box: box,
                count: components.instances[bestIndex].count
            ))
        }

        var ambiguous = false
        for (_, rects) in assigned where rects.count > 1 {
            for i in 0..<rects.count {
                for j in (i + 1)..<rects.count where intersectionOverUnion(rects[i], rects[j]) > 0.2 {
                    ambiguous = true
                }
            }
        }

        if out.isEmpty {
            return layer(from: components.labels, width: width, height: height, ambiguous: false)
        }
        return layer(from: components.labels, width: width, height: height, forced: out, ambiguous: ambiguous)
    }

    private static func layer(
        from labels: [UInt8],
        width: Int,
        height: Int,
        forced: [Instance]? = nil,
        ambiguous: Bool
    ) -> InstanceLayer {
        if let forced {
            return InstanceLayer(width: width, height: height, labels: labels,
                                 instances: forced, ambiguous: ambiguous)
        }
        var boxes: [UInt8: (minX: Int, minY: Int, maxX: Int, maxY: Int, count: Int)] = [:]
        for y in 0..<height {
            for x in 0..<width {
                let label = labels[y * width + x]
                guard label > 0 else { continue }
                if var box = boxes[label] {
                    box.minX = min(box.minX, x)
                    box.minY = min(box.minY, y)
                    box.maxX = max(box.maxX, x)
                    box.maxY = max(box.maxY, y)
                    box.count += 1
                    boxes[label] = box
                } else {
                    boxes[label] = (x, y, x, y, 1)
                }
            }
        }
        let instances = boxes.map { pair -> Instance in
            let box = pair.value
            return Instance(
                label: pair.key,
                box: CGRect(x: box.minX, y: box.minY,
                            width: box.maxX - box.minX + 1,
                            height: box.maxY - box.minY + 1),
                count: box.count
            )
        }
        return InstanceLayer(width: width, height: height, labels: labels,
                             instances: instances, ambiguous: ambiguous)
    }

    private struct Components {
        let labels: [UInt8]
        let instances: [Instance]
    }

    private static func connectedComponents(_ foreground: [Bool], width: Int, height: Int) -> Components {
        var labels = [UInt8](repeating: 0, count: width * height)
        var out: [Instance] = []
        var next: UInt8 = 1
        var stack: [Int] = []
        stack.reserveCapacity(4096)

        for start in 0..<(width * height) where foreground[start] && labels[start] == 0 {
            var minX = width, maxX = -1, minY = height, maxY = -1
            var count = 0
            labels[start] = next
            stack.removeAll(keepingCapacity: true)
            stack.append(start)
            while let index = stack.popLast() {
                let x = index % width
                let y = index / width
                count += 1
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
                if x > 0 {
                    let n = index - 1
                    if foreground[n] && labels[n] == 0 { labels[n] = next; stack.append(n) }
                }
                if x + 1 < width {
                    let n = index + 1
                    if foreground[n] && labels[n] == 0 { labels[n] = next; stack.append(n) }
                }
                if y > 0 {
                    let n = index - width
                    if foreground[n] && labels[n] == 0 { labels[n] = next; stack.append(n) }
                }
                if y + 1 < height {
                    let n = index + width
                    if foreground[n] && labels[n] == 0 { labels[n] = next; stack.append(n) }
                }
            }
            if count > 32 {
                out.append(Instance(
                    label: next,
                    box: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1),
                    count: count
                ))
            }
            if next < 255 { next += 1 }
        }
        return Components(labels: labels, instances: out)
    }

    private static func nearestDistance(
        _ layer: InstanceLayer,
        label: UInt8,
        point: CGPoint,
        maxRadius: CGFloat
    ) -> CGFloat? {
        let radius = max(1, Int(maxRadius.rounded()))
        let cx = Int(point.x.rounded())
        let cy = Int(point.y.rounded())
        var best = CGFloat.greatestFiniteMagnitude
        for dy in -radius...radius {
            let y = cy + dy
            guard y >= 0, y < layer.height else { continue }
            for dx in -radius...radius {
                let x = cx + dx
                guard x >= 0, x < layer.width else { continue }
                guard layer.labels[y * layer.width + x] == label else { continue }
                let d = sqrt(CGFloat(dx * dx + dy * dy))
                if d < best { best = d }
            }
        }
        return best <= maxRadius ? best : nil
    }

    private static func labelAt(_ layer: InstanceLayer, x: Int, y: Int, radius: Int) -> UInt8 {
        for dy in -radius...radius {
            for dx in -radius...radius {
                let px = x + dx
                let py = y + dy
                guard px >= 0, px < layer.width, py >= 0, py < layer.height else { continue }
                let value = layer.labels[py * layer.width + px]
                if value > 0 { return value }
            }
        }
        return 0
    }

    // MARK: - whole-person gate

    private static func gateCheck(
        image: CGImage,
        layer: InstanceLayer,
        label: UInt8,
        box: CGRect,
        imageBox: CGRect,
        imageSize: CGSize,
        minPixels: CGFloat
    ) -> (ok: Bool, reason: String) {
        guard box.width > 1, box.height > 1 else { return (false, "small") }
        if box.height < minPixels { return (false, "small") }

        let aspect = box.height / box.width
        let touchesEdge = imageBox.minX <= 2
            || imageBox.minY <= 2
            || imageBox.maxX >= imageSize.width - 2
            || imageBox.maxY >= imageSize.height - 2
        if aspect < minAspect && !touchesEdge { return (false, "aspect") }
        if aspect > maxAspect { return (false, "aspect") }

        if bodyPoseConfirms(image, layer: layer, label: label) {
            return (true, "ok")
        }
        if humanRectangleConfirms(image, instanceBox: box) {
            return (true, "ok")
        }
        return (false, "pose")
    }

    private static func bodyPoseConfirms(
        _ image: CGImage,
        layer: InstanceLayer,
        label: UInt8
    ) -> Bool {
        let request = VNDetectHumanBodyPoseRequest()
        do {
            try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
                .perform([request])
        } catch {
            return false
        }
        guard let observations = request.results else { return false }

        func inside(_ point: VNRecognizedPoint?) -> Bool {
            guard let point, point.confidence >= poseConfidence else { return false }
            let x = Int(point.location.x * CGFloat(layer.width))
            let y = Int((1 - point.location.y) * CGFloat(layer.height))
            return labelAt(layer, x: x, y: y, radius: 1) == label
        }

        for observation in observations {
            let head = inside(try? observation.recognizedPoint(.neck))
                || inside(try? observation.recognizedPoint(.nose))
            let shoulder = inside(try? observation.recognizedPoint(.leftShoulder))
                || inside(try? observation.recognizedPoint(.rightShoulder))
            if head && shoulder { return true }
        }
        return false
    }

    private static func humanRectangleConfirms(_ image: CGImage, instanceBox: CGRect) -> Bool {
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = false
        do {
            try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
                .perform([request])
        } catch {
            return false
        }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        for observation in request.results ?? [] where observation.confidence > 0.3 {
            let bb = observation.boundingBox
            let box = CGRect(
                x: bb.minX * width,
                y: (1 - bb.maxY) * height,
                width: bb.width * width,
                height: bb.height * height
            )
            if intersectionOverUnion(box, instanceBox) >= rectangleIoU {
                return true
            }
        }
        return false
    }

    private static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return 0 }
        let inter = intersection.width * intersection.height
        let union = a.width * a.height + b.width * b.height - inter
        return union > 0 ? inter / union : 0
    }

    // MARK: - isolation and torso

    private static func maskImage(_ layer: InstanceLayer, label: UInt8) -> CGImage? {
        var bytes = [UInt8](repeating: 0, count: layer.width * layer.height)
        for i in 0..<bytes.count where layer.labels[i] == label {
            bytes[i] = 255
        }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: layer.width,
            height: layer.height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: layer.width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    // Crop to the instance box, pad 8%, and paint every pixel outside the
    // instance neutral grey. Enrolment photos go through this exact function,
    // so a live crop and a stored crop differ only by the person.
    private static func isolatedImage(
        _ image: CGImage,
        layer: InstanceLayer,
        label: UInt8,
        box: CGRect
    ) -> CGImage? {
        let padX = box.width * padFraction
        let padY = box.height * padFraction
        var crop = box.insetBy(dx: -padX, dy: -padY).integral
        crop = crop.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard crop.width >= 8, crop.height >= 8 else { return nil }
        guard let mask = maskImage(layer, label: label) else { return nil }

        let ciImage = CIImage(cgImage: image)
        let ciMask = CIImage(cgImage: mask).transformed(
            by: CGAffineTransform(
                scaleX: CGFloat(image.width) / CGFloat(layer.width),
                y: CGFloat(image.height) / CGFloat(layer.height)
            )
        )
        let ciRect = CGRect(
            x: crop.minX,
            y: CGFloat(image.height) - crop.maxY,
            width: crop.width,
            height: crop.height
        )
        let grey = CIImage(color: CIColor(red: 128.0 / 255.0, green: 128.0 / 255.0, blue: 128.0 / 255.0))
            .cropped(to: ciRect)
        guard let filter = CIFilter(name: "CIBlendWithMask") else { return nil }
        filter.setValue(ciImage.cropped(to: ciRect), forKey: kCIInputImageKey)
        filter.setValue(grey, forKey: kCIInputBackgroundImageKey)
        filter.setValue(ciMask.cropped(to: ciRect), forKey: kCIInputMaskImageKey)
        guard let output = filter.outputImage else { return nil }
        return context.createCGImage(output, from: ciRect)
    }

    private static func torsoCrop(_ image: CGImage) -> CGImage? {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let y = height * torsoTop
        let h = height * (torsoBottom - torsoTop)
        let x = width * torsoInset
        let w = width * (1 - torsoInset * 2)
        let rect = CGRect(x: x, y: y, width: w, height: h).integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard rect.width >= 8, rect.height >= 8 else { return nil }
        return image.cropping(to: rect)
    }

    // 8 hue x 3 saturation x 3 value, L1-normalised.
    private static func clothingHistogram(_ image: CGImage) -> [Float] {
        var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
        guard let context = CGContext(
            data: &pixels,
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bytesPerRow: 64 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return [Float](repeating: 0, count: 72) }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))

        var bins = [Float](repeating: 0, count: 72)
        var total: Float = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = pixels[i + 3]
            guard alpha > 8 else { continue }
            let r = Float(pixels[i]) / 255
            let g = Float(pixels[i + 1]) / 255
            let b = Float(pixels[i + 2]) / 255
            let maxv = max(r, max(g, b))
            let minv = min(r, min(g, b))
            let delta = maxv - minv

            var hue: Float = 0
            if delta > 0.0001 {
                if maxv == r {
                    hue = (g - b) / delta
                } else if maxv == g {
                    hue = 2 + (b - r) / delta
                } else {
                    hue = 4 + (r - g) / delta
                }
                hue /= 6
                if hue < 0 { hue += 1 }
            }
            let saturation = maxv > 0.0001 ? delta / maxv : 0
            let value = maxv
            let hi = min(7, Int(hue * 8))
            let si = min(2, Int(saturation * 3))
            let vi = min(2, Int(value * 3))
            bins[hi * 9 + si * 3 + vi] += 1
            total += 1
        }
        if total > 0 {
            for i in 0..<bins.count { bins[i] /= total }
        }
        return bins
    }

    private static func histogramDistance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return .greatestFiniteMagnitude }
        var sum: Float = 0
        for i in 0..<a.count { sum += abs(a[i] - b[i]) }
        return sum
    }

    // MARK: - matching

    private static func matchRows(
        whole: VNFeaturePrintObservation,
        torso: VNFeaturePrintObservation,
        colour: [Float],
        enrolled: [Enrolled],
        thresholds: ReIDThresholds?,
        embedder: PersonEmbedder
    ) -> [Row] {
        var rows: [Row] = []
        for player in enrolled {
            var bestWhole = Float.greatestFiniteMagnitude
            var bestTorso = Float.greatestFiniteMagnitude
            var bestColour = Float.greatestFiniteMagnitude
            for sample in player.samples {
                if let d = embedder.distance(whole, sample.whole) { bestWhole = min(bestWhole, d) }
                if let d = embedder.distance(torso, sample.torso) { bestTorso = min(bestTorso, d) }
                if sample.colour.count == colour.count {
                    bestColour = min(bestColour, histogramDistance(colour, sample.colour))
                }
            }
            guard bestWhole.isFinite, bestTorso.isFinite, bestColour.isFinite else { continue }
            let passes = thresholds?.passes(whole: bestWhole, torso: bestTorso, colour: bestColour) ?? false
            let norm = thresholds?.normalised(whole: bestWhole, torso: bestTorso) ?? bestWhole
            rows.append(Row(
                id: player.id,
                whole: bestWhole,
                torso: bestTorso,
                colour: bestColour,
                norm: norm,
                passes: passes
            ))
        }
        rows.sort { $0.norm < $1.norm }
        return rows
    }

    // MARK: - enrolment sample

    static func enrolmentSample(
        cgImage: CGImage,
        embedder: PersonEmbedder = FeaturePrintEmbedder()
    ) -> EnrolledSample? {
        guard let layer = instances(in: cgImage) else { return nil }
        guard let chosen = layer.instances.max(by: { $0.count < $1.count }) else { return nil }
        let sx = CGFloat(cgImage.width) / CGFloat(layer.width)
        let sy = CGFloat(cgImage.height) / CGFloat(layer.height)
        let box = CGRect(
            x: chosen.box.minX * sx,
            y: chosen.box.minY * sy,
            width: chosen.box.width * sx,
            height: chosen.box.height * sy
        )
        guard let isolated = isolatedImage(cgImage, layer: layer, label: chosen.label, box: box),
              let torso = torsoCrop(isolated),
              let whole = embedder.embed(isolated),
              let torsoPrint = embedder.embed(torso) else {
            Diag.log("reid enrol isolate failed")
            return nil
        }
        return EnrolledSample(
            whole: whole,
            torso: torsoPrint,
            colour: clothingHistogram(torso)
        )
    }

    // MARK: - distance

    // LiDAR is handled by the caller; this is the apparent-size fallback.
    static func metres(reading: Reading, enrolledHeight: Float) -> Float {
        guard reading.fy > 0, reading.framePixelHeight > 1 else { return 0 }
        let metres = enrolledHeight * reading.fy / Float(reading.framePixelHeight)
        return max(1, min(100, metres))
    }

    // MARK: - embedder

    struct EnrolledSample {
        let whole: VNFeaturePrintObservation
        let torso: VNFeaturePrintObservation
        let colour: [Float]
    }

    struct Enrolled {
        let id: String
        let samples: [EnrolledSample]
    }
}

// Anything that turns one isolated person crop into a distance-comparable
// vector. FeaturePrintEmbedder is the shipped implementation; a Core ML
// person re-ID model can replace it here without touching the shot path,
// the lock loop or the bench.
protocol PersonEmbedder {
    func embed(_ image: CGImage) -> VNFeaturePrintObservation?
    func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float
}

struct FeaturePrintEmbedder: PersonEmbedder {
    func embed(_ image: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .scaleFit
        do {
            try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
                .perform([request])
        } catch {
            Diag.log("reid embed fail \(error.localizedDescription)")
            return nil
        }
        return request.results?.first as? VNFeaturePrintObservation
    }

    func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float {
        var value: Float = 0
        do {
            try a.computeDistance(&value, to: b)
            return value
        } catch {
            return .greatestFiniteMagnitude
        }
    }
}

// MARK: - enrolled gallery

// One embedding set per player, cached on disk next to their photographs.
// The cache invalidates on photo set change, feature-print revision change or
// a pipeline change, so an old whole-frame print can never be matched against
// an isolated instance crop.
final class ReIDGallery {
    static let shared = ReIDGallery()

    private struct StoredEntry {
        var revision: Int
        var pipeline: Int
        var stamp: String
        var samples: [PersonReID.EnrolledSample]
    }

    private let queue = DispatchQueue(label: "arlasertag.reid.gallery", qos: .utility)
    private let lock = NSLock()
    private var entries: [String: StoredEntry] = [:]

    func snapshot() -> [String: PersonReID.Enrolled] {
        lock.lock()
        defer { lock.unlock() }
        var out: [String: PersonReID.Enrolled] = [:]
        for (id, entry) in entries {
            out[id] = PersonReID.Enrolled(id: id, samples: entry.samples)
        }
        return out
    }

    func ensureBuilt(ids: [String], completion: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async(execute: completion)
                return
            }
            var seen = Set<String>()
            for id in ids where seen.insert(id).inserted {
                self.refresh(id: id)
            }
            DispatchQueue.main.async(execute: completion)
        }
    }

    private func refresh(id: String) {
        let stamp = BodyPhotoStore.stamp(for: id)
        let kinds = BodyPhotoStore.availableKinds(for: id).filter { $0 != .face }
        guard !kinds.isEmpty else {
            lock.lock()
            entries.removeValue(forKey: id)
            lock.unlock()
            return
        }

        let revision = PersonReID.featurePrintRevision
        let pipeline = PersonReID.pipelineVersion
        lock.lock()
        let memory = entries[id]
        lock.unlock()
        if let memory, memory.stamp == stamp, memory.revision == revision, memory.pipeline == pipeline {
            return
        }

        if let disk = loadCache(id: id),
           disk.stamp == stamp, disk.revision == revision, disk.pipeline == pipeline {
            lock.lock()
            entries[id] = disk
            lock.unlock()
            return
        }

        guard let built = build(id: id, stamp: stamp) else { return }
        lock.lock()
        entries[id] = built
        lock.unlock()
        saveCache(built, id: id)
    }

    private func build(id: String, stamp: String) -> StoredEntry? {
        let kinds = BodyPhotoStore.availableKinds(for: id).filter { $0 != .face }
        var samples: [PersonReID.EnrolledSample] = []
        var skipped = 0

        for kind in kinds {
            guard let image = BodyPhotoStore.load(kind, for: id), let cg = image.cgImage else {
                skipped += 1
                continue
            }
            if let sample = PersonReID.enrolmentSample(cgImage: cg) {
                samples.append(sample)
            } else {
                skipped += 1
            }
        }

        guard !samples.isEmpty else {
            Diag.log("reid build empty id=\(id) kinds=\(kinds.count) skipped=\(skipped)")
            return nil
        }
        Diag.log("reid build id=\(id) samples=\(samples.count) skipped=\(skipped)")
        return StoredEntry(
            revision: PersonReID.featurePrintRevision,
            pipeline: PersonReID.pipelineVersion,
            stamp: stamp,
            samples: samples
        )
    }

    // MARK: disk cache

    private var cacheFolder: URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = docs.appendingPathComponent("arlasertag/reid", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func cacheURL(for id: String) -> URL? {
        let safe = id
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        guard !safe.isEmpty else { return nil }
        return cacheFolder?.appendingPathComponent("\(safe).bin")
    }

    private func saveCache(_ entry: StoredEntry, id: String) {
        guard let url = cacheURL(for: id) else { return }
        guard VNFeaturePrintObservation.self is NSSecureCoding.Type else {
            Diag.log("reid cache skip id=\(id) observations not secure-codable")
            return
        }
        let stored: [[String: Any]] = entry.samples.map { sample in
            var dict: [String: Any] = [
                "whole": sample.whole,
                "torso": sample.torso,
                "colour": sample.colour.map { Double($0) },
            ]
            return dict
        }
        let root: [String: Any] = [
            "revision": entry.revision,
            "pipeline": entry.pipeline,
            "stamp": entry.stamp,
            "samples": stored,
        ]
        do {
            let data = try NSKeyedArchiver.archivedData(
                withRootObject: root as NSDictionary,
                requiringSecureCoding: true
            )
            try data.write(to: url, options: [.atomic])
        } catch {
            Diag.log("reid cache save fail id=\(id) \(error.localizedDescription)")
        }
    }

    private func loadCache(id: String) -> StoredEntry? {
        guard VNFeaturePrintObservation.self is NSSecureCoding.Type,
              let url = cacheURL(for: id),
              let data = try? Data(contentsOf: url) else { return nil }
        do {
            let classes: [AnyClass] = [
                NSDictionary.self,
                NSArray.self,
                NSString.self,
                NSNumber.self,
                VNFeaturePrintObservation.self,
            ]
            guard let root = try NSKeyedUnarchiver.unarchivedObject(ofClasses: classes, from: data) as? NSDictionary else {
                return nil
            }
            guard let revision = (root["revision"] as? NSNumber)?.intValue,
                  let pipeline = (root["pipeline"] as? NSNumber)?.intValue,
                  let stamp = root["stamp"] as? String,
                  let raw = root["samples"] as? [[String: Any]] else { return nil }
            var samples: [PersonReID.EnrolledSample] = []
            for dict in raw {
                guard let whole = dict["whole"] as? VNFeaturePrintObservation,
                      let torso = dict["torso"] as? VNFeaturePrintObservation else { continue }
                let colour = (dict["colour"] as? [NSNumber])?.map { Float($0.doubleValue) }
                    ?? (dict["colour"] as? [Double])?.map { Float($0) }
                    ?? []
                guard !colour.isEmpty else { continue }
                samples.append(PersonReID.EnrolledSample(whole: whole, torso: torso, colour: colour))
            }
            guard !samples.isEmpty else { return nil }
            return StoredEntry(revision: revision, pipeline: pipeline, stamp: stamp, samples: samples)
        } catch {
            Diag.log("reid cache load fail id=\(id) \(error.localizedDescription)")
            return nil
        }
    }
}
