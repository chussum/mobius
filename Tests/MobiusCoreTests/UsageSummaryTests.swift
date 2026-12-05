import XCTest
@testable import MobiusCore

final class UsageSummaryTests: XCTestCase {
    let utc = TimeZone(identifier: "UTC")!
    let now = Date(timeIntervalSince1970: 1_700_000_000)   // 2023-11-14 22:13:20 UTC

    func testHoursAndAbsoluteClock() {
        let snap = UsageSnapshot(fiveHourPercent: 1.4, fiveHourResetsAt: now.addingTimeInterval(90 * 60),
                                 sevenDayPercent: 0, sevenDayResetsAt: nil, fetchedAt: now)
        let lines = snap.summaryLines(now: now, timeZone: utc)
        XCTAssertEqual(lines[0], "5시간 1%  리셋 1시간 30분 후 (23:43)")
        XCTAssertEqual(lines[1], "주간 0%  리셋 -")
    }

    func testDaysKeepMinutes() {
        let reset = now.addingTimeInterval(Double((2 * 1440 + 3 * 60 + 59) * 60))
        XCTAssertEqual(UsageSnapshot.resetText(reset, now: now, timeZone: utc),
                       "2일 3시간 59분 후 (11/17 02:12)")
    }

    func testResetPastMidnightShowsDate() {
        // 22:13에 본 4시간 뒤 리셋은 다음 날 02:13이다 - 시각만 적으면 오늘로 읽힌다.
        XCTAssertEqual(UsageSnapshot.resetText(now.addingTimeInterval(4 * 3600), now: now, timeZone: utc),
                       "4시간 0분 후 (11/15 02:13)")
    }

    func testPercentRoundsDown() {
        XCTAssertEqual(UsageSnapshot.summaryRow("5시간", 99.6, nil, now: now, timeZone: utc), "5시간 99%  리셋 -")
        XCTAssertEqual(UsageSnapshot.summaryRow("5시간", 100, nil, now: now, timeZone: utc), "5시간 100%  리셋 -")
    }

    /// API가 정각 직전(…:59.8)으로 준 리셋은 정각으로 보인다 - 실행마다 "08:00"과 "07:59"를 오가지 않게.
    func testResetJustBeforeTheHourRoundsToTheHour() {
        // now = 22:13:20 UTC, 리셋 23:59:59.8 → 절대 시각은 00:00(다음 날), 남은 시간 1시간 46분 39.8초 → 47분.
        let reset = now.addingTimeInterval(Double(1 * 3600 + 46 * 60 + 39) + 0.8)
        XCTAssertEqual(UsageSnapshot.resetText(reset, now: now, timeZone: utc), "1시간 47분 후 (11/15 00:00)")
    }

    func testPastReset() {
        XCTAssertEqual(UsageSnapshot.resetText(now.addingTimeInterval(-1), now: now, timeZone: utc), "-")
    }

    /// 값이 없는 창은 줄째 숨긴다(앱 카드와 같음). 실측: 활성 계정의 five_hour가 비어서 왔다.
    func testMissingWindowIsHidden() {
        let snap = UsageSnapshot(fiveHourPercent: nil, fiveHourResetsAt: nil,
                                 sevenDayPercent: 68, sevenDayResetsAt: nil, fetchedAt: now)
        XCTAssertEqual(snap.summaryLines(now: now, timeZone: utc), ["주간 68%  리셋 -"])
    }

    func testBothWindowsMissingSaysSo() {
        let snap = UsageSnapshot(fiveHourPercent: nil, fiveHourResetsAt: nil,
                                 sevenDayPercent: nil, sevenDayResetsAt: nil, fetchedAt: now)
        XCTAssertEqual(snap.summaryLines(now: now, timeZone: utc), ["사용량: 표시할 5시간, 주간 값 없음"])
    }
}
