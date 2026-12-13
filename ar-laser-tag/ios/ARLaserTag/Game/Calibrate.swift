import Foundation
import ARKit
import Combine
import UIKit
import Vision
import ImageIO
import CoreGraphics
import CoreVideo
import simd

// Pre-round calibration. Two iPads only share a world if ARKit collaboration
// actually merged them; until they do, each device's poses live in their own
// origin and every distance is a lie. This is the check a human can run before
// the round: stand in front of someone, point the camera at them, tap their
// name. The pose says how far their iPad is. The photograph says how far their
// body is, from the height they set up and how tall they look in the frame.
// If those two numbers agree, the pair shares a world.

enum CalibrationStatus: Equatable {
    case confirmed
    case mismatch(Float)
    case pending
}

struct CalibrationReport: Equatable {
    let ok: Bool
    let errorMetres: Float
    let at: Date
}

final class CalibrateController: ObservableObject {
    @Published var busy = false
    @Published var verdict: String = ""
    @Published var verdictOK: Bool? = nil
    @Published var detail: String = ""
    // What to do about the verdict. Every failure gets its own line, because
    // "no pose" and "mismatch" are different problems with different fixes.
    @Published var hint: String = ""

    private weak var ar: ARController?
    private weak var game: GameModel?

    func attach(ar: ARController, game: GameModel) {
        self.ar = ar
        self.game = game
    }

