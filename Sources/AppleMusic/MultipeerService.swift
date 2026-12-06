import Foundation
import MultipeerConnectivity
import UIKit
import CryptoKit

/// 같은 WiFi/근거리의 두 기기를 자동으로 찾아 연결하고, Packet 을 주고받는다.
///
/// 연결 정책
/// - **페어링 코드(PIN)**: 사용자가 두 기기에 같은 코드를 입력하면 그 코드끼리만 연결된다.
/// - **역할 페어링**: player ↔ remote 처럼 역할이 서로 보완될 때만 연결
/// - **초대 방향**: 리모컨(remote)이 플레이어(player)를 초대 (이중 초대 방지)
/// - **자동 재연결**: 끊기면 탐색을 재시작 (연결 핸드셰이크 중에는 탐색·재초대 중단)
final class MultipeerService: NSObject, ObservableObject {

    @Published var isConnected: Bool = false
    @Published var connectedPeerNames: [String] = []
    @Published var statusDetail: String = "대기 중"
    @Published var startFailed: Bool = false
    @Published var nearbyMatchCount: Int = 0
    /// 지금 쓰는 전송 경로: "LAN(TCP)" 직접 연결 / "Multipeer" / "" (연결 없음)
    @Published var transportName: String = ""
    /// LAN 직접 연결의 진단 상태 문구 (진단 화면 표시용)
    @Published var lanStatus: String = ""
    /// 상대 기기 앱의 빌드 번호 (핑/퐁으로 받음)
    @Published var peerBuild: String?
    /// 같은 LAN 의 직접 TCP 연결 (Network.framework). 가능하면 우선 사용하고 Multipeer 는 폴백.
    private let lan = LANTransport()
    /// 리모컨: 마지막 왕복 지연(ms). 플레이어의 메인 스레드 처리 시간까지 포함한다.
    @Published var rttMs: Double?
    /// 지연·트래픽 요약(메뉴 표시용)
    @Published var netSummaryLines: [String] = []

    private var discoveredMatches = Set<MCPeerID>()
    /// 초대를 보냈거나 핸드셰이크 중인 피어 (중복 초대·탐색 재시작으로 인한 크래시 방지)
    private var pendingPeers = Set<MCPeerID>()

    var onCommand: ((CommandMessage) -> Void)?
    var onNowPlaying: ((NowPlayingMessage) -> Void)?
    var onPosition: ((PlaybackPosition) -> Void)?
    var onLibrary: ((LibraryListMessage) -> Void)?
    var onAck: ((AckMessage) -> Void)?
    var onThumbs: (([ThumbEntry]) -> Void)?
    var onQueue: ((QueueMessage) -> Void)?
    var onArtwork: ((ArtworkMessage) -> Void)?
    var onLog: (([String]) -> Void)?
    var onFavorite: ((FavoriteState) -> Void)?
    var onFavoriteSet: ((FavoriteSetMessage) -> Void)?

    private let serviceType = "ammusic-rc"
    private let myPeerID = MCPeerID(
        displayName: "\(UIDevice.current.name)#\(String(UUID().uuidString.prefix(4)))")
    private var session: MCSession!
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    /// 멈춘 뒤 정리를 기다리는 광고자·브라우저 (restartDiscovery 참고)
    private var retiredDiscovery: [NSObject] = []
    private var discoveryRestartPending = false

    private var myRole: DeviceRole = .unset
    private var myCode: String = ""
    private var pairToken: String = ""

    private var tokenContext: Data { Data(pairToken.utf8) }
    private var inviteRetryTimer: Timer?
    private var inviteRetryAttempts = 0

    /// 탐색·광고가 돌아가는 중인지
    var isActive: Bool {
        myRole != .unset && advertiser != nil && browser != nil
    }

    private var isHandshaking: Bool { !pendingPeers.isEmpty }

