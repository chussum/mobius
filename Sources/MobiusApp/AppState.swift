import AppKit
import SwiftUI
import Combine
import UserNotifications
import MobiusCore

enum MenuStatus { case primaryActive, fallbackActive, allExhausted, unknown }

@MainActor
final class AppState: ObservableObject {
    @Published private(set) var file = AccountsFile()
    /// 푸터 에러 배너. 5분 지나면 tick이 자동 소거한다 — 스스로 사라지지 않아
    /// 옛 에러(예: 취소한 로그인)가 영구 잔류하던 것 방지(사용자 요청).
    @Published var lastError: String? {
        didSet { lastErrorAt = lastError == nil ? nil : Date() }
    }
    private var lastErrorAt: Date?
    static let lastErrorTTL: TimeInterval = 5 * 60
    @Published private(set) var usage: [UUID: UsageSnapshot] = [:]
    /// 사용량 엔드포인트 429의 계정별 대기 시각(실패 기록 25). 모든 조회 경로가 `fetchUsage`를 거쳐
    /// 이 표를 채우고, 조회 전에 `isBlocked`를 본다. 카드는 여기서 "조회 제한 중" 문구를 얻는다.
    @Published private(set) var usageBackoff = UsageRateLimitBackoff()
    // 수동 전환 낙관적 표시 — 클릭 즉시 이 계정을 활성으로 보여주고(스무스), 실제 refresh+스왑은
    // 백그라운드에서. 완료되면 nil로 정착(실제 activeAccountID가 인계).
    @Published var pendingSwitchID: UUID?
    private var usageTask: Task<Void, Never>?
    // 비활성 codex 게이지 프로브 — 단일 플라이트 핸들 + 순수 조회기. 게이지 전용(마킹 없음).
    private var codexUsageTask: Task<Void, Never>?
    private let codexProber = CodexUsageProber()
    // 비활성 codex 계정의 만료 access 토큰 refresh(게이지 전용) — 회전본은 credential lock 안에서
    // 활성 재확인·신원 검증 후 원자 저장한다. 활성 계정은 절대 refresh하지 않는다.
    private let codexRefresher = CodexTokenRefresher()
    // transient(네트워크/5xx) 실패 시 팝오버마다 회전 시도가 반복되지 않게 하는 계정당 재시도 쿨다운.
    private var lastCodexRefreshAttemptAt: [UUID: Date] = [:]
    // refresh_token_invalidated/invalid_grant(죽은 토큰) 계정의 긴 백오프 — 죽은 토큰은 어차피 401
    // 이므로 이 시각 전까지 refresh/probe를 아예 건너뛴다(게이지는 마지막 값에 둔다).
    private var codexRefreshDeadUntil: [UUID: Date] = [:]
    static let codexDeadRefreshCooldown: TimeInterval = 24 * 3600
    private var usageCacheLoaded = false
    private static let usageCacheKey = "usageCacheV1"

    // 폴백 로그인 검증. 네트워크 refresh는 **자동 폴백 전환 직전에만**(호출 빈도 최소 → 블락 위험↓).
    // 팝오버에서는 네트워크 0 로컬 검사(빈/만료 refresh 토큰 즉시 플래그)만 한다.
    private var fallbackLocalTask: Task<Void, Never>?
    lazy var fallbackChecker = FallbackAuthChecker(store: store)

    /// 마지막 성공 스냅샷 복원 — 비활성 계정은 저장 토큰이 만료되어(수 시간) 조회가 401로
    /// 실패할 수 있는데, 그때 빈 게이지 대신 마지막 값을 보여준다. 초기화 시각은 절대
    /// 시각이라 지나면 표기가 자연히 사라지고, 계정이 다시 활성화되면 값도 갱신된다.
    func loadUsageCacheIfNeeded() {
        guard !usageCacheLoaded else { return }
        usageCacheLoaded = true
        guard let data = UserDefaults.standard.data(forKey: Self.usageCacheKey),
              let dict = try? JSONDecoder().decode([UUID: UsageSnapshot].self, from: data)
        else { return }
        for (id, snap) in dict where usage[id] == nil { usage[id] = snap }
    }

    /// 확장 파일(AppState+Antigravity)이 게시 상태를 바꾸는 좁은 통로 — `file`/`usage` 의
    /// setter 는 이 파일 안으로 묶어 둔다.
    func publishStoreFile() { file = store.file }
    func setUsage(_ snapshot: UsageSnapshot, for id: UUID) { usage[id] = snapshot }
    func clearUsage(for id: UUID) { usage[id] = nil; saveUsageCache() }

    /// 메모리의 계정 목록이 디스크를 대표하는가 — 읽기 실패로 저장을 막은 동안(시작 실패면 빈 목록)은 아니다.
    /// 메모리 목록을 기준으로 **무언가를 지우는** 정리(Desktop 스냅샷, 게이지 캐시)는 모두 이 판정 뒤에 둔다
    /// (리뷰 3회차 Claude P1-1).
    var memoryRepresentsDisk: Bool { store.loadFailure == nil }

    func saveUsageCache() {
        guard memoryRepresentsDisk else { return }
        let ids = Set(store.file.accounts.map(\.id))
        let pruned = usage.filter { ids.contains($0.key) }
        if let data = try? JSONEncoder().encode(pruned) {
            UserDefaults.standard.set(data, forKey: Self.usageCacheKey)
        }
    }
    /// 게이지 캐시 유효 시간 — 팝오버를 자주 여닫아도 이 간격보다 잦게 조회하지 않는다
    let usageStaleness: TimeInterval = 240

    // MARK: 배지(인증 의심) — 무상태 세션활동×토큰만료 판정 (AuthSuspicion)

    /// 알림을 이미 보낸 의심 계정 id — **알림 중복만** 막는 최소 영속 집합이다(의심 조건
    /// 자체는 무상태라 저장하지 않는다). 재시작해도 같은 에피소드에 다시 알리지 않고,
    /// 회복(조건 해제)하면 제거돼 다음 재발엔 다시 알린다.
    private var notifiedSuspects: Set<UUID> = []
    private var notifiedSuspectsLoaded = false
    private static let notifiedSuspectsKey = "authSuspectNotifiedV1"

    private func loadNotifiedSuspectsIfNeeded() {
        guard !notifiedSuspectsLoaded else { return }
        notifiedSuspectsLoaded = true
        guard let data = UserDefaults.standard.data(forKey: Self.notifiedSuspectsKey),
              let ids = try? JSONDecoder().decode(Set<UUID>.self, from: data) else { return }
        notifiedSuspects = ids
    }

    /// 변경 시에만 저장 — 현재 계정 id로 필터해 삭제된 계정의 잔재를 정리한다.
    private func saveNotifiedSuspects() {
        let ids = Set(store.file.accounts.map(\.id))
        notifiedSuspects = notifiedSuspects.filter { ids.contains($0) }
        if let data = try? JSONEncoder().encode(notifiedSuspects) {
            UserDefaults.standard.set(data, forKey: Self.notifiedSuspectsKey)
        }
    }

    /// 활성 계정의 저장 스냅샷 access 만료 시각 캐시 — 한 계정만 담는다(활성). 값싼 절반이
    /// 매 틱 호출해도 파일을 다시 읽지 않도록, 캐시가 비었거나 다른 계정 키일 때만 계산·캐싱.
    /// 5분 fresh sync마다 invalidate돼 다음 조회가 갱신된 스냅샷으로 재계산된다.
    private var expiryCache: (id: UUID, expiry: Date?)?

    private func cachedStoredExpiry(for id: UUID) -> Date? {
        if let c = expiryCache, c.id == id { return c.expiry }
        let exp = (try? store.secret(for: id)).flatMap { UsageFetcher.expiresAt(from: $0.keychainBlob) }
        expiryCache = (id, exp)
        return exp
    }

    private func invalidateExpiryCache() { expiryCache = nil }

    /// 배지 값싼 절반 — **IO 0**(Keychain·네트워크 없음, 만료 캐시 + 워처 인메모리 활동만).
    /// 로그인 플로우 가드 **아래**에서 매 틱 돈다. 활성 Claude가 없으면 배지를 비운다.
    /// 조건이 안 성립하면 배지·알림 기록에서 빼고(재발 시 다시 알림), 이미 플래그면
    /// 라이브 재검증 없이 유지한다(승격은 5분 블록의 라이브 절반이 fresh sync 뒤에만).
    private func recomputeBadgeCheap(now: Date) {
        loadNotifiedSuspectsIfNeeded()
        guard let active = store.file.active(of: .claude) else {
            if !authSuspect.isEmpty { authSuspect = [] }
            return
        }
        // 배지는 활성 계정 전용 신호 — 활성이 바뀌면 옛 계정의 잔여 배지를 정리한다.
        let stale = authSuspect.subtracting([active.id])
        if !stale.isEmpty { authSuspect.subtract(stale) }

        let holds = AuthSuspicion.cheapConditionsHold(
            lastActivityAt: watcher.lastActivity,
            storedExpiresAt: cachedStoredExpiry(for: active.id), now: now)
        guard holds else {
            if authSuspect.contains(active.id) { authSuspect.remove(active.id) }
            if notifiedSuspects.contains(active.id) {
                notifiedSuspects.remove(active.id); saveNotifiedSuspects()
            }
            return
        }
        // 조건 성립 — 이미 플래그면 여기서 끝(라이브 재검증은 5분 블록에서만).
        // 아직 미플래그면 아무것도 안 하고 종료(승격은 라이브 절반이 fresh sync 뒤에).
    }

    /// 배지 라이브 절반 — 이번 사이클에 **fresh sync가 성사된 뒤에만** 호출한다.
    /// 값싼 조건을 갱신된 캐시로 재확인하고, 여전히 성립하면 저장 secret을 직접 읽어(파일
    /// 읽기 — subprocess 아님) confirmed로 최종 판정한다. 참이면 배지에 넣고, 알림은
    /// notified 집합에 없을 때만 1회 보내고 집합에 추가·저장한다.
    private func recomputeBadgeLive(now: Date) {
        loadNotifiedSuspectsIfNeeded()
        guard let active = store.file.active(of: .claude) else { return }
        guard AuthSuspicion.cheapConditionsHold(
            lastActivityAt: watcher.lastActivity,
            storedExpiresAt: cachedStoredExpiry(for: active.id), now: now) else { return }
        // confirmed = 신선도 단언: 방금 동기화된 그 스냅샷을 그대로 읽는다(독립 라이브 읽기 아님).
        let liveExpiry = (try? store.secret(for: active.id))
            .flatMap { UsageFetcher.expiresAt(from: $0.keychainBlob) }
        guard AuthSuspicion.confirmed(liveExpiresAt: liveExpiry, now: now) else { return }
        authSuspect.insert(active.id)
        if !notifiedSuspects.contains(active.id) {
            notifiedSuspects.insert(active.id)
            saveNotifiedSuspects()
            notify(title: loc("인증 확인 필요"),
                   body: loc("%@ 계정의 세션이 도는데 로그인이 만료된 채예요. 카드의 '다시 로그인'을 눌러주세요.", active.nickname))
        }
    }

    let env: MobiusEnvironment
    let store: AccountStore
    let io: ClaudeConfigIO
    let codexIO: CodexConfigIO
    let switcher: Switcher
    let watcher: SessionLogWatcher<RateLimitHit>              // Claude 세션 로그
    let codexWatcher: SessionLogWatcher<CodexRateLimitStatus> // Codex 세션 로그
    let codexRouter = CodexStatusRouter() // 전환 전 세션 파일 격리 (계정 오귀속 방지)
    /// ★ 모든 프로바이더가 있어야 한다 — 빠지면 `engines[provider]!` 가 틱마다 멈춘다(설계 4.8).
    let engines: [Provider: AutoSwitchEngine] = Dictionary(uniqueKeysWithValues:
        Provider.allCases.map { ($0, AutoSwitchEngine(provider: $0)) })

    // MARK: Antigravity (설계 docs/design/antigravity-provider.md) — 전부 메모리 상태
    let agyIO: AntigravityConfigIO
    let agyMemory = AntigravityAutoSwitchMemory()
    lazy var agyTokens = AntigravityTokenSource(
        secretCandidates: { AntigravityInstallInfo.clientSecretCandidates() })
    /// 자동 전환 작업(폴·후보 확인·전환) — 풀당 하나. 공통 틱은 기다리지 않는다.
    var agyAutoTask: Task<Void, Never>?
    /// 팝오버의 비활성 계정 게이지 조회.
    var agyUsageTask: Task<Void, Never>?
    /// Antigravity 풀의 15초 대사(adopt·reconcile) — 공통 틱이 기다리지 않는다(리뷰 1회차 Codex P2-1).
    var agyReconcileTask: Task<Void, Never>?
    /// 수동 전환 — 풀당 하나의 쓰기 체인. 연속 클릭은 앞 작업이 끝난 뒤 **마지막 요청만** 쓴다
    /// (리뷰 1회차 Codex P1-4). 진행 중에는 자동 전환 작업을 시작하지 않는다.
    var agyManualTask: Task<Void, Never>?
    var agyManualSeq = 0
    /// 작업 시작 확인(라이브 이메일 대조)이 실패한 뒤 자가복구를 다시 시도할 시각 — 실패할 때마다
    /// 3초 틱마다 security 값 읽기를 되풀이하지 않게(리뷰 1회차 Claude P2-1).
    var agyStartCheckRetryAt = Date.distantPast
    /// accounts.json 읽기 실패 알림을 이미 보냈는가, 마지막 다시 읽기 시도 시각(리뷰 2회차 Codex P1-1).
    var storeLoadFailureNotified = false
    var lastStoreReloadAttempt = Date.distantPast
    /// 마지막 대사에서 Antigravity 풀이 실패했는가 — 그동안 엔진 onTick 과 자동 쓰기를 건너뛴다(4.6).
    var agyPoolFailed = false
    /// 마지막 15초 대사(adopt·reconcile)가 실패한 풀 — 다음 대사가 성공할 때까지 그 풀의 엔진
    /// onTick 을 건너뛴다(설계 4.6). 프로바이더별 오류 격리로 한 풀의 실패가 다른 풀을 멈추지 않는다.
    var poolsFailedReconcile: Set<Provider> = []
    var agyKnownGeneration = 0
    /// 활성 Antigravity 계정이 활성이 된 시각. 재시작하면 지금으로 시작한다 — 재시작 전의
    /// 기록으로는 떠나지 않는다(설계 4.7 「엔진 규칙」).
    var agyActiveSince = Date()
    var agyLastPollAt = Date.distantPast
    var agyConsecutivePollFailures = 0
    /// invalid_grant 계정의 긴 백오프(게이지 전용 — needsReauth·엔진은 건드리지 않는다).
    /// 거부된 저장값의 지문을 함께 쥐어, 재로그인으로 저장값이 바뀌면 바로 풀린다.
    var agyDeadUntil: [UUID: AntigravitySecret.DeadMark] = [:]
    var agyLastFetchAttempt: [UUID: Date] = [:]
    var agyLoggedUnknownFraction = false
    lazy var desktopSwitcher = DesktopSwitcher(env: env)
    lazy var desktopCoordinator = DesktopCoordinator(switcher: desktopSwitcher)
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var lastReconcileAt = Date.distantPast
    private var lastActiveSnapshotSyncAt = Date.distantPast
    static let reconcileInterval: TimeInterval = 15
    static let activeSnapshotSyncInterval: TimeInterval = 5 * 60 // 활성 계정 토큰 스냅샷 동기화
    // 만료 임박 폴백 자동 refresh: 1시간마다 스윕, 만료 3일 전부터, 계정당 최소 6시간 간격.
    private var lastProactiveRefreshSweepAt = Date.distantPast
    private var lastProactiveRefreshAt: [UUID: Date] = [:]
    static let proactiveRefreshSweepInterval: TimeInterval = 3600
    static let proactiveRefreshRenewWindow: TimeInterval = 3 * 24 * 3600
    static let proactiveRefreshPerAccountGate: TimeInterval = 6 * 3600
    // 만료 토큰 게이지용 refresh(reactive)의 계정당 재시도 쿨다운 — transient(네트워크/5xx)
    // 실패 시 usage 캐시가 안 갱신돼 계속 stale로 남으므로, 이게 없으면 팝오버를 여닫을
    // 때마다 회전 시도가 반복된다. 성공하면 즉시 해제(exp가 미래로 풀려 재진입도 자연히 멈춤).
    private var lastUsageRefreshAttemptAt: [UUID: Date] = [:]
    static let usageRefreshRetryCooldown: TimeInterval = 600

    /// 배지 의심 계정 — 카드 배지·'다시 로그인' 버튼 노출에만 쓴다(표시 전용).
    /// 무상태 판정(recomputeBadgeCheap/Live)이 채운다. ★ 절대 needsReauth로 승격하지 말 것
    /// (AuthSuspicion 주석 참조 — 이슈 #4 재발).
    @Published private(set) var authSuspect: Set<UUID> = []

    // MARK: 임계값 선제 전환 (advisory) 상태 — 전부 인메모리(스냅샷 아님)

