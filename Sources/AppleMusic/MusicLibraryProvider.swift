import Foundation
import MediaPlayer
import UIKit

/// 플레이어(아이패드) 측: 기기의 음악 라이브러리(MPMediaQuery)를 읽어 목록을 만들고,
/// 리모컨이 고른 항목을 systemMusicPlayer 큐로 재생한다.
///
/// 현재 앨범 목차는 ① 라이브러리 앨범 ID → ② 라이브러리 앨범 제목 → ③ Apple Music 카탈로그(iTunes API)
/// 순서로 찾는다. 스트리밍(라이브러리에 없는) 곡도 ③으로 목차를 받아오고 store ID 로 재생한다.
final class MusicLibraryProvider {

    /// 한 번에 보내는 최대 항목 수(네트워크 패킷 크기 제한용)
    static let maxItems = 10000
    /// 카탈로그 항목/컬렉션 ID 접두어
    static let storePrefix = QueueLogic.storePrefix

    /// 라이브러리 밖 곡(Classical 등) 처리를 위한 현재 곡 정보(제목/아티스트/앨범)
    var nowPlayingHint: (() -> NowPlayingMessage?)?

    private let queue = DispatchQueue(label: "com.mrnoh99.phonetopad.library", qos: .userInitiated)
    /// 전체 목록(앨범·아티스트·곡·플레이리스트 등) 만들기 전용 — 한 줄로만 처리하면 무거운 목록 하나가
    /// 뒤의 가벼운 요청(예: 플레이리스트 0.1초짜리)을 몇십 초 막으므로 동시에 처리한다.
    private let heavyQueue = DispatchQueue(label: "com.mrnoh99.phonetopad.library.heavy", qos: .utility,
                                           attributes: .concurrent)
    /// 전체 목록 결과 캐시: 보관함이 바뀌지 않았으면(마지막 수정 시각이 같으면) 다시 계산하지 않는다.
    private var listCache: [LibraryRequest: (stamp: Date, at: Date, message: LibraryListMessage)] = [:]
    /// 뒤에서 새로 계산하는 중인 요청(같은 요청을 중복해서 계산하지 않도록)
    private var refreshing: Set<LibraryRequest> = []
    private let listCacheLock = NSLock()

    private func cachedList(_ request: LibraryRequest, stamp: Date) -> LibraryListMessage? {
        listCacheLock.lock(); defer { listCacheLock.unlock() }
        guard let hit = listCache[request], hit.stamp == stamp else { return nil }
        return hit.message
    }

    private func storeList(_ request: LibraryRequest, stamp: Date, _ message: LibraryListMessage) {
        listCacheLock.lock(); defer { listCacheLock.unlock() }
        if listCache.count > 16 { listCache.removeAll() }
        listCache[request] = (stamp, Date(), message)
    }

    /// 보관함이 바뀌어 낡았더라도 maxAge 초 안에 만든 결과면 돌려준다.
    private func staleList(_ request: LibraryRequest, maxAge: TimeInterval) -> LibraryListMessage? {
        listCacheLock.lock(); defer { listCacheLock.unlock() }
        guard let hit = listCache[request], Date().timeIntervalSince(hit.at) < maxAge else { return nil }
        return hit.message
    }

    private func beginRefresh(_ request: LibraryRequest) -> Bool {
        listCacheLock.lock(); defer { listCacheLock.unlock() }
        return refreshing.insert(request).inserted
    }

    private func endRefresh(_ request: LibraryRequest) {
        listCacheLock.lock(); defer { listCacheLock.unlock() }
        refreshing.remove(request)
    }
    private var player: MPMusicPlayerController { .systemMusicPlayer }

    /// 리모컨에서 마지막으로 재생한 플레이리스트(현재 플레이리스트 찾기에 우선 사용)
    private var lastPlayedPlaylistID: UInt64?
    /// 이 앱이 시작/조작한 재생 대기열(시스템 큐는 읽을 수 없어 앱이 직접 기록). 변경 시 onQueueChanged.
    private(set) var managedQueue: [QueueEntry] = [] {
        didSet {
            guard oldValue != managedQueue else { return }
            managedQueueSetAt = Date()
            onQueueChanged?()
        }
    }
    private var managedQueueSetAt = Date.distantPast

    /// 이 앱이 관리하는 대기열에서 지금 곡 뒤에 남은 곡이 있는가. 지금 곡을 대기열에서 못 찾으면(순서를 모름) true.
    var hasMoreAfterCurrent: Bool {
        guard let cur = player.nowPlayingItem else { return true }
        let store = cur.playbackStoreID
        let current = QueueLogic.Current(itemID: String(cur.persistentID),
                                         storeID: (store.isEmpty || store == "0") ? nil : store)
        guard let i = QueueLogic.index(of: current, in: managedQueue) else { return true }
        return i + 1 < managedQueue.count
    }

    /// 사용자가 Music 앱 등에서 직접 다른 곡을 재생하면, 앱이 기록해 둔 큐는 낡은 정보다 — 비운다.
    /// 지금 곡이 기록된 큐에 없으면 '앱이 만든 재생이 아니다'. (큐를 막 만든 직후에는 이전 곡이 잠깐 남아 있을 수 있어 4초 유예)
    func invalidateQueueIfForeign(itemID: String?, storeID: String?) {
        let cur = QueueLogic.Current(itemID: itemID, storeID: storeID)
        guard QueueLogic.isForeign(entries: managedQueue, cur: cur,
                                   age: Date().timeIntervalSince(managedQueueSetAt)) else { return }
        managedQueue = []
    }
    var onQueueChanged: (() -> Void)?
    /// 카탈로그 앨범 ID → 수록곡 store ID (재생용 캐시)
    private var catalogAlbumTracks: [String: [String]] = [:]

    // MARK: - 목록

    /// 메인 스레드에서 호출. 백그라운드에서 목록을 만들고 메인 스레드에서 completion 을 부른다.
    func list(_ request: LibraryRequest, completion: @escaping (LibraryListMessage) -> Void) {
        let build = AppInfo.build
        let finish: (LibraryListMessage) -> Void = { msg in
            var msg = msg
            msg.playerBuild = build
            DispatchQueue.main.async { completion(msg) }
        }
        let status = MPMediaLibrary.authorizationStatus()
        guard status == .authorized else {
            let reason = status == .notDetermined
                ? "아이패드에서 미디어 라이브러리 접근 권한을 허용해 주세요."
                : "아이패드 설정 › PhoneToPad › 미디어 및 Apple Music 접근을 허용해 주세요."
            finish(LibraryListMessage(request: request, items: [], totalCount: 0, error: reason))
            return
        }

        if request.current == true {
            // systemMusicPlayer 는 메인 스레드에서 읽는다.
            let hint = nowPlayingHint?()
            var item = player.nowPlayingItem
            // Classical 등 다른 앱 재생 중이면 systemMusicPlayer 의 곡이 다를 수 있다 → 그땐 무시
            if let h = hint, !h.title.isEmpty, let t = item?.title, t != h.title { item = nil }
            let snapshot = CurrentSnapshot(item: item,
                                           queueIndex: player.indexOfNowPlayingItem,
                                           shuffled: player.shuffleMode != .off,
                                           hint: hint,
                                           lastPlaylistID: lastPlayedPlaylistID)
            switch request.category {
            case .albums:
                queue.async { [weak self] in self?.currentAlbum(request, snapshot, finish: finish) }
            case .playlists:
                queue.async { [weak self] in
                    guard let self else { return }
                    finish(self.currentPlaylist(request, snapshot))
                }
            default:
                finish(self.message(request, []))   // 전체 목록 분류에는 '현재' 개념이 없다
            }
            return
        }

        if let cid = request.collectionID, cid.hasPrefix(Self.storePrefix) {
            // 카탈로그 앨범 목차 재요청
            let albumID = String(cid.dropFirst(Self.storePrefix.count))
            Task { [weak self] in
                guard let self else { return }
                let r = await self.catalogAlbum(collectionID: albumID)
                finish(self.catalogMessage(request, r))
            }
            return
        }

        // 전체 목록은 보관함이 그대로면 저장해 둔 결과를 바로 돌려주고, 아니면 만들어서 저장한다.
        let cacheable = request.collectionID == nil
        let stamp = MPMediaLibrary.default().lastModifiedDate
        if cacheable, let hit = cachedList(request, stamp: stamp) {
            AppLog.shared.add("목록", "\(request.category.rawValue) 캐시 사용")
            finish(hit)
            return
        }
        // '최근 추가'(곡 전체를 훑느라 13초)는 보관함이 조금 바뀌었다고(즐겨찾기만 눌러도 수정 시각이 바뀐다) 매번 기다리지 않는다:
        // 30분 안의 이전 결과를 바로 돌려주고, 뒤에서 새로 계산해 다음 요청에 반영한다.
        if cacheable, request.sort == .recent, let stale = staleList(request, maxAge: 1800) {
            AppLog.shared.add("목록", "\(request.category.rawValue) 이전 결과 사용 — 뒤에서 갱신")
            finish(stale)
            if beginRefresh(request) {
                heavyQueue.async { [weak self] in
                    guard let self else { return }
                    let result = self.buildList(request)
                    if result.error == nil { self.storeList(request, stamp: stamp, result) }
                    self.endRefresh(request)
                }
            }
            return
        }
        heavyQueue.async { [weak self] in
            guard let self else { return }
            let result = self.buildList(request)
            if cacheable, result.error == nil { self.storeList(request, stamp: stamp, result) }
            finish(result)
        }
    }

    private struct CurrentSnapshot {
        var item: MPMediaItem?
        var queueIndex: Int
        var shuffled: Bool
        var hint: NowPlayingMessage?
        var lastPlaylistID: UInt64?

        var title: String { item?.title ?? hint?.title ?? "" }
        var artist: String { item?.artist ?? hint?.artist ?? "" }
        var album: String { item?.albumTitle ?? hint?.album ?? "" }
    }

