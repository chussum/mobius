import XCTest
@testable import MobiusCore

/// agy 1.5.30+ 의 통합 로그인: 표시 파일로 키체인 항목 고르기, 형태 검증, 전환 쓰기, 토큰 갱신 금지.
/// 가짜 security 와 임시 폴더의 표시 파일만 쓴다.
final class AntigravityUnifiedTests: XCTestCase {
    private let unifiedAccount = AntigravitySecret.unifiedKeychainAccount
    private var fake: FakeSecurity!
    private var io: AntigravityConfigIO!

    override func setUp() {
        fake = FakeSecurity()
        io = fake.makeIO()
    }

    private func setUnified(_ data: Data?) { fake.set(data, account: unifiedAccount) }
    private var unifiedValue: Data? { fake.value(account: unifiedAccount) }

    // MARK: 슬롯 고르기

    func testMarkerSelectsUnifiedItemOverStaleLegacy() throws {
        fake.set(AgyFixtures.secret("stale@gmail.com"))
        setUnified(AgyFixtures.unified("live@gmail.com"))
        fake.setMarker(true)
        XCTAssertEqual(try io.liveEmail(), "live@gmail.com")
        XCTAssertEqual(try io.readLiveSecretData(), AgyFixtures.unified("live@gmail.com"))
        XCTAssertEqual(try io.liveIdentity()?.emailAddress, "live@gmail.com")
    }

    func testWithoutMarkerReadsLegacyOnly() throws {
        fake.set(AgyFixtures.secret("old@gmail.com"))
        setUnified(AgyFixtures.unified("leftover@gmail.com"))
        XCTAssertEqual(try io.liveEmail(), "old@gmail.com")
        XCTAssertEqual(try io.readLiveSecretData(), AgyFixtures.secret("old@gmail.com"))
    }

    func testMissingSelectedItemIsLoggedOutNotFallback() throws {
        fake.set(AgyFixtures.secret("stale@gmail.com"))
        fake.setMarker(true)
        XCTAssertNil(try io.liveEmail(), "agy 는 통합 항목만 보므로 로그아웃 상태다")
        XCTAssertNil(try io.readLiveSecretData())
        fake.setMarker(false)
        fake.set(nil)
        setUnified(AgyFixtures.unified("leftover@gmail.com"))
        XCTAssertNil(try io.liveEmail())
    }

    /// 두 항목의 mdat 이 같은 초여도, 표시 파일이 생기거나 사라지면 다른 항목을 다시 읽는다.
    func testSlotChangeInvalidatesCacheEvenWithSameMdat() throws {
        fake.set(AgyFixtures.secret("old@gmail.com"))
        setUnified(AgyFixtures.unified("new@gmail.com"))
        fake.now += 3
        XCTAssertEqual(try io.liveEmail(), "old@gmail.com")
        fake.setMarker(true)
        XCTAssertEqual(try io.liveEmail(), "new@gmail.com")
        XCTAssertEqual(io.liveFingerprint, AntigravitySecret.fingerprint(AgyFixtures.unified("new@gmail.com")))
        fake.setMarker(false)
        XCTAssertEqual(try io.liveEmail(), "old@gmail.com")
    }

    /// 읽기 실패의 5분 대기는 항목마다 따로다 — 다른 항목을 막지도, 다른 항목의 성공으로 풀리지도 않는다.
    func testReadFailureBackoffIsPerSlot() throws {
        fake.set(AgyFixtures.secret("old@gmail.com"))
        setUnified(AgyFixtures.unified("new@gmail.com"))
        fake.nextReadResult = .exited(status: 1, stdout: Data(), stderr: Data())
        XCTAssertThrowsError(try io.liveEmail())
        fake.setMarker(true)
        XCTAssertEqual(try io.liveEmail(), "new@gmail.com")
        fake.setMarker(false)
        let reads = fake.valueReads
        XCTAssertThrowsError(try io.liveEmail()) {
            XCTAssertEqual($0 as? AntigravityConfigError, .valueReadBackingOff)
        }
        XCTAssertEqual(fake.valueReads, reads)
        fake.now += AntigravityConfigIO.failedReadRetry + 1
        XCTAssertEqual(try io.liveEmail(), "old@gmail.com")
    }

