import MusicKit
import SwiftUI

/// iPad 하단 탭의 홈 / 새로운 음악 / 검색 — 리모컨(AllPlayerRemote)의 Apple Music 탭과 같은 구성이다.
/// 데이터는 MusicKit 으로 받고, 항목을 탭하면 이 iPad 의 Apple Music 재생기로 바로 재생한다.
enum AppleMusicBrowseMode {
    case home, new, search
    var title: String {
        switch self {
        case .home: return "홈"
        case .new: return "새로운 음악"
        case .search: return "검색"
        }
    }
}

struct AppleMusicBrowseView: View {
    var mode: AppleMusicBrowseMode
    @EnvironmentObject private var appleMusic: AppleMusicHost
    @EnvironmentObject private var remoteServer: RemoteControlServer
    @EnvironmentObject private var player: AudioPlayer

    @State private var auth = MusicAuthorization.currentStatus
    @State private var searchText = ""
    @State private var homeSections: [BrowseSection] = []
    @State private var searchSections: [BrowseSection] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var lastLoadedAt: Date?
    @State private var searchTask: Task<Void, Never>?
    @State private var selectedPlaylist: MusicKit.Playlist?
    @State private var lastHomeError: String?
    /// MusicKit 을 쓸 수 없어 공개 차트로 대신 보여 줄 때 화면 위에 띄우는 안내
    @State private var notice: String?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    private var sections: [BrowseSection] {
        if mode == .search {
            return searchText.trimmingCharacters(in: .whitespaces).isEmpty ? homeSections : searchSections
        }
        return homeSections
    }

