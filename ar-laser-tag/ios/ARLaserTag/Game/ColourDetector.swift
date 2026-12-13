import Foundation
import Vision
import CoreImage
import CoreVideo
import UIKit
import QuartzCore

// Colour hit detection, Phase F.
//
// The camera frame is searched at three zoom levels centred on the crosshair.
// At each level the region is resampled to 256x256, converted to Lab, and each
// sampled player's shirt colours are matched pixel by pixel. A component only
// counts as a player when it sits under the aim, is big enough, is torso-shaped
// and is dense enough. The first (largest) level that resolves exactly one
// player wins. Two players under the aim refuse; colour with no aim containment
// is a miss; no colour anywhere is no person.
//
// Nothing here reads game state. The caller snapshots it, the queue runs this,
// the main thread gets one verdict back.
enum ColourDetector {
    static let roiWidths: [CGFloat] = [0.40, 0.20, 0.10]
    static let side = 256
    static let aimToleranceFraction: CGFloat = 0.03
    static let minArea = 24
    static let minFillRatio: Float = 0.4
    static let minAspect: CGFloat = 0.4
    static let maxAspect: CGFloat = 2.5
    static let negativeTolerance: Float = 12
    static let neutralPixelGate: Float = 16
    static let humanMinPixels: CGFloat = 60

    struct Entry {
        let id: String
        let name: String
        let clusters: [ColourCluster]
        let height: Float
    }

    struct Row {
        let id: String
        let name: String
        let maskPixels: Int
        let components: Int
        let aimInside: Bool
        let deltaE: Float
        let componentWidth: Int
        let candidate: Bool
        let box: CGRect
        let area: Int
    }

    struct Detection {
        let playerID: String?
        let playerName: String
        let reason: String          // none | unsure | miss | no person | clash
        let roi: CGFloat
        let componentWidth: Int
        let componentBox: CGRect
        let deltaE: Float
        let aimInside: Bool
        let ms: Double
        let distance: Float
        let fill: CGFloat
        let personPixelHeightROI: CGFloat
        let usedPerson: Bool
        let humanCheck: String      // rectangle | instance | segmentation | skipped | failed
        let rows: [Row]
        let masks: [String: CGImage]
        let aim: CGPoint
        let imageSize: CGSize
    }

    enum TorsoResult {
        case sample([ColourCluster], personPixelHeight: CGFloat)
        case failure(String)
    }

    // MARK: - torso sampling (COLOUR SETUP)

