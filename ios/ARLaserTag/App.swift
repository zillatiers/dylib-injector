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

    var body: some View {
        ZStack {
            if game.phase == .lobby {
                LobbyView()
            } else {
                GameView()
            }
        }
        .statusBarHidden(true)
    }
}
