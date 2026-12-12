import Foundation

// Breadcrumb log for field debugging. One short line per connection/match
// lifecycle event (never per frame). Lives in Documents/arlasertag.log, which
// is visible in Files > On My iPad > AR Laser Tag. If the app dies during a
// host/join flow, the last line says how far it got.
enum Diag {
    private static let queue = DispatchQueue(label: "arlasertag.diag")

    private static var url: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("arlasertag.log")
    }

    static func log(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        queue.async {
            guard let url else { return }
            let entry = "[\(stamp)] \(line)\n"
            guard let data = entry.data(using: .utf8) else { return }

            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url, options: [.atomic])
            }

            // Keep the file bounded; roll to the last 128 KB when it grows.
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? Int, size > 256 * 1024,
               let contents = try? String(contentsOf: url, encoding: .utf8) {
                try? String(contents.suffix(128 * 1024)).write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }
}
