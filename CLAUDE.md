# Mobius (뫼비우스) — Claude·Codex 계정 매니저

Claude Code CLI + Claude Desktop + OpenAI Codex CLI + Antigravity CLI(`agy`) 계정을 전환/자동 전환 하는
macOS 메뉴바 앱 + `mobius` CLI. Swift Package (SwiftUI, macOS 14+).
프로바이더(claude/codex/antigravity)별 독립 풀 — 각 풀에서 primary 소진 → fallback 자동 전환 →
primary 회복 시 자동 복귀(Antigravity 는 규칙이 다르다 — 아래 'Antigravity'). 사용자 노출 용어는
'자동 전환'(구 '자동 fallback').

> **이 파일은 항상 최신 상태로 유지한다.** 구조·핵심 사실·실패 기록이 바뀌면 같은 커밋에서 갱신할 것.

## 빌드 / 실행

```bash
swift test                    # 유닛 테스트 (MobiusCore)
swift build                   # 컴파일 확인
Scripts/make-app.sh           # dist/Mobius.app 번들 조립 + 서명
Scripts/make-dmg.sh           # dist/Mobius-<ver>.dmg 배포 이미지 (드래그 설치)
open dist/Mobius.app          # 실행 (메뉴바 ∞ 아이콘)
Scripts/setup-signing.sh      # (1회) 고정 서명 인증서 생성 — 아래 '서명' 참조
```

## 구조

```
Sources/MobiusCore/       앱·CLI 공유 코어 (전부 의존성 주입 → 테스트 가능)
  MobiusEnvironment.swift  모든 경로 컨테이너 (MOBIUS_HOME/CODEX_HOME 오버라이드)
  Models.swift             Provider / AccountProfile / AccountsFile(프로바이더별 풀) / RateLimitInfo
                           AccountKey(이메일+조직 열쇠 — 계정 대조는 firstIndex(provider:matching:) 한 곳)
  ProviderConfigIO.swift   프로바이더 어댑터 프로토콜 (secret data = 프로바이더 정의 바이트)
  KeychainClient.swift     SystemKeychain + InMemoryKeychain(테스트)
  ClaudeConfigIO.swift     Claude 자격증명 읽기/쓰기 (★ 아래 '진실의 원천' 필독)
  AccountStore.swift       프로필 영속(accounts.json) + 비밀 스냅샷(0600 파일, opaque Data)
  CodexConfigIO.swift      Codex 자격증명 읽기/쓰기 (auth.json 통째 스왑, JWT 신원)
  Switcher.swift           전환/되저장/롤백/reconcile/adopt — 등록된 어댑터 풀 전체에 적용
                           backfillOrganizationUUIDs: 구버전 프로필 조직 채우기(저장 스냅샷 기준)
  RateLimitParser.swift    Claude 세션 로그 rate-limit 이벤트 파서 (실측 기반)
  CodexRateLimitParser.swift Codex rate_limits 상태 파서 (매 턴 in-band, 게이지+소진 판정)
  CodexStatusRouter.swift  Codex 상태의 계정 귀속 — 전환 전 세션 파일 격리 (오염 방지 ★아래)
  SessionLogWatcher.swift  세션 로그 tail — (루트, 파서, 정책) 주입 제네릭 (네트워크 0)
  AutoSwitchEngine.swift   순수 상태머신, 풀당 1인스턴스 (쿨다운/마진/autoSwitchedFromPrimary,
                           on/off는 풀별 autoSwitchByProvider — 기록 없는 풀은 켬; 모델스코프 pin;
                           modelBlocked = 호출자가 usage 캐시로 계산한 "모델 창 소진" 계정 집합)
  UsageFetcher.swift       Claude usage 엔드포인트 조회 (게이지용, 팝오버 열 때만; Codex는 로그로 대체)
                           모델 스코프 주간 한도(weekly_scoped)도 파싱 → ScopedUsageLimit
  UsageRateLimitBackoff.swift usage 엔드포인트 429의 계정별 대기 시각 (모든 조회 경로가 먼저 본다)
  UsageSummary.swift       CLI `list --usage` 표시 문자열 (5시간, 주간 사용률, 리셋 시각) +
                           조회 자격증명 선택 UsageQuerySource (앱·CLI 공용: 라이브는 .storable만,
                           섞인 저장본은 건너뜀) + CLI 조회 계획 UsageQueryPlan (만료 저장 토큰도 건너뜀)
  PendingHitTrigger.swift  판정 못 한 창 소진 트리거와 그 갱신 규칙 (hit 신뢰 판정은 도착 순간 한 번)
  SyncEngine.swift         멀티 Mac 동기화 (클라우드 폴더 미러, ★ 아래 '동기화 원칙')
  UpdateChecker.swift      GitHub 릴리스 업데이트 확인 (하루 1회)
  JSONValue.swift          accounts.json 의 모르는 provider 항목·맵 키를 원본 그대로 보존(다운그레이드 호환)
  CLIKeychain.swift        security CLI 전용 키체인 클라이언트(5초 제한, 네이티브 폴백 없음) — agy 전용
  AntigravityCredential.swift  agy 키체인 값 형태 검증·이메일·지문, RFC3339 해석
  AntigravityConfigIO.swift    agy 어댑터 — mdat 변화 감지, "모름" 상태, 되돌리지 않는 쓰기
  AntigravityUsage.swift       fetchAvailableModels 조회·버킷 게이지, 설치 바이너리 읽기, 메모리 전용 토큰 갱신
  AntigravityExhaustion.swift  자동 전환 판정(같은 세대 전이·집합 M)·후보 확인·기대 상태·메모리
Sources/mobius/           CLI (list/switch/status/capture/auto)
Sources/MobiusApp/        SwiftUI 메뉴바 앱 + AppState(+Antigravity) + Views/ + LoginFlow + DesktopCoordinator
```

## 핵심 사실 (실측으로 확인 — 추측 금지)

### ★ 진실의 원천: 자격증명 토큰은 Keychain, 이메일은 ~/.claude.json
- **토큰**: Keychain `Claude Code-credentials` 가 진실. 이 환경의 Claude Code는
  최신 토큰을 Keychain에만 쓰고 `~/.claude/.credentials.json` **파일은 갱신하지 않는다(낡음)**.
  → `readLiveSnapshot()`은 **반드시 Keychain 우선**. 파일은 Keychain이 빈 경우의 폴백일 뿐.
- **이메일/계정 메타**: `~/.claude.json` 의 `oauthAccount.emailAddress`. 자격증명 blob에는 계정
  식별자가 **없다** (accessToken/refreshToken/expiresAt/subscriptionType 뿐).
- **계정의 정체 = (emailAddress, organizationUuid)** — `oauthAccount.organizationUuid`. 한 이메일이
  여러 조직(개인 Max + 회사 Team + 회사 Enterprise)에 **동시에** 속한다(실측 2026-09-11: 계정 메뉴에
  워크스페이스 3개, UUID 각각 다름). 이메일만으로 대조하면 두 번째 조직 로그인이 첫 프로필을
  덮어쓴다(실패 기록 23). `organizationName`은 표시용일 뿐이고 개인 구독은
  `"<이메일>'s Organization"`으로 자동 생성된다(`organizationType`: `claude_max` / `claude_team` /
  `claude_enterprise`). 코드는 `AccountKey`, 대조는 `AccountsFile.firstIndex(provider:matching:)`.
- **★ 토큰과 신원은 쓰는 경로가 다르다 (claude 2.1.281 바이너리 실측, 2026-09-24)** — 그래서 둘이
  서로 다른 조직을 가리키는 순간이 생긴다(실패 기록 24).
  - refresh는 토큰만 Keychain에 쓴다. 응답에 `organization.uuid`가 오지만 oauthAccount의
    `organizationUuid`·`emailAddress`는 고치지 않고, 프로필을 다시 받은 경우에도 displayName·billingType·
    `seatTier`·`profileFetchedAt` 같은 일부 필드만 **그 토큰의 프로필에서** 덮어쓴다(`organizationUuid`·
    `organizationType`·`organizationName`은 병합 대상이 아니다). blob의 `subscriptionType`은 "프로필을 다시 받은 값,
    없으면 지금 저장된 토큰의 값"이다. 로그인 때 조직 종류(`claude_team`→`team` 등)에서 만들고, 조직
    종류를 모르면 null이다(2026-09-24 실측 환경: Team `"team"`, 개인 Max `"max"`).
  - refresh 결과 저장은 **CAS**다. Keychain의 refresh 토큰이 요청에 쓴 토큰과 같거나 **빈 문자열일 때만**
    쓰고, 다르면 쓰지 않는다(`adopted_sibling`). 그래서 Mobius가 전환해 둔 Keychain을 다른 세션의 refresh가
    덮는 일은 Keychain 토큰이 빈 문자열일 때만 일어난다.
  - refresh가 invalid_grant를 받으면, Keychain의 refresh 토큰이 그 죽은 토큰과 같을 때
    `refreshToken:""`·`accessToken:""`·`expiresAt:0`으로 지운다(`scopes`·`subscriptionType`은 남음).
  - 세션 시작과 로그인 끝의 bootstrap은 **그 프로세스가 쥔 토큰**의 조직으로 oauthAccount의
    `organizationUuid`·`organizationName`·`organizationType`·`seatTier`를 다시 쓴다. 가드는
    `accountUuid` 비교뿐인데, 같은 이메일의 조직들은 `accountUuid`가 같아서 가드를 그대로 통과한다.
  - 로그인(`claude auth login`, `/login`)은 ① Keychain에서 `claudeAiOauth` 항목만 지우고
    (`mcpOAuth`는 남김) oauthAccount도 지운다 ② 프로필을 받아 oauthAccount를 쓴다(organizationUuid·
    seatTier 포함, organizationType은 아직 없음) ③ 토큰을 쓴다 ④ bootstrap이 organizationType을
    채운다. 로그인은 이전 refresh 토큰을 폐기(revoke)하지 않는다. 폐기는 `/logout`에서만 한다.
  - 각 claude 프로세스는 Keychain 읽기를 **30초** 캐시한다. 전환 직후 옛 토큰을 캐시한 세션이
    bootstrap하면 oauthAccount만 옛 조직으로 돌아간다.
  - 그러므로 oauthAccount가 좌석형 조직인지는 **`organizationType`을 먼저** 보고, 없을 때만 `seatTier`를 본다.
    `organizationType`은 bootstrap이 `organizationUuid`와 함께 쓰고 로그인 직후(④ 전)에는 아예 없으므로, 있으면
    `organizationUuid`와 짝이 맞다. `seatTier`는 로그인·bootstrap이 `organizationUuid`와 함께 쓰지만 refresh가 그
    토큰의 값으로 따로 덮어쓸 수 있다 — 신원이 개인 Max로 되돌려진 라이브에서 Team 토큰이 refresh되면 seatTier만
    `"team_tier_1"`이 된다(리뷰 3회차 P1). refresh의 이 병합은 Keychain CAS 저장보다 먼저 일어나고 CAS가 저장을
    포기해도 남는다. organizationType이 없는 로그인 직후에는 seatTier가 대개 로그인이 쓴 값이다(좌석형이면
    문자열, 개인 구독이면 null — 개인 구독 쪽은 2026-09-24 실측 한 번이 근거). 다만 그 구간에 refresh와 전환이
    겹치면 다른 토큰의 값일 수 있고, 그때는 대개 거짓 거부로 끝나 다음 bootstrap이 풀어 준다.
- **Keychain blob에는 MCP 서버 OAuth 토큰(`mcpOAuth`)도 들어 있다.** 전환은 blob을 통째로 바꾸므로
  MCP 토큰도 그 프로필이 저장한 시점의 값으로 돌아간다. MCP 토큰은 Claude 계정과 무관한데, 그 사이
  회전했다면 되돌아간 쪽은 죽은 토큰이다(2026-09-24 기준 미해결, 관찰된 피해 없음).
- **전환 = 3곳 스왑**: Keychain + .credentials.json + ~/.claude.json 의 oauthAccount.

### 사용량 엔드포인트
- `GET https://api.anthropic.com/api/oauth/usage`, 헤더 `Authorization: Bearer <token>` +
  `anthropic-beta: oauth-2025-04-20`. 응답: `five_hour.{utilization, resets_at}`,
  `seven_day.{...}` (utilization=백분율, resets_at=ISO8601 마이크로초).
- 게이지는 **팝오버 열 때만** 조회(캐시 4분). 상시 폴링 없음 → 계정 리스크 최소화.
  CLI는 `mobius list --usage`일 때만 계정당 1회 조회한다(기본 `list`는 네트워크 0). 앱 대기
  표를 못 봐 429면 대기 시간만 적고 refresh도 안 한다.
  라이브는 `.storable`일 때만 쓰고, 저장 스냅샷은 **활성 계정이라도** 섞였거나(실패 기록 24) access
  토큰이 만료됐으면 보내지 않는다(`UsageQueryPlan`).
  ★ **예외(옵트인, 2026-07-21)**: '한도 차기 전 미리 전환'(advisorySwitchEnabled) 토글과
  **'자동 전환'(Claude)이 둘 다 켜져 있으면**(2026-07-24부터 하위 옵션 종속 —
  advisoryEffectivelyEnabled) **활성 Claude 계정의 5시간 usage를 약 5분마다** 폴링한다
  (임계값 선제 알림용, 아래 QA 참조).
  **기본 꺼짐 — 끄면 폴링 0**(설정 게이트가 첫 검사라 요청 바이트 동일). 폴백 계정은 상시 폴링
  안 함(전환 후보 검증 때만, 그것도 저장 토큰 만료+쿨다운 경과 시에만 네트워크 refresh).
- ★ **이 엔드포인트는 429 `rate_limit_error`를 준다**(실측 2026-09-24). 같은 계정을 부르는 모든
  클라이언트가 한 제한을 나눠 쓴다 — Mobius, 상태줄 도구(예: ccstatusline, 3분 캐시), claude 자신
  (`/usage`, 한도 도달 시 `?at_wall=1` 조회 — claude 2.1.281 바이너리 실측). `Retry-After`는 초 단위로
  오고 3600초까지 관찰됐다(ccstatusline이 받은 값이다. 같은 날 Mobius가 보낸 요청은 126초를 받았다).
  제한 중에도 claude 터미널의 한도 표시는 실시간이다 — claude는 매 API 응답의
  `anthropic-ratelimit-unified-*` 헤더로 값을 얻기 때문이다. 그래서 "Mobius 값이 터미널보다
  한 시간 늦다"로 보인다. → 모든 조회가 `AppState.fetchUsage` 한 곳을 거치고, 429면
  `UsageRateLimitBackoff`에 계정별 대기 시각(`Retry-After`, 없으면 5분, 30초~1시간으로 제한)을 남긴다.
  팝오버·5분 폴링·한도 검증·후보 확인이 그 시각 전까지 그 계정을 부르지 않으며, 카드는 게이지
  아래에 "조회 제한 중, N분 후 다시 조회"를 적는다(실패 기록 25). 조회 결과는 종류별 값
  (`UsageFetchOutcome`: 성공·429·401/403·그 밖의 실패)으로 돌려받는다.

### ★ OAuth 토큰 refresh (폴백 로그인 생사 판정 — claude 2.1.207 바이너리 실측)
- `POST https://platform.claude.com/v1/oauth/token`, `Content-Type: application/json`,
  body `{grant_type:"refresh_token", refresh_token, client_id:"9d1c250a-e61b-44d9-88ed-5944d1962f5e",
  scope:"<blob.scopes 공백조인>"}`. 200 → `{access_token, refresh_token(회전), expires_in,
  refresh_token_expires_in?, scope?}`.
- **★ User-Agent 필수**: URLSession 기본 UA면 서버가 **400 `invalid_request_error`
  "Invalid request format"** 로 거부하고, UA가 아예 없으면 **Cloudflare 403 code 1010**.
  claude와 동일 UA(`claude-cli/<ver> (external, cli)`)를 **세션 `httpAdditionalHeaders`로** 실어야
  통과한다(요청 setValue만으론 CFNetwork가 무시). UA 값 자체는 무관 — 있기만 하면 형식 통과.
- **판정 신호는 refresh 결과뿐**(모호한 usage 401 아님): 성공=살아있음(+토큰 회전 저장),
  `invalid_grant`=폐기(재로그인), 그 외 4xx/5xx/네트워크=transient(마킹 안 함, 오탐 방지).
- **빈 refresh 토큰**(`refreshToken:""`, 실측 fore.st 손상 스냅샷)은 nil로 취급 → 재로그인 유도.
  빈 토큰을 그대로 보내면 서버가 `invalid_request_error`(← invalid_grant 아님, 만료가 아니라 형식).
- **활성 계정은 절대 refresh 안 함**(claude가 라이브 관리 → 동시 로테이션=세션 파괴).
  refresh는 **폴백 전용** + 회전 토큰 **원자 저장**(실패 시 needsReauth로 복구 유도).
