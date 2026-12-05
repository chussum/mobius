import Foundation

extension UsageSnapshot {
    /// CLI `list --usage` 표시용 — 계정 창(5시간, 주간)의 사용률과 리셋 시각(남은 시간 + 절대 시각).
    /// 창 이름은 앱 카드(`AccountCardView.gauges`의 "5시간"/"주간")와 맞춘다.
    /// 모델 전용 한도(`scopedLimits`)는 일부러 싣지 않는다 — 계정 창과 구분되는 별개 한도다.
    public func summaryLines(now: Date, timeZone: TimeZone = .current) -> [String] {
        [Self.summaryRow("5시간", fiveHourPercent, fiveHourResetsAt, now: now, timeZone: timeZone),
         Self.summaryRow("주간", sevenDayPercent, sevenDayResetsAt, now: now, timeZone: timeZone)]
    }

    static func summaryRow(_ label: String, _ percent: Double?, _ resetsAt: Date?,
                           now: Date, timeZone: TimeZone) -> String {
        // 내림한다 - 반올림하면 99.6%가 "100%"로 보여 아직 남은 창이 소진된 것처럼 읽힌다.
        let pct = percent.map { "\(Int($0.rounded(.down)))%" } ?? "?"
        return "\(label) \(pct)  리셋 \(resetText(resetsAt, now: now, timeZone: timeZone))"
    }

    /// "4시간 22분 후 (18:30)" / "5일 1시간 52분 후 (10/28 16:00)". 시각이 없거나 이미 지났으면 "-".
    /// 리셋이 `now`와 같은 날(그 시간대 달력 기준)이 아니면 날짜를 붙인다 - 23:00에 본 "03:00"이 오늘인지 내일인지 갈리게.
    /// ★ 일 단위여도 분까지 적는다 — 절대 시각과 대조할 때 어긋나 보이지 않게.
    static func resetText(_ date: Date?, now: Date, timeZone: TimeZone) -> String {
        guard let date, date > now else { return "-" }
        let mins = Int(date.timeIntervalSince(now) / 60)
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

extension UsageQueryPlan {
    /// - Parameters:
    ///   - live: 활성 계정이고 라이브 열쇠(이메일+조직)가 이 프로필과 맞을 때만 호출자가 넘기는 라이브 스냅샷.
    ///     넘겨도 `liveSnapshotVerdict == .storable`이 아니면 쓰지 않는다.
    ///   - stored: 이 프로필의 저장 스냅샷.
    /// 라이브는 claude가 직접 갱신하므로 만료를 보지 않는다(만료면 401로 드러나고 활성 계정 안내가 붙는다).
    /// 저장 스냅샷은 활성 여부와 관계없이 섞임과 만료를 먼저 본다 — 활성 계정도 라이브를 못 쓰면 이 경로로 온다.
    public static func make(live: CredentialsSnapshot?, stored: CredentialsSnapshot?, now: Date) -> UsageQueryPlan {
        if let live, ClaudeConfigIO.liveSnapshotVerdict(live) == .storable {
            return .fetch(live.keychainBlob)
        }
        guard let stored else { return .skip(.noCredentials) }
        if ClaudeConfigIO.liveSnapshotVerdict(stored) == .organizationMismatch { return .skip(.mixedSnapshot) }
        if let exp = UsageFetcher.expiresAt(from: stored.keychainBlob), exp <= now {
            return .skip(.expiredStoredToken)
        }
        return .fetch(stored.keychainBlob)
    }
}
