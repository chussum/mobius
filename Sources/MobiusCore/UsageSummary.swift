import Foundation

extension UsageSnapshot {
    /// CLI `list --usage` 표시용 — 계정 창(5시간, 주간)의 사용률과 리셋 시각(남은 시간 + 절대 시각).
    /// 창 이름은 앱 카드(`AccountCardView.gauges`의 "5시간"/"주간")와 맞춘다.
    /// 모델 전용 한도(`scopedLimits`)는 일부러 싣지 않는다 — 계정 창과 구분되는 별개 한도다.
    /// ★ 값이 없는 창은 줄째 숨긴다 — 앱 카드도 `fiveHourPercent`가 nil이면 그 게이지를 그리지 않는다.
    ///   "?"로 찍으면 조회가 고장 난 것처럼 읽힌다(실측 2026-12-05: 활성 계정의 five_hour가 비어서 왔다).
    ///   두 창이 다 없으면(모델 전용 한도만 온 응답) 아무 줄도 없으면 조회가 안 된 것처럼 보이므로 한 줄로 밝힌다.
    public func summaryLines(now: Date, timeZone: TimeZone = .current) -> [String] {
        let rows = [("5시간", fiveHourPercent, fiveHourResetsAt), ("주간", sevenDayPercent, sevenDayResetsAt)]
            .compactMap { label, pct, reset in
                pct.map { Self.summaryRow(label, $0, reset, now: now, timeZone: timeZone) }
            }
        return rows.isEmpty ? ["사용량: 표시할 5시간, 주간 값 없음"] : rows
    }

    static func summaryRow(_ label: String, _ percent: Double, _ resetsAt: Date?,
                           now: Date, timeZone: TimeZone) -> String {
        // 내림한다 - 반올림하면 99.6%가 "100%"로 보여 아직 남은 창이 소진된 것처럼 읽힌다.
        "\(label) \(Int(percent.rounded(.down)))%  리셋 \(resetText(resetsAt, now: now, timeZone: timeZone))"
    }

    /// "4시간 22분 후 (18:30)" / "5일 1시간 52분 후 (10/28 16:00)". 시각이 없거나 이미 지났으면 "-".
    /// 리셋이 `now`와 같은 날(그 시간대 달력 기준)이 아니면 날짜를 붙인다 - 23:00에 본 "03:00"이 오늘인지 내일인지 갈리게.
    /// ★ 일 단위여도 분까지 적는다 — 절대 시각과 대조할 때 어긋나 보이지 않게.
    static func resetText(_ date: Date?, now: Date, timeZone: TimeZone) -> String {
        guard let raw = date, raw > now else { return "-" }
        // 분 단위로 반올림한다 - API는 리셋 시각을 "07:59:59.8"처럼 정각 직전으로 줄 때가 있어(실패 기록 21,
        // 실측 2026-12-05), 초를 버리면 같은 리셋이 실행할 때마다 "08:00"과 "07:59"를 오간다.
        let date = Date(timeIntervalSinceReferenceDate: (raw.timeIntervalSinceReferenceDate / 60).rounded() * 60)
        // 남은 시간도 가장 가까운 분으로 — 내림하면 반올림한 절대 시각과 1분씩 어긋난다.
        let mins = Int((raw.timeIntervalSince(now) / 60).rounded())
        let days = mins / 1440, rem = mins % 1440
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        f.dateFormat = cal.isDate(date, inSameDayAs: now) ? "HH:mm" : "MM/dd HH:mm"
        let remaining = "\(rem / 60)시간 \(rem % 60)분"
        return "\(days > 0 ? "\(days)일 " : "")\(remaining) 후 (\(f.string(from: date)))"
    }
}

/// CLI `list --usage`가 한 계정을 조회할지, 어떤 토큰으로 할지. 앱 프로세스 밖이라 refresh도 대기 표도 없으므로
/// 보내 봐야 소용없는 요청(만료 토큰, 다른 조직 토큰)은 보내지 않고 이유만 적는다.
public enum UsageQueryPlan: Equatable, Sendable {
    case fetch(Data)
    case skip(UsageQuerySkip)
}

