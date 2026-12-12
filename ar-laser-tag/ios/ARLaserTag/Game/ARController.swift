import ARKit
import SceneKit
import SwiftUI
import UIKit
import Combine
import simd

// Owns the AR session, the weapon rig, world-shared hit testing and the
// per-frame pose broadcast. No avatars: opponents are the real people in the
// room; the app only knows where their iPad is in the shared AR world.
final class ARController: NSObject, ObservableObject, ARSessionDelegate {
    @Published var aiming = false

    private weak var game: GameModel?
    private var sceneView: ARSCNView?
    private var swayNode: SCNNode?
    private var kickNode: SCNNode?
    private var rigNode: SCNNode?
    private var muzzleNode: SCNNode?
    private var flashNode: SCNNode?

    private let weapon = WeaponRig()
    private let audio = BlasterAudio()
    private var lastPoseSent = Date.distantPast
    private var lastFireAt = Date.distantPast
    private var cancellables = Set<AnyCancellable>()
    private var rigBuilt = false
    private var loggedPlayingFrame = false
    private var baseConfig: ARWorldTrackingConfiguration?

    // The body scan taps every frame while it is open; nil the rest of the time.
    var onFrame: ((ARFrame) -> Void)?

    // MARK: - setup

    func attach(to game: GameModel) {
        guard self.game == nil else { return }
        self.game = game
        game.onCollabData = { [weak self] data in
            self?.applyCollaboration(data)
        }
        game.$aiming
            .receive(on: RunLoop.main)
            .sink { [weak self] on in
                self?.applyAimPose(on)
                self?.aiming = on
            }
            .store(in: &cancellables)
        game.$reloading
            .receive(on: RunLoop.main)
            .sink { [weak self] reloading in
                if reloading { self?.playReloadAnimation() }
            }
            .store(in: &cancellables)
        game.$killToast
            .receive(on: RunLoop.main)
            .sink { [weak self] toast in
                if toast != nil { self?.audio.tag() }
            }
            .store(in: &cancellables)
        audio.start()
    }

