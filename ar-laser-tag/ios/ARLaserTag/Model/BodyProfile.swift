import Foundation
import simd

// A clothing colour read off the player's photographs. Stored with hex so the
// lobby can draw the exact swatch, and with a human name so the roster reads
// like a person ("NAVY top") instead of a colour code.
struct ClothingColor: Codable, Equatable {
    var hex: String
    var name: String

    var display: String { name.uppercased() }
}

// One player's physical hit volume, in metres. Measured from three photographs
// (front, back, face) with Vision person segmentation, then published to peers
// so every device tests shots against the same body.
//
// The volume is placed in world space at runtime from this height: feet on the
// floor plane, head at the top. It is the person's body, not a sphere around
// the other iPad — the old anchor floated at the height the iPad happened to be
// held, which is why aiming at a chest could miss by half a metre.
struct BodyProfile: Codable, Equatable {
    var height: Float = 1.70
    var shoulderWidth: Float = 0.46
    var chestDepth: Float = 0.26
    var scanned: Bool = false
    // Read from the front and back photographs during the scan.
    var frontColor: ClothingColor? = nil
    var backColor: ClothingColor? = nil

    static let standard = BodyProfile()

    // MARK: geometry

    var halfWidth: Float { max(0.20, shoulderWidth * 0.5) }
    var halfDepth: Float { max(0.12, chestDepth * 0.5) }
    var halfHeight: Float { max(0.30, height * 0.22) }

    // The body centre sits this far behind the player's device (toward their
    // chest), so a shot that passes the iPad still meets the person.
    static let bodyBack: Float = 0.16

    // MARK: tolerance

    // A peer running an older build may send a partial profile; fill the gaps
    // with the standard body rather than dropping the message.
    enum CodingKeys: String, CodingKey {
        case height, shoulderWidth, chestDepth, scanned, frontColor, backColor
    }

    init() {}

    init(height: Float, shoulderWidth: Float, chestDepth: Float, scanned: Bool,
         frontColor: ClothingColor? = nil, backColor: ClothingColor? = nil) {
        self.height = height
        self.shoulderWidth = shoulderWidth
        self.chestDepth = chestDepth
        self.scanned = scanned
        self.frontColor = frontColor
        self.backColor = backColor
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        height = (try? c.decode(Float.self, forKey: .height)) ?? 1.70
        shoulderWidth = (try? c.decode(Float.self, forKey: .shoulderWidth)) ?? 0.46
        chestDepth = (try? c.decode(Float.self, forKey: .chestDepth)) ?? 0.26
        scanned = (try? c.decode(Bool.self, forKey: .scanned)) ?? false
        frontColor = try? c.decodeIfPresent(ClothingColor.self, forKey: .frontColor)
        backColor = try? c.decodeIfPresent(ClothingColor.self, forKey: .backColor)
    }

    // MARK: persistence

    private static let storeKey = "bodyProfile.v1"

    static func load() -> BodyProfile {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let stored = try? JSONDecoder().decode(BodyProfile.self, from: data)
        else { return .standard }
        return stored
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.storeKey)
    }

    var summary: String {
        let w = Int((shoulderWidth * 100).rounded())
        let d = Int((chestDepth * 100).rounded())
        return "\(w) × \(d) cm"
    }

    // "170 cm · 46 × 27 · navy top" for the lobby card.
    var descriptor: String {
        var parts: [String] = [
            "\(Int((height * 100).rounded())) cm",
            summary
        ]
        if let frontColor { parts.append("\(frontColor.name) top") }
        return parts.joined(separator: " · ")
    }
}
