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
            detail = "The camera is not running. Close and reopen the app."
            return
        }
        guard let pose = game.livePose(entry.id, maxAge: 2.0) else {
            verdict = "NO POSE · \(entry.name.uppercased())"
            verdictOK = false
            detail = "This iPad cannot place \(entry.name.uppercased()) right now. Wait for the link, then try again."
            return
        }

        busy = true
        verdict = "CHECKING \(entry.name.uppercased())…"
        verdictOK = nil
        detail = ""

        let camera = frame.camera
        let res = camera.imageResolution
        let origin = SIMD3<Float>(
            camera.transform.columns.3.x,
            camera.transform.columns.3.y,
            camera.transform.columns.3.z
        )
        let device = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let poseDistance = simd_length(device - origin)

        // ARKit's captured image is landscape; a portrait iPad needs it turned
        // a quarter clockwise. Vision and projectPoint must use the SAME
        // orientation and the same viewport or the box and the point do not
        // share coordinates.
        let orientation: CGImagePropertyOrientation = .right
        let viewport = CGSize(width: res.height, height: res.width)
        let projected = camera.projectPoint(device, orientation: orientation, viewportSize: viewport)
        let projectedPoint = CGPoint(
            x: projected.x / viewport.width,
            y: 1 - projected.y / viewport.height
        )

        // Rotated portrait: the vertical axis is the sensor's x axis, so the
        // focal length that pairs with a pixel height is fx, not fy.
        let focal = camera.intrinsics[0][0]
        let profile = game.bodyProfile(for: entry.id)
        let personHeight = min(2.05, max(1.25, profile.height))
        let pixelBuffer = frame.capturedImage

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let persons = Self.findPeople(pixelBuffer, orientation: orientation)
            DispatchQueue.main.async {
                self?.evaluate(
                    entry: entry,
                    persons: persons,
                    projected: projectedPoint,
                    poseDistance: poseDistance,
                    focal: focal,
                    viewportHeight: Float(viewport.height),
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
            detail = "Nobody detected in frame. Point the camera at \(entry.name.uppercased()) and try again."
            Diag.log("calibrate \(name(game, game.myID))->\(entry.name) skipped=no person")
            return
        }

        // The person at the crosshair: the image centre. If two people are in
        // frame, the one the camera is pointed at wins.
        let crosshair = CGPoint(x: 0.5, y: 0.5)
        guard let box = persons.min(by: {
            distance($0.midX, $0.midY, crosshair) < distance($1.midX, $1.midY, crosshair)
        }) else { return }

        let pixelHeight = Float(box.height) * viewportHeight
        guard pixelHeight > 40, focal > 0 else {
            verdict = "NO PERSON · \(entry.name.uppercased())"
            verdictOK = false
            detail = "The person is too small in frame. Stand closer."
            Diag.log("calibrate \(name(game, game.myID))->\(entry.name) skipped=small box")
            return
        }

        // Pinhole: a body of known height at distance d covers focal * height / d
        // pixels. Invert for the distance the photograph implies.
        let apparent = focal * personHeight / pixelHeight
        let error = abs(apparent - poseDistance)
        let inside = box.contains(projected)
        let ok = inside && error <= 0.5

        detail = String(format: "pose %.1f m · person %.1f m", poseDistance, apparent)
        verdict = ok
            ? "CONFIRMED · \(entry.name.uppercased())"
            : String(format: "MISMATCH · %@ · %.1f m", entry.name.uppercased(), error)
        verdictOK = ok

        game.reportCalibration(to: entry.id, ok: ok, errorMetres: error)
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
