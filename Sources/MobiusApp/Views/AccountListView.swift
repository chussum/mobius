import AppKit
import SwiftUI
import Combine
import MobiusCore

extension Provider {
    /// 사용자에게 보이는 CLI 도구 이름 (토글 라벨 등).
    var cliDisplayName: String {
        switch self {
        case .claude: return "Claude Code CLI"
        case .codex: return "Codex CLI"
        case .antigravity: return "Antigravity CLI"
        }
    }
}

/// 팝오버 상단 필터 탭 — 전체 / Claude / Codex / Antigravity. rawValue가 AppStorage로 저장돼
/// 마지막 선택이 재시작 후에도 유지된다. 실제로 노출되는 탭은 계정이 있는 풀로
/// 한정되고(`AccountListView.visibleTabs`), 저장값이 그중에 없으면 읽을 때
/// `.all`로 정규화된다(`AccountListView.tab`) — 저장값 자체는 보존한다.
enum ProviderTab: String, CaseIterable {
    case all, claude, codex, antigravity

    /// 풀 → 탭. exhaustive switch라 새 Provider가 생기면 컴파일이 깨져 케이스 누락을 막는다.
    init(provider: Provider) {
        switch provider {
        case .claude: self = .claude
        case .codex: self = .codex
        case .antigravity: self = .antigravity
        }
    }

    var provider: Provider? {
        switch self {
        case .all: return nil
        case .claude: return .claude
        case .codex: return .codex
        case .antigravity: return .antigravity
        }
    }

    var title: String {
        switch self {
        case .all: return loc("전체")
        case .claude: return Provider.claude.displayName
        case .codex: return Provider.codex.displayName
        case .antigravity: return Provider.antigravity.displayName
        }
    }
}