    var body: some View {
        NavigationStack {
            Group {
                if auth != .authorized {
                    authPrompt
                } else if loading && sections.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Apple Music 를 불러오는 중…").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorText, sections.isEmpty {
                    placeholder(icon: "exclamationmark.triangle", text: errorText)
                } else if sections.isEmpty {
                    placeholder(icon: "magnifyingglass",
                                text: mode == .search
                                    ? (searchText.isEmpty ? "검색어를 입력하세요." : "검색 결과가 없습니다.")
                                    : "표시할 항목이 없습니다.")
                } else if mode != .search || searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                    carouselView
                } else {
                    resultsList
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let notice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(.ultraThinMaterial)
                }
            }
            .navigationTitle(mode.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchableIf(mode == .search, text: $searchText)
            .sheet(item: $selectedPlaylist) { pl in
                PlaylistTracksSheet(playlist: pl, actions: actions)
            }
        }
        .task { if auth == .authorized, homeSections.isEmpty { await loadHome() } }
        .onAppear { reloadIfStale() }
        // 앱을 오래 켜 둔 채 돌아왔을 때도 오래된 내용이면 새로 불러온다
        .onChange(of: scenePhase) { _, phase in if phase == .active { reloadIfStale() } }
        .onChange(of: searchText) { _, q in scheduleSearch(q) }
    }

    /// 재생 동작(이 iPad 의 재생기에 바로 보낸다)
    private var actions: BrowseActions {
        BrowseActions(appleMusic: appleMusic, remoteServer: remoteServer, player: player)
    }

    /// 홈은 15초(최근 재생 반영), 새로운 음악·검색 둘러보기는 30분이 지나면 다시 열 때 새로 불러온다.
    private func reloadIfStale() {
        guard auth == .authorized, let t = lastLoadedAt, !loading else { return }
        let limit: TimeInterval = mode == .home ? 15 : 1800
        guard Date().timeIntervalSince(t) > limit else { return }
        Task { await loadHome() }
    }

    // MARK: - 화면

    private var carouselView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if let t = lastLoadedAt {
                    Text("마지막 갱신 \(t.formatted(date: .abbreviated, time: .shortened)) · 아래로 당겨 새로고침")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20)
                }
                ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                    BrowseCarousel(section: section, featured: index == 0)
                }
            }
            .padding(.vertical, 12)
        }
        .refreshable { await loadHome() }
    }

    private var resultsList: some View {
        List {
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.rows) { row in
                        Button { Haptics.tap(); row.play() } label: { BrowseRowView(row: row) }
                            .buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.plain)
    }

    private var authPrompt: some View {
        VStack(spacing: 14) {
            Image(systemName: "music.note.house.fill").font(.system(size: 44, weight: .thin)).foregroundStyle(.pink)
            Text("Apple Music 홈·검색을 쓰려면\nApple Music 접근을 허용하세요.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Apple Music 허용") {
                Task {
                    auth = await MusicAuthorization.request()
                    if auth == .authorized { await loadHome() }
                }
            }
            .buttonStyle(.borderedProminent)
            if auth == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                Button("설정 열기") { openURL(url) }.font(.footnote)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private func placeholder(icon: String, text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 36, weight: .thin)).foregroundStyle(.secondary)
            Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    // MARK: - 데이터 로드

    private func loadHome() async {
        loading = true; errorText = nil; lastHomeError = nil; notice = nil
        defer { loading = false; lastLoadedAt = Date() }
        var failure: String?
        do {
            homeSections = mode == .home ? await loadForYou() : try await loadCharts()
            failure = lastHomeError
        } catch {
            failure = String(describing: error)
        }
        guard homeSections.isEmpty else { return }
        // MusicKit 으로 아무것도 못 받았다: 개발자 토큰 오류 등. 공개 인기 차트로 대신 보여 주고 이유를 알려 준다.
        let fallback = await ITunesBrowse.charts()
        if !fallback.isEmpty {
            homeSections = fallback.map { sec in
                BrowseSection(title: sec.title, rows: sec.items.map(iTunesRow))
            }
            notice = "MusicKit 을 사용할 수 없어 공개 인기 차트를 보여 줍니다. " + Self.friendlyReason(failure)
            return
        }
        if mode == .home && failure == nil {
            errorText = "표시할 맞춤 추천이 없습니다. Apple Music 구독과 재생 기록이 있어야 나타납니다. 둘러보기는 '새로운 음악' 탭에서 볼 수 있습니다."
        } else {
            errorText = "Apple Music 를 불러오지 못했습니다. " + Self.friendlyReason(failure)
        }
    }

    /// 오류 문자열을 사용자가 취할 조치가 보이는 문구로 바꾼다.
    private static func friendlyReason(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "(구독·네트워크를 확인하세요)" }
        if raw.contains("developerTokenRequestFailed") {
            return "(개발자 토큰을 받지 못했습니다: 앱 ID 에 MusicKit 서비스가 켜져 있는지, 이 빌드의 번들 ID·서명이 맞는지 확인하세요)"
        }
        if raw.contains("permissionDenied") || raw.contains("notAuthorized") {
            return "(음악 접근 권한을 허용해 주세요)"
        }
        return "(" + String(raw.prefix(120)) + ")"
    }

    private func loadForYou() async -> [BrowseSection] {
        var result: [BrowseSection] = await loadGenreCharts(playlists: true)
        do {
            let recent = try await loadRecentlyPlayed()
            if !recent.isEmpty { result.append(BrowseSection(title: "최근 재생", rows: recent)) }
        } catch {
            lastHomeError = String(describing: error)
        }
        var req = MusicPersonalRecommendationsRequest()
        req.limit = 12
        do {
            let resp = try await req.response()
            for rec in resp.recommendations {
                var rows: [BrowseRow] = []
                rows += rec.playlists.map(playlistRow)
                rows += rec.albums.map(albumRow)
                if !rows.isEmpty { result.append(BrowseSection(title: rec.title ?? "추천", rows: rows)) }
            }
        } catch {
            lastHomeError = String(describing: error)
        }
        return result
    }

    private func loadRecentlyPlayed() async throws -> [BrowseRow] {
        let resp = try await MusicRecentlyPlayedContainerRequest().response()
        let entries: [(row: BrowseRow, played: Date?)] = resp.items.compactMap { item in
            switch item {
            case .album(let a): return (albumRow(a), a.lastPlayedDate)
            case .playlist(let p): return (playlistRow(p), p.lastPlayedDate)
            default: return nil
            }
        }
        if entries.allSatisfy({ $0.played != nil }) {
            return entries.sorted { ($0.played ?? .distantPast) > ($1.played ?? .distantPast) }.map { $0.row }
        }
        return entries.map { $0.row }
    }

    private func loadGenreCharts(playlists: Bool) async -> [BrowseSection] {
        let genres: [Genre]
        do {
            genres = Array(try await MusicCatalogResourceRequest<Genre>().response().items)
        } catch {
            lastHomeError = String(describing: error)
            return []
        }
        let wanted: [(keys: [String], album: String, playlist: String)] = [
            (["재즈", "jazz"], "재즈 인기 앨범", "재즈 인기 플레이리스트"),
            (["클래식", "classical"], "클래식 인기 앨범", "클래식 인기 플레이리스트"),
        ]
        var out: [BrowseSection] = []
        for w in wanted {
            let match = genres.first { w.keys.contains($0.name.lowercased()) }
                ?? genres.first { g in w.keys.contains { g.name.lowercased().contains($0) } }
            guard let genre = match else { continue }
            var req = MusicCatalogChartsRequest(genre: genre, kinds: [.mostPlayed],
                                                types: playlists ? [MusicKit.Playlist.self] : [Album.self])
            req.limit = 16
            guard let resp = try? await req.response() else { continue }
            if playlists {
                if let chart = resp.playlistCharts.first, !chart.items.isEmpty {
                    out.append(BrowseSection(title: w.playlist, rows: chart.items.map(playlistRow)))
                }
            } else if let chart = resp.albumCharts.first, !chart.items.isEmpty {
                out.append(BrowseSection(title: w.album, rows: chart.items.map(albumRow)))
            }
        }
        return out
    }

    private func loadCharts() async throws -> [BrowseSection] {
        let genreSections = await loadGenreCharts(playlists: false)
        var req = MusicCatalogChartsRequest(kinds: [.mostPlayed, .dailyGlobalTop, .cityTop],
                                            types: [Album.self, MusicKit.Playlist.self, Song.self])
        req.limit = 16
        let resp = try await req.response()
        var result: [BrowseSection] = []
        for chart in resp.albumCharts { result.append(BrowseSection(title: chart.title, rows: chart.items.map(albumRow))) }
        for chart in resp.playlistCharts { result.append(BrowseSection(title: chart.title, rows: chart.items.map(playlistRow))) }
        for chart in resp.songCharts { result.append(BrowseSection(title: chart.title, rows: chart.items.map(songRow))) }
        return genreSections + result
    }

    private func scheduleSearch(_ query: String) {
        searchTask?.cancel()
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { searchSections = []; return }
        guard auth == .authorized else { return }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return }
            await runSearch(term)
        }
    }

    private func runSearch(_ term: String) async {
        do {
            var req = MusicCatalogSearchRequest(term: term, types: [Song.self, Album.self, MusicKit.Playlist.self])
            req.limit = 20
            let resp = try await req.response()
            var result: [BrowseSection] = []
            if !resp.albums.isEmpty { result.append(BrowseSection(title: "앨범", rows: resp.albums.map(albumRow))) }
            if !resp.songs.isEmpty { result.append(BrowseSection(title: "노래", rows: resp.songs.map(songRow))) }
            if !resp.playlists.isEmpty { result.append(BrowseSection(title: "플레이리스트", rows: resp.playlists.map(playlistRow))) }
            if !Task.isCancelled { searchSections = result }
        } catch {
            if Task.isCancelled { return }
            // MusicKit 검색이 안 되면 iTunes 공개 검색으로 대신한다
            let fallback = await ITunesBrowse.search(term)
            if Task.isCancelled { return }
            searchSections = fallback.map { sec in BrowseSection(title: sec.title, rows: sec.items.map(iTunesRow)) }
            if !fallback.isEmpty { notice = "MusicKit 검색을 사용할 수 없어 공개 검색 결과를 보여 줍니다." }
        }
    }

    // MARK: - iTunes 공개 API 결과 행

    private func iTunesRow(_ item: ITunesBrowse.Item) -> BrowseRow {
        let actions = actions
        return BrowseRow(id: (item.isSong ? "its-" : "ita-") + item.id, title: item.title, subtitle: item.artist,
                         artworkURL: item.artworkURL) {
            if item.isSong {
                let entry = QueueEntry(id: "store:\(item.id)", title: item.title, artist: item.artist, storeID: item.id)
                if actions.hasPlayingQueue { actions.playEntriesNow([entry]) } else { actions.playEntries([entry]) }
                return
            }
            Task {
                let entries = await ITunesBrowse.albumTracks(collectionID: item.id)
                await MainActor.run {
                    guard !entries.isEmpty else { return }
                    if actions.hasPlayingQueue { actions.playEntriesNow(entries) } else { actions.playEntries(entries) }
                }
            }
        }
    }

    // MARK: - 행 생성 / 재생

    private func albumRow(_ a: Album) -> BrowseRow {
        BrowseRow(id: "al-\(a.id.rawValue)", title: a.title, subtitle: a.artistName,
                  artworkURL: a.artwork?.url(width: 300, height: 300), artwork: a.artwork) { playAlbum(a) }
    }

    private func songRow(_ s: Song) -> BrowseRow {
        BrowseRow(id: "so-\(s.id.rawValue)", title: s.title, subtitle: s.artistName,
                  artworkURL: s.artwork?.url(width: 300, height: 300), artwork: s.artwork) { playSong(s) }
    }

    private func playlistRow(_ p: MusicKit.Playlist) -> BrowseRow {
        BrowseRow(id: "pl-\(p.id.rawValue)", title: p.name, subtitle: p.curatorName ?? "플레이리스트",
                  artworkURL: p.artwork?.url(width: 300, height: 300), artwork: p.artwork) {
            selectedPlaylist = p
        }
    }

    /// 앨범: 재생 중인 곡이 있으면 앨범의 곡들을 대기열 맨 앞에 넣고(듣던 곡은 그 뒤로 밀림), 없으면 앨범을 통째로 재생한다.
    private func playAlbum(_ a: Album) {
        let actions = actions
        guard actions.hasPlayingQueue else { playAlbumReplacingQueue(a); return }
        Task {
            guard let detailed = try? await a.with([.tracks]) else {
                await MainActor.run { playAlbumReplacingQueue(a) }
                return
            }
            let entries = (detailed.tracks ?? []).compactMap { t -> QueueEntry? in
                guard case .song(let s) = t, let cid = browseCatalogID(of: s) else { return nil }
                return QueueEntry(id: "store:\(cid)", title: s.title, artist: s.artistName, storeID: cid)
            }
            await MainActor.run {
                if entries.isEmpty { playAlbumReplacingQueue(a) } else { actions.playEntriesNow(entries) }
            }
        }
    }

    private func playAlbumReplacingQueue(_ a: Album) {
        let actions = actions
        if let cid = browseCatalogID(of: a) {
            actions.playLibrary(PlayLibraryRequest(category: .albums, collectionID: "store:\(cid)"))
            return
        }
        Task {
            guard let detailed = try? await a.with([.tracks]) else { return }
            let entries = (detailed.tracks ?? []).compactMap { t -> QueueEntry? in
                guard case .song(let s) = t, let cid = browseCatalogID(of: s) else { return nil }
                return QueueEntry(id: "store:\(cid)", title: s.title, artist: s.artistName)
            }
            await MainActor.run { if !entries.isEmpty { actions.playEntries(entries) } }
        }
    }

    private func playSong(_ s: Song) {
        let actions = actions
        if actions.hasPlayingQueue {
            actions.playEntriesNow([QueueEntry(id: "store:\(s.id.rawValue)", title: s.title,
                                               artist: s.artistName, storeID: s.id.rawValue)])
            return
        }
        Task {
            let albumID = (try? await s.with([.albums]))?.albums?.first?.id.rawValue
            await MainActor.run {
                guard let albumID else { return }
                actions.playLibrary(PlayLibraryRequest(category: .albums, collectionID: "store:\(albumID)",
                                                       itemID: "store:\(s.id.rawValue)"))
            }
        }
    }
}