    private func buildList(_ request: LibraryRequest) -> LibraryListMessage {
        var all: [LibraryItem]
        if let cid = request.collectionID {
            let inAlbum = request.category == .albums
            var items = collectionItems(category: request.category, id: cid) ?? []
            // 상세 화면에서 고른 정렬(없으면 원래 순서). 앨범은 트랙 순서가 정해져 있어 적용하지 않는다.
            if let sort = request.sort, request.category != .albums { items = sortItems(items, by: sort) }
            all = items.map { songItem($0, inAlbum: inAlbum) }
        } else {
            switch request.category {
            case .playlists: all = playlistTree()
            case .albums:    all = []      // 앨범은 current 또는 collectionID 로 요청
            case .albumLibrary:  all = albumLibraryItems(sort: request.sort ?? .title)
            case .artistLibrary: all = artistLibraryItems(sort: request.sort ?? .title)
            case .songLibrary:   all = songLibraryItems(sort: request.sort ?? .title)
            case .genreLibrary:  all = genreLibraryItems()
            case .composerLibrary: all = composerLibraryItems()
            case .downloadedLibrary: all = songLibraryItems(sort: request.sort ?? .title, downloadedOnly: true)
            }
        }
        return message(request, all)
    }

    private func message(_ request: LibraryRequest, _ items: [LibraryItem],
                         collectionID: String? = nil, title: String? = nil, subtitle: String? = nil,
                         error: String? = nil, detail: String? = nil) -> LibraryListMessage {
        let total = items.count
        // 요청이 개수를 제한했으면 앞에서부터 그만큼만 (totalCount 는 전체 개수 그대로)
        let limited = request.limit.map { Array(items.prefix($0)) } ?? items
        let capped = limited.count > Self.maxItems ? Array(limited.prefix(Self.maxItems)) : limited
        return LibraryListMessage(request: request, items: capped, totalCount: total, error: error,
                                  collectionID: collectionID, collectionTitle: title, collectionSubtitle: subtitle,
                                  detail: detail)
    }

    /// 진단 기록 (비동기 단계 사이에서 공유)
    private final class Trace {
        var lines: [String] = []
        func add(_ s: String) { lines.append(s) }
        var text: String { lines.joined(separator: "\n") }
    }

    /// 전체 플레이리스트 + 폴더. Apple Music 의 폴더 구조(parentID)를 그대로 싣는다.
    /// 폴더/상위 정보는 공개 상수가 없어 MPMediaPlaylist 의 "isFolder" / "parentPersistentID" 속성을 읽는다.
    private func playlistTree() -> [LibraryItem] {
        let all = allPlaylists()
        return all.map { pl in
            let isFolder = Self.isFolder(pl)
            let parent = (pl.value(forProperty: "parentPersistentID") as? NSNumber)?.uint64Value ?? 0
            return LibraryItem(id: String(pl.persistentID),
                               title: pl.name ?? (isFolder ? "이름 없는 폴더" : "이름 없는 플레이리스트"),
                               subtitle: isFolder ? nil : "\(pl.count)곡",
                               count: pl.count,
                               isFolder: isFolder ? true : nil,
                               parentID: parent != 0 ? String(parent) : nil,
                               artworkJPEG: nil)   // 썸네일은 화면에 보일 때 requestThumbs 로 지연 전송
        }
    }

    private func allPlaylists() -> [MPMediaPlaylist] {
        (MPMediaQuery.playlists().collections ?? []).compactMap { $0 as? MPMediaPlaylist }
    }

    private static func isFolder(_ pl: MPMediaPlaylist) -> Bool {
        (pl.value(forProperty: "isFolder") as? NSNumber)?.boolValue ?? false
    }

    /// 목록 표시용 작은 앨범아트 썸네일(payload 최소화)
    private static func thumb(_ item: MPMediaItem?, size: CGFloat = 72, quality: CGFloat = 0.55) -> Data? {
        guard let art = item?.artwork,
              let img = art.image(at: CGSize(width: size, height: size)) else { return nil }
        return img.jpegData(compressionQuality: quality)
    }

    /// 지연 요청된 썸네일 생성 (플레이리스트/폴더/곡 ID). 백그라운드에서 호출.
    func thumbs(for ids: [String]) -> [ThumbEntry] {
        let lists = allPlaylists()
        return ids.map { id in
            // "L:<ID>" 는 앨범 화면 머리·최근 추가 카드의 큰 앨범아트(400px) — 목록 썸네일(72px)은 확대하면 흐리다
            let large = id.hasPrefix("L:")
            let rawID = large ? String(id.dropFirst(2)) : id
            guard let pid = UInt64(rawID) else { return ThumbEntry(id: id, jpeg: nil) }
            if let pl = lists.first(where: { $0.persistentID == pid }) {
                if Self.isFolder(pl) {
                    let kids = lists.filter {
                        !Self.isFolder($0) &&
                        (($0.value(forProperty: "parentPersistentID") as? NSNumber)?.uint64Value ?? 0) == pl.persistentID
                    }
                    return ThumbEntry(id: id, jpeg: Self.mosaic(kids.prefix(4).map { $0.representativeItem }))
                }
                return ThumbEntry(id: id, jpeg: Self.thumb(pl.representativeItem))
            }
            func firstItem(_ property: String) -> MPMediaItem? {
                let q = MPMediaQuery.songs()
                q.addFilterPredicate(MPMediaPropertyPredicate(value: pid, forProperty: property))
                return q.items?.first
            }
            let item = firstItem(MPMediaItemPropertyPersistentID)
                ?? firstItem(MPMediaItemPropertyAlbumPersistentID)
                ?? firstItem(MPMediaItemPropertyArtistPersistentID)
            return large ? ThumbEntry(id: id, jpeg: Self.thumb(item, size: 400, quality: 0.7))
                         : ThumbEntry(id: id, jpeg: Self.thumb(item))
        }
    }

    /// 폴더용 2×2 모자이크 썸네일
    private static func mosaic(_ items: [MPMediaItem?], size: CGFloat = 80) -> Data? {
        let imgs = items.compactMap { $0?.artwork?.image(at: CGSize(width: size / 2, height: size / 2)) }
        guard !imgs.isEmpty else { return nil }
        let s = CGSize(width: size, height: size)
        let img = UIGraphicsImageRenderer(size: s).image { _ in
            UIColor(white: 0.1, alpha: 1).setFill()
            UIRectFill(CGRect(origin: .zero, size: s))
            if imgs.count == 1 {
                imgs[0].draw(in: CGRect(origin: .zero, size: s))
            } else {
                let h = size / 2
                let rects = [CGRect(x: 0, y: 0, width: h, height: h),
                             CGRect(x: h, y: 0, width: h, height: h),
                             CGRect(x: 0, y: h, width: h, height: h),
                             CGRect(x: h, y: h, width: h, height: h)]
                for (i, im) in imgs.prefix(4).enumerated() { im.draw(in: rects[i]) }
            }
        }
        return img.jpegData(compressionQuality: 0.6)
    }

