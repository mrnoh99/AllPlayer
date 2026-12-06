import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Identifies what the sidebar has selected: a file source or a playlist.
enum SidebarSelection: Hashable {
    case source(String)
    case playlist(UUID)
    case queue
    case history
    case search
}

/// Root layout: a sidebar listing sources and playlists, a detail browser, and
/// a persistent Now Playing bar pinned to the bottom.
struct ContentView: View {
    @EnvironmentObject private var registry: SourceRegistry
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var playlists: PlaylistManager
    @EnvironmentObject private var artwork: ArtworkStore
    @EnvironmentObject private var remoteServer: RemoteControlServer
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var selection: SidebarSelection?
    @State private var diagnosticsCopied = false
    @State private var showingFolderPicker = false
    @State private var showingAddSMB = false
    @State private var showingPlayer = false
    @State private var showingNewPlaylist = false
    @State private var newPlaylistName = ""
    /// The SMB server currently being edited (presents the edit sheet).
    @State private var editingSMB: SMBServerConfig?
    /// Each source's current folder stack (manual navigation, like the remote),
    /// so re-selecting a source returns to where it was left.
    @State private var sourcePaths: [String: [FolderRoute]] = [:]
    /// Per-folder memory of the sub-folder last opened from it (keyed by
    /// sourceID+path), so backing out scrolls to it. Held here so it survives the
    /// browser being recreated on navigation.
    @State private var openedChild: [String: String] = [:]
    /// The file "Locate File" should scroll to, once its folder is open.
    @State private var locateFilePath: String?
    /// Set briefly while a "Locate File" action drives the selection change so we
    /// don't clear `locateFilePath` in the resulting `onChange`.
    @State private var pendingLocate = false

