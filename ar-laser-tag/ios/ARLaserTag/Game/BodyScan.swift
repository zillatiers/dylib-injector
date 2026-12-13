import Foundation
import ARKit
import Combine
import UIKit
import simd

// Enrolment, not measurement.
//
// Hits no longer come from a tape measure and a mannequin: the shooter's own
// camera cuts the person out of the frame and matches them against these
// photographs. What this screen owes the matcher is one clean set of images per
// player — at least one front, one back, one face, with up to three of each
// body view at different distances so a match has more than one angle to try.
//
// STAGES — idle, front, back, face, result. One capture per tap, no countdown,
// no orbit, no gating on which side the player turned.
//
// Height stays because a monocular estimate needs a size to divide by; it is
// the only number asked for, and it no longer places a hit volume anywhere.
final class BodyScanController: ObservableObject {
    enum Stage: Equatable {
        case idle
        case front
        case back
        case face
        case result
    }

    static let maxBodyShots = 3
    static let frontKinds: [BodyPhotoKind] = [.front, .front2, .front3]
    static let backKinds: [BodyPhotoKind] = [.back, .back2, .back3]

    @Published var stage: Stage = .idle
    @Published var height: Float = 1.70
    @Published var message: String = ""
    @Published var busy = false
    @Published var fronts: [UIImage] = []
    @Published var backs: [UIImage] = []
    @Published var face: UIImage?
    @Published var sample: BodyProfile?

    private weak var ar: ARController?
    private weak var game: GameModel?
    private var target: ScanTarget?

    var targetName: String { target?.name.uppercased() ?? "PLAYER" }
    var isSelf: Bool { target?.id == game?.myID }
    var hasEveryView: Bool { !fronts.isEmpty && !backs.isEmpty && face != nil }

    // MARK: control

    func begin(with ar: ARController, game: GameModel, target: ScanTarget?) {
        self.ar = ar
        self.game = game
        self.target = target

        // Re-open at the height already stored for this player, so a re-setup
        // starts where the last one ended instead of snapping back to 1.70.
        let current = target.map { game.bodyProfile(for: $0.id) }
        let start = min(2.05, max(1.25, (current?.scanned ?? false) ? (current?.height ?? 1.70) : 1.70))

        emit { [weak self] in
            guard let self else { return }
            self.stage = .idle
            self.height = start
            self.message = ""
            self.busy = false
            self.fronts = []
            self.backs = []
            self.face = nil
            self.sample = nil
        }
        Diag.log("enrol begin target=\(target?.name ?? "self") height=\(String(format: "%.2f", start))")
    }

    func setHeight(_ value: Float) {
        let clamped = min(2.05, max(1.25, value))
        emit { [weak self] in
            guard let self else { return }
            self.height = clamped
            if self.stage == .result {
                self.sample = BodyProfile.derived(height: clamped)
            }
        }
    }

    // Height is editable between passes without losing what is already framed.
    func editHeight() {
        emit { [weak self] in
            guard let self else { return }
            self.stage = .idle
            self.message = ""
        }
    }

    // Start, or resume at the first view that still needs a shot.
    func startEnrolment() {
        emit { [weak self] in
            guard let self else { return }
            self.message = ""
            if self.fronts.isEmpty {
                self.stage = .front
            } else if self.backs.isEmpty {
                self.stage = .back
            } else if self.face == nil {
                self.stage = .face
            } else {
                self.stage = .result
                self.sample = BodyProfile.derived(height: self.height)
            }
        }
    }

