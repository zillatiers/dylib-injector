import SwiftUI

// Shared look: dark glass panels, green accent, team colours picked in the lobby.
enum Theme {
    static let bg = Color(red: 0.04, green: 0.055, blue: 0.07)
    static let panel = Color.white.opacity(0.08)
    static let stroke = Color.white.opacity(0.16)
    static let accent = Color(red: 0.16, green: 0.88, blue: 0.63)
    static let warn = Color(red: 1.0, green: 0.69, blue: 0.13)
    static let danger = Color(red: 1.0, green: 0.23, blue: 0.30)
    // Manual teams: 0 is BLUE, 1 is RED. Only the enemy colour takes damage.
    static let team0 = Color(red: 0.25, green: 0.60, blue: 1.0)
    static let team1 = Color(red: 1.0, green: 0.28, blue: 0.32)
    static let text = Color(red: 0.86, green: 0.91, blue: 0.95)
    static let dim = Color(red: 0.49, green: 0.58, blue: 0.66)

    static func teamColor(_ team: Int) -> Color {
        team == 0 ? team0 : team1
    }

    static func teamName(_ team: Int) -> String {
        team == 0 ? "BLUE" : "RED"
    }
}

struct PanelBackground: ViewModifier {
    var radius: CGFloat = 14
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.black.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(Theme.stroke, lineWidth: 1)
            )
    }
}

extension View {
    func panel(radius: CGFloat = 14) -> some View {
        modifier(PanelBackground(radius: radius))
    }
}

extension Color {
    // "#1F3A5C" → Color. The body scan stores clothing colour as hex, so the
    // lobby swatch is exactly the pixel colour Vision measured. Unparsable
    // strings return nil and the caller draws a neutral placeholder instead of
    // silently black.
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        self = Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
