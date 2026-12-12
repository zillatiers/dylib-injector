import SwiftUI
import Foundation

struct LobbyView: View {
    @ObservedObject var ar: ARController
    @EnvironmentObject var game: GameModel
    @State private var name: String = UserDefaults.standard.string(forKey: "playerName") ?? ""
    @State private var showScan = false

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
        .fullScreenCover(isPresented: $showScan) {
            BodyScanView(ar: ar)
                .environmentObject(game)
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
                    Text("HIT BOX")
                        .font(.system(size: 10, weight: .bold))
                        .tracking(1.6)
                        .foregroundColor(Theme.dim)
                    Text(game.myBody.scanned
                         ? "scanned · \(game.myBody.summary)"
                         : "not scanned · default body")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(game.myBody.scanned ? Theme.accent : Theme.text.opacity(0.8))
                }
                Spacer()
                Button {
                    showScan = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "viewfinder")
                        Text(game.myBody.scanned ? "Rescan" : "Scan body")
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
                Text("\(game.roster.count) player\(game.roster.count == 1 ? "" : "s")")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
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

            ForEach(game.roster) { entry in
                HStack(spacing: 10) {
                    Circle()
                        .fill(Theme.teamColor(entry.team))
                        .frame(width: 10, height: 10)
                    Text(entry.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(Theme.text)
                    if entry.id == game.myID {
                        Text("YOU")
                            .font(.system(size: 9, weight: .heavy))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Theme.accent.opacity(0.18))
                            .foregroundColor(Theme.accent)
                            .clipShape(Capsule())
                    }
                    if entry.isHost {
                        Text("HOST")
                            .font(.system(size: 9, weight: .heavy))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Theme.warn.opacity(0.16))
                            .foregroundColor(Theme.warn)
                            .clipShape(Capsule())
                    }
                    Spacer()
                    Text(entry.team == 0 ? "TEAM A" : "TEAM B")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.dim)
                }
                .padding(11)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            Spacer(minLength: 0)

            if game.isHost {
                Button {
                    game.startMatch()
                } label: {
                    primaryLabel("Start match", icon: "play.fill")
                }
                .buttonStyle(.plain)
                .disabled(game.roster.isEmpty)
                .opacity(game.roster.isEmpty ? 0.4 : 1)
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
