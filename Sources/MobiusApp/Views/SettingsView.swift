import SwiftUI
import ServiceManagement
import CoreImage
import MobiusCore

struct SettingsView: View {
    /// 하위 옵션 들여쓰기 폭 — 마커 없이 정렬만 필요한 깊은 세부 행(보관 위치의 폴더 경로 등)에만 사용.
    static let labsIndent: CGFloat = 16

    /// ↳ 하위 항목 마커 — 들여쓰기 대신 명시 글리프로 부모-자식 위계를 표현한다
    /// (사용자 확정 2026-07-24: 화살표가 있으니 들여쓰기 불필요). 미리 전환·동기화 하위 공용.
    private var childMarker: some View {
        Image(systemName: "arrow.turn.down.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
    }
    @EnvironmentObject var state: AppState
    // ★ 앱 실행 시 씬 그래프가 SettingsView()를 즉시 생성하는데, 이 @State가 init에서
    //   SMAppService.status(smd로의 **동기 XPC**)를 읽으면 smd가 느리거나 먹통일 때
    //   **메인 스레드가 통째로 멈춰 메뉴바 아이콘도 안 뜬다**(실측 2026-07-21, hang).
    //   → init은 false로 두고, Settings를 **열 때 백그라운드로** 실제 상태를 읽는다(onAppear).
    @State private var launchAtLogin = false
    /// 초기 백그라운드 로드 완료 플래그 — 그 로드가 튼 값이 onChange(register/unregister)를
    /// 트리거하지 않게 막는다(사용자 조작만 반영).
    @State private var launchAtLoginReady = false
    @State private var cliMessage = ""
    @AppStorage("showUsageGauges") private var showUsageGauges = true
    @AppStorage("autoUpdateCheck") private var autoUpdateCheck = true
    @State private var showDesktopAutoInfo = false
    @State private var showDesktopSyncInfo = false
    @State private var showAdvisoryInfo = false
    @State private var claudeInfo: ClaudeCLI.Info?
    @State private var codexInfo: ToolInventory.CLIInfo?
    @State private var agyInfo: ToolInventory.CLIInfo?
    @State private var claudeDesktop: ToolInventory.AppInfo?
    @State private var chatGPTApp: ToolInventory.AppInfo?
    @State private var toolsChecked = false
    @State private var installingClaude = false
    @State private var claudeInstallMessage = ""
    @State private var mobiusPaths: [String] = []
    @State private var mobiusChecked = false
    @State private var showSupportQR = false
    /// 설치 현황·실험실 공용 프로바이더 탭 — 팝오버와 같은 필 탭, 마지막 선택 유지.
    /// (구 labsProviderTab 제거 — 실험실이 이 탭을 공유한다, 2026-07-21.)
    @AppStorage("settingsProviderTab") private var settingsTabRaw = Provider.claude.rawValue

    private var settingsTab: Provider { Provider(rawValue: settingsTabRaw) ?? .claude }

    var body: some View {
        settingsForm
            // 설정창이 떠 있는 동안만 Dock에 아이콘 표시, 닫으면 메뉴바 전용으로 복귀
            .onAppear {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                checkTools()
                // 로그인 항목 상태는 smd로의 동기 XPC라 백그라운드에서 읽는다 — 메인 스레드가
                // smd 지연/먹통에 물리지 않게(실행 경로에서 뺀 이유와 동일). 결과만 반영.
                Task {
                    let enabled = await Task.detached { SMAppService.mainApp.status == .enabled }.value
                    launchAtLogin = enabled
                    launchAtLoginReady = true
                }
            }
            .onDisappear { NSApp.setActivationPolicy(.accessory) }
    }

    // MARK: 설치 현황

    /// CLI 감지는 로그인 셸 호출이라 느리다(수백 ms) — 백그라운드에서 확인.
    /// 앱 번들 조회(LaunchServices)와 mobius 경로 확인은 빨라서 메인에서 바로.
    private func checkTools() {
        claudeDesktop = ToolInventory.appBundle(bundleID: "com.anthropic.claudefordesktop")
        chatGPTApp = ToolInventory.appBundle(bundleID: "com.openai.codex")
        refreshMobius()
        Task {
            let (claude, codex, agy) = await Task.detached {
                (ClaudeCLI.locate(), ToolInventory.locateCodexCLI(), ToolInventory.locateAntigravityCLI())
            }.value
            await MainActor.run {
                claudeInfo = claude
                codexInfo = codex
                agyInfo = agy
                toolsChecked = true
            }
        }
    }

    private func refreshMobius() {
        mobiusPaths = ToolInventory.mobiusInstallations()
        mobiusChecked = true
    }

    /// 공통 상태 행: [상태 아이콘] 이름 · 버전 / 경로
    @ViewBuilder private func toolRow(_ name: String, path: String?, version: String?) -> some View {
        toolRow(name, path: path, checked: toolsChecked) {
            if let version, !version.isEmpty {
                Text(version).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    /// 설치 도구 상태 행의 단일 원본 — [상태 아이콘] 이름/경로 … 트레일링(버전 또는 액션).
    /// Mobius CLI 행도 이걸 쓴다: 같은 섹션에 나란히 그려지는 행들이 복제본이면
    /// 스타일 변경 시 드리프트한다 (리뷰 반영).
    @ViewBuilder private func toolRow<Trailing: View>(
        _ name: String, path: String?, checked: Bool,
        @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            if let path {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 12, weight: .medium))
                    Text(path).font(.system(size: 9)).foregroundStyle(.tertiary).lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                trailing()
            } else if !checked {
                ProgressView().controlSize(.small)
                Text(name).font(.system(size: 12, weight: .medium))
                Spacer()
                Text(loc("확인 중…")).font(.caption).foregroundStyle(.secondary)
            } else {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(name).font(.system(size: 12, weight: .medium))
                Spacer()
                Text(loc("설치 안 됨")).font(.system(size: 11)).foregroundStyle(.orange)
                trailing()
            }
        }
    }

    /// Claude Code CLI 행 — 미설치면 공식 스크립트 설치 버튼을 함께 노출
    /// (계정 추가가 이 CLI에 의존하므로 설치 수단은 유지한다).
    @ViewBuilder private var claudeCLIRow: some View {
        toolRow("Claude Code CLI", path: claudeInfo?.path, version: claudeInfo?.version)
        if toolsChecked, claudeInfo == nil {
            VStack(alignment: .leading, spacing: 6) {
                Text(loc("Mobius는 Claude Code CLI로 계정을 로그인·전환합니다. 아래 버튼으로 공식 설치 스크립트를 실행하세요 (관리자 권한 불필요)."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button {
                        installClaude()
                    } label: {
                        if installingClaude {
                            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(loc("설치 중…")) }
                        } else { Text(loc("Claude Code 설치")) }
                    }
                    .disabled(installingClaude)
                    Spacer()
                }
                if !claudeInstallMessage.isEmpty {
                    Text(claudeInstallMessage).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func installClaude() {
        installingClaude = true
        claudeInstallMessage = loc("설치 스크립트를 내려받아 실행 중입니다… (최대 1~2분)")
        Task {
            let err = await ClaudeCLI.install()
            // 로그인 셸 호출(최대 30초)이라 메인 밖에서 — 이 Task 는 뷰의 메인 액터를 물려받는다.
            let info = await Task.detached { ClaudeCLI.locate() }.value
            await MainActor.run {
                installingClaude = false
                claudeInfo = info
                claudeInstallMessage = err ?? loc("설치 완료! 이제 계정을 추가할 수 있어요.")
            }
        }
    }

    /// CLI별 자동 전환 토글 + 등록 계정 요약 — 설치 현황의 Claude/Codex 탭 공용.
    /// 계정들은 라운드 박스 안의 행으로(팝오버 카드와 같은 시각 언어 — PRIMARY 캡슐,
    /// 활성은 초록 점 + '사용 중'). 계정 추가 진입점: Claude는 로그인 플로우 버튼,
    /// Codex는 터미널 안내(adopt 방식).
    @ViewBuilder private func poolControls(_ provider: Provider) -> some View {
        // ★ 구역 순서(사용자 확정 2026-07-24): [설정 구역: 자동 전환 + 미리 전환] ─Divider─
        //   [데이터 구역: 계정 박스]. 두 토글을 붙여 종속을 근접으로 읽히게 하고, 계정
        //   박스는 구분선 아래 자기 구역을 갖는다 — 컨트롤 사이에 데이터 박스가 끼는
        //   샌드위치(자동 전환/박스/미리 전환)가 '소속 없는 줄' 어색함의 뿌리였다.
        VStack(alignment: .leading, spacing: 3) {
            Toggle(loc("자동 전환"), isOn: Binding(
                get: { state.file.isAutoSwitchEnabled(provider) },
                set: { state.setAutoSwitch($0, provider: provider) }))
            Text(provider == .antigravity
                 ? loc("쓰던 모델의 한도가 차면, 같은 모델에 여유가 확인된 다음 계정으로 옮깁니다. 켜면 agy 를 쓰는 동안 5분마다 사용량을 조회해요. 실행 중인 agy 세션은 다시 시작해야 새 계정이 적용돼요.")
                 : loc("한도가 차면 다음 계정으로 자동으로 이어집니다"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        // '미리 전환'은 자동 전환의 하위 옵션(언제 전환하나: 100% vs 임계값) — Claude 전용,
        // 구 실험실에서 승격(2026-07-24, 키·기본값 불변 — 5분 폴링이 생기므로 여전히 옵트인).
        // 부모 바로 아래 + 하위 뎁스(labsIndent) + 앞뒤 Divider, **부모를 켰을 때만 노출**
        // (동기화 하위 항목과 같은 표시 규칙 — 사용자 확정 2026-07-24). 저장값은 보존되어
        // 부모를 다시 켜면 이전 선택이 그대로 돌아온다.
        if provider == .claude, state.file.isAutoSwitchEnabled(.claude) {
            Divider()
            advisoryControls
        }
        Divider()
        let accounts = state.file.accounts(of: provider)
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                if accounts.isEmpty {
                    Text(loc("등록된 계정이 없습니다"))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                }
                ForEach(Array(accounts.enumerated()), id: \.element.id) { idx, p in
                    accountRow(p, isPrimary: idx == 0, provider: provider)
                    if idx < accounts.count - 1 {
                        Divider().padding(.leading, 24)
                    }
                }
                // 계정 추가는 박스 안의 마지막 행 — 리스트를 수정하는 액션은 리스트 안에
                // (iOS/macOS 설정의 '계정 추가' 행 패턴). 떠 있는 작은 버튼보다 히트
                // 영역이 행 전체로 넓고 소속이 분명하다. Codex는 CLI adopt 방식이라
                // 행 대신 아래 안내 텍스트가 그 역할을 한다.
                if provider == .claude {
                    Divider().padding(.leading, 30)
                    Button { state.addAccount() } label: {
                        HStack(spacing: 8) {
                            // 위 계정 행들의 점(●)과 같은 글리프 컬럼(12pt) — 크기가 다른
                            // 아이콘이 점들과 나란하면 리듬이 깨진다 (사용자 피드백).
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .bold))
                                .frame(width: 12)
                            Text(loc("계정 추가"))
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        // 팝오버 푸터의 계정 추가와 같은 회색 — 설정의 중립 팔레트에서
                        // 액센트 파랑은 혼자 튄다 (사용자 피드백).
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
            if provider == .codex {
                Text(locMarkdown("터미널에서 `codex logout` 후 `codex login`으로 추가할 계정에 로그인하면, Mobius가 몇 초 안에 자동으로 등록합니다."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(loc("지금 쓰던 계정은 이미 카드에 저장돼 있어 카드를 눌러 언제든 되돌아올 수 있어요."))
                    .font(.caption).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if provider == .antigravity {
                Text(locMarkdown("터미널에서 `agy` 를 실행해 로그인하면 자동으로 등록돼요. 다른 계정을 더하려면 agy 에서 로그아웃한 뒤 그 계정으로 로그인하세요."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }


    /// 계정 요약 행 — [점 12pt 컬럼] 닉네임 · PRIMARY(회색) · 사용 중 ……… 이메일(우측).
    /// 이메일을 오른쪽 정렬해 닉네임 길이에 따른 지그재그를 없애고(왼쪽 이름/오른쪽 값 —
    /// macOS 설정 문법), PRIMARY 캡슐은 회색 톤다운 — 중립 팔레트에서 파랑은 혼자 튄다
    /// (사용자 피드백). 활성 표시는 초록 점 + '사용 중' 캡션.
    private func accountRow(_ p: AccountProfile, isPrimary: Bool,
                            provider: Provider) -> some View {
        let isActive = p.id == state.file.activeByProvider[provider]
        return HStack(spacing: 8) {
            Circle()
                .fill(isActive ? Color.green : Color.secondary.opacity(0.3))
                .frame(width: 6, height: 6)
                .frame(width: 12)
            Text(p.nickname).font(.system(size: 11.5, weight: .medium))
            if isPrimary {
                Text("PRIMARY").font(.system(size: 7.5, weight: .bold))
                    .padding(.horizontal, 4).padding(.vertical, 1.5)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .foregroundStyle(.secondary)
            }
            if isActive {
                Text(loc("사용 중")).font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.green)
            }
            Spacer()
            // 같은 이메일이 조직마다 별개 계정이므로 이메일만으로는 행이 구분되지 않는다 —
            // 카드와 같은 부제(회사 조직 이름 · 등급)를 옆에 적는다(리뷰 지적).
            if !p.subtitle.isEmpty {
                Text(p.subtitle).font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.tail)
            }
            Text(p.emailAddress).font(.system(size: 10.5)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    /// mobius CLI 행 (설치 현황 공통 영역) — toolRow 공용 레이아웃 + 트레일링 액션.
    @ViewBuilder private var mobiusCLIRow: some View {
        toolRow("Mobius CLI",
                path: mobiusPaths.isEmpty ? nil : mobiusPaths.joined(separator: "  ·  "),
                checked: mobiusChecked) {
            if mobiusPaths.isEmpty {
                Button(loc("설치")) { installMobius() }
            } else {
                Button(loc("재설치")) { reinstallMobius() }
                Button(loc("삭제"), role: .destructive) { uninstallMobius() }
            }
        }
        if !cliMessage.isEmpty {
            Text(cliMessage).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// fallback이 없는 상태 = 어느 프로바이더 풀에도 계정이 2개 이상 없다.
    /// 전체 수로 세면 Claude 1개 + Codex 1개일 때 안내가 사라지는데, 그 상태는
    /// 여전히 어떤 풀도 자동 전환이 불가능하다.
    private var needsFallbackOnboarding: Bool {
        !Provider.allCases.contains { state.file.accounts(of: $0).count >= 2 }
    }

    private var settingsForm: some View {
        Form {
            if needsFallbackOnboarding {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(state.file.accounts.isEmpty
                              ? loc("아직 등록된 계정이 없어요")
                              : loc("Fallback 계정을 추가해 보세요"),
                              systemImage: "infinity")
                            .font(.system(size: 13, weight: .semibold))
                        Text(.init(state.file.accounts.isEmpty
                             ? loc("아래 **설치 현황**의 **계정 추가** 버튼으로 Claude 계정을 등록하세요. 개인·회사 계정을 함께 등록해 두면, 한 계정의 사용량이 차는 순간 다음 계정으로 알아서 전환됩니다.")
                             : loc("지금은 계정이 하나뿐이라 사용량이 차면 기다리는 수밖에 없어요. 아래 **설치 현황**의 **계정 추가**로 계정을 하나 더 등록하면, 한도가 차는 순간 자동으로 이어서 쓸 수 있습니다.")))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
            }
            Section(loc("일반")) {
                Picker(loc("언어"), selection: Binding(
                    get: { L10n.current },
                    set: { L10n.setLanguage($0); state.objectWillChange.send() })) {
                    Text(loc("시스템 기본")).tag("system")
                    Text("한국어").tag("ko")
                    Text("English").tag("en")
                    Text("日本語").tag("ja")
                }
                Toggle(loc("로그인 시 자동 시작"), isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        guard launchAtLoginReady else { return }  // 초기 백그라운드 로드는 무시
                        do {
                            if on { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                        } catch { cliMessage = loc("실패: %@", error.localizedDescription) }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(loc("사용량 게이지 표시"), isOn: $showUsageGauges)
                    Text(loc("계정 카드에 5시간·주간 사용량과 초기화 남은 시간을 표시합니다"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            // mobius 자체 CLI는 프로바이더와 무관한 공통 도구 — 탭 카드와 분리된
            // 자체 카드(Section)로, '설치 현황' 헤더는 여기에 (사용자 요청).
            Section(loc("설치 현황")) {
                mobiusCLIRow
            }
            Section {
                PillPicker(options: Provider.allCases.map {
                    .init(value: $0.rawValue, label: $0.displayName,
                          badge: state.file.accounts(of: $0).count)
                }, selection: $settingsTabRaw, fillsWidth: true)
                switch settingsTab {
                case .claude:
                    // 탭 콘텐츠는 VStack 한 덩어리라 Form의 행 구분선이 없다 —
                    // 다른 섹션과 같은 표현으로 Divider를 직접 넣는다 (사용자 피드백).
                    VStack(alignment: .leading, spacing: 10) {
                        claudeCLIRow
                        Divider()
                        poolControls(.claude)
                    }
                    .padding(.vertical, 2)
                    // Claude Desktop 연동은 Claude 전용 기능 — 앱 상태와 토글을 한자리에
                    // (구 실험실 → 프로바이더 탭으로 이동, 사용자 요청).
                    VStack(alignment: .leading, spacing: 10) {
                        toolRow("Claude Desktop", path: claudeDesktop?.path,
                                version: claudeDesktop?.version)
                        Divider()
                        desktopToggles
                    }
                    .padding(.vertical, 2)
                case .codex:
                    VStack(alignment: .leading, spacing: 10) {
                        toolRow("Codex CLI", path: codexInfo?.path, version: codexInfo?.version)
                        Divider()
                        poolControls(.codex)
                    }
                    .padding(.vertical, 2)
                    // 동명의 "ChatGPT" 앱이 둘일 수 있어(구형 com.openai.chat) 번들 ID
                    // com.openai.codex(Codex 데스크톱)만 대상으로 감지한다.
                    toolRow("ChatGPT", path: chatGPTApp?.path, version: chatGPTApp?.version)
                case .antigravity:
                    VStack(alignment: .leading, spacing: 10) {
                        toolRow("Antigravity CLI", path: agyInfo?.path, version: agyInfo?.version)
                        Divider()
                        poolControls(.antigravity)
                    }
                    .padding(.vertical, 2)
                }
            }
            labsSection
            Section(loc("업데이트")) {
                HStack {
                    Text(loc("현재 버전"))
                    Spacer()
                    Text("v" + state.currentVersion).foregroundStyle(.secondary)
                }
                Toggle(loc("하루 한 번 자동 확인"), isOn: $autoUpdateCheck)
                HStack {
                    Button(loc("지금 확인")) { state.checkForUpdates(manual: true) }
                        .disabled(state.updateStatus == .checking)
                    Spacer()
                    updateStatusRow
                }
            }
            supportSection
        }
        .formStyle(.grouped)
        .frame(width: 620, height: needsFallbackOnboarding ? 920 : 800)
    }

    /// 후원 — Fairy(브라우저 링크)와 카카오페이(QR 팝오버) 두 경로.
    /// 매일 보는 팝오버가 아니라 설정에만 둔다 — 작업 공간에 후원 버튼은 부담스럽다.
    private var supportSection: some View {
        Section(loc("후원")) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(loc("Mobius가 도움이 됐다면"))
                        .font(.system(size: 12, weight: .medium))
                    Text(loc("커피 한 잔으로 개발을 응원해 주세요 — Mobius는 계속 무료 오픈소스로 만들어갑니다."))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button {
                        if let url = URL(string: "https://fairy.hada.io/@mobius") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Label(loc("Fairy에서 응원하기"), systemImage: "cup.and.saucer.fill")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.35, green: 0.65, blue: 1.0))
                    Button {
                        showSupportQR.toggle()
                    } label: {
                        Label(loc("카카오페이 QR"), systemImage: "qrcode")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.black.opacity(0.85))
                    }
                    .buttonStyle(.borderedProminent)
                    // 카카오 브랜드 옐로 (#FFEB00) — 라벨은 카카오 관례대로 검정
                    .tint(Color(red: 1.0, green: 0.92, blue: 0.0))
                    .popover(isPresented: $showSupportQR, arrowEdge: .bottom) {
                        supportQRPopover
                    }
                    Spacer()
                }
            }
            .padding(.vertical, 2)
        }
    }

    /// 카카오페이 송금 링크. QR은 이 URL로 **런타임에 그린다** — v0.3.0에서 번들 이미지
    /// 리소스(Bundle.module) 로딩이 다른 Mac에서 크래시를 일으켜(CLAUDE.md 실패 기록 27),
    /// 리소스 로딩 없는 CoreImage 생성으로 교체. 생성 실패는 nil일 뿐 크래시하지 않는다.
    private static let kakaoPayURL = "https://qr.kakaopay.com/2810060110000321220134221f404759"

    private func kakaoPayQR(side: CGFloat) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(Self.kakaoPayURL.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage, output.extent.width > 0 else { return nil }
        // QR 모듈이 뭉개지지 않게 nearest 샘플링으로 2x(레티나) 크기까지 확대
        let scale = (side * 2) / output.extent.width
        let scaled = output.samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: NSSize(width: side, height: side))
        image.addRepresentation(rep)
        return image
    }

    /// 카카오페이 송금 QR 팝오버 — 스캔 안내와 함께.
    private var supportQRPopover: some View {
        VStack(spacing: 10) {
            Text(loc("커피 한 잔의 응원, 고마워요 ☕"))
                .font(.system(size: 13, weight: .semibold))
            if let qr = kakaoPayQR(side: 190) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 190, height: 190)
                    .padding(10)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1))
            }
            Text(loc("휴대폰 카메라나 카카오페이 앱으로\nQR 코드를 스캔해 주세요."))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(loc("스캔하면 카카오페이 송금 화면으로 이어져요."))
                .font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .padding(16)
    }

    /// 토글 하나를 "언제 / 하는 일 / 참고" 세 줄로 설명하는 ⓘ 팝오버 —
    /// Desktop 토글 2종과 '미리 전환'이 공용(행을 한 줄로 유지하는 이 앱의 설명 패턴).
    private func infoButton(isPresented: Binding<Bool>,
                            when: String, does: String, note: String) -> some View {
        Button { isPresented.wrappedValue.toggle() } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .popover(isPresented: isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 7) {
                    Text(loc("언제")).font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(when).font(.system(size: 11.5))
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(alignment: .top, spacing: 7) {
                    Text(loc("하는 일")).font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(does)
                        .font(.system(size: 11.5))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                Text(note).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(width: 280, alignment: .leading)
        }
    }

    // MARK: 실험실 — 여러 Mac 동기화

    /// 임계값 선제 전환 (advisory) — 기계 로컬 설정, 기본 꺼짐. AppState가 같은 키를 읽는다
    /// (advisorySwitchEnabled / advisoryThresholdPercent — 새 키 만들지 말 것).
    @AppStorage("advisorySwitchEnabled") private var advisorySwitchEnabled = false
    @AppStorage("advisoryThresholdPercent") private var advisoryThresholdPercent = 90

    @AppStorage("syncEnabled") private var syncEnabled = false
    @AppStorage("syncProvider") private var syncProvider = "icloud"
    @AppStorage("syncCustomPath") private var syncCustomPath = ""
    @AppStorage("syncPropagateDeletes") private var syncPropagateDeletes = false
    @State private var syncCategories =
        Set(UserDefaults.standard.stringArray(forKey: "syncCategories") ?? [])
    @State private var sessionsSizeText = ""

    private func categoryBinding(_ raw: String) -> Binding<Bool> {
        Binding(
            get: { syncCategories.contains(raw) },
            set: { on in
                if on { syncCategories.insert(raw) } else { syncCategories.remove(raw) }
                UserDefaults.standard.set(Array(syncCategories), forKey: "syncCategories")
            })
    }

    private func categoryRow(_ raw: String, _ title: String, _ desc: String) -> some View {
        // ↳ 마커는 제목 줄에만 — 캡션은 마커 폭만큼 따라 들여져 제목과 정렬된다.
        HStack(alignment: .top, spacing: 5) {
            childMarker.padding(.top, 3)
            VStack(alignment: .leading, spacing: 3) {
                Toggle(title, isOn: categoryBinding(raw))
                Text(desc).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Claude Desktop 동시 전환 토글 2종 — 설치 현황의 Claude 탭에 표시
    /// (Claude 전용 기능이라 실험실보다 프로바이더 탭이 제자리다).
    @ViewBuilder private var desktopToggles: some View {
        // ★ .frame(height:17)+.offset(y:-1.5): 커스텀 뷰 라벨 Toggle은 스위치가 라벨
        //   잉크보다 ~3px 떠 보인다(픽셀 실측 — advisory 행과 동일 결함, 문자열 라벨은 정상).
        Toggle(isOn: Binding(
            get: { state.file.desktopSyncEnabled },
            set: { state.setDesktopSync($0) })) {
            HStack(spacing: 5) {
                Text(loc("계정 전환 시 Claude Desktop도 전환"))
                infoButton(
                    isPresented: $showDesktopSyncInfo,
                    when: loc("카드를 눌러 직접 계정을 바꿀 때"),
                    does: loc("Claude Desktop도 같은 계정으로 재시작해요 (2~5초)"),
                    note: loc("자동 전환일 때는 '자동 전환 시에도 Claude Desktop 전환'이 담당해요. Desktop에 연결해 둔 계정에서만 동작해요."))
            }
            .frame(height: 17)
            .offset(y: -1.5)
        }
        Divider()
        Toggle(isOn: Binding(
            get: { state.file.desktopAutoSwitchEnabled },
            set: { state.setDesktopAutoSwitch($0) })) {
            HStack(spacing: 5) {
                Text(loc("자동 전환 시에도 Claude Desktop 전환"))
                infoButton(
                    isPresented: $showDesktopAutoInfo,
                    when: loc("한도가 차서 Mobius가 알아서 계정을 바꿀 때"),
                    does: loc("Claude Desktop도 같은 계정으로 재시작해요 (2~5초)"),
                    note: loc("카드를 눌러 직접 바꿀 때는 '계정 전환 시 Claude Desktop도 전환'이 담당해요."))
            }
            .frame(height: 17)
            .offset(y: -1.5)
        }
    }

    private var labsSection: some View {
        Section(loc("실험실")) {
            // 실험실 전용 탭 제거 — 바로 위 '설치 현황'의 Claude/Codex 탭(settingsTab)이
            // 이 섹션도 함께 스코프한다(중복 탭 제거, 사용자 요청 2026-07-21). Codex 쪽은
            // 아직 기능이 없어 별도 탭이 절반 빈 상태였다. 코덱스 선택 시 빈 화면이 "고장"
            // 처럼 보이지 않게 아래 안내를 확실히 띄운다.
            switch settingsTab {
            case .claude:
                claudeLabs
            case .codex:
                Text(loc("Codex용 실험 기능은 아직 없어요."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            case .antigravity:
                Text(loc("Antigravity용 실험 기능은 아직 없어요."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }
        }
    }

    /// 임계값 선제 전환 (advisory) — 활성 Claude 계정의 5시간 사용량을 약 5분마다 폴링해
    /// 한도가 100% 차기 전에 미리 폴백으로 자동 전환한다. 기본 꺼짐.
    /// 설치 현황 Claude 탭의 '자동 전환' 하위 옵션(1-depth 들여쓰기) — 구 실험실에서 승격
    /// (2026-07-24). ★ **한 줄 행 + ⓘ 팝오버**: 캡션 달린 토글 행을 부모 바로 아래 또
    /// 쌓으면 들여쓰기가 묻혀 형제처럼 읽힌다(사용자 피드백 2026-07-24 — 구 독립 설명 줄은
    /// ⓘ로 이동, Desktop 토글 2종과 같은 패턴). ★ **부모 '자동 전환'이 꺼져 있으면 강제
    /// off 표시 + disabled**(사용자 결정 2026-07-24, 구 "표시만" 모드·주황 콜아웃 제거) —
    /// 저장값은 보존해 부모를 다시 켜면 이전 선택이 돌아온다. 실제 동작 게이트는
    /// AppState.advisoryEffectivelyEnabled가 동일 조건으로 막는다.
    /// ★ 문구는 '자동 전환'을 헤드라인으로 — 구 '미리 알림' 라벨이 전환 기능을 알림으로
    ///   오인하게 했다(사용자 피드백 2026-07-21).
    @ViewBuilder private var advisoryControls: some View {
        let autoOn = state.file.isAutoSwitchEnabled(.claude)
        // ★ 최종형(사용자 피드백 3회, 2026-07-24): 기능명이 왼쪽(설정 행 스캔 문법 — 왼쪽은
        //   항상 이름), 켜져 있을 때만 [90%▾] 픽커가 토글 옆에 인라인, 들여쓰기 없음. 임계값
        //   의미('5시간 사용량이 이 비율에 이르면')는 ⓘ 팝오버가 설명한다. 구 문장형(픽커를
        //   문장에 심기)은 행 왼쪽이 기능명이 아닌 문장 중간부터 시작돼 스캔이 어색했다.
        // ★ Toggle("")+labelsHidden 금지 — 빈 라벨 토글은 AX role이 switch가 아니라
        //   toggle button으로 잡히고 클릭에도 반응하지 않았다(실측). Desktop 토글과 같은
        //   라벨-클로저형 Toggle로 구성 — 라벨 안 컨트롤(ⓘ·픽커)도 개별 클릭을 받는다.
        Toggle(isOn: Binding(
            get: { autoOn && advisorySwitchEnabled },
            set: { advisorySwitchEnabled = $0 })) {
            // ★ .frame(height:) 필수 — 커스텀 뷰 라벨 Toggle은 라벨 프레임이 잉크보다 위로
            //   부풀어 스위치가 ~3px 떠 보인다(픽셀 실측; 문자열 라벨 Toggle은 정상).
            //   명시 높이로 프레임 중심=잉크 중심을 강제한다. Desktop 토글 2종도 동일 픽스.
            HStack(spacing: 5) {
                childMarker
                Text(loc("한도 차기 전 미리 전환"))
                infoButton(
                    isPresented: $showAdvisoryInfo,
                    when: loc("5시간 사용량이 설정한 비율에 이르면"),
                    does: loc("한도가 다 차기 전에 여유 있는 다음 계정으로 미리 전환해요"),
                    note: loc("꺼도 한도가 100% 차면 평소처럼 자동 전환돼요. 켜면 약 5분마다 사용량을 확인합니다."))
                Spacer()
                if autoOn, advisorySwitchEnabled {
                    // .small: 기본 크기 팝업은 프레임 위쪽 여백이 커서 라벨 HStack의 중심을
                    // 아래로 밀어 토글이 ~3px 떠 보인다(픽셀 실측) — 작은 컨트롤이 11.5pt
                    // 텍스트와 비례도 맞는다.
                    Picker("", selection: $advisoryThresholdPercent) {
                        ForEach(Array(stride(from: 50, through: 95, by: 5)), id: \.self) { pct in
                            Text("\(pct)%").tag(pct)
                        }
                    }
                    .labelsHidden().fixedSize().controlSize(.small)
                }
            }
            .frame(height: 17)
            // 잔여 1.5pt는 프레임 높이와 무관한 상수(베이스라인 정렬 특성) — 시각 보정.
            .offset(y: -1.5)
        }
        .disabled(!autoOn)
    }

    /// Claude 실험 기능 — 멀티 Mac 동기화 (~/.claude 작업 데이터 미러).
    /// (임계값 선제 전환은 설치 현황 Claude 탭의 '자동 전환' 하위로 승격, 2026-07-24.)
    @ViewBuilder private var claudeLabs: some View {
            // 구 Divider() 제거 — Form 안에 홀로 둔 Divider는 빈 인셋 행으로 렌더돼
            // 빈 밴드처럼 보인다(사용자 지적 2026-07-21). Form 행 간격이 이미 구분한다.
            VStack(alignment: .leading, spacing: 3) {
                Toggle(loc("다른 Mac과 동기화"), isOn: $syncEnabled)
                Text(loc("이 Mac에서 켠 항목만 동기화에 참여해요. 끄면 이 Mac은 아무 영향도 받지 않아요."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if syncEnabled {
                // 동기화 하위 항목들은 모두 위 토글의 자식 → ↳ 마커(childMarker)로 위계 표시
                // (들여쓰기 폐지 — 사용자 확정 2026-07-24). 각 행을 개별 행으로 두어
                // Form 행 밴딩(구분)을 보존한다(하나의 VStack으로 묶으면 밴딩이 사라진다).
                Text(.init(loc("🔒 **로그인 정보는 옮기지 않아요** — 계정 자격증명, 계정 목록, 비밀 토큰은 어떤 경우에도 동기화되지 않습니다. 옮겨지는 건 대화 기록·플랜·스킬 같은 작업 데이터뿐이에요.")))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8)
                        .fill(Color(red: 0.35, green: 0.65, blue: 1).opacity(0.10)))

                HStack(spacing: 5) {
                    childMarker
                    Picker(loc("보관 위치"), selection: $syncProvider) {
                        if SyncSupport.icloudRoot() != nil { Text("iCloud Drive").tag("icloud") }
                        if SyncSupport.gdriveRoot() != nil { Text("Google Drive").tag("gdrive") }
                        Text(loc("직접 선택한 폴더")).tag("custom")
                    }
                }
                if syncProvider == "custom" {
                    HStack {
                        Text(syncCustomPath.isEmpty ? loc("폴더가 선택되지 않았어요") : syncCustomPath)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(loc("다른 폴더 선택…")) { pickSyncFolder() }
                    }
                    .padding(.leading, Self.labsIndent)
                }

                categoryRow(SyncCategory.sessions.rawValue,
                            loc("대화 기록") + (sessionsSizeText.isEmpty ? "" : " · \(sessionsSizeText)"),
                            loc("다른 Mac에서 대화를 이어서 할 수 있어요 — 사용자명이 달라도 괜찮아요. 처음 한 번은 오래 걸려요."))
                    .onAppear {
                        guard sessionsSizeText.isEmpty else { return }
                        let dir = state.env.projectsDir
                        Task.detached(priority: .utility) {
                            let size = SyncSupport.formatSize(SyncSupport.directorySize(dir))
                            await MainActor.run { sessionsSizeText = size }
                        }
                    }

                categoryRow(SyncCategory.plans.rawValue, loc("플랜 문서"),
                            loc("작성해 둔 계획 파일을 함께 봐요."))

                categoryRow(SyncCategory.skills.rawValue, loc("스킬"),
                            loc("직접 만든 스킬을 모든 Mac에서 써요."))

                categoryRow(SyncCategory.globalMemory.rawValue, loc("글로벌 메모리 (CLAUDE.md)"),
                            loc("Claude가 배워 둔 내용을 함께 써서, 어느 Mac에서든 똑같이 똑똑해져요."))

                categoryRow(SyncCategory.pluginConfig.rawValue, loc("플러그인 목록"),
                            loc("어떤 플러그인을 쓰는지 목록만 맞춰요. 실제 파일은 각 Mac이 알아서 다시 내려받아요."))

                HStack(alignment: .top, spacing: 5) {
                    childMarker.padding(.top, 3)
                    VStack(alignment: .leading, spacing: 3) {
                        Picker(loc("한쪽 Mac에서 지우면"), selection: $syncPropagateDeletes) {
                            Text(loc("다른 Mac에는 남겨두기")).tag(false)
                            Text(loc("다른 Mac에서도 지우기")).tag(true)
                        }
                        Text(syncPropagateDeletes
                             ? loc("다른 Mac에서는 바로 지워지지 않고 휴지통 폴더로 옮겨져 30일간 보관돼요.")
                             : loc("지운 파일이 다른 Mac에서는 그대로 유지돼요. 가장 안전한 선택이에요."))
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 5) {
                    childMarker
                    Button(loc("지금 동기화")) { state.syncNow(manual: true) }
                        .disabled(state.syncStatus == .running)
                    Spacer()
                    syncStatusRow
                }
                Text(loc("홈 폴더 안 프로젝트는 Mac마다 사용자명이 달라도 대화를 이어 쓸 수 있어요. 홈 밖 경로는 두 Mac의 경로가 같아야 해요."))
                    .font(.caption).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
    }

    private func pickSyncFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = loc("이 폴더 사용")
        if panel.runModal() == .OK, let url = panel.url {
            syncCustomPath = url.path
            syncProvider = "custom"
        }
    }

    @ViewBuilder private var syncStatusRow: some View {
        switch state.syncStatus {
        case .idle:
            EmptyView()
        case .running:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(loc("동기화하는 중…")) }
                .font(.caption).foregroundStyle(.secondary)
        case .done(let report, let at):
            Text(loc("동기화됨 · 올림 %d · 받음 %d", report.uploaded, report.downloaded)
                 + " · " + relative(at))
                .font(.caption).foregroundStyle(.secondary)
        case .failed(let reason, let at):
            Text(loc("동기화하지 못했어요 — %@", reason) + " · " + relative(at))
                .font(.caption).foregroundStyle(.orange)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func relative(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: date, relativeTo: Date())
    }

    @ViewBuilder private var updateStatusRow: some View {
        switch state.updateStatus {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(loc("확인 중…")) }
                .font(.caption).foregroundStyle(.secondary)
        case .upToDate:
            Label(loc("최신 버전입니다"), systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .available(let info):
            Button {
                state.downloadUpdate(info)
            } label: {
                Label(loc("새 버전 v%@ 받기", info.version), systemImage: "arrow.down.circle.fill")
            }
            .buttonStyle(.borderedProminent).controlSize(.small)
        case .downloading:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(loc("다운로드 중…")) }
                .font(.caption).foregroundStyle(.secondary)
        case .failed:
            Text(loc("확인 실패 — 네트워크를 확인해주세요"))
                .font(.caption).foregroundStyle(.orange)
        }
    }

    // MARK: mobius 명령어 설치/재설치/삭제

    private var bundledMobiusPath: String? {
        Bundle.main.url(forAuxiliaryExecutable: "mobius")?.path
    }

    private func installMobius() {
        // 신규 설치는 /usr/local/bin/mobius 심볼릭 링크 (osascript로 관리자 권한)
        applyMobius(paths: ["/usr/local/bin/mobius"], action: .install)
    }

    private func reinstallMobius() {
        // 발견된 모든 위치의 심링크를 현재 번들 기준으로 재생성 (낡은 대상 교정)
        applyMobius(paths: mobiusPaths, action: .install)
    }

    private func uninstallMobius() {
        applyMobius(paths: mobiusPaths, action: .remove)
    }

    private enum MobiusCLIAction { case install, remove }

    /// 홈 아래 경로는 FileManager로 직접, /usr/local 등은 osascript 관리자 권한으로 처리.
    private func applyMobius(paths: [String], action: MobiusCLIAction) {
        guard !paths.isEmpty else { return }
        let src: String?
        if action == .install {
            guard let bundled = bundledMobiusPath else {
                cliMessage = loc("번들에서 mobius 바이너리를 찾을 수 없습니다 (개발 빌드에서는 Scripts/install-cli.sh 사용)")
                return
            }
            src = bundled
        } else {
            src = nil
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let userPaths = paths.filter { $0.hasPrefix(home) }
        let adminPaths = paths.filter { !$0.hasPrefix(home) }
        var errors: [String] = []

        for path in userPaths {
            do {
                try? FileManager.default.removeItem(atPath: path)
                if let src {
                    try FileManager.default.createSymbolicLink(atPath: path,
                                                               withDestinationPath: src)
                }
            } catch { errors.append("\(path): \(error.localizedDescription)") }
        }

        if !adminPaths.isEmpty {
            let commands = adminPaths.map { path in
                if let src { return "ln -sf \(shellQuoted(src)) \(shellQuoted(path))" }
                return "rm -f \(shellQuoted(path))"
            }
            let command = (src != nil ? ["mkdir -p /usr/local/bin"] : []) + commands
            let script = "do shell script \(appleScriptQuoted(command.joined(separator: " && "))) with administrator privileges"
            var error: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&error)
            if let error {
                errors.append(error[NSAppleScript.errorMessage] as? String ?? "\(error)")
            }
        }

        refreshMobius()
        if let first = errors.first {
            cliMessage = loc(action == .install ? "설치 실패: %@" : "삭제 실패: %@", first)
        } else if action == .install {
            cliMessage = loc("설치 완료: %@", paths.joined(separator: ", "))
        } else {
            cliMessage = loc("삭제 완료")
        }
    }

    /// POSIX shell 단일 인용 — `'` → `'\''` 로 어떤 경로도 안전하게.
    private func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// AppleScript 문자열 리터럴 — `\`와 `"` 이스케이프.
    private func appleScriptQuoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
