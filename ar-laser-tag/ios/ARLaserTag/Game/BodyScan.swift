import Foundation
import ARKit
import Combine
import CoreVideo
import UIKit
import simd

// The body scan. The player props the iPad up, stands 2–3 m in front of it,
// and turns their front to the camera, then their back. ARKit feature points
// that fall inside the person-segmentation mask are kept, and the cross-section
// of that cloud becomes the player's hit volume. Runs on the existing session —
// no second ARKit session, no config swap between phases.
//
// Why this exists: the iPad pose alone says where a player stands, not how wide
// they are. Without a body volume, the hit test degenerates into a sphere around
// the device and every stray shot lands.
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
    private var points: [SIMD3<Float>] = []       // inside the person mask
    private var loosePoints: [SIMD3<Float>] = []  // fall back: anything close
    private var startedAt = Date()
    private var frameTick = 0

    // Timeline, seconds from start.
    private let countdownSeconds = 3.0
    private let passSeconds = 8.0
    private let turnSeconds = 4.0
    private var totalSeconds: Double { countdownSeconds + passSeconds * 2 + turnSeconds }

    private let maxPoints = 40_000

    // MARK: control

    func begin(with ar: ARController) {
        self.ar = ar
        points.removeAll(keepingCapacity: true)
        loosePoints.removeAll(keepingCapacity: true)
        frameTick = 0
        pointCount = 0
        progress = 0
        sample = nil
        message = ""
        startedAt = Date()
        stage = .countdown
        Diag.log("scan begin")
        ar.setSegmentation(true)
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
        // 30 Hz is plenty; the cloud fills fast and we do not want to spend the
        // whole scan walking 5k points per frame.
        guard frameTick % 2 == 0 else { return }

        let camera = frame.camera
        let camPos = SIMD3<Float>(
            camera.transform.columns.3.x,
            camera.transform.columns.3.y,
            camera.transform.columns.3.z
        )
        // 4:3 rear camera in landscape, matching the AR view.
        let viewport = CGSize(width: 1000, height: 750)

        var maskBase: UnsafeMutableRawPointer?
        var maskWidth = 0
        var maskHeight = 0
        var maskRowBytes = 0
        let mask = frame.segmentationMask
        if let mask {
            CVPixelBufferLockBaseAddress(mask, .readOnly)
            maskBase = CVPixelBufferGetBaseAddress(mask)
            maskWidth = CVPixelBufferGetWidth(mask)
            maskHeight = CVPixelBufferGetHeight(mask)
            maskRowBytes = CVPixelBufferGetBytesPerRow(mask)
        }
        defer {
            if let mask {
                CVPixelBufferUnlockBaseAddress(mask, .readOnly)
            }
        }

        let cloud = frame.rawFeaturePoints?.points ?? []
        for point in cloud {
            let offset = point - camPos
            let distance = simd_length(offset)
            guard distance > 0.5, distance < 5.0 else { continue }

            if loosePoints.count < maxPoints {
                loosePoints.append(point)
            }

            if let base = maskBase, maskWidth > 0, maskHeight > 0 {
                let projected = camera.projectPoint(point, orientation: .landscapeRight, viewportSize: viewport)
                let nx = Float(projected.x / viewport.width)
                let ny = Float(projected.y / viewport.height)
                guard nx > 0, nx < 1, ny > 0, ny < 1 else { continue }
                let mx = min(maskWidth - 1, max(0, Int(nx * Float(maskWidth))))
                let my = min(maskHeight - 1, max(0, Int(ny * Float(maskHeight))))
                let value = base.advanced(by: my * maskRowBytes + mx)
                    .assumingMemoryBound(to: UInt8.self).pointee
                guard value > 128 else { continue }
                if points.count < maxPoints {
                    points.append(point)
                }
            }
        }

        let total = points.isEmpty ? loosePoints.count : points.count
        if total != pointCount {
            pointCount = total
        }
    }

    // MARK: finish + fit

    private func finish(cancelled: Bool) {
        ar?.onFrame = nil
        // Leaving the frame callback before touching the session config.
        DispatchQueue.main.async { [weak self] in
            self?.ar?.setSegmentation(false)
        }

        if cancelled {
            Diag.log("scan cancel")
            stage = .idle
            points.removeAll()
            loosePoints.removeAll()
            pointCount = 0
            progress = 0
            return
        }

        let captured = fit(points) ?? fit(loosePoints)
        if let captured {
            sample = captured
            stage = .result
            message = ""
            Diag.log("scan ok w=\(captured.shoulderWidth) d=\(captured.chestDepth) h=\(captured.height) masked=\(points.count) loose=\(loosePoints.count)")
        } else {
            sample = nil
            stage = .result
            message = "Not enough of you in view. Stand 2–3 m back, full body in frame, then scan again."
            Diag.log("scan empty masked=\(points.count) loose=\(loosePoints.count)")
        }
        progress = 1
    }

    // Fit a torso cross-section from the cloud: principal axis across the
    // shoulders gives width, the minor axis gives chest depth.
    private func fit(_ cloud: [SIMD3<Float>]) -> BodyProfile? {
        guard cloud.count >= 150 else { return nil }

        let ys = cloud.map { $0.y }
        let yLo = percentile(ys, 0.15)
        let yHi = percentile(ys, 0.85)
        let band = cloud.filter { $0.y >= yLo && $0.y <= yHi }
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
