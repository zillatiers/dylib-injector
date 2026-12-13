import Foundation
import CoreGraphics
import UIKit

// Colour hit profiles, Phase F.
//
// Every iPad samples the shirts of the opponents it can see; nothing here goes
// over the wire. A profile is at most three Lab clusters per side (front and
// back), each cluster carrying the fraction of the torso it covered. A neutral
// shirt (black, grey, white) matches on lightness alone with a tighter
// tolerance, so a grey wall cannot pass for a grey hoodie just by being grey.

// CIE L*a*b* under D65. chroma is sqrt(a^2 + b^2); under 12 the colour reads
// neutral and the matcher switches to the lightness band.
struct ColourLab {
    var l: Float
    var a: Float
    var b: Float

    var chroma: Float { (a * a + b * b).squareRoot() }

    static func from(r: UInt8, g: UInt8, b: UInt8) -> ColourLab {
        func linear(_ value: Float) -> Float {
            value <= 0.04045 ? value / 12.92 : powf((value + 0.055) / 1.055, 2.4)
        }
        let rl = linear(Float(r) / 255)
        let gl = linear(Float(g) / 255)
        let bl = linear(Float(b) / 255)

        // sRGB primaries, D65.
        let x = (0.4124564 * rl + 0.3575761 * gl + 0.1804375 * bl) / 0.95047
        let y = (0.2126729 * rl + 0.7151522 * gl + 0.0721750 * bl)
        let z = (0.0193339 * rl + 0.1191920 * gl + 0.9503041 * bl) / 1.08883

        func f(_ t: Float) -> Float {
            let e: Float = 216.0 / 24389.0
            if t > e { return Float(cbrt(Double(t))) }
            return ((24389.0 / 27.0) * t + 16) / 116
        }
        let fx = f(x)
        let fy = f(y)
        let fz = f(z)
        return ColourLab(l: 116 * fy - 16, a: 500 * (fx - fy), b: 200 * (fy - fz))
    }

    // Back to sRGB for the swatch in the roster. Clamped, because a cluster
    // mean can sit a hair outside the gamut and a negative component would
    // wrap in UInt8.
    var rgb: (Float, Float, Float) {
        let fy = (l + 16) / 116
        let fx = fy + a / 500
        let fz = fy - b / 200
        let e: Float = 216.0 / 24389.0
        func inv(_ t: Float) -> Float {
            let t3 = t * t * t
            return t3 > e ? t3 : (116 * t - 16) / (24389.0 / 27.0)
        }
        let x = inv(fx) * 0.95047
        let y = inv(fy)
        let z = inv(fz) * 1.08883

        var r = 3.2404542 * x - 1.5371385 * y - 0.4985314 * z
        var g = -0.9692660 * x + 1.8760108 * y + 0.0415560 * z
        var bl = 0.0556434 * x - 0.2040259 * y + 1.0572252 * z
        func gamma(_ c: Float) -> Float {
            let v = max(0, min(1, c))
            return v <= 0.0031308 ? 12.92 * v : 1.055 * powf(v, 1 / 2.4) - 0.055
        }
        r = gamma(r)
        g = gamma(g)
        bl = gamma(bl)
        return (max(0, min(1, r)), max(0, min(1, g)), max(0, min(1, bl)))
    }

    var hex: String {
        let (r, g, b) = rgb
        return String(
            format: "#%02X%02X%02X",
            Int((r * 255).rounded()),
            Int((g * 255).rounded()),
            Int((b * 255).rounded())
        )
    }

    static func deltaE(_ a: ColourLab, _ b: ColourLab) -> Float {
        let dl = a.l - b.l
        let da = a.a - b.a
        let db = a.b - b.b
        return (dl * dl + da * da + db * db).squareRoot()
    }

    static func deltaE2(_ a: ColourLab, _ b: ColourLab) -> Float {
        let dl = a.l - b.l
        let da = a.a - b.a
        let db = a.b - b.b
        return dl * dl + da * da + db * db
    }
}

