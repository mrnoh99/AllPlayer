import Foundation

/// 리모컨(아이폰) → 플레이어(아이패드) 로 보내는 명령
enum AMRemoteCommand: String, Codable {
    case play
    case pause
    case playPause
    case next
    case prev
    case volumeUp
    case volumeDown
    case setVolume          // 함께 오는 `volume` 값으로 설정
    case syncNowPlaying     // 리모컨 복귀 시 플레이어에 곡정보 재전송 요청
    case toggleRepeat       // 반복 모드 순환(없음→전체→한곡)
    case toggleShuffle      // 셔플 켬/끔
    case seek               // 함께 오는 `seekTime`(초)로 구간 이동
    case requestLibrary     // 함께 오는 `library` 요청으로 라이브러리 목록 요청
    case playLibrary        // 함께 오는 `play` 요청으로 라이브러리 항목 재생
    case enqueueNext        // 함께 오는 `enqueue` 항목을 재생 큐의 맨 앞(다음 곡)에 추가
    case enqueueLater       // 함께 오는 `enqueue` 항목을 재생 큐의 맨 뒤에 추가
    case addToPlaylist      // 함께 오는 `addToPlaylist` 요청으로 곡을 플레이리스트에 추가
    case requestThumbs      // 함께 오는 `thumbIDs` 의 썸네일을 요청 (화면에 보일 때 지연 로딩)
    case requestQueue       // 앱이 관리하는 재생 대기열 재전송 요청
    case requestArtwork     // 함께 오는 `artworkID` 의 앨범아트 요청 (곡 정보에는 해시만 실린다)
    case requestLog         // 상대 기기의 최근 진단 로그 요청 (진단 화면)
    case setFavorite        // 함께 오는 `favorite` 곡을 즐겨찾기에 추가/해제 (플레이어의 Apple Music 계정)
    case requestFavorite    // 함께 오는 `favorite` 곡의 즐겨찾기 여부 요청
    case requestFavoriteSet // '좋아하는 음악' 목록의 곡 ID 전체 요청 (곡마다 별표를 표시하기 위해)
    case saveQueue          // 함께 오는 `saveQueue` 요청으로 재생 대기열(과 재생한 곡)을 새 플레이리스트로 저장
    case clearQueue         // 재생한 곡 목록과 대기열을 모두 지운다(재생 중인 곡만 남김)
    case setQueueOrder      // 함께 오는 `queueIDs`(지금 곡부터 남은 항목의 새 순서)로 재생 대기열을 고쳐 짠다(순서 변경·삭제)
    case suspendKeepAlive   // 함께 오는 `suspend` 값: true 면 백그라운드 유지(무음 오디오)를 잠시 끈다 — FWPlayer 가 DAC 샘플레이트를 바꿀 수 있게
}

struct CommandMessage: Codable {
    var command: AMRemoteCommand
    var volume: Float? = nil    // setVolume 일 때만 사용
    var seekTime: Double? = nil // seek 일 때만 사용(초)
    var library: LibraryRequest? = nil      // requestLibrary 일 때만 사용
    var play: PlayLibraryRequest? = nil     // playLibrary 일 때만 사용
    var enqueue: EnqueueRequest? = nil      // enqueueNext/enqueueLater 일 때만 사용
    var addToPlaylist: AddToPlaylistRequest? = nil  // addToPlaylist 일 때만 사용
    var saveQueue: SaveQueueRequest? = nil          // saveQueue 일 때만 사용
    var thumbIDs: [String]? = nil           // requestThumbs 일 때만 사용
    /// setVolume 일 때: true 면 드래그 중간값 — 플레이어가 곡 정보를 다시 보내지(에코) 않는다.
    var quiet: Bool? = nil
    var artworkID: String? = nil            // requestArtwork 일 때만 사용
    var favorite: FavoriteRequest? = nil    // setFavorite / requestFavorite 일 때만 사용
    var queueIDs: [String]? = nil           // setQueueOrder 일 때만 사용: 지금 곡부터 남은 항목 ID 의 새 순서
    var suspend: Bool? = nil                // suspendKeepAlive 일 때만 사용
}

