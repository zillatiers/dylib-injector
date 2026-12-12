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
    // One line per target per session: the geometry a shot is actually tested
    // against. If a game still feels off, the log says which body was used.
    private var loggedProfiles = Set<String>()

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
        // Walls are vertical. Horizontal-only detection is why shots passed
        // straight through them. Add vertical planes, and switch on the LiDAR
        // mesh and depth buffer where the device has one (iPad Pro); the mini
        // has no LiDAR and falls back to planes + feature points.
        config.planeDetection = [.horizontal, .vertical]
        config.environmentTexturing = .automatic
        config.worldAlignment = .gravity
        config.isCollaborationEnabled = true
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])

        sceneView = view
        return view
    }

    func stop() {
        sceneView?.session.pause()
    }

    // A rendered frame of the live AR view, camera feed included. The body
    // scan calls this a handful of times per pass to keep a real photograph of
    // the player, not just numbers. Must run on the main thread; the AR
    // delegate hops here synchronously (a few tens of ms, three times a scan).
    func snapshot() -> UIImage? {
        guard let sceneView else { return nil }
        if Thread.isMainThread { return sceneView.snapshot() }
        var image: UIImage?
        DispatchQueue.main.sync { image = sceneView.snapshot() }
        return image
    }

    // MARK: - ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        onFrame?(frame)
        guard let game else { return }
        let now = Date()
        switch game.phase {
        case .playing:
            if !loggedPlayingFrame {
                loggedPlayingFrame = true
                Diag.log("ar first playing frame mapping=\(frame.worldMappingStatus.rawValue)")
            }
            ensureRig()
            if now.timeIntervalSince(lastPoseSent) >= 0.1 {
                lastPoseSent = now
                game.broadcastPose(frame.camera.transform)
            }
        case .lobby:
            loggedPlayingFrame = false
            // Slow heartbeat so a scanning player can find this device in the
            // shared world; 4 Hz is plenty for a stationary lobby.
            if now.timeIntervalSince(lastPoseSent) >= 0.25 {
                lastPoseSent = now
                game.broadcastPose(frame.camera.transform)
            }
        case .ended:
            loggedPlayingFrame = false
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
            if loggedProfiles.insert(entry.id).inserted {
                Diag.log("hit profile \(entry.name) scanned=\(profile.scanned) w=\(profile.shoulderWidth) d=\(profile.chestDepth) h=\(profile.height)")
            }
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

    // Ray against the player's real body. Three volumes anchored to their
    // device pose: a torso box, a hip/leg box under it, and a head sphere on
    // top. A shot that misses all three is a miss — no invisible sphere around
    // the other iPad, and no free hits on empty air.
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

        // The iPad rides in front of the chest. The torso box sits just behind
        // and below it — close enough to overlap the person even when the arms
        // are extended, instead of floating a forearm's length off the body.
        let device = position(pose)
        let chestCenter = device
            - facing * BodyProfile.bodyBack
            - up * BodyProfile.chestDrop

        let torsoExtents = SIMD3<Float>(
            max(profile.halfWidth, 0.20) * scale,
            profile.halfHeight,
            max(profile.halfDepth, 0.12) * scale
        )

        var nearest: Float?

        if let t = boxEntry(
            origin: origin,
            direction: direction,
            center: chestCenter,
            right: right,
            up: up,
            forward: facing,
            extents: torsoExtents
        ), t > 0 {
            nearest = t
        }

        // Hips and thighs: a second box under the torso so leg shots register,
        // sized without the hip-fire forgiveness so aiming at the floor beside
        // someone's feet does not.
        let hipCenter = chestCenter - up * (profile.halfHeight * 1.55)
        let hipExtents = SIMD3<Float>(
            max(profile.halfWidth, 0.20) * 0.85,
            profile.halfHeight * 0.95,
            max(profile.halfDepth, 0.12) * 0.85
        )
        if let t = boxEntry(
            origin: origin,
            direction: direction,
            center: hipCenter,
            right: right,
            up: up,
            forward: facing,
            extents: hipExtents
        ), t > 0 {
            nearest = min(nearest ?? t, t)
        }

        // Head sphere sits on the shoulders, not a head-height above them.
        let headCenter = chestCenter
            + up * (profile.halfHeight + BodyProfile.headRadius * 0.8)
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

    // A wall between the muzzle and the target cancels the shot. Three
    // independent signals, strongest first:
    //   1. LiDAR depth at the aim point — the shot runs down the camera axis,
    //      so the centre of the depth map is the first real surface in its path.
    //   2. ARKit raycast against detected planes, horizontal and vertical.
    //   3. A triangle test against the LiDAR scene mesh, when the device has one.
    // A legacy hit test with feature points covers the non-LiDAR mini. The
    // margin absorbs the target's own body depth, so a wall right behind them
    // never turns a legal hit into a block.
    private func isBlocked(from origin: SIMD3<Float>, direction: SIMD3<Float>, targetDistance: Float) -> Bool {
        guard let session = sceneView?.session else { return false }
        let margin: Float = 0.30
        let limit = targetDistance - margin
        guard limit > 0.2 else { return false }

        if let frame = session.currentFrame, let depth = frame.sceneDepth {
            let surface = centerDepth(depth.depthMap)
            if surface > 0.05, surface < limit {
                Diag.log("occluded depth=\(String(format: "%.2f", surface)) target=\(String(format: "%.2f", targetDistance))")
                return true
            }
        }

        // ARRaycastQuery.Target is a single enum case, not a mask — ask each
        // target in turn and keep the nearest surface. .estimatedPlane also
        // intersects the scene mesh when reconstruction is on, which is what
        // catches white walls with no features.
        let targets: [ARRaycastQuery.Target] = [.existingPlaneGeometry, .existingPlaneInfinite, .estimatedPlane]
        for target in targets {
            let query = ARRaycastQuery(
                origin: origin,
                direction: direction,
                allowing: target,
                alignment: .any
            )
            for result in session.raycast(query) {
                let p = result.worldTransform.columns.3
                let distance = simd_length(SIMD3<Float>(p.x, p.y, p.z) - origin)
                if distance > 0.05, distance < limit {
                    Diag.log("occluded plane=\(String(format: "%.2f", distance)) target=\(String(format: "%.2f", targetDistance))")
                    return true
                }
            }
        }

        if let view = sceneView {
            let points = view.hitTest(
                view.center,
                types: [.existingPlaneUsingGeometry, .estimatedVerticalPlane, .estimatedHorizontalPlane, .featurePoint]
            )
            for result in points {
                let p = result.worldTransform.columns.3
                let distance = simd_length(SIMD3<Float>(p.x, p.y, p.z) - origin)
                if distance > 0.05, distance < limit {
                    Diag.log("occluded feature=\(String(format: "%.2f", distance)) target=\(String(format: "%.2f", targetDistance))")
                    return true
                }
            }
        }

        if let frame = session.currentFrame,
           let meshDistance = meshHit(frame: frame, origin: origin, direction: direction, maxDistance: limit),
           meshDistance < limit {
            Diag.log("occluded mesh=\(String(format: "%.2f", meshDistance)) target=\(String(format: "%.2f", targetDistance))")
            return true
        }

        return false
    }

    // Median of a small patch at the depth-map centre. Single texels drop out
    // on reflective surfaces; the median rejects those and the invalid zeros.
    private func centerDepth(_ map: CVPixelBuffer) -> Float {
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return 0 }

        let width = CVPixelBufferGetWidth(map)
        let height = CVPixelBufferGetHeight(map)
        let stride = CVPixelBufferGetBytesPerRow(map)
        let cx = width / 2
        let cy = height / 2

        var samples: [Float] = []
        samples.reserveCapacity(25)
        for dy in -2...2 {
            for dx in -2...2 {
                let x = cx + dx
                let y = cy + dy
                guard x >= 0, x < width, y >= 0, y < height else { continue }
                let value = base
                    .advanced(by: y * stride + x * MemoryLayout<Float>.size)
                    .assumingMemoryBound(to: Float.self)
                    .pointee
                if value.isFinite, value > 0.05, value < 20 {
                    samples.append(value)
                }
            }
        }
        guard !samples.isEmpty else { return 0 }
        samples.sort()
        return samples[samples.count / 2]
    }

    // Ray against the LiDAR reconstruction mesh. Walks every triangle, but a
    // cheap distance-from-ray reject kills almost all of them before the full
    // intersection test, so a shot stays well under a millisecond.
    private func meshHit(
        frame: ARFrame,
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        maxDistance: Float
    ) -> Float? {
        var nearest = maxDistance
        var found = false

        for anchor in frame.anchors {
            guard let mesh = anchor as? ARMeshAnchor else { continue }
            let center = position(mesh.transform)
            if simd_length(center - origin) > maxDistance + 3 { continue }

            let geometry = mesh.geometry
            let vertexSource = geometry.vertices
            let faceElement = geometry.faces
            // ARGeometryElement.count is the number of primitives (triangles),
            // not the index count. The buffer holds count * 3 indices.
            let indexCount = faceElement.count * faceElement.indexCountPerPrimitive
            guard indexCount >= 3 else { continue }

            let inv = simd_inverse(mesh.transform)
            let localOrigin4 = inv * SIMD4<Float>(origin, 1)
            let localDir4 = inv * SIMD4<Float>(direction, 0)
            let localOrigin = SIMD3<Float>(localOrigin4.x, localOrigin4.y, localOrigin4.z)
            let localDir = SIMD3<Float>(localDir4.x, localDir4.y, localDir4.z)

            let vertexBase = vertexSource.buffer.contents()
                .advanced(by: vertexSource.offset)
            let vertexCount = vertexSource.count
            let vertexStride = vertexSource.stride

            let indexBase = faceElement.buffer.contents()
            let bytesPerIndex = faceElement.bytesPerIndex
            let indexLimit = indexCount * bytesPerIndex

            func vertex(_ index: Int) -> SIMD3<Float>? {
                guard index >= 0, index < vertexCount else { return nil }
                let p = vertexBase.advanced(by: index * vertexStride)
                    .assumingMemoryBound(to: Float.self)
                return SIMD3<Float>(p[0], p[1], p[2])
            }

            var i = 0
            while i + 2 < indexCount {
                let offset = i * bytesPerIndex
                guard offset + 3 * bytesPerIndex <= indexLimit else { break }

                let i0: Int
                let i1: Int
                let i2: Int
                if bytesPerIndex == 4 {
                    let p = indexBase.advanced(by: offset).assumingMemoryBound(to: UInt32.self)
                    i0 = Int(p[0]); i1 = Int(p[1]); i2 = Int(p[2])
                } else {
                    let p = indexBase.advanced(by: offset).assumingMemoryBound(to: UInt16.self)
                    i0 = Int(p[0]); i1 = Int(p[1]); i2 = Int(p[2])
                }
                i += 3

                guard let a = vertex(i0), let b = vertex(i1), let c = vertex(i2) else { continue }

                let centroid = (a + b + c) / 3
                let rel = centroid - localOrigin
                let along = simd_dot(rel, localDir)
                if along < 0.05 || along > nearest + 0.6 { continue }
                let perpendicular = simd_length(rel - localDir * along)
                if perpendicular > 0.9 { continue }

                if let t = rayTriangle(localOrigin, localDir, a, b, c), t > 0.05, t < nearest {
                    nearest = t
                    found = true
                }
            }
        }

        return found ? nearest : nil
    }

    // Möller–Trumbore, no back-face culling: a wall is a wall from both sides.
    private func rayTriangle(
        _ origin: SIMD3<Float>,
        _ direction: SIMD3<Float>,
        _ a: SIMD3<Float>,
        _ b: SIMD3<Float>,
        _ c: SIMD3<Float>
    ) -> Float? {
        let edge1 = b - a
        let edge2 = c - a
        let pvec = simd_cross(direction, edge2)
        let determinant = simd_dot(edge1, pvec)
        if abs(determinant) < 1e-6 { return nil }
        let invDet = 1 / determinant

        let tvec = origin - a
        let u = simd_dot(tvec, pvec) * invDet
        if u < 0 || u > 1 { return nil }

        let qvec = simd_cross(tvec, edge1)
        let v = simd_dot(direction, qvec) * invDet
        if v < 0 || u + v > 1 { return nil }

        return simd_dot(edge2, qvec) * invDet
    }

    private func position(_ m: simd_float4x4) -> SIMD3<Float> {
        SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
    }

    private func forward(_ m: simd_float4x4) -> SIMD3<Float> {
        simd_normalize(-SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z))
    }
}
