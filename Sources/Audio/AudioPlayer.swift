import Foundation
import AVFoundation
import MediaPlayer
import Combine
#if os(iOS)
import UIKit
#endif

/// Where audio is currently being sent (iPhone/iPad), so the UI can tell a USB
/// DAC apart from outputs that can never be bit-perfect (speaker, Bluetooth, …).
struct OutputRoute: Equatable {
    enum Kind { case builtIn, usb, bluetooth, airPlay, hdmi, other }
    var name: String
    var kind: Kind

    /// False for outputs that run at a fixed rate or through a lossy codec.
    var canBeBitPerfect: Bool {
        switch kind {
        case .builtIn, .bluetooth, .airPlay: return false
        case .usb, .hdmi, .other: return true
        }
    }

    var kindDescription: String {
        switch kind {
        case .builtIn: return "built-in"
        case .usb: return "USB"
        case .bluetooth: return "Bluetooth"
        case .airPlay: return "AirPlay"
        case .hdmi: return "HDMI"
        case .other: return "external"
        }
    }
}

/// Repeat behavior, cycled Apple Music–style: off → all (loop queue) → one (loop track).
enum RepeatMode: Int {
    case off, all, one
}

/// Drives playback of FLAC/WAV tracks using `AVAudioPlayer`. Maintains a queue,
/// resolves tracks to local files through the `SourceRegistry` (downloading
/// from SMB when needed), and integrates with the system Now Playing UI and
/// remote (lock-screen / control-center) commands.
@MainActor
final class AudioPlayer: NSObject, ObservableObject {
    @Published var queue: [Track] = []
    @Published private(set) var currentIndex: Int?
    @Published var isPlaying = false {
        didSet { updateBackgroundKeepAlive() }
    }
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var isLoading = false {
        didSet { if !isLoading { loadingDetail = nil } }
    }
    /// What a long load is doing (e.g. "Converting DSD… 42%"); nil otherwise.
    @Published private(set) var loadingDetail: String?
    /// Software output volume, 0.0…1.0. Defaults to unity (1.0) so the signal to
    /// a DAC/amp is untouched until the user chooses to attenuate it, e.g. from
    /// the remote. Applied to the active player and every new one.
    @Published var volume: Double = {
        if UserDefaults.standard.object(forKey: "outputVolume") == nil { return 1.0 }
        return UserDefaults.standard.double(forKey: "outputVolume")
    }()
    @Published var errorMessage: String?
    /// Bumped on play/pause, skip, seek, and stop so list views can snap focus back to the playing row.
    @Published private(set) var transportEventID = 0
    /// Bumped when something (the remote) asks for the full Now Playing screen to come up.
    @Published private(set) var showPlayerRequest = 0

    func requestShowPlayer() { showPlayerRequest += 1 }
    /// Apple Music Catalog (MusicKit) details for the current track, resolved
    /// asynchronously after it starts. Drives the player's detail panel and is
    /// forwarded to the remote. Cleared whenever the track changes.
    @Published var currentCatalogInfo: MusicKitCatalog.AlbumInfo?

    var currentTrack: Track? {
        guard let i = currentIndex, queue.indices.contains(i) else { return nil }
        return queue[i]
    }

    /// Called when the queue plays out (repeat off). Used to hand over to Apple Music.
    var onQueueFinished: (() -> Void)?

    /// When set, next/previous follow the live playlist order.
    @Published private(set) var activePlaylistID: UUID?

    /// Apple Music–style shuffle and repeat.
    @Published var repeatMode: RepeatMode = .off
    @Published private(set) var isShuffled = false
    /// The pre-shuffle (sequential) order, so shuffle can be turned back off.
    private var unshuffledQueue: [Track] = []

    /// Recently played tracks, most recent first (session history).
    @Published private(set) var history: [Track] = []

    /// 리모컨이 예약해 둔 이어서 재생할 구간이 있는지 (파일 대기열이 끝나도 다음으로 넘어갈 곳이 있다)
    var chainPendingProvider: (() -> Bool)?

    var canGoNext: Bool {
        guard let i = currentIndex, queue.indices.contains(i) else { return false }
        if chainPendingProvider?() == true, repeatMode == .off, i + 1 >= queue.count { return true }
        return queue.count > 1
    }

    var canGoPrevious: Bool {
        guard let i = currentIndex, queue.indices.contains(i) else { return false }
        if queue.count > 1 { return true }
        return currentTime > 3
    }

    unowned let registry: SourceRegistry
    /// Album-artwork cache, used to enrich the playing track and feed the UI.
    let artwork: ArtworkStore
    private unowned let playlists: PlaylistManager
    var player: (any PlaybackBackend)?
    private var ticker: AnyCancellable?

    // Gapless: the next streamed FLAC, opened ahead and handed to the running engine.
    private struct GaplessNext {
        let track: Track
        let index: Int
        let duration: TimeInterval
        let tags: [String: String]
        let source: any FileSource
        let streaming: ByteStreamingSource?     // set for a share
        let localURL: URL?                      // set for a file on this device
        let picture: Data?
        let lyrics: String?
    }
    private var coverProbedFolders = Set<String>()
    /// Why streaming a track couldn't start (kept for the error shown if playing it fails).
    private var lastStreamFailure: String?
    private var gaplessNext: GaplessNext?
    private var gaplessTask: Task<Void, Never>?
    /// The last explicit "play this queue entry" request, to swallow double-clicks.
    private var lastPlayRequest: (id: Track.ID, time: TimeInterval)?
    private var gaplessHandled = 0
    private var gaplessEpoch = 0
    /// Resources backing the current track: the source file (an SMB download, to
    /// be released) and any decoder-produced temp file (to be deleted).
    private var activeResource: (sourceID: String, sourceURL: URL, decodedTempURL: URL?, trackID: String)?
    private var loadTask: Task<Void, Never>?
    /// Pre-downloaded local copies of upcoming queue tracks (keyed by track id) so
    /// playback starts instantly when their turn comes, instead of waiting on a
    /// fresh SMB download. `prefetchTasks` holds the in-flight downloads.
    private var prefetched: [String: (sourceID: String, url: URL)] = [:]
    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    /// How many upcoming tracks to pre-download.
    private let prefetchDepth = 5
    /// Recently played tracks' downloaded files, kept after playback so replaying
    /// them (e.g. from History or going back) is instant. Bounded LRU.
    private var recentlyPlayed: [String: (sourceID: String, url: URL)] = [:]
    private var recentlyPlayedOrder: [String] = []
    private let recentlyPlayedCap = 10

    /// Whether the player should stay resident (and remote-controllable) while
    /// backgrounded with the screen off, even when nothing is actively playing.
    /// Persisted so the choice survives relaunch; defaults on so a remote can
    /// wake the iPad's player without anyone touching it. Set to `false` to let
    /// iOS suspend the app normally when paused (saves battery).
    @Published var backgroundRemoteEnabled: Bool {
        didSet {
            UserDefaults.standard.set(backgroundRemoteEnabled, forKey: Self.backgroundRemoteKey)
            updateBackgroundKeepAlive()
        }
    }
    private static let backgroundRemoteKey = "backgroundRemoteEnabled"

    /// Pins the software volume at unity so samples reach the DAC unscaled; the
    /// user's stored level is kept and restored when the mode is turned off.
    @Published var bitPerfectMode: Bool {
        didSet {
            UserDefaults.standard.set(bitPerfectMode, forKey: Self.bitPerfectKey)
            player?.volume = Float(effectiveVolume)
        }
    }
    private static let bitPerfectKey = "bitPerfectMode"

    /// Play DSD while converting it (no temporary file, no wait), instead of
    /// converting the whole file first. On by default; falls back to the old path.
    @Published var liveDSD: Bool {
        didSet { UserDefaults.standard.set(liveDSD, forKey: Self.liveDSDKey) }
    }
    private static let liveDSDKey = "liveDSD"

    /// When a track can't be opened (its drive or server is gone, the file moved), go on to the
    /// next one instead of stopping with an alert. On by default.
    @Published var skipUnplayable: Bool {
        didSet { UserDefaults.standard.set(skipUnplayable, forKey: Self.skipUnplayableKey) }
    }
    private static let skipUnplayableKey = "skipUnplayable"
    /// A short note shown on the player for a few seconds after a track was skipped.
    @Published private(set) var skipNotice: String?
    private var consecutiveSkips = 0
    private var skipNoticeTask: Task<Void, Never>?

    /// Play FLAC from a network share while it is read, instead of downloading the
    /// whole file first. On by default; falls back to the download.
    @Published var streamFLAC: Bool {
        didSet { UserDefaults.standard.set(streamFLAC, forKey: Self.streamFLACKey) }
    }
    private static let streamFLACKey = "streamFLAC"

    /// Send DSD64/128 to a USB DAC as DoP (bit-exact DSD). Only for a DAC that decodes
    /// DoP: on one that doesn't, DoP is loud noise. On by default on iPad; off on Mac
    /// (turn it on when the Mac's DAC supports DSD).
    @Published var dsdOverDoP: Bool {
        didSet { UserDefaults.standard.set(dsdOverDoP, forKey: Self.dsdOverDoPKey) }
    }
    private static let dsdOverDoPKey = "dsdOverDoP"

    /// Mac only: switch the output device (e.g. a USB DAC) to each track's native
    /// sample rate automatically. On by default.
    @Published var autoSampleRate: Bool {
        didSet { UserDefaults.standard.set(autoSampleRate, forKey: Self.autoSampleRateKey) }
    }
    private static let autoSampleRateKey = "autoSampleRate"

    /// Look up lyrics on LRCLIB for tracks whose files carry none. On by default.
    @Published var onlineLyrics: Bool {
        didSet { UserDefaults.standard.set(onlineLyrics, forKey: Self.onlineLyricsKey) }
    }
    private static let onlineLyricsKey = "onlineLyrics"

    /// Album details and online lyrics already found this run, so replaying a track doesn't
    /// repeat the network lookups. A nil lyrics value means LRCLIB has none for the track.
    var catalogCache: [String: MusicKitCatalog.AlbumInfo] = [:]
    var onlineLyricsCache: [String: LyricsLookup.Lyrics?] = [:]
    static let metadataCacheLimit = 500