/// 리모컨 → 플레이어: 즐겨찾기(별표) 설정/조회 요청
struct FavoriteRequest: Codable, Equatable {
    var storeID: String          // Apple Music 카탈로그 곡 ID
    var loved: Bool? = nil       // setFavorite: true 추가 / false 해제. requestFavorite 에서는 nil
    var title: String? = nil     // 확인 토스트 표시용
}

/// 플레이어 → 리모컨: '좋아하는 음악'(Favorite Songs) 목록에 있는 곡들의 카탈로그 ID 전체
struct FavoriteSetMessage: Codable, Equatable {
    var storeIDs: [String]
    var playlistName: String?    // 찾은 플레이리스트 이름(없으면 nil — 목록을 못 찾음)
    /// 같은 곡들의 보관함 곡 번호(persistentID). 곡 ID 가 비어 있는 곡도 별을 표시하기 위해
    var itemIDs: [String] = []
}

/// 플레이어 → 리모컨: 곡의 즐겨찾기 상태 (loved == nil 이면 조회 실패)
struct FavoriteState: Codable, Equatable {
    var storeID: String
    var loved: Bool?
}

/// 플레이어 → 리모컨: 곡 정보와 분리해서 보내는 앨범아트
struct ArtworkMessage: Codable, Equatable {
    var id: String
    var jpeg: Data?
}

/// 플레이어 → 리모컨: 명령 처리 결과(성공/실패). 리모컨 토스트가 '성공 가정'이 되지 않도록.
struct AckMessage: Codable, Equatable {
    var command: AMRemoteCommand
    var ok: Bool
    var message: String? = nil
    var title: String? = nil     // 대상 곡/플레이리스트 이름(표시용)
}

/// 플레이어 → 리모컨: 지연 요청한 썸네일 묶음
struct ThumbEntry: Codable, Equatable {
    var id: String
    var jpeg: Data?              // nil 이면 아트 없음(재요청 방지용)
}

/// 이 앱이 시작/조작한 재생의 대기열 항목
struct QueueEntry: Codable, Equatable, Identifiable {
    var id: String               // LibraryItem.id
    var title: String
    var artist: String? = nil
    /// Apple Music 곡 ID — 아이패드 보관함에서 곡 번호로 못 찾을 때(플레이리스트에만 있는 곡) 스트리밍으로 대신 재생한다
    var storeID: String? = nil
}

/// 플레이어 → 리모컨: 앱이 관리하는 재생 대기열.
/// 시스템 큐는 읽을 수 없으므로, 이 앱이 setQueue / 다음에 재생 / 맨 뒤 추가 한 내용만 정확히 반영된다.
struct QueueMessage: Codable, Equatable {
    var entries: [QueueEntry]
    /// 이미 재생한 곡(오래된 것부터). 예전 빌드는 보내지 않는다
    var history: [QueueEntry]? = nil
}

/// 아이패드가 읽은 실제 오디오 출력(DAC) 정보
struct AudioOutputInfo: Codable, Equatable {
    var portName: String?        // 예: "USB Audio DAC"
    var portType: String?        // 예: "USBAudio"
    var sampleRate: Double?      // Hz (오디오 세션 하드웨어 샘플레이트)
    var channels: Int?
}

/// 리모컨 → 플레이어: 곡을 사용자 플레이리스트에 추가.
/// 리모컨 → 플레이어: 지금 대기열(지금 곡부터)을 새 플레이리스트로 저장. includeHistory 면 이미 재생한 곡도 앞에 넣는다.
struct SaveQueueRequest: Codable, Equatable {
    var name: String
    var includeHistory: Bool
}

struct AddToPlaylistRequest: Codable, Equatable {
    var itemID: String       // LibraryItem.id (라이브러리 곡 persistentID / "store:" 스트리밍)
    var playlistID: String   // 대상 플레이리스트 persistentID
    var songTitle: String? = nil      // ack 토스트 표시용
    var playlistTitle: String? = nil
    /// 보관함에서 곡 번호로 못 찾을 때 대신 쓸 Apple Music 곡 ID(선택)
    var storeID: String? = nil
}

