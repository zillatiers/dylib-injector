import Foundation

// Measured thresholds for the re-ID matcher. Nothing in here is guessed: the
// operator presses THIS IS NAME for genuine samples and NOT A PLAYER for
// impostors (slippers, shoes, wall, bystander, wrong teammate), and the cut is
// placed midway between the genuine 95th percentile and the impostor 5th.
// If those ranges overlap, the bucket is marked NOT SEPARABLE and lock-on
// refuses in it instead of picking a nearest neighbour.

enum ReIDBucket: String, CaseIterable, Codable {
    case small = "<100"
    case mid = "100-200"
    case large = ">200"

    static func of(pixels: CGFloat) -> ReIDBucket {
        if pixels < 100 { return .small }
        if pixels <= 200 { return .mid }
        return .large
    }

    var label: String { rawValue }
}

struct CalibrationSample: Codable {
    var whole: Float
    var torso: Float
    var colour: Float
    var px: Float
    var lighting: String
    var at: Double
}

struct ReIDThresholds: Codable, Equatable {
    var whole: Float
    var torso: Float
    var colour: Float
    var margin: Float

    func passes(whole w: Float, torso t: Float, colour c: Float) -> Bool {
        w <= whole && t <= torso && c <= colour
    }

    // Rank in threshold units so a loose component cannot outvote a tight one.
    func normalised(whole w: Float, torso t: Float) -> Float {
        w / max(0.0001, whole) + t / max(0.0001, torso)
    }
}

struct CalibrationBucket: Codable {
    var genuine: [CalibrationSample] = []
    var impostor: [CalibrationSample] = []
    var thresholds: ReIDThresholds? = nil
    var separable: Bool = false
    var gap: Float = 0
}

struct ReIDCalibration: Codable {
    var version: Int = 1
    // Runner-up must be this much worse in normalised units. Exposed on the
    // bench so it can be tuned against real readings rather than trusted.
    var margin: Float = 0.08
    var buckets: [String: CalibrationBucket] = [:]

    static let storeKey = "calibration.v1"

    static func load() -> ReIDCalibration {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let stored = try? JSONDecoder().decode(ReIDCalibration.self, from: data)
        else { return ReIDCalibration() }
        return stored
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.storeKey)
    }

    mutating func add(genuine: Bool, bucket: ReIDBucket, sample: CalibrationSample) {
        var entry = buckets[bucket.rawValue] ?? CalibrationBucket()
        if genuine {
            entry.genuine.append(sample)
        } else {
            entry.impostor.append(sample)
        }
        buckets[bucket.rawValue] = entry
    }

    func thresholds(for bucket: ReIDBucket) -> ReIDThresholds? {
        guard let entry = buckets[bucket.rawValue], entry.separable else { return nil }
        return entry.thresholds
    }

    func bucket(_ bucket: ReIDBucket) -> CalibrationBucket? {
        buckets[bucket.rawValue]
    }

    // Midway between p95(genuine) and p5(impostor) for each component. At
    // least eight samples of each kind are required; fewer stays unusable.
    mutating func recompute() {
        for bucket in ReIDBucket.allCases {
            guard var entry = buckets[bucket.rawValue] else { continue }
            guard entry.genuine.count >= 8, entry.impostor.count >= 8 else {
                entry.thresholds = nil
                entry.separable = false
                entry.gap = 0
                buckets[bucket.rawValue] = entry
                continue
            }

            let whole = cut(
                genuine: entry.genuine.map { $0.whole },
                impostor: entry.impostor.map { $0.whole }
            )
            let torso = cut(
                genuine: entry.genuine.map { $0.torso },
                impostor: entry.impostor.map { $0.torso }
            )
            let colour = cut(
                genuine: entry.genuine.map { $0.colour },
                impostor: entry.impostor.map { $0.colour }
            )

            let separable = whole.separable && torso.separable && colour.separable
            entry.separable = separable
            entry.gap = min(whole.gap, min(torso.gap, colour.gap))
            if separable {
                entry.thresholds = ReIDThresholds(
                    whole: whole.threshold,
                    torso: torso.threshold,
                    colour: colour.threshold,
                    margin: margin
                )
            } else {
                entry.thresholds = nil
            }
            buckets[bucket.rawValue] = entry
        }
    }

    private struct Cut {
        let threshold: Float
        let gap: Float
        let separable: Bool
    }

    private func cut(genuine: [Float], impostor: [Float]) -> Cut {
        let g = percentile(genuine, 0.95)
        let i = percentile(impostor, 0.05)
        let ok = g < i
        let mid = ok ? (g + i) * 0.5 : (g + i) * 0.5
        return Cut(threshold: mid, gap: i - g, separable: ok)
    }

    private func percentile(_ values: [Float], _ p: Double) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        if sorted.count == 1 { return sorted[0] }
        let index = Int((Double(sorted.count - 1) * p).rounded())
        return sorted[max(0, min(sorted.count - 1, index))]
    }

    var marginValue: Float { max(0.01, min(0.50, margin)) }
}

// One shared, thread-safe copy so the lock loop, the shot path and the bench
// never disagree about the active thresholds.
final class ReIDCalibrationStore {
    static let shared = ReIDCalibrationStore()

    private let lock = NSLock()
    private var stored: ReIDCalibration

    private init() {
        stored = ReIDCalibration.load()
    }

    var current: ReIDCalibration {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func reload() {
        lock.lock()
        stored = ReIDCalibration.load()
        lock.unlock()
    }

    func update(_ body: (inout ReIDCalibration) -> Void) {
        lock.lock()
        var copy = stored
        body(&copy)
        stored = copy
        copy.save()
        lock.unlock()
    }

    func replace(_ calibration: ReIDCalibration) {
        lock.lock()
        stored = calibration
        calibration.save()
        lock.unlock()
    }
}