    // One instance under the crosshair: its bounding box, then the band
    // 15%-55% of that box with a 15% horizontal inset, keeping only pixels
    // inside the instance mask. Lab k-means, k = 3, clusters under 15% coverage
    // dropped. The setup UI never shares this; it lives in this iPad.
    static func sampleTorso(image: CGImage, aim: CGPoint) -> TorsoResult {
        guard let layer = personLayer(in: image), !layer.instances.isEmpty else {
            return .failure("NO PERSON — MOVE CLOSER")
        }
        let sx = CGFloat(image.width) / CGFloat(max(1, layer.width))
        let sy = CGFloat(image.height) / CGFloat(max(1, layer.height))
        let aimMask = CGPoint(x: aim.x / max(0.0001, sx), y: aim.y / max(0.0001, sy))

        let chosen: PersonInstance
        if let exact = layer.instances.first(where: { $0.box.contains(aimMask) }) {
            chosen = exact
        } else if let nearest = layer.instances.min(by: {
            distanceToBox(aimMask, $0.box) < distanceToBox(aimMask, $1.box)
        }), distanceToBox(aimMask, nearest.box) < max(6, nearest.box.height * 0.25) {
            chosen = nearest
        } else {
            return .failure("NO PERSON — MOVE CLOSER")
        }

        var box = CGRect(
            x: chosen.box.minX * sx,
            y: chosen.box.minY * sy,
            width: chosen.box.width * sx,
            height: chosen.box.height * sy
        )
        box = box.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard box.height >= 24, box.width >= 16 else {
            return .failure("MOVE CLOSER")
        }

        let band = CGRect(
            x: box.minX + box.width * 0.15,
            y: box.minY + box.height * 0.15,
            width: box.width * 0.70,
            height: box.height * 0.40
        ).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard band.width >= 8, band.height >= 8, let crop = image.cropping(to: band) else {
            return .failure("MOVE CLOSER")
        }

        let n = 128
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        let drew: Bool = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: n,
                height: n,
                bitsPerComponent: 8,
                bytesPerRow: n * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drew else { return .failure("COLOUR UNCLEAR — TRY AGAIN") }

        var samples: [ColourLab] = []
        samples.reserveCapacity(n * n)
        for y in 0..<n {
            for x in 0..<n {
                let ix = band.minX + (CGFloat(x) + 0.5) / CGFloat(n) * band.width
                let iy = band.minY + (CGFloat(y) + 0.5) / CGFloat(n) * band.height
                let mx = Int(ix / max(0.0001, sx))
                let my = Int(iy / max(0.0001, sy))
                guard mx >= 0, mx < layer.width, my >= 0, my < layer.height else { continue }
                guard layer.labels[my * layer.width + mx] == chosen.label else { continue }
                let o = (y * n + x) * 4
                guard pixels[o + 3] > 8 else { continue }
                samples.append(ColourLab.from(r: pixels[o], g: pixels[o + 1], b: pixels[o + 2]))
            }
        }
        guard samples.count >= 64 else {
            return .failure("NO PERSON — MOVE CLOSER")
        }
        let clusters = kMeans(samples, k: 3, minCoverage: 0.15)
        guard !clusters.isEmpty else {
            return .failure("COLOUR UNCLEAR — TRY AGAIN")
        }
        return .sample(clusters, personPixelHeight: box.height)
    }

    // A patch of wall, floor or furniture. Kept as a negative so the detector
    // can exclude those pixels before any shirt match.
    static func sampleBackground(image: CGImage, aim: CGPoint) -> ColourCluster? {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let patch = min(width * 0.15, min(width, height))
        guard patch >= 16 else { return nil }
        var rect = CGRect(x: aim.x - patch / 2, y: aim.y - patch / 2, width: patch, height: patch).integral
        rect = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard rect.width >= 8, rect.height >= 8, let crop = image.cropping(to: rect) else { return nil }

        let n = 64
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        let drew: Bool = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: n,
                height: n,
                bitsPerComponent: 8,
                bytesPerRow: n * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drew else { return nil }

        var samples: [ColourLab] = []
        samples.reserveCapacity(n * n)
        for i in 0..<(n * n) {
            let o = i * 4
            guard pixels[o + 3] > 8 else { continue }
            samples.append(ColourLab.from(r: pixels[o], g: pixels[o + 1], b: pixels[o + 2]))
        }
        guard samples.count >= 32 else { return nil }
        return kMeans(samples, k: 3, minCoverage: 0.10).first
    }

    // MARK: - detection