/// 리모컨 → 플레이어: 현재 재생 큐에 한 곡을 추가(다음/맨뒤).
/// itemID 는 LibraryItem.id — 라이브러리 곡은 persistentID, 스트리밍 곡은 "store:" 접두사.
struct EnqueueRequest: Codable, Equatable {
    var itemID: String
    var title: String? = nil   // 확인 토스트·대기열 표시용(선택)
    var artist: String? = nil
    /// 보관함에서 곡 번호로 못 찾을 때 대신 쓸 Apple Music 곡 ID(선택)
    var storeID: String? = nil
}

// MARK: - 음악 라이브러리 목록 (리모컨 ↔ 플레이어)

/// 라이브러리 목록 분류
enum LibraryCategory: String, Codable, CaseIterable, Identifiable {
    case playlists
    case albums      // 현재 재생 중인 곡의 앨범 수록곡 / 앨범 상세(collectionID)
    case albumLibrary   // 보관함 전체 앨범 목록
    case artistLibrary  // 보관함 전체 아티스트 목록 / 아티스트의 곡(collectionID)
    case songLibrary    // 보관함 전체 곡 목록 (재생은 collectionID "all" + itemID)
    case genreLibrary   // 보관함 장르 목록 / 장르의 곡(collectionID)
    case composerLibrary    // 보관함 작곡가 목록 / 작곡가의 곡(collectionID)
    case downloadedLibrary  // 이 기기에 내려받은(로컬) 곡 목록 (재생은 collectionID "all" + itemID)

    var id: String { rawValue }

    /// 보관함 탭에서 고를 수 있는 분류
    static let browsable: [LibraryCategory] = [.playlists, .albumLibrary, .artistLibrary, .songLibrary,
                                               .genreLibrary, .composerLibrary, .downloadedLibrary]

    var label: String {
        switch self {
        case .playlists: return "플레이리스트"
        case .albums, .albumLibrary: return "앨범"
        case .artistLibrary: return "아티스트"
        case .songLibrary: return "곡"
        case .genreLibrary: return "장르"
        case .composerLibrary: return "작곡가"
        case .downloadedLibrary: return "다운로드됨"
        }
    }
}

/// 리모컨 → 플레이어: 목록 요청.
/// - collectionID 있음: 그 플레이리스트/앨범의 수록곡
/// - current == true: 지금 재생 중인 곡의 앨범 / 재생 중인 플레이리스트의 수록곡(플레이어가 찾아서 응답)
/// - 둘 다 없음 + playlists: 전체 플레이리스트 트리
struct LibraryRequest: Codable, Hashable {
    var category: LibraryCategory
    var collectionID: String? = nil
    var current: Bool? = nil
    /// 전체 목록(앨범·아티스트·곡)의 정렬. nil 이면 기본(제목/이름순).
    var sort: LibrarySort? = nil
    /// 정렬한 뒤 앞에서부터 이 개수만 보낸다(홈의 '최근 추가' 그리드처럼 일부만 필요할 때). nil 이면 전부.
    var limit: Int? = nil

    /// 보관함 첫 화면의 '최근 추가' 그리드 요청(앨범 최근 추가순 20개). 디스크에도 저장해 앱을 켜면 바로 보이게 한다.
    static let homeRecent = LibraryRequest(category: .albumLibrary, sort: .recent, limit: 20)

    /// 전체 목록 요청. 기본 정렬(제목)은 nil 로 정규화해 캐시 키·디스크 캐시와 같게 둔다.
    static func browse(_ category: LibraryCategory, sort: LibrarySort = .title, limit: Int? = nil) -> LibraryRequest {
        LibraryRequest(category: category, sort: sort == .title ? nil : sort, limit: limit)
    }
}

