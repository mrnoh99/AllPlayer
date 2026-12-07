import SwiftUI

/// The live playback queue, shown as a collapsible section. The header's
/// controls are Edit (reorder/remove) and Clear; each row's ••• menu has
/// Locate File, Add to Playlist, and Remove. (Recently played tracks live in
/// the separate History destination.)
struct QueueView: View {
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var playlists: PlaylistManager
    @EnvironmentObject private var remoteServer: RemoteControlServer
    @EnvironmentObject private var appleMusic: AppleMusicHost
    /// Reveals a track's file in the browser (jumps to its source).
    var onLocate: ((Track) -> Void)? = nil

    @State private var queueExpanded = true
    @State private var editMode: EditMode = .inactive
    @State private var trackToAdd: Track?
    @State private var draggingRow: Int?
    @State private var confirmClearAll = false

    var body: some View {
        List {
            appleMusicSection
            queueSection
            chainSection
        }
        .listStyle(.plain)
        .environment(\.editMode, $editMode)
        .navigationTitle("Queue")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) { confirmClearAll = true } label: {
                    Label("모두 지우기", systemImage: "trash")
                }
                .disabled(player.queue.isEmpty && !appleMusic.appleMusicActive && remoteServer.chain.isEmpty)
            }
        }
        .confirmationDialog("대기열을 모두 지울까요?", isPresented: $confirmClearAll, titleVisibility: .visible) {
            Button("모두 지우기", role: .destructive) { clearAll() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("지금 재생 중인 곡은 그대로 두고, 나머지 파일 대기열·Apple Music·이어서 재생 예정을 비웁니다.")
        }
        .onChange(of: player.queue.isEmpty) { _, isEmpty in
            if isEmpty { editMode = .inactive }
        }
        .sheet(item: $trackToAdd) { track in
            AddToPlaylistView(track: track)
        }
    }

    // MARK: - Queue section

    private var queueSection: some View {
        Section {
            if queueExpanded {
                if player.queue.isEmpty {
                    Text(appleMusic.appleMusicActive || !remoteServer.chain.isEmpty ? "파일 대기열이 비어 있습니다" : "Queue is empty")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    // Identified by position: the same song can be queued twice, and two rows can't share an id.
                    ForEach(Array(player.queue.enumerated()), id: \.offset) { index, track in
                        row(track: track, index: index, isCurrent: player.currentIndex == index,
                            onPlay: { player.play(at: index) },
                            onRemove: { player.removeFromQueue(at: IndexSet(integer: index)) })
                            // Touch and hold, then drag to reorder (no Edit mode needed).
                            .reorderDropTarget(index: index, dragging: $draggingRow) { from, to in
                                Task { @MainActor in player.moveQueue(fromOffsets: IndexSet(integer: from), toOffset: to) }
                            }
                    }
                    .onMove { offsets, destination in
                        Task { @MainActor in player.moveQueue(fromOffsets: offsets, toOffset: destination) }
                    }
                    .onDelete { offsets in
                        Task { @MainActor in player.removeFromQueue(at: offsets) }
                    }
                }
            }
        } header: {
            sectionHeader(title: "Queue", count: player.queue.count, isExpanded: $queueExpanded) {
                HStack(spacing: 16) {
                    Button {
                        queueExpanded = true
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                    } label: {
                        Text(editMode.isEditing ? "Done" : "Edit")
                    }
                    .disabled(player.queue.isEmpty)

                    Button(role: .destructive) {
                        editMode = .inactive
                        clearFileQueue()
                    } label: {
                        Label("Clear", systemImage: "trash")
                    }
                    .labelStyle(.iconOnly)
                    .disabled(player.queue.isEmpty)
                }
                .buttonStyle(.borderless)
                .font(.subheadline)
            }
        }
    }

    /// 지금 소리를 내는 곡(파일 또는 Apple Music)은 계속 재생하고, 나머지를 모두 비운다. 재생 중인 곡이 없으면 전부 비운다.
    /// 파일 대기열 지우기: 지금 소리를 내는 파일 곡은 계속 재생하고 나머지만 비운다. 재생 중이 아니면 전부 비운다.
    private func clearFileQueue() {
        if player.isPlaying || player.isLoading, let cur = player.currentIndex {
            let others = IndexSet(player.queue.indices.filter { $0 != cur })
            if !others.isEmpty { player.removeFromQueue(at: others) }
        } else {
            player.clearQueue()
        }
    }

    private func clearAll() {
        editMode = .inactive
        let fileLive = player.isPlaying || player.isLoading
        let amLive = !fileLive && appleMusic.appleMusicActive && appleMusic.nowPlaying?.isPlaying == true
        clearFileQueue()
        if amLive { appleMusic.uiTrimAppleMusicToCurrent() } else { appleMusic.uiClearAppleMusic() }
        remoteServer.chainClear()
    }

    // MARK: - Apple Music (지금 재생 중이면 그 곡과 남은 곡)

    @ViewBuilder
    private var appleMusicSection: some View {
        if let am = appleMusic.uiCurrentAndUpcoming() {
            Section {
                musicRow(am.current.title, am.current.artist, isCurrent: true)
                ForEach(Array(am.upcoming.enumerated()), id: \.offset) { _, e in
                    musicRow(e.title, e.artist, isCurrent: false)
                }
            } header: {
                HStack {
                    Text("Apple Music 재생 중 (\(am.upcoming.count + 1)곡)").font(.headline).textCase(nil)
                    Spacer()
                    Button(role: .destructive) {
                        if appleMusic.nowPlaying?.isPlaying == true { appleMusic.uiTrimAppleMusicToCurrent() }
                        else { appleMusic.uiClearAppleMusic() }
                    } label: {
                        Label("Clear", systemImage: "trash")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func musicRow(_ title: String, _ artist: String?, isCurrent: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isCurrent ? (appleMusic.nowPlaying?.isPlaying == true ? "speaker.wave.2.fill" : "pause.fill") : "music.note")
                .font(.caption)
                .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1)
                if let artist { Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .listRowBackground(isCurrent ? Color.accentColor.opacity(0.18) : nil)
    }

    // MARK: - 이어서 재생 예정 (현재 엔진의 대기열이 끝나면 이어질 곡 — 파일/Apple Music 섞임)

    @ViewBuilder
    private var chainSection: some View {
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
                }
                .onDelete { offsets in
                    remoteServer.chainRemove(Set(offsets.compactMap { items.indices.contains($0) ? items[$0].id : nil }))
                }
            } header: {
                HStack {
                    Text("이어서 재생 예정 (\(items.count)곡)").font(.headline).textCase(nil)
                    Spacer()
                    Button(role: .destructive) { remoteServer.chainClear() } label: {
                        Label("Clear", systemImage: "trash")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    // MARK: - Shared row

    @ViewBuilder
    private func row(track: Track, index: Int, isCurrent: Bool,
                     onPlay: @escaping () -> Void, onRemove: @escaping () -> Void) -> some View {
        // The ••• menu lives OUTSIDE the play-tap area (and the Catalyst
        // double-click overlay) so its action list always opens.
        HStack(spacing: 6) {
            playArea(track: track, index: index, isCurrent: isCurrent, onPlay: onPlay)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                playlists.toggleFavorite(track)
            } label: {
                Image(systemName: playlists.isFavorite(track) ? "star.fill" : "star")
                    .foregroundStyle(playlists.isFavorite(track) ? Color.yellow : Color.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(playlists.isFavorite(track) ? "Remove from Favorites" : "Add to Favorites")

            if !editMode.isEditing {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 44)
                    .contentShape(Rectangle())
                    .reorderGrip(index: index, dragging: $draggingRow, title: track.title)
                    .accessibilityLabel("Drag to reorder")
            }

            VStack(spacing: 0) {
                Button {
                    player.moveQueue(fromOffsets: IndexSet(integer: index), toOffset: index - 1)
                } label: {
                    Image(systemName: "chevron.up").frame(width: 32, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)
                .accessibilityLabel("Move Up")
                Button {
                    player.moveQueue(fromOffsets: IndexSet(integer: index), toOffset: index + 2)
                } label: {
                    Image(systemName: "chevron.down").frame(width: 32, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(index >= player.queue.count - 1)
                .accessibilityLabel("Move Down")
            }

            QueueRowMenu(
                isFavorite: playlists.isFavorite(track),
                onPlayNow: { Task { @MainActor in onPlay() } },
                onMoveUp: index > 0
                    ? { player.moveQueue(fromOffsets: IndexSet(integer: index), toOffset: index - 1) }
                    : nil,
                onMoveDown: index < player.queue.count - 1
                    ? { player.moveQueue(fromOffsets: IndexSet(integer: index), toOffset: index + 2) }
                    : nil,
                onToggleFavorite: { playlists.toggleFavorite(track) },
                onAddToPlaylist: { trackToAdd = track },
                onLocate: onLocate.map { locate in { locate(track) } },
                onRemove: { Task { @MainActor in onRemove() } }
            )
        }
        .listRowBackground(isCurrent ? Color.accentColor.opacity(0.18) : nil)
    }

    @ViewBuilder
    private func playArea(track: Track, index: Int, isCurrent: Bool,
                          onPlay: @escaping () -> Void) -> some View {
        PlaybackRowInteraction(
            isHighlighted: isCurrent,
            onPlay: { Task { @MainActor in onPlay() } }
        ) {
            QueueRow(index: index, track: track, isCurrent: isCurrent, isPlaying: player.isPlaying)
        }
    }

    // MARK: - Header

    private func sectionHeader<MenuContent: View>(
        title: String, count: Int, isExpanded: Binding<Bool>,
        @ViewBuilder menu: () -> MenuContent
    ) -> some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isExpanded.wrappedValue.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.bold))
                    Text(title).font(.headline)
                    if count > 0 {
                        Text("\(count)").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            menu()
        }
        .textCase(nil)
        .padding(.vertical, 2)
    }
}

struct QueueRow: View {
    let index: Int
    let track: Track
    let isCurrent: Bool
    let isPlaying: Bool

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if isCurrent {
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                        .foregroundStyle(.tint)
                } else {
                    Text("\(index + 1)")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .frame(width: 26, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let artist = track.artistLine ?? track.album {
                    Text(artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

/// The trailing ••• action menu for a queue row, kept separate from the row's
/// play-tap area so it reliably opens on every platform.
struct QueueRowMenu: View {
    var isFavorite: Bool = false
    var onPlayNow: (() -> Void)? = nil
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    var onToggleFavorite: (() -> Void)? = nil
    var onAddToPlaylist: (() -> Void)? = nil
    var onLocate: (() -> Void)? = nil
    var onRemove: (() -> Void)? = nil

    var body: some View {
        Menu {
            if let onPlayNow {
                Button(action: onPlayNow) { Label("Play Now", systemImage: "play.fill") }
            }
            if onMoveUp != nil || onMoveDown != nil {
                Section {
                    Button(action: onMoveUp ?? {}) { Label("Move Up", systemImage: "arrow.up") }
                        .disabled(onMoveUp == nil)
                    Button(action: onMoveDown ?? {}) { Label("Move Down", systemImage: "arrow.down") }
                        .disabled(onMoveDown == nil)
                }
            }
            if let onToggleFavorite {
                Button(role: isFavorite ? .destructive : nil, action: onToggleFavorite) {
                    Label(isFavorite ? "Remove from Favorites" : "Add to Favorites",
                          systemImage: isFavorite ? "star.slash" : "star")
                }
            }
            if let onAddToPlaylist {
                Button(action: onAddToPlaylist) { Label("Add to Playlist", systemImage: "text.badge.plus") }
            }
            if let onLocate {
                Button(action: onLocate) { Label("Locate File", systemImage: "folder") }
            }
            if let onRemove {
                Button(role: .destructive, action: onRemove) { Label("Remove from Queue", systemImage: "trash") }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }
}
