import Foundation
import ARKit
import Combine
import UIKit
import simd

// Quick body setup, replacing the three-photo scan.
//
// Combat needs four numbers and a colour: height, shoulder width, chest depth
// and the clothing colour. Height is chosen on a slider; the widths are derived
// from it (a human torso tracks stature closely enough for a hit volume). The
// only camera work left is one torso frame, clustered for the shirt colour.
// No segmentation, no face detection, nothing that can fail on a black
// snapshot or an empty mask.
//
// SETUP — pick the height, see the derived body live.
// COLOUR — frame the torso inside the outline, CAPTURE once.
// RESULT — the profile, the one photo, SAVE.
final class BodyScanController: ObservableObject {
    enum Stage: Equatable {
        case idle
        case setup
        case colour
        case result
    }

    @Published var stage: Stage = .idle
    @Published var height: Float = 1.70
    @Published var sample: BodyProfile?
    @Published var message: String = ""
    @Published var frontPhoto: UIImage?
    @Published var colourName: String = ""
    @Published var busy = false

    private weak var ar: ARController?
    private weak var game: GameModel?
    private var target: ScanTarget?

    var targetName: String { target?.name.uppercased() ?? "PLAYER" }
    var isSelf: Bool { target?.id == game?.myID }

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
            self.stage = .setup
            self.height = start
            self.sample = nil
            self.frontPhoto = nil
            self.colourName = ""
            self.busy = false
            self.message = ""
        }
        Diag.log("setup begin target=\(target?.name ?? "self") height=\(String(format: "%.2f", start))")
    }

    func setHeight(_ value: Float) {
        let clamped = min(2.05, max(1.25, value))
        emit { [weak self] in
            guard let self else { return }
            self.height = clamped
            // Keep the result card live if the slider comes back after a save.
            if self.stage == .result, let colour = self.sample?.frontColor {
                self.sample = BodyProfile.derived(height: clamped, frontColor: colour)
            }
        }
    }

    func confirmHeight() {
        emit { [weak self] in
            guard let self else { return }
            self.stage = .colour
            self.message = ""
        }
    }

    func captureColour() {
        guard !busy else { return }
        busy = true
        message = "READING COLOUR"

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
                Diag.log("setup colour empty: no frame")
                return
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let colour = PhotoBodyAnalyzer.torsoColor(in: captured)
                DispatchQueue.main.async {
                    self?.finish(colour: colour, image: captured)
                }
            }
        }
    }

    func redoColour() {
        emit { [weak self] in
            guard let self else { return }
            self.stage = .colour
            self.sample = nil
            self.frontPhoto = nil
            self.colourName = ""
            self.busy = false
            self.message = ""
        }
    }

    func cancel() {
        emit { [weak self] in
            guard let self else { return }
            self.stage = .idle
            self.sample = nil
            self.frontPhoto = nil
            self.colourName = ""
            self.busy = false
            self.message = ""
        }
    }

    // MARK: result

    private func finish(colour: ClothingColor?, image: UIImage) {
        let profile = BodyProfile.derived(height: height, frontColor: colour)
        let name = target?.name ?? "you"

        emit { [weak self] in
            guard let self else { return }
            self.sample = profile
            self.frontPhoto = image
            self.colourName = colour?.name.uppercased() ?? "UNKNOWN"
            self.stage = .result
            self.busy = false
            self.message = ""
        }
        Diag.log(String(format: "setup %@ h=%.2f shoulder=%.3f depth=%.3f colour=%@ estimated=true",
                        name, profile.height, profile.shoulderWidth, profile.chestDepth,
                        colour?.name ?? "-"))
    }

    // MARK: plumbing

    // Camera callbacks arrive off the main thread; @Published must not.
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
