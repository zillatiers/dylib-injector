import Foundation
import Vision
import CoreImage
import CoreVideo
import UIKit

// Camera-based person re-identification, first stage: find the person at the
// crosshair, turn them into a feature print, and compare that against the
// enrolled photographs.
//
// Everything here is synchronous and CPU-heavy — callers MUST run it off the
// main thread (the test screen uses its own queue). The only main-thread work
// is grabbing the ARFrame and reading the interface orientation.
//
// Coordinate discipline: ARKit's capturedImage is sensor-oriented. Instead of
// passing a rotated buffer to Vision and guessing how the returned mask lines
// up with it, the buffer is rectified to an upright CGImage once, then every
// request runs on that upright image with `.up`. Mask pixels, face boxes and
// the crop rect therefore live in one coordinate space, and the 8% padding
// cannot land in the wrong corner.
enum PersonReID {
    // Bounding box padding around the person before cropping (each side, as a
    // fraction of the box). 8% keeps the silhouette without dragging in wall.
    static let padFraction: CGFloat = 0.08
    // Face crop padding, each side, as a fraction of the detected face box.
    static let facePadFraction: CGFloat = 0.55
    // If the nearest person pixel is farther than this fraction of the longer
    // image side from the aim point, the crosshair is not on a person.
    static let aimRadiusFraction: CGFloat = 0.25
    static let maskThreshold: UInt8 = 127

    private static let context = CIContext(options: nil)

    // Vision's feature-print algorithm changes between OS releases; a cached
    // embedding is only valid for the revision that produced it.
    static var featurePrintRevision: Int { VNGenerateImageFeaturePrintRequest.currentRevision }

    // MARK: - orientation

    // ARKit's buffer is landscape-native. The window scene knows which
    // landscape side the interface is on; UIKit swaps the two landscape enums,
    // and landscapeLeft is the buffer-upright side, so UI.landscapeRight maps
    // to .up. Same mapping the calibration uses.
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

    // MARK: - person crop

    // Sensor buffer -> upright -> person crop. The only safe way to hand a
    // CVPixelBuffer to a crop pipeline without an orientation question later.
    static func personCrop(
        pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        aim: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        guard let upright = context.createCGImage(ci, from: ci.extent) else {
            Diag.log("reid crop rectify failed")
            return nil
        }
        return personCrop(cgImage: upright, aim: aim)
    }

    // Upright image -> person segmentation -> the connected blob nearest the
    // aim point -> pad 8% -> crop from the original image.
    static func personCrop(cgImage: CGImage, aim: CGPoint = CGPoint(x: 0.5, y: 0.5)) -> CGImage? {
        guard let mask = personMask(cgImage) else { return nil }
        guard let box = nearestComponentBox(in: mask, aim: aim) else { return nil }

        // Mask pixels and image pixels share the same upright space; the only
        // difference is resolution.
        let kx = CGFloat(cgImage.width) / CGFloat(mask.width)
        let ky = CGFloat(cgImage.height) / CGFloat(mask.height)
        var rect = CGRect(
            x: CGFloat(box.minX) * kx,
            y: CGFloat(box.minY) * ky,
            width: CGFloat(box.width) * kx,
            height: CGFloat(box.height) * ky
        )
        let padX = rect.width * padFraction
        let padY = rect.height * padFraction
        rect = rect.insetBy(dx: -padX, dy: -padY).integral
        rect = rect.intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard rect.width >= 8, rect.height >= 8 else { return nil }
        return cgImage.cropping(to: rect)
    }