public enum UsageQuerySkip: Equatable, Sendable {
    /// 쓸 수 있는 라이브도 저장 스냅샷도 없다.
    case noCredentials
    /// 저장 스냅샷의 토큰과 신원이 서로 다른 조직 종류를 가리킨다(실패 기록 24). 조회하면 다른 조직의
    /// 사용량이 이 계정 이름 아래 찍힌다. 활성 계정은 `FallbackAuthChecker`가 검사하지 않아 needsReauth로
    /// 걸러지지 않으므로 여기서 막아야 한다.
    case mixedSnapshot
    /// 저장 access 토큰이 이미 만료됐다. 보내면 401만 받고 같은 계정의 조회 제한도 깎는다(실패 기록 25).
    case expiredStoredToken
}

/// 조회에 쓸 자격증명의 출처. 앱(`AppState.usageQueryBlob`)과 CLI(`UsageQueryPlan.make`)가 같은 규칙을 쓴다.
public enum UsageQuerySource: Equatable, Sendable {
    case live(Data)
    case stored(Data)
    case skip(UsageQuerySkip)

    /// - Parameters:
    ///   - live: 활성 계정이고 라이브 열쇠(이메일+조직)가 이 프로필과 맞을 때만 호출자가 넘기는 라이브 스냅샷.
    ///     넘겨도 `liveSnapshotVerdict == .storable`이 아니면 쓰지 않는다 — 열쇠가 맞아도 Keychain 토큰은
    ///     다른 조직 것일 수 있다(실패 기록 24).
    ///   - stored: 이 프로필의 저장 스냅샷. 토큰과 신원이 다른 조직 종류를 가리키면 쓰지 않는다 — 그 토큰으로
    ///     조회하면 다른 조직의 사용량이 이 계정에 기록된다. 활성 계정은 `FallbackAuthChecker`가 검사하지 않아
    ///     needsReauth로 걸러지지 않으므로 여기서 막아야 한다.
    /// 만료는 보지 않는다 — 앱은 만료된 비활성 토큰을 refresh한 뒤 조회하고, CLI는 `UsageQueryPlan.make`가 본다.
    ///   ★ `stored`는 라이브를 못 쓸 때만 읽는다(autoclosure). 저장 secret 파일이 없으면 `AccountStore.secret`이
    ///     구버전 Keychain 항목을 찾아 읽으므로, 매번 미리 읽으면 승인창 위험이 있는 접근을 쓸데없이 하게 된다
    ///     (실패 기록 3·3b).
    public static func choose(live: CredentialsSnapshot?,
                              stored: @autoclosure () -> CredentialsSnapshot?) -> UsageQuerySource {
        if let live, ClaudeConfigIO.liveSnapshotVerdict(live) == .storable { return .live(live.keychainBlob) }
        guard let stored = stored() else { return .skip(.noCredentials) }
        if ClaudeConfigIO.liveSnapshotVerdict(stored) == .organizationMismatch { return .skip(.mixedSnapshot) }
        return .stored(stored.keychainBlob)
    }

    /// 조회할 blob. 건너뛰어야 하면 nil.
    public var blob: Data? {
        switch self {
        case .live(let d), .stored(let d): return d
        case .skip: return nil
        }
    }
}

extension UsageQueryPlan {
    /// CLI용: `UsageQuerySource.choose`에 더해, 저장 스냅샷이면 **활성 여부와 관계없이** access 토큰 만료를 본다
    /// — 활성 계정도 라이브를 못 쓰면 저장본으로 온다. CLI는 refresh하지 않으므로 만료 토큰은 보내 봐야 401이다.
    /// 라이브는 claude가 직접 갱신하므로 만료를 보지 않는다(만료면 401로 드러나고 활성 계정 안내가 붙는다).
    public static func make(live: CredentialsSnapshot?, stored: @autoclosure () -> CredentialsSnapshot?,
                            now: Date) -> UsageQueryPlan {
        switch UsageQuerySource.choose(live: live, stored: stored()) {
        case .live(let blob):
            return .fetch(blob)
        case .stored(let blob):
            if let exp = UsageFetcher.expiresAt(from: blob), exp <= now { return .skip(.expiredStoredToken) }
            return .fetch(blob)
        case .skip(let reason):
            return .skip(reason)
        }
    }
}