    override init() {
        super.init()
        makeSession()
        lan.onReady = { [weak self] _ in
            self?.runOnMain {
                self?.updateConnectionStateOnMain()
                self?.setStatusOnMain("연결됨 (LAN 직접 연결)", failed: false)
            }
        }
        lan.onClosed = { [weak self] in
            self?.runOnMain {
                self?.updateConnectionStateOnMain()
                if self?.isConnected == false { self?.setStatusOnMain("상대 기기 검색 중…", failed: false) }
            }
        }
        lan.onData = { [weak self] data in self?.handleIncoming(data) }
        lan.onStatus = { [weak self] text in self?.runOnMain { self?.lanStatus = text } }
    }

    private func makeSession() {
        session = MCSession(peer: myPeerID,
                            securityIdentity: nil,
                            encryptionPreference: .required)
        session.delegate = self
    }

    private func makeToken(code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "ptp-v1-default" }
        let digest = SHA256.hash(data: Data("ptp-v1:\(trimmed)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "ptp-v1-" + String(hex.prefix(16))
    }

    // MARK: - 시작/정지

    func start(role: DeviceRole, code: String) {
        runOnMain { self.startOnMain(role: role, code: code) }
    }

    private func startOnMain(role: DeviceRole, code: String) {
        stopOnMain()
        makeSession()
        myRole = role
        myCode = code
        pairToken = makeToken(code: code)
        pendingPeers.removeAll()
        setStatusOnMain("상대 기기 검색 중…", failed: false)
        lan.start(role: role, code: code, deviceName: UIDevice.current.name)

        makeDiscovery()
        updateConnectionStateOnMain()
        startInviteRetries()
    }

    func stop() {
        runOnMain { self.stopOnMain() }
    }

    private func stopOnMain() {
        lan.stop()
        stopInviteRetries()
        retireDiscovery()
        session.disconnect()
        myRole = .unset
        discoveredMatches.removeAll()
        pendingPeers.removeAll()
        statusDetail = "대기 중"
        startFailed = false
        nearbyMatchCount = 0
        connectedPeerNames = []
        isConnected = false
    }

    func rescan() {
        runOnMain {
            guard self.myRole != .unset else { return }
            self.lan.restart()
            guard !self.isHandshaking else { return }
            self.discoveredMatches.removeAll()
            self.pendingPeers.removeAll()
            self.nearbyMatchCount = 0
            if self.advertiser == nil || self.browser == nil {
                self.startOnMain(role: self.myRole, code: self.myCode)
            } else {
                self.setStatusOnMain("다시 검색 중…", failed: false)
                self.restartDiscovery()
                self.startInviteRetries()
            }
        }
    }

    /// 백그라운드에 오래 있다 돌아왔을 때: LAN 연결과 광고·탐색을 새로 만든다.
    /// 멈춘 동안 소켓이 죽었어도 "연결됨"으로 남아 있거나, 광고(listener)가 시스템에 의해 걷혀도 객체만 남아 있을 수 있어서
    /// `wakeUp()` 의 "끊겨 있을 때만" 조건으로는 복구되지 않는다. Multipeer 연결은 그대로 둔다.
    /// LAN 광고가 올라와 있는지(점검 주기 판단용)
    var lanIsReady: Bool { lan.isReady }

    func refreshLANAfterBackground() {
        runOnMain {
            guard self.myRole != .unset else { return }
            if self.myRole == .player, self.lan.isReady {
                // 리모컨이 이미 붙어 있으면 연결은 두고 광고만 새로 올린다(죽은 연결은 리모컨 쪽이 감지해 다시 붙는다)
                AppLog.shared.add("LAN", "백그라운드에서 돌아옴 — 연결은 유지하고 광고만 새로 등록")
                self.lan.refreshListenerOnly()
                return
            }
            AppLog.shared.add("LAN", "백그라운드에서 돌아옴 — LAN 연결을 새로 시작")
            self.lan.restart()
        }
    }

    func wakeUp() {
        runOnMain {
            guard self.myRole != .unset else { return }
            self.lan.wakeUp()
            guard self.session.connectedPeers.isEmpty else { return }
            guard !self.isHandshaking else { return }

            self.setStatusOnMain("다시 연결 중…", failed: false)
            if self.advertiser == nil || self.browser == nil {
                self.startOnMain(role: self.myRole, code: self.myCode)
                return
            }
            self.restartDiscovery()
            self.startInviteRetries()
        }
    }

    /// Multipeer / LAN 어느 경로로 오든 같은 곳에서 해석해 콜백으로 넘긴다.
    /// 해석(JSON 디코딩)은 순서를 지키는 별도 큐에서 하고, 콜백만 메인에서 부른다.
    /// 곡 1만 개 목록처럼 큰 패킷을 메인 스레드에서 해석하면 화면이 멈춘 것처럼 보인다.
    private let decodeQueue = DispatchQueue(label: "ptp.decode", qos: .userInitiated)

    private func handleIncoming(_ data: Data) {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            let start = CFAbsoluteTimeGetCurrent()
            guard let packet = try? JSONDecoder().decode(Packet.self, from: data) else { return }
            if data.count > 100_000 {   // 큰 패킷만 기록: 느릴 때 크기와 해석 시간으로 원인을 가린다
                let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
                AppLog.shared.add("수신", "큰 패킷 \(packet.kind) \(data.count / 1024)KB · 해석 \(ms)ms")
            }
            self.dispatch(packet, bytes: data.count)
        }
    }

