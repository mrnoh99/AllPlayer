import SwiftUI

/// Full-screen player. On a wide screen (iPad / Mac Catalyst) it splits into the
/// Apple Music landscape layout: artwork + transport on the left, the Up Next
/// queue on the right. On iPhone it stays a single column and the queue is
/// reached from the toolbar. A route button lets the user pick where audio plays.
struct PlayerView: View {
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var artwork: ArtworkStore
    @EnvironmentObject private var appleMusic: AppleMusicHost
    @EnvironmentObject private var playlists: PlaylistManager
    @Environment(\.dismiss) private var dismiss
    var onShowQueue: (() -> Void)? = nil
    /// 시트가 아니라 화면 안에 겹쳐 보일 때(iPad/Mac) 닫는 동작. 없으면 시트를 닫는다.
    var onClose: (() -> Void)? = nil
    /// "앨범" 버튼: 지금 곡이 든 폴더를 보관함에서 연다(파일 재생일 때)
    var onLocate: ((Track) -> Void)? = nil
    @EnvironmentObject private var remoteServer: RemoteControlServer
    private func close() { if let onClose { onClose() } else { dismiss() } }

    @State private var isLoading = false
    @State private var draggingUpcoming: Int?
    @State private var title = "Not Playing"
    @State private var artist: String?
    @State private var album: String?
    @State private var year: String?
    @State private var genre: String?
    @State private var sampleRate: Double?
    @State private var isPlaying = false
    @State private var currentTime: TimeInterval = 0
    @State private var duration: TimeInterval = 0
    @State private var canGoPrevious = false
    @State private var canGoNext = false
    @State private var isShuffled = false
    @State private var repeatMode: RepeatMode = .off

    /// Local scrub position while the user is dragging the slider.
    @State private var scrubTime: Double = 0
    @State private var isScrubbing = false
    @State private var trackToAdd: Track?
    /// True when there's room for the two-pane (artwork + Up Next) layout. Based
    /// on actual width, since an iPad sheet reports a compact size class.
    @State private var isWide = false
    /// Whether the Apple Music Catalog details panel is expanded.
    @State private var detailsExpanded = false
    @State private var lyricsExpanded = true
    /// 하단 "가사" 버튼이 가사 영역으로 스크롤하는 데 쓴다
    @State private var scrollToLyrics = 0