    private func songItem(_ item: MPMediaItem, inAlbum: Bool) -> LibraryItem {
        let artist = item.artist ?? ""
        let albumTitle = item.albumTitle
        let sub = inAlbum ? artist
            : [artist, albumTitle ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        let albumPID = item.albumPersistentID
        return LibraryItem(id: String(item.persistentID),
                           title: item.title ?? "알 수 없는 곡",
                           subtitle: sub.isEmpty ? nil : sub,
                           duration: item.playbackDuration > 0 ? item.playbackDuration : nil,
                           number: inAlbum && item.albumTrackNumber > 0 ? item.albumTrackNumber : nil,
                           artworkJPEG: nil,   // 지연 로딩
                           albumID: albumPID != 0 ? String(albumPID) : nil,
                           albumTitle: albumTitle,
                           storeID: (item.playbackStoreID.isEmpty || item.playbackStoreID == "0") ? nil : item.playbackStoreID)
    }

    /// 플레이리스트/앨범의 수록곡 (라이브러리)
    /// 목록으로 보낸 곡들(곡 번호 → 곡). 플레이리스트에만 있고 보관함에는 없는 곡은 전체 곡 질의로 찾을 수 없어서 따로 기억한다.
    private var knownItems: [UInt64: MPMediaItem] = [:]
    private let knownItemsLock = NSLock()

    private func remember(_ items: [MPMediaItem]) {
        knownItemsLock.lock(); defer { knownItemsLock.unlock() }
        for item in items { knownItems[item.persistentID] = item }
    }

    /// 곡 번호로 곡을 찾는다: 보관함 전체 곡에서, 없으면 목록으로 보낸 곡에서.
    private func resolveSong(_ pid: UInt64) -> MPMediaItem? {
        let q = MPMediaQuery.songs()
        q.addFilterPredicate(MPMediaPropertyPredicate(value: pid, forProperty: MPMediaItemPropertyPersistentID))
        if let item = q.items?.first { return item }
        knownItemsLock.lock(); defer { knownItemsLock.unlock() }
        return knownItems[pid]
    }

    private func collectionItems(category: LibraryCategory, id: String) -> [MPMediaItem]? {
        let items = collectionItemsUnremembered(category: category, id: id)
        if category == .playlists, let items { remember(items) }   // 플레이리스트 곡만 따로 기억하면 충분하다(나머지는 보관함 곡)
        return items
    }

    private func collectionItemsUnremembered(category: LibraryCategory, id: String) -> [MPMediaItem]? {
        if category == .songLibrary { return sortedLibrarySongs() }   // id 는 "all"
        guard let pid = UInt64(id) else { return nil }
        switch category {
        case .artistLibrary:
            let q = MPMediaQuery.songs()
            q.addFilterPredicate(MPMediaPropertyPredicate(value: NSNumber(value: pid),
                                                          forProperty: MPMediaItemPropertyArtistPersistentID))
            return (q.items ?? []).sorted {
                ($0.albumTitle ?? "", $0.discNumber, $0.albumTrackNumber)
                    < ($1.albumTitle ?? "", $1.discNumber, $1.albumTrackNumber)
            }
        case .genreLibrary:
            return songs(matching: MPMediaItemPropertyGenrePersistentID, value: pid).sorted {
                ($0.artist ?? "", $0.albumTitle ?? "", $0.discNumber, $0.albumTrackNumber)
                    < ($1.artist ?? "", $1.albumTitle ?? "", $1.discNumber, $1.albumTrackNumber)
            }
        case .composerLibrary:
            return songs(matching: MPMediaItemPropertyComposerPersistentID, value: pid).sorted {
                ($0.albumTitle ?? "", $0.discNumber, $0.albumTrackNumber)
                    < ($1.albumTitle ?? "", $1.discNumber, $1.albumTrackNumber)
            }
        case .albumLibrary, .songLibrary, .downloadedLibrary:
            return nil
        case .playlists:
            return playlist(id: pid)?.items
        case .albums:
            return albumItems(predicate: MPMediaPropertyPredicate(value: NSNumber(value: pid),
                                                                  forProperty: MPMediaItemPropertyAlbumPersistentID))
        }
    }

    private func playlist(id: UInt64) -> MPMediaPlaylist? {
        let q = MPMediaQuery.playlists()
        q.addFilterPredicate(MPMediaPropertyPredicate(value: NSNumber(value: id),
                                                      forProperty: MPMediaPlaylistPropertyPersistentID))
        return q.collections?.first as? MPMediaPlaylist
    }

    private func albumItems(predicate: MPMediaPropertyPredicate) -> [MPMediaItem] {
        let q = MPMediaQuery.songs()
        q.addFilterPredicate(predicate)
        return (q.items ?? []).sorted {
            ($0.discNumber, $0.albumTrackNumber) < ($1.discNumber, $1.albumTrackNumber)
        }
    }

    // MARK: - 보관함 전체 목록 (앨범 · 아티스트 · 곡)

    /// 전체 앨범(제목순). 썸네일은 화면에 보일 때 따로 받는다.
    /// 그룹(앨범/아티스트)별 가장 최근 추가일 — 곡 전체를 한 번만 훑어 구한다.
    /// 그룹마다 곡 목록을 따로 조회하던 방식(앨범 3400개에서 18~21초)보다 훨씬 빠르다.
    private func recentGroups(groupProperty: String)
        -> [(id: UInt64, item: MPMediaItem, added: Date, count: Int)] {
        var best: [UInt64: (item: MPMediaItem, added: Date, count: Int)] = [:]
        for song in MPMediaQuery.songs().items ?? [] {
            // 속성을 하나씩 읽으면 곡마다 보관함 조회가 두 번 일어나므로, 한 번에 읽는다(곡 수만 번 반복되는 비용)
            var gid: UInt64 = 0
            var added = Date.distantPast
            song.enumerateValues(forProperties: [groupProperty, MPMediaItemPropertyDateAdded]) { property, value, _ in
                if property == groupProperty { gid = (value as? NSNumber)?.uint64Value ?? 0 }
                else if property == MPMediaItemPropertyDateAdded { added = (value as? Date) ?? .distantPast }
            }
            guard gid != 0 else { continue }
            if var current = best[gid] {
                current.count += 1
                if added > current.added { current.added = added; current.item = song }
                best[gid] = current
            } else {
                best[gid] = (song, added, 1)
            }
        }
        return best.map { (id: $0.key, item: $0.value.item, added: $0.value.added, count: $0.value.count) }
            .sorted { $0.added > $1.added }
    }

    /// 앨범은 기본이 제목순. 아티스트순 / 최근 추가순(앨범 안 곡 중 가장 최근에 추가된 날짜)도 지원.
    private func albumLibraryItems(sort: LibrarySort = .title) -> [LibraryItem] {
        if sort == .recent {
            return recentGroups(groupProperty: MPMediaItemPropertyAlbumPersistentID).map { g in
                LibraryItem(id: String(g.id), title: g.item.albumTitle ?? "알 수 없는 앨범",
                            subtitle: g.item.albumArtist ?? g.item.artist, count: g.count)
            }
        }
        let built: [(item: LibraryItem, added: Date)] = (MPMediaQuery.albums().collections ?? []).compactMap { c in
            guard let rep = c.representativeItem, rep.albumPersistentID != 0 else { return nil }
            let item = LibraryItem(id: String(rep.albumPersistentID),
                                   title: rep.albumTitle ?? "알 수 없는 앨범",
                                   subtitle: rep.albumArtist ?? rep.artist,
                                   count: c.count)
            let added = sort == .recent ? (c.items.map { $0.dateAdded }.max() ?? .distantPast) : .distantPast
            return (item, added)
        }
        switch sort {
        case .title:
            return built.map { $0.item }
        case .artist:
            return built.sorted {
                let a = $0.item.subtitle ?? "", b = $1.item.subtitle ?? ""
                let c = a.localizedStandardCompare(b)
                return c != .orderedSame ? c == .orderedAscending
                    : $0.item.title.localizedStandardCompare($1.item.title) == .orderedAscending
            }.map { $0.item }
        case .recent:
            return built.sorted { $0.added > $1.added }.map { $0.item }
        case .reversed:
            return built.reversed().map { $0.item }
        }
    }

    /// 전체 아티스트
    /// 아티스트는 기본이 이름순. 최근 추가순(아티스트의 곡 중 가장 최근에 추가된 날짜)도 지원.
    private func artistLibraryItems(sort: LibrarySort = .title) -> [LibraryItem] {
        if sort == .recent {
            return recentGroups(groupProperty: MPMediaItemPropertyArtistPersistentID).map { g in
                LibraryItem(id: String(g.id), title: g.item.artist ?? "알 수 없는 아티스트",
                            subtitle: "\(g.count)곡", count: g.count)
            }
        }
        let built: [(item: LibraryItem, added: Date)] = (MPMediaQuery.artists().collections ?? []).compactMap { c in
            guard let rep = c.representativeItem, rep.artistPersistentID != 0 else { return nil }
            let item = LibraryItem(id: String(rep.artistPersistentID),
                                   title: rep.artist ?? "알 수 없는 아티스트",
                                   subtitle: "\(c.count)곡",
                                   count: c.count)
            let added = sort == .recent ? (c.items.map { $0.dateAdded }.max() ?? .distantPast) : .distantPast
            return (item, added)
        }
        return sort == .recent ? built.sorted { $0.added > $1.added }.map { $0.item } : built.map { $0.item }
    }

    /// 속성(장르·작곡가 ID 등)이 같은 곡들
    private func songs(matching property: String, value: UInt64) -> [MPMediaItem] {
        let q = MPMediaQuery.songs()
        q.addFilterPredicate(MPMediaPropertyPredicate(value: NSNumber(value: value), forProperty: property))
        return q.items ?? []
    }

    /// 전체 장르 (곡 수 표시). 장르는 이름만 보여 주므로 썸네일은 만들지 않는다.
    private func genreLibraryItems() -> [LibraryItem] {
        let result: [LibraryItem] = (MPMediaQuery.genres().collections ?? []).compactMap { c in
            guard let rep = c.representativeItem, rep.genrePersistentID != 0 else { return nil }
            return LibraryItem(id: String(rep.genrePersistentID),
                               title: (rep.genre?.isEmpty == false ? rep.genre : nil) ?? "기타",
                               subtitle: "\(c.count)곡", count: c.count)
        }
        AppLog.shared.add("목록", "장르 \(result.count)개")   // 아이패드 로그에서 목록이 만들어졌는지 확인용
        return result
    }

    /// 전체 작곡가 (곡 수 표시)
    private func composerLibraryItems() -> [LibraryItem] {
        let result: [LibraryItem] = (MPMediaQuery.composers().collections ?? []).compactMap { c in
            guard let rep = c.representativeItem, rep.composerPersistentID != 0,
                  let name = rep.composer, !name.isEmpty else { return nil }
            return LibraryItem(id: String(rep.composerPersistentID), title: name,
                               subtitle: "\(c.count)곡", count: c.count)
        }
        AppLog.shared.add("목록", "작곡가 \(result.count)개")
        return result
    }

    /// 전체 곡 정렬: 제목순(기본) / 아티스트순(아티스트 → 앨범 → 디스크 → 트랙) / 최근 추가순.
    /// MPMediaItem 속성 접근이 느려서(곡마다 라이브러리 조회) 정렬 키를 한 번만 읽어 둔 뒤 정렬한다.
    /// downloadedOnly: 클라우드 곡을 빼고 이 기기에 내려받은(로컬) 곡만
    private func sortedLibrarySongs(sort: LibrarySort = .title, downloadedOnly: Bool = false) -> [MPMediaItem] {
        let query = MPMediaQuery.songs()
        if downloadedOnly {
            query.addFilterPredicate(MPMediaPropertyPredicate(value: false, forProperty: MPMediaItemPropertyIsCloudItem))
        }
        return sortItems(query.items ?? [], by: sort)
    }

    /// '좋아하는 음악'(Favorite Songs) 플레이리스트에 든 곡들의 카탈로그 ID. 이 목록이 곧 즐겨찾기한 곡이다.
    /// 이름으로 찾는다(한국어/영어 이름). 못 찾으면 (빈 목록, nil). 보관함이 그대로면 저장해 둔 결과를 쓴다.
    private var favoriteCache: (at: Date, ids: [String], items: [String], name: String?)?
    private let favoriteCacheLock = NSLock()

    /// 반환: (카탈로그 곡 ID 목록, 보관함 곡 번호 목록, 플레이리스트 이름). 결과는 10초만 저장한다 —
    /// 보관함 수정 시각 기준으로 저장하면 Music 앱에서 즐겨찾기를 바꿔도 시각이 안 바뀔 때 낡은 목록을 계속 쓴다.
    func favoriteSongIDs() -> (ids: [String], items: [String], name: String?) {
        favoriteCacheLock.lock()
        if let hit = favoriteCache, Date().timeIntervalSince(hit.at) < 10 {
            favoriteCacheLock.unlock()
            return (hit.ids, hit.items, hit.name)
        }
        favoriteCacheLock.unlock()

        let names: Set<String> = ["좋아하는 음악", "즐겨찾는 노래", "즐겨찾기", "Favorite Songs", "Favourite Songs", "Favorites"]
        guard let playlist = allPlaylists().first(where: { names.contains($0.name ?? "") }) else {
            AppLog.shared.add("즐겨찾기", "'좋아하는 음악' 플레이리스트를 찾지 못했습니다")
            return ([], [], nil)
        }
        let songs = playlist.items
        let ids = songs.compactMap { item -> String? in
            let s = item.playbackStoreID
            return (s.isEmpty || s == "0") ? nil : s
        }
        let items = songs.map { String($0.persistentID) }
        AppLog.shared.add("즐겨찾기", "'\(playlist.name ?? "")' \(songs.count)곡 (곡 ID 있는 곡 \(ids.count))")
        favoriteCacheLock.lock()
        favoriteCache = (Date(), ids, items, playlist.name)
        favoriteCacheLock.unlock()
        return (ids, items, playlist.name)
    }

    /// 곡 정렬: 제목순 / 아티스트순(아티스트 → 앨범 → 디스크 → 트랙) / 최근 추가순 / 역순.
    /// MPMediaItem 속성 접근이 느려서 정렬 키를 한 번만 읽어 둔 뒤 정렬한다.
    private func sortItems(_ items: [MPMediaItem], by sort: LibrarySort) -> [MPMediaItem] {
        switch sort {
        case .title:
            let keyed = items.map { ($0.title ?? "", $0) }
            return keyed.sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }.map { $0.1 }
        case .artist:
            struct Key { let artist: String; let album: String; let disc: Int; let track: Int; let item: MPMediaItem }
            let keyed = items.map {
                Key(artist: $0.artist ?? "", album: $0.albumTitle ?? "", disc: $0.discNumber,
                    track: $0.albumTrackNumber, item: $0)
            }
            return keyed.sorted {
                let c = $0.artist.localizedStandardCompare($1.artist)
                if c != .orderedSame { return c == .orderedAscending }
                let d = $0.album.localizedStandardCompare($1.album)
                if d != .orderedSame { return d == .orderedAscending }
                return ($0.disc, $0.track) < ($1.disc, $1.track)
            }.map { $0.item }
        case .recent:
            let keyed = items.map { ($0.dateAdded, $0) }
            return keyed.sorted { $0.0 > $1.0 }.map { $0.1 }
        case .reversed:
            return items.reversed()
        }
    }