    private func dispatch(_ packet: Packet, bytes: Int) {
        runOnMain {
            Self.record(&self.inStats, kind: packet.kind, bytes: bytes)
            if let b = packet.build, b != self.peerBuild { self.peerBuild = b }
            if let t = packet.ping { self.send(Packet(pong: t, build: AppInfo.build), reliable: false) }
            if let t = packet.pong { self.handlePong(t) }
            if let cmd = packet.command { self.onCommand?(cmd) }
            if let np = packet.nowPlaying { self.onNowPlaying?(np) }
            if let pos = packet.position { self.onPosition?(pos) }
            if let lib = packet.library { self.onLibrary?(lib) }
            if let ack = packet.ack { self.onAck?(ack) }
            if let t = packet.thumbs { self.onThumbs?(t) }
            if let q = packet.queue { self.onQueue?(q) }
            if let a = packet.artwork { self.onArtwork?(a) }
            if let l = packet.log { self.onLog?(l) }
            if let f = packet.favorite { self.onFavorite?(f) }
            if let f = packet.favoriteSet { self.onFavoriteSet?(f) }
        }
    }

    /// reliable == false 는 '최신값만 의미 있는' 작은 패킷(진행 위치·볼륨 중간값·핑)용.
    /// 유실돼도 곧 다음 값이 오므로, 재전송 대기로 뒤따르는 명령이 막히지 않는다.
    func send(_ packet: Packet, reliable: Bool = true) {
        runOnMain {
            guard let data = try? JSONEncoder().encode(packet) else { return }
            // 1순위: LAN 직접 연결 (TCP 라 reliable 여부와 무관하게 순서대로 전달됨)
            if self.lan.send(data) {
                Self.record(&self.outStats, kind: packet.kind, bytes: data.count)
                return
            }
            // 폴백: Multipeer
            guard !self.session.connectedPeers.isEmpty else { return }
            do {
                try self.session.send(data, toPeers: self.session.connectedPeers,
                                      with: reliable ? .reliable : .unreliable)
                Self.record(&self.outStats, kind: packet.kind, bytes: data.count)
            } catch {
                AppLog.shared.add("MP", "send 실패: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - 통신 측정 (지연 · 트래픽)

    private struct Stat { var count = 0; var bytes = 0; var maxBytes = 0 }
    private var outStats: [String: Stat] = [:]
    private var inStats: [String: Stat] = [:]
    private var statsWindowStart = Date()
    private var rttSamples: [Double] = []
    private var pingTimer: Timer?

    private static func record(_ stats: inout [String: Stat], kind: String, bytes: Int) {
        var s = stats[kind] ?? Stat()
        s.count += 1; s.bytes += bytes; s.maxBytes = max(s.maxBytes, bytes)
        stats[kind] = s
    }

    /// 리모컨만 2초마다 핑을 보낸다(unreliable). 플레이어는 받는 즉시 pong 으로 돌려준다.
    private func startPingIfNeeded() {
        guard myRole == .remote, pingTimer == nil else { return }
        let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.isConnected else { return }
            self.send(Packet(ping: CFAbsoluteTimeGetCurrent(), build: AppInfo.build), reliable: false)
        }
        RunLoop.main.add(t, forMode: .common)
        pingTimer = t
    }

    private func stopPing() {
        pingTimer?.invalidate()
        pingTimer = nil
        peerBuild = nil
        rttMs = nil
        rttSamples.removeAll()
        netSummaryLines = []
    }

    private func handlePong(_ sent: Double) {
        let ms = (CFAbsoluteTimeGetCurrent() - sent) * 1000
        guard ms >= 0, ms < 10_000 else { return }
        rttMs = ms
        rttSamples.append(ms)
        if rttSamples.count > 15 { rttSamples.removeFirst() }
        refreshSummary()
    }

    private func refreshSummary() {
        let elapsed = max(1, Date().timeIntervalSince(statsWindowStart))
        let avg = rttSamples.reduce(0, +) / Double(max(1, rttSamples.count))
        let worst = rttSamples.max() ?? 0
        func kb(_ b: Int) -> String { String(format: "%.1f", Double(b) / 1024) }
        let outB = outStats.values.reduce(0) { $0 + $1.bytes }
        let inB = inStats.values.reduce(0) { $0 + $1.bytes }
        func top(_ s: [String: Stat]) -> String {
            s.sorted { $0.value.bytes > $1.value.bytes }.prefix(3)
                .map { "\($0.key) \(kb($0.value.bytes))KB×\($0.value.count)(최대 \(kb($0.value.maxBytes))KB)" }
                .joined(separator: ", ")
        }
        var lines = ["경로: \(transportName.isEmpty ? "-" : transportName)",
                     String(format: "지연 %.0fms · 평균 %.0f · 최악 %.0f", rttMs ?? 0, avg, worst),
                     "송신 \(kb(Int(Double(outB) / elapsed)))KB/s · 수신 \(kb(Int(Double(inB) / elapsed)))KB/s"]
        if !outStats.isEmpty { lines.append("송신 상위: " + top(outStats)) }
        if !inStats.isEmpty { lines.append("수신 상위: " + top(inStats)) }
        netSummaryLines = lines
        #if DEBUG
        print("[MP-STAT] " + lines.joined(separator: " | "))
        #endif
        // 20초마다 창을 새로 시작해 최근 상태를 반영
        if elapsed >= 20 {
            outStats = [:]; inStats = [:]; statsWindowStart = Date()
        }
    }

    // MARK: - 내부

    private func isComplementaryRole(_ otherRole: String?) -> Bool {
        switch myRole {
        case .player: return otherRole == DeviceRole.remote.rawValue
        case .remote: return otherRole == DeviceRole.player.rawValue
        case .unset:  return false
        }
    }

    private func inviteIfNeeded(_ peerID: MCPeerID) {
        guard myRole == .remote else { return }
        guard !session.connectedPeers.contains(peerID) else { return }
        guard !pendingPeers.contains(peerID) else { return }
        pendingPeers.insert(peerID)
        browser?.invitePeer(peerID, to: session, withContext: tokenContext, timeout: 20)
        // 초대 후 응답이 없으면 pending 이 영구 잠기는 것을 방지
        DispatchQueue.main.asyncAfter(deadline: .now() + 22) { [weak self] in
            guard let self else { return }
            guard !self.session.connectedPeers.contains(peerID) else { return }
            self.pendingPeers.remove(peerID)
            if self.myRole == .remote, self.session.connectedPeers.isEmpty {
                self.startInviteRetries()
            }
        }
    }

    private func scheduleRediscovery() {
        let delay: TimeInterval =
            UIApplication.shared.applicationState == .active ? 0.5 : 1.5
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.myRole != .unset else { return }
            guard self.session.connectedPeers.isEmpty, !self.lan.isReady else { return }
            guard !self.isHandshaking else { return }
            self.pendingPeers.removeAll()
            self.restartDiscovery()
            self.startInviteRetries()
        }
    }

    private func startInviteRetries() {
        stopInviteRetries()
        guard myRole == .remote else { return }

        inviteRetryAttempts = 0
        inviteRetryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            self.runOnMain {
                guard self.myRole != .unset else {
                    timer.invalidate()
                    return
                }
                if !self.session.connectedPeers.isEmpty || self.lan.isReady {
                    self.stopInviteRetries()
                    return
                }
                if self.isHandshaking { return }

                self.inviteRetryAttempts += 1
                if self.inviteRetryAttempts > 15 {
                    timer.invalidate()
                    return
                }
                for peer in self.discoveredMatches {
                    self.inviteIfNeeded(peer)
                }
                if self.inviteRetryAttempts % 4 == 0, !self.isHandshaking {
                    self.restartDiscovery()
                }
            }
        }
        if let inviteRetryTimer {
            RunLoop.main.add(inviteRetryTimer, forMode: .common)
        }
    }

    private func stopInviteRetries() {
        inviteRetryTimer?.invalidate()
        inviteRetryTimer = nil
    }

    /// 검색을 다시 시작한다.
    ///
    /// 같은 MCNearbyServiceBrowser 를 stop 직후 바로 start 하거나, stop 한 객체를 곧바로 해제하면
    /// CFNetwork 의 `_BrowserCancel` → `CFRunLoopSourceInvalidate` 에서
    /// `_CFAssertMismatchedTypeID` 크래시(EXC_BREAKPOINT)가 난다.
    /// 그래서 기존 객체는 정리될 때까지 붙잡아 두고, 잠시 뒤 새 객체로 시작한다.
    private func restartDiscovery() {
        guard !isHandshaking, !discoveryRestartPending else { return }
        retireDiscovery()
        discoveryRestartPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.discoveryRestartPending = false
            guard self.myRole != .unset, self.advertiser == nil, self.browser == nil else { return }
            self.makeDiscovery()
            self.updateConnectionStateOnMain()
        }
    }

