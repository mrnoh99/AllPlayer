import Foundation
import UIKit
import MusicKit

/// 제목·아티스트로 카탈로그를 조회해 **앨범아트 + 상세 메타데이터**를 받아온다.
///
/// **하이브리드**: MusicKit(정확·풍부) 우선 → 실패하면 iTunes Search API(인증 불필요) 폴백.
/// 결과는 곡별로 캐시한다. 공개 메서드는 메인 스레드에서 호출하고 completion 도 메인으로 돌려준다.
final class CatalogArtworkFetcher {
    static let shared = CatalogArtworkFetcher()

    struct Result { var artwork: Data?; var info: CatalogInfo? }
    struct AlbumTrack: Equatable { var number: Int?; var title: String; var storeID: String? = nil }
    struct AlbumResult: Equatable { var albumStoreID: String? = nil; var tracks: [AlbumTrack] = [] }

    /// 곡별 카탈로그 결과(600px 앨범아트 포함). 메모리 절약을 위해 최근 40곡까지만 보관
    private let cache = BoundedCache<String, Result>(capacity: 40)
    private var inFlight: Set<String> = []
    private var albumCache: [String: AlbumResult] = [:]
    private var albumInFlight: Set<String> = []
    private let pixel = 600

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy. M. d."; return f
    }()

    private func key(_ title: String, _ artist: String, _ album: String) -> String {
        "\(title)|\(artist)|\(album)".lowercased()
    }

    /// 캐시에 있으면 즉시, 없으면 비동기로 받아 completion(메인) 호출.
    func lookup(title: String, artist: String, album: String,
                completion: @escaping (Result) -> Void) {
        guard !title.isEmpty else { completion(Result()); return }
        let k = key(title, artist, album)
        if let r = cache.value(for: k) { completion(r); return }
        guard !inFlight.contains(k) else { completion(Result()); return }   // 중복 요청 방지
        inFlight.insert(k)
        let pixel = self.pixel
        Task {
            let result = await Self.fetch(title: title, artist: artist, album: album, pixel: pixel)
            await MainActor.run {
                self.inFlight.remove(k)
                if result.artwork != nil || result.info != nil { self.cache.set(result, for: k) }
                completion(result)
            }
        }
    }

    private static func fetch(title: String, artist: String, album: String, pixel: Int) async -> Result {
        if let r = await fetchFromMusicKit(title: title, artist: artist, pixel: pixel),
           (r.artwork != nil || r.info != nil) {
            return r
        }
        return await fetchFromITunes(title: title, artist: artist, pixel: pixel) ?? Result()
    }

    // MARK: - 전체 앨범 트랙 목록 (MusicKit 앨범→트랙 우선, iTunes lookup 폴백)

    /// 현재 앨범의 전체 트랙(+store ID) 을 받아온다(앨범 단위 캐시). completion 은 메인 스레드.
    func albumTracks(title: String, artist: String, album: String,
                     completion: @escaping (AlbumResult) -> Void) {
        guard !album.isEmpty else { completion(AlbumResult()); return }
        let k = "\(artist)|\(album)".lowercased()
        if let c = albumCache[k] { completion(c); return }
        guard !albumInFlight.contains(k) else { completion(AlbumResult()); return }
        albumInFlight.insert(k)
        Task {
            let result = await Self.fetchAlbumResult(title: title, artist: artist, album: album)
            await MainActor.run {
                self.albumInFlight.remove(k)
                if !result.tracks.isEmpty { self.albumCache[k] = result }
                completion(result)
            }
        }
    }

    private static func fetchAlbumResult(title: String, artist: String, album: String) async -> AlbumResult {
        if let mk = await musicKitAlbum(artist: artist, album: album), !mk.tracks.isEmpty { return mk }
        return await itunesAlbum(title: title, artist: artist, album: album) ?? AlbumResult()
    }

    private static func musicKitAlbum(artist: String, album: String) async -> AlbumResult? {
        var status = MusicAuthorization.currentStatus
        if status == .notDetermined { status = await MusicAuthorization.request() }
        guard status == .authorized else { return nil }
        do {
            let term = [artist, album].filter { !$0.isEmpty }.joined(separator: " ")
            var req = MusicCatalogSearchRequest(term: term, types: [Album.self])
            req.limit = 10
            let resp = try await req.response()
            guard let best = bestAlbumMatch(resp.albums, album: album, artist: artist) else { return nil }
            let detailed = try await best.with([.tracks])
            guard let tracks = detailed.tracks, !tracks.isEmpty else { return nil }
            return AlbumResult(albumStoreID: best.id.rawValue,
                               tracks: tracks.map {
                                   AlbumTrack(number: $0.trackNumber, title: $0.title, storeID: $0.id.rawValue)
                               })
        } catch {
            return nil
        }
    }

    private static func bestAlbumMatch(_ albums: MusicItemCollection<Album>,
                                       album: String, artist: String) -> Album? {
        let al = album.lowercased(), a = artist.lowercased()
        let scored = albums.map { alb -> (Album, Int) in
            (alb, score(candidateTitle: alb.title, candidateArtist: alb.artistName, t: al, a: a))
        }
        return scored.max(by: { $0.1 < $1.1 })?.0 ?? albums.first
    }

    private static func itunesAlbum(title: String, artist: String, album: String) async -> AlbumResult? {
        guard let collectionId = await itunesCollectionId(title: title, artist: artist) else { return nil }
        guard var comps = URLComponents(string: "https://itunes.apple.com/lookup") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "id", value: String(collectionId)),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "300")
        ]
        if let region = Locale.current.region?.identifier {
            comps.queryItems?.append(URLQueryItem(name: "country", value: region))
        }
        guard let url = comps.url else { return nil }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let resp = try JSONDecoder().decode(ITunesResponse.self, from: data)
            let songs = resp.results.filter { $0.wrapperType == "track" && ($0.trackName?.isEmpty == false) }
            let sorted = songs.sorted {
                ($0.discNumber ?? 1, $0.trackNumber ?? 0) < ($1.discNumber ?? 1, $1.trackNumber ?? 0)
            }
            let tracks = sorted.map {
                AlbumTrack(number: $0.trackNumber, title: $0.trackName ?? "", storeID: $0.trackId.map(String.init))
            }
            return tracks.isEmpty ? nil : AlbumResult(albumStoreID: String(collectionId), tracks: tracks)
        } catch {
            return nil
        }
    }

    private static func itunesCollectionId(title: String, artist: String) async -> Int? {
        let term = [artist, title].filter { !$0.isEmpty }.joined(separator: " ")
        guard var comps = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "15")
        ]
        if let region = Locale.current.region?.identifier {
            comps.queryItems?.append(URLQueryItem(name: "country", value: region))
        }
        guard let url = comps.url else { return nil }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let resp = try JSONDecoder().decode(ITunesResponse.self, from: data)
            return bestITunesMatch(resp.results, title: title, artist: artist)?.collectionId
        } catch {
            return nil
        }
    }

    // MARK: - MusicKit (정확·풍부; App ID에 MusicKit 활성화 + 구독 필요)

    private static func fetchFromMusicKit(title: String, artist: String, pixel: Int) async -> Result? {
        var status = MusicAuthorization.currentStatus
        if status == .notDetermined { status = await MusicAuthorization.request() }
        guard status == .authorized else { return nil }
        do {
            let term = [artist, title].filter { !$0.isEmpty }.joined(separator: " ")
            var request = MusicCatalogSearchRequest(term: term, types: [Song.self])
            request.limit = 15
            let response = try await request.response()
            guard let song = bestMusicKitMatch(response.songs, title: title, artist: artist) else { return nil }

            var info = CatalogInfo(source: "MusicKit")
            info.workName = song.workName
            info.movementName = song.movementName
            info.movementNumber = song.movementNumber
            info.movementCount = song.movementCount
            info.composerName = song.composerName
            info.genres = song.genreNames.isEmpty ? nil : song.genreNames
            info.albumTitle = song.albumTitle
            info.trackNumber = song.trackNumber
            info.discNumber = song.discNumber
            info.durationSeconds = song.duration
            if let d = song.releaseDate { info.releaseDate = dateFormatter.string(from: d) }
            info.isExplicit = (song.contentRating == .explicit)
            info.isrc = song.isrc
            info.audioVariants = song.audioVariants?.map { String(describing: $0) }
            info.appleMusicURL = song.url?.absoluteString

            var art: Data?
            if let url = song.artwork?.url(width: pixel, height: pixel),
               let (data, _) = try? await URLSession.shared.data(from: url) {
                art = UIImage(data: data)?.jpegData(compressionQuality: 0.85) ?? data
            }
            return Result(artwork: art, info: info)
        } catch {
            return nil
        }
    }

    private static func bestMusicKitMatch(_ songs: MusicItemCollection<Song>,
                                          title: String, artist: String) -> Song? {
        let t = title.lowercased(), a = artist.lowercased()
        let scored = songs.map { song -> (Song, Int) in
            (song, score(candidateTitle: song.title, candidateArtist: song.artistName, t: t, a: a))
        }
        return scored.max(by: { $0.1 < $1.1 })?.0 ?? songs.first
    }

    // MARK: - iTunes Search API (인증 불필요 폴백)

    private static func fetchFromITunes(title: String, artist: String, pixel: Int) async -> Result? {
        let term = [artist, title].filter { !$0.isEmpty }.joined(separator: " ")
        guard var comps = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "15")
        ]
        if let region = Locale.current.region?.identifier {
            comps.queryItems?.append(URLQueryItem(name: "country", value: region))
        }
        guard let url = comps.url else { return nil }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let response = try JSONDecoder().decode(ITunesResponse.self, from: data)
            guard let best = bestITunesMatch(response.results, title: title, artist: artist) else { return nil }

            var info = CatalogInfo(source: "iTunes")
            info.composerName = best.composerName
            info.genres = best.primaryGenreName.map { [$0] }
            info.albumTitle = best.collectionName
            info.trackNumber = best.trackNumber
            info.discNumber = best.discNumber
            if let ms = best.trackTimeMillis { info.durationSeconds = Double(ms) / 1000 }
            if let rd = best.releaseDate, let d = ISO8601DateFormatter().date(from: rd) {
                info.releaseDate = dateFormatter.string(from: d)
            }
            info.isExplicit = best.trackExplicitness == "explicit"
            info.appleMusicURL = best.trackViewUrl

            var art: Data?
            if let artURL = best.artworkURL(size: pixel),
               let (imgData, _) = try? await URLSession.shared.data(from: artURL) {
                art = UIImage(data: imgData)?.jpegData(compressionQuality: 0.85) ?? imgData
            }
            return Result(artwork: art, info: info)
        } catch {
            return nil
        }
    }

    private static func bestITunesMatch(_ tracks: [ITunesTrack], title: String, artist: String) -> ITunesTrack? {
        let t = title.lowercased(), a = artist.lowercased()
        let scored = tracks.map { track -> (ITunesTrack, Int) in
            (track, score(candidateTitle: track.trackName ?? "", candidateArtist: track.artistName ?? "", t: t, a: a))
        }
        return scored.max(by: { $0.1 < $1.1 })?.0 ?? tracks.first
    }

    // MARK: - 매칭 점수 (공통)

    private static func score(candidateTitle: String, candidateArtist: String, t: String, a: String) -> Int {
        var s = 0
        let ct = candidateTitle.lowercased()
        if ct == t { s += 3 } else if !ct.isEmpty, ct.contains(t) || t.contains(ct) { s += 1 }
        let ca = candidateArtist.lowercased()
        if ca == a { s += 2 } else if !a.isEmpty, ca.contains(a) || a.contains(ca) { s += 1 }
        return s
    }
}

private struct ITunesResponse: Decodable {
    let results: [ITunesTrack]
}

private struct ITunesTrack: Decodable {
    let wrapperType: String?
    let collectionId: Int?
    let trackId: Int?
    let trackName: String?
    let artistName: String?
    let collectionName: String?
    let composerName: String?
    let primaryGenreName: String?
    let trackNumber: Int?
    let discNumber: Int?
    let trackTimeMillis: Int?
    let releaseDate: String?
    let trackExplicitness: String?
    let trackViewUrl: String?
    let artworkUrl100: String?

    /// 100x100 썸네일 URL을 원하는 해상도로 바꾼다.
    func artworkURL(size: Int) -> URL? {
        guard let s = artworkUrl100 else { return nil }
        let big = s.replacingOccurrences(of: "100x100bb", with: "\(size)x\(size)bb")
                   .replacingOccurrences(of: "100x100", with: "\(size)x\(size)")
        return URL(string: big)
    }
}