    private func songLibraryItems(sort: LibrarySort = .title, downloadedOnly: Bool = false) -> [LibraryItem] {
        sortedLibrarySongs(sort: sort, downloadedOnly: downloadedOnly).map { songItem($0, inAlbum: false) }
    }

    // MARK: - 현재 앨범

    private func currentAlbum(_ request: LibraryRequest, _ s: CurrentSnapshot,
                              finish: @escaping (LibraryListMessage) -> Void) {
        let trace = Trace()
        let albumArtist = s.item?.albumArtist ?? s.hint?.albumArtist ?? s.artist
        trace.add("곡: \(s.title) / \(s.artist) / 앨범: \(s.album.isEmpty ? "(없음)" : s.album)")
        if let item = s.item {
            trace.add("시스템 플레이어 곡: id=\(item.persistentID) albumID=\(item.albumPersistentID) storeID=\(item.playbackStoreID.isEmpty ? "-" : item.playbackStoreID)")
        } else {
            trace.add("시스템 플레이어 곡: 없음 (Classical 등 다른 앱이거나 곡 정보 불일치)")
        }

        // ① 라이브러리 앨범 ID
        if let item = s.item, item.albumPersistentID != 0 {
            let items = albumItems(predicate: MPMediaPropertyPredicate(
                value: NSNumber(value: item.albumPersistentID), forProperty: MPMediaItemPropertyAlbumPersistentID))
            trace.add("① 라이브러리 앨범 ID 조회: \(items.count)곡")
            if !items.isEmpty {
                finish(message(request, items.map { songItem($0, inAlbum: true) },
                               collectionID: String(item.albumPersistentID), title: s.album, subtitle: albumArtist,
                               detail: trace.text))
                return
            }
        }

        // ② 라이브러리 앨범 제목(+아티스트)
        if !s.album.isEmpty {
            var items = albumItems(predicate: MPMediaPropertyPredicate(
                value: s.album, forProperty: MPMediaItemPropertyAlbumTitle, comparisonType: .equalTo))
            let byArtist = items.filter {
                let a = ($0.albumArtist ?? $0.artist ?? "").lowercased()
                return !albumArtist.isEmpty && a == albumArtist.lowercased()
            }
            trace.add("② 라이브러리 앨범 제목 조회: \(items.count)곡 (아티스트 일치 \(byArtist.count)곡)")
            if !byArtist.isEmpty { items = byArtist }
            if let first = items.first, first.albumPersistentID != 0 {
                // 같은 앨범 ID 만 남긴다(같은 제목의 다른 앨범 섞임 방지)
                let pid = first.albumPersistentID
                let same = items.filter { $0.albumPersistentID == pid }
                finish(message(request, same.map { songItem($0, inAlbum: true) },
                               collectionID: String(pid), title: s.album, subtitle: albumArtist,
                               detail: trace.text))
                return
            }
        }

        // ③ Apple Music 카탈로그 (스트리밍 곡)
        let storeID = s.item?.playbackStoreID ?? ""
        let title = s.title, artist = s.artist, album = s.album
        guard !title.isEmpty || !storeID.isEmpty else {
            finish(message(request, [], error: "재생 중인 곡이 없습니다.", detail: trace.text))
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let r = await self.catalogAlbum(storeID: storeID, title: title, artist: artist, album: album, trace: trace)
            finish(self.catalogMessage(request, r, trace: trace))
        }
    }

    // MARK: - 현재 플레이리스트

    private func currentPlaylist(_ request: LibraryRequest, _ s: CurrentSnapshot) -> LibraryListMessage {
        let pid = s.item?.persistentID ?? 0

        func result(_ pl: MPMediaPlaylist) -> LibraryListMessage {
            message(request, pl.items.map { songItem($0, inAlbum: false) },
                    collectionID: String(pl.persistentID), title: pl.name ?? "플레이리스트",
                    subtitle: "\(pl.count)곡")
        }

        // ① 리모컨에서 마지막으로 재생한 플레이리스트에 현재 곡이 있으면 그것
        if let last = s.lastPlaylistID, let pl = playlist(id: last),
           pid == 0 || pl.items.contains(where: { $0.persistentID == pid }) {
            return result(pl)
        }
        guard pid != 0 else {
            return message(request, [], error: "재생 중인 곡이 라이브러리에 없어 플레이리스트를 찾을 수 없습니다.")
        }
        // ② 현재 곡이 들어 있는 플레이리스트 중, 큐 위치까지 일치하는 것을 우선
        let candidates = allPlaylists().filter { pl in
            !Self.isFolder(pl) && pl.items.contains(where: { $0.persistentID == pid })
        }
        if !s.shuffled, s.queueIndex != NSNotFound, s.queueIndex >= 0,
           let exact = candidates.first(where: { pl in
               s.queueIndex < pl.items.count && pl.items[s.queueIndex].persistentID == pid
           }) {
            return result(exact)
        }
        // 큐 위치가 맞지 않으면 추측하지 않는다(앨범 등 다른 곡을 듣는 중일 수 있음 → 리모컨이 최근 플레이리스트로 대체)
        return message(request, [], error: "현재 곡이 들어 있는 플레이리스트를 찾지 못했습니다.")
    }

    // MARK: - Apple Music 카탈로그 (iTunes Search/Lookup API, 인증 불필요)

    private struct CatalogAlbum {
        var collectionID: String
        var title: String
        var artist: String
        var artworkURL: String?
        var tracks: [ITunesItem]
    }

    private func catalogMessage(_ request: LibraryRequest, _ r: CatalogAlbum?,
                                trace: Trace? = nil) -> LibraryListMessage {
        guard let r, !r.tracks.isEmpty else {
            return message(request, [], error: "이 곡의 앨범 목차를 찾지 못했습니다.", detail: trace?.text)
        }
        let items = r.tracks.compactMap { t -> LibraryItem? in
            guard let id = t.trackId else { return nil }
            return LibraryItem(id: Self.storePrefix + String(id),
                               title: t.trackName ?? "알 수 없는 곡",
                               subtitle: t.artistName,
                               duration: t.trackTimeMillis.map { Double($0) / 1000 },
                               number: t.trackNumber)
        }
        let cid = Self.storePrefix + r.collectionID
        let ids = r.tracks.compactMap { $0.trackId.map(String.init) }
        DispatchQueue.main.async { self.catalogAlbumTracks[cid] = ids }
        var msg = message(request, items, collectionID: cid, title: r.title, subtitle: r.artist, detail: trace?.text)
        msg.collectionArtworkURL = r.artworkURL
        return msg
    }

