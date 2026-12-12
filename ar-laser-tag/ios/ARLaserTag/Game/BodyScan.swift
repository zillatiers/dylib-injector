import Foundation
import ARKit
import Combine
import simd

// The body scan. Two modes, same capture path:
//
//  • SELF  — prop the iPad up, stand 2–3 m in front of it, sweep front then
//    back. Used when a player is alone or wants to rescan their own volume.
//  • PAIRED — another player stands still and the scanner walks around them
//    with the camera. The target's iPad pose (shared through ARKit
//    collaboration) says exactly where their body is in the world, so the
//    feature-point cloud is clipped to a cylinder around that pose and the
//    room never contaminates the fit.
//
// Why this exists: the iPad pose alone says where a player stands, not how
// wide they are. Without a measured body, the hit test degenerates into a
// sphere around the other iPad and every stray shot lands.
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
    // Paired mode only: is the target's pose fresh enough to capture against,
    // and how far away is their device.
    @Published var targetLocked = false
    @Published var targetDistance: Float = 0

    private weak var ar: ARController?
    private weak var game: GameModel?
    private var target: ScanTarget?
    private var paired = false

    private var points: [SIMD3<Float>] = []
    private var cameraOrigin = SIMD3<Float>(repeating: 0)
    private var cameraForward = SIMD3<Float>(0, 0, -1)
    private var startedAt = Date()
    private var frameTick = 0

    // Timeline, seconds from start. A paired scan is one continuous orbit
    // instead of a front/back turn.
    private let countdownSeconds = 3.0
    private let passSeconds = 8.0
    private let pairedPassSeconds = 12.0
    private let turnSeconds = 4.0
    private var totalSeconds: Double {
        paired ? countdownSeconds + pairedPassSeconds
               : countdownSeconds + passSeconds * 2 + turnSeconds
    }

    private let maxPoints = 60_000

    // MARK: control

    func begin(with ar: ARController, game: GameModel, target: ScanTarget?) {
        self.ar = ar
        self.game = game
        self.target = target
        paired = target != nil && target?.id != game.myID

        points.removeAll(keepingCapacity: true)
        frameTick = 0
        emit { [weak self] in
            guard let self else { return }
            self.pointCount = 0
            self.progress = 0
            self.sample = nil
            self.stage = .countdown
            self.targetLocked = false
            self.targetDistance = 0
            self.message = self.paired
                ? "GET \(self.target?.name.uppercased() ?? "THEM") IN FRAME"
                : "STAND 2–3 m IN FRONT OF THE iPAD"
        }
        startedAt = Date()
        Diag.log("scan begin paired=\(paired) target=\(target?.name ?? "self")")

        ar.onFrame = { [weak self] frame in
            self?.consume(frame)
        }
    }

    func cancel() {
        finish(cancelled: true)
    }

    // MARK: publishing

    // ARSessionDelegate calls arrive off the main thread; @Published must not.
    private func emit(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    // MARK: timeline

    private func consume(_ frame: ARFrame) {
        let elapsed = Date().timeIntervalSince(startedAt)

        if paired {
            if stage == .countdown, elapsed >= countdownSeconds {
                let name = target?.name.uppercased() ?? "TARGET"
                emit { [weak self] in
                    self?.stage = .front
                    self?.message = "SCANNING \(name) — walk around them slowly"
                }
            }
            if stage == .front || stage == .back {
                harvest(frame)
                if elapsed >= countdownSeconds + pairedPassSeconds {
                    finish(cancelled: false)
                    return
                }
            }
        } else {
            let frontStart = countdownSeconds
            let turnStart = countdownSeconds + passSeconds
            let backStart = turnStart + turnSeconds
            let done = backStart + passSeconds

            switch stage {
            case .countdown:
                if elapsed >= frontStart {
                    emit { [weak self] in
                        self?.stage = .front
                        self?.message = "FRONT PASS — turn slowly left and right"
                    }
                }
            case .front:
                harvest(frame)
                if elapsed >= turnStart {
                    emit { [weak self] in
                        self?.stage = .turn
                        self?.message = "TURN AROUND — put your back to the iPad"
                    }
                }
            case .turn:
                if elapsed >= backStart {
                    emit { [weak self] in
                        self?.stage = .back
                        self?.message = "BACK PASS — turn slowly left and right"
                    }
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
        }

        let p = min(1, max(0, elapsed / totalSeconds))
        if abs(p - progress) > 0.01 {
            emit { [weak self] in self?.progress = p }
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

        if paired {
            guard let game, let id = target?.id,
                  let pose = game.livePose(id, maxAge: 2.0) else {
                if targetLocked {
                    emit { [weak self] in self?.targetLocked = false }
                }
                return
            }
            let device = SIMD3<Float>(
                pose.columns.3.x,
                pose.columns.3.y,
                pose.columns.3.z
            )
            let toTarget = simd_length(device - origin)
            if !targetLocked {
                emit { [weak self] in self?.targetLocked = true }
            }
            let shownDistance = Float((toTarget * 10).rounded() / 10)
            if abs(shownDistance - targetDistance) > 0.05 {
                emit { [weak self] in self?.targetDistance = shownDistance }
            }

            // Clip to a cylinder around the target's iPad. Their body trails
            // behind the device and is roughly half a metre wide, so 0.95 m
            // of horizontal radius keeps the person and drops the walls.
            for point in cloud {
                let offset = point - device
                let horizontal = sqrt(offset.x * offset.x + offset.z * offset.z)
                guard horizontal < 0.95 else { continue }
                guard offset.y > -1.15, offset.y < 0.70 else { continue }

                let distance = simd_length(point - origin)
                guard distance > 0.8 else { continue }
                guard abs(distance - toTarget) < 0.70 else { continue }

                points.append(point)
                if points.count >= maxPoints { break }
            }
        } else {
            if targetLocked {
                emit { [weak self] in self?.targetLocked = false }
            }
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
        }

        if pointCount != points.count {
            let count = points.count
            emit { [weak self] in self?.pointCount = count }
        }
    }

    // MARK: finish + fit

    private func finish(cancelled: Bool) {
        ar?.onFrame = nil

        if cancelled {
            Diag.log("scan cancel")
            emit { [weak self] in
                guard let self else { return }
                self.stage = .idle
                self.pointCount = 0
                self.progress = 0
                self.targetLocked = false
                self.targetDistance = 0
                self.message = ""
            }
            points.removeAll()
            return
        }

        let captured = fit(points)
        let name = target?.name ?? "you"
        if let captured {
            emit { [weak self] in
                guard let self else { return }
                self.sample = captured
                self.stage = .result
                self.message = ""
                self.progress = 1
            }
            Diag.log("scan ok target=\(name) w=\(captured.shoulderWidth) d=\(captured.chestDepth) h=\(captured.height) pts=\(points.count)")
        } else {
            let hint = paired
                ? "Could not see \(name)'s body. Get within 1.5–3 m, keep their whole body in frame, and orbit slowly."
                : "Not enough of you in view. Stand 2–3 m back, full body in frame, then scan again."
            emit { [weak self] in
                guard let self else { return }
                self.sample = nil
                self.stage = .result
                self.message = hint
                self.progress = 1
            }
            Diag.log("scan empty target=\(name) pts=\(points.count)")
        }
    }

    // Self-scan only: keep the nearest dense cluster, since the person stands
    // closer to the propped iPad than the wall behind them.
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
        // Paired captures are already clipped around the target, so the
        // room-stripping recentre would only throw good points away.
        let focused = paired ? cloud : focus(cloud)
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
        // A capture usually misses the feet, so lift the vertical extent.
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
