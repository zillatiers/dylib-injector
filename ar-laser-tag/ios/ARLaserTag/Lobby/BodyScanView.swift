import SwiftUI

// Full-screen scan flow. Prop the iPad, stand back, sweep front then back.
struct BodyScanView: View {
    @EnvironmentObject var game: GameModel
    @ObservedObject var ar: ARController
    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = BodyScanController()

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.05, blue: 0.06)
                .ignoresSafeArea()

            VStack(spacing: 24) {
                header

                switch scanner.stage {
                case .idle:
                    instructions
                case .countdown, .front, .turn, .back:
                    liveScan
                case .result:
                    resultPanel
                }

                Spacer(minLength: 0)

                footer
            }
            .padding(40)
            .frame(maxWidth: 760)
        }
        .onDisappear { scanner.cancel() }
    }

    private var header: some View {
        VStack(spacing: 8) {
            Text("BODY SCAN")
                .font(.system(size: 30, weight: .black, design: .rounded))
                .tracking(3)
                .foregroundColor(Theme.text)
            Text("The app learns your actual hit box. No more tagging thin air.")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(Theme.dim)
                .multilineTextAlignment(.center)
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 14) {
            step(1, "Prop the iPad up at chest height, 2–3 m away from where you'll stand.")
            step(2, "Tap START, then step into frame so your whole body is visible.")
            step(3, "Front pass: turn slowly left and right.")
            step(4, "It will tell you to turn around — same thing with your back to the iPad.")

            if game.myBody.scanned {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundColor(Theme.accent)
                    Text("Saved body: \(game.myBody.summary)")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.text)
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .panel()
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)")
                .font(.system(size: 12, weight: .heavy, design: .rounded))
                .foregroundColor(.black.opacity(0.85))
                .frame(width: 22, height: 22)
                .background(Theme.accent)
                .clipShape(Circle())
            Text(text)
                .font(.system(size: 14))
                .foregroundColor(Theme.text.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var liveScan: some View {
        VStack(spacing: 20) {
            Text(scanner.message)
                .font(.system(size: 18, weight: .heavy))
                .tracking(1.2)
                .foregroundColor(Theme.accent)
                .multilineTextAlignment(.center)
                .frame(minHeight: 26)

            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.1)).frame(height: 12)
                GeometryReader { geo in
                    Capsule()
                        .fill(Theme.accent)
                        .frame(width: max(0, min(1, scanner.progress)) * geo.size.width, height: 12)
                }
                .frame(height: 12)
            }
            .frame(height: 12)

            HStack(spacing: 8) {
                Circle()
                    .fill(scanner.pointCount > 400 ? Theme.accent : Theme.warn)
                    .frame(width: 8, height: 8)
                Text("\(scanner.pointCount.formatted()) body points")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.dim)
            }

            Text("Keep the iPad pointed at you. Move slowly — fast sweeps blur the capture.")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .multilineTextAlignment(.center)
        }
        .padding(26)
        .panel()
    }

    private var resultPanel: some View {
        VStack(spacing: 16) {
            if let sample = scanner.sample {
                Image(systemName: "figure.stand")
                    .font(.system(size: 44))
                    .foregroundColor(Theme.accent)
                Text("CAPTURED")
                    .font(.system(size: 13, weight: .heavy))
                    .tracking(2)
                    .foregroundColor(Theme.dim)
                Text(sample.summary)
                    .font(.system(size: 34, weight: .black, design: .rounded))
                    .foregroundColor(Theme.text)
                Text("shoulders × chest depth")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 38))
                    .foregroundColor(Theme.warn)
                Text(scanner.message)
                    .font(.system(size: 14))
                    .foregroundColor(Theme.text)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(26)
        .panel()
    }

    private var footer: some View {
        HStack(spacing: 14) {
            switch scanner.stage {
            case .idle:
                Button {
                    scanner.begin(with: ar)
                } label: {
                    primaryLabel("Start scan", icon: "viewfinder")
                }
                .buttonStyle(.plain)

            case .countdown, .front, .turn, .back:
                Button {
                    scanner.cancel()
                } label: {
                    secondaryLabel("Cancel scan", icon: "xmark")
                }
                .buttonStyle(.plain)

            case .result:
                if scanner.sample != nil {
                    Button {
                        if let sample = scanner.sample {
                            game.saveBody(sample)
                            Diag.log("scan saved from ui")
                        }
                        dismiss()
                    } label: {
                        primaryLabel("Save body", icon: "checkmark")
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    scanner.begin(with: ar)
                } label: {
                    secondaryLabel(scanner.sample == nil ? "Try again" : "Rescan", icon: "arrow.clockwise")
                }
                .buttonStyle(.plain)
            }

            Button {
                scanner.cancel()
                dismiss()
            } label: {
                secondaryLabel("Close", icon: "xmark.circle")
            }
            .buttonStyle(.plain)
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