    static func detect(
        upright: CGImage,
        aim: CGPoint,
        entries: [Entry],
        negatives: [ColourCluster],
        chromaTolerance: Float,
        neutralTolerance: Float,
        requirePerson: Bool,
        fx: Float,
        fy: Float,
        torsoRealWidth: Float,
        previews: Bool = false
    ) -> Detection {
        let started = CACurrentMediaTime()
        let imageSize = CGSize(width: upright.width, height: upright.height)
        guard !entries.isEmpty else {
            return empty(reason: "no person", aim: aim, imageSize: imageSize, started: started)
        }

        var chosen: ScaleOutcome?
        var display: ScaleOutcome?
        var sawUnsure = false

        for fraction in roiWidths {
            guard let outcome = analyse(
                fraction: fraction,
                upright: upright,
                aim: aim,
                entries: entries,
                negatives: negatives,
                chromaTolerance: chromaTolerance,
                neutralTolerance: neutralTolerance,
                previews: previews
            ) else { continue }

            if display == nil { display = outcome }
            if outcome.winners.count >= 2 {
                // Two shirts under one crosshair. Geometry cannot split them,
                // so the shot refuses instead of guessing.
                sawUnsure = true
                display = outcome
                break
            }
            if outcome.winners.count == 1 {
                chosen = outcome
                break
            }
            if outcome.anyColour || outcome.clash { display = outcome }
        }

        if let chosen, let row = chosen.winners.first {
            var human = "skipped"
            var personBox: CGRect?

            if requirePerson {
                let nativeHeight = row.box.height / max(0.0001, chosen.fill)
                if nativeHeight >= humanMinPixels {
                    let nativeAim = CGPoint(x: aim.x - chosen.rect.minX, y: aim.y - chosen.rect.minY)
                    let check = personCheck(chosen.crop, aim: nativeAim)
                    human = check.used
                    if check.inside {
                        personBox = check.box
                    } else {
                        Diag.log(String(
                            format: "colour human check=failed used=%@ scale=%.2f px=%.0f",
                            check.used, chosen.fraction, nativeHeight
                        ))
                        return refusal(
                            reason: "no person",
                            outcome: chosen,
                            aim: aim,
                            imageSize: imageSize,
                            started: started,
                            human: human,
                            previews: previews
                        )
                    }
                }
            }

            let entry = entries.first(where: { $0.id == row.id })
            let height = entry?.height ?? 1.70
            var metres: Float = 0
            if let personBox, personBox.height > 1 {
                let roiHeight = personBox.height * chosen.fill
                metres = height * fy * Float(chosen.fill) / Float(max(1, roiHeight))
            } else if row.componentWidth > 0 {
                metres = torsoRealWidth * fx * Float(chosen.fill) / Float(row.componentWidth)
            }
            metres = max(1, min(100, metres))

            let masks: [String: CGImage] = previews
                ? chosen.masks.compactMapValues { image(for: $0) }
                : [:]
            return Detection(
                playerID: row.id,
                playerName: row.name,
                reason: "none",
                roi: chosen.fraction,
                componentWidth: row.componentWidth,
                componentBox: row.box,
                deltaE: row.deltaE,
                aimInside: true,
                ms: (CACurrentMediaTime() - started) * 1000,
                distance: metres,
                fill: chosen.fill,
                personPixelHeightROI: personBox.map { $0.height * chosen.fill } ?? 0,
                usedPerson: personBox != nil,
                humanCheck: human,
                rows: chosen.rows,
                masks: masks,
                aim: chosen.aim,
                imageSize: imageSize
            )
        }

        let reason: String
        if sawUnsure {
            reason = "unsure"
        } else if let display, display.clash {
            reason = "clash"
        } else if let display, display.anyColour {
            reason = "miss"
        } else {
            reason = "no person"
        }
        return refusal(
            reason: reason,
            outcome: display,
            aim: aim,
            imageSize: imageSize,
            started: started,
            human: "skipped",
            previews: previews
        )
    }

    // MARK: - one scale

    private struct ScaleOutcome {
        let fraction: CGFloat
        let fill: CGFloat
        let aim: CGPoint
        let rect: CGRect
        let crop: CGImage
        let rows: [Row]
        let winners: [Row]
        let anyColour: Bool
        let clash: Bool
        let masks: [String: [Bool]]
    }

