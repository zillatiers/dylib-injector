import Foundation
import UIKit

// Real photographs of a player, captured during enrolment: one to three front
// views, one to three back views and one face. Written as JPEGs under
// Documents/arlasertag/bodies, named by the stable player id, so an enrolment
// is remembered across relaunches — and the re-ID matcher has a gallery.
enum BodyPhotoKind: String, CaseIterable {
    case front
    case front2
    case front3
    case back
    case back2
    case back3
    case face

    var label: String {
        switch self {
        case .front, .front2, .front3: return "FRONT"
        case .back, .back2, .back3: return "BACK"
        case .face: return "FACE"
        }
    }
}

enum BodyPhotoStore {
    // Decoded thumbnails for the lobby. Loading a JPEG from disk on every
    // SwiftUI body pass would be wasteful; the cache makes it free.
    private static let cache = NSCache<NSString, UIImage>()

    private static var folder: URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let dir = docs.appendingPathComponent("arlasertag/bodies", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static func fileURL(for id: String, kind: BodyPhotoKind) -> URL? {
        let safe = id
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        guard !safe.isEmpty else { return nil }
        return folder?.appendingPathComponent("\(safe)-\(kind.rawValue).jpg")
    }

    private static func key(_ id: String, _ kind: BodyPhotoKind) -> NSString {
        "\(id)-\(kind.rawValue)" as NSString
    }

    // Downscale before writing: the lobby shows thumbnails, the wire copy is
    // smaller still, and the enrolment screen only keeps one copy per shot in
    // memory. A 640 px JPEG is tens of KB, not a camera frame.
    static func downscaled(_ image: UIImage, maxSide: CGFloat = 640) -> UIImage? {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, maxSide / longest)
        let size = CGSize(
            width: max(1, image.size.width * scale),
            height: max(1, image.size.height * scale)
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    static func jpegData(_ image: UIImage, maxSide: CGFloat = 640, quality: CGFloat = 0.6) -> Data? {
        downscaled(image, maxSide: maxSide)?.jpegData(compressionQuality: quality)
    }

    static func save(data: Data, kind: BodyPhotoKind, for id: String) {
        guard let url = fileURL(for: id, kind: kind) else { return }
        do {
            try data.write(to: url, options: [.atomic])
            cache.removeObject(forKey: key(id, kind))
        } catch {
            Diag.log("photo save failed kind=\(kind.rawValue) \(error.localizedDescription)")
        }
    }

    static func save(_ image: UIImage, kind: BodyPhotoKind, for id: String) {
        guard let data = jpegData(image) else {
            Diag.log("photo encode failed kind=\(kind.rawValue)")
            return
        }
        save(data: data, kind: kind, for: id)
    }

    static func load(_ kind: BodyPhotoKind, for id: String) -> UIImage? {
        let cacheKey = key(id, kind)
        if let cached = cache.object(forKey: cacheKey) { return cached }
        guard let url = fileURL(for: id, kind: kind),
              let image = UIImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(image, forKey: cacheKey)
        return image
    }

    static func count(for id: String) -> Int {
        BodyPhotoKind.allCases.filter { load($0, for: id) != nil }.count
    }

    // Which views exist on disk for one player, without decoding any of them.
    // The re-ID gallery uses this to know what it has to embed.
    static func availableKinds(for id: String) -> [BodyPhotoKind] {
        BodyPhotoKind.allCases.filter { kind in
            guard let url = fileURL(for: id, kind: kind) else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    // Fingerprint of one player's photo set: kind, byte size, modification
    // time. A cached embedding is only reused while this string is unchanged,
    // so re-enrolling a player rebuilds their prints and nothing else does.
    static func stamp(for id: String) -> String {
        var parts: [String] = []
        for kind in BodyPhotoKind.allCases {
            guard let url = fileURL(for: id, kind: kind),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { continue }
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            parts.append("\(kind.rawValue):\(size):\(Int(mtime))")
        }
        return parts.joined(separator: "|")
    }
}