// MARK: - 재생 동작

/// 이 iPad 의 재생기로 바로 보내는 동작(리모컨은 같은 일을 네트워크 명령으로 보낸다).
@MainActor
struct BrowseActions {
    let appleMusic: AppleMusicHost
    let remoteServer: RemoteControlServer
    let player: AudioPlayer

    /// 듣던 곡(Apple Music 이든 파일이든)이나 이어서 재생 예정 곡이 있는가 — 있으면 지우지 않고 앞에 끼워 넣는다
    var hasPlayingQueue: Bool {
        player.currentTrack != nil || appleMusic.appleMusicActive || !remoteServer.chain.isEmpty
    }

    func playLibrary(_ request: PlayLibraryRequest) {
        appleMusic.playLocal(request)
    }

    func playEntries(_ entries: [QueueEntry]) {
        guard !entries.isEmpty else { return }
        playLibrary(PlayLibraryRequest(category: .songLibrary, queue: entries))
    }

    func playEntriesNow(_ entries: [QueueEntry]) {
        guard !entries.isEmpty else { return }
        remoteServer.chainPlayNow(entries.map {
            RemoteChainItem(id: "", music: RemoteChainMusic(id: $0.id, title: $0.title, artist: $0.artist, storeID: $0.storeID))
        })
    }
}