    // One tap on "THAT'S NAME": freeze the frame, measure, report.
    func tap(_ entry: RosterEntry) {
        guard !busy else { return }
        guard let ar, let game else { return }
        guard let frame = ar.currentFrame() else {
            verdict = "NO AR FRAME"
            verdictOK = false
            detail = "The camera is not running."
            hint = "Close the app completely and reopen it. If it still says NO AR FRAME, the camera permission was denied in Settings."
            return
        }
        guard let pose = game.livePose(entry.id, maxAge: 2.0) else {
            busy = false
            verdictOK = false
            let age = game.poseAge(entry.id)
            if let age {
                verdict = String(format: "POSE STALE · %@", entry.name.uppercased())
                detail = String(format: "%@'s iPad last sent its position %.1f s ago and then stopped.", entry.name.uppercased(), age)
            } else {
                verdict = "NO POSE · \(entry.name.uppercased())"
                detail = "This iPad has never received \(entry.name.uppercased())'s AR position."
            }
            hint = Self.poseHelp(age: age, game: game)
            Diag.log("calibrate pose missing to=\(entry.name) age=\(age.map { String(format: "%.1f", $0) } ?? "never") peers=\(game.connectedCount) roster=\(game.roster.count)")
            return
        }

        busy = true
        verdict = "CHECKING \(entry.name.uppercased())…"
        verdictOK = nil
        detail = ""
        hint = ""

        let camera = frame.camera
        let res = camera.imageResolution
        let origin = SIMD3<Float>(
            camera.transform.columns.3.x,
            camera.transform.columns.3.y,
            camera.transform.columns.3.z
        )
        let device = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let poseDistance = simd_length(device - origin)

        // A point behind the camera projects to a mirrored point in front of
        // it, so a pair could never confirm while one player faces away. Catch
        // it and say so instead of printing MISMATCH.
        let cameraForward = -SIMD3<Float>(
            camera.transform.columns.2.x,
            camera.transform.columns.2.y,
            camera.transform.columns.2.z
        )
        guard simd_dot(device - origin, cameraForward) > 0.3 else {
            busy = false
            verdictOK = false
            verdict = "NOT IN VIEW · \(entry.name.uppercased())"
            detail = "\(entry.name.uppercased())'s iPad is behind or beside the camera."
            hint = "Turn until \(entry.name.uppercased()) is on screen, then tap again."
            Diag.log("calibrate \(name(game, game.myID))->\(entry.name) skipped=behind camera")
            return
        }

        // ARKit's captured image is landscape. This app is landscape-only, so
        // the buffer is already upright on one landscape side and upside down
        // on the other: .up or .down, never the portrait .right. The window
        // scene knows which side. UIKit swaps the two enums
        // (UI.landscapeRight == UIDevice.landscapeLeft), and landscapeLeft is
        // the buffer-upright side, so UI.landscapeRight maps to .up.
        let interface = ar.interfaceOrientation()
        let visionOrientation: CGImagePropertyOrientation
        let oriented: CGSize
        switch interface {
        case .portraitUpsideDown:
            visionOrientation = .left
            oriented = CGSize(width: res.height, height: res.width)
        case .landscapeLeft:
            visionOrientation = .down
            oriented = CGSize(width: res.width, height: res.height)
        case .landscapeRight:
            visionOrientation = .up
            oriented = CGSize(width: res.width, height: res.height)
        default:
            visionOrientation = .right
            oriented = CGSize(width: res.height, height: res.width)
        }

        // The projection viewport must carry the image's own aspect, or the
        // point is scaled into a crop the Vision box never sees.
        let projected = camera.projectPoint(device, orientation: interface, viewportSize: oriented)
        let projectedPoint = CGPoint(
            x: projected.x / oriented.width,
            y: 1 - projected.y / oriented.height
        )
        // Same point rotated 180° in the image. If the window's landscape side
        // and the buffer disagree, one of these two is the honest one; the
        // numbers decide which is in the body box, and the log records it.
        let flippedPoint = CGPoint(x: 1 - projectedPoint.x, y: 1 - projectedPoint.y)

        // Apparent height is measured along the oriented image's vertical
        // axis: sensor y in landscape, sensor x in portrait.
        let verticalAxis = (interface == .portrait || interface == .portraitUpsideDown) ? 0 : 1
        let focal = camera.intrinsics[verticalAxis][verticalAxis]
        let profile = game.bodyProfile(for: entry.id)
        let personHeight = min(2.05, max(1.25, profile.height))
        let pixelBuffer = frame.capturedImage

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let persons = Self.findPeople(pixelBuffer, orientation: visionOrientation)
            DispatchQueue.main.async {
                self?.evaluate(
                    entry: entry,
                    persons: persons,
                    projected: projectedPoint,
                    flipped: flippedPoint,
                    poseDistance: poseDistance,
                    focal: focal,
                    viewportHeight: Float(oriented.height),
                    personHeight: personHeight,
                    game: game
                )
            }
        }
    }

    private func evaluate(
        entry: RosterEntry,
        persons: [CGRect],
        projected: CGPoint,
        flipped: CGPoint,
        poseDistance: Float,
        focal: Float,
        viewportHeight: Float,
        personHeight: Float,
        game: GameModel
    ) {
        busy = false

        guard !persons.isEmpty else {
            verdict = "NO PERSON · \(entry.name.uppercased())"
            verdictOK = false
            detail = "Nobody detected in frame."
            hint = "Point the camera at \(entry.name.uppercased()) so the whole body is visible, 2–5 m away, and hold still."
            Diag.log("calibrate \(name(game, game.myID))->\(entry.name) skipped=no person")
            return
        }

        // Prefer a box that already holds the projected pose point. If none
        // does, fall back to the one nearest the crosshair, so a bystander at
        // the edge of frame cannot steal the measurement. A box cut off by the
        // frame edge measures a body shorter than it is, which inflates the
        // photographic distance, so wholly visible boxes win.
        let crosshair = CGPoint(x: 0.5, y: 0.5)
        let whole = persons.filter { $0.minY > 0.02 && $0.maxY < 0.98 }
        let pool = whole.isEmpty ? persons : whole
        let holding = pool.filter { $0.contains(projected) || $0.contains(flipped) }
        let candidates = holding.isEmpty ? pool : holding
        guard let box = candidates.min(by: {
            distance($0.midX, $0.midY, crosshair) < distance($1.midX, $1.midY, crosshair)
        }) else { return }

        let pixelHeight = Float(box.height) * viewportHeight
        guard pixelHeight > 40, focal > 0 else {
            verdict = "NO PERSON · \(entry.name.uppercased())"
            verdictOK = false
            detail = "The person is too small in frame."
            hint = "Stand closer until the whole body fills more of the frame, then tap again."
            Diag.log("calibrate \(name(game, game.myID))->\(entry.name) skipped=small box")
            return
        }

        // Pinhole: a body of known height at distance d covers focal * height / d
        // pixels. Invert for the distance the photograph implies.
        let apparent = focal * personHeight / pixelHeight
        let error = abs(apparent - poseDistance)

        // The pose point lands on the chest. Vision can clip the crown or the
        // feet, and the two height estimates differ by a few centimetres, so
        // give the box a quarter of its own size before calling a point out.
        let slack = box.insetBy(dx: -box.width * 0.25, dy: -box.height * 0.25)
        let inside = slack.contains(projected)
        let flippedInside = slack.contains(flipped)

        // Distance error scales with range: 30 cm of world offset is noise at
        // 6 m and a real disagreement at 1 m. Thirty percent of range with a
        // 90 cm floor keeps the check honest without failing merged worlds.
        let tolerance = max(0.9, 0.3 * poseDistance)
        // The projected point is the identity check — is this box the person
        // whose iPad we measured? When the distances agree tightly, the nearest
        // box to the crosshair is already the right identity, so a flipped
        // landscape image cannot hold a good pair hostage.
        let tight = error <= tolerance * 0.5
        let ok = error <= tolerance && (inside || flippedInside || tight)

        detail = String(
            format: "pose %.1f m · person %.1f m · tol %.1f m",
            poseDistance, apparent, tolerance
        )
        verdict = ok
            ? "CONFIRMED · \(entry.name.uppercased())"
            : String(format: "MISMATCH · %@ · %.1f m off", entry.name.uppercased(), error)
        verdictOK = ok
        if ok {
            hint = ""
        } else if !inside && !flippedInside {
            hint = "The pose landed outside \(entry.name.uppercased())'s body on screen. Frame the whole body and tap the name while the crosshair sits on their chest."
        } else {
            hint = "Both players stand still, wait for the AR worlds to merge, then try again."
        }

        Diag.log(String(
            format: "calibrate %@->%@ ok=%@ error=%.2f pose=%.2f person=%.2f tol=%.2f inside=%@ flipped=%@ box=%.2fx%.2f",
            name(game, game.myID), entry.name, ok ? "true" : "false",
            error, poseDistance, apparent, tolerance,
            inside ? "true" : "false", flippedInside ? "true" : "false",
            Float(box.width), Float(box.height)
        ))

        game.reportCalibration(to: entry.id, ok: ok, errorMetres: error)
    }

    // Why a name can say NO POSE: the other iPad's AR position never arrived,
    // or stopped arriving. Poses leave the AR session four times a second, so
    // silence is almost always a dropped link or a paused session.
    private static func poseHelp(age: TimeInterval?, game: GameModel) -> String {
        if game.roster.count < 2 {
            return "The squad only lists you — the other iPad has not joined yet. Wait for it to appear on the SQUAD list, then tap again."
        }
        if game.connectedCount == 0 {
            return "No iPad is connected right now. One of you dropped out: tap Leave on both iPads, then host and join again."
        }
        if age != nil {
            return "That iPad stopped sending. Bring AR Laser Tag back to the foreground on it and keep the screen awake — a backgrounded app pauses the AR session, and the positions stop with it."
        }
        return "The other iPad is connected but has not sent a position yet. Keep both apps open on the squad screen for a few seconds, then tap again."
    }

    private func name(_ game: GameModel, _ id: String) -> String {
        if id == game.myID { return game.myName.isEmpty ? "me" : game.myName }
        return game.roster.first(where: { $0.id == id })?.name ?? "?"
    }

    private func distance(_ x: CGFloat, _ y: CGFloat, _ p: CGPoint) -> CGFloat {
        let dx = x - p.x
        let dy = y - p.y
        return dx * dx + dy * dy
    }

    // Full-body human rectangles, normalised, origin bottom-left. No
    // segmentation — this only needs a box per person, and it must not block
    // the AR session while it runs off the main thread.
    private static func findPeople(
        _ pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation
    ) -> [CGRect] {
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = false
        do {
            try VNImageRequestHandler(
                cvPixelBuffer: pixelBuffer,
                orientation: orientation,
                options: [:]
            ).perform([request])
        } catch {
            Diag.log("calibrate vision fail \(error.localizedDescription)")
            return []
        }
        return (request.results ?? [])
            .filter { $0.confidence > 0.3 }
            .map { $0.boundingBox }
    }
}
