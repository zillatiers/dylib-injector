import Foundation
import UIKit
import Combine
import MultipeerConnectivity
import simd

enum GamePhase: Equatable {
    case lobby
    case playing
    case ended
}

// Which hit mechanism the match runs. Colour is the new default: each iPad
// samples the shirts it can see and the shot looks for that colour under the
// crosshair. Re-ID and the old pose test stay behind this switch.
enum HitMode: String, CaseIterable, Identifiable {
    case colour
    case reID
    case legacy

    var id: String { rawValue }

    var label: String {
        switch self {
        case .colour: return "COLOUR"
        case .reID: return "RE-ID"
        case .legacy: return "POSE"
        }
    }

    var blurb: String {
        switch self {
        case .colour:
            return "Shots look for the opponent's shirt colour under the crosshair. Each iPad keeps its own samples."
        case .reID:
            return "Camera re-ID matches the person against the enrolled photos and feature prints."
        case .legacy:
            return "Pose test: the shot is a ray against each player's shared AR position and body volume."
        }
    }
}

struct FeedItem: Identifiable {
    let id = UUID()
    let text: String
    let mine: Bool
}

// Whose body the scan overlay is currently measuring. `id` is a roster player,
// which may be this device (self scan) or a peer (walk around them and scan).
struct ScanTarget: Identifiable, Equatable {
    let id: String
    let name: String
}

// Every screen talks to this object. Host is authoritative for damage; clients
// ask, host validates, everyone gets the same hitResult.
final class GameModel: ObservableObject {
    static let magSize = 18
    static let maxHP = 100
    static let respawnSeconds: Double = 4
    static let matchSeconds: Double = 300
    static let baseDamage: Double = 34
    static let maxRange: Double = 80
    static let fullDamageRange: Double = 15
    static let maxHitDistance: Double = 70
    // Host validation floor sits under the client's fastest trigger interval
    // (0.11 s hip / 0.16 s aim) so legitimate quick shots are never dropped.
    static let fireCooldown: Double = 0.09

    @Published var phase: GamePhase = .lobby
    @Published var roster: [RosterEntry] = []
    // Stable per install, so body scans and photos keyed by player id survive a
    // relaunch. A fresh UUID every launch would orphan every stored photo.
    @Published var myID: String = {
        let key = "playerID.v1"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }()
    @Published var myName = "player"
    @Published var isHost = false
    @Published var isBrowsing = false
    @Published var isAdvertising = false

    // lobby mirrors
    @Published var discovered: [DiscoveredGame] = []
    @Published var connectedCount = 0

    // match state
    @Published var ammo = GameModel.magSize
    @Published var reloading = false
    @Published var hp = GameModel.maxHP
    @Published var alive = true
    @Published var kills = 0
    @Published var deaths = 0
    @Published var remaining: Double = GameModel.matchSeconds
    @Published var feed: [FeedItem] = []
    @Published var scores: [ScoreEntry] = []
    @Published var aiming = false

