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
    private var mapTimer: Timer?
    private var lastMapSent = Date.distantPast
    private var worldMapApplied = false
    private var mapsSent = 0
    private var lastMapPeerCount = 0
    private var sentMapThisMatch = false

    // MARK: - setup

    func attach(to game: GameModel) {
        guard self.game == nil else { return }
        self.game = game
        game.onCollabData = { [weak self] data in
            self?.applyCollaboration(data)
        }
        game.onWorldMapData = { [weak self] data in
            self?.applyWorldMap(data)
        }
        // Host: push a world map as soon as anyone connects, and again when the
        // round starts, so every client runs in the host's coordinate frame.
        game.$connectedCount
            .receive(on: RunLoop.main)
            .sink { [weak self] count in
                guard count > 0 else { return }
                self?.sendWorldMapIfPossible()
            }
            .store(in: &cancellables)
        game.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                guard let self else { return }
                if phase == .playing {
                    self.sendWorldMapIfPossible()
                } else {
                    self.sentMapThisMatch = false
                    self.mapsSent = 0
                }
            }
            .store(in: &cancellables)
        mapTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.sendWorldMapIfPossible()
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

        sceneView = view
        return view
    }

    func stop() {
        sceneView?.session.pause()
    }

    // MARK: - ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard let game, game.phase == .playing else { return }
        ensureRig()
        let now = Date()
        if now.timeIntervalSince(lastPoseSent) >= 0.1 {
            lastPoseSent = now
            game.broadcastPose(frame.camera.transform)
        }
    }

    func session(_ session: ARSession, didOutputCollaborationData data: ARSession.CollaborationData) {
        guard let game else { return }
        let archived = (try? NSKeyedArchiver.archivedData(withRootObject: data, requiringSecureCoding: true))
            ?? (try? NSKeyedArchiver.archivedData(withRootObject: data, requiringSecureCoding: false))
        guard let archivedData = archived else { return }
        game.connectivity.sendCollaboration(archivedData, reliable: data.priority == .critical)
    }

    // Host side: archive the live world map and ship it to every guest. This
    // gives guests the host's exact origin instead of waiting on a mid-match
    // collaborative merge.
    private func sendWorldMapIfPossible() {
        guard let game, game.isHost, game.connectedCount > 0 else { return }
        let peerCount = game.connectedCount
        let newPeer = peerCount != lastMapPeerCount
        // One map at match start, one per roster change, then a few spaced
        // retries for guests whose relocalization has not converged yet.
        guard (!sentMapThisMatch || newPeer || mapsSent < 6), mapsSent < 10,
              Date().timeIntervalSince(lastMapSent) > 2,
              let session = sceneView?.session,
              let frame = session.currentFrame,
              frame.worldMappingStatus == .mapped || frame.worldMappingStatus == .extending
        else { return }
        lastMapSent = Date()
        lastMapPeerCount = peerCount
        sentMapThisMatch = true
        mapsSent += 1

        // Only ARSession can mint a world map; the frame exposes status, not
        // the map itself. Async on an arbitrary queue, so hop back to main.
        let connectivity = game.connectivity
        session.getCurrentWorldMap { map, _ in
            guard let map else { return }
            guard let data = (try? NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true))
                    ?? (try? NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: false))
            else { return }
            DispatchQueue.main.async {
                connectivity.sendWorldMap(data)
            }
        }
    }

    // Guest side: run the session from the host's map. Relocalization puts the
    // camera in the host's world frame, so pose broadcasts compare directly.
    private func applyWorldMap(_ archived: Data) {
        guard let game, !game.isHost, !worldMapApplied, let view = sceneView else { return }
        guard let map = (try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: archived))
                ?? (NSKeyedUnarchiver.unarchiveObject(with: archived) as? ARWorldMap)
        else { return }
        worldMapApplied = true

        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal]
        config.environmentTexturing = .automatic
        config.worldAlignment = .gravity
        config.isCollaborationEnabled = true
        config.initialWorldMap = map
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])

        // A session reset swaps the point-of-view node; re-hang the weapon on
        // the new one next frame or the gun vanishes after relocalizing.
        rigBuilt = false
        rigNode?.removeFromParentNode()
        rigNode = nil
        swayNode = nil
        kickNode = nil
        muzzleNode = nil
        flashNode = nil
    }

    private func applyCollaboration(_ archived: Data) {
        guard let sceneView else { return }
        guard let data = (try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: ARSession.CollaborationData.self,
            from: archived
        )) ?? (NSKeyedUnarchiver.unarchiveObject(with: archived) as? ARSession.CollaborationData)
        else { return }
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
        // Ray-to-target distance, not an aim cone. The opponent's pose is their
        // iPad (chest-to-face height), so a ray that passes within this radius
        // counts as a tag. Hip fire stays generous, aim mode tightens it.
        let radius: Float = game.aiming ? 1.0 : 1.25
        let maxDistance = Float(GameModel.maxHitDistance)

        var best: (hit: Hit, along: Float)?

        for entry in game.roster where entry.team != team && entry.id != game.myID {
            guard let targetMatrix = game.poses[entry.id], game.isAlive(entry.id) else { continue }
            let target = position(targetMatrix)
            let toTarget = target - origin
            let along = simd_dot(toTarget, dir)
            guard along > 0.3, along < maxDistance else { continue }
            let perpendicular = simd_length(toTarget - dir * along)
            guard perpendicular < radius else { continue }

            if best == nil || along < best!.along {
                best = (Hit(playerID: entry.id, distance: along, point: target), along)
            }
        }

        guard let hit = best?.hit else { return nil }
        if isBlocked(from: origin, direction: dir, targetDistance: hit.distance) {
            return nil
        }
        return hit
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
