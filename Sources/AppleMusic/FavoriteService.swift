import Foundation
import MusicKit

/// Apple Music 즐겨찾기(별표) — 플레이어(아이패드)의 Apple Music 계정에서 실행한다.
/// Apple 은 즐겨찾기 API(POST/DELETE /v1/me/favorites?ids[songs]=ID)와 곡 평점(좋아요 1,
/// PUT/DELETE /v1/me/ratings/songs/{id})을 따로 두므로 둘 다 시도하고, 하나라도 성공하면 성공으로 본다.
/// 각 시도의 결과는 진단 로그에 남겨 어느 경로가 되는지 알 수 있게 한다.
enum FavoriteService {
    enum Failure: Error { case notAuthorized, badURL, all(String) }

    private static func ensureAuthorized() async throws {
        var status = MusicAuthorization.currentStatus
        if status == .notDetermined { status = await MusicAuthorization.request() }
        guard status == .authorized else { throw Failure.notAuthorized }
    }

    private static func ratingURL(_ storeID: String) -> URL? {
        URL(string: "https://api.music.apple.com/v1/me/ratings/songs/" + storeID)
    }

    private static func favoritesURL(_ storeID: String) -> URL? {
        URL(string: "https://api.music.apple.com/v1/me/favorites?ids%5Bsongs%5D=" + storeID)
    }

    /// 지금 평점이 좋아요(1)인지 (평점이 없으면 false). 즐겨찾기 API 로 넣은 별표는 여기에 나타나지 않을 수 있다.
    static func isLoved(storeID: String) async throws -> Bool {
        try await ensureAuthorized()
        guard let url = URL(string: "https://api.music.apple.com/v1/me/ratings/songs?ids=" + storeID) else { throw Failure.badURL }
        let response = try await MusicDataRequest(urlRequest: URLRequest(url: url)).response()
        return FavoriteLogic.isLoved(fromRatingsResponse: response.data)
    }

    /// 즐겨찾기 추가/해제. Apple Music 의 별(즐겨찾기)은 곡 평점 1 이다(추가·해제 왕복이 확인된 공개 구현 기준):
    ///   추가: PUT /v1/me/ratings/songs/{id}  {"type":"rating","attributes":{"value":1}}
    ///   해제: DELETE /v1/me/ratings/songs/{id}
    /// 추가는 평점 API 를 먼저 쓰고, 실패했을 때만 즐겨찾기 API(POST /v1/me/favorites)로 대신한다 — 즐겨찾기 API 로 넣은
    /// 항목은 평점 삭제로 지워지지 않을 수 있어 평소에는 쓰지 않는다.
    /// 해제는 평점 삭제와 즐겨찾기 삭제를 모두 시도한다(예전에 즐겨찾기 API 로 넣은 항목도 지우기 위해).
    /// 모든 시도가 실패했을 때만 오류를 던진다(오류에는 각 시도의 사유가 담긴다).
    /// 반환: 각 시도의 결과 요약(HTTP 상태 포함) — 리모컨 로그에도 남겨 어느 경로가 되는지 바로 볼 수 있게 한다.
    @discardableResult
    static func setLoved(storeID: String, loved: Bool) async throws -> String {
        try await ensureAuthorized()
        var succeeded = false
        var errors: [String] = []
        var summary: [String] = []

        func attempt(_ label: String, _ request: URLRequest) async {
            do {
                let response = try await MusicDataRequest(urlRequest: request).response()
                succeeded = true
                let code = (response.urlResponse as? HTTPURLResponse)?.statusCode ?? 0
                let body = String(data: response.data.prefix(80), encoding: .utf8) ?? ""
                summary.append("\(label) 성공(HTTP \(code)\(body.isEmpty ? "" : " " + body))")
                AppLog.shared.add("즐겨찾기", "\(label) 성공 HTTP \(code) \(body)")
            } catch {
                errors.append("\(label): " + String(String(describing: error).prefix(90)))
                summary.append("\(label) 실패")
                AppLog.shared.add("즐겨찾기", "\(label) 실패 — \(error)")
            }
        }

        func ratingRequest() -> URLRequest? {
            guard let url = ratingURL(storeID) else { return nil }
            var request = URLRequest(url: url)
            if loved {
                request.httpMethod = "PUT"
                request.httpBody = FavoriteLogic.lovedBody
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            } else {
                request.httpMethod = "DELETE"
            }
            return request
        }

        func favoritesRequest() -> URLRequest? {
            guard let url = favoritesURL(storeID) else { return nil }
            var request = URLRequest(url: url)
            if loved {
                request.httpMethod = "POST"
                request.httpBody = FavoriteLogic.favoriteBody(storeID: storeID)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            } else {
                request.httpMethod = "DELETE"
            }
            return request
        }

        // 평점 API 는 성공해도 '좋아하는 음악'(별)에 반영되지 않는 것이 기기 로그로 확인됐다.
        // 별은 즐겨찾기 API 로 넣고 뺀다. 평점은 즐겨찾기 API 가 실패했을 때의 대체 수단 / 해제 때의 보조 수단이다.
        if loved {
            if let r = favoritesRequest() { await attempt("즐겨찾기 API 추가", r) }
            if !succeeded, let r = ratingRequest() { await attempt("평점 API 추가(대체)", r) }
        } else {
            if let r = favoritesRequest() { await attempt("즐겨찾기 API 해제", r) }
            if let r = ratingRequest() { await attempt("평점 API 해제", r) }
        }

        if !succeeded { throw Failure.all(errors.joined(separator: " / ")) }
        return summary.joined(separator: ", ")
    }
}