    private static func analyse(
        fraction: CGFloat,
        upright: CGImage,
        aim: CGPoint,
        entries: [Entry],
        negatives: [ColourCluster],
        chromaTolerance: Float,
        neutralTolerance: Float,
        previews: Bool
    ) -> ScaleOutcome? {
        let width = CGFloat(upright.width)
        let height = CGFloat(upright.height)
        guard width > 32, height > 32 else { return nil }
        let sidePx = min(width * fraction, min(width, height))
        guard sidePx >= 40 else { return nil }
        let rect = roiRect(centre: aim, side: sidePx, in: CGSize(width: width, height: height))
        guard rect.width >= 32, rect.height >= 32, let crop = upright.cropping(to: rect) else { return nil }

        let n = side
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        let drew: Bool = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: n,
                height: n,
                bitsPerComponent: 8,
                bytesPerRow: n * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drew else { return nil }

        var labs = [ColourLab](repeating: ColourLab(l: 0, a: 0, b: 0), count: n * n)
        for i in 0..<(n * n) {
            let o = i * 4
            labs[i] = ColourLab.from(r: pixels[o], g: pixels[o + 1], b: pixels[o + 2])
        }

        let aimX = max(0, min(CGFloat(n - 1), (aim.x - rect.minX) * CGFloat(n) / rect.width))
        let aimY = max(0, min(CGFloat(n - 1), (aim.y - rect.minY) * CGFloat(n) / rect.height))
        let aimGrid = CGPoint(x: aimX, y: aimY)
        let aimIndex = Int(aimY) * n + Int(aimX)

        var negativeMask = [Bool](repeating: false, count: n * n)
        if !negatives.isEmpty {
            for i in 0..<(n * n) {
                let p = labs[i]
                for negative in negatives where ColourLab.deltaE(p, negative.lab) <= negativeTolerance {
                    negativeMask[i] = true
                    break
                }
            }
        }
        let clash = negativeMask[aimIndex]
        let aimTolerance = CGFloat(n) * aimToleranceFraction

        var rows: [Row] = []
        var winners: [Row] = []
        var anyColour = false
        var masks: [String: [Bool]] = [:]

        for entry in entries {
            var mask = [Bool](repeating: false, count: n * n)
            var atAim: Float?
            var closest: Float = .greatestFiniteMagnitude

            for i in 0..<(n * n) where !negativeMask[i] {
                let p = labs[i]
                for cluster in entry.clusters {
                    if cluster.chroma < ColourProfileStore.neutralChroma {
                        // Neutral shirt: lightness decides, and the pixel must
                        // still read near-neutral itself, or a grey wall would
                        // pass for a grey hoodie.
                        guard p.chroma < neutralPixelGate else { continue }
                        let d = abs(p.l - cluster.l)
                        if d <= neutralTolerance {
                            mask[i] = true
                            if d < closest { closest = d }
                            if i == aimIndex { atAim = d }
                            break
                        }
                    } else {
                        let d = ColourLab.deltaE(p, cluster.lab)
                        if d <= chromaTolerance {
                            mask[i] = true
                            if d < closest { closest = d }
                            if i == aimIndex { atAim = d }
                            break
                        }
                    }
                }
            }

            let cleaned = erodeDilate(mask, width: n, height: n)
            let pixelCount = cleaned.reduce(0) { $0 + ($1 ? 1 : 0) }
            if pixelCount > 0 { anyColour = true }
            let comps = components(cleaned, width: n, height: n)

            var best: Component?
            for component in comps {
                let ratio = Float(component.area)
                    / Float(max(1, Int(component.box.width * component.box.height)))
                let aspect = component.box.height / max(1, component.box.width)
                guard component.area >= minArea,
                      ratio >= minFillRatio,
                      aspect >= minAspect,
                      aspect <= maxAspect else { continue }
                guard component.box.insetBy(dx: -aimTolerance, dy: -aimTolerance).contains(aimGrid) else { continue }
                if best == nil || component.area > best!.area { best = component }
            }

            let delta = atAim ?? (closest.isFinite ? closest : 999)
            let row = Row(
                id: entry.id,
                name: entry.name,
                maskPixels: pixelCount,
                components: comps.count,
                aimInside: best != nil,
                deltaE: delta,
                componentWidth: best.map { Int($0.box.width) } ?? 0,
                candidate: best != nil,
                box: best?.box ?? .zero,
                area: best?.area ?? 0
            )
            rows.append(row)
            if best != nil { winners.append(row) }
            if previews { masks[entry.id] = cleaned }
        }

        return ScaleOutcome(
            fraction: fraction,
            fill: CGFloat(n) / max(1, rect.width),
            aim: aimGrid,
            rect: rect,
            crop: crop,
            rows: rows,
            winners: winners,
            anyColour: anyColour,
            clash: clash,
            masks: masks
        )
    }

