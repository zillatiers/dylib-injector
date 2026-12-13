import Foundation
import MultipeerConnectivity
import Combine
import simd

// MultipeerConnectivity transport for the shared match.
//
// Host model: the host advertises, clients browse and connect. The host relays
// every message to every other peer, so a star topology behaves like a mesh.
// Two payload kinds share one channel and are distinguished by the first byte:
//   0x01 JSON NetMessage
//   0x02 raw ARCollaborationData (shared AR frame sync for ARKit)
let laserTagServiceType = "arlasertag"

final class Connectivity: NSObject, ObservableObject {
    @Published var discovered: [DiscoveredGame] = []
    @Published var connectedPeers: [MCPeerID] = []
    @Published var isAdvertising = false
    @Published var isBrowsing = false

    var onMessage: ((NetMessage, String?) -> Void)?
    var onCollaborationData: ((Data) -> Void)?
    var onPeersChanged: (() -> Void)?
    var onConnectedToHost: (() -> Void)?

    private var peerID: MCPeerID?
    private var session: MCSession?
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private var relay = false
    private var loggedCollabPeers = Set<String>()

    // MARK: lifecycle

    func start(displayName: String, hosting: Bool) {
        stopAll()

        let safeName = displayName.isEmpty ? "player" : displayName
        let suffix = String(UUID().uuidString.prefix(4))
        let peer = MCPeerID(displayName: "\(safeName)-\(suffix)")
        peerID = peer
        Diag.log("net start hosting=\(hosting) peer=\(peer.displayName)")

        let newSession = MCSession(peer: peer, securityIdentity: nil, encryptionPreference: .required)
        newSession.delegate = self
        session = newSession
        relay = hosting

        if hosting {
            let adv = MCNearbyServiceAdvertiser(
                peer: peer,
                discoveryInfo: ["name": safeName],
                serviceType: laserTagServiceType
            )
            adv.delegate = self
            adv.startAdvertisingPeer()
            advertiser = adv
            isAdvertising = true
        } else {
            let br = MCNearbyServiceBrowser(peer: peer, serviceType: laserTagServiceType)
            br.delegate = self
            br.startBrowsingForPeers()
            browser = br
            isBrowsing = true
        }
    }

    func stopAll() {
        Diag.log("net stop")
        advertiser?.stopAdvertisingPeer()
        browser?.stopBrowsingForPeers()
        session?.disconnect()
        advertiser = nil
        browser = nil
        session = nil
        peerID = nil
        relay = false
        isAdvertising = false
        isBrowsing = false
        discovered = []
        connectedPeers = []
        loggedCollabPeers = []
    }

    // MARK: sending

    func send(_ msg: NetMessage, reliable: Bool = true) {
        guard let session, !session.connectedPeers.isEmpty else { return }
        guard let data = try? JSONEncoder().encode(msg) else { return }
        var payload = Data([0x01])
        payload.append(data)
        try? session.send(payload, toPeers: session.connectedPeers, with: reliable ? .reliable : .unreliable)
    }

    func sendCollaboration(_ data: Data, reliable: Bool = true) {
        guard let session, !session.connectedPeers.isEmpty else { return }
        var payload = Data([0x02])
        payload.append(data)
        // Critical packets (world merge) must arrive intact. Routine sync rides
        // unreliable so it never queues ahead of pose/hit traffic on a busy link.
        try? session.send(payload, toPeers: session.connectedPeers, with: reliable ? .reliable : .unreliable)
    }

    func join(_ game: DiscoveredGame) {
        guard let browser, let session else { return }
        Diag.log("net join invite \(game.hostName)")
        browser.invitePeer(game.peer, to: session, withContext: nil, timeout: 15)
    }

    private func rebroadcast(_ data: Data, except peer: MCPeerID, reliable: Bool) {
        guard relay, let session else { return }
        let others = session.connectedPeers.filter { $0 != peer }
        guard !others.isEmpty else { return }
        try? session.send(data, toPeers: others, with: reliable ? .reliable : .unreliable)
    }
}

// MARK: - MCSessionDelegate

extension Connectivity: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        Diag.log("peer \(peerID.displayName) state \(state.rawValue)")
        DispatchQueue.main.async {
            self.connectedPeers = session.connectedPeers
            if state == .connected, !self.relay {
                self.onConnectedToHost?()
            }
            self.onPeersChanged?()
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard let kind = data.first else { return }
        let body = Data(data.dropFirst())
        switch kind {
        case 0x01:
            guard let msg = try? JSONDecoder().decode(NetMessage.self, from: body) else { return }
            // Poses are as load-bearing as hits now: a relay that drops them
            // turns the far side of a three-player match invisible.
            self.rebroadcast(data, except: peerID, reliable: true)
            DispatchQueue.main.async {
                self.onMessage?(msg, peerID.displayName)
            }
        case 0x02:
            if !self.loggedCollabPeers.contains(peerID.displayName) {
                self.loggedCollabPeers.insert(peerID.displayName)
                Diag.log("collab first packet from \(peerID.displayName) \(body.count)B")
            }
            self.rebroadcast(data, except: peerID, reliable: true)
            DispatchQueue.main.async {
                self.onCollaborationData?(body)
            }
        default:
            break
        }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

// MARK: - Advertiser (host side)

extension Connectivity: MCNearbyServiceAdvertiserDelegate {
    func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        guard let session else {
            invitationHandler(false, nil)
            return
        }
        invitationHandler(true, session)
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        print("advertise error: \(error.localizedDescription)")
    }
}

// MARK: - Browser (client side)

extension Connectivity: MCNearbyServiceBrowserDelegate {
    func browser(
        _ browser: MCNearbyServiceBrowser,
        foundPeer peerID: MCPeerID,
        withDiscoveryInfo info: [String: String]?
    ) {
        let name = info?["name"] ?? peerID.displayName
        DispatchQueue.main.async {
            if !self.discovered.contains(where: { $0.peer == peerID }) {
                self.discovered.append(DiscoveredGame(peer: peerID, hostName: name))
            }
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        DispatchQueue.main.async {
            self.discovered.removeAll { $0.peer == peerID }
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        print("browse error: \(error.localizedDescription)")
    }
}
