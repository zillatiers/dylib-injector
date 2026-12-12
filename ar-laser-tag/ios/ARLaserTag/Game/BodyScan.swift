import Foundation
import ARKit
import Combine
import UIKit
import simd

// Body capture, photo edition.
//
// The old scan walked an AR feature-point cloud and fitted a torso cross
// section. It produced four numbers and nothing a human could check, and it
// never modelled where the body actually was relative to the iPad. This one
// takes three real photographs — front, back, face — and has Vision measure the
// person in them: a segmentation mask gives the silhouette, the mask rows give
// shoulder and hip widths, and the known distance to the subject converts
// pixels to metres. The torso pixels are clustered for the dominant clothing
// colour, front and back.
//
// SELF  — prop the iPad up, stand 2–3 m in front of it, front pass then back.
// PAIRED — another player stands still and the scanner walks around them. Their
//          iPad pose (shared through ARKit collaboration) supplies the exact
//          distance, which is what makes the photograph metrically true.
final class BodyScanController: ObservableObject {
    enum Stage: Equatable {
        case idle
        case countdown
        case front
        case turn
        case back
        case analyzing
        case result
    }

    @Published var stage: Stage = .idle
    @Published var progress: Double = 0
    @Published var sample: BodyProfile?
    @Published var message: String = ""
    // Paired mode only: is the target's pose fresh enough to capture against,
    // and how far away is their device.
    @Published var targetLocked = false
    @Published var targetDistance: Float = 0

    // The real photographs, captured from the live camera during the passes.
    @Published var frontPhoto: UIImage?
    @Published var backPhoto: UIImage?
    @Published var facePhoto: UIImage?
    // What the analyser actually managed to measure.
    @Published var analysisNote = ""

    private weak var ar: ARController?
    private weak var game: GameModel?
    private var target: ScanTarget?
    private var paired = false

    // Thread-confined copies: the AR delegate reads these while the UI thread
    // writes the @Published mirrors.
    private var frontRaw: UIImage?
    private var backRaw: UIImage?
    private var frontMPP: Float?

    private var cameraOrigin = SIMD3<Float>(repeating: 0)
    private var startedAt = Date()

    // Timeline, seconds from start. A paired scan is one orbit; a self scan is
    // a front pass, a turn, then a back pass.
    private let countdownSeconds = 3.0
    private let passSeconds = 6.0
    private let pairedPassSeconds = 12.0
    private let turnSeconds = 4.0
    private var totalSeconds: Double {
        paired ? countdownSeconds + pairedPassSeconds
               : countdownSeconds + passSeconds * 2 + turnSeconds
    }

    // MARK: control

    func begin(with ar: ARController, game: GameModel, target: ScanTarget?) {
        self.ar = ar
        self.game = game
        self.target = target
        paired = target != nil && target?.id != game.myID

        frontRaw = nil
        backRaw = nil
        frontMPP = nil

        emit { [weak self] in
            guard let self else { return }
            self.progress = 0
            self.sample = nil
            self.frontPhoto = nil
            self.backPhoto = nil
            self.facePhoto = nil
            self.analysisNote = ""
            self.stage = .countdown
            self.targetLocked = false
            self.targetDistance = 0
            self.message = self.paired
                ? "GET \(self.target?.name.uppercased() ?? "THEM") IN FRAME"
                : "STAND 2–3 m IN FRONT OF THE iPAD"
        }
        startedAt = Date()
        Diag.log("photo scan begin paired=\(paired) target=\(target?.name ?? "self")")

        ar.onFrame = { [weak self] frame in
            self?.consume(frame)
        }
    }

    func cancel() {
        ar?.onFrame = nil
        frontRaw = nil
        backRaw = nil
        frontMPP = nil
        emit { [weak self] in
            guard let self else { return }
            self.stage = .idle
            self.progress = 0
            self.targetLocked = false
            self.targetDistance = 0
            self.frontPhoto = nil
            self.backPhoto = nil
            self.facePhoto = nil
            self.message = ""
        }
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
        let t = frame.camera.transform
        cameraOrigin = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)