// One colour the player wears, with the share of the sampled torso it covered.
// chroma is derived from a/b, so re-encoding a profile can never leave a stale
// chroma field behind.
struct ColourCluster: Codable, Equatable {
    var l: Float
    var a: Float
    var b: Float
    var weight: Float

    var chroma: Float { (a * a + b * b).squareRoot() }
    var lab: ColourLab { ColourLab(l: l, a: a, b: b) }
    var isNeutral: Bool { chroma < ColourProfileStore.neutralChroma }
    var hex: String { lab.hex }

    func deltaE(_ other: ColourCluster) -> Float {
        ColourLab.deltaE(lab, other.lab)
    }
}

enum ColourSide: String, Codable, CaseIterable {
    case front
    case back

    var label: String { self == .front ? "FRONT" : "BACK" }
}

struct ColourProfile: Codable, Equatable {
    var front: [ColourCluster]
    var back: [ColourCluster]
    var samples: Int
    var updatedAt: Date

    var clusters: [ColourCluster] { front + back }

    var isEmpty: Bool { front.isEmpty && back.isEmpty }
}

// Local store, one per install. Profiles are keyed by roster player id, so a
// repeated setup replaces the same player instead of piling up a second name.
// Negatives are room colours that must never count as a shirt.
final class ColourProfileStore {
    static let shared = ColourProfileStore()

    static let profilesKey = "colourProfile.v1"
    static let negativesKey = "colourNegatives.v1"

    static let mergeDeltaE: Float = 12
    static let similarDeltaE: Float = 30
    static let clashDeltaE: Float = 20
    static let neutralChroma: Float = 12
    static let maxClustersPerSide = 3
    static let maxNegatives = 8

    private let lock = NSLock()
    private let defaults = UserDefaults.standard
    private var profiles: [String: ColourProfile] = [:]
    private var negatives: [ColourCluster] = []

    private init() {
        load()
    }

    // MARK: - read

    func snapshot() -> [String: ColourProfile] {
        lock.lock()
        defer { lock.unlock() }
        return profiles
    }

    func profile(for id: String) -> ColourProfile? {
        lock.lock()
        defer { lock.unlock() }
        return profiles[id]
    }

    func sampleCount(for id: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return profiles[id]?.samples ?? 0
    }

    func clusters(for id: String) -> [ColourCluster] {
        lock.lock()
        defer { lock.unlock() }
        return profiles[id]?.clusters ?? []
    }

    func mainCluster(for id: String) -> ColourCluster? {
        lock.lock()
        defer { lock.unlock() }
        return profiles[id]?.clusters.max(by: { $0.weight < $1.weight })
    }

    func roomNegatives() -> [ColourCluster] {
        lock.lock()
        defer { lock.unlock() }
        return negatives
    }
    // MARK: - write

    // Merge repeats instead of appending them: a second sample of the same
    // shirt pulls the cluster mean tighter and raises the sample count, which
    // is what makes the profile more robust without growing past three.
    @discardableResult
    func addSample(_ incoming: [ColourCluster], side: ColourSide, for id: String) -> Int {
        guard !incoming.isEmpty else { return sampleCount(for: id) }
        lock.lock()
        defer { lock.unlock() }

        var profile = profiles[id]
            ?? ColourProfile(front: [], back: [], samples: 0, updatedAt: Date())
        var clusters = side == .front ? profile.front : profile.back

        for cluster in incoming {
            if let index = clusters.firstIndex(where: { $0.deltaE(cluster) < Self.mergeDeltaE }) {
                clusters[index] = Self.merge(clusters[index], cluster)
            } else if clusters.count < Self.maxClustersPerSide {
                clusters.append(cluster)
            } else if let weakest = clusters.indices.min(by: { clusters[$0].weight < clusters[$1].weight }),
                      clusters[weakest].weight < cluster.weight {
                // A fourth strong colour replaces the thinnest one. Keeps the
                // three clusters that actually cover the shirt.
                clusters[weakest] = cluster
            }
        }

        clusters.sort { $0.weight > $1.weight }
        if clusters.count > Self.maxClustersPerSide {
            clusters = Array(clusters.prefix(Self.maxClustersPerSide))
        }
        if side == .front {
            profile.front = clusters
        } else {
            profile.back = clusters
        }
        profile.samples += 1
        profile.updatedAt = Date()
        profiles[id] = profile
        persistProfiles()
        return profile.samples
    }