    func capture() {
        guard !busy else { return }
        guard stage == .front || stage == .back || stage == .face else { return }
        if stage == .front, fronts.count >= Self.maxBodyShots { return }
        if stage == .back, backs.count >= Self.maxBodyShots { return }

        busy = true
        message = "CAPTURING"

        // snapshot() is main-thread only and hides the gun rig for the frame.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            var image = self.ar?.snapshot(clean: true)
            if let snap = image, self.isBlack(snap) {
                image = self.ar?.cameraImage() ?? snap
            }
            if image == nil {
                image = self.ar?.cameraImage()
            }
            guard let captured = image else {
                self.busy = false
                self.message = "NO CAMERA FRAME — LIFT THE iPAD AND TRY AGAIN"
                Diag.log("enrol capture empty stage=\(self.stage) target=\(self.target?.name ?? "self")")
                return
            }
            // One JPEG-sized copy in memory: seven full frames would be tens of
            // megabytes, and the store writes 640 px anyway.
            let stored = BodyPhotoStore.downscaled(captured) ?? captured
            self.store(stored)
        }
    }

    // Advance to the next required view. Nothing advances on a missing shot.
    func next() {
        emit { [weak self] in
            guard let self else { return }
            switch self.stage {
            case .front where !self.fronts.isEmpty:
                self.stage = .back
                self.message = ""
            case .back where !self.backs.isEmpty:
                self.stage = .face
                self.message = ""
            case .face where self.face != nil:
                self.stage = .result
                self.sample = BodyProfile.derived(height: self.height)
            default:
                break
            }
        }
    }

    func retake() {
        emit { [weak self] in
            guard let self else { return }
            self.fronts = []
            self.backs = []
            self.face = nil
            self.sample = nil
            self.message = ""
            self.busy = false
            self.stage = .front
        }
    }

    func save() {
        guard let game, let target else { return }
        guard hasEveryView else {
            message = "NEED ONE FRONT, ONE BACK AND ONE FACE BEFORE SAVING"
            return
        }

        var photos: [BodyPhotoKind: UIImage] = [:]
        for (index, image) in fronts.prefix(Self.maxBodyShots).enumerated() {
            photos[Self.frontKinds[index]] = image
        }
        for (index, image) in backs.prefix(Self.maxBodyShots).enumerated() {
            photos[Self.backKinds[index]] = image
        }
        if let face { photos[.face] = face }

        let profile = BodyProfile.derived(height: height)
        sample = profile
        game.saveBody(profile, for: target.id, photos: photos)
        Diag.log(String(format: "enrol %@ front=%d back=%d face=%d h=%.2f",
                        target.name, fronts.count, backs.count, face == nil ? 0 : 1, height))
        game.endScan()
    }

    func cancel() {
        emit { [weak self] in
            guard let self else { return }
            self.stage = .idle
            self.fronts = []
            self.backs = []
            self.face = nil
            self.sample = nil
            self.busy = false
            self.message = ""
        }
    }

    // MARK: capture plumbing

    private func store(_ image: UIImage) {
        emit { [weak self] in
            guard let self else { return }
            switch self.stage {
            case .front:
                guard self.fronts.count < Self.maxBodyShots else { self.busy = false; return }
                self.fronts.append(image)
                self.message = self.fronts.count < Self.maxBodyShots
                    ? "FRONT \(self.fronts.count) OF \(Self.maxBodyShots) — ADD ANOTHER OR GO TO BACK"
                    : "FRONT \(Self.maxBodyShots) OF \(Self.maxBodyShots) — GO TO BACK"
            case .back:
                guard self.backs.count < Self.maxBodyShots else { self.busy = false; return }
                self.backs.append(image)
                self.message = self.backs.count < Self.maxBodyShots
                    ? "BACK \(self.backs.count) OF \(Self.maxBodyShots) — ADD ANOTHER OR GO TO FACE"
                    : "BACK \(Self.maxBodyShots) OF \(Self.maxBodyShots) — GO TO FACE"
            case .face:
                self.face = image
                // One face is all the matcher needs; show the review.
                self.sample = BodyProfile.derived(height: self.height)
                self.stage = .result
                self.message = ""
            default:
                break
            }
            self.busy = false
        }
    }

    private func emit(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    // A rendered snapshot can come back black for a frame while the scene is
    // settling. Average an 8x8 copy; anything under 8/255 is not a photograph.
    private func isBlack(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        let n = 8
        var raw = [UInt8](repeating: 0, count: n * n * 4)
        let dark = raw.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: n,
                      height: n,
                      bitsPerComponent: 8,
                      bytesPerRow: n * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
            let px = base.assumingMemoryBound(to: UInt8.self)
            var sum = 0
            for i in 0..<(n * n) {
                sum += Int(px[i * 4]) + Int(px[i * 4 + 1]) + Int(px[i * 4 + 2])
            }
            return sum / (n * n * 3) < 8
        }
        return dark
    }
}
