import SwiftUI
import UIKit
import Foundation

// COLOUR SETUP — the sampling bench, Phase F.
//
// The live camera is behind this screen. Point the crosshair at a teammate's
// chest and tap THAT'S NAME: the app isolates the person instance, takes the
// torso band, runs Lab k-means and stores the result on this iPad. Nothing is
// sent over the network — every device samples the shirts it can see itself.
//
// Front and back are separate because the back of a hoodie is often a
// different colour and the shot camera can see either one.
struct ColourSetupOverlay: View {
    @EnvironmentObject var game: GameModel
    @ObservedObject var ar: ARController

    @State private var busy = false
    @State private var note = "Aim at a player's chest and tap their name."
    @State private var noteOK = true

    private var others: [RosterEntry] {
        game.roster.filter { $0.id != game.myID }
    }

    private var nameMap: [String: String] {
        var map: [String: String] = [:]
        for entry in game.roster {
            map[entry.id] = entry.name
        }
        return map
    }

    var body: some View {
        // Re-read the store whenever a sample lands.
        let _ = game.colourRevision
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.16)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                crosshair
                    .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
                    .allowsHitTesting(false)

                VStack(spacing: 12) {
                    topBar
                    Spacer(minLength: 0)
                    HStack(alignment: .bottom, spacing: 14) {
                        playersCard
                        statusCard
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
            }
        }
        .statusBarHidden(true)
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
                game.endColourSetup()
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
                Text("COLOUR SETUP")
                    .font(.system(size: 26, weight: .black, design: .rounded))
                    .foregroundColor(Theme.text)
                Text("samples stay on this iPad · front and back separately")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                if busy {
                    ProgressView()
                        .scaleEffect(0.7)
                        .tint(Theme.accent)
                }
                VStack(alignment: .trailing, spacing: 2) {
                    Text("SAMPLED")
                        .font(.system(size: 9, weight: .heavy))
                        .tracking(1.6)
                        .foregroundColor(Theme.dim)
                    Text("\(sampledCount) of \(others.count) players")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundColor(sampledCount > 0 ? Theme.accent : Theme.warn)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.black.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var sampledCount: Int {
        others.filter { ColourProfileStore.shared.profile(for: $0.id)?.isEmpty == false }.count
    }

    // MARK: players card

    private var playersCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("OPPONENTS")
                .font(.system(size: 11, weight: .bold))
                .tracking(1.6)
                .foregroundColor(Theme.dim)

            if others.isEmpty {
                Text("Nobody else is in the squad yet. Join or host a game first.")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 10)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(others) { entry in
                            playerRow(entry)
                        }
                    }
                }
                .frame(maxHeight: 260)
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

    private func playerRow(_ entry: RosterEntry) -> some View {
        let profile = ColourProfileStore.shared.profile(for: entry.id)
        let clusters = profile?.clusters ?? []
        let samples = profile?.samples ?? 0

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(entry.name.uppercased())
                    .font(.system(size: 13, weight: .heavy))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                Text("· \(Theme.teamName(entry.team))")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundColor(Theme.teamColor(entry.team))
                Spacer(minLength: 2)
                if samples > 0 {
                    Text("\(samples) sample\(samples == 1 ? "" : "s")")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(Theme.dim)
                    Button {
                        ColourProfileStore.shared.clearProfile(for: entry.id)
                        game.bumpColourRevision()
                        Diag.log("colour clear player=\(entry.name)")
                        note = "\(entry.name.uppercased()) CLEARED"
                        noteOK = true
                    } label: {
                        Image(systemName: "xmark.circle")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.dim)
                    }
                    .buttonStyle(.plain)
                }
            }

            if !clusters.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(clusters.prefix(5).enumerated()), id: \.offset) { item in
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color(hex: item.element.hex) ?? Color.white.opacity(0.2))
                            .frame(width: 16, height: 16)
                            .overlay(
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .stroke(Theme.stroke, lineWidth: 0.5)
                            )
                    }
                }
            }

            HStack(spacing: 8) {
                actionButton(entry, side: .front)
                actionButton(entry, side: .back)
            }
        }
        .padding(9)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func actionButton(_ entry: RosterEntry, side: ColourSide) -> some View {
        let has = hasSide(entry.id, side: side)
        return Button {
            capture(entry, side: side)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: has ? "checkmark.seal.fill" : "camera.viewfinder")
                    .font(.system(size: 10, weight: .bold))
                Text(side == .front
                     ? "THAT'S \(entry.name.uppercased())"
                     : "THAT'S \(entry.name.uppercased()) · BACK")
                    .font(.system(size: 9, weight: .heavy))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .foregroundColor(has ? Theme.accent : Color.black.opacity(0.85))
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(has ? Color.white.opacity(0.07) : Theme.accent)
            .clipShape(Capsule())
            .overlay(
                Capsule().stroke(has ? Theme.stroke : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .opacity(busy ? 0.55 : 1)
    }

    private func hasSide(_ id: String, side: ColourSide) -> Bool {
        guard let profile = ColourProfileStore.shared.profile(for: id) else { return false }
        return !(side == .front ? profile.front : profile.back).isEmpty
    }

    // MARK: status card

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("READING")
                .font(.system(size: 11, weight: .bold))
                .tracking(1.6)
                .foregroundColor(Theme.dim)

            Text(note)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(noteOK ? Theme.text.opacity(0.9) : Theme.warn)
                .fixedSize(horizontal: false, vertical: true)

            if !similarPairs.isEmpty {
                ForEach(Array(similarPairs.enumerated()), id: \.offset) { item in
                    warning("COLOURS TOO SIMILAR · \(item.element.0.uppercased()), \(item.element.1.uppercased())")
                }
            }

            ForEach(backgroundClashes, id: \.self) { name in
                warning("\(name.uppercased()) COLOUR CLASHES WITH BACKGROUND")
            }

            Divider().background(Theme.stroke)

            Button {
                backgroundSample()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "rectangle.dashed")
                        .font(.system(size: 11, weight: .bold))
                    Text("BACKGROUND SAMPLE — AIM AT THE WALL")
                        .font(.system(size: 10, weight: .heavy))
                        .tracking(0.4)
                }
                .foregroundColor(Theme.text)
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity)
                .background(Color.white.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(Theme.stroke, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(busy)

            Text("Stand 1–3 m away, chest in the crosshair, one tap per side. Re-run setup when the light or the clothes change.")
                .font(.system(size: 10))
                .foregroundColor(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button {
                    ColourProfileStore.shared.clearAll()
                    game.bumpColourRevision()
                    Diag.log("colour clear all")
                    note = "ALL COLOUR PROFILES AND NEGATIVES CLEARED"
                    noteOK = true
                } label: {
                    Text("CLEAR ALL")
                        .font(.system(size: 10, weight: .heavy))
                        .tracking(0.6)
                        .foregroundColor(Theme.dim)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.05))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)

                Button {
                    game.endColourSetup()
                } label: {
                    Text("DONE")
                        .font(.system(size: 12, weight: .heavy))
                        .tracking(0.8)
                        .foregroundColor(Color.black.opacity(0.85))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Theme.accent)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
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

    private func warning(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundColor(Theme.warn)
            Text(text)
                .font(.system(size: 10, weight: .heavy))
                .foregroundColor(Theme.warn)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: store checks

    private var similarPairs: [(String, String)] {
        ColourProfileStore.shared.similarPairs(names: nameMap)
    }

    private var backgroundClashes: [String] {
        ColourProfileStore.shared.backgroundClashes(names: nameMap)
    }

    // MARK: actions

    private func capture(_ entry: RosterEntry, side: ColourSide) {
        guard !busy else { return }
        busy = true
        note = "SAMPLING \(entry.name.uppercased()) \(side.label)…"
        noteOK = true

        ar.captureColourSample(targetID: entry.id, side: side) { result in
            busy = false
            switch result {
            case .success(let clusters):
                let samples = ColourProfileStore.shared.addSample(clusters, side: side, for: entry.id)
                game.bumpColourRevision()
                Diag.log("colour sample \(entry.name) side=\(side.rawValue) clusters=\(clusters.count)")
                note = "\(entry.name.uppercased()) \(side.label) · \(clusters.count) cluster\(clusters.count == 1 ? "" : "s") · \(samples) sample\(samples == 1 ? "" : "s")"
                noteOK = true
            case .failure(let why):
                Diag.log("colour sample \(entry.name) side=\(side.rawValue) failed=\(why.message)")
                note = "\(entry.name.uppercased()) \(side.label) · \(why.message)"
                noteOK = false
            }
        }
    }

    private func backgroundSample() {
        guard !busy else { return }
        busy = true
        note = "SAMPLING BACKGROUND…"
        noteOK = true

        ar.captureBackgroundSample { result in
            busy = false
            switch result {
            case .success(let cluster):
                ColourProfileStore.shared.addNegative(cluster)
                game.bumpColourRevision()
                Diag.log(String(
                    format: "colour background clusters=1 hex=%@ weight=%.2f",
                    cluster.hex, cluster.weight
                ))
                note = "BACKGROUND \(cluster.hex) STORED AS NEGATIVE"
                noteOK = true
            case .failure(let why):
                note = why.message
                noteOK = false
            }
        }
    }
}