    /// The hardware output rate after the last format request. On Mac Catalyst
    /// this is the default output device's nominal rate (Core Audio).
    @Published private(set) var outputSampleRate: Double?
    /// Set while a high-rate file plays reduced to the device's lower rate (the output wouldn't switch):
    /// not bit-perfect, so the player says so.
    struct RateReduction: Equatable {
        var from: Double
        var to: Double
    }
    @Published private(set) var rateReduction: RateReduction?
    /// Mac: the output device's name and its highest sample rate, for the mismatch notice.
    @Published private(set) var outputDeviceSummary: String?
    @Published private(set) var outputDeviceMaxRate: Double?

    /// iPhone/iPad system output volume (0…1). iOS applies it digitally to USB
    /// DACs that have no hardware volume, so anything below 1.0 alters the
    /// samples. Nil where it doesn't apply (Mac Catalyst).
    @Published var systemVolume: Float?
    /// The current output route (iPhone/iPad). Nil on Mac Catalyst.
    @Published private(set) var outputRoute: OutputRoute?
    /// "DSD64" / "DSD128" while a DSD file is playing as DoP, else nil. DoP only
    /// survives unity gain, so the volume is locked at 100% for these tracks and
    /// a system volume below maximum turns the stream into loud noise.
    @Published private(set) var dopLabel: String?
    var isDoPPlayback: Bool { dopLabel != nil }
    /// "DSD64" etc. while a DSD file plays converted to PCM (no DoP), else nil.
    @Published private(set) var dsdPCMLabel: String?
    /// Length of the DSD-silence padding inside the current DoP file (0 otherwise);
    /// the player's visible timeline starts after it.
    private var timeOffset: TimeInterval = 0
    #if os(iOS) && !targetEnvironment(macCatalyst)
    var systemVolumeObservation: NSKeyValueObservation?
    #endif

    /// The gain actually applied to the signal.
    var effectiveVolume: Double { (bitPerfectMode || isDoPPlayback) ? 1.0 : volume }

    /// True when the hardware isn't running at the track's native rate, i.e. the
    /// system is resampling (usually because the DAC doesn't support that rate).
    var isOutputRateMismatched: Bool {
        guard let output = outputSampleRate, let file = currentTrack?.sampleRate else { return false }
        return abs(output - file) > 1
    }

    /// Tracks whether the app is currently backgrounded (screen off / another
    /// app foregrounded), so the keep-alive only runs when it's actually needed.
    var isInBackground = false
    #if os(iOS)
    var backgroundPulse: DispatchSourceTimer?
    #endif
    /// Whether playback was interrupted by the system (a phone call, Siri,
    /// another audio app) while it was playing, so it can be resumed when the
    /// interruption ends — the behavior users expect from the Music app.
    var wasPlayingBeforeInterruption = false
    #if os(iOS)
    let keepAlive = BackgroundAudioKeepAlive()
    #endif

    init(registry: SourceRegistry, playlists: PlaylistManager, artwork: ArtworkStore) {
        self.registry = registry
        self.playlists = playlists
        self.artwork = artwork
        // 리모컨이 늘 닿도록 백그라운드 유지는 항상 켠다(이전에 꺼 둔 값도 무시한다).
        self.backgroundRemoteEnabled = true
        self.bitPerfectMode = UserDefaults.standard.bool(forKey: Self.bitPerfectKey)
        self.autoSampleRate = UserDefaults.standard.object(forKey: Self.autoSampleRateKey) as? Bool ?? true
        self.onlineLyrics = UserDefaults.standard.object(forKey: Self.onlineLyricsKey) as? Bool ?? true
        // On unless the user has switched it off.
        self.liveDSD = UserDefaults.standard.object(forKey: Self.liveDSDKey) as? Bool ?? true
        self.skipUnplayable = UserDefaults.standard.object(forKey: Self.skipUnplayableKey) as? Bool ?? true
        self.streamFLAC = UserDefaults.standard.object(forKey: Self.streamFLACKey) as? Bool ?? true
        #if targetEnvironment(macCatalyst)
        self.dsdOverDoP = UserDefaults.standard.object(forKey: Self.dsdOverDoPKey) as? Bool ?? false
        #else
        self.dsdOverDoP = UserDefaults.standard.object(forKey: Self.dsdOverDoPKey) as? Bool ?? true
        #endif
        super.init()
        configureAudioSession()
        observeSystemVolume()
        refreshOutputRoute()
        configureRemoteCommands()
        observeAppLifecycle()
        observeAudioSessionEvents()
    }

    // MARK: - Public transport

    /// Replaces the queue with `tracks` and starts playback at `index`.
    /// Pass `fromPlaylist` when starting from a playlist so next/previous stay in sync.
    func play(tracks: [Track], startAt index: Int, fromPlaylist playlistID: UUID? = nil) {
        guard tracks.indices.contains(index) else { return }
        unshuffledQueue = tracks
        if isShuffled {
            // Shuffle stays on across new queues; play the chosen track first.
            activePlaylistID = nil
            let startTrack = tracks[index]
            var rest = tracks
            rest.remove(at: index)
            rest.shuffle()
            queue = [startTrack] + rest
            loadAndPlay(index: 0)
        } else {
            activePlaylistID = playlistID
            queue = tracks
            loadAndPlay(index: index)
        }
    }

