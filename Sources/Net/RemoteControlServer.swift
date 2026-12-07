import Combine
import Foundation
import Network

/// Advertises FWPlayer on the local network and serves connected FWPlayerRemote
/// clients over a length-prefixed JSON protocol.
@MainActor
final class RemoteControlServer: ObservableObject {
    unowned let player: AudioPlayer
    /// 지금 엔진의 대기열이 끝나면 차례로 재생할 곡들. 아이패드가 소유한다(리모컨은 보여 주고 편집 명령만 보낸다).
    @Published var chain: [RemoteChainItem] = []
    /// 방금 시작한 엔진(앱 상태가 따라오기 전의 짧은 구간 동안 쓰는 힌트)
    var engineHint: (engine: ChainEngine, at: Date)?
    /// Apple Music 구간을 재생하는 동작(AllPlayerApp 이 연결)
    var playMusicRun: (([RemoteChainMusic]) -> Void)?
    /// Apple Music 쪽 동작(AllPlayerApp 이 연결): 지금 엔진인가 / 듣던 곡이 있는가 / 남은 곡을 떼어 내기 / 대기열 앞에 끼워 재생 / 추가
    var activeEngineIsMusic: (() -> Bool)?
    var musicHasCurrent: (() -> Bool)?
    var musicStash: (() -> (current: RemoteChainMusic?, remainder: [RemoteChainMusic]))?
    var musicPlayNowKeepQueue: (([RemoteChainMusic]) -> Void)?
    var musicEnqueue: (([RemoteChainMusic], Bool) -> Void)?
    private unowned let registry: SourceRegistry
    private unowned let playlists: PlaylistManager
    private unowned let artwork: ArtworkStore
    /// The track id whose cover was last broadcast, so we send each cover once.
    private var lastArtworkTrackID: String?
    /// The track id whose catalog details were last broadcast, so each track's
    /// details (which resolve asynchronously) are sent once.
    private var lastCatalogTrackID: String?
    /// The last state we sent, and when, so a stream of pure `currentTime` ticks
    /// during playback doesn't flood the link (the remote interpolates time
    /// itself). Meaningful changes still go out immediately.
    private var lastSentState: PlaybackState?
    private var lastTimeSync = Date.distantPast

    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    /// 지금 연결된 리모컨 수(화면 표시용)
    var connectedRemoteCount: Int { clients.count }
    private var cancellables = Set<AnyCancellable>()
    private let queue = DispatchQueue(label: "com.mrnoh99.allplayer.remote.server")
    private let deviceName: String
    private let bonjourName: String
    /// The 4-digit PIN a remote enters once to pair (the remote then remembers it).
    /// Fixed to `fixedPIN`, so the same PIN always works on every FWPlayer.
    @Published private(set) var displayPIN: String
    /// The pairing PIN, always the same on every FWPlayer.
    static let fixedPIN = "4822"
    private static let pinKey = "remotePIN"

    /// When on, a remote must pair with the PIN before it can see or control anything.
    /// On by default: anyone on the same Wi-Fi could otherwise control playback and
    /// browse the library.
    @Published var requiresPIN: Bool {
        didSet {
            UserDefaults.standard.set(requiresPIN, forKey: Self.requiresPINKey)
            // Remotes let in without a PIN must pair now.
            if requiresPIN && !oldValue { disconnectAll() }
        }
    }
    private static let requiresPINKey = "remoteRequiresPIN"

    /// Wrong-PIN lockout and the limit on remotes waiting to pair.
    private var pairingGuard = RemotePairingGuard()

    /// Whether the Bonjour listener is up and advertising. Surfaced in the UI so
    /// a failure to advertise (e.g. Local Network permission not granted on
    /// macOS) is visible instead of silent.
    @Published private(set) var isListening = false
    /// Human-readable reason the listener isn't ready, when it isn't.
    @Published private(set) var networkStatus: String?

    /// Set once the Combine/timer broadcasts are installed, so a listener
    /// restart (after a failure) doesn't stack duplicate subscriptions.
    private var didInstallBroadcasts = false
    private var isRestarting = false

    private struct Client {
        let link: RemoteLink
        var isAuthenticated = false
        var connectedAt = Date()
    }

    /// Until a remote pairs it can only send its PIN, so its frames stay small, at most a
    /// few wait at once (the oldest is dropped for a new one), and each gets a while to pair.
    private static let unpairedMaxFrameLength = 64 << 10
    private static let pairingTimeout: UInt64 = 120

    init(player: AudioPlayer, registry: SourceRegistry, playlists: PlaylistManager, artwork: ArtworkStore) {
        self.player = player
        self.registry = registry
        self.playlists = playlists
        self.artwork = artwork
        self.deviceName = HostDeviceName.current
        self.bonjourName = HostDeviceName.bonjourServiceName
        // The PIN is fixed; a random PIN saved by an older version is replaced.
        let pin = Self.fixedPIN
        UserDefaults.standard.set(pin, forKey: Self.pinKey)
        self.displayPIN = pin
        self.requiresPIN = UserDefaults.standard.object(forKey: Self.requiresPINKey) as? Bool ?? true
    }

