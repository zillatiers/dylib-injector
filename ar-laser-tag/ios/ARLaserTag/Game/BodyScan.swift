import Foundation
import ARKit
import Combine
import simd

// The body scan. The player props the iPad up, stands 2–3 m in front of it,
// turns their front to the camera, then their back. ARKit feature points that
// sit inside a forward cone and close to the camera are kept; the cross-section
// of the densest cluster becomes the player's hit volume. Runs on the existing
// session — no second ARKit session, no config swap between phases, no
// person-segmentation semantics (not in the current SDK).
//
// Why this exists: the iPad pose alone says where a player stands, not how wide
// they are. Without a measured body, the hit test degenerates into a sphere
// around the device and every stray shot lands.
final class BodyScanController: ObservableObject {
    enum Stage: Equatable {
        case idle
        case countdown
        case front
        case turn
        case back
        case result
    }

    @Published var stage: Stage = .idle
    @Published var progress: Double = 0
    @Published var pointCount: Int = 0
    @Published var sample: BodyProfile?
    @Published var message: String = ""

    private weak var ar: ARController?
    private var points: [SIMD3<Float>] = []
    private var cameraOrigin = SIMD3<Float>(repeating: 0)
    private var cameraForward = SIMD3<Float>(0, 0, -1)
    private var startedAt = Date()
    private var frameTick = 0

    // Timeline, seconds from start.
    private let countdownSeconds = 3.0
    private let passSeconds = 8.0
    private let turnSeconds = 4.0
    private var totalSeconds: Double { countdownSeconds + passSeconds * 2 + turnSeconds }

    private let maxPoints = 60_000

    // MARK: control

    func begin(with ar: ARController) {
        self.ar = ar
        points.removeAll(keepingCapacity: true)
        frameTick = 0
        pointCount = 0
        progress = 0
        sample = nil
        message = ""
        startedAt = Date()
        stage = .countdown
        Diag.log("scan begin")
        ar.onFrame = { [weak self] frame in
            self?.consume(frame)
        }
    }

    func cancel() {
        finish(cancelled: true)
    }

    // MARK: timeline

    private func consume(_ frame: ARFrame) {
        let elapsed = Date().timeIntervalSince(startedAt)
        let frontStart = countdownSeconds
        let turnStart = countdownSeconds + passSeconds
        let backStart = turnStart + turnSeconds
        let done = backStart + passSeconds

        switch stage {
        case .countdown:
            if elapsed >= frontStart {
                stage = .front
                message = "FRONT PASS — turn slowly left and right"
            }
        case .front:
            harvest(frame)
            if elapsed >= turnStart {
                stage = .turn
                message = "TURN AROUND — put your back to the iPad"
            }
        case .turn:
            if elapsed >= backStart {
                stage = .back
                message = "BACK PASS — turn slowly left and right"
            }
        case .back:
            harvest(frame)
            if elapsed >= done {
                finish(cancelled: false)
                return
            }
        case .idle, .result:
            return
        }

        let p = min(1, max(0, elapsed / totalSeconds))
        if abs(p - progress) > 0.01 {
            progress = p
        }
    }

    // MARK: point capture

    private func harvest(_ frame: ARFrame) {
        frameTick += 1
        // 30 Hz is plenty; the cloud fills fast and we do not want to walk
        // five thousand points per frame.
        guard frameTick % 2 == 0 else { return }

        let camera = frame.camera
        let t = camera.transform
        let origin = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let rawForward = SIMD3<Float>(-t.columns.2.x, -t.columns.2.y, -t.columns.2.z)
        var flatForward = SIMD3<Float>(rawForward.x, 0, rawForward.z)
        if simd_length(flatForward) < 0.001 { flatForward = SIMD3<Float>(0, 0, -1) }
        flatForward = simd_normalize(flatForward)

        cameraOrigin = origin
        cameraForward = flatForward

        let cloud = frame.rawFeaturePoints?.points ?? []
        for point in cloud {
            let offset = point - origin
            let distance = simd_length(offset)
            guard distance > 0.6, distance < 4.5 else { continue }

            // Forward cone: the player stands in front of the propped iPad.
            let flat = SIMD3<Float>(offset.x, 0, offset.z)
            let flatLength = simd_length(flat)
            guard flatLength > 0.2 else { continue }
            let alignment = simd_dot(flat / flatLength, flatForward)
            guard alignment > 0.76 else { continue }   // about ±40°

            // Human height band around the camera.
            guard abs(offset.y) < 1.9 else { continue }

            points.append(point)
            if points.count >= maxPoints { break }
        }

        if pointCount != points.count {
            pointCount = points.count
        }
    }