    /// 현재 곡의 카탈로그 앨범을 찾는다: store ID 직접 조회 → 실패하면 제목/아티스트 검색.
    private func catalogAlbum(storeID: String, title: String, artist: String, album: String,
                              trace: Trace) async -> CatalogAlbum? {
        var collectionID: Int?
        if !storeID.isEmpty, storeID != "0" {
            let r = await lookup(["id": storeID])
            collectionID = r?.first(where: { $0.collectionId != nil })?.collectionId
            trace.add("③ 카탈로그 store ID 조회: " + (r == nil ? "요청 실패(인터넷 연결 확인)"
                                                    : "\(r!.count)건, 앨범 ID \(collectionID.map(String.init) ?? "없음")"))
        }
        if collectionID == nil {
            // 아티스트+제목 → 제목+앨범 → 제목만 순서로 검색
            let terms = [[artist, title], [title, album], [title]]
                .map { $0.filter { !$0.isEmpty }.joined(separator: " ") }
                .filter { !$0.isEmpty }
            for term in NSOrderedSet(array: terms).array as! [String] {
                let results = await search(term: term)
                let best = results.flatMap { bestMatch($0, title: title, artist: artist, album: album) }
                trace.add("③ 카탈로그 검색 '\(term)': " + (results == nil ? "요청 실패(인터넷 연결 확인)"
                                                         : "\(results!.count)건" + (best?.collectionName.map { " → \($0)" } ?? "")))
                if let id = best?.collectionId { collectionID = id; break }
            }
        }
        guard let collectionID else { return nil }
        let r = await catalogAlbum(collectionID: String(collectionID))
        trace.add("③ 카탈로그 앨범 \(collectionID) 수록곡: " + (r == nil ? "요청 실패" : "\(r!.tracks.count)곡"))
        return r
    }

    /// 카탈로그 앨범 ID 로 수록곡(디스크/트랙 순)을 받아온다.
    /// 한국(KR) 등 곡 단위 판매가 없는 스토어는 앨범 정보만 주고 수록곡을 비워 보내므로,
    /// 수록곡이 없으면 지역 지정 없이 다시 조회한다. (트랙 ID 는 스토어 공통이라 그대로 재생 가능)
    private func catalogAlbum(collectionID: String) async -> CatalogAlbum? {
        let params = ["id": collectionID, "entity": "song", "limit": "200"]
        let base = "https://itunes.apple.com/lookup"
        let hasTracks: ([ITunesItem]?) -> Bool = { $0?.contains { $0.wrapperType == "track" } ?? false }
        var results = await fetch(base, params, country: Locale.current.region?.identifier)
        if !hasTracks(results) {
            results = await fetch(base, params, country: nil) ?? results
        }
        guard let results else { return nil }
        let header = results.first { $0.wrapperType == "collection" }
        let tracks = results.filter { $0.wrapperType == "track" }
            .sorted { ($0.discNumber ?? 1, $0.trackNumber ?? 0) < ($1.discNumber ?? 1, $1.trackNumber ?? 0) }
        return CatalogAlbum(collectionID: collectionID,
                            title: header?.collectionName ?? tracks.first?.collectionName ?? "",
                            artist: header?.artistName ?? tracks.first?.artistName ?? "",
                            artworkURL: (header?.artworkUrl100 ?? tracks.first?.artworkUrl100)
                                .map { $0.replacingOccurrences(of: "100x100", with: "1200x1200") },
                            tracks: tracks)
    }

    private func bestMatch(_ items: [ITunesItem], title: String, artist: String, album: String) -> ITunesItem? {
        let t = title.lowercased(), a = artist.lowercased(), al = album.lowercased()
        func score(_ i: ITunesItem) -> Int {
            var s = 0
            let ct = (i.trackName ?? "").lowercased()
            if ct == t { s += 3 } else if !ct.isEmpty, ct.contains(t) || t.contains(ct) { s += 1 }
            let ca = (i.artistName ?? "").lowercased()
            if ca == a { s += 2 } else if !a.isEmpty, !ca.isEmpty, ca.contains(a) || a.contains(ca) { s += 1 }
            let cal = (i.collectionName ?? "").lowercased()
            if !al.isEmpty, cal == al { s += 3 } else if !al.isEmpty, !cal.isEmpty, cal.contains(al) || al.contains(cal) { s += 1 }
            return s
        }
        return items.filter { $0.collectionId != nil }.max { score($0) < score($1) }
    }

    private func search(term: String) async -> [ITunesItem]? {
        guard !term.isEmpty else { return nil }
        return await request("https://itunes.apple.com/search",
                             ["term": term, "media": "music", "entity": "song", "limit": "25"])
    }

    private func lookup(_ params: [String: String]) async -> [ITunesItem]? {
        await request("https://itunes.apple.com/lookup", params)
    }

    /// 기기 지역 스토어로 먼저 조회하고, 결과가 없으면 지역 지정 없이(US) 다시 조회한다.
    /// 반환값 nil = 요청 자체 실패(네트워크 등), [] = 결과 없음.
    private func request(_ base: String, _ params: [String: String]) async -> [ITunesItem]? {
        let region = Locale.current.region?.identifier
        let first = await fetch(base, params, country: region)
        // 결과가 없거나 곡(track)이 하나도 없으면(KR 스토어 등) 지역 지정 없이 다시 조회
        if let first, first.contains(where: { $0.wrapperType == "track" }) { return first }
        guard region != nil else { return first }
        return await fetch(base, params, country: nil) ?? first
    }

    private func fetch(_ base: String, _ params: [String: String], country: String?) async -> [ITunesItem]? {
        guard var comps = URLComponents(string: base) else { return nil }
        comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        if let country { comps.queryItems?.append(URLQueryItem(name: "country", value: country)) }
        guard let url = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let decoded = try? JSONDecoder().decode(ITunesResults.self, from: data) else { return nil }
        return decoded.results
    }

    private struct ITunesResults: Decodable { let results: [ITunesItem] }

    private struct ITunesItem: Decodable {
        let wrapperType: String?
        let trackId: Int?
        let collectionId: Int?
        let trackName: String?
        let artistName: String?
        let collectionName: String?
        let trackNumber: Int?
        let discNumber: Int?
        let trackTimeMillis: Int?
        let artworkUrl100: String?
    }

    // MARK: - 재생

    /// 실제 재생이 시작된 뒤 호출(곡 정보 재전송용)
    var onPlaybackStarted: (() -> Void)?
    /// 연속 탭 시 이전 재생 요청의 완료 처리를 무시하기 위한 세대 번호
    private var playGeneration = 0

    /// 파일 재생이 끝나기 직전에 미리 맞춰 둔 Apple Music 대기열(소리는 내지 않는다). 곡 목록이 같은 재생 요청이 오면 그대로 쓴다.
    private var preparedEntries: [QueueEntry]?

    /// 대기열 모두 지우기: 이 앱이 만든 대기열 기록과 미리 준비한 대기열을 비운다.
    /// 시스템 큐를 직접 바꾸지 못할 때(Mac 등) 이 앱이 아는 대기열 기록만 지금 곡으로 줄인다.
    func replaceManagedQueue(_ entries: [QueueEntry]) { managedQueue = entries }

    func clearManagedQueue() {
        preparedEntries = nil
        managedQueue = []
    }