    /// Drops every remote; they reconnect on their own and pair if a PIN is required.
    private func disconnectAll() {
        for client in clients.values { client.link.cancel() }
        clients.removeAll()
    }

    /// 예약된 곡이 남아 있는가
    var hasChainRuns: Bool { !chain.isEmpty }

    /// 파일 재생 또는 Apple Music 재생이 끝까지 재생됐을 때 불린다. 예약된 다음 곡들이 있으면 그 엔진으로 이어 재생한다.
    /// 엔진을 바꿔 다음 곡을 준비하는 동안 true(화면에 "다음 곡 준비 중…" 표시)
    @Published private(set) var handoffInProgress = false
    private var handoffEndWork: DispatchWorkItem?
    private var handoffCancellable: AnyCancellable?

    func beginHandoff(_ engine: ChainEngine) {
        handoffInProgress = true
        handoffEndWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endHandoff() }
        handoffEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (engine == .files ? 8 : 5), execute: work)
        if engine == .files {
            handoffCancellable = player.$isPlaying.dropFirst().filter { $0 }.sink { [weak self] _ in
                Task { @MainActor in self?.endHandoff() }
            }
        }
    }

    func endHandoff() {
        handoffEndWork?.cancel()
        handoffEndWork = nil
        handoffCancellable = nil
        if handoffInProgress { handoffInProgress = false }
    }

    func chainEngineFinished() {
        guard let first = chain.first else { return }
        beginHandoff(Self.engine(of: first))
        let engine = Self.engine(of: first)
        var run: [RemoteChainItem] = []
        while let f = chain.first, Self.engine(of: f) == engine { run.append(chain.removeFirst()) }
        AppLog.shared.add("대기열", "예약 구간으로 넘어감 — \(engine == .files ? "파일" : "Apple Music") \(run.count)곡, 남은 예약 \(chain.count)곡")
        broadcastChain()
        startRun(run)
    }

    /// 파일 재생이 마지막 곡 끝 8초 안쪽이고 이어질 구간이 Apple Music 이면 미리 불러 두게 한다.
    var musicPrepare: (([RemoteChainMusic]) -> Void)?
    private var prefetchTimer: AnyCancellable?

    private func startPrefetchTimer() {
        prefetchTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            Task { @MainActor in self?.prefetchTick() }
        }
    }

    /// 파일이 재생 중일 때 systemMusicPlayer 를 미리 준비하면 오디오 세션이 끼어들어 파일 소리가 곡 끝 전에 끊기는
    /// 증상이 보고되어(아이패드) 끈다. 다시 켜려면 기기에서 끊김이 없는지 확인한 뒤 true 로 바꾼다.
    static let prefetchWhileFilePlaying = false

    private func prefetchTick() {
        guard Self.prefetchWhileFilePlaying, player.isPlaying, player.repeatMode == .off,
              let idx = player.currentIndex, idx == player.queue.count - 1,
              player.duration > 0, player.duration - player.currentTime < 8,
              chain.first?.music != nil else { return }
        var songs: [RemoteChainMusic] = []
        for item in chain { guard let m = item.music else { break }; songs.append(m) }
        musicPrepare?(songs)
    }

    func start() {
        startPrefetchTimer()
        guard listener == nil else { return }
        startListener()
        installBroadcasts()
    }

    /// Creates and starts the Bonjour listener. Split out from `start()` so it
    /// can be retried on failure (e.g. after the user grants Local Network
    /// permission on macOS) without re-installing the broadcast subscriptions.
    private func startListener() {
        guard listener == nil else { return }
        do {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 4
            tcpOptions.keepaliveInterval = 2
            tcpOptions.keepaliveCount = 3
            let params = NWParameters(tls: nil, tcp: tcpOptions)
            // Advertise on every available interface (Wi‑Fi *and* wired
            // Ethernet on a multi-homed Mac) plus peer-to-peer, so a remote on
            // any of them can find and reach the player.
            params.includePeerToPeer = true
            let listener = try NWListener(using: params)
            listener.service = NWListener.Service(name: bonjourName, type: fwRemoteServiceType)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    // 이미 교체된 옛 리스너의 늦은 신호(.cancelled 등)가 새 리스너의 .ready 를 덮어쓰지 않게 한다
                    guard let self, let listener, self.listener === listener else { return }
                    self.handleListenerState(state)
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            NSLog("[RemoteServer] listener creation failed: \(error)")
            networkStatus = "Couldn't start: \(error.localizedDescription)"
            isListening = false
            scheduleListenerRestart()
        }
    }

    /// Reacts to listener lifecycle. On macOS the listener sits in `.waiting`
    /// until Local Network permission is granted, then flips to `.ready` on its
    /// own; a hard `.failed` gets a delayed restart.
    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            isListening = true
            networkStatus = nil
            AppLog.shared.add("파일 연결", "리스너 준비됨 — 광고 중")
            NSLog("[RemoteServer] advertising \"\(bonjourName)\" \(fwRemoteServiceType)")
        case .waiting(let error):
            isListening = false
            AppLog.shared.add("파일 연결", "리스너 대기 — \(error.localizedDescription)")
            networkStatus = "Waiting for network/permission: \(error.localizedDescription)"
            NSLog("[RemoteServer] waiting: \(error)")
        case .failed(let error):
            isListening = false
            networkStatus = "Network error: \(error.localizedDescription)"
            NSLog("[RemoteServer] failed: \(error)")
            scheduleListenerRestart()
        case .cancelled:
            isListening = false
        default:
            break
        }
    }

    /// 백그라운드에서 돌아왔거나(`force`) 광고가 내려가 있으면 파일용 Bonjour 리스너를 새로 올린다.
    /// 이미 맺은 연결은 그대로 두고, 리스너만 다시 등록한다(백그라운드에서 광고가 조용히 사라지는 경우 대비).
    func refreshListenerAfterBackground(force: Bool) {
        guard listener != nil || !isRestarting else { return }
        guard force || !isListening else { return }
        listener?.cancel()
        listener = nil
        isRestarting = false
        startListener()
    }

    private func scheduleListenerRestart() {
        guard !isRestarting else { return }
        isRestarting = true
        listener?.cancel()
        listener = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self else { return }
            self.isRestarting = false
            self.startListener()
        }
    }

    private func installBroadcasts() {
        guard !didInstallBroadcasts else { return }
        didInstallBroadcasts = true

        player.objectWillChange
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.broadcastState()
                self?.broadcastArtworkIfNeeded()
                self?.broadcastCatalogInfoIfNeeded()
            }
            .store(in: &cancellables)

        artwork.objectWillChange
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.broadcastArtworkIfNeeded()
            }
            .store(in: &cancellables)

        // Re-send the library when playlists/favorites change so remotes can
        // reflect favorite state.
        playlists.objectWillChange
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.broadcastLibrary()
            }
            .store(in: &cancellables)

        // Periodic keepalive: resend state every couple of seconds (deduped, so
        // it's cheap) so an idle/paused link stays warm and a remote can tell a
        // dead connection from a quiet one.
        Timer.publish(every: 2, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.broadcastState() }
            .store(in: &cancellables)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isListening = false
        networkStatus = nil
        clients.values.forEach { $0.link.cancel() }
        clients.removeAll()
        cancellables.removeAll()
        didInstallBroadcasts = false
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        let link = RemoteLink(connection: connection)
        AppLog.shared.add("파일 연결", "리모컨이 접속 시도")
        let id = ObjectIdentifier(link)

        link.onMessage = { [weak self] message in
            self?.handle(message, from: id)
        }
        link.onStateChange = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.clients.removeValue(forKey: id)
            default:
                break
            }
        }

        if requiresPIN { link.setMaxFrameLength(Self.unpairedMaxFrameLength) }
        link.start()
        if requiresPIN {
            dropOldestUnpaired()
            // The remote answers with the PIN it saved when it paired, or asks the user for it.
            let opened = Date()
            clients[id] = Client(link: link, isAuthenticated: false, connectedAt: opened)
            link.send(.pairingRequired(PairingRequired(deviceName: deviceName)))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.pairingTimeout * 1_000_000_000)
                guard let self, let client = self.clients[id],
                      client.connectedAt == opened, !client.isAuthenticated else { return }
                DiagnosticsLog.log("remote", "a remote didn't pair in time; disconnected")
                client.link.cancel()
                self.clients.removeValue(forKey: id)
            }
        } else {
            clients[id] = Client(link: link, isAuthenticated: true)
            welcome(link)
        }
    }

    /// Disconnects the longest-waiting unpaired remotes so a new one fits.
    private func dropOldestUnpaired() {
        let waiting = clients.filter { !$0.value.isAuthenticated }.map { (id: $0.key, since: $0.value.connectedAt) }
        for id in RemotePairingGuard.toDrop(waiting: waiting) {
            clients[id]?.link.cancel()
            clients.removeValue(forKey: id)
        }
    }

    /// Confirms the connection and sends everything a newly connected remote shows.
    private func welcome(_ link: RemoteLink) {
        link.send(.authResult(AuthResult(success: true, message: nil)))
        pushState(to: link)
        link.send(.chain(chain))
        if let art = currentArtworkMessage() { link.send(.artwork(art)) }
        if let details = currentCatalogMessage() { link.send(.catalogInfo(details)) }
    }

    // MARK: - Commands

    private func handle(_ message: RemoteMessage, from clientID: ObjectIdentifier) {
        guard case .command(let command) = message,
              var client = clients[clientID] else { return }

        switch command {
        case .authenticate(let pin):
            guard !client.isAuthenticated else { return }
            if pairingGuard.isLocked() {
                client.link.send(.authResult(AuthResult(success: false,
                                                        message: "Too many wrong PINs. Try again in a minute.")))
                return
            }
            let normalized = pin.trimmingCharacters(in: .whitespacesAndNewlines)
            if !requiresPIN || normalized == displayPIN {
                client.isAuthenticated = true
                clients[clientID] = client
                client.link.setMaxFrameLength(RemoteLink.defaultMaxFrameLength)
                welcome(client.link)
            } else {
                let failures = pairingGuard.recordFailure()
                DiagnosticsLog.log("remote", "wrong PIN from a remote (\(failures) in the last minute)")
                client.link.send(.authResult(AuthResult(success: false, message: "Incorrect PIN.")))
            }

        default:
            guard client.isAuthenticated else { return }
            clients[clientID] = client
            handleAuthenticated(command, from: client.link)
        }
    }

    private func handleAuthenticated(_ command: RemoteCommand, from link: RemoteLink) {
        switch command {
        case .requestState:
            pushState(to: link)

        case .togglePlayPause:
            player.togglePlayPause()

        case .play:
            player.resumePlayback()

        case .pause:
            player.pausePlayback()

        case .next:
            // 대기열의 마지막 곡에서 다음으로 가려는데 예약된 구간이 있으면, 처음 곡으로 돌아가지 않고 예약된 쪽으로 넘어간다
            if !chain.isEmpty, player.repeatMode == .off,
               let i = player.currentIndex, i + 1 >= player.queue.count {
                player.pausePlayback()
                chainEngineFinished()
            } else {
                player.next()
            }

        case .previous:
            player.previous()

        case .seek(let time):
            player.seek(to: time)

        case .playIndex(let index):
            player.play(at: index)

        case .stop:
            player.stop()

        case .cancelLoading:
            player.cancelLoading()

        case .showNowPlaying:
            player.requestShowPlayer()

        case .search(let query):
            Task { @MainActor in
                let results = await buildSearchResults(query: query)
                link.send(.searchResults(results))
            }

        case .toggleShuffle:
            player.toggleShuffle()

        case .cycleRepeat:
            player.cycleRepeatMode()

        case .setVolume(let volume):
            player.setVolume(volume)
            // Refused in bit-perfect mode; resync so the remote's slider snaps back.
            if player.bitPerfectMode { pushState(to: link) }

        case .requestLibrary:
            link.send(.library(buildLibrary()))

        case .browse(let sourceID, let path):
            Task {
                let listing = await buildListing(sourceID: sourceID, path: path, forceRefresh: false)
                link.send(.listing(listing))
            }

        case .requestThumbnails(let tracks):
            // 한 번에 너무 많이 읽지 않는다(목록 화면에 보이는 만큼만 온다)
            let wanted = Array(tracks.prefix(40))
            Task {
                var batch: [RemoteThumbnail] = []
                for remote in wanted {
                    let track = Track(sourceID: remote.sourceID, path: remote.path, title: remote.title)
                    let direct = registry.source(for: remote.sourceID)?.directURL(forPath: remote.path)
                    guard let jpeg = await artwork.thumbnailJPEG(track: track, directURL: direct) else { continue }
                    batch.append(RemoteThumbnail(trackID: track.id, jpegBase64: jpeg.base64EncodedString()))
                    if batch.count >= 10 { link.send(.thumbnails(batch)); batch = [] }
                }
                if !batch.isEmpty { link.send(.thumbnails(batch)) }
            }

        case .setQueue(let tracks, let startAt, let playlistID):
            let queue = tracks.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) }
            guard !queue.isEmpty, queue.indices.contains(startAt) else { return }
            let playlistUUID = playlistID.flatMap { UUID(uuidString: $0) }
            player.play(tracks: queue, startAt: startAt, fromPlaylist: playlistUUID)

        case .setChain(let runs):
            // 옛 리모컨 호환: '이어서 재생 예정' 목록 전체로 바꾼다(비어 있으면 예약 취소)
            chain = runs.flatMap { run -> [RemoteChainItem] in
                (run.files ?? []).map { RemoteChainItem(id: UUID().uuidString, file: $0) }
                    + (run.music ?? []).map { RemoteChainItem(id: UUID().uuidString, music: $0) }
            }
            broadcastChain()

        case .chainAdd(let items, let placement):
            chainAdd(items, next: placement == "next")

        case .chainPlayNow(let items):
            chainPlayNow(items)

        case .chainRemove(let ids):
            chainRemove(Set(ids))

        case .chainMove(let id, let toIndex):
            chainMove(id: id, to: toIndex)

        case .chainClear:
            chainClear()

        case .chainPlay(let id, let fromHere):
            chainPlay(id: id, fromHere: fromHere)

        case .enqueue(let tracks):
            let queue = tracks.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) }
            player.enqueue(tracks: queue)

        case .playNext(let tracks):
            // Insert in reverse so the list keeps its order right after the
            // current track.
            for remote in tracks.reversed() {
                player.playNext(Track(sourceID: remote.sourceID, path: remote.path, title: remote.title))
            }

        case .removeFromQueue(let indices):
            guard let offsets = QueueIndex.offsets(indices, within: player.queue.count) else { return }
            player.removeFromQueue(at: offsets)

        case .clearQueue:
            // 지금 소리를 내는 곡은 계속 재생하고 나머지만 비운다(아이패드 화면의 '모두 지우기'와 같다). 재생 중이 아니면 전부 비운다.
            if player.isPlaying || player.isLoading, let cur = player.currentIndex {
                let others = IndexSet(player.queue.indices.filter { $0 != cur })
                if !others.isEmpty { player.removeFromQueue(at: others) }
            } else {
                player.clearQueue()
            }

        case .moveQueue(let from, let to):
            guard let offsets = QueueIndex.offsets(from, within: player.queue.count) else { return }
            player.moveQueue(fromOffsets: offsets, toOffset: to)

        case .playFolder(let sourceID, let path, let recursive, let placement):
            Task {
                await playFolder(sourceID: sourceID, path: path, recursive: recursive, placement: placement)
            }

        case .createPlaylist(let name, let tracks):
            let playlist = playlists.create(name: name)
            for remote in tracks {
                playlists.add(Track(sourceID: remote.sourceID, path: remote.path, title: remote.title), to: playlist.id)
            }

        case .renamePlaylist(let playlistID, let name):
            guard let uuid = UUID(uuidString: playlistID), !PlaylistManager.isBuiltIn(uuid) else { return }
            playlists.rename(uuid, to: name)

        case .deletePlaylist(let playlistID):
            guard let uuid = UUID(uuidString: playlistID) else { return }
            playlists.delete(uuid)

        case .clearPlaylist(let playlistID):
            guard let uuid = UUID(uuidString: playlistID) else { return }
            playlists.removeAll(from: uuid)

        case .addToPlaylist(let playlistID, let tracks):
            guard let uuid = UUID(uuidString: playlistID) else { return }
            for remote in tracks {
                playlists.add(Track(sourceID: remote.sourceID, path: remote.path, title: remote.title), to: uuid)
            }

        case .movePlaylistEntry(let playlistID, let from, let to):
            guard let uuid = UUID(uuidString: playlistID),
                  let offsets = QueueIndex.offsets(from, within: playlists.playlist(for: uuid)?.entries.count ?? 0)
            else { return }
            playlists.moveEntries(from: offsets, to: to, in: uuid)

        case .removePlaylistEntry(let playlistID, let indices):
            guard let uuid = UUID(uuidString: playlistID),
                  let offsets = QueueIndex.offsets(indices, within: playlists.playlist(for: uuid)?.entries.count ?? 0)
            else { return }
            playlists.removeEntries(at: offsets, from: uuid)

        case .toggleFavorite(let remote):
            playlists.toggleFavorite(Track(sourceID: remote.sourceID, path: remote.path, title: remote.title))

        case .authenticate:
            break
        }
    }

    private func playFolder(sourceID: String, path: String, recursive: Bool, placement: String?) async {
        guard let source = registry.source(for: sourceID) else { return }
        do {
            let items = try await source.audioItems(in: path, recursive: recursive)
            guard !items.isEmpty else { return }
            let tracks = items.map { Track(sourceID: sourceID, item: $0) }
            let wire = tracks.map { RemoteChainItem(file: RemoteQueueTrack(sourceID: $0.sourceID, path: $0.path, title: $0.title)) }
            switch placement {
            case "now": chainPlayNow(wire)
            case "next": chainAdd(wire, next: true)
            case "later": chainAdd(wire, next: false)
            default: player.play(tracks: tracks, startAt: 0, fromPlaylist: nil)
            }
        } catch {
            player.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: - State push

    private func broadcastState() {
        let state = makePlaybackState()

        // Collapse pure time ticks: if nothing but currentTime changed, resync at
        // most once a second so browsing/commands aren't starved during playback.
        var meaningfulChanged = true
        if var last = lastSentState {
            last.currentTime = state.currentTime
            meaningfulChanged = (last != state)
        }
        let now = Date()
        if !meaningfulChanged && now.timeIntervalSince(lastTimeSync) < 1.0 {
            return
        }
        lastSentState = state
        lastTimeSync = now

        for client in clients.values where client.isAuthenticated {
            client.link.send(.state(state))
        }
    }

    private func pushState(to link: RemoteLink) {
        link.send(.state(makePlaybackState()))
    }

    private func broadcastLibrary() {
        let library = buildLibrary()
        for client in clients.values where client.isAuthenticated {
            client.link.send(.library(library))
        }
    }

    /// Builds the current track's artwork message, if a cover is cached.
    private func currentArtworkMessage() -> RemoteArtwork? {
        guard let track = player.currentTrack,
              let data = artwork.jpeg(for: track) else { return nil }
        return RemoteArtwork(trackID: track.id, jpegBase64: data.base64EncodedString())
    }

    /// Broadcasts the current cover once per track to every authenticated client.
    private func broadcastArtworkIfNeeded() {
        guard let track = player.currentTrack else { lastArtworkTrackID = nil; return }
        guard track.id != lastArtworkTrackID, let message = currentArtworkMessage() else { return }
        lastArtworkTrackID = track.id
        for client in clients.values where client.isAuthenticated {
            client.link.send(.artwork(message))
        }
    }

    /// Builds the current track's catalog-details message, if details have
    /// resolved (they arrive asynchronously after the track starts).
    private func currentCatalogMessage() -> RemoteCatalogInfo? {
        guard let track = player.currentTrack,
              let info = player.currentCatalogInfo,
              info.hasDisplayableDetails else { return nil }
        return RemoteCatalogInfo(
            trackID: track.id,
            albumTitle: info.albumTitle,
            artistName: info.artistName,
            genre: info.genre,
            year: info.year,
            releaseDate: info.releaseDate.map { Self.releaseDateFormatter.string(from: $0) },
            trackCount: info.trackCount,
            recordLabel: info.recordLabel,
            contentRating: info.contentRating,
            editorialNotes: info.editorialNotes,
            copyright: info.copyright,
            lyrics: info.lyrics,
            source: info.source,
            syncedLyrics: info.syncedLyrics?.map { RemoteLyricLine(time: $0.time, text: $0.text) }
        )
    }

    /// Broadcasts the current track's details once they resolve, once per track.
    private func broadcastCatalogInfoIfNeeded() {
        guard let track = player.currentTrack else { lastCatalogTrackID = nil; return }
        guard track.id != lastCatalogTrackID, let message = currentCatalogMessage() else { return }
        lastCatalogTrackID = track.id
        for client in clients.values where client.isAuthenticated {
            client.link.send(.catalogInfo(message))
        }
    }

    private static let releaseDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private func makePlaybackState() -> PlaybackState {
        PlaybackState(
            deviceName: deviceName,
            isPlaying: player.isPlaying,
            isLoading: player.isLoading,
            currentTime: player.currentTime,
            duration: player.duration,
            currentIndex: player.currentIndex,
            queue: Self.remoteTracks(player.queue),
            history: Self.remoteTracks(player.history),
            errorMessage: player.errorMessage,
            audioFormat: player.currentTrack.flatMap { track in
                // 형식 배지: "FLAC · 96 kHz". 낮춰 재생하면 "→ 48 kHz (reduced)"를 덧붙인다
                guard let base = AudioFormatReader.badgeText(path: track.path, sampleRate: track.sampleRate, bitDepth: track.bitDepth,
                                                             dsdLabel: player.dopLabel ?? player.dsdPCMLabel,
                                                             isDoP: player.isDoPPlayback) else { return nil }
                guard let reduction = player.rateReduction else { return base }
                return base + " → " + AudioFormatReader.formatSampleRate(reduction.to) + " (reduced)"
            },
            isShuffled: player.isShuffled,
            repeatMode: player.repeatMode.rawValue,
            volume: player.effectiveVolume
        )
    }

    private static func remoteTracks(_ tracks: [Track]) -> [RemoteTrack] {
        tracks.map {
            RemoteTrack(
                id: $0.id, title: $0.title, artist: $0.artist, album: $0.album,
                year: $0.year, genre: $0.genre, duration: $0.duration,
                sourceID: $0.sourceID, path: $0.path,
                composer: $0.composer, work: $0.work
            )
        }
    }

    private func buildLibrary() -> RemoteLibrary {
        RemoteLibrary(
            sources: registry.sources.map {
                RemoteSource(id: $0.id, displayName: $0.displayName, symbolName: $0.symbolName)
            },
            playlists: playlists.playlists.map { playlist in
                RemotePlaylist(
                    id: playlist.id.uuidString,
                    name: playlist.name,
                    tracks: playlist.entries.map {
                        RemoteQueueTrack(sourceID: $0.sourceID, path: $0.path, title: $0.title)
                    }
                )
            }
        )
    }

    /// Folders and files whose names match `query`, per source (the same search as the player's
    /// Search screen, over the cached folder listings).
    private func buildSearchResults(query: String) async -> RemoteSearchResults {
        let terms = LibrarySearch.terms(from: query)
        var groups: [RemoteSearchGroup] = []
        if !terms.isEmpty {
            for source in registry.sources {
                let found = await source.search(terms: terms, limit: 100)
                let items = found.compactMap { item -> RemoteFileItem? in
                    switch item.kind {
                    case .directory:
                        return RemoteFileItem(path: item.path, name: item.name, kind: .directory, size: item.size)
                    case .audio:
                        return RemoteFileItem(path: item.path, name: item.name, kind: .audio, size: item.size)
                    case .other:
                        return nil
                    }
                }
                if !items.isEmpty {
                    groups.append(RemoteSearchGroup(sourceID: source.id, sourceName: source.displayName, items: items))
                }
            }
        }
        return RemoteSearchResults(query: query, groups: groups)
    }

    private func buildListing(sourceID: String, path: String, forceRefresh: Bool) async -> RemoteListing {
        guard let source = registry.source(for: sourceID) else {
            return RemoteListing(sourceID: sourceID, path: path, items: [], error: "Source not found.")
        }

        do {
            var entries = try await (forceRefresh ? source.refresh(path: path) : source.list(path: path))
            // Retry once from disk when a poisoned cache returns an empty folder that
            // the parent listing still advertises (common after a failed pre-scan).
            if entries.isEmpty, !forceRefresh, await folderAdvertisedInParent(source: source, path: path) {
                entries = try await source.refresh(path: path)
            }
            let items = entries.compactMap { item -> RemoteFileItem? in
                switch item.kind {
                case .directory:
                    return RemoteFileItem(path: item.path, name: item.name, kind: .directory, size: item.size)
                case .audio:
                    return RemoteFileItem(path: item.path, name: item.name, kind: .audio, size: item.size)
                case .other:
                    return nil
                }
            }
            return RemoteListing(sourceID: sourceID, path: path, items: items, error: nil)
        } catch {
            return RemoteListing(
                sourceID: sourceID,
                path: path,
                items: [],
                error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            )
        }
    }

    /// Returns true when the parent folder's cached listing still contains `path`.
    private func folderAdvertisedInParent(source: any FileSource, path: String) async -> Bool {
        guard !path.isEmpty else { return false }
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard let parentEntries = try? await source.list(path: parent) else { return false }
        return parentEntries.contains { $0.kind == .directory && $0.path == path && $0.name == name }
    }

}

// MARK: - 통합 대기열(아이패드가 소유): 파일 엔진과 Apple Music 엔진을 한 목록으로 이어 재생

/// 소리를 내는 엔진. 한 번에 하나만 재생할 수 있어 곡이 엔진을 넘나들 때는 곡 사이가 끊긴다.
enum ChainEngine { case files, music }

extension RemoteControlServer {
    nonisolated static func engine(of item: RemoteChainItem) -> ChainEngine { item.file != nil ? .files : .music }

    private func fresh(_ items: [RemoteChainItem]) -> [RemoteChainItem] {
        items.filter { $0.file != nil || $0.music != nil }.map {
            var copy = $0
            copy.id = UUID().uuidString
            return copy
        }
    }

    private func fileItem(_ t: Track) -> RemoteChainItem {
        RemoteChainItem(id: UUID().uuidString, file: RemoteQueueTrack(sourceID: t.sourceID, path: t.path, title: t.title))
    }

    func broadcastChain() {
        for client in clients.values where client.isAuthenticated {
            client.link.send(.chain(chain))
        }
    }

    /// 지금 소리를 맡은 엔진: 방금 시작시킨 엔진이 있으면 그것(앱 상태가 따라오기 전), 아니면 Apple Music 이 마지막으로 재생했는지.
    var activeEngine: ChainEngine {
        if let hint = engineHint, Date().timeIntervalSince(hint.at) < 8 { return hint.engine }
        return (activeEngineIsMusic?() ?? false) ? .music : .files
    }

    /// 지금 엔진에 듣던(또는 일시정지한) 곡이 있는가
    var hasCurrentItem: Bool {
        switch activeEngine {
        case .files:
            guard let cur = player.currentIndex else { return false }
            return player.queue.indices.contains(cur)
        case .music:
            return musicHasCurrent?() ?? false
        }
    }

    /// 지금 엔진의 대기열에서 남은 곡(과 원하면 지금 곡)을 떼어 낸다. 엔진 대기열에는 지금 곡까지만 남는다.
    private func takePlaying(includeCurrent: Bool) -> [RemoteChainItem] {
        switch activeEngine {
        case .files:
            guard let cur = player.currentIndex, player.queue.indices.contains(cur) else { return [] }
            var items: [RemoteChainItem] = includeCurrent ? [fileItem(player.queue[cur])] : []
            let rest = Array(player.queue[(cur + 1)...])
            items += rest.map(fileItem)
            if !rest.isEmpty { player.removeFromQueue(at: IndexSet((cur + 1)..<player.queue.count)) }
            return items
        case .music:
            guard let taken = musicStash?() else { return [] }
            var items: [RemoteChainItem] = []
            if includeCurrent, let c = taken.current { items.append(RemoteChainItem(id: UUID().uuidString, music: c)) }
            items += taken.remainder.map { RemoteChainItem(id: UUID().uuidString, music: $0) }
            return items
        }
    }

    /// 앞에서부터 같은 엔진인 곡들(한 번에 재생할 구간)
    private func leadingRun(_ items: [RemoteChainItem]) -> (run: [RemoteChainItem], rest: [RemoteChainItem]) {
        guard let first = items.first else { return ([], []) }
        let engine = Self.engine(of: first)
        let n = items.prefix { Self.engine(of: $0) == engine }.count
        return (Array(items[..<n]), Array(items[n...]))
    }

    /// 한 구간을 그 엔진으로 새로 재생한다(그 엔진의 대기열은 이 구간으로 바뀐다).
    /// Apple Music 마지막 곡이 끝나가면, 이어질 첫 파일을 미리 내려받아 둔다.
    func prewarmChainHead() {
        guard let f = chain.first?.file else { return }
        player.prewarm(Track(sourceID: f.sourceID, path: f.path, title: f.title))
    }

    func startRun(_ run: [RemoteChainItem]) {
        guard let first = run.first else { return }
        AppLog.shared.add("대기열", "구간 시작 — \(Self.engine(of: first) == .files ? "파일" : "Apple Music") \(run.count)곡")
        switch Self.engine(of: first) {
        case .files:
            engineHint = (.files, Date())
            let tracks = run.compactMap { $0.file }.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) }
            player.play(tracks: tracks, startAt: 0)
        case .music:
            engineHint = (.music, Date())
            if player.isPlaying || player.isLoading { player.pausePlayback() }
            playMusicRun?(run.compactMap { $0.music })
        }
    }

    private func appendDirect(_ items: [RemoteChainItem], engine: ChainEngine) {
        switch engine {
        case .files: player.enqueue(tracks: items.compactMap { $0.file }.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) })
        case .music: musicEnqueue?(items.compactMap { $0.music }, false)
        }
    }

    private func nextDirect(_ items: [RemoteChainItem], engine: ChainEngine) {
        switch engine {
        case .files:
            for f in items.compactMap({ $0.file }).reversed() {
                player.playNext(Track(sourceID: f.sourceID, path: f.path, title: f.title))
            }
        case .music: musicEnqueue?(items.compactMap { $0.music }, true)
        }
    }

    /// 다음에 재생(next) / 맨 뒤에 추가. 맨 뒤는 예약 목록의 끝이다(엔진 대기열 끝에 붙이면 예약된 곡들보다 앞에 놓인다).
    func chainAdd(_ incoming: [RemoteChainItem], next: Bool) {
        let items = fresh(incoming)
        guard !items.isEmpty else { return }
        guard hasCurrentItem || !chain.isEmpty else {
            // 아무것도 재생 중이 아니면 바로 재생한다
            let (run, rest) = leadingRun(items)
            chain.append(contentsOf: rest)
            startRun(run)
            broadcastChain()
            return
        }
        let engine = activeEngine
        let sameEngine = items.allSatisfy { Self.engine(of: $0) == engine }
        if next {
            if sameEngine, hasCurrentItem {
                nextDirect(items, engine: engine)
                return
            }
            // 다른 엔진 곡: 지금 곡 뒤에 남은 곡들을 예약 목록으로 옮기고 그 앞에 새 곡을 둔다 — 지금 곡이 끝나면 새 곡, 그다음 원래 남은 곡
            let remainder = takePlaying(includeCurrent: false)
            chain.insert(contentsOf: items + remainder, at: 0)
        } else {
            if sameEngine, chain.isEmpty, hasCurrentItem {
                appendDirect(items, engine: engine)
                return
            }
            chain.append(contentsOf: items)
        }
        broadcastChain()
    }

    /// 지금 재생: 새 곡을 맨 앞(지금 곡 자리)에 넣고, 듣던 곡과 그 엔진의 남은 곡은 그 뒤로 민다. 대기열을 지우지 않는다.
    func chainPlayNow(_ incoming: [RemoteChainItem]) {
        let items = fresh(incoming)
        guard !items.isEmpty else { return }
        let (run, tail) = leadingRun(items)
        guard hasCurrentItem else {
            chain.insert(contentsOf: tail, at: 0)
            startRun(run)
            broadcastChain()
            return
        }
        guard let first = run.first else { return }
        if Self.engine(of: first) == activeEngine {
            switch activeEngine {
            case .files:
                // 지난 곡 기록은 그대로 두고, 새 곡이 지금 곡 자리에 들어가며 듣던 곡·남은 곡이 뒤로 밀린다
                let cur = min(max(player.currentIndex ?? 0, 0), player.queue.count - 1)
                let added = run.compactMap { $0.file }.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) }
                let newQueue = Array(player.queue[..<cur]) + added + Array(player.queue[cur...])
                engineHint = (.files, Date())
                player.play(tracks: newQueue, startAt: cur, fromPlaylist: nil)
            case .music:
                engineHint = (.music, Date())
                musicPlayNowKeepQueue?(run.compactMap { $0.music })
            }
            chain.insert(contentsOf: tail, at: 0)
        } else {
            // 다른 엔진: 지금 곡과 남은 곡을 예약 목록 맨 앞으로 옮기고(새 곡들이 끝나면 이어진다), 새 곡을 재생한다
            let stash = takePlaying(includeCurrent: true)
            chain.insert(contentsOf: tail + stash, at: 0)
            startRun(run)
        }
        broadcastChain()
    }

    func chainClear() {
        chain.removeAll()
        broadcastChain()
    }

    func chainRemove(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        chain.removeAll { ids.contains($0.id) }
        broadcastChain()
    }

    func chainMove(id: String, to index: Int) {
        guard let from = chain.firstIndex(where: { $0.id == id }) else { return }
        let to = min(max(index, 0), chain.count - 1)
        guard to != from else { return }
        chain.insert(chain.remove(at: from), at: to)
        broadcastChain()
    }

    /// 예약 목록의 곡을 지금 재생한다. fromHere 면 이 곡부터(같은 엔진 구간까지, 앞쪽 곡은 건너뜀), 아니면 이 곡만.
    func chainPlay(id: String, fromHere: Bool) {
        guard let idx = chain.firstIndex(where: { $0.id == id }) else { return }
        var run: [RemoteChainItem]
        if fromHere {
            let (r, _) = leadingRun(Array(chain[idx...]))
            run = r
            chain = Array(chain[(idx + run.count)...])
        } else {
            run = [chain.remove(at: idx)]
        }
        chainPlayNow(run)
    }
}
