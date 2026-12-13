import SwiftUI
import UIKit
import Foundation
import Combine

// RE-ID TEST — the bench that measures the matcher before it is allowed to
// move a hit.
//
// Live camera behind a crosshair. One TEST runs the exact Phase E read the
// shot path runs: ROI search, instance isolation, gates, torso and clothing,
// calibrated match. THIS IS NAME records the components as a genuine sample
// and NOT A PLAYER records the strongest false match as an impostor. COMPUTE
// THRESHOLDS places the cut midway between p95(genuine) and p5(impostor); a
// bucket whose ranges overlap stays NOT SEPARABLE and the lock refuses there.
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
                    .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
                    .allowsHitTesting(false)

                VStack(spacing: 12) {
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
                Text("calibration bench · the same read the shot path runs")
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
                    Text("\(model.enrolledPlayers) players · \(model.enrolledSamples) samples")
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
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("TRUE RANGE (M)")
                        .font(.system(size: 9, weight: .heavy))
                        .tracking(1.6)
                        .foregroundColor(Theme.dim)
                    TextField("5.0", value: $model.trueRange, format: .number.precision(.fractionLength(1)))
                        .keyboardType(.decimalPad)
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .frame(width: 84)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("MIN PERSON PX")
                        .font(.system(size: 9, weight: .heavy))
                        .tracking(1.6)
                        .foregroundColor(Theme.dim)
                    HStack(spacing: 8) {
                        Slider(value: $model.minPixels, in: 40...180, step: 5)
                            .tint(Theme.accent)
                            .frame(width: 140)
                        Text(String(format: "%.0f", model.minPixels))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(Theme.text)
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    model.runTest()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "viewfinder")
                        Text(model.busy ? "READING…" : "TEST")
                            .font(.system(size: 15, weight: .heavy))
                            .tracking(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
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
                    .padding(.vertical, 12)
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

            Text(String(format: "%.0f ms · bucket %@ · margin %.2f",
                        model.ms,
                        model.bucketLabel,
                        model.calibration.marginValue))
                .font(.system(size: 9, weight: .heavy))
                .tracking(1.2)
                .foregroundColor(Theme.dim.opacity(0.85))

            Divider().overlay(Theme.stroke)

            HStack(spacing: 10) {
                Menu {
                    ForEach(game.roster) { entry in
                        Button("THIS IS \(entry.name.uppercased())") {
                            model.markGenuine(id: entry.id)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal")
                        Text("THIS IS …")
                            .font(.system(size: 12, weight: .heavy))
                            .tracking(0.5)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(Theme.accent.opacity(0.18))
                    .foregroundColor(Theme.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(Theme.accent.opacity(0.35), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(model.busy || game.roster.isEmpty)

                Button {
                    model.markImpostor()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "xmark.seal")
                        Text("NOT A PLAYER")
                            .font(.system(size: 12, weight: .heavy))
                            .tracking(0.5)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(Theme.danger.opacity(0.16))
                    .foregroundColor(Theme.danger)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(Theme.danger.opacity(0.35), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(model.busy)
            }

            HStack(spacing: 10) {
                Button {
                    model.compute()
                } label: {
                    Text("COMPUTE THRESHOLDS")
                        .font(.system(size: 11, weight: .heavy))
                        .tracking(0.8)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .background(Color.white.opacity(0.08))
                        .foregroundColor(Theme.text)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(Theme.stroke, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)

                Button {
                    model.reset()
                } label: {
                    Text("RESET")
                        .font(.system(size: 11, weight: .heavy))
                        .tracking(0.8)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.55))
                        .foregroundColor(Theme.warn)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(Theme.stroke, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }

            bucketTable
        }
        .padding(16)
        .frame(width: 420)
        .background(Color.black.opacity(0.62))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
    }

    private var bucketTable: some View {
        VStack(spacing: 5) {
            ForEach(ReIDBucket.allCases, id: \.rawValue) { bucket in
                let entry = model.calibration.bucket(bucket)
                HStack(spacing: 8) {
                    Text(bucket.label)
                        .font(.system(size: 11, weight: .heavy, design: .monospaced))
                        .foregroundColor(Theme.text)
                        .frame(width: 62, alignment: .leading)
                    Text("g \(entry?.genuine.count ?? 0) · i \(entry?.impostor.count ?? 0)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.dim)
                    Spacer(minLength: 4)
                    Text(model.thresholdText(bucket))
                        .font(.system(size: 10, weight: .heavy, design: .monospaced))
                        .foregroundColor(model.thresholdColor(bucket))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
    }

    // MARK: results

    private var resultsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                metricBlock("RESULT", model.reason.uppercased(),
                            "px \(String(format: "%.0f", model.pixelHeight)) · \(model.bucketLabel)")
                metricBlock("BEST", model.bestName,
                            model.bestName == "—" ? "—" : String(format: "norm %.3f", model.bestNorm))
                metricBlock("RANGE", model.estimatedRange > 0 ? String(format: "~%.1f m", model.estimatedRange) : "—",
                            String(format: "true %.1f m", model.trueRange))
                Spacer(minLength: 0)
                verdictChip
            }

            HStack(alignment: .top, spacing: 12) {
                cropThumb
                rowsTable
            }
        }
        .padding(16)
        .frame(maxWidth: 660)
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
            Text("ISOLATED")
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
                            Text(String(format: "w %.2f  t %.2f  c %.2f",
                                        row.whole, row.torso, row.colour))
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.dim)
                            Text(String(format: "n %.2f", row.norm))
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(row.isBest ? Theme.accent : Theme.text)
                            Text(row.passes ? "PASS" : "FAIL")
                                .font(.system(size: 8, weight: .heavy))
                                .tracking(0.8)
                                .foregroundColor(row.passes ? Color.black.opacity(0.8) : Theme.dim)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(row.passes ? Theme.accent : Color.white.opacity(0.08))
                                .clipShape(Capsule())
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
            .frame(maxHeight: 150)
        }
    }
}

// MARK: - model

// Owns one live read and the persisted calibration. Vision runs off the main
// thread; marking a sample only records what that read measured, so a bucket
// is built from real readings rather than guesses.
final class ReIDTestModel: ObservableObject {
    struct Row: Identifiable {
        let id: String
        let name: String
        let whole: Float
        let torso: Float
        let colour: Float
        let norm: Float
        let passes: Bool
        let isBest: Bool
    }

    @Published var trueRange: Double = 5
    @Published var minPixels: Double = Double(PersonReID.minPersonPixels) {
        didSet { PersonReID.minPersonPixels = CGFloat(minPixels) }
    }
    @Published var rows: [Row] = []
    @Published var crop: UIImage?
    @Published var bestName = "—"
    @Published var bestNorm: Float = 0
    @Published var estimatedRange: Float = 0
    @Published var pixelHeight: CGFloat = 0
    @Published var bucketLabel = "—"
    @Published var reason = "—"
    @Published var accepted = false
    @Published var ms: Double = 0
    @Published var message = "TAP TEST TO READ THE CROSSHAIR"
    @Published var busy = false
    @Published var building = false
    @Published var continuous = false
    @Published var enrolledPlayers = 0
    @Published var enrolledSamples = 0
    @Published var calibration = ReIDCalibrationStore.shared.current

    private weak var ar: ARController?
    private weak var game: GameModel?
    private let queue = DispatchQueue(label: "arlasertag.reid.test", qos: .userInitiated)
    private let store = ReIDCalibrationStore.shared
    private var timer: Timer?
    private var lastReading: PersonReID.Reading?

    func begin(with ar: ARController, game: GameModel) {
        self.ar = ar
        self.game = game
        minPixels = Double(PersonReID.minPersonPixels)
        calibration = store.current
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
            self.enrolledSamples = snap.values.reduce(0) { $0 + $1.samples.count }
            let elapsed = (CACurrentMediaTime() - started) * 1000
            if snap.isEmpty {
                self.message = "GALLERY EMPTY — ENROL A PLAYER FIRST"
            } else {
                self.message = String(format: "GALLERY READY · %d PLAYERS · %.0f ms", snap.count, elapsed)
            }
            Diag.log("reid gallery players=\(snap.count) samples=\(self.enrolledSamples) ms=\(Int(elapsed))")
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
        guard let ar, let game, let frame = ar.currentFrame() else {
            message = "NO AR FRAME"
            Diag.log("reid test frame=none")
            return
        }
        let enrolled = ReIDGallery.shared.snapshot()
            .filter { $0.key != game.myID }
            .map { $0.value }
        guard !enrolled.isEmpty else {
            message = "GALLERY EMPTY — ENROL A PLAYER FIRST"
            return
        }

        let buffer = frame.capturedImage
        let orientation = PersonReID.visionOrientation(for: ar.interfaceOrientation())
        let aim = ar.aimPixel(frame: frame, aimed: game.aiming)
        let fy = frame.camera.intrinsics[1][1]
        let calibration = store.current
        let minPx = CGFloat(minPixels)
        let started = CACurrentMediaTime()

        busy = true
        message = "READING…"

        queue.async { [weak self] in
            guard let self else { return }
            guard let upright = PersonReID.uprightImage(buffer, orientation: orientation) else {
                let elapsed = (CACurrentMediaTime() - started) * 1000
                DispatchQueue.main.async {
                    self.finish(nil, elapsed: elapsed)
                }
                return
            }

            let reading = PersonReID.read(
                upright: upright,
                aim: aim,
                enrolled: enrolled,
                calibration: calibration,
                minPixels: minPx,
                fy: fy
            )
            let elapsed = (CACurrentMediaTime() - started) * 1000
            DispatchQueue.main.async {
                self.finish(reading, elapsed: elapsed, calibration: calibration)
            }
        }
    }

    private func finish(
        _ reading: PersonReID.Reading?,
        elapsed: Double,
        calibration: ReIDCalibration? = nil
    ) {
        busy = false
        ms = elapsed
        guard let reading else {
            crop = nil
            rows = []
            accepted = false
            reason = "pose"
            pixelHeight = 0
            bucketLabel = "—"
            bestName = "—"
            bestNorm = 0
            estimatedRange = 0
            lastReading = nil
            message = "UPRIGHT FAILED"
            Diag.log("reid test upright=none ms=\(Int(elapsed))")
            return
        }

        lastReading = reading
        crop = reading.isolated.map { UIImage(cgImage: $0) }
        pixelHeight = reading.pixelHeight
        bucketLabel = reading.bucket.label
        reason = reading.reason
        accepted = reading.accepted
        bestNorm = reading.best?.norm ?? 0
        bestName = reading.best.map { name(for: $0.id).uppercased() } ?? "—"
        var est: Float = 0
        if let best = reading.best,
           let height = game?.bodyProfile(for: best.id).height {
            est = PersonReID.metres(reading: reading, enrolledHeight: height)
        }
        estimatedRange = est
        if let calibration { self.calibration = calibration }

        rows = reading.rows.map { row in
            Row(
                id: row.id,
                name: name(for: row.id).uppercased(),
                whole: row.whole,
                torso: row.torso,
                colour: row.colour,
                norm: row.norm,
                passes: row.passes,
                isBest: row.id == reading.best?.id
            )
        }

        message = "\(reading.reason.uppercased()) · \(reading.bucket.label) · px \(String(format: "%.0f", reading.pixelHeight))"
        let passText = reading.best?.passes == true ? "true" : "false"
        Diag.log(String(
            format: "range true=%.1f est=%.1f px=%.0f best=%@ pass=%@ margin=%.3f",
            trueRange,
            est,
            reading.pixelHeight,
            bestName,
            passText,
            reading.margin
        ))
        Diag.log(String(
            format: "reid test reason=%@ bucket=%@ px=%.0f ms=%d",
            reading.reason,
            reading.bucket.rawValue,
            reading.pixelHeight,
            Int(elapsed)
        ))
    }

    // MARK: calibration

    // Record the components this read measured for the chosen player. The
    // bucket follows the processed ROI height, which is the same number the
    // live match uses to pick a threshold set.
    func markGenuine(id: String) {
        guard let reading = lastReading else {
            message = "RUN A TEST FIRST"
            return
        }
        guard let row = reading.rows.first(where: { $0.id == id }) else {
            message = "NO READING FOR \(name(for: id).uppercased())"
            return
        }
        let played = game?.roster.contains(where: { $0.id == id }) ?? false
        guard played else {
            message = "PLAYER NOT IN ROSTER"
            return
        }
        let sample = CalibrationSample(
            whole: row.whole,
            torso: row.torso,
            colour: row.colour,
            px: Float(reading.pixelHeight),
            lighting: "live",
            at: Date().timeIntervalSince1970
        )
        store.update { $0.add(genuine: true, bucket: reading.bucket, sample: sample) }
        calibration = store.current
        let entry = calibration.bucket(reading.bucket)
        Diag.log("calib bucket=\(reading.bucket.rawValue) genuine=\(entry?.genuine.count ?? 0) impostor=\(entry?.impostor.count ?? 0) gap=\(String(format: "%.3f", entry?.gap ?? 0))")
        message = "GENUINE \(name(for: id).uppercased()) · \(reading.bucket.label)"
    }

    // The strongest false match is the sample an impostor would accept on:
    // the lowest-norm row in this read. Anything else would flatter the cut.
    func markImpostor() {
        guard let reading = lastReading, let best = reading.best else {
            message = "RUN A TEST WITH A CANDIDATE FIRST"
            return
        }
        let sample = CalibrationSample(
            whole: best.whole,
            torso: best.torso,
            colour: best.colour,
            px: Float(reading.pixelHeight),
            lighting: "live",
            at: Date().timeIntervalSince1970
        )
        store.update { $0.add(genuine: false, bucket: reading.bucket, sample: sample) }
        calibration = store.current
        let entry = calibration.bucket(reading.bucket)
        Diag.log("calib bucket=\(reading.bucket.rawValue) genuine=\(entry?.genuine.count ?? 0) impostor=\(entry?.impostor.count ?? 0) gap=\(String(format: "%.3f", entry?.gap ?? 0))")
        message = "IMPOSTOR RECORDED · \(reading.bucket.label)"
    }

    func compute() {
        store.update { calibration in
            calibration.recompute()
        }
        calibration = store.current
        for bucket in ReIDBucket.allCases {
            let entry = calibration.bucket(bucket)
            Diag.log("calib bucket=\(bucket.rawValue) genuine=\(entry?.genuine.count ?? 0) impostor=\(entry?.impostor.count ?? 0) gap=\(String(format: "%.3f", entry?.gap ?? 0))")
        }
        let usable = ReIDBucket.allCases.filter { calibration.thresholds(for: $0) != nil }
        message = usable.isEmpty
            ? "NOT SEPARABLE — NEED 8+8 PER BUCKET WITH SEPARATED RANGES"
            : "THRESHOLDS SET · \(usable.map { $0.label }.joined(separator: " "))"
    }

    func reset() {
        store.replace(ReIDCalibration())
        calibration = store.current
        message = "CALIBRATION RESET"
        Diag.log("calib reset")
    }

    func thresholdText(_ bucket: ReIDBucket) -> String {
        guard let entry = calibration.bucket(bucket) else { return "NEED 8+8" }
        if let thresholds = entry.thresholds {
            return String(format: "w %.2f t %.2f c %.2f", thresholds.whole, thresholds.torso, thresholds.colour)
        }
        if entry.genuine.count < 8 || entry.impostor.count < 8 {
            return "NEED 8+8"
        }
        return "NOT SEPARABLE"
    }

    func thresholdColor(_ bucket: ReIDBucket) -> Color {
        guard let entry = calibration.bucket(bucket) else { return Theme.dim }
        if entry.thresholds != nil { return Theme.accent }
        if entry.genuine.count >= 8, entry.impostor.count >= 8 { return Theme.danger }
        return Theme.dim
    }

    private func name(for id: String) -> String {
        guard let game else { return id }
        if id == game.myID {
            return game.myName.isEmpty ? "you" : game.myName
        }
        return game.roster.first(where: { $0.id == id })?.name ?? id
    }
}