- **같은 계정 동시 refresh 금지 — checker가 합류(coalesce)로 직렬화**: 두 경로(예: 만료 임박
  스윕 vs 수동 전환 preflight)가 같은 폴백을 동시에 refresh하면 회전 때문에 늦은 쪽이 이미
  소비된 토큰으로 invalid_grant를 받아 **살아있는 계정을 needsReauth로 오마킹**한다. 진행 중
  refresh가 있으면 새로 쏘지 않고 그 결과에 합류하며, refresh 본체는 게이트 통과 후 스냅샷을
  **다시 읽는다**(직전 회전 반영 — FallbackAuthChecker.inFlight). refresh 지점을 늘리는
  변경(예: PR #2 팝오버 게이지 갱신)의 전제 조건.
- **트리거**: (1) 팝오버의 **폴백 로컬 검증**(validateFallbacksLocally) = **네트워크 0 로컬
  검사만**(빈/시간만료 refresh 토큰 즉시 플래그) — 팝오버 자체가 네트워크 0이란 뜻은 아니다((5) 예외),
  (2) **자동 폴백 전환 직전** = 실제 refresh(onTick(A)가 매 틱 재시도 → 죽은 폴백 스킵→다음 자동),
  (3) **수동 전환(계정 클릭)** = 대상 계정 refresh 1회(살았는지+신선한 토큰), (4) **만료 임박
  자동 갱신** = 폴백의 refreshTokenExpiresAt가 3일 이내면 1시간 스윕·계정당 6시간 간격으로 미리
  refresh(안 쓰던 폴백이 몇 주 뒤 조용히 죽는 것 방지), (5) **비활성 계정 usage 조회 직전** =
  저장 access 토큰이 이미 만료됐으면 refresh 후 조회(refreshUsageIfStale). 안 그러면 만료 토큰으로
  조회→429/401→조용히 스킵으로 **게이지가 마지막 스냅샷에 얼어붙어** 리셋이 안 되는 것처럼 보인다
  (실측: 비활성 계정 access 만료 후 게이지 프리즈). access TTL≈1h라 갱신 후 만료 조건이 풀려
  재-refresh는 자연히 멈춘다(스톰 없음). **★ transient(네트워크/5xx) 실패 시엔 usage 캐시가 안
  갱신돼 계속 stale로 남아 팝오버마다 회전 시도가 반복되므로, 계정당 재시도 쿨다운
  (`usageRefreshRetryCooldown` 10분)으로 백오프한다 — 성공 시 즉시 해제(만료조건 자연 소멸).**
  refresh는 access·refresh 토큰과 두 만료를 모두 갱신. → 매 팝오버 호출 없음 = 블락 위험 최소화.
### Codex (OpenAI codex CLI) — 실측 2026-07-12, codex-cli 0.144.1
- **자격증명은 `~/.codex/auth.json` 단일 파일(0600)이 유일** — Keychain 무관(승인창 이슈 없음).
  `auth_mode`/`tokens{id_token,access_token,refresh_token,account_id}`/`last_refresh`/`OPENAI_API_KEY`.
  `.codex-global-state.json`은 데스크톱 앱(Electron) UI 상태로 자격증명과 무관.
- **신원은 tokens.id_token(JWT) payload에서 로컬 추출**: `email`,
  `https://api.openai.com/auth`.chatgpt_plan_type. 서명 검증 불필요(표시용).
- ★ **auth.json은 바쁜 파일** — 실행 중인 codex 세션들이 토큰 리프레시로 수시로 다시 쓴다
  (활성 세션 7개 상태에서 갱신 실측). mtime 신호 금지 — 값 이중 읽기로 안정성 판정.
- **사용량이 세션 로그에 매 턴 in-band 포함**: `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`의
  `event_msg`/`token_count` 이벤트마다 `rate_limits{limit_id, limit_name, primary{used_percent,
  window_minutes, resets_at(epoch초)}, secondary{...}, credits, plan_type,
  rate_limit_reached_type(평시 null)}`.
  → 게이지도 네트워크 0으로 로그에서 얻는다 (Claude와 달리 usage 엔드포인트 불필요).
- ★ **창 종류는 슬롯(primary/secondary)이 아니라 `window_minutes`로 판정하라** — 슬롯 위치는
  고정이 아니다. 실측 2026-07-12: primary=5시간(300분)·secondary=주간(10080분)이었으나,
  **실측 2026-07-13: OpenAI가 5시간 한도를 임시 제거 → primary=주간(10080분)·secondary=null**.
  슬롯으로 매핑하면 주간이 "5시간" 게이지로 오표시된다(사용자 보고, 수정됨:
  CodexRateLimitStatus.shortWindow<1440분 / weeklyWindow≥1440분).
- ★ **모델 전용 한도는 `limit_name`으로 구분** — `limit_id:"codex_bengalfox",
  limit_name:"GPT-5.3-Codex-Spark"` 같은 이벤트는 특정 모델 한도라 계정 게이지·소진에서
  제외한다(계정 한도는 `limit_name==null`). Claude의 weekly_scoped(Fable)와 동일 취급 —
  안 걸러내면 계정 창과 섞여 게이지 깜빡임·오소진. (모델별 게이지 노출은 후속 후보.)
- **소진 판정은 이중화**: `rate_limit_reached_type != null`(값 형태 미실측 — 실소진 미관찰)
  **또는** `used_percent >= 100`. 리셋은 소진 창들 중 가장 늦은 resets_at.
- ★ **로그에 계정 식별자가 없다**(session_meta에도 없음, 생성 시 1회만 기록 — 실측).
  실행 중 codex 프로세스는 시작 시점 토큰을 계속 쓰므로, 전환 후에도 구 세션이 이전
  계정의 사용량(100% 포함)을 매 턴 남긴다 → 스캔 시점 활성 계정에 단순 귀속하면
  새 계정이 오염돼 연쇄 전환(B→C→D)이 난다. → `CodexStatusRouter`: 활성 변경 시점까지
  관찰된 파일은 격리(그 파일의 이후 상태 무시), 전환 후 새 파일만 현재 활성에 귀속.
  한계(보수적 선택): 전환 전 세션을 resume하면 그 파일 신호는 계속 무시되고(새 세션이
  시작되면 자연 복구), 앱 재시작 시 격리 상태는 초기화된다.
- 활성 codex 계정이 이미 한도 기록 중이면 추가 소진 상태는 처리하지 않는다 —
  매 턴 상태가 오므로 이 가드가 없으면 15초마다 알림·엔진 호출이 반복된다(알림 폭풍).
- ★ **`codex resume`는 며칠 지난 원본 rollout 파일에 이어 쓴다**(실측: 7/8 파일이 7/12 갱신).
  세션 로그가 수만 개(실측 49K, 19GB)라 Claude식 전체 프라이밍 불가 →
  SessionLogWatcher **tailOnly 정책**: 오래된 미추적 파일 무시, 처음 본 파일은 끝까지 스킵 후
  append만 파싱. **오프셋은 유지한다**(유휴 후 첫 append가 재프라이밍에 삼켜지지 않도록 —
  `testTrackedFileKeepsOffsetAcrossStaleness`가 보증; 아래 direct-stat 안전망도 이 유지에
  의존). 삭제된 파일만 추적 해제.
- ★ **날짜 파티션 프루닝 — 매 틱 전수 walk 금지**: 루트가 `YYYY/MM/DD`인데 전체(49K/19GB)를
  `FileManager.enumerator`로 훑으면 `getattrlistbulk`가 매 3초 틱마다 CPU를 태운다(실측: 유휴
  앱 CPU **19~21%**, `sample` 스택 최다 getattrlistbulk). 로그 스캔은 15초 게이트 밖이라 실제로
  매 3초 돈다 — 디렉토리가 커지며 "0.1s면 허용"이 낡았다(0.25s+, cold면 더). →
  `SessionLogWatcher.recentDirs` 주입으로 **최근 N일(Codex=7, +내일까지) 날짜 폴더만 열거**(신규
  발견) + **추적 중인 파일은 폴더 나이 무관하게 직접 확인**(옛 폴더 resume append 유지).
  **첫 스캔(프라이밍)은 프루닝 없이 전수 열거**해 창 밖 옛 폴더의 최근 파일까지 시딩한다 —
  offsets가 메모리 전용이라 재시작/오프라인 후 옛 세션 resume이 끊기지 않게(리뷰 반영, 1회
  비용). 실측: 열거 49,296→7,494개(6.6배↓), 최근 수정분 누락 0, 유휴 CPU 19%→**0.1%**,
  getattrlistbulk 3702→108. 잔여(축소된 트레이드오프): **프라이밍 이후 실행 중 처음 resume되는**
  N일+ 옛 폴더 세션만 못 봄(재시작 시 재시딩) — 계정 한도는 계정 전역이라 활성/최근 세션
  이벤트로 교차 반영된다. Claude 워처는 프로젝트별 구조라 프루닝 미적용(전체 열거 유지, 부하 작음).
- `codex login status`는 읽기 전용(해시·mtime 불변 실측), 로그인 시 exit 0 — E2E 검증 프리미티브.
- `codex login`(브라우저 OAuth)·`codex logout` 존재. `CODEX_HOME`으로 루트 오버라이드 가능.
- ★ **구 계정 세션의 리프레시가 로그인을 되돌린다(클로버)** — B 계정으로 로그인/전환해도,
  A 토큰을 메모리에 든 실행 중 세션이 토큰을 리프레시하면 auth.json을 A로 다시 쓴다
  (실측: 22:11 회사 계정 로그인 → 22:14 유휴 n 세션 리프레시가 auth.json을 n으로 되돌림).
  Mobius는 이를 외부 변경으로 보고 활성을 따라가며(라이브가 진실) 알림을 띄운다.
  전환을 안착시키려면 이전 계정의 실행 중 codex 세션을 종료해야 한다.
- ★ **스냅샷 토큰은 회전(rotation)으로 빠르게 실효될 수 있다** — 로그인 수 분 내 회전이
  일어난 뒤 클로버로 회전본이 유실되면, 스냅샷의 구 refresh token 사용 시 "refresh token
  was revoked"로 그 계정 재로그인이 필요해진다(실측). Codex 재인증 자동 감지는 미구현.
- ★ **인증 실패(401/revoked)는 rollout 로그에 안 남는다** — 웹소켓 연결 단계에서 실패해
  세션 파일 자체가 생성되지 않음(실측). 세션 로그 기반 재인증 감지는 이 에러 클래스에
  불가능 — 후속 설계는 다른 신호(전환 직후 프로브, exit code 등)가 필요.
- ★ **비활성 codex 계정 게이지는 네트워크 GET으로 얻는다(B1, CodexUsageFetcher/Prober)**:
  `GET https://chatgpt.com/backend-api/wham/usage` (헤더 `Authorization: Bearer
  <tokens.access_token>`, `ChatGPT-Account-Id: <tokens.account_id>`, 세션 UA
  `codex_cli_rs/...`를 httpAdditionalHeaders로). 응답 `rate_limit.primary_window/
  secondary_window`(used_percent/limit_window_seconds/reset_at)를 CodexRateLimitStatus로
  매핑, `additional_rate_limits[]`(limit_name 있음)은 모델 전용이라 제외. 게이지 전용 —
  refresh/마킹/엔진 호출 없음, 저장 스냅샷 읽기 전용. 활성 계정은 세션 로그 경로 유지
  (processCodexBatches 불변). Claude가 usage 엔드포인트로 비활성 계정을 보여주는 것과 대칭.
- ★ **비활성 codex 토큰 자동 갱신(게이지 전용, CodexTokenRefresher)**: `POST
  https://auth.openai.com/oauth/token`, JSON `{client_id:"app_EMoamEEZ73f0CkXaXp7hrann",
  grant_type:"refresh_token", refresh_token, scope:"openid profile email offline_access"}`,
  UA를 httpAdditionalHeaders로. client_id(=aud)·issuer(`https://auth.openai.com`, =iss)는
  codex id_token JWT 클레임에서 추출(진실의 원천). 200→토큰 **회전**(refresh_token 회전 —
  원자 저장 필수, 못 하면 brick), 401/400 `error.code=refresh_token_invalidated|
  invalid_grant`→죽음(재로그인 필요, refresh로 복구 불가). **활성 계정은 절대 refresh
  안 함**(실행 세션 클로버). 죽은 토큰은 게이지-only 방화벽(AutoSwitchEngine·persisted
  needsReauth 미접촉, 긴 쿨다운(codexRefreshDeadUntil 백오프)만). 전환↔refresh는
  `AccountStore.withCredentialLock`(UUID-keyed)이 **저장 상호배제**만 담당한다 — 전환↔회전
  HTTP 창은 락이 아니라 **AppState 게이트**(비활성 게이지 refresh 시 활성 계정 fresh-read
  제외 + 전환 진입 시 codexUsageTask 정지·완료대기)로 닫는다.

### Antigravity CLI(`agy`) — 실측 agy 1.5.12 (2026-11-19), 설계 `docs/design/antigravity-provider.md`
- **자격증명은 로그인 키체인 generic password 하나**(서비스 `gemini`, 계정 `antigravity`, zalando/go-keyring 이
  `/usr/bin/security` 로 읽고 쓴다). 값 = `go-keyring-base64:` + base64(JSON `{token{access_token,token_type,
  refresh_token,expiry(RFC3339, 소수부 6자리 실측),expires_in},auth_method:"consumer",id_token_email}`).
  **신원은 값 안에만 있다** — 이메일 평문 파일 없음. secret data = 키체인 값 바이트 그대로.
- ★ **agy 1.5.30+ 는 통합 로그인 항목을 쓴다**: 서비스는 같고 계정이 `antigravity-unified`, 값에 `"unified": true` 가 붙는다.
  - **실측**(agy 1.6.4, 2026-12-28, 계정 1개): 통합 항목과 표시 파일 `~/.gemini/antigravity-unified-session`(0바이트)이 있고 옛
    항목은 없다. 최상위 키는 `token`·`auth_method`·`unified`·`id_token_email`, 토큰 만료는 항목 mdat 의 약 1시간 뒤다.
    `writer_id`·`user_tier`·`tier_display_name`·`id_token_hd` 는 바이너리의 omitempty 필드로만 봤다(값에 든 것은 못 봤다).
  - **보고만 있고 확인하지 않은 것**(yetone/magpie#10326, errhythm/ccswap#106): 1.5.30 부터 바뀌었다, 표시 파일이 있으면 통합
    항목만·없으면 옛 항목만 읽는다, 통합 refresh 토큰은 옛 client 로 갱신되지 않는다(`unauthorized_client`).
  - 구현: 항목은 `AntigravitySlot.current` 가 표시 파일로 고른다("없음"은 ENOENT·ENOTDIR 뿐, 그 밖의 오류는 throw). 다른 쪽이
    남아 있어도 낡은 값일 수 있어 대신 읽지 않는다. 표시 파일은 언제든 바뀔 수 있으므로 **매번 다시 고르고, 메모리 상태는
    항목에 묶는다**: 신원 캐시, 읽기 실패 대기, "모름"(실패한 쓰기는 쓴 항목을 읽어 확인한다).
  - **로그인 종류와 항목이 다르면 쓰지 않는다**(`loginKindMismatch`, 자동 전환은 그 후보를 건너뛴다): 업데이트 전에 저장한 옛
    프로필 등은 agy 에서 다시 로그인해야 한다. 표시 파일은 만들거나 지우지 않는다.
  - **통합 토큰은 Mobius 가 갱신하지 않는다**(`awaitsAgyRefresh`). 만료되면 요청 없이 게이지만 멈추고(폴 실패로 세지 않는다),
    agy 가 키체인에 새 토큰을 쓰면 대사가 흡수한다. 만료된 **비활성** 통합 계정은 자동 전환 후보로도 "확인 불가"다.
- ★ **통합 로그인의 사용량은 아직 읽지 못한다**(실측 2026-12-28, 계정 1개): 유효한 통합 토큰으로 `fetchAvailableModels` 를
  부르면 200 이지만 모든 모델이 `remainingFraction: 1` 이고 `resetTime` 이 없다 → 게이지 줄이 비고 자동 전환도 판정하지
  않는다(잘못 전환하지는 않는다). `GET aicode.googleapis.com/v1alpha:fetchQuotaStatus` 도 200 이지만 비슷한 때 `agy usage --json`
  은 주간 94%, 이 응답은 100% 로 **값이 다르다** — 그대로 연결하지 말 것. agy 바이너리에는
  `businessaicode.googleapis.com/…/{parent=projects/*/locations/*}:fetchQuotaStatus` 도 있다(호출해 보지 않음).
- **수동 전환도 되저장한 바이트의 지문이 쓰기 직전 값과 같을 때만 쓴다**(`expectationChanged`) — 되저장 뒤에 끝난 agy 로그인은
  아직 어디에도 저장되지 않았다. 이미 라이브인 계정을 고르면 쓰지 않는다(먼저 읽어 둔 저장본이 옛 값일 수 있다). 마지막 읽기와 쓰기 사이의 짧은 틈은 `security` CLI 로 닫을 수 없다.
- **형태 검증은 실측 형태만**(`AntigravitySecret.parse`) — 저장·조회·설치가 같은 함수. 신원은 **바이트에서만**
  꺼낸다(`ProviderConfigIO.email(fromSecret:)`, Codex 도 같다). 따로 읽은 이메일과 짝짓지 않는다(실패 기록 1·2).
  계정 열쇠(`AccountKey`, 실패 기록 23)와의 관계: 되저장의 열쇠는 `Switcher.identityKey` 가 정한다 — 신원이 바이트 안에
  있는 Codex·Antigravity 는 **바이트 이메일**이 열쇠다(조직 개념이 없어 `organizationUuid` 는 ""), Claude 는
  스냅샷에 함께 캡처한 oauthAccount 의 열쇠(`identity(fromSecret:)`, 이메일 + 조직)이고 따로 읽은 `liveAccountKey` 와
  같을 때만 쓴다. adopt·reconcile·5분 동기화도 열쇠로 프로필을 고른 뒤, **저장할 바이트의 신원**이 그 열쇠와 같은지 한 번
  더 본다. 따로 읽은 열쇠만 쓰면 바이트를 읽은 뒤 같은 이메일의 다른 조직으로 바뀐 순간 A 조직의 바이트를 B 프로필에
  저장한다. 전환도 설치할 바이트의 열쇠가 대상 프로필과 맞지 않으면 `secretIdentityMismatch` 로 거부하고, CLI
  `capture --provider codex` 는 저장할 바이트에서 신원을 꺼낸다(병합 리뷰 Codex P1-2·P1-3, upstream 에서 이어진 결함).
  CLI 읽기 전용 대사(`reflectLiveActiveWithoutSaving`)도 열쇠로 고른다(이메일만 보면 같은 이메일의 다른 조직 카드를 활성으로 보인다).
  이 표시는 **신원(oauthAccount) 기준**이다 — Keychain 을 읽지 않으므로 토큰과 신원이 어긋난 라이브(실패 기록 24 의
  "신원만 옛 조직으로 되돌려진" 상태)에서는 토큰의 조직이 아니라 신원 쪽 카드를 활성으로 보인다. 저장하지 않으므로
  데이터는 바뀌지 않는다(병합 리뷰 Codex P2-1·Claude P3-2, 고치지 않고 기록).
- **agy 항목의 값 읽기·쓰기는 `CLIKeychain` 만**: security CLI, 5초 제한, 네이티브 폴백 없음(`SystemKeychain` 은
  CLI 실패 시 SecItemUpdate 로 떨어져 파티션을 재도장한다 — 실패 기록 12). 쓰기는 `-i` 표준 입력만, 4,096B
  한 줄 가드. **쓰기가 실패하거나 시간을 넘기면 "모름"** — 값을 읽어 확인할 때까지(1분→5분→15분) 쓰기·자동 전환을
  멈추고 카드에 "계정 상태 확인 중". 삭제는 하지 않는다. ★ 변화 감지의 mdat 은 **초 단위**라, 값을 읽은 그 초 안에
  다시 쓰이면 mdat 이 같아 놓친다 — 읽기가 mdat 의 초(+1초 여유)가 지난 뒤 시작됐을 때만 캐시를 믿는다
  (`AntigravityConfigIO.cacheCoversMdat`). 비용은 쓰기 직후 한 번 더 읽는 것뿐이다. `security` 실행은 세마포어로 스레드를
  붙잡으므로 async 경로에서는 `BlockingIO.run`(공용 스레드 풀 밖의 전용 큐)으로 부른다. 이 확인 일정은 **`readLiveSecretData` 하나에서** 지킨다 —
  변화 감지뿐 아니라 수동 전환의 되저장, 팝오버·자동 전환의 작업 시작 확인도 예정 시각 전에는 읽지 않는다.
  쓰기 실패 **전에** 시작한 읽기는 끝나도 "모름"을 풀지 않는다(쓰기 실패 횟수로 가려낸다 — 분리된 대사와 자동 전환이
  동시에 돌 수 있다). 그런 늦은 읽기는 재시도 일정(`unknownAttempts`·`unknownNextCheck`)도 바꾸지 않는다 — 새 쓰기
  실패의 일정(1분 뒤 첫 확인)이 기준이다.
- **틱마다 값을 읽지 않는다**: `liveEmail()` 은 속성(mdat, 1초 해상도)만 보고 바뀌었을 때만 값을 읽는다(실패 기록 3).
  키체인 잠김은 "변화 없음". 같은 mdat 의 읽기 실패는 5분 백오프.
- **전환은 되돌리지 않는다**(Claude·Codex 롤백은 그대로): CLI 로는 비교와 되돌리기를 원자적으로 묶을 수 없어
  되돌리는 사이 끝난 새 agy 로그인을 덮는다. 자동 전환의 쓰기는 `GuardedLiveWriting` — 어댑터가 쓰기 직전에 읽은
  값의 지문이 작업 시작 때 본 지문과 같고, 그 읽기 **뒤에** 기대 상태(설정·활성 리비전 등)와 대상 등록을 디스크에서 다시
  확인해 통과할 때만 쓴다(형식만 보면 확인 뒤에 끝난 로그인을 덮고, 마지막 읽기가 걸리는 동안 끈 자동 전환·지운 대상도
  설치한다). 마지막 확인은 디스크를 **한 번만** 읽어 그 사본으로 설정·리비전·출발 계정·대상 등록을 함께 본다
  (`switchTo` 의 기대 상태 클로저는 그 사본을 받는다 — 두 번 읽으면 두 읽기 사이의 변경을 뒤 읽기가 보고도 놓친다).
  그 확인과 `security` 쓰기 사이의 창은 CLI 로는 없앨 수 없다. 수동 전환은 풀당
  쓰기 체인 하나(`agyManualTask`) — 연속 클릭은 앞 작업이 끝난 뒤 마지막 요청만 쓴다. 키체인 쓰기 성공 + 저장 실패면 `liveWrittenButSaveFailed`, 다음
  reconcile 이 라이브를 따라간다. `credential-user-scope` 키체인 항목은 agy 가 시작할 때 다시 쓰므로 건드리지 않는다.
- **실행 중인 agy 세션은 토큰을 메모리에 든다** — 전환을 따라가지 않는다(codex 와 같고 claude 와 다르다). 안내는
  "다시 시작해야 새 계정이 적용돼요". 로그아웃(`/logout`)은 토큰을 폐기하지 않고, 재로그인해도 예전 스냅샷은 유효.
- **사용량**: `POST https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels` 본문 `{}`, ephemeral
  세션 + **UA 필수**(`antigravity-cli/<ver>`, 없으면 403). 응답 `models{<id>:{displayName,quotaInfo{remainingFraction,
  resetTime}}}`. `tab_*` 는 resetTime 이 없어 제외. Gemini 계열 10개가 한 5시간 버킷을 공유. 게이지는 같은
  (fraction, resetTime) 버킷을 Gemini/Claude 줄로(사용한 비율), 가득 참(1)은 리셋 시각 없는 0% 줄(사용 전과 리셋 뒤를 구분할 수 없다), fraction 이 빠진
  모델은 "확인 안 됨"(소진이 이 모양일 수 있으나 **미관찰** — 판정 근거로 안 쓴다, 처음 보면 NSLog 한 줄).
- **토큰 갱신은 메모리에서만**: `POST https://oauth2.googleapis.com/token`(form), client `1071006060591-tmhssin2…`,
  **refresh 토큰 회전 없음**(실측) → 저장본·라이브를 안 바꾼다. **client secret 은 저장소에 없다** — 설치된 agy
  바이너리(`command -v agy` → 래퍼의 `exec` 대상을 따라감 → Caskroom 바이너리)에서 `GOCSPX-`+28자 후보를 실행 중에
  찾아 차례로 시도(`invalid_client` 는 계정 영향 없음). 못 찾으면 갱신 없이 게이지 stale. ★ 못 찾은 결과(빈 후보,
  모든 후보 `invalid_client`, 설치 탐색 실패)는 **고정하지 않고 10분 뒤 다시 찾는다** — 고정하면 로그인 셸이 한 번
  느렸거나 Mobius 를 켠 뒤 agy 를 설치한 사용자의 갱신·게이지·자동 전환이 앱 재시작까지 멈춘다. 찾기는 락 밖에서.
  `invalid_grant` 는 게이지만 비우고 24시간 백오프(needsReauth·엔진 미접촉). ★ 백오프는 **거부된 저장값의 지문**에
  묶는다(`AntigravitySecret.DeadMark`) — UUID 에만 묶으면 `agy` 로 다시 로그인해도 24시간 그 계정이 게이지·폴·후보에서
  빠진다(실패 기록 19 의 래치와 같은 모양). ★ **Mobius 는 agy 를 실행하지 않는다**(`--version` 도) — 버전은
  Caskroom 경로에서 읽는다(사용자 환경의 agy 실행 경로 제한 결정과 충돌하지 않게).
- **자동 전환(옵트인, 기본 꺼짐 — `Provider.autoSwitchDefault`)**: "쓰던 모델(들)이 **명시적인 0** 이 되면, 그 모델
  모두에 **명시적인 여유가 확인된** 다음 계정으로". 계정 전체 소진 판정·primary 자동 복귀 없음(`AutoSwitchPolicy.
  antigravity`), 핀 무시(사용자 결정). 전이는 **같은 활성 세대 안의 두 관측 사이**에서만(`AntigravityExhaustion.
  evaluate`) — 세대는 활성 값·디스크 활성 리비전(`activeRevisionByProvider`)·라이브 지문이 바뀔 때마다 늘어난다
  (`AccountStore.activeGeneration`). 떠나기는 그 계정이 **활성이 된 뒤** 쓰인 기록만. 폴은 자동 전환 켬 + 최근 30분
  agy 사용(`~/.gemini/antigravity-cli/history.jsonl` mtime) + 전용 서킷 브레이커일 때 5분마다 활성 하나. 후보는
  10분에 한 번만 조회, 0 이면 계정×모델 제외(해제 ≥ 10분, 알림 시각은 실제 리셋으로 따로 계산), 확인 불가면 10분
  쿨다운. ★ 기대 상태는 **조회 await 전에** `AntigravityExpectation.begin` 하나로 잡는다(라이브 읽기 한 번으로 이메일
  대조 + 지문) — 조회 뒤에 다시 읽어 잡으면 조회 중에 끝난 agy 로그인이 기대값이 되어 그 로그인을 덮는다. `begin` 은
  읽은 지문을 스토어에 먼저 알리고(`noteLiveFingerprint`) 그 뒤의 세대를 잡는다 — 같은 이메일 재로그인을 대사보다 먼저
  봐도 이전 로그인의 관측과 비교하지 않는다. 결정을 먼저 내리는 자가복구는 결정한 세대를 `begin(decidedAt:)` 으로
  넘기고, 이 읽기가 세대를 바꾸면 그 결정(이전 로그인의 소진 기록에서 나온 것)을 버린다. ★ 결정 세대는 엔진에 넘긴
  `agyActiveSince` 와 짝인 `agyKnownGeneration` 이다 — 스토어 세대를 다시 읽으면 그 사이 메인 밖의 대사가 올린 새
  세대가 옛 활성 시각과 묶여 `begin` 을 통과한다(리뷰 4회차 Codex P1-2). ★ 그 `agyActiveSince` 는 세대 변경을
  **관측한 시각**(`agySyncGeneration()` 안의 `Date()`)이다 — 공통 틱이 시작 때 잡은 `now` 를 쓰면 await 사이에 쓰인
  이전 로그인의 소진 기록이 새 세대의 활성 시각보다 새것이 된다(리뷰 5회차 Codex P1-3). 시작 확인이
  실패한 자가복구는 10분 뒤에 다시 한다. 그 뒤 `holds`(세대·지문·디스크 리비전·설정·출발 기록)를 기록 직전과
  `switchTo` 의 라이브 쓰기 바로 앞에서 다시 본다. 조회·쓰기는 공통 틱이 기다리지 않는 풀당 작업 하나(`agyAutoTask`).
  왕복 차단은 **라이브를 따라간 대사가** 활성을 떠난 계정으로 되돌렸을 때만 건다(CLI 전환·앱 수동 전환은 세지 않는다).
  판정 입력은 `reconcileIsolatedReportingFollowed` 가 돌려주는 **대사가 직접 커밋한** 활성 변경뿐이다(`setActive` 가
  저장 직전 값 기준으로 바뀌었는지 돌려준다) — 대사 작업 전후 비교는 await 사이에 앱이 다시 읽은 CLI 전환까지 센다.
  "활성 계정이 밖에서 바뀌었어요" 알림도 같은 값으로만 내고, 그 가운데 **비어 있던 활성을 채운 것**(`filledEmpty` —
  구버전 저장 뒤 복원)은 외부 로그인이 아니므로 알리지 않는다. 앱 수동 전환은 **성공한 뒤에**(키체인만 쓰고 저장에
  실패한 `liveWrittenButSaveFailed` 포함) 감시를 내린다. ★ **CLI `list`·`status` 는 어느 풀도 저장하지 않는다**
  (`Switcher.reconcileForDisplay` = `reflectLiveActiveWithoutSaving` — 라이브 신원은 메모리 활성에만 반영해 보인다).
  Antigravity 는 CLI 가 앱보다 먼저 라이브를 따라 저장하면 앱 대사가 그 변경을 자기 커밋으로 보지 못해 왕복을 놓치고,
  Claude·Codex 는 대사 저장이 CLI 시작 때 읽은 목록 전체를 써서 그사이 다른 프로세스가 더한 계정을 지운다(리뷰 4회차
  Codex P1-1). 라이브 추종 저장(토큰 흡수 포함)은 앱 대사와 CLI 변경 명령(`switch` 의 되저장 등)이 한다.
- **프로바이더 오류 격리**: `reconcileIsolated`/`adoptLiveAccountsIsolated` 는 풀별로 오류를 모으고 다음 풀을
  계속 돈다(rawValue 순이라 antigravity 가 먼저 돈다, `providers:` 로 풀을 고를 수 있다). 앱은 **Antigravity 대사를
  공통 틱이 기다리지 않는 작업(`agyReconcileTask`)** 에서 돌려 security 5초 제한이 Claude·Codex 주기를 늦추지 않게
  하고, 실패한 풀은 엔진 onTick 과 `apply` 의 자동 전환을 건너뛴다(로그 hit·임계값 이벤트 포함). CLI 는 오류 한 줄 +
  나머지 출력.
- **`AccountStore.file` 은 읽기도 잠금 안에서 사본을 꺼낸다** — Antigravity 전환이 메인 밖(detached)에서 `setActive`
  로 구조체를 바꾸는 동안 메인의 틱·UI 가 읽는다. ★ 그 잠금은 저장 직렬화 잠금(`lock`)과 **다른 `stateLock`** 이다 —
  저장은 디스크 I/O 를 하는 동안 `lock` 을 쥐므로 같은 잠금으로 읽으면 메인이 그 I/O 를 기다린다(실패 기록 20 과 같은
  구조). `_file` 을 바꾸는 쪽은 둘 다 쥐고(순서 `lock` → `stateLock`), 세대·지문·플래그도 `stateLock` 이 지킨다.
  구버전 키체인 항목 정리(`keychain.delete`)와 이관 읽기(`secretData` 의 2순위)는 저장 잠금(`lock`·`secretLock`)을
  쥐지 않고 한다. 구버전 항목은 **등록된 Claude 계정**의 스냅샷뿐이라, 다른 프로바이더 계정과 등록되지 않은 ID(그사이
  지운 agy 후보)는 키체인을 읽지도 지우지도 않는다 — 시간 제한 없는 `SystemKeychain` 읽기에 메인 액터가 묶이지 않게
  (리뷰 4회차 Codex P1-4·Claude P3-4). 같은 계정의 겹친 이관만 계정별 잠금으로 합친다(승인창 한 번).
- **accounts.json 을 읽지 못하면(파일은 있다) 그 스토어의 저장을 모두 거부한다**(`loadFailure`,
  `savesBlockedAfterLoadFailure`) — 앱 시작 실패면 `AccountStore(afterLoadFailure:)` 로 빈 상태로 뜨되 저장하지 않고,
  떠 있는 동안 `reloadFromDisk` 가 실패하거나 `mutateFresh`·`peekDisk`(자동 전환의 마지막 확인) 의 디스크 읽기가
  실패해도 같다(확인만 멈추면 뒤이은 Claude 설정 저장이 메모리 사본으로 다른 프로세스의 변경을 덮는다 — 리뷰 4회차
  Codex P1-3). `peekDisk` 는 실패를 저장 직렬화 잠금(`lock`) 안에서 기록해, 차단 검사를 이미 통과한 저장의 검사와
  쓰기 사이에 끼지 않는다(5회차 Codex P1-2). ★ "파일 없음"은 `fileExists` 가 아니라 **읽기 오류의 종류**
  (`CocoaError.fileReadNoSuchFile`)로 판정한다 — `fileExists` 는 상위 디렉터리를 탐색할 수 없을 때도 false 라서 권한
  오류를 없음으로 삼킨다(5회차 Codex P1-1). 앱은 그동안 대사·자동
  등록·자동 전환을 멈추고 15초마다 다시 읽으며 사용자에게 한 번 알린다 — 알림은 `loadFailureKind` 로 나눈다(권한·I/O 는
  "파일 권한 확인", 디코드 실패는 `accounts.corrupt.json` 백업 위치와 "업데이트하거나 지우면 이어서 동작". 백업이 지금
  파일과 같은 내용으로 있지 않으면 `backup` 이 nil 이고 "지우지 말라"고 안내한다).
  ★ **예외 — 떠 있는 동안 내용이 깨진 경우(디코드 실패)는 막지 않고 복구한다**(PR #34 메인테이너 결정: Claude 자동
  전환은 멈추면 안 된다). `reloadFromDisk`·`peekDisk`·fresh 저장이 디코드 실패를 만나면, 메모리 사본이 디스크에서
  읽은 목록이고(`memoryTrusted` — 시작 실패 폴백의 빈 목록은 아니다) 원본이 `accounts.corrupt.json` 에 같은 내용으로
  백업돼 있을 때만 메모리 사본으로 파일을 다시 쓴다(`recoverFromCorruptFileLocked`, 알림 "계정 목록 파일을 복구했어요").
  대가: 그 사이 다른 프로세스(CLI)의 변경과, 더 새 버전이 쓴 파일이면 그 버전의 내용이 메모리 사본으로 덮인다(원본은
  백업에 남는다). 덮기 전 원본은 복구마다 `accounts.corrupt-<UTC시각>-<UUID>.json` 에 **따로** 남긴다 —
  `accounts.corrupt.json` 은 다음 손상 때 덮이므로 그것만 믿으면 두 번째 복구에서 첫 원본이 사라진다. 한 프로세스의 복구는
  3회까지다(형식이 다른 두 버전이 동시에 떠 서로를 덮는 왕복 방지). 권한·I/O 오류가 한 번 기록되면 다시 읽기에 성공할
  때까지 메모리 사본을 복구에 쓰지 않는다(막힌 동안 사본이 낡는다). CLI 는 복구했으면 종료 때 stderr 로 알린다.
  권한·I/O 오류, 시작 때부터 깨진 파일, 백업 실패는 위 규칙대로 막는다. 계정 삭제는 저장된 뒤에만 Desktop
  스냅샷과 secret 을 지우고, 실패하면 **이 호출이 새로 만든** `.removed` 표시만 거둔다(다른 인스턴스가 먼저 지우며
  남긴 표시는 그대로). 디스크를 다시 읽은 사본에 대상이 없으면(다른 인스턴스가 지웠거나, 구버전 저장 뒤 복원이 방금
  쓴 표시를 보고 뺐다) 실패가 아니라 이미 지워진 것으로 보고 삭제를 마친다(5회차 Codex P2-1·Claude P2-1). `switchTo` 도
  거부한다(라이브만 바꾸고 저장 못 하는 반쪽 전환 방지). 다시 읽기에 성공하거나 파일이 없으면 풀린다. 실패 기록 13 의
  "빈 폴백 후 저장" 경로를 읽기 실패에도 막은 것이다(디코드 실패도 포함 — 미래 형식의 파일을 덮지 않는다). ★ 그동안
  **메모리 목록을 기준으로 지우는 정리도 하지 않는다**(`AppState.memoryRepresentsDisk` — Desktop 스냅샷 정리, 게이지
  캐시 정리). 시작 실패면 메모리는 빈 목록이라 계정마다의 Desktop 스냅샷이 모두 지워진다.
- 설치 탐색(`AntigravityInstallInfo.shared`, 로그인 셸)은 메인 액터에서 초기화하지 않는다. `ToolInventory.runLoginShell`
  은 30초 제한(10초면 nvm·pyenv 를 `.zprofile` 에서 띄우는 환경에서 Claude·Codex 가 "설치 안 됨"으로 보인다).
  ★ 그래서 로그인 셸을 부르는 확인은 **전부 메인 밖에서** 한다 — `addAccount` 의 `ClaudeCLI.isInstalled`(실패하면 셸을
  한 번 더 돌린다), 설정의 설치 뒤 확인. 설치 탐색 캐시는 찾은 바이너리가 디스크에서 사라지면(`brew upgrade`) 다시 찾는다(`ProcessSecurityRunner` 재사용 — stdout·stderr 를 별도 큐에서 끝까지 읽는다).
- **다운그레이드 호환(실패 기록 13 의 연장)**: 테스트는 구버전 모델의 고정 사본 두 개로 한다 — `Legacy053Models`(v0.5.3)와
  `Legacy054Models`(v0.5.4, v0.5.5 의 Models.swift 와 같다 — organizationUuid 가 들어간 첫 판). v0.5.4 보다 오래된 판이
  목록을 저장하면 Claude 프로필의 `organizationUuid` 가 빠진다. 새 버전은 그 파일을 **읽을 때마다**(앱 시작·
  `reloadFromDisk`·fresh commit·`peekDisk`·CLI) 구버전 저장 뒤 복원 함수(`restoringAfterLegacySave`)에서 저장 스냅샷
  파일로 다시 채우고, 스냅샷 파일이 없으면 메모리의 같은 id 값을 옮긴다(규칙은 `backfillOrganizationUUIDs` 와 같은
  `applyBackfilledIdentity`). 시작 때 한 번 도는 backfill 만으로는 떠 있는 동안의 다시 읽기와 시작 실패 뒤 복구가 조직을
  잃고, 같은 이메일의 다른 조직 로그인이 이메일 폴백으로 그 프로필을 덮었다(병합 리뷰 Codex P1-1·Claude P2-1). 앱은 시작
  실패 뒤 다시 읽기에 성공하면 시작 때 건너뛴 heal·backfill·등급 갱신을 한 번 더 돌린다(`repairAfterRecoveredLoad`). 구버전(v0.3.0~, v0.5.5 포함)의 `AccountProfile` 은 모르는 provider 에서 throw →
  파일 전체 디코드 실패 → 목록 덮어쓰기. 그래서 **`accounts` 에는 claude·codex 만**, 그 밖은 `extraProviderAccounts`
  (비어 있어도 **항상** 씀). `accounts` 에서 읽은 **모르는** provider 항목도 `extraProviderAccounts` 로 옮겨 쓴다
  (`accounts` 에 다시 쓰면 구버전 디코더가 배열 전체를 거부한다). 이 키가 없는 파일 = 구버전이 저장한 파일 → `AccountStore.restoringAfterLegacySave` 하나가
  (앱 시작·`reloadFromDisk`·`mutateFresh`·CLI·`peekDisk`) secrets 의 Antigravity 형태 고아 파일에서 복원(`.bak`·
  `.removed` 표시 제외 — 메모리에서 가져오는 프로필에도 적용, 앱이 떠 있으면 메모리 순서), Antigravity 자동 전환은
  꺼짐. 그 직후 CLI `list`·`status` 는 저장하지 않고 라이브 신원만 메모리 활성에 반영한다
  (`reflectLiveActiveWithoutSaving`). accounts.json 이 **있는데 읽지 못하면** throw — 없는 것으로 보고 메모리 사본으로
  덮어쓰지 않는다(위 저장 거부). 모르는 provider 항목·맵 키는
  원본 JSON 으로 보존(`JSONValue`). **모든 풀의** 프로필·풀 상태·설정 저장은 **디스크를 다시 읽고 얹는다**(`mutateFresh`) —
  처음엔 Antigravity 만 그랬는데, 그러면 Claude·Codex·설정 저장이 메모리 사본 전체를 쓰면서 그 사이 CLI 가 한 Antigravity
  전환(활성·활성 리비전)을 되돌려 리비전이 뒤로 가고, 앱이 그 전환을 외부 변경·왕복으로 오인했다(PR #34 리뷰).
  `upsertProfile` 은 비밀을 쓴 뒤 accounts.json 저장이 실패하면 비밀과 `.bak` 을 되돌린다(주인 없는 파일이 구버전 저장
  복원에서 확인 안 한 계정으로 되살아나지 않게). 단 파일이 **아직 그 upsert 가 쓴 값일 때만** — 그사이 다른 저장이 쓴
  더 새 토큰을 지우지 않는다.
  모든 저장은 **성공한 뒤에만 메모리를 바꾼다**(저장 실패 시 활성 되돌림).
- 미확인(실기 E2E 에서 확인할 것 — 설계 2.1·7절): agy 가 갱신한 토큰을 키체인에 다시 쓰는가(쓴다면 이전 계정 세션의
  되돌림 → `AntigravityAutoSwitchMemory.detectRoundTrip` 6시간 왕복 차단), 새 세션이 키체인 계정을 쓰는가, **소진 응답
  형식**(0 이 오는지 필드가 빠지는지), UA 값 조건.

### macOS 26 (Tahoe) 환경
- 메뉴바 아이콘은 Control Center가 호스팅 — CGWindowList의 layer/owner로 존재 확인이 어려움.
- **Bartender 같은 메뉴바 관리 앱이 새 앱 아이콘을 자동 숨김** → 안 보이면 Bartender 설정에서 표시.
- 서명 안 된/ad-hoc 앱도 실행되지만 Keychain ACL이 서명 정체성에 묶임.
- ★ **바이너리에 기록된 SDK 버전이 MenuBarExtra 동작을 바꾼다**(실측 2026-09-24·2026-11-20). Swift 6.4 SwiftPM 의
  기본 빌드 시스템은 `LC_BUILD_VERSION` 의 sdk 를 14.0 으로 기록하는데, 그 앱은 팝오버 창이 내용이 줄어도
  줄지 않아(탭을 바꾸면 카드가 메뉴바에서 떨어져 창 가운데 뜬다) 다시 열 때 `onAppear` 도 부르지 않는다.
  빌드 스크립트 쪽 대응은 이슈 #31 에서 다룬다. UI E2E 전에 확인: `otool -l …/MobiusApp | grep -A4 LC_BUILD_VERSION`.
- ★ **팝오버는 상태 아이템 버튼으로 닫는다**(`AccountListView.dismissPopover`). 창을 `close()` 하면 SwiftUI 는
  열려 있다고 보고 다음 아이콘 클릭 한 번을 닫기로 써서 두 번 눌러야 열린다. 설정 창을 열 때 닫지 않으면
  활성화 정책이 `.regular` 로 바뀌며 팝오버가 메인 디스플레이로 옮겨 붙은 채 남는다(외부 디스플레이에서 연 경우).
- UI E2E 는 접근성 API(클릭·트리 덤프)와 `screencapture -l <창 ID>` 로 한다. TCC 권한은 터미널 앱이 아니라
  **명령을 띄운 책임 프로세스**(Claude Code 면 `~/.local/share/claude/versions/<ver>`)에 줘야 한다 — tccd 로그의
  `AUTHREQ_ATTRIBUTION` 의 `responsible` 로 확인한다.
- ★ **sdk 14.0으로 기록된 빌드로 디자인을 판단하지 말 것**(2026-12-05) — 그 빌드에서는 팝오버가 각진 모서리,
  위아래 빈 띠, 네모 그림자로 보여 "Tahoe 디자인이 깨졌다"고 착각해 시스템 배경 숨기기·그림자 직접 그리기·창 크기
  강제 조정 우회까지 만들었다. #38의 make-app.sh(sdk 27.2 기록)로 다시 빌드하니 우회 없이 정상이었다 — 우회는
  버렸다. UI를 보기 전에 위 `otool` 확인부터. macOS 26+ 디자인 조정(카드 판·모서리·유리 버튼)은
  `ModernStyle.swift`의 `#available(macOS 26, *)` 분기에만 둔다(macOS 14~15는 예전 모양).

### 서명 (Keychain 승인창 영구 방지)
- ad-hoc 서명(`-s -`)은 **리빌드마다 정체성이 바뀌어** "항상 허용"이 매번 리셋됨.
- `Scripts/setup-signing.sh`로 고정 인증서 `Mobius Dev Signing` 생성 → make-app.sh가 자동 사용.
- 정식 인증서(Apple Developer 등)가 이미 있으면 `MOBIUS_SIGN_IDENTITY="<인증서 이름>"
  Scripts/make-app.sh`로 지정 — setup-signing.sh 불필요, 우선순위는 환경변수 > 고정 인증서 > ad-hoc.
- 고정 서명 + 아래 '비밀은 파일' 조합으로 승인창이 사실상 사라짐.

### Desktop 내장 Claude Code가 `security` CLI로 CLI 자격증명을 읽는다 (파티션 리스트)
- 최근 Claude Desktop은 Claude Code를 내장(`claude-code`, `cowork-enabled-cli-ops.json`)하며,
  **Desktop 실행 시 `/usr/bin/security`로 Keychain `Claude Code-credentials`를 읽는다.**
- 이 항목의 **파티션 리스트에 `apple-tool:`이 없으면** security 접근마다 **키체인 암호를
  요구하는 창**이 뜨고, 이 유형은 **'항상 허용'을 눌러도 절대 저장되지 않는다**
  (파티션 검사는 ACL과 별개). Desktop을 재실행할 때마다 2회씩 반복 (2026-07-11 실측).
- 1회 해결: `security set-generic-password-partition-list -S "apple-tool:,apple:"
  -s "Claude Code-credentials" -a $USER` (로그인 키체인 암호 필요. "(deprecated)" 문구는
  대화형 암호 입력 방식에 대한 경고일 뿐 — 이 명령이 파티션 수정의 유일한 수단).
- 주의: CLI 재로그인 등으로 항목이 **재생성되면 파티션이 리셋**되어 재적용 필요.
- ★ 더 치명적: **비-Apple 앱이 SecItemUpdate로 항목을 수정하면 macOS가 파티션 리스트를
  그 앱의 cdhash로 도장 찍는다(re-stamp).** Mobius가 네이티브 API로 토큰을 쓰면 전환할
  때마다 파티션이 `cdhash:MobiusApp`으로 리셋 → security 경유 읽기(CLI·Desktop)가 전부
  암호창 유발. → `SystemKeychain`은 **읽기·쓰기 모두 security CLI 경유**다
  (쓰기는 -i stdin으로 비밀 전달, 읽기는 -w stdout 파싱·exit 44=없음). 이러면 도장이
  `apple-tool:`로 찍혀 유지되고, 파티션 밖인 Mobius 자신도 창 없이 접근한다 (실패 기록 12).
- 파티션 리스트 실제 값 확인은 SecAccessCopyACLList의 `ACLAuthorizationPartitionID`
  ACL desc(hex plist)를 디코드하면 승인창 없이 볼 수 있다.
- ★ **`security … -w` 읽기는 값에 비출력 바이트가 하나라도 있으면 원본이 아니라 소문자
  16진수 문자열을 준다** (실측 2026-08-10: 개행·탭·0x80 이상 UTF-8 바이트 전부 해당 —
  `{"email":"한글@x.com"}` → `7b22656d61696c223a22ed959ceab88040782e636f6d227d`).
  그대로 반환하면 hex ASCII가 자격증명 blob이 되어 프로필에 스냅샷되고 다음 전환에서
  Keychain·.credentials.json에 되쓰여 **라이브 로그인이 에러 없이 파괴된다**(실패 기록 1과
  같은 클래스). MCP OAuth 등록의 서버 이름·URL에 비ASCII 한 글자만 섞여도 발동.
  ★ **출력 모양만으로는 판별 불가** — 값이 진짜 ASCII `"deadbeef"`여도 `-w`는 똑같이
  `deadbeef`를 준다. 모양으로 디코드하면 멀쩡한 평문이 이진값으로 손상된다. → `-w` 출력이
  hex 모양일 때**만** `-g`로 되묻는다: stderr가 이진이면 `password: 0x7B22…`, 평문이면
  `password: "deadbeef"`로 **0x 접두사 유무가 갈리는 게 유일한 확실한 신호**
  (`readViaSecurityCLI` → `isHexShaped`/`binaryPasswordFromSecurityDump`).
  흔한 경로(출력 가능한 JSON blob)는 hex 모양이 될 수 없어 확인 호출이 안 붙는다.
  단일 고바이트면 인용 부분 없이 `password: 0xFF ` 로만 오므로 hex 토큰은 첫 비-hex에서 끊는다.

### Claude Desktop은 Squirrel(ShipIt) 자동업데이트 — 앱 종료 순간 번들 통째 교체
- 업데이트가 스테이징되어 있으면 **Desktop이 종료되는 순간** ShipIt이
  `/Applications/Claude.app`을 temp로 이동시키고 새 번들로 교체한다
  (`~/Library/Caches/com.anthropic.claudefordesktop.ShipIt/ShipIt_stderr.log`).
- 그래서 Desktop을 종료→재실행할 때는 반드시 ShipIt이 끝나길 기다려야 한다 —
  `DesktopCoordinator.launch()`의 `waitForUpdaterQuiescence()`가 담당 (실패 기록 10 참조).

### 비밀 스냅샷은 Keychain이 아니라 0600 파일
- 계정별 스냅샷은 `~/Library/Application Support/Mobius/secrets/<uuid>.json` (0600).
- Claude Code 자신도 토큰을 파일(.credentials.json 0600)에 두므로 동일 보안 수준이고,
  Keychain에 두면 계정 수 × 접근마다 승인창이 떠서 UX가 망가진다.
- 구버전 Keychain 항목(`Mobius-account-*`)은 `secret()`에서 발견 시 파일로 자동 이관 후 삭제.

### 멀티 Mac 동기화 원칙 (SyncEngine)
- 클라우드 **폴더**(iCloud `~/Library/Mobile Documents/com~apple~CloudDocs`,
  Google Drive `~/Library/CloudStorage/GoogleDrive-*`) 경유 — API·로그인 불필요.
- **절대 제외(하드코딩+테스트 보증)**: `*credential*`, `accounts.json`, `secrets/`.
  `~/.claude.json`은 동기화 루트 밖(계정 정보 포함)이라 애초에 대상 아님.
- 비교는 mtime(±2s)+size, 최신 승. busy(60초 내 수정) 스킵 — 단 **미래 mtime은 busy 아님**
  (머신 간 시계 오차, busy 오판 시 영원히 동기화 안 됨). 삭제는 tombstone+휴지통 30일 —
  즉시 삭제 금지. 머신별 manifest로 "내가 지운 것"과 "아직 안 받은 것"을 구분한다.
- 설정은 머신 로컬(UserDefaults) — 켠 Mac만 참여. 플러그인 목록 실측 파일명:
  `plugins/installed_plugins.json` + `known_marketplaces.json` (config.json 아님).

## 실패 기록 (같은 실수 반복 금지)

1. **파일 우선 읽기로 바꿔 자격증명 오염** — "Keychain 승인창을 줄이자"고 `readLiveSnapshot()`을
   .credentials.json 파일 우선으로 바꿨더니, **낡은 파일 토큰(fore.st) + 최신 이메일(flosdor)**이
   짝지어져 flosdor 프로필에 fore.st 토큰이 저장됨. 사용자 라이브 로그인까지 오염됨.
   → 교훈: **토큰의 진실은 Keychain**. 파일은 낡을 수 있다. 승인창은 '고정 서명 + 비밀 파일화 +
   변화 시에만 Keychain 접근'으로 줄이고, 라이브 토큰 읽기는 Keychain을 포기하지 말 것.
2. **비원자 갱신 레이스** — 로그인/전환 중 토큰(Keychain)과 이메일(~/.claude.json)이 서로 다른
   시점에 갱신되는 찰나에 읽으면 짝이 안 맞음. → `ClaudeConfigIO.liveIsStable()`로 최근 2초 내
   수정 시 저장 계열 연산(resave/adopt/reconcile) 스킵. Switcher.stabilityWindow(테스트는 0).
3. **매 틱 Keychain 접근으로 승인창 폭탄** — reconcile이 15초마다 readLiveSnapshot(Keychain) 호출.
   → 이메일(.claude.json, 승인창 없음)로 먼저 판별하고, **활성 계정이 바뀐 경우에만** Keychain 접근.
3b. **guard 조건 평가 순서로 매 틱 Keychain 읽기** — `adoptLiveAccountIfUnregistered`의 guard가
   `readLiveSnapshot()`(Keychain)을 "이미 등록됐는지" 검사보다 **먼저** 평가해, 이미 등록된
   상태에서도 15초마다 Keychain을 읽어 승인창이 떴다. → 값싼 조건(이메일·등록여부)을 먼저 통과시키고
   Keychain 읽기는 정말 필요할 때만. **guard/&& 는 왼쪽부터 평가된다 — 비싼 부작용은 뒤로.**
4. **`security dump-keychain` 절대 금지** — 모든 항목을 하나씩 열어 승인창이 수십 개 쏟아짐.
   특정 항목만 `find-generic-password`(메타데이터) 또는 `-w`(값, 1회 승인)로 접근.
   실제로 이걸 돌려 승인창 폭탄을 유발했고, SIGKILL한 뒤에도 SecurityAgent가 멈춘 요청을
   계속 재표시했다. 키체인 진단은 앱 코드 로깅으로 하고 CLI로 키체인을 훑지 말 것.
4b. **"앱이 켜지면 승인창이 뜬다"의 진짜 범인은 codesign이었음 (오귀인 주의)** — `make-app.sh`의
   `codesign -s "Mobius Dev Signing"`이 서명용 **개인키**를 로그인 키체인에서 꺼내며 프롬프트를
   띄운다. 빌드+실행(open)을 붙여 돌리니 "앱 실행이 원인"처럼 보였다. **검증: SystemKeychain.read에
   추적 로깅 → 앱 45초 실행 중 호출 0회 = 앱은 키체인 무접근 확정.** 빌드/서명/security 없이
   앱만 관찰해야 앱의 진짜 동작이 보인다. 사용자는 빌드/서명을 안 하므로 이 프롬프트를 안 겪는다.
   교훈: 상관관계(≈타이밍)를 인과로 단정하지 말고, 단일 관문(SystemKeychain.read 등)에 계측해
   호출 여부를 직접 확인할 것.
5. **LSUIElement 오진** — 메뉴바 아이콘 미표시를 LSUIElement 탓으로 추정했으나 실제 원인은
   Bartender였음. 간접 증거(CGWindowList)로 단정하지 말고 실제 화면/스크린샷으로 확인.
6. **SwiftUI SettingsLink는 accessory 앱에서 무반응** — `NSApp.activate` + `openSettings()`로 대체.
7. **계정 추가가 수동 코드 페이지에서 멈춤** — `claude auth login`은 터미널에 '코드 붙여넣기용'
   URL을 출력하고, '브라우저로 여는' URL만 자동 콜백(localhost)임. → `BROWSER` 환경변수에 후킹
   스크립트를 꽂아 자동 콜백 URL을 가로채 ephemeral 인증창에 띄운다 (LoginFlow.swift).
8. **로그인 창 닫힘=취소 오판** — 성공 페이지 확인 후 창 닫으면 취소로 처리돼 등록 실패.
   → 취소 신호 후 유예를 두고 완료 감지를 우선. 프로세스 종료 시 인증창 즉시 닫기.
9. **파일 mtime 기반 안정성 판정이 활성 claude 세션 때문에 영영 안 됨** — 로그인/전환의
   토큰/이메일 불일치를 막으려 "`.claude.json`이 N초간 idle이면 안정"으로 판정했더니,
   **실행 중인 claude 세션(이 대화 포함)이 `.claude.json`을 자주 써서** idle이 안 돼
   계정 추가·reconcile이 영영 완료 안 됨(사용자 관찰로 발견). → 파일 idle 대신 **값을 두 번
   읽어(간격 0.7s) 토큰+이메일이 일치할 때만** 인정하는 `readStableLiveSnapshot()`으로 대체.
   교훈: `~/.claude.json`은 "바쁜 파일"이다 — mtime을 안정성/변화 신호로 쓰지 말 것.

10. **Desktop 재실행이 ShipIt 업데이트와 레이스 → 키체인 승인창 폭풍** — Desktop 전환의
    `종료 → 스왑 → 즉시 재실행`이 종료 순간 시작되는 ShipIt 업데이트 적용과 겹치면,
    실행 중인 Desktop 프로세스의 번들이 디스크에서 이동/교체된다. 이 프로세스는 코드서명
    동적 검증이 깨져 **키체인 접근마다 승인창이 뜨고 '항상 허용'도 ACL에 저장되지 않는다**
    (사용자 실측: 항상 허용 눌러도 재발, 토글 꺼도 지속). 실측 근거: ShipIt 로그의
    `App Still Running Error`(우리가 재실행한 인스턴스가 업데이트를 막은 기록).
    → `launch()` 전에 ShipIt 대기 + `/Applications` 밖 번들 실행 금지. **회복은 재설치가
    아니라 Desktop 완전 종료 후 재실행이면 충분** — 승인창 원인을 키체인 항목/ACL 오염으로
    오귀인하지 말 것 (Mobius는 `Claude Safe Storage`를 아예 안 건드린다).

11. **"키체인 승인창" 하나에 원인이 3중으로 겹쳐 있었음 — 창의 요청자·문구부터 볼 것** —
    (a) Desktop 실행 시: `security`發 암호형 창 = 파티션 리스트 문제(핵심 사실 참조),
    (b) 계정 전환 시 2회/추가 시 3회: Mobius發 = **make-app.sh가 인증서 없음/서명 실패 시
    조용히 ad-hoc으로 남아** 리빌드마다 승인 리셋, (c) ShipIt 레이스(실패 기록 10).
    같은 "승인창"이라도 **요청 앱 이름과 창 유형(버튼형 vs 암호형)이 다르면 원인이 다르다.**
    파생 함정: setup-signing.sh가 비GUI 컨텍스트에서 osascript(관리자 권한) 실패 →
    재실행하면 같은 이름 인증서가 **중복 생성**되어 codesign이 ambiguous로 실패하는데,
    make-app.sh가 이를 무시하고 linker-signed adhoc으로 통과시켰다. → 두 스크립트 모두
    가드 추가(중복 시 신뢰 등록만 재시도 / 서명 실패 시 명시적 exit 1).

12. **파티션 리스트를 고쳐도 계속 리셋 — 범인은 Mobius의 SecItemUpdate** — 파티션을
    `apple-tool:,apple:`로 고쳐도 계정 전환만 하면 Desktop 내장 Claude Code의 security
    읽기가 다시 암호창을 띄웠다. ACL 덤프로 추적하니 파티션이 매번 `cdhash:<MobiusApp>`
    으로 되돌아가 있었고, 이 cdhash가 실행 중인 Mobius 빌드와 정확히 일치했다.
    **macOS는 비-Apple 앱이 항목을 수정하면 파티션을 수정자의 cdhash로 재도장한다.**
    '항상 허용'이 안 먹히던 진짜 이유 — 다음 전환(쓰기)이 승인 상태를 도로 밀어버림.
    → 쓰기를 security CLI 경유로 변경(KeychainClient.writeViaSecurityCLI).
    교훈: (1) 증상 관찰이 아니라 **상태(ACL/파티션)를 직접 덤프해 전후 비교**로 추적할 것.
    (2) 샌드박스 셸에서의 security 테스트는 GUI 세션과 판정이 달라 **착시를 만든다** —
    반드시 사용자 터미널/실제 앱 경로로 재현할 것.

13. **Codable 저장 구조에 필드 추가 → 구버전 accounts.json 디코드 실패 → 계정 유실** —
    `RateLimitInfo.modelScoped`·`AccountProfile.userPinned`를 추가했더니, 그 키가 없는
    기존 accounts.json이 **`keyNotFound`로 디코드 실패**했다. AppState는 이때 빈 스토어로
    폴백하는데, 이후 reconcile이 라이브 계정만 저장하며 **파일을 덮어써 fore.st가 영구
    유실**됐다(secret 파일이 남아 수동 복구). 합성 Codable은 non-optional 필드의 키가
    없으면 실패한다. → **저장되는 struct에 필드를 추가할 땐 반드시 관대한 `init(from:)`을
    함께 넣어** `decodeIfPresent(...) ?? 기본값`으로 구버전 파일을 읽는다(Models.swift).
    추가 방어: AccountStore.init은 디코드 실패 시 원본을 `accounts.corrupt.json`으로
    백업한 뒤 throw(빈 스토어가 덮어써도 복구 가능). 교훈: (1) 지속화 구조 변경은 항상
    하위호환 디코딩 + 마이그레이션 테스트를 동반한다. (2) "빈 폴백 후 저장"은 조용한
    데이터 파괴 경로다 — 로드 실패 시 원본을 먼저 지켜라. (3) 개발자는 잦은 빌드로 이 경로를
    바로 밟지만, **업데이트만 하는 사용자에게 그대로 터진다** — 릴리스 전 구파일 로드 필수 확인.
14. **폴백 refresh 400을 "토큰 만료"로 오귀인할 뻔 — 범인은 URLSession UA와 빈 토큰** —
    폴백 로그인 검증용 OAuth refresh가 계속 **400 `invalid_request_error` "Invalid request
    format"** 을 받았다. "토큰 만료 아니냐"는 추측이 자연스러웠지만 만료면 `invalid_grant`다
    (형식 거부 ≠ 폐기). 실측 계측(파일 로그 + **더미 토큰 python 요청**으로 헤더 조합 격리)으로
    두 원인을 밝혔다: (a) **URLSession 기본 UA를 서버가 형식 거부** — claude UA를 요청 setValue만
    하면 CFNetwork가 무시하므로 **세션 `httpAdditionalHeaders`로** 실어야 한다(UA 없으면 Cloudflare
    403 1010, 있으면 값 무관하게 통과). (b) **fore.st 스냅샷의 refreshToken이 빈 문자열** — 빈
    토큰을 보내 형식 거부됐다. 교훈: (1) 4xx는 **본문의 error type을 봐라**(invalid_request vs
    invalid_grant는 원인이 딴판). (2) URLSession vs 참조 클라이언트(python/curl)를 **더미 자격으로**
    비교하면 형식/헤더 문제를 계정 위험 없이 격리할 수 있다. (3) 저장 스냅샷은 **빈 필드**로도 손상될
    수 있으니 `!isEmpty` 가드로 nil 취급해 재로그인 유도.
15. **"계정 추가"가 앱에서만 실패, 터미널 재현은 통과하는 착시** — GUI 앱이 띄우는
    `zsh -lc`(비대화형 로그인 셸)는 `.zshrc`를 읽지 않으므로, claude의 PATH 추가가
    `.zshrc`에만 있는 환경(예: `~/.local/bin`)에선 bare `claude`가 command not found로
    즉사 → "로그인 URL을 얻지 못했습니다". 개발자 터미널 재현은 사용자 셸 PATH를
    물려받아 통과해버린다. → LoginFlow는 절대 경로로 해석해 실행(`resolveClaudeBinary`:
    표준 경로 우선 + `zsh -ilc` 대화형 폴백; 설정 표시는 `ToolInventory.locateCLI`).
    앱 조건 재현은 `env -i HOME=... PATH=/usr/bin:/bin:... /bin/zsh -lc ...`로 할 것.
16. **claude 2.1.207의 authorize URL은 별칭 — `selectAccountURL`은 경로/호스트 하드코딩으로 면역** —
    CLI가 브라우저로 여는 `claude.com/cai/oauth/authorize`는 `claude.ai/oauth/authorize`로
    307 포워딩되는 별칭이다(쿼리 보존, curl 실측). `selectAccountURL()`은 들어온 URL에서
    query만 취하고 host(`claude.ai`)·경로(`/oauth/authorize`)를 하드코딩하므로 `/cai`·
    `claude.com`을 아예 쓰지 않아 이 별칭에 면역이다 — 동적으로 경로를 읽는 구현이었다면
    `/cai` 접두사를 벗겨야 한다(안 벗기면 로그인 후 claude.ai/cai/… 404).

17. **primary 카드를 List 밖에 두면 primary 전환 시 UI가 겹쳐 깨짐 (이슈 #5)** — 계정 카드
    UI가 "고정 primary 카드 + fallback List(고정 frame)" 구조라, primary 전환이 List
    멤버십 변경(승격 행 삭제 + 강등 행 삽입)으로 diff됐다. NSTableView 기반 List는 이때
    스크롤 오프셋을 한 행 높이만큼 어긋난 채 방치 → 첫 행이 위로 잘리고 하단에 빈 공간이
    **지속**된다. 단, **전 카드 높이가 같아 frame(height:)이 안 변할 때만**(예: 전 계정
    게이지 표시, 또는 게이지 전부 꺼짐) 나타나고 높이가 바뀌면 오프셋이 재클램프되어 안
    보인다 — 개발 환경(활성만 게이지)에서 재현이 안 됐던 이유. matchedGeometryEffect,
    withAnimation은 무관(각각 제거해도 재현 — 미니 재현 앱으로 성분 분리, 2026-07-15).
    → 풀의 전 계정을 **한 List의 행**으로 두고(primary는 moveDisabled) 전환을 같은 id 집합
    내 "행 이동"으로 만들면 안 깨진다(프로바이더 풀별 List에 동일 적용 —
    AccountListView.poolCards).
    교훈: (1) 고정 frame List에서 행 삽입+삭제 조합을
    피하라 — 재정렬은 반드시 동일 데이터 집합 내 move로 모델링. (2) 안 잡히는 UI 버그는
    조건(높이 균일 여부)을 제어할 수 있는 미니 재현 앱으로 성분을 분리하면 빠르다.
    (3) UserDefaults 게이트는 `-키 값` 실행 인자(NSArgumentDomain)로 영구 설정 오염 없이
    프로세스별 오버라이드해 테스트할 수 있다.

18. **`URLSession.shared`가 Authorization 헤더를 디스크 캐시에 평문으로 흘림 (PR #12)** —
    공유 세션은 **디스크 URLCache**를 물고 있어 요청/응답이 직렬화되어
    `~/Library/Caches/dev.chussum.mobius/Cache.db`에 저장되고, 거기에
    `Authorization: Bearer <액세스 토큰>`이 평문으로 남는다. 실측 2026-08-10:
    `Cache.db-wal`에서 액세스 토큰 13개 발견(파일 0644, 디렉터리 0755 — 앱 비밀 스냅샷의
    0600보다 느슨해 같은 Mac의 **다른 로컬 사용자도 읽는다**). 키체인은 ACL 승인을
    요구하는데 `~/Library/Caches`는 TCC 보호 밖이라, 앱이 키체인으로 지키던 것을 캐시가
    우회로로 흘리는 셈. → **자격증명이 실리는 요청은 전부 ephemeral 세션**
    (UsageFetcher.session / TokenRefresher.uaSession / CodexUsageFetcher / CodexTokenRefresher).
    ★ **다음 재발 후보는 `UpdateChecker.fetchLatest`** — 지금은 토큰을 안 실어 안전하지만
    `URLSession.shared`를 쓰고 있어, GitHub rate limit 때문에 토큰을 붙이는 날 그대로 재현된다.
    피해 범위 평가(과잉 대응 방지): 이 헤더에 실리는 건 **액세스 토큰뿐이고 수명 ≈1시간**
    이라 발견된 13개는 곧 죽은 문자열이 된다. 장기 위험한 **리프레시 토큰은 POST 본문**
    으로 가고 그 경로는 원래 ephemeral이었다 → 이미 새어나간 캐시의 사후 삭제는 불필요.
    교훈: (1) 자격증명 실린 요청에 `URLSession.shared`는 금지 — 새 HTTP 호출부를 추가할 때
    세션부터 정하라. (2) **"세션 속성이 올바른가"를 보는 테스트는 회귀를 못 막는다** —
    호출부가 다른 세션으로 되돌아가도 안 쓰이는 속성은 그대로 남아 초록불이다. 전송 경로를
    주입(`UsageFetcher.Transport` / `OAuthTokenRefresher.transport`)하고 **fetch가 그 경로를
    실제로 탔는지**를 단언할 것(호출부를 되돌려 빨간불이 되는지 실제로 확인하고 넣었다).
19. **상태를 켜는 경로와 끄는 경로가 다른 게이트 아래 있어 딱지가 일방향 래치가 됨 (이슈 #14)** —
    `needsReauth`를 자동으로 **켜는** 경로는 여럿(폴백 refresh 결과, usage 401, 로컬 검사)인데
    자동으로 **끄는** 경로는 `refreshUsageIfStale`의 usage 200 하나뿐이었고, 그 함수는 표시용
    설정인 **'사용량 게이지 표시'(showUsageGauges)가 꺼지면 통째로 조기 반환**한다. 게다가 refresh를
    시도하는 진입점은 **전부 자기를 `!needsReauth`로 필터링**한다(폴백 스윕·로컬 검증·후보 프로브·
    임계값 폴) → 한 번 켜지면 스스로 못 꺼진다. 사용자가 CLI에서 재로그인해 실제로 복구해도 딱지가
    남고, `autoSwitchMayLeave`가 needsReauth를 **소진과 동급**으로 보므로 엔진이 멀쩡한 활성 계정을
    계속 밀어낸다. 사용자에게 보이는 증상은 "딱지"가 아니라 **"멀쩡한 계정이 있는데 전환이 안 됨"**
    (Linux 포팅본 실측 제보 — 원인은 달랐지만 증상 클래스가 같다). → 라이브 스냅샷 저장 시
    **refresh 토큰이 다른 값으로 교체됐으면** 딱지를 내린다(`ReauthClearance.refreshTokenRotated`,
    `Switcher.saveLiveSecret`). 네트워크 0이고 5분 라이브싱크에 얹히므로 "게이지 끄면 폴링 0"이 유지된다.
    ★ **"저장 바이트가 바뀌면 해제"로 넓히면 더 나쁜 회귀** — `refreshActiveSnapshotIfStable`이
    활성 계정 스냅샷을 5분마다 **무조건** 되저장하므로 죽은 계정도 같은 죽은 토큰이 계속 저장된다
    → 딱지가 5분 이상 못 버티고 엔진이 죽은 계정을 정상 후보로 취급한다(회귀 테스트로 못 박음:
    `testRefreshActiveSnapshotKeepsReauthWhenTokenUnchanged`). 회전만이 살아있다는 증거다.
    교훈: (1) **불리언 상태를 켜는 조건과 끄는 조건은 같은 게이트 아래 두라** — 해제만 표시용
    토글 뒤에 숨으면 값이 영구 고착된다. (2) 진입점마다 `!flag` 필터를 다는 순간 그 flag는
    스스로 못 풀리므로, 그 flag를 끄는 경로를 **필터 밖**에 반드시 하나 만들어라.
    (3) 저장 secret은 raw blob이 아니라 `CredentialsSnapshot` JSON이다 — 한 겹 안 벗기고
    `CredentialBlob`에 넘기면 항상 nil이라 규칙이 초록불인 채로 조용히 무력해진다(실제로 밟았다).
    ★ **남은 한계(의식적 선택, 셀프리뷰 지적 반영)**: 이 해제는 **자격증명이 라이브인 계정**에만
    닿는다(`saveLiveSecret`의 세 호출부가 전부 라이브 이메일과 일치하는 프로필을 대상으로 하므로).
    잘못 딱지가 붙은 **폴백**은 사용자가 그 계정을 다시 쓰기 전까지 후보에서 빠진 채 남는다.
    수용한 이유: 폴백에 붙는 딱지는 대부분 진짜다(invalid_grant/빈 토큰/시간 만료/회전본 유실은
    전부 "저장 토큰으로는 못 쓴다"는 뜻) — 오탐 여지는 usage 401 경로뿐이고 그건 게이지가 켜져
    있어야 발동한다. 게다가 **수동 전환은 딱지가 있어도 통과**하므로(`manualSwitch`가 preflight
    스킵) 사용자가 그 계정을 고르고 쓰기 시작하면 claude가 토큰을 회전시키고 5분 라이브싱크가
    딱지를 푼다 = "쓰면 낫는다". 완전히 닫으려면 딱지 붙은 폴백을 저빈도로 재-refresh하는
    스윕이 필요한데, **죽었다고 판정한 계정에 주기적 네트워크 요청**을 보내는 것이라 계정 리스크
    최소화 원칙과 맞바꿔야 한다 — 별도 결정으로 남긴다. ※ 기존 만료 임박 스윕
    (`proactiveRefreshExpiringFallbacks`)에서 `!needsReauth`만 빼는 것으로는 안 된다:
    그 스윕은 만료 3일 이내만 대상이라 "토큰이 한 달 남았는데 잘못 마킹된" 경우를 못 잡는다.
20. **"백그라운드로 뺐으니 안전"이 아니다 — 공유 락이 두 경로를 도로 붙여 메인 스레드가 영구
    정지 (이슈 #15, 외부 제보 @bumkey1101)** — `SessionLogWatcher.scanBatches`는 **스캔 전
    구간**(열거·stat·읽기·파싱)에 걸쳐 `lock`을 쥐는데, `lastActivity`/`trackedFiles` 접근자가
    **같은 락**을 잡았다. 그리고 그 접근자를 **메인 액터에서 3초마다** 불렀다
    (`AppState.recomputeBadgeCheap` — `async`가 아니라 **pthread 뮤텍스 동기 대기**라 await
    양보가 아니라 메인 스레드가 통째로 멈춘다). 스캔을 `Task.detached(.utility)`로 뺐다는
    이유로 `AppState`의 주석은 "워처는 자체 락으로 안전"이라 적혀 있었는데 **정확히 반대**였다 —
    자체 락을 갖고 있기 **때문에** 메인에서 만지면 안 되는 것이었다. 실측 제보: `~/.claude/projects`
    4.3GB/5,690개 환경에서 재시작 **약 6분 후** UI 영구 정지, 2일 11시간 동안 CPU 336분, 크래시가
    아니라 행(hang)이라 DiagnosticReports **0건**. 증폭 요인 셋: (a) **3초 타이머에 재진입 가드가
    없어**(`AppState.tick`) 앞 틱 완료를 안 기다리고 새 Task를 만들고 → 틱이 무한정 쌓이고 → 쌓인
    틱이 각자 스캔을 띄워 락 대기열이 영영 안 줄어드는 되먹임, (b) `.utility`는 Apple Silicon에서
    **효율 코어**에 배정되는데 **NSLock은 우선순위 상속을 하지 않아**(샘플: `firstfit_lock_slow`)
    UI 스레드가 느린 코어의 저우선 작업을 밀어주지도 못한 채 대기, (c) 5분 주기 활성 스냅샷
    싱크(`activeSnapshotSyncInterval`)가 유독 긴 틱이라 여기서 틱이 쌓이며 점화(제보의 "6분"과 일치).
    → 수정: ① 두 접근자를 **경량 락(`observableLock`)으로 분리** — `lastActivityAt`은 스캔 중
    최댓값이 오를 때만 게시, `trackedFiles`는 **스캔 완료 시점 스냅샷**(소비자 CodexStatusRouter는
    방금 그 스캔의 배치를 처리하므로 오히려 짝이 맞고, 겹친 틱의 중간 상태를 안 본다),
    ② `tick()`에 재진입 가드(@MainActor 필드라 별도 동기화 불필요), ③ Claude 분기 열거를
    스트리밍으로(구 `compactMap{$0 as? URL}.filter{…}`는 디렉토리 포함 전체 엔트리를 배열로
    물질화하는 2패스 — 샘플 최다 프레임이 `_ContiguousArrayStorage.__deallocating_deinit`).
    ★ **제보의 "Claude에도 날짜 프루닝 적용" 제안은 그대로 쓰면 안 된다** — Claude 루트는
    `projects/<슬러그>/*.jsonl`라 날짜 구조가 없고, 자연스러운 대안인 **폴더 mtime 가지치기는
    틀린다**: APFS에서 기존 파일 append는 **상위 폴더 mtime을 안 바꾼다**(실측). 즉 "지금 돌고
    있는 세션"이라는 이 기능의 주 신호를 정확히 놓친다. 또한 열거 자체는 병목이 아니다
    (실측 1,151개/1.0GB 웜 캐시: 현재 방식 15~26ms, 스트리밍 14~16ms) — 문제는 "비용이 트리
    크기에 비례해 무한히 커질 수 있는 구간이 메인이 기다리는 락 안에 있다"는 **구조**다.
    교훈: (1) **락을 쥔 채 도는 구간의 비용이 입력 크기에 비례하면, 그 락은 어떤 접근자도
    동기적으로 기다리면 안 되는 락이다** — 외부 노출 값은 전용 경량 락으로 분리하라.
    (2) 주기 타이머가 만드는 작업에는 **항상 재진입 가드**를 둔다(작업이 주기를 넘기는 순간
    무한 누적). (3) 개발자 환경(작은 로그)에서 안 터지고 헤비 유저에게만 터지는 클래스 —
    실패 기록 13·17과 같은 "규모가 조건인 버그"다.
21. **익명 로그 라인의 귀속 규칙을 신호 종류마다 따로 적용해 절반만 지켜짐 (이슈 #19, 외부
    제보 @Phantomn)** — Claude 세션 로그의 라인에는 **어느 계정 것인지가 없다.** 이 사실은
    이미 알고 있었고 `AppState`에 *"인증 만료 로그는 오귀인되니 needsReauth는 usage API 401로만
    판정한다"*고 적어 두기까지 했는데, **같은 익명성이 rate-limit 라인에도 있다**는 걸 바로
    아래 코드에는 적용하지 않았다(`recordHit(hit, on: claudeActiveID)` 무검증). hit의 진짜
    주인은 **요청을 보낼 때 활성이던 계정**인데 스캔 시점 활성에 기록되므로, 소진 직후 전환이
    일어나면 **전환 시점에 진행 중이던 턴이 남긴 옛 계정 에러**가 새 활성(폴백)에 박힌다 →
    `isLimited`가 그 폴백을 후보에서 빼고 → hit마다 `.allExhausted`("모든 계정 한도 소진")
    알림이 반복되며 **자동 전환이 통째로 죽는다**(가짜 리셋 시각이 만료될 때까지 몇 시간).
    ★ **hit 자신의 타임스탬프로는 못 거른다** — 전환보다 나중이다(실측: 전환 17초 뒤 도착).
    ★ **쿨다운이 막아 줄 거라는 착각**: `AutoSwitchEngine`의 쿨다운 주석에 "전환 직후 구
    세션의 stale 로그"가 이미 적혀 있어 해결된 줄 알았는데, 쿨다운은 **전환 결정**만 막고
    **기록**은 그 밖에 있었다. 결정과 기록이 다른 게이트 아래 있으면 절반만 지켜진다(#14와
    같은 모양). → 수정: 로그 hit을 **증거가 아니라 트리거로 강등**하고 판정은 usage API가
    한다(`HitAttribution`) — 계정별 토큰으로 조회하므로 오귀인이 **구조적으로 불가능**하다.
    확인 불가(조회 실패/쿨다운)면 **아무것도 기록하지 않는다**: 잘못된 기록은 자동 전환을
    죽이지만, 미룬 판정은 되찾을 수 있다. 부수 효과로 리셋 시각이 정확해진다
    (로그 "resets 9pm"=21:00 → API 20:59:59).
    ★ **단 "미루기"는 트리거를 보관해야 성립한다(셀프리뷰가 잡음)** — 처음엔 "소진 중이면
    에러가 계속 오니 다음 hit에서 다시 잡힌다"고 적고 그 자리에서 버렸는데, **로그 hit은
    워처 오프셋이 전진해 한 번만 배달된다.** 게다가 사용자는 한도 에러를 보면 (자연스럽게)
    타이핑을 멈춘다 → 새 에러가 안 나온다 → 조회가 **한 번** 실패했다는 이유로 진짜 소진이
    영영 기록되지 않고 자동 전환이 통째로 사라진다(수정 전보다 나쁨: 예전엔 네트워크 0으로
    무조건 기록했다). → 판정 못 한 트리거는 `AppState.pendingHitVerify`에 남겨 다음 틱에
    재판정(쿨다운이 주기, TTL 15분).
    ★ **검증에 쓰는 캐시는 "트리거보다 나중에 뜬 것"만** — 처음엔 "60초 이내면 신선"으로
    뒀는데, 40초 전 96% 스냅샷으로 방금 100%가 된 창을 "여유"로 오판해 진짜 소진을 버린다.
    나이 기준이 아니라 **순서 기준**이어야 한다(같은 배치의 두 번째 hit부터는 방금 조회한
    캐시를 그대로 타므로 네트워크 0은 유지된다).
    ★ **모델 전용 한도(weekly_scoped/Fable)는 "계정 사용 불가"와 분리해야 검증에 쓸 수 있다** —
    처음엔 "그것만으로 막힌 소진이 창 여유로 버려진다"며 그대로 소진으로 기록했는데, 그러면
    **이 이슈가 더 나쁘게 재현된다**: 모델 한도 100%는 며칠 유지되는 **상태**라 익명 로그
    라인의 귀속 증거가 못 되는데, 당시 `isLimited`가 modelScoped를 구분하지 않아 멀쩡한 폴백이
    **며칠** 후보에서 빠졌다(hours → days). → 같은 PR에서 **모델 한도를 1급 개념으로 분리**했다:
    `isLimited`는 **계정 자체(5h/주간)만**, 모델 한도는 새 `isModelLimited`.
    `firstAvailable(avoidModelLimited:)`는 **모델 한도 때문에 떠날 때만** 같은 모델이 막힌 계정을
    거른다(계정 소진 전환에서는 정상 후보 — 계정은 멀쩡하니까). 모델 한도인데 갈 곳이 없으면
    `.allExhausted`가 아니라 **`.none`**이다: 계정이 멀쩡한 상황에서 "모든 계정 한도 소진"은
    거짓말이다(메뉴바 빨강·CLI 문구도 같은 이유로 계정 한도만 본다 — CLI는 "모델 한도"로 따로
    표기). 모델 한도 기록이 이미 있는 계정은 그 계정을 계속 쓸 수 있어 hit이 끊임없이 오므로
    재확인을 **2단**으로 늦춘다: 첫 재확인 3분(`modelLimitedRecheck`), 같은 값으로 다시
    확인된 뒤엔 15분(`modelLimitedSteadyRecheck`). 한 값으로는 두 요구를 못 맞춘다 —
    짧으면 며칠 가는 모델 한도 동안 하루 수백 번 조회해 "게이지 끄면 폴링 0"이 무너지고,
    길면 그 계정의 **5시간 창이 새로 소진됐을 때** 기록이 없어 `onTick` 자가복구도 못 돌아
    그만큼 자동 전환이 통째로 멈춘다(리뷰가 라운드마다 반대 방향으로 지적한 지점이다).
    ★ **API가 아직 100%를 안 보여줘도 5시간 창이 95% 이상이면 버리지 않고 보류한다**
    (`nearLimitPercent`) — 로그 hit은 "CLI가 실제로 막혔다"는 사실이고 usage 백분율은
    근사값이라, 소진 순간 99%로 보이면 그대로 버려지고 막힌 사용자는 타이핑을 멈춰
    새 hit도 안 온다 = 영영 미기록. **주간 창에는 적용하지 않는다** — 주말 즈음이면 95%가
    정상 상태라, 그 상태에서 남의 hit이 영영 `.discard`에 못 닿아 15분 내내 조회가 도는
    상태로 굳는다(discard 카운터도 안 올라 백오프가 안 걸린다).
    ★ **쿨다운(120→180초)은 실측으로 정했다** — 제보자가 사고 로그에서 각 hit의 "그 요청이
    시작된 시각"까지 되짚어, **재시도 지연이 63초~2분 7초(127초)** 임을 측정했다(2026-08-22).
    즉 옛 120초는 **한 요청 분량도 못 덮어서** 전환 전에 시작된 턴의 에러가 쿨다운이 풀린 뒤
    도착했다. 시간 창으로 이 사고를 막으려던 원래 설계가 왜 실패했는지의 수치적 근거다.
    (지금은 쿨다운이 유일한 방어가 아니다 — 귀속은 usage 검증이 판정하고, 쿨다운은 그 위의
    연쇄 전환 방지다. `HitAttribution.modelScopeTrustWindow` 300초는 이미 127초 위였다.)
    ★ **`weekly_scoped`의 `resets_at`은 null로 온다**(라이브 응답 실측, 2026-08-16). 그러면
    `scopedExhaustionHit`의 `compactMap(\.resetsAt)`이 조용히 떨어뜨려 "여유"와 구분되지
    않는다 → `hasUnresolvableScopedLimit`으로 `.inconclusive` 처리(그 모델로 막힌 사용자의
    hit이 버려지고 백오프까지 걸리는 것 방지). 보류는 수명(20분) 뒤 최후 폴백으로 넘어가(전환 직후
    도착한 hit이면 기록 없이 버린다) 그 뒤 `.skipAlreadyRecorded`로 끊겨 **유한하다**.
    ★ **막다른 길로 확인된 것**(제보자가 대신 파 줌): `~/.claude.json`의
    `cachedUsageUtilization`은 `accountUuid`가 있어 네트워크 0 판정이 가능해 보이지만,
    번들 구현상 **라이브 계정만 기록 + 계정 불일치 시 캐시 삭제 + 5분 쓰로틀 + 1h TTL**이라
    "방금 떠난 계정"을 구조적으로 못 담는다(claude 2.1.239 실측, 그의 머신에서 170시간 정지).
    응답 헤더(`anthropic-ratelimit-unified-*`)의 사용률도 인메모리에만 살아 외부 프로세스가
    붙을 지점이 없다. → 불확정 구간에는 **usage 조회가 유일한 안전 축**이다.
    ★ **보류의 "종류"를 기억해야 최후 폴백이 거짓말을 안 한다(H1)** — 로그 라인에는 모델
    이름이 없어 로그 hit은 **항상 `modelScoped == false`** 다(파서가 true를 세우는 곳은 P3
    경로뿐이고 그건 이 경로로 안 온다). 그래서 모델 한도 때문에 보류된 트리거를 15분 뒤
    최후 폴백이 그대로 기록하면 **계정 전체 소진**이 된다 → 메뉴바 빨강, CLI 라벨 오류,
    그리고 `autoSwitchMayLeave`가 `isLimited`에서 **핀을 보기 전에 단락**하므로 사용자가
    고정해 둔 계정에서 강제로 밀려난다. → `PendingHitTrigger.lastInconclusiveWasModelScoped`
    (판별은 `HitAttribution.inconclusiveIsModelScoped` — 테스트 가능하게 코어 순수 함수).
    ★ **`pendingHitVerifyTTL`(20분)과 `modelLimitedSteadyRecheck`(15분)은 일부러 벌려 둔다** —
    같은 값이면 "다시 조회할 때"와 "포기할 때"가 같은 틱에 겹치고 TTL 검사가 먼저라
    **한 번도 새로 조회 못 한 채** 폴백으로 넘어갈 수 있다.
    ★ **판정 순서: 계정 창 → 모델 한도.** 계정 창이 100%면 리셋 시각을 못 얻었어도 모델
    갈래로 내려가지 않는다 — 내려가면 완전히 소진된 계정이 "그 모델만 막힘"으로 기록돼
    폴백 후보로 남고 메뉴바도 빨강이 안 되며 핀이 걸려 있으면 자동 전환까지 멈춘다.
    ★ **신뢰 창 밖의 hit은 버린다(보류가 아니라)** — 모델 한도 100%는 며칠 그대로라
    **기다려도 새 증거가 되지 않는다.** 보류했다가 창이 지난 뒤 같은 스냅샷으로 판정하면
    신뢰 창은 오귀인을 5분 미루기만 한다. 진짜 모델 한도 사용자는 창이 지난 뒤 **새로
    도착한 hit**으로 기록된다 — 그게 "전환과 무관하게 난 신호"라는 유일한 증거다.
    ★ **검증이 끝내 불가능하면(수명 20분) 로그 hit을 최후 폴백으로 쓴다 — 단 그 hit이 전환 직후에
    도착하지 않았을 때만**(`giveUpVerification`, `PendingHitTrigger.hitTrusted`). 이 수정 이후 소진
    기록이 **usage 엔드포인트에만** 의존하게 돼, API가 죽으면 claude가 멀쩡해도 자동 전환이 통째로
    멈춘다(수정 전엔 로그만으로 네트워크 없이 전환했다). 오귀인은 전환 직후에 도착한 hit에서만 생기므로
    그 hit만 피하면 로그 귀속은 사실상 옳다. 판정은 hit이 도착하는 순간에 한 번 한다 — 처음에는
    포기하는 시각으로 쟀는데, 그러면 이 조건은 거의 늘 참이었다(실패 기록 25에서 고침).
    ★ **P3(월 지출) 교차확인도 이 경로로 합쳤다** — 전용 코드는 나이 기반 캐시(4분)를 쓰고
    재시도 장치가 없어, 같은 판정을 하면서 이 PR의 보호를 하나도 못 받고 있었다.
    ★ **모델 한도 기록에는 "어느 모델인지"가 없다**(RateLimitInfo에 모델 식별자 없음) —
    그래서 `avoidModelLimited` 필터는 "저 폴백도 **같은** 모델이 막혔다"를 **가정**한다.
    모델 X로 막혀 떠나는데 며칠 전 모델 Y로 막힌 폴백이 있으면 그 폴백을 건너뛰고, 그게
    유일한 후보면 `.none`(머문다)이 된다. 보수적 오답(전환 안 함)이라 오귀인보다는 낫지만,
    제대로 하려면 기록에 모델 라벨을 담아야 한다 — 아래 '남은 한계'의 스키마 변경과 같은 묶음.
    ★ **`showUsageGauges`(표시용 토글)로 이 조회를 막지 않는다** — 자동 전환의 정확성이
    표시 설정에 종속되면 이슈 #14의 래치를 재발시킨다. "게이지 끄면 폴링 0" 계약이 뜻하는
    건 **배경 폴링**이고, 이건 CLI가 실제로 한도 에러를 낸 순간에만 도는 이벤트 구동이다.
    ★ **대안이었던 "전환 전 세션 파일 격리"(Codex의 `CodexStatusRouter`)는 Claude에 못 쓴다** —
    claude 세션은 턴마다 자격증명을 다시 읽으므로(위 정정) 전환 전 파일의 이후 hit이 **새
    계정의 진짜 소진일 수 있다**. 두 프로바이더는 전제가 다르다.
    교훈: (1) "이 신호는 익명이라 믿을 수 없다"는 판단을 내렸으면 **같은 익명성을 가진 다른
    신호에도 전부 적용**했는지 확인하라 — 한 곳만 고치면 바로 옆이 구멍으로 남는다.
    (2) 방어가 **결정**에만 걸려 있고 **상태 기록**엔 없으면 절반만 막은 것이다.
    (2b) **"신호가 또 올 것이다"에 기대는 재시도는 그 신호의 배달 보장을 확인하고 써라** —
    tail 기반 소비는 1회 배달이고, 사람은 막히면 입력을 멈춘다(신호원 자체가 마른다).
    (2c) 검증에 쓰는 캐시의 유효성은 **나이가 아니라 검증 대상과의 선후**로 따져라.
    (2d) **같은 값을 쓰는 쪽과 고치는 쪽이 다른 규칙이면 무한 왕복이 된다** — 기록은
    `max(소진 창들의 리셋)`인데 팝오버 교정만 `min()`이라, 5시간·주간 동시 소진 시
    저장(+5일)→교정(+2시간)→2시간 뒤 해제→아직 주간 소진인 계정으로 복귀→다시 hit이
    돌았다. 규칙은 한 곳에서만 정의하고 양쪽이 그걸 호출하게 하라.
    (2e) 새 상태(여기선 modelScoped 기록)를 도입하면 **그 상태를 문장으로 옮기는 자리**를
    전부 훑어라 — 알림·메뉴바·CLI 라벨이 "계정 한도 소진"이라고 말하면 계정이 멀쩡한
    사용자에게 거짓말이 된다(`notifyModelLimitedOnly`, `SwitchReason.modelExhausted`).
    (3) 개발 Mac 세션 로그 한 달치에 창 소진 이벤트가 **0건**이었다 — 자체 발견이 사실상
    불가능한, 규모가 조건인 버그(13·17·20과 같은 클래스). 외부 제보가 유일한 발견 경로다.
22. **모델 한도로 떠날 때 후보를 "기록"으로만 걸러 Fable 100%인 폴백으로 옮김 (외부 제보, 2026-09-11)** —
    `firstAvailable(avoidModelLimited:)`는 `isModelLimited`(= 그 계정의 `rateLimit` 기록)만 봤다.
    그 기록은 **그 계정이 활성일 때 hit을 맞아야** 생기므로, 한 번도 활성이 아니었던 폴백은
    게이지에 Fable 100%가 떠 있어도 기록이 없어 정상 후보로 뽑힌다. 사용자(Fable 사용 중)가
    옮겨진 폴백에서 같은 에러를 맞고 → usage 검증으로 그제서야 기록 → 쿨다운(180초) 뒤 다음
    폴백으로 또 이동 — 폴백마다 한 번씩 헛돌며 "계속 Fable이 가득 찬 워크스페이스로 바뀐다"고
    보인다. 같은 이메일의 회사 Team·Enterprise가 폴백으로 붙은 구성(Fable은 조직마다 따로
    소진)에서 바로 드러났다.
    → 엔진 `onRateLimitHit`/`onTick`에 `modelBlocked: Set<UUID>`를 받고, AppState가
    `usage[id].modelWindowBlocked(now:)`(팝오버·advisory 폴링이 채운 캐시, 네트워크 0)로 계산해
    넘긴다. **모델 한도 때문에 떠날 때만** 거른다 — 계정 소진으로 떠날 때 걸러내면 이슈 #19의
    "모든 계정 소진"이 재발한다(테스트로 못 박음). 캐시가 없는 계정은 모른다고 보고 후보로 둔다
    (예전 동작).
    ★ 술어를 `scopedExhaustionHit`으로 두면 **이 수정이 노린 상황에서 그대로 무력화된다** —
    그쪽은 `RateLimitHit`을 만들려고 `compactMap(\.resetsAt)`을 거치는데, `weekly_scoped`의
    `resets_at`은 실제로 null로 온다(실패 기록 21). 카드 게이지는 시각 없이도 100%를 그리므로
    (`AccountCardView.gaugeRow`) 그 부분집합에서 화면과 결정이 어긋난 채 남는다. 그래서
    "100%이고 리셋을 모르거나 아직 안 지났으면 막힘"인 `UsageSnapshot.modelWindowBlocked`를
    따로 뒀다. `hasUnresolvableScopedLimit`을 재사용하면 안 된다 — 그쪽은 "판정 보류"를 가리는
    술어라 **이미 지난 창도 true**여서 낡은 캐시가 계정을 무기한 묶는다.
    ★ 판정은 MobiusCore 순수 함수에 두고 AppState는 집합만 만든다 — AppState는 XCTest 타깃이
    없어서, 분기가 있는 술어를 거기 두면 정작 결함이 사는 자리에 테스트가 닿지 않는다.
    ★ `tick()` 경로는 `loadUsageCacheIfNeeded()`를 **직접 불러야** 한다. 그 호출은 팝오버
    `onAppear`(`refreshUsageIfStale`)와 hit 검증에만 있어서, 앱을 켜고 팝오버를 한 번도 안 열면
    `usage`가 통째로 비어 필터가 늘 빈 집합이 된다 — `usageCacheV1`에 멀쩡한 캐시가 있어도 그렇다.
    비활성 계정의 캐시를 채우는 유일한 경로인 `refreshUsageIfStale`는 `showUsageGauges`로
    게이트되므로, **게이지 표시를 끈 사용자에게 이 필터는 사실상 없는 기능이다.** 실패 기록 19의
    "자동 전환 정확성을 표시 설정에 종속시키지 말라"와 같은 클래스는 아니다 — 여기서는 모르면
    후보로 두는 fail-open이라 한 번 켜지면 안 꺼지는 래치가 생기지 않는다. 대신 모든 폴백이
    걸러지면 결과가 `.none` = **알림도 전환도 없는 완전 침묵**이라, 낡은 캐시가 오탐을 내면
    사용자는 아무 일도 안 일어나는 것만 본다. 리셋 시각 필터가 그 위험을 낮추지만 의식적 선택이다.
    남는 것: (1) 이슈 #24 "함께 볼 것"의 모델 라벨 스키마(어느 모델이 막혔는지) — 지금은 스코프
    창이 Fable 하나라 라벨 없이도 맞지만, 둘 이상이 되면 hit의 모델과 폴백의 소진 모델을 대조해야
    한다. (2) **primary 복귀 경로(B)는 아직 `primary.rateLimit` 기록만 본다** — `RateLimitInfo`
    슬롯이 하나뿐이라 계정 한도 기록이 모델 기록을 덮으면, 게이지는 Fable 100%를 아는데 복귀했다가
    곧바로 다시 떠나는 왕복이 난다. 둘 다 모델 라벨 스키마와 같은 묶음에서 풀린다.
    교훈: 후보를 거르는 조건과 그 조건의 **정보원**이 다르면(기록 vs 게이지) 한쪽만 아는 사실이
    결정에서 빠진다 — 게이지가 이미 아는 것을 결정이 모르면 사용자는 화면과 동작이 어긋난다고 느낀다.
    정보원을 바꿔 붙일 때는 **그 정보원이 쓰던 술어를 그대로 재사용하지 말고** 무엇을 묻는
    술어인지부터 확인한다. 같은 필드를 읽어도 "hit을 만든다"와 "지금 쓸 수 있는가"는 경계가 다르다.
23. **계정 정체를 이메일 하나로 잡아 같은 이메일의 다른 조직이 프로필을 덮어씀 (외부 제보, 2026-09-11)** —
    프로필 대조 8곳(`AccountStore.upsertProfile`, `Switcher`의 resave/refresh/adopt/reconcile,
    `LoginFlow`의 닉네임 재사용·재로그인 판정, `AppState.usageQueryBlob`)이 전부
    `(provider, emailAddress)`만 봤다. claude.ai는 **한 이메일이 여러 조직**(개인 Max + 회사 Team +
    회사 Enterprise)에 동시에 속할 수 있고(계정 메뉴에 워크스페이스 3개, `organizationUuid` 각각
    다름), 조직마다 토큰·한도·약관이 별개다. "계정 추가"로 워크스페이스를 바꿔 로그인할 때마다
    **같은 프로필 하나가 덮어써져** 목록은 그대로고 직전 조직의 토큰은 `.bak`에만 남았다. 덤으로
    `LoginFlow`가 `email == baselineEmail`로 "같은 계정 재로그인"이라 오판해 원래 계정 복원을
    건너뛰어 **라이브 로그인이 마지막 조직으로 바뀐 채** 끝났고, 옛 조직에서 기록된 `rateLimit`이
    새 조직 라벨 아래 그대로 남아 "Max 20X 한도 소진"처럼 보였다.
    → 정체는 `AccountKey(emailAddress, organizationUuid)`. 대조는 `AccountsFile.firstIndex(provider:
    matching:)` **한 곳**으로 모았다(정확한 조직 우선 → 조직 미상 쪽만 이메일 폴백, 그래서 Codex와
    구버전 프로필은 예전대로 동작). 조직 미상 구버전 프로필은 로드 직후
    `Switcher.backfillOrganizationUUIDs`가 **저장 스냅샷**에서 채운다 — 라이브에서 채우면 지금
    로그인한 조직으로 오귀속된다. 새 프로필 닉네임은 `AccountsFile.suggestedNickname`이 조직명
    (개인 구독은 등급)을 붙여 한 풀 안에서 겹치지 않게 한다 — 닉네임은 CLI `switch`의 열쇠이고
    앱에 이름 바꾸기가 없다. 되저장·reconcile은 안정 읽기 뒤 열쇠를 **한 번 더** 읽어 그 사이
    같은 이메일의 다른 조직으로 바뀐 경우를 걸러낸다(파일 읽기 한 번, 승인창 무관).
    교훈: (1) "이메일 = 계정"은 프로바이더의 사실이 아니라 **우리가 세운 가정**이었다 — 신원
    필드가 여러 개 오면(`organizationUuid`·`organizationName`·`organizationType`) 무엇이 정체이고
    무엇이 표시용인지 실측으로 못 박아라. (2) 같은 대조 규칙이 8곳에 복사돼 있으면 규칙을 바꿀 때
    하나는 반드시 빠진다 — 21(2d)과 같은 클래스. 규칙은 한 함수로 모으고 전부 그걸 부르게 하라.
    (3) 개발자 본인이 조직 하나만 쓰면 자체 발견이 불가능한, 사용자 구성이 조건인 버그(13·17·20·21과
    같은 클래스). 외부 제보가 유일한 발견 경로였다.
    ★ 리뷰에서 드러난 경계 셋. (a) **대조 규칙은 한 함수로 모았어도 한 곳만 빠지면 그만이다** —
    `AppState.usageQueryBlob`이 관대한 `matches`를 직접 쓰고 있었고, 그러면 조직 미상 프로필이
    아직 활성 마커를 쥔 사이에 다른 조직 토큰으로 조회한 사용량이 그 프로필에 기록된다.
    폴백 경로(저장 스냅샷을 id로 꺼내기)는 애초에 오귀인 안전하므로 규칙을 조이면 폴백이 더 자주
    날 뿐 손해가 없다. (b) **모호하면 nil이다** — 조직을 모르는 열쇠에 같은 이메일 후보가 여럿인
    상태는 이 변경 **이후에** 처음 생긴다(그전엔 이메일당 하나였다). 배열 순서로 아무거나 잡으면
    남의 조직 토큰을 저장하고 setActive까지 간다. 21의 "잘못된 기록보다 미룬 판정"을 그대로 적용해
    `firstIndex`가 nil을 돌려주고, 소비자는 다음 틱에 다시 본다. (c) **UUID만 채우면 라벨과 토큰이
    어긋난 채 굳는다** — 구버전 되저장은 비밀만 덮어썼으므로 "라벨은 회사 Team, 저장 토큰은 개인
    Max"인 프로필이 있을 수 있다. backfill이 같은 스냅샷에서 이름·등급도 맞춘다(빈 값으로는 덮어쓰지
    않는다 — 정보만 사라진다). 마이그레이션 한계는 README에 적었다: **이미 덮어써진 조직은 돌아오지
    않는다**(직전 것만 `.bak`에 남는다). backfill은 살아남은 프로필을 일관되게 만들 뿐이다.

24. **토큰(Keychain)과 신원(~/.claude.json)을 같은 로그인이라고 가정하고 짝지어 저장함 (실사용, 2026-09-24)** —
    같은 이메일의 회사 Team과 개인 Max를 둘 다 등록한 v0.5.4 사용자의 두 카드가 **똑같은 사용량**
    (5시간 100%·주간 78%·Fable 86%)을 보이고, 둘 다 "재로그인 필요"가 붙고, 전환할 때마다 재로그인을
    요구했다. 사용량 캐시의 리셋 시각을 대조하니 두 카드 모두 Team의 창이었다. 곧 개인 Max 프로필에
    Team 토큰이 저장돼 있었다. 한도 기록도 두 프로필에 3초 간격으로, 같은 리셋 시각으로 찍혀 있었다.
    두 프로필이 한 토큰 계보를 나눠 가지면 한쪽이 refresh 토큰을 회전할 때마다 다른 쪽의 사본이
    invalid_grant가 된다. 그래서 "전환할 때마다 재로그인"이 된다. 덤으로 Team 프로필의 `.bak`에는
    refresh 토큰이 빈 문자열인 blob이 남아 있었다. 라이브 Team 토큰이 invalid_grant를 받자 claude가 그
    죽은 토큰을 지운 상태이고, 5분 동기화가 그걸 그대로 저장했다(저장 시점에 토큰은 이미 죽어 있었다).
    그 뒤 CLI에서 다시 로그인해도 `ReauthClearance`가 "빈 토큰 → 새 토큰"을 회전으로 보지 않아 딱지가 남았다.
    원인은 한 가지다. `readLiveSnapshot`은 토큰을 Keychain에서, 그 토큰이 누구 것인지를
    ~/.claude.json에서 따로 읽는데, claude는 두 곳을 **서로 다른 경로와 시점에** 쓴다(핵심 사실
    "토큰과 신원은 쓰는 경로가 다르다"). 이메일만 대조하던 시절에는 조직이 달라도 같은 프로필이라
    드러나지 않았고, 조직을 가르게 되면서(23) 두 곳이 다른 조직을 가리키는 순간이 곧 오염이 됐다.
    refresh는 oauthAccount의 조직을 고치지 않으므로 한 번 어긋나면 저절로 맞춰지지 않고, 5분
    동기화가 틀린 토큰을 계속 그 프로필에 저장한다. 2.1.281에서 두 곳이 어긋나는 경로는 둘이다. 옛 토큰을
    캐시한 세션의 bootstrap이 oauthAccount만 옛 조직으로 되돌리는 경우(이때 Keychain 토큰은 Mobius가 마지막에
    설치한 활성 프로필의 것이다)와, Keychain 토큰이 빈 문자열로 지워진 뒤 다른 세션의 refresh 결과가 CAS를
    통과해 그 자리를 채우는 경우다. 이번 사고가 어느 쪽이었는지는 앱에 로그가 없어 확정하지 못했다.
    → (a) 라이브를 프로필에 저장하는 모든 경로(되저장·5분 동기화·reconcile·adopt·LoginFlow·CLI
    capture)가 `ProviderConfigIO.canStoreLiveSecret`을 먼저 본다. Claude 판정은
    `ClaudeConfigIO.liveSnapshotVerdict`이고 네트워크를 쓰지 않는다. 로그인이 없는 blob(빈 refresh
    토큰, `claudeAiOauth` 없이 `mcpOAuth`만 남음, 빈 객체 `{}`)은 `.loggedOut`, blob의 `subscriptionType`이
    좌석형(team·enterprise)인지와 oauthAccount가 좌석형 조직(`organizationType` 우선, 없으면
    `seatTier` — 핵심 사실 참조)인지가 다르면 `.organizationMismatch`다. 같은 이메일의 개인 조직은 하나뿐이라
    회사↔개인 혼입을 정확히 잡고, Pro→Max처럼 개인 구독 안에서 요금제가 바뀐 경우는 걸리지 않는다.
    `subscriptionType`이 null인 계보는 판정할 수 없다. 어긋나면 저장도 활성 이동도 하지 않고 다음 틱에 다시 본다.
    단 reconcile과 adopt는 거부한 라이브의 신원 지문(oauthAccount 블록)을 기억해, 지문이 바뀌거나 간격이 지나기
    전에는 Keychain을 다시 읽지 않는다. 거부되는 상태는 새 claude 세션이 bootstrap할 때까지 이어질 수 있어서, 그대로
    두면 15초마다 Keychain을 두 번 읽는다(실패 기록 3·3b, upstream 리뷰). 간격은 거부 사유별이다. 조직이 어긋난
    거부는 5분이다 — 같은 계보 안의 회전은 판정을 바꾸지 않고, 다른 계보로 바뀌는 일은 CAS 규칙상 빈 토큰일 때만
    생긴다. 로그인이 없는 거부(빈 토큰)는 1분이다 — 빈 자리는 다른 세션의 refresh가 신원을 그대로 둔 채 채울 수 있어,
    오래 기다리면 활성 표시가 실제 로그인과 어긋난다. "라이브 이메일이 활성과 같으면 건너뛴다"로 막으면 같은 이메일의
    다른 조직으로 앱 밖에서 로그인한 경우를 따라가지 못해 쓰지 않았다.
    (b) 이미 섞인 저장본은 **refresh하기 전에** 잡는다. 섞인 저장본은 대개 라이브나 다른 카드와 같은 refresh
    토큰을 쥐고 있어서, 회전하는 순간 올바른 쪽의 계보까지 끊긴다(리뷰에서 드러난 P1). 그래서
    `FallbackAuthChecker`는 저장 스냅샷에 같은 판정을 적용해 어긋나면 네트워크 없이 `.mixedSnapshot`으로
    마킹하고, 다른 계정(열쇠가 다른 프로필)의 저장본과 refresh 토큰이 같으면 refresh하지 않고 `.sharedLineage`로
    마킹한다. 공유 판정에서는 이미 섞인 것으로 확정된 저장본과, 활성이 아니면서 이미 마킹된 프로필을 세지
    않는다. 세면 섞인 카드와 계보를 나눈 **올바른** 카드의 refresh까지 막힌다(리뷰 2회차 P2-1). 활성은 마킹돼
    있어도 센다 — 그 저장본은 라이브와 같은 토큰이다. 공유 계보를 마킹하는 이유는 마킹하지 않으면 전환 직전
    검증이 매 틱 같은 후보에서 멈춰 자동 전환이 막히기 때문이다. 마킹한 쪽이 실제 주인이었더라도 다른 쪽이
    refresh될 때 아래 응답 대조가 회전본을 넘겨 되살린다. refresh 응답의 `organization.uuid`나
    `account.email_address`가 프로필과 다르면 `.organizationMismatch`로 마킹하고, 조직만 다를 때는 회전본을
    버리지 않고 그 조직의 같은 이메일 **비활성** 프로필이 정확히 하나일 때 그쪽에 넘긴다. 서버가 이미 이전
    토큰을 소비했으므로 버리면 살아남는 사본이 없다. 계정(이메일)이 다르면 넘기지 않는다 — 주인 후보를
    이메일로 고르므로 남의 계정 토큰을 붙이게 된다. 섞인 저장본은 전환 대상이 되어도 라이브에 설치하지 않는다
    (`SwitcherError.mixedSnapshot`). 설치하면 사용자가 고른 카드와 다른 조직으로 로그인된다.
    (c) 폴백 회전본은 credential lock 안에서 "그사이 스냅샷이 바뀌지 않았고 활성이 되지 않았다"를
    확인한 뒤 저장한다(Codex 경로와 같은 규칙). 앱 안의 전환은 모두 대상 계정의 진행 중 refresh를 기다린 뒤
    스냅샷을 설치한다(preflight 합류, primary 자동 복귀와 재로그인 필요 계정 전환은 `waitForInFlightRefresh`).
    CLI 전환은 다른 프로세스라 기다리지 못한다 — 그때 회전본을 버리면 라이브에 설치된 토큰이 소비된 것이라
    계보가 끊기는 알려진 한계다. (d) `ReauthClearance`는 이전 저장본의 refresh 토큰이 **빈 문자열**이고
    새 토큰이 있으면 해제한다. 그 새 토큰은 새 로그인이거나, CAS를 통과한 다른 세션의 refresh 결과다.
    어느 쪽이든 살아 있고, 다른 조직의 것인지는 (a)·(b)가 거른다. 키가 없는 경우는 여전히 모르는 것으로 본다.
    (e) 표시: Team 등급이 organizationRateLimitTier의 내부 코드명("default_raven" → "Raven")으로
    뜨던 것을 좌석형이면 조직 한도 등급을 보지 않도록 바꾸고("Team"), 좌석형 판정은 저장 판정과 같은
    `isSeatOrganization`으로 한다 — 로그인 직후 organizationType이 비어 있을 때 LoginFlow가 등록한 카드도
    seatTier의 앞 낱말로 "Team"이 된다(예전 "Team Tier 1" 표기도 "Team"으로 통일). refresh가 seatTier만 덮어쓴
    개인 구독 신원은 organizationType이 우선이라 개인 구독 등급으로 남는다. `capitalized`가 만들던 "Max 20X"를 "Max 20x"로
    고쳤다. 기존 프로필은 `Switcher.refreshTierLabels`가 시작 때 저장 스냅샷에서 다시 계산한다. 한도에
    걸린 카드는 조직·등급 줄이 카운트다운으로 바뀌어 두 카드가 닉네임 말고는 구분되지 않았으므로,
    카운트다운 뒤에 조직·등급을 붙인다.
    (f) 판정을 미루기만 하면 흔한 경우에 계보를 잃는다(리뷰 P2-3). bootstrap이 oauthAccount만 되돌린 경우
    Keychain 토큰은 활성 프로필의 것이 맞는데, 동기화가 멈춘 사이 claude가 토큰을 회전하고 사용자가 전환하면
    활성 프로필의 저장본이 소비된 토큰으로 남는다. 그래서 5분 동기화와 전환 직전 되저장은, 어긋난 라이브의
    토큰 종류가 활성 프로필 저장본의 조직 종류와 같고 같은 이메일에서 그 종류가 맞는 프로필이 **활성 하나뿐**이면
    토큰을 활성 프로필에 저장하고 신원은 그 저장본의 oauthAccount를 쓴다(`Switcher.reattributedToActive`).
    "활성 하나뿐"은 다른 프로필의 저장본 상태와 관계없이 센다 — 저장본이 빈 토큰이거나 섞였거나 조직 종류를
    모르는 프로필도 주인일 수 있는 것으로 본다. 건강한 저장본만 세면 모호한데도 활성 하나로 좁혀져, 다른
    조직의 새 토큰이 활성 프로필의 계보를 덮는다(리뷰 2회차 P2-3). reconcile은 보정하지 않는다 — 활성 마커를
    옮기지 않는 것까지가 그 경로의 몫이다.
    남는 것: 보정이 안 되는 경우(좌석형 조직이 둘 이상이거나, 토큰이 활성이 아닌 프로필의 종류)는 여전히
    판정을 미루고, 그동안 동기화가 멈추며 15분 뒤 "동기화 실패" 배너가 뜬다. 로그인 없는 blob(빈 refresh 토큰)도
    같은 카운터에 쌓인다. 배너는 사용자가 할 일을 알려 주지 못하고, 동기화가 멈춘 동안 그 결과에 기대는
    배지 라이브 확인(`recomputeBadgeLive`)과 미리 전환(`pollThreshold`)도 함께 멈춘다. 사유별 문구는 나누지 않았다.
    빈 토큰 자리를 다른 세션의 refresh가 CAS로 채웠는데 그 토큰이 **같은 종류의 다른 조직**(Team A ↔ Team B)
    것이면, 판정을 통과해 활성 프로필에 저장되고 `ReauthClearance`가 딱지까지 내린다. 등록하지 않은 같은 종류의
    조직에서 온 토큰도 종류만으로 가를 수 없어 활성 프로필에 붙을 수 있다 — 두 경우 모두 그 프로필이 비활성이
    되어 refresh될 때 (b)의 응답 대조가 잡는다. 사고 모양 그대로(활성 Max, 라이브에 Team 토큰) 업그레이드해
    Team으로 전환하면 라이브의 최신 Team 토큰은 어디에도 저장되지 않는다(보정은 활성에만 붙인다 — 비활성
    프로필에 붙이면 라이브와 그 저장본이 계보를 나눠 가져, 폴백 refresh가 라이브를 죽일 수 있다). 수정 전과
    같은 결과이고, 그 Team 카드는 재로그인이 필요할 수 있다. 앱 안의 전환이 진행 중 refresh를 기다린 뒤
    설치하기까지 사이에도 아주 짧은 틈이 남는다(checker는 MainActor 밖에서 돈다).
    남의 조직 토큰을 저장하는 것보다 판정을 미루는 쪽을 택했다(21과 같은 방향).
    교훈: (1) 두 저장소에서 따로 읽은 값을 한 레코드로 짝지을 때는 **각 저장소를 누가 언제 쓰는지**를
    먼저 확인해야 한다. 이 저장소는 "Keychain = 토큰, claude.json = 신원"을 진실의 원천으로 적어 두었지만,
    둘이 같은 로그인의 것이라는 가정은 적지 않았고 검증하지도 않았다. (2) 23이 정체를 이메일에서 조직으로
    좁히면서, 전에는 무해하던 불일치(같은 이메일의 다른 조직)가 오염이 됐다. 식별 규칙을 좁히는 변경은
    그 식별자를 **쓰는 쪽**의 일관성까지 따져야 한다. (3) 같은 이메일로 조직을 둘 이상 쓰고 claude 세션을
    여럿 띄워 두는 사용 방식이 조건이다. 13·17·20·21·23과 같은 클래스다.

25. **usage 조회의 429를 "값 없음"으로 삼켜, 제한 중인 엔드포인트를 계속 부르며 한 시간 넘게 옛 값을
    보여 줌 (실사용, 2026-09-24)** — 사용자가 "Mobius 값이 터미널에서 실시간으로 보이는 것보다 한 시간쯤
    늦다"고 보고했다. 사용량 캐시(`usageCacheV1`)의 `fetchedAt`이 두 Claude 계정 모두 70분째 멈춰 있었고,
    같은 요청을 한 번 보내 보니 `429 rate_limit_error`와 `Retry-After: 126`이 왔다. 같은 계정을 부르는
    상태줄 도구(ccstatusline)도 11:23에 제한을 받아 한 시간 동안 호출을 멈춘 상태였다. 한편 claude의
    터미널 한도 표시는 API 응답 헤더로 값을 얻어 이 제한과 무관하게 실시간이었다.
    `UsageFetcher.fetch`는 200이 아니면 조용히 nil을 돌려줬고, 네 호출부(팝오버, 5분 폴링, 한도 검증,
    후보 확인)는 모두 `try?`나 "nil이면 건너뛰기"라 429를 알 수 없었다. 그래서 팝오버를 열 때마다
    (캐시 4분이 지난 계정마다) 제한 중인 엔드포인트를 다시 불렀고, 5분 폴링은 이것을 네트워크 실패로
    세다 서킷 브레이커를 걸었다. 카드는 "N분 전 값"만 보여 이유를 알 수 없었다.
    → `UsageFetcherError.rateLimited(retryAfter:)`를 따로 던지고(`Retry-After`는 초와 HTTP 날짜 둘 다
    해석), 조회를 `AppState.fetchUsage` 한 관문으로 모아 계정별 대기 시각을 `UsageRateLimitBackoff`에
    남긴다. 네 경로 모두 조회 **전에** 그 시각을 본다: 팝오버는 그 계정을 건너뛰고(만료 토큰 refresh도
    함께 쉰다), 5분 폴링은 쉬되 서킷 브레이커 실패로 세지 않으며, 한도 검증은 트리거를 남긴 채 조회만
    쉬고(끝내 판정이 안 서면 기존 최후 폴백), 후보 확인은 그 후보를 건너뛴다. 카드는 게이지 아래에
    "조회 제한 중, N분 후 다시 조회"를 붙인다(남은 분은 올림 — 내림이면 "0분 후"가 보인다).
    조회 결과는 `UsageFetchOutcome`(성공·429·401/403·그 밖의 실패)으로 돌려받는다 — 처음에는 스냅샷이
    nil이면 대기 표를 다시 읽어 "방금 429였나"를 거꾸로 추측했는데, 그 추측은 대기 하한(`minWait`)이
    충분히 길다는 가정에 기댄다(리뷰 지적). 서킷 브레이커가 무엇을 실패로 세는지는
    `UsageFetchOutcome.countsAsPollFailure`에 두고 테스트로 고정했다.
    ★ **대기가 보류 트리거의 수명(`pendingHitVerifyTTL` 20분)을 넘으면 재시도는 한 번도 일어나지 않는다**
    (리뷰 지적). 수명 동안 조회를 쉬다가 수명이 다하면 최후 폴백으로 끝나므로, 결과를 20분 미루기만
    한다 — claude도 한도에 닿을 때 이 엔드포인트를 불러서, 429는 활성 계정이 막힌 바로 그 순간에
    몰리기 쉽다. 그래서 다시 조회할 시각이 수명 끝 이후면 최후 폴백을 바로 쓴다
    (`HitAttribution.givesUpEarlyWhileRateLimited`). 단 최후 폴백이 **그 hit을 기록할 때만** 앞당긴다.
    ★ 최후 폴백의 "최근 전환 없음" 검사는 **hit이 도착하는 순간에** 그때의 마지막 전환으로 한 번
    판정해 트리거에 담는다(`PendingHitTrigger.hitTrusted`, 리뷰 지적). 처음에는 포기하는 시각
    (now)으로 쟀는데, 트리거는 수명이나 429 대기 동안 붙들려 있으므로 전환 17초 뒤에 도착한 오귀인 hit도
    전환 5분 뒤에는 기록됐다 — 실패 기록 21의 폴백부터 있던 결함이고, 이 PR에서 이 경로를 더 자주, 더
    빨리 타게 되어 드러났다. 도착 시각만 들고 있다가 그때그때의 마지막 전환과 비교해도 안 된다 — hit이
    도착한 **뒤에** 사용자가 전환하면 차이가 음수가 되어 진짜 소진을 끝내 버린다(셀프리뷰 지적).
    모델 전용 한도를 귀속 증거로 믿을지(`trustModelScope`)도 같은 값을 쓴다 — 검증 시각으로 재면, 첫
    조회가 429로 전환 5분 뒤까지 미뤄질 때 다른 계정의 에러가 이 계정의 모델 한도로 기록된다.
    트리거를 바꾸는 규칙(새 hit, 백오프 해제)은 테스트할 수 있게 코어의 `PendingHitTrigger`로 옮겼다.
    새 창 hit은 트리거의 hit과 판정을 바꾸되, 믿을 만한 hit을 믿지 못할 hit으로 덮어쓰지는 않는다.
    `lastInconclusiveWasModelScoped`는 트리거가 바뀌어도 물려받는다 — 예전에는 새 hit이 올 때마다
    false로 돌아가, 앞당긴 폴백이 모델 한도만 걸린 계정을 계정 전체 소진으로 기록할 수 있었다(#21부터).
    그래서 전환 직후 도착한 hit은 앞당기든 수명 끝이든 기록되지 않고, 앞당기지도 않는다 — 트리거를
    붙들어 두면 그 뒤에 온 hit(전환과 무관한 신호)이 트리거의 hit을 바꿔 다음 재시도에서 곧바로
    기록된다. 일찍 버리면 그 hit이 포기 뒤 백오프에 걸린다.
    계정 단위인 이유는 제한이 토큰에 걸리기 때문이다 —
    한 계정이 막혔다고 멀쩡한 폴백의 게이지와 후보 확인까지 멈추면 안 된다. 대기 시각은 인메모리라
    앱을 다시 켜면 한 번 더 부른다(다시 429면 다시 기록된다).
    ★ **다른 클라이언트의 User-Agent를 흉내 내 제한을 피하지 않는다.** 서비스가 건 제한을 우회하는
    일이고, refresh 요청에 claude UA를 싣는 이유(형식 거부 회피, 실패 기록 14)와 성격이 다르다.
    ★ `refreshUsageIfStale`의 인증 실패 분기는 `catch UsageFetcherError.unauthorized`로 좁혔다 —
    `catch is UsageFetcherError`로 두면 오류 종류가 늘 때 429가 재인증 판정에 섞인다.
    교훈: (1) 원격 호출의 실패를 한 가지 "nil"로 뭉치면, 기다려야 하는 실패(429)와 다시 해도 되는
    실패(네트워크)를 가를 수 없어 호출자가 가장 나쁜 쪽(계속 재시도)을 택하게 된다. (2) 공유 자원의
    제한은 우리 호출만 줄여서는 안 풀린다 — 같은 계정의 다른 클라이언트가 함께 쓴다. 우리가 할 일은
    서버가 준 대기 시간을 지키고, 사용자에게 값이 멈춘 **이유**를 보여 주는 것이다.

26. **팝오버 열림을 `.onAppear` 하나로만 감지해, SDK 기록값이 바뀐 빌드에서 재조회가 멈춤 (이슈 #31, 외부
    제보 @chirichidi)** — Swift 6.4의 기본 빌드 시스템으로 만든 실행파일은 `LC_BUILD_VERSION`에 sdk 14.0
    (배포 최소 버전)이 기록된다. SwiftUI는 이 값에 따라 동작을 바꾸고, 그 빌드에서는 MenuBarExtra(.window)
    콘텐츠의 `.onAppear`가 **첫 열기에만** 왔다. 그 자리가 `refreshUsageIfStale`의 유일한 호출부라 비활성
    계정 게이지가 "N분 전 값"에 멈췄다. 제보자가 `vtool`로 sdk 값만 26.0으로 바꿔 재서명하자 고쳐지는 것으로
    원인을 분리했다. 우리 릴리스(Swift 6.2/SDK 26.0)는 영향 없었다 — Xcode를 올리는 순간 터질 문제였다.
    → (a) 팝오버 창의 `NSWindow.didBecomeKeyNotification`도 열림 신호로 받는다(`AccountListView.popoverDidOpen`,
    첫 열기의 onAppear와 겹치면 1초 안에서 합친다). (b) `make-app.sh`가 빌드 뒤 기록된 sdk가 설치된 SDK보다
    낮으면 실패한다. `--build-system native`는 sdk는 맞지만 `Bundle.module`이 빌드 폴더를 먼저 찾는다는
    제보가 있어 쓰지 않았다(`Bundle.module` 자체는 실패 기록 27로 앱에서 없앴다).
    ★ **(b)만으로는 Xcode 27만 있는 Mac에서 앱을 아예 못 만든다(2026-12-05)** — macOS 27에서 Xcode 26이
    도는지는 미확인이고, 설치된 Xcode가 27뿐이면 검사가 매번 멈춘다. → `make-app.sh`가 기록값이 낮으면 `vtool
    -set-build-version macos <minos> <설치된 SDK> -replace`로 **sdk 칸만** 바로잡고 다시 검사한다. 실제로 그
    SDK로 컴파일·링크됐으므로 틀린 기록을 고치는 것이다. minos(14.0)는 그대로라 macOS 14 이상에서 실행된다.
    서명은 그 뒤 번들 전체를 다시 하므로 vtool이 깨뜨린 링커 서명은 문제없다(`codesign --verify --strict` 통과).
    교훈: 화면이 "보일 때" 오는 SwiftUI 콜백은 링크된 SDK에 따라 의미가 바뀐다. 네트워크 조회 같은 부작용의
    유일한 트리거로 쓰지 말고, 창 수준의 신호를 함께 받아라.

27. **배포본이 영어/일본어 Mac에서 실행하자마자 크래시 — `Bundle.module`이 빌드 Mac의 절대경로에
    기대고 있었음 (이슈 #27, 외부 제보, "macOS 27에서 크래시"로 보고됨)** — SwiftPM이 만드는
    `Bundle.module` 접근자는 툴체인마다 찾는 곳이 다르다. v0.5.5 릴리스(Swift 6.2)의 접근자는
    `<앱>.app/Mobius_MobiusApp.bundle`(번들 **최상위**)과 **빌드한 Mac의 `.build` 절대경로**(바이너리에
    문자열로 박힘 — `strings`로 확인) 두 곳만 보고, 둘 다 없으면 `fatalError`한다. `make-app.sh`는 번들을
    `Contents/Resources`에 넣으므로(최상위는 codesign이 거부) 첫 후보는 늘 없고, 두 번째는 개발 Mac에만
    있다. 게다가 `L10n.bundle()`은 ko면 번들 조회를 건너뛰어 한국어 사용자·개발자는 이 코드를 아예
    안 밟는다 → 다국어 도입(2026-07-11)부터 en/ja 사용자는 다른 Mac에서 첫 `loc()` 호출에 크래시.
    OS 버전과 무관하다(제보 제목의 macOS 27은 우연). 7/16 후원 QR 크래시도 같은 원인이다.
    재현(2026-12-05): v0.5.5 DMG의 앱을 `sandbox-exec`로 빌드 경로 읽기를 막고 `MOBIUS_HOME`을 임시
    폴더로, `-appLanguage en`으로 실행 + 깨진 accounts.json으로 시작 시 `loc()`를 강제 →
    `Fatal error: could not load resource bundle: from …/Mobius.app/Mobius_MobiusApp.bundle or
    /Users/…/.build/…/release/Mobius_MobiusApp.bundle`. ko는 생존. 수정본은 en·ko 모두 생존.
    (빈 홈에서는 팝오버를 열기 전까지 `loc()`가 안 불려 재현되지 않는다 — 실사용자는 계정이 있어 바로 밟는다.)
    → `L10n.resourceBundle`이 `Bundle.main.resourceURL`(앱)·`bundleURL`(swift run)에서 직접 찾고, 없으면
    nil = 한국어 원문 폴백(크래시 대신 미번역). `make-app.sh`는 `Sources`에 `Bundle.module` 사용(주석
    제외)이 있으면 빌드를 거부한다. Swift 6.4의 접근자(디버그 빌드에서 확인)는 `Bundle.main.resourceURL`을
    먼저 보지만, 릴리스 툴체인이 바뀔 때마다 이 차이에 운을 맡기지 않으려고 접근자 자체를 쓰지 않는다.
    교훈: (1) **개발 Mac에서만 존재하는 경로에 기대는 폴백은 테스트를 전부 초록불로 만든다** — 배포
    바이너리에 `strings`로 로컬 경로가 박혀 있지 않은지 확인하라. (2) 언어·지역 같은 사용자 설정이 분기
    조건이면 개발자 설정(ko)에선 안 도는 경로가 생긴다 — 13·17·20·21·23과 같은 "사용자 구성이 조건인
    버그". (3) 원인 미규명 크래시를 "그 기능을 빼서" 덮으면 같은 원인이 다른 호출부에 남는다 — 7/16에
    `Bundle.module` 자체를 의심했어야 했다.

## QA / 진행 상황

- `docs/qa/m1-checklist.md` 수동 QA: 2·3·6·7·9·10 완료(2026-07-11). 남은 항목: 1·4·5·8.
- 세션 유지 실측 완료: 실행 중 claude 세션은 전환 왕복에도 무중단.
  ★ **[정정 2026-08-15] "새 계정 적용은 세션 재시작 필요"는 틀렸다 — 다음 입력(턴)부터 적용된다.**
  실행 중 claude 세션은 **턴마다 자격증명을 다시 읽는다**(사용자 실사용 확인,
  **claude 2.1.232/2.1.233 기준** — 이 저장소의 다른 실측처럼 버전을 못 박아 둔다. 후일
  동작이 바뀌면 어느 버전부터인지 대조할 수 있게). 이전 계정이 쓰이는 구간은 **전환 시점에
  이미 진행 중이던 한 턴**뿐이다. 원래 QA(2026-07-11)에서 *측정된
  것은 "무중단으로 계속 동작"뿐*이고, "이미 로드한 자격증명을 쓰므로 재시작 필요"는 그 옆에
  붙은 **추측**이었는데 README·알림 문구까지 전파됐다(실패 기록 4b와 같은 클래스 —
  관찰에 붙인 설명을 관찰로 착각). 오히려 그 실측이 반증이었다: 왕복에 **자동** 전환(=소진 때문에
  일어남)이 포함됐는데 무중단이었다면, 소진된 옛 토큰을 계속 쓰지 않았다는 뜻이다.
  → 정정 반영: README/README.en '알아두면 좋은 제약', 전환 알림 문구(AppState.apply).
  ★ **설계 파급(이슈 #19)**: 이 사실 때문에 "전환 전 세션 파일 격리"(Codex의 CodexStatusRouter
  방식)를 **Claude에 그대로 쓸 수 없다** — 전환 전부터 열려 있던 세션을 계속 쓰는 것이 정상
  경로라, 그 파일의 이후 hit은 **새 계정의 진짜 소진일 수 있다**. 격리하면 진짜 소진을 놓쳐
  "멀쩡한데 전환 안 됨"이 반대 방향으로 재발한다. Codex는 실행 중 세션이 시작 시점 토큰을
  계속 쓰므로(클로버 기록 참조) 격리가 유효하다 — **두 프로바이더의 전제가 다르다.**
- needsReauth 자동 감지 배선됨(2026-07-11): usage 조회 401/403 + **expiresAt(13자리
  epoch ms, 실측)이 아직 유효할 때만** 마킹(만료 토큰 401은 오탐이라 제외), 200이면 자가 해제.
  복구는 카드 '다시 로그인' 버튼 → 기존 로그인 플로우 재사용(같은 이메일 = 토큰 갱신+해제).
  세션 로그 기반 인증 에러 감지는 실측 포맷 확보 전이라 미구현(후속). **Claude 전용** —
  Codex는 재로그인 감지 경로가 아직 없다(카드 '다시 로그인'도 미노출).
  ★ **활성 계정도 자연 만료 401은 오탐이다**(이슈 #4, 2026-07-14): claude는 세션이 돌 때만
  라이브 토큰을 갱신하므로, 잠자기 등으로 한동안 안 돌면 라이브 access 토큰이 만료된 채
  남는다 → 아침 첫 팝오버 401 → 활성 오마킹 → 엔진이 needsReauth만으로 멀쩡한 주계정을
  밀어내 폴백 전환(v0.1.7부터 존재). 활성은 **refresh 토큰까지 시간 만료일 때만** 마킹
  (UsageFetcher.shouldMarkReauthAfterAuthError — claude가 못 살리는 경우만 진짜 죽음).
  단 라이브 blob에는 refreshTokenExpiresAt가 없어 이 분기는 안전망일 뿐 = 활성의 만료
  401은 사실상 절대 마킹 안 함. 진짜 폐기는 access 유효+401(즉시), 또는 비활성이 된 뒤
  폴백 refresh 기계(invalid_grant)가 잡는다 — 지연 감지를 오탐 제거와 맞바꾼 결정.
  ★ **그 지연 감지의 실제 대가가 터짐 → 연속 401 누적 신호 추가(2026-07-20)**: 활성 flosdor의
  라이브 로그인이 죽었는데(CLI가 `Login expired`) 앱은 14시간 동안 완전히 침묵했다. 실측 근거는
  usage 캐시(`usageCacheV1`)의 fetchedAt — flosdor 08:54:43 vs 같은 팝오버에서 갱신된 fore.st
  22:52:13. 즉 **매 팝오버마다 401을 받고 `catch`로 조용히 버렸고, 게이지는 마지막 성공
  스냅샷(5시간 1%)에 얼어붙어 정상처럼 보였다**(리셋 카운트다운만 실시간 계산돼 살아 보임).
  마킹이 안 된 이유: claude가 refresh에 실패하면 라이브 access가 만료된 채 남고 라이브 blob엔
  refreshTokenExpiresAt가 없어 shouldMarkReauthAfterAuthError의 두 조건이 모두 false.
  원인 규명 — accounts.json mtime(7/17)으로 **그 이후 전환 없음**, Desktop 프로필 무변동·미실행,
  활성은 모든 refresh 경로에서 제외(check 첫 guard/proactive 스윕/usage stale) → Mobius의 토큰
  회전 흔적 없음. → `AuthSuspicion` **재설계(2026-07-21, 연속-401 카운터 폐기)**: 배지는
  이제 **상태를 세지 않고** 매 평가마다 순수 재계산한다 — **Claude 세션 로그에 10분 내 활동이
  있고(SessionLogWatcher lastActivity) AND 라이브 access 토큰이 10분 넘게 만료**면 카드에 주황
  '인증 확인 필요' 배지 + '다시 로그인'. "세션은 도는데 로그인이 죽었다"를 직접 포착하므로
  (밤새/CLI 미실행이면 활동이 없어 안 뜬다), 팝오버 401을 세던 구 방식의 오탐(오프라인 몇 번)과
  과소검출을 한 번에 없앤다. 판정은 **cheap-first**: 세션 활동+캐시 만료를 먼저 값싸게 보고,
  통과할 때만 라이브값으로 confirmed 확인 — 라이브 검사는 **5분 창당 1회로 배지·임계값 폴이
  공유**(아래 5분 라이브싱크 통합; confirmed도 방금 싱크된 같은 스냅샷을 읽는 신선도 단언일 뿐
  독립 2차 읽기 아님). **영속은 알림 중복 방지용 id 셋(`authSuspectNotifiedV1`) 하나뿐** —
  판정 자체는 무상태라 재시작 후 ghost 배지가 없고, 이 셋은 "이미 알린 계정"만 기억해 재실행마다
  재알림하지 않게 쓴다(회복 시 id 제거 → 재발하면 다시 1회 알림). 구 카운터 키(`authFailuresV1`)는
  시작 시 1회 삭제. ★ **이 신호를 needsReauth로 승격 금지** —
  AutoSwitchEngine이 needsReauth를 폴백 후보 제외(:39)·주계정 강등(:93)에 쓰므로 추측성
  신호를 넣으면 이슈 #4(멀쩡한 주계정 밀어내기)가 재발한다. 표시 전용이라 오탐이 나도 전환은
  안 건드린다. 같이 고침: **stale 게이지 표시**(`AccountCardView.usageStaleAfter` 15분 —
  4분 캐시 + 10분 재시도 쿨다운을 감안한 여유값) — 기준 시각이 오래된 스냅샷은 게이지를
  50% 흐리게 + "N시간 전 값" 캡션. 실패인지 단순 미갱신인지는 **단정하지 않는다**(Codex는
  "그동안 codex를 안 썼다"는 뜻이기도 하다) — 기준 시각만 밝히고 판단은 사용자에게 맡긴다.
  ★ 얼어붙은 게이지가 특히 위험했던 이유: **초기화 카운트다운은 resets_at으로 실시간
  계산돼** 낡은 스냅샷도 살아 있는 것처럼 보인다("초기화 6일 9시간 후").
- **임계값 선제 알림/전환 (advisory) 구현됨(2026-07-21, 옵트인, 기본 꺼짐; 2026-07-24 실험실
  → 정식 승격 — 설정 > 설치 현황 > Claude 탭 '자동 전환'의 하위 옵션으로 이동. 키
  (advisorySwitchEnabled/advisoryThresholdPercent)·기본값 불변, 여전히 옵트인 — 켜면 5분
  폴링이 생기는 기능이라 기본 켬으로 바꾸지 않았다. 실험실에는 멀티 Mac 동기화만 남음.
  ★ 같은 날 UX 확정(사용자 결정): **부모 '자동 전환'(Claude) off면 미리 전환도 강제 off 표시
  + disabled** — 구 "표시만" 모드(f22)와 주황 의존성 콜아웃 삭제. 저장값은 보존해 부모 재켬
  시 이전 선택 복귀. 동작 게이트는 AppState.advisoryEffectivelyEnabled(폴링·pill 정리 공용,
  부모 off면 잔여 advisory pill도 다음 틱에 정리). 행 UI 최종형(반복 5회, 사용자 확정):
  **자동 전환+캡션 ─Divider─ 미리 전환(하위 뎁스 labsIndent, 부모 켰을 때만 노출)
  ─Divider─ 계정 박스**
  — 행은 "기능명 ⓘ … [90%▾ 켰을 때만] [토글]", Desktop 토글 행들과 같은 infoButton 패턴.
  교훈 둘: ① 컨트롤 행 사이에 데이터 박스가 끼면(자동 전환/박스/미리 전환 샌드위치) 소속
  없는 줄이 된다 — 토글들은 붙이고 리스트는 구분선 아래 자기 구역으로. 들여쓰기는 자식이
  **캡션 없는 한 줄일 때만** 깔끔하다(캡션 달린 토글 행을 들여쓰면 왼쪽 시작점이 어긋나
  '삐뚤어짐'으로 읽힘 — 초기 반복의 실패 원인). ② **`Toggle("", …)`+labelsHidden 금지** — AX role이
  switch가 아닌 toggle button으로 잡히고 클릭에도 무반응(실측). 라벨-클로저형
  `Toggle(isOn:){ HStack{…} }`로 구성할 것(라벨 안 ⓘ·픽커도 개별 클릭을 받는다))**: 활성 Claude
  계정의 5시간 usage가 임계값(기본 90, 50~95 step 5)에 도달하면 **카드에만** 노랑 '한도 근접'
  pill을 띄우고(소진 아님 — isLimited/메뉴바/CLI는 이 신호를 절대 안 본다), 여유 있는 폴백이
  있으면 자동으로 미리 전환한다. 알림 문구는 소진 표현 금지("미리 전환했어요"). ★ **진실의
  분리(Option B)**: advisory는 `AccountProfile`의 **별도 옵셔널 필드**(`AdvisoryRecord`)라
  rate-limit 레코드와 물리적으로 분리 — 소비자(카드 UI + 엔진 advisory 경로)만 읽어 소진 신호에
  절대 안 샌다. 새 전환 사유 `thresholdAdvisory`(자동 전환 플래그를 activeExhausted와 동일하게
  세움). ★ **지속 스키마에 두 필드 추가**(`advisory`, `pinnedAt`) — Models.swift의 관대한
  `init(from:)`가 `decodeIfPresent(...) ?? nil`로 구파일을 읽는다(실패 기록 13 재발 방지 —
  compat 테스트로 게이트). **읽기 실패가 아니라 쓰기 누락**은 정반대 방향으로 안전하다: **구
  바이너리가 이 파일을 저장하면 합성 인코더가 두 새 필드를 조용히 생략**하지만, 그건 그냥 advisory=nil
  로 되돌아가는 것(양성·자가치유) — 실패 기록 13은 *디코드* 실패로 계정 전체가 빈 스토어에
  덮어써진 사건이라 클래스가 다르다. ★ **비용 절감 — 5분 라이브싱크 통합**: 배지 라이브 절반과
  임계값 폴이 **같은 5분 활성-스냅샷-싱크 1회**를 공유한다(Switcher의 sync가 이제 fresh write
  여부를 Bool로 정직 반환 → 두 소비자가 Keychain 재호출 없이 로컬 스토어를 읽음). 5분 창당
  활성 계정 라이브 자격증명 subprocess는 3회가 아니라 **최대 1회**. ★ **히스테리시스 5포인트
  밴드**: set=임계값 이상, clear=임계값-5 이하 — 경계에서 사용률이 오르내려도 pill이 깜빡이거나
  알림·백오프가 매 dip마다 리셋되지 않는다. ★ **쿨다운 게이트 후보 refresh**: 폴백 후보는 저장
  토큰으로 먼저 확인(candidateProbeAction), **저장 토큰이 이미 만료 + 계정별 쿨다운 경과일 때만**
  네트워크 refresh로 에스컬레이션(기존 preflight/proactive와 같은 검증 경로 재사용) — 건강한
  폴백 토큰을 24배 빠른 주기로 회전시켜 bricking하는 것 방지. ★ **last-advised resetsAt 맵의
  읽기-전-쓰기 순서(로드-베어링)**: pollThreshold는 이 창 알림 여부(alreadyAdvised)를 맵의 **직전
  값**을 로컬로 캡처해 계산하고, 이번 폴 값은 **엔진 호출·결정 적용 이후에만** 맵에 쓴다. 쓰기를
  먼저 하면 비교가 항상 같아져 토글-off 알림이 영구히 삼켜진다(AC7). 순서: capture-local →
  compute-flag → call-engine → write-map. ★ **연속 싱크 실패 배지 = 활성 Claude 프로필 게이트**:
  refreshActiveSnapshotIfStable가 false를 반환해도 **활성 Claude 프로필이 등록돼 있을 때만** 카운터를
  올린다 — Codex-only 풀이나 adopt 대기 상태는 첫 guard에서 상시 false라, 게이트 없으면 멀쩡한
  Codex 사용자에게 매 세션 푸터 배너가 뜬다(false-positive 방지). 3회 연속 진짜 실패면 기존 5분 TTL
  푸터 배너. **AppState는 XCTest 타깃 없음** — MobiusCore 순수 함수로 결정 로직을 밀어 넣고(모델·
  엔진·스위처·배지·세션워처 테스트) 오케스트레이션은 리뷰+수동 QA로 검증.
  ★ **후속(2026-07-21, 리뷰 중 사용자 요청)**: ① **사용량 폴 서킷 브레이커** — 활성 계정
  사용량 조회가 **3연속 실패(네트워크/타임아웃/5xx)** 하면 배경 폴을 멈춘다(`UsagePollBreaker`
  순수 함수 + 테스트). 네트워크 이상 중엔 미리 전환 자체가 무의미하므로 낭비만 줄인다. 성공 시
  카운터 0, 재개는 **팝오버 열기(refreshUsageIfStale)/앱 재시작**만(인메모리, 알림 없음).
  ② **실험실 UI 문구/레이아웃 정리** — 기능명을 '미리 알림'→**'한도 차기 전 미리 전환'**(전환이
  헤드라인, 알림 아님). 상단 '자동 전환'이 꺼져 있으면 **조건부 주황 콜아웃**으로 "지금은 표시만"
  안내(콜아웃 인플레이션 방지 — 항상 띄우지 않고 문제되는 순간에만). 하위 설정(전환 기준)·동기화
  항목은 **2-depth 들여쓰기**(`SettingsView.labsIndent` 공용). ③ **실험실 전용 탭 제거** —
  설치 현황의 `settingsProviderTab`이 실험실도 공유 스코프(구 `labsProviderTab` 삭제). '꺼도
  100% 차면 평소처럼 전환'을 굵게 강조해 "끄면 자동 전환 못 받나?" 오해 방지.
- **Codex 지원 구현됨(2026-07-12, A안: 기존 개념 확장 + 프로바이더 어댑터)**:
  프로바이더별 풀(AccountsFile v2 — 구 v1 파일은 Claude 풀로 무손실 흡수, 저장은 첫 변경 때
  v2로 전환), Codex 어댑터/파서/감시, 앱 섹션 UI + CLI `--provider`, 유닛/통합 테스트 92개 green.
  계정 등록은 adopt 방식: `codex logout && codex login`하면 앱 틱이 자동 등록.
  **남은 게이트**: ① auth.json 스왑 실험(실행 중 codex 세션 없는 조용한 시점에 이동→status→복원)
  — 전환 E2E 전 필수, ② 실소진 이벤트 미관찰(rate_limit_reached_type 값 형태 — 첫 실소진 때
  fixture 확보해 파서 테스트 보강), ③ 2번째 codex 계정 등록 후 실전환 검증.
  ★ **혼합 버전 주의**: v2 accounts.json을 구버전 앱/CLI가 읽으면 활성 계정이 없어 보이고,
  구버전 UI에서 codex 프로필을 claude 경로로 전환할 수 있다(자격증명 오염 위험) —
  **새 코드로 변경(mutation)하기 전에 /Applications/Mobius.app과 CLI를 새 빌드로 교체할 것.**
- **PR #3 후속(2026-07-15)**: ① 프로바이더 키 딕셔너리(activeByProvider 등)는 **[String:]
  객체로 명시 인코딩** — Provider 키 그대로면 Swift Codable이 배열(["claude", …])로 저장한다
  (CodingKeyRepresentable 미채택, 실측). 디코딩은 관대하게: **모르는 프로바이더 키는 스킵**
  (미래 프로바이더 추가 후 다운그레이드 시 unknown raw value 하나가 파일 전체 디코드 실패
  → corrupt 백업+빈 스토어로 번지는 실패 기록 13 클래스 예방), 초기 v2의 배열 형태도 읽기
  지원(Models.decodeProviderMap). 단 per-account `provider` 필드는 여전히 unknown이면 디코드
  실패한다 — 새 프로바이더 추가 시 별도 마이그레이션 설계 필요. ② healMisassignedProviders를
  CLI makeContext에도 적용(앱과 동일 — 복구 시 stderr 경고). ③ README.en `mobius auto`
  "both if omitted" 오기 정정(미지정 시 Claude만).
- **팝오버 리디자인(2026-07-15, 사용자 피드백)**: 필 세그먼트 탭 전체/Claude/Codex —
  마지막 선택은 AppStorage `providerTab`으로 재시작 후에도 유지. 전체 탭은 풀 섹션+타이틀,
  풀 탭은 타이틀 없이 그 풀만 + 풀별 자동 전환 토글(구 헤더 토글의 귀환) + 계정 추가
  (Claude 탭=브라우저 로그인, Codex 탭=CLI 안내 팝오버, 전체 탭=선택 팝오버). 카드 시각
  위계: fallback 카드는 양쪽 8pt 들여 가운데 정렬(12pt는 수축감 커서 축소) — 행 안 스타일 변경이라 이슈 #5(List
  멤버십 불변)와 무관. ★ macOS List(NSTableView)는 행 콘텐츠에 **좌 7pt·우 9pt 자체 여백을
  비대칭으로** 얹어 카드가 List 밖 요소보다 좁고 어긋나 보인다(픽셀 실측) — 음수 패딩으로
  상쇄했고, 세로 스크롤바 거터는 `scrollDisabled(true)`로 제거(풀 List는 높이=내용이라 스크롤
  불필요). 푸터 에러 배너는 5분 TTL로 tick이 자동 소거.
  후속 다듬기(같은 날): 탭 바 100% 폭(3등분), 자동 전환 토글은 헤더 오른쪽(구 전역 토글
  자리 — 풀 탭에서만 표시, 전체 탭은 섹션 헤더의 미니 토글이 담당), 필 세그먼트는 공용
  `PillPicker`로 추출. 설정 '설치 현황'도 같은 필 탭(Claude/Codex, `settingsProviderTab`
  유지)으로 분리하고 **Desktop 동시 전환 토글 2종을 실험실 → Claude 탭으로 이동**(Claude
  전용 기능이라 제자리). mobius CLI는 설치 현황 헤더 카드(탭과 분리된 Section), 실험실도
  Claude/Codex 탭(`labsProviderTab`) — 멀티 Mac 동기화는 Claude 탭 하위(Codex 미지원 안내).
  List 높이는 행별 **런타임 실측**(rowHeights, GeometryReader)으로 잡고
  `AccountCardView.estimatedHeight`는 첫 프레임 초기값으로만 쓴다 — scrollDisabled List라
  과소추정이 잘림으로 이어지던 클래스를 제거(리뷰 반영). CLI heal은 변경 명령
  (switch/capture/auto)에서만 실행(list/status는 스킵 — 리뷰 반영).
  ★ **계정이 있는 풀이 하나뿐이면 탭 바도 섹션 헤더도 없다(2026-08-15, PR #9 후속)** —
  탭은 고를 것이 없고 풀 이름 줄은 구분할 대상이 없어 군더더기다(사용자 피드백). 그 풀의
  자동 전환 토글만 **맨 위 타이틀 줄 오른쪽**으로 올라간다(`headerToggleProvider`가
  `tab.provider ?? 유일한 풀`을 반환 — Codex 단독이면 "Codex CLI 자동 전환"). 토글은
  늘 한 곳에만: 풀이 둘 이상인 전체 탭에서만 섹션 헤더의 미니 토글이 담당한다.
  계정이 0개면 이 분기 전에 온보딩 화면으로 빠져 탭·토글 모두 없다(기존 동작).
  PR #9의 "탭 자리에 섹션 헤더를 남겨 레이아웃 유지" 규칙은 이 변경으로 폐기 —
  줄이 사라져 팝오버가 그만큼 짧아지는 게 의도다.
- **설정 UI 재구성 + 자동 전환 풀별 분리(2026-07-12,
  `docs/design/settings-ui-restructure-prep.md` R1~R6 구현)**: autoSwitchEnabled(전역) →
  `autoSwitchByProvider`(풀별, 구 키는 디코드 시 양쪽 풀 적용 + encode 시 Claude 값 병행
  기록), 엔진/스토어/CLI(`mobius auto --provider`, 미지정 시 Claude=기존 동작 보존)/앱 전부 풀별 배선.
  설정 Form: 일반(언어/자동시작/게이지/mobius CLI pill 행) → 설치 현황(Claude·Codex CLI
  블록에 자동 전환 토글 + 등록 계정 요약 + 계정 추가) → 실험실(Desktop 토글 2개
  + 멀티 Mac 동기화 — 단일 experimental 섹션으로 통합) → 업데이트.
  메뉴바: 헤더 전역 토글·info popover·footer 계정 추가 제거(설정으로 일원화), ⚙/전원 히트
  타깃 28pt. 용어 '자동 fallback' → '자동 전환'(계정 역할명 primary/fallback은 유지).
  테스트 103개 green.
- **P3(monthly spend limit) 오탐 수정(2026-07-13)**: 이 이벤트는 extra usage 크레딧
  월 한도라 플랜 창이 여유여도 뜬다(실측 — 24h 폴백 기록이 멀쩡한 계정 3개를 하루 종일
  소진으로 오표시). 창 소진과 겹치면 이 메시지가 P1/P2를 가리므로(사용자 확인),
  파서는 `RateLimitHit.kind=monthlySpend`로 구분만 하고 앱이 usage로 5h/주간을 교차
  확인해 진짜 소진만 실제 리셋 시각으로 기록(`UsageSnapshot.exhaustionHit` — Codex와
  동일 의미론). 정정 기록: `docs/spike/rate-limit-format.md`.
  ★ **[정정 2026-07-14] P3 = extra-usage(크레딧) 월 지출 한도 — 표시 우선순위 override** —
  사용자 정정: 프리미엄(Fable)은 **자기 별도 한도**로 막히고, extra-usage 한도가 차면 그 메시지가
  실제 원인(Fable·다른 한도)을 **가리는 override**로 뜬다(Fable 전용 아님). 따라서 P3 문구는
  "무엇이 막혔는지"의 신뢰 신호가 아니다 → `applyVerifiedExhaustion`은 usage로 5h/주간 창을
  교차확인해 **진짜 창 소진만 기록하고 창 여유면 무시**(교차확인은 활성 계정 라이브 토큰 사용).
  프리미엄 유지 전환은 P3가 아니라 **모델 스코프 한도(usage scopedLimits/Fable) 소진**을 신뢰
  신호로 삼는 별도 후속. (앞서 'P3=프리미엄 한도'로 오판해 비핀 전환을 넣었다가 이 정정으로 되돌림.)
- ★ **Bundle.module 번들 리소스가 다른 Mac의 릴리즈 빌드에서 크래시 보고(2026-07-16)** — v0.3.0
  후원 QR(SwiftPM `.copy` 리소스 + `Bundle.module.url`)이 개발 Mac에선 정상이었으나 타 Mac에서
  버튼 클릭 시 크래시. 당시 원인 미규명으로 리소스 로딩을 제거해 넘겼다 → **원인은 실패 기록 27**
  (같은 `Bundle.module`이 L10n에 남아 영어/일본어 사용자 실행 즉시 크래시로 재발). 앱에서
  `Bundle.module`은 쓰지 않는다(make-app.sh가 거부) — 리소스는 `L10n.resourceBundle`처럼 찾는다.
- 후속 후보: accounts.json 파일 락, 세션 로그 기반 인증 에러 감지, Codex 재로그인 감지,
  usage `limits[]`의 모델 스코프 주간 한도(weekly_scoped) 게이지 노출.
- **모델 전용 한도(weekly_scoped/Fable) 처리(이슈 #19 PR에 포함, 2026-08-15)**: 계정 한도와
  **다른 개념**으로 분리됐다 — `isLimited`(계정 자체) vs `isModelLimited`(그 모델만).
  자동 전환은 모델 한도로도 일어나지만(핀 존중), 그 기록이 계정을 폴백 후보에서 지우지는
  않는다. 알림·CLI 라벨·전환 사유도 계정 소진과 분리(`notifyModelLimitedOnly`,
  `SwitchReason.modelExhausted`). 모델 한도 100%는 **며칠 가는 상태**라 익명 hit의 귀속
  증거로는 약해서, **마지막 전환 이후 5분이 지났을 때만** 증거로 쓴다
  (`HitAttribution.modelScopeTrustWindow` — 오귀인은 전환 직후에만 생긴다).
  ★ **남은 한계(의식적 선택)**: `RateLimitInfo` 슬롯이 **하나뿐**이라 계정 한도와 모델 한도가
  공존하지 못한다 — 모델 한도가 있는 계정의 5시간 창이 소진되면 계정 기록이 모델 기록을
  덮어쓰고, 5시간 창이 풀리면 모델 한도는 잊힌 상태가 된다(다음 hit에서 재발견). 자가치유
  되지만 전환 사이클 한 번을 헛돌고 그 사이 CLI 라벨이 틀린다. 제대로 하려면 두 기록을
  **별도 필드**로 두고(하위호환 디코딩 필수 — 실패 기록 13) isLimited/isModelLimited/카드/
  CLI를 함께 고쳐야 한다. 남은 후속: 이 분리 + **모델별 게이지 노출**(카드에 weekly_scoped 표시).
- 2차 프로젝트(합의): 멀티 PC ~/.claude 세션 동기화 — 자격증명 제외, 별도 스펙.