// MARK: - 보관함 항목의 카탈로그 ID

/// MusicKit 보관함 항목의 id("i." / "l." / "p.")는 카탈로그 ID 가 아니라 playParameters 의 catalogId 를 꺼내 쓴다.
private func isLibraryMusicID(_ id: String) -> Bool {
    id.hasPrefix("i.") || id.hasPrefix("l.") || id.hasPrefix("p.")
}

private func browseCatalogID<T: PlayableMusicItem>(of item: T) -> String? {
    if let params = item.playParameters,
       let data = try? JSONEncoder().encode(params),
       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
        if let c = obj["catalogId"] as? String, !c.isEmpty { return c }
        if (obj["isLibrary"] as? Bool) == true { return nil }
    }
    let raw = item.id.rawValue
    return isLibraryMusicID(raw) ? nil : raw
}

// MARK: - 모델 / 행 뷰

private struct BrowseSection: Identifiable {
    let id = UUID()
    let title: String
    let rows: [BrowseRow]
}

private struct BrowseRow: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let artworkURL: URL?
    var artwork: Artwork? = nil
    let play: () -> Void
}

/// 섹션 제목 + 가로로 넘기는 앨범아트 카드 줄. 첫 섹션은 큰 카드.
private struct BrowseCarousel: View {
    let section: BrowseSection
    let featured: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(section.title)
                .font(.title3.weight(.bold))
                .padding(.horizontal, 20)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(section.rows) { row in
                        Button { Haptics.tap(); row.play() } label: { BrowseCard(row: row, size: featured ? 260 : 170) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }
}

private struct BrowseCard: View {
    let row: BrowseRow
    let size: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            BrowseArtwork(url: row.artworkURL, artwork: row.artwork, size: size, iconSize: 28)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
            Text(row.title).font(.footnote.weight(.semibold)).lineLimit(1)
            if !row.subtitle.isEmpty {
                Text(row.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(width: size, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct BrowseArtwork: View {
    let url: URL?
    let artwork: Artwork?
    let size: CGFloat
    let iconSize: CGFloat

    private var webURL: URL? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme.hasPrefix("http") else { return nil }
        return url
    }

    var body: some View {
        if let webURL {
            AsyncImage(url: webURL) { phase in
                if let img = phase.image { img.resizable().scaledToFill() } else { placeholder }
            }
        } else if let artwork {
            ArtworkImage(artwork, width: size)
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        Color.secondary.opacity(0.15)
            .overlay(Image(systemName: "music.note").font(.system(size: iconSize, weight: .thin)).foregroundStyle(.secondary))
    }
}

private struct BrowseRowView: View {
    let row: BrowseRow

    var body: some View {
        HStack(spacing: 12) {
            BrowseArtwork(url: row.artworkURL, artwork: row.artwork, size: 48, iconSize: 16)
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(.callout).lineLimit(1)
                if !row.subtitle.isEmpty {
                    Text(row.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "play.circle").font(.system(size: 18)).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}

/// 플레이리스트 수록곡을 펼쳐 보여주고, 한 곡을 고르면 그 곡부터 재생한다.
private struct PlaylistTracksSheet: View {
    let playlist: MusicKit.Playlist
    let actions: BrowseActions

    @Environment(\.dismiss) private var dismiss
    @State private var tracks: [MusicKit.Track] = []
    @State private var loading = true

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if tracks.isEmpty {
                    Text("수록곡을 찾지 못했습니다.").font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(Array(tracks.enumerated()), id: \.offset) { _, track in
                            Button { play(track) } label: { row(track) }
                                .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle(playlist.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("닫기") { dismiss() } }
            }
        }
        .task {
            if let detailed = try? await playlist.with([.tracks]) { tracks = Array(detailed.tracks ?? []) }
            loading = false
        }
    }

    private func row(_ track: MusicKit.Track) -> some View {
        HStack(spacing: 12) {
            AsyncImage(url: track.artwork?.url(width: 100, height: 100)) { phase in
                if let img = phase.image { img.resizable().scaledToFill() }
                else { Color.secondary.opacity(0.15) }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.callout).lineLimit(1)
                Text(track.artistName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private func play(_ track: MusicKit.Track) {
        guard case .song(let song) = track else { return }
        let start = tracks.firstIndex { t in
            if case .song(let s) = t { return s.id == song.id }
            return false
        } ?? 0
        let entries = tracks[start...].compactMap { t -> QueueEntry? in
            guard case .song(let s) = t, let cid = browseCatalogID(of: s) else { return nil }
            return QueueEntry(id: "store:\(cid)", title: s.title, artist: s.artistName)
        }
        guard !entries.isEmpty else { return }
        let list = Array(entries.prefix(300))
        if actions.hasPlayingQueue { actions.playEntriesNow(list) } else { actions.playEntries(list) }
        dismiss()
    }
}

extension View {
    /// active 일 때만 검색 바를 붙인다.
    @ViewBuilder func searchableIf(_ active: Bool, text: Binding<String>) -> some View {
        if active {
            self.searchable(text: text, placement: .navigationBarDrawer(displayMode: .always),
                            prompt: "Apple Music 검색")
        } else {
            self
        }
    }
}


// MARK: - MusicKit 대체: iTunes 공개 API (개발자 토큰 없이 동작)

/// MusicKit 개발자 토큰을 받지 못할 때(앱 ID 설정·서명 문제 등) 인기 차트와 검색을 대신 보여 주기 위한 읽기 전용 조회.
/// 맞춤 추천·재생 기록은 대신할 수 없다.
private enum ITunesBrowse {
    struct Item {
        let id: String
        let title: String
        let artist: String
        let artworkURL: URL?
        let isSong: Bool
    }

    private static var region: String { (Locale.current.region?.identifier ?? "US").lowercased() }

    private static func json(_ url: URL?) async -> [String: Any]? {
        guard let url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func art(_ s: String?) -> URL? {
        guard let s else { return nil }
        return URL(string: s.replacingOccurrences(of: "100x100", with: "300x300"))
    }

    /// 인기 앨범·노래 차트(Apple RSS)
    static func charts() async -> [(title: String, items: [Item])] {
        var out: [(title: String, items: [Item])] = []
        for (kind, title, isSong) in [("albums", "인기 앨범", false), ("songs", "인기 노래", true)] {
            let url = URL(string: "https://rss.marketingtools.apple.com/api/v2/\(region)/music/most-played/25/\(kind).json")
            guard let root = await json(url), let feed = root["feed"] as? [String: Any],
                  let results = feed["results"] as? [[String: Any]] else { continue }
            let items: [Item] = results.compactMap { r in
                guard let id = r["id"] as? String, let name = r["name"] as? String else { return nil }
                return Item(id: id, title: name, artist: r["artistName"] as? String ?? "",
                            artworkURL: art(r["artworkUrl100"] as? String), isSong: isSong)
            }
            if !items.isEmpty { out.append((title, items)) }
        }
        return out
    }

    /// 앨범·노래 검색
    static func search(_ term: String) async -> [(title: String, items: [Item])] {
        guard let q = term.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return [] }
        var out: [(title: String, items: [Item])] = []
        for (entity, title, isSong) in [("album", "앨범", false), ("song", "노래", true)] {
            let url = URL(string: "https://itunes.apple.com/search?term=\(q)&entity=\(entity)&limit=20&country=\(region)")
            guard let root = await json(url), let results = root["results"] as? [[String: Any]] else { continue }
            let items: [Item] = results.compactMap { r in
                let id = isSong ? (r["trackId"] as? Int) : (r["collectionId"] as? Int)
                let name = isSong ? (r["trackName"] as? String) : (r["collectionName"] as? String)
                guard let id, let name else { return nil }
                return Item(id: String(id), title: name, artist: r["artistName"] as? String ?? "",
                            artworkURL: art(r["artworkUrl100"] as? String), isSong: isSong)
            }
            if !items.isEmpty { out.append((title, items)) }
        }
        return out
    }

    /// 앨범의 수록곡(스토어 ID 기준 재생 항목)
    static func albumTracks(collectionID: String) async -> [QueueEntry] {
        let url = URL(string: "https://itunes.apple.com/lookup?id=\(collectionID)&entity=song&country=\(region)")
        guard let root = await json(url), let results = root["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { r in
            guard r["wrapperType"] as? String == "track", let id = r["trackId"] as? Int,
                  let name = r["trackName"] as? String else { return nil }
            return QueueEntry(id: "store:\(id)", title: name, artist: r["artistName"] as? String, storeID: String(id))
        }
    }
}
