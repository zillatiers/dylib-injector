import SwiftUI
import Foundation

// Camera-visible scan screen. The AR view sits behind this whole stack, so the
// live feed is never covered — only a thin scrim at the edges, a body-shape
// guide in the middle, and the controls. The player can see exactly what the
// scanner sees and stand inside the outline.
struct BodyScanOverlay: View {
    @EnvironmentObject var game: GameModel
    @ObservedObject var ar: ARController
    let target: ScanTarget
    @StateObject private var scanner = BodyScanController()
    @State private var started = false
    @State private var saved = false

    private var isSelf: Bool { target.id == game.myID }

    private var guideColor: Color {
        switch scanner.stage {
        case .idle, .countdown:
            return Color.white.opacity(0.55)
        case .front, .turn, .back:
            return scanner.targetLocked || isSelf ? Theme.accent : Theme.warn
        case .analyzing:
            return Theme.accent.opacity(0.8)
        case .result:
            return scanner.sample != nil ? Theme.accent : Theme.warn
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                scrim

                BodySilhouetteGuide(color: guideColor)
                    .frame(
                        width: min(geo.size.width * 0.40, 330),
                        height: min(geo.size.height * 0.64, 620)
                    )
                    .position(x: geo.size.width / 2, y: geo.size.height * 0.50)
                    .allowsHitTesting(false)

                VStack(spacing: 16) {
                    topBar
                    Spacer(minLength: 0)
                    statusCard
                    controls
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
            }
        }
        .statusBarHidden(true)
        .onAppear {
            guard !started else { return }
            started = true
            scanner.begin(with: ar, game: game, target: target)
        }
        .onDisappear {
            scanner.cancel()
        }
    }

    // MARK: chrome