    // Face close-up crop: the largest detected face, padded 55%. Face photos
    // arrive upright from the store, so .up is correct here.
    static func faceCrop(cgImage: CGImage) -> CGImage? {
        let request = VNDetectFaceRectanglesRequest()
        do {
            try VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
                .perform([request])
        } catch {
            Diag.log("reid face fail \(error.localizedDescription)")
            return nil
        }
        let faces = request.results ?? []
        guard let face = faces.max(by: {
            $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height
        }) else { return nil }

        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        let bb = face.boundingBox   // normalised, origin bottom-left
        var rect = CGRect(
            x: bb.minX * w,
            y: (1 - bb.maxY) * h,
            width: bb.width * w,
            height: bb.height * h
        )
        let padX = rect.width * facePadFraction
        let padY = rect.height * facePadFraction
        rect = rect.insetBy(dx: -padX, dy: -padY).integral
        rect = rect.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard rect.width >= 8, rect.height >= 8 else { return nil }
        return cgImage.cropping(to: rect)
    }

    // MARK: - embedding

    // One feature print per image. scaleFit instead of centerCrop so a tall
    // person is not cropped at the knees differently on each pass — enrolment
    // and live crops go through exactly this function.
    static func embedding(for cgImage: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .scaleFit
        do {
            try VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
                .perform([request])
        } catch {
            Diag.log("reid embed fail \(error.localizedDescription)")
            return nil
        }
        return request.results?.first as? VNFeaturePrintObservation
    }

    static func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float? {
        var d: Float = 0
        do {
            try a.computeDistance(&d, to: b)
            return d
        } catch {
            return nil
        }
    }

    // MARK: - matching

    // One player's gallery: body prints from front*/back* photos, plus a face
    // print. The face print is stored for later; scoring uses body prints.
    struct Enrolled {
        let id: String
        let bodies: [VNFeaturePrintObservation]
        let face: VNFeaturePrintObservation?
    }

    struct Match {
        struct Row {
            let id: String
            let distance: Float
        }
        let rows: [Row]           // sorted ascending, one per enrolled player
        let bestID: String?
        let bestDistance: Float
        let secondID: String?
        let secondDistance: Float
        let maxDistance: Float
        let margin: Float
        let accepted: Bool

        var gap: Float { secondDistance - bestDistance }
    }

    // Per-player score = the minimum distance over that player's body prints.
    // Accepted only when the best is close enough AND clearly ahead of the
    // runner-up. With fewer than two players the gap is infinite, so only the
    // distance gate applies.
    static func match(
        crop: CGImage,
        enrolled: [Enrolled],
        maxDistance: Float,
        margin: Float
    ) -> Match? {
        guard let probe = embedding(for: crop) else { return nil }

        var rows: [Match.Row] = []
        for player in enrolled {
            var best: Float?
            for body in player.bodies {
                guard let d = distance(probe, body) else { continue }
                if let current = best {
                    if d < current { best = d }
                } else {
                    best = d
                }
            }
            if let best {
                rows.append(Match.Row(id: player.id, distance: best))
            }
        }
        rows.sort { $0.distance < $1.distance }

        let best = rows.first
        let second = rows.count > 1 ? rows[1] : nil
        let bestDistance = best?.distance ?? .greatestFiniteMagnitude
        let secondDistance = second?.distance ?? .greatestFiniteMagnitude
        let accepted = best != nil
            && bestDistance <= maxDistance
            && (secondDistance - bestDistance) >= margin

        return Match(
            rows: rows,
            bestID: best?.id,
            bestDistance: bestDistance,
            secondID: second?.id,
            secondDistance: secondDistance,
            maxDistance: maxDistance,
            margin: margin,
            accepted: accepted
        )
    }

    // MARK: - shot candidate

    // One person read for a shot: the padded crop plus the unpadded box in
    // upright image pixels. The box height is what turns apparent size into
    // metres, so it has to survive the crop.
    struct PersonCandidate {
        let image: CGImage
        let imageBox: CGRect
        let maskHeight: CGFloat
    }

    static func personCandidate(
        pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        aim: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) -> PersonCandidate? {
        let ci = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        guard let upright = context.createCGImage(ci, from: ci.extent) else {
            Diag.log("reid candidate rectify failed")
            return nil
        }
        return personCandidate(cgImage: upright, aim: aim)
    }

