import SwiftUI
import UIKit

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
    @Environment(\.scenePhase) private var scenePhase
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
                } else if game.reidTestOpen {
                    // Matcher bench: live camera behind the crosshair, no
                    // networking, reads the local photo gallery.
                    ReIDTestOverlay(ar: ar)
                        .transition(.opacity)
                } else if game.colourSetupOpen {
                    // Colour sampling: live camera, one tap per player per side.
                    ColourSetupOverlay(ar: ar)
                        .transition(.opacity)
                } else if game.colourTestOpen {
                    // Colour bench: the exact detector the shot path runs.
                    ColourTestOverlay(ar: ar)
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
        .animation(.easeInOut(duration: 0.18), value: game.reidTestOpen)
        .animation(.easeInOut(duration: 0.18), value: game.colourSetupOpen)
        .animation(.easeInOut(duration: 0.18), value: game.colourTestOpen)
        .statusBarHidden(true)
        .onAppear {
            ar.attach(to: game)
            // During a match the iPad is held up and watched, not touched every
            // few seconds. Without this the auto-lock dims the screen, pauses
            // the AR session and silently kills the pose link mid-round.
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                // Coming back from the app switcher or a lock does not restart
                // ARKit by itself; the camera view keeps its last frame, so the
                // game looks alive while every pose has stopped.
                ar.resume()
            default:
                UIApplication.shared.isIdleTimerDisabled = false
                ar.suspend()
            }
        }
    }
}