    /// 현재 역할·토큰으로 광고자와 브라우저를 새로 만들어 시작한다.
    private func makeDiscovery() {
        let info = ["token": pairToken, "role": myRole.rawValue]
        advertiser = MCNearbyServiceAdvertiser(peer: myPeerID,
                                               discoveryInfo: info,
                                               serviceType: serviceType)
        advertiser?.delegate = self
        advertiser?.startAdvertisingPeer()

        browser = MCNearbyServiceBrowser(peer: myPeerID, serviceType: serviceType)
        browser?.delegate = self
        browser?.startBrowsingForPeers()
    }

    /// 광고자·브라우저를 멈추고, 내부 정리가 끝나도록 몇 초 동안 붙잡아 둔 뒤 해제한다.
    private func retireDiscovery() {
        var retired: [NSObject] = []
        if let advertiser {
            advertiser.delegate = nil
            advertiser.stopAdvertisingPeer()
            retired.append(advertiser)
        }
        if let browser {
            browser.delegate = nil
            browser.stopBrowsingForPeers()
            retired.append(browser)
        }
        advertiser = nil
        browser = nil
        guard !retired.isEmpty else { return }
        retiredDiscovery.append(contentsOf: retired)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.retiredDiscovery.removeAll { old in retired.contains { $0 === old } }
        }
    }

    private func updateConnectionStateOnMain() {
        let mcPeers = session.connectedPeers.map {
            $0.displayName.components(separatedBy: "#").first ?? $0.displayName
        }
        var peers = mcPeers
        if peers.isEmpty, lan.isReady, let n = lan.peerName { peers = [n] }
        connectedPeerNames = peers
        isConnected = !peers.isEmpty
        transportName = lan.isReady ? "LAN(TCP)" : (!mcPeers.isEmpty ? "Multipeer" : "")
        if isConnected { startPingIfNeeded() } else { stopPing() }
    }

    private func setStatusOnMain(_ text: String, failed: Bool, matches: Int? = nil) {
        statusDetail = text
        startFailed = failed
        if let m = matches { nearbyMatchCount = m }
    }

    private func runOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() }
        else { DispatchQueue.main.async(execute: block) }
    }
}

