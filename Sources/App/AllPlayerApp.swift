import Combine
import SwiftUI

@main
struct AllPlayerApp: App {
    // @StateObject 로 두면 App 이 모든 @Published 변경(재생 시간 등)마다 다시 그려진다.
    // 객체는 한 번만 만들면 되므로 관찰하지 않는 보관함에 둔다(화면 쪽은 environmentObject 로 따로 관찰).
    private let services: Services
    private var registry: SourceRegistry { services.registry }
    private var playlists: PlaylistManager { services.playlists }
    private var artwork: ArtworkStore { services.artwork }
    private var player: AudioPlayer { services.player }
    private var remoteServer: RemoteControlServer { services.remoteServer }
    private var appleMusic: AppleMusicHost { services.appleMusic }
    @Environment(\.scenePhase) private var scenePhase
    @State private var uiVisible = true
    @State private var backgroundedAt: Date?

    init() {
        let registry = SourceRegistry()
        let playlists = PlaylistManager()
        let artwork = ArtworkStore()
        let player = AudioPlayer(registry: registry, playlists: playlists, artwork: artwork)
        services = Services(
            registry: registry, playlists: playlists, artwork: artwork, player: player,
            remoteServer: RemoteControlServer(player: player, registry: registry,
                                              playlists: playlists, artwork: artwork),
            appleMusic: AppleMusicHost())
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if uiVisible {
                    RootTabView()
                        .environmentObject(registry)
                        .environmentObject(player)
                        .environmentObject(playlists)
                        .environmentObject(artwork)
                        .environmentObject(remoteServer)
                        .environmentObject(appleMusic)
                } else {
                    // 백그라운드: 화면을 비워 SwiftUI 갱신(CPU)을 0으로 만든다. 재생·연결은 그대로.
                    Color.black.ignoresSafeArea()
                }
            }
                .onAppear {
                    // 화면이 다시 나타날 때마다 실행되지 않도록 한 번만 시작한다
                    guard !services.started else { return }
                    services.started = true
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
                    remoteServer.musicPrepare = { [weak appleMusic] songs in appleMusic?.prepareChainedMusic(songs) }
                    appleMusic.prewarmNextFile = { [weak remoteServer] in remoteServer?.prewarmChainHead() }
                    appleMusic.chainPending = { [weak remoteServer] in remoteServer?.hasChainRuns ?? false }
                    remoteServer.playMusicRun = { [weak appleMusic] songs in appleMusic?.playChainedMusic(songs) }
                    remoteServer.activeEngineIsMusic = { [weak appleMusic] in appleMusic?.appleMusicActive ?? false }
                    remoteServer.musicHasCurrent = { [weak appleMusic] in appleMusic?.chainHasCurrent() ?? false }
                    remoteServer.musicStash = { [weak appleMusic] in appleMusic?.chainStash() ?? (nil, []) }
                    remoteServer.musicPlayNowKeepQueue = { [weak appleMusic] songs in appleMusic?.playChainedMusic(songs, keepQueue: true) }
                    remoteServer.musicEnqueue = { [weak appleMusic] songs, next in appleMusic?.chainEnqueue(songs, next: next) }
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
                        uiVisible = false
                    case .active:
                        uiVisible = true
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

/// 앱 전체가 공유하는 객체 보관함. ObservableObject 가 아니므로 App 이 변경을 구독하지 않는다.
private final class Services {
    let registry: SourceRegistry
    let playlists: PlaylistManager
    let artwork: ArtworkStore
    let player: AudioPlayer
    let remoteServer: RemoteControlServer
    let appleMusic: AppleMusicHost
    var started = false
    init(registry: SourceRegistry, playlists: PlaylistManager, artwork: ArtworkStore,
         player: AudioPlayer, remoteServer: RemoteControlServer, appleMusic: AppleMusicHost) {
        self.registry = registry; self.playlists = playlists; self.artwork = artwork
        self.player = player; self.remoteServer = remoteServer; self.appleMusic = appleMusic
    }
}
