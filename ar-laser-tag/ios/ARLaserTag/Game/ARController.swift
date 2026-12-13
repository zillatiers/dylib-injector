import ARKit
import SceneKit
import SwiftUI
import UIKit
import Combine
import CoreImage
import simd

// One COLOUR TEST pass, packaged for the bench screen. Built on the main
// thread after ColourDetector has finished; the mask images never cross
// threads.
struct ColourProbe {
    struct Row: Identifiable {
        let id: String
        let name: String
        let maskPixels: Int
        let components: Int
        let aimInside: Bool
        let deltaE: Float
        let componentWidth: Int
        let candidate: Bool
        let mask: UIImage?
    }

    let at: Date
    let playerID: String?
    let playerName: String
    let reason: String
    let roi: CGFloat
    let componentWidth: Int
    let deltaE: Float
    let distance: Float
    let ms: Double
    let humanCheck: String
    let rows: [Row]
}

// A colour sample that could not be taken, with the sentence the setup screen
// shows. Result needs an Error, so the message travels in one.
struct ColourSampleError: Error {
    let message: String
}

// Owns the AR session, the weapon rig, world-shared hit testing and the
// per-frame pose broadcast. No avatars: opponents are the real people in the
// room; the app only knows where their iPad is in the shared AR world.
final class ARController: NSObject, ObservableObject, ARSessionDelegate {
    @Published var aiming = false
    // What the last trigger pull actually did, in words: "HIT Zuo 3.2 m",
    // "BLOCKED wall 1.4 m", "NO POSE", "SAME TEAM". The old build discarded
    // every shot silently, which is why a dead match looked identical to a
    // working one. The HUD shows this for two seconds after each shot.
    @Published var lastShotReport: String = ""
    // Live opponent state, updated at 4 Hz: distance and pose age, so a broken
    // collaboration link is visible before a single shot is fired.
    @Published var targetTelemetry: String = ""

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
    private var lastTelemetryAt = Date.distantPast
    private var cancellables = Set<AnyCancellable>()
    private var rigBuilt = false
    private var loggedPlayingFrame = false
    // The configuration the session ran with, kept so a resume can restart the
    // exact same world instead of guessing a new one.
    private var lastConfiguration: ARWorldTrackingConfiguration?
    private var suspended = false
    private var lastRestartAt = Date.distantPast
    // One line per target per session: the geometry a shot is actually tested
    // against. If a game still feels off, the log says which body was used.
    private var loggedProfiles = Set<String>()
    // Re-ID shots do Vision off the main thread. Serial so two fast trigger
    // pulls cannot interleave their reports.
    private let reidShotQueue = DispatchQueue(label: "arlasertag.reid.shot", qos: .userInitiated)

    // Phase E lock-on. The loop reads the camera five times a second while a
    // match is live, and the HUD shows what it sees even when it sees nothing.
    // The shot path borrows a lock only if it is younger than 0.3 s and the
    // crosshair still sits inside the same instance.
    @Published var lockText: String = ""
    @Published var lockIsEnemy = false
    @Published var scopeImage: UIImage?
    private var lockTimer: Timer?
    private let lockQueue = DispatchQueue(label: "arlasertag.reid.lock", qos: .userInitiated)
    private var lockBusy = false
    private var highResBusy = false
    private var lockSamples: [LockSample] = []
    private var lastLockSample: LockSample?
    private var lastScopeAt = Date.distantPast
    // The format the session started with, so turning high-res off returns to
    // it instead of guessing.
    private var baseVideoFormat: ARConfiguration.VideoFormat?