    private var scrim: some View {
        ZStack {
            LinearGradient(
                colors: [Color.black.opacity(0.62), Color.black.opacity(0.05), Color.black.opacity(0.62)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack {
                Rectangle().fill(Color.black.opacity(0.35)).frame(height: 1)
                Spacer()
                Rectangle().fill(Color.black.opacity(0.35)).frame(height: 1)
            }
            .allowsHitTesting(false)
        }
    }

    private var topBar: some View {
        HStack(alignment: .top, spacing: 14) {
            Button {
                scanner.cancel()
                game.endScan()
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
                Text(isSelf ? "SCANNING YOURSELF" : "SCANNING")
                    .font(.system(size: 11, weight: .heavy))
                    .tracking(2.2)
                    .foregroundColor(Theme.dim)
                Text(target.name.uppercased())
                    .font(.system(size: 28, weight: .black, design: .rounded))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                Text(isSelf ? "front photo, turn, back photo" : "walk around them, keep the whole body in frame")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Theme.dim)
            }

            Spacer(minLength: 0)

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(lockDot)
                        .frame(width: 8, height: 8)
                    Text(lockLabel)
                        .font(.system(size: 11, weight: .heavy))
                        .tracking(1)
                        .foregroundColor(Theme.text)
                }
                Text("\(photoCount)/2 photos")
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

    private var photoCount: Int {
        var n = 0
        if scanner.frontPhoto != nil { n += 1 }
        if scanner.backPhoto != nil { n += 1 }
        return n
    }

    private var lockDot: Color {
        switch scanner.stage {
        case .countdown:
            return Theme.warn
        case .front, .turn, .back:
            return scanner.targetLocked || isSelf ? Theme.accent : Theme.warn
        case .analyzing, .result:
            return scanner.sample != nil ? Theme.accent : Theme.warn
        case .idle:
            return Theme.dim
        }
    }

    private var lockLabel: String {
        switch scanner.stage {
        case .idle: return "READY"
        case .countdown: return "STARTING"
        case .analyzing: return "READING BODY"
        case .result: return scanner.sample != nil ? "CAPTURED" : "NO CAPTURE"
        case .front, .turn, .back:
            if scanner.targetLocked {
                return "LOCKED · \(String(format: "%.1f", scanner.targetDistance)) m"
            }
            return isSelf ? "LIVE VIEW" : "WAITING FOR \(target.name.uppercased())"
        }
    }

    @ViewBuilder
    private var statusCard: some View {
        VStack(spacing: 12) {
            switch scanner.stage {
            case .idle, .countdown, .front, .turn, .back:
                Text(scanner.message.isEmpty ? "Stand inside the outline and hold still." : scanner.message)
                    .font(.system(size: 16, weight: .heavy))
                    .tracking(0.6)
                    .foregroundColor(Theme.text)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)

                progressBar

                Text("The outline is the target zone. Stand with the whole body inside it and the camera takes a real photograph — Vision measures your silhouette and reads the clothing colour from it.")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
                    .multilineTextAlignment(.center)

            case .analyzing:
                Text("ANALYZING BODY")
                    .font(.system(size: 11, weight: .heavy))
                    .tracking(2.4)
                    .foregroundColor(Theme.dim)
                Text("Finding the person, measuring shoulders and hips, reading the clothing colour.")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .multilineTextAlignment(.center)
                progressBar

            case .result:
                if let sample = scanner.sample {
                    Text("CAPTURED")
                        .font(.system(size: 11, weight: .heavy))
                        .tracking(2.4)
                        .foregroundColor(Theme.dim)
                    Text("\(Int((sample.height * 100).rounded())) cm")
                        .font(.system(size: 36, weight: .black, design: .rounded))
                        .foregroundColor(Theme.text)
                    Text("height · shoulders \(sample.summary)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.dim)

                    HStack(spacing: 8) {
                        colorChip("FRONT", sample.frontColor)
                        colorChip("BACK", sample.backColor)
                    }
                    .padding(.top, 2)

                    if !scanner.analysisNote.isEmpty {
                        Text(scanner.analysisNote.uppercased())
                            .font(.system(size: 9, weight: .heavy))
                            .tracking(1.6)
                            .foregroundColor(Theme.dim.opacity(0.8))
                    }

                    photoStrip
                        .padding(.top, 4)
                } else {
                    Text(scanner.message)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: 560)
        .background(Color.black.opacity(0.62))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
        .frame(maxWidth: .infinity)
    }

    private var progressBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule()
                    .fill(Theme.accent)
                    .frame(width: max(0, min(1, scanner.progress)) * geo.size.width)
            }
        }
        .frame(height: 8)
    }

    // The three real photos from the passes. Missing ones show a camera icon,
    // so a partial scan is honest about what it captured instead of pretending.
    private var photoStrip: some View {
        HStack(spacing: 10) {
            photoCell(.front, scanner.frontPhoto)
            photoCell(.back, scanner.backPhoto)
            photoCell(.face, scanner.facePhoto)
        }
    }

    private func photoCell(_ kind: BodyPhotoKind, _ image: UIImage?) -> some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 92, height: 112)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Image(systemName: "camera.metering.unknown")
                        .font(.system(size: 20))
                        .foregroundColor(Theme.dim)
                }
            }
            .frame(width: 92, height: 112)
            .clipped()
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Theme.stroke, lineWidth: 1)
            )
            Text(kind.label)
                .font(.system(size: 9, weight: .heavy))
                .tracking(1.4)
                .foregroundColor(image == nil ? Theme.dim.opacity(0.6) : Theme.dim)
        }
    }

    // One clothing swatch read off the photographs: the actual hex drawn beside
    // the word Vision picked, so the operator can see whether the read is sane.
    private func colorChip(_ title: String, _ color: ClothingColor?) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(color.flatMap { Color(hex: $0.hex) } ?? Color.white.opacity(0.14))
                .frame(width: 22, height: 22)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Theme.stroke, lineWidth: 1)
                )
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 9, weight: .heavy))
                    .tracking(1.4)
                    .foregroundColor(Theme.dim)
                Text((color?.name ?? "unknown").uppercased())
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Theme.text)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var controls: some View {
        HStack(spacing: 12) {
            switch scanner.stage {
            case .idle:
                Button {
                    scanner.begin(with: ar, game: game, target: target)
                } label: {
                    primaryLabel("START SCAN", icon: "viewfinder")
                }
                .buttonStyle(.plain)

            case .countdown, .front, .turn, .back:
                Button {
                    scanner.cancel()
                } label: {
                    secondaryLabel("STOP", icon: "stop.fill")
                }
                .buttonStyle(.plain)

            case .analyzing:
                Text("READING THE PHOTOGRAPHS…")
                    .font(.system(size: 12, weight: .heavy))
                    .tracking(1.6)
                    .foregroundColor(Theme.dim)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color.black.opacity(0.45))
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))

            case .result:
                if let sample = scanner.sample {
                    Button {
                        guard !saved else { return }
                        saved = true
                        var photos: [BodyPhotoKind: UIImage] = [:]
                        if let image = scanner.frontPhoto { photos[.front] = image }
                        if let image = scanner.backPhoto { photos[.back] = image }
                        if let image = scanner.facePhoto { photos[.face] = image }
                        game.saveBody(sample, for: target.id, photos: photos)
                        game.endScan()
                    } label: {
                        primaryLabel("SAVE FOR \(target.name.uppercased())", icon: "checkmark")
                    }
                    .buttonStyle(.plain)
                    .disabled(saved)
                    .opacity(saved ? 0.5 : 1)
                }
                Button {
                    scanner.begin(with: ar, game: game, target: target)
                } label: {
                    secondaryLabel(scanner.sample == nil ? "TRY AGAIN" : "RESCAN", icon: "arrow.clockwise")
                }
                .buttonStyle(.plain)
            }

            Button {
                scanner.cancel()
                game.endScan()
            } label: {
                secondaryLabel("CLOSE", icon: "xmark.circle")
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: 620)
    }

    // MARK: buttons

    private func primaryLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(title)
                .font(.system(size: 15, weight: .heavy))
                .tracking(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(Theme.accent)
        .foregroundColor(Color.black.opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    private func secondaryLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(title)
                .font(.system(size: 14, weight: .bold))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 13)
        .background(Color.black.opacity(0.55))
        .foregroundColor(Theme.text)
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(Theme.stroke, lineWidth: 1)
        )
    }
}