    static func personCandidate(cgImage: CGImage, aim: CGPoint) -> PersonCandidate? {
        guard let mask = personMask(cgImage) else { return nil }
        guard let box = nearestComponentBox(in: mask, aim: aim) else { return nil }

        let kx = CGFloat(cgImage.width) / CGFloat(mask.width)
        let ky = CGFloat(cgImage.height) / CGFloat(mask.height)
        let imageBox = CGRect(
            x: CGFloat(box.minX) * kx,
            y: CGFloat(box.minY) * ky,
            width: CGFloat(box.width) * kx,
            height: CGFloat(box.height) * ky
        )

        var rect = imageBox
        rect = rect.insetBy(dx: -rect.width * padFraction, dy: -rect.height * padFraction).integral
        rect = rect.intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard rect.width >= 8, rect.height >= 8, let crop = cgImage.cropping(to: rect) else { return nil }
        return PersonCandidate(image: crop, imageBox: imageBox, maskHeight: CGFloat(box.height))
    }

    // MARK: - mask internals

    private struct Mask {
        let width: Int
        let height: Int
        let bytes: [UInt8]   // 1 = person, 0 = background
    }

    private static func personMask(_ cg: CGImage) -> Mask? {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8

        do {
            try VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
                .perform([request])
        } catch {
            Diag.log("reid mask fail \(error.localizedDescription)")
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
        var bytes = [UInt8](repeating: 0, count: w * h)
        var any = false
        for y in 0..<h {
            let row = ptr.advanced(by: y * stride)
            let offset = y * w
            for x in 0..<w where row[x] > maskThreshold {
                bytes[offset + x] = 1
                any = true
            }
        }
        guard any else { return nil }
        return Mask(width: w, height: h, bytes: bytes)
    }

    // Label every connected foreground blob, track each blob's distance to the
    // aim point, and keep the nearest one. If even the nearest blob is beyond
    // the aim radius, the crosshair is on the room, not a person.
    private static func nearestComponentBox(in mask: Mask, aim: CGPoint) -> CGRect? {
        let w = mask.width
        let h = mask.height
        let ax = min(max(Int(aim.x * CGFloat(w)), 0), w - 1)
        let ay = min(max(Int(aim.y * CGFloat(h)), 0), h - 1)

        var labels = [Int32](repeating: 0, count: w * h)
        var nextLabel: Int32 = 0
        var stack: [Int] = []
        stack.reserveCapacity(4096)

        var bestDistSq = Int.max
        var bestArea = 0
        var bestBox: CGRect?

        for start in 0..<(w * h) where mask.bytes[start] == 1 && labels[start] == 0 {
            nextLabel += 1
            stack.removeAll(keepingCapacity: true)
            stack.append(start)
            labels[start] = nextLabel

            var minX = w, maxX = -1, minY = h, maxY = -1
            var area = 0
            var distSq = Int.max

            while let idx = stack.popLast() {
                let x = idx % w
                let y = idx / w
                area += 1
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
                let dx = x - ax
                let dy = y - ay
                let d = dx * dx + dy * dy
                if d < distSq { distSq = d }

                if x > 0 {
                    let n = idx - 1
                    if mask.bytes[n] == 1 && labels[n] == 0 { labels[n] = nextLabel; stack.append(n) }
                }
                if x + 1 < w {
                    let n = idx + 1
                    if mask.bytes[n] == 1 && labels[n] == 0 { labels[n] = nextLabel; stack.append(n) }
                }
                if y > 0 {
                    let n = idx - w
                    if mask.bytes[n] == 1 && labels[n] == 0 { labels[n] = nextLabel; stack.append(n) }
                }
                if y + 1 < h {
                    let n = idx + w
                    if mask.bytes[n] == 1 && labels[n] == 0 { labels[n] = nextLabel; stack.append(n) }
                }
            }

            if distSq < bestDistSq || (distSq == bestDistSq && area > bestArea) {
                bestDistSq = distSq
                bestArea = area
                bestBox = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            }
        }

        guard let box = bestBox else { return nil }
        let maxDistance = aimRadiusFraction * CGFloat(max(w, h))
        guard sqrt(CGFloat(bestDistSq)) <= maxDistance else { return nil }
        return box
    }
}

// MARK: - enrolled gallery

// One embedding set per player, cached on disk next to their photographs.
// Rebuilds only when the photo fingerprint, the feature-print revision or the
// stored prints change. All Vision work runs on a serial background queue.
final class ReIDGallery {
    static let shared = ReIDGallery()