/// 보관함 전체 목록의 정렬 기준
enum LibrarySort: String, Codable, CaseIterable, Identifiable {
    case title      // 제목(앨범·곡) / 이름(아티스트)
    case artist     // 아티스트
    case recent     // 최근 추가
    case reversed   // 역순 (상세 화면 전용: 원래 순서를 뒤집는다)

    var id: String { rawValue }

    func label(for category: LibraryCategory) -> String {
        switch self {
        case .title:  return [.artistLibrary, .genreLibrary, .composerLibrary].contains(category) ? "이름" : "제목"
        case .artist: return "아티스트"
        case .recent: return "최근 추가"
        case .reversed: return "역순"
        }
    }

    /// 플레이리스트·아티스트·장르·작곡가 상세(곡 목록)에서 고를 수 있는 정렬. 선택하지 않으면 원래(재생목록) 순서.
    static let detailOptions: [LibrarySort] = [.title, .artist, .recent, .reversed]

    /// 분류별로 고를 수 있는 정렬 (플레이리스트는 폴더 구조가 있어 정렬을 고르지 않는다)
    static func options(for category: LibraryCategory) -> [LibrarySort] {
        switch category {
        case .albumLibrary, .songLibrary, .downloadedLibrary: return [.title, .artist, .recent]
        case .artistLibrary: return [.title, .recent]
        default: return []
        }
    }
}

/// 리모컨 → 플레이어: 재생 요청.
/// collectionID 의 플레이리스트/앨범을 큐로 하고, itemID 가 있으면 그 곡부터 재생.
struct PlayLibraryRequest: Codable, Equatable {
    var category: LibraryCategory
    var collectionID: String? = nil
    var itemID: String? = nil
    var shuffle: Bool? = nil     // true 셔플 켬 / false 셔플 끔 / nil 그대로
    /// 임의의 카탈로그 store ID 목록(플레이리스트 등)을 그대로 큐로 재생. itemID 가 있으면 그 곡부터.
    var storeIDs: [String]? = nil
    /// storeIDs 와 같은 순서의 곡 제목, 그리고 아티스트 — 아이패드의 재생 대기열 목록에 이름을 표시하기 위해(선택)
    var storeTitles: [String]? = nil
    var storeArtist: String? = nil
    /// 이 항목들(보관함 곡 ID 또는 "store:ID")을 이 순서 그대로 재생 큐로 만든다 — '지금 재생'(한 곡)과
    /// 보관함이 아닌 목록에서의 '여기서부터 재생'에 쓴다. 대기열 화면에 이름이 보이도록 제목·아티스트를 함께 보낸다.
    var queue: [QueueEntry]? = nil
    /// true 면 queue 의 곡들을 맨 앞에 넣고, 지금 곡 뒤에 있던 기존 대기열은 그 뒤에 그대로 이어 붙인다(대기열을 지우지 않는다)
    var keepQueue: Bool? = nil
    /// 재생한 곡 목록의 이 번호부터를 다시 재생하는 요청이면 그 번호. 대기열 맨 앞으로 옮겨진 곡들을 재생한 곡 목록에서 뺀다.
    var trimHistoryFrom: Int? = nil
    /// 리모컨의 '내 순서'. 지정하면 컬렉션 곡을 이 ID 순서로 큐에 넣는다(없는 곡은 원래 순서로 뒤에).
    var orderedIDs: [String]? = nil
    /// 전체 곡(songLibrary) 재생 시 화면에서 고른 정렬 — 이 순서로 큐를 만든다. nil 이면 제목순.
    var sort: LibrarySort? = nil
}