    /// 키체인이 잠겨 속성을 못 읽을 때, 다른 항목에서 읽은 신원을 이 항목의 것으로 돌려주지 않는다.
    func testLockedKeychainDoesNotReturnOtherSlotsIdentity() throws {
        fake.set(AgyFixtures.secret("old@gmail.com"))
        var locked = false
        let kc = CLIKeychain(runner: fake, attributeReader: { [fake] s, a in
            locked ? .unavailable : fake!.attributeReader(s, a)
        })
        let io = AntigravityConfigIO(unifiedMarker: fake.marker, keychain: kc, clock: { [fake] in fake!.now })
        XCTAssertEqual(try io.liveEmail(), "old@gmail.com")
        locked = true
        XCTAssertEqual(try io.liveEmail(), "old@gmail.com")
        fake.setMarker(true)
        XCTAssertNil(try io.liveEmail())
    }

    // MARK: 실패한 쓰기의 확인

    /// 실패한 쓰기의 결과는 **쓴 항목**을 읽어야 안다. 그사이 agy 가 다른 항목으로 옮겨 가도 같다.
    func testUnknownStateIsConfirmedOnTheWrittenItem() throws {
        for startsUnified in [true, false] {
            let fake = FakeSecurity(), io = fake.makeIO()
            let written = startsUnified ? unifiedAccount : AntigravitySecret.keychainAccount
            let other = startsUnified ? AntigravitySecret.keychainAccount : unifiedAccount
            func secret(_ e: String, _ unified: Bool) -> Data {
                unified ? AgyFixtures.unified(e) : AgyFixtures.secret(e)
            }
            fake.setMarker(startsUnified)
            fake.set(secret("one@gmail.com", startsUnified), account: written)
            fake.set(secret("other@gmail.com", !startsUnified), account: other)
            fake.nextWriteResult = .timedOut
            fake.writeAppliesEvenWhenFailing = true
            XCTAssertThrowsError(try io.writeLiveSecretData(secret("two@gmail.com", startsUnified)))
            XCTAssertTrue(io.isLiveStateUnknown)

            fake.setMarker(!startsUnified)
            XCTAssertThrowsError(try io.liveEmail()) {
                XCTAssertEqual($0 as? AntigravityConfigError, .liveStateUnknown)
            }
            // 쓴 항목의 확인 읽기가 실패하면 다른 항목을 읽을 수 있어도 풀지 않는다
            fake.now += AntigravityConfigIO.unknownCheckSchedule[0] + 1
            fake.nextReadResult = .timedOut
            XCTAssertThrowsError(try io.liveEmail())
            XCTAssertTrue(io.isLiveStateUnknown)
            // 확인되면 풀고, 신원과 바뀐 값은 agy 가 지금 읽는 항목의 것이다
            fake.now += AntigravityConfigIO.unknownCheckSchedule[1] + 1
            let before = fake.calls.count
            XCTAssertEqual(try io.liveEmail(), "other@gmail.com")
            let accountsRead = fake.calls[before...].compactMap { c in
                c.firstIndex(of: "-a").map { c[$0 + 1] }
            }
            XCTAssertEqual(accountsRead, [written, other])
            XCTAssertFalse(io.isLiveStateUnknown)
            XCTAssertEqual(io.takeChangedLiveValue(), secret("other@gmail.com", !startsUnified))
        }
    }

    func testUnifiedValueIsReadOnlyWhenMdatChanges() throws {
        fake.setMarker(true)
        setUnified(AgyFixtures.unified("one@gmail.com", access: "at1"))
        fake.now += 3
        for _ in 0..<4 { XCTAssertEqual(try io.liveEmail(), "one@gmail.com") }
        XCTAssertEqual(fake.valueReads, 1)
        _ = io.takeChangedLiveValue()
        // agy 가 토큰을 갱신해 같은 항목에 다시 썼다
        let refreshed = AgyFixtures.unified("one@gmail.com", access: "at2")
        setUnified(refreshed)
        XCTAssertEqual(try io.liveEmail(), "one@gmail.com")
        XCTAssertEqual(io.takeChangedLiveValue(), refreshed)
    }