    func makeView() -> ARSCNView {
        if let sceneView { return sceneView }

        let view = ARSCNView(frame: .zero)
        view.automaticallyUpdatesLighting = true
        view.antialiasingMode = .multisampling2X
        view.preferredFramesPerSecond = 60
        view.rendersCameraGrain = true
        view.session.delegate = self

        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal]
        config.environmentTexturing = .automatic
        config.worldAlignment = .gravity
        config.isCollaborationEnabled = true
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])

        baseConfig = config
        sceneView = view
        return view
    }

    // Person segmentation is only switched on for the body scan. Same config
    // object, same configuration type, so ARKit keeps tracking and the
    // collaborative merge instead of starting over.
    func setSegmentation(_ on: Bool) {
        guard let view = sceneView, let config = baseConfig else { return }
        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.personSegmentation) else { return }

        var semantics: ARConfiguration.FrameSemantics = []
        if on { semantics.insert(.personSegmentation) }
        guard config.frameSemantics != semantics else { return }
        config.frameSemantics = semantics
        view.session.run(config, options: [])
    }

    func stop() {
        sceneView?.session.pause()
    }

    // MARK: - ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        onFrame?(frame)
        guard let game, game.phase == .playing else {
            loggedPlayingFrame = false
            return
        }
        if !loggedPlayingFrame {
            loggedPlayingFrame = true
            Diag.log("ar first playing frame mapping=\(frame.worldMappingStatus.rawValue)")
        }
        ensureRig()
        let now = Date()
        if now.timeIntervalSince(lastPoseSent) >= 0.1 {
            lastPoseSent = now
            game.broadcastPose(frame.camera.transform)
        }
    }

    func session(_ session: ARSession, didOutputCollaborationData data: ARSession.CollaborationData) {
        guard let game, game.connectedCount > 0 else { return }
        // ARKit emits this many times per second. Only build the archive when
        // a peer can actually carry it, and accept that a rare encoding miss
        // is fine — the next packet lands milliseconds later.
        guard let archivedData = try? NSKeyedArchiver.archivedData(
            withRootObject: data,
            requiringSecureCoding: true
        ) else { return }
        game.connectivity.sendCollaboration(archivedData, reliable: data.priority == .critical)
    }

    private func applyCollaboration(_ archived: Data) {
        guard let sceneView else { return }
        // Per Apple: if this decode fails, the peer runs an incompatible ARKit
        // build. Skipping is the supported response; the legacy unarchiver is
        // not, so foreign data never gets a second chance to be misparsed.
        guard let data = try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: ARSession.CollaborationData.self,
            from: archived
        ) else { return }
        sceneView.session.update(with: data)
    }

    // MARK: - rig

    private func ensureRig() {
        guard !rigBuilt, let view = sceneView, let pov = view.pointOfView else { return }
        rigBuilt = true

        let sway = SCNNode()
        pov.addChildNode(sway)
        swayNode = sway

        let kick = SCNNode()
        sway.addChildNode(kick)
        kickNode = kick

        let rig = weapon.build()
        rig.position = weapon.hipPosition
        rig.eulerAngles = SCNVector3(0.03, -0.06, 0)
        kick.addChildNode(rig)
        rigNode = rig

        let flash = weapon.makeMuzzleFlash()
        let muzzle = weapon.muzzleHolder
        muzzle.addChildNode(flash)
        muzzleNode = muzzle
        flashNode = flash

        startSway()
    }

    private func startSway() {
        guard let sway = swayNode else { return }
        let out = SCNAction.rotateBy(x: 0.0035, y: 0.005, z: 0, duration: 1.7)
        out.timingMode = .easeInEaseOut
        let back = SCNAction.rotateBy(x: -0.0035, y: -0.005, z: 0, duration: 1.7)
        back.timingMode = .easeInEaseOut
        sway.runAction(.repeatForever(.sequence([out, back])))
    }

    private func applyAimPose(_ on: Bool) {
        guard let rig = rigNode else { return }
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.14
        rig.position = on ? weapon.aimPosition : weapon.hipPosition
        rig.eulerAngles = on ? SCNVector3(0, 0, 0) : SCNVector3(0.03, -0.06, 0)
        SCNTransaction.commit()
    }

    private func playReloadAnimation() {
        audio.reload()
        guard let kick = kickNode else { return }
        kick.runAction(.sequence([
            .rotateBy(x: 0.62, y: 0.2, z: 0, duration: 0.18),
            .wait(duration: 1.0),
            .rotateBy(x: -0.62, y: -0.2, z: 0, duration: 0.22),
        ]))
    }

    // MARK: - firing

    func fire() {
        guard let game, game.phase == .playing, game.alive else { return }

        let now = Date()
        let cooldown: Double = game.aiming ? 0.16 : 0.11
        guard now.timeIntervalSince(lastFireAt) >= cooldown else { return }
        guard game.consumeRound() else {
            audio.dry()
            return
        }
        lastFireAt = now

        audio.shot()
        recoil()
        muzzleFlash()

        if let hit = hitTest() {
            tracer(to: hit.point)
            game.localHit(targetID: hit.playerID, distance: Double(hit.distance))
        } else if let frame = sceneView?.session.currentFrame {
            let m = frame.camera.transform
            let origin = position(m)
            let dir = forward(m)
            tracer(to: origin + dir * 40)
        }
    }

    private func recoil() {
        guard let kick = kickNode else { return }
        kick.runAction(.sequence([
            .moveBy(x: 0, y: 0.008, z: 0.035, duration: 0.03),
            .moveBy(x: 0, y: -0.008, z: -0.035, duration: 0.10),
        ]))
    }

    private func muzzleFlash() {
        guard let flash = flashNode else { return }
        flash.opacity = 1
        flash.runAction(.sequence([
            .fadeOut(duration: 0.06),
            .run { node in node.opacity = 0 },
        ]))
    }

    private func tracer(to point: SIMD3<Float>) {
        guard let view = sceneView, let muzzle = muzzleNode else { return }
        let world = muzzle.presentation.worldPosition
        let from = SIMD3<Float>(world.x, world.y, world.z)
        let delta = point - from
        let length = simd_length(delta)
        guard length > 0.05 else { return }

        let geometry = SCNCylinder(radius: 0.006, height: CGFloat(length))
        geometry.radialSegmentCount = 8
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = UIColor(red: 0.35, green: 1.0, blue: 0.62, alpha: 0.95)
        material.emission.contents = UIColor(red: 0.2, green: 1.0, blue: 0.5, alpha: 1.0)
        geometry.materials = [material]

        let node = SCNNode(geometry: geometry)
        node.position = SCNVector3(
            from.x + delta.x / 2,
            from.y + delta.y / 2,
            from.z + delta.z / 2
        )
        node.simdOrientation = simd_quatf(
            from: SIMD3<Float>(0, 1, 0),
            to: simd_normalize(delta)
        )
        view.scene.rootNode.addChildNode(node)
        node.runAction(.sequence([
            .wait(duration: 0.02),
            .fadeOut(duration: 0.1),
            .removeFromParentNode(),
        ]))
    }

    // MARK: - hit test

    private struct Hit {
        let playerID: String
        let distance: Float
        let point: SIMD3<Float>
    }

    private func hitTest() -> Hit? {
        guard let game, let frame = sceneView?.session.currentFrame else { return nil }
        let m = frame.camera.transform
        let origin = position(m)
        let dir = forward(m)
        let team = game.myTeam
        // Hip fire gets a small forgiveness margin; aiming is exact.
        let scale: Float = game.aiming ? 1.0 : 1.15
        let maxDistance = Float(GameModel.maxHitDistance)

        var best: (hit: Hit, along: Float)?

        for entry in game.roster where entry.team != team && entry.id != game.myID {
            guard let targetPose = game.livePose(entry.id), game.isAlive(entry.id) else { continue }
            let profile = game.bodyProfile(for: entry.id)
            guard let along = bodyIntersection(
                origin: origin,
                direction: dir,
                pose: targetPose,
                profile: profile,
                scale: scale
            ) else { continue }
            guard along > 0.4, along < maxDistance else { continue }

            if best == nil || along < best!.along {
                best = (Hit(playerID: entry.id, distance: along, point: origin + dir * along), along)
            }
        }

        guard let hit = best?.hit else { return nil }
        if isBlocked(from: origin, direction: dir, targetDistance: hit.distance) {
            return nil
        }
        return hit
    }

    // Ray against the player's actual body: a torso box under the device and a
    // head sphere above it. A shot that does not pass through that volume is a
    // miss, no matter how close it passes to the iPad.
    private func bodyIntersection(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        pose: simd_float4x4,
        profile: BodyProfile,
        scale: Float
    ) -> Float? {
        let cameraForward = forward(pose)
        var flat = SIMD3<Float>(cameraForward.x, 0, cameraForward.z)
        if simd_length(flat) < 0.001 { flat = SIMD3<Float>(0, 0, -1) }
        let facing = simd_normalize(flat)

        let up = SIMD3<Float>(0, 1, 0)
        let right = simd_normalize(simd_cross(up, facing))

        let device = position(pose)
        let chestCenter = device
            - facing * BodyProfile.bodyBack
            - up * BodyProfile.chestDrop

        let extents = SIMD3<Float>(
            profile.halfWidth * scale,
            profile.halfHeight,
            profile.halfDepth * scale
        )

        var nearest: Float?

        if let t = boxEntry(
            origin: origin,
            direction: direction,
            center: chestCenter,
            right: right,
            up: up,
            forward: facing,
            extents: extents
        ), t > 0 {
            nearest = t
        }

        let headCenter = chestCenter + up * (profile.halfHeight + BodyProfile.headRadius * BodyProfile.headLift)
        if let t = sphereEntry(
            origin: origin,
            direction: direction,
            center: headCenter,
            radius: BodyProfile.headRadius * max(1, scale)
        ), t > 0 {
            nearest = min(nearest ?? t, t)
        }

        return nearest
    }

    // Slab test in the box's own frame. Returns entry distance along the ray.
    private func boxEntry(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        center: SIMD3<Float>,
        right: SIMD3<Float>,
        up: SIMD3<Float>,
        forward: SIMD3<Float>,
        extents: SIMD3<Float>
    ) -> Float? {
        let d = origin - center
        let localOrigin = SIMD3<Float>(simd_dot(d, right), simd_dot(d, up), simd_dot(d, forward))
        let localDir = SIMD3<Float>(simd_dot(direction, right), simd_dot(direction, up), simd_dot(direction, forward))

        var tMin: Float = 0
        var tMax: Float = .greatestFiniteMagnitude

        for axis in 0..<3 {
            let o = localOrigin[axis]
            let dir = localDir[axis]
            let extent = extents[axis]

            if abs(dir) < 1e-6 {
                if abs(o) > extent { return nil }
                continue
            }
            let inv = 1 / dir
            var t1 = (-extent - o) * inv
            var t2 = (extent - o) * inv
            if t1 > t2 { swap(&t1, &t2) }
            tMin = max(tMin, t1)
            tMax = min(tMax, t2)
            if tMin > tMax { return nil }
        }
        return tMin
    }

    private func sphereEntry(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        center: SIMD3<Float>,
        radius: Float
    ) -> Float? {
        let oc = origin - center
        let b = simd_dot(oc, direction)
        let c = simd_dot(oc, oc) - radius * radius
        let disc = b * b - c
        guard disc >= 0 else { return nil }
        let root = sqrt(disc)
        let near = -b - root
        if near > 0 { return near }
        let far = -b + root
        return far > 0 ? far : nil
    }

    private func isBlocked(from origin: SIMD3<Float>, direction: SIMD3<Float>, targetDistance: Float) -> Bool {
        guard let session = sceneView?.session else { return false }
        let query = ARRaycastQuery(
            origin: origin,
            direction: direction,
            allowing: .estimatedPlane,
            alignment: .any
        )
        let results = session.raycast(query)
        if let nearest = results.first {
            let p = nearest.worldTransform.columns.3
            let point = SIMD3<Float>(p.x, p.y, p.z)
            if simd_length(point - origin) < targetDistance - 0.4 {
                return true
            }
        }
        return false
    }

    private func position(_ m: simd_float4x4) -> SIMD3<Float> {
        SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
    }

    private func forward(_ m: simd_float4x4) -> SIMD3<Float> {
        simd_normalize(-SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z))
    }
}