// Stand-in human outline: dashed head, shoulders, torso, legs, plus shoulder
// and hip ticks so the player can judge fit without measuring anything.
struct BodySilhouetteGuide: View {
    var color: Color

    private let design = CGSize(width: 200, height: 430)

    var body: some View {
        GeometryReader { geo in
            let scale = min(geo.size.width / design.width, geo.size.height / design.height)
            let ox = (geo.size.width - design.width * scale) / 2
            let oy = (geo.size.height - design.height * scale) / 2

            ZStack {
                outline(scale, ox, oy)
                    .stroke(
                        color,
                        style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round, dash: [9, 7])
                    )
                    .shadow(color: color.opacity(0.5), radius: 8)

                head(scale, ox, oy)
                    .stroke(
                        color,
                        style: StrokeStyle(lineWidth: 2.4, lineCap: .round, dash: [9, 7])
                    )
                    .shadow(color: color.opacity(0.5), radius: 8)

                shoulderTicks(scale, ox, oy)
                    .stroke(
                        color.opacity(0.85),
                        style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
                    )

                cornerBrackets(scale, ox, oy)
                    .stroke(
                        color.opacity(0.55),
                        style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
                    )
            }
        }
        .opacity(0.95)
    }

    // MARK: path builders

    private func outline(_ s: CGFloat, _ ox: CGFloat, _ oy: CGFloat) -> Path {
        Path { p in
            let m: (CGFloat, CGFloat) -> CGPoint = { x, y in
                CGPoint(x: ox + x * s, y: oy + y * s)
            }
            p.move(to: m(62, 116))
            p.addCurve(to: m(68, 252), control1: m(57, 172), control2: m(61, 214))
            p.addLine(to: m(72, 302))
            p.addLine(to: m(74, 376))
            p.addLine(to: m(93, 376))
            p.addLine(to: m(96, 306))
            p.addLine(to: m(100, 268))
            p.addLine(to: m(104, 306))
            p.addLine(to: m(107, 376))
            p.addLine(to: m(126, 376))
            p.addLine(to: m(128, 302))
            p.addLine(to: m(132, 252))
            p.addCurve(to: m(138, 116), control1: m(139, 214), control2: m(143, 172))
            p.addCurve(to: m(62, 116), control1: m(128, 92), control2: m(72, 92))
            p.closeSubpath()
        }
    }

    private func head(_ s: CGFloat, _ ox: CGFloat, _ oy: CGFloat) -> Path {
        Path { p in
            let center = CGPoint(x: ox + 100 * s, y: oy + 62 * s)
            let r = 34 * s
            p.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        }
    }

    private func shoulderTicks(_ s: CGFloat, _ ox: CGFloat, _ oy: CGFloat) -> Path {
        Path { p in
            let m: (CGFloat, CGFloat) -> CGPoint = { x, y in
                CGPoint(x: ox + x * s, y: oy + y * s)
            }
            // shoulder span, slightly past the outline on both sides
            p.move(to: m(48, 122))
            p.addLine(to: m(152, 122))
            // hip span
            p.move(to: m(62, 254))
            p.addLine(to: m(138, 254))
            // center line
            p.move(to: m(100, 100))
            p.addLine(to: m(100, 400))
        }
    }

    private func cornerBrackets(_ s: CGFloat, _ ox: CGFloat, _ oy: CGFloat) -> Path {
        Path { p in
            let m: (CGFloat, CGFloat) -> CGPoint = { x, y in
                CGPoint(x: ox + x * s, y: oy + y * s)
            }
            let arm: CGFloat = 22
            let left: CGFloat = 42
            let right: CGFloat = 158
            let top: CGFloat = 14
            let bottom: CGFloat = 410

            p.move(to: m(left, top + arm)); p.addLine(to: m(left, top)); p.addLine(to: m(left + arm, top))
            p.move(to: m(right - arm, top)); p.addLine(to: m(right, top)); p.addLine(to: m(right, top + arm))
            p.move(to: m(left, bottom - arm)); p.addLine(to: m(left, bottom)); p.addLine(to: m(left + arm, bottom))
            p.move(to: m(right - arm, bottom)); p.addLine(to: m(right, bottom)); p.addLine(to: m(right, bottom - arm))
        }
    }
}
