import SwiftUI
import Foundation

struct LobbyView: View {
    @ObservedObject var ar: ARController
    @EnvironmentObject var game: GameModel
    @State private var name: String = UserDefaults.standard.string(forKey: "playerName") ?? ""

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.03, green: 0.05, blue: 0.06), Color(red: 0.05, green: 0.09, blue: 0.10)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 22) {
                header

                HStack(alignment: .top, spacing: 20) {
                    setupPanel
                    rosterPanel
                }
                .padding(.horizontal, 40)

                footer
            }
            .padding(.vertical, 30)
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Text("AR")
                    .font(.system(size: 34, weight: .black, design: .rounded))
                Text("LASER")
                    .font(.system(size: 34, weight: .black, design: .rounded))
                    .foregroundColor(Theme.accent)
                Text("TAG")
                    .font(.system(size: 34, weight: .black, design: .rounded))
            }
            Text("iPad is the gun. The room is the map.")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(Theme.dim)
        }
    }

    private var setupPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("PLAYER")
                .font(.system(size: 11, weight: .bold))
                .tracking(2)
                .foregroundColor(Theme.dim)

            TextField("your name", text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: 20, weight: .semibold))
                .padding(12)
                .background(Color.white.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onChange(of: name) { newValue in
                    UserDefaults.standard.set(newValue, forKey: "playerName")
                }

            teamPicker

            hitModeSection

            if game.isHost {
                Label("Hosting on this iPad", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.accent)
                Text("Other iPads open the app and tap Find games.")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
            } else if game.connectedCount > 0 {
                Label("Connected to host", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.accent)
                Text("Wait for the host to start the match.")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
            } else if game.isBrowsing {
                nearbyList
            } else {
                Button {
                    game.hostGame(named: name)
                } label: {
                    primaryLabel("Host a game", icon: "plus.circle.fill")
                }
                .buttonStyle(.plain)

                Button {
                    game.browse(named: name)
                } label: {
                    secondaryLabel("Find games", icon: "magnifyingglass")
                }
                .buttonStyle(.plain)
            }

            Divider()
                .background(Theme.stroke)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("YOUR BODY")
                        .font(.system(size: 10, weight: .bold))
                        .tracking(1.6)
                        .foregroundColor(Theme.dim)
                    Text(game.myBody.scanned
                         ? game.myBody.descriptor
                         : "no setup · height + one torso frame")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(game.myBody.scanned ? Theme.accent : Theme.text.opacity(0.8))
                        .lineLimit(2)
                    if game.myBody.scanned {
                        Text(game.myBody.sizeNote)
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dim)
                    }
                    if let color = game.myBody.frontColor {
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(Color(hex: color.hex) ?? Color.white.opacity(0.2))
                                .frame(width: 12, height: 12)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .stroke(Theme.stroke, lineWidth: 0.5)
                                )
                            Text("clothing \(color.name)")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dim)
                        }
                    }
                }
                Spacer()
                Button {
                    game.beginSelfScan()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                        Text(game.myBody.scanned ? "Redo setup" : "Setup self")
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundColor(.black.opacity(0.85))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Theme.accent)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: 430, maxHeight: .infinity, alignment: .topLeading)
        .panel()
    }

    private var teamPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("TEAM")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.6)
                .foregroundColor(Theme.dim)

            HStack(spacing: 8) {
                teamButton(0)
                teamButton(1)
            }

            if game.roster.count >= 2 {
                let blues = game.roster.filter { $0.team == 0 }.count
                if blues == 0 || blues == game.roster.count {
                    Text("Everyone is on \(Theme.teamName(game.teamChoice)) — nobody can tag. Pick opposite colours.")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func teamButton(_ team: Int) -> some View {
        let selected = game.teamChoice == team
        let color = Theme.teamColor(team)
        return Button {
            game.chooseTeam(team)
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(color)
                    .frame(width: 9, height: 9)
                Text(Theme.teamName(team))
                    .font(.system(size: 13, weight: .heavy))
                    .tracking(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(selected ? color.opacity(0.22) : Color.white.opacity(0.05))
            .foregroundColor(selected ? color : Theme.dim)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(selected ? color.opacity(0.8) : Theme.stroke, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // Which mechanism decides a hit. Colour is the default; the re-ID and pose
    // paths stay selectable so an old build can be compared in the same room.
    private var hitModeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("HIT MODE")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.6)
                .foregroundColor(Theme.dim)

            HStack(spacing: 6) {
                ForEach(HitMode.allCases) { mode in
                    hitModeButton(mode)
                }
            }

            Text(game.hitMode.blurb)
                .font(.system(size: 10))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func hitModeButton(_ mode: HitMode) -> some View {
        let selected = game.hitMode == mode
        return Button {
            game.hitMode = mode
            Diag.log("hit mode \(mode.rawValue)")
        } label: {
            Text(mode.label)
                .font(.system(size: 11, weight: .heavy))
                .tracking(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(selected ? Theme.accent.opacity(0.22) : Color.white.opacity(0.05))
                .foregroundColor(selected ? Theme.accent : Theme.dim)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(selected ? Theme.accent.opacity(0.8) : Theme.stroke, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private var nearbyList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("NEARBY GAMES")
                .font(.system(size: 11, weight: .bold))
                .tracking(2)
                .foregroundColor(Theme.dim)

            if game.discovered.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text("searching…")
                        .font(.system(size: 13))
                        .foregroundColor(Theme.dim)
                }
                .padding(.vertical, 8)
            }

            ForEach(game.discovered) { found in
                Button {
                    game.join(found)
                } label: {
                    HStack {
                        Image(systemName: "gamecontroller.fill")
                            .foregroundColor(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(found.hostName)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(Theme.text)
                            Text("tap to join")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dim)
                        }
                        Spacer()
                        Image(systemName: "arrow.right.circle")
                            .foregroundColor(Theme.dim)
                    }
                    .padding(10)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            Button {
                game.leaveAll()
            } label: {
                secondaryLabel("Stop searching", icon: "xmark.circle")
            }
            .buttonStyle(.plain)
        }
    }

    private var rosterPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("SQUAD")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(2)
                    .foregroundColor(Theme.dim)
                Spacer()
                if !game.roster.isEmpty {
                    HStack(spacing: 10) {
                        ForEach(0..<2, id: \.self) { team in
                            HStack(spacing: 4) {
                                Circle().fill(Theme.teamColor(team)).frame(width: 7, height: 7)
                                Text("\(game.roster.filter { $0.team == team }.count)")
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .foregroundColor(Theme.dim)
                            }
                        }
                    }
                }
                Text("\(game.roster.count) player\(game.roster.count == 1 ? "" : "s")")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                    .padding(.leading, 4)
            }

            if game.roster.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "person.3.sequence.fill")
                        .font(.system(size: 30))
                        .foregroundColor(Theme.dim.opacity(0.5))
                    Text(game.isHost || game.isBrowsing
                         ? "waiting for players…"
                         : "host or join a game to see the squad")
                        .font(.system(size: 13))
                        .foregroundColor(Theme.dim)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 30)
            }

            Text(game.isHost
                 ? "Tap SETUP on a player, set their height, then take front, back and face photos. Tap a team chip to move that player."
                 : "Tap SETUP on a player, set their height, then take front, back and face photos.")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(game.roster) { entry in
                        rosterRow(entry)
                    }

                    colourCheck

                    worldCheck

                    if game.hitMode == .reID {
                        reidCheck
                    }
                }
            }
            .frame(maxHeight: .infinity)

            Spacer(minLength: 0)

            if game.isHost {
                if !game.teamsReady {
                    Text("Both sides need a different colour before the match can start — tap a player's team chip to move them.")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if game.roster.count >= 2, !game.calibrationComplete {
                    Toggle(isOn: $game.calibrationOverride) {
                        Text("Start anyway (worlds unconfirmed)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.warn)
                    }
                    .toggleStyle(.switch)
                    .tint(Theme.warn)
                }
                let canStart = !game.roster.isEmpty
                    && game.teamsReady
                    && (game.calibrationComplete || game.calibrationOverride)
                Button {
                    game.startMatch()
                } label: {
                    primaryLabel("Start match", icon: "play.fill")
                }
                .buttonStyle(.plain)
                .disabled(!canStart)
                .opacity(canStart ? 1 : 0.4)
            }

            if game.isHost || game.isBrowsing || !game.roster.isEmpty {
                Button {
                    game.leaveAll()
                } label: {
                    secondaryLabel("Leave", icon: "rectangle.portrait.and.arrow.right")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(20)
        .frame(maxWidth: 430, maxHeight: .infinity, alignment: .topLeading)
        .panel()
    }

    private func rosterRow(_ entry: RosterEntry) -> some View {
        // Touch the revision so a photo arriving from a setup (local or peer)
        // refreshes the thumbnail without a manual reload.
        _ = game.photoRevision
        _ = game.colourRevision
        let scanned = game.hasBody(for: entry.id)
        let face = BodyPhotoStore.load(.face, for: entry.id) ?? BodyPhotoStore.load(.front, for: entry.id)
        let photos = BodyPhotoStore.count(for: entry.id)
        let body = game.bodyProfile(for: entry.id)
        let colourProfile = ColourProfileStore.shared.profile(for: entry.id)

        return HStack(spacing: 10) {
            avatar(entry: entry, face: face)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    if entry.id == game.myID {
                        tinyBadge("YOU", color: Theme.accent)
                    }
                    if entry.isHost {
                        tinyBadge("HOST", color: Theme.warn)
                    }
                }
                HStack(spacing: 6) {
                    Text(Theme.teamName(entry.team))
                        .font(.system(size: 10, weight: .heavy))
                        .tracking(0.8)
                        .foregroundColor(Theme.teamColor(entry.team))
                    Text("·")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dim)
                    if scanned, let colour = body.frontColor {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(Color(hex: colour.hex) ?? Color.white.opacity(0.2))
                            .frame(width: 9, height: 9)
                            .overlay(
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .stroke(Theme.stroke, lineWidth: 0.5)
                            )
                    }
                    Text(scanned ? body.descriptor : "no setup")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(scanned ? Theme.accent : Theme.dim)
                        .lineLimit(1)
                    if photos > 0 {
                        Text("·")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dim)
                        Text("\(photos) photo\(photos == 1 ? "" : "s")")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Theme.dim)
                    }
                }

                // Colour samples live on this iPad only. The swatches are the
                // main clusters; the count is how many times that shirt was
                // sampled (front plus back).
                if let colourProfile, !colourProfile.clusters.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(Array(colourProfile.clusters.prefix(3).enumerated()), id: \.offset) { item in
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Color(hex: item.element.hex) ?? Color.white.opacity(0.2))
                                .frame(width: 10, height: 10)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                                        .stroke(Theme.stroke, lineWidth: 0.5)
                                )
                        }
                        Text("colour · \(colourProfile.samples) sample\(colourProfile.samples == 1 ? "" : "s")")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Theme.dim)
                    }
                }
            }

            Spacer(minLength: 4)

            if game.isHost {
                Button {
                    game.setTeam(playerID: entry.id, team: 1 - entry.team)
                } label: {
                    Text(Theme.teamName(1 - entry.team))
                        .font(.system(size: 10, weight: .heavy))
                        .tracking(0.6)
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.05))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                game.beginScan(entry)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: scanned ? "checkmark.seal.fill" : "slider.horizontal.3")
                        .font(.system(size: 11, weight: .bold))
                    Text(scanned ? "REDO SETUP" : "SETUP")
                        .font(.system(size: 10, weight: .heavy))
                        .tracking(0.6)
                }
                .foregroundColor(scanned ? Theme.accent : Color.black.opacity(0.85))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(scanned ? Color.white.opacity(0.07) : Theme.accent)
                .clipShape(Capsule())
                .overlay(
                    Capsule().stroke(scanned ? Theme.stroke : Color.clear, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
        }
        .padding(11)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // Colour bench: sample every opponent's shirt on this iPad, check the
    // samples against each other and against the room, then go play.
    private var colourCheck: some View {
        // Sample counts and warnings live in the store, not in GameModel, so
        // the revision is what makes this section redraw after a setup pass.
        _ = game.colourRevision
        let roster = game.roster.filter { $0.id != game.myID }
        var names: [String: String] = [:]
        for entry in game.roster { names[entry.id] = entry.name }
        let sampled = roster.filter { ColourProfileStore.shared.profile(for: $0.id)?.isEmpty == false }
        let missing = roster.filter { ColourProfileStore.shared.profile(for: $0.id)?.isEmpty != false }
        let pairs = ColourProfileStore.shared.similarPairs(names: names)
        let clashes = ColourProfileStore.shared.backgroundClashes(names: names)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("COLOUR")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.6)
                    .foregroundColor(Theme.dim)
                Spacer()
                Button {
                    game.beginColourSetup()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "paintpalette.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text("COLOUR SETUP")
                            .font(.system(size: 10, weight: .heavy))
                            .tracking(0.6)
                    }
                    .foregroundColor(Color.black.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Theme.accent)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    game.beginColourTest()
                } label: {
                    Text("COLOUR TEST")
                        .font(.system(size: 10, weight: .heavy))
                        .tracking(0.6)
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.05))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Theme.stroke, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            Text(sampled.isEmpty
                 ? "Sample each opponent's shirt on this iPad. Each device keeps its own samples; nothing is shared over the network."
                 : "\(sampled.count) of \(roster.count) players sampled on this iPad.")
                .font(.system(size: 10))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(Array(pairs.enumerated()), id: \.offset) { item in
                Text("COLOURS TOO SIMILAR · \(item.element.0.uppercased()), \(item.element.1.uppercased())")
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundColor(Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(clashes, id: \.self) { name in
                Text("\(name.uppercased()) COLOUR CLASHES WITH BACKGROUND")
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundColor(Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if game.hitMode == .colour, roster.count >= 2, !missing.isEmpty {
                Text("No colour sample yet for \(missing.map { $0.name.uppercased() }.joined(separator: ", ")) — those players cannot be tagged.")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 2)
    }

    // Host-visible gate and everyone-visible matrix: which pairs have proved
    // they share a world. A pair needs a confirmation in both directions.
    private var worldCheck: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("WORLD CHECK")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.6)
                    .foregroundColor(Theme.dim)
                Spacer()
                Button {
                    game.beginCalibrate()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "scope")
                            .font(.system(size: 11, weight: .bold))
                        Text("CALIBRATE")
                            .font(.system(size: 10, weight: .heavy))
                            .tracking(0.6)
                    }
                    .foregroundColor(Color.black.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Theme.accent)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            if game.roster.count < 2 {
                Text("Solo bench — nothing to pair yet.")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
            } else {
                ForEach(Array(game.calibrationPairs.enumerated()), id: \.offset) { item in
                    pairRow(item.element)
                }
                if game.calibrationHasMismatch {
                    Text("Both players stand still, wait for the AR worlds to merge, then try again.")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !game.calibrationComplete {
                    Text("Point the camera at each player and tap THAT'S NAME. Both directions must confirm before START unlocks.")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.top, 2)
    }

    private var reidCheck: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("RE-ID")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.6)
                    .foregroundColor(Theme.dim)
                Spacer()
                Button {
                    game.beginReIDTest()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "person.crop.rectangle")
                            .font(.system(size: 11, weight: .bold))
                        Text("RE-ID TEST")
                            .font(.system(size: 10, weight: .heavy))
                            .tracking(0.6)
                    }
                    .foregroundColor(Color.black.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Theme.accent)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Text("Bench the matcher before a match: crop whoever is at the crosshair and compare them against the enrolled photos.")
                .font(.system(size: 10))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: $game.useReID) {
                Text("Camera re-ID hits")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text.opacity(0.9))
            }
            .toggleStyle(.switch)
            .tint(Theme.accent)

            Toggle(isOn: $game.useLockOn) {
                Text("Lock-on (5 Hz)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text.opacity(0.9))
            }
            .toggleStyle(.switch)
            .tint(Theme.accent)
            .disabled(!game.useReID)
            .opacity(game.useReID ? 1 : 0.5)

            Toggle(isOn: $game.showScope) {
                Text("AIM scope")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text.opacity(0.9))
            }
            .toggleStyle(.switch)
            .tint(Theme.accent)

            Toggle(isOn: $game.highResCapture) {
                Text("High-res capture (long range)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text.opacity(0.9))
            }
            .toggleStyle(.switch)
            .tint(Theme.accent)
            .onChange(of: game.highResCapture) { _ in
                ar.applyHighResolutionSetting()
            }

            Text("High-res changes the video format and may soften the render or the pose rate. Off by default; use it when a target at your range stays LOW RES.")
                .font(.system(size: 9))
                .foregroundColor(Theme.dim.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 2)
    }

    private func pairRow(_ pair: (String, String)) -> some View {
        let status = game.calibrationStatus(pair.0, pair.1)
        return HStack(spacing: 8) {
            Text("\(playerName(pair.0)) ↔ \(playerName(pair.1))")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.text.opacity(0.9))
            Spacer(minLength: 2)
            switch status {
            case .confirmed:
                Label("CONFIRMED", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundColor(Theme.accent)
            case .mismatch(let error):
                Text(String(format: "MISMATCH · %.1f m", error))
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundColor(Theme.warn)
            case .pending:
                Text("WAITING")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundColor(Theme.dim)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func playerName(_ id: String) -> String {
        if id == game.myID { return game.myName.isEmpty ? "you" : game.myName }
        return game.roster.first(where: { $0.id == id })?.name ?? "?"
    }

    private func avatar(entry: RosterEntry, face: UIImage?) -> some View {
        ZStack {
            if let face {
                Image(uiImage: face)
                    .resizable()
                    .scaledToFill()
            } else {
                Circle()
                    .fill(Theme.teamColor(entry.team))
                    .frame(width: 12, height: 12)
            }
        }
        .frame(width: 38, height: 38)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Theme.teamColor(entry.team).opacity(0.9), lineWidth: 2)
        )
    }

    private func tinyBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .heavy))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(color.opacity(0.18))
            .foregroundColor(color)
            .clipShape(Capsule())
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Image(systemName: "ipad.and.iphone")
                .foregroundColor(Theme.dim)
            Text("2–6 iPads on the same WiFi. Camera + local network permission required.")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
        }
    }

    private func primaryLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(title)
                .font(.system(size: 16, weight: .bold))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 13)
        .background(Theme.accent)
        .foregroundColor(Color.black.opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func secondaryLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(title)
                .font(.system(size: 15, weight: .semibold))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(Color.white.opacity(0.07))
        .foregroundColor(Theme.text)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
    }
}
