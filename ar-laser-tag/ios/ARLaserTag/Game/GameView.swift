import SwiftUI
import SceneKit
import ARKit
import Combine
import Foundation

struct ARViewContainer: UIViewRepresentable {
    let controller: ARController

    func makeUIView(context: Context) -> ARSCNView {
        controller.makeView()
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

struct GameView: View {
    @EnvironmentObject var game: GameModel
    @ObservedObject var ar: ARController
    @State private var showMenu = false
    @State private var showHitmarker = false
    @State private var linkFresh = false

    var body: some View {
        hud
            .onReceive(game.$hitMarkerCounter.dropFirst()) { _ in
                withAnimation(.easeOut(duration: 0.04)) { showHitmarker = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    withAnimation(.easeOut(duration: 0.15)) { showHitmarker = false }
                }
            }
            .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { _ in
                linkFresh = Date().timeIntervalSince(game.lastOpponentPose) < 2.0
            }
            .statusBarHidden(true)
            .sheet(isPresented: $showMenu) {
                menuSheet
                    .presentationDetents([.height(240)])
                    .presentationDragIndicator(.visible)
            }
    }

    // MARK: - HUD

    private var hud: some View {
        GeometryReader { geo in
            ZStack {
                Theme.danger
                    .opacity(game.damageFlash ? 0.3 : 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                scopeGlass
                    .allowsHitTesting(false)

                CrosshairView(aiming: game.aiming)
                    .overlay(
                        HitmarkerView()
                            .opacity(showHitmarker ? 1 : 0)
                    )
                    .allowsHitTesting(false)

                lockLabel
                    .offset(y: game.hitMode == .colour
                            ? geo.size.height * 0.075
                            : -geo.size.height * 0.22)
                    .allowsHitTesting(false)

                VStack(spacing: 8) {
                    topBar
                    if let toast = game.killToast {
                        killToast(toast)
                    }
                    Spacer()
                    bottomBar
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 14)

                // Diagnostic strip: what the last shot actually did, and whether
                // the opponent is locatable at all. Without this, a blocked shot,
                // a stale pose and a same-team filter all look like a dead gun.
                VStack(alignment: .leading, spacing: 6) {
                    if !ar.targetTelemetry.isEmpty {
                        diagnosticPill(ar.targetTelemetry, color: Theme.dim)
                    }
                    if !ar.lastShotReport.isEmpty {
                        diagnosticPill(ar.lastShotReport, color: shotColor)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, 22)
                .padding(.top, 72)
                .allowsHitTesting(false)

                // kill feed
                VStack {
                    HStack {
                        Spacer()
                        feedView
                            .frame(width: min(330, geo.size.width * 0.3), alignment: .trailing)
                            .padding(.top, 78)
                            .padding(.trailing, 22)
                    }
                    Spacer()
                }

                if game.reloadPrompt {
                    Text("MAG EMPTY — RELOAD")
                        .font(.system(size: 15, weight: .heavy))
                        .tracking(1.5)
                        .foregroundColor(Theme.warn)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .panel(radius: 10)
                        .offset(y: geo.size.height * 0.18)
                }

                if !game.alive && game.phase == .playing {
                    respawnOverlay
                }

                if game.phase == .ended {
                    endOverlay
                }
            }
            .ignoresSafeArea(edges: .all)
        }
    }

    private var topBar: some View {
        ZStack {
            HStack(spacing: 10) {
                Button {
                    showMenu = true
                } label: {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.text)
                        .frame(width: 40, height: 40)
                        .panel(radius: 12)
                }
                .buttonStyle(.plain)

                hpChip
                teamChip
                linkChip
                Spacer()
            }

            timerChip
        }
    }

    private var hpChip: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12)).frame(width: 84, height: 10)
                Capsule()
                    .fill(game.hp > 60 ? Theme.accent : game.hp > 30 ? Theme.warn : Theme.danger)
                    .frame(width: 84 * CGFloat(max(0, min(100, game.hp))) / 100, height: 10)
            }
            Text("\(game.hp)")
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundColor(Theme.text)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .panel(radius: 12)
    }

    private var teamChip: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Theme.teamColor(game.myTeam))
                .frame(width: 8, height: 8)
            Text(Theme.teamName(game.myTeam))
                .font(.system(size: 12, weight: .heavy))
                .tracking(1)
                .foregroundColor(Theme.teamColor(game.myTeam))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .panel(radius: 12)
    }

    private var linkChip: some View {
        // Two very different failures wore the same label before: no peer at
        // all (the Multipeer link dropped — leave and rejoin) and a connected
        // peer whose AR session stopped producing poses (bring that iPad back
        // to the foreground; the app now restarts the session itself).
        let label = linkFresh ? "LINK" : (game.connectedCount > 0 ? "NO POSE" : "NO PEER")
        let tone = linkFresh ? Theme.accent : Theme.danger
        return HStack(spacing: 6) {
            Circle()
                .fill(tone)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 9, weight: .heavy))
                .tracking(1)
                .foregroundColor(linkFresh ? Theme.accent : Theme.dim)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .panel(radius: 12)
    }

    private var timerChip: some View {
        HStack(spacing: 7) {
            Image(systemName: "timer")
                .font(.system(size: 12, weight: .semibold))
            Text(timeString(game.remaining))
                .font(.system(size: 17, weight: .heavy, design: .rounded))
                .monospacedDigit()
        }
        .foregroundColor(Theme.text)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .panel(radius: 12)
    }

    private var shotColor: Color {
        if ar.lastShotReport.hasPrefix("HIT") { return Theme.accent }
        if ar.lastShotReport.hasPrefix("BLOCKED")
            || ar.lastShotReport.hasPrefix("NO POSE")
            || ar.lastShotReport.hasPrefix("SAME TEAM") { return Theme.warn }
        return Theme.dim
    }

    // E11: the AIM scope is a magnified circular cut of the aim pixel, drawn
    // behind the HUD crosshair. It never moves a hit; the shot still runs the
    // full re-ID read.
    @ViewBuilder
    private var scopeGlass: some View {
        if game.hitMode == .reID, game.useReID, game.useLockOn, game.aiming, game.showScope,
           let scope = ar.scopeImage {
            ZStack {
                Image(uiImage: scope)
                    .resizable()
                    .frame(width: 156, height: 156)
                    .clipShape(Circle())
                Circle()
                    .stroke(ar.lockIsEnemy ? Theme.danger : Theme.accent, lineWidth: 1.6)
                    .frame(width: 156, height: 156)
                Circle()
                    .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
                    .frame(width: 120, height: 120)
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var lockLabel: some View {
        if showsLock, !ar.lockText.isEmpty {
            Text(ar.lockText)
                .font(.system(size: 12, weight: .heavy, design: .monospaced))
                .tracking(0.8)
                .foregroundColor(lockTone)
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(Color.black.opacity(0.62))
                .clipShape(Capsule())
                .overlay(
                    Capsule().stroke(lockTone.opacity(0.35), lineWidth: 1)
                )
        }
    }

    // Colour mode runs its own 8 Hz detection loop and always shows the read;
    // re-ID shows the lock only with the lock-on switch armed.
    private var showsLock: Bool {
        if game.hitMode == .colour { return true }
        return game.useReID && game.useLockOn
    }

    // The colour HUD says the same words with four different meanings, so the
    // colour carries the meaning: enemy red, team green, unsure amber, no
    // person grey. Re-ID keeps its two-state enemy/team mapping.
    private var lockTone: Color {
        if game.hitMode != .colour {
            return ar.lockIsEnemy ? Theme.danger : Theme.accent
        }
        if ar.lockText.hasPrefix("LOCK") {
            return ar.lockIsEnemy ? Theme.danger : Theme.accent
        }
        if ar.lockText.hasPrefix("UNSURE") { return Theme.warn }
        return Theme.dim
    }

    private func diagnosticPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .heavy, design: .monospaced))
            .tracking(0.6)
            .foregroundColor(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.6))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(color.opacity(0.25), lineWidth: 1)
            )
    }

    private func killToast(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .heavy))
            .tracking(1.6)
            .foregroundColor(Theme.warn)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(Color.black.opacity(0.7))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Theme.warn.opacity(0.4), lineWidth: 1))
            .transition(.opacity)
            .padding(.top, 4)
    }

    private var feedView: some View {
        VStack(alignment: .trailing, spacing: 5) {
            ForEach(game.feed) { item in
                Text(item.text)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(item.mine ? Theme.accent : Theme.text.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
    }

    private var bottomBar: some View {
        HStack(alignment: .bottom, spacing: 18) {
            ammoPanel

            Spacer()

            Button {
                game.aiming.toggle()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "scope")
                        .font(.system(size: 22, weight: .semibold))
                    Text("AIM")
                        .font(.system(size: 9, weight: .heavy))
                        .tracking(1)
                }
                .foregroundColor(game.aiming ? .black : Theme.text)
                .frame(width: 78, height: 78)
                .background(
                    Circle().fill(game.aiming ? Theme.accent : Color.black.opacity(0.55))
                )
                .overlay(
                    Circle().stroke(Color.white.opacity(game.aiming ? 0 : 0.25), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            Button {
                ar.fire()
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 15))
                        .opacity(0.7)
                    Text("FIRE")
                        .font(.system(size: 13, weight: .heavy))
                        .tracking(2)
                }
                .foregroundColor(.white)
                .frame(width: 112, height: 112)
                .background(
                    Circle().fill(
                        RadialGradient(
                            colors: [Color(red: 1.0, green: 0.38, blue: 0.33), Color(red: 0.78, green: 0.09, blue: 0.14)],
                            center: .init(x: 0.35, y: 0.28),
                            startRadius: 4,
                            endRadius: 90
                        )
                    )
                )
                .overlay(Circle().stroke(Color.white.opacity(0.28), lineWidth: 2))
            }
            .buttonStyle(.plain)
        }
        .padding(.bottom, 4)
    }

    private var ammoPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.black.opacity(0.55))
                        .frame(width: 64, height: 64)
                    Circle()
                        .stroke(Theme.accent.opacity(game.ammo == 0 ? 0.25 : 0.8), lineWidth: 2)
                        .frame(width: 64, height: 64)
                    VStack(spacing: 0) {
                        Text("\(game.ammo)")
                            .font(.system(size: 24, weight: .heavy, design: .rounded))
                            .foregroundColor(game.ammo == 0 ? Theme.danger : Theme.text)
                        Text("MAG")
                            .font(.system(size: 8, weight: .bold))
                            .tracking(1)
                            .foregroundColor(Theme.dim)
                    }
                }

                Button {
                    game.startReload()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 15, weight: .bold))
                            .rotationEffect(.degrees(game.reloading ? 360 : 0))
                            .animation(game.reloading ? .linear(duration: 0.8).repeatForever(autoreverses: false) : .default, value: game.reloading)
                        Text(game.reloading ? "RELOADING" : "RELOAD")
                            .font(.system(size: 11, weight: .heavy))
                            .tracking(1)
                    }
                    .foregroundColor(game.reloading ? Theme.dim : Theme.text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var respawnOverlay: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(spacing: 10) {
                Text("TAGGED")
                    .font(.system(size: 42, weight: .black, design: .rounded))
                    .tracking(4)
                    .foregroundColor(Theme.danger)
                Text("respawning…")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.text.opacity(0.8))
            }
        }
        .allowsHitTesting(false)
    }

    private var endOverlay: some View {
        ZStack {
            Color.black.opacity(0.82).ignoresSafeArea()
            VStack(spacing: 18) {
                Text("ROUND OVER")
                    .font(.system(size: 30, weight: .black, design: .rounded))
                    .tracking(3)
                    .foregroundColor(Theme.text)

                VStack(spacing: 8) {
                    ForEach(Array(game.scores.enumerated()), id: \.element.id) { index, score in
                        HStack(spacing: 12) {
                            Text("\(index + 1)")
                                .font(.system(size: 14, weight: .heavy, design: .rounded))
                                .foregroundColor(Theme.dim)
                                .frame(width: 22)
                            Text(score.name)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(score.id == game.myID ? Theme.accent : Theme.text)
                            Spacer()
                            Text("\(score.kills) tagged · \(score.deaths) down")
                                .font(.system(size: 12))
                                .foregroundColor(Theme.dim)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .frame(width: 420)

                HStack(spacing: 12) {
                    if game.isHost {
                        Button {
                            game.backToLobby()
                        } label: {
                            Text("BACK TO LOBBY")
                                .font(.system(size: 13, weight: .heavy))
                                .tracking(1.5)
                                .foregroundColor(.black.opacity(0.85))
                                .padding(.horizontal, 24)
                                .padding(.vertical, 13)
                                .background(Theme.accent)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        game.leaveAll()
                    } label: {
                        Text("LEAVE")
                            .font(.system(size: 13, weight: .heavy))
                            .tracking(1.5)
                            .foregroundColor(Theme.text)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 13)
                            .background(Color.white.opacity(0.1))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var menuSheet: some View {
        VStack(spacing: 14) {
            Text("MENU")
                .font(.system(size: 13, weight: .heavy))
                .tracking(2)
                .foregroundColor(Theme.dim)
                .padding(.top, 20)

            Button {
                showMenu = false
            } label: {
                menuRow("Resume", icon: "play.fill")
            }
            .buttonStyle(.plain)

            Button {
                showMenu = false
                game.leaveAll()
            } label: {
                menuRow("Leave game", icon: "rectangle.portrait.and.arrow.right", danger: true)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
    }

    private func menuRow(_ title: String, icon: String, danger: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
            Text(title)
                .font(.system(size: 16, weight: .semibold))
            Spacer()
        }
        .foregroundColor(danger ? Theme.danger : Theme.text)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Color.white.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func timeString(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - reticle

struct CrosshairView: View {
    let aiming: Bool

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.35), lineWidth: 1.2)
                .frame(width: aiming ? 30 : 62, height: aiming ? 30 : 62)

            Circle()
                .fill(Color.white.opacity(0.92))
                .frame(width: 3, height: 3)

            if aiming {
                Rectangle()
                    .fill(Theme.accent.opacity(0.95))
                    .frame(width: 2, height: 16)
                    .offset(y: -10)
            } else {
                ForEach(0..<4) { index in
                    Rectangle()
                        .fill(Color.white.opacity(0.7))
                        .frame(width: 2, height: 9)
                        .offset(y: -36)
                        .rotationEffect(.degrees(Double(index) * 90))
                }
            }
        }
        .frame(width: 100, height: 100)
    }
}

struct HitmarkerView: View {
    var body: some View {
        ZStack {
            ForEach([45.0, -45.0], id: \.self) { angle in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Theme.danger)
                    .frame(width: 3.5, height: 24)
                    .rotationEffect(.degrees(angle))
            }
        }
    }
}