/// 목록의 한 항목 (앨범아트 없이 가벼운 텍스트만)
struct LibraryItem: Codable, Equatable, Identifiable, Hashable {
    var id: String               // MPMediaEntityPersistentID 문자열
    var title: String
    var subtitle: String? = nil  // 아티스트 / 곡 수 등
    var duration: Double? = nil  // 노래일 때 길이(초)
    var count: Int? = nil        // 플레이리스트/앨범일 때 곡 수
    var number: Int? = nil       // 앨범 수록곡일 때 트랙 번호
    var isFolder: Bool? = nil    // 플레이리스트 폴더 여부
    var parentID: String? = nil  // 상위 플레이리스트 폴더 ID (최상위면 nil)
    var artworkJPEG: Data? = nil // 작은 앨범아트 썸네일(플레이리스트/곡)
    var albumID: String? = nil   // 라이브러리 곡이 속한 앨범 persistentID ("앨범으로 이동"용)
    var albumTitle: String? = nil // 그 앨범 제목
    var storeID: String? = nil   // Apple Music 카탈로그 곡 ID (즐겨찾기용, 라이브러리 곡이 스트리밍 곡일 때)

    /// 즐겨찾기에 쓸 카탈로그 곡 ID: 라이브러리 곡이면 storeID, 카탈로그 곡("store:ID")이면 그 ID
    /// 부제("아티스트 · 앨범")에서 아티스트 부분
    var artistName: String? {
        guard let s = subtitle?.components(separatedBy: " · ").first, !s.isEmpty else { return nil }
        return s
    }

    var favoriteStoreID: String? {
        if let storeID, !storeID.isEmpty { return storeID }
        if id.hasPrefix("store:") { return String(id.dropFirst("store:".count)) }
        return nil
    }
}

/// 플레이어 → 리모컨: 목록 응답
struct LibraryListMessage: Codable, Equatable {
    var request: LibraryRequest
    var items: [LibraryItem]
    var totalCount: Int          // 잘리기 전 전체 개수
    var error: String? = nil     // 권한 없음 등
    /// current 요청일 때 플레이어가 찾아낸 앨범/플레이리스트 (재생 요청에 이 ID 를 쓴다)
    var collectionID: String? = nil
    var collectionTitle: String? = nil
    var collectionSubtitle: String? = nil
    /// 카탈로그 앨범의 고해상도 앨범아트 URL (리모컨이 직접 받아서 크게 표시)
    var collectionArtworkURL: String? = nil
    /// 응답한 플레이어 앱의 build 번호 (리모컨과 다르면 경고 표시)
    var playerBuild: String? = nil
    /// 찾는 과정 진단(실패 원인 확인용)
    var detail: String? = nil
}

/// 플레이어(아이패드) → 리모컨(아이폰) 으로 보내는 현재 재생 상태
struct NowPlayingMessage: Codable, Equatable {
    var title: String
    var artist: String
    var album: String
    var isPlaying: Bool
    var volume: Float
    var artworkJPEG: Data?
    /// 앨범아트의 해시. 전송 시에는 artworkJPEG 대신 이 값만 싣고, 리모컨이 캐시에 없을 때만 따로 요청한다.
    var artworkID: String? = nil
    // 추가 메타데이터 / 모드 (라이브러리 곡일 때만 일부 채워짐)
    var composer: String? = nil
    var albumArtist: String? = nil
    var releaseDate: String? = nil
    var repeatMode: Int? = nil      // 0 없음, 1 한곡, 2 전체
    var shuffleMode: Int? = nil     // 0 끔, 1 켬
    /// 라이브러리 곡에 내장된 가사(있을 때만) — Apple Music 싱크 가사는 불가
    var lyrics: String? = nil
    /// 재생 중인 앱 소스 ("music" / "classical") — 리모컨 외형 테마 전환용
    var sourceApp: String? = nil
    /// MusicKit/iTunes 카탈로그에서 받아온 상세 정보
    var catalog: CatalogInfo? = nil
    /// 라이브러리 곡일 때 현재 곡 / 앨범의 persistentID (라이브러리 탭에서 앨범 목차·현재 곡 표시용)
    var itemID: String? = nil
    var albumID: String? = nil
    /// Apple Music 카탈로그 곡 ID (스트리밍 곡의 앨범 목차에서 현재 곡 표시용)
    var storeID: String? = nil
    /// 아이패드의 실제 출력 경로/샘플레이트 (USB DAC 등)
    var output: AudioOutputInfo? = nil
}