        if paired {
            if stage == .countdown, elapsed >= countdownSeconds {
                let name = target?.name.uppercased() ?? "TARGET"
                emit { [weak self] in
                    self?.stage = .front
                    self?.message = "SCANNING \(name) — walk around them slowly"
                }
            }
            if stage == .front || stage == .back {
                updateLock()
                if elapsed >= countdownSeconds + pairedPassSeconds * 0.20 {
                    capture(.front, frame)
                }
                if elapsed >= countdownSeconds + pairedPassSeconds * 0.66 {
                    capture(.back, frame)
                }
                if elapsed >= countdownSeconds + pairedPassSeconds {
                    finish()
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
                        self?.message = "FRONT PHOTO — fit your body in the outline"
                    }
                }
            case .front:
                if elapsed >= frontStart + passSeconds * 0.35 {
                    capture(.front, frame)
                }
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
                        self?.message = "BACK PHOTO — fit your body in the outline"
                    }
                }
            case .back:
                if elapsed >= backStart + passSeconds * 0.35 {
                    capture(.back, frame)
                }
                if elapsed >= done {
                    finish()
                    return
                }
            case .idle, .analyzing, .result:
                return
            }
        }

        let p = min(1, max(0, elapsed / totalSeconds))
        if abs(p - progress) > 0.01 {
            emit { [weak self] in self?.progress = p }
        }
    }

    private func updateLock() {
        guard let game, let id = target?.id, let pose = game.livePose(id, maxAge: 2.0) else {
            if targetLocked { emit { [weak self] in self?.targetLocked = false } }
            return
        }
        if !targetLocked { emit { [weak self] in self?.targetLocked = true } }
        let device = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let shown = Float((simd_length(device - cameraOrigin) * 10).rounded() / 10)
        if abs(shown - targetDistance) > 0.05 {
            emit { [weak self] in self?.targetDistance = shown }
        }
    }

    // MARK: capture

    private func capture(_ kind: BodyPhotoKind, _ frame: ARFrame) {
        switch kind {
        case .front: if frontRaw != nil { return }
        case .back: if backRaw != nil { return }
        case .face: return   // the face crop comes from the front photograph
        }

        // Paired capture is side-gated: a front photo only from the target's
        // front, a back photo only from behind. Wrong side means skip this
        // frame; the caller retries until the window closes.
        if paired, let game, let id = target?.id, let pose = game.livePose(id, maxAge: 2.0) {
            let device = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
            var facing = SIMD3<Float>(-pose.columns.2.x, 0, -pose.columns.2.z)
            if simd_length(facing) < 0.001 { facing = SIMD3<Float>(0, 0, -1) }
            facing = simd_normalize(facing)
            let toCamera = cameraOrigin - device
            let flat = SIMD3<Float>(toCamera.x, 0, toCamera.z)
            if simd_length(flat) > 0.1 {
                let side = simd_dot(simd_normalize(flat), facing)
                if kind == .front, side <= 0.05 { return }
                if kind == .back, side >= -0.05 { return }
            }
        }

        guard let image = ar?.snapshot(clean: true) else { return }
        let mpp = kind == .front ? metresPerPixel(frame, image) : nil

        switch kind {
        case .front:
            frontRaw = image
            frontMPP = mpp
            emit { [weak self] in self?.frontPhoto = image }
            Diag.log("photo front captured")
        case .back:
            backRaw = image
            emit { [weak self] in self?.backPhoto = image }
            Diag.log("photo back captured")
        case .face:
            break
        }
    }

    // Physical size of one pixel of the snapshot, at the subject's distance.
    // The snapshot is an aspect-fill of the camera image, and the camera
    // intrinsics say how many pixels a metre spans at one metre. Multiply by
    // the display fill and divide by the depth.
    private func metresPerPixel(_ frame: ARFrame, _ image: UIImage) -> Float? {
        guard let cg = image.cgImage, cg.width > 0, cg.height > 0 else { return nil }
        let res = frame.camera.imageResolution
        guard res.width > 0, res.height > 0 else { return nil }
        let fill = max(Float(cg.width) / Float(res.width), Float(cg.height) / Float(res.height))
        let fy = frame.camera.intrinsics[1][1]
        guard fy > 0, fill > 0 else { return nil }

        let depth: Float?
        if paired, let game, let id = target?.id, let pose = game.livePose(id, maxAge: 2.0) {
            depth = simd_length(SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z) - cameraOrigin)
        } else {
            // Self scan on a LiDAR iPad reads the player's own depth. Without a
            // depth sensor the distance is unknown and the analyser falls back
            // to a standard height with the photograph's true proportions.
            depth = ar?.centreDepth()
        }
        guard let d = depth, d > 0.5, d < 8 else { return nil }
        return d / (fy * fill)
    }

    // MARK: finish + analyse

    private func finish() {
        ar?.onFrame = nil

        guard let front = frontRaw else {
            emit { [weak self] in
                guard let self else { return }
                self.stage = .result
                self.sample = nil
                self.message = self.paired
                    ? "Never got a clean front photo. Keep \(self.target?.name.uppercased() ?? "them") fully in frame and orbit slowly."
                    : "Never got a clean front photo. Stand 2–3 m back, full body in the outline."
                self.progress = 1
            }
            Diag.log("photo scan empty")
            return
        }

        let back = backRaw
        let mpp = frontMPP
        Diag.log("photo scan analysing mpp=\(mpp.map { String(format: "%.5f", $0) } ?? "nil")")

        emit { [weak self] in
            guard let self else { return }
            self.stage = .analyzing
            self.message = "ANALYZING BODY"
            self.progress = 0.96
        }

        let name = target?.name ?? "you"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let analysis = PhotoBodyAnalyzer.analyze(
                front: front,
                back: back,
                face: nil,
                metresPerPixel: mpp
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.sample = analysis.profile
                self.facePhoto = analysis.face
                self.analysisNote = analysis.note
                self.stage = .result
                self.progress = 1
                self.message = ""
                Diag.log("photo scan ok target=\(name) h=\(analysis.profile.height) w=\(analysis.profile.shoulderWidth) note=\(analysis.note)")
            }
        }
    }
}