    // Phase C: shots resolve against the camera, not the opponent's iPad pose.
    // The old pose path stays reachable by switching this off.
    static let reIDKey = "reid.hits.v1"
    @Published var useReID: Bool = UserDefaults.standard.object(forKey: GameModel.reIDKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(useReID, forKey: GameModel.reIDKey) }
    }

    // Phase E switches.
    static let lockOnKey = "reid.lockOn.v1"
    @Published var useLockOn: Bool = UserDefaults.standard.object(forKey: GameModel.lockOnKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(useLockOn, forKey: GameModel.lockOnKey) }
    }

    static let scopeKey = "reid.scope.v1"
    @Published var showScope: Bool = UserDefaults.standard.object(forKey: GameModel.scopeKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(showScope, forKey: GameModel.scopeKey) }
    }

    // Off by default: the recommended high-resolution video format can change
    // the render cadence and the collaboration update rate on the older iPad.
    // Turn it on only if long-range reads stay LOW RES at the range you play.
    static let highResKey = "reid.highres.v1"
    @Published var highResCapture: Bool = UserDefaults.standard.object(forKey: GameModel.highResKey) as? Bool ?? false {
        didSet { UserDefaults.standard.set(highResCapture, forKey: GameModel.highResKey) }
    }

    // Phase F: colour hits. The mode is the front door; the re-ID switches
    // above keep governing only the re-ID sub-path. Default colour.
    static let hitModeKey = "hitMode.v1"
    @Published var hitMode: HitMode = {
        let raw = UserDefaults.standard.string(forKey: GameModel.hitModeKey) ?? ""
        return HitMode(rawValue: raw) ?? .colour
    }() {
        didSet { UserDefaults.standard.set(hitMode.rawValue, forKey: GameModel.hitModeKey) }
    }

    static let colourChromaKey = "colour.chromaTol.v1"
    @Published var colourChromaTolerance: Double =
        UserDefaults.standard.object(forKey: GameModel.colourChromaKey) as? Double ?? 16 {
        didSet { UserDefaults.standard.set(colourChromaTolerance, forKey: GameModel.colourChromaKey) }
    }

    static let colourNeutralKey = "colour.neutralTol.v1"
    @Published var colourNeutralTolerance: Double =
        UserDefaults.standard.object(forKey: GameModel.colourNeutralKey) as? Double ?? 10 {
        didSet { UserDefaults.standard.set(colourNeutralTolerance, forKey: GameModel.colourNeutralKey) }
    }

    static let torsoWidthKey = "colour.torsoWidth.v1"
    @Published var torsoRealWidth: Double =
        UserDefaults.standard.object(forKey: GameModel.torsoWidthKey) as? Double ?? 0.40 {
        didSet { UserDefaults.standard.set(torsoRealWidth, forKey: GameModel.torsoWidthKey) }
    }

    static let personCheckKey = "colour.personCheck.v1"
    @Published var requirePerson: Bool =
        UserDefaults.standard.object(forKey: GameModel.personCheckKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(requirePerson, forKey: GameModel.personCheckKey) }
    }

    // Bumped whenever a local colour sample lands, so the roster swatches
    // redraw without polling UserDefaults.
    @Published var colourRevision = 0

    // transient hud signals
    @Published var damageFlash = false
    @Published var hitMarkerCounter = 0
    @Published var killToast: String? = nil
    @Published var reloadPrompt = false

    // AR sync
    @Published var poses: [String: simd_float4x4] = [:]
    @Published var lastOpponentPose = Date.distantPast

    // Physical hit volumes. `myBody` is this player's scan; `bodyProfiles` is
    // what every peer told us theirs is — either measured by themselves or by
    // another player walking around them with the scan open. A shot is tested
    // against the scanned shape, never against a sphere around the other iPad.
    @Published var myBody = BodyProfile.load()
    @Published var bodyProfiles: [String: BodyProfile] = [:]
    // Bumped whenever a photo lands on disk (own capture or a peer's upload).
    // Views read it so roster thumbnails refresh without polling the filesystem.
    @Published var photoRevision = 0

    // Scan overlay routing: non-nil means the camera-visible scan screen is up.
    @Published var scanTarget: ScanTarget?

    // Pre-round calibration. Each device reports what it saw for a directed
    // pair; the host gates START until every pair is confirmed both ways.
    @Published var calibrateOpen = false
    // Re-ID bench routing: live camera and the matcher test screen. Local
    // only — it reads the photos this device already has.
    @Published var reidTestOpen = false
    // Colour setup and bench routing. Both replace the lobby with the live
    // camera behind them; neither touches the network.
    @Published var colourSetupOpen = false
    @Published var colourTestOpen = false
    @Published var calibrations: [String: CalibrationReport] = [:]
    @Published var calibrationOverride = false

    // Manual team pick. Default blue; persisted so a player keeps their side
    // between launches until they tap the other colour.
    static let teamStoreKey = "teamChoice.v1"
    @Published var teamChoice: Int = UserDefaults.standard.object(forKey: GameModel.teamStoreKey) as? Int ?? 0

    let connectivity = Connectivity()

    // host-only bookkeeping
    private var hpFor: [String: Int] = [:]
    private var killsFor: [String: Int] = [:]
    private var deathsFor: [String: Int] = [:]
    private var deadUntil: [String: Date] = [:]
    private var lastShotAt: [String: Date] = [:]
    private var peerToPlayer: [String: String] = [:]
    // When each opponent pose landed. A pose older than a couple of heartbeats
    // is a ghost: the peer is gone, and shooting at where it used to be must
    // not count as a hit.
    private var posesAt: [String: Date] = [:]
    private var hostTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var deliberateLeave = false

    var onCollabData: ((Data) -> Void)?

    init() {
        connectivity.onMessage = { [weak self] msg, peerName in
            self?.handle(msg, fromPeer: peerName)
        }
        connectivity.onPeersChanged = { [weak self] in
            self?.handlePeersChanged()
        }
        connectivity.onConnectedToHost = { [weak self] in
            self?.sendHello(force: true)
        }
        connectivity.onCollaborationData = { [weak self] data in
            self?.onCollabData?(data)
        }
        connectivity.$discovered
            .receive(on: RunLoop.main)
            .assign(to: &$discovered)
        connectivity.$isBrowsing
            .receive(on: RunLoop.main)
            .assign(to: &$isBrowsing)
        connectivity.$isAdvertising
            .receive(on: RunLoop.main)
            .assign(to: &$isAdvertising)
        connectivity.$connectedPeers
            .receive(on: RunLoop.main)
            .sink { [weak self] peers in
                self?.connectedCount = peers.count
                self?.handlePeersChanged()
            }
            .store(in: &cancellables)
    }

    // MARK: - lobby actions

    func hostGame(named name: String) {
        myName = clean(name)
        isHost = true
        deliberateLeave = false
        roster = [RosterEntry(id: myID, name: myName, team: teamChoice, isHost: true)]
        Diag.log("lobby host name=\(myName)")
        connectivity.start(displayName: myName, hosting: true)
    }

    func browse(named name: String) {
        myName = clean(name)
        isHost = false
        deliberateLeave = false
        roster = []
        Diag.log("lobby browse name=\(myName)")
        connectivity.start(displayName: myName, hosting: false)
    }

    func join(_ game: DiscoveredGame) {
        isHost = false
        Diag.log("lobby join host=\(game.hostName)")
        connectivity.join(game)
    }

    func leaveAll() {
        Diag.log("lobby leave phase=\(phase) host=\(isHost)")
        deliberateLeave = true
        connectivity.stopAll()
        hostTimer?.invalidate()
        hostTimer = nil
        isHost = false
        phase = .lobby
        scanTarget = nil
        reidTestOpen = false
        colourSetupOpen = false
        colourTestOpen = false
        roster = []
        poses = [:]
        posesAt = [:]
        hpFor = [:]
        killsFor = [:]
        deathsFor = [:]
        deadUntil = [:]
        lastShotAt = [:]
        peerToPlayer = [:]
        resetSelf()
    }

    private func resetSelf() {
        ammo = Self.magSize
        reloading = false
        hp = Self.maxHP
        alive = true
        kills = 0
        deaths = 0
        remaining = Self.matchSeconds
        feed = []
        scores = []
        aiming = false
        reloadPrompt = false
        killToast = nil
    }

    private func clean(_ name: String) -> String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "player" : String(t.prefix(12))
    }

    // MARK: - match start

    func startMatch() {
        guard isHost else { return }
        // Two players on the same colour are teammates: every shot is filtered
        // out and the match silently does nothing. Refuse to start until both
        // sides exist.
        guard teamsReady else {
            Diag.log("match start blocked teams=\(Set(roster.map { $0.team }).count) roster=\(roster.count)")
            return
        }
        // Every pair must have proved it shares a world, unless the host has
        // explicitly overridden. A match started on unmerged worlds is the
        // exact failure the calibration exists to catch.
        guard calibrationComplete || calibrationOverride else {
            Diag.log("match start blocked calibration pairs=\(calibrationPairs.count) done=\(calibrationPairs.filter { calibrationStatus($0.0, $0.1) == .confirmed }.count)")
            return
        }
        Diag.log("match start roster=\(roster.count) peers=\(connectivity.connectedPeers.count)")
        scanTarget = nil
        calibrateOpen = false
        reidTestOpen = false
        colourSetupOpen = false
        colourTestOpen = false
        publishBody()
        refreshReIDGallery()
        startMatchInternal()
        var msg = NetMessage(t: "start")
        msg.remaining = Self.matchSeconds
        msg.players = roster
        connectivity.send(msg)
    }

    private func startMatchInternal() {
        phase = .playing
        poses = [:]
        hpFor = [:]
        killsFor = [:]
        deathsFor = [:]
        deadUntil = [:]
        lastShotAt = [:]
        for entry in roster {
            hpFor[entry.id] = Self.maxHP
            killsFor[entry.id] = 0
            deathsFor[entry.id] = 0
        }
        resetSelf()
        remaining = Self.matchSeconds
        hostTimer?.invalidate()
        hostTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.remaining = max(0, self.remaining - 1)
            var tick = NetMessage(t: "tick")
            tick.remaining = self.remaining
            self.connectivity.send(tick)
            if self.remaining <= 0 {
                self.endMatch()
            }
        }
    }

    private func endMatch() {
        hostTimer?.invalidate()
        hostTimer = nil
        let list = roster.map { entry in
            ScoreEntry(
                id: entry.id,
                name: entry.name,
                kills: killsFor[entry.id] ?? 0,
                deaths: deathsFor[entry.id] ?? 0
            )
        }.sorted { $0.kills > $1.kills }
        scores = list
        phase = .ended
        var msg = NetMessage(t: "end")
        msg.scores = list
        connectivity.send(msg)
    }

    func backToLobby() {
        guard isHost else {
            leaveAll()
            return
        }
        hostTimer?.invalidate()
        hostTimer = nil
        connectivity.send(NetMessage(t: "lobby"))
        phase = .lobby
        scanTarget = nil
        colourSetupOpen = false
        colourTestOpen = false
        poses = [:]
        resetSelf()
    }

    // MARK: - networking glue

    private var lastHelloAt = Date.distantPast

    private func sendHello(force: Bool = false) {
        if !force, Date().timeIntervalSince(lastHelloAt) < 2 { return }
        lastHelloAt = Date()
        var msg = NetMessage(t: "hello")
        msg.id = myID
        msg.name = myName
        msg.team = teamChoice
        msg.body = myBody
        connectivity.send(msg)
    }

    private func handlePeersChanged() {
        guard !deliberateLeave else { return }
        let peerNames = Set(connectivity.connectedPeers.map { $0.displayName })

        if isHost {
            var changed = false
            for (peerName, playerID) in Array(peerToPlayer) where !peerNames.contains(peerName) {
                roster.removeAll { $0.id == playerID }
                peerToPlayer.removeValue(forKey: peerName)
                poses.removeValue(forKey: playerID)
                posesAt.removeValue(forKey: playerID)
                changed = true
            }
            if changed { broadcastRoster() }
        } else if connectivity.connectedPeers.isEmpty && phase != .lobby {
            phase = .lobby
            roster = []
            poses = [:]
            posesAt = [:]
            resetSelf()
        }
    }

    private func broadcastRoster() {
        var msg = NetMessage(t: "roster")
        msg.players = roster
        connectivity.send(msg)
    }

    private func handle(_ m: NetMessage, fromPeer peerName: String?) {
        switch m.t {
        case "hello":
            guard isHost, let id = m.id, let name = m.name else { return }
            if let peerName { peerToPlayer[peerName.trimmingCharacters(in: .whitespaces)] = id }
            if let body = m.body { bodyProfiles[id] = body }
            if let index = roster.firstIndex(where: { $0.id == id }) {
                // Two devices claiming one player id means both were installed
                // from the same app container (backup restore, cloned data).
                // Every hit addressed to one then lands on the other, which is
                // the only way damage can reach a player the ray never touched.
                if let other = peerToPlayer.first(where: { $0.key != (peerName ?? "") && $0.value == id }) {
                    Diag.log("id collision id=\(id) peers=\(other.key),\(peerName ?? "-") name=\(name)")
                }
                roster[index].name = name
                if let team = m.team { roster[index].team = team == 0 ? 0 : 1 }
            } else {
                var team = (m.team.map { $0 == 0 ? 0 : 1 }) ?? (roster.count % 2)
                // Keep the match playable by default: if the joiner picked the
                // same colour as everyone already here, flip them. Two blues
                // cannot damage each other, which reads as "nothing happens".
                if !roster.isEmpty, roster.allSatisfy({ $0.team == team }) {
                    team = 1 - team
                    Diag.log("team auto-balance id=\(name) -> \(team)")
                }
                roster.append(RosterEntry(id: id, name: name, team: team, isHost: false))
                // A new pair has never been calibrated; do not let an old
                // override carry the match past it.
                calibrationOverride = false
            }
            broadcastRoster()
            publishBody()

        case "team":
            // Client picked a colour after joining; the host owns the roster.
            guard isHost, let id = m.id, let team = m.team else { return }
            setTeam(playerID: id, team: team)

        case "roster":
            if let players = m.players, !isHost {
                roster = players
                if let mine = players.first(where: { $0.id == myID }) {
                    // The host owns the roster, including the auto-balance
                    // flip. Mirror the assignment so the local picker and the
                    // in-game team chip never disagree with the damage rules.
                    if mine.team != teamChoice {
                        teamChoice = mine.team
                        UserDefaults.standard.set(mine.team, forKey: Self.teamStoreKey)
                        Diag.log("team synced from host \(mine.team)")
                    }
                } else {
                    sendHello()
                }
            }

        case "body":
            // A body measurement belongs to `m.id`, whoever captured it.
            // Connectivity already relays host-received messages to every other
            // peer, so a scan taken on one device lands on all of them.
            if let id = m.id, let body = m.body {
                bodyProfiles[id] = body
                if id == myID {
                    myBody = body
                    body.save()
                }
            }

        case "photo":
            // Real captured photo for `m.id`: front, back or face. The sender
            // already stored its own copy; everyone else files the thumbnail.
            guard let id = m.id,
                  let kindRaw = m.photoKind,
                  let kind = BodyPhotoKind(rawValue: kindRaw),
                  let data = m.photo else { return }
            BodyPhotoStore.save(data: data, kind: kind, for: id)
            photoRevision += 1

        case "calibrate":
            // Directed pair result from one player's point of view. The host
            // relay already forwarded it, so every device can show the full
            // matrix without asking for it again.
            guard let from = m.fromID, let to = m.toID, let ok = m.ok else { return }
            recordCalibration(from: from, to: to, ok: ok, errorMetres: m.errorMetres ?? 0)

        case "start":
            if !isHost {
                if let players = m.players, !players.isEmpty {
                    roster = players
                }
                if !roster.contains(where: { $0.id == myID }) { sendHello() }
                phase = .playing
                scanTarget = nil
                calibrateOpen = false
                reidTestOpen = false
                colourSetupOpen = false
                colourTestOpen = false
                refreshReIDGallery()
                poses = [:]
                resetSelf()
                remaining = m.remaining ?? Self.matchSeconds
                publishBody()
            }

        case "pose":
            if let id = m.id, let floats = m.matrix, let matrix = simd_float4x4(floats: floats) {
                poses[id] = matrix
                posesAt[id] = Date()
                if id != myID { lastOpponentPose = Date() }
            }

        case "hitRequest":
            guard isHost, let by = m.by, let target = m.target, let distance = m.distance else { return }
            resolveHit(
                shooter: by,
                target: target,
                distance: Double(distance),
                confidence: m.confidence ?? 0,
                estimatedDistance: Double(m.estimatedDistance ?? distance)
            )

        case "hitResult":
            applyHitResult(
                by: m.by,
                target: m.target,
                amount: m.amount ?? 0,
                hp: m.hp ?? 0,
                targetName: m.name
            )

        case "kill":
            if let byID = m.by, let targetID = m.target {
                let byName = roster.first(where: { $0.id == byID })?.name ?? m.byName ?? "?"
                let victim = roster.first(where: { $0.id == targetID })?.name ?? m.name ?? "?"
                feed.insert(FeedItem(text: "\(byName) tagged \(victim)", mine: byID == myID), at: 0)
                if feed.count > 4 { feed.removeLast() }
                // Clients do not run applyKill (host-only), so give a client
                // shooter the same kill confirmation and tag chirp as the host.
                if byID == myID {
                    killToast = "TARGET DOWN · \(victim.uppercased())"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                        self?.killToast = nil
                    }
                }
            }

        case "respawn":
            if let id = m.id {
                deadUntil.removeValue(forKey: id)
            }
            if m.id == myID {
                alive = true
                hp = Self.maxHP
                reloading = false
                ammo = Self.magSize
            }

        case "tick":
            if !isHost, let r = m.remaining {
                remaining = r
            }

        case "end":
            if !isHost {
                scores = m.scores ?? []
                phase = .ended
            }

        case "lobby":
            if !isHost {
                phase = .lobby
                scanTarget = nil
                reidTestOpen = false
                colourSetupOpen = false
                colourTestOpen = false
                poses = [:]
                resetSelf()
            }

        default:
            break
        }
    }

    // MARK: - shooting

    func consumeRound() -> Bool {
        guard phase == .playing, alive, !reloading else { return false }
        guard ammo > 0 else {
            reloadPrompt = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.reloadPrompt = false
            }
            return false
        }
        ammo -= 1
        return true
    }

    func startReload() {
        guard phase == .playing, alive, !reloading, ammo < Self.magSize else { return }
        reloading = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self, self.phase == .playing, self.alive else {
                self?.reloading = false
                return
            }
            self.ammo = Self.magSize
            self.reloading = false
        }
    }

    // called by ARController after its own geometric hit test
    func localHit(
        targetID: String,
        distance: Double,
        confidence: Float = 0,
        estimatedDistance: Double = 0
    ) {
        guard phase == .playing, alive else { return }
        if isHost {
            resolveHit(
                shooter: myID,
                target: targetID,
                distance: distance,
                confidence: confidence,
                estimatedDistance: estimatedDistance
            )
        } else {
            var msg = NetMessage(t: "hitRequest")
            msg.by = myID
            msg.target = targetID
            msg.distance = Float(distance)
            msg.confidence = confidence
            msg.estimatedDistance = Float(estimatedDistance)
            connectivity.send(msg)
        }
    }

    private func resolveHit(
        shooter: String,
        target: String,
        distance: Double,
        confidence: Float = 0,
        estimatedDistance: Double = 0
    ) {
        guard phase == .playing else { return }
        guard let shooterEntry = roster.first(where: { $0.id == shooter }),
              let targetEntry = roster.first(where: { $0.id == target }) else { return }
        // Second guard: ARController already refuses a same-team pick, but a
        // client can send a raw hitRequest, so the host verifies team again
        // before any HP moves.
        guard shooterEntry.team != targetEntry.team else {
            Diag.log("hit rejected reason=same team shooter=\(shooterEntry.name) target=\(targetEntry.name)")
            return
        }

        let now = Date()
        if let until = deadUntil[target], until > now { return }
        if let last = lastShotAt[shooter], now.timeIntervalSince(last) < Self.fireCooldown { return }
        lastShotAt[shooter] = now
        if confidence > 0 || estimatedDistance > 0 {
            Diag.log(String(
                format: "hit accept shooter=%@ target=%@ d=%.1f est=%.1f conf=%.2f",
                shooterEntry.name, targetEntry.name, distance, estimatedDistance, confidence
            ))
        }

        // Full damage inside 15 m: 34 x 3 = 102, so a close tag is always 3 hits.
        // Past that it tapers linearly to 50% of base at maxRange.
        let span = Self.maxRange - Self.fullDamageRange
        let t = max(0, min(1, (distance - Self.fullDamageRange) / span))
        let falloff = 1.0 - 0.5 * t
        let dmg = max(1, Int((Self.baseDamage * falloff).rounded()))
        let current = hpFor[target] ?? Self.maxHP
        let next = max(0, current - dmg)
        hpFor[target] = next

        var result = NetMessage(t: "hitResult")
        result.by = shooter
        result.target = target
        result.amount = dmg
        result.hp = next
        result.name = targetEntry.name
        applyHitResult(by: shooter, target: target, amount: dmg, hp: next, targetName: targetEntry.name)

        if next <= 0 {
            deadUntil[target] = now.addingTimeInterval(Self.respawnSeconds)
            killsFor[shooter] = (killsFor[shooter] ?? 0) + 1
            deathsFor[target] = (deathsFor[target] ?? 0) + 1

            var kill = NetMessage(t: "kill")
            kill.by = shooter
            kill.target = target
            kill.byName = shooterEntry.name
            kill.name = targetEntry.name
            connectivity.send(kill)
            applyKill(by: shooter, target: target, byName: shooterEntry.name, victimName: targetEntry.name)

            let targetID = target
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.respawnSeconds) { [weak self] in
                guard let self, self.phase == .playing else { return }
                self.hpFor[targetID] = Self.maxHP
                self.deadUntil.removeValue(forKey: targetID)
                var respawn = NetMessage(t: "respawn")
                respawn.id = targetID
                self.connectivity.send(respawn)
                if targetID == self.myID {
                    self.alive = true
                    self.hp = Self.maxHP
                    self.reloading = false
                    self.ammo = Self.magSize
                }
            }
        }

        var broadcast = result
        broadcast.amount = dmg
        connectivity.send(broadcast)
    }

    // runs on host and on every client that receives hitResult
    private func applyHitResult(by: String?, target: String?, amount: Int, hp: Int, targetName: String?) {
        if by == myID {
            hitMarkerCounter += 1
        }
        // Mirror death state on every device so clients stop aiming at a downed
        // player instead of burning rounds the host will reject.
        if let target, hp <= 0 {
            deadUntil[target] = Date().addingTimeInterval(Self.respawnSeconds)
        }
        guard let target, target == myID else { return }
        guard phase == .playing else { return }
        self.hp = hp
        flashDamage()
        if hp <= 0 {
            alive = false
            if let by, let name = roster.first(where: { $0.id == by })?.name {
                killToast = "TAGGED BY \(name.uppercased())"
            } else {
                killToast = "TAGGED"
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                self?.killToast = nil
            }
        }
    }

    private func applyKill(by: String, target: String, byName: String, victimName: String) {
        feed.insert(FeedItem(text: "\(byName) tagged \(victimName)", mine: by == myID), at: 0)
        if feed.count > 4 { feed.removeLast() }
        if by == myID {
            killToast = "TARGET DOWN · \(victimName.uppercased())"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                self?.killToast = nil
            }
        }
    }

    private func flashDamage() {
        damageFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.damageFlash = false
        }
    }

    // MARK: - ar helpers

    // A pose only counts while it is fresh. Two heartbeats of silence means the
    // peer is gone or stalled, and its last known spot is not a legal target.
    func livePose(_ id: String, maxAge: TimeInterval = 1.2) -> simd_float4x4? {
        guard let at = posesAt[id], Date().timeIntervalSince(at) <= maxAge else { return nil }
        return poses[id]
    }

    // Age of the last pose in seconds, regardless of whether it still counts as
    // live. The HUD shows this so a link that stopped broadcasting reads as a
    // number climbing instead of a match that mysteriously stopped working.
    func poseAge(_ id: String) -> TimeInterval? {
        guard let at = posesAt[id] else { return nil }
        return Date().timeIntervalSince(at)
    }

    func bodyProfile(for id: String) -> BodyProfile {
        if id == myID { return myBody }
        return bodyProfiles[id] ?? .standard
    }

    func hasBody(for id: String) -> Bool {
        bodyProfile(for: id).scanned
    }

    // MARK: - setup routing

    func beginScan(_ entry: RosterEntry) {
        scanTarget = ScanTarget(id: entry.id, name: entry.name)
        Diag.log("setup route target=\(entry.name) self=\(entry.id == myID)")
    }

    func beginSelfScan() {
        scanTarget = ScanTarget(id: myID, name: myName.isEmpty ? "you" : myName)
        Diag.log("setup route self")
    }

    func endScan() {
        scanTarget = nil
    }

    // MARK: - calibration

    func beginCalibrate() {
        Diag.log("calibrate open roster=\(roster.count)")
        calibrateOpen = true
    }

    func endCalibrate() {
        calibrateOpen = false
    }

    // MARK: - re-ID test

    func beginReIDTest() {
        Diag.log("reid test open roster=\(roster.count)")
        reidTestOpen = true
    }

    func endReIDTest() {
        reidTestOpen = false
    }

    // MARK: - colour setup and bench

    func beginColourSetup() {
        Diag.log("colour setup open roster=\(roster.count)")
        closeOverlays()
        colourSetupOpen = true
    }

    func endColourSetup() {
        colourSetupOpen = false
        Diag.log("colour setup close")
    }

    func beginColourTest() {
        Diag.log("colour test open roster=\(roster.count)")
        closeOverlays()
        colourTestOpen = true
    }

    func endColourTest() {
        colourTestOpen = false
        Diag.log("colour test close")
    }

    func bumpColourRevision() {
        colourRevision += 1
    }

    func colourProfile(for id: String) -> ColourProfile? {
        ColourProfileStore.shared.profile(for: id)
    }

    // Every overlay screen is a mode of the lobby. Opening one closes the
    // others so two camera benches can never run on top of each other.
    private func closeOverlays() {
        scanTarget = nil
        calibrateOpen = false
        reidTestOpen = false
        colourSetupOpen = false
        colourTestOpen = false
    }

    // Warm the matcher for every player in the match, including self, before
    // the first shot. Cached entries cost nothing; new photos are embedded on
    // the gallery's serial queue.
    private func refreshReIDGallery() {
        var ids = roster.map { $0.id }
        if !ids.contains(myID) { ids.append(myID) }
        ReIDGallery.shared.ensureBuilt(ids: ids) {}
    }

    // Called by the player who just tapped a name: record locally, then tell
    // everyone. The host relay carries it to the rest of the squad, so the
    // matrix is identical on every device.
    func reportCalibration(to: String, ok: Bool, errorMetres: Float) {
        recordCalibration(from: myID, to: to, ok: ok, errorMetres: errorMetres)
        var msg = NetMessage(t: "calibrate")
        msg.fromID = myID
        msg.toID = to
        msg.ok = ok
        msg.errorMetres = errorMetres
        connectivity.send(msg)
    }

    func recordCalibration(from: String, to: String, ok: Bool, errorMetres: Float) {
        guard from != to else { return }
        calibrations["\(from)->\(to)"] = CalibrationReport(ok: ok, errorMetres: errorMetres, at: Date())
        Diag.log(String(format: "calibrate %@->%@ ok=%@ error=%.2f m",
                        displayName(from), displayName(to),
                        ok ? "true" : "false", errorMetres))
    }

    private func displayName(_ id: String) -> String {
        if id == myID { return myName.isEmpty ? "me" : myName }
        return roster.first(where: { $0.id == id })?.name ?? "?"
    }

    // Every unordered pair of players. A pair is only done when BOTH
    // directions confirmed: each player has to see the other in a world that
    // matches, otherwise one of them is calibrating against a phantom.
    var calibrationPairs: [(String, String)] {
        let ids = roster.map { $0.id }
        var pairs: [(String, String)] = []
        var i = 0
        while i < ids.count {
            var j = i + 1
            while j < ids.count {
                pairs.append((ids[i], ids[j]))
                j += 1
            }
            i += 1
        }
        return pairs
    }

    func calibrationStatus(_ a: String, _ b: String) -> CalibrationStatus {
        let ab = calibrations["\(a)->\(b)"]
        let ba = calibrations["\(b)->\(a)"]
        if let ab, !ab.ok { return .mismatch(ab.errorMetres) }
        if let ba, !ba.ok { return .mismatch(ba.errorMetres) }
        if (ab?.ok ?? false) && (ba?.ok ?? false) { return .confirmed }
        return .pending
    }

    var calibrationComplete: Bool {
        calibrationPairs.allSatisfy { calibrationStatus($0.0, $0.1) == .confirmed }
    }

    var calibrationHasMismatch: Bool {
        calibrationPairs.contains { pair in
            if case .mismatch = calibrationStatus(pair.0, pair.1) { return true }
            return false
        }
    }

    // A measured volume is stored against the player it belongs to, not against
    // the device that did the measuring. Scanning Zuo from your iPad updates
    // Zuo's hit box on every device. Photos ride along the same way: full size
    // on the capturing device, thumbnail on everyone else.
    func saveBody(_ profile: BodyProfile, for id: String, photos: [BodyPhotoKind: UIImage] = [:]) {
        var body = profile
        body.scanned = true
        if id == myID {
            myBody = body
            body.save()
        } else {
            bodyProfiles[id] = body
        }
        Diag.log("body saved for=\(id) self=\(id == myID) w=\(body.shoulderWidth) d=\(body.chestDepth) h=\(body.height) photos=\(photos.count)")

        if !photos.isEmpty {
            photoRevision += 1
        }
        for (kind, image) in photos {
            BodyPhotoStore.save(image, kind: kind, for: id)
            guard let data = BodyPhotoStore.jpegData(image, maxSide: 480, quality: 0.5) else { continue }
            var msg = NetMessage(t: "photo")
            msg.id = id
            msg.photoKind = kind.rawValue
            msg.photo = data
            connectivity.send(msg)
        }

        var msg = NetMessage(t: "body")
        msg.id = id
        msg.body = body
        connectivity.send(msg)
    }

    // MARK: - teams

    // A match needs two sides. One player alone can start; two or more players
    // must not all share a colour, or every shot between them is a teammate
    // filter and nothing ever lands.
    var teamsReady: Bool {
        roster.count < 2 || Set(roster.map { $0.team }).count >= 2
    }

    func chooseTeam(_ team: Int) {
        let t = team == 0 ? 0 : 1
        guard t != teamChoice else { return }
        teamChoice = t
        UserDefaults.standard.set(t, forKey: GameModel.teamStoreKey)
        Diag.log("team choose \(t)")
        if isHost {
            setTeam(playerID: myID, team: t)
        } else {
            var msg = NetMessage(t: "team")
            msg.id = myID
            msg.team = t
            connectivity.send(msg)
        }
    }

    // Host only. Also used as the host's override on a roster row.
    func setTeam(playerID: String, team: Int) {
        guard isHost, let index = roster.firstIndex(where: { $0.id == playerID }) else { return }
        let t = team == 0 ? 0 : 1
        guard roster[index].team != t else { return }
        roster[index].team = t
        if playerID == myID {
            teamChoice = t
            UserDefaults.standard.set(t, forKey: GameModel.teamStoreKey)
        }
        broadcastRoster()
    }

    func publishBody() {
        var msg = NetMessage(t: "body")
        msg.id = myID
        msg.body = myBody
        connectivity.send(msg)
    }

    func broadcastPose(_ matrix: simd_float4x4) {
        // Poses flow in the lobby too, at a slower cadence: another player has
        // to be locatable in the shared world before you can walk up and scan
        // their body.
        guard phase == .playing || phase == .lobby else { return }
        var msg = NetMessage(t: "pose")
        msg.id = myID
        msg.matrix = matrix.floatArray
        // Reliable. A dropped pose is a dropped target: the HUD says NO LINK
        // and every shot answers NO POSE. Ten of these a second is a few KB,
        // far cheaper than a match where half the frames never arrive.
        connectivity.send(msg)
    }

    func isAlive(_ id: String) -> Bool {
        if id == myID { return alive }
        if let until = deadUntil[id], until > Date() { return false }
        return true
    }

    func teammate(of team: Int) -> Bool { team == self.myTeam }

    var myTeam: Int {
        roster.first(where: { $0.id == myID })?.team ?? (isHost ? 0 : 1)
    }
}
