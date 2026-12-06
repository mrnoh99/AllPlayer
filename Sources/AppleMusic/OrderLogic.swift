import Foundation

/// '내 순서' 적용 — 순수 로직(단위 테스트 대상).
enum CustomOrder {
    /// 저장된 순서에서, 목록에 더 이상 없는 ID 를 걷어낸다(삭제된 곡을 계속 기억하지 않도록). 순서는 유지.
    static func prune(_ order: [String], keeping valid: Set<String>) -> [String] {
        order.filter { valid.contains($0) }
    }

    /// order 에 있는 ID 순서를 우선하고, 없는 항목은 원래 순서대로 뒤에 둔다.
    /// 같은 ID 가 여러 번 나오면 첫 위치만 쓰고, order 에만 있고 items 에 없는 ID 는 무시한다.
    static func apply<T>(_ items: [T], order: [String]?, id: (T) -> String) -> [T] {
        guard let order, !order.isEmpty else { return items }
        var pos: [String: Int] = [:]
        for (i, key) in order.enumerated() where pos[key] == nil { pos[key] = i }
        return items.enumerated().sorted { a, b in
            let pa = pos[id(a.element)] ?? Int.max
            let pb = pos[id(b.element)] ?? Int.max
            return pa != pb ? pa < pb : a.offset < b.offset
        }.map { $0.element }
    }
}
