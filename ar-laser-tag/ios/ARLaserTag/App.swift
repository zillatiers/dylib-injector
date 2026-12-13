import SwiftUI

@main
struct ARLaserTagApp: App {
    @StateObject private var game = GameModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(game)
                .preferredColorScheme(.dark)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var game: GameModel
    // One AR session for the whole app life. Starting it at launch (not at
    // match start) is what lets the two iPads merge into a shared world map
    // before the first shot, so pose positions mean the same thing on both.
    @StateObject private var ar = ARController()

    var body: some View {
        ZStack {
            ARViewContainer(controller: ar)
                .ignoresSafeArea()

            if game.phase == .lobby {
                if let target = game.scanTarget {
                    // The scan screen replaces the lobby instead of covering it,
                    // so the live AR camera feed is what the player sees.
                    BodyScanOverlay(ar: ar, target: target)
                        .id(target.id)
                        .transition(.opacity)
                } else if game.calibrateOpen {
                    // Same trick for the world check: live camera behind the
                    // name buttons, so the player points at a person.
                    CalibrateOverlay(ar: ar)
                        .transition(.opacity)
                } else {
                    LobbyView(ar: ar)
                }
            } else {
                GameView(ar: ar)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: game.scanTarget)
        .animation(.easeInOut(duration: 0.18), value: game.calibrateOpen)
        .statusBarHidden(true)
        .onAppear { ar.attach(to: game) }
    }
}
