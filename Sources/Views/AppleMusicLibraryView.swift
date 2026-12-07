import SwiftUI
import UIKit

/// iPad '보관함' 탭 — 리모컨(AllPlayerRemote)의 보관함과 같은 구성:
/// 분류 목록(플레이리스트·아티스트·앨범·곡·장르·작곡가·다운로드됨) + 외장하드(파일) + '최근 추가' 앨범 그리드.
/// 데이터는 이 iPad 의 Music 보관함에서 바로 읽고, 곡을 탭하면 이 iPad 에서 바로 재생한다.

// MARK: - 데이터

@MainActor
final class LocalLibraryStore: ObservableObject {
    @Published var lists: [LibraryRequest: LibraryListMessage] = [:]
    @Published var thumbs: [String: Data] = [:]
    private weak var host: AppleMusicHost?
    private var loading: Set<LibraryRequest> = []
    private var thumbPending: Set<String> = []

    func attach(_ host: AppleMusicHost) { self.host = host }

    func load(_ request: LibraryRequest, force: Bool = false) {
        guard let host, force || lists[request] == nil, !loading.contains(request) else { return }
        loading.insert(request)
        host.library.list(request) { [weak self] message in
            guard let self else { return }
            self.lists[request] = message
            self.loading.remove(request)
        }
    }

    func refresh(_ request: LibraryRequest) async {
        load(request, force: true)
        try? await Task.sleep(nanoseconds: 600_000_000)
    }

    func thumb(_ id: String) -> Data? { thumbs[id] }

    /// 화면에 보이는 행의 앨범아트를 한 번만 요청한다.
    func wantThumb(_ id: String) {
        guard let host, thumbs[id] == nil, !thumbPending.contains(id) else { return }
        thumbPending.insert(id)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let entries = host.library.thumbs(for: [id])
            DispatchQueue.main.async {
                guard let self else { return }
                if let data = entries.first?.jpeg { self.thumbs[id] = data }
            }
        }
    }
}

/// 상세(수록곡) 화면으로 이동하기 위한 값
struct LibCollectionRef: Hashable {
    var category: LibraryCategory
    var id: String
    var title: String
    var subtitle: String?
}

/// 플레이리스트 폴더 안으로 들어가기 위한 값
struct LibFolderRef: Hashable {
    var id: String
    var title: String
}

// MARK: - 최상위

struct AppleMusicLibraryView: View {
    /// '외장하드(파일)' 행을 눌렀을 때(파일 보관함 화면으로 간다)
    var onOpenFiles: () -> Void

    @EnvironmentObject private var appleMusic: AppleMusicHost
    @StateObject private var store = LocalLibraryStore()