    private struct StoredEntry {
        var revision: Int
        var stamp: String
        var bodies: [VNFeaturePrintObservation]
        var face: VNFeaturePrintObservation?
    }

    private let queue = DispatchQueue(label: "arlasertag.reid.gallery", qos: .utility)
    private let lock = NSLock()
    private var entries: [String: StoredEntry] = [:]

    // A copy of the current gallery, safe to use from any thread.
    func snapshot() -> [String: PersonReID.Enrolled] {
        lock.lock()
        defer { lock.unlock() }
        var out: [String: PersonReID.Enrolled] = [:]
        for (id, entry) in entries {
            out[id] = PersonReID.Enrolled(id: id, bodies: entry.bodies, face: entry.face)
        }
        return out
    }

    // Build or load every player in `ids`, then call back on the main thread.
    // Cached entries are loaded from disk without touching Vision.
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
        let kinds = BodyPhotoStore.availableKinds(for: id)
        guard !kinds.isEmpty else {
            lock.lock()
            entries.removeValue(forKey: id)
            lock.unlock()
            return
        }

        let revision = PersonReID.featurePrintRevision
        lock.lock()
        let memory = entries[id]
        lock.unlock()
        if let memory, memory.stamp == stamp, memory.revision == revision { return }

        if let disk = loadCache(id: id), disk.stamp == stamp, disk.revision == revision {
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
        let bodyKinds = BodyPhotoStore.availableKinds(for: id).filter { $0 != .face }
        var bodies: [VNFeaturePrintObservation] = []
        var skipped = 0

        for kind in bodyKinds {
            guard let image = BodyPhotoStore.load(kind, for: id), let cg = image.cgImage else {
                skipped += 1
                continue
            }
            guard let crop = PersonReID.personCrop(cgImage: cg),
                  let print = PersonReID.embedding(for: crop) else {
                skipped += 1
                continue
            }
            bodies.append(print)
        }

        var face: VNFeaturePrintObservation?
        if let image = BodyPhotoStore.load(.face, for: id), let cg = image.cgImage,
           let crop = PersonReID.faceCrop(cgImage: cg) {
            face = PersonReID.embedding(for: crop)
        }

        guard !bodies.isEmpty || face != nil else {
            Diag.log("reid build empty id=\(id) bodyKinds=\(bodyKinds.count) skipped=\(skipped)")
            return nil
        }
        Diag.log("reid build id=\(id) body=\(bodies.count) skipped=\(skipped) face=\(face == nil ? 0 : 1)")
        return StoredEntry(revision: PersonReID.featurePrintRevision, stamp: stamp, bodies: bodies, face: face)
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
        // If Vision's observations ever stop being secure-codable, skip the
        // disk copy rather than crashing the app on an archive exception.
        guard VNFeaturePrintObservation.self is NSSecureCoding.Type else {
            Diag.log("reid cache skip id=\(id) observations not secure-codable")
            return
        }
        var dict: [String: Any] = [
            "revision": entry.revision,
            "stamp": entry.stamp,
            "bodies": entry.bodies,
        ]
        if let face = entry.face { dict["face"] = face }
        do {
            let data = try NSKeyedArchiver.archivedData(
                withRootObject: dict as NSDictionary,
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
                  let stamp = root["stamp"] as? String,
                  let bodies = root["bodies"] as? [VNFeaturePrintObservation] else { return nil }
            let face = root["face"] as? VNFeaturePrintObservation
            return StoredEntry(revision: revision, stamp: stamp, bodies: bodies, face: face)
        } catch {
            Diag.log("reid cache load fail id=\(id) \(error.localizedDescription)")
            return nil
        }
    }
}