    /// 후보 "없음" 마지막 판정 시각 — 엔진의 백오프 창(shouldProbeCandidates)에 넘긴다.
    /// distantPast로 시작. ★ advisory가 해제돼도 distantPast로 리셋하지 않는다 — 경계에서
    /// 켜졌다 꺼졌다 하는 오실레이션이 백오프를 매번 무장해제해 폴백을 계속 두드리는 것을 막는다.
    private var lastNoCandidateAt = Date.distantPast
    /// 계정별 "마지막으로 경고를 알린 창의 resetsAt". 같은 창에 중복 알림/전환을 막는
    /// 인트라세션 가드 — 창(resetsAt)이 바뀌면 다시 알린다. **영속하지 않는다.**
    private var lastAdvisedResetsAt: [UUID: Date] = [:]
    /// 활성 스냅샷 동기화가 연속으로 실패한 횟수 — 3회 도달 시 푸터 배너 힌트를 띄운다.
    /// ★ **활성 Claude 프로필이 있을 때만** 증가한다(Codex-only 풀·adopt 대기 오탐 방지).
    /// true 결과가 나오면 0으로 리셋. 영속하지 않는다.
    private var consecutiveSyncFailures = 0
    /// 활성 계정 사용량 **조회**가 연속 실패한 횟수(네트워크/타임아웃/5xx 등) — 위 동기화
    /// 실패(로컬)와 별개다. `UsagePollBreaker.failureThreshold` 도달 시 배경 폴링을 멈춘다
    /// (서킷 브레이커). 성공 시 0으로 리셋, 팝오버를 다시 열면(refreshUsageIfStale) 재개.
    /// 인메모리 — 앱 재시작도 재개 신호(사용자 결정 2026-07-21).
    private var consecutiveUsagePollFailures = 0

    /// 임계값 선제 전환 기능 토글(기본 꺼짐). 설정 UI가 같은 키를 쓴다.
    private var advisorySwitchEnabled: Bool {
        UserDefaults.standard.bool(forKey: "advisorySwitchEnabled")
    }
    /// ★ 유효 게이트 — 미리 전환은 '자동 전환(Claude)'의 하위 옵션이라 **부모가 켜져 있을
    /// 때만** 동작한다(사용자 결정 2026-07-24: 부모 off면 UI도 강제 off+disabled — 구 "표시만"
    /// 모드 제거). 폴링·pill 셋/클리어 모두 이 게이트를 본다 — 부모를 끄면 5분 폴링이 서고,
    /// 남은 advisory pill은 아래 정리 경로가 다음 틱에 걷어간다.
    private var advisoryEffectivelyEnabled: Bool {
        advisorySwitchEnabled && store.file.isAutoSwitchEnabled(.claude)
    }
    /// 임계값(%) — 기본 90. 설정 UI 범위 50~95(step 5). Int/Double 저장 모두 관대하게 읽는다.
    private var advisoryThreshold: Double {
        let raw = UserDefaults.standard.object(forKey: "advisoryThresholdPercent")
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        return 90
    }

    init() {
        let env = MobiusEnvironment.live()
        let kc = SystemKeychain()
        self.env = env
        // 초기화 실패(accounts.json 손상 등)는 빈 스토어로 시작하고 에러 표시
        let store: AccountStore
        var initError: String?
        do {
            store = try AccountStore(env: env, keychain: kc)
        } catch {
            // 빈 스토어로 시작하되 **저장을 막는다** — 첫 틱의 자동 등록이 빈 목록으로 기존 파일을 덮지
            // 않게(리뷰 2회차 Codex P1-1, 실패 기록 13). 다시 읽기에 성공하면 풀린다(tick 이 재시도).
            store = AccountStore(env: env, keychain: kc, afterLoadFailure: error)
            initError = loc("계정 목록 로드 실패: %@", error.localizedDescription)
        }
        self.store = store
        self.io = ClaudeConfigIO(env: env, keychain: kc)
        self.codexIO = CodexConfigIO(env: env)
        self.agyIO = AntigravityConfigIO(unifiedMarker: env.antigravityUnifiedMarker)
        self.switcher = Switcher(env: env, keychain: kc, store: store, io: io,
                                 extraIOs: [codexIO, agyIO])
        self.watcher = SessionLogWatcher(env: env)
        self.codexWatcher = SessionLogWatcher.codex(env: env)
        // 구버전 바이너리가 accounts.json을 저장하며 per-account provider를 드롭했다면 Codex 계정이
        // Claude 풀로 흡수돼 매 틱 자격증명 디코드 실패로 degraded 상태가 된다. secret이 provider의
        // authority이므로 로드 직후 진짜 provider로 되돌리고, 되돌린 게 있으면 사용자에게 경고한다.
        if let reassigned = try? switcher.healMisassignedProviders(), !reassigned.isEmpty {
            let names = reassigned
                .map { "\($0.nickname) (\($0.from.displayName)→\($0.to.displayName))" }
                .joined(separator: ", ")
            let warn = loc("구버전이 저장한 계정 목록에서 프로바이더 정보가 소실돼 복구했습니다: %@", names)
            initError = initError.map { "\($0)\n\(warn)" } ?? warn
        }
        // 구버전 프로필(조직 미상)에 저장 스냅샷의 organizationUuid를 채운다 — 같은 이메일의 다른
        // 조직으로 로그인했을 때 이 프로필이 이메일만으로 잡혀 덮어써지지 않게(실패 기록 23).
        // 비밀 파일이 있는 계정만 읽으므로 Keychain 승인창은 뜨지 않는다.
        _ = try? switcher.backfillOrganizationUUIDs()
        // 등급 표시 규칙이 바뀌어도 기존 프로필은 등록 때의 문자열을 들고 있다 — 스냅샷에서 다시 계산.
        _ = try? switcher.refreshTierLabels()
        self.file = store.file
        self.lastError = initError
        // init에서의 직접 대입은 didSet이 불리지 않는다 — TTL 기준점을 수동 기록
        if initError != nil { lastErrorAt = Date() }

        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }

        // 옛 연속-401 누적 배지 저장키를 1회 제거한다 — 무상태 판정으로 대체됐고, 남겨두면
        // 구버전 바이너리가 이 키를 읽어 유령 배지를 띄울 수 있다(의심 조건용 대체키는 없다).
        UserDefaults.standard.removeObject(forKey: "authFailuresV1")
        // 알림 중복 방지 집합은 한 번만 로드한다.
        loadNotifiedSuspectsIfNeeded()