    private static let categories: [(category: LibraryCategory, icon: String, title: String)] = [
        (.playlists, "music.note.list", "플레이리스트"),
        (.artistLibrary, "music.mic", "아티스트"),
        (.albumLibrary, "square.stack", "앨범"),
        (.songLibrary, "music.note", "곡"),
        (.genreLibrary, "guitars", "장르"),
        (.composerLibrary, "music.quarternote.3", "작곡가"),
        (.downloadedLibrary, "arrow.down.circle", "다운로드됨"),
    ]
    private let recent = LibraryRequest.homeRecent
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 16)]
    private static let pink = Color(red: 0.98, green: 0.17, blue: 0.33)

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Self.categories, id: \.category) { c in
                        NavigationLink(value: c.category) { row(c.icon, c.title) }
                            .buttonStyle(.plain)
                        Divider().padding(.leading, 58)
                    }
                    Button { Haptics.tap(); onOpenFiles() } label: { row("externaldrive.fill", "외장하드(파일)") }
                        .buttonStyle(.plain)
                    Divider().padding(.leading, 58)
                    recentSection
                }
            }
            .navigationTitle("보관함")
            .navigationBarTitleDisplayMode(.large)
            .refreshable { await store.refresh(recent) }
            .navigationDestination(for: LibraryCategory.self) { LibCategoryScreen(category: $0) }
            .navigationDestination(for: LibCollectionRef.self) { LibCollectionScreen(ref: $0) }
            .navigationDestination(for: LibFolderRef.self) { LibFolderScreen(ref: $0) }
        }
        .environmentObject(store)
        .onAppear {
            store.attach(appleMusic)
            store.load(recent)
        }
    }

    private func row(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 20)).foregroundStyle(Self.pink).frame(width: 30)
            Text(title).font(.title3)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var recentSection: some View {
        Text("최근 추가").font(.title2.weight(.bold))
            .padding(.horizontal, 20).padding(.top, 24).padding(.bottom, 12)
        if let list = store.lists[recent] {
            if let err = list.error {
                Text(err).font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 20)
            } else if list.items.isEmpty {
                Text("표시할 앨범이 없습니다.").font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 20)
            } else {
                LazyVGrid(columns: columns, spacing: 20) {
                    ForEach(list.items.prefix(20)) { item in
                        NavigationLink(value: LibCollectionRef(category: .albums, id: item.id,
                                                               title: item.title, subtitle: item.subtitle)) {
                            VStack(alignment: .leading, spacing: 6) {
                                LibArt(id: "L:" + item.id, fallbackID: item.id, side: nil, corner: 10)
                                    .aspectRatio(1, contentMode: .fit)
                                Text(item.title).font(.footnote.weight(.semibold)).lineLimit(1)
                                if let s = item.subtitle, !s.isEmpty {
                                    Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        } else {
            HStack(spacing: 10) {
                ProgressView()
                Text("최근 추가한 앨범을 불러오는 중…").font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
        }
    }
}

/// 앨범아트(없으면 음표). side 가 nil 이면 주어진 공간을 채운다.
private struct LibArt: View {
    @EnvironmentObject private var store: LocalLibraryStore
    let id: String
    var fallbackID: String? = nil
    var side: CGFloat?
    var corner: CGFloat = 6
    var icon = "music.note"

    var body: some View {
        let data = store.thumb(id) ?? fallbackID.flatMap { store.thumb($0) }
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color.secondary.opacity(0.15)
                    .overlay(Image(systemName: icon).font(.system(size: 22, weight: .thin)).foregroundStyle(.secondary))
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .task(id: id) {
            store.wantThumb(id)
            if let fallbackID { store.wantThumb(fallbackID) }
        }
    }
}

private func libFilter(_ items: [LibraryItem], _ query: String) -> [LibraryItem] {
    let q = query.trimmingCharacters(in: .whitespaces)
    guard !q.isEmpty else { return items }
    return items.filter {
        $0.title.localizedCaseInsensitiveContains(q) || ($0.subtitle?.localizedCaseInsensitiveContains(q) ?? false)
    }
}

private func libEntry(_ item: LibraryItem) -> QueueEntry {
    QueueEntry(id: item.id, title: item.title, artist: item.artistName, storeID: item.favoriteStoreID)
}

// MARK: - 분류 화면

private struct LibCategoryScreen: View {
    let category: LibraryCategory
    @EnvironmentObject private var store: LocalLibraryStore
    @EnvironmentObject private var appleMusic: AppleMusicHost
    @EnvironmentObject private var remoteServer: RemoteControlServer
    @EnvironmentObject private var player: AudioPlayer
    @State private var searchText = ""
    @State private var sort: LibrarySort

    init(category: LibraryCategory) {
        self.category = category
        let raw = UserDefaults.standard.string(forKey: "ipadLibrarySort.\(category.rawValue)") ?? ""
        _sort = State(initialValue: LibrarySort(rawValue: raw) ?? .title)
    }

    private var request: LibraryRequest {
        category == .playlists ? LibraryRequest(category: .playlists) : .browse(category, sort: sort)
    }

    private var actions: BrowseActions {
        BrowseActions(appleMusic: appleMusic, remoteServer: remoteServer, player: player)
    }

    var body: some View {
        Group {
            if let list = store.lists[request] {
                if let err = list.error {
                    placeholder(err)
                } else {
                    content(list)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(category.label)
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $searchText, prompt: "\(category.label) 검색")
        .toolbar {
            let options = LibrarySort.options(for: category)
            if !options.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("정렬", selection: Binding(get: { sort }, set: { setSort($0) })) {
                            ForEach(options) { Text($0.label(for: category)).tag($0) }
                        }
                    } label: { Image(systemName: "arrow.up.arrow.down") }
                }
            }
        }
        .onAppear { store.load(request) }
        .onChange(of: sort) { _, _ in store.load(request) }
        .refreshable { await store.refresh(request) }
    }

    private func setSort(_ new: LibrarySort) {
        sort = new
        UserDefaults.standard.set(new.rawValue, forKey: "ipadLibrarySort.\(category.rawValue)")
    }

    @ViewBuilder
    private func content(_ list: LibraryListMessage) -> some View {
        switch category {
        case .playlists:
            LibPlaylistTree(list: list, parentID: nil, searchText: searchText)
        case .songLibrary, .downloadedLibrary:
            let rows = libFilter(list.items, searchText)
            if rows.isEmpty { placeholder(searchText.isEmpty ? "표시할 곡이 없습니다." : "검색 결과가 없습니다.") } else {
                List(rows) { item in
                    LibSongRow(item: item, showNumber: false,
                               play: {
                                   actions.playNowOrReplace(entries: [libEntry(item)]) {
                                       actions.playLibrary(PlayLibraryRequest(category: category, collectionID: "all", itemID: item.id,
                                                                              sort: sort == .title ? nil : sort))
                                   }
                               })
                }
                .listStyle(.plain)
            }
        default:
            let rows = libFilter(list.items, searchText)
            if rows.isEmpty { placeholder(searchText.isEmpty ? "표시할 항목이 없습니다." : "검색 결과가 없습니다.") } else {
                List(rows) { item in
                    NavigationLink(value: LibCollectionRef(category: target, id: item.id, title: item.title, subtitle: item.subtitle)) {
                        HStack(spacing: 12) {
                            if category == .genreLibrary || category == .composerLibrary {
                                Image(systemName: category == .genreLibrary ? "guitars" : "music.quarternote.3")
                                    .frame(width: 44, height: 44).foregroundStyle(.secondary)
                            } else {
                                LibArt(id: item.id, side: 44, icon: category == .artistLibrary ? "music.mic" : "square.stack")
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).lineLimit(1)
                                if let s = item.subtitle, !s.isEmpty {
                                    Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    /// 행을 탭했을 때 열 상세의 분류 (앨범 → .albums, 나머지는 같은 분류)
    private var target: LibraryCategory { category == .albumLibrary ? .albums : category }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity).padding(32)
    }
}

// MARK: - 플레이리스트 트리

private struct LibPlaylistTree: View {
    let list: LibraryListMessage
    let parentID: String?
    let searchText: String

    private var rows: [LibraryItem] {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { return libFilter(list.items.filter { $0.isFolder != true }, q) }
        return list.items.filter { $0.parentID == parentID }
    }

    var body: some View {
        if rows.isEmpty {
            Text(searchText.isEmpty ? "표시할 플레이리스트가 없습니다." : "검색 결과가 없습니다.")
                .font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(rows) { item in
                if item.isFolder == true {
                    NavigationLink(value: LibFolderRef(id: item.id, title: item.title)) {
                        HStack(spacing: 12) {
                            LibArt(id: item.id, side: 44, icon: "folder")
                            Text(item.title).lineLimit(1)
                        }
                    }
                } else {
                    NavigationLink(value: LibCollectionRef(category: .playlists, id: item.id, title: item.title, subtitle: item.subtitle)) {
                        HStack(spacing: 12) {
                            LibArt(id: item.id, side: 44, icon: "music.note.list")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).lineLimit(1)
                                if let s = item.subtitle, !s.isEmpty {
                                    Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
    }
}

private struct LibFolderScreen: View {
    let ref: LibFolderRef
    @EnvironmentObject private var store: LocalLibraryStore
    @State private var searchText = ""
    private let request = LibraryRequest(category: .playlists)

    var body: some View {
        Group {
            if let list = store.lists[request] {
                LibPlaylistTree(list: list, parentID: ref.id, searchText: searchText)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(ref.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "플레이리스트 검색")
        .onAppear { store.load(request) }
    }
}

// MARK: - 상세(수록곡) 화면

private struct LibCollectionScreen: View {
    let ref: LibCollectionRef
    @EnvironmentObject private var store: LocalLibraryStore
    @EnvironmentObject private var appleMusic: AppleMusicHost
    @EnvironmentObject private var remoteServer: RemoteControlServer
    @EnvironmentObject private var player: AudioPlayer
    @State private var searchText = ""
    /// 사용자 지정 순서(곡 ID 목록). 비어 있으면 기본 순서. 기기에 저장한다.
    @State private var order: [String] = []
    @State private var editMode: EditMode = .inactive
    private var orderKey: String { "libOrder.\(ref.category.rawValue).\(ref.id)" }

    private var request: LibraryRequest { LibraryRequest(category: ref.category, collectionID: ref.id) }
    private var actions: BrowseActions {
        BrowseActions(appleMusic: appleMusic, remoteServer: remoteServer, player: player)
    }
    /// 사용자 지정 순서를 적용한 목록(재생도 이 순서를 따른다)
    private var items: [LibraryItem] {
        CustomOrder.apply(store.lists[request]?.items ?? [], order: order, id: { $0.id })
    }
    private var showNumbers: Bool { ref.category == .albums && order.isEmpty }
    private var searching: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let list = store.lists[request] {
                if let err = list.error {
                    Text(err).font(.subheadline).foregroundStyle(.secondary).padding(32)
                    Spacer(minLength: 0)
                } else {
                    let rows = libFilter(items, searchText)
                    List {
                        ForEach(rows) { item in
                            LibSongRow(item: item, showNumber: showNumbers, play: { playFrom(item) })
                        }
                        .onMove(perform: searching ? nil : moveRows)
                    }
                    .listStyle(.plain)
                    .environment(\.editMode, $editMode)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(ref.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "곡 검색")
        .onAppear {
            order = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
            store.load(request)
        }
        .refreshable { await store.refresh(request) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                    } label: {
                        Label(editMode.isEditing ? "순서 편집 끝내기" : "내 순서로 정렬(끌어서 이동)", systemImage: "arrow.up.arrow.down")
                    }
                    .disabled(items.isEmpty || searching)
                    if !order.isEmpty {
                        Button(role: .destructive) { saveOrder([]) } label: {
                            Label("기본 순서로 되돌리기", systemImage: "arrow.counterclockwise")
                        }
                    }
                } label: { Image(systemName: order.isEmpty ? "ellipsis.circle" : "ellipsis.circle.fill") }
            }
        }
    }

    private func saveOrder(_ ids: [String]) {
        order = ids
        if ids.isEmpty { UserDefaults.standard.removeObject(forKey: orderKey) }
        else { UserDefaults.standard.set(ids, forKey: orderKey) }
    }

    private func moveRows(from source: IndexSet, to destination: Int) {
        var ids = items.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        saveOrder(ids)
    }

    private var header: some View {
        HStack(spacing: 14) {
            LibArt(id: "L:" + ref.id, fallbackID: ref.id, side: 96, corner: 12)
            VStack(alignment: .leading, spacing: 4) {
                Text(ref.title).font(.title3.weight(.bold)).lineLimit(2)
                if let s = ref.subtitle, !s.isEmpty { Text(s).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                HStack(spacing: 10) {
                    headerButton("재생", "play.fill") { playAll(shuffle: false) }
                    headerButton("셔플", "shuffle") { playAll(shuffle: true) }
                }
                .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private func headerButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button { Haptics.tap(); action() } label: {
            Label(title, systemImage: icon).font(.callout.weight(.semibold))
                .padding(.vertical, 8).padding(.horizontal, 16)
                .background(Color.accentColor.opacity(0.15), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(items.isEmpty)
    }

    private var loadedFully: Bool {
        guard let list = store.lists[request] else { return false }
        return !list.items.isEmpty && list.items.count >= list.totalCount
            && !list.items.contains(where: { $0.isFolder == true })
    }

    private func playAll(shuffle: Bool) {
        if actions.hasPlayingQueue, loadedFully {
            var entries = items.map(libEntry)
            if shuffle { entries.shuffle() }
            actions.playEntriesNow(entries)
            return
        }
        actions.playLibrary(PlayLibraryRequest(category: ref.category, collectionID: ref.id, shuffle: shuffle,
                                               orderedIDs: order.isEmpty ? nil : order))
    }

    private func playFrom(_ item: LibraryItem) {
        if actions.hasPlayingQueue, loadedFully, let start = items.firstIndex(where: { $0.id == item.id }) {
            actions.playEntriesNow(Array(items[start...]).map(libEntry))
            return
        }
        actions.playLibrary(PlayLibraryRequest(category: ref.category, collectionID: ref.id, itemID: item.id,
                                               orderedIDs: order.isEmpty ? nil : order))
    }
}

/// 곡 행: [번호/앨범아트] 제목·부제 · 길이 · ⋯(다음에 재생 / 대기열에 추가)
private struct LibSongRow: View {
    let item: LibraryItem
    let showNumber: Bool
    let play: () -> Void
    @EnvironmentObject private var appleMusic: AppleMusicHost
    @EnvironmentObject private var remoteServer: RemoteControlServer
    @EnvironmentObject private var player: AudioPlayer
    @EnvironmentObject private var store: LocalLibraryStore
    @State private var toast: String?

    private var playlistsRequest: LibraryRequest { LibraryRequest(category: .playlists) }
    /// 곡을 담을 수 있는 플레이리스트(폴더 제외)
    private var playlists: [LibraryItem] {
        (store.lists[playlistsRequest]?.items ?? []).filter { $0.isFolder != true }
    }

    var body: some View {
        HStack(spacing: 12) {
            Button { Haptics.tap(); play() } label: {
                HStack(spacing: 12) {
                    if showNumber, let n = item.number {
                        Text("\(n)").font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(width: 28)
                    } else {
                        LibArt(id: item.id, side: 44)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).lineLimit(1)
                        if let s = item.subtitle, !s.isEmpty {
                            Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if let d = item.duration, d > 0 {
                        Text(timeText(d)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Menu {
                Button { Haptics.tap(); play() } label: { Label("지금 재생", systemImage: "play.fill") }
                Button { enqueue(next: true) } label: {
                    Label("다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
                Button { enqueue(next: false) } label: {
                    Label("대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward")
                }
                Divider()
                if let sid = item.favoriteStoreID {
                    let loved = appleMusic.uiIsFavorite(sid)
                    Button { Haptics.tap(); appleMusic.uiToggleFavorite(storeID: sid, title: item.title) } label: {
                        Label(loved ? "즐겨찾기 해제" : "즐겨찾기에 추가", systemImage: loved ? "star.slash" : "star")
                    }
                }
                if let albumID = item.albumID, !albumID.isEmpty {
                    NavigationLink(value: LibCollectionRef(category: .albums, id: albumID,
                                                           title: item.albumTitle ?? "앨범", subtitle: item.artistName)) {
                        Label("앨범 전체 보기", systemImage: "square.stack")
                    }
                }
                Menu {
                    if playlists.isEmpty {
                        Text("플레이리스트가 없습니다")
                    }
                    ForEach(playlists) { list in
                        Button(list.title) { addToPlaylist(list) }
                    }
                } label: { Label("플레이리스트에 추가", systemImage: "music.note.list") }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 36, height: 40).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .onAppear { store.load(playlistsRequest) }
    }

    private func addToPlaylist(_ list: LibraryItem) {
        Haptics.tap()
        appleMusic.library.addToPlaylist(itemID: item.id, playlistID: list.id, storeID: item.storeID) { ok in
            Haptics.tap()
            AppLog.shared.add("보관함", ok ? "‘\(item.title)’을(를) ‘\(list.title)’에 추가함" : "‘\(list.title)’에 추가하지 못함")
        }
    }

    private func enqueue(next: Bool) {
        Haptics.tap()
        remoteServer.chainAdd([RemoteChainItem(id: "", music: RemoteChainMusic(id: item.id, title: item.title,
                                                                              artist: item.artistName, storeID: item.favoriteStoreID))],
                              next: next)
    }

    private func timeText(_ d: Double) -> String {
        let s = Int(d.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

extension BrowseActions {
    /// 듣던 곡이 있으면 지우지 않고 앞에 끼워 넣고, 없으면 replace 동작을 한다.
    func playNowOrReplace(entries: [QueueEntry], replace: () -> Void) {
        if hasPlayingQueue { playEntriesNow(entries) } else { replace() }
    }
}
