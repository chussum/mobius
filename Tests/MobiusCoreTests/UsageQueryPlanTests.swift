import XCTest
@testable import MobiusCore

/// `list --usage`의 조회 계획 — 다른 조직 토큰이 섞인 저장본과 만료된 저장 토큰은 요청 없이 건너뛴다.
final class UsageQueryPlanTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    static let teamAccount = #"{"emailAddress":"p@x.com","organizationType":"claude_team","seatTier":"team_tier_1","organizationUuid":"org-team"}"#
    static let maxAccount = #"{"emailAddress":"p@x.com","organizationType":"claude_max","seatTier":null,"organizationUuid":"org-max"}"#

    func snap(subscription: String, account: String, expiresAt: Date, access: String = "A") -> CredentialsSnapshot {
        let oauth: [String: Any] = ["accessToken": access, "refreshToken": "R", "subscriptionType": subscription,
                                    "expiresAt": Int(expiresAt.timeIntervalSince1970 * 1000)]
        let blob = try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
        return CredentialsSnapshot(keychainBlob: blob, credentialsFileData: blob, oauthAccountJSON: Data(account.utf8))
    }

    var future: Date { now.addingTimeInterval(3600) }
    var past: Date { now.addingTimeInterval(-60) }

    func testUsesStorableLive() {
        let live = snap(subscription: "max", account: Self.maxAccount, expiresAt: past, access: "LIVE")
        let stored = snap(subscription: "max", account: Self.maxAccount, expiresAt: future)
        // 라이브는 claude가 갱신하므로 만료 여부와 관계없이 쓴다.
        XCTAssertEqual(UsageQueryPlan.make(live: live, stored: stored, now: now), .fetch(live.keychainBlob))
    }

    func testMismatchedLiveFallsBackToStored() {
        let live = snap(subscription: "team", account: Self.maxAccount, expiresAt: future, access: "LIVE")
        let stored = snap(subscription: "max", account: Self.maxAccount, expiresAt: future)
        XCTAssertEqual(UsageQueryPlan.make(live: live, stored: stored, now: now), .fetch(stored.keychainBlob))
    }

    /// 실패 기록 24의 사고 모양: 개인 Max 프로필 저장본에 Team 토큰. 조회하면 Team 사용량이 Max 이름 아래 찍힌다.
    func testMixedStoredSnapshotIsSkipped() {
        let live = snap(subscription: "team", account: Self.maxAccount, expiresAt: future, access: "LIVE")
        let stored = snap(subscription: "team", account: Self.maxAccount, expiresAt: future)
        XCTAssertEqual(UsageQueryPlan.make(live: live, stored: stored, now: now), .skip(.mixedSnapshot))
        XCTAssertEqual(UsageQueryPlan.make(live: nil, stored: stored, now: now), .skip(.mixedSnapshot))
    }

    /// 활성 계정이 라이브를 못 써서 저장본으로 내려와도 만료 토큰은 보내지 않는다.
    func testExpiredStoredTokenIsSkippedEvenWhenLiveWasRejected() {
        let live = snap(subscription: "team", account: Self.maxAccount, expiresAt: future, access: "LIVE")
        let stored = snap(subscription: "max", account: Self.maxAccount, expiresAt: past)
        XCTAssertEqual(UsageQueryPlan.make(live: live, stored: stored, now: now), .skip(.expiredStoredToken))
        XCTAssertEqual(UsageQueryPlan.make(live: nil, stored: stored, now: now), .skip(.expiredStoredToken))
    }

    func testValidStoredTokenIsFetched() {
        let stored = snap(subscription: "team", account: Self.teamAccount, expiresAt: future)
        XCTAssertEqual(UsageQueryPlan.make(live: nil, stored: stored, now: now), .fetch(stored.keychainBlob))
    }

    func testNoCredentials() {
        let live = snap(subscription: "team", account: Self.maxAccount, expiresAt: future)
        XCTAssertEqual(UsageQueryPlan.make(live: live, stored: nil, now: now), .skip(.noCredentials))
        XCTAssertEqual(UsageQueryPlan.make(live: nil, stored: nil, now: now), .skip(.noCredentials))
    }

    // MARK: - UsageQuerySource.choose (앱의 usageQueryBlob이 쓴다 — 만료는 보지 않는다)

    func testChooseIgnoresExpiryForStored() {
        // 앱은 만료된 비활성 토큰을 refresh한 뒤 조회하므로 만료 저장본도 넘겨 줘야 한다.
        let stored = snap(subscription: "max", account: Self.maxAccount, expiresAt: past)
        XCTAssertEqual(UsageQuerySource.choose(live: nil, stored: stored), .stored(stored.keychainBlob))
    }

    func testChooseRejectsLiveTokenFromOtherOrganization() {
        let live = snap(subscription: "team", account: Self.maxAccount, expiresAt: future, access: "LIVE")
        let stored = snap(subscription: "max", account: Self.maxAccount, expiresAt: future)
        XCTAssertEqual(UsageQuerySource.choose(live: live, stored: stored), .stored(stored.keychainBlob))
    }

    func testChooseRejectsMixedStored() {
        let stored = snap(subscription: "team", account: Self.maxAccount, expiresAt: future)
        XCTAssertEqual(UsageQuerySource.choose(live: nil, stored: stored), .skip(.mixedSnapshot))
        XCTAssertNil(UsageQuerySource.choose(live: nil, stored: stored).blob)
    }

    /// 라이브를 쓸 수 있으면 저장본은 읽지 않는다 — 저장 파일이 없을 때 구버전 Keychain 항목을 읽는 경로가 있다.
    func testStoredIsNotReadWhenLiveIsUsable() {
        let live = snap(subscription: "max", account: Self.maxAccount, expiresAt: future, access: "LIVE")
        var reads = 0
        func stored() -> CredentialsSnapshot? { reads += 1; return nil }
        XCTAssertEqual(UsageQuerySource.choose(live: live, stored: stored()), .live(live.keychainBlob))
        XCTAssertEqual(UsageQueryPlan.make(live: live, stored: stored(), now: now), .fetch(live.keychainBlob))
        XCTAssertEqual(reads, 0)
    }
}
