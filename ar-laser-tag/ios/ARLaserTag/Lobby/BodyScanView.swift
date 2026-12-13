import SwiftUI
import Foundation

// Camera-visible enrolment screen. The AR view sits behind this whole stack, so
// the live feed is never covered — only a thin scrim at the edges, the outline
// while framing, and the controls.
//
// Three views, one button: FRONT, BACK, FACE. Up to three of each body view at
// different distances, one face close-up. No countdown, no turning gate. The
// photographs are the point; the height slider is only there to estimate shot
// distance later.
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
        case .front, .back:
            return scanner.busy ? Theme.warn : Theme.accent
        case .face:
            return scanner.busy ? Theme.warn : Theme.accent
        case .result:
            return scanner.hasEveryView ? Theme.accent : Theme.warn
        case .idle:
            return Color.white.opacity(0.45)
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                scrim

                if scanner.stage == .front || scanner.stage == .back {
                    BodySilhouetteGuide(color: guideColor)
                        .frame(
                            width: min(geo.size.width * 0.40, 330),
                            height: min(geo.size.height * 0.64, 620)
                        )
                        .position(x: geo.size.width / 2, y: geo.size.height * 0.46)
                        .allowsHitTesting(false)
                }

                if scanner.stage == .face {
                    FaceOvalGuide(color: guideColor)
                        .frame(
                            width: min(geo.size.width * 0.26, 260),
                            height: min(geo.size.height * 0.44, 340)
                        )
                        .position(x: geo.size.width / 2, y: geo.size.height * 0.42)
                        .allowsHitTesting(false)
                }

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
                Text(isSelf ? "ENROL YOURSELF" : "ENROL FOR")
                    .font(.system(size: 11, weight: .heavy))
                    .tracking(2.2)
                    .foregroundColor(Theme.dim)
                Text(target.name.uppercased())
                    .font(.system(size: 28, weight: .black, design: .rounded))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                Text("front, back, face — one of each")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Theme.dim)
            }

            Spacer(minLength: 0)

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(stageDot)
                        .frame(width: 8, height: 8)
                    Text(stageLabel)
                        .font(.system(size: 11, weight: .heavy))
                        .tracking(1)
                        .foregroundColor(Theme.text)
                }
                Text(String(format: "%.2f m", scanner.height))
                    .font(.system(size: 13, weight: .bold, design: .rounded))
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

    private var stageDot: Color {
        switch scanner.stage {
        case .idle: return Theme.dim
        case .front, .back, .face: return scanner.busy ? Theme.warn : Theme.accent
        case .result: return scanner.hasEveryView ? Theme.accent : Theme.warn
        }
    }

    private var stageLabel: String {
        switch scanner.stage {
        case .idle: return "READY"
        case .front: return scanner.busy ? "CAPTURING" : "FRONT"
        case .back: return scanner.busy ? "CAPTURING" : "BACK"
        case .face: return scanner.busy ? "CAPTURING" : "FACE"
        case .result: return scanner.hasEveryView ? "REVIEW" : "MISSING A VIEW"
        }
    }

    @ViewBuilder
    private var statusCard: some View {
        VStack(spacing: 12) {
            switch scanner.stage {
            case .idle:
                Text("THREE PASSES: FRONT, BACK, FACE")
                    .font(.system(size: 11, weight: .heavy))
                    .tracking(2.4)
                    .foregroundColor(Theme.dim)

                Text("Front and back framed head to feet. Face as a close-up. At least one of each; up to three front and back at different distances.")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .multilineTextAlignment(.center)

                Text("HEIGHT")
                    .font(.system(size: 10, weight: .heavy))
                    .tracking(1.8)
                    .foregroundColor(Theme.dim.opacity(0.9))

                Text(String(format: "%.2f m", scanner.height))
                    .font(.system(size: 34, weight: .black, design: .rounded))
                    .foregroundColor(Theme.text)
                Text(imperial(scanner.height))
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundColor(Theme.dim)

                Slider(
                    value: Binding(
                        get: { Double(scanner.height) },
                        set: { scanner.setHeight(Float($0)) }
                    ),
                    in: 1.25...2.05,
                    step: 0.01
                )
                .tint(Theme.accent)
                .frame(maxWidth: 460)

                Text("USED ONLY TO ESTIMATE SHOT DISTANCE")
                    .font(.system(size: 9, weight: .heavy))
                    .tracking(1.8)
                    .foregroundColor(Theme.dim.opacity(0.85))

            case .front:
                Text("FRONT — WHOLE BODY")
                    .font(.system(size: 16, weight: .heavy))
                    .tracking(0.6)
                    .foregroundColor(Theme.text)
                Text(scanner.message.isEmpty
                     ? "Frame head to feet inside the outline, then tap CAPTURE. Step closer or to the side for another shot."
                     : scanner.message)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                    .multilineTextAlignment(.center)
                shotStrip(scanner.fronts, prefix: "F")
                countLine("FRONT", scanner.fronts.count)

            case .back:
                Text("BACK — WHOLE BODY")
                    .font(.system(size: 16, weight: .heavy))
                    .tracking(0.6)
                    .foregroundColor(Theme.text)
                Text(scanner.message.isEmpty
                     ? "Turn the player around, keep head to feet in the outline, then tap CAPTURE. Another angle helps."
                     : scanner.message)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                    .multilineTextAlignment(.center)
                shotStrip(scanner.backs, prefix: "B")
                countLine("BACK", scanner.backs.count)

            case .face:
                Text("FACE — CLOSE-UP")
                    .font(.system(size: 16, weight: .heavy))
                    .tracking(0.6)
                    .foregroundColor(Theme.text)
                Text(scanner.message.isEmpty
                     ? "Fill the oval with the face, no hat brim over the eyes, then tap CAPTURE. One shot is enough."
                     : scanner.message)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim)
                    .multilineTextAlignment(.center)

            case .result:
                Text("ENROLMENT READY")
                    .font(.system(size: 11, weight: .heavy))
                    .tracking(2.4)
                    .foregroundColor(Theme.dim)
                Text("\(Int((scanner.height * 100).rounded())) cm")
                    .font(.system(size: 36, weight: .black, design: .rounded))
                    .foregroundColor(Theme.text)
                Text("front \(scanner.fronts.count) · back \(scanner.backs.count) · face \(scanner.face == nil ? 0 : 1)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.dim)

                HStack(spacing: 10) {
                    if let front = scanner.fronts.first { thumb(front, "FRONT") }
                    if let back = scanner.backs.first { thumb(back, "BACK") }
                    if let face = scanner.face { thumb(face, "FACE") }
                }

                Text("PHOTOS STAY ON BOTH iPADS AND FEED THE MATCHER")
                    .font(.system(size: 9, weight: .heavy))
                    .tracking(1.8)
                    .foregroundColor(Theme.dim.opacity(0.85))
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

    private func countLine(_ name: String, _ count: Int) -> some View {
        Text("\(name) \(count) OF \(BodyScanController.maxBodyShots)")
            .font(.system(size: 9, weight: .heavy))
            .tracking(1.8)
            .foregroundColor(count > 0 ? Theme.accent : Theme.dim)
    }

    @ViewBuilder
    private func shotStrip(_ images: [UIImage], prefix: String) -> some View {
        if !images.isEmpty {
            HStack(spacing: 8) {
                ForEach(Array(images.enumerated()), id: \.offset) { index, image in
                    thumb(image, "\(prefix)\(index + 1)")
                }
            }
            .padding(.top, 2)
        }
    }

    private func thumb(_ image: UIImage, _ label: String) -> some View {
        VStack(spacing: 4) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 58, height: 76)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(Theme.stroke, lineWidth: 1)
                )
            Text(label)
                .font(.system(size: 8, weight: .heavy))
                .tracking(1.2)
                .foregroundColor(Theme.dim)
        }
    }

    private func imperial(_ metres: Float) -> String {
        let total = Int((Double(metres) / 0.0254).rounded())
        return "\(total / 12)′\(total % 12)″"
    }

    // MARK: controls

    private var controls: some View {
        HStack(spacing: 12) {
            switch scanner.stage {
            case .idle:
                Button {
                    scanner.startEnrolment()
                } label: {
                    primaryLabel(scanner.fronts.isEmpty ? "START ENROLMENT" : "CONTINUE ENROLMENT", icon: "camera.fill")
                }
                .buttonStyle(.plain)

            case .front:
                Button {
                    scanner.capture()
                } label: {
                    primaryLabel(scanner.busy
                                 ? "CAPTURING…"
                                 : (scanner.fronts.isEmpty ? "CAPTURE FRONT" : "ADD ANOTHER FRONT"),
                                 icon: "camera.fill")
                }
                .buttonStyle(.plain)
                .disabled(scanner.busy || scanner.fronts.count >= BodyScanController.maxBodyShots)
                .opacity(scanner.busy || scanner.fronts.count >= BodyScanController.maxBodyShots ? 0.5 : 1)

                Button {
                    scanner.next()
                } label: {
                    secondaryLabel("NEXT — BACK", icon: "arrow.right")
                }
                .buttonStyle(.plain)
                .disabled(scanner.fronts.isEmpty || scanner.busy)
                .opacity(scanner.fronts.isEmpty || scanner.busy ? 0.5 : 1)

            case .back:
                Button {
                    scanner.capture()
                } label: {
                    primaryLabel(scanner.busy
                                 ? "CAPTURING…"
                                 : (scanner.backs.isEmpty ? "CAPTURE BACK" : "ADD ANOTHER BACK"),
                                 icon: "camera.fill")
                }
                .buttonStyle(.plain)
                .disabled(scanner.busy || scanner.backs.count >= BodyScanController.maxBodyShots)
                .opacity(scanner.busy || scanner.backs.count >= BodyScanController.maxBodyShots ? 0.5 : 1)

                Button {
                    scanner.next()
                } label: {
                    secondaryLabel("NEXT — FACE", icon: "arrow.right")
                }
                .buttonStyle(.plain)
                .disabled(scanner.backs.isEmpty || scanner.busy)
                .opacity(scanner.backs.isEmpty || scanner.busy ? 0.5 : 1)

            case .face:
                Button {
                    scanner.capture()
                } label: {
                    primaryLabel(scanner.busy ? "CAPTURING…" : "CAPTURE FACE", icon: "camera.fill")
                }
                .buttonStyle(.plain)
                .disabled(scanner.busy)
                .opacity(scanner.busy ? 0.5 : 1)

                Button {
                    scanner.next()
                } label: {
                    secondaryLabel("REVIEW", icon: "arrow.right")
                }
                .buttonStyle(.plain)
                .disabled(scanner.face == nil || scanner.busy)
                .opacity(scanner.face == nil || scanner.busy ? 0.5 : 1)

            case .result:
                Button {
                    guard !saved else { return }
                    saved = true
                    scanner.save()
                } label: {
                    primaryLabel("SAVE FOR \(target.name.uppercased())", icon: "checkmark")
                }
                .buttonStyle(.plain)
                .disabled(saved || !scanner.hasEveryView)
                .opacity(saved || !scanner.hasEveryView ? 0.5 : 1)

                Button {
                    saved = false
                    scanner.retake()
                } label: {
                    secondaryLabel("RETAKE ALL", icon: "arrow.clockwise")
                }
                .buttonStyle(.plain)
            }

            if scanner.stage != .idle {
                Button {
                    scanner.editHeight()
                } label: {
                    secondaryLabel("HEIGHT", icon: "slider.horizontal.3")
                }
                .buttonStyle(.plain)
                .disabled(scanner.busy)
                .opacity(scanner.busy ? 0.5 : 1)
            }

            Button {
                scanner.cancel()
                game.endScan()
            } label: {
                secondaryLabel("CLOSE", icon: "xmark.circle")
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: 720)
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
            p.move(to: m(right, bottom)); p.addLine(to: m(right, bottom - arm)); p.addLine(to: m(right - arm, bottom))
        }
    }
}

// Face close-up guide: dashed oval, brow line and centre ticks. No detection —
// this only tells the operator where the close-up should sit.
struct FaceOvalGuide: View {
    var color: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                Path { p in
                    p.addEllipse(in: CGRect(x: 0.14 * w, y: 0.08 * h,
                                            width: 0.72 * w, height: 0.84 * h))
                }
                .stroke(color, style: StrokeStyle(lineWidth: 2.4, lineCap: .round, dash: [9, 7]))
                .shadow(color: color.opacity(0.45), radius: 8)

                Path { p in
                    p.move(to: CGPoint(x: 0.22 * w, y: 0.36 * h))
                    p.addLine(to: CGPoint(x: 0.78 * w, y: 0.36 * h))
                    p.move(to: CGPoint(x: 0.5 * w, y: 0.30 * h))
                    p.addLine(to: CGPoint(x: 0.5 * w, y: 0.94 * h))
                }
                .stroke(color.opacity(0.45), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            }
        }
        .opacity(0.95)
    }
}
