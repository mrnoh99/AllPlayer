import Foundation

/// 곡 목록 빠른 이동용 첫 글자(가나다 · ABC · #) — 순수 로직(단위 테스트 대상).
enum IndexLogic {
    /// 한글 초성 19개를 쌍자음을 합쳐 14개 글자로 (ㄲ→ㄱ, ㄸ→ㄷ, ㅃ→ㅂ, ㅆ→ㅅ, ㅉ→ㅈ)
    private static let hangulInitials: [String] =
        ["ㄱ", "ㄱ", "ㄴ", "ㄷ", "ㄷ", "ㄹ", "ㅁ", "ㅂ", "ㅂ", "ㅅ", "ㅅ", "ㅇ", "ㅈ", "ㅈ", "ㅊ", "ㅋ", "ㅌ", "ㅍ", "ㅎ"]
    private static let jamoCollapse: [String: String] = ["ㄲ": "ㄱ", "ㄸ": "ㄷ", "ㅃ": "ㅂ", "ㅆ": "ㅅ", "ㅉ": "ㅈ"]

    /// 제목의 첫 글자를 목록 색인 글자로. 한글은 초성, 라틴 문자는 대문자(악센트 제거), 그 외(숫자·기호)는 "#".
    static func initial(of title: String) -> String {
        guard let first = title.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.first else { return "#" }
        let v = first.value
        if (0xAC00...0xD7A3).contains(v) {                       // 한글 음절
            return hangulInitials[Int(v - 0xAC00) / 588]          // 588 = 중성 21 × 종성 28
        }
        if (0x3131...0x314E).contains(v) {                       // 한글 자모(자음)
            let s = String(first)
            return jamoCollapse[s] ?? s
        }
        let folded = String(first).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).uppercased()
        if let c = folded.unicodeScalars.first, (0x41...0x5A).contains(c.value) { return String(c) }
        return "#"
    }

    /// 목록 순서대로 처음 나타나는 글자와 그 글자의 첫 항목 ID.
    /// 같은 글자가 나중에 다시 나와도 무시한다 — 정렬 방식(로캘)에 의존하지 않기 위해서다.
    static func sections(titles: [(id: String, title: String)]) -> [(letter: String, firstID: String)] {
        var seen = Set<String>()
        var out: [(letter: String, firstID: String)] = []
        for t in titles {
            let l = initial(of: t.title)
            if seen.insert(l).inserted { out.append((l, t.id)) }
        }
        return out
    }
}