    /// Cycles repeat off → all → one (Apple Music order).
    func cycleRepeatMode() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
        updateNowPlaying()
    }

    /// Toggles shuffle, keeping the current track playing.
    func toggleShuffle() {
        let playing = currentTrack
        if isShuffled {
            if !unshuffledQueue.isEmpty { queue = unshuffledQueue }
            isShuffled = false
        } else {
            activePlaylistID = nil      // detach from live playlist order
            unshuffledQueue = queue
            var rest = queue
            if let playing, let idx = rest.firstIndex(of: playing) { rest.remove(at: idx) }
            rest.shuffle()
            queue = (playing.map { [$0] } ?? []) + rest
            isShuffled = true
        }
        if let playing { currentIndex = queue.firstIndex(of: playing) }
        updateNowPlaying()
        noteTransportEvent()
    }

    func togglePlayPause() {
        guard let player else {
            if let i = currentIndex { loadAndPlay(index: i) }
            noteTransportEvent()
            return
        }
        if player.isPlaying {
            pausePlayback()
        } else {
            resumePlayback()
        }
    }

    func resumePlayback() {
        guard let player else {
            if let i = currentIndex { loadAndPlay(index: i) }
            noteTransportEvent()
            return
        }
        guard !player.isPlaying else { return }
        if let problem = doPPlaybackProblem() {
            errorMessage = problem
            return
        }
        player.play()
        isPlaying = true
        startTicker()
        updateNowPlaying()
        noteTransportEvent()
    }

    /// Non-nil when DSD (DoP) can't be played safely. Unless a DAC recognises the
    /// markers, DoP is just full-scale PCM noise, so it must only go to a USB DAC
    /// (not a speaker, headphones, Bluetooth, AirPlay, …) and at unity gain —
    /// below-maximum system volume corrupts the markers too.
    func doPPlaybackProblem(assumingDoP: Bool = false) -> String? {
        guard isDoPPlayback || assumingDoP else { return nil }
        if assumingDoP, !dsdOverDoP { return "DoP is turned off in Settings (DSD is converted to PCM)." }
        #if targetEnvironment(macCatalyst)
        if MacOutputDevice.isUSBOutput() != true {
            return Self.doPRouteMessage
        }
        #elseif os(iOS)
        refreshOutputRoute()
        if outputRoute?.kind != .usb {
            return Self.doPRouteMessage
        }
        #endif
        if let volume = systemVolume, volume < 0.999 {
            return "DSD (DoP) needs the system volume at maximum — otherwise it plays as loud noise. Raise the volume to 100% and try again."
        }
        return nil
    }

    private static let doPRouteMessage = "DSD (DoP) can only be played to a USB DAC. On a speaker, headphones, Bluetooth or AirPlay it would play as loud noise — connect your DAC (input set to USB-DAC) and try again."


    func pausePlayback() {
        guard let player, player.isPlaying else { return }
        player.pause()
        isPlaying = false
        updateNowPlaying()
        noteTransportEvent()
    }

    /// Starts playback at an existing queue index.
    func play(at index: Int) {
        guard queue.indices.contains(index) else { return }
        loadAndPlay(index: index)
        noteTransportEvent()
    }

    /// Appends tracks to the current queue without interrupting playback.
    func enqueue(tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        if queue.isEmpty {
            play(tracks: tracks, startAt: 0, fromPlaylist: nil)
            return
        }
        activePlaylistID = nil
        queue.append(contentsOf: tracks)
        unshuffledQueue.append(contentsOf: tracks)
        prefetchUpcoming()
    }

    /// Inserts a track to play immediately after the current one ("Play Next").
    /// If nothing is playing, starts it right away.
    func playNext(_ track: Track) {
        guard currentIndex != nil, !queue.isEmpty else {
            play(tracks: [track], startAt: 0)
            return
        }
        activePlaylistID = nil
        let insertAt = min((currentIndex ?? -1) + 1, queue.count)
        queue.insert(track, at: insertAt)
        unshuffledQueue.append(track)
        prefetchUpcoming()
        noteTransportEvent()
    }

    /// Reorders queued tracks (Queue editor), keeping the current track current.
    func moveQueue(fromOffsets source: IndexSet, toOffset destination: Int) {
        // A remote can send stale indices; ignore anything out of range instead of trapping.
        guard !source.isEmpty, source.allSatisfy({ queue.indices.contains($0) }),
              (0...queue.count).contains(destination) else { return }
        let playing = currentTrack
        queue.move(fromOffsets: source, toOffset: destination)
        if let playing { currentIndex = queue.firstIndex(of: playing) }
        prefetchUpcoming()
        noteTransportEvent()
    }

    /// Empties the queue and stops playback ("Clear").
    func clearQueue() {
        stop()
        unshuffledQueue = []
        isShuffled = false
    }

    // MARK: - Play history

    /// Records a track as just-played at the top of the history (deduped, capped).
    private func recordHistory(_ track: Track) {
        consecutiveSkips = 0                      // a track started, so the skipping streak is over
        history.removeAll { $0.id == track.id }
        history.insert(track, at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
    }

    func removeFromHistory(at offsets: IndexSet) {
        history.remove(atOffsets: offsets)
    }

    func clearHistory() {
        history.removeAll()
    }

    /// Removes tracks at the given indices. Stops playback if the queue becomes empty.
    func removeFromQueue(at offsets: IndexSet) {
        guard !offsets.isEmpty, !queue.isEmpty else { return }
        activePlaylistID = nil

        let oldIndex = currentIndex ?? 0
        let removingCurrent = offsets.contains(oldIndex)

        var updated = queue
        var removedIDs = Set<String>()
        for index in offsets.sorted(by: >) where updated.indices.contains(index) {
            removedIDs.insert(updated[index].id)
            updated.remove(at: index)
        }
        unshuffledQueue.removeAll { removedIDs.contains($0.id) }

        guard !updated.isEmpty else {
            stop()
            return
        }

        let removedBefore = offsets.filter { $0 < oldIndex }.count
        let newIndex = removingCurrent
            ? min(oldIndex, updated.count - 1)
            : oldIndex - removedBefore

        queue = updated

        if removingCurrent {
            if isPlaying {
                loadAndPlay(index: newIndex)
            } else {
                selectTrack(at: newIndex)
            }
        } else {
            currentIndex = newIndex
            updateNowPlaying()
        }
        prefetchUpcoming()
        noteTransportEvent()
    }

    func next() {
        // 대기열의 마지막 곡에서 다음으로 가려는데 예약된 구간이 있으면, 처음으로 돌아가지 않고 예약된 쪽으로 넘어간다
        if let i = currentIndex, queue.indices.contains(i), i + 1 >= queue.count,
           repeatMode == .off, chainPendingProvider?() == true {
            pausePlayback()
            onQueueFinished?()
            return
        }
        guard let i = resolvedCurrentIndex() ?? currentIndex,
              queue.indices.contains(i),
              queue.count > 1 else { return }

        let nextIndex = i + 1 < queue.count ? i + 1 : 0
        if isPlaying {
            loadAndPlay(index: nextIndex)
        } else {
            selectTrack(at: nextIndex)
        }
        noteTransportEvent()
    }

    func previous() {
        guard let i = resolvedCurrentIndex() ?? currentIndex,
              queue.indices.contains(i) else { return }

        if isPlaying {
            if i == 0 {
                guard queue.count > 1 else {
                    if currentTime > 3 { seek(to: 0) }
                    return
                }
                loadAndPlay(index: queue.count - 1)
            } else if currentTime > 3 {
                seek(to: 0)
            } else {
                loadAndPlay(index: i - 1)
            }
        } else {
            guard queue.count > 1 else { return }
            let previousIndex = i == 0 ? queue.count - 1 : i - 1
            selectTrack(at: previousIndex)
        }
        noteTransportEvent()
    }

    /// Sets the software output volume (0.0…1.0) and applies it to the current
    /// player. Persisted so it survives relaunch.
    func setVolume(_ newValue: Double) {
        guard !bitPerfectMode, !isDoPPlayback else { return }
        let clamped = min(max(newValue, 0), 1)
        guard clamped != volume else { return }
        volume = clamped
        player?.volume = Float(clamped)
        UserDefaults.standard.set(clamped, forKey: "outputVolume")
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        // DoP files carry DSD silence before and after the music; the track's own
        // timeline excludes it.
        let duration = max(0, player.duration - 2 * timeOffset)
        guard duration.isFinite, duration > 0 else {
            player.currentTime = 0
            currentTime = 0
            updateNowPlaying()
            return
        }
        let clamped = max(0, min(time, duration))
        guard clamped.isFinite else { return }
        player.currentTime = clamped + timeOffset
        currentTime = max(0, player.currentTime - timeOffset)
        updateNowPlaying()
        noteTransportEvent()
    }

    func stop() {
        loadTask?.cancel()
        clearPrefetch()
        tearDownPlayback(keepQueue: false)
        clearRecentlyPlayed()
        isLoading = false
        currentCatalogInfo = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        noteTransportEvent()
    }

    // MARK: - Prefetch

    /// The next queue indices that will play after the current one (with repeat-all
    /// wraparound), used to pre-download upcoming tracks.
    private func upcomingIndices() -> [Int] {
        guard let current = currentIndex, !queue.isEmpty else { return [] }
        var result: [Int] = []
        var idx = current
        while result.count < prefetchDepth {
            let nextIdx: Int
            if idx + 1 < queue.count {
                nextIdx = idx + 1
            } else if repeatMode == .all {
                nextIdx = 0
            } else {
                break
            }
            if nextIdx == current { break }   // repeat-one / single-item queue
            result.append(nextIdx)
            idx = nextIdx
        }
        return result
    }

    private func upcomingTrackIDs() -> Set<String> {
        Set(upcomingIndices().map { queue[$0].id })
    }

    /// Pre-downloads upcoming tracks to local temp files (and releases prefetched
    /// files no longer upcoming). Local sources are skipped — they're already instant.
    private func prefetchUpcoming() {
        let wanted = upcomingTrackIDs()

        for (trackID, task) in prefetchTasks where !wanted.contains(trackID) {
            task.cancel()
            prefetchTasks[trackID] = nil
        }
        for (trackID, resource) in prefetched where !wanted.contains(trackID) {
            registry.source(for: resource.sourceID)?.releaseTemporaryURL(resource.url)
            prefetched[trackID] = nil
        }

        for index in upcomingIndices() {
            let track = queue[index]
            guard prefetched[track.id] == nil, prefetchTasks[track.id] == nil,
                  recentlyPlayed[track.id] == nil else { continue }   // already cached
            guard let source = registry.source(for: track.sourceID) else { continue }
            // Never read ahead on an optical drive: ripping upcoming tracks while
            // the current one plays makes the drive seek-thrash and macOS can
            // eject the disc as unreadable. CD tracks are ripped just-in-time.
            if source.kind == .audioCD { continue }
            if source.directURL(forPath: track.path) != nil { continue }   // local: no download
            // DSD from a share streams when it starts; don't download it ahead.
            let upcomingExt = (track.path as NSString).pathExtension.lowercased()
            if liveDSD, source is ByteStreamingSource, Self.isDSDPath(track.path, ext: upcomingExt) { continue }
            if streamFLAC, source is ByteStreamingSource, StreamedPCM.extensions.contains(upcomingExt) { continue }

            prefetchTasks[track.id] = Task { [weak self] in
                let url = try? await source.fileURL(forPath: track.path)
                await MainActor.run {
                    guard let self else {
                        if let url { source.releaseTemporaryURL(url) }
                        return
                    }
                    self.prefetchTasks[track.id] = nil
                    guard let url else { return }
                    if self.upcomingTrackIDs().contains(track.id) {
                        self.prefetched[track.id] = (source.id, url)
                    } else {
                        source.releaseTemporaryURL(url)   // no longer upcoming
                    }
                }
            }
        }
    }

    /// Apple Music 에서 파일 재생으로 넘어가기 직전에, 다음에 재생할 첫 파일을 미리 내려받아 둔다
    /// (공유 폴더 파일의 다운로드 대기를 없앤다). 로컬·CD·스트리밍 재생 파일은 건너뛴다.
    func prewarm(_ track: Track) {
        guard prefetched[track.id] == nil, prefetchTasks[track.id] == nil,
              let source = registry.source(for: track.sourceID),
              source.kind != .audioCD, source.directURL(forPath: track.path) == nil else { return }
        let ext = (track.path as NSString).pathExtension.lowercased()
        if liveDSD, source is ByteStreamingSource, Self.isDSDPath(track.path, ext: ext) { return }
        if streamFLAC, source is ByteStreamingSource, StreamedPCM.extensions.contains(ext) { return }
        prefetchTasks[track.id] = Task { [weak self] in
            let url = try? await source.fileURL(forPath: track.path)
            await MainActor.run {
                guard let self else { if let url { source.releaseTemporaryURL(url) }; return }
                self.prefetchTasks[track.id] = nil
                guard let url else { return }
                if self.prefetched[track.id] == nil { self.prefetched[track.id] = (source.id, url) }
                else { source.releaseTemporaryURL(url) }
            }
        }
    }

    /// Cancels in-flight prefetches and releases every prefetched temp file.
    private func clearPrefetch() {
        prefetchTasks.values.forEach { $0.cancel() }
        prefetchTasks.removeAll()
        for resource in prefetched.values {
            registry.source(for: resource.sourceID)?.releaseTemporaryURL(resource.url)
        }
        prefetched.removeAll()
    }

    private func noteTransportEvent() {
        transportEventID += 1
    }

    /// Advances when the current track finishes playing, honoring the repeat mode.
    private func advanceAfterPlaybackEnded() {
        switch repeatMode {
        case .one:
            if let i = currentIndex, queue.indices.contains(i) {
                loadAndPlay(index: i)            // replay the same track
            }
        case .all:
            if queue.count <= 1 {
                if let i = currentIndex { loadAndPlay(index: i) }
            } else {
                next()                            // wraps to the start at the end
            }
        case .off:
            let current = resolvedCurrentIndex() ?? currentIndex
            if let current, current + 1 < queue.count {
                loadAndPlay(index: current + 1)
            } else {
                // End of queue: stop advancing but keep the queue and selection.
                isPlaying = false
                ticker?.cancel()
                updateNowPlaying()
                onQueueFinished?()
            }
        }
    }

    // MARK: - Loading

    /// Keeps the queue aligned with the active playlist and returns the current index.
    private func resolvedCurrentIndex() -> Int? {
        guard let playlistID = activePlaylistID,
              let playlist = playlists.playlist(for: playlistID) else {
            return currentIndex
        }

        let tracks = playlist.tracks
        guard !tracks.isEmpty else {
            Task { @MainActor [weak self] in self?.stop() }
            return nil
        }

        let playingID = currentTrack?.id
        queue = tracks

        let resolved: Int
        if let playingID, let index = tracks.firstIndex(where: { $0.id == playingID }) {
            resolved = index
        } else if let i = currentIndex, tracks.indices.contains(i) {
            resolved = i
        } else {
            resolved = 0
        }

        currentIndex = resolved
        return resolved
    }

    func loadAndPlay(index: Int) {
        guard queue.indices.contains(index) else { return }
        // A double-click (or double-tap) sends the same request twice within a fraction of a
        // second; restarting the track that just began only makes a second gap and a second load.
        let now = ProcessInfo.processInfo.systemUptime
        let id = queue[index].id
        if let last = lastPlayRequest, last.id == id, now - last.time < 0.6 {
            DiagnosticsLog.log("play", "ignored a repeated request for \"\(queue[index].title)\"")
            return
        }
        lastPlayRequest = (id, now)
        loadTask?.cancel()
        tearDownPlayback(keepQueue: true)
        currentIndex = index
        currentCatalogInfo = nil   // resolved fresh for the new track
        let track = queue[index]
        isLoading = true
        errorMessage = nil
        lastStreamFailure = nil
        DiagnosticsLog.log("play", "load \"\(track.title)\" [\((track.path as NSString).pathExtension.lowercased())] source \(track.sourceID)")

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard let source = self.registry.source(for: track.sourceID) else {
                    // A folder you added (external drive, iCloud…) vs a server: say which.
                    throw track.sourceID.hasPrefix("local:") ? FileSourceError.folderUnavailable
                                                             : FileSourceError.notConnected
                }
                // Instant DSD from a network share: play straight from ranged reads, with no
                // download first (a cached or prefetched copy is used as before).
                let streamExt = (track.path as NSString).pathExtension.lowercased()
                // Skipping through tracks quickly: let the last one win before any engine,
                // decoder or network read is set up for the ones in between.
                if source is ByteStreamingSource,
                   (self.streamFLAC && StreamedPCM.extensions.contains(streamExt)) || (self.liveDSD && Self.isDSDPath(track.path, ext: streamExt)) {
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
                if self.liveDSD, let streaming = source as? ByteStreamingSource,
                   Self.isDSDPath(track.path, ext: streamExt),
                   self.prefetched[track.id] == nil, self.recentlyPlayed[track.id] == nil {
                    if await self.startStreamedDSD(source: source, streaming: streaming, track: track) { return }
                    try Task.checkCancellation()
                }

                // FLAC / WAV / AIFF from a share plays from ranged reads, with no download first.
                if self.streamFLAC, let streaming = source as? ByteStreamingSource,
                   StreamedPCM.extensions.contains(streamExt),
                   self.prefetched[track.id] == nil, self.recentlyPlayed[track.id] == nil {
                    if await self.startStreamedFLAC(source: source, streaming: streaming, track: track) { return }
                    try Task.checkCancellation()
                }

                // Use a pre-downloaded copy if we prefetched this track; otherwise
                // fetch it now (downloading from SMB).
                let sourceURL: URL
                if let prefetchedResource = self.prefetched[track.id] {
                    self.prefetched[track.id] = nil   // ownership transfers to playback
                    sourceURL = prefetchedResource.url
                } else if let cached = self.takeRecentlyPlayed(track.id) {
                    sourceURL = cached.url             // replayed from cache — no re-download
                } else {
                    let downloadStart = ProcessInfo.processInfo.systemUptime
                    DiagnosticsLog.log("download", "fetching \"\(track.title)\" from \(track.sourceID)" + (self.lastStreamFailure.map { " (stream unavailable: \($0))" } ?? ""))
                    sourceURL = try await source.fileURL(forPath: track.path)
                    let size = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path))?[.size] as? Int64
                    DiagnosticsLog.log("download", "fetched \"\(track.title)\" " + (size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) + " " } ?? "")
                                       + "in \(String(format: "%.1f", ProcessInfo.processInfo.systemUptime - downloadStart)) s")
                }
                try Task.checkCancellation()
                if Task.isCancelled { source.releaseTemporaryURL(sourceURL); return }

                // Decode formats Core Audio can't play natively (e.g. Ogg/Opus)
                // to a temporary PCM file off the main thread.
                let ext = (track.path as NSString).pathExtension.lowercased()

                // A FLAC / WAV / AIFF on this device (e.g. an external drive) plays with the
                // built-in decoder too: it rides out a drive that stalls, and joins tracks
                // without a gap. A file the decoder can't open falls through to Core Audio.
                if self.streamFLAC, StreamedPCM.extensions.contains(ext),
                   source.directURL(forPath: track.path) != nil,
                   // Opening reads the file's header off the main thread: an external drive may have to spin up.
                   let decoder = try? await Self.blocking({
                       try StreamedPCM.open(source: try FileByteSource(url: sourceURL), fileExtension: ext)
                   }),
                   let backend = await self.makeLivePCM(decoder: decoder, ext: ext) {
                    if Task.isCancelled { backend.stop() }
                    try Task.checkCancellation()
                    self.beginLiveDSD(backend, sourceURL: sourceURL, track: track, sourceID: source.id)
                    return
                }

                // Instant DSD: play it while converting, with no temporary file.
                if self.liveDSD,
                   DSDDoPDecoder.supportedExtensions.contains(ext) || ext == SACDVirtualPath.trackExtension {
                    let mode: DSDOutputMode = self.doPPlaybackProblem(assumingDoP: true) == nil ? .dop : .pcm
                    if let backend = await self.makeLiveDSD(sourceURL: sourceURL, mode: mode) {
                        if Task.isCancelled { backend.stop() }
                        try Task.checkCancellation()
                        self.beginLiveDSD(backend, sourceURL: sourceURL, track: track, sourceID: source.id)
                        return
                    }
                    // Couldn't start live (e.g. the output can't carry it): convert instead.
                }

                DiagnosticsLog.log("play", "decoding \"\(track.title)\" [\(ext)] with Core Audio")
                let playable: PlayableAudio
                do {
                    // DSD goes out as DoP only to a USB DAC at full volume;
                    // anywhere else it's converted to PCM (safe on any output).
                    let dsdMode: DSDOutputMode = self.doPPlaybackProblem(assumingDoP: true) == nil ? .dop : .pcm
                    let isDSD = DSDDoPDecoder.supportedExtensions.contains(ext) || ext == SACDVirtualPath.trackExtension
                    if isDSD { self.loadingDetail = "Converting DSD…" }
                    playable = try await AudioDecoderRegistry.shared.prepare(sourceURL: sourceURL, fileExtension: ext,
                                                                              dsdMode: dsdMode) { [weak self] fraction in
                        let percent = Int(fraction * 100)
                        Task { @MainActor in self?.loadingDetail = "Converting DSD… \(percent)%" }
                    }
                } catch {
                    source.releaseTemporaryURL(sourceURL)
                    throw error
                }
                try Task.checkCancellation()
                if Task.isCancelled { playable.cleanup(); source.releaseTemporaryURL(sourceURL); return }
                await self.startPlayback(playable: playable, sourceURL: sourceURL, track: track, sourceID: source.id, autoPlay: true)
            } catch is CancellationError {
                // ignored
            } catch {
                self.failedToLoad((error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                                  trackIndex: index)
            }
        }
    }

    /// A track couldn't be opened. Either skip to the next one (with a short note) or, when
    /// skipping is off, there is nothing left to try, or every track in the queue has failed in a
    /// row, stop and say why.
    private func failedToLoad(_ message: String, trackIndex: Int) {
        isLoading = false
        DiagnosticsLog.log("error", message)
        let title = queue.indices.contains(trackIndex) ? queue[trackIndex].title : "track"
        let next: Int? = trackIndex + 1 < queue.count ? trackIndex + 1 : (repeatMode == .all ? 0 : nil)
        guard skipUnplayable, queue.count > 1, consecutiveSkips < queue.count - 1, let next, next != trackIndex else {
            let streak = consecutiveSkips
            consecutiveSkips = 0
            errorMessage = streak > 0
                ? "\(streak + 1) tracks in a row couldn't be played, so playback stopped. Last: \(message)"
                : message
            return
        }
        consecutiveSkips += 1
        DiagnosticsLog.log("skip", "skipping \"\(title)\"; next is #\(next + 1)")
        showSkipNotice("Skipped “\(title)” — couldn't be opened")
        loadAndPlay(index: next)
    }

    private func showSkipNotice(_ text: String) {
        skipNotice = text
        skipNoticeTask?.cancel()
        skipNoticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if !Task.isCancelled { self?.skipNotice = nil }
        }
    }

    /// Gives up on a track that is still being fetched (e.g. the server can't be reached
    /// from this network). The queue and the selected track stay as they are.
    func cancelLoading() {
        guard isLoading else { return }
        DiagnosticsLog.log("play", "loading cancelled by the user")
        loadTask?.cancel()
        loadTask = nil
        clearPrefetch()
        isLoading = false
        loadingDetail = nil
        errorMessage = nil
        updateNowPlaying()
        noteTransportEvent()
    }

    /// Stops the active player without clearing the queue or current index.
    private func tearDownPlayback(keepQueue: Bool) {
        gaplessTask?.cancel()
        gaplessTask = nil
        gaplessNext = nil
        gaplessHandled = 0
        gaplessEpoch = 0
        player?.stop()
        player?.detach()
        player = nil
        dopLabel = nil
        dsdPCMLabel = nil
        rateReduction = nil
        timeOffset = 0
        ticker?.cancel()
        cleanupTemp()
        isPlaying = false
        currentTime = 0
        duration = 0
        if !keepQueue {
            currentIndex = nil
            activePlaylistID = nil
            queue = []
            // Fully stopped: let audio-CD detection resume touching the drive.
            registry.setCDWatchSuspended(false)
        }
    }

    /// Moves the playhead to another queue entry without starting playback.
    private func selectTrack(at index: Int) {
        guard queue.indices.contains(index) else { return }
        loadTask?.cancel()
        tearDownPlayback(keepQueue: true)
        currentIndex = index
        currentCatalogInfo = nil
        isLoading = false
        updateNowPlaying()
    }

    private func startPlayback(playable: PlayableAudio, sourceURL: URL, track: Track, sourceID: String, autoPlay: Bool = true) async {
        cleanupTemp()
        let isCD = registry.source(for: sourceID)?.kind == .audioCD
        // Suspend the audio-CD detection poll BEFORE we touch the disc (the
        // header read below, then streaming): probing the drive concurrently
        // with reads ejects the disc.
        if isCD { registry.setCDWatchSuspended(true) }
        do {
            // Match the hardware (USB DAC) to the file's native sample rate so the
            // system performs no resampling — bit-perfect output for the amp.
            // (The header read and the session calls run off the main thread: an external
            // drive may still be waking up, and a USB DAC may be switching rate.)
            if let format = await Self.nativeFormat(of: playable.url) {
                await applyPreferredHardwareRateAsync(format.rate, channels: format.channels)
            }
            guard !Task.isCancelled else {
                playable.cleanup()
                registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL)
                return
            }

            // DSD arrives as DoP inside 24-bit PCM: refuse to start it where the
            // system volume would corrupt the stream (loud noise).
            dopLabel = playable.isDoP ? (playable.dsdLabel ?? Self.dsdLabel(forDoPFileAt: playable.url)) : nil
            dsdPCMLabel = playable.isDoP ? nil : playable.dsdLabel
            timeOffset = playable.isDoP ? DSDDoPDecoder.silenceSeconds : 0
            if let problem = doPPlaybackProblem() {
                dopLabel = nil
                playable.cleanup()
                registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL)
                isLoading = false
                errorMessage = problem
                return
            }

            let newPlayer: AVAudioPlayer
            do {
                newPlayer = try AVAudioPlayer(contentsOf: playable.url)
            } catch {
                DiagnosticsLog.log("play", "Core Audio refused the file: \(error.localizedDescription)")
                // Core Audio refused the file (e.g. an unusual WAV header it won't open):
                // try our own FLAC / WAV / AIFF decoder on the local copy before giving up.
                if !playable.isDoP, let backend = await makeLivePCM(fileURL: playable.url) {
                    guard !Task.isCancelled else {
                        backend.stop()
                        playable.cleanup()
                        registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL)
                        return
                    }
                    beginLiveDSD(backend, sourceURL: sourceURL, track: track, sourceID: sourceID)
                    return
                }
                throw error
            }
            newPlayer.delegate = self
            newPlayer.volume = Float(effectiveVolume)
            newPlayer.enableRate = false // no time-stretch/rate resampling in the path
            newPlayer.prepareToPlay()
            player = newPlayer
            duration = max(0, newPlayer.duration - 2 * timeOffset)
            currentTime = 0
            isLoading = false
            activeResource = (sourceID, sourceURL, playable.temporaryURL, track.id)
            if autoPlay {
                if newPlayer.play() {
                    isPlaying = true
                    startTicker()
                } else {
                    // The output refused (a USB DAC still switching rate or mode). Retry off the
                    // main thread; the rest of the setup continues meanwhile.
                    isPlaying = false
                    retryStartOutput(newPlayer, playable: playable, sourceID: sourceID, sourceURL: sourceURL)
                }
            } else {
                isPlaying = false
            }
            recordHistory(track)
            playlists.recordPlayed(track)
            refreshOutputSampleRateSoon()
            // A DoP file's rate is its PCM carrier (e.g. 352.8 kHz for DSD128), which is
            // what the hardware must match; AVAudioPlayer's own `format` can report a
            // different (capped) processing rate, which made the rate check cry wolf.
            var trackRate = newPlayer.format.sampleRate
            if playable.isDoP, let carrier = (try? AVAudioFile(forReading: playable.url))?.fileFormat.sampleRate,
               carrier > 0 {
                trackRate = carrier
            }
            updateTrackSampleRate(trackID: track.id, sampleRate: trackRate)
            updateNowPlaying()
            // Audio CDs carry no embedded tags, and reading the file for tags
            // would seek against AVAudioPlayer streaming the same track off the
            // disc. Instead pull album/artist/titles from the MusicBrainz disc
            // lookup (network only, no disc read).
            if isCD {
                #if targetEnvironment(macCatalyst)
                loadCDMetadata(trackID: track.id, sourceID: sourceID)
                #endif
            } else {
                // DSD tags live in the source file (the converted WAV has none).
                let isDSD = DSDDoPDecoder.supportedExtensions.contains(sourceURL.pathExtension.lowercased())
                loadMetadata(for: isDSD ? sourceURL : playable.url, trackID: track.id)
            }
            prefetchUpcoming()   // get the next track(s) ready while this one plays
        } catch {
            playable.cleanup()
            registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL)
            failedToLoad("Couldn't play \(track.title): \(error.localizedDescription)"
                         + (lastStreamFailure.map { " (Streaming failed: \($0))" } ?? ""),
                         trackIndex: queueIndexOfPlaying(track.id) ?? currentIndex ?? 0)
        }
    }

    /// Lyrics from a Vorbis-style tag map.
    private static func embeddedLyrics(in tags: [String: String]) -> String? {
        ["LYRICS", "UNSYNCEDLYRICS", "UNSYNCED LYRICS"].compactMap { tags[$0] }.first { !$0.isEmpty }
    }

    /// Plays a local FLAC / WAV / AIFF with our own decoder on the live engine.
    private func makeLivePCM(fileURL: URL) async -> DSDLivePlayback? {
        let ext = fileURL.pathExtension.lowercased()
        guard StreamedPCM.extensions.contains(ext),
              let source = try? FileByteSource(url: fileURL),
              let decoder = try? StreamedPCM.open(source: source, fileExtension: ext) else { return nil }
        return await makeLivePCM(decoder: decoder, ext: ext)
    }

    /// The live engine for an already-open decoder; the session's rate change happens off the main thread.
    private func makeLivePCM(decoder: StreamedPCMDecoder, ext: String) async -> DSDLivePlayback? {
        await applyPreferredHardwareRateAsync(Double(decoder.sampleRate), channels: 2)
        return buildLivePCM(decoder: decoder, ext: ext)
    }

    /// Engine setup once the hardware rate has been requested.
    private func buildLivePCM(decoder: StreamedPCMDecoder, ext: String) -> DSDLivePlayback? {
        let rate = Double(decoder.sampleRate)
        let pcm = PCMSource(sampleRate: rate, durationSeconds: decoder.durationSeconds,
                            label: StreamedPCM.label(forExtension: ext),
                            next: { try decoder.nextSamples() },
                            seek: { try decoder.seek(toSeconds: $0) })
        guard let backend = try? preparedPCMBackend(pcm) else { return nil }
        return backend
    }

    /// Builds and starts the live engine for `pcm`. The output rate the file is reduced to comes from the session, which can
    /// still report an older value while a USB DAC has already switched; once the engine is running its own rate is the
    /// truth, so if it turns out to be as fast as the file the engine is rebuilt without the reduction (bit-perfect).
    private func preparedPCMBackend(_ pcm: PCMSource) throws -> DSDLivePlayback {
        var backend = DSDLivePlayback(pcm: pcm, hardwareRate: outputSampleRate)
        do {
            try backend.prepare()
        } catch DSDLiveError.hardwareFaster(let rate) {
            DiagnosticsLog.log("rate", "session said \(outputSampleRate.map { String(Int($0)) } ?? "unknown") Hz but the output runs at \(Int(rate)) Hz — playing at the file's full rate")
            outputSampleRate = rate
            backend.stop()
            backend = DSDLivePlayback(pcm: pcm, hardwareRate: rate)
            do { try backend.prepare() } catch { backend.stop(); throw error }
        } catch {
            backend.stop()
            throw error
        }
        return backend
    }

    /// A file's native sample rate and channel count, read off the main thread.
    private nonisolated static func nativeFormat(of url: URL) async -> (rate: Double, channels: Int)? {
        await withCheckedContinuation { (done: CheckedContinuation<(rate: Double, channels: Int)?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let file = try? AVAudioFile(forReading: url) else { done.resume(returning: nil); return }
                done.resume(returning: (file.fileFormat.sampleRate, Int(file.fileFormat.channelCount)))
            }
        }
    }

    /// Asks the output hardware to run at `rate` (and `channels`), verifying that it did. The
    /// AVAudioSession calls run on the audio-session queue so the main thread
    /// never waits on a USB DAC switching rate.
    private func applyPreferredHardwareRateAsync(_ rate: Double, channels: Int) async {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        // The background keep-alive is a silent 44.1 kHz stream; left running it would pin the
        // hardware to that rate (and block re-activation). It stops on the same serial queue.
        keepAlive.stop()
        // Another app's session (e.g. Apple Music, just paused) can keep the hardware at its own rate
        // for a while, so one request isn't always enough: ask again a few times, briefly apart,
        // before giving up (the live engine then has to reduce the file to the device's rate).
        for attempt in 0..<Self.rateRequestAttempts {
            let reached = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                AudioSessionQueue.queue.async {
                    Self.setSessionRate(rate, channels: channels)
                    done.resume(returning: abs(AVAudioSession.sharedInstance().sampleRate - rate) <= 1)
                }
            }
            if reached || Task.isCancelled { break }
            if attempt + 1 < Self.rateRequestAttempts {
                DiagnosticsLog.log("rate", "output still at \(Int(AVAudioSession.sharedInstance().sampleRate)) Hz, asked for \(Int(rate)) — asking again (\(attempt + 2)/\(Self.rateRequestAttempts))")
                try? await Task.sleep(nanoseconds: Self.rateRequestRetryDelay)
            }
        }
        #elseif targetEnvironment(macCatalyst)
        // Core Audio applies the device's new rate asynchronously and `match` polls for it,
        // so it runs off the main thread.
        let matchRate = autoSampleRate
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                if matchRate { _ = MacOutputDevice.match(trackRate: rate) }
                // A bigger I/O buffer keeps a USB DAC (especially behind the system's
                // sample-rate conversion, e.g. 192 → 96 kHz) from ticking.
                if let frames = MacOutputDevice.raiseBufferSize() {
                    DiagnosticsLog.log("rate", "output buffer \(frames) frames")
                }
                done.resume()
            }
        }
        #endif
        finishHardwareRateRequest(rate)
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    private nonisolated static func setSessionRate(_ rate: Double, channels: Int) {
        let session = AVAudioSession.sharedInstance()
        try? session.setPreferredSampleRate(rate)
        if channels > 0 {
            try? session.setPreferredOutputNumberOfChannels(min(channels, session.maximumOutputNumberOfChannels))
        }
        try? session.setActive(true)
        // The rate change is applied when the route is reconfigured, so verify it.
        // If the hardware didn't follow (e.g. a USB DAC still at the previous
        // track's rate), re-activate the session — no player is running at this
        // point — and ask again.
        if abs(session.sampleRate - rate) > 1 {
            try? session.setActive(false)
            try? session.setPreferredSampleRate(rate)
            try? session.setActive(true)
        }
    }
    #endif

    /// How many times the output rate is requested before the file is reduced to whatever the device runs at.
    private static let rateRequestAttempts = 5
    private static let rateRequestRetryDelay: UInt64 = 350_000_000

    private func finishHardwareRateRequest(_ rate: Double) {
        refreshOutputSampleRate()
        DiagnosticsLog.log("rate", "asked for \(Int(rate)) Hz; output is \(outputSampleRate.map { String(Int($0)) } ?? "unknown") Hz")
    }

    // MARK: - Starting output

    /// Second attempt at starting `newPlayer`: re-activates the audio session on the session
    /// queue, waits briefly without blocking the main thread, and plays again. If that fails
    /// too, says why.
    private func retryStartOutput(_ newPlayer: AVAudioPlayer, playable: PlayableAudio,
                                  sourceID: String, sourceURL: URL) {
        Task { @MainActor [weak self] in
            #if os(iOS) && !targetEnvironment(macCatalyst)
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                AudioSessionQueue.queue.async {
                    let session = AVAudioSession.sharedInstance()
                    try? session.setActive(false)
                    try? session.setActive(true)
                    done.resume()
                }
            }
            #endif
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, self.player === newPlayer else { return }   // the user moved on
            newPlayer.prepareToPlay()
            if newPlayer.play() {
                self.isPlaying = true
                self.startTicker()
                return
            }
            // Couldn't get sound out even after re-activating the session: say why.
            self.player = nil
            self.isPlaying = false
            playable.cleanup()
            self.activeResource = nil
            self.registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL)
            self.errorMessage = "The audio output didn't start. \(self.outputDiagnostics()) Reconnect the DAC (or switch the output) and try again."
        }
    }

    /// "(Output: SACD 30n, USB, 44100 Hz.)" for error messages.
    private func outputDiagnostics() -> String {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.outputs.first.map { "\($0.portName) (\($0.portType.rawValue))" } ?? "no output"
        return "(Output: \(route), \(Int(session.sampleRate)) Hz.)"
        #else
        return ""
        #endif
    }

    // MARK: - Live DSD

    /// Opens a DSD source and brings up the live engine; nil if it can't be played live.
    private func makeLiveDSD(sourceURL: URL, mode: DSDOutputMode) async -> DSDLivePlayback? {
        let reader: DSDStreamReader
        do {
            reader = try await Task.detached(priority: .userInitiated) {
                try DSDDoPDecoder.makeReader(sourceURL: sourceURL)
            }.value
        } catch {
            return nil
        }
        return await makeLiveDSD(reader: reader, mode: mode)
    }

    private func makeLiveDSD(reader: DSDStreamReader, mode: DSDOutputMode) async -> DSDLivePlayback? {
        guard let plan = try? DSDDoPDecoder.plan(for: reader, mode: mode) else { return nil }
        await applyPreferredHardwareRateAsync(Double(plan.outputRate), channels: 2)
        let backend = DSDLivePlayback(reader: reader, plan: plan)
        do {
            try backend.prepare()
        } catch {
            backend.stop()
            // DoP needs the hardware to run at the carrier rate (e.g. 176.4 kHz for DSD64). If the
            // output refused it, play the same file as ordinary PCM instead of giving up.
            if mode == .dop {
                DiagnosticsLog.log("play", "DoP not possible on this output (\(error.localizedDescription)); falling back to PCM")
                return await makeLiveDSD(reader: reader, mode: .pcm)
            }
            return nil
        }
        return backend
    }

    /// DSF / DFF or an SACD image track.
    private static func isDSDPath(_ path: String, ext: String) -> Bool {
        DSDDoPDecoder.supportedExtensions.contains(ext) || ext == SACDVirtualPath.trackExtension
    }

    /// Starts a DSD track straight from a share's ranged reads. False if it can't
    /// (the caller then downloads the file as before).
    private func startStreamedDSD(source: any FileSource, streaming: ByteStreamingSource, track: Track) async -> Bool {
        let ext = (track.path as NSString).pathExtension.lowercased()
        let mode: DSDOutputMode = doPPlaybackProblem(assumingDoP: true) == nil ? .dop : .pcm
        let reader: DSDStreamReader
        var tags: [String: String] = [:]
        do {
            if let virtual = SACDVirtualPath.split(track.path) {
                let stream = try await streaming.openByteStream(forPath: virtual.image)
                reader = try await Self.blocking {
                    try SACDTrackReader(source: SACDByteSectorSource(source: stream), trackNumber: virtual.track)
                }
            } else {
                let stream = try await streaming.openByteStream(forPath: track.path)
                tags = (try? await Self.blocking {
                    DSDTags.read(from: stream, fileExtension: ext)
                }) ?? [:]
                reader = try await Self.blocking {
                    try DSDDoPDecoder.makeReader(stream: stream, fileExtension: ext)
                }
            }
        } catch {
            return false
        }
        guard !Task.isCancelled, let backend = await makeLiveDSD(reader: reader, mode: mode) else { return false }
        // Preparing the engine waits on the DAC's rate change; the user may have moved on meanwhile.
        guard !Task.isCancelled else { backend.stop(); return false }
        beginLiveDSD(backend, sourceURL: nil, track: track, sourceID: source.id)
        if !tags.isEmpty { applyStreamedTags(tags, trackID: track.id) }
        loadStreamedMetadata(trackID: track.id, picture: nil, lyrics: nil, source: source, streaming: streaming,
                             folderPath: SACDVirtualPath.split(track.path)?.image ?? track.path)
        return true
    }

    /// Runs blocking work (network reads that wait on a semaphore) on its own thread.
    /// Swift's cooperative pool has few threads; several of these waiting at once —
    /// easy when skipping tracks quickly — would starve the reads they wait for.
    private static func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    /// Starts a FLAC / WAV / AIFF file straight from a share's ranged reads. False if it
    /// can't (the caller then downloads the file as before).
    private func startStreamedFLAC(source: any FileSource, streaming: ByteStreamingSource, track: Track) async -> Bool {
        let decoder: StreamedPCMDecoder
        let ext = (track.path as NSString).pathExtension.lowercased()
        let openStart = ProcessInfo.processInfo.systemUptime
        DiagnosticsLog.log("stream", "opening \(ext) stream for \"\(track.title)\"")
        do {
            let stream = try await streaming.openByteStream(forPath: track.path)
            decoder = try await Self.blocking {
                try StreamedPCM.open(source: stream, fileExtension: ext)
            }
        } catch {
            lastStreamFailure = error.localizedDescription      // shown if the download path fails too
            DiagnosticsLog.log("stream", "\(ext) stream could not start: \(error.localizedDescription)")
            return false
        }
        DiagnosticsLog.log("stream", "\(ext) opened in \(String(format: "%.1f", ProcessInfo.processInfo.systemUptime - openStart)) s: \(Int(decoder.sampleRate)) Hz, \(Int(decoder.durationSeconds)) s")
        guard !Task.isCancelled else {
            DiagnosticsLog.log("stream", "\(ext) stream cancelled before it started")
            return false
        }
        let rate = Double(decoder.sampleRate)
        let pcm = PCMSource(sampleRate: rate, durationSeconds: decoder.durationSeconds,
                            label: StreamedPCM.label(forExtension: ext),
                            next: { try decoder.nextSamples() },
                            seek: { try decoder.seek(toSeconds: $0) })
        await applyPreferredHardwareRateAsync(rate, channels: 2)
        guard !Task.isCancelled else {
            DiagnosticsLog.log("stream", "\(ext) stream cancelled while setting the output rate")
            return false
        }
        let backend: DSDLivePlayback
        do { backend = try preparedPCMBackend(pcm) } catch {
            lastStreamFailure = error.localizedDescription
            DiagnosticsLog.log("stream", "\(ext) engine could not start (output \(outputSampleRate.map { Int($0) } ?? 0) Hz): \(error.localizedDescription)")
            return false
        }
        DiagnosticsLog.log("stream", "\(StreamedPCM.label(forExtension: ext)) streaming, \(Int(rate)) Hz, \(Int(decoder.durationSeconds)) s")
        beginLiveDSD(backend, sourceURL: nil, track: track, sourceID: source.id)
        if !decoder.tags.isEmpty { applyStreamedTags(decoder.tags, trackID: track.id) }
        let picture = decoder.pictureBlock.flatMap { AlbumArtwork.parseFlacPicture($0) }
        let lyrics = Self.embeddedLyrics(in: decoder.tags)
        loadStreamedMetadata(trackID: track.id, picture: picture, lyrics: lyrics, source: source,
                             streaming: streaming, folderPath: track.path)
        return true
    }

    /// Cover art and album details for a track streamed from a share: there's no local
    /// file to read, so use the cover embedded in the stream (FLAC) or look it up online
    /// by artist and album, and fill the details panel from the Apple Music / iTunes catalog.
    private func loadStreamedMetadata(trackID: String, picture: Data?, lyrics: String?, source: any FileSource,
                                      streaming: ByteStreamingSource, folderPath: String) {
        guard let idx = queueIndexOfPlaying(trackID) else { return }
        let track = queue[idx]
        if artwork.hasCachedImage(for: track) {
            artwork.resolveStreamed(track: track, embedded: nil)          // loads it from the cache
        } else if let picture {
            artwork.resolveStreamed(track: track, embedded: picture)
        } else {
            // No embedded cover: a cover.jpg / folder.jpg next to the file, then the online lookup.
            // Each folder is probed once per run: every probe is a request to the server.
            let folderKey = "\(source.id)|\((folderPath as NSString).deletingLastPathComponent)"
            let probe = coverProbedFolders.insert(folderKey).inserted
            Task { [weak self] in
                let cover = probe ? await Self.sidecarCover(streaming: streaming, trackPath: folderPath) : nil
                self?.artwork.resolveStreamed(track: track, embedded: cover)
            }
        }
        Task { [weak self] in
            await self?.publishDetails(trackID: trackID, artist: track.artist, album: track.album,
                                       genre: track.genre, year: track.year, lyrics: { lyrics })
        }
    }

    /// A cover image (cover / folder / front .jpg, .png) in the track's folder on
    /// the share, read through ranged reads. Nil if there is none or it's over 16 MB.
    private static func sidecarCover(streaming: ByteStreamingSource, trackPath: String) async -> Data? {
        // The share's listings leave images out, so probe the usual names directly.
        let parent = (trackPath as NSString).deletingLastPathComponent
        var located: ByteSource?
        search: for name in ["cover", "folder", "front"] {
            for ext in ["jpg", "png", "jpeg"] {
                if Task.isCancelled { return nil }
                let path = parent.isEmpty ? "\(name).\(ext)" : "\(parent)/\(name).\(ext)"
                if let found = try? await streaming.openByteStream(forPath: path) {
                    located = found
                    break search
                }
            }
        }
        guard let stream = located else { return nil }
        let size = stream.size
        guard size > 0, size <= 16 << 20 else { return nil }
        return try? await Self.blocking { try stream.read(at: 0, length: Int(size)) }
    }

    /// Fills artist / album / year / genre from tags read over the stream.
    private func applyStreamedTags(_ tags: [String: String], trackID: String) {
        guard let idx = queueIndexOfPlaying(trackID) else { return }
        var track = queue[idx]
        if track.artist == nil { track.artist = tags["ARTIST"] ?? tags["ALBUMARTIST"] }
        if track.album == nil { track.album = tags["ALBUM"] }
        if track.year == nil { track.year = Self.releaseYear(from: tags["DATE"]) }
        if track.genre == nil { track.genre = tags["GENRE"] }
        if track.composer == nil { track.composer = tags["COMPOSER"] }
        if track.work == nil { track.work = tags["WORK"] }
        var updated = queue
        updated[idx] = track
        queue = updated
        if currentIndex == idx { updateNowPlaying() }
    }

    /// Makes `backend` the current playback and updates the player state like
    /// `startPlayback` does for a converted file.
    private func beginLiveDSD(_ backend: DSDLivePlayback, sourceURL: URL?, track: Track, sourceID: String) {
        // Normally torn down before the load; a start that raced a skip must not leave two playing.
        if let previous = player, previous !== backend {
            previous.detach()
            previous.stop()
            player = nil
        }
        cleanupTemp()
        let plan = backend.plan
        let isDSD = plan.dsdRate > 0
        dopLabel = plan.useDoP ? plan.label : nil
        dsdPCMLabel = isDSD && !plan.useDoP ? plan.label : nil
        timeOffset = 0
        if let problem = doPPlaybackProblem() {
            backend.stop()
            dopLabel = nil
            dsdPCMLabel = nil
            if let sourceURL { registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL) }
            isLoading = false
            errorMessage = problem
            return
        }
        backend.onFinished = { [weak self] in
            Task { @MainActor in self?.advanceAfterPlaybackEnded() }
        }
        backend.onFailed = { [weak self] message in
            Task { @MainActor in self?.errorMessage = message }
        }
        backend.volume = Float(effectiveVolume)
        DiagnosticsLog.log("play", "live engine: \(plan.label), output \(plan.outputRate) Hz\(plan.useDoP ? ", DoP" : "")"
                           + (backend.decimation > 1 ? " (file \(Int(backend.sourceRate)) Hz reduced ÷\(backend.decimation) to match the device)" : ""))
        if backend.decimation > 1 {
            rateReduction = RateReduction(from: backend.sourceRate, to: Double(plan.outputRate))
            DiagnosticsLog.log("rate", "WARNING: \(Int(backend.sourceRate)) Hz file reduced to \(plan.outputRate) Hz — the output did not switch, so this is not bit-perfect")
        } else {
            rateReduction = nil
        }
        player = backend
        duration = backend.duration
        currentTime = 0
        isLoading = false
        if let sourceURL {
            activeResource = (sourceID, sourceURL, nil, track.id)
        } else {
            activeResource = nil            // streamed: nothing local to release
        }
        backend.play()
        isPlaying = true
        startTicker()
        scheduleGaplessNext()
        recordHistory(track)
        playlists.recordPlayed(track)
        refreshOutputSampleRateSoon()
        updateTrackSampleRate(trackID: track.id, sampleRate: backend.sourceRate)
        updateNowPlaying()
        if let sourceURL { loadMetadata(for: sourceURL, trackID: track.id) }   // DSD tags live in the source file
        prefetchUpcoming()
    }

    /// "DSD64" / "DSD128" for a DoP carrier file, from its PCM rate.
    private static func dsdLabel(forDoPFileAt url: URL) -> String {
        guard let rate = (try? AVAudioFile(forReading: url))?.fileFormat.sampleRate else { return "DSD" }
        let multiple = Int((rate * 16 / 2_822_400).rounded())      // 44.1 kHz family
        let multiple48 = Int((rate * 16 / 3_072_000).rounded())    // 48 kHz family
        let isFamily44 = abs(rate * 16 - 2_822_400 * Double(multiple)) < 1
        return isFamily44 ? "DSD\(64 * multiple)" : "DSD\(64 * multiple48) (48 kHz)"
    }

    /// Re-reads the hardware rate shortly after playback starts: a USB DAC can
    /// take a moment to settle, so the value read before play() may be stale.
    private func refreshOutputSampleRateSoon() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            self?.refreshOutputSampleRate()
            // The engine may finish starting a moment later; read once more.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.refreshOutputSampleRate()
        }
    }

    func refreshOutputSampleRate() {
        #if targetEnvironment(macCatalyst)
        outputSampleRate = MacOutputDevice.currentRate()
        outputDeviceSummary = MacOutputDevice.deviceSummary()
        outputDeviceMaxRate = MacOutputDevice.maxRate()
        #elseif os(iOS)
        // While our own engine runs, its output node is the truth; the session value can lag behind it.
        if let live = player as? DSDLivePlayback, let rate = live.hardwareSampleRate {
            outputSampleRate = rate
        } else {
            outputSampleRate = AVAudioSession.sharedInstance().sampleRate
        }
        #endif
        refreshOutputRoute()
    }

    /// Reads where the session is currently routed (speaker, USB DAC, …).
    private func refreshOutputRoute() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard let port = AVAudioSession.sharedInstance().currentRoute.outputs.first else {
            outputRoute = nil
            return
        }
        let kind: OutputRoute.Kind
        switch port.portType {
        case .builtInSpeaker, .builtInReceiver, .headphones: kind = .builtIn
        case .usbAudio: kind = .usb
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: kind = .bluetooth
        case .airPlay: kind = .airPlay
        case .HDMI: kind = .hdmi
        default: kind = .other
        }
        outputRoute = OutputRoute(name: port.portName, kind: kind)
        #endif
    }

    private func startTicker() {
        ticker?.cancel()
        var tick = 0
        ticker = Timer.publish(every: 0.5, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, let player = self.player else { return }
                // 백그라운드(화면이 안 보임)에서는 화면을 다시 그릴 일이 없다. 0.5초마다 값을 바꾸면 SwiftUI 가 계속 갱신을
                // 계산해 CPU 를 쓰고, iOS 가 백그라운드 CPU 한도 초과로 앱을 종료한다. 4초에 한 번만 갱신한다.
                tick += 1
                if self.isInBackground, tick % 8 != 0 { self.checkGapless(); return }
                self.currentTime = max(0, player.currentTime - self.timeOffset)
                self.checkGapless()
            }
    }

    // MARK: - Gapless (streamed FLAC)

    /// Opens the next queued FLAC in the background and queues it on the running engine,
    /// so the join has no gap. Only when it's a streamed FLAC at the same sample rate.
    private func scheduleGaplessNext() {
        gaplessTask?.cancel()
        gaplessTask = nil
        guard streamFLAC, repeatMode != .one,
              let backend = player as? DSDLivePlayback, backend.isPCM, backend.wantsNext,
              let current = currentTrack,
              let index = upcomingIndices().first, queue.indices.contains(index) else { return }
        let track = queue[index]
        let ext = (track.path as NSString).pathExtension.lowercased()
        // (The same song queued twice in a row is a different entry and joins gaplessly like any other.)
        guard index != currentIndex, StreamedPCM.extensions.contains(ext),
              let source = registry.source(for: track.sourceID) else { return }
        // Where the next track's bytes come from: a share's ranged reads, or a file here.
        let streaming = source as? ByteStreamingSource
        let localURL = streaming == nil ? source.directURL(forPath: track.path) : nil
        guard streaming != nil || localURL != nil else { return }
        // A track already downloaded for a share plays from that copy. A file on this device has
        // nothing cached, so having played it recently (or the same song twice) doesn't rule out joining it.
        if localURL == nil, prefetched[track.id] != nil || recentlyPlayed[track.id] != nil { return }
        let currentID = current.id
        gaplessTask = Task { [weak self] in
            let opened: ByteSource?
            if let streaming { opened = try? await streaming.openByteStream(forPath: track.path) }
            else if let localURL { opened = try? FileByteSource(url: localURL) }
            else { opened = nil }
            guard let stream = opened,
                  let decoder = try? await Self.blocking({ try StreamedPCM.open(source: stream, fileExtension: ext) }),
                  !Task.isCancelled else { return }
            let pcm = PCMSource(sampleRate: Double(decoder.sampleRate),
                                durationSeconds: decoder.durationSeconds, label: StreamedPCM.label(forExtension: ext),
                                next: { try decoder.nextSamples() },
                                seek: { try decoder.seek(toSeconds: $0) })
            await MainActor.run {
                guard let self, self.currentTrack?.id == currentID,
                      let backend = self.player as? DSDLivePlayback, backend.wantsNext,
                      backend.queueNext(pcm) else { return }
                DiagnosticsLog.log("gapless", "next queued: \(track.title)")
                self.gaplessNext = GaplessNext(
                    track: track, index: index, duration: decoder.durationSeconds, tags: decoder.tags,
                    source: source, streaming: streaming, localURL: localURL,
                    picture: decoder.pictureBlock.flatMap { AlbumArtwork.parseFlacPicture($0) },
                    lyrics: Self.embeddedLyrics(in: decoder.tags))
            }
        }
    }

    /// Called every tick: follows the engine into the next track, or re-queues the next
    /// one after a seek pulled playback back.
    private func checkGapless() {
        guard let backend = player as? DSDLivePlayback, backend.isPCM else { return }
        let epoch = backend.rewindEpoch
        if epoch != gaplessEpoch {
            gaplessEpoch = epoch
            gaplessNext = nil
            scheduleGaplessNext()
        }
        while backend.completedSegments > gaplessHandled {
            gaplessHandled += 1
            guard let next = gaplessNext else { continue }
            gaplessNext = nil
            let id = next.track.id
            DiagnosticsLog.log("gapless", "advanced to: \(next.track.title)")
            // The same song can be in the queue twice: take the copy that was queued, not the first.
            guard let index = QueueIndex.ofGaplessNext(id: id, queuedAt: next.index, in: queue.map(\.id),
                                                       current: currentIndex) else { continue }
            currentIndex = index
            currentCatalogInfo = nil
            backend.segmentDuration = next.duration
            duration = next.duration
            currentTime = 0
            if let url = next.localURL {
                loadMetadata(for: url, trackID: id)                 // tags, cover, details and lyrics from the file
            } else if let streaming = next.streaming {
                if !next.tags.isEmpty { applyStreamedTags(next.tags, trackID: id) }
                loadStreamedMetadata(trackID: id, picture: next.picture, lyrics: next.lyrics, source: next.source,
                                     streaming: streaming, folderPath: next.track.path)
            }
            updateTrackSampleRate(trackID: id, sampleRate: backend.sourceRate)
            recordHistory(queue[index])
            playlists.recordPlayed(queue[index])
            updateNowPlaying()
            prefetchUpcoming()
            scheduleGaplessNext()
        }
    }

    /// The queue position of the track `id` that is playing (or being loaded): with the same song
    /// in the queue twice, the copy at the current position rather than the first one.
    func queueIndexOfPlaying(_ id: String) -> Int? {
        QueueIndex.ofPlaying(id: id, in: queue.map(\.id), current: currentIndex)
    }

    private func cleanupTemp() {
        if let active = activeResource {
            // Keep the downloaded source file for fast replay (History / back),
            // instead of releasing it right away. Decoder temp files are transient.
            retainRecentlyPlayed(trackID: active.trackID, sourceID: active.sourceID, url: active.sourceURL)
            if let decoded = active.decodedTempURL {
                try? FileManager.default.removeItem(at: decoded)
            }
        }
        activeResource = nil
    }

    /// Adds a just-played file to the recently-played cache, evicting the oldest
    /// (and deleting its temp) once the cap is exceeded.
    private func retainRecentlyPlayed(trackID: String, sourceID: String, url: URL) {
        recentlyPlayedOrder.removeAll { $0 == trackID }
        recentlyPlayed[trackID] = (sourceID, url)
        recentlyPlayedOrder.append(trackID)
        while recentlyPlayedOrder.count > recentlyPlayedCap {
            let evicted = recentlyPlayedOrder.removeFirst()
            if let resource = recentlyPlayed.removeValue(forKey: evicted) {
                registry.source(for: resource.sourceID)?.releaseTemporaryURL(resource.url)
            }
        }
    }

    /// Removes and returns a cached recently-played file, if present (ownership
    /// transfers back to active playback).
    private func takeRecentlyPlayed(_ trackID: String) -> (sourceID: String, url: URL)? {
        recentlyPlayedOrder.removeAll { $0 == trackID }
        return recentlyPlayed.removeValue(forKey: trackID)
    }

    private func clearRecentlyPlayed() {
        for resource in recentlyPlayed.values {
            registry.source(for: resource.sourceID)?.releaseTemporaryURL(resource.url)
        }
        recentlyPlayed.removeAll()
        recentlyPlayedOrder.removeAll()
    }

}