struct AccountListView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openSettings) private var openSettings
    @AppStorage("showUsageGauges") private var showUsageGauges = true
    @AppStorage("providerTab") private var providerTabRaw = ProviderTab.all.rawValue
    @State private var now = Date()
    @State private var showAddChooser = false
    @State private var showCodexAddGuide = false
    @State private var showAgyAddGuide = false
    /// 카드 행의 실측 콘텐츠 높이 (행 인셋 제외). poolCards의 List frame 계산에 사용 —
    /// 계정 삭제 후 남는 키는 무해(참조 안 됨).
    @State private var rowHeights: [UUID: CGFloat] = [:]
    /// 이 팝오버를 담은 창. 열림 신호(didBecomeKey)를 이 창 것만 받으려고 쥔다 —
    /// 설정 창·로그인 창이 앞으로 올라와도 팝오버 조회가 돌지 않게.
    @State private var hostWindow: NSWindow?
    /// 마지막 열림 처리 시각. 첫 열기에는 onAppear와 didBecomeKey가 함께 오므로 한 번으로 합친다.
    @State private var lastOpenedAt = Date.distantPast
    private let clock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    /// ★ 저장된 선택이 지금 노출되는 탭에 없으면 `.all`로 **읽는다** — 저장값은 덮어쓰지 않는다.
    /// 이 정규화가 없으면 탭 바가 숨겨진 뒤 저장값이 `codex`인 사용자가 "등록된 계정이 없습니다"
    /// 화면에 갇힌다(탈출할 컨트롤이 화면에 없다). 저장값을 보존하므로 그 풀에 계정을 다시
    /// 추가하면 원래 선택이 살아난다.
    private var tab: ProviderTab {
        let saved = ProviderTab(rawValue: providerTabRaw) ?? .all
        guard !visibleTabs.isEmpty else { return .all }
        return visibleTabs.contains(saved) ? saved : .all
    }

    /// 픽커는 정규화된 값을 읽고 쓰기는 원본으로 — 노출 탭이 바뀌어도 '선택 없음'이 안 생긴다.
    private var tabSelection: Binding<String> {
        Binding(get: { tab.rawValue }, set: { providerTabRaw = $0 })
    }

    var body: some View {
        ZStack {
            VStack(spacing: 10) {
                header
                if state.file.accounts.isEmpty {
                    emptyView
                } else {
                    // 풀이 여럿일 때만 탭 바. 풀이 하나뿐이면 이 줄 자체가 사라지고
                    // (고를 탭도, 구분할 풀도 없다) 그 풀의 자동 전환 토글은 맨 위
                    // 타이틀 줄로 올라간다(headerToggleProvider) — 화면에서 가장 위,
                    // 가장 눈에 띄는 자리. 한때 이 자리에 섹션 헤더를 대신 그렸으나
                    // 풀 이름 한 줄이 군더더기라는 피드백으로 걷어냈다.
                    if !visibleTabs.isEmpty {
                        tabBar
                    }
                    cards
                }
                footer
            }
            .padding(14)
            .disabled(state.desktopCapture != nil)
            .blur(radius: state.desktopCapture != nil ? 2 : 0)
            // Desktop 연결 가이드 — 팝오버가 닫혔다 열려도 진행 상태가 이어진다
            if state.desktopCapture != nil {
                DesktopCaptureSheet()
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: state.desktopCapture)
        .frame(width: 430)
        .onReceive(clock) { now = $0 }
        // 팝오버 열림 신호는 둘이다(이슈 #31). MenuBarExtra(.window)는 닫혀도 콘텐츠를 버리지
        // 않을 수 있고, 그때 onAppear가 다시 오는지는 링크된 SDK 버전에 따라 달라진다 — SDK가
        // 14.0으로 기록된 빌드는 첫 열기에만 onAppear가 와서 비활성 계정 게이지가 멈췄다.
        // 창이 앞으로 올라오는 것(didBecomeKey)은 SDK와 무관하게 매번 온다.
        .background(WindowReader(window: $hostWindow))
        .onAppear { popoverDidOpen() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard let hostWindow, (note.object as? NSWindow) === hostWindow else { return }
            popoverDidOpen()
        }
    }

    private func popoverDidOpen() {
        let openedAt = Date()
        guard openedAt.timeIntervalSince(lastOpenedAt) > 1 else { return }
        lastOpenedAt = openedAt
        state.reload()
        state.refreshUsageIfStale()
        state.refreshCodexUsageIfStale()
        state.refreshAntigravityUsageIfStale()
        state.validateFallbacksLocally()
        now = openedAt
    }

    private var header: some View {
        HStack {
            Image(systemName: "infinity")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color(red: 0.35, green: 0.65, blue: 1.0))
            Text("Mobius").font(.system(size: 14, weight: .bold, design: .rounded))
            Text(loc("뫼비우스")).font(.system(size: 10)).foregroundStyle(.tertiary)
            Spacer()
            // 풀 탭 / 단일 풀에서 그 풀의 자동 전환 토글 — 구 전역 토글과 같은 자리라
            // 익숙하고, 탭 바가 한 줄을 온전히 쓸 수 있다(100% 폭). 전체 탭에서만
            // 각 섹션 헤더의 미니 토글이 담당한다(sectionHeader) — 토글은 늘 한 곳에만.
            if let provider = headerToggleProvider {
                autoSwitchToggle(provider)
            }
        }
    }

    /// 풀별 자동 전환 미니 토글 — 헤더와 섹션 헤더가 공유한다 (두 자리는 픽셀 동일해야
    /// 한다는 피드백이 있었고, 바인딩이 세 곳으로 흩어지면 드리프트한다 — 리뷰 반영).
    /// 라벨은 어느 CLI의 전환인지 명시 (Claude Code CLI / Codex CLI — 사용자 요청).
    private func autoSwitchToggle(_ provider: Provider) -> some View {
        Toggle(loc("%@ 자동 전환", provider.cliDisplayName), isOn: Binding(
            get: { state.file.isAutoSwitchEnabled(provider) },
            set: { state.setAutoSwitch($0, provider: provider) }))
            .toggleStyle(.switch).controlSize(.mini)
            .font(.system(size: 10))
            .help(provider == .antigravity
                  ? loc("쓰던 모델의 한도가 차면, 같은 모델에 여유가 확인된 다음 계정으로 옮깁니다. 켜면 agy 를 쓰는 동안 5분마다 사용량을 조회해요. 실행 중인 agy 세션은 다시 시작해야 새 계정이 적용돼요.")
                  : loc("한도가 차면 다음 계정으로 자동으로 이어집니다"))
    }

    private var providersWithAccounts: [Provider] { state.file.providersWithAccounts }

    /// 헤더 오른쪽 토글이 담당할 풀 — 풀 탭이면 그 풀, **계정이 있는 풀이 하나뿐이면
    /// 그 풀**(탭 바도 섹션 헤더도 없으므로 토글이 갈 곳은 여기뿐이다). 전체 탭에서
    /// 풀이 여럿일 때만 nil이고 그때는 섹션 헤더의 미니 토글이 담당한다 —
    /// 두 자리에 동시에 뜨면 같은 바인딩이 중복 노출된다. 늘 한 곳에만.
    private var headerToggleProvider: Provider? {
        if let provider = tab.provider { return provider }
        let pools = providersWithAccounts
        return pools.count == 1 ? pools.first : nil
    }

    // MARK: 프로바이더 탭 바 — 100% 폭, 노출 탭 수만큼 균등 분할
    // (자동 전환 토글은 풀 탭이면 헤더 오른쪽, 아니면 섹션 헤더)

    private func poolCount(_ t: ProviderTab) -> Int {
        t.provider.map { state.file.accounts(of: $0).count } ?? state.file.accounts.count
    }

    /// 노출할 탭 — 계정이 있는 풀만. 풀이 하나뿐이면 **빈 배열**이다('전체' 탭과 그 풀 탭이
    /// 같은 화면이라 고를 것이 없다). 그때 `body`는 이 줄을 통째로 생략하고 자동 전환
    /// 토글만 맨 위 헤더로 올린다. `tab`은 `.all`로 읽히므로 `cards`의 '전체' 브랜치가
    /// 그 풀만 그리는데, 풀이 하나면 섹션 헤더를 안 그리므로 풀 이름 줄도 사라진다.
    /// `providersWithAccounts`에서 파생되므로 프로바이더가 늘어도 자동으로 맞다.
    private var visibleTabs: [ProviderTab] {
        let pools = providersWithAccounts
        guard pools.count > 1 else { return [] }
        return [.all] + pools.map(ProviderTab.init(provider:))
    }

    private var tabBar: some View {
        PillPicker(options: visibleTabs.map {
            .init(value: $0.rawValue, label: $0.title, badge: poolCount($0))
        }, selection: tabSelection, fillsWidth: true)
    }

    // MARK: 카드 목록

    @ViewBuilder private var cards: some View {
        if let provider = tab.provider {
            // 풀 탭: 타이틀 없이 그 풀만 (기존 단일 풀 시절 디자인)
            poolCards(provider)
        } else {
            // 전체 탭: 풀별 섹션 + 타이틀 (두 풀 다 있을 때만 타이틀 표기)
            VStack(spacing: 14) {
                ForEach(providersWithAccounts, id: \.self) { provider in
                    VStack(spacing: 5) {
                        if providersWithAccounts.count > 1 {
                            sectionHeader(provider)
                        }
                        poolCards(provider)
                    }
                }
            }
        }
    }

    /// 풀 경계 — 대문자 레이블 + 오른쪽으로 흐르는 헤어라인 + 풀 자동 전환 미니 토글.
    /// 맨글자 하나만 떠 있으면 길 잃은 텍스트처럼 보여서(사용자 피드백) 디바이더로
    /// "여기부터 이 풀"임을 고정하고, 풀별 자동 전환 상태가 보이고 조작 가능하게 한다
    /// (풀 탭 헤더 토글과 짝 — 사각지대 제거).
    /// **전체 탭에서 풀이 둘 이상일 때만** 쓰인다 — 풀이 하나뿐이면 구분할 대상이 없어
    /// 이 줄 없이 카드가 바로 오고, 토글은 맨 위 헤더로 간다(headerToggleProvider).
    private func sectionHeader(_ provider: Provider) -> some View {
        HStack(spacing: 8) {
            Text(provider.displayName.uppercased())
                .font(.system(size: 9.5, weight: .semibold))
                .kerning(0.8)
                .foregroundStyle(.secondary)
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)
            // 라벨·크기는 풀 탭 헤더 토글과 동일 (미세하게 다르면 어색 — 사용자 피드백)
            // fixedSize: 줄어드는 쪽은 헤어라인이어야 한다. 없으면 긴 라벨("Antigravity CLI
            // 자동 전환")이 "자동…"으로 잘린다(E2E 2026-11-20).
            autoSwitchToggle(provider)
                .fixedSize()
        }
        .padding(.leading, 2)
    }

    // ★ primary 카드도 반드시 풀의 같은 List의 행이어야 한다 (이슈 #5). primary를 List 밖
    // 고정 슬롯에 두면 primary 전환 때 List 멤버십이 바뀌어(승격 행 삭제 + 강등 행 삽입)
    // NSTableView 기반 List가 스크롤 오프셋을 한 행만큼 어긋난 채 방치한다 — 카드 높이가
    // 전부 같아 frame(height:)이 안 변하는 경우(예: 전 계정 게이지 표시)에만 나타나 재현이
    // 까다로웠다. 풀의 전 계정을 한 List에 두면(primary는 moveDisabled) 전환이 같은 id 집합
    // 내 "행 이동"으로 diff되어 오프셋이 깨지지 않는다 (실측: 미니 재현 앱 + 실앱 검증,
    // 2026-07-15).
    @ViewBuilder private func poolCards(_ provider: Provider) -> some View {
        let accounts = state.file.accounts(of: provider)
        if accounts.isEmpty {
            poolEmptyView(provider)
        } else {
            List {
                ForEach(accounts, id: \.id) { p in
                    let isPrimary = p.id == accounts.first?.id
                    card(p, isPrimary: isPrimary)
                        // 시각 위계: fallback 카드는 양쪽을 균등하게 들여 primary보다 살짝
                        // 작게(가운데 정렬). 행 안의 스타일 변경이라 이슈 #5(멤버십 불변)와
                        // 무관 — primary 전환 시에도 행은 그대로, 크기만 다시 그려진다.
                        // 12pt는 수축감이 크다는 피드백 → 8pt (위계는 보이되 덜 쪼그라들게).
                        .padding(.horizontal, isPrimary ? 0 : 8)
                        // 행 높이 실측 — scrollDisabled List라 추정이 실제보다 작으면 카드가
                        // 잘리고 스크롤로도 못 본다(리뷰 지적: 재로그인 배지·큰 폰트·로케일).
                        // 측정값이 오면 아래 frame(height:)이 실측 합으로 잡히고, 추정치는
                        // 첫 프레임의 초기값으로만 쓰인다.
                        .background(GeometryReader { geo in
                            Color.clear
                                .onAppear { rowHeights[p.id] = geo.size.height }
                                .onChange(of: geo.size.height) { _, h in rowHeights[p.id] = h }
                        })
                        .listRowInsets(EdgeInsets(top: 3, leading: 0, bottom: 3, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .moveDisabled(isPrimary)
                }
                .onMove { state.moveFallback(provider: provider, from: $0, to: $1) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // 높이가 내용과 정확히 같아 스크롤할 게 없다 — 스크롤을 꺼서 세로 스크롤바
            // 거터(카드가 왼쪽으로 밀리며 오른쪽에 빈 틈)가 생기지 않게 한다 (사용자 실측).
            .scrollDisabled(true)
            .scrollIndicators(.hidden)
            // macOS List(NSTableView)가 행 콘텐츠에 좌 7pt·우 9pt의 자체 여백을 비대칭으로
            // 얹어, 카드가 List 밖 요소(탭 바·헤더, 패딩 14)보다 좁고 어긋나 보인다
            // (픽셀 실측 2026-07-15: 카드 [21..407] vs 컨테이너 [14..416]). 음수 패딩으로 상쇄.
            .padding(.leading, -7)
            .padding(.trailing, -9)
            // 실측 행 높이(콘텐츠 + 행 인셋 6pt) 합. 아직 측정 전인 행만 추정치.
            .frame(height: accounts.reduce(CGFloat(0)) { sum, p in
                sum + (rowHeights[p.id].map { $0 + 6 } ?? AccountCardView.estimatedHeight(
                    hasUsage: usageFor(p) != nil,
                    scopedCount: usageFor(p)?.scopedLimits?.count ?? 0,
                    codexHint: codexAwaitingData(p)))
            })
        }
    }

    /// 풀 탭이 비어 있을 때 — 프로바이더별 계정 추가 안내.
    @ViewBuilder private func poolEmptyView(_ provider: Provider) -> some View {
        VStack(spacing: 8) {
            Text(loc("등록된 계정이 없습니다"))
                .font(.system(size: 12)).foregroundStyle(.secondary)
            switch provider {
            case .claude:
                Button { state.addAccount() } label: {
                    Label(loc("Claude 계정 추가"), systemImage: "plus.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            case .codex:
                // 계정 추가 팝오버와 같은 안내 블록 재사용 — 문구가 세 군데로 흩어지면
                // 드리프트한다 (리뷰 반영)
                codexAddGuide.padding(.horizontal, 24)
            case .antigravity:
                agyAddGuide.padding(.horizontal, 24)
            }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 18)
    }

    private func usageFor(_ p: AccountProfile) -> UsageSnapshot? {
        showUsageGauges ? state.usage[p.id] : nil
    }

    private func isActive(_ p: AccountProfile) -> Bool {
        p.id == state.file.activeByProvider[p.provider]
    }

    /// 활성 Codex 계정인데 아직 사용량 데이터가 없을 때(게이지 켜짐 + Codex는 세션 로그
    /// in-band라 앱 시작 후 codex 턴이 한 번 돌아야 rate_limits가 생김) 빈 게이지 대신 안내.
    private func codexAwaitingData(_ p: AccountProfile) -> Bool {
        showUsageGauges && p.provider == .codex && isActive(p) && state.usage[p.id] == nil
    }

    private func card(_ p: AccountProfile, isPrimary: Bool) -> some View {
        // Desktop 연결·재로그인 플로우는 Claude 전용 (Codex 재로그인 감지는 미배선)
        let claudeCard = p.provider == .claude
        // 연속 401 임계값 도달(표시 전용) — Claude 전용 신호다(usage 조회가 Claude만 돈다).
        let suspect = claudeCard && state.authSuspect.contains(p.id)
        // 낙관적 표시: 수동 전환(Claude·Antigravity) 클릭 직후 pendingSwitchID로 그 카드를 즉시
        // 활성으로 보여줘 UI가 스무스하게 전환된 것처럼 보이게 한다. Codex·평시엔 풀별 isActive.
        let pendingInPool = state.pendingSwitchID.map { id in
            state.file.accounts.first { $0.id == id }?.provider == p.provider } ?? false
        let showActive = (claudeCard || p.provider == .antigravity) && pendingInPool
            ? (p.id == state.pendingSwitchID) : isActive(p)
        // Antigravity: 키체인 쓰기가 시간을 넘겨 라이브 상태를 모르는 동안 활성 카드에 표시한다.
        let agyChecking = p.provider == .antigravity && isActive(p) && state.agyIO.isLiveStateUnknown
        // 임계값 선제 경고 pill — Claude 전용, 경고 창이 아직 유효할 때만. 소진 카운트다운과
        // 같은 `now` 틱을 공유해 별도 타이머 없이 같은 주기로 나타나고 사라진다.
        let advisory = claudeCard && p.hasActiveAdvisory(now: now)
        return AccountCardView(profile: p, isActive: showActive,
                        isPrimary: isPrimary,
                        autoSwitchOn: state.file.isAutoSwitchEnabled(p.provider),
                        usage: usageFor(p),
                        usageRetryAt: claudeCard ? state.usageBackoff.retryDate(p.id, now: now) : nil,
                        codexAwaitingData: codexAwaitingData(p), now: now,
                        onConnectDesktop: claudeCard && state.desktopSwitcher.isDesktopInstalled
                            ? { state.beginDesktopCapture(for: p.id) } : nil,
                        onDelete: { state.removeAccount(p.id) },
                        onSetPrimary: isPrimary ? nil : {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                state.setPrimary(p.id)
                            }
                        },
                        onReauth: (p.needsReauth || suspect) && claudeCard ? { state.addAccount() } : nil,
                        authSuspect: suspect, advisory: advisory, statusChecking: agyChecking)
            .onTapGesture {
                guard !isActive(p) else { return }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    state.manualSwitch(to: p.id)
                }
            }
            .contextMenu {
                if (p.needsReauth || suspect) && claudeCard {
                    Button(loc("다시 로그인")) { state.addAccount() }
                }
                if !isPrimary {
                    Button(loc("Primary 계정으로 설정")) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            state.setPrimary(p.id)
                        }
                    }
                }
                if claudeCard {
                    Button(p.hasDesktopSnapshot ? loc("Claude Desktop 다시 연결") : loc("Claude Desktop 연결")) {
                        state.beginDesktopCapture(for: p.id)
                    }
                }
                // ⋯ 메뉴와 같은 이름 — 같은 동작이 두 메뉴에서 다른 이름으로 보이지 않게
                Button(loc("계정 삭제"), role: .destructive) { state.removeAccount(p.id) }
            }
    }

    private var emptyView: some View {
        VStack(spacing: 10) {
            Image(systemName: "infinity").font(.system(size: 28)).foregroundStyle(.tertiary)
            Text(loc("등록된 계정이 없습니다")).font(.system(size: 12)).foregroundStyle(.secondary)
            // 1클릭 온보딩 — 설정 경유 없이 Claude 로그인 플로우를 바로 시작한다.
            // (CLI 미설치면 addAccount가 설정에서 설치하도록 안내.)
            Button { state.addAccount() } label: {
                Label(loc("Claude 계정 추가"), systemImage: "plus.circle.fill")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            // Codex(터미널 adopt)·CLI 설치 등은 설정에서
            Button(loc("설정에서 추가 (Codex 포함)")) { openSettingsFromPopover() }
            .buttonStyle(.plain)
            .font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 24)
    }

    /// 푸터 오류 메시지 — 공간이 모자라 …로 잘렸을 때만 hover 툴팁으로 전체를 보여준다.
    /// (숨긴 fixedSize 텍스트로 '필요한 전체 폭'을 재고, 실제 표시 폭과 비교해 잘림을 감지)
    private struct TruncatingErrorText: View {
        let text: String
        @State private var visibleWidth: CGFloat = 0
        @State private var fullWidth: CGFloat = 0
        private var isTruncated: Bool { fullWidth > visibleWidth + 0.5 }

        var body: some View {
            let label = Text(text).font(.system(size: 9)).foregroundStyle(.red)
                .lineLimit(1).truncationMode(.tail)
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { visibleWidth = g.size.width }
                        .onChange(of: g.size.width) { _, w in visibleWidth = w }
                })
                .background(
                    Text(text).font(.system(size: 9)).lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                        .background(GeometryReader { g in
                            Color.clear
                                .onAppear { fullWidth = g.size.width }
                                .onChange(of: g.size.width) { _, w in fullWidth = w }
                        })
                )
            if isTruncated { label.help(text) } else { label }
        }
    }

    private var footer: some View {
        HStack {
            if !state.file.accounts.isEmpty {
                addAccountButton
            }
            if let err = state.lastError {
                TruncatingErrorText(text: err)
            }
            Spacer()
            footerButton("gearshape", help: loc("설정")) { openSettingsFromPopover() }
            footerButton("power", help: loc("종료")) { NSApp.terminate(nil) }
        }
    }

    /// 팝오버에서 설정 창을 연다. ★ 팝오버(MenuBarExtra 창)를 **먼저 닫는다** — 설정 창이 뜨며
    /// 활성화 정책이 `.regular`로 바뀌면(SettingsView.onAppear), 열려 있던 팝오버가 메인
    /// 디스플레이의 메뉴바 아래로 옮겨 붙은 채 닫히지 않고 남는다(E2E 실측 2026-11-20, 외부
    /// 디스플레이의 메뉴바에서 연 경우). 버튼을 누른 순간의 key 창이 팝오버다.
    /// 닫기는 `openSettings()` **뒤에** 한다 — 먼저 닫으면 이 뷰의 환경 액션이 무반응이 되어
    /// 설정 창이 아예 뜨지 않는다(실측).
    private func openSettingsFromPopover() {
        let popover = NSApp.keyWindow
        // SettingsLink는 accessory(메뉴바 전용) 앱에서 창을 활성화하지 못해 무반응 —
        // 앱을 먼저 활성화한 뒤 openSettings 환경 액션으로 연다
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
        Self.dismissPopover(fallback: popover)
    }

    /// 팝오버를 **상태 아이템 버튼을 눌러** 닫는다 — 사용자가 아이콘을 다시 누른 것과 같은 경로라
    /// SwiftUI 의 표시 상태가 맞게 유지된다. 창을 직접 `close()` 하면 SwiftUI 는 아직 열려 있다고
    /// 보고, 다음 아이콘 클릭 한 번을 "닫기"로 써 버려 두 번 눌러야 열린다(실측 2026-11-20).
    /// 상태 아이템을 찾지 못하면(비공개 속성이 바뀐 macOS) 창을 닫는 것으로 물러선다.
    @MainActor static func dismissPopover(fallback popover: NSWindow?) {
        let key = "statusItem"
        for window in NSApp.windows where window.className == "NSStatusBarWindow"
            && window.responds(to: NSSelectorFromString(key)) {
            if let button = (window.value(forKey: key) as? NSStatusItem)?.button {
                button.performClick(nil)
                return
            }
        }
        if let popover, popover.identifier?.rawValue != "com_apple_SwiftUI_Settings_window" {
            popover.close()
        }
    }

    /// 계정 추가 — 탭에 따라 동작이 다르다: Claude 탭은 브라우저 로그인 즉시,
    /// Codex 탭은 CLI 안내(브라우저 로그인 미지원), 전체 탭은 프로바이더 선택 팝오버.
    @ViewBuilder private var addAccountButton: some View {
        let label = Label(loc("계정 추가"), systemImage: "plus.circle.fill")
            .font(.system(size: 11))
        switch tab {
        case .claude:
            Button { state.addAccount() } label: { label }
                .buttonStyle(.plain).foregroundStyle(.secondary)
        case .codex:
            Button { showCodexAddGuide.toggle() } label: { label }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .popover(isPresented: $showCodexAddGuide, arrowEdge: .bottom) {
                    codexAddGuide.padding(14).frame(width: 280)
                }
        case .antigravity:
            Button { showAgyAddGuide.toggle() } label: { label }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .popover(isPresented: $showAgyAddGuide, arrowEdge: .bottom) {
                    agyAddGuide.padding(14).frame(width: 280)
                }
        case .all:
            Button { showAddChooser.toggle() } label: { label }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .popover(isPresented: $showAddChooser, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Button {
                            showAddChooser = false
                            state.addAccount()
                        } label: {
                            Label(loc("Claude 계정 추가"), systemImage: "globe")
                                .font(.system(size: 12, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Divider()
                        codexAddGuide
                        Divider()
                        agyAddGuide
                    }
                    .padding(14)
                    .frame(width: 280)
                }
        }
    }

    /// Antigravity 계정 추가 안내 — agy 에 비대화형 로그인 명령이 없어 adopt 방식만(설계 4.8).
    private var agyAddGuide: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(loc("Antigravity는 터미널로 추가해요"), systemImage: "terminal")
                .font(.system(size: 12, weight: .semibold))
            Text(locMarkdown("터미널에서 `agy` 를 실행해 로그인하면 자동으로 등록돼요. 다른 계정을 더하려면 agy 에서 로그아웃한 뒤 그 계정으로 로그인하세요."))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Codex 계정 추가 안내 — 브라우저 로그인 미지원, CLI adopt 방식 안내.
    private var codexAddGuide: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(loc("Codex는 터미널로 추가해요"), systemImage: "terminal")
                .font(.system(size: 12, weight: .semibold))
            Text(locMarkdown("터미널에서 `codex logout` 후 `codex login`으로 추가할 계정에 로그인하면, Mobius가 몇 초 안에 자동으로 등록합니다."))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(loc("지금 쓰던 계정은 이미 카드에 저장돼 있어 카드를 눌러 언제든 되돌아올 수 있어요."))
                .font(.system(size: 10)).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// footer 아이콘 버튼 — 아이콘보다 넓은 히트 영역(28pt)으로 누르기 쉽게
    private func footerButton(_ symbol: String, help: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13))
                .frame(width: ModernStyle.isGlassOS ? 16 : 28,
                       height: ModernStyle.isGlassOS ? 16 : 28)
                .contentShape(Rectangle())
        }
        .footerIconButtonStyle()
        .help(help)
    }
}

/// 자기를 담은 NSWindow를 바인딩에 넣는다. SwiftUI에는 MenuBarExtra 창을 직접 얻는 API가 없다.
private struct WindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> NSView {
        let view = ReportingView()
        view.onWindowChange = { newWindow in
            // 뷰 갱신 도중 상태를 바꾸지 않도록 다음 런루프로 미룬다.
            DispatchQueue.main.async { window = newWindow }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ReportingView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}