    private static func refusal(
        reason: String,
        outcome: ScaleOutcome?,
        aim: CGPoint,
        imageSize: CGSize,
        started: CFTimeInterval,
        human: String,
        previews: Bool
    ) -> Detection {
        let masks: [String: CGImage] = previews
            ? (outcome?.masks.compactMapValues { image(for: $0) } ?? [:])
            : [:]
        let row = outcome?.winners.first
        return Detection(
            playerID: nil,
            playerName: "",
            reason: reason,
            roi: outcome?.fraction ?? 0,
            componentWidth: row?.componentWidth ?? 0,
            componentBox: row?.box ?? .zero,
            deltaE: row?.deltaE ?? 999,
            aimInside: row != nil,
            ms: (CACurrentMediaTime() - started) * 1000,
            distance: 0,
            fill: outcome?.fill ?? 1,
            personPixelHeightROI: 0,
            usedPerson: false,
            humanCheck: human,
            rows: outcome?.rows ?? [],
            masks: masks,
            aim: outcome?.aim ?? aim,
            imageSize: imageSize
        )
    }

    private static func empty(
        reason: String,
        aim: CGPoint,
        imageSize: CGSize,
        started: CFTimeInterval
    ) -> Detection {
        Detection(
            playerID: nil,
            playerName: "",
            reason: reason,
            roi: 0,
            componentWidth: 0,
            componentBox: .zero,
            deltaE: 999,
            aimInside: false,
            ms: (CACurrentMediaTime() - started) * 1000,
            distance: 0,
            fill: 1,
            personPixelHeightROI: 0,
            usedPerson: false,
            humanCheck: "skipped",
            rows: [],
            masks: [:],
            aim: aim,
            imageSize: imageSize
        )
    }

    // MARK: - geometry

    private struct Component {
        let area: Int
        let box: CGRect
    }

    private static func roiRect(centre: CGPoint, side: CGFloat, in size: CGSize) -> CGRect {
        let s = min(side, min(size.width, size.height))
        let x = max(0, min(size.width - s, centre.x - s / 2))
        let y = max(0, min(size.height - s, centre.y - s / 2))
        return CGRect(x: x, y: y, width: s, height: s).integral
            .intersection(CGRect(x: 0, y: 0, width: size.width, height: size.height))
    }