    /// 표시 파일을 확인할 수 없으면(여기서는 자기 자신을 가리키는 링크) 옛 항목으로 넘겨짚지 않는다.
    func testUnreadableMarkerThrows() throws {
        XCTAssertEqual(try AntigravitySlot.current(marker: fake.marker), .legacy)
        try FileManager.default.createSymbolicLink(at: fake.marker, withDestinationURL: fake.marker)
        fake.set(AgyFixtures.secret("old@gmail.com"))
        for read in [{ _ = try self.io.liveEmail() }, { _ = try self.io.readLiveSecretData() },
                     { try self.io.writeLiveSecretData(AgyFixtures.secret("two@gmail.com")) }] {
            XCTAssertThrowsError(try read()) {
                XCTAssertEqual($0 as? AntigravityConfigError, .slotUnreadable(errno: ELOOP))
            }
        }
        XCTAssertEqual(fake.valueReads, 0)
        XCTAssertEqual(fake.writes, 0)
    }

    func testMarkerPathFollowsEnvironmentHome() {
        let env = MobiusEnvironment(home: URL(fileURLWithPath: "/tmp/h"), localUser: "t")
        XCTAssertEqual(env.antigravityUnifiedMarker.path, "/tmp/h/.gemini/antigravity-unified-session")
    }

    // MARK: 형태 검증

    func testParsesUnifiedShapeAndRejectsNonBoolFlag() throws {
        let cred = try XCTUnwrap(AntigravitySecret.parse(AgyFixtures.unified("a@b.c")))
        XCTAssertTrue(cred.isUnified)
        XCTAssertEqual(cred.topLevelKeys, ["token", "auth_method", "id_token_email", "unified"])
        XCTAssertFalse(try XCTUnwrap(AntigravitySecret.parse(AgyFixtures.secret("a@b.c"))).isUnified)
        XCTAssertNil(AntigravitySecret.parse(AntigravitySecret.make(email: "a@b.c", extra: ["unified": 1])))
        XCTAssertNil(AntigravitySecret.parse(AntigravitySecret.make(email: "a@b.c", extra: ["unified": "true"])))
    }

    func testShapeComparisonIgnoresOnlyKnownOptionalKeys() {
        let plain = AgyFixtures.unified("a@b.c")
        let decorated = AgyFixtures.unified("b@b.c", extra: ["writer_id": "w", "user_tier": "t",
                                                             "tier_display_name": "T", "id_token_hd": "h"])
        XCTAssertTrue(AntigravitySecret.sameShape(plain, decorated))
        XCTAssertFalse(AntigravitySecret.sameShape(plain, AgyFixtures.unified("b@b.c", extra: ["new_key": 1])))
        XCTAssertFalse(AntigravitySecret.sameShape(plain, AgyFixtures.unified("b@b.c", extra: ["id_token": "x"])))
        XCTAssertFalse(AntigravitySecret.sameShape(plain, AgyFixtures.secret("b@b.c")))
        // 옛 로그인은 지금처럼 정확히 같아야 한다
        XCTAssertFalse(AntigravitySecret.sameShape(
            AgyFixtures.secret("a@b.c"), AntigravitySecret.make(email: "b@b.c", extra: ["writer_id": "w"])))
    }

    // MARK: 쓰기