    func addNegative(_ cluster: ColourCluster) {
        lock.lock()
        defer { lock.unlock() }
        if let index = negatives.firstIndex(where: { $0.deltaE(cluster) < Self.mergeDeltaE }) {
            negatives[index] = Self.merge(negatives[index], cluster)
        } else {
            negatives.append(cluster)
        }
        negatives.sort { $0.weight > $1.weight }
        if negatives.count > Self.maxNegatives {
            negatives = Array(negatives.prefix(Self.maxNegatives))
        }
        persistNegatives()
    }

    func clearProfile(for id: String) {
        lock.lock()
        defer { lock.unlock() }
        profiles.removeValue(forKey: id)
        persistProfiles()
    }

    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        profiles.removeAll()
        negatives.removeAll()
        persistProfiles()
        persistNegatives()
    }

    // MARK: - checks

    // Every pair of players whose main colour is closer than 30 dE. Two players
    // that close will tag each other's shots; the setup screen names them.
    func similarPairs(names: [String: String]) -> [(String, String)] {
        lock.lock()
        let snapshot = profiles
        lock.unlock()

        let ids = snapshot.keys.sorted()
        var out: [(String, String)] = []
        for i in 0..<ids.count {
            guard let left = snapshot[ids[i]]?.clusters.max(by: { $0.weight < $1.weight }) else { continue }
            for j in (i + 1)..<ids.count {
                guard let right = snapshot[ids[j]]?.clusters.max(by: { $0.weight < $1.weight }) else { continue }
                if left.deltaE(right) < Self.similarDeltaE {
                    let a = names[ids[i]] ?? "?"
                    let b = names[ids[j]] ?? "?"
                    out.append((a, b))
                }
            }
        }
        return out
    }

    // Player names whose main colour sits within 20 dE of a stored room colour.
    func backgroundClashes(names: [String: String]) -> [String] {
        lock.lock()
        let snapshot = profiles
        let negativeSnapshot = negatives
        lock.unlock()
        guard !negativeSnapshot.isEmpty else { return [] }

        var out: [String] = []
        for (id, profile) in snapshot {
            guard let main = profile.clusters.max(by: { $0.weight < $1.weight }) else { continue }
            if negativeSnapshot.contains(where: { $0.deltaE(main) < Self.clashDeltaE }) {
                out.append(names[id] ?? "?")
            }
        }
        return out.sorted()
    }

    // MARK: - persistence

    private func load() {
        if let data = defaults.data(forKey: Self.profilesKey),
           let decoded = try? JSONDecoder().decode([String: ColourProfile].self, from: data) {
            profiles = decoded
        }
        if let data = defaults.data(forKey: Self.negativesKey),
           let decoded = try? JSONDecoder().decode([ColourCluster].self, from: data) {
            negatives = decoded
        }
    }

    private func persistProfiles() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: Self.profilesKey)
    }

    private func persistNegatives() {
        guard let data = try? JSONEncoder().encode(negatives) else { return }
        defaults.set(data, forKey: Self.negativesKey)
    }

    private static func merge(_ existing: ColourCluster, _ incoming: ColourCluster) -> ColourCluster {
        let w1 = max(0.05, existing.weight)
        let w2 = max(0.05, incoming.weight)
        let total = w1 + w2
        return ColourCluster(
            l: (existing.l * w1 + incoming.l * w2) / total,
            a: (existing.a * w1 + incoming.a * w2) / total,
            b: (existing.b * w1 + incoming.b * w2) / total,
            weight: min(1, existing.weight + incoming.weight * 0.5)
        )
    }
}