    // One 3x3 erosion followed by one 3x3 dilation: a lone noisy pixel cannot
    // start a component, and a shirt with a one-pixel hole stays one shirt.
    private static func erodeDilate(_ mask: [Bool], width: Int, height: Int) -> [Bool] {
        guard width > 2, height > 2, mask.count == width * height else { return mask }
        var eroded = [Bool](repeating: false, count: mask.count)
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                guard mask[i] else { continue }
                var all = true
                for dy in -1...1 {
                    for dx in -1...1 where !mask[(y + dy) * width + (x + dx)] {
                        all = false
                    }
                }
                eroded[i] = all
            }
        }
        var dilated = [Bool](repeating: false, count: mask.count)
        for y in 0..<(height - 1) {
            for x in 0..<(width - 1) {
                var any = false
                for dy in -1...1 {
                    let yy = y + dy
                    guard yy >= 1, yy < height - 1 else { continue }
                    for dx in -1...1 {
                        let xx = x + dx
                        guard xx >= 1, xx < width - 1 else { continue }
                        if eroded[yy * width + xx] { any = true }
                    }
                }
                if any { dilated[y * width + x] = true }
            }
        }
        return dilated
    }

    private static func components(_ mask: [Bool], width: Int, height: Int) -> [Component] {
        guard width > 2, height > 2, mask.count == width * height else { return [] }
        var visited = [Bool](repeating: false, count: mask.count)
        var out: [Component] = []
        var stack: [Int] = []
        stack.reserveCapacity(1024)

        for start in 0..<mask.count where mask[start] && !visited[start] {
            var area = 0
            var minX = width
            var maxX = 0
            var minY = height
            var maxY = 0
            stack.removeAll(keepingCapacity: true)
            stack.append(start)
            visited[start] = true

            while let i = stack.popLast() {
                let x = i % width
                let y = i / width
                area += 1
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }

                if x > 0 {
                    let j = i - 1
                    if mask[j] && !visited[j] { visited[j] = true; stack.append(j) }
                }
                if x < width - 1 {
                    let j = i + 1
                    if mask[j] && !visited[j] { visited[j] = true; stack.append(j) }
                }
                if y > 0 {
                    let j = i - width
                    if mask[j] && !visited[j] { visited[j] = true; stack.append(j) }
                }
                if y < height - 1 {
                    let j = i + width
                    if mask[j] && !visited[j] { visited[j] = true; stack.append(j) }
                }
            }

            out.append(Component(
                area: area,
                box: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            ))
        }
        return out
    }

    private static func distanceToBox(_ point: CGPoint, _ box: CGRect) -> CGFloat {
        let dx = max(box.minX - point.x, max(0, point.x - box.maxX))
        let dy = max(box.minY - point.y, max(0, point.y - box.maxY))
        return (dx * dx + dy * dy).squareRoot()
    }

    // MARK: - k-means (deterministic)

    // Seeded by lightness min / median / max instead of random centres, so the
    // same shirt samples the same clusters every time. Eight passes, coverage
    // floor 15%. A cluster mean with no members keeps its old centre.
    private static func kMeans(_ input: [ColourLab], k: Int, minCoverage: Float) -> [ColourCluster] {
        guard !input.isEmpty else { return [] }
        var samples = input
        if samples.count > 6000 {
            let stride = samples.count / 6000 + 1
            var reduced: [ColourLab] = []
            reduced.reserveCapacity(samples.count / stride + 1)
            var i = 0
            while i < samples.count {
                reduced.append(samples[i])
                i += stride
            }
            samples = reduced
        }

        let actualK = min(k, max(1, samples.count / 16))
        if actualK <= 1 {
            let mean = meanLab(samples)
            return [ColourCluster(l: mean.l, a: mean.a, b: mean.b, weight: 1)]
        }

        let sorted = samples.sorted { $0.l < $1.l }
        var centres: [ColourLab] = [sorted[0], sorted[sorted.count / 2], sorted[sorted.count - 1]]
        if actualK > centres.count { centres.append(sorted[sorted.count / 3]) }
        centres = Array(centres.prefix(actualK))
        for i in 1..<centres.count where ColourLab.deltaE(centres[i], centres[0]) < 0.5 {
            centres[i].a += Float(i) * 0.75
            centres[i].b -= Float(i) * 0.75
        }

        var counts = [Int](repeating: 0, count: centres.count)
        for _ in 0..<8 {
            var sums = [(Float, Float, Float)](repeating: (0, 0, 0), count: centres.count)
            counts = [Int](repeating: 0, count: centres.count)
            for sample in samples {
                var best = 0
                var bestD = Float.greatestFiniteMagnitude
                for c in centres.indices {
                    let d = ColourLab.deltaE2(sample, centres[c])
                    if d < bestD {
                        bestD = d
                        best = c
                    }
                }
                counts[best] += 1
                sums[best].0 += sample.l
                sums[best].1 += sample.a
                sums[best].2 += sample.b
            }
            for c in centres.indices where counts[c] > 0 {
                let n = Float(counts[c])
                centres[c] = ColourLab(
                    l: sums[c].0 / n,
                    a: sums[c].1 / n,
                    b: sums[c].2 / n
                )
            }
        }

        let total = Float(samples.count)
        var clusters: [ColourCluster] = []
        for c in centres.indices where counts[c] > 0 {
            let coverage = Float(counts[c]) / total
            guard coverage >= minCoverage else { continue }
            clusters.append(ColourCluster(
                l: centres[c].l,
                a: centres[c].a,
                b: centres[c].b,
                weight: coverage
            ))
        }
        if clusters.isEmpty,
           let best = counts.indices.max(by: { counts[$0] < counts[$1] }),
           counts[best] > 0 {
            let coverage = Float(counts[best]) / total
            clusters.append(ColourCluster(
                l: centres[best].l,
                a: centres[best].a,
                b: centres[best].b,
                weight: coverage
            ))
        }
        return clusters.sorted { $0.weight > $1.weight }
    }

    private static func meanLab(_ samples: [ColourLab]) -> ColourLab {
        var l: Float = 0
        var a: Float = 0
        var b: Float = 0
        for sample in samples {
            l += sample.l
            a += sample.a
            b += sample.b
        }
        let n = Float(max(1, samples.count))
        return ColourLab(l: l / n, a: a / n, b: b / n)
    }

    // MARK: - person instances

    private struct PersonInstance {
        let label: UInt8
        let box: CGRect
    }

    private struct PersonLayer {
        let width: Int
        let height: Int
        let labels: [UInt8]
        let instances: [PersonInstance]
    }

    private static func personLayer(in image: CGImage) -> PersonLayer? {
        if #available(iOS 17.0, *) {
            let request = VNGeneratePersonInstanceMaskRequest()
            do {
                try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
                    .perform([request])
            } catch {
                Diag.log("colour instance fail \(error.localizedDescription)")
                return segmentationLayer(image: image)
            }
            if let observation = request.results?.first {
                return readLayer(observation.instanceMask)
            }
            return segmentationLayer(image: image)
        }
        return segmentationLayer(image: image)
    }

    private static func readLayer(_ buffer: CVPixelBuffer) -> PersonLayer? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer), width > 8, height > 8 else {
            return nil
        }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var labels = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = ptr.advanced(by: y * stride)
            for x in 0..<width {
                labels[y * width + x] = row[x]
            }
        }

        var stats: [UInt8: (count: Int, minX: Int, minY: Int, maxX: Int, maxY: Int)] = [:]
        for y in 0..<height {
            for x in 0..<width {
                let label = labels[y * width + x]
                guard label > 0 else { continue }
                if var s = stats[label] {
                    s.count += 1
                    if x < s.minX { s.minX = x }
                    if x > s.maxX { s.maxX = x }
                    if y < s.minY { s.minY = y }
                    if y > s.maxY { s.maxY = y }
                    stats[label] = s
                } else {
                    stats[label] = (1, x, y, x, y)
                }
            }
        }
        let instances = stats.map { key, value in
            PersonInstance(
                label: key,
                box: CGRect(
                    x: value.minX,
                    y: value.minY,
                    width: value.maxX - value.minX + 1,
                    height: value.maxY - value.minY + 1
                )
            )
        }.filter { $0.box.width >= 8 && $0.box.height >= 8 }
        guard !instances.isEmpty else { return nil }
        return PersonLayer(width: width, height: height, labels: labels, instances: instances)
    }

    private static func segmentationLayer(image: CGImage) -> PersonLayer? {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        do {
            try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
                .perform([request])
        } catch {
            Diag.log("colour segmentation fail \(error.localizedDescription)")
            return nil
        }
        guard let buffer = request.results?.first?.pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer), width > 8, height > 8 else {
            return nil
        }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var labels = [UInt8](repeating: 0, count: width * height)
        var minX = width
        var maxX = 0
        var minY = height
        var maxY = 0
        for y in 0..<height {
            let row = ptr.advanced(by: y * stride)
            for x in 0..<width where row[x] > 127 {
                labels[y * width + x] = 255
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let box = CGRect(
            x: minX,
            y: minY,
            width: maxX - minX + 1,
            height: maxY - minY + 1
        )
        return PersonLayer(
            width: width,
            height: height,
            labels: labels,
            instances: [PersonInstance(label: 255, box: box)]
        )
    }

    // MARK: - human check

    // The live gate. Human rectangles first: they are the cheap answer and the
    // one that rejects a shirt-coloured poster. Instance mask only when Vision
    // found no rectangle at all. Below 60 px in the original image the caller
    // skips this, because Vision cannot see a person that small.
    private static func personCheck(_ image: CGImage, aim: CGPoint) -> (inside: Bool, used: String, box: CGRect?) {
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        let rectangles = VNDetectHumanRectanglesRequest()
        rectangles.upperBodyOnly = false
        do {
            try handler.perform([rectangles])
        } catch {
            return (false, "failed", nil)
        }
        let boxes: [CGRect] = (rectangles.results ?? []).map { observation in
            let bb = observation.boundingBox
            return CGRect(
                x: bb.minX * CGFloat(image.width),
                y: (1 - bb.maxY) * CGFloat(image.height),
                width: bb.width * CGFloat(image.width),
                height: bb.height * CGFloat(image.height)
            )
        }
        if let best = boxes.first(where: { $0.insetBy(dx: -2, dy: -2).contains(aim) }) {
            return (true, "rectangle", best)
        }
        if !boxes.isEmpty {
            return (false, "rectangle", nil)
        }

        if #available(iOS 17.0, *) {
            let request = VNGeneratePersonInstanceMaskRequest()
            do {
                try handler.perform([request])
            } catch {
                return (false, "failed", nil)
            }
            if let observation = request.results?.first {
                let hit = maskHit(observation.instanceMask, aim: aim, imageSize: CGSize(width: image.width, height: image.height))
                return (hit.inside, "instance", hit.box)
            }
        }

        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        do {
            try handler.perform([request])
        } catch {
            return (false, "failed", nil)
        }
        guard let buffer = request.results?.first?.pixelBuffer else {
            return (false, "failed", nil)
        }
        let hit = segmentationHit(buffer, aim: aim, imageSize: CGSize(width: image.width, height: image.height))
        return (hit.inside, "segmentation", hit.box)
    }

    private static func maskHit(_ buffer: CVPixelBuffer, aim: CGPoint, imageSize: CGSize) -> (inside: Bool, box: CGRect?) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer), width > 4, height > 4 else {
            return (false, nil)
        }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let mx = Int(aim.x / max(1, imageSize.width) * CGFloat(width))
        let my = Int(aim.y / max(1, imageSize.height) * CGFloat(height))
        guard mx >= 0, mx < width, my >= 0, my < height else { return (false, nil) }
        let label = ptr[my * stride + mx]
        guard label > 0 else { return (false, nil) }

        var minX = width
        var maxX = 0
        var minY = height
        var maxY = 0
        for y in 0..<height {
            let row = ptr.advanced(by: y * stride)
            for x in 0..<width where row[x] == label {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return (false, nil) }
        let sx = imageSize.width / CGFloat(max(1, width))
        let sy = imageSize.height / CGFloat(max(1, height))
        return (true, CGRect(
            x: CGFloat(minX) * sx,
            y: CGFloat(minY) * sy,
            width: CGFloat(maxX - minX + 1) * sx,
            height: CGFloat(maxY - minY + 1) * sy
        ))
    }

    private static func segmentationHit(_ buffer: CVPixelBuffer, aim: CGPoint, imageSize: CGSize) -> (inside: Bool, box: CGRect?) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer), width > 4, height > 4 else {
            return (false, nil)
        }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let mx = Int(aim.x / max(1, imageSize.width) * CGFloat(width))
        let my = Int(aim.y / max(1, imageSize.height) * CGFloat(height))
        guard mx >= 0, mx < width, my >= 0, my < height else { return (false, nil) }
        guard ptr[my * stride + mx] > 127 else { return (false, nil) }

        var minX = width
        var maxX = 0
        var minY = height
        var maxY = 0
        for y in 0..<height {
            let row = ptr.advanced(by: y * stride)
            for x in 0..<width where row[x] > 127 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return (false, nil) }
        let sx = imageSize.width / CGFloat(max(1, width))
        let sy = imageSize.height / CGFloat(max(1, height))
        return (true, CGRect(
            x: CGFloat(minX) * sx,
            y: CGFloat(minY) * sy,
            width: CGFloat(maxX - minX + 1) * sx,
            height: CGFloat(maxY - minY + 1) * sy
        ))
    }

    // MARK: - mask preview

    private static func image(for mask: [Bool]) -> CGImage? {
        let n = side
        guard mask.count == n * n else { return nil }
        var bytes = [UInt8](repeating: 0, count: n * n * 4)
        for i in 0..<(n * n) where mask[i] {
            bytes[i * 4] = 220
            bytes[i * 4 + 1] = 255
            bytes[i * 4 + 2] = 232
            bytes[i * 4 + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: n,
            height: n,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: n * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
