import SACD30nKit
import SwiftUI

/// iPad 최상위: 리모컨(AllPlayerRemote)과 같은 하단 메뉴 [홈 · 새로운 음악 · 보관함 · 검색 · 리모콘].
/// 보관함은 기존 화면(파일·플레이리스트·대기열)이다. 한 번 연 탭은 상태를 유지하고, 안 연 탭은 만들지 않는다.
enum RootTab: String, CaseIterable, Identifiable {
    case home, new, library, search, remote
    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "홈"
        case .new: return "새로운 음악"
        case .library: return "보관함"
        case .search: return "검색"
        case .remote: return "리모콘"
        }
    }

    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .new: return "square.grid.2x2.fill"
        case .library: return "square.stack.fill"
        case .search: return "magnifyingglass"
        case .remote: return "av.remote"
        }
    }
}

struct RootTabView: View {
    @EnvironmentObject private var player: AudioPlayer
    @State private var tab: RootTab = .library
    @State private var opened: Set<RootTab> = [.library]

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ForEach(RootTab.allCases) { t in
                    if opened.contains(t) {
                        content(t)
                            .opacity(tab == t ? 1 : 0)
                            .allowsHitTesting(tab == t)
                            .accessibilityHidden(tab != t)
                    }
                }
            }
            // 보관함은 자기 재생 바를 가지고 있다. 다른 탭에서는 같은 재생 바를 아래에 붙인다.
            if tab != .library {
                NowPlayingBarSlot(onTap: { select(.library); player.requestShowPlayer() },
                                  onShowQueue: { select(.library) })
            }
            tabBar
        }
        .onChange(of: player.showPlayerRequest) { _, _ in
            if tab != .library { select(.library) }
        }
    }

    @ViewBuilder
    private func content(_ t: RootTab) -> some View {
        switch t {
        case .home: AppleMusicBrowseView(mode: .home)
        case .new: AppleMusicBrowseView(mode: .new)
        case .library: ContentView()
        case .search: AppleMusicBrowseView(mode: .search)
        case .remote:
            SACD30nRemoteView(wideInsets: EdgeInsets(top: 56, leading: 0, bottom: 24, trailing: 0))
        }
    }

    private func select(_ t: RootTab) {
        opened.insert(t)
        tab = t
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(RootTab.allCases) { t in
                Button {
                    Haptics.tap()
                    select(t)
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: t.icon).font(.system(size: 20))
                        Text(t.title).font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .foregroundStyle(tab == t ? Color.accentColor : Color.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.title)
                .accessibilityAddTraits(tab == t ? .isSelected : [])
            }
        }
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}
