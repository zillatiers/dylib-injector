import SwiftUI
import UIKit
import Foundation
import Combine

// COLOUR TEST — the bench that measures the colour read before it is allowed
// to move a hit.
//
// Live camera behind the crosshair. TEST runs one pass of the exact detector
// the shot path runs; CONTINUOUS repeats it at 4 Hz. Every sampled player gets
// a mask thumbnail, its pixel count, whether the aim sits in its component and
// the closest Lab distance. The sliders move the two tolerances and the torso
// width live, so the operator can watch a shirt pull in and a wall drop out.
//
// LOG appends one line per pass to Diag.log with the true distance the
// operator measured, so the range estimate can be compared afterwards.
struct ColourTestOverlay: View {
    @EnvironmentObject var game: GameModel
    @ObservedObject var ar: ARController

    @State private var continuous = false
    @State private var trueText = ""
    @State private var logged = ""

    // 4 Hz while continuous is on. The publisher ticks all the time; the guard
    // keeps an idle bench from spending CPU on detection it did not ask for.
    private let tick = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    var body: some View {
        let probe = ar.colourProbe
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.18)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                crosshair
                    .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
                    .allowsHitTesting(false)

                VStack(spacing: 12) {
                    topBar
                    Spacer(minLength: 0)
                    HStack(alignment: .bottom, spacing: 14) {
                        controlsCard
                        resultsCard(probe)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
            }
        }
        .statusBarHidden(true)
        .onReceive(tick) { _ in
            guard continuous else { return }
            ar.colourProbeOnce()
        }
        .onDisappear {
            continuous = false
        }
    }

    // MARK: chrome

    private var crosshair: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.9), lineWidth: 1.6)
                .frame(width: 46, height: 46)
            Circle()
                .fill(Theme.accent)
                .frame(width: 5, height: 5)
            Rectangle().fill(Color.white.opacity(0.6)).frame(width: 1, height: 16).offset(y: -33)
            Rectangle().fill(Color.white.opacity(0.6)).frame(width: 1, height: 16).offset(y: 33)
            Rectangle().fill(Color.white.opacity(0.6)).frame(width: 16, height: 1).offset(x: -33)
            Rectangle().fill(Color.white.opacity(0.6)).frame(width: 16, height: 1).offset(x: 33)
        }
        .shadow(color: Color.black.opacity(0.6), radius: 4)
    }

    private var topBar: some View {
        HStack(alignment: .top, spacing: 14) {
            Button {
                game.endColourTest()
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
                Text("COLOUR TEST")
                    .font(.system(size: 26, weight: .black, design: .rounded))
                    .foregroundColor(Theme.text)
                Text("bench · the same read the shot path runs")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                if ar.colourProbeBusy {
                    ProgressView()
                        .scaleEffect(0.7)
                        .tint(Theme.accent)
                }
                VStack(alignment: .trailing, spacing: 2) {
                    Text("PROFILES")
                        .font(.system(size: 9, weight: .heavy))
                        .tracking(1.6)
                        .foregroundColor(Theme.dim)
                    Text("\(profileCount) player\(profileCount == 1 ? "" : "s")")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundColor(profileCount > 0 ? Theme.accent : Theme.warn)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.black.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var profileCount: Int {
        game.roster.filter {
            $0.id != game.myID && (ColourProfileStore.shared.profile(for: $0.id)?.isEmpty == false)
        }.count
    }

    // MARK: controls

    private var controlsCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("CONTROLS")
                .font(.system(size: 11, weight: .bold))
                .tracking(1.6)
                .foregroundColor(Theme.dim)

            HStack(spacing: 8) {
                Button {
                    ar.colourProbeOnce()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "viewfinder")
                            .font(.system(size: 12, weight: .bold))
                        Text("TEST")
                            .font(.system(size: 12, weight: .heavy))
                            .tracking(0.8)
                    }
                    .foregroundColor(Color.black.opacity(0.85))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(Theme.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(ar.colourProbeBusy)

                Button {
                    continuous.toggle()
                    if continuous { ar.colourProbeOnce() }
                } label: {
                    Text(continuous ? "CONTINUOUS ON" : "CONTINUOUS OFF")
                        .font(.system(size: 11, weight: .heavy))
                        .tracking(0.5)
                        .foregroundColor(continuous ? Color.black.opacity(0.85) : Theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .background(continuous ? Theme.warn : Color.white.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            slider(
                title: "CHROMATIC TOLERANCE",
                value: String(format: "%.0f ΔE", game.colourChromaTolerance),
                binding: $game.colourChromaTolerance,
                range: 4...40,
                step: 1
            )

            slider(
                title: "NEUTRAL TOLERANCE (L)",
                value: String(format: "%.0f L", game.colourNeutralTolerance),
                binding: $game.colourNeutralTolerance,
                range: 2...30,
                step: 1
            )

            slider(
                title: "TORSO WIDTH",
                value: String(format: "%.2f m", game.torsoRealWidth),
                binding: $game.torsoRealWidth,
                range: 0.25...0.65,
                step: 0.01
            )

            Toggle(isOn: $game.requirePerson) {
                Text("Require a person (Vision gate)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text.opacity(0.9))
            }
            .toggleStyle(.switch)
            .tint(Theme.accent)

            Divider().background(Theme.stroke)

            HStack(spacing: 8) {
                TextField("true m", text: $trueText)
                    .textFieldStyle(.plain)
                    .keyboardType(.decimalPad)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(maxWidth: 96)

                Button {
                    logRange()
                } label: {
                    Text("LOG")
                        .font(.system(size: 11, weight: .heavy))
                        .tracking(0.8)
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.white.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Theme.stroke, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(ar.colourProbe == nil)
                .opacity(ar.colourProbe == nil ? 0.5 : 1)

                Text("log the measured distance against the estimate")
                    .font(.system(size: 9))
                    .foregroundColor(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !logged.isEmpty {
                Text(logged)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundColor(Theme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: 360, alignment: .topLeading)
        .background(Color.black.opacity(0.62))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
    }

    private func slider(
        title: String,
        value: String,
        binding: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 9, weight: .heavy))
                    .tracking(0.8)
                    .foregroundColor(Theme.dim)
                Spacer(minLength: 4)
                Text(value)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.accent)
            }
            Slider(value: binding, in: range, step: step)
                .tint(Theme.accent)
        }
    }

    // MARK: results

    private func resultsCard(_ probe: ColourProbe?) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("READ")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.6)
                    .foregroundColor(Theme.dim)
                Spacer(minLength: 4)
                if let probe {
                    Text(String(format: "%.0f ms", probe.ms))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(probe.ms < 120 ? Theme.accent : Theme.warn)
                }
            }

            if let probe {
                Text(verdict(probe))
                    .font(.system(size: 15, weight: .heavy, design: .monospaced))
                    .foregroundColor(probe.playerID != nil ? Theme.accent : Theme.warn)
                    .lineLimit(1)

                HStack(spacing: 12) {
                    stat("ROI", String(format: "%.2f", probe.roi))
                    stat("PX", "\(probe.componentWidth)")
                    stat("ΔE", String(format: "%.1f", probe.deltaE))
                    stat("EST", String(format: "%.1f m", probe.distance))
                }

                Text("human check · \(probe.humanCheck)")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(Theme.dim)

                Divider().background(Theme.stroke)

                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(probe.rows) { row in
                            rowView(row)
                        }
                    }
                }
                .frame(maxHeight: 240)
            } else {
                Text(ar.colourProbeNote.isEmpty
                     ? "Tap TEST to run one pass."
                     : ar.colourProbeNote)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 8)
            }
        }
        .padding(14)
        .frame(maxWidth: 340, alignment: .topLeading)
        .background(Color.black.opacity(0.62))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
    }

    private func rowView(_ row: ColourProbe.Row) -> some View {
        HStack(spacing: 8) {
            Group {
                if let mask = row.mask {
                    Image(uiImage: mask)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                } else {
                    Rectangle().fill(Color.white.opacity(0.06))
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(row.candidate ? Theme.accent.opacity(0.7) : Theme.stroke, lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(row.name.uppercased())
                    .font(.system(size: 11, weight: .heavy))
                    .foregroundColor(row.candidate ? Theme.text : Theme.dim)
                    .lineLimit(1)
                Text(String(format: "px=%d comps=%d dE=%.1f w=%d",
                            row.maskPixels, row.components, row.deltaE, row.componentWidth))
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundColor(Theme.dim)
            }

            Spacer(minLength: 2)

            Text(row.aimInside ? "AIM" : "—")
                .font(.system(size: 9, weight: .heavy))
                .foregroundColor(row.aimInside ? Theme.accent : Theme.dim)
        }
        .padding(6)
        .background(Color.white.opacity(row.candidate ? 0.07 : 0.03))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 8, weight: .heavy))
                .tracking(0.8)
                .foregroundColor(Theme.dim)
            Text(value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
        }
    }

    private func verdict(_ probe: ColourProbe) -> String {
        if let id = probe.playerID, !probe.playerName.isEmpty {
            let team = game.roster.first(where: { $0.id == id })?.team
            let side = team == nil ? "" : (team == game.myTeam ? " · TEAM" : " · ENEMY")
            return "\(probe.playerName.uppercased())\(side)"
        }
        switch probe.reason {
        case "unsure": return "UNSURE · NO TAG"
        case "miss": return "MISS"
        case "clash": return "COLOUR CLASH"
        default: return "NO PERSON · NO TAG"
        }
    }

    // MARK: logging

    private func logRange() {
        guard let probe = ar.colourProbe else { return }
        let cleaned = trueText.replacingOccurrences(of: ",", with: ".")
        guard let trueMetres = Double(cleaned) else {
            logged = "true distance needs a number, e.g. 4.2"
            return
        }
        let player = probe.playerName.isEmpty ? "-" : probe.playerName
        let accept = probe.playerID == nil ? (probe.reason == "miss" ? "miss" : probe.reason) : "hit"
        let line = String(
            format: "range true=%.2f est=%.2f px=%d player=%@ roi=%.2f accept=%@",
            trueMetres, probe.distance, probe.componentWidth, player, probe.roi, accept
        )
        Diag.log(line)
        logged = line
    }
}
