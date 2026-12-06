import Foundation

/// 앱 안 진단/오류 로그(최근 N줄). 콘솔 없이도 진단 화면에서 보고 복사해 전달할 수 있다.
final class AppLog: ObservableObject {
    static let shared = AppLog()
    @Published private(set) var lines: [String] = []
    private let maxLines = 150
    private static let formatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    /// 어느 스레드에서 불러도 된다.
    func add(_ category: String, _ message: String) {
        let now = Date()
        // AllPlayer 의 Diagnostics 화면(DiagnosticsLog)에서도 보이게 한다 — LAN·연결 상태를 아이패드에서 확인하려는 것
        DiagnosticsLog.log(category, message)
        DispatchQueue.main.async { [self] in
            let line = "\(Self.formatter.string(from: now)) [\(category)] \(message)"
            #if DEBUG
            print(line)
            #endif
            // 같은 문구가 연속으로 반복되면 쌓지 않는다(재시도 루프로 로그가 넘치는 것 방지)
            if lines.last?.hasSuffix("[\(category)] \(message)") == true { return }
            lines.append(line)
            if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
        }
    }

    func clear() { lines.removeAll() }
    var text: String { lines.joined(separator: "\n") }
}

/// Mac(Catalyst) 플레이어의 Music 앱 자동화(Apple Events) 권한 상태 — 진단 화면에서 안내용.
enum MacAutomationStatus {
    /// -1743(Not authorized to send Apple events) 이 마지막으로 났는지
    static var denied = false
}
