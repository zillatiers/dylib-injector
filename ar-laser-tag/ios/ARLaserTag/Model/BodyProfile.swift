import Foundation
import simd

// One player's physical hit volume, in metres. Captured by the lobby body scan
// and published to peers, so every device tests shots against the same shape
// instead of a fat sphere floating around the other iPad.
//
// The volume is anchored to that player's own device pose at runtime: the iPad
// rides in front of the chest, so the torso box sits behind it and the head
// sphere sits above the box. Turn the device and the body turns with it.
struct BodyProfile: Codable, Equatable {
    var height: Float = 1.70
    var shoulderWidth: Float = 0.46
    var chestDepth: Float = 0.26
    var scanned: Bool = false

    static let standard = BodyProfile()

    // MARK: geometry

    var halfWidth: Float { max(0.13, shoulderWidth * 0.5) }
    var halfDepth: Float { max(0.08, chestDepth * 0.5) }
    var halfHeight: Float { max(0.20, height * 0.21) }

    // How far the body sits behind the device, and how far the chest centre
    // sits below it. The iPad is held out in front, so the torso trails behind.
    static let bodyBack: Float = 0.24
    static let chestDrop: Float = 0.06
    static let headRadius: Float = 0.12
    static let headLift: Float = 0.90   // fraction of head radius above the torso top

    // MARK: tolerance

    // A peer running an older build may send a partial profile; fill the gaps
    // with the standard body rather than dropping the message.
    enum CodingKeys: String, CodingKey {
        case height, shoulderWidth, chestDepth, scanned
    }

    init() {}

    init(height: Float, shoulderWidth: Float, chestDepth: Float, scanned: Bool) {
        self.height = height
        self.shoulderWidth = shoulderWidth
        self.chestDepth = chestDepth
        self.scanned = scanned
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        height = (try? c.decode(Float.self, forKey: .height)) ?? 1.70
        shoulderWidth = (try? c.decode(Float.self, forKey: .shoulderWidth)) ?? 0.46
        chestDepth = (try? c.decode(Float.self, forKey: .chestDepth)) ?? 0.26
        scanned = (try? c.decode(Bool.self, forKey: .scanned)) ?? false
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
}
