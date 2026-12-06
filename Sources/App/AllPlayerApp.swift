import Combine
import SwiftUI

@main
struct AllPlayerApp: App {
    @StateObject private var registry: SourceRegistry
    @StateObject private var playlists: PlaylistManager
    @StateObject private var artwork: ArtworkStore
    @StateObject private var player: AudioPlayer
    @StateObject private var remoteServer: RemoteControlServer
    @StateObject private var appleMusic = AppleMusicHost()
    @Environment(\.scenePhase) private var scenePhase
    @State private var backgroundedAt: Date?

    init() {
        let registry = SourceRegistry()
        let playlists = PlaylistManager()
        let artwork = ArtworkStore()
        let player = AudioPlayer(registry: registry, playlists: playlists, artwork: artwork)
        _registry = StateObject(wrappedValue: registry)
        _playlists = StateObject(wrappedValue: playlists)
        _artwork = StateObject(wrappedValue: artwork)
        _player = StateObject(wrappedValue: player)
        _remoteServer = StateObject(wrappedValue: RemoteControlServer(
            player: player,
            registry: registry,
            playlists: playlists,
            artwork: artwork
        ))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(registry)
                .environmentObject(player)
                .environmentObject(playlists)
                .environmentObject(artwork)
                .environmentObject(remoteServer)
                .environmentObject(appleMusic)
                .onAppear {
                    registry.loadPersisted()
                    playlists.load()
                    remoteServer.start()
                    // 한 번에 한 엔진: 파일 재생 ↔ Apple Music
                    appleMusic.fileEngineIsActive = { [weak player] in (player?.isPlaying ?? false) || (player?.isLoading ?? false) }
                    appleMusic.appleMusicWillStart = { [weak player] in player?.pausePlayback() }
                    // 한 엔진의 재생이 끝나면 리모컨이 예약해 둔 다른 엔진으로 이어 간다
        player.chainPendingProvider = { [weak remoteServer] in remoteServer?.hasChainRuns ?? false }
        player.onQueueFinished = { [weak remoteServer] in remoteServer?.chainEngineFinished() }
                    appleMusic.onAppleMusicQueueFinished = { [weak remoteServer] in remoteServer?.chainEngineFinished() }
                    appleMusic.chainPending = { [weak remoteServer] in remoteServer?.hasChainRuns ?? false }
                    remoteServer.playMusicRun = { [weak appleMusic] songs in appleMusic?.playChainedMusic(songs) }
                    appleMusic.healExtra = { [weak remoteServer] in remoteServer?.refreshListenerAfterBackground(force: false) }
                    appleMusic.start()
                }
                .onReceive(player.$isPlaying.removeDuplicates()) { playing in
                    if playing { appleMusic.fileEngineDidStart() }
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .background:
                        backgroundedAt = Date()
                        appleMusic.setBackground(true)
                    case .active:
                        appleMusic.setBackground(false)
                        let away = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
                        appleMusic.onBecomeActive(awayFor: away)
                        remoteServer.refreshListenerAfterBackground(force: away > 3)
                        backgroundedAt = nil
                    default:
                        break
                    }
                }
        }
    }
}