extension AudioPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            if !flag {
                self?.errorMessage = "Playback stopped unexpectedly. \(self?.outputDiagnostics() ?? "")"
            }
            self?.advanceAfterPlaybackEnded()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            self?.errorMessage = error?.localizedDescription ?? "Playback decode error."
            self?.next()
        }
    }
}

/// One serial queue for everything that activates or reconfigures the audio session, so those
/// calls stay off the main thread (Xcode's "AVAudioSession Hang Risk") and in order.
enum AudioSessionQueue {
    static let queue = DispatchQueue(label: "com.mrnoh99.allplayer.audiosession", qos: .userInitiated)
}

extension AVAudioPlayer: PlaybackBackend {
    func detach() { delegate = nil }
}

#if os(iOS)
/// Keeps the app resident in the background — and therefore reachable by the
/// AllPlayerRemote — when it would otherwise be suspended.
///
/// Once the app is backgrounded with the screen off and nothing is actively
/// playing, iOS suspends the process within a few seconds, which tears down the
/// remote-control network listener. Playing an inaudible, looping buffer through
/// the app's already-active `.playback` audio session keeps iOS treating the app
/// as "playing audio", so it stays alive and the remote can start/stop playback
/// at any time without anyone touching the device. Real playback replaces this
/// stream (there's no need to run both), and it's torn down the moment the app
/// returns to the foreground.
final class BackgroundAudioKeepAlive {
    private var player: AVAudioPlayer?
    private var active = false
    /// Building and starting the silent player activates the audio session, which can block:
    /// all of it runs on the audio-session queue, not the main thread.
    private let queue = AudioSessionQueue.queue