    func testWritesUnifiedValueVerbatimToUnifiedItemOnly() throws {
        let stale = AgyFixtures.secret("stale@gmail.com")
        fake.set(stale)
        setUnified(AgyFixtures.unified("one@gmail.com"))
        fake.setMarker(true)
        let two = AgyFixtures.unified("two@gmail.com", extra: ["writer_id": "w", "user_tier": "t"])
        try io.writeLiveSecretData(two)
        XCTAssertEqual(unifiedValue, two, "추가된 키까지 바이트 그대로")
        XCTAssertEqual(fake.value(), stale, "옛 항목은 건드리지 않는다")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fake.marker.path))
        XCTAssertEqual(try io.liveEmail(), "two@gmail.com")
    }

    /// agy 가 지금 읽는 항목과 종류가 다른 로그인은 쓰지 않는다 — 라이브가 비어 있어도(로그아웃) 같다.
    func testRefusesCrossSlotWrites() {
        fake.setMarker(true)
        XCTAssertThrowsError(try io.writeLiveSecretData(AgyFixtures.secret("old@gmail.com"))) {
            XCTAssertEqual($0 as? AntigravityConfigError, .loginKindMismatch)
        }
        fake.setMarker(false)
        XCTAssertThrowsError(try io.writeLiveSecretData(AgyFixtures.unified("new@gmail.com"))) {
            XCTAssertEqual($0 as? AntigravityConfigError, .loginKindMismatch)
        }
        XCTAssertFalse(io.matchesCurrentSlot(AgyFixtures.unified("new@gmail.com")))
        XCTAssertTrue(io.matchesCurrentSlot(AgyFixtures.secret("old@gmail.com")))
        XCTAssertEqual(fake.writes, 0)
        XCTAssertFalse(io.isLiveStateUnknown)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fake.marker.path), "표시 파일을 만들지 않는다")
    }

    /// 쓰기 직전 읽기 사이에 agy 가 다른 항목으로 옮겨 가면 쓰지 않는다.
    func testRefusesWhenSlotChangesDuringWrite() {
        setUnified(AgyFixtures.unified("one@gmail.com"))
        fake.setMarker(true)
        fake.afterValueReadOnce = { [fake] in fake!.setMarker(false) }
        XCTAssertThrowsError(try io.writeLiveSecretData(AgyFixtures.unified("two@gmail.com"))) {
            XCTAssertEqual($0 as? AntigravityConfigError, .liveChangedBeforeWrite)
        }
        XCTAssertEqual(fake.writes, 0)
    }

    // MARK: 등록·대사·전환 (Switcher)

    private func makeSwitcher() throws -> (AccountStore, Switcher) {
        let env = AgyFixtures.tempEnv()
        addTeardownBlock { try? FileManager.default.removeItem(at: env.home) }
        let kc = InMemoryKeychain()
        let store = try AccountStore(env: env, keychain: kc)
        return (store, Switcher(env: env, keychain: kc, store: store,
                                io: ClaudeConfigIO(env: env, keychain: kc), extraIOs: [io]))
    }

    private func adopt(_ switcher: Switcher) async throws -> AccountProfile {
        let p = try await switcher.adoptLiveAccountIfUnregistered()
        return try XCTUnwrap(p)
    }

    func testAdoptReconcileAndSwitchUnifiedAccounts() async throws {
        let (store, switcher) = try makeSwitcher()
        fake.setMarker(true)
        setUnified(AgyFixtures.unified("one@gmail.com", access: "a1"))
        let adoptedOne = try await switcher.adoptLiveAccountIfUnregistered()
        let one = try XCTUnwrap(adoptedOne)
        fake.now += 3
        // agy 가 갱신해 다시 쓴 토큰을 활성 프로필이 따라간다
        let refreshed = AgyFixtures.unified("one@gmail.com", access: "a2")
        setUnified(refreshed)
        let failed = await switcher.reconcileIsolated()
        XCTAssertTrue(failed.isEmpty)
        XCTAssertEqual(try store.secretData(for: one.id), refreshed)

        fake.now += 3
        let twoData = AgyFixtures.unified("two@gmail.com", extra: ["user_tier": "t"])
        setUnified(twoData)
        let adoptedTwo = try await switcher.adoptLiveAccountIfUnregistered()
        let two = try XCTUnwrap(adoptedTwo)
        XCTAssertEqual(store.file.activeByProvider[.antigravity], two.id)

        try switcher.switchTo(one.id)
        XCTAssertEqual(unifiedValue, refreshed)
        try switcher.switchTo(two.id)
        XCTAssertEqual(unifiedValue, twoData)
        XCTAssertNil(fake.value(), "옛 항목은 만들지 않는다")
    }

    /// agy 업데이트 전에 저장한 옛 로그인으로는 전환하지 않고, 활성도 그대로 둔다.
    func testSwitchToPreUpgradeProfileIsRefused() async throws {
        let (store, switcher) = try makeSwitcher()
        fake.set(AgyFixtures.secret("old@gmail.com"))
        let adoptedOld = try await switcher.adoptLiveAccountIfUnregistered()
        let old = try XCTUnwrap(adoptedOld)
        let live = AgyFixtures.unified("new@gmail.com")
        setUnified(live)
        fake.setMarker(true)
        let adoptedNew = try await switcher.adoptLiveAccountIfUnregistered()
        let new = try XCTUnwrap(adoptedNew)
        XCTAssertThrowsError(try switcher.switchTo(old.id)) {
            XCTAssertEqual($0 as? AntigravityConfigError, .loginKindMismatch)
        }
        XCTAssertEqual(unifiedValue, live)
        XCTAssertEqual(store.file.activeByProvider[.antigravity], new.id)
    }

    /// 수동 전환의 되저장 읽기 뒤에 agy 가 통합 로그인을 끝내면(표시 파일이 생기고 다른 항목에 새 계정) 덮지 않는다.
    func testManualSwitchDoesNotOverwriteLoginCompletedInOtherSlot() async throws {
        let (store, switcher) = try makeSwitcher()
        fake.setMarker(true)
        setUnified(AgyFixtures.unified("b@gmail.com"))
        let b = try await adopt(switcher)
        fake.now += 3
        fake.setMarker(false)
        fake.set(AgyFixtures.secret("a@gmail.com"))
        let a = try await adopt(switcher)

        let fresh = AgyFixtures.unified("c@gmail.com", refresh: "new")
        fake.afterValueReadOnce = { [fake] in
            fake!.set(fresh, account: AntigravitySecret.unifiedKeychainAccount)
            fake!.setMarker(true)
        }
        XCTAssertThrowsError(try switcher.switchTo(b.id)) {
            XCTAssertEqual($0 as? SwitcherError, .expectationChanged)
        }
        XCTAssertEqual(fake.writes, 0)
        XCTAssertEqual(unifiedValue, fresh)
        XCTAssertEqual(store.file.activeByProvider[.antigravity], a.id)
    }

    /// 같은 항목에서도 같다 — 옛 로그인과 통합 로그인 모두.
    func testManualSwitchDoesNotOverwriteLoginCompletedInSameSlot() async throws {
        for unified in [false, true] {
            fake = FakeSecurity()
            io = fake.makeIO()
            let (_, switcher) = try makeSwitcher()
            let account = unified ? unifiedAccount : AntigravitySecret.keychainAccount
            func secret(_ e: String) -> Data { unified ? AgyFixtures.unified(e) : AgyFixtures.secret(e) }
            fake.setMarker(unified)
            fake.set(secret("b@gmail.com"), account: account)
            let b = try await adopt(switcher)
            fake.now += 3
            fake.set(secret("a@gmail.com"), account: account)
            _ = try await adopt(switcher)
            fake.afterValueReadOnce = { [fake] in fake!.set(secret("c@gmail.com"), account: account) }
            XCTAssertThrowsError(try switcher.switchTo(b.id)) {
                XCTAssertEqual($0 as? SwitcherError, .expectationChanged)
            }
            XCTAssertEqual(fake.writes, 0)
            XCTAssertEqual(fake.value(account: account), secret("c@gmail.com"))
            // 다시 시도하면 지금 라이브를 기준으로 전환된다
            try switcher.switchTo(b.id)
            XCTAssertEqual(fake.value(account: account), secret("b@gmail.com"))
        }
    }

    /// 두 항목에 같은 이메일이 있을 때, 표시 파일이 잠깐 사라진 사이 다른 경로가 옛 항목을 읽어도 그 값이 통합
    /// 프로필의 저장본으로 들어가지 않는다.
    func testDirectReadOfOtherSlotDoesNotLeakIntoSnapshot() async throws {
        let (store, switcher) = try makeSwitcher()
        let unified = AgyFixtures.unified("a@gmail.com")
        fake.setMarker(true)
        setUnified(unified)
        fake.set(AgyFixtures.secret("a@gmail.com", refresh: "stale"))
        fake.now += 3
        let a = try await adopt(switcher)
        _ = await switcher.reconcileIsolated()

        fake.setMarker(false)
        _ = try io.readLiveSecretData()
        fake.setMarker(true)
        let failed = await switcher.reconcileIsolated()
        XCTAssertTrue(failed.isEmpty)
        XCTAssertEqual(try store.secretData(for: a.id), unified)
        XCTAssertEqual(io.liveFingerprint, AntigravitySecret.fingerprint(unified))
    }

    /// 신원을 확인한 뒤 바뀐 값을 넘겨받기 전에 다른 경로가 다른 항목을 읽어도 그 값을 넘기지 않는다.
    func testChangedValueFromOtherSlotIsNotHandedOver() throws {
        setUnified(AgyFixtures.unified("a@gmail.com"))
        fake.set(AgyFixtures.secret("a@gmail.com", refresh: "stale"))
        fake.setMarker(true)
        XCTAssertEqual(try io.liveEmail(), "a@gmail.com")
        fake.setMarker(false)
        _ = try io.readLiveSecretData()
        fake.setMarker(true)
        XCTAssertNil(io.takeChangedLiveValue())
        XCTAssertEqual(try io.liveEmail(), "a@gmail.com")
        XCTAssertEqual(io.takeChangedLiveValue(), unifiedValue)
    }

    /// 표시 파일이 잠깐 사라진 사이에는 바뀐 값을 넘기지 않지만 버리지도 않는다 — 다음 대사가 저장한다.
    func testRefreshedValueSurvivesBriefMarkerLoss() async throws {
        let (store, switcher) = try makeSwitcher()
        fake.setMarker(true)
        setUnified(AgyFixtures.unified("a@gmail.com", refresh: "old"))
        let a = try await adopt(switcher)
        let refreshed = AgyFixtures.unified("a@gmail.com", refresh: "new")
        setUnified(refreshed)
        fake.now += 3
        XCTAssertEqual(try io.liveEmail(), "a@gmail.com")
        fake.setMarker(false)
        XCTAssertNil(io.takeChangedLiveValue())
        fake.setMarker(true)
        _ = await switcher.reconcileIsolated()
        XCTAssertEqual(try store.secretData(for: a.id), refreshed)
        XCTAssertNil(io.takeChangedLiveValue())
    }

    /// 읽은 뒤 캐시하기 전에 다른 경로가 다른 항목을 읽으면 캐시하지 않는다 — 캐시하면 이 항목의 새 값이 저장되지 않는다.
    func testCacheIsNotRestoredAfterInterleavedOtherSlotRead() throws {
        setUnified(AgyFixtures.unified("a@gmail.com"))
        fake.set(AgyFixtures.secret("a@gmail.com", refresh: "stale"))
        fake.setMarker(true)
        var interleave: (() -> Void)?
        let kc = CLIKeychain(runner: fake, attributeReader: { [fake] s, a in
            let hook = interleave
            interleave = nil
            hook?()
            return fake!.attributeReader(s, a)
        })
        let io = AntigravityConfigIO(unifiedMarker: fake.marker, keychain: kc, clock: { [fake] in fake!.now })
        fake.nextWriteResult = .timedOut
        XCTAssertThrowsError(try io.writeLiveSecretData(AgyFixtures.unified("b@gmail.com")))
        fake.now += AntigravityConfigIO.unknownCheckSchedule[0] + 1
        // "모름" 확인 읽기 뒤, 캐시 직전의 속성 조회 때 끼어든다
        interleave = { [fake] in
            fake!.setMarker(false)
            _ = try? io.readLiveSecretData()
            fake!.setMarker(true)
        }
        XCTAssertEqual(try io.liveEmail(), "a@gmail.com")
        XCTAssertEqual(try io.liveEmail(), "a@gmail.com")
        XCTAssertEqual(io.takeChangedLiveValue(), unifiedValue)
    }

    /// 전환의 첫 읽기 사이에 표시 파일이 돌아오면, 옛 항목의 낡은 값으로 대상의 통합 저장본을 덮지 않는다.
    func testSwitchDoesNotResaveValueReadFromPreviousSlot() async throws {
        let (store, switcher) = try makeSwitcher()
        let savedA = AgyFixtures.unified("a@gmail.com")
        fake.setMarker(true)
        setUnified(savedA)
        let a = try await adopt(switcher)
        fake.now += 3
        setUnified(AgyFixtures.unified("b@gmail.com"))
        let b = try await adopt(switcher)
        fake.set(AgyFixtures.secret("a@gmail.com", refresh: "stale"))
        fake.setMarker(false)
        fake.afterValueReadOnce = { [fake] in fake!.setMarker(true) }
        XCTAssertThrowsError(try switcher.switchTo(a.id)) {
            XCTAssertEqual($0 as? SwitcherError, .expectationChanged)
        }
        XCTAssertEqual(try store.secretData(for: a.id), savedA)
        XCTAssertEqual(store.file.activeByProvider[.antigravity], b.id)
        XCTAssertEqual(fake.writes, 0)
    }

    /// 안정 읽기는 옛 항목을, 마지막 신원 확인은 통합 항목을 봤으면(같은 이메일) 저장하지 않는다.
    func testReconcileAndAdoptRejectStableReadFromOtherSlot() async throws {
        for registered in [true, false] {
            fake = FakeSecurity()
            io = fake.makeIO()
            let (store, switcher) = try makeSwitcher()
            fake.setMarker(true)
            let savedA = AgyFixtures.unified("a@gmail.com")
            var a: AccountProfile?
            if registered {
                setUnified(savedA)
                a = try await adopt(switcher)
                fake.now += 3
            }
            setUnified(AgyFixtures.unified("b@gmail.com"))
            let b = try await adopt(switcher)
            fake.now += 3
            setUnified(AgyFixtures.unified("a@gmail.com", refresh: "new"))
            fake.set(AgyFixtures.secret("a@gmail.com", refresh: "stale"))

            let env = AgyFixtures.tempEnv()
            defer { try? FileManager.default.removeItem(at: env.home) }
            let racing = Switcher(env: env, keychain: InMemoryKeychain(), store: store,
                                  io: ClaudeConfigIO(env: env, keychain: InMemoryKeychain()),
                                  extraIOs: [MarkerLossDuringStableRead(base: io, fake: fake)])
            if let a {
                _ = await racing.reconcileIsolated()
                XCTAssertEqual(try store.secretData(for: a.id), savedA)
            } else {
                let adopted = try await racing.adoptLiveAccountIfUnregistered()
                XCTAssertNil(adopted)
            }
            XCTAssertEqual(store.file.activeByProvider[.antigravity], b.id)
        }
    }

    /// 이미 라이브인 계정을 고른 사이 다른 계정으로 로그인하면 성공으로 알리지 않는다.
    func testSwitchToLiveAccountFailsWhenLoginChangesMeanwhile() async throws {
        let (store, switcher) = try makeSwitcher()
        fake.setMarker(true)
        setUnified(AgyFixtures.unified("b@gmail.com"))
        let b = try await adopt(switcher)
        fake.now += 3
        setUnified(AgyFixtures.unified("a@gmail.com"))
        let a = try await adopt(switcher)
        setUnified(AgyFixtures.unified("b@gmail.com"))
        let other = AgyFixtures.unified("c@gmail.com")
        fake.afterValueReadOnce = { [fake] in
            fake!.set(other, account: AntigravitySecret.unifiedKeychainAccount)
        }
        XCTAssertThrowsError(try switcher.switchTo(b.id)) {
            XCTAssertEqual($0 as? SwitcherError, .expectationChanged)
        }
        XCTAssertEqual(unifiedValue, other)
        XCTAssertEqual(store.file.activeByProvider[.antigravity], a.id)
    }

    /// 안정 읽기가 끝난 직후 표시 파일이 생겨 옛 값이 저장돼도, 다음 대사가 통합 항목의 값으로 바로잡는다.
    func testReconcileRepairsSnapshotSavedAcrossSlotChange() async throws {
        let (store, switcher) = try makeSwitcher()
        let unified = AgyFixtures.unified("a@gmail.com")
        setUnified(unified)
        fake.set(AgyFixtures.secret("a@gmail.com"))
        let a = try await adopt(switcher)
        fake.setMarker(true)
        let failed = await switcher.reconcileIsolated()
        XCTAssertTrue(failed.isEmpty)
        XCTAssertEqual(try store.secretData(for: a.id), unified)
    }

    /// 이미 라이브인 계정을 고르면, 되저장 전에 읽어 둔 옛 저장본으로 agy 가 갱신한 토큰을 덮지 않는다.
    func testSwitchToLiveAccountKeepsRefreshedToken() async throws {
        let (store, switcher) = try makeSwitcher()
        fake.setMarker(true)
        setUnified(AgyFixtures.unified("a@gmail.com", refresh: "old"))
        let a = try await adopt(switcher)
        let refreshed = AgyFixtures.unified("a@gmail.com", refresh: "new")
        setUnified(refreshed)
        try switcher.switchTo(a.id)
        XCTAssertEqual(fake.writes, 0)
        XCTAssertEqual(unifiedValue, refreshed)
        XCTAssertEqual(try store.secretData(for: a.id), refreshed)
        XCTAssertEqual(store.file.activeByProvider[.antigravity], a.id)
    }

    /// 다른 항목으로 보낸 쓰기를 확인한 뒤에도 지금 항목의 읽기 실패 대기를 지킨다.
    func testConfirmingOtherSlotKeepsReadFailureBackoff() throws {
        setUnified(AgyFixtures.unified("one@gmail.com"))
        fake.setMarker(true)
        fake.nextWriteResult = .timedOut
        XCTAssertThrowsError(try io.writeLiveSecretData(AgyFixtures.unified("two@gmail.com")))
        fake.set(AgyFixtures.secret("old@gmail.com"))
        fake.setMarker(false)
        fake.now += AntigravityConfigIO.unknownCheckSchedule[0] + 1
        // 확인 읽기는 성공하고, 이어지는 옛 항목 읽기만 실패한다
        fake.afterValueReadOnce = { [fake] in fake!.nextReadResult = .timedOut }
        XCTAssertThrowsError(try io.liveEmail())
        XCTAssertFalse(io.isLiveStateUnknown)
        let reads = fake.valueReads
        XCTAssertThrowsError(try io.liveEmail()) {
            XCTAssertEqual($0 as? AntigravityConfigError, .valueReadBackingOff)
        }
        XCTAssertEqual(fake.valueReads, reads)
    }

    /// 안정 읽기(두 번) 사이에 표시 파일이 바뀌면 같은 이메일이어도 저장하지 않는다.
    func testStableReadRejectsSlotChangeBetweenReads() async {
        fake.set(AgyFixtures.secret("a@gmail.com"))
        setUnified(AgyFixtures.unified("a@gmail.com"))
        fake.afterValueReadOnce = { [fake] in fake!.setMarker(true) }
        let r = await io.readStableLiveSecretData(gap: .zero)
        XCTAssertNil(r)
    }

    // MARK: 토큰

    func testExpiredUnifiedTokenIsNeverRefreshedWithLegacyClient() async throws {
        let calls = Box<Int>(0), lookups = Box<Int>(0)
        let src = AntigravityTokenSource(transport: { _ in calls.value! += 1; throw URLError(.badURL) },
                                         secretCandidates: { lookups.value! += 1; return ["GOCSPX-x"] })
        let cred = try XCTUnwrap(AntigravitySecret.parse(AgyFixtures.unified("a@b.c", expiry: "2026-11-19T12:00:00Z")))
        let before = RFC3339.date(from: "2026-11-19T11:00:00Z")!, after = RFC3339.date(from: "2026-11-19T12:00:01Z")!
        let valid = await src.accessToken(for: cred, now: before)
        XCTAssertEqual(valid, .token("at"), "유효한 토큰은 그대로 쓴다")
        let expired = await src.accessToken(for: cred, now: after)
        XCTAssertEqual(expired, .unavailable, "invalidGrant 가 아니다 — 계정을 죽은 것으로 표시하지 않는다")
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(lookups.value, 0)
        XCTAssertFalse(cred.awaitsAgyRefresh(now: before))
        XCTAssertTrue(cred.awaitsAgyRefresh(now: after))
        // 만료 60초 전부터 만료로 본다(토큰 공급자와 같은 경계)
        XCTAssertFalse(cred.awaitsAgyRefresh(now: cred.expiry.addingTimeInterval(-61)))
        XCTAssertTrue(cred.awaitsAgyRefresh(now: cred.expiry.addingTimeInterval(-60)))
        let legacy = try XCTUnwrap(AntigravitySecret.parse(AgyFixtures.secret("a@b.c", expiry: "2026-11-19T12:00:00Z")))
        XCTAssertFalse(legacy.awaitsAgyRefresh(now: after), "옛 로그인은 지금처럼 메모리에서 갱신한다")
    }
}