    // MARK: finish + fit

    private func finish(cancelled: Bool) {
        ar?.onFrame = nil

        if cancelled {
            Diag.log("scan cancel")
            stage = .idle
            points.removeAll()
            pointCount = 0
            progress = 0
            return
        }

        let captured = fit(points)
        if let captured {
            sample = captured
            stage = .result
            message = ""
            Diag.log("scan ok w=\(captured.shoulderWidth) d=\(captured.chestDepth) h=\(captured.height) pts=\(points.count)")
        } else {
            sample = nil
            stage = .result
            message = "Not enough of you in view. Stand 2–3 m back, full body in frame, then scan again."
            Diag.log("scan empty pts=\(points.count)")
        }
        progress = 1
    }

    // Keep the nearest dense cluster: the person stands closer to the propped
    // iPad than the wall behind them, so a distance percentile plus a horizontal
    // recentre strips the room out of the cloud.
    private func focus(_ cloud: [SIMD3<Float>]) -> [SIMD3<Float>] {
        let distances = cloud.map { simd_length($0 - cameraOrigin) }.sorted()
        let cutoffIndex = min(distances.count - 1, Int(Double(distances.count) * 0.45))
        let cutoff = distances[cutoffIndex] + 0.9
        var near = cloud.filter { simd_length($0 - cameraOrigin) <= cutoff }
        guard near.count >= 100 else { return near }

        let xs = near.map { $0.x }.sorted()
        let zs = near.map { $0.z }.sorted()
        let centerX = xs[xs.count / 2]
        let centerZ = zs[zs.count / 2]
        near = near.filter { abs($0.x - centerX) < 0.8 && abs($0.z - centerZ) < 0.8 }
        return near
    }

    // Fit a torso cross-section from the cloud: principal axis across the
    // shoulders gives width, the minor axis gives chest depth.
    private func fit(_ cloud: [SIMD3<Float>]) -> BodyProfile? {
        guard cloud.count >= 150 else { return nil }
        let focused = focus(cloud)
        guard focused.count >= 120 else { return nil }

        let ys = focused.map { $0.y }
        let yLo = percentile(ys, 0.15)
        let yHi = percentile(ys, 0.85)
        let band = focused.filter { $0.y >= yLo && $0.y <= yHi }
        guard band.count >= 100 else { return nil }

        var cx: Float = 0
        var cz: Float = 0
        for p in band {
            cx += p.x
            cz += p.z
        }
        cx /= Float(band.count)
        cz /= Float(band.count)

        var xx: Float = 0
        var zz: Float = 0
        var xz: Float = 0
        for p in band {
            let dx = p.x - cx
            let dz = p.z - cz
            xx += dx * dx
            zz += dz * dz
            xz += dx * dz
        }
        let n = Float(band.count)
        xx /= n
        zz /= n
        xz /= n

        let theta = 0.5 * atan2(2 * xz, xx - zz)
        let ax = cos(theta)
        let az = sin(theta)

        var along = [Float]()
        var across = [Float]()
        along.reserveCapacity(band.count)
        across.reserveCapacity(band.count)
        for p in band {
            let dx = p.x - cx
            let dz = p.z - cz
            along.append(dx * ax + dz * az)
            across.append(-dx * az + dz * ax)
        }

        // p10..p90 spans about 80% of a roughly uniform cross-section; scale up.
        let width = (percentile(along, 0.90) - percentile(along, 0.10)) * 1.15
        let depth = (percentile(across, 0.90) - percentile(across, 0.10)) * 1.15
        // A propped camera usually misses the feet, so lift the vertical extent.
        let span = percentile(ys, 0.95) - percentile(ys, 0.05)

        return BodyProfile(
            height: min(2.05, max(1.25, span + 0.35)),
            shoulderWidth: min(0.70, max(0.30, width)),
            chestDepth: min(0.45, max(0.16, depth)),
            scanned: true
        )
    }

    private func percentile(_ values: [Float], _ p: Double) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
        return sorted[index]
    }
}