    /// App marketing version and build number, e.g. "Version 1.0 (2)".
    private static var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "Version \(version) (\(build))"
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                sidebar
                    .safeAreaInset(edge: .bottom) {
                        VStack(spacing: 1) {
                            Text("Developed by JaiSung NOH MD 2026")
                            Text(Self.versionString)
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 8)
                    }
            } detail: {
                detail
                    // iPad/Mac: 전체 플레이어는 왼쪽 사이드바를 가리지 않도록 상세 영역 위에만 겹쳐 보인다.
                    .overlay {
                        if showingPlayer, horizontalSizeClass == .regular {
                            PlayerView(onShowQueue: showQueue, onClose: { showingPlayer = false }, onLocate: locate)
                                .environmentObject(player)
                                .environmentObject(artwork)
                                .environmentObject(playlists)
                                .background(Color(.systemBackground).ignoresSafeArea())
                                .transition(.move(edge: .bottom))
                        }
                    }
                    .animation(.easeInOut(duration: 0.25), value: showingPlayer)
            }

            // The Now Playing bar is a real layout sibling docked at the bottom,
            // below the split view — so it's always visible, can't be covered by a
            // long list or slip under the sidebar, and needs no scroll-clearance
            // hacks (the lists simply end above it).
            nowPlayingBar
        }
        .onChange(of: selection) { _, _ in
            if pendingLocate {
                pendingLocate = false
            } else {
                locateFilePath = nil
            }
            // Folder restore happens in the source stack's .onAppear (a deferred,
            // binding-driven push that restores reliably).
        }
        .sheet(isPresented: $showingFolderPicker) {
            FolderPicker { url in
                try? registry.addLocalFolder(url: url)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showingAddSMB) {
            AddSMBServerView()
        }
        .sheet(item: $editingSMB) { config in
            AddSMBServerView(editing: config)
        }
        // The full player covers the whole screen on iPad / Mac (a regular-width
        // sheet would otherwise float as a centred card), while iPhone keeps the
        // swipe-down sheet.
        .modifier(PlayerPresentation(isPresented: $showingPlayer,
                                     fullScreen: horizontalSizeClass == .regular) {
            PlayerView(onShowQueue: showQueue, onLocate: locate)
                .environmentObject(player)
                .environmentObject(artwork)
                .environmentObject(playlists)
        })
        .alert("New Playlist", isPresented: $showingNewPlaylist) {
            TextField("Playlist name", text: $newPlaylistName)
            Button("Cancel", role: .cancel) { newPlaylistName = "" }
            Button("Create") {
                let playlist = playlists.create(name: newPlaylistName)
                newPlaylistName = ""
                selection = .playlist(playlist.id)
            }
        } message: {
            Text("Give your playlist a name.")
        }
        // Playback problems used to be recorded but never shown anywhere, so a track
        // that failed to start just flipped back to the play button with no reason.
        .alert("Playback", isPresented: Binding(
            get: { player.errorMessage != nil },
            set: { if !$0 { player.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { player.errorMessage = nil }
        } message: {
            Text(player.errorMessage ?? "")
        }
    }


    /// The floating Now Playing bar, shown when something is loaded.
    @ViewBuilder
    private var nowPlayingBar: some View {
        // Apple Music 상태는 작은 하위 뷰가 따로 지켜본다 — ContentView 전체가 1초마다 다시 그려지지 않게 한다.
        NowPlayingBarSlot(onTap: { showingPlayer = true }, onShowQueue: showQueue)
            // The remote opened its Now Playing screen: bring ours up too.
            .onChange(of: player.showPlayerRequest) { _, _ in showingPlayer = true }
    }

    private func showQueue() {
        showingPlayer = false
        selection = .queue
    }

    /// Translucent "liquid glass" backing for the sidebar: a blur material with a
    /// faint accent wash, so the window/content shows through.
    private var sidebarGlass: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            LinearGradient(
                colors: [Color.accentColor.opacity(0.10), .clear, Color.accentColor.opacity(0.05)],
                startPoint: .top, endPoint: .bottom
            )
        }
        .ignoresSafeArea()
    }

    private var sidebar: some View {
        List(selection: $selection) {
            Section("Playback") {
                Label {
                    HStack {
                        Text("Queue")
                        if player.queue.count + remoteServer.chain.count > 0 {
                            Text("\(player.queue.count + remoteServer.chain.count)")
                                .foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "list.bullet")
                }
                .tag(SidebarSelection.queue)

                Label {
                    HStack {
                        Text("History")
                        if !player.history.isEmpty {
                            Text("\(player.history.count)")
                                .foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .tag(SidebarSelection.history)

                Label("Search", systemImage: "magnifyingglass")
                    .tag(SidebarSelection.search)
            }

            Section("Library") {
                ForEach(registry.sources, id: \.id) { source in
                    HStack {
                        Label(source.displayName, systemImage: source.symbolName)
                        if let scan = registry.libraryScans[source.id], scan.isScanning {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Text("\(scan.foldersScanned)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                        .tag(SidebarSelection.source(source.id))
                        .contextMenu {
                            if let smb = source as? SMBFileSource {
                                Button {
                                    editingSMB = smb.config
                                } label: {
                                    Label("Edit…", systemImage: "pencil")
                                }
                            }
                            if source.kind != .localDocuments && source.kind != .audioCD {
                                Button(role: .destructive) {
                                    registry.remove(source)
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                        }
                }
            }

            Section("Playlists") {
                if playlists.playlists.isEmpty {
                    Text("No playlists yet")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                ForEach(playlists.playlists) { playlist in
                    PlaylistSidebarRow(playlist: playlist)
                        .tag(SidebarSelection.playlist(playlist.id))
                }
            }

            Section("Output") {
                Toggle(isOn: $player.bitPerfectMode) {
                    Label("Bit-Perfect Mode", systemImage: "waveform")
                }
                Text("Locks AllPlayer's volume at 100% so samples reach your DAC unaltered; remote volume changes are ignored. Set the listening level on your DAC or amp, and keep the device volume at maximum.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Toggle(isOn: $player.liveDSD) {
                    Label("Instant DSD", systemImage: "bolt.fill")
                }
                Text("Plays DSD while it is being prepared instead of converting the whole file first — no wait and no temporary file. The old path is used if this can't start.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Toggle(isOn: $player.skipUnplayable) {
                    Label("Skip Unplayable Tracks", systemImage: "forward.end.alt")
                }
                Text("When a track can't be opened (its drive or server isn't there, the file moved), go on to the next one with a short note instead of stopping with an alert. If every track fails, playback stops and says why.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Toggle(isOn: $player.dsdOverDoP) {
                    Label("DSD over USB (DoP)", systemImage: "waveform.badge.magnifyingglass")
                }
                Text("Sends DSD64/128 to a USB DAC as bit-exact DoP. Turn it off for a DAC that doesn't decode DoP (it would play as loud noise): DSD is then converted to PCM instead.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Toggle(isOn: $player.streamFLAC) {
                    Label("Stream FLAC / WAV / AIFF", systemImage: "arrow.down.circle.dashed")
                }
                Text("Plays FLAC, WAV and AIFF with the built-in player: from a network share while they are read (no download first), and from this device or an external drive with automatic retry if the drive stalls. The normal download is used if this can't start.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                #if targetEnvironment(macCatalyst)
                Toggle(isOn: $player.autoSampleRate) {
                    Label("Match DAC Sample Rate", systemImage: "dial.medium")
                }
                Text("Switches the Mac's output device to each track's sample rate automatically (a rate the DAC doesn't support falls back to a multiple of it, e.g. 44.1 → 88.2 kHz).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                #endif
                #if targetEnvironment(macCatalyst)
                bitPerfectStatus
                #else
                if player.bitPerfectMode || player.isDoPPlayback || player.dsdPCMLabel != nil {
                    bitPerfectStatus
                }
                #endif
            }

            Section("Remote") {
                Label {
                    HStack {
                        Text(remoteServer.isListening ? "Discoverable" : "Not advertising")
                        Spacer()
                        Circle()
                            .fill(remoteServer.isListening ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                    }
                } icon: {
                    Image(systemName: remoteServer.isListening ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                }
                if let status = remoteServer.networkStatus {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Toggle(isOn: $remoteServer.requiresPIN) {
                    Label("Require PIN", systemImage: "lock")
                }
                if remoteServer.requiresPIN {
                    HStack {
                        Text("PIN")
                        Text(remoteServer.displayPIN)
                            .font(.title3.monospacedDigit().weight(.semibold))
                            .textSelection(.enabled)
                        Spacer()
                    }
                    Text("The PIN is fixed. Enter it once in AllPlayerRemote; it is remembered after that.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Any device on this network can control playback and browse the library.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Label("Stay on in background", systemImage: "wifi")
                Text("Always on: keeps AllPlayer reachable by the remote with the screen off, whether or not anything is playing. Uses more battery.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            AppleMusicSection()

            Section("Lyrics") {
                Toggle(isOn: $player.onlineLyrics) {
                    Label("Find Lyrics Online", systemImage: "quote.bubble")
                }
                Text("For tracks without lyrics in the file, looks them up on LRCLIB (lrclib.net) by title, artist, album and length.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("Diagnostics") {
                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = DiagnosticsLog.shared.text()
                    #endif
                    diagnosticsCopied = true
                    // The confirmation lasts a moment, then the button is ready to copy again
                    // (the log keeps growing while you listen).
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        diagnosticsCopied = false
                    }
                } label: {
                    Label(diagnosticsCopied ? "Copied (\(DiagnosticsLog.shared.count) events) — paste it into a message"
                                            : "Copy diagnostics log (\(DiagnosticsLog.shared.count) events)",
                          systemImage: diagnosticsCopied ? "checkmark" : "doc.on.clipboard")
                }
                Button(role: .destructive) {
                    DiagnosticsLog.shared.clear()
                    diagnosticsCopied = false
                } label: {
                    Label("Clear log", systemImage: "trash")
                }
                Text("Records which way each track played, streams that couldn't open, retried reads and sample-rate changes, so a problem can be traced. Nothing leaves the device unless you paste it somewhere.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(sidebarGlass)
        .navigationTitle("AllPlayer")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        showingFolderPicker = true
                    } label: {
                        Label("Add Folder…", systemImage: "folder.badge.plus")
                    }
                    Button {
                        showingAddSMB = true
                    } label: {
                        Label("Add SMB Server…", systemImage: "network")
                    }
                    Divider()
                    Button {
                        showingNewPlaylist = true
                    } label: {
                        Label("New Playlist…", systemImage: "music.note.list")
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
    }

    /// The notice for a track the output isn't running at the rate of. When the device's
    /// own maximum is known and below the track's rate, say so plainly instead of guessing.
    private static func rateMismatchText(output: String, file: Double, player: AudioPlayer) -> String {
        let fileText = AudioFormatReader.formatSampleRate(file)
        if let top = player.outputDeviceMaxRate, top + 1 < file {
            let name = player.outputDeviceSummary.map { String($0.split(separator: "(").first ?? "").trimmingCharacters(in: .whitespaces) }
            return "This track is \(fileText), but \(name.flatMap { $0.isEmpty ? nil : $0 } ?? "the output device") supports up to \(AudioFormatReader.formatSampleRate(top)). It is converted down to match (output \(output))."
        }
        return "Output \(output) ≠ track \(fileText) — the system is resampling."
            + (player.outputDeviceSummary.map { " Device: \($0)." } ?? "")
    }

    /// Whether the hardware is running at the playing track's native rate.
    @ViewBuilder
    private var bitPerfectStatus: some View {
        if let route = player.outputRoute {
            if route.canBeBitPerfect {
                Label("Output: \(route.name) (\(route.kindDescription))", systemImage: "cable.connector")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Label("Output: \(route.name) (\(route.kindDescription)) — runs at a fixed rate or through a codec, so it can't be bit-perfect. Connect a USB DAC.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        if let pcm = player.dsdPCMLabel {
            Label("Playing \(pcm) converted to PCM. DoP (bit-exact DSD) needs a USB DAC with the system volume at maximum.",
                  systemImage: "waveform")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        if let dop = player.dopLabel {
            Label("Playing \(dop) as DoP — volume is locked at 100%. Keep the system volume at maximum.",
                  systemImage: "waveform.circle")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        if player.bitPerfectMode || player.isDoPPlayback, let volume = player.systemVolume, volume < 0.999 {
            Label("System volume is \(Int((volume * 100).rounded()))%. A USB DAC without hardware volume is attenuated digitally, so the signal isn't bit-perfect — raise the volume to maximum.",
                  systemImage: "speaker.wave.1.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
        }
        if let reduction = player.rateReduction {
            Label("This \(AudioFormatReader.formatSampleRate(reduction.from)) track is reduced to \(AudioFormatReader.formatSampleRate(reduction.to)) because the output did not switch to its rate, so it is not bit-perfect. Pause and play it again, or check that no other app is holding the audio output.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
        } else if let output = player.outputSampleRate {
            let outputText = AudioFormatReader.formatSampleRate(output)
            if player.isOutputRateMismatched, let file = player.currentTrack?.sampleRate {
                // On a speaker/Bluetooth route the route warning above already
                // explains the fixed rate; only blame the DAC when it is one.
                if player.outputRoute?.canBeBitPerfect ?? true {
                    Label(Self.rateMismatchText(output: outputText, file: file, player: player),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            } else if player.currentTrack?.sampleRate != nil {
                Label("Output matches track (\(outputText))", systemImage: "checkmark.seal.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
            } else {
                Label("Output \(outputText)", systemImage: "speaker.wave.2")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .queue:
            NavigationStack {
                QueueView(onLocate: locate)
                    .environmentObject(player)
            }
        case .history:
            NavigationStack {
                HistoryView(onLocate: locate)
                    .environmentObject(player)
                    .environmentObject(playlists)
            }
        case .search:
            NavigationStack {
                LibrarySearchView(onOpenFolder: { openFolder(sourceID: $0, folder: $1) }, onLocate: locate)
            }
        case .source(let id):
            if let source = registry.source(for: id) {
                sourceDetail(source: source, id: id)
            } else {
                NavigationStack { unavailable }
            }
        case .playlist(let id):
            NavigationStack {
                PlaylistDetailView(playlistID: id, onLocate: locate)
                    .id(id)   // each playlist starts out of Edit mode
            }
        case nil:
            NavigationStack { unavailable }
        }
    }

    private var unavailable: some View {
        EmptyStateView(
            title: "Select a Source",
            systemImage: "music.note.list",
            message: "Choose a folder, SMB server, or playlist to start listening."
        )
    }

    // MARK: - Folder navigation memory & Locate File

    /// One source's folder browser, driven by the manual `sourcePaths[id]` array
    /// (like the remote's library) rather than a value-based NavigationStack —
    /// which sidesteps the push/restore quirks. Showing the *current* (last)
    /// folder and recreating the view when it changes; the path array persists
    /// per source, so re-selecting a source returns to where it was left.
    @ViewBuilder
    private func sourceDetail(source: any FileSource, id: String) -> some View {
        let routes = sourcePaths[id] ?? []
        let current = routes.last
        NavigationStack {
            FolderBrowserView(
                source: source,
                path: current?.path ?? "",
                title: current?.title ?? source.displayName,
                focusFilePath: locateFilePath,
                canGoBack: !routes.isEmpty,
                onOpenFolder: { route in sourcePaths[id, default: []].append(route) },
                onGoBack: {
                    if var r = sourcePaths[id], !r.isEmpty {
                        r.removeLast()
                        sourcePaths[id] = r
                    }
                },
                lastOpenedChild: openedChildBinding(id, current?.path ?? "")
            )
            .id(current?.path ?? "__root__")
            .environmentObject(player)
            .environmentObject(playlists)
        }
        .id(id)
    }

    /// Stable per-folder memory of the sub-folder last opened from it, so the
    /// browser (recreated on every navigation) can scroll back to it.
    private func openedChildBinding(_ id: String, _ path: String) -> Binding<String?> {
        let key = id + "\n" + path
        return Binding(
            get: { openedChild[key] },
            set: { openedChild[key] = $0 }
        )
    }

    /// "Locate File": switch to the track's source and open the folder that holds
    /// it, scrolling the file into view.
    private func locate(_ track: Track) {
        let folder = (track.path as NSString).deletingLastPathComponent
        sourcePaths[track.sourceID] = folderRoutes(sourceID: track.sourceID, folder: folder)
        locateFilePath = track.path
        pendingLocate = true
        selection = .source(track.sourceID)
    }

    /// Opens `folder` of a source in its browser (from a search result).
    private func openFolder(sourceID: String, folder: String) {
        sourcePaths[sourceID] = folderRoutes(sourceID: sourceID, folder: folder)
        locateFilePath = nil
        selection = .source(sourceID)
    }

    /// Builds the chain of folder routes leading down to `folder`.
    private func folderRoutes(sourceID: String, folder: String) -> [FolderRoute] {
        guard !folder.isEmpty else { return [] }
        var routes: [FolderRoute] = []
        var accumulated = ""
        for component in folder.split(separator: "/").map(String.init) {
            accumulated = accumulated.isEmpty ? component : accumulated + "/" + component
            routes.append(FolderRoute(sourceID: sourceID, path: accumulated, title: component))
        }
        return routes
    }

}

/// Presents the full player as a full-screen cover (iPad / Mac, so it covers the
/// whole screen) or a sheet (iPhone, keeping swipe-to-dismiss).
private struct PlayerPresentation<SheetContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let fullScreen: Bool
    @ViewBuilder var sheet: () -> SheetContent

    func body(content: Content) -> some View {
        if fullScreen {
            content   // 넓은 화면은 상세 영역 위 오버레이로 보여준다(ContentView.detail)
        } else {
            content.sheet(isPresented: $isPresented, content: sheet)
        }
    }
}

private struct PlaylistSidebarRow: View {
    let playlist: Playlist

    @EnvironmentObject private var playlists: PlaylistManager
    @State private var isDropTarget = false

    private var isFavorites: Bool { playlist.id == PlaylistManager.favoritesID }
    private var isPlayed: Bool { playlist.id == PlaylistManager.playedID }

    var body: some View {
        Label {
            Text(playlist.name)
            Text("\(playlist.entries.count)")
                .foregroundStyle(.secondary)
        } icon: {
            Image(systemName: isFavorites ? "star.fill" : isPlayed ? "clock.arrow.circlepath" : "music.note.list")
                .foregroundStyle(isFavorites ? Color.yellow : Color.accentColor)
        }
        .listRowBackground(isDropTarget ? Color.accentColor.opacity(0.15) : nil)
        .dropDestination(for: Track.self) { tracks, _ in
            for track in tracks {
                playlists.add(track, to: playlist.id)
            }
            return true
        } isTargeted: { isDropTarget = $0 }
        .contextMenu {
            if !PlaylistManager.isBuiltIn(playlist.id) {
                Button(role: .destructive) {
                    playlists.delete(playlist.id)
                } label: {
                    Label("Delete Playlist", systemImage: "trash")
                }
            }
        }
    }
}


/// 하단 재생 바를 보일지 정하는 작은 뷰. Apple Music 의 초당 갱신을 이 뷰만 받는다.
struct NowPlayingBarSlot: View {
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var appleMusic: AppleMusicHost
    var onTap: () -> Void
    var onShowQueue: () -> Void

    var body: some View {
        if player.currentTrack != nil || appleMusic.appleMusicActive {
            NowPlayingBar(onTap: onTap, onShowQueue: onShowQueue)
        }
    }
}