    /// Apple Music 이 재생 중이면 그 곡을 보여주고 조작한다.
    private var amNow: NowPlayingMessage? {
        // 파일이 재생 중이면 Apple Music 상태가 남아 있어도 파일 쪽을 보인다
        if player.isPlaying || player.isLoading { return nil }
        return appleMusic.appleMusicActive ? appleMusic.nowPlaying : nil
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                if onClose == nil {   // 시트일 때만 끌어내리는 손잡이를 보인다
                    Capsule()
                        .fill(Color.secondary.opacity(0.4))
                        .frame(width: 40, height: 5)
                        .padding(.top, 8)
                }

                if isWide, amNow == nil {
                    HStack(alignment: .top, spacing: 28) {
                        // 화면을 3등분: 왼쪽 사이드바 · 가운데 재생 상세 · 오른쪽 재생 목록
                        nowPlayingColumn
                            .frame(maxWidth: .infinity)
                        queueColumn
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(18)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 24)
                } else {
                    nowPlayingColumn
                        .padding()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { isWide = geo.size.width > 680 }
            .onChange(of: geo.size.width) { _, width in isWide = width > 680 }
        }
        .background { ambientBackground }
        // An always-present close control: Mac Catalyst sheets don't swipe to
        // dismiss and show no drag indicator, so without this the full player
        // can't be closed. Esc / ⌘W also dismiss it.
        .overlay(alignment: .topTrailing) {
            Button { close() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
        }
        .presentationDragIndicator(.hidden)
        .toolbar {
            if !isWide, let onShowQueue, !player.queue.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        close()
                        onShowQueue()
                    } label: {
                        Label("Queue", systemImage: "list.bullet")
                    }
                }
            }
        }
        .sheet(item: $trackToAdd) { track in
            AddToPlaylistView(track: track)
        }
        .onAppear { refreshFromPlayer() }
        .onReceive(player.objectWillChange) { _ in
            Task { @MainActor in refreshFromPlayer() }
        }
        .onReceive(appleMusic.objectWillChange) { _ in
            Task { @MainActor in refreshFromPlayer() }
        }
    }

    // MARK: - Ambient background

    private var ambientImage: UIImage? {
        if let np = amNow, let data = np.artworkJPEG { return UIImage(data: data) }
        if amNow == nil, let track = player.currentTrack { return artwork.image(for: track) }
        return nil
    }

    /// 앨범 커버를 크게 흐려 깔아 화면에 색감을 준다(커버가 없으면 기본 배경).
    private var ambientBackground: some View {
        ZStack {
            Color(.systemBackground)
            if let image = ambientImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 80)
                    .opacity(0.4)
                    .scaleEffect(1.3)
            }
        }
        .ignoresSafeArea()
        .clipped()
    }

    // MARK: - Now Playing (left)

    private var nowPlayingColumn: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(spacing: 18) {
                artworkView
                infoRow
                formatBadge
                scrubber
                transportControls
                bottomRow(proxy)
                outputRow
                    .padding(10)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                catalogSummary
                lyricsPanel.id("lyrics")
                catalogDetails
                appleMusicExtras
            }
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
            .padding(.top, 4)
            .padding(.bottom, 12)
        }
        }
    }

    // MARK: - 하단 줄: 가사 · 앨범 · 연결 상태 · 대기열 (리모컨의 재생 화면과 같은 구성)

    private var hasLyrics: Bool {
        amNow == nil && !(player.currentCatalogInfo?.lyrics?.isEmpty ?? true)
    }

    private func bottomRow(_ proxy: ScrollViewProxy) -> some View {
        HStack {
            Spacer()
            bottomButton("quote.bubble", "가사", enabled: hasLyrics) {
                lyricsExpanded = true
                withAnimation { proxy.scrollTo("lyrics", anchor: .top) }
            }
            Spacer()
            bottomButton("square.stack", "앨범", enabled: amNow == nil && player.currentTrack != nil && onLocate != nil) {
                if let track = player.currentTrack {
                    close()
                    onLocate?(track)
                }
            }
            Spacer()
            connectionMenu
            Spacer()
            bottomButton("list.bullet", "대기열", enabled: onShowQueue != nil) {
                close()
                onShowQueue?()
            }
            Spacer()
        }
        .padding(.top, 2)
    }

    private func bottomButton(_ icon: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 20))
                Text(label).font(.system(size: 9, weight: .semibold))
            }
            .frame(minWidth: 44, minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.4))
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    /// 연결 상태: 출력 사양과 리모컨(아이폰) 연결을 한눈에 본다.
    private var connectionMenu: some View {
        let remotes = remoteServer.connectedRemoteCount
        let amLinked = appleMusic.multipeer.isConnected
        let linked = remotes > 0 || amLinked
        return Menu {
            if let rate = player.outputSampleRate {
                Text("출력: \(AudioFormatReader.formatSampleRate(rate))")
            }
            if let route = player.outputRoute {
                Text("경로: \(route.name)")
            }
            Divider()
            Text(remoteServer.isListening ? "리모컨 대기 중(파일)" : "리모컨 대기 안 함(파일)")
            Text("연결된 리모컨(파일): \(remotes)대")
            Text(amLinked
                 ? "Apple Music 리모컨 연결됨" + (appleMusic.multipeer.transportName.isEmpty ? "" : " · \(appleMusic.multipeer.transportName)")
                 : "Apple Music 리모컨: \(appleMusic.multipeer.statusDetail)")
        } label: {
            VStack(spacing: 2) {
                Image(systemName: linked ? "hifispeaker.2.fill" : "hifispeaker").font(.system(size: 20))
                Text(player.outputSampleRate.map { AudioFormatReader.formatSampleRate($0) } ?? (linked ? "연결" : "미연결"))
                    .font(.system(size: 9, weight: .semibold))
            }
            .frame(minWidth: 44, minHeight: 40)
            .foregroundStyle(linked ? Color.accentColor : Color.secondary)
        }
        .accessibilityLabel("연결 상태")
    }

    // MARK: - Apple Music Catalog details

    /// The core catalog fields, shown directly on the detail screen.
    @ViewBuilder
    private var catalogSummary: some View {
        if amNow == nil, let info = player.currentCatalogInfo, info.hasDisplayableDetails {
            VStack(alignment: .leading, spacing: 6) {
                detailRow("Album", info.albumTitle)
                detailRow("Artist", info.artistName)
                detailRow("Genre", info.genres.isEmpty ? nil : info.genres.joined(separator: ", "))
                detailRow("Released", releasedText(info))
                detailRow("Tracks", info.trackCount.map { String($0) })
                detailRow("Label", info.recordLabel)

                Label("via \(info.source)",
                      systemImage: info.source == "file tags" ? "doc.text" : "music.note")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 4)
        }
    }

    /// The track's lyrics. Time-synced lyrics follow playback (tap a line to play from
    /// there); plain lyrics are shown as text.
    @ViewBuilder
    private var lyricsPanel: some View {
        if amNow == nil, let info = player.currentCatalogInfo, let plain = info.lyrics, !plain.isEmpty {
            DisclosureGroup(isExpanded: $lyricsExpanded) {
                Group {
                    if let lines = info.syncedLyrics, !lines.isEmpty {
                        SyncedLyricsView(lines: lines, time: currentTime) { time in
                            Task { @MainActor in player.seek(to: time) }
                        }
                        .frame(height: 260)
                    } else {
                        Text(plain)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, 6)
            } label: {
                Label("Lyrics", systemImage: "quote.bubble")
                    .font(.subheadline.weight(.semibold))
            }
            .tint(.secondary)
            .padding(.horizontal, 4)
        }
    }

    /// The longer fields (rating, copyright, description), tucked into a
    /// collapsible panel so they don't crowd the screen.
    @ViewBuilder
    private var catalogDetails: some View {
        if amNow == nil, let info = player.currentCatalogInfo, Self.hasExtended(info) {
            DisclosureGroup(isExpanded: $detailsExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    detailRow("Rating", info.contentRating)
                    detailRow("Copyright", info.copyright)
                    detailParagraph("About", info.editorialNotes)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                Label("More Info", systemImage: "info.circle")
                    .font(.subheadline.weight(.semibold))
            }
            .tint(.secondary)
            .padding(.horizontal, 4)
        }
    }

    /// Whether the collapsible panel has anything beyond the always-shown summary.
    private static func hasExtended(_ info: MusicKitCatalog.AlbumInfo) -> Bool {
        info.contentRating != nil || info.copyright != nil
            || info.editorialNotes != nil
    }

    @ViewBuilder
    /// Apple Music 재생 중: 곡 상세(카탈로그 정보)·음질·가사. PhoneToPad 의 아이패드 플레이어와 같은 정보.
    private var appleMusicExtras: some View {
        if let np = amNow {
            let c = np.catalog
            let rows: [(String, String?)] = [
                ("앨범", c?.albumTitle ?? (np.album.isEmpty ? nil : np.album)),
                ("아티스트", np.artist.isEmpty ? nil : np.artist),
                ("작곡가", c?.composerName ?? np.composer),
                ("작품", c?.workName),
                ("악장", c?.movementName),
                ("장르", (c?.genres ?? []).isEmpty ? nil : c?.genres?.joined(separator: ", ")),
                ("발매일", c?.releaseDate ?? np.releaseDate),
                ("트랙", c?.trackNumber.map { String($0) }),
                ("음질", c?.qualityText),
            ]
            let shown = rows.filter { !($0.1 ?? "").isEmpty }
            if !shown.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, row in
                        detailRow(LocalizedStringKey(row.0), row.1)
                    }
                    if let src = c?.source {
                        Label("via \(src)", systemImage: "music.note.house")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            }
            let outputs = np.outputLines
            if !outputs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(outputs, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let lyrics = np.lyrics, !lyrics.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("가사").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(lyrics).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    @ViewBuilder
    private func detailRow(_ label: LocalizedStringKey, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 78, alignment: .leading)
                Text(value)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func detailParagraph(_ label: LocalizedStringKey, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func releasedText(_ info: MusicKitCatalog.AlbumInfo) -> String? {
        if let date = info.releaseDate {
            return Self.releaseDateFormatter.string(from: date)
        }
        return info.year
    }

    private static let releaseDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private var artworkView: some View {
        Group {
            if let np = amNow, let data = np.artworkJPEG, let img = UIImage(data: data) {
                Image(uiImage: img).resizable().scaledToFill()
            } else if amNow == nil, let cover = player.currentTrack.flatMap({ artwork.image(for: $0) }) {
                Image(uiImage: cover).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 90))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.secondary.opacity(0.12))
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 380, maxHeight: 380)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.3), radius: 22, y: 10)
    }

    /// 재생 중인 음원 형식 배지(파일: "FLAC · 96 kHz" / Apple Music)
    private var badgeLabel: String? {
        // Apple Music 의 실제 샘플레이트는 별도 프로세스라 알 수 없어 형식 없이 이름만 보인다
        if let np = amNow {
            if let q = np.catalog?.badgeQuality { return "Apple Music · \(q) 제공" }
            return "Apple Music"
        }
        guard let t = player.currentTrack else { return nil }
        guard var text = AudioFormatReader.badgeText(path: t.path, sampleRate: t.sampleRate, bitDepth: t.bitDepth,
                                               dsdLabel: player.dopLabel ?? player.dsdPCMLabel,
                                               isDoP: player.isDoPPlayback) else { return nil }
        if let r = player.rateReduction { text += " → " + AudioFormatReader.formatSampleRate(r.to) }
        return text
    }

    @ViewBuilder private var formatBadge: some View {
        if let text = badgeLabel {
            Text(text)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.25)))
        }
    }

    private var infoRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                if isLoading, amNow == nil {
                    ProgressView()
                } else {
                    Text(title)
                        .font(.title2.weight(.bold))
                        .lineLimit(1)
                }
                if remoteServer.handoffInProgress {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("다음 곡 준비 중…").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    Text(subtitleText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                // Shown only when the fuller catalog summary isn't (it would repeat
                // the album/year/genre otherwise).
                if amNow != nil || player.currentCatalogInfo == nil, let albumYear = albumYearText {
                    Text(albumYear)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)

            if let np = amNow, let sid = np.storeID, !sid.isEmpty {
                let loved = appleMusic.uiIsFavorite(sid)
                Button { Haptics.tap(); appleMusic.uiToggleFavorite(storeID: sid, title: np.title) } label: {
                    Image(systemName: loved ? "star.fill" : "star")
                        .font(.title3)
                        .foregroundStyle(loved ? Color.yellow : .secondary)
                }
                .buttonStyle(.plain)
                .onAppear { appleMusic.uiRefreshFavorite(sid) }
                .onChange(of: sid) { _, new in appleMusic.uiRefreshFavorite(new) }
            }
            if let track = player.currentTrack, amNow == nil {
                Button {
                    playlists.toggleFavorite(track)
                } label: {
                    Image(systemName: playlists.isFavorite(track) ? "star.fill" : "star")
                        .font(.title3)
                        .foregroundStyle(playlists.isFavorite(track) ? Color.yellow : Color.secondary)
                }
                .buttonStyle(.plain)

                Menu {
                    Button {
                        trackToAdd = track
                    } label: {
                        Label("Add to Playlist", systemImage: "text.badge.plus")
                    }
                    Button(role: playlists.isFavorite(track) ? .destructive : nil) {
                        playlists.toggleFavorite(track)
                    } label: {
                        Label(playlists.isFavorite(track) ? "Remove from Favorites" : "Add to Favorites",
                              systemImage: playlists.isFavorite(track) ? "star.slash" : "star")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 4)
    }

    private var subtitleText: String {
        var parts: [String] = []
        if let artist { parts.append(artist) }
        if let sampleRate { parts.append(AudioFormatReader.formatSampleRate(sampleRate)) }
        return parts.joined(separator: " · ")
    }

    /// Album title, release year, and genre, shown small below the title when
    /// known (year/genre may come from the Apple Music Catalog).
    private var albumYearText: String? {
        let parts = [album, year, genre].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var scrubberMax: Double {
        max(duration.isFinite ? duration : 0, 0.1)
    }

    private var displayedTime: Double {
        let time = isScrubbing ? scrubTime : currentTime
        guard time.isFinite else { return 0 }
        return min(max(time, 0), scrubberMax)
    }

    /// A knob-less progress bar (just a track + fill) that's still draggable to
    /// seek, matching the floating bar / Apple Music style.
    private var scrubber: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let width = geo.size.width
                let progress = scrubberMax > 0 ? CGFloat(displayedTime / scrubberMax) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.25))
                    Capsule().fill(Color.accentColor)
                        .frame(width: max(0, min(progress, 1)) * width)
                }
                .frame(height: 5)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isScrubbing = true
                            let ratio = max(0, min(value.location.x / max(width, 1), 1))
                            scrubTime = Double(ratio) * scrubberMax
                        }
                        .onEnded { _ in
                            let target = scrubTime
                            isScrubbing = false
                            if amNow != nil { appleMusic.uiSeek(to: target) } else { Task { @MainActor in player.seek(to: target) } }
                        }
                )
            }
            .frame(height: 16)
            HStack {
                Text(timeString(displayedTime))
                Spacer()
                Text(timeString(duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    /// Shuffle · prev · play · next · repeat, matching Apple Music's transport row.
    private var transportControls: some View {
        HStack(spacing: 0) {
            Button {
                Haptics.tap()
                if amNow != nil { appleMusic.uiToggleShuffle() } else { Task { @MainActor in player.toggleShuffle() } }
            } label: {
                Image(systemName: "shuffle")
                    .font(.title3)
                    .foregroundStyle(isShuffled ? Color.accentColor : .secondary)
            }

            Spacer()

            HStack(spacing: 36) {
                Button {
                    Haptics.tap()
                    if amNow != nil { appleMusic.uiPrev() } else { Task { @MainActor in player.previous() } }
                } label: {
                    Image(systemName: "backward.fill").font(.title)
                }
                .disabled(amNow == nil && !canGoPrevious)

                if isLoading, amNow == nil {
                    // Preparing the track — a spinner you can tap to give up (e.g. the music
                    // server can't be reached from this network).
                    Button { Haptics.tap(); Task { @MainActor in player.cancelLoading() } } label: {
                        ZStack {
                            ProgressView().controlSize(.large)
                            Image(systemName: "xmark").font(.system(size: 14, weight: .bold))
                        }
                        .frame(width: 60, height: 60)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel loading")
                } else {
                    Button {
                        Haptics.tap()
                        if amNow != nil { appleMusic.uiTogglePlayPause() } else { Task { @MainActor in player.togglePlayPause() } }
                    } label: {
                        Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 60))
                    }
                }

                Button {
                    Haptics.tap()
                    if amNow != nil { appleMusic.uiNext() } else { Task { @MainActor in player.next() } }
                } label: {
                    Image(systemName: "forward.fill").font(.title)
                }
                .disabled(amNow == nil && !canGoNext)
            }

            Spacer()

            Button {
                Haptics.tap()
                if amNow != nil { appleMusic.uiCycleRepeat() } else { Task { @MainActor in player.cycleRepeatMode() } }
            } label: {
                Image(systemName: repeatMode == .one ? "repeat.1" : "repeat")
                    .font(.title3)
                    .foregroundStyle(repeatMode == .off ? .secondary : Color.accentColor)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
    }

    /// Output-route (AirPlay) button — choose where sound is sent.
    private var outputRow: some View {
        HStack {
            AudioRoutePickerButton()
                .frame(width: 42, height: 42)
            Text("Output")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            rateMatchBadge
        }
        .padding(.horizontal, 4)
    }

    /// Whether the DAC runs at the track's own sample rate (no resampling by the system).
    @ViewBuilder
    private var rateMatchBadge: some View {
        if let reduction = player.rateReduction {
            Label("Reduced \(AudioFormatReader.formatSampleRate(reduction.from)) → \(AudioFormatReader.formatSampleRate(reduction.to)) · not bit-perfect",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
        } else if let output = player.outputSampleRate, let file = player.currentTrack?.sampleRate {
            if !player.isOutputRateMismatched {
                Label("Matches track · \(AudioFormatReader.formatSampleRate(output))", systemImage: "checkmark.seal.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
            } else if player.outputRoute?.canBeBitPerfect ?? true {
                Label("Output \(AudioFormatReader.formatSampleRate(output)) ≠ track \(AudioFormatReader.formatSampleRate(file))",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    // MARK: - Up Next (right)

    /// Upcoming queue entries paired with their absolute index in the queue.
    private var upcoming: [(offset: Int, element: Track)] {
        let all = Array(player.queue.enumerated())
        guard let current = player.currentIndex else { return all.map { ($0.offset, $0.element) } }
        return all.filter { $0.offset > current }.map { ($0.offset, $0.element) }
    }

    private var queueColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Up Next")
                    .font(.headline)
                Spacer()
                Menu {
                    Button(role: .destructive) {
                        let indices = upcoming.map { $0.offset }
                        Task { @MainActor in player.removeFromQueue(at: IndexSet(indices)) }
                    } label: {
                        Label("Clear Up Next", systemImage: "trash")
                    }
                    .disabled(upcoming.isEmpty)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            // 지금 재생 중인 곡을 목록 맨 위에 고정해 보여준다.
            if let current = player.currentTrack {
                HStack(spacing: 10) {
                    queueArtwork(current)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(current.title).font(.body.weight(.semibold)).lineLimit(1)
                        if let line = current.artistLine ?? current.album {
                            Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                        .foregroundStyle(Color.accentColor)
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if upcoming.isEmpty && remoteServer.chain.isEmpty {
                VStack {
                    Spacer()
                    Text("No upcoming tracks")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(upcoming, id: \.offset) { item in
                        HStack(spacing: 6) {
                            Button {
                                Task { @MainActor in player.play(at: item.offset) }
                            } label: {
                                queueRow(item.element)
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity, alignment: .leading)

                            upcomingRowMenu(item)

                            MoveUpDownButtons(
                                canMoveUp: item.offset > (upcoming.first?.offset ?? 0),
                                canMoveDown: item.offset < player.queue.count - 1,
                                moveUp: { Task { @MainActor in player.moveQueue(fromOffsets: IndexSet(integer: item.offset), toOffset: item.offset - 1) } },
                                moveDown: { Task { @MainActor in player.moveQueue(fromOffsets: IndexSet(integer: item.offset), toOffset: item.offset + 2) } }
                            )
                            Image(systemName: "line.3.horizontal")
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 44)
                                .contentShape(Rectangle())
                                .reorderGrip(index: item.offset, dragging: $draggingUpcoming, title: item.element.title)
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        // Touch and hold, then drag to reorder; `item.offset` is the queue index.
                        .reorderDropTarget(index: item.offset, dragging: $draggingUpcoming) { from, to in
                            Task { @MainActor in player.moveQueue(fromOffsets: IndexSet(integer: from), toOffset: to) }
                        }
                    }
                    .onMove { source, destination in
                        moveUpcoming(from: source, to: destination)
                    }
                    chainBlock
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }

    /// 오른쪽 열에도 "이어서 재생 예정"(다른 엔진으로 이어질 곡)을 보여, 대기열 화면에 가지 않아도 전체 순서가 보이게 한다.
    @ViewBuilder private var chainBlock: some View {
        let items = remoteServer.chain
        if !items.isEmpty {
            Section {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: 6) {
                        Button {
                            Task { @MainActor in remoteServer.chainPlay(id: item.id, fromHere: true) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.file?.title ?? item.music?.title ?? "").lineLimit(1)
                                Text(item.file != nil ? "파일" : (item.music?.artist ?? "Apple Music"))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        QueueRowMenu(
                            onPlayNow: { remoteServer.chainPlay(id: item.id, fromHere: false) },
                            onMoveUp: index > 0 ? { remoteServer.chainMove(id: item.id, to: index - 1) } : nil,
                            onMoveDown: index < items.count - 1 ? { remoteServer.chainMove(id: item.id, to: index + 1) } : nil,
                            onRemove: { remoteServer.chainRemove([item.id]) }
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                }
            } header: {
                Text("이어서 재생 예정 (\(items.count)곡)").font(.subheadline.weight(.semibold)).textCase(nil)
            }
        }
    }

    private func queueRow(_ track: Track) -> some View {
        HStack(spacing: 10) {
            queueArtwork(track)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).lineLimit(1)
                if let line = track.artistLine ?? track.album {
                    Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    /// Per-track actions for an upcoming queue entry (kept outside the play-tap
    /// area so it always opens).
    private func upcomingRowMenu(_ item: (offset: Int, element: Track)) -> some View {
        let track = item.element
        return Menu {
            Button {
                Task { @MainActor in player.play(at: item.offset) }
            } label: {
                Label("Play Now", systemImage: "play.fill")
            }
            Button { trackToAdd = track } label: {
                Label("Add to Playlist", systemImage: "text.badge.plus")
            }
            Button(role: playlists.isFavorite(track) ? .destructive : nil) {
                playlists.toggleFavorite(track)
            } label: {
                Label(playlists.isFavorite(track) ? "Remove from Favorites" : "Add to Favorites",
                      systemImage: playlists.isFavorite(track) ? "star.slash" : "star")
            }
            Divider()
            Button(role: .destructive) {
                Task { @MainActor in player.removeFromQueue(at: IndexSet(integer: item.offset)) }
            } label: {
                Label("Remove from Queue", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func queueArtwork(_ track: Track) -> some View {
        Group {
            if let img = artwork.image(for: track) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.secondary.opacity(0.12))
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// Maps a move within the upcoming sublist back to absolute queue indices.
    private func moveUpcoming(from source: IndexSet, to destination: Int) {
        let base = (player.currentIndex ?? -1) + 1
        let absoluteSource = IndexSet(source.map { $0 + base })
        let absoluteDestination = destination + base
        Task { @MainActor in
            player.moveQueue(fromOffsets: absoluteSource, toOffset: absoluteDestination)
        }
    }

    // MARK: - State

    private func refreshFromPlayer() {
        if let np = amNow {
            isLoading = false
            title = np.title.isEmpty ? "Not Playing" : np.title
            artist = np.artist.isEmpty ? nil : np.artist
            album = np.album.isEmpty ? nil : np.album
            year = nil
            genre = nil
            sampleRate = nil
            isPlaying = np.isPlaying
            if let pos = appleMusic.playback {
                currentTime = pos.elapsed
                duration = pos.duration
            }
            isShuffled = (np.shuffleMode ?? 0) != 0
            repeatMode = (np.repeatMode ?? 0) == 1 ? .one : ((np.repeatMode ?? 0) == 2 ? .all : .off)
            return
        }
        isLoading = player.isLoading
        title = player.currentTrack?.title ?? "Not Playing"
        artist = player.currentTrack?.artistLine
        album = player.currentTrack?.album
        year = player.currentTrack?.year
        genre = player.currentTrack?.genre
        sampleRate = player.currentTrack?.sampleRate
        isPlaying = player.isPlaying
        currentTime = player.currentTime
        duration = player.duration
        canGoPrevious = player.canGoPrevious
        canGoNext = player.canGoNext
        isShuffled = player.isShuffled
        repeatMode = player.repeatMode
    }

    private func timeString(_ time: TimeInterval) -> String {
        guard time.isFinite, time >= 0 else { return "0:00" }
        let total = Int(time)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Lyrics that follow playback: the line being sung is highlighted and kept in view,
/// and tapping a line plays from there.
private struct SyncedLyricsView: View {
    let lines: [LyricsLookup.Line]
    let time: TimeInterval
    let onSeek: (TimeInterval) -> Void

    var body: some View {
        let current = LyricsLookup.lineIndex(in: lines, at: time)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line.text.isEmpty ? "♪" : line.text)
                            .font(index == current ? .body.weight(.semibold) : .body)
                            .foregroundStyle(index == current ? Color.primary : Color.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture { onSeek(line.time) }
                            .id(index)
                    }
                }
                .padding(.vertical, 8)
            }
            .onChange(of: current) { _, new in
                guard let new else { return }
                withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(new, anchor: .center) }
            }
            .onAppear {
                if let current { proxy.scrollTo(current, anchor: .center) }
            }
        }
    }
}