    func start() {
        queue.async { [self] in
            // `active` can be stale: another app's audio (e.g. Apple Music started from the remote)
            // interrupts the silent player without telling us. Trust the player, not the flag.
            if active, player?.isPlaying == true { return }
            active = true
            // Stay mixable while idle so another app's playback neither stops us nor gets stopped by us.
            // Real playback restores the exclusive category in `stop()` / `configureAudioSession()`.
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setActive(true)
            if player == nil { player = Self.makeSilentPlayer() }
            player?.numberOfLoops = -1
            player?.volume = 1   // 데이터가 무음이라 소리는 없다. 볼륨 0 은 iOS 가 '재생 안 함'으로 보고 앱을 멈출 수 있다
            if player?.isPlaying == false { player?.play() }
            DiagnosticsLog.log("background", "keep-alive started — silent player playing=\(player?.isPlaying ?? false), session mixWithOthers=\(session.categoryOptions.contains(.mixWithOthers))")
            startHeartbeat()
        }
    }

    /// Writes a line every 20 s while the keep-alive runs. After backgrounding, a gap in these lines means iOS
    /// suspended the app anyway (so the remote can't reach it); continuous lines mean the app stayed awake.
    private var heartbeat: DispatchSourceTimer?

    private func startHeartbeat() {
        heartbeat?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // 끼어들기·시스템 정지로 무음 재생이 멈춰 있으면 바로 되살린다(멈춘 채 두면 iOS 가 앱을 곧 멈춘다)
            if self.player?.isPlaying == false {
                try? AVAudioSession.sharedInstance().setActive(true)
                if self.player?.play() != true { self.player = Self.makeSilentPlayer(); self.player?.numberOfLoops = -1; self.player?.play() }
                DiagnosticsLog.log("background", "heartbeat — 무음 재생이 멈춰 있어 다시 켬")
            } else {
                DiagnosticsLog.log("background", "heartbeat — silent player playing=true")
            }
        }
        timer.resume()
        heartbeat = timer
    }

    /// The system stopped the silent player for us (interruption); allow `start()` to run again.
    func markStopped() {
        queue.async { [self] in active = false }
    }

    func stop() {
        queue.async { [self] in
            if heartbeat != nil { DiagnosticsLog.log("background", "keep-alive stopped"); heartbeat?.cancel(); heartbeat = nil }
            let wasMixing = AVAudioSession.sharedInstance().categoryOptions.contains(.mixWithOthers)
            guard active || wasMixing else { return }
            active = false
            player?.stop()
            // Keep the (cheap) player instance around for fast restarts.
            player?.currentTime = 0
            // Back to the exclusive category real playback needs (bit-perfect output to the DAC).
            if wasMixing { try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default) }
        }
    }

    private static func makeSilentPlayer() -> AVAudioPlayer? {
        guard let data = silentWAV(seconds: 1),
              let player = try? AVAudioPlayer(data: data) else { return nil }
        player.prepareToPlay()
        return player
    }

    /// Synthesizes a short mono 16-bit PCM WAV of pure silence in memory, so no
    /// audio asset needs to ship in the bundle.
    private static func silentWAV(seconds: Double) -> Data? {
        let sampleRate = 44_100
        let channels = 1
        let bitsPerSample = 16
        let frameCount = max(1, Int(Double(sampleRate) * seconds))
        let dataSize = frameCount * channels * bitsPerSample / 8
        let byteRate = sampleRate * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8

        var d = Data()
        func appendLE32(_ v: Int) { var x = UInt32(truncatingIfNeeded: v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func appendLE16(_ v: Int) { var x = UInt16(truncatingIfNeeded: v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }

        d.append(contentsOf: Array("RIFF".utf8))
        appendLE32(36 + dataSize)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        appendLE32(16)                 // PCM fmt chunk size
        appendLE16(1)                  // audio format = PCM
        appendLE16(channels)
        appendLE32(sampleRate)
        appendLE32(byteRate)
        appendLE16(blockAlign)
        appendLE16(bitsPerSample)
        d.append(contentsOf: Array("data".utf8))
        appendLE32(dataSize)
        d.append(Data(count: dataSize)) // silence
        return d
    }
}
#endif
