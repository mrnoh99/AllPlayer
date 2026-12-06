import Foundation

/// 재생한 곡 목록의 저장·복원 — 아이패드 앱을 껐다 켜도 이어지게 한다.
/// UserDefaults 를 주입할 수 있어 단위 테스트에서 별도 저장소로 확인한다.
enum QueueHistoryStore {
    static let key = "queueHistory.v1"

    static func load(from defaults: UserDefaults = .standard) -> [QueueEntry] {
        guard let data = defaults.data(forKey: key),
              let list = try? JSONDecoder().decode([QueueEntry].self, from: data) else { return [] }
        return Array(list.suffix(QueueLogic.historyCap))
    }

    static func save(_ history: [QueueEntry], to defaults: UserDefaults = .standard) {
        let kept = Array(history.suffix(QueueLogic.historyCap))
        if kept.isEmpty {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(kept) { defaults.set(data, forKey: key) }
    }
}