// MARK: - MCSessionDelegate

extension MultipeerService: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        runOnMain { [weak self] in
            guard let self else { return }
            switch state {
            case .connecting:
                self.pendingPeers.insert(peerID)
                self.stopInviteRetries()
                self.setStatusOnMain("연결 중…", failed: false)
            case .connected:
                self.pendingPeers.remove(peerID)
                self.discoveredMatches.remove(peerID)
                self.stopInviteRetries()
                self.updateConnectionStateOnMain()
                self.setStatusOnMain("연결됨", failed: false, matches: self.discoveredMatches.count)
            case .notConnected:
                self.pendingPeers.remove(peerID)
                self.updateConnectionStateOnMain()
                self.setStatusOnMain(
                    self.myRole == .unset ? "대기 중" : "상대 기기 검색 중…",
                    failed: false
                )
                if self.myRole == .remote, !self.isHandshaking {
                    self.startInviteRetries()
                }
                self.scheduleRediscovery()
            @unknown default:
                break
            }
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        handleIncoming(data)
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

// MARK: - Advertiser

extension MultipeerService: MCNearbyServiceAdvertiserDelegate {
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser,
                    didReceiveInvitationFromPeer peerID: MCPeerID,
                    withContext context: Data?,
                    invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        let token = context.flatMap { String(data: $0, encoding: .utf8) }
        let accept = (token == pairToken)
        runOnMain {
            if accept { self.pendingPeers.insert(peerID) }
            invitationHandler(accept, accept ? self.session : nil)
        }
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser,
                    didNotStartAdvertisingPeer error: Error) {
        print("[MP] advertise 시작 실패: \(error)")
        runOnMain {
            self.setStatusOnMain(
                "로컬 네트워크 권한을 확인하세요 (설정 > 개인정보 보호 > 로컬 네트워크)",
                failed: true
            )
        }
    }
}

