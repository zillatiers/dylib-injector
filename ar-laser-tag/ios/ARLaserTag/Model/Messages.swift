import Foundation
import MultipeerConnectivity
import simd

// Wire protocol. Everything is one Codable envelope so adding fields never
// breaks an older client mid-match.

struct RosterEntry: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var team: Int
    var isHost: Bool
}

struct ScoreEntry: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var kills: Int
    var deaths: Int
}

struct NetMessage: Codable {
    var t: String
    var id: String? = nil
    var name: String? = nil
    var team: Int? = nil
    var isHost: Bool? = nil
    var players: [RosterEntry]? = nil
    var matrix: [Float]? = nil
    var target: String? = nil
    var distance: Float? = nil
    var amount: Int? = nil
    var hp: Int? = nil
    var alive: Bool? = nil
    var by: String? = nil
    var byName: String? = nil
    var remaining: Double? = nil
    var scores: [ScoreEntry]? = nil
    // Body volume this peer wants shots resolved against.
    var body: BodyProfile? = nil
    // Real captured photos of a player, one message per kind: "front",
    // "back", "face". JPEG, already downscaled for the wire.
    var photoKind: String? = nil
    var photo: Data? = nil
    // Pre-round calibration handshake: FROM pointed at TO and compared the
    // pose distance with the person's apparent distance. Optional like every
    // other field, so an older client simply ignores it.
    var fromID: String? = nil
    var toID: String? = nil
    var ok: Bool? = nil
    var errorMetres: Float? = nil
    // Phase E adds a re-ID confidence and a range estimate to a hit request.
    // Optional, so an older host simply resolves the hit by distance as before.
    var confidence: Float? = nil
    var estimatedDistance: Float? = nil

    init(t: String) {
        self.t = t
    }
}

struct DiscoveredGame: Identifiable {
    var id: String { peer.displayName }
    let peer: MCPeerID
    let hostName: String
}

extension simd_float4x4 {
    var floatArray: [Float] {
        [
            columns.0.x, columns.0.y, columns.0.z, columns.0.w,
            columns.1.x, columns.1.y, columns.1.z, columns.1.w,
            columns.2.x, columns.2.y, columns.2.z, columns.2.w,
            columns.3.x, columns.3.y, columns.3.z, columns.3.w,
        ]
    }

    init?(floats: [Float]) {
        guard floats.count == 16 else { return nil }
        self.init(columns: (
            SIMD4<Float>(floats[0], floats[1], floats[2], floats[3]),
            SIMD4<Float>(floats[4], floats[5], floats[6], floats[7]),
            SIMD4<Float>(floats[8], floats[9], floats[10], floats[11]),
            SIMD4<Float>(floats[12], floats[13], floats[14], floats[15])
        ))
    }
}
