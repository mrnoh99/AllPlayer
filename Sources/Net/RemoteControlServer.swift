import Combine
import Foundation
import Network

/// Advertises FWPlayer on the local network and serves connected FWPlayerRemote
/// clients over a length-prefixed JSON protocol.
@MainActor
final class RemoteControlServer: ObservableObject {
    private unowned let player: AudioPlayer
    /// 지금 엔진의 대기열이 끝나면 차례로 재생할 구간들(리모컨이 예약). 한 구간씩 꺼내 쓴다.
    private var chainRuns: [RemoteChainRun] = []
    /// Apple Music 구간을 재생하는 동작(AllPlayerApp 이 연결)
    var playMusicRun: (([RemoteChainMusic]) -> Void)?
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

    /// 예약된 구간이 남아 있는가
    var hasChainRuns: Bool { !chainRuns.isEmpty }

    /// 파일 재생 또는 Apple Music 재생이 끝까지 재생됐을 때 불린다. 예약된 다음 구간이 있으면 그 엔진으로 이어 재생한다.
    func chainEngineFinished() {
        while let run = chainRuns.first {
            chainRuns.removeFirst()
            if let files = run.files, !files.isEmpty {
                let tracks = files.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) }
                player.play(tracks: tracks, startAt: 0)
                return
            }
            if let music = run.music, !music.isEmpty {
                playMusicRun?(music)
                return
            }
        }
    }

    func start() {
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
            if !chainRuns.isEmpty, player.repeatMode == .off,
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
            // 리모컨이 가진 '이어서 재생 예정' 목록 전체로 바꾼다(비어 있으면 예약 취소)
            chainRuns = runs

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
            player.clearQueue()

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
            let hasQueue = player.currentIndex != nil && !player.queue.isEmpty
            switch placement {
            case "now" where hasQueue:
                // 폴더를 맨 앞(지금 곡 자리)에 넣고 듣던 곡·남은 곡은 그 뒤로 민다. 지난 곡 기록은 그대로 둔다.
                let cur = min(max(player.currentIndex ?? 0, 0), player.queue.count - 1)
                let newQueue = Array(player.queue[..<cur]) + tracks + Array(player.queue[cur...])
                player.play(tracks: newQueue, startAt: cur, fromPlaylist: nil)
            case "next" where hasQueue:
                for t in tracks.reversed() { player.playNext(t) }
            case "later" where hasQueue:
                player.enqueue(tracks: tracks)
            default:
                player.play(tracks: tracks, startAt: 0, fromPlaylist: nil)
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
                track.sampleRate.map { rate in
                    // A file reduced to a lower output rate says so (the remote shows this line as is)
                    let base = AudioFormatReader.formatSampleRate(rate)
                    guard let reduction = player.rateReduction else { return base }
                    return base + " → " + AudioFormatReader.formatSampleRate(reduction.to) + " (reduced)"
                }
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