// MARK: - Browser

extension MultipeerService: MCNearbyServiceBrowserDelegate {
    func browser(_ browser: MCNearbyServiceBrowser,
                 foundPeer peerID: MCPeerID,
                 withDiscoveryInfo info: [String: String]?) {
        runOnMain {
            let sameApp = (info?["token"] != nil)
            guard info?["token"] == self.pairToken else {
                if sameApp {
                    self.setStatusOnMain(
                        "다른 페어링 코드의 기기를 발견함 (코드를 동일하게 맞추세요)",
                        failed: false
                    )
                }
                return
            }
            guard self.isComplementaryRole(info?["role"]) else {
                self.setStatusOnMain(
                    "같은 역할의 기기를 발견함 (한쪽은 '음악 재생', 다른쪽은 '리모컨'을 고르세요)",
                    failed: false
                )
                return
            }
            self.discoveredMatches.insert(peerID)
            self.setStatusOnMain(
                "상대 기기 발견 — 연결 시도 중…",
                failed: false,
                matches: self.discoveredMatches.count
            )
            self.inviteIfNeeded(peerID)
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        runOnMain {
            self.discoveredMatches.remove(peerID)
            if !self.isHandshaking {
                self.pendingPeers.remove(peerID)
            }
            self.updateConnectionStateOnMain()
            let stillConnected = !self.session.connectedPeers.isEmpty
            self.setStatusOnMain(
                stillConnected ? "연결됨" : "상대 기기 검색 중…",
                failed: false,
                matches: self.discoveredMatches.count
            )
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        print("[MP] browse 시작 실패: \(error)")
        runOnMain {
            self.setStatusOnMain(
                "로컬 네트워크 권한을 확인하세요 (설정 > 개인정보 보호 > 로컬 네트워크)",
                failed: true
            )
        }
    }
}