    func prepareQueue(_ entries: [QueueEntry]) {
        guard !entries.isEmpty, preparedEntries != entries, player.playbackState != .playing,
              MPMediaLibrary.authorizationStatus() == .authorized else { return }
        let descriptors = makeDescriptors(entries)
        guard let first = descriptors.first else { return }
        preparedEntries = entries
        player.setQueue(with: first)
        player.prepareToPlay { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.preparedEntries == entries else { return }
                if error != nil { self.preparedEntries = nil; return }
                for d in descriptors.dropFirst() { self.player.append(d) }
            }
        }
    }

    /// 메인 스레드에서 호출. 큐를 바꾸고 재생을 시작한다. 성공 여부 반환.
    ///
    /// systemMusicPlayer 는 setQueue 직후의 `nowPlayingItem` 지정이나 `startItemID` 를 무시하고 첫 곡부터
    /// 재생하는 경우가 있다. 그래서 시작 곡을 큐 디스크립터에 넣고 `prepareToPlay` 완료를 기다린 뒤,
    /// 실제로 고른 곡이 준비됐는지 확인하고 아니면 보정한 다음 재생한다.
    @discardableResult
    func play(_ request: PlayLibraryRequest) -> Bool {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return false }
        dirtyAnchorID = nil   // 새로 재생을 시작하면 보류 중이던 대기열 편집은 필요 없다
        let prepared = preparedEntries
        preparedEntries = nil

        // 미리 준비해 둔 대기열과 같으면 다시 만들지 않고 바로 재생한다(전환 틈을 줄임)
        if let entries = request.queue, request.keepQueue != true, request.shuffle == nil,
           let prepared, prepared == entries, player.nowPlayingItem != nil {
            lastPlayedPlaylistID = nil
            managedQueue = entries
            playGeneration += 1
            player.play()
            onPlaybackStarted?()
            return true
        }

        // 지정한 곡들(보관함/스트리밍 섞임)을 그대로 큐로 재생: '지금 재생' · '여기서부터 재생'
        if let entries = request.queue, !entries.isEmpty {
            if let shuffle = request.shuffle { player.shuffleMode = shuffle ? .songs : .off }
            lastPlayedPlaylistID = nil
            // 재생한 곡 목록에서 '여기부터 재생': 대기열 맨 앞으로 옮겨지는 곡들을 재생한 곡 목록에서 뺀다(다시 들으면 또 쌓인다)
            if let from = request.trimHistoryFrom, let first = entries.first {
                history = QueueLogic.trimmingHistory(history, from: from, firstID: first.id)
            }
            var finalEntries = entries
            if request.keepQueue == true, let cur = player.nowPlayingItem {
                let store = cur.playbackStoreID
                let current = QueueLogic.Current(itemID: String(cur.persistentID),
                                                 storeID: (store.isEmpty || store == "0") ? nil : store)
                if QueueLogic.index(of: current, in: managedQueue) == nil {
                    // 이 앱이 만든 대기열이 아니라 순서를 모른다(예: 앱을 다시 켰거나 Music 앱에서 시작한 재생):
                    // 시스템 큐는 그대로 두고 새 곡을 지금 곡 바로 뒤에 끼워 넣어 기존 대기열을 모두 유지한다
                    if insertAndSkip(entries, cur: cur) { return true }
                } else {
                    // 새 곡을 맨 앞에, 듣던 곡(끝나지 않음)과 기존 대기열은 그 뒤에 한 칸씩 밀려 이어진다
                    finalEntries = QueueLogic.keepingQueue(new: entries, existing: managedQueue, cur: current)
                    lastNow = nil   // 듣던 곡은 대기열에 남으므로 '재생한 곡'에 넣지 않는다
                }
            }
            let descriptors = makeDescriptors(finalEntries)
            guard let first = descriptors.first else { return false }
            managedQueue = finalEntries
            player.setQueue(with: first)
            startPlayback(isCorrect: { true }, fix: {}, afterPrepare: { [weak self] in
                for d in descriptors.dropFirst() { self?.player.append(d) }
            })
            return true
        }

        // 임의의 store ID 목록(플레이리스트 등)을 그대로 큐로 재생
        if let storeIDs = request.storeIDs, !storeIDs.isEmpty {
            if let shuffle = request.shuffle { player.shuffleMode = shuffle ? .songs : .off }
            lastPlayedPlaylistID = nil
            // 대기열 화면에 곡을 보여 주려고 기록한다(제목이 함께 왔을 때만. 없으면 예전처럼 비움)
            if let titles = request.storeTitles, titles.count == storeIDs.count {
                managedQueue = zip(storeIDs, titles).map {
                    QueueEntry(id: Self.storePrefix + $0.0, title: $0.1, artist: request.storeArtist)
                }
            } else {
                managedQueue = []
            }
            let target = request.itemID.map { id in
                id.hasPrefix(Self.storePrefix) ? String(id.dropFirst(Self.storePrefix.count)) : id
            }
            let descriptor = MPMusicPlayerStoreQueueDescriptor(storeIDs: storeIDs)
            if let target { descriptor.startItemID = target }
            player.setQueue(with: descriptor)
            startPlayback(
                isCorrect: { [weak self] in
                    guard let target else { return true }
                    return self?.player.nowPlayingItem?.playbackStoreID == target
                },
                fix: { [weak self] in
                    guard let self, let target, let idx = storeIDs.firstIndex(of: target) else { return }
                    self.player.setQueue(with: MPMusicPlayerStoreQueueDescriptor(storeIDs: Array(storeIDs[idx...])))
                })
            return true
        }

        guard let cid = request.collectionID else { return false }

        if let shuffle = request.shuffle {
            player.shuffleMode = shuffle ? .songs : .off
        }

        // 카탈로그(스트리밍) 앨범: store ID 큐로 재생
        if cid.hasPrefix(Self.storePrefix) {
            guard let ids = catalogAlbumTracks[cid], !ids.isEmpty else {
                // 앱 재시작 등으로 수록곡 캐시가 비었으면 카탈로그에서 다시 받아 온 뒤 재생한다.
                let albumID = String(cid.dropFirst(Self.storePrefix.count))
                Task { [weak self] in
                    guard let self, let album = await self.catalogAlbum(collectionID: albumID) else { return }
                    let ids = album.tracks.compactMap { $0.trackId.map(String.init) }
                    await MainActor.run {
                        guard !ids.isEmpty else { return }
                        self.catalogAlbumTracks[cid] = ids
                        self.play(request)
                    }
                }
                return true
            }
            lastPlayedPlaylistID = nil
            managedQueue = []
            let target = request.itemID.flatMap { id -> String? in
                id.hasPrefix(Self.storePrefix) ? String(id.dropFirst(Self.storePrefix.count)) : nil
            }
            let descriptor = MPMusicPlayerStoreQueueDescriptor(storeIDs: ids)
            if let target { descriptor.startItemID = target }
            player.setQueue(with: descriptor)
            startPlayback(
                isCorrect: { [weak self] in
                    guard let target else { return true }
                    return self?.player.nowPlayingItem?.playbackStoreID == target
                },
                fix: { [weak self] in
                    // 시작 곡 지정이 무시되면 고른 곡부터 끝까지를 큐로 다시 지정한다.
                    guard let self, let target, let idx = ids.firstIndex(of: target) else { return }
                    self.player.setQueue(with: MPMusicPlayerStoreQueueDescriptor(storeIDs: Array(ids[idx...])))
                })
            return true
        }

        var items: [MPMediaItem]
        if request.category == .songLibrary || request.category == .downloadedLibrary {
            // 화면에서 고른 정렬 순서 그대로 (다운로드됨은 내려받은 곡만)
            items = sortedLibrarySongs(sort: request.sort ?? .title, downloadedOnly: request.category == .downloadedLibrary)
        } else {
            items = collectionItems(category: request.category, id: cid) ?? []
        }
        guard !items.isEmpty else { return false }
        // 상세 화면에서 고른 정렬이 있으면 그 순서로(곡·다운로드됨 전체 목록은 위에서 이미 정렬됨)
        if let sort = request.sort, request.category != .albums,
           request.category != .songLibrary, request.category != .downloadedLibrary {
            items = sortItems(items, by: sort)
        }
        // 리모컨의 '내 순서'가 있으면 그 순서로 큐를 만든다(없는 곡은 원래 순서로 뒤에)
        items = CustomOrder.apply(items, order: request.orderedIDs, id: { String($0.persistentID) })
        // 앨범을 재생하면 더 이상 플레이리스트 재생 중이 아니다
        lastPlayedPlaylistID = request.category == .playlists ? UInt64(cid) : nil

        let start = request.itemID.flatMap { id in items.first { String($0.persistentID) == id } }
        managedQueue = items.map { QueueEntry(id: String($0.persistentID), title: $0.title ?? "알 수 없는 곡", artist: $0.artist) }
        let descriptor = MPMusicPlayerMediaItemQueueDescriptor(itemCollection: MPMediaItemCollection(items: items))
        if let start { descriptor.startItem = start }
        player.setQueue(with: descriptor)
        startPlayback(
            isCorrect: { [weak self] in
                guard let start else { return true }
                return self?.player.nowPlayingItem?.persistentID == start.persistentID
            },
            fix: { [weak self] in
                if let start { self?.player.nowPlayingItem = start }
            })
        return true
    }

    /// 통합 대기열이 쓰는 값: 지금 곡과 그 뒤에 남은 곡들. 지금 곡이 앱이 만든 대기열에 없으면 지금 곡만(남은 곡은 모름).
    func currentAndUpcoming() -> (current: QueueEntry, upcoming: [QueueEntry])? {
        guard let item = player.nowPlayingItem else { return nil }
        let store = item.playbackStoreID
        let storeID = (store.isEmpty || store == "0") ? nil : store
        let current = QueueLogic.Current(itemID: String(item.persistentID), storeID: storeID)
        if let i = QueueLogic.index(of: current, in: managedQueue) {
            return (managedQueue[i], Array(managedQueue[(i + 1)...]))
        }
        let entry = QueueEntry(id: String(item.persistentID), title: item.title ?? "곡", artist: item.artist, storeID: storeID)
        return (entry, [])
    }

    /// 현재 재생 큐에 한 곡을 추가한다. next == true 면 다음 곡(맨 앞), false 면 맨 뒤.
    func enqueue(itemID: String, next: Bool, title: String? = nil, artist: String? = nil, storeID: String? = nil) -> Bool {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return false }
        let descriptor: MPMusicPlayerQueueDescriptor
        var entry = QueueEntry(id: itemID, title: title ?? "곡", artist: artist)
        if itemID.hasPrefix(Self.storePrefix) {
            // 스트리밍(카탈로그) 곡
            descriptor = MPMusicPlayerStoreQueueDescriptor(storeIDs: [String(itemID.dropFirst(Self.storePrefix.count))])
        } else if let pid = UInt64(itemID) {
            // 라이브러리 곡: 곡 번호로 찾는다(보관함 전체 → 목록으로 보낸 곡 순). 둘 다 없으면 곡 ID 가 있을 때 스트리밍으로 대신한다.
            if let item = resolveSong(pid) {
                entry = QueueEntry(id: itemID, title: item.title ?? entry.title, artist: item.artist ?? artist)
                descriptor = MPMusicPlayerMediaItemQueueDescriptor(itemCollection: MPMediaItemCollection(items: [item]))
            } else if let sid = storeID, !sid.isEmpty, sid != "0" {
                entry = QueueEntry(id: Self.storePrefix + sid, title: entry.title, artist: artist, storeID: sid)
                descriptor = MPMusicPlayerStoreQueueDescriptor(storeIDs: [sid])
            } else {
                AppLog.shared.add("대기열", "곡을 찾지 못함 — 번호 \(itemID), 곡 ID 없음")
                return false
            }
        } else {
            // 접두사 없는 store ID 로 간주
            descriptor = MPMusicPlayerStoreQueueDescriptor(storeIDs: [itemID])
        }
        if next {
            player.prepend(descriptor)
            recordEnqueue(entry, next: next)
            return true
        }
        // 맨 뒤: 시스템 플레이어의 append 는 '나중에 재생'이라 우리가 만든 큐의 남은 곡들보다 앞(지금 곡 바로 다음)에
        // 끼워 넣는 경우가 있다. 남은 곡이 있고 순서를 알면 시스템 큐는 건드리지 않고 관리 큐에만 기록해 두었다가,
        // 곡이 넘어가는 순간(applyPendingQueueEdit)에 관리 큐 순서대로 시스템 큐를 다시 만든다.
        if let anchor = currentManagedEntryIDWithMoreAfter() {
            recordEnqueue(entry, next: false)
            if dirtyAnchorID == nil { dirtyAnchorID = anchor }
            AppLog.shared.add("대기열", "맨 뒤에 추가 기록 — 곡이 넘어갈 때 적용 (\(entry.title))")
            return true
        }
        player.append(descriptor)
        recordEnqueue(entry, next: false)
        return true
    }

    /// 관리 큐에서 지금 곡을 찾을 수 있고 그 뒤에 남은 곡이 있으면, 지금 곡의 항목 ID. 아니면 nil.
    private func currentManagedEntryIDWithMoreAfter() -> String? {
        guard let cur = player.nowPlayingItem else { return nil }
        let store = cur.playbackStoreID
        let current = QueueLogic.Current(itemID: String(cur.persistentID),
                                         storeID: (store.isEmpty || store == "0") ? nil : store)
        guard let i = QueueLogic.index(of: current, in: managedQueue), i + 1 < managedQueue.count else { return nil }
        return managedQueue[i].id
    }

    /// 이미 재생한 곡(오래된 것부터). 곡이 바뀔 때마다 직전 곡을 쌓는다(최대 300곡). 변경되면 리모컨에 알린다.
    /// 앱을 껐다 켜도 이어지도록 저장한다(QueueHistoryStore).
    private(set) var history: [QueueEntry] = QueueHistoryStore.load() {
        didSet {
            guard oldValue != history else { return }
            scheduleHistorySave()
            onQueueChanged?()
        }
    }
    private var lastNow: QueueEntry?
    private var historySaveWork: DispatchWorkItem?

    /// 곡이 자주 바뀌어도 저장은 1초에 한 번 이하로
    private func scheduleHistorySave() {
        historySaveWork?.cancel()
        let snapshot = history
        let work = DispatchWorkItem { QueueHistoryStore.save(snapshot) }
        historySaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// 곡 정보가 바뀔 때마다 호출: 곡이 바뀌었으면 직전 곡을 재생한 곡 목록에 쌓는다.
    func noteNowPlaying(itemID: String?, storeID: String?, title: String, artist: String?) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.noteNowPlaying(itemID: itemID, storeID: storeID, title: title, artist: artist)
            }
            return
        }
        // 곡을 불러오는 중이거나 재생 중인 곡이 없을 때는 기록하지 않는다
        guard !title.isEmpty, title != "재생 중인 곡 없음", !PlaceholderTitle.isPlaceholder(title) else { return }
        let cur = QueueLogic.Current(itemID: itemID, storeID: storeID)
        let entry: QueueEntry
        if let known = managedQueue.first(where: { cur.matches($0.id) }) {
            entry = known
        } else if let item = itemID, !item.isEmpty, item != "0" {
            entry = QueueEntry(id: item, title: title, artist: artist, storeID: storeID)
        } else if let sid = storeID, !sid.isEmpty, sid != "0" {
            entry = QueueEntry(id: Self.storePrefix + sid, title: title, artist: artist, storeID: sid)
        } else {
            return
        }
        history = QueueLogic.pushingHistory(history, last: lastNow, new: entry)
        lastNow = entry
    }

    /// 대기열 순서를 모를 때의 '끼워 넣어 재생': 시스템 큐는 건드리지 않고, 새 곡들을 지금 곡 바로 뒤에 넣은 다음
    /// 듣던 곡(끝나지 않음)을 그 뒤에 다시 넣고 새 곡으로 넘어간다. 기존 대기열은 모두 그 뒤에 그대로 이어진다.
    /// 넣은 것이 반영되기 전에 넘어가면 어긋날 수 있어 조금 뒤에 넘어간다.
    private func insertAndSkip(_ entries: [QueueEntry], cur: MPMediaItem) -> Bool {
        let newDescriptors = makeDescriptors(entries)
        guard !newDescriptors.isEmpty else { return false }
        var curEntry: QueueEntry?
        let store = cur.playbackStoreID
        if cur.persistentID != 0 {
            curEntry = QueueEntry(id: String(cur.persistentID), title: cur.title ?? "현재 곡", artist: cur.artist)
            player.prepend(MPMusicPlayerMediaItemQueueDescriptor(itemCollection: MPMediaItemCollection(items: [cur])))
        } else if !store.isEmpty, store != "0" {
            curEntry = QueueEntry(id: Self.storePrefix + store, title: cur.title ?? "현재 곡", artist: cur.artist, storeID: store)
            player.prepend(MPMusicPlayerStoreQueueDescriptor(storeIDs: [store]))
        }
        for d in newDescriptors.reversed() { player.prepend(d) }   // 지금 곡 바로 뒤에 넣으므로 뒤쪽부터
        managedQueue = entries + (curEntry.map { [$0] } ?? [])      // 앞부분만 알 수 있다
        lastNow = nil
        AppLog.shared.add("대기열", "끼워 넣어 재생 — 새 \(entries.count)곡 + 듣던 곡 유지 (기존 대기열 순서는 모름)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            self.player.skipToNextItem()
            self.player.play()
            self.onPlaybackStarted?()
        }
        return true
    }

    /// 직전에 '이전 곡'으로 거슬러 올라간 시각(연달아 누를 때 현재 재생 위치가 아직 갱신되지 않은 것을 감안하려고)
    private var lastBackJump = Date.distantPast
    var justSteppedBack: Bool { Date().timeIntervalSince(lastBackJump) < 2.5 }

    /// 이전 곡 버튼: 재생한 곡 목록의 가장 최근 곡으로 거슬러 올라가 재생한다.
    /// 지금 곡과 그 뒤 대기열은 새로 재생하는 곡 뒤에 그대로 이어 붙여서, 되돌아간 곡이 끝나면 방금 떠난 곡부터 다시 이어진다.
    /// 재생한 곡이 없으면 false(호출한 쪽이 처음부터 다시 재생 등으로 대신한다).
    func playPreviousFromHistory() -> Bool {
        var current = QueueLogic.Current(itemID: nil, storeID: nil)
        if let cur = player.nowPlayingItem {
            let store = cur.playbackStoreID
            current = QueueLogic.Current(itemID: String(cur.persistentID),
                                         storeID: (store.isEmpty || store == "0") ? nil : store)
        }
        guard let stepped = QueueLogic.steppingBack(history: history, queue: managedQueue, cur: current) else { return false }
        history = stepped.history
        // 떠나는 곡은 대기열에 다시 들어가므로 '재생한 곡'에 넣지 않는다
        lastNow = nil
        lastBackJump = Date()
        AppLog.shared.add("대기열", "이전 곡으로 — \(stepped.entries.first?.title ?? "") (재생한 곡 \(history.count)곡 남음)")
        return play(PlayLibraryRequest(category: .songLibrary, queue: stepped.entries))
    }

    /// 재생한 곡 목록과 대기열을 모두 지운다(재생 중인 곡만 남김). 대기열 쪽은 다른 편집처럼 곡이 넘어갈 때 적용된다.
    func clearQueue() {
        history = []
        guard let cur = player.nowPlayingItem else { managedQueue = []; return }
        let store = cur.playbackStoreID
        let current = QueueLogic.Current(itemID: String(cur.persistentID),
                                         storeID: (store.isEmpty || store == "0") ? nil : store)
        if let idx = QueueLogic.index(of: current, in: managedQueue) {
            _ = setQueueOrder([managedQueue[idx].id])
        } else {
            managedQueue = []
        }
    }

    /// 대기열 편집이 있었을 때 그 순간의 지금 곡(항목 ID). 곡이 이것에서 바뀌는 순간 새 순서를 시스템 큐에 적용한다.
    private var dirtyAnchorID: String?

    /// 리모컨에서 대기열을 편집(순서 변경·삭제)했을 때: 관리 큐(화면에 보이는 순서)만 바로 고치고, 시스템 재생 큐는
    /// 건드리지 않는다. systemMusicPlayer 에는 항목 삭제·이동 API 가 없어 큐를 다시 만들어야 하는데 그러면 지금 곡이 멈칫하므로,
    /// 곡이 넘어가는 순간(applyPendingQueueEdit)에 적용한다. 메인 스레드에서 호출.
    func setQueueOrder(_ ids: [String]) -> Bool {
        guard MPMediaLibrary.authorizationStatus() == .authorized, let cur = player.nowPlayingItem else { return false }
        let store = cur.playbackStoreID
        let current = QueueLogic.Current(itemID: String(cur.persistentID),
                                         storeID: (store.isEmpty || store == "0") ? nil : store)
        guard let newQueue = QueueLogic.applying(order: ids, to: managedQueue, cur: current),
              let start = QueueLogic.index(of: current, in: newQueue) else { return false }
        if newQueue == managedQueue { return true }
        // 편집이 이어질 때 기준(편집 시작 시점의 지금 곡)은 처음 것을 유지한다
        if dirtyAnchorID == nil { dirtyAnchorID = newQueue[start].id }
        managedQueue = newQueue
        AppLog.shared.add("대기열", "편집 기록 — 곡이 넘어갈 때 적용 (남은 \(newQueue.count - start - 1)곡)")
        return true
    }

    /// 곡이 바뀌었을 때 호출: 보류된 대기열 편집이 있으면 편집한 순서의 다음 곡부터 큐를 다시 만들어 이어 재생한다.
    /// 곡 사이에서 일어나는 전환이라 재생 중간에 멈칫하지 않는다(넘어간 곡의 첫 부분이 잠깐 들릴 수 있다).
    /// 편집한 대기열에 이어질 곡이 없어 이 앱이 재생을 멈췄을 때 불린다.
    var onManagedQueueExhausted: (() -> Void)?

    func applyPendingQueueEdit(itemID: String?, storeID: String?) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.applyPendingQueueEdit(itemID: itemID, storeID: storeID) }
            return
        }
        guard let anchor = dirtyAnchorID else { return }
        let cur = QueueLogic.Current(itemID: itemID, storeID: storeID)
        if cur.matches(anchor) { return }   // 아직 같은 곡
        dirtyAnchorID = nil
        guard let entries = QueueLogic.entriesAfter(anchor: anchor, in: managedQueue) else { return }
        if entries.isEmpty {
            // 지금 곡 뒤에 남은 곡이 없다(전체 삭제 등): 시스템 큐에는 옛 다음 곡이 남아 있어 그대로 두면 재생되므로 멈춘다
            AppLog.shared.add("대기열", "곡 전환 — 이어질 곡이 없어 재생을 멈춤")
            player.stop()
            onManagedQueueExhausted?()   // 예약된 구간(파일곡 등)이 있으면 그쪽으로 넘어가게 알린다
            return
        }
        let descriptors = makeDescriptors(entries)
        guard let first = descriptors.first else { return }
        // 시스템이 넘어간 곡이 이미 편집한 순서의 다음 곡이면 재생 위치를 지키고, 아니면 처음부터 시작한다
        let alreadyRight = cur.matches(entries[0].id)
        let position = alreadyRight ? player.currentPlaybackTime : 0
        let wasPlaying = player.playbackState == .playing
        managedQueueSetAt = Date()   // 방금 큐를 다시 만들었으니 '앱이 만든 재생이 아니다' 판정을 잠시 미룬다
        lastNow = nil                // 곡 사이에 잠깐 재생된 옛 다음 곡을 '재생한 곡'에 넣지 않는다
        AppLog.shared.add("대기열", "곡 전환 — 편집한 순서 적용 (\(entries.count)곡, 구간 \(descriptors.count)개)")
        player.setQueue(with: first)
        player.prepareToPlay { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                for d in descriptors.dropFirst() { self.player.append(d) }
                if position > 0 { self.player.currentPlaybackTime = position }
                if wasPlaying { self.player.play() }
                self.onPlaybackStarted?()
            }
        }
    }

    /// 대기열 항목들을 같은 종류(보관함 곡 / 스트리밍 곡)가 이어지는 구간별 디스크립터로 만든다.
    private func makeDescriptors(_ entries: [QueueEntry]) -> [MPMusicPlayerQueueDescriptor] {
        var descriptors: [MPMusicPlayerQueueDescriptor] = []
        var libItems: [MPMediaItem] = []
        var storeIDs: [String] = []
        func flush() {
            if !libItems.isEmpty {
                descriptors.append(MPMusicPlayerMediaItemQueueDescriptor(itemCollection: MPMediaItemCollection(items: libItems)))
                libItems = []
            }
            if !storeIDs.isEmpty {
                descriptors.append(MPMusicPlayerStoreQueueDescriptor(storeIDs: storeIDs))
                storeIDs = []
            }
        }
        // 보관함 곡이 많으면 곡마다 질의하지 않고 한 번에 읽어 찾는다
        var byID: [UInt64: MPMediaItem]?
        if entries.filter({ !$0.id.hasPrefix(Self.storePrefix) }).count > 30 {
            var all: [UInt64: MPMediaItem] = [:]
            for it in MPMediaQuery.songs().items ?? [] { all[it.persistentID] = it }
            byID = all
        }
        for e in entries {
            if e.id.hasPrefix(Self.storePrefix) {
                if !libItems.isEmpty { flush() }
                storeIDs.append(String(e.id.dropFirst(Self.storePrefix.count)))
            } else if let pid = UInt64(e.id) {
                var found: MPMediaItem? = byID?[pid]
                if found == nil { found = resolveSong(pid) }
                guard let item = found else {
                    // 보관함·목록 어디에도 없으면 곡 ID 로 스트리밍 재생한다(없으면 건너뜀)
                    if let sid = e.storeID, !sid.isEmpty, sid != "0" {
                        if !libItems.isEmpty { flush() }
                        storeIDs.append(sid)
                    }
                    continue
                }
                if !storeIDs.isEmpty { flush() }
                libItems.append(item)
            }
        }
        flush()
        return descriptors
    }

    /// 관리 큐에 반영: 다음에 재생 = 현재 곡 바로 뒤, 맨 뒤 = 끝.
    private func recordEnqueue(_ entry: QueueEntry, next: Bool) {
        let cur = player.nowPlayingItem
        // 스트리밍(보관함에 없는) 곡은 대기열 항목이 "store:ID" 라서 곡 ID(storeID)로도 지금 곡을 찾아야 한다.
        // 보관함 곡 번호만 쓰면 지금 곡을 못 찾아 '다음에 재생'이 맨 뒤에 붙었다.
        let store = cur?.playbackStoreID ?? ""
        let storeID: String? = (store.isEmpty || store == "0") ? nil : store
        let current = QueueLogic.Current(itemID: cur.map { String($0.persistentID) }, storeID: storeID)
        let seedID: String? = cur.map { $0.persistentID == 0 && storeID != nil ? Self.storePrefix + storeID! : String($0.persistentID) }
        let seed = cur.flatMap { c in seedID.map { QueueEntry(id: $0, title: c.title ?? "현재 곡", artist: c.artist) } }
        managedQueue = QueueLogic.inserting(entry, into: managedQueue, next: next, cur: current, seed: seed)
    }

    /// 지금 대기열(지금 곡부터)을 새 플레이리스트로 저장한다. includeHistory 면 이미 재생한 곡도 앞에 넣는다.
    /// completion(저장한 곡 수, 전체 곡 수) — 곡을 못 찾거나 추가에 실패한 곡은 건너뛴다. 메인 스레드에서 호출.
    func saveQueueAsPlaylist(name: String, includeHistory: Bool, completion: @escaping (Int, Int) -> Void) {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { completion(0, 0); return }
        var current = QueueLogic.Current(itemID: nil, storeID: nil)
        if let cur = player.nowPlayingItem {
            let store = cur.playbackStoreID
            current = QueueLogic.Current(itemID: String(cur.persistentID),
                                         storeID: (store.isEmpty || store == "0") ? nil : store)
        }
        let entries = QueueLogic.playlistEntries(history: history, queue: managedQueue, cur: current, includeHistory: includeHistory)
        guard !entries.isEmpty else { completion(0, 0); return }
        let title = PlaylistNaming.sanitized(name, fallback: PlaylistNaming.defaultName(for: Date()))
        AppLog.shared.add("플레이리스트", "대기열 저장 시작 — '\(title)' \(entries.count)곡")
        let meta = MPMediaPlaylistCreationMetadata(name: title)
        MPMediaLibrary.default().getPlaylist(with: UUID(), creationMetadata: meta) { [weak self] playlist, error in
            DispatchQueue.main.async {
                guard let self, let playlist else {
                    AppLog.shared.add("플레이리스트", "만들지 못함 — \(error.map { "\($0)" } ?? "알 수 없음")")
                    completion(0, entries.count)
                    return
                }
                self.addEntries(entries, to: playlist, index: 0, saved: 0) { saved in
                    AppLog.shared.add("플레이리스트", "저장 끝 — \(saved)/\(entries.count)곡")
                    completion(saved, entries.count)
                }
            }
        }
    }

    /// 곡을 순서대로 하나씩 추가한다(순서를 지키려고 이어서 실행).
    private func addEntries(_ entries: [QueueEntry], to playlist: MPMediaPlaylist, index: Int, saved: Int,
                            done: @escaping (Int) -> Void) {
        guard index < entries.count else { done(saved); return }
        let e = entries[index]
        let next: (Bool) -> Void = { [weak self] ok in
            DispatchQueue.main.async {
                self?.addEntries(entries, to: playlist, index: index + 1, saved: saved + (ok ? 1 : 0), done: done)
            }
        }
        if e.id.hasPrefix(Self.storePrefix) {
            playlist.addItem(withProductID: String(e.id.dropFirst(Self.storePrefix.count))) { error in next(error == nil) }
        } else if let pid = UInt64(e.id), let item = resolveSong(pid) {
            playlist.add([item]) { error in next(error == nil) }
        } else if let sid = e.storeID, !sid.isEmpty, sid != "0" {
            playlist.addItem(withProductID: sid) { error in next(error == nil) }
        } else {
            next(false)
        }
    }

    /// 곡을 사용자 플레이리스트에 추가한다.
    func addToPlaylist(itemID: String, playlistID: String, storeID: String? = nil, completion: @escaping (Bool) -> Void) {
        guard MPMediaLibrary.authorizationStatus() == .authorized,
              let plPID = UInt64(playlistID), let pl = playlist(id: plPID) else {
            completion(false); return
        }
        if itemID.hasPrefix(Self.storePrefix) {
            // 스트리밍 곡: 카탈로그 상품 ID 로 추가
            let sid = String(itemID.dropFirst(Self.storePrefix.count))
            pl.addItem(withProductID: sid) { error in
                DispatchQueue.main.async { completion(error == nil) }
            }
        } else if let pid = UInt64(itemID) {
            if let item = resolveSong(pid) {
                pl.add([item]) { error in
                    DispatchQueue.main.async { completion(error == nil) }
                }
            } else if let sid = storeID, !sid.isEmpty, sid != "0" {
                // 보관함에 없는 곡: Apple Music 곡 ID 로 추가
                pl.addItem(withProductID: sid) { error in
                    DispatchQueue.main.async { completion(error == nil) }
                }
            } else {
                completion(false)
            }
        } else {
            completion(false)
        }
    }

    /// prepareToPlay 완료 후 시작 곡을 확인·보정하고 재생한다.
    private func startPlayback(isCorrect: @escaping () -> Bool, fix: @escaping () -> Void,
                               afterPrepare: (() -> Void)? = nil) {
        playGeneration += 1
        let generation = playGeneration
        let finish: () -> Void = { [weak self] in
            guard let self, generation == self.playGeneration else { return }
            let wasWrong = !isCorrect()
            if wasWrong { fix() }
            afterPrepare?()
            self.player.play()
            self.onPlaybackStarted?()
            // 보정이 필요했던 경우에만, 반영이 늦을 수 있어 한 번 더 확인 (사용자의 다음곡 조작을 되돌리지 않도록)
            guard wasWrong else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, generation == self.playGeneration else { return }
                if !isCorrect() {
                    fix()
                    self.player.play()
                    self.onPlaybackStarted?()
                }
            }
        }
        player.prepareToPlay { _ in
            DispatchQueue.main.async { finish() }
        }
    }
}
