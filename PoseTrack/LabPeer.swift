import AVFoundation
import CryptoKit
import Foundation
import MultipeerConnectivity

struct LabMessage: Codable {
    var kind: String
    var id: UUID? = nil
    var a: Double? = nil
    var b: Double? = nil
    var c: Double? = nil
    var code: String? = nil
}

enum LabClock {
    static func captureHostTime(_ pts: CMTime,clock: CMClock?) -> Double? {
        guard pts.isNumeric, let clock else { return nil }
        let result = CMSyncConvertTime(pts,from:clock,to:CMClockGetHostTimeClock())
        return result.isNumeric && result.seconds.isFinite ? result.seconds : nil
    }
    static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    // NTP-style estimate: remote minus local, and network round-trip excluding remote processing.
    static func estimate(_ t0: Double, _ t1: Double, _ t2: Double, _ t3: Double) -> (offset: Double, rtt: Double)? {
        let rtt = (t3 - t0) - (t2 - t1)
        guard [t0,t1,t2,t3,rtt].allSatisfy({ $0.isFinite }), t3 >= t0, t2 >= t1, rtt >= 0, rtt < 0.25 else { return nil }
        return (((t1-t0)+(t2-t3))/2, rtt)
    }
}

final class LabPeer: NSObject, MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate {
    private let service = "pose-sync-lab"
    private let identity = MCPeerID(displayName: "PoseLab-" + String(UUID().uuidString.prefix(8)))
    private lazy var link = MCSession(peer: identity, securityIdentity: nil, encryptionPreference: .required)
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private var attempt: MCPeerID?
    private var pairing = ""
    private var nonce: UUID?
    private var peer: MCPeerID?
    private func token(_ role: String, _ nonce: UUID, to p: MCPeerID) -> String {
        let names = isHost ? [identity.displayName,p.displayName] : [p.displayName,identity.displayName]
        let material = ([role,nonce.uuidString] + names).joined(separator:"|")
        return HMAC<SHA256>.authenticationCode(for:Data(material.utf8),using:SymmetricKey(data:Data(pairing.utf8)))
            .map { String(format:"%02x",$0) }.joined()
    }
    private var lookup: String {
        SHA256.hash(data:Data(("pose-sync|" + pairing).utf8)).prefix(8).map { String(format:"%02x",$0) }.joined()
    }
    var onReady: ((Bool) -> Void)?
    var onDiscovery: (() -> Void)?
    var onMessage: ((LabMessage) -> Void)?
    var onError: ((String) -> Void)?
    var onPreview: ((Data) -> Void)?
    private static let previewMagic = Data("PTPV1".utf8)
    static let previewLimit = 48 * 1024
    // Called synchronously on the main thread while the temporary resource is still valid.
    var onFile: ((String, URL) -> Void)?
    private var isHost = false

