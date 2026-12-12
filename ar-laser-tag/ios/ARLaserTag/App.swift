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
                LobbyView(ar: ar)
            } else {
                GameView(ar: ar)
            }
        }
        .statusBarHidden(true)
        .onAppear { ar.attach(to: game) }
    }
}