/// MusicKit(우선) 또는 iTunes 검색으로 얻은 카탈로그 상세 정보 — 화면에 표시용
struct CatalogInfo: Codable, Equatable {
    var source: String? = nil          // "MusicKit" / "iTunes"
    var workName: String? = nil        // 작품(클래식)
    var movementName: String? = nil    // 악장(클래식)
    var movementNumber: Int? = nil
    var movementCount: Int? = nil
    var composerName: String? = nil
    var genres: [String]? = nil
    var albumTitle: String? = nil
    var trackNumber: Int? = nil
    var discNumber: Int? = nil
    var durationSeconds: Double? = nil
    var releaseDate: String? = nil
    var isExplicit: Bool? = nil
    var isrc: String? = nil
    var appleMusicURL: String? = nil
    /// MusicKit 이 알려 주는 제공 음질(예: 무손실·하이레스·Dolby Atmos). 사람이 읽는 문구는 qualityText.
    var audioVariants: [String]? = nil
}

extension CatalogInfo {
    /// 배지용 한 단어: 제공 음질 중 가장 높은 것(하이레스 무손실 > 무손실). 그 밖에는 nil.
    var badgeQuality: String? {
        guard let v = audioVariants?.map({ $0.lowercased() }) else { return nil }
        if v.contains(where: { $0.contains("hires") || $0.contains("highres") }) { return "하이레스 무손실" }
        if v.contains(where: { $0.contains("lossless") }) { return "무손실" }
        return nil
    }

    /// 제공 음질을 한국어로 요약. 값이 없으면 nil.
    var qualityText: String? {
        guard let v = audioVariants, !v.isEmpty else { return nil }
        var out: [String] = []
        for raw in v {
            let s = raw.lowercased()
            let label: String
            if s.contains("hires") || s.contains("highres") { label = "하이레스 무손실" }
            else if s.contains("lossless") { label = "무손실" }
            else if s.contains("atmos") { label = "Dolby Atmos" }
            else if s.contains("spatial") { label = "공간 음향" }
            else if s.contains("dolby") { label = "Dolby Audio" }
            else if s.contains("lossy") { label = "AAC" }
            else { label = raw }
            if !out.contains(label) { out.append(label) }
        }
        return out.joined(separator: " · ")
    }
}

/// 재생 진행 위치 (자주 전송되는 가벼운 패킷 — 앨범아트 미포함)
struct PlaybackPosition: Codable {
    var elapsed: Double     // 경과(초)
    var duration: Double    // 전체 길이(초)
    var isPlaying: Bool
}

/// 한 줄로 양방향 송수신하기 위한 봉투(필요한 항목만 채워짐)
struct Packet: Codable {
    var command: CommandMessage? = nil
    var nowPlaying: NowPlayingMessage? = nil
    var position: PlaybackPosition? = nil
    var library: LibraryListMessage? = nil
    var ack: AckMessage? = nil
    var thumbs: [ThumbEntry]? = nil
    var queue: QueueMessage? = nil
    /// 지연 측정: 리모컨이 보낸 시각(CFAbsoluteTime)을 플레이어가 그대로 pong 으로 돌려준다.
    var ping: Double? = nil
    var pong: Double? = nil
    var artwork: ArtworkMessage? = nil
    /// 보낸 기기의 앱 빌드 번호(핑/퐁에 실려 서로 빌드가 다른지 진단 화면에서 보여준다)
    var build: String? = nil
    /// requestLog 에 대한 응답: 최근 진단 로그
    var log: [String]? = nil
    /// 즐겨찾기 상태 응답
    var favorite: FavoriteState? = nil
    var favoriteSet: FavoriteSetMessage? = nil
}

extension Packet {
    /// 통신 통계용 종류 이름
    var kind: String {
        if let c = command { return "cmd:\(c.command.rawValue)" }
        if nowPlaying != nil { return "nowPlaying" }
        if position != nil { return "position" }
        if library != nil { return "library" }
        if ack != nil { return "ack" }
        if thumbs != nil { return "thumbs" }
        if artwork != nil { return "artwork" }
        if log != nil { return "log" }
        if favorite != nil { return "favorite" }
        if favoriteSet != nil { return "favoriteSet" }
        if queue != nil { return "queue" }
        if ping != nil { return "ping" }
        if pong != nil { return "pong" }
        return "other"
    }
}