    func host(code: String) {
        reset(); isHost = true; pairing = code
        link.delegate = self
        advertiser = MCNearbyServiceAdvertiser(peer: identity, discoveryInfo: ["role":"mac","lookup":lookup], serviceType: service)
        advertiser?.delegate = self
        advertiser?.startAdvertisingPeer()
    }
    func join(code: String) {
        reset(); isHost = false; pairing = code.uppercased()
        link.delegate = self
        browser = MCNearbyServiceBrowser(peer: identity, serviceType: service)
        browser?.delegate = self
        browser?.startBrowsingForPeers()
    }
    func reset() {
        advertiser?.stopAdvertisingPeer(); advertiser = nil
        browser?.stopBrowsingForPeers(); browser = nil
        peer = nil; attempt = nil; pairing = ""; nonce = nil
        link.disconnect(); link = MCSession(peer: identity, securityIdentity: nil, encryptionPreference: .required)
    }
    @discardableResult
    func send(_ message: LabMessage) -> Bool {
        guard let peer else { return false }
        return send(message, to: peer)
    }
    private func send(_ message: LabMessage, to: MCPeerID) -> Bool {
        do { try link.send(JSONEncoder().encode(message), toPeers: [to], with: .reliable); return true }
        catch { onError?("送信できませんでした"); return false }
    }
    func sendPreview(_ jpeg: Data) {
        guard !isHost, let peer, !jpeg.isEmpty, jpeg.count <= Self.previewLimit else { return }
        var packet = Self.previewMagic
        packet.append(jpeg)
        try? link.send(packet, toPeers: [peer], with: .unreliable)
    }
    func share(_ url: URL, name: String) {
        guard let peer else { return }
        link.sendResource(at: url, withName: name, toPeer: peer) { [weak self] error in
            if error != nil { DispatchQueue.main.async { self?.onError?("ファイル転送失敗。元データは撮影端末に保存されています。") } }
        }
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer p: MCPeerID,
                    withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        DispatchQueue.main.async {
            guard self.advertiser === advertiser, self.attempt == nil, self.peer == nil else { invitationHandler(false,nil); return }
            self.attempt = p; invitationHandler(true,self.link)
        }
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async {
            guard self.advertiser === advertiser else { return }
            self.onError?("Macの接続待ちを開始できませんでした。Macのローカルネットワーク許可を確認してください。")
        }
    }
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer p: MCPeerID, withDiscoveryInfo info: [String : String]?) {
        DispatchQueue.main.async {
            guard self.browser === browser, info?["role"] == "mac", info?["lookup"] == self.lookup, self.attempt == nil else { return }
            self.attempt = p
            self.onDiscovery?()
            browser.invitePeer(p, to: self.link, withContext: nil, timeout: 10)
        }
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async {
            guard self.browser === browser else { return }
            self.onError?("Macを検索できません。設定のローカルネットワークの許可を確認してください。")
        }
    }
    func session(_ session: MCSession, peer p: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            guard session === self.link, self.attempt == p else { return }
            if state == .connected && !self.isHost {
                let nonce = UUID()
                self.nonce = nonce
                _ = self.send(.init(kind:"hello",id:nonce,code:self.token("phone",nonce,to:p)),to:p)
            } else if state == .notConnected {
                self.reset(); self.onReady?(false)
            }
        }
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer p: MCPeerID) {
        if data.starts(with: Self.previewMagic) {
            guard data.count > Self.previewMagic.count, data.count <= Self.previewLimit + Self.previewMagic.count else { return }
            DispatchQueue.main.async {
                guard session === self.link, self.isHost, p == self.peer else { return }
                self.onPreview?(Data(data.dropFirst(Self.previewMagic.count)))
            }
            return
        }
        guard data.count <= 2048, let m = try? JSONDecoder().decode(LabMessage.self, from: data) else { return }
        DispatchQueue.main.async {
            guard session === self.link, self.attempt == p else { return }
            if self.peer == nil {
                if self.isHost {
                    guard m.kind == "hello", let nonce = m.id, !self.pairing.isEmpty, m.code == self.token("phone",nonce,to:p) else {
                        self.reset(); self.onError?("接続コードが違います。新しいコードでやり直してください。"); return
                    }
                    guard self.send(.init(kind:"accepted",id:nonce,code:self.token("mac",nonce,to:p)),to:p) else { self.reset(); return }
                    self.advertiser?.stopAdvertisingPeer()
                } else {
                    guard m.kind == "accepted", let nonce = self.nonce, nonce == m.id,
                          m.code == self.token("mac",nonce,to:p) else { self.reset(); self.onError?("Macの接続確認に失敗しました"); return }
                    self.browser?.stopBrowsingForPeers()
                }
                self.peer = p; self.pairing = ""; self.onReady?(true)
                return
            }
            guard self.peer == p else { return }
            self.onMessage?(m)
        }
    }
    func session(_ session: MCSession, didReceive stream: InputStream, withName n: String, fromPeer p: MCPeerID) { stream.close() }
    func session(_ session: MCSession, didStartReceivingResourceWithName n: String, fromPeer p: MCPeerID, with progress: Progress) {
        DispatchQueue.main.async {
            guard session === self.link, self.isHost, self.peer == p, progress.totalUnitCount <= 512_000_000 else { progress.cancel(); return }
        }
    }
    func session(_ session: MCSession, didFinishReceivingResourceWithName n: String, fromPeer p: MCPeerID, at localURL: URL?, withError error: Error?) {
        guard error == nil, let localURL else { return }
        let deliver = {
            guard session === self.link, self.isHost, self.peer == p else { return }
            self.onFile?(n,localURL)
        }
        if Thread.isMainThread { deliver() } else { DispatchQueue.main.sync(execute: deliver) }
    }
}
