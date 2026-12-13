import SwiftUI
import Foundation

// Pre-round world check. The live camera sits behind this stack, so the player
// can literally point at a person: centre them in the crosshair, tap their name,
// and the app compares the distance the pose claims with the distance the
// photograph claims. Confirmed pairs are what let the host start.
struct CalibrateOverlay: View {
    @EnvironmentObject var game: GameModel
    @ObservedObject var ar: ARController
    @StateObject private var calibrator = CalibrateController()
    @State private var attached = false

    private var others: [RosterEntry] {
        game.roster.filter { $0.id != game.myID }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                scrim

                crosshair
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)

                VStack(spacing: 16) {
                    topBar
                    Spacer(minLength: 0)
                    if !calibrator.verdict.isEmpty {
                        verdictCard
                    }
                    targetList
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
            }
        }
        .statusBarHidden(true)
        .onAppear {
            guard !attached else { return }
            attached = true
            calibrator.attach(ar: ar, game: game)
        }
    }

    // MARK: chrome

    private var scrim: some View {
        LinearGradient(
            colors: [Color.black.opacity(0.62), Color.black.opacity(0.02), Color.black.opacity(0.72)],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var crosshair: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.6), lineWidth: 1.4)
                .frame(width: 52, height: 52)
            Circle()
                .fill(Theme.accent)
                .frame(width: 5, height: 5)
        }
        .allowsHitTesting(false)
    }

    private var topBar: some View {
        HStack(alignment: .top, spacing: 14) {
            Button {
                game.endCalibrate()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .heavy))
                    .foregroundColor(Theme.text)
                    .frame(width: 44, height: 44)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Theme.stroke, lineWidth: 1))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                Text("WORLD CHECK")
                    .font(.system(size: 11, weight: .heavy))
                    .tracking(2.2)
                    .foregroundColor(Theme.dim)
                Text("Point at a player")
                    .font(.system(size: 26, weight: .black, design: .rounded))
                    .foregroundColor(Theme.text)
                Text("stand 2–5 m apart, whole body in frame, then tap their name")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Theme.dim)
            }

            Spacer(minLength: 0)

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(calibrator.busy ? Theme.warn : Theme.accent)
                        .frame(width: 8, height: 8)
                    Text(calibrator.busy ? "MEASURING" : "LIVE")
                        .font(.system(size: 11, weight: .heavy))
                        .tracking(1)
                        .foregroundColor(Theme.text)
                }
                Text("\(game.calibrationPairs.filter { game.calibrationStatus($0.0, $0.1) == .confirmed }.count)/\(game.calibrationPairs.count) pairs")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundColor(Theme.dim)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Theme.stroke, lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private var verdictCard: some View {
        VStack(spacing: 8) {
            Text(calibrator.verdict)
                .font(.system(size: 22, weight: .black, design: .rounded))
                .foregroundColor(calibrator.verdictOK == true ? Theme.accent : Theme.warn)
                .multilineTextAlignment(.center)

            if !calibrator.detail.isEmpty {
                Text(calibrator.detail)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.dim)
                    .multilineTextAlignment(.center)
            }

            if calibrator.verdictOK == false {
                Text("Both players stand still, wait for the AR worlds to merge, then try again.")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.text.opacity(0.85))
                    .multilineTextAlignment(.center)
            }
        }
        .padding(16)
        .frame(maxWidth: 560)
        .background(Color.black.opacity(0.66))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
    }

    private var targetList: some View {
        VStack(spacing: 10) {
            ForEach(others) { entry in
                targetRow(entry)
            }
            if others.isEmpty {
                Text("Nobody else is in the squad yet.")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.dim)
                    .padding(.vertical, 12)
            }
        }
        .padding(14)
        .frame(maxWidth: 560)
        .background(Color.black.opacity(0.58))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
    }

    private func targetRow(_ entry: RosterEntry) -> some View {
        let report = game.calibrations["\(game.myID)->\(entry.id)"]
        return Button {
            calibrator.tap(entry)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: report == nil
                      ? "person.crop.rectangle"
                      : (report!.ok ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"))
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(report == nil ? Theme.dim : (report!.ok ? Theme.accent : Theme.warn))

                VStack(alignment: .leading, spacing: 2) {
                    Text("THAT'S \(entry.name.uppercased())")
                        .font(.system(size: 16, weight: .heavy))
                        .tracking(0.6)
                        .foregroundColor(Theme.text)
                    if let report {
                        Text(report.ok
                             ? "CONFIRMED FROM THIS iPad"
                             : String(format: "MISMATCH · %.1f m", report.errorMetres))
                            .font(.system(size: 10, weight: .heavy))
                            .tracking(1)
                            .foregroundColor(report.ok ? Theme.accent : Theme.warn)
                    } else {
                        Text("NOT CHECKED YET")
                            .font(.system(size: 10, weight: .heavy))
                            .tracking(1)
                            .foregroundColor(Theme.dim)
                    }
                }

                Spacer(minLength: 4)

                if calibrator.busy {
                    ProgressView()
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: "scope")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.dim)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Theme.stroke, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(calibrator.busy)
    }
}