    // Phase F colour loop. Same HUD fields as the re-ID lock (lockText,
    // lockIsEnemy) so the view does not care which mechanism produced them.
    // The shot borrows the newest sample only while it is under 0.3 s old.
    struct ColourLockSample {
        let playerID: String?
        let roi: CGFloat
        let componentWidth: Int
        let deltaE: Float
        let aimInside: Bool
        let at: Date
        let componentBox: CGRect
        let distance: Float
        let confidence: Float
    }
    @Published var colourProbe: ColourProbe?
    @Published var colourProbeBusy = false
    // Why the bench has no numbers yet, in words. Empty once a pass lands.
    @Published var colourProbeNote = ""
    private var colourSamples: [ColourLockSample] = []
    private var lastColourLock: ColourLockSample?
    private var lastColourDetectID: String?
    private var colourLoopTimer: Timer?
    private var colourBusy = false
    private let colourQueue = DispatchQueue(label: "arlasertag.colour", qos: .userInitiated)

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
        game.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncLockLoop()
            }
            .store(in: &cancellables)
        game.$useLockOn
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncLockLoop()
            }
            .store(in: &cancellables)
        game.$hitMode
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncLockLoop()
            }
            .store(in: &cancellables)
        audio.start()
        applyHighResolutionSetting()
    }

    // The loop runs only during a live match and only for the mode in play.
    // Phase, hit mode and the re-ID toggles all land here, so switching mode
    // mid-round clears the HUD instead of leaving a stale name behind.
    private func syncLockLoop() {
        guard let game else { return }
        let colour = game.phase == .playing && game.hitMode == .colour
        let reid = game.phase == .playing
            && game.hitMode == .reID
            && game.useReID
            && game.useLockOn

        if colour {
            if lockTimer != nil { stopLockLoop() }
            startColourLoop()
        } else if reid {
            if colourLoopTimer != nil { stopColourLoop() }
            startLockLoop()
        } else {
            stopColourLoop()
            stopLockLoop()
        }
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

        lastConfiguration = config
        baseVideoFormat = config.videoFormat
        sceneView = view
        if game?.highResCapture == true {
            applyHighResolutionSetting()
        }
        return view
    }

    // E7. `captureHighResolutionFrame` only delivers when the running video
    // format supports it. The recommended format is the one the system
    // guarantees; on a device without one the setting stays off and the lobby
    // toggle does nothing worse than a log line.
    func applyHighResolutionSetting() {
        guard let sceneView, let game, var config = lastConfiguration else { return }
        let current = config.videoFormat
        if game.highResCapture {
            guard let high = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing else {
                Diag.log("highres format=none")
                return
            }
            guard current != high else { return }
            config.videoFormat = high
            lastConfiguration = config
            sceneView.session.run(config, options: [])
            Diag.log("highres format on")
        } else {
            guard let baseVideoFormat, current != baseVideoFormat else { return }
            config.videoFormat = baseVideoFormat
            lastConfiguration = config
            sceneView.session.run(config, options: [])
            Diag.log("highres format off")
        }
    }

    func stop() {
        sceneView?.session.pause()
    }

    // MARK: - session life

    // The system pauses ARKit whenever the app leaves the screen, locks, or is
    // interrupted. The AR view keeps painting its last frame, so a dead session
    // looks exactly like a live one until the poses stop arriving. Pause on the
    // way out and re-run the same configuration on the way back: no
    // .resetTracking, so the merged world and every anchor survive.
    func suspend() {
        guard let sceneView, !suspended else { return }
        suspended = true
        Diag.log("ar suspend")
        sceneView.session.pause()
    }

    func resume() {
        guard suspended, let sceneView, let lastConfiguration else { return }
        suspended = false
        Diag.log("ar resume")
        sceneView.session.run(lastConfiguration, options: [])
    }

    // Belt and braces for the cases ARKit does not report: a stale frame means
    // no poses, no hit tests and a gun that does nothing. Check the capture
    // clock and restart the configuration, throttled so a genuinely broken
    // camera cannot spin.
    func ensureRunning() {
        guard let sceneView, let lastConfiguration else { return }
        let age = sceneView.session.currentFrame.map { CACurrentMediaTime() - $0.timestamp }
        guard age == nil || age! > 0.5 else { return }
        let now = Date()
        guard now.timeIntervalSince(lastRestartAt) > 2.0 else { return }
        lastRestartAt = now
        Diag.log(String(format: "ar stale frame age=%@ restart", age.map { String(format: "%.2f", $0) } ?? "none"))
        suspended = true
        sceneView.session.run(lastConfiguration, options: [])
        suspended = false
    }

    // A rendered frame of the live AR view, camera feed included. The body
    // capture calls this a handful of times per pass to keep a real photograph
    // of the player, not just numbers. Must run on the main thread; the AR
    // delegate hops here synchronously (a few tens of ms, three times a scan).
    //
    // `clean` hides the weapon rig for the frame so the photo is of the person,
    // not the virtual gun. The rig is restored before the caller gets the image.
    func snapshot(clean: Bool = false) -> UIImage? {        guard let sceneView else { return nil }
        let work = { () -> UIImage? in
            guard clean else { return sceneView.snapshot() }
            let rigWasHidden = self.rigNode?.isHidden ?? false
            let flashWasHidden = self.flashNode?.isHidden ?? false
            let swayWasHidden = self.swayNode?.isHidden ?? false
            self.rigNode?.isHidden = true
            self.flashNode?.isHidden = true
            self.swayNode?.isHidden = true
            let image = sceneView.snapshot()
            self.rigNode?.isHidden = rigWasHidden
            self.flashNode?.isHidden = flashWasHidden
            self.swayNode?.isHidden = swayWasHidden
            return image
        }
        if Thread.isMainThread { return work() }
        var image: UIImage?
        DispatchQueue.main.sync { image = work() }
        return image
    }

    // The current AR frame, for callers that need the camera pose, intrinsics
    // and the captured image at one instant (calibration). Main thread only.
    func currentFrame() -> ARFrame? {
        sceneView?.session.currentFrame
    }

    // Which landscape side the interface is on. The app is landscape-only, but
    // both sides are allowed and they need different image rotations, so the
    // calibration asks the window instead of assuming. Main thread only.
    func interfaceOrientation() -> UIInterfaceOrientation {
        sceneView?.window?.windowScene?.interfaceOrientation ?? .landscapeRight
    }

    // Raw camera frame as an image, without the SceneKit render. Fallback for a
    // snapshot that comes back black (the mini occasionally hands one over
    // while the render tree is settling). Main thread only, like snapshot().
    func cameraImage() -> UIImage? {
        guard let pixel = sceneView?.session.currentFrame?.capturedImage else { return nil }
        let ci = CIImage(cvPixelBuffer: pixel)
        let context = CIContext(options: nil)
        guard let cg = context.createCGImage(ci, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // LiDAR centre depth, current frame. Used by the self scan to place the
    // subject at a real distance so the photo measurements are metric.
    func centreDepth() -> Float? {
        guard let frame = sceneView?.session.currentFrame, let depth = frame.sceneDepth else { return nil }
        let value = centerDepth(depth.depthMap)
        return value > 0.3 ? value : nil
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

        if game.phase == .playing, now.timeIntervalSince(lastTelemetryAt) >= 0.25 {
            lastTelemetryAt = now
            publishTelemetry()
        }
    }

    // Four times a second, in words, so the HUD can show whether the opponent
    // is actually locatable. A match where collaboration never merged looks
    // exactly like a match where it did, until now.
    private func publishTelemetry() {
        guard let game else { return }
        guard let frame = sceneView?.session.currentFrame else { return }
        let enemies = game.roster.filter { $0.team != game.myTeam && $0.id != game.myID }
        guard let enemy = enemies.first else {
            updateTelemetry("NO ENEMY · CHECK TEAMS")
            return
        }
        guard let pose = game.livePose(enemy.id, maxAge: 5) else {
            updateTelemetry("NO POSE · \(enemy.name.uppercased())")
            return
        }
        let distance = simd_length(position(pose) - position(frame.camera.transform))
        let age = game.poseAge(enemy.id) ?? 99
        updateTelemetry(String(format: "ENEMY %@ %.1f m · %.1fs", enemy.name.uppercased(), distance, age))
    }

    private func updateTelemetry(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.targetTelemetry != text else { return }
            self.targetTelemetry = text
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        Diag.log("ar failed \(error.localizedDescription)")
    }

    func sessionWasInterrupted(_ session: ARSession) {
        suspended = true
        Diag.log("ar interrupted")
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        Diag.log("ar interruption ended")
        // ARKit wants an explicit run after the interruption; force the guard
        // past the suspended check.
        suspended = true
        resume()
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
        // A paused session still answers with its last frame; a trigger pull on
        // that frame resolves against geometry the camera can no longer see.
        // Wake the session first, then let this shot use the fresh truth.
        ensureRunning()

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

        // The mode picks the mechanism. Colour is the default; re-ID keeps its
        // own path behind its own switches; pose is the original geometric
        // test and the fallback that needs no setup at all.
        if game.hitMode == .colour {
            fireColourShot()
            return
        }
        if game.hitMode == .reID, game.useReID {
            fireReIDShot()
            return
        }

        switch resolveShot() {
        case .hit(let hit):
            tracer(to: hit.point)
            report("HIT \(hit.name.uppercased()) · \(String(format: "%.1f", hit.distance)) m")
            game.localHit(targetID: hit.playerID, distance: Double(hit.distance))
        case .miss(let why):
            report(why)
            if let frame = sceneView?.session.currentFrame {
                let m = frame.camera.transform
                let origin = position(m)
                let dir = forward(m)
                tracer(to: origin + dir * 40)
            }
        }
    }

    // Every trigger pull says what it did. Silence was the old build's worst
    // behaviour: a blocked shot, a stale pose and a same-team filter all looked
    // identical to a miss.
    private func report(_ text: String) {
        Diag.log("shot \(text)")
        if Thread.isMainThread {
            lastShotReport = text
        } else {
            DispatchQueue.main.async { [weak self] in self?.lastShotReport = text }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            guard let self, self.lastShotReport == text else { return }
            self.lastShotReport = ""
        }
    }

    // MARK: - re-ID shot and lock-on

    // E8: one sample every 200 ms from the camera, aggregated over the last
    // five reads. A lock needs three accepted reads of the same player with
    // the aim pixel inside the instance, so a single lucky frame cannot move
    // a hit and a moving bystander cannot inherit someone else's name.
    private struct LockSample {
        let id: String?
        let accepted: Bool
        let aimInside: Bool
        let at: Date
        let distance: Float
        let confidence: Float
        let px: CGFloat
        let instanceID: String
        let instanceBox: CGRect
        let matchDistance: Float
    }

    // The single crosshair -> image pixel mapping. Centre of the view is the
    // crosshair; the test bench passes its own point through the same maths.
    func aimPixel(frame: ARFrame, aimed: Bool) -> CGPoint {
        let size = CGSize(
            width: CVPixelBufferGetWidth(frame.capturedImage),
            height: CVPixelBufferGetHeight(frame.capturedImage)
        )
        let view = sceneView?.bounds.size ?? CGSize(width: size.height, height: size.width)
        let point = CGPoint(x: view.width * 0.5, y: view.height * 0.5)
        return PersonReID.aimPixel(viewSize: view, imageSize: size, viewPoint: point)
    }

    func aimPixel(frame: ARFrame, viewPoint: CGPoint) -> CGPoint {
        let size = CGSize(
            width: CVPixelBufferGetWidth(frame.capturedImage),
            height: CVPixelBufferGetHeight(frame.capturedImage)
        )
        let view = sceneView?.bounds.size ?? CGSize(width: size.height, height: size.width)
        return PersonReID.aimPixel(viewSize: view, imageSize: size, viewPoint: viewPoint)
    }

    private func name(for id: String) -> String {
        game?.roster.first(where: { $0.id == id })?.name ?? "?"
    }

    private func fireReIDShot() {
        guard let game else { return }
        if let frame = sceneView?.session.currentFrame {
            let p = aimPixel(frame: frame, aimed: game.aiming)
            Diag.log(String(format: "shot aim px=%.0f,%.0f", p.x, p.y))
        }
        let gallery = ReIDGallery.shared.snapshot().filter { $0.key != game.myID }
        guard !gallery.isEmpty else {
            Diag.log("reid shot gallery=empty")
            report("NOT A PLAYER · NO TAG")
            return
        }

        if game.useLockOn, let lock = usableLock() {
            deliverLock(lock)
            return
        }

        if game.useLockOn {
            // A target that changed inside the rolling window is not a lock.
            let ids = Set(lockSamples.suffix(5).filter { $0.accepted && $0.id != nil }.compactMap { $0.id })
            if ids.count > 1 {
                report("UNSURE · NO TAG")
                Diag.log("shot lock-on result=unsure target=mixed est=0")
                return
            }
        }

        fireImmediateReID()
    }

    // A lock is usable only while it is younger than 0.3 s and the crosshair
    // still sits inside the same instance. Otherwise the shot pays for one
    // fresh E2-E5 pass and must pass the gates itself.
    private func usableLock() -> LockSample? {
        guard let sample = lastLockSample,
              sample.accepted, sample.aimInside,
              Date().timeIntervalSince(sample.at) < 0.3,
              let frame = sceneView?.session.currentFrame else { return nil }
        let aim = aimPixel(frame: frame, aimed: true)
        let tolerance = max(2, sample.instanceBox.height * PersonReID.aimToleranceFraction)
        let box = sample.instanceBox.insetBy(dx: -tolerance, dy: -tolerance)
        return box.contains(aim) ? sample : nil
    }

    private func deliverLock(_ lock: LockSample) {
        guard let game, let id = lock.id,
              let entry = game.roster.first(where: { $0.id == id }) else {
            report("UNSURE · NO TAG")
            return
        }
        if entry.team == game.myTeam {
            report("SAME TEAM · \(entry.name.uppercased())")
            Diag.log(String(format: "shot lock-on result=team target=%@ est=%.1f", entry.name, lock.distance))
            return
        }
        report(String(
            format: "HIT %@ · ~%.1f m · d=%.2f",
            entry.name.uppercased(),
            lock.distance,
            lock.matchDistance
        ))
        if let frame = sceneView?.session.currentFrame {
            let m = frame.camera.transform
            tracer(to: position(m) + forward(m) * max(1, min(lock.distance, 40)))
        }
        game.localHit(
            targetID: id,
            distance: Double(lock.distance),
            confidence: lock.confidence,
            estimatedDistance: Double(lock.distance)
        )
        Diag.log(String(
            format: "shot lock-on result=hit target=%@ est=%.1f conf=%.2f",
            entry.name, lock.distance, lock.confidence
        ))
    }

    private func fireImmediateReID() {
        guard let game, let frame = sceneView?.session.currentFrame else {
            report("NO AR FRAME")
            return
        }
        let enrolled = Array(ReIDGallery.shared.snapshot().values).filter { $0.id != game.myID }
        guard !enrolled.isEmpty else {
            report("NOT A PLAYER · NO TAG")
            return
        }

        let buffer = frame.capturedImage
        let orientation = PersonReID.visionOrientation(for: interfaceOrientation())
        let fy = frame.camera.intrinsics[1][1]
        let aim = aimPixel(frame: frame, aimed: game.aiming)
        let depth: Float? = frame.sceneDepth.map { centerDepth($0.depthMap) }
        let transform = frame.camera.transform
        let origin = position(transform)
        let direction = forward(transform)
        let calibration = ReIDCalibrationStore.shared.current
        let started = CACurrentMediaTime()

        processShot(buffer, orientation: orientation, fy: fy, aim: aim,
                    enrolled: enrolled, calibration: calibration) { [weak self] reading in
            guard let self, let game = self.game, game.phase == .playing, game.alive else { return }
            guard let reading else {
                self.report("UNSURE · NO TAG")
                Diag.log("shot lock-on result=embed target=none est=0")
                return
            }
            if game.highResCapture, reading.framePixelHeight > 0, reading.framePixelHeight < 160 {
                self.requestHighResolutionFrame { [weak self] high in
                    guard let self else { return }
                    guard let high else {
                        self.finishShot(reading, origin: origin, direction: direction, depth: depth, started: started)
                        return
                    }
                    let fy2 = high.camera.intrinsics[1][1]
                    let depth2: Float? = high.sceneDepth.map { self.centerDepth($0.depthMap) } ?? depth
                    self.processShot(high.capturedImage, orientation: orientation, fy: fy2, aim: aim,
                                     enrolled: enrolled, calibration: calibration) { second in
                        self.finishShot(second ?? reading, origin: origin, direction: direction, depth: depth2, started: started)
                    }
                }
            } else {
                self.finishShot(reading, origin: origin, direction: direction, depth: depth, started: started)
            }
        }
    }

    private func processShot(
        _ buffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        fy: Float,
        aim: CGPoint,
        enrolled: [PersonReID.Enrolled],
        calibration: ReIDCalibration,
        completion: @escaping (PersonReID.Reading?) -> Void
    ) {
        reidShotQueue.async {
            guard let upright = PersonReID.uprightImage(buffer, orientation: orientation) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let reading = PersonReID.read(
                upright: upright,
                aim: aim,
                enrolled: enrolled,
                calibration: calibration,
                fy: fy
            )
            DispatchQueue.main.async { completion(reading) }
        }
    }

    private func finishShot(
        _ reading: PersonReID.Reading,
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        depth: Float?,
        started: CFTimeInterval
    ) {
        guard let game, game.phase == .playing, game.alive else { return }
        let elapsed = (CACurrentMediaTime() - started) * 1000
        Diag.log(String(
            format: "reid gate reason=%@ px=%.0f ms=%d",
            reading.reason, reading.pixelHeight, Int(elapsed)
        ))
        if let best = reading.best {
            Diag.log(String(
                format: "reid match %@ w=%.3f t=%.3f c=%.3f pass=%@ bucket=%@",
                name(for: best.id), best.whole, best.torso, best.colour,
                best.passes ? "true" : "false", reading.bucket.rawValue
            ))
        }

        guard reading.accepted,
              let best = reading.best,
              let entry = game.roster.first(where: { $0.id == best.id }) else {
            report(reidHUD(reading))
            Diag.log(String(format: "shot lock-on result=%@ target=none est=0", reading.reason))
            tracer(to: origin + direction * 40)
            return
        }

        let distance = shotDistance(reading, playerID: entry.id, lidar: depth)
        if entry.team == game.myTeam {
            report("SAME TEAM · \(entry.name.uppercased())")
            Diag.log(String(format: "shot lock-on result=team target=%@ est=%.1f", entry.name, distance))
            return
        }

        report(String(
            format: "HIT %@ · ~%.1f m · d=%.2f",
            entry.name.uppercased(),
            distance,
            best.whole
        ))
        tracer(to: origin + direction * max(1, min(distance, 40)))
        game.localHit(
            targetID: entry.id,
            distance: Double(distance),
            confidence: reading.confidence,
            estimatedDistance: Double(distance)
        )
        Diag.log(String(
            format: "shot lock-on result=hit target=%@ est=%.1f conf=%.2f",
            entry.name, distance, reading.confidence
        ))
    }

    private func reidHUD(_ reading: PersonReID.Reading) -> String {
        switch reading.reason {
        case "no person": return "NO PERSON · NO TAG"
        case "between": return "MISS"
        case "small", "aspect", "pose": return "NOT A PERSON · NO TAG"
        case "low res": return "LOW RES · NO TAG"
        case "not player": return "NOT A PLAYER · NO TAG"
        default: return "UNSURE · NO TAG"
        }
    }

    private func shotDistance(
        _ reading: PersonReID.Reading,
        playerID: String,
        lidar: Float?
    ) -> Float {
        if let lidar, lidar > 0.3, lidar < 5 {
            return max(1, min(100, lidar))
        }
        let height = game?.bodyProfile(for: playerID).height ?? 1.70
        let metres = PersonReID.metres(reading: reading, enrolledHeight: height)
        return metres > 0 ? metres : 1
    }

    // MARK: - lock loop

    private func startLockLoop() {
        guard lockTimer == nil else { return }
        if lockText.isEmpty { lockText = "NO PERSON" }
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.lockPass()
        }
        RunLoop.main.add(timer, forMode: .common)
        lockTimer = timer
    }

    private func stopLockLoop() {
        lockTimer?.invalidate()
        lockTimer = nil
        lockBusy = false
        highResBusy = false
        lockSamples.removeAll()
        lastLockSample = nil
        if !lockText.isEmpty { lockText = "" }
        lockIsEnemy = false
        scopeImage = nil
    }

    private func lockPass() {
        guard let game, game.phase == .playing,
              game.useReID, game.useLockOn,
              !lockBusy else { return }
        guard let frame = sceneView?.session.currentFrame else { return }
        let enrolled = Array(ReIDGallery.shared.snapshot().values).filter { $0.id != game.myID }
        guard !enrolled.isEmpty else { return }

        let buffer = frame.capturedImage
        let orientation = PersonReID.visionOrientation(for: interfaceOrientation())
        let fy = frame.camera.intrinsics[1][1]
        let aim = aimPixel(frame: frame, aimed: game.aiming)
        let depth: Float? = frame.sceneDepth.map { centerDepth($0.depthMap) }
        let calibration = ReIDCalibrationStore.shared.current
        let wantScope = game.showScope && game.aiming

        lockBusy = true
        lockQueue.async { [weak self] in
            guard let self else { return }
            guard let upright = PersonReID.uprightImage(buffer, orientation: orientation) else {
                DispatchQueue.main.async { self.lockBusy = false }
                return
            }
            let reading = PersonReID.read(
                upright: upright,
                aim: aim,
                enrolled: enrolled,
                calibration: calibration,
                fy: fy
            )
            var scope: UIImage?
            if wantScope, Date().timeIntervalSince(self.lastScopeAt) > 0.25 {
                self.lastScopeAt = Date()
                scope = PersonReID.scopeImage(upright, aim: aim)
            }
            DispatchQueue.main.async {
                self.lockBusy = false
                self.applyLock(
                    reading,
                    depth: depth,
                    aim: aim,
                    enrolled: enrolled,
                    calibration: calibration,
                    orientation: orientation,
                    scope: scope,
                    allowBoost: true
                )
            }
        }
    }

    private func applyLock(
        _ reading: PersonReID.Reading,
        depth: Float?,
        aim: CGPoint,
        enrolled: [PersonReID.Enrolled],
        calibration: ReIDCalibration,
        orientation: CGImagePropertyOrientation,
        scope: UIImage?,
        allowBoost: Bool
    ) {
        guard let game, game.phase == .playing, game.useLockOn else { return }
        if let scope { scopeImage = scope }

        if allowBoost, game.highResCapture,
           reading.framePixelHeight > 0, reading.framePixelHeight < 160,
           !highResBusy {
            highResBusy = true
            requestHighResolutionFrame { [weak self] frame in
                guard let self else { return }
                guard let frame else {
                    self.highResBusy = false
                    return
                }
                let buffer = frame.capturedImage
                let fy = frame.camera.intrinsics[1][1]
                let depth2: Float? = frame.sceneDepth.map { self.centerDepth($0.depthMap) } ?? depth
                self.lockQueue.async {
                    guard let upright = PersonReID.uprightImage(buffer, orientation: orientation) else {
                        DispatchQueue.main.async { self.highResBusy = false }
                        return
                    }
                    let second = PersonReID.read(
                        upright: upright,
                        aim: aim,
                        enrolled: enrolled,
                        calibration: calibration,
                        fy: fy
                    )
                    DispatchQueue.main.async {
                        self.highResBusy = false
                        self.applyLock(
                            second,
                            depth: depth2,
                            aim: aim,
                            enrolled: enrolled,
                            calibration: calibration,
                            orientation: orientation,
                            scope: nil,
                            allowBoost: false
                        )
                    }
                }
            }
            return
        }

        let distance = reading.accepted
            ? shotDistance(reading, playerID: reading.best?.id ?? "", lidar: depth)
            : 0
        let sample = LockSample(
            id: reading.accepted ? reading.best?.id : nil,
            accepted: reading.accepted,
            aimInside: reading.aimInside,
            at: Date(),
            distance: distance,
            confidence: reading.confidence,
            px: reading.pixelHeight,
            instanceID: reading.instanceID,
            instanceBox: reading.instanceBox,
            matchDistance: reading.best?.whole ?? 0
        )
        lockSamples.append(sample)
        if lockSamples.count > 5 {
            lockSamples.removeFirst(lockSamples.count - 5)
        }

        let accepted = lockSamples.filter { $0.accepted && $0.aimInside && $0.id != nil }
        let counts = Dictionary(grouping: accepted.compactMap { $0.id }, by: { $0 })
            .mapValues { $0.count }

        if let top = counts.max(by: { $0.value < $1.value }),
           top.value >= 3,
           let newest = accepted.last(where: { $0.id == top.key }),
           let entry = game.roster.first(where: { $0.id == top.key }) {
            let votes = top.value
            let teamText = entry.team == game.myTeam
                ? "TEAM"
                : String(format: "ENEMY ~%.0f m", newest.distance)
            let text = "LOCK \(entry.name.uppercased()) · \(teamText)"
            if text != lockText {
                lockText = text
                Diag.log(String(
                    format: "lock %@ votes=%d/5 px=%.0f",
                    entry.name, votes, reading.pixelHeight
                ))
            }
            lockIsEnemy = entry.team != game.myTeam
            lastLockSample = newest
        } else {
            lastLockSample = nil
            lockIsEnemy = false
            let text: String
            if !accepted.isEmpty {
                text = "UNSURE"
            } else {
                switch reading.reason {
                case "no person", "between":
                    text = "NO PERSON"
                case "small", "aspect", "pose":
                    text = "NOT A PERSON"
                case "not player":
                    text = "NOT A PLAYER"
                case "low res":
                    text = "LOW RES"
                default:
                    text = "UNSURE"
                }
            }
            if text != lockText {
                lockText = text
                Diag.log(String(format: "lock %@ votes=0/5 px=%.0f", text, reading.pixelHeight))
            }
        }
    }

    private func requestHighResolutionFrame(_ completion: @escaping (ARFrame?) -> Void) {
        guard let session = sceneView?.session else {
            completion(nil)
            return
        }
        session.captureHighResolutionFrame { frame, error in
            if let error {
                Diag.log("highres fail \(error.localizedDescription)")
            }
            completion(frame)
        }
    }

    // MARK: - colour shot, lock and bench (Phase F)

    private struct ColourSettings {
        let chroma: Float
        let neutral: Float
        let torsoWidth: Float
        let requirePerson: Bool
        let negatives: [ColourCluster]
    }

    // The crosshair is the view centre, so the mapping is one aspect-fill
    // inversion plus the orientation rotation. The result is in upright-image
    // pixels, the same space ColourDetector searches. Logged once per shot.
    private func colourAim(_ frame: ARFrame) -> (
        point: CGPoint,
        size: CGSize,
        orientation: CGImagePropertyOrientation,
        fx: Float,
        fy: Float
    ) {
        let orientation = PersonReID.visionOrientation(for: interfaceOrientation())
        let bw = CGFloat(CVPixelBufferGetWidth(frame.capturedImage))
        let bh = CGFloat(CVPixelBufferGetHeight(frame.capturedImage))
        let view = sceneView?.bounds.size ?? CGSize(width: bh, height: bw)
        let viewPoint = CGPoint(x: view.width * 0.5, y: view.height * 0.5)
        let bufferPoint = PersonReID.aimPixel(
            viewSize: view,
            imageSize: CGSize(width: bw, height: bh),
            viewPoint: viewPoint
        )

        let point: CGPoint
        switch orientation {
        case .down:
            point = CGPoint(x: bw - 1 - bufferPoint.x, y: bh - 1 - bufferPoint.y)
        case .right:
            point = CGPoint(x: bh - 1 - bufferPoint.y, y: bufferPoint.x)
        case .left:
            point = CGPoint(x: bufferPoint.y, y: bw - 1 - bufferPoint.x)
        default:
            point = bufferPoint
        }

        let size: CGSize
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored:
            size = CGSize(width: bh, height: bw)
        default:
            size = CGSize(width: bw, height: bh)
        }

        let intrinsics = frame.camera.intrinsics
        return (point, size, orientation, intrinsics[0][0], intrinsics[1][1])
    }

    private func logColourAim(_ aim: (point: CGPoint, size: CGSize, orientation: CGImagePropertyOrientation, fx: Float, fy: Float)) {
        Diag.log(String(
            format: "colour aim px=%.0f,%.0f image=%.0fx%.0f",
            aim.point.x, aim.point.y, aim.size.width, aim.size.height
        ))
    }

    // Opponents with a local profile. Teammates stay in the list so a shot on a
    // friend resolves to SAME TEAM instead of falling through to an enemy.
    private func colourEntries() -> [ColourDetector.Entry] {
        guard let game else { return [] }
        let profiles = ColourProfileStore.shared.snapshot()
        return game.roster.compactMap { entry in
            guard entry.id != game.myID, let profile = profiles[entry.id] else { return nil }
            let clusters = profile.clusters
            guard !clusters.isEmpty else { return nil }
            return ColourDetector.Entry(
                id: entry.id,
                name: entry.name,
                clusters: clusters,
                height: game.bodyProfile(for: entry.id).height
            )
        }
    }

    private func colourSettings() -> ColourSettings {
        ColourSettings(
            chroma: Float(game?.colourChromaTolerance ?? 16),
            neutral: Float(game?.colourNeutralTolerance ?? 10),
            torsoWidth: Float(game?.torsoRealWidth ?? 0.40),
            requirePerson: game?.requirePerson ?? true,
            negatives: ColourProfileStore.shared.roomNegatives()
        )
    }

    private func fireColourShot() {
        if let lock = usableColourLock() {
            deliverColourLock(lock)
            return
        }
        fireImmediateColour()
    }

    // A lock is usable only while it is younger than 0.3 s and the aim was
    // inside the component on that pass. The old re-ID freshness, plausibility
    // and occlusion gates do not exist on this path: a wall already blocks the
    // camera's view of the shirt.
    private func usableColourLock() -> ColourLockSample? {
        guard let game,
              let sample = lastColourLock,
              sample.aimInside,
              let id = sample.playerID,
              Date().timeIntervalSince(sample.at) < 0.3,
              game.roster.contains(where: { $0.id == id }) else { return nil }
        return sample
    }

    private func deliverColourLock(_ lock: ColourLockSample) {
        guard let game, let id = lock.playerID,
              let entry = game.roster.first(where: { $0.id == id }) else {
            report("UNSURE · NO TAG")
            return
        }
        let est = String(format: "%.1f", lock.distance)
        if entry.team == game.myTeam {
            report("SAME TEAM · \(entry.name.uppercased())")
            Diag.log("shot colour result=team target=\(entry.name) est=\(est)")
            return
        }

        report(String(format: "HIT %@ · ~%.1f m", entry.name.uppercased(), lock.distance))
        if let frame = sceneView?.session.currentFrame {
            let m = frame.camera.transform
            tracer(to: position(m) + forward(m) * max(1, min(lock.distance, 40)))
        }
        let votes = Float(colourSamples.filter { $0.playerID == id && $0.aimInside }.count) / 6
        let confidence = max(0.5, min(1, votes))
        game.localHit(
            targetID: id,
            distance: Double(lock.distance),
            confidence: confidence,
            estimatedDistance: Double(lock.distance)
        )
        Diag.log(String(
            format: "shot colour result=hit target=%@ est=%@ conf=%.2f",
            entry.name, est, confidence
        ))
    }

    private func fireImmediateColour() {
        guard let frame = sceneView?.session.currentFrame else {
            report("NO AR FRAME")
            return
        }
        let aim = colourAim(frame)
        logColourAim(aim)
        let entries = colourEntries()
        guard !entries.isEmpty else {
            report("NO PERSON · NO TAG")
            Diag.log("colour reject reason=none profiles=0")
            return
        }

        let buffer = frame.capturedImage
        let depth: Float? = frame.sceneDepth.map { centerDepth($0.depthMap) }
        let transform = frame.camera.transform
        let origin = position(transform)
        let direction = forward(transform)
        let settings = colourSettings()

        colourQueue.async { [weak self] in
            guard let self else { return }
            guard let upright = PersonReID.uprightImage(buffer, orientation: aim.orientation) else {
                DispatchQueue.main.async { self.report("NO AR FRAME") }
                return
            }
            let detection = ColourDetector.detect(
                upright: upright,
                aim: aim.point,
                entries: entries,
                negatives: settings.negatives,
                chromaTolerance: settings.chroma,
                neutralTolerance: settings.neutral,
                requirePerson: settings.requirePerson,
                fx: aim.fx,
                fy: aim.fy,
                torsoRealWidth: settings.torsoWidth,
                previews: false
            )
            DispatchQueue.main.async {
                self.finishColour(detection, depth: depth, origin: origin, direction: direction)
            }
        }
    }

    private func finishColour(
        _ detection: ColourDetector.Detection,
        depth: Float?,
        origin: SIMD3<Float>,
        direction: SIMD3<Float>
    ) {
        guard let game, game.phase == .playing, game.alive else { return }
        guard let id = detection.playerID,
              let entry = game.roster.first(where: { $0.id == id }) else {
            report(colourHUD(detection))
            Diag.log("shot colour result=\(detection.reason) target=- est=0")
            tracer(to: origin + direction * 40)
            return
        }

        let distance = colourDistance(detection, depth: depth)
        if entry.team == game.myTeam {
            report("SAME TEAM · \(entry.name.uppercased())")
            Diag.log(String(
                format: "shot colour result=team target=%@ est=%.1f",
                entry.name, distance
            ))
            return
        }

        report(String(format: "HIT %@ · ~%.1f m", entry.name.uppercased(), distance))
        tracer(to: origin + direction * max(1, min(distance, 40)))
        game.localHit(
            targetID: id,
            distance: Double(distance),
            confidence: 0.75,
            estimatedDistance: Double(distance)
        )
        Diag.log(String(
            format: "shot colour result=hit target=%@ est=%.1f conf=0.75",
            entry.name, distance
        ))
    }

    private func colourHUD(_ detection: ColourDetector.Detection) -> String {
        switch detection.reason {
        case "unsure": return "UNSURE · NO TAG"
        case "miss": return "MISS"
        case "clash":
            if let row = detection.rows.first(where: { $0.candidate }) {
                return "COLOUR CLASH · \(row.name.uppercased())"
            }
            return "COLOUR CLASH · NO TAG"
        default: return "NO PERSON · NO TAG"
        }
    }

    private func colourDistance(_ detection: ColourDetector.Detection, depth: Float?) -> Float {
        if let depth, depth > 0.3, depth < 5 {
            return max(1, min(100, depth))
        }
        return max(1, min(100, detection.distance))
    }

    // MARK: - colour lock loop

    private func startColourLoop() {
        guard colourLoopTimer == nil else { return }
        if lockText.isEmpty { lockText = "NO PERSON" }
        let timer = Timer(timeInterval: 0.125, repeats: true) { [weak self] _ in
            self?.colourLockPass()
        }
        RunLoop.main.add(timer, forMode: .common)
        colourLoopTimer = timer
    }

    private func stopColourLoop() {
        colourLoopTimer?.invalidate()
        colourLoopTimer = nil
        colourBusy = false
        colourSamples.removeAll()
        lastColourLock = nil
        lastColourDetectID = nil
        if !lockText.isEmpty { lockText = "" }
        lockIsEnemy = false
    }

    private func colourLockPass() {
        guard let game, game.phase == .playing, game.hitMode == .colour,
              !colourBusy,
              let frame = sceneView?.session.currentFrame else { return }

        let entries = colourEntries()
        guard !entries.isEmpty else {
            if lockText != "NO PERSON" {
                lockText = "NO PERSON"
                Diag.log("colour reject reason=none profiles=0")
            }
            return
        }

        let aim = colourAim(frame)
        let settings = colourSettings()
        let buffer = frame.capturedImage
        let depth: Float? = frame.sceneDepth.map { centerDepth($0.depthMap) }

        colourBusy = true
        colourQueue.async { [weak self] in
            guard let self else { return }
            guard let upright = PersonReID.uprightImage(buffer, orientation: aim.orientation) else {
                DispatchQueue.main.async { self.colourBusy = false }
                return
            }
            let detection = ColourDetector.detect(
                upright: upright,
                aim: aim.point,
                entries: entries,
                negatives: settings.negatives,
                chromaTolerance: settings.chroma,
                neutralTolerance: settings.neutral,
                requirePerson: settings.requirePerson,
                fx: aim.fx,
                fy: aim.fy,
                torsoRealWidth: settings.torsoWidth,
                previews: false
            )
            DispatchQueue.main.async {
                self.colourBusy = false
                self.applyColourLock(detection, depth: depth)
            }
        }
    }

    private func applyColourLock(_ detection: ColourDetector.Detection, depth: Float?) {
        guard let game, game.phase == .playing, game.hitMode == .colour else { return }

        let distance = colourDistance(detection, depth: depth)
        let sample = ColourLockSample(
            playerID: detection.playerID,
            roi: detection.roi,
            componentWidth: detection.componentWidth,
            deltaE: detection.deltaE,
            aimInside: detection.aimInside,
            at: Date(),
            componentBox: detection.componentBox,
            distance: distance,
            confidence: 0.75
        )
        colourSamples.append(sample)
        if colourSamples.count > 6 {
            colourSamples.removeFirst(colourSamples.count - 6)
        }

        if let id = detection.playerID, id != lastColourDetectID {
            lastColourDetectID = id
            Diag.log(String(
                format: "colour detect player=%@ roi=%.2f px=%d dE=%.1f",
                detection.playerName, detection.roi, detection.componentWidth, detection.deltaE
            ))
        }

        let inside = colourSamples.filter { $0.aimInside && $0.playerID != nil }
        let counts = Dictionary(grouping: inside.compactMap { $0.playerID }, by: { $0 })
            .mapValues { $0.count }

        if let top = counts.max(by: { $0.value < $1.value }),
           top.value >= 4,
           let newest = inside.last,
           newest.playerID == top.key,
           let entry = game.roster.first(where: { $0.id == top.key }) {
            let teamText = entry.team == game.myTeam
                ? "TEAM"
                : String(format: "ENEMY ~%.0f m", newest.distance)
            let text = "LOCK \(entry.name.uppercased()) · \(teamText)"
            if text != lockText {
                lockText = text
                Diag.log("colour lock \(entry.name) votes=\(top.value)/6")
            }
            lockIsEnemy = entry.team != game.myTeam
            lastColourLock = newest
            return
        }

        lastColourLock = nil
        lockIsEnemy = false
        let text: String
        if detection.reason == "no person" || detection.reason == "clash" {
            text = "NO PERSON"
        } else {
            text = "UNSURE"
        }
        if text != lockText {
            lockText = text
            Diag.log("colour reject reason=\(detection.reason)")
        }
    }

    // MARK: - colour sampling and bench

    // Called by COLOUR SETUP from the lobby. One instance under the crosshair,
    // torso band, Lab clusters; the view stores the result for that player.
    func captureColourSample(
        targetID: String,
        side: ColourSide,
        completion: @escaping (Result<[ColourCluster], ColourSampleError>) -> Void
    ) {
        guard let frame = sceneView?.session.currentFrame else {
            completion(.failure(ColourSampleError(message: "NO AR FRAME")))
            return
        }
        let aim = colourAim(frame)
        let buffer = frame.capturedImage
        let orientation = aim.orientation
        let point = aim.point

        colourQueue.async { [weak self] in
            guard let self else { return }
            guard let upright = PersonReID.uprightImage(buffer, orientation: orientation) else {
                DispatchQueue.main.async {
                    completion(.failure(ColourSampleError(message: "NO AR FRAME")))
                }
                return
            }
            switch ColourDetector.sampleTorso(image: upright, aim: point) {
            case .sample(let clusters, _):
                DispatchQueue.main.async { completion(.success(clusters)) }
            case .failure(let why):
                DispatchQueue.main.async {
                    completion(.failure(ColourSampleError(message: why)))
                }
            }
        }
    }

    func captureBackgroundSample(completion: @escaping (Result<ColourCluster, ColourSampleError>) -> Void) {
        guard let frame = sceneView?.session.currentFrame else {
            completion(.failure(ColourSampleError(message: "NO AR FRAME")))
            return
        }
        let aim = colourAim(frame)
        let buffer = frame.capturedImage
        let orientation = aim.orientation
        let point = aim.point

        colourQueue.async {
            guard let upright = PersonReID.uprightImage(buffer, orientation: orientation) else {
                DispatchQueue.main.async {
                    completion(.failure(ColourSampleError(message: "NO AR FRAME")))
                }
                return
            }
            if let cluster = ColourDetector.sampleBackground(image: upright, aim: point) {
                DispatchQueue.main.async { completion(.success(cluster)) }
            } else {
                DispatchQueue.main.async {
                    completion(.failure(ColourSampleError(message: "NOTHING TO SAMPLE — AIM AT THE WALL")))
                }
            }
        }
    }

    // One COLOUR TEST pass with mask previews. Publishes on the main thread so
    // the bench can draw while the next pass is already rendering.
    func colourProbeOnce() {
        guard !colourProbeBusy,
              let frame = sceneView?.session.currentFrame else { return }
        let entries = colourEntries()
        guard !entries.isEmpty else {
            colourProbe = nil
            colourProbeNote = "No colour profiles yet — run COLOUR SETUP first."
            return
        }

        let aim = colourAim(frame)
        logColourAim(aim)
        let settings = colourSettings()
        let buffer = frame.capturedImage
        let depth: Float? = frame.sceneDepth.map { centerDepth($0.depthMap) }
        let orientation = aim.orientation
        let point = aim.point
        let fx = aim.fx
        let fy = aim.fy

        colourProbeBusy = true
        colourQueue.async { [weak self] in
            guard let self else { return }
            guard let upright = PersonReID.uprightImage(buffer, orientation: orientation) else {
                DispatchQueue.main.async {
                    self.colourProbeBusy = false
                    self.colourProbeNote = "NO AR FRAME"
                }
                return
            }
            let detection = ColourDetector.detect(
                upright: upright,
                aim: point,
                entries: entries,
                negatives: settings.negatives,
                chromaTolerance: settings.chroma,
                neutralTolerance: settings.neutral,
                requirePerson: settings.requirePerson,
                fx: fx,
                fy: fy,
                torsoRealWidth: settings.torsoWidth,
                previews: true
            )
            let distance = self.colourDistance(detection, depth: depth)
            let rows = detection.rows.map { row in
                ColourProbe.Row(
                    id: row.id,
                    name: row.name,
                    maskPixels: row.maskPixels,
                    components: row.components,
                    aimInside: row.aimInside,
                    deltaE: row.deltaE,
                    componentWidth: row.componentWidth,
                    candidate: row.candidate,
                    mask: detection.masks[row.id].map { UIImage(cgImage: $0) }
                )
            }
            DispatchQueue.main.async {
                self.colourProbeBusy = false
                self.colourProbeNote = ""
                self.colourProbe = ColourProbe(
                    at: Date(),
                    playerID: detection.playerID,
                    playerName: detection.playerName,
                    reason: detection.reason,
                    roi: detection.roi,
                    componentWidth: detection.componentWidth,
                    deltaE: detection.deltaE,
                    distance: distance,
                    ms: detection.ms,
                    humanCheck: detection.humanCheck,
                    rows: rows
                )
            }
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
        let name: String
        let team: Int
        let distance: Float
        let point: SIMD3<Float>
        // How far the body's centre line sits from the ray, in body-widths.
        // 0 is dead centre on the chest, 1 is a graze. Two players standing
        // close both intersect the ray; this is the number that decides which
        // one the crosshair was actually on.
        let score: Float
    }

    private enum ShotOutcome {
        case hit(Hit)
        case miss(String)
    }

    // Above this the ray is not on a body: 1.0 means it passes more than one
    // half-width from the nearest volume's centre line. Without a ceiling the
    // "lowest score wins" rule still awarded a hit to whichever opponent was
    // least wrong, which is how a shot into empty space damaged the other team.
    private let maxAngularScore: Float = 1.0

    // One trigger pull, one verdict. Every rejection path names itself so the
    // HUD can say why nothing happened: wrong team, stale pose, clean miss, or
    // a real occluder.
    private func resolveShot() -> ShotOutcome {
        guard let game, let frame = sceneView?.session.currentFrame else {
            return .miss("NO AR FRAME")
        }
        let m = frame.camera.transform
        let origin = position(m)
        let dir = forward(m)
        let team = game.myTeam
        // Hip fire gets a small forgiveness margin; aiming is exact.
        let scale: Float = game.aiming ? 1.0 : 1.15
        let maxDistance = Float(GameModel.maxHitDistance)

        // Every other player is a candidate, teammates included. A shot aimed
        // at a friend must resolve to that friend and then be refused by team —
        // not skip them and land on the enemy standing behind.
        let others = game.roster.filter { $0.id != game.myID }
        guard !others.isEmpty else { return .miss("SAME TEAM · NO TARGET") }
        let onlyTeammates = others.allSatisfy { $0.team == team }

        var best: (hit: Hit, score: Float, along: Float)?
        var sawPose = false
        var lastName = "TARGET"
        var mismatched: String?

        for entry in others {
            // Half a second, not 1.2: a running player's mannequin lags a full
            // half-second behind at the old window, which is how a shot aimed
            // at one person landed on another.
            guard let targetPose = game.livePose(entry.id, maxAge: 0.5) else {
                Diag.log("shot rejected reason=no pose name=\(entry.name)")
                continue
            }
            sawPose = true
            lastName = entry.name

            let device = position(targetPose)
            let separation = simd_length(device - origin)
            // Two iPads cannot be 20 cm apart, and nobody in a house shoots
            // 30 m. A pose outside that band is a different ARKit world
            // origin, not a target — hitting its phantom body would damage
            // whoever happens to own it.
            guard separation > 0.35, separation < 30 else {
                Diag.log(String(format: "shot rejected reason=world mismatch name=%@ separation=%.2f",
                                entry.name, separation))
                mismatched = entry.name
                continue
            }
            guard game.isAlive(entry.id) else {
                Diag.log("shot rejected reason=dead name=\(entry.name)")
                continue
            }

            let profile = game.bodyProfile(for: entry.id)
            if loggedProfiles.insert(entry.id).inserted {
                Diag.log("hit profile \(entry.name) scanned=\(profile.scanned) h=\(profile.height) w=\(profile.shoulderWidth) d=\(profile.chestDepth) colour=\(profile.frontColor?.name ?? "-")")
            }
            guard let found = bodyIntersection(
                origin: origin,
                direction: dir,
                pose: targetPose,
                profile: profile,
                scale: scale
            ) else {
                Diag.log(String(format: "shot rejected reason=no body name=%@ separation=%.2f",
                                entry.name, separation))
                continue
            }
            guard found.entry > 0.4, found.entry < maxDistance else {
                Diag.log(String(format: "shot rejected reason=range name=%@ along=%.2f",
                                entry.name, found.entry))
                continue
            }

            // Angular identity, not raw distance. The player whose centre line
            // is closest to the crosshair wins; distance only breaks ties
            // inside 5 cm of that.
            let hit = Hit(playerID: entry.id, name: entry.name, team: entry.team,
                          distance: found.entry, point: origin + dir * found.entry,
                          score: found.score)
            if let current = best {
                if found.score < current.score - 0.05
                    || (abs(found.score - current.score) <= 0.05 && found.entry < current.along) {
                    best = (hit, found.score, found.entry)
                }
            } else {
                best = (hit, found.score, found.entry)
            }
        }

        guard sawPose else { return .miss("NO POSE · \(lastName.uppercased())") }
        guard let best else {
            // Only teammates on the roster and the ray found no body at all:
            // there was nothing this shot could legally damage.
            if onlyTeammates { return .miss("SAME TEAM · NO TARGET") }
            if let mismatched {
                return .miss("POSE MISMATCH · \(mismatched.uppercased())")
            }
            return .miss("MISS · \(lastName.uppercased())")
        }

        // A body only barely on the ray is not the target. Without this ceiling
        // a shot into empty space still picked the least-wrong opponent.
        guard best.score <= maxAngularScore else {
            Diag.log(String(format: "shot rejected reason=angular score=%.2f limit=%.2f name=%@",
                            best.score, maxAngularScore, best.hit.name))
            return .miss("MISS · \(best.hit.name.uppercased())")
        }

        // Teammates stay candidates so an aimed shot at a friend resolves to
        // that friend and stops here. They never reach occlusion or damage.
        guard best.hit.team != team else {
            Diag.log(String(format: "shot rejected reason=same team name=%@ score=%.2f along=%.2f",
                            best.hit.name, best.score, best.along))
            return .miss("SAME TEAM · \(best.hit.name.uppercased())")
        }

        // The target's own iPad rides in front of their chest; occlusion must
        // not read their hardware as a wall between the two of you.
        let targetDevice = game.livePose(best.hit.playerID, maxAge: 0.5).map { position($0) }
        if let blocker = occlusion(
            from: origin,
            direction: dir,
            bodyEntry: best.hit.distance,
            targetDevice: targetDevice
        ) {
            Diag.log(String(format: "shot rejected reason=blocked kind=%@ distance=%.2f name=%@",
                            blocker.kind, blocker.distance, best.hit.name))
            return .miss("BLOCKED \(blocker.kind) · \(String(format: "%.1f", blocker.distance)) m")
        }
        Diag.log(String(format: "shot pick %@ team=%d score=%.2f along=%.2f",
                        best.hit.name, best.hit.team, best.score, best.along))
        return .hit(best.hit)
    }

    // What the ray found on one body. `entry` is metres to the surface;
    // `score` is how far the ray passes from that volume's centre line,
    // divided by the volume's own half-width. One number ranks two players
    // standing shoulder to shoulder, which raw entry distance cannot.
    private struct BodyHit {
        let entry: Float
        let score: Float
    }

    // Ray against the player's real body, placed in world space from the
    // measured height: feet on the floor plane, head at the top. Five volumes —
    // legs, hips, torso, neck, head. This is the person, not the iPad, so aiming
    // at a chest or a hip registers no matter how high the device is held. The
    // old anchor put a single torso box four centimetres *below* the other
    // iPad, which is why a clean shot at a waist-high hold missed by half a
    // metre.
    private func bodyIntersection(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        pose: simd_float4x4,
        profile: BodyProfile,
        scale: Float
    ) -> BodyHit? {
        let up = SIMD3<Float>(0, 1, 0)
        let facing = horizontalFacing(pose)
        let right = simd_normalize(simd_cross(up, facing))

        let device = position(pose)
        let h = max(1.25, min(2.05, profile.height))
        let floorY = floorHeight(below: device.y, height: h)

        // Body centre line: the device's column, pulled back toward the chest.
        let base = SIMD3<Float>(device.x, 0, device.z) - facing * BodyProfile.bodyBack

        let halfW = max(0.20, profile.halfWidth)
        let halfD = max(0.12, profile.halfDepth)

        var best: BodyHit?

        // A volume only competes with the volumes of the same body first; the
        // best-scoring volume is what this player presents to the crosshair.
        func offer(_ entry: Float, _ centre: SIMD3<Float>, _ normaliser: Float) {
            guard entry > 0 else { return }
            let rel = centre - origin
            let along = simd_dot(rel, direction)
            let perpendicular = simd_length(rel - direction * along)
            let score = perpendicular / max(0.08, normaliser)
            if let current = best {
                if score < current.score - 0.05
                    || (abs(score - current.score) <= 0.05 && entry < current.entry) {
                    best = BodyHit(entry: entry, score: score)
                }
            } else {
                best = BodyHit(entry: entry, score: score)
            }
        }

        func addBox(_ centreY: Float, _ halfHeight: Float, _ halfWidth: Float, _ halfDepth: Float) {
            let centre = SIMD3<Float>(base.x, floorY + centreY, base.z)
            guard let t = boxEntry(
                origin: origin,
                direction: direction,
                center: centre,
                right: right,
                up: up,
                forward: facing,
                extents: SIMD3<Float>(halfWidth, halfHeight, halfDepth)
            ) else { return }
            offer(t, centre, halfWidth)
        }

        addBox(0.24 * h, 0.24 * h, max(0.13, halfW * 0.65) * scale, max(0.10, halfD * 0.80) * scale)   // legs
        addBox(0.52 * h, 0.10 * h, max(0.17, halfW * 0.85) * scale, max(0.11, halfD * 0.90) * scale)   // hips
        addBox(0.72 * h, 0.12 * h, halfW * scale, halfD * scale)                                      // torso
        addBox(0.855 * h, 0.045 * h, max(0.10, halfW * 0.45) * scale, max(0.09, halfD * 0.60) * scale) // neck

        let headCentre = SIMD3<Float>(base.x, floorY + 0.925 * h, base.z)
        let headRadius = max(0.11, 0.10 * h) * max(1, scale)
        if let t = sphereEntry(
            origin: origin,
            direction: direction,
            center: headCentre,
            radius: headRadius
        ) {
            offer(t, headCentre, headRadius)
        }

        return best
    }

    // Floor Y for a body of this height. A detected horizontal plane only
    // counts if it sits half a body to a full body below the held iPad — that
    // rejects tables and desks, which are closer than a floor. Without a plane,
    // assume the iPad is carried at about 62% of body height.
    private func floorHeight(below deviceY: Float, height: Float) -> Float {
        var floor: Float?
        if let frame = sceneView?.session.currentFrame {
            for anchor in frame.anchors {
                guard let plane = anchor as? ARPlaneAnchor,
                      plane.alignment == .horizontal else { continue }
                let y = plane.transform.columns.3.y
                let drop = deviceY - y
                guard drop > height * 0.45, drop < height * 1.05 else { continue }
                floor = min(floor ?? y, y)
            }
        }
        return floor ?? (deviceY - height * 0.62)
    }

    private func horizontalFacing(_ pose: simd_float4x4) -> SIMD3<Float> {
        let f = forward(pose)
        var flat = SIMD3<Float>(f.x, 0, f.z)
        if simd_length(flat) < 0.001 { flat = SIMD3<Float>(0, 0, -1) }
        return simd_normalize(flat)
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
        // Origin already inside the box (point-blank shot): enter at the exit
        // plane's negative — clamp to a hair in front instead of rejecting.
        guard tMax > 0 else { return nil }
        return max(tMin, 0.01)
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

    // Something solid between the muzzle and the target cancels the shot.
    // The previous version trusted three things it should not have:
    //
    //   * ARRaycastQuery .estimatedPlane — an unbounded *guess* at where a wall
    //     might continue. Nudge it a few centimetres forward and every legal
    //     shot at a target standing near a wall is cancelled.
    //   * view.hitTest(.featurePoint) — returns the target's own chest, their
    //     iPad, and the floor, all of which sit in front of the hit volume.
    //   * a 0.30 m margin, which is thinner than a torso is deep.
    //
    // What is left is only geometry ARKit actually observed, and it must be
    // bounded:
    //   1. LiDAR depth at the aim point — the shot runs down the camera axis,
    //      so the depth map centre is the first real surface in its path.
    //   2. Detected ARPlaneAnchor rectangles, clipped to their measured extent.
    //      No extent, no block: a guessed plane blocks nothing.
    //   3. The LiDAR reconstruction mesh, triangle by triangle.
    //
    // Any hit that lands within reach of the target's own iPad is discarded.
    // The iPad rides in front of their chest, so a depth or mesh reading on it
    // is their hardware, not a wall.
    private struct Blocker {
        let kind: String
        let distance: Float
    }

    private func occlusion(
        from origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        bodyEntry: Float,
        targetDevice: SIMD3<Float>?
    ) -> Blocker? {
        guard let frame = sceneView?.session.currentFrame else { return nil }
        // Margin is wider than a chest is deep, so the target's own torso can
        // never be mistaken for a wall standing in front of them.
        let margin: Float = 0.55
        let limit = bodyEntry - margin
        guard limit > 0.25 else { return nil }

        func isOwnHardware(_ distance: Float) -> Bool {
            guard let device = targetDevice else { return false }
            let point = origin + direction * distance
            return simd_length(point - device) < 0.85
        }

        var best: Blocker?

        func consider(_ kind: String, _ distance: Float) {
            guard distance > 0.05, distance < limit else { return }
            guard !isOwnHardware(distance) else { return }
            if distance < (best?.distance ?? .greatestFiniteMagnitude) {
                best = Blocker(kind: kind, distance: distance)
            }
        }

        if let depth = frame.sceneDepth {
            consider("DEPTH", centerDepth(depth.depthMap))
        }

        if let plane = planeHit(frame: frame, origin: origin, direction: direction, maxDistance: limit) {
            consider("WALL", plane)
        }

        if let mesh = meshHit(frame: frame, origin: origin, direction: direction, maxDistance: limit) {
            consider("MESH", mesh)
        }

        if let best {
            Diag.log("occluded \(best.kind) \(String(format: "%.2f", best.distance)) body \(String(format: "%.2f", bodyEntry))")
        }
        return best
    }

    // Ray against detected plane rectangles, bounded by the extent ARKit
    // actually measured. The plane's local XZ rectangle is the observed patch;
    // a plane whose extent is still zero is a hint, not a surface, and is
    // skipped. Works for horizontal and vertical planes: both are flat in
    // local space, normal along local +Y.
    private func planeHit(
        frame: ARFrame,
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        maxDistance: Float
    ) -> Float? {
        var nearest: Float?

        for anchor in frame.anchors {
            guard let plane = anchor as? ARPlaneAnchor else { continue }
            let extent = plane.planeExtent
            let halfW = extent.width * 0.5
            let halfH = extent.height * 0.5
            // An unmeasured patch, or one smaller than a fist, cannot shield a body.
            guard halfW > 0.10, halfH > 0.10 else { continue }

            let inv = simd_inverse(plane.transform)
            let localOrigin4 = inv * SIMD4<Float>(origin, 1)
            let localDir4 = inv * SIMD4<Float>(direction, 0)
            let localOrigin = SIMD3<Float>(localOrigin4.x, localOrigin4.y, localOrigin4.z)
            let localDir = SIMD3<Float>(localDir4.x, localDir4.y, localDir4.z)
            guard abs(localDir.y) > 1e-4 else { continue }

            let t = -localOrigin.y / localDir.y
            guard t > 0.05, t < maxDistance else { continue }

            // Point-in-rectangle inside the measured patch, offset by the
            // plane's centre (which is not always the anchor origin).
            let p = localOrigin + localDir * t
            let c = plane.center
            guard abs(p.x - c.x) <= halfW, abs(p.z - c.z) <= halfH else { continue }

            nearest = min(nearest ?? t, t)
        }

        return nearest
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