extension AudioOutputInfo {
    /// "44.1 kHz" / "48 kHz"
    var rateText: String? {
        guard let r = sampleRate, r > 0 else { return nil }
        let k = r / 1000
        return k.truncatingRemainder(dividingBy: 1) == 0 ? String(format: "%.0f kHz", k) : String(format: "%.1f kHz", k)
    }
    /// "USB Audio DAC · 48 kHz"
    var summary: String {
        [portName, rateText].compactMap { $0 }.joined(separator: " · ")
    }
    var isUSB: Bool { portType == "USBAudio" }
}

/// 카탈로그가 제공하는 음질과 실제 출력 샘플레이트가 어긋나 보일 때의 안내 문구.
/// 제공 음질은 "이 곡이 제공되는 음질"이고 샘플레이트는 "출력 장치 설정"이라 서로 다를 수 있다 — 단정하지 않고 확인을 권한다.
enum AudioQualityHint {
    static func message(variants: [String]?, sampleRate: Double?) -> String? {
        guard let variants, let rate = sampleRate, rate > 0 else { return nil }
        let hiRes = variants.contains {
            let s = $0.lowercased()
            return s.contains("hires") || s.contains("highres")
        }
        guard hiRes, rate <= 48_000 else { return nil }
        let text = AudioOutputInfo(sampleRate: rate).rateText ?? "\(Int(rate)) Hz"
        return "하이레스 무손실을 제공하는 곡인데 출력은 \(text)입니다. 곡 자체가 48kHz 이하이거나, 재생 시작 직후에 읽은 값이거나, "
            + "오디오 품질 설정(설정 › 음악)일 수 있습니다. DAC 표시로 확인하세요."
    }
}

extension NowPlayingMessage {
    /// 음질·출력 정보 문구(메뉴·상세 화면 표시용). 표시할 정보가 없으면 빈 배열.
    var outputLines: [String] {
        var lines: [String] = []
        // 외장하드 파일 재생(FWPlayer): FWPlayer 가 알려 준 음원 형식. 아이패드 오디오 세션 값이 아니다.
        if let out = output, out.portType == "FWPlayer" {
            if let format = out.portName, !format.isEmpty { lines.append("음원 형식(FWPlayer가 알려 준 값): \(format)") }
            if let c = catalog?.source, !c.isEmpty { lines.append("곡 정보: \(c)") }
            return lines
        }
        if let out = output, !out.summary.isEmpty {
            lines.append("출력 샘플레이트(참고): \(out.summary)" + (out.isUSB ? "" : " (USB DAC 아님)"))
        }
        if let q = catalog?.qualityText { lines.append("제공 음질(카탈로그): \(q)") }
        if let hint = AudioQualityHint.message(variants: catalog?.audioVariants, sampleRate: output?.sampleRate) {
            lines.append(hint)
        }
        if !lines.isEmpty {
            lines.append("※ 샘플레이트는 아이패드 오디오 세션 값, 제공 음질은 카탈로그 정보입니다. 실제 값은 DAC 표시를 확인하세요.")
        }
        return lines
    }
}

/// 음악 플레이어가 곡을 불러오는 동안 제목 자리에 넣는 시스템 임시 문구("로드 중…", "Loading…").
/// 이 문구로 카탈로그를 검색하거나 앨범아트를 고정하면 엉뚱한 앨범(예: Lorde)이 걸리므로 구별해서 건너뛴다.
enum PlaceholderTitle {
    private static let names: Set<String> = ["로드 중", "로딩 중", "불러오는 중", "loading", "chargement", "wird geladen", "carregando", "cargando", "caricamento"]

    static func isPlaceholder(_ title: String) -> Bool {
        let t = title.lowercased()
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return names.contains(t)
    }
}