        // CLI 등 외부 변경 통지 수신
        observer = DistributedNotificationCenter.default().addObserver(
            forName: MobiusNotification.accountsChanged, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.reload() } }

        // 앱 실행 시 Claude 자격증명 Keychain에 한 번 접근해 권한을 미리 받는다 —
        // 여기서 '항상 허용'을 한 번 누르면, 이후 계정 추가/전환 각 단계마다 반복해서
        // 권한 요청이 뜨지 않는다. (ACL이 이미 허용돼 있으면 조용히 지나간다.)
        let ioForWarmup = io
        Task.detached(priority: .utility) { _ = try? ioForWarmup.readLiveSnapshot() }

        // 3초 주기: 로그 스캔 → 자동 전환 판단 (빠른 fallback). reconcile/adopt는 내부에서
        // 15초로 게이팅해 Keychain 접근·라이브 추종 바운스를 늘리지 않는다.
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        Task { @MainActor in await tick() }
    }

    deinit {
        timer?.invalidate()
        if let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }

    /// 팝오버가 열릴 때 호출 — 캐시가 만료된 계정만 사용량 조회 (상시 폴링 없음)
    func refreshUsageIfStale() {
        // 임계값 폴 서킷 브레이커 재개 지점 — 사용자가 앱을 다시 열었으니(네트워크가
        // 돌아왔을 가능성) 연속 실패 카운터를 풀어 배경 폴링을 재개시킨다(사용자 결정).
        consecutiveUsagePollFailures = 0
        loadUsageCacheIfNeeded()
        guard UserDefaults.standard.object(forKey: "showUsageGauges") == nil
                || UserDefaults.standard.bool(forKey: "showUsageGauges") else { return }
        guard usageTask == nil else { return }
        let now = Date()
        // Claude만 — Codex 게이지는 세션 로그에서 얻는다 (tick의 processCodexBatches).
        // needsReauth 계정도 계속 조회한다 — CLI에서 직접 `claude auth login`으로 복구하는
        // 경우, 조회가 200이면 그 복구를 감지해 needsReauth를 자동으로 푼다(아래 성공 경로).
        // 여전히 401이면 `!profile.needsReauth` 가드가 재알림을 막으므로 스팸은 없다.
        // 사용량 조회가 요청 제한(429) 중인 계정은 건너뛴다 — 팝오버를 열 때마다 제한 중인
        // 엔드포인트를 다시 부르지 않는다(실패 기록 25). 만료 토큰 refresh도 함께 쉰다.
        let stale = store.file.accounts.filter {
            $0.provider == .claude &&
            (usage[$0.id]?.fetchedAt ?? .distantPast) < now.addingTimeInterval(-usageStaleness) &&
            !usageBackoff.isBlocked($0.id, now: now)
        }
        guard !stale.isEmpty else { return }
        usageTask = Task { @MainActor in
            defer { usageTask = nil }
            var reauthChanged = false
            for profile in stale {
                // 대상을 고른 뒤 앞 계정을 조회하는 동안(await), 5분 폴링이나 한도 검증이 이 계정의
                // 429를 기록했을 수 있다 — 막 막힌 계정을 한 번 더 부르지 않는다(리뷰 지적).
                if usageBackoff.isBlocked(profile.id, now: Date()) { continue }
                let isActive = store.file.activeAccountID == profile.id
                // 활성 계정은 저장 스냅샷 대신 **라이브 토큰**으로 조회한다 — claude CLI가
                // 라이브 토큰을 갱신하므로 저장본이 낡으면 401 오탐(잘 쓰는데 "재로그인 필요")이
                // 난다. 비활성 계정은 라이브가 그 계정이 아니므로 저장 스냅샷을 쓴다.
                // ★ 라이브를 쓸 땐 **라이브 이메일이 이 프로필과 맞는지** 확인한다 —
                //   activeByProvider 마커가 외부 로그인보다 최대 15초 뒤처지므로, 확인 없이
                //   쓰면 X의 토큰으로 조회한 결과를 Y의 게이지에 쓰고 401이면 Y에 재로그인
                //   딱지까지 붙인다(이 PR이 없애는 오귀인과 같은 클래스). 불일치면 저장
                //   스냅샷으로 내려온다 — 그건 계정 id로 꺼내므로 오귀인이 불가능하다.
                guard let blob = usageQueryBlob(for: profile.id) else { continue }
                // 비활성 계정의 저장 access 토큰이 만료됐으면 게이지를 못 읽어 얼어붙는다
                // (만료 토큰의 401은 재인증 딱지 없이 건너뛴다). 429는 따로 다룬다 — 대기 시각을
                // 기록하고 그동안 이 계정을 대상에서 뺀다(실패 기록 25). 폴백 refresh 기계로 미리 갱신한다 — 활성은
                // check의 첫 guard가 절대 건드리지 않고, 회전 토큰은 원자 저장되며,
                // refresh 토큰이 만료/폐기면 needsReauth로 마킹된다(계정당 access TTL≈1h라
                // 갱신 후엔 만료 조건이 풀려 재-refresh가 자연히 멈춘다 = 스톰 없음).
                var fetchBlob = blob
                if !isActive, !profile.needsReauth,
                   let exp = UsageFetcher.expiresAt(from: blob), exp <= now {
                    // 계정당 쿨다운: 최근 시도가 있으면 이번 라운드는 아예 건너뛴다(만료 토큰이라
                    // 어차피 게이지도 못 읽는다). transient 실패가 팝오버마다 회전 시도로 반복되지
                    // 않게 하는 것 — 첫 시도는 게이팅 안 됨(distantPast)이라 프리즈 해소는 유지.
                    guard now.timeIntervalSince(lastUsageRefreshAttemptAt[profile.id] ?? .distantPast)
                            >= Self.usageRefreshRetryCooldown else { continue }
                    lastUsageRefreshAttemptAt[profile.id] = now
                    switch await fallbackChecker.check(profile.id,
                                                       activeAccountID: store.file.activeAccountID,
                                                       now: now, allowNetwork: true) {
                    case .refreshedAlive:
                        lastUsageRefreshAttemptAt[profile.id] = nil   // 성공 — 쿨다운 해제
                        if let fresh = (try? store.secret(for: profile.id))?.keychainBlob {
                            fetchBlob = fresh
                        }
                    case .dead, .storeFailed:
                        // **네트워크로만 알 수 있는** 죽음(invalid_grant / 저장 실패) — 매 팝오버
                        // 함께 도는 validateFallbacksLocally는 로컬 검사(allowNetwork:false)라
                        // 못 잡는다. 여기서 알림을 전담한다(check가 이미 needsReauth 마킹).
                        reauthChanged = true
                        notify(title: loc("재로그인 필요"),
                               body: loc("%@ 계정의 인증이 만료됐어요. 카드의 '다시 로그인'을 눌러주세요.", profile.nickname))
                        continue
                    case .organizationMismatch:
                        reauthChanged = true
                        notifyMixedCredentials(profile.nickname, .organizationMismatch)
                        continue
                    case .locallyDead, .noRefreshToken, .mixedSnapshot, .sharedLineage:
                        // **로컬로 판정 가능**한 죽음 — 매 팝오버 함께 도는 validateFallbacksLocally가
                        // 알림을 전담하므로(같은 계정에 알림 2개 방지) 여기선 알리지 않는다.
                        // check가 켠 needsReauth 반영(reload)만 하고 조용히 스킵.
                        reauthChanged = true
                        continue
                    case .transient, .notFallback, .noSecret:
                        continue   // 갱신 실패/불가 — 쿨다운 뒤 재시도
                    }
                }
                switch await fetchUsage(accountID: profile.id, keychainBlob: fetchBlob) {
                case .ok(let snap):
                    usage[profile.id] = snap
                    // 조회 성공 = 토큰 살아있음 → 잘못 남은 재로그인 마킹 자가 해제
                    if profile.needsReauth {
                        try? store.setNeedsReauth(profile.id, false)
                        reauthChanged = true
                    }
                    // 리셋 시각 보정: 로그 기반 감지는 시각이 없으면 24h로 때웠지만
                    // usage API는 진짜 리셋 시각을 안다. 이 계정이 limited로 마킹돼 있고
                    // 소진된 한도(≥100%)의 실제 리셋이 현재 기록과 다르면 그 값으로 교정.
                    if let cur = store.file.accounts.first(where: { $0.id == profile.id })?.rateLimit,
                       let real = verifiedResetCorrection(snap, modelScoped: cur.modelScoped,
                                                          now: Date()),
                       abs(cur.resetsAt.timeIntervalSince(real)) > 60 {
                        try? store.update(profile.id) {
                            $0.rateLimit = RateLimitInfo(resetsAt: real, recordedAt: cur.recordedAt,
                                                         modelScoped: cur.modelScoped)
                        }
                        reauthChanged = true // reload 유발용 (상태 변경 반영)
                    }
                case .unauthorized:
                    // ★ 이 갈래는 401/403만 받는다. 429(`rateLimited`)는 `fetchUsage`가 대기 시각으로
                    //   기록했고, 인증 판정에 섞이면 멀쩡한 계정에 재로그인 딱지가 붙는다.
                    // 401/403 = 이 계정의 토큰이 거부됨. 계정별 토큰으로 조회하므로 오귀인 불가.
                    // 단 자연 만료 토큰의 401은 **활성/비활성 모두** 오탐이라 마킹하지 않는다 —
                    // 활성도 잠자기 등으로 claude가 안 돌면 라이브 토큰이 만료된 채 남는다
                    // (이슈 #4: 오마킹 → 엔진이 멀쩡한 주계정을 밀어내던 연쇄의 수정).
                    // 판정 규칙은 UsageFetcher.shouldMarkReauthAfterAuthError 참조.
                    // ★ 판정 대상은 fetchBlob: refresh 성공 시 fetchBlob은 신선한(유효) 토큰이라
                    //   그래도 401이면 폐기로 마킹, refresh를 안 한 경로면 fetchBlob==blob.
                    let marked = UsageFetcher.shouldMarkReauthAfterAuthError(blob: fetchBlob,
                                                                            isActive: isActive)
                        && !profile.needsReauth
                    if marked {
                        try? store.setNeedsReauth(profile.id, true)
                        reauthChanged = true
                        notify(title: loc("재로그인 필요"),
                               body: loc("%@ 계정의 인증이 만료됐어요. 카드의 '다시 로그인'을 눌러주세요.", profile.nickname))
                    }
                    // 위 규칙이 못 잡는 죽음(활성 계정의 진짜 폐기)은 이제 무상태 배지
                    // (AuthSuspicion.cheapConditionsHold/confirmed — recomputeBadgeCheap/Live)가
                    // 세션 활동 × 토큰 만료 상관으로 감지한다. 여기서 401을 누적하지 않는다.
                case .rateLimited, .failed:
                    continue   // 요청 제한(대기 시각 기록됨)·네트워크 오류 — 토큰 문제가 아니므로 누적하지 않는다
                }
            }
            if reauthChanged {
                MobiusNotification.postAccountsChanged()
                reload()
            }
            saveUsageCache()
        }
    }

    /// codex 전환 직전, 진행 중인 비활성 게이지 refresh를 정지·완료대기시킨다 — 전환↔회전 HTTP
    /// 창(케이스2: 왕복 중 전환)을 닫는다. cancel()은 루프의 다음 계정 진입을 막아, 대기를 현재 처리
    /// 중인 계정의 진행 중 HTTP(refresh 후 probe까지 최대 2회 순차) 완료까지로 바운드한다.
    private func quiesceCodexUsageTask() async {
        codexUsageTask?.cancel()
        await codexUsageTask?.value
    }

    /// 팝오버가 열릴 때 호출 — **비활성 codex** 계정의 게이지를 네트워크로 조회한다(Claude의
    /// refreshUsageIfStale와 대칭). 활성 codex 계정은 세션 로그 in-band 경로(tick의
    /// processCodexBatches)가 그대로 담당하므로 제외한다 — processCodexBatches는 손대지 않는다.
    ///
    /// ★ **게이지 전용**: usage 캐시(usage[id])만 채운다. setNeedsReauth·엔진·rateLimit 기록을
    /// 절대 호출하지 않고(CodexUsageProber의 안전 계약), 자격증명은 저장 스냅샷 바이트를 읽기
    /// 전용으로만 쓴다(쓰기/refresh/codex 실행 없음). 401은 만료된 비활성 토큰이라 무해하게
    /// 게이지를 stale로 둔다. wham/usage는 codex가 이미 폴링하는 상태 엔드포인트라 추가 쿼터
    /// 부담이 없어(B1), showUsageGauges와 함께 기본 활성이다(별도 토글 없음 — Claude와 대칭).
    /// 신선도/쿨다운 기준은 usage[id].fetchedAt(영속됨) — 재시작 후에도 엔드포인트를 난타하지 않는다.
    func refreshCodexUsageIfStale() {
        loadUsageCacheIfNeeded()
        guard UserDefaults.standard.object(forKey: "showUsageGauges") == nil
                || UserDefaults.standard.bool(forKey: "showUsageGauges") else { return }
        guard codexUsageTask == nil else { return }
        let now = Date()
        let codexActiveID = store.file.activeByProvider[.codex]
        // 비활성 codex 계정 중 게이지 캐시가 만료된 것만. 활성은 로그 경로가 담당하므로 제외.
        let stale = store.file.accounts.filter {
            $0.provider == .codex && $0.id != codexActiveID &&
            (usage[$0.id]?.fetchedAt ?? .distantPast) < now.addingTimeInterval(-usageStaleness)
        }
        guard !stale.isEmpty else { return }
        codexUsageTask = Task { @MainActor in
            defer { codexUsageTask = nil }
            var updated = false
            for profile in stale {
                if Task.isCancelled { break }
                // 죽은 토큰 계정은 긴 백오프 동안 refresh/probe를 아예 건너뛴다(어차피 401 → 무의미).
                if let deadUntil = codexRefreshDeadUntil[profile.id], now < deadUntil { continue }
                // 저장된 auth.json 스냅샷 바이트를 읽는다. refresh 성공 시 아래에서 회전본으로 교체.
                guard let authJSON = try? store.secretData(for: profile.id) else { continue }
                var probeBytes = authJSON

                // 저장 access 토큰이 이미 만료됐으면 게이지를 못 읽어 얼어붙는다(GET엔 회전이 없어
                // 만료 토큰으로 조회하면 401만 받는다) → refresh로 미리 되살린다. **활성 계정은 절대
                // refresh하지 않는다**(락 밖 fresh-read로 활성/전환중 계정을 재확인).
                let liveActiveID = store.file.activeByProvider[.codex]
                if profile.id != liveActiveID, profile.id != pendingSwitchID,
                   let exp = CodexAuthBlob.accessTokenExpiry(fromAuthJSON: authJSON), exp <= now {
                    // 계정당 쿨다운: 최근 시도가 있으면 이번 라운드는 건너뛴다(만료 토큰이라 게이지도
                    // 어차피 못 읽는다). 첫 시도는 게이팅 안 됨(distantPast)이라 프리즈 해소는 유지.
                    guard now.timeIntervalSince(lastCodexRefreshAttemptAt[profile.id] ?? .distantPast)
                            >= Self.usageRefreshRetryCooldown else { continue }
                    lastCodexRefreshAttemptAt[profile.id] = now
                    let refreshOutcome = await Task { await codexRefresher.refresh(authJSON: authJSON) }.value
                    switch refreshOutcome {
                    case .refreshed(let rotated):
                        // ★ 원자 capture: credential lock 안에서 (1) 활성 재확인(TOCTOU — 그 사이
                        //   자동/수동 전환으로 활성이 됐으면 라이브 ~/.codex가 authoritative이므로
                        //   회전본을 버린다), (2) 신원/형태 검증(실패 기록 1/13 클래스: 손상·타 계정
                        //   바이트가 스냅샷을 덮어쓰지 않게), (3) 원자 저장. 하나라도 어긋나면 기존
                        //   스냅샷을 보존한다(덮어쓰지 않음).
                        let stored: Data? = store.withCredentialLock(profile.id) { () -> Data? in
                            guard profile.id != store.file.activeByProvider[.codex] else { return nil }
                            // 락 안에서 스냅샷을 다시 읽는다 — HTTP 왕복 중 adopt/재로그인이 끼면
                            // 신규 로그인 스냅샷을 구 세션 회전본으로 덮는 edge를 차단(회전본 폐기).
                            guard let current = try? store.secretData(for: profile.id),
                                  current == authJSON else { return nil }
                            guard codexIO.recognizesSecret(rotated),
                                  CodexConfigIO.email(fromAuthJSON: rotated) == profile.emailAddress,
                                  CodexTokenRefresher.refreshToken(fromAuthJSON: rotated)?.isEmpty == false
                            else { return nil }
                            do { try store.setSecretData(rotated, for: profile.id) } catch { return nil }
                            return rotated
                        }
                        guard let stored else { continue }   // 활성이 됨 / 검증 실패 — 이번 라운드 스킵
                        probeBytes = stored
                        lastCodexRefreshAttemptAt[profile.id] = nil   // 성공 — 쿨다운 해제
                        codexRefreshDeadUntil[profile.id] = nil
                    case .invalidated:
                        // 죽은 refresh 토큰(세션 종료) — 게이지 전용 방화벽: 엔진/persisted reauth를
                        // 절대 건드리지 않고, 긴 백오프(codexRefreshDeadUntil)만 남기고 stale로 둔다.
                        codexRefreshDeadUntil[profile.id] = now.addingTimeInterval(Self.codexDeadRefreshCooldown)
                        continue
                    case .transient:
                        // refresh POST는 위 Task {} 쉴드로 취소 비전파라 여기는 순수 네트워크/5xx다
                        // (우리 자신의 취소로 인한 transient는 이 분기에 도달할 수 없다).
                        continue   // 쿨다운 뒤 재시도(게이지는 마지막 값 유지)
                    }
                }

                // B1 게이지 조회 — (가능하면 갱신된) 바이트로. 읽기 전용, 아무것도 마킹하지 않는다.
                switch await codexProber.probe(authJSON: probeBytes, now: now) {
                case .usage(let snap):
                    usage[profile.id] = snap
                    updated = true
                case .stale, .transient:
                    continue   // 게이지를 마지막 스냅샷에 둔다 — 아무것도 마킹하지 않는다.
                }
            }
            if updated { saveUsageCache() }
        }
    }

    /// 팝오버 열 때 폴백 계정을 **네트워크 0 로컬 검사**만 한다 — 빈/시간만료 refresh 토큰을
    /// 즉시 needsReauth로 플래그(fore.st 같은 손상 스냅샷 대응). 실제 네트워크 refresh는 하지
    /// 않는다(계정 리스크 최소화 — 매 팝오버마다 서버 호출 안 함). 진짜 refresh 검증은
    /// 자동 폴백 전환 직전에만 한다(preflightFallback).
    func validateFallbacksLocally() {
        guard fallbackLocalTask == nil else { return }
        let active = store.file.activeAccountID
        let now = Date()
        // Claude 전용: 이 checker는 Claude refresh 토큰 형태만 판정한다. Codex 계정이 새면
        // (a) 활성 제외 가드가 Claude activeAccountID 기준이라 활성 Codex가 우회될 수 있고
        // (b) 팝오버마다 Codex 계정 수만큼 불필요한 secret 디코드 시도가 돈다.
        let targets = store.file.accounts.filter { $0.provider == .claude && $0.id != active && !$0.needsReauth }
        guard !targets.isEmpty else { return }
        fallbackLocalTask = Task { @MainActor in
            defer { fallbackLocalTask = nil }
            var changed = false
            for p in targets {
                let r = await fallbackChecker.check(p.id, activeAccountID: active, now: now, allowNetwork: false)
                if r == .noRefreshToken || r == .locallyDead {
                    changed = true   // targets는 !needsReauth만 → 새 전이 → 1회 알림
                    notify(title: loc("재로그인 필요"),
                           body: loc("%@ 계정의 로그인이 만료됐어요. 카드의 '다시 로그인'을 눌러주세요.", p.nickname))
                } else if r == .mixedSnapshot || r == .sharedLineage {
                    // 저장 스냅샷이 섞였거나 다른 카드와 계보를 나눠 가졌다(네트워크 0으로 판정) —
                    // 여기서 알림을 전담한다.
                    changed = true
                    notifyMixedCredentials(p.nickname, r)
                }
            }
            if changed { MobiusNotification.postAccountsChanged(); reload() }
        }
    }

    /// 자동 폴백이 이 계정으로 넘어가기 **직전** 실제 refresh로 검증한다. 죽었으면(마킹됨)
    /// false를 반환해 전환을 취소 — 다음 틱에 엔진(onTick)이 needsReauth를 제외하고 다음 폴백을
    /// 고른다. 살아있거나(refresh 성공) 판단 불가(네트워크 오류)면 true(전환 진행).
    private func preflightFallback(_ id: UUID, now: Date) async -> Bool {
        let r = await fallbackChecker.check(id, activeAccountID: store.file.activeAccountID,
                                            now: now, allowNetwork: true)
        switch r {
        case .dead, .locallyDead, .noRefreshToken, .storeFailed:
            let name = store.file.accounts.first { $0.id == id }?.nickname ?? "?"
            notify(title: loc("재로그인 필요"),
                   body: loc("%@ 계정의 로그인이 만료돼 전환을 건너뛰었어요. '다시 로그인'을 눌러주세요.", name))
            return false
        case .organizationMismatch, .mixedSnapshot, .sharedLineage:
            // 전환하면 이 카드와 다른 조직으로 로그인되거나, 다른 카드와 나눠 가진 계보를 쓰게 된다 —
            // 죽은 계정과 같이 전환을 취소한다(checker가 마킹했으므로 다음 틱엔 다른 폴백을 고른다).
            notifyMixedCredentials(store.file.accounts.first { $0.id == id }?.nickname ?? "?", r)
            return false
        default:
            return true   // refreshedAlive / transient / notFallback → 전환 진행
        }
    }

    /// 저장 스냅샷에 다른 조직의 토큰이 들어 있었거나(`.organizationMismatch`·`.mixedSnapshot`),
    /// 다른 카드와 같은 refresh 토큰을 나눠 가졌을 때(`.sharedLineage`) — 실패 기록 24.
    /// "만료"와 문구를 나눈다 — 사용자가 할 일은 같지만(다시 로그인), 로그인할 **조직**을 골라야 한다.
    private func notifyMixedCredentials(_ name: String, _ result: FallbackCheckResult) {
        let body = result == .sharedLineage
            ? loc("%@ 계정이 다른 카드와 같은 로그인을 나눠 쓰고 있었어요. 카드의 '다시 로그인'으로 이 조직에 다시 로그인해 주세요.", name)
            : loc("%@ 계정에 다른 조직의 로그인이 저장돼 있었어요. 카드의 '다시 로그인'으로 이 조직에 다시 로그인해 주세요.", name)
        notify(title: loc("재로그인 필요"), body: body)
    }

    /// 만료 임박한 폴백의 refresh 토큰을 미리 갱신한다 — refresh가 새 refresh 토큰(연장된
    /// 만료)을 주므로, 안 쓰던 폴백이 몇 주 뒤 조용히 죽는 것을 막는다. 폴백만(활성 제외),
    /// **만료 3일 이내**일 때만, 계정당 **6시간 이상 간격**으로만 호출(→ 블락 위험 미미).
    /// 성공하면 만료일이 멀어져 다음 스윕엔 대상에서 빠진다. 이미 만료/토큰없음이면
    /// checker가 네트워크 0으로 needsReauth 마킹.
    private func proactiveRefreshExpiringFallbacks(now: Date) async {
        let active = store.file.activeAccountID
        var changed = false
        // Claude 폴백만 — OAuth refresh는 Claude 자격증명 형식 전용이다. Codex 계정에
        // 이 검사를 돌리면 refresh 토큰을 못 읽어 잘못 needsReauth로 마킹된다.
        for p in store.file.accounts where p.provider == .claude && p.id != active && !p.needsReauth {
            guard let snap = try? store.secret(for: p.id),
                  let exp = CredentialBlob.refreshTokenExpiresAt(from: snap.keychainBlob),
                  exp.timeIntervalSince(now) < Self.proactiveRefreshRenewWindow,
                  (lastProactiveRefreshAt[p.id] ?? .distantPast)
                      < now.addingTimeInterval(-Self.proactiveRefreshPerAccountGate)
            else { continue }
            lastProactiveRefreshAt[p.id] = now
            let r = await fallbackChecker.check(p.id, activeAccountID: active, now: now, allowNetwork: true)
            switch r {
            case .refreshedAlive:
                changed = true
            case .organizationMismatch, .mixedSnapshot, .sharedLineage:
                changed = true
                notifyMixedCredentials(p.nickname, r)
            case .dead, .locallyDead, .noRefreshToken, .storeFailed:
                changed = true
                notify(title: loc("재로그인 필요"),
                       body: loc("%@ 계정의 로그인이 만료됐어요. 카드의 '다시 로그인'을 눌러주세요.", p.nickname))
            default:
                break
            }
        }
        if changed { MobiusNotification.postAccountsChanged(); reload() }
    }

    /// 저장된 기록을 교정할 실제 리셋 시각. 없으면 nil(교정 안 함).
    ///
    /// ★ **기록을 쓰는 쪽과 정확히 같은 규칙을 쓴다**(`exhaustionHit`/`scopedExhaustionHit`):
    ///   기록의 종류와 같은 창만 보고, 아직 안 지난 리셋 중 **가장 늦은 것**. 예전엔 이 함수만
    ///   따로 `min()`을 썼는데, 쓰는 쪽이 `max()`라 5시간·주간이 함께 소진되면 **저장(+5일) →
    ///   교정(+2시간) → 2시간 뒤 해제 → 아직 주간 소진인 계정으로 복귀 → 다시 hit** 의 무한
    ///   왕복이 된다. 두 규칙을 나란히 두지 말고 한 곳에서만 정의한다.
    private func verifiedResetCorrection(_ s: UsageSnapshot, modelScoped: Bool,
                                         now: Date) -> Date? {
        (modelScoped ? s.scopedExhaustionHit(now: now) : s.exhaustionHit(now: now))?.resetsAt
    }

    // MARK: 여러 Mac 동기화 (실험)

    enum SyncUIStatus: Equatable {
        case idle, running
        case done(SyncReport, Date)
        case failed(String, Date)
    }
    @Published var syncStatus: SyncUIStatus = .idle
    static let syncInterval: TimeInterval = 15 * 60

    private var syncMachineID: String {
        let d = UserDefaults.standard
        if let id = d.string(forKey: "syncMachineID") { return id }
        let id = UUID().uuidString
        d.set(id, forKey: "syncMachineID")
        return id
    }

    /// manual=false(자동)는 15분 게이트. 파일 IO는 백그라운드, 결과만 메인 반영.
    func syncNow(manual: Bool = false) {
        let d = UserDefaults.standard
        guard d.bool(forKey: "syncEnabled") else { return }
        if !manual {
            let last = d.double(forKey: "lastSyncAt")
            guard Date().timeIntervalSince1970 - last >= Self.syncInterval else { return }
        }
        guard syncStatus != .running else { return }
        let cats = (d.stringArray(forKey: "syncCategories") ?? [])
            .compactMap(SyncCategory.init(rawValue:))
        guard !cats.isEmpty else {
            if manual { syncStatus = .failed(loc("동기화할 항목을 하나 이상 켜주세요"), Date()) }
            return
        }
        guard let root = SyncSupport.resolvedSyncRoot() else {
            if manual { syncStatus = .failed(loc("보관 위치에 접근할 수 없어요"), Date()) }
            return
        }
        syncStatus = .running
        d.set(Date().timeIntervalSince1970, forKey: "lastSyncAt")
        let claudeDir = env.claudeDir
        let machineID = syncMachineID
        let propagate = d.bool(forKey: "syncPropagateDeletes")
        Task { @MainActor in
            let report = await Task.detached(priority: .utility) {
                let engine = SyncEngine(
                    machineID: machineID,
                    localTrashDir: claudeDir.appendingPathComponent(".mobius-trash"))
                return engine.sync(categories: cats, claudeDir: claudeDir,
                                   syncRoot: root, propagateDeletes: propagate)
            }.value
            if let first = report.errors.first, report.uploaded + report.downloaded == 0 {
                syncStatus = .failed(first, Date())
            } else {
                syncStatus = .done(report, Date())
            }
        }
    }

    // MARK: 업데이트 확인

    enum UpdateStatus: Equatable { case idle, checking, upToDate, available(ReleaseInfo), downloading, failed }
    @Published var updateStatus: UpdateStatus = .idle

    /// 최신 DMG를 앱에서 직접 내려받아 마운트한다(브라우저 의존 없이). 드래그 한 번으로 교체.
    /// 실패하면 릴리즈 페이지를 연다. (실행 중 앱을 프로그램으로 바꿔치는 자동 교체는 위험해서
    /// 하지 않는다 — 안전하게 마운트까지만.)
    func downloadUpdate(_ info: ReleaseInfo) {
        guard let dmg = URL(string:
            "https://github.com/chussum/mobius/releases/download/v\(info.version)/Mobius-\(info.version).dmg")
        else { openReleasePage(info); return }
        updateStatus = .downloading
        Task { @MainActor in
            defer { updateStatus = .available(info) }
            do {
                let (tmp, resp) = try await URLSession.shared.download(from: dmg)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                let dest = dir.appendingPathComponent("Mobius-\(info.version).dmg")
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                NSWorkspace.shared.open(dest)   // DMG 마운트 → 설치 창(드래그)
            } catch {
                openReleasePage(info)           // 실패 시 릴리즈 페이지로 폴백
            }
        }
    }

    private func openReleasePage(_ info: ReleaseInfo) {
        if let u = URL(string: info.url) { NSWorkspace.shared.open(u) }
    }
    static let updateCheckInterval: TimeInterval = 24 * 3600 // 하루 1회

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// manual=false(자동)는 토글 켜짐 + 마지막 확인에서 24시간 경과 시에만 조회.
    /// 자동 발견 알림은 같은 버전에 대해 한 번만 보낸다 (매일 잔소리 방지).
    func checkForUpdates(manual: Bool = false) {
        let defaults = UserDefaults.standard
        if !manual {
            let enabled = defaults.object(forKey: "autoUpdateCheck") == nil
                || defaults.bool(forKey: "autoUpdateCheck")
            guard enabled else { return }
            let last = defaults.double(forKey: "lastUpdateCheckAt")
            guard Date().timeIntervalSince1970 - last >= Self.updateCheckInterval else { return }
        }
        guard updateStatus != .checking else { return }
        updateStatus = .checking
        defaults.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheckAt")
        Task { @MainActor in
            guard let info = try? await UpdateChecker.fetchLatest() else {
                updateStatus = manual ? .failed : .idle
                return
            }
            if UpdateChecker.isNewer(info.version, than: currentVersion) {
                updateStatus = .available(info)
                if !manual, defaults.string(forKey: "lastNotifiedVersion") != info.version {
                    defaults.set(info.version, forKey: "lastNotifiedVersion")
                    notify(title: loc("새 버전이 나왔어요"),
                           body: loc("Mobius v%@ — 설정에서 업데이트를 확인하세요.", info.version))
                }
            } else {
                updateStatus = .upToDate
            }
        }
    }

    func reload() {
        // AccountStore는 자기 인스턴스 상태를 유지하므로 디스크에서 재로드.
        // ★ 구버전 저장 뒤 복원 함수를 지나는 같은 경로다(설계 4.4-4, 5회차 P2-2) — 앱이 떠 있는
        //   동안에는 메모리의 Antigravity 프로필 순서를 쓴다.
        let wasBlocked = store.loadFailure != nil
        try? store.reloadFromDisk()
        if wasBlocked && store.loadFailure == nil { repairAfterRecoveredLoad() }
        file = store.file
        // ★ 메모리가 디스크를 대표하지 않으면(읽기 실패로 저장을 막은 상태 — 시작 실패면 빈 목록이다)
        //   메모리를 기준으로 무엇도 지우지 않는다. 빈 목록 기준 정리는 계정마다의 Desktop 스냅샷을 모두
        //   지운다(리뷰 3회차 Claude P1-1, 실패 기록 13 의 "빈 폴백을 진실로 삼는 정리").
        guard memoryRepresentsDisk else { return }
        // 플래그(hasDesktopSnapshot)를 진실의 원천으로 삼아 스냅샷 디렉토리를 정리 —
        // 실패한 캡처의 잔재 dir이 유효 스냅샷으로 오인돼 잘못 복원되는 것을 막는다.
        let flagged = Set(store.file.accounts.filter { $0.hasDesktopSnapshot }.map { $0.id })
        desktopSwitcher.pruneSnapshotsExcept(flagged)
    }

    var menuStatus: MenuStatus {
        let now = Date()
        let pools = Provider.allCases.filter { !file.accounts(of: $0).isEmpty }
        guard pools.contains(where: { file.active(of: $0) != nil }) else { return .unknown }
        func poolExhausted(_ provider: Provider) -> Bool {
            file.accounts(of: provider).allSatisfy { $0.isLimited(now: now) || $0.needsReauth }
        }
        // 빨강 = 모든 풀이 막혀 어디서도 작업 불가.
        if pools.allSatisfy(poolExhausted) { return .allExhausted }
        // 주계정에 머무는 중인 풀은 알람색 아님 — 사용자가 직접 주계정을 선택했을 때
        // (Fable 등 일부 한도만 소진돼도) 알람색으로 보이지 않게(upstream 293a911 반영).
        // 어떤 풀이든 fallback에 활성이면 주황. (진짜 소진이면 자가복구가 fallback으로 옮긴다.)
        if pools.contains(where: { provider in
            guard let active = file.active(of: provider) else { return false }
            return active.id != file.primary(of: provider)?.id
        }) { return .fallbackActive }
        return .primaryActive
    }

    // MARK: 주기 처리

    /// 틱 재진입 가드 — @MainActor 전용 필드라 별도 동기화가 필요 없다(설정~첫 await 사이에
    /// 다른 틱이 끼어들 수 없다).
    private var tickInFlight = false

    func tick() async {
        // ★ 앞 틱이 끝나기 전에는 새 틱을 돌리지 않는다 (이슈 #15).
        // 3초 타이머(:289)는 이전 틱의 완료를 확인하지 않고 매번 새 Task를 만들고, tick()에는
        // await 지점이 여럿이라 틱들이 서로 끼어들며 **무한정 쌓인다**. 쌓인 틱은 각자 세션 로그
        // 스캔을 하나씩 더 띄우고, 그 스캔들은 워처의 스캔 락에 직렬화되므로 대기열이 영영 줄지
        // 않는다 — 스캔이 틱 간격을 한 번 넘기는 순간 스스로 못 빠져나오는 되먹임이 된다
        // (실측 제보: 2일 11시간 동안 CPU 336분을 태우며 UI 정지).
        // 워처 락 분리(SessionLogWatcher)만으로 메인 스레드 정지는 막히지만, 이 가드가 없으면
        // 스캔이 겹쳐 CPU를 계속 태운다. 두 수정은 각각 다른 증상을 막으므로 함께 둔다.
        // 건너뛴 틱은 유실이 아니다 — 내부 작업은 전부 "마지막 실행 시각" 기준 게이트라
        // 다음 틱에서 이어서 처리된다.
        guard !tickInFlight else { return }
        tickInFlight = true
        defer { tickInFlight = false }
        checkForUpdates() // 내부에서 24시간 게이트 — 실제 조회는 하루 1회
        syncNow()         // 내부에서 15분 게이트 — 켜져 있을 때만 동작
        // 오래된 푸터 에러 자동 소거 (TTL 5분)
        if let at = lastErrorAt, Date().timeIntervalSince(at) >= Self.lastErrorTTL {
            lastError = nil
        }
        let now = Date()
        // 임계값 기능이 유효하지 않으면(토글 off 또는 부모 '자동 전환' off) 남아있는 advisory를
        // 매 틱 정리한다 — **가드 위**에서 도는 값싼 로컬 정리라 라이브 자격증명을 안 건드린다
        // (로그인 플로우 감지와 경합 없음). 잔재 없음을 보장해, 꺼져 있는데 옛 advisory가
        // primary 복귀를 막거나 pill이 얼어붙는 일이 없게.
        if !advisoryEffectivelyEnabled { clearAdvisoriesIfFeatureOff() }
        // 로그인 창이 열려 있는 동안은 reconcile/자동 전환이 LoginFlow의
        // 자격증명 변경 감지와 경합하지 않도록 전체를 건너뛴다.
        // Desktop 가이드 캡처 중에도 동일 — 자동 전환이 Desktop을 재실행하면
        // 사용자가 로그인 중인 창을 죽이고 감시 신호를 오염시킨다.
        guard loginFlow == nil, desktopCapture == nil else { return }
        // accounts.json 을 읽지 못한 동안은 대사·자동 등록·자동 전환을 하지 않는다 — 저장이 막혀 있어
        // 라이브만 바꾸고 기록하지 못하는 반쪽 전환이 생긴다. 15초마다 다시 읽어 본다.
        guard storeLoadIsHealthy(now: now) else { return }
        // 배지 값싼 절반 — 가드 바로 아래(IO 0). 라이브 재검증은 5분 블록에서만.
        recomputeBadgeCheap(now: now)
        // reconcile/adopt는 15초마다만 — 3초 틱에 매번 돌리면 Keychain 접근이 잦아진다.
        // reconcile은 항상 라이브(실제 자격증명)를 진실로 삼아 active를 맞춘다 — active 마커가
        // 라이브와 어긋나면 UI가 /status와 달라지는 더 나쁜 버그가 된다(유예는 넣지 않는다).
        if now.timeIntervalSince(lastReconcileAt) >= Self.reconcileInterval {
            lastReconcileAt = now
            let activeBefore = store.file.activeByProvider
            // ★ 프로바이더별 오류 격리(설계 4.6) — agy 키체인 오류 하나가 Claude·Codex 대사를
            //   멈추지 않는다. 실패한 풀은 이번 틱의 엔진 onTick 과 자동 쓰기를 건너뛴다.
            //   Antigravity 는 공통 틱이 기다리지 않는 별도 작업에서 대사한다 — security 5초 제한이
            //   걸려도 Claude·Codex 의 처리 주기를 늦추지 않게(리뷰 1회차 Codex P2-1).
            let shared: Set<Provider> = [.claude, .codex]
            let (_, adoptFailed) = await switcher.adoptLiveAccountsIsolated(providers: shared)
            let reconcileFailed = await switcher.reconcileIsolated(providers: shared)
            poolsFailedReconcile = Set(adoptFailed.keys).union(reconcileFailed.keys)
                .union(agyPoolFailed ? [.antigravity] : [])
            notifyExternalActiveChanges(before: activeBefore, providers: shared)
            startAgyReconcile(now: now)
        }
        // 활성 계정 스냅샷을 5분마다 라이브(갱신된 토큰)와 동기화 — 오래 쓰다 크래시해도
        // 스냅샷이 낡지 않게. reconcile은 활성 불변 시 되저장을 건너뛰므로 이 보강이 그 틈을 메운다.
        // 이 fresh 스냅샷을 배지 라이브 절반과 임계값 폴이 공유한다(5분 창당 라이브 자격증명
        // subprocess 1회로 묶는 통합 — 실패 기록 3 계열의 승인창 비용 절감).
        if now.timeIntervalSince(lastActiveSnapshotSyncAt) >= Self.activeSnapshotSyncInterval {
            lastActiveSnapshotSyncAt = now   // await 전에 설정 — 이 창 안 재진입 방지
            if await switcher.refreshActiveSnapshotIfStable() {
                consecutiveSyncFailures = 0     // 진짜 fresh write — 실패 카운터 리셋
                invalidateExpiryCache()         // 스냅샷 갱신 → 만료 캐시 재계산 유도
                recomputeBadgeLive(now: now)    // fresh 스냅샷으로 confirmed 최종 판정
                // 서킷 브레이커: 사용량 조회가 3연속 실패하면 배경 폴링을 멈춘다(네트워크
                // 이상 방어 — 이상 중엔 미리 전환 자체가 무의미). 재개는 팝오버 열기/재시작.
                if advisoryEffectivelyEnabled,
                   !UsagePollBreaker.isTripped(consecutiveFailures: consecutiveUsagePollFailures) {
                    await pollThreshold(now: now)
                }
            } else {
                // false = 이른 가드 실패(라이브 이메일이 등록 활성과 불일치) 또는 저장 실패.
                // ★ 활성 Claude 프로필이 실제로 있을 때만 실패로 센다 — Codex-only 풀이나
                //   Claude adopt 대기 상태는 첫 가드가 상시/일시적으로 false라, 이 게이트가
                //   없으면 멀쩡한 사용자에게 매 세션 유령 배너가 뜬다(finding LOW-breadcrumb-scope).
                if store.file.active(of: .claude) != nil {
                    consecutiveSyncFailures += 1
                    if consecutiveSyncFailures >= 3 {
                        lastError = loc("활성 계정 동기화가 계속 실패하고 있어요 — 자동 전환·배지가 잠시 지연될 수 있어요.")
                    }
                }
            }
        }
        // 만료 임박 폴백 자동 refresh (저빈도 스윕) — 안 쓰던 폴백이 조용히 죽는 것 방지.
        if now.timeIntervalSince(lastProactiveRefreshSweepAt) >= Self.proactiveRefreshSweepInterval {
            lastProactiveRefreshSweepAt = now
            await proactiveRefreshExpiringFallbacks(now: now)
        }

        // 로그 스캔은 메인 액터 밖에서 — Codex 세션 루트는 파일이 수만 개라
        // 열거+stat(실측 ~0.1s)가 UI를 막지 않게 한다.
        // ★ [정정, 이슈 #15] 예전 주석은 "워처는 자체 락으로 안전"이라고 적혀 있었는데 정확히
        // 반대였다. 워처가 **자체 락을 갖고 있기 때문에** 메인 액터에서 그 접근자
        // (lastActivity/trackedFiles)를 만지면 진행 중인 스캔이 끝날 때까지 메인 스레드가
        // 동기 블록된다 — 백그라운드로 옮겼다는 사실이 안전을 뜻하지 않는다. 공유된 락이
        // 두 경로를 도로 붙인다. 지금은 그 두 접근자가 스캔 락과 분리된 경량 락을 쓰므로
        // 안전하지만, **워처에 새 접근자를 추가할 때 스캔 락을 잡게 하지 말 것.**
        let claudeWatcher = watcher, codexWatcher = self.codexWatcher
        let (claudeHits, codexBatches) = await Task.detached(priority: .utility) {
            (claudeWatcher.scan(now: now), codexWatcher.scanBatches(now: now))
        }.value

        // Claude: 세션 로그의 rate-limit 에러 이벤트.
        // 주의(upstream 293a911): 인증 만료(authentication_failed) 로그는 "어느 계정" 것인지
        // 적혀 있지 않아 활성 계정에 오귀인된다 → needsReauth는 로그가 아니라 usage API 401
        // (계정별 토큰으로 조회 → 오귀인 불가)로만 판정한다(refreshUsageIfStale 참조).
        // ★ [이슈 #19] **rate-limit 라인도 똑같이 익명이다.** 같은 원칙을 여기에도 적용한다 —
        //   로그 hit은 **트리거**일 뿐이고 판정은 usage API가 한다(HitAttribution 참조).
        //   전환 시점에 진행 중이던 턴이 옛 계정의 에러를 전환 **뒤에** 남기므로, 스캔 시점
        //   활성 계정에 그대로 기록하면 멀쩡한 폴백이 소진으로 박혀 자동 전환이 통째로 죽는다.
        //   그래서 hit 자체의 내용(리셋 시각·modelScoped)은 쓰지 않고 **버린다** — 검증된
        //   스냅샷에서 나온 값만 기록한다. 로그 hit의 종류·개수는 "지금 확인해 볼 이유"로만 쓴다.
        let claudeActiveID = store.file.activeByProvider[.claude]
        // 활성 변경 감지(경로 무관 — 앱 전환·CLI·외부 로그인 전부 여기서 잡힌다).
        // 첫 관찰은 "변경"이 아니다 — 앱 시작 직후 5분 동안 모델 한도 증거를 못 믿게 되면
        // 그건 그냥 손해다.
        if !sawClaudeActiveOnce {
            sawClaudeActiveOnce = true
            lastKnownClaudeActive = claudeActiveID
        } else if lastKnownClaudeActive != claudeActiveID {
            lastKnownClaudeActive = claudeActiveID
            claudeActiveChangedAt = now
        }
        var sawMonthlySpend = false
        // ★ 트리거의 신선도 기준은 **스캔이 끝난 지금**이지 틱 시작 시각(now)이 아니다
        //   (셀프리뷰 지적). 틱은 여기까지 오는 동안 reconcile·5분 스냅샷 동기화·임계값 폴을
        //   거치는데, 그중 임계값 폴은 usage 캐시를 갱신한다 — 그 스냅샷은 아직 **소진 전**
        //   (예: 96%)일 수 있고, 그런데도 `fetchedAt > now`라 "트리거보다 나중"으로 통과해
        //   방금 도착한 진짜 소진을 "여유"로 판정하고 트리거까지 태워 없앤다. 이 PR이 세운
        //   "나이가 아니라 순서" 규칙이 정확히 여기서 깨진다. 한 배치의 hit들은 같은 값을
        //   공유하므로 배치 내 캐시 재사용(네트워크 0)은 그대로다.
        let scannedAt = Date()
        for hit in claudeHits {
            // 월간 지출 한도(P3)는 창 소진이 아니다 — 기록하면 24h 폴백 오탐이 된다
            // (2026-07-13 실측: 플랜 창 여유 상태에서도 뜨고 세션은 정상 동작).
            // 단 창 소진과 겹치면 이 메시지가 우선 표시돼 창 소진을 가리므로 usage로 교차 확인.
            guard hit.kind == .window else { sawMonthlySpend = true; continue }
            await verifyAndRecordWindowHit(accountID: claudeActiveID, now: scannedAt, logHit: hit)
        }
        // 판정을 못 끝낸 트리거 재시도 — 로그 hit은 한 번만 배달되므로(오프셋 전진), 조회가
        // 실패한 트리거를 여기서 다시 보지 않으면 사용자가 타이핑을 멈춘 순간 그 소진은
        // 영영 기록되지 않는다. 재시도 주기는 HitAttribution.cooldown이 잡는다(매 틱 아님).
        for accountID in Array(pendingHitVerify.keys) {   // 루프 중 딕셔너리를 지우므로 복사
            await verifyAndRecordWindowHit(accountID: accountID, now: scannedAt, isRetry: true)
        }
        // 월 지출(P3, extra-usage) 한도 이벤트도 **같은 경로로 교차 확인**한다.
        // 이 메시지는 표시 우선순위(override)라 "무엇이 막혔는지"의 신뢰 신호가 아니어서
        // 원래도 usage로 창을 교차확인했는데, 그 전용 코드는 이 PR이 창 hit 경로에 넣은
        // 보호(순서 기반 캐시·보류 재시도·라이브 신원 확인)를 하나도 못 받고 있었다 —
        // 캐시가 나이 기준(4분)이라 소진 직전 스냅샷으로 "여유"라 오판할 수 있고, 조회가
        // 실패하면 재시도 장치가 없어 그 hit이 통째로 사라졌다(셀프리뷰 지적).
        // 판정 로직이 동일하므로 전용 경로를 지우고 합쳤다.
        if sawMonthlySpend {
            await verifyAndRecordWindowHit(accountID: claudeActiveID, now: scannedAt)
        }

        // Codex: 매 턴 실리는 rate_limits 상태 — 라우터가 전환 전 세션 파일을 걸러낸 뒤
        // 게이지 갱신 + 소진 판정 (네트워크 0)
        await processCodexBatches(codexBatches, now: now)

        for provider in Provider.allCases {
            switch provider {
            case .claude, .codex:
                // 마지막 대사가 실패한 풀은 오래된 활성 표시로 판단하지 않는다(설계 4.6).
                guard !poolsFailedReconcile.contains(provider) else { continue }
                await apply(engines[provider]!.onTick(file: store.file, now: now,
                                                      modelBlocked: modelBlockedByUsage(provider, now: now)),
                            provider: provider, now: now)
            case .antigravity:
                // 조회·후보 확인·키체인 쓰기는 공통 틱이 기다리지 않는 별도 작업에서 한다(설계 4.7).
                agyTick(now: now)
            }
        }
        file = store.file
    }

    /// 사용량 캐시가 **모델 전용 창 소진**(Fable 100%)을 보여주는 계정들. 엔진이 모델 한도 때문에
    /// 떠날 때 후보에서 뺀다 — 폴백의 `rateLimit` 기록은 그 계정이 활성일 때 hit을 맞아야 생기므로,
    /// 게이지에 100%가 떠 있어도 기록이 없는 폴백으로 옮겨 헛도는 것을 막는다(실패 기록 22).
    /// 네트워크 0 — 팝오버·advisory 폴링이 채워 둔 캐시만 읽고, 캐시가 없는 계정은 모른다고 본다
    /// (= 후보 유지, 예전 동작). `modelWindowBlocked`는 리셋 시각이 지난 항목을 무시하므로
    /// 캐시가 낡아도 지난 창으로 계정을 오래 묶어 두지 않는다.
    ///
    /// ★ 판정 자체는 `UsageSnapshot.modelWindowBlocked`(MobiusCore 순수 함수)에 있다 —
    ///   AppState는 XCTest 타깃이 없어서, 분기가 있는 술어를 여기 두면 테스트가 닿지 않는다.
    private func modelBlockedByUsage(_ provider: Provider, now: Date) -> Set<UUID> {
        guard provider == .claude else { return [] }   // Codex에는 모델 스코프 창이 없다
        // ★ 디스크 캐시를 먼저 올린다(멱등). 이 호출이 없으면 `tick()` 경로에서는 팝오버를 한 번도
        //   안 연 세션의 `usage`가 통째로 비어 있어 필터가 늘 빈 집합이 된다 — `usageCacheV1`에
        //   멀쩡한 캐시가 저장돼 있어도 그렇다. hit 검증 경로가 같은 이유로 같은 호출을 한다.
        loadUsageCacheIfNeeded()
        return Set(store.file.accounts(of: .claude).compactMap { p in
            usage[p.id]?.modelWindowBlocked(now: now) == true ? p.id : nil
        })
    }

    /// 시작 때 읽기에 실패하면 heal·backfill·등급 갱신이 빈 목록에서 끝난다. 다시 읽기에 성공한 직후, 라이브 저장
    /// (대사·스냅샷 동기화·adopt)을 재개하기 전에 한 번 더 돌린다 — 조직을 모르는 프로필이 남으면 같은 이메일의 다른
    /// 조직 로그인이 이메일 폴백으로 그 프로필을 덮는다(실패 기록 23, 병합 리뷰 Codex P1-1). 구버전이 저장한 파일의
    /// 조직은 스토어의 복원 함수(`restoringAfterLegacySave`)가 다시 읽을 때마다 이미 채운다.
    private func repairAfterRecoveredLoad() {
        if let reassigned = try? switcher.healMisassignedProviders(), !reassigned.isEmpty {
            let names = reassigned
                .map { "\($0.nickname) (\($0.from.displayName)→\($0.to.displayName))" }
                .joined(separator: ", ")
            lastError = loc("구버전이 저장한 계정 목록에서 프로바이더 정보가 소실돼 복구했습니다: %@", names)
        }
        _ = try? switcher.backfillOrganizationUUIDs()
        _ = try? switcher.refreshTierLabels()
    }

    /// accounts.json 읽기 실패(파일은 있다)로 저장이 막혀 있으면 15초마다 다시 읽어 보고, 처음 한 번
    /// 사용자에게 알린다. 다시 읽기에 성공하면 true(리뷰 2회차 Codex P1-1).
    func storeLoadIsHealthy(now: Date) -> Bool {
        if let kept = store.corruptRecoveryBackup {
            // 내용이 깨진 파일은 저장을 멈추지 않고 메모리 사본으로 복구한다 — Claude 자동 전환이 멈추지 않게.
            store.acknowledgeCorruptRecovery()
            notify(title: loc("계정 목록 파일을 복구했어요"),
                   body: loc("accounts.json 이 손상됐거나 더 새 버전의 형식이라, 앱이 기억하던 계정 목록으로 다시 저장했어요. 원본은 %@ 에 백업했어요.",
                             kept.path))
        }
        guard store.loadFailure != nil else { storeLoadFailureNotified = false; return true }
        if now.timeIntervalSince(lastStoreReloadAttempt) >= Self.reconcileInterval {
            lastStoreReloadAttempt = now
            if (try? store.reloadFromDisk()) != nil {
                storeLoadFailureNotified = false
                if lastError?.hasPrefix(loc("계정 목록 로드 실패: %@", "")) == true { lastError = nil }
                repairAfterRecoveredLoad()
                publishStoreFile()
                return true
            }
        }
        if !storeLoadFailureNotified {
            storeLoadFailureNotified = true
            let detail = store.loadFailure.map { String(describing: $0) } ?? ""
            lastError = loc("계정 목록 로드 실패: %@", detail)
            // 종류에 따라 빠져나갈 길을 다르게 알린다(리뷰 3회차 Claude P3-2).
            switch store.loadFailureKind {
            case .corrupt(let backup?):
                notify(title: loc("계정 목록 파일을 해석하지 못했어요"),
                       body: loc("accounts.json 이 손상됐거나 더 새 버전의 형식이라 계정 목록 저장과 자동 전환을 멈췄어요. 원본은 %@ 에 백업했어요. 더 새 버전의 Mobius 로 업데이트하거나, accounts.json 을 지우면(계정 목록이 비고 다시 등록해야 해요) 이어서 동작해요.",
                                 backup.path))
            case .corrupt(nil):
                // 백업을 쓰지 못했으면 원본이 유일한 사본이다 — 지우라고 안내하지 않는다(리뷰 4회차 Codex P2).
                notify(title: loc("계정 목록 파일을 해석하지 못했어요"),
                       body: loc("accounts.json 이 손상됐거나 더 새 버전의 형식이라 계정 목록 저장과 자동 전환을 멈췄어요. 원본을 백업하지 못했으니 accounts.json 을 지우지 말고, 디스크 공간과 권한을 확인한 뒤 더 새 버전의 Mobius 로 업데이트해 주세요."))
            default:
                notify(title: loc("계정 목록을 읽지 못했어요"),
                       body: loc("accounts.json 을 읽지 못해 계정 목록 저장과 자동 전환을 멈췄어요. 파일 권한을 확인해 주세요. 다시 읽히면 자동으로 이어서 동작해요."))
            }
        }
        return false
    }

    /// 외부 요인(재로그인, 또는 구 세션의 토큰 리프레시가 자격증명 파일을 되돌리는
    /// 클로버 — Codex 실측)으로 활성이 바뀌면 조용히 넘어가지 않고 알린다.
    func notifyExternalActiveChanges(before activeBefore: [Provider: UUID], providers: Set<Provider>) {
        for provider in Provider.allCases where providers.contains(provider) {
            let after = store.file.activeByProvider[provider]
            guard activeBefore[provider] != after, activeBefore[provider] != nil,
                  let name = store.file.accounts.first(where: { $0.id == after })?.nickname
            else { continue }
            notify(title: loc("%@ 활성 계정이 밖에서 바뀌었어요", provider.displayName),
                   body: loc("외부 로그인 또는 실행 중 세션의 갱신으로 활성 계정이 %@(으)로 바뀌었습니다. 카드를 눌러 되돌릴 수 있어요.", name))
        }
    }

    private func recordHit(_ hit: RateLimitHit, on accountID: UUID?, now: Date) {
        guard let accountID else { return }
        try? store.update(accountID) {
            $0.rateLimit = RateLimitInfo(resetsAt: hit.effectiveResetsAt(now: now),
                                         recordedAt: now, modelScoped: hit.modelScoped)
        }
    }

    /// Claude 사용량 조회의 **단일 관문**(실패 기록 25). 모든 경로(팝오버·5분 폴링·한도 검증·후보
    /// 확인)가 이 함수를 거친다. 429면 그 계정의 대기 시각을 기록하고, 성공하면 기록을 지운다.
    /// 결과는 종류별 값(`UsageFetchOutcome`)으로 돌려준다 — 401/403의 재인증 판정과, 무엇을 실패로
    /// 셀지(`countsAsPollFailure`)는 호출자 몫이다.
    /// 호출자는 조회 **전에** `usageBackoff.isBlocked`를 봐서 제한 중인 계정을 부르지 않는다.
    private func fetchUsage(accountID: UUID, keychainBlob: Data) async -> UsageFetchOutcome {
        let outcome = await UsageFetcher.fetchOutcome(keychainBlob: keychainBlob)
        switch outcome {
        case .ok:
            // 기록이 있을 때만 지운다 — `@Published`라 변경 메서드를 부르기만 해도 화면 갱신 신호가 나간다.
            if usageBackoff.hasRecord(accountID) { usageBackoff.recordSuccess(accountID) }
        case .rateLimited(let retryAfter):
            usageBackoff.recordRateLimited(accountID, retryAfter: retryAfter, now: Date())
        case .unauthorized, .failed:
            break
        }
        return outcome
    }

    /// usage 조회에 쓸 자격증명 blob. **활성 계정은 라이브 토큰**을 쓴다 — 저장 스냅샷은 앱
    /// 시작 직후 만료 토큰일 수 있다(claude CLI가 라이브를 갱신한다).
    ///
    /// ★ 라이브를 쓸 땐 **라이브 계정 열쇠(이메일+조직)가 그 프로필과 일치하는지 확인한다**(셀프리뷰 지적).
    ///   `activeByProvider` 마커는 reconcile이 15초마다 맞추고 로그인 창이 열려 있으면 아예
    ///   건너뛰므로, 밖에서 계정이 바뀐 직후엔 **X의 토큰으로 조회한 결과를 Y에 기록**할 수
    ///   있다 — 이 PR이 없애려는 오귀인과 정확히 같은 클래스다. 이메일 확인은 `~/.claude.json`
    ///   한 번 읽기라 Keychain 승인창과 무관하다(실패 기록 3).
    ///   불일치면 **라이브를 쓰지 않고 저장 스냅샷으로 내려온다**(아래 참조) — 저장 secret은
    ///   계정 id로 꺼내므로 그 자체가 오귀인 안전한 경로다.
    private func usageQueryBlob(for accountID: UUID) -> Data? {
        // ★ 순서 주의(실패 기록 3b): **값싼 이메일 확인을 먼저.** readLiveSnapshot은
        //   security CLI 서브프로세스라, 불일치로 버릴 결과를 먼저 읽으면 그 비용만 버린다.
        // ★ 대조는 **`firstIndex(provider:matching:)` 한 곳**으로 한다(리뷰 지적). 여기서
        //   `matches`를 직접 쓰면 관대한 쪽 규칙이 되어, 조직 미상 프로필이 아직 활성 마커를
        //   쥐고 있는 동안 라이브가 이미 다른 조직으로 바뀌어 있어도 통과한다 — 그러면 org-A
        //   토큰으로 조회한 사용량이 그 프로필에 기록된다(바로 이 주석이 말하는 오귀인).
        var live: CredentialsSnapshot?
        if store.file.activeAccountID == accountID,
           let idx = store.file.accounts.firstIndex(where: { $0.id == accountID }),
           let liveKey = try? io.liveAccountKey(),
           store.file.firstIndex(provider: io.provider, matching: liveKey) == idx {
            live = try? io.readLiveSnapshot()
        }
        // 라이브를 못 쓰는 경우(신원 불일치·Keychain 읽기 실패·토큰이 다른 조직 것)엔 **저장 스냅샷으로
        // 내려온다.** 저장 secret은 계정 id로 꺼내므로 대개 오귀인 위험이 없다 — 낡아서 조회가 실패할 수는
        // 있고, 그건 보류 트리거가 다시 시도한다. 여기서 nil로 끝내면 P3(월 지출) 교차확인은
        // 재시도 장치가 없어 그 hit이 통째로 사라진다(셀프리뷰 지적).
        // ★ 예외 둘(실패 기록 24): 열쇠가 맞아도 라이브 토큰이 다른 조직 것이면 쓰지 않고, 저장본 자체가
        //   섞였으면(토큰 Team·신원 Max) nil이다 — 그 토큰으로 조회하면 다른 조직의 사용량이 이 계정의
        //   게이지와 한도 판정에 들어간다. 판정은 CLI와 같은 `UsageQuerySource.choose`.
        return UsageQuerySource.choose(live: live, stored: try? store.secret(for: accountID)).blob
    }

    /// 계정별 마지막 **네트워크** 검증 시도 시각 — 실패 시 백오프용(HitAttribution.cooldown).
    private var lastHitVerifyAttempt: [UUID: Date] = [:]


    /// **판정이 안 끝난 트리거**(계정 → 트리거).
    /// ★ 로그 hit은 워처 오프셋이 전진해 **한 번만 배달된다.** 조회가 실패했다고 그 자리에서
    ///   버리면, 사용자가 한도 에러를 보고 타이핑을 멈춘 순간 새 에러가 안 나와 **진짜 소진이
    ///   영영 기록되지 않는다**(자동 전환이 통째로 사라짐 — 셀프리뷰 지적). 그래서 트리거를
    ///   여기 남겨 다음 틱에 다시 판정한다(쿨다운이 재시도 주기를 잡는다).
    private var pendingHitVerify: [UUID: PendingHitTrigger] = [:]
    /// 보류 트리거의 수명 — 이 시간이 지나도록 판정을 못 했으면 버린다(오프라인이 길어질 때
    /// 옛 트리거로 뒤늦게 엉뚱한 기록을 남기지 않도록).
    /// ★ `HitAttribution.modelLimitedSteadyRecheck`(15분)와 **같은 값을 쓰지 않는다**(셀프리뷰 M1).
    ///   모델 한도 기록이 있는 계정에서 보류가 걸리면 재시도는 그 간격만큼 조회를 미루는데,
    ///   두 값이 같으면 "다시 조회할 때"와 "포기할 때"가 같은 틱에 겹치고 TTL 검사가 먼저라
    ///   **한 번도 새로 조회해 보지 못한 채** 최후 폴백으로 넘어갈 수 있다. 20분으로 벌려
    ///   재시도가 반드시 한 번은 실제 조회를 하도록 보장한다.
    private static let pendingHitVerifyTTL: TimeInterval = 20 * 60
    /// 수명이 다해 포기한 뒤 그 계정의 검증을 다시 시작하기까지의 간격.
    private static let verifyGiveUpBackoff: TimeInterval = 10 * 60
    /// 계정별 "당분간 조회 안 함" 시각. (트리거는 계속 쌓아 두고 **조회만** 쉰다.)
    private var verifyGiveUpUntil: [UUID: Date] = [:]
    /// 모델 전용 한도를 **같은 값으로 다시 확인한** 계정 — 이후 재확인을 더 늦춘다.
    /// 모델 한도는 며칠 가는 상태라, 여기서 늦추지 않으면 그 기간 내내 3분마다 조회가 돌아
    /// "게이지 끄면 폴링 0" 계약이 무너진다. 기록이 바뀌면(다른 값/해제) 다시 빠른 주기로.
    private var modelLimitReconfirmed: Set<UUID> = []
    /// 연속 `.discard` 횟수 — 이 계정과 무관한 hit(다른 계정의 뒤늦은 에러)이 계속 흘러들 때
    /// 60초마다 조회가 무한히 도는 것을 막는다. `.discard`는 "이 계정은 멀쩡하다"는 뜻이라
    /// 몇 번 확인했으면 잠시 쉬어도 잃는 게 없다.
    private var consecutiveDiscards: [UUID: Int] = [:]
    private static let discardBackoffThreshold = 3
    /// Claude 활성 계정이 마지막으로 **바뀐** 시각 — 모델 전용 한도를 귀속 증거로 믿어도
    /// 되는지 판단한다(HitAttribution.modelScopeTrustWindow). 전환·외부 로그인·CLI 전환
    /// 어느 경로든 여기서 한 번에 감지된다(틱마다 값 비교).
    private var lastKnownClaudeActive: UUID?
    private var sawClaudeActiveOnce = false
    private var claudeActiveChangedAt: Date = .distantPast

    /// ★ [이슈 #19] 창 소진 hit의 **계정 귀속 검증**. 로그 hit은 트리거일 뿐이고, 이 계정이
    /// 정말 소진인지는 **그 계정의 토큰으로 조회한 usage**가 판정한다(오귀인 구조적 불가).
    ///
    /// 판정이 안 서면(조회 실패/쿨다운) **아무것도 기록하지 않는다.** 잘못된 기록은 폴백을
    /// 후보에서 빼 자동 전환을 통째로 죽이고 가짜 리셋 시각이 몇 시간 남지만, 기록을 미루면
    /// 다음 hit에서 다시 잡히기 때문이다(소진 상태면 에러가 계속 나온다).
    ///
    /// ★ 401을 여기서 needsReauth로 승격하지 않는다 — 이 경로는 "이 hit이 누구 것인가"만
    ///   판정한다. 재인증 판정은 기존 경로(refreshUsageIfStale)가 자기 조건으로 한다.
    /// - Parameter isRetry: 보류 트리거의 재시도인가(= 이번 틱에 새 로그 hit이 온 게 아니다).
    private func verifyAndRecordWindowHit(accountID: UUID?, now: Date,
                                          logHit: RateLimitHit? = nil,
                                          isRetry: Bool = false) async {
        guard let accountID else { return }
        guard let account = store.file.accounts.first(where: { $0.id == accountID }) else {
            pendingHitVerify[accountID] = nil   // 계정이 사라졌다 — 보류도 함께 정리(누수 방지)
            lastHitVerifyAttempt[accountID] = nil
            verifyGiveUpUntil[accountID] = nil
            return
        }
        // 백오프 중 — **조회만** 쉰다. ★ 트리거는 계속 등록한다(셀프리뷰 지적): 여기서
        // 신호를 통째로 버리면, 이 구간에 진짜 소진이 나고 사용자가 (막혔으니 자연스럽게)
        // 타이핑을 멈추는 순간 그 소진은 영영 기록되지 않는다 — 기록이 없으면 onTick의
        // 자가복구도 못 돈다. 조회는 백오프가 끝난 뒤 재시도 루프가 이어서 한다.
        let backingOff: Bool
        if let until = verifyGiveUpUntil[accountID] {
            if now < until {
                backingOff = true
            } else {
                verifyGiveUpUntil[accountID] = nil
                consecutiveDiscards[accountID] = 0
                // 백오프 동안은 시도조차 안 했으므로 수명 시계를 다시 건다(`restartingLifetime`).
                pendingHitVerify[accountID] = pendingHitVerify[accountID]?.restartingLifetime(at: now)
                backingOff = false
            }
        } else {
            backingOff = false
        }
        let trigger: PendingHitTrigger
        if isRetry {
            guard let previous = pendingHitVerify[accountID] else { return }
            guard now.timeIntervalSince(previous.firstSeenAt) <= Self.pendingHitVerifyTTL else {
                await giveUpVerification(previous, accountID: accountID, now: now)
                return
            }
            trigger = previous
        } else if let previous = pendingHitVerify[accountID],
                  now.timeIntervalSince(previous.firstSeenAt) > Self.pendingHitVerifyTTL {
            // 새 hit이지만 이 계정의 판정은 이미 15분째 안 서고 있다 → 조회는 잠시 쉰다.
            // ★ 단 **새 hit은 새 트리거로 남긴다**: 낡은 트리거를 버리면서 방금 도착한 가장
            //   신선한 증거까지 같이 버리면, 사용자가 (막혔으니) 타이핑을 멈추는 순간 그
            //   소진은 영영 기록되지 않는다.
            await giveUpVerification(previous, accountID: accountID, now: now)
            pendingHitVerify[accountID] = PendingHitTrigger(logHit: logHit, arrivedAt: now,
                                                            lastActiveChangeAt: claudeActiveChangedAt)
            return
        } else if let held = pendingHitVerify[accountID] {
            // 새 신호는 새 데이터를 요구하고, TTL 기준은 물려받는다(`PendingHitTrigger.receiving`).
            trigger = held.receiving(logHit, at: now, lastActiveChangeAt: claudeActiveChangedAt)
        } else {
            trigger = PendingHitTrigger(logHit: logHit, arrivedAt: now,
                                        lastActiveChangeAt: claudeActiveChangedAt)
        }
        pendingHitVerify[accountID] = trigger

        // 디스크 캐시를 먼저 올린다(멱등). ★ 안 하면 두 가지가 깨진다: 팝오버를 한 번도
        //   안 연 상태에서 saveUsageCache()가 **메모리에 있는 계정만** 기록해 나머지 계정의
        //   저장된 게이지를 지우고, 멀쩡한 디스크 캐시를 못 봐서 불필요한 조회를 한 번 더 한다.
        loadUsageCacheIfNeeded()

        let snapshot: UsageSnapshot?
        var judgedByFetch = false
        switch HitAttribution.plan(accountIsLimited: account.isLimited(now: now),
                                   hasModelLimitRecord: account.isModelLimited(now: now),
                                   modelLimitReconfirmed: modelLimitReconfirmed.contains(accountID),
                                   cachedUsageAt: usage[accountID]?.fetchedAt,
                                   hitObservedAt: trigger.needsFresherThan,
                                   lastFetchAttemptAt: lastHitVerifyAttempt[accountID],
                                   now: now) {
        case .skipAlreadyRecorded:
            pendingHitVerify[accountID] = nil   // 이미 기록됨 = 이 트리거는 해소됐다
            return
        case .skipCooldown:
            return                              // 보류 유지 — 다음 틱에 다시 본다
        case .verifyWithCache:
            // ★ 백오프 중에도 이 갈래는 막지 않는다(셀프리뷰 지적) — 백오프의 목적은
            //   **조회를 쉬는 것**이지 판정을 멈추는 게 아니다. 공짜로 판정할 수 있는데
            //   막으면, 그 사이 진짜 소진이 나도 기록이 없어 자동 전환이 최대 10분 늦는다.
            snapshot = usage[accountID]
        case .fetchUsage:
            // 트리거는 남기고 조회만 쉰다.
            if backingOff { return }
            // 사용량 조회가 요청 제한(429) 중이어도 조회만 쉰다. 제한이 트리거의 수명(TTL) 안에
            // 풀리면 재시도 루프가 잇는다. 풀리는 시각이 수명 끝 이후면 기다려도 이 트리거로는 한 번도
            // 조회하지 못하고 최후 폴백(giveUpVerification)으로 끝나므로, 최후 폴백이 이 hit을 기록할
            // 수 있으면(전환 뒤 충분히 지나 도착한 hit) 지금 넘긴다 — 수명 끝까지 미루면 자동 전환만
            // 최대 20분 늦어진다(리뷰 지적). 전환 직후에 도착한 hit은 어차피 기록되지 않으므로 트리거를
            // 붙들어 둔다. 그사이 새 hit이 오면 트리거의 hit이 바뀌어 다음 재시도에서 넘어간다
            // (`HitAttribution.givesUpEarlyWhileRateLimited`).
            if let retryAt = usageBackoff.retryDate(accountID, now: now) {
                if HitAttribution.givesUpEarlyWhileRateLimited(
                    retryAt: retryAt, firstSeenAt: trigger.firstSeenAt, ttl: Self.pendingHitVerifyTTL,
                    hitTrusted: trigger.hitTrusted) {
                    await giveUpVerification(trigger, accountID: accountID, now: now)
                }
                return
            }
            judgedByFetch = true
            lastHitVerifyAttempt[accountID] = now
            guard let blob = usageQueryBlob(for: accountID),
                  let fetched = await fetchUsage(accountID: accountID, keychainBlob: blob).snapshot
            else { return }
            usage[accountID] = fetched      // 게이지도 같이 신선해진다 (같은 계정의 같은 값)
            saveUsageCache()                // 다른 usage 갱신 지점과 동일하게 디스크에도 반영
            snapshot = fetched
        }
        guard let snapshot else { return }
        // ★ 조회하는 동안 시간이 흘렀다(네트워크 최대 10초) — 리셋 시각 비교와 기록에는
        //   틱의 낡은 now가 아니라 **지금**을 쓴다. 안 그러면 그 사이 리셋이 지난 창을
        //   소진으로 인정해, 이미 지난 resetsAt을 기록하면서 전환 알림까지 띄운다.
        let verifiedAt = Date()
        // ★ 모델 전용 한도는 **hit이 전환 직후에 도착하지 않았을 때만** 귀속 증거로 쓴다 — 그 100%는
        //   며칠 가는 상태라 "누가 이 에러를 냈는지"를 말해 주지 않는다. 오귀인은 전환 직후에 도착한
        //   hit에서만 생기므로, 그런 hit에는 이 증거를 안 쓴다(셀프리뷰 지적). 계정 창 100%는 "지금
        //   막혀 있다"라 시점 정보가 있어 이 제약이 필요 없다.
        //   ★ 검증 시각(verifiedAt)으로 재지 않는다(리뷰 지적) — 조회가 실패하거나 429로 미뤄졌다가
        //   전환 5분 뒤에 처음 성공하면, 전환 17초 뒤 도착한 다른 계정의 에러가 이 계정의 모델 한도로
        //   기록되고 멀쩡한 이 계정에서 전환한다. 도착하는 순간의 판정(`hitTrusted`)을 쓴다.
        let trustModelScope = trigger.hitTrusted
        switch HitAttribution.verdict(usage: snapshot, now: verifiedAt,
                                      trustModelScope: trustModelScope) {
        case .inconclusive:
            // 소진은 맞는데 리셋 시각을 못 얻었다(또는 한도에 바짝 붙어 API가 아직 못 따라옴)
            // — 보류를 유지하되, **방금 본 스냅샷으로는 다시 판정하지 않는다.** 안 그러면
            // 같은 스냅샷이 계속 "트리거보다 나중"으로 통과해 매 틱 같은 답만 내고 새 조회가
            // 영영 안 일어난다(셀프리뷰 지적).
            pendingHitVerify[accountID]?.needsFresherThan = verifiedAt
            // 계정 창은 여유인데 보류라면 그 이유는 모델 전용 한도뿐이다 — 최후 폴백이
            // 이걸 계정 소진으로 잘못 기록하지 않도록 종류를 남긴다(위 필드 주석 참조).
            pendingHitVerify[accountID]?.lastInconclusiveWasModelScoped =
                HitAttribution.inconclusiveIsModelScoped(usage: snapshot)
            return
        case .notYetTrusted:
            // 모델 한도는 보이는데 전환 직후라 못 믿는다 → **트리거를 버린다.**
            // ★ 보류해 뒀다가 창이 지난 뒤 같은 스냅샷으로 다시 판정하면(7차에 그렇게 했다)
            //   신뢰 창은 오귀인을 **5분 미루기만 할 뿐 막지 못한다** — 그 100%는 며칠
            //   그대로라 시간이 지나도 새 증거가 아니다(셀프리뷰 지적). 진짜 모델 한도
            //   사용자는 계속 그 에러를 만나므로, 창이 지난 뒤 **새로 도착한 hit**이
            //   기록한다 — 그게 "전환과 무관하게 발생한 신호"라는 유일한 증거다.
            // 단 백오프 카운터에는 넣지 않는다: 우리가 스스로 만든 판정 불가이지
            // "이 계정과 무관한 hit"의 증거가 아니다.
            pendingHitVerify[accountID] = nil
            return
        case .discard:
            pendingHitVerify[accountID] = nil   // 여유 있음 = 이 hit은 다른 계정 것이었다
            // 이 계정과 무관한 hit이 계속 흘러들면(다른 계정의 뒤늦은 에러) 매번 조회하게
            // 된다 — 몇 번 "멀쩡하다"를 확인했으면 잠시 쉰다. 진짜 소진이 나면 그때는
            // 계정 창이 100%가 되므로 백오프가 끝난 뒤 바로 잡힌다.
            // ★ **조회로 판정한 경우에만 센다**(셀프리뷰 지적): 전환 직후 구 계정의 잔여
            //   에러는 한 배치에 여러 개 몰려 오는데(동시 세션 수만큼), 그중 2·3번째는 방금
            //   받아 둔 캐시로 공짜 판정된다. 그것까지 세면 배치 하나로 임계값을 채워
            //   **멀쩡한 새 활성 계정**이 10분간 백오프에 걸린다 — 이 PR이 다루는 바로 그 시나리오다.
            guard judgedByFetch else { return }
            let discards = (consecutiveDiscards[accountID] ?? 0) + 1
            consecutiveDiscards[accountID] = discards
            if discards >= Self.discardBackoffThreshold {
                verifyGiveUpUntil[accountID] = verifiedAt.addingTimeInterval(Self.verifyGiveUpBackoff)
            }
            return
        case .record(let verified):
            pendingHitVerify[accountID] = nil
            consecutiveDiscards[accountID] = 0
            await record(verified, on: accountID, at: verifiedAt)
        }
    }

    /// 판정을 끝내 못 냈다(수명 20분이 찼거나, 429 대기가 수명을 넘는다) — 포기하되, **안전한 경우에만**
    /// 로그 hit을 그대로 믿는다.
    ///
    /// ★ 이 폴백이 필요한 이유: 이 PR 이후로 소진 기록은 **오직 usage 엔드포인트를 통해서만**
    ///   생긴다. 그래서 API가 죽거나 429를 뱉는 동안엔 claude 자체는 멀쩡히 돌아도 자동 전환이
    ///   통째로 멈춘다 — 수정 전에는 로그만으로 네트워크 없이 전환했다(셀프리뷰 지적).
    /// ★ 안전 조건: **hit이 전환 직후에 도착하지 않았을 것.** 오귀인은 전환 직후에 도착한 hit에서만
    ///   생기므로(전환 전에 시작된 턴이 뒤늦게 에러를 남긴다), 그 hit만 피하면 로그 hit의 귀속은
    ///   사실상 옳다. 그런 hit이면 아무것도 기록하지 않는다 — 이 PR이 막으려는 바로 그 경우다.
    ///   ★ 포기하는 시각(now)이 아니라 **hit이 도착하는 순간에** 판정한 값(`hitTrusted`)을 쓴다. 포기는
    ///   수명 끝(20분)이나 429 대기 중에 일어나므로 now로 재면 이 조건은 거의 늘 참이 되고, 도착 시각을
    ///   지금의 마지막 전환과 비교하면 도착 뒤에 사용자가 전환했을 때 진짜 소진을 버린다(둘 다 리뷰 지적).
    private func giveUpVerification(_ trigger: PendingHitTrigger, accountID: UUID, now: Date) async {
        pendingHitVerify[accountID] = nil
        verifyGiveUpUntil[accountID] = now.addingTimeInterval(Self.verifyGiveUpBackoff)
        guard let hit = trigger.logHit, trigger.hitTrusted else { return }
        // ★ 보류가 모델 전용 한도 때문이었다면 **그 종류로** 기록한다 — 로그 hit 자체는
        //   모델을 모르므로(modelScoped=false) 그대로 쓰면 계정 전체 소진이 된다(H1).
        let attributed = trigger.lastInconclusiveWasModelScoped
            ? RateLimitHit(resetsAt: hit.resetsAt, kind: hit.kind, modelScoped: true)
            : hit
        await record(attributed, on: accountID, at: now)
    }

    /// 검증된 소진을 실제로 반영한다.
    private func record(_ verified: RateLimitHit, on accountID: UUID, at verifiedAt: Date) async {
        guard let account = store.file.accounts.first(where: { $0.id == accountID }),
              !account.isLimited(now: verifiedAt) else { return }
        // 같은 내용을 다시 쓰지 않는다 — 모델 전용 한도는 며칠 유지되고 그동안 사용자는 계정을
        // 계속 쓰므로 hit이 반복해서 온다. 매번 저장하면 accounts.json이 무의미하게 갱신되고
        // recordedAt만 흔들린다(UI 깜빡임·불필요한 디스크 쓰기).
        if let existing = account.rateLimit, existing.resetsAt == verified.resetsAt,
           existing.modelScoped == verified.modelScoped, existing.resetsAt > verifiedAt {
            // 같은 모델 한도를 다시 확인했다 = 이제 알아낼 건 "계정 창이 새로 소진됐는지"뿐
            // → 재확인 주기를 늦춘다(위 modelLimitReconfirmed 참조).
            if verified.modelScoped { modelLimitReconfirmed.insert(accountID) }
            return
        }
        modelLimitReconfirmed.remove(accountID)   // 새로운 기록 — 다시 빠른 주기로
        recordHit(verified, on: accountID, now: verifiedAt)
        // ★ 엔진 호출은 **이 계정이 아직 활성일 때만.** onRateLimitHit은 hit을 인자 계정이
        //   아니라 "현재 활성 계정"에 얹어 판단하므로(markedFile), 그 사이 전환이 끝났다면
        //   엉뚱한 계정을 소진으로 보고 결정한다. 기록만 남기고 나머지는 onTick에 맡긴다.
        if store.file.activeByProvider[.claude] == accountID {
            await apply(engines[.claude]!.onRateLimitHit(file: store.file, hit: verified,
                                                         now: verifiedAt,
                                                         modelBlocked: modelBlockedByUsage(.claude, now: verifiedAt)),
                        provider: .claude, now: verifiedAt)
        }
        file = store.file
    }

    private func processCodexBatches(_ batches: [SessionLogWatcher<CodexRateLimitStatus>.Batch],
                                     now: Date) async {
        // 라우터는 활성 변경 감지를 겸하므로 배치가 비어도 매 틱 호출한다
        // (CLI/외부 전환도 다음 틱에 격리가 반영되도록).
        let codexActiveID = store.file.activeByProvider[.codex]
        let routed = codexRouter.route(batches: batches,
                                       trackedFiles: codexWatcher.trackedFiles,
                                       activeID: codexActiveID)
        guard let codexActiveID else { return }
        if let latest = routed.latestUsage {
            usage[codexActiveID] = latest.usageSnapshot(fetchedAt: now)
        }
        for hit in routed.exhaustionHits {
            // 이미 한도 기록이 있으면 중복 처리하지 않는다 — codex는 매 턴 상태를 남기므로
            // 이 가드가 없으면 15초마다 알림·엔진 호출이 반복된다 (알림 폭풍).
            let active = store.file.accounts.first { $0.id == codexActiveID }
            guard let active, !active.isLimited(now: now) else { break }
            recordHit(hit, on: codexActiveID, now: now)
            await apply(engines[.codex]!.onRateLimitHit(file: store.file, hit: hit, now: now),
                        provider: .codex, now: now)
        }
    }

    // MARK: 임계값 선제 전환 (advisory)

    /// 임계값 기능이 꺼져 있을 때 남은 advisory를 정리한다 — 매 틱(가드 위)에서 값싸게 돈다.
    /// setAdvisory의 동등성 스킵 덕에 첫 정리 이후 반복 틱은 인메모리 스캔 비용만 든다(재저장 없음).
    private func clearAdvisoriesIfFeatureOff() {
        for p in store.file.accounts where p.provider == .claude && p.advisory != nil {
            try? store.setAdvisory(p.id, nil)
        }
    }

    /// 임계값 폴 — **5분 fresh sync 성사 뒤에만** 호출된다(활성 secret이 방금 갱신됨).
    /// 활성 Claude를 저장 secret으로 조회(라이브 2차 읽기 없음)해 사용률을 얻고, 히스테리시스로
    /// advisory를 set/clear한 뒤, advisory가 유효하면 후보 탐색→엔진 판정→결정 적용을 한다.
    private func pollThreshold(now: Date) async {
        // 재인증 필요/저장 secret 없으면 스킵(secret은 5분 블록이 방금 동기화했다).
        guard let active = store.file.active(of: .claude), !active.needsReauth,
              let blob = (try? store.secret(for: active.id))?.keychainBlob else { return }
        // 저장 secret으로 조회 — 방금 fresh sync됐으므로 라이브를 한 번 더 읽지 않는다.
        // 실패(네트워크/타임아웃/5xx 등)는 서킷 브레이커 카운터를 올린다. 3연속이면 위
        // 5분 블록이 다음부터 폴을 건너뛴다. 성공하면 0으로 리셋.
        // 사용량 조회가 요청 제한(429) 중이면 이번 폴은 쉰다. 서킷 브레이커 실패로도 세지 않는다 —
        // 브레이커는 네트워크 이상을 위한 것이고, 제한은 서버가 준 시각에 스스로 풀린다(실패 기록 25).
        guard !usageBackoff.isBlocked(active.id, now: now) else { return }
        let outcome = await fetchUsage(accountID: active.id, keychainBlob: blob)
        guard case .ok(let snap) = outcome else {
            if outcome.countsAsPollFailure { consecutiveUsagePollFailures += 1 }
            return
        }
        consecutiveUsagePollFailures = 0
        usage[active.id] = snap
        // await 뒤 활성이 바뀌었을 수 있다 — 재확인.
        guard let current = store.file.active(of: .claude), current.id == active.id else { return }

        let threshold = advisoryThreshold
        let util = snap.fiveHourPercent ?? 0

        // 히스테리시스 set/clear. set: 임계값 이상 + 리셋 시각 존재 → detectedAt 보존해 세운다.
        // clear: 밴드 아래(임계값-5 이하) + 기존 advisory 존재 → 해제하되 백오프·last-advised
        //        맵은 **건드리지 않는다**(새 창은 resetsAt이 달라 자연히 재알림된다).
        // 그 사이(밴드 내부)면 그대로 둔다.
        if AdvisoryRecord.shouldSet(utilization: util, threshold: threshold),
           let resetsAt = snap.fiveHourResetsAt {
            let detectedAt = current.advisory?.detectedAt ?? now  // 이미 있었으면 첫 시각 보존
            try? store.setAdvisory(active.id,
                AdvisoryRecord(utilization: util, resetsAt: resetsAt, detectedAt: detectedAt))
        } else if AdvisoryRecord.shouldClear(utilization: util, threshold: threshold),
                  current.advisory != nil {
            try? store.setAdvisory(active.id, nil)
        }
        // else(밴드 내부 or advisory 없음): advisory 필드는 그대로 둔다.

        // advisory가 여전히 유효한 경우에만 후보 탐색 + 엔진 판정 + 알림/전환.
        guard let advised = store.file.active(of: .claude), advised.id == active.id,
              let advisory = advised.advisory else { return }

        let engine = engines[.claude]!
        var verifiedCandidate: UUID?
        // 후보 탐색은 "전환 가능(switch-eligible)"할 때만 — 풀 자동 전환이 켜져 있고(스펙 AC3:
        // 폴백은 switch-eligible probe에서만 읽는다) 백오프 창을 지났을 때. 자동 전환이 꺼져
        // 있으면 후보는 알림 경로에서 쓰이지 않으므로 탐색(네트워크)도 생략한다.
        if store.file.isAutoSwitchEnabled(.claude),
           engine.shouldProbeCandidates(lastNoCandidateAt: lastNoCandidateAt, now: now) {
            verifiedCandidate = await probeCandidate(now: now)
            // 후보 있으면 백오프 리셋(distantPast=즉시 재탐색 허용), 없으면 now(백오프 시작).
            // ★ 여기서만 리셋한다 — advisory clear에서는 절대 리셋하지 않는다(오실레이션 방어).
            lastNoCandidateAt = verifiedCandidate != nil ? .distantPast : now
            // 후보 탐색(네트워크) 중 활성이 바뀌었을 수 있다 — 재확인.
            guard let still = store.file.active(of: .claude), still.id == active.id else { return }
        }

        // ★★★ 로드-베어링 순서 (finding MEDIUM-notify-ordering) — 절대 재배열 금지.
        // "맵을 먼저 쓰고 플래그를 계산"하면 비교가 항상 같아져 alreadyAdvised가 영원히 true가
        // 되고, 토글-off 알림(notifyAdvisoryOnly)이 영구히 삼켜진다(엔진 테스트는 플래그를
        // 파라미터로 주입받아 초록으로 남는다 — 캡처-비교-호출-쓰기 순서로만 잡힌다).
        //   1) 직전 last-advised resetsAt을 **맵 쓰기 전에** 지역 변수로 포착한다.
        let priorAdvised = lastAdvisedResetsAt[active.id]
        //   2) 포착한 지역 값과 이번 advisory의 resetsAt을 비교해 alreadyAdvised를 계산한다.
        let alreadyAdvised = priorAdvised == advisory.resetsAt
        //   3) 엔진 판정을 호출하고 결정을 적용한다.
        let decision = engine.checkAdvisory(file: store.file, activeID: active.id,
                                            verifiedCandidate: verifiedCandidate,
                                            alreadyAdvised: alreadyAdvised, now: now)
        await apply(decision, provider: .claude, now: now)
        //   4) **그런 다음에야** 이번 폴의 resetsAt을 맵에 쓴다(토글 상태 무관).
        lastAdvisedResetsAt[active.id] = advisory.resetsAt
    }

    /// advisory가 걸린 활성 계정의 폴백 후보를 우선순위대로 검증한다. 임계값 미만인 첫 후보의
    /// id를 반환(없으면 nil). ★ **네트워크 refresh는 `.escalate`(만료+쿨다운경과)에서만** —
    /// AppState:225-232의 검증된 가드를 그대로 미러링한다(멀쩡한 폴백 토큰을 회전시켜 벽돌
    /// 만들지 않도록). 이 메서드는 배지 집합·notified 집합을 절대 건드리지 않고, checker가
    /// 스스로 하는 것 이상으로 needsReauth를 마킹하지 않는다(추가 알림도 없음 — stale sweep 전담).
    private func probeCandidate(now: Date) async -> UUID? {
        let threshold = advisoryThreshold
        let active = store.file.activeByProvider[.claude]
        for p in store.file.accounts where p.provider == .claude
            && p.id != active && !p.isLimited(now: now) && !p.needsReauth {
            // 사용량 조회가 요청 제한(429) 중인 후보는 확인할 수 없다 — 건너뛴다. 만료 토큰 refresh로
            // 승격하는 것도 함께 쉰다(조회를 못 할 거면 토큰을 회전시킬 이유가 없다).
            if usageBackoff.isBlocked(p.id, now: now) { continue }
            guard let secret = try? store.secret(for: p.id) else { continue }
            // 섞인 저장본(토큰과 신원이 다른 조직 종류, 실패 기록 24)은 조회하지 않는다 — 다른 조직의 사용률로
            // 후보를 고르게 된다. 고른다 해도 Switcher가 설치를 거부한다(SwitcherError.mixedSnapshot).
            // 판정은 usageQueryBlob과 같은 UsageQuerySource.choose. needsReauth 마킹은 로컬 검증이 한다.
            guard case .stored(var fetchBlob) = UsageQuerySource.choose(live: nil, stored: secret) else { continue }
            switch AutoSwitchEngine.candidateProbeAction(
                    expiresAt: UsageFetcher.expiresAt(from: fetchBlob),
                    now: now,
                    lastRefreshAttemptAt: lastUsageRefreshAttemptAt[p.id],
                    cooldown: Self.usageRefreshRetryCooldown) {
            case .skipCooldown:
                continue   // 만료 + 쿨다운 중 — 판정 없이 스킵(죽었다고 단정 금지)
            case .useStoredToken:
                break      // 저장 토큰 유효(또는 만료 정보 없음) — 네트워크 없이 아래서 조회
            case .escalate:
                // ★ 만료 + 쿨다운 경과일 때만 네트워크 refresh로 승격한다.
                lastUsageRefreshAttemptAt[p.id] = now
                switch await fallbackChecker.check(p.id, activeAccountID: active,
                                                   now: now, allowNetwork: true) {
                case .refreshedAlive:
                    lastUsageRefreshAttemptAt[p.id] = nil   // 성공 — 쿨다운 해제
                    guard let fresh = (try? store.secret(for: p.id))?.keychainBlob else { continue }
                    fetchBlob = fresh   // 회전된 신선한 토큰으로 조회
                default:
                    continue   // dead/storeFailed/locallyDead/noRefreshToken/transient 등 —
                               // checker가 이미 마킹, 추가 알림 없이 스킵(stale sweep 전담)
                }
            }
            guard let snap = await fetchUsage(accountID: p.id, keychainBlob: fetchBlob).snapshot else { continue }
            usage[p.id] = snap
            if (snap.fiveHourPercent ?? 0) < threshold { return p.id }   // 임계값 미만 = 검증된 후보
        }
        return nil
    }

    func apply(_ decision: Decision, provider: Provider, now: Date) async {
        switch decision {
        case .none: break
        case .allExhausted:
            notify(title: loc("%@ 모든 계정 한도 소진", provider.displayName),
                   body: loc("전환 가능한 계정이 없습니다. 리셋을 기다려주세요."))
        case let .notifyAdvisoryOnly(id):
            // 임계값 선제 경고 알림 — **소진이 아니다**(문구가 섞이면 거짓말). 자동 전환이
            // 꺼진 풀에서만 온다. 계정+창(resetsAt) 전이당 1회 — 엔진이 alreadyAdvised로
            // 걸러 이 케이스를 딱 한 번만 돌려주므로(pollThreshold의 last-advised 맵) 여기선
            // 무조건 알린다.
            let name = store.file.accounts.first { $0.id == id }?.nickname ?? "?"
            notify(title: loc("⚠️ %@ 계정 한도가 가까워요", name),
                   body: loc("%@ 계정이 설정한 임계값에 도달했어요. 자동 전환이 꺼져 있으니 필요하면 직접 전환하세요.", name))
        case let .notifyExhaustedOnly(id):
            let name = store.file.accounts.first { $0.id == id }?.nickname ?? "?"
            notify(title: loc("한도 소진 — 자동 전환이 꺼져 있습니다"),
                   body: loc("%@ 계정이 한도에 도달했습니다. 수동으로 전환하세요.", name))
        case let .notifyModelLimitedOnly(id):
            // ★ "계정 한도 소진"과 문구를 공유하면 거짓말이 된다 — 계정은 다른 모델로 계속
            //   쓸 수 있다(같은 이유로 메뉴바·CLI도 이 상태를 소진으로 표시하지 않는다).
            let name = store.file.accounts.first { $0.id == id }?.nickname ?? "?"
            notify(title: loc("모델 한도 — 자동 전환이 꺼져 있습니다"),
                   body: loc("%@ 계정에서 이 모델만 한도에 걸렸어요. 계정은 다른 모델로 계속 쓸 수 있어요.", name))
        case let .switchTo(id, reason):
            // Antigravity 전환은 후보 확인·기대 상태 재확인을 거치는 전용 경로(agyHandleDecision)만
            // 쓴다 — 여기로 오면 그 확인 없이 쓰게 되므로 막는다.
            guard provider != .antigravity else { return }
            // 마지막 대사가 실패한 풀은 오래된 활성 표시로 자동 쓰기를 하지 않는다(설계 4.6) —
            // onTick 뿐 아니라 로그 hit·임계값 이벤트가 바로 들어오는 이 공통 진입점에서도 막는다
            // (리뷰 1회차 Codex P2-2).
            guard !poolsFailedReconcile.contains(provider) else { return }
            // 전환 직전 검증(Claude 전용): 자동 폴백(activeExhausted)이나 임계값 선제
            // 전환(thresholdAdvisory)으로 넘어가기 전에 대상 계정을 실제 OAuth refresh로
            // 확인한다. 죽었으면 취소(마킹됨) → 다음 틱에 엔진이 다음 폴백을 고른다.
            // (Codex는 OAuth refresh 검증 경로가 없어 스킵한다.)
            // 모델 전용 한도 전환도 "자동 전환"이다 — 전환 전 검증과 primary 자동 복귀
            // 플래그를 계정 소진과 동일하게 적용한다(문구만 다르다).
            let autoFromPrimary = reason == .activeExhausted || reason == .thresholdAdvisory
                || reason == .modelExhausted
            if autoFromPrimary, provider == .claude {
                guard await preflightFallback(id, now: now) else { file = store.file; return }
            }
            let fromID = store.file.activeByProvider[provider]
            if provider == .codex { await quiesceCodexUsageTask() }
            // primary 자동 복귀(.primaryRecovered)는 위 preflight를 거치지 않는다. 팝오버 게이지가 그
            // 계정을 refresh하는 중이면 회전 직전 스냅샷이 라이브에 설치된다 — 끝날 때까지 기다린다(리뷰 P2).
            if provider == .claude { await fallbackChecker.waitForInFlightRefresh(of: id) }
            do {
                try switcher.switchTo(id)
                engines[provider]?.noteSwitched(now: now,
                                                forModelLimit: reason == .modelExhausted,
                                                leftAccount: fromID)
                // 자동 전환의 결과인지 기록 — onTick의 primary 복귀는 이 플래그가
                // true일 때만 일어난다 (수동 전환 자동 회귀 방지). 임계값 선제 전환도
                // 자동 전환이므로 소진 전환과 동일하게 플래그를 세운다.
                try? store.setAutoSwitchedFromPrimary(autoFromPrimary, provider: provider)
                MobiusNotification.postAccountsChanged()
                let name = store.file.accounts.first { $0.id == id }?.nickname ?? "?"
                let fromName = store.file.accounts.first { $0.id == fromID }?.nickname
                // ★ [정정 2026-08-15] "새로 시작하는 세션부터 적용돼요"는 틀린 안내였다 —
                //   실행 중 claude 세션은 **턴마다 자격증명을 다시 읽어** 다음 입력부터
                //   새 계정으로 이어진다(옛 계정이 쓰이는 건 진행 중이던 한 턴뿐.
                //   claude 2.1.232/2.1.233 기준). 필요 없는 세션 재시작을 시키고 있었다.
                //   ★ Codex는 전제가 정반대다 — 실행 중 세션이 시작 시점 토큰을 계속 쓰고
                //   토큰 갱신으로 로그인을 되돌리기까지 하므로(클로버, README 참조)
                //   "이전 세션 종료"가 맞는 안내다. 한 문구로 합치지 말 것.
                //   ★ if/else가 아니라 switch인 이유(셀프리뷰 반영): 프로바이더가 늘면
                //   "claude가 아니면 codex"가 조용히 틀린 안내를 하게 된다 — 컴파일 에러로
                //   드러나야 한다. 세 알림이 같은 note를 공유하므로 복귀 알림도 함께 맞는다.
                let sessionNote: String
                switch provider {
                case .claude: sessionNote = loc("실행 중인 세션도 다음 입력부터 새 계정으로 이어져요.")
                case .codex: sessionNote = loc("실행 중인 codex 세션은 종료해야 새 계정이 적용돼요.")
                case .antigravity: sessionNote = loc("실행 중인 agy 세션은 다시 시작해야 새 계정이 적용돼요.")
                }
                switch reason {
                case .primaryRecovered:
                    notify(title: loc("✅ %@ 계정으로 복귀했어요", name),
                           body: loc("한도가 초기화돼 주 계정으로 돌아왔어요. %@", sessionNote))
                case .thresholdAdvisory:
                    // ★ 소진 표현 금지 — 아직 쓸 수 있는데 임계값에 가까워 미리 옮긴 것이다.
                    notify(title: loc("🔄 %@ 계정으로 미리 전환했어요", name),
                           body: loc("%@ 계정이 한도에 가까워져 여유 있는 %@(으)로 미리 전환했어요. %@",
                                     fromName ?? "?", name, sessionNote))
                case .activeExhausted:
                    notify(title: loc("🔄 %@ 계정으로 전환했어요", name),
                           body: loc("%@ 한도 소진 → %@. %@", fromName ?? "?", name, sessionNote))
                case .modelExhausted:
                    // ★ 계정 소진과 문구를 섞지 않는다 — 떠난 계정은 다른 모델로 멀쩡히 쓸 수 있다.
                    notify(title: loc("🔄 %@ 계정으로 전환했어요", name),
                           body: loc("%@ 계정에서 이 모델의 한도에 걸려 %@(으)로 옮겼어요. %@",
                                     fromName ?? "?", name, sessionNote))
                }
            } catch {
                lastError = loc("자동 전환 실패: %@", error.localizedDescription)
                return
            }
            // Desktop 자동 Fallback (Claude 전용): 옵션 켬 + 대상 스냅샷 존재 시에만
            if provider == .claude, store.file.desktopAutoSwitchEnabled {
                switchDesktopIfPossible(from: fromID, to: id)
            }
        }
    }

    // MARK: 사용자 액션

    func manualSwitch(to id: UUID) {
        guard let provider = store.file.accounts.first(where: { $0.id == id })?.provider else { return }
        if provider == .antigravity { manualSwitchAntigravity(to: id); return }
        let alreadyFlagged = store.file.accounts.first { $0.id == id }?.needsReauth ?? false
        // Codex는 OAuth refresh 검증 경로가 없고, 이미 재로그인 필요로 마킹된 계정은 사용자가
        // 의도적으로 고른 것이므로 — 두 경우 모두 preflight 없이 바로 전환한다.
        guard provider == .claude, !alreadyFlagged else {
            if provider == .codex {
                // 낙관적 표시 + ①a fresh-read 가드 강화(전환 대상 계정의 게이지 refresh를 스킵시킴).
                pendingSwitchID = id
                Task { @MainActor in
                    defer { pendingSwitchID = nil }
                    await quiesceCodexUsageTask()
                    performSwitch(to: id)
                }
            } else {
                // 이미 재인증 필요로 마킹된 claude — preflight 없이 전환하되, 진행 중인 refresh가 있으면
                // 끝난 뒤에 설치한다(회전 직전 스냅샷을 라이브에 넣으면 그 토큰은 곧 소비돼 죽는다).
                Task { @MainActor in
                    await fallbackChecker.waitForInFlightRefresh(of: id)
                    performSwitch(to: id)
                }
            }
            return
        }
        // 낙관적 표시: 클릭 즉시 이 계정을 활성으로 보여줘 UI가 스무스하게 전환된 것처럼 보이게 한다.
        // 실제 refresh(대상이 아직 폴백일 때 — 안전) + 자격증명 스왑은 백그라운드에서.
        pendingSwitchID = id
        Task { @MainActor in
            defer { pendingSwitchID = nil }   // 완료되면 실제 activeAccountID가 표시를 인계
            guard await preflightFallback(id, now: Date()) else { reload(); return } // 죽음 → 취소(마킹됨)
            performSwitch(to: id)
        }
    }

    private func performSwitch(to id: UUID) {
        let provider = store.file.accounts.first { $0.id == id }?.provider ?? .claude
        let fromID = store.file.activeByProvider[provider]
        do {
            try switcher.switchTo(id)
            engines[provider]?.noteSwitched()
            // 사용자가 직접 고른 계정 — 모델 전용 한도(Fable 등)로 자동으로 밀어내지 않는다.
            try? store.setUserPinned(id)
            // 사용자의 의지로 전환 — 자동 복귀 대상이 아니다
            try? store.setAutoSwitchedFromPrimary(false, provider: provider)
            MobiusNotification.postAccountsChanged()
            reload()
        } catch SwitcherError.mixedSnapshot {
            lastError = loc("이 카드에는 다른 조직의 로그인이 저장돼 있어 전환하지 않았어요. 카드의 '다시 로그인'을 눌러 주세요.")
            return
        } catch {
            lastError = loc("전환 실패: %@", error.localizedDescription)
            return
        }
        // Desktop 동시 전환 (Claude 전용 — 옵션 켜짐 + 대상 스냅샷 존재 시)
        if provider == .claude, store.file.desktopSyncEnabled {
            switchDesktopIfPossible(from: fromID, to: id)
        }
    }

    /// 진행 중인 Desktop 전환 태스크 — 자동/수동 어느 경로든 하나만 허용.
    private var desktopSwitchTask: Task<Void, Never>?

    /// CLI 전환 성공 후 Desktop 동반 전환. 실패해도 CLI 전환은 유지된다.
    private func switchDesktopIfPossible(from fromID: UUID?, to id: UUID) {
        guard let fromID, fromID != id,
              desktopCapture == nil else { return } // 가이드 캡처 중엔 Desktop을 건드리지 않음
        // 대상이 캡처됐으면 복원, 미캡처지만 Desktop이 로그인돼 있으면 로그아웃한다.
        // 둘 다 아니면(대상 미캡처 + Desktop 이미 로그아웃) 건드릴 필요 없음 — 불필요한 재실행 방지.
        guard desktopSwitcher.hasSnapshot(for: id) || desktopSwitcher.hasLiveLogin() else { return }
        // 직렬화 게이트: 이전 Desktop 전환이 진행 중이면 이번 요청은 드롭 —
        // 연속 전환(A→B, B→C)이 겹치며 스냅샷이 교차 오염되는 것을 방지 (코디네이터도 재차 차단).
        guard desktopSwitchTask == nil else {
            lastError = loc("Desktop 전환이 진행 중입니다 — 이번 전환에서는 Desktop을 건너뜁니다.")
            return
        }
        let targetUncaptured = !desktopSwitcher.hasSnapshot(for: id)
        desktopSwitchTask = Task { @MainActor in
            defer { desktopSwitchTask = nil }
            do { try await desktopCoordinator.switchDesktop(from: fromID, to: id) }
            catch { lastError = loc("Desktop 전환 실패(CLI는 전환됨): %@", error.localizedDescription); return }
            // 미캡처 계정으로 전환 = Desktop 로그아웃됨. 이제 사용자가 Desktop에 로그인하면
            // 그 세션을 자동으로 캡처해 다음부터는 전환만으로 복원되게 한다.
            if targetUncaptured { startDesktopAutoCapture(for: id) }
        }
    }

    private var desktopAutoCaptureTask: Task<Void, Never>?

    /// 미캡처 계정으로 전환해 Desktop이 로그아웃된 뒤, 사용자가 그 계정으로 로그인하면
    /// 자동으로 캡처한다. (로그아웃 확인 → 새 로그인 전이로만 발동, 5분 후 포기.)
    private func startDesktopAutoCapture(for id: UUID) {
        desktopAutoCaptureTask?.cancel()
        desktopAutoCaptureTask = Task { @MainActor in
            defer { desktopAutoCaptureTask = nil }
            var confirmedLoggedOut = false
            var loginSeenAt: Date?
            let deadline = Date().addingTimeInterval(300)
            while Date() < deadline {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                // 그 사이 계정을 바꿨거나 가이드 캡처가 시작되면 중단
                guard store.file.activeAccountID == id, desktopCapture == nil else { return }
                let loggedIn = desktopSwitcher.hasLiveLogin()
                if !confirmedLoggedOut {
                    if !loggedIn { confirmedLoggedOut = true }
                    continue // 아직 로그인 상태면 자동캡처 안 함(오캡처 방지)
                }
                guard loggedIn else { loginSeenAt = nil; continue }
                if loginSeenAt == nil { loginSeenAt = Date() }
                else if Date().timeIntervalSince(loginSeenAt!) >= 2 { // 토큰 기록 완료 대기
                    do {
                        try desktopSwitcher.capture(for: id)
                        try store.update(id) { $0.hasDesktopSnapshot = true }
                        MobiusNotification.postAccountsChanged()
                        reload()
                        let name = store.file.accounts.first { $0.id == id }?.nickname ?? "?"
                        notify(title: loc("Claude Desktop 자동 연결됨"),
                               body: loc("%@ 계정의 Desktop 세션을 저장했어요. 이제 전환하면 자동으로 이어집니다.", name))
                    } catch { lastError = loc("Desktop 자동 캡처 실패: %@", error.localizedDescription) }
                    return
                }
            }
        }
    }

    func moveFallback(provider: Provider, from source: IndexSet, to destination: Int) {
        // List.onMove는 풀 계정 배열 인덱스로 호출한다 (primary 행 0은 moveDisabled).
        // destination은 "제거 전 삽입 위치"라 from보다 뒤면 1을 빼고, primary 위(0)로
        // 떨어뜨리면 첫 fallback 자리(1)로 고정한다 — 승격은 명시적 메뉴로만.
        guard let from = source.first else { return }
        var to = destination
        if to > from { to -= 1 }
        to = max(to, 1)
        guard from != to, from >= 1 else { return }
        try? store.moveFallback(provider: provider, fromIndex: from, toIndex: to)
        MobiusNotification.postAccountsChanged()
        reload()
    }

    func setAutoSwitch(_ on: Bool, provider: Provider) {
        try? store.setAutoSwitch(on, provider: provider)
        MobiusNotification.postAccountsChanged()
        reload()
    }

    func setDesktopSync(_ on: Bool) {
        try? store.setDesktopSync(on)
        MobiusNotification.postAccountsChanged()
        reload()
    }

    func setDesktopAutoSwitch(_ on: Bool) {
        try? store.setDesktopAutoSwitch(on)
        MobiusNotification.postAccountsChanged()
        reload()
    }


    func setPrimary(_ id: UUID) {
        do { try store.setPrimary(id) } catch {
            lastError = loc("Primary 변경 실패: %@", error.localizedDescription)
            return
        }
        MobiusNotification.postAccountsChanged()
        reload()
    }

    func removeAccount(_ id: UUID) {
        // 삭제가 저장된 뒤에만 Desktop 스냅샷을 지운다 — 저장이 막혀(읽기 실패) 계정이 남았는데 스냅샷만
        // 지우면, 카드는 남고 그 계정의 Desktop 로그인은 되살릴 수 없다(리뷰 4회차 Codex P2).
        do {
            try store.remove(id)
        } catch {
            lastError = loc("삭제 실패: %@", String(describing: error))
            reload()
            return
        }
        desktopSwitcher.deleteSnapshot(for: id) // 고아 Desktop 스냅샷 정리
        MobiusNotification.postAccountsChanged()
        reload()
    }

    private var loginFlow: LoginFlowController?
    /// CLI 설치 확인 중 — 확인이 끝나기 전의 두 번째 클릭을 막는다.
    private var addAccountCheckInFlight = false

    func addAccount() {
        guard loginFlow == nil, !addAccountCheckInFlight else { return } // 진행 중이면 중복 실행 방지
        addAccountCheckInFlight = true
        Task { @MainActor in
            // 설치 확인은 로그인 셸 호출(최대 30초, 실패하면 한 번 더)이라 메인 밖에서 한다 — 느린
            // `.zprofile` 이 있는 사용자가 "계정 추가"·"다시 로그인"을 누를 때 UI 가 멈추지 않게.
            let installed = await Task.detached { ClaudeCLI.isInstalled }.value
            addAccountCheckInFlight = false
            // 계정 추가는 `claude auth login`으로 동작 — CLI가 없으면 설정에서 설치하도록 안내
            guard installed else {
                lastError = loc("Claude Code CLI가 필요합니다 — 설정에서 설치하세요.")
                notify(title: loc("Claude Code CLI 필요"),
                       body: loc("계정을 추가하려면 먼저 Claude Code CLI를 설치하세요. 설정 → 설치 현황에서 설치할 수 있어요."))
                return
            }
            guard loginFlow == nil else { return }
            startLoginFlow()
        }
    }

    private func startLoginFlow() {
        let flow = LoginFlowController(io: io, store: store, switcher: switcher)
        loginFlow = flow
        Task { @MainActor in
            do {
                switch try await flow.run() {
                case .added(let profile):
                    notify(title: loc("계정 추가 완료"),
                           body: "\(profile.nickname) <\(profile.emailAddress)>")
                case .refreshed(let profile):
                    notify(title: loc("기존 계정 자격증명 갱신됨"),
                           body: "\(profile.nickname) <\(profile.emailAddress)>")
                }
                reload()
                loginFlow = nil
                // 계정 추가는 CLI 계정만 추가한다. Desktop 연결은 사용자가 카드 메뉴에서
                // 필요할 때 직접 한다 (계정 추가 흐름에 끼워넣으면 저장 계정이 뒤섞였음).
                return
            } catch {
                lastError = error.localizedDescription
                // 팝오버가 닫혀 있어도 인지할 수 있도록 알림으로도 전달
                notify(title: loc("계정 추가 실패"), body: error.localizedDescription)
            }
            loginFlow = nil
        }
    }

    // MARK: Desktop 연결 — 가이드형 자동 캡처

    struct DesktopCaptureSession: Identifiable, Equatable {
        enum Step: Equatable {
            case launching      // Desktop 실행 중
            case waitingLogin   // 사용자 로그인 대기 (변경 감시)
            case saving         // 스냅샷 저장 중
            case done
            case failed(String)
        }
        let accountID: UUID
        let nickname: String
        var step: Step = .launching
        var id: UUID { accountID }
    }

    @Published var desktopCapture: DesktopCaptureSession?
    private var desktopCaptureTask: Task<Void, Never>?
    /// 강제 로그아웃으로 치워둔 원래 세션 — 취소 시 복원용
    private var desktopCaptureStash: URL?

    /// 카드 "Desktop 연결": 현재 Desktop을 강제 로그아웃(세션 치우기)한 뒤 다시 띄워
    /// 사용자가 **해당 계정으로 새로 로그인**하게 하고, 그 세션을 캡처한다.
    /// 강제 로그아웃 덕에 다른 계정이 잘못 저장될 여지가 원천 차단된다.
    func beginDesktopCapture(for id: UUID) {
        guard desktopCapture == nil else { return } // 진행 중이면 중복 방지
        guard let profile = store.file.accounts.first(where: { $0.id == id }) else { return }
        // 안전 가드: Desktop 캡처는 현재 활성 계정의 세션을 잡으므로, 활성 계정에서만 허용한다.
        guard id == store.file.activeAccountID else {
            lastError = loc("먼저 이 계정으로 전환한 뒤 Claude Desktop을 연결하세요.")
            return
        }
        guard desktopSwitcher.isDesktopInstalled else {
            lastError = loc("Claude Desktop이 설치되어 있지 않습니다.")
            return
        }
        desktopCapture = DesktopCaptureSession(accountID: id, nickname: profile.nickname)
        desktopCaptureTask = Task { @MainActor [weak self] in
            await self?.runDesktopCaptureWatch(for: id)
        }
    }

    /// 시트 닫기/취소 — 감시 태스크 정리 + 강제 로그아웃했던 원래 세션 복원.
    func endDesktopCapture() {
        desktopCaptureTask?.cancel()
        desktopCaptureTask = nil
        desktopCapture = nil
        guard let stash = desktopCaptureStash else { return }
        desktopCaptureStash = nil
        // 취소: 치워둔 원래 Desktop 로그인을 되돌린다 (종료 → 복원 → 재실행)
        Task { @MainActor in
            await desktopCoordinator.terminateAndWait()
            try? desktopSwitcher.restoreStashedIdentity(from: stash)
            if await !desktopCoordinator.launch() {
                lastError = loc("Claude Desktop 재실행 실패 — 업데이트 적용 중일 수 있어요. 잠시 후 수동으로 실행해주세요.")
            }
        }
    }

    private func runDesktopCaptureWatch(for id: UUID) async {
        // 1. Desktop 종료 → 현재 세션 치우기(강제 로그아웃) → 재실행(로그인 화면)
        await desktopCoordinator.terminateAndWait()
        guard !Task.isCancelled, desktopCapture?.accountID == id else { return }
        do {
            desktopCaptureStash = try desktopSwitcher.stashLiveIdentity()
        } catch {
            desktopCapture?.step = .failed(loc("Desktop 로그아웃 실패: %@", error.localizedDescription))
            return
        }
        if await !desktopCoordinator.launch() {
            desktopCapture?.step = .failed(
                loc("Claude Desktop 재실행 실패 — 업데이트 적용 중일 수 있어요. 잠시 후 다시 시도해주세요."))
            return
        }
        guard !Task.isCancelled, desktopCapture?.accountID == id else { return }
        desktopCapture?.step = .waitingLogin

        // 자동 감지 — **로그아웃 확인 → 새 로그인** 전이일 때만 저장한다.
        //  ① 먼저 실제로 로그아웃됐는지 확인(hasLiveLogin==false). 재실행 직후에도 계속 로그인
        //     상태면 강제 로그아웃이 실패한 것 → 이전 계정을 잘못 캡처하지 않도록 에러 처리.
        //  ② 로그아웃 확인 후, 로그인 토큰이 새로 생기면(사용자가 로그인) 1.5초 안정화 뒤 저장.
        var confirmedLoggedOut = false
        let stillLoggedInSince = Date()
        var loginSeenAt: Date?
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            do { try await Task.sleep(for: .seconds(1)) } catch { return } // 취소됨
            guard desktopCapture?.accountID == id else { return }
            let loggedIn = desktopSwitcher.hasLiveLogin()

            if !confirmedLoggedOut {
                if loggedIn {
                    // 재실행했는데도 로그아웃이 안 됨 — 6초까지 기다려보고 계속이면 실패 판정.
                    if Date().timeIntervalSince(stillLoggedInSince) >= 6 {
                        desktopCapture?.step = .failed(
                            loc("Claude Desktop 로그아웃에 실패했어요. 잠시 후 다시 시도하거나, Desktop을 완전히 종료한 뒤 다시 연결해주세요."))
                        return
                    }
                } else {
                    confirmedLoggedOut = true // 로그아웃 확인됨 — 이제 새 로그인을 기다린다
                }
                continue
            }

            // 로그아웃 확인 후 단계: 새 로그인 감지
            guard loggedIn else { loginSeenAt = nil; continue }
            if loginSeenAt == nil { loginSeenAt = Date() }
            else if Date().timeIntervalSince(loginSeenAt!) >= 1.5 { // 토큰 기록 완료 대기
                desktopCaptureTask = nil
                finishDesktopCapture(for: id)
                return
            }
        }
        desktopCapture?.step = .failed(loc("5분 안에 로그인이 감지되지 않았습니다. 다시 시도해주세요."))
    }

    private func finishDesktopCapture(for id: UUID) {
        // 로그인 전(신원 파일 없음)에 저장을 누른 경우 빈 세션을 캡처하지 않도록 막는다.
        guard desktopSwitcher.identityLastModified() != nil else {
            desktopCapture?.step = .failed(
                loc("아직 로그인이 감지되지 않았어요. Claude Desktop에서 로그인을 마친 뒤 다시 저장을 눌러주세요."))
            return
        }
        desktopCapture?.step = .saving
        do {
            try desktopSwitcher.capture(for: id)
            try store.update(id) { $0.hasDesktopSnapshot = true }
            if let stash = desktopCaptureStash { desktopSwitcher.discardStash(stash) }
            desktopCaptureStash = nil
            MobiusNotification.postAccountsChanged()
            reload()
            desktopCapture?.step = .done
            let name = store.file.accounts.first { $0.id == id }?.nickname ?? "?"
            notify(title: loc("Desktop 스냅샷 저장"),
                   body: loc("%@ 전환 시 Claude Desktop도 함께 전환됩니다.", name))
        } catch {
            desktopCapture?.step = .failed(loc("저장 실패: %@", error.localizedDescription))
        }
    }

    func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
