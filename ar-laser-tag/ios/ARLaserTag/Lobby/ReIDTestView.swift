import SwiftUI
import UIKit
import Foundation
import Combine

// RE-ID TEST — the bench for the matcher before it is allowed to move a hit.
//
// Live camera behind a crosshair, one TEST button, and everything the decision
// needs in plain sight: the crop the camera cut out, each enrolled player's
// distance, the gap between best and runner-up, the thresholds being used, and
// how long the whole read took. Continuous mode runs the same read at ~2 Hz so
// the operator can walk 3 → 5 → 8 m and watch the numbers move.
//
// No networking: this screen reads local (own + received) photographs only.
struct ReIDTestOverlay: View {
    @EnvironmentObject var game: GameModel
    @ObservedObject var ar: ARController
    @StateObject private var model = ReIDTestModel()
    @State private var started = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.18)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                crosshair
                    .position(x: geo.size.width * 0.5, y: geo.size.height * 0.47)
                    .allowsHitTesting(false)

                VStack(spacing: 14) {
                    topBar
                    Spacer(minLength: 0)
                    HStack(alignment: .bottom, spacing: 14) {
                        controlsCard
                        resultsCard
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
            }
        }
        .statusBarHidden(true)
        .onAppear {
            guard !started else { return }
            started = true
            model.begin(with: ar, game: game)
        }
        .onDisappear {
            model.end()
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
                game.endReIDTest()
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
                Text("RE-ID TEST")
                    .font(.system(size: 26, weight: .black, design: .rounded))
                    .foregroundColor(Theme.text)
                Text("person crop at the crosshair · matched against the enrolled photographs")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                if model.building {
                    ProgressView()
                        .scaleEffect(0.7)
                        .tint(Theme.accent)
                }
                VStack(alignment: .trailing, spacing: 2) {
                    Text("GALLERY")
                        .font(.system(size: 9, weight: .heavy))
                        .tracking(1.6)
                        .foregroundColor(Theme.dim)
                    Text("\(model.enrolledPlayers) players · \(model.enrolledShots) shots")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundColor(model.enrolledPlayers > 0 ? Theme.accent : Theme.warn)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.black.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Theme.stroke, lineWidth: 1)
            )
        }
    }

    // MARK: controls

    private var controlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sliderRow(
                "MAX DISTANCE",
                value: model.maxDistance,
                range: 0.10...1.00,
                step: 0.01,
                format: "%.2f",
                set: { model.maxDistance = $0 }
            )
            sliderRow(
                "MIN GAP (MARGIN)",
                value: model.margin,
                range: 0.00...0.30,
                step: 0.005,
                format: "%.3f",
                set: { model.margin = $0 }
            )

            HStack(spacing: 10) {
                Button {
                    model.runTest()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "viewfinder")
                        Text(model.busy ? "MATCHING…" : "TEST")
                            .font(.system(size: 15, weight: .heavy))
                            .tracking(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(Theme.accent)
                    .foregroundColor(Color.black.opacity(0.85))
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.busy || model.building)
                .opacity(model.busy || model.building ? 0.5 : 1)

                Button {
                    model.setContinuous(!model.continuous)
                } label: {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(model.continuous ? Theme.warn : Theme.dim)
                            .frame(width: 7, height: 7)
                        Text(model.continuous ? "CONTINUOUS ON" : "CONTINUOUS OFF")
                            .font(.system(size: 12, weight: .heavy))
                            .tracking(0.6)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 13)
                    .background(Color.black.opacity(0.55))
                    .foregroundColor(Theme.text)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(Theme.stroke, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }

            Text(model.message)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(model.accepted ? Theme.accent : Theme.dim)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Text(String(format: "%.0f ms · max %.2f · gap %.3f", model.ms, model.maxDistance, model.margin))
                .font(.system(size: 9, weight: .heavy))
                .tracking(1.2)
                .foregroundColor(Theme.dim.opacity(0.85))
        }
        .padding(16)
        .frame(width: 380)
        .background(Color.black.opacity(0.62))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
    }

    private func sliderRow(
        _ title: String,
        value: Double,
        range: ClosedRange<Double>,
        step: Double,
        format: String,
        set: @escaping (Double) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 10, weight: .heavy))
                    .tracking(1.6)
                    .foregroundColor(Theme.dim)
                Spacer()
                Text(String(format: format, value))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundColor(Theme.text)
            }
            Slider(value: Binding(get: { value }, set: set), in: range, step: step)
                .tint(Theme.accent)
        }
    }

    // MARK: results

    private var resultsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 18) {
                metricBlock("BEST", model.bestName,
                            model.bestName == "—" ? "—" : String(format: "d=%.3f", model.bestDistance))
                metricBlock("SECOND", model.secondName,
                            model.secondName == "—" ? "—" : String(format: "d=%.3f", model.secondDistance))
                metricBlock("GAP", model.secondName == "—" ? "—" : String(format: "%.3f", model.gap),
                            "accept ≥ \(String(format: "%.3f", model.margin))")
                Spacer(minLength: 0)
                verdictChip
            }

            HStack(alignment: .top, spacing: 12) {
                cropThumb
                rowsTable
            }
        }
        .padding(16)
        .frame(maxWidth: 640)
        .background(Color.black.opacity(0.62))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
    }

    private func metricBlock(_ title: String, _ value: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9, weight: .heavy))
                .tracking(1.6)
                .foregroundColor(Theme.dim)
            Text(value)
                .font(.system(size: 15, weight: .heavy))
                .foregroundColor(Theme.text)
                .lineLimit(1)
            Text(detail)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundColor(Theme.dim)
        }
    }

    private var verdictChip: some View {
        let on = model.accepted
        return Text(on ? "ACCEPT" : "REJECT")
            .font(.system(size: 12, weight: .heavy))
            .tracking(1)
            .foregroundColor(on ? Color.black.opacity(0.85) : Theme.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(on ? Theme.accent : Color.white.opacity(0.08))
            .clipShape(Capsule())
    }

    @ViewBuilder
    private var cropThumb: some View {
        VStack(spacing: 4) {
            if let crop = model.crop {
                Image(uiImage: crop)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 96, height: 128)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(Theme.stroke, lineWidth: 1)
                    )
            } else {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .frame(width: 96, height: 128)
                    .overlay(
                        Image(systemName: "person.fill.questionmark")
                            .font(.system(size: 24))
                            .foregroundColor(Theme.dim)
                    )
            }
            Text("CROP")
                .font(.system(size: 8, weight: .heavy))
                .tracking(1.4)
                .foregroundColor(Theme.dim)
        }
    }

    @ViewBuilder
    private var rowsTable: some View {
        if model.rows.isEmpty {
            Text(model.busy || model.building ? "working…" : "no readings yet")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
        } else {
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(model.rows) { row in
                        HStack(spacing: 8) {
                            Text(row.name)
                                .font(.system(size: 12, weight: .heavy))
                                .foregroundColor(row.isBest ? Theme.accent : Theme.text)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(String(format: "%.3f", row.distance))
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundColor(row.isBest ? Theme.accent : Theme.dim)
                            if row.isBest {
                                Text("BEST")
                                    .font(.system(size: 8, weight: .heavy))
                                    .tracking(1)
                                    .foregroundColor(Color.black.opacity(0.8))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(Theme.accent)
                                    .clipShape(Capsule())
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(row.isBest ? Theme.accent.opacity(0.12) : Color.white.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: 146)
        }
    }
}

// MARK: - model

// Owns one live read: grab the frame on the main thread, do Vision on its own
// queue, publish the result. Continuous mode ticks at 2 Hz and skips a tick
// while the previous one is still running.
final class ReIDTestModel: ObservableObject {
    struct Row: Identifiable {
        let id: String
        let name: String
        let distance: Float
        let isBest: Bool
    }

    @Published var maxDistance: Double = 0.45
    @Published var margin: Double = 0.04
    @Published var rows: [Row] = []
    @Published var crop: UIImage?
    @Published var bestName = "—"
    @Published var secondName = "—"
    @Published var bestDistance: Float = 0
    @Published var secondDistance: Float = 0
    @Published var gap: Float = 0
    @Published var accepted = false
    @Published var ms: Double = 0
    @Published var message = "TAP TEST TO READ THE CROSSHAIR"
    @Published var busy = false
    @Published var building = false
    @Published var continuous = false
    @Published var enrolledPlayers = 0
    @Published var enrolledShots = 0

    private weak var ar: ARController?
    private weak var game: GameModel?
    private let queue = DispatchQueue(label: "arlasertag.reid.test", qos: .userInitiated)
    private var timer: Timer?

    func begin(with ar: ARController, game: GameModel) {
        self.ar = ar
        self.game = game
        refreshGallery()
    }

    func end() {
        continuous = false
        timer?.invalidate()
        timer = nil
    }

    // Load or build the gallery for everyone currently in the lobby plus self.
    func refreshGallery() {
        guard let game else { return }
        var ids = game.roster.map { $0.id }
        if !ids.contains(game.myID) { ids.append(game.myID) }

        building = true
        message = "BUILDING GALLERY…"
        let started = CACurrentMediaTime()

        ReIDGallery.shared.ensureBuilt(ids: ids) { [weak self] in
            guard let self else { return }
            self.building = false
            let snap = ReIDGallery.shared.snapshot()
            self.enrolledPlayers = snap.count
            self.enrolledShots = snap.values.reduce(0) {
                $0 + $1.bodies.count + ($1.face == nil ? 0 : 1)
            }
            let elapsed = (CACurrentMediaTime() - started) * 1000
            if snap.isEmpty {
                self.message = "GALLERY EMPTY — ENROL A PLAYER FIRST"
            } else {
                self.message = String(format: "GALLERY READY · %d PLAYERS · %.0f ms", snap.count, elapsed)
            }
            Diag.log("reid gallery players=\(snap.count) shots=\(self.enrolledShots) ms=\(Int(elapsed))")
        }
    }

    func setContinuous(_ on: Bool) {
        continuous = on
        timer?.invalidate()
        timer = nil
        guard on else { return }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.continuous else { return }
            self.runTest()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func runTest() {
        guard !busy, !building else { return }
        guard let ar, let frame = ar.currentFrame() else {
            message = "NO AR FRAME"
            Diag.log("reid test frame=none")
            return
        }
        let enrolled = Array(ReIDGallery.shared.snapshot().values)
        guard !enrolled.isEmpty else {
            message = "GALLERY EMPTY — ENROL A PLAYER FIRST"
            return
        }

        let pixelBuffer = frame.capturedImage
        let orientation = PersonReID.visionOrientation(for: ar.interfaceOrientation())
        let maxD = Float(maxDistance)
        let marginF = Float(margin)
        let started = CACurrentMediaTime()

        busy = true
        message = "MATCHING…"

        queue.async { [weak self] in
            let crop = PersonReID.personCrop(pixelBuffer: pixelBuffer, orientation: orientation)
            guard let crop else {
                let elapsed = (CACurrentMediaTime() - started) * 1000
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.busy = false
                    self.crop = nil
                    self.rows = []
                    self.accepted = false
                    self.ms = elapsed
                    self.message = "NO PERSON AT CROSSHAIR"
                    Diag.log("reid test crop=none ms=\(Int(elapsed))")
                }
                return
            }

            let result = PersonReID.match(
                crop: crop,
                enrolled: enrolled,
                maxDistance: maxD,
                margin: marginF
            )
            let thumb = UIImage(cgImage: crop)
            let elapsed = (CACurrentMediaTime() - started) * 1000
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.ms = elapsed
                self.crop = thumb
                guard let result else {
                    self.rows = []
                    self.accepted = false
                    self.message = "EMBEDDING FAILED"
                    Diag.log("reid test embed=none ms=\(Int(elapsed))")
                    return
                }
                self.apply(result)
            }
        }
    }

    private func apply(_ result: PersonReID.Match) {
        rows = result.rows.map { row in
            Row(
                id: row.id,
                name: name(for: row.id).uppercased(),
                distance: row.distance,
                isBest: row.id == result.bestID
            )
        }
        bestName = result.bestID.map { name(for: $0).uppercased() } ?? "—"
        secondName = result.secondID.map { name(for: $0).uppercased() } ?? "—"
        bestDistance = result.bestDistance
        secondDistance = result.secondDistance
        gap = result.gap
        accepted = result.accepted
        message = result.accepted
            ? "ACCEPT · \(bestName) · \(String(format: "%.3f", result.bestDistance))"
            : "REJECT · no confident match"

        let marginText = result.secondID == nil
            ? "inf"
            : String(format: "%.3f", result.gap)
        Diag.log(String(
            format: "reid test best=%@ d=%.3f second=%@ d=%.3f margin=%@ accept=%@ ms=%d",
            bestName,
            result.bestDistance,
            secondName,
            result.secondID == nil ? 0 : result.secondDistance,
            marginText,
            result.accepted ? "true" : "false",
            Int(ms)
        ))
    }

    private func name(for id: String) -> String {
        guard let game else { return id }
        if id == game.myID {
            return game.myName.isEmpty ? "you" : game.myName
        }
        return game.roster.first(where: { $0.id == id })?.name ?? id
    }
}