/// 안정 읽기 동안에만 표시 파일이 사라지는 경합. 나머지는 실제 어댑터 그대로다.
private struct MarkerLossDuringStableRead: ProviderConfigIO, GuardedLiveWriting {
    let base: AntigravityConfigIO
    let fake: FakeSecurity
    func readStableLiveSecretData(gap: Duration) async -> (data: Data, email: String)? {
        fake.setMarker(false)
        defer { fake.setMarker(true) }
        return await base.readStableLiveSecretData(gap: .zero)
    }
    var provider: Provider { .antigravity }
    var identityIsInSecret: Bool { base.identityIsInSecret }
    var rollsBackFailedSwitch: Bool { base.rollsBackFailedSwitch }
    func readLiveSecretData() throws -> Data? { try base.readLiveSecretData() }
    func liveEmail() throws -> String? { try base.liveEmail() }
    func liveIdentity() throws -> ProviderIdentity? { try base.liveIdentity() }
    func writeLiveSecretData(_ data: Data) throws { try base.writeLiveSecretData(data) }
    func recognizesSecret(_ data: Data) -> Bool { base.recognizesSecret(data) }
    func email(fromSecret data: Data) -> String? { base.email(fromSecret: data) }
    func matchesCurrentSlot(_ data: Data) -> Bool { base.matchesCurrentSlot(data) }
    func writeLiveSecretData(_ data: Data, ifLiveFingerprint expected: Data?, stillValid: () -> Bool) throws {
        try base.writeLiveSecretData(data, ifLiveFingerprint: expected, stillValid: stillValid)
    }
}
