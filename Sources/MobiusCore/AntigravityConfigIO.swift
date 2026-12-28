import Foundation

public enum AntigravityConfigError: Error, Equatable {
    /// 저장된 값이 실측 형태가 아니다 — 라이브에 쓰기 전에 거부한다.
    case unrecognizedSecret
    /// 라이브 값의 형식(접두사·최상위 키)이 설치할 값과 다르다 — agy 업데이트로 형식이 바뀌었을 수
    /// 있으므로 전환을 멈춘다(설계 5절).
    case liveFormatChanged
    /// 이전 쓰기가 시간을 넘겨 라이브 상태를 모른다. 값을 읽어 확인할 때까지 쓰지 않는다(설계 4.1).
    case liveStateUnknown
    /// 값이 바뀐 것을 봤지만 읽기에 실패해 재시도를 기다리는 중이다(설계 4.2-3).
    case valueReadBackingOff
    /// 쓰기 직전에 읽은 라이브 값이 기대한 값이 아니다(그사이 agy 로그인 등). 쓰지 않았다.
    case liveChangedBeforeWrite
    /// 통합 로그인 표시 파일을 확인할 수 없어(권한 등) agy 가 어느 항목을 읽는지 모른다.
    case slotUnreadable(errno: Int32)
    /// 쓸 값의 로그인 종류(옛·통합)가 agy 가 지금 읽는 항목과 다르다 — agy 업데이트 전에 저장한 계정 등.
    /// 쓰지 않았다. 그 계정으로 agy 에서 다시 로그인하면 풀린다.
    case loginKindMismatch
    /// 값을 읽는 사이에 agy 가 다른 항목으로 옮겨 갔다 — 읽은 값은 지금의 로그인이 아닐 수 있어 돌려주지 않는다.
    case slotChangedDuringRead
}

/// Antigravity CLI(`agy`) 자격증명 어댑터. 자격증명은 로그인 키체인 generic password
/// (서비스 `gemini`)이고, 값 안에 계정 이메일이 들어 있다. 항목은 둘 중 하나다 — 표시 파일이 있으면
/// `antigravity-unified`, 없으면 `antigravity`(`AntigravitySlot`). 부를 때마다 agy 와 같은 규칙으로 고른다.
///
/// - secret data = 키체인 값 문자열 바이트 그대로(`go-keyring-base64:…`). Codex 가 auth.json
///   원본을 통째로 저장하는 것과 같은 원칙이다(설계 4.1).
/// - 값 읽기·쓰기는 `CLIKeychain`(security CLI 전용, 5초 제한)만 쓴다.
/// - `liveEmail()` 은 틱마다 불리므로 **속성(mdat)만** 보고, 바뀌었을 때만 값을 읽는다(설계 4.2).
public final class AntigravityConfigIO: ProviderConfigIO, LiveFingerprintReporting,
                                        LiveValueChangeReporting, GuardedLiveWriting,
                                        @unchecked Sendable {
    let keychain: CLIKeychain
    let service: String
    /// 통합 로그인 표시 파일. 기본값을 두지 않는다 — 빠뜨리면 조용히 옛 항목만 읽는다.
    let unifiedMarker: URL
    let clock: @Sendable () -> Date

    /// 값 읽기 실패 뒤 같은 mdat 을 다시 시도하기까지의 간격(설계 4.2-3).
    public static let failedReadRetry: TimeInterval = 5 * 60
    /// "모름" 상태의 확인 읽기 간격: 1분 뒤 처음, 실패하면 5분, 15분(설계 4.1).
    public static let unknownCheckSchedule: [TimeInterval] = [60, 5 * 60, 15 * 60]

    private let lock = NSLock()
    // 4.2 변화 감지 캐시 — "값을 다시 읽을지"를 정하는 데만 쓴다(신원 대조에는 쓰지 않는다).
    private var hasCache = false
    private var cachedMdat: Date?
    /// 캐시한 값을 읽은 항목 — 슬롯이 바뀌면 mdat 이 같아도 다시 읽는다. 다른 슬롯의 값을 직접 읽어도 캐시를
    /// 버린다(`noteReadLocked`) — 지문·바뀐 값은 마지막으로 읽은 항목의 것 하나뿐이라, 캐시만 남으면 이쪽 이메일과
    /// 저쪽 바이트가 짝지어진다.
    private var cachedSlot: AntigravitySlot?
    /// 캐시한 값을 읽기 시작한 시각. 키체인 수정 시각(mdat)은 **초 단위**라, 이 값을 읽은 그 초 안에
    /// 다시 쓰이면 mdat 이 같아 변화를 못 본다. 읽기가 mdat 의 초가 끝난 뒤에 시작됐을 때만 캐시를 믿는다.
    private var cachedReadStart: Date?
    private var cachedEmail: String?
    /// 값 읽기 실패 기록 — 항목마다 따로 둔다. 다른 항목을 읽었다고 이 항목의 대기를 풀지 않는다.
    private var readFailures: [AntigravitySlot: (mdat: Date?, retryAt: Date)] = [:]
    // 라이브 지문(마지막으로 읽은 값의 SHA-256, 로그아웃이면 nil)
    private var fingerprint: Data?
    private var changedValue: Data?
    // "모름" 상태(시간을 넘긴 쓰기 뒤)
    private var unknown = false
    private var unknownAttempts = 0
    private var unknownNextCheck: Date = .distantPast
    /// 실패한 쓰기를 보낸 항목 — 확인도 이 항목을 읽어서 한다.
    private var unknownSlot: AntigravitySlot = .legacy
    /// 쓰기 실패 횟수 — 읽기가 시작된 뒤 쓰기가 실패했는지 가려내는 데 쓴다.
    private var writeFailures = 0

    public init(unifiedMarker: URL,
                keychain: CLIKeychain = CLIKeychain(),
                service: String = AntigravitySecret.keychainService,
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.keychain = keychain
        self.service = service
        self.unifiedMarker = unifiedMarker
        self.clock = clock
    }

    private func currentSlot() throws -> AntigravitySlot { try AntigravitySlot.current(marker: unifiedMarker) }

    public var provider: Provider { .antigravity }
    public var identityIsInSecret: Bool { true }
    public var rollsBackFailedSwitch: Bool { false }

    /// 라이브 상태를 모르는가(시간을 넘긴 쓰기 뒤 확인 전). 카드에 "계정 상태 확인 중"을 보이고,
    /// 그동안 agy 항목에 다른 쓰기와 자동 전환을 하지 않는다.
    public var isLiveStateUnknown: Bool { lock.withLock { unknown } }

    public var liveFingerprint: Data? { lock.withLock { fingerprint } }

    public func takeChangedLiveValue() -> Data? {
        // 다른 경로의 읽기가 그사이 다른 항목을 봤으면 그 값은 넘기지 않는다 — 같은 이메일이면 이 항목의 저장본을
        // 낡은 값으로 덮는다. 이 항목의 값은 캐시가 버려졌으므로 다음 확인이 다시 읽는다.
        // 넘기지 않은 값은 지우지 않는다 — 표시 파일이 잠깐 사라졌을 뿐이면 다음 대사가 넘겨받아야 한다(지문이 이미
        // 바뀐 뒤라 다시 읽어도 "바뀐 값"으로 잡히지 않는다).
        guard let value = lock.withLock({ changedValue }), matchesCurrentSlot(value) else { return nil }
        lock.withLock { if changedValue == value { changedValue = nil } }
        return value
    }

    public func email(fromSecret data: Data) -> String? { AntigravitySecret.parse(data)?.email }
    public func recognizesSecret(_ data: Data) -> Bool { AntigravitySecret.recognizes(data) }

    // MARK: 값 읽기 (모든 경로가 이 함수 하나 — 설계 4.1 마지막 항목)

    /// 라이브 값 바이트(형태 검증 전). 항목이 없으면 nil. 읽기 실패·시간 초과는 throw.
    /// 성공하면 지문을 갱신하고 "모름" 상태를 푼다.
    ///
    /// "모름" 상태의 확인 일정(1분→5분→15분)은 **이 함수에서** 지킨다 — 변화 감지(`liveEmail`)뿐
    /// 아니라 수동 전환의 되저장, 팝오버·자동 전환의 작업 시작 확인도 모두 이 함수를 지나므로,
    /// 예정 시각 전에는 읽지 않고 `liveStateUnknown` 을 던진다(리뷰 1회차 Codex P2-4).
    public func readLiveSecretData() throws -> Data? {
        let slot = try currentSlot()
        let value = try readLiveSecretData(slot: slot)
        // 이 값은 저장본으로 들어간다 — 읽는 사이에 항목이 바뀌었으면 낡은 값으로 저장본을 덮을 수 있다.
        guard try currentSlot() == slot else { throw AntigravityConfigError.slotChangedDuringRead }
        return value
    }

    private func readLiveSecretData(slot: AntigravitySlot) throws -> Data? {
        try confirmWrite(toSlotOtherThan: slot)
        return try readItem(slot: slot, isLive: true)
    }

    /// 쓰기가 실패한 뒤 agy 가 다른 항목으로 옮겨 갔으면, 쓴 항목부터 읽어 "모름"을 푼다 — 다른 항목을 읽은
    /// 것으로는 그 쓰기의 결과를 알 수 없다. 그 값은 agy 가 읽는 값이 아니므로 지문·바뀐 값에 남기지 않는다.
    private func confirmWrite(toSlotOtherThan slot: AntigravitySlot) throws {
        if let written = lock.withLock({ unknown && unknownSlot != slot ? unknownSlot : nil }) {
            _ = try readItem(slot: written, isLive: false)
        }
    }

    private func readItem(slot: AntigravitySlot, isLive: Bool) throws -> Data? {
        let now = clock()
        let (checkingUnknown, epoch): (Bool, Int) = try lock.withLock {
            guard unknown else { return (false, writeFailures) }
            // 읽기 직전에 다른 항목으로의 쓰기가 실패했으면 이 읽기로 확인할 수 없다.
            guard unknownSlot == slot else { throw AntigravityConfigError.liveStateUnknown }
            guard now >= unknownNextCheck else { throw AntigravityConfigError.liveStateUnknown }
            return (true, writeFailures)
        }
        let value: Data?
        do {
            value = try keychain.read(service: service, account: slot.keychainAccount)
        } catch {
            guard checkingUnknown else { throw error }
            lock.withLock {
                // 읽는 사이에 다른 확인 읽기가 "모름"을 풀었거나 새 쓰기가 실패했으면, 이 실패는 지금의
                // 일정과 무관하다 — 새 실패의 일정(1분 뒤 첫 확인)을 덮지 않는다(리뷰 3회차 Codex P2-2).
                guard unknown, writeFailures == epoch else { return }
                unknownAttempts += 1
                let schedule = Self.unknownCheckSchedule
                unknownNextCheck = now.addingTimeInterval(schedule[min(unknownAttempts, schedule.count - 1)])
            }
            throw AntigravityConfigError.liveStateUnknown
        }
        // 읽는 사이에 쓰기가 실패해 "모름"이 새로 켜졌으면, 이 값은 그 쓰기 **전의** 값일 수 있다 —
        // 지문을 바꾸거나 "모름"을 풀지 않는다(리뷰 2회차 Codex P2-1). 확인 일정도 건드리지 않는다
        // (새 실패의 일정이 기준이다 — 리뷰 3회차 Codex P2-2).
        let fresh = lock.withLock { () -> Bool in
            guard writeFailures == epoch else { return false }
            unknown = false
            unknownAttempts = 0
            if isLive { noteReadLocked(value, slot: slot) }
            return true
        }
        guard fresh else { throw AntigravityConfigError.liveStateUnknown }
        return value
    }

    private func noteReadLocked(_ value: Data?, slot: AntigravitySlot) {
        let fp = value.map(AntigravitySecret.fingerprint)
        if fp != fingerprint { changedValue = value }   // 항목이 없으면 앞서 읽은 값도 버린다
        fingerprint = fp
        if cachedSlot != slot { hasCache = false }
    }

    // MARK: 변화 감지 (설계 4.2)

    public func liveEmail() throws -> String? {
        let now = clock()
        // 슬롯은 한 번만 고른다 — 속성과 값을 서로 다른 항목에서 읽어 짝짓지 않게.
        let slot = try currentSlot()
        // 다른 항목으로 보낸 쓰기를 확인한 뒤에는 아래 보통 경로로 간다(이 항목의 캐시·실패 대기를 지킨다).
        try confirmWrite(toSlotOtherThan: slot)
        // "모름" 상태: mdat 과 상관없이 값을 읽어 확인한다. 간격을 늘려 승인창을 쌓지 않는다.
        if isLiveStateUnknown {
            // 예정 시각 전이면 읽지 않고, 읽기에 실패하면 다음 간격으로 미룬다(readLiveSecretData).
            let value = try readLiveSecretData(slot: slot)   // 성공하면 unknown 해제
            return updateCache(value: value, slot: slot, mdat: attributeMdat(slot: slot), readStart: now)
        }

        switch keychain.attributes(service: service, account: slot.keychainAccount) {
        case .unavailable:
            // 키체인 잠김 등 — "변화 없음"으로 본다(값 읽기를 시도하지 않는다).
            // 단, 다른 슬롯에서 읽은 신원을 이 슬롯의 것으로 돌려주지 않는다.
            return lock.withLock { hasCache && cachedSlot == slot ? cachedEmail : nil }
        case .notFound:
            lock.withLock {
                hasCache = true; cachedSlot = slot; cachedMdat = nil; cachedEmail = nil
                readFailures[slot] = nil
                fingerprint = nil
                changedValue = nil
            }
            return nil
        case .found(let mdat):
            let cached: (hit: Bool, email: String?, backingOff: Bool) = lock.withLock {
                if hasCache, cachedSlot == slot, cachedMdat == mdat,
                   Self.cacheCoversMdat(readStart: cachedReadStart, mdat: mdat) {
                    return (true, cachedEmail, false)
                }
                if let mdat, let f = readFailures[slot], f.mdat == mdat, now < f.retryAt { return (false, nil, true) }
                return (false, nil, false)
            }
            if cached.hit { return cached.email }
            if cached.backingOff { throw AntigravityConfigError.valueReadBackingOff }
            do {
                let value = try readLiveSecretData(slot: slot)
                return updateCache(value: value, slot: slot, mdat: mdat, readStart: now)
            } catch {
                lock.withLock {
                    readFailures[slot] = (mdat, now.addingTimeInterval(Self.failedReadRetry))
                }
                throw error
            }
        }
    }

    /// 이 mdat 의 초 안에 일어난 쓰기는 모두 이 읽기보다 먼저였는가. 아니면 같은 초의 다음 쓰기가
    /// mdat 을 바꾸지 않고 지나갈 수 있으니 다음 확인에서 한 번 더 읽는다(값은 그 뒤 몇 초면 믿을 수 있다).
    /// 시계 오차를 감안해 1초를 더 둔다.
    static let mdatResolution: TimeInterval = 2

    static func cacheCoversMdat(readStart: Date?, mdat: Date?) -> Bool {
        // mdat 을 못 얻는 항목은 시각으로 가를 수 없다 — 예전처럼 캐시를 쓴다(매 틱 읽기 방지).
        guard let mdat else { return true }
        guard let readStart else { return false }
        return readStart >= mdat.addingTimeInterval(mdatResolution)
    }

    private func attributeMdat(slot: AntigravitySlot) -> Date? {
        if case .found(let m) = keychain.attributes(service: service, account: slot.keychainAccount) { return m }
        return nil
    }

    /// 읽은 값으로 캐시를 갱신하고 이메일을 돌려준다. 형태 검증에 실패한 값은 "없는 것"(nil)이다 —
    /// 따로 읽은 이메일로 대신하지 않는다(설계 4.1).
    private func updateCache(value: Data?, slot: AntigravitySlot, mdat: Date?, readStart: Date) -> String? {
        let email = value.flatMap { AntigravitySecret.parse($0)?.email }
        lock.withLock {
            // 읽은 뒤 여기까지 오는 사이에 다른 읽기가 다른 값을 봤으면 캐시하지 않는다(다음에 다시 읽는다).
            hasCache = fingerprint == value.map(AntigravitySecret.fingerprint)
            cachedSlot = slot
            cachedMdat = value == nil ? nil : mdat
            cachedReadStart = readStart
            cachedEmail = email
            readFailures[slot] = nil
        }
        return email
    }

    public func liveIdentity() throws -> ProviderIdentity? {
        guard let value = try readLiveSecretData(),
              let cred = AntigravitySecret.parse(value) else { return nil }
        return ProviderIdentity(emailAddress: cred.email, organizationName: "", tierDescription: "")
    }

    public func readStableLiveSecretData(gap: Duration) async -> (data: Data, email: String)? {
        // 두 읽기는 `security` 실행이라 공용 스레드 풀 밖에서 한다(BlockingIO).
        guard let d1 = await BlockingIO.run({ try? self.readLiveSecretData() }) else { return nil }
        try? await Task.sleep(for: gap)
        guard let d2 = await BlockingIO.run({ try? self.readLiveSecretData() }), d1 == d2,
              let email = AntigravitySecret.parse(d2)?.email else { return nil }
        return (d2, email)
    }

    // MARK: 쓰기 (설계 4.1 · 4.5)

    /// 저장된 값을 라이브 키체인 항목에 쓴다. **되돌리지 않는다**(설계 4.5).
    /// - 형태 검증을 통과한 값만 쓴다.
    /// - 라이브 값이 있으면 형식(접두사·최상위 키)이 같은지 먼저 본다.
    /// - 값의 로그인 종류가 agy 가 지금 읽는 항목과 같을 때만 그 항목에 쓴다. 다르면 `loginKindMismatch` —
    ///   agy 가 읽지 않는 항목에 쓰면 전환된 것처럼 보이기만 한다. 표시 파일은 agy 의 것이라 만들거나 지우지 않는다.
    /// - 시간 초과든 다른 실패든 쓰기가 실패하면 항목이 바뀌지 않았다고 가정하지 않고 "모름"으로
    ///   둔다 — 값을 읽어 확인할 때까지 다른 쓰기와 자동 전환을 하지 않는다.
    public func writeLiveSecretData(_ data: Data) throws {
        try write(data, requiringLiveFingerprint: nil)
    }

    /// 쓰기 직전에 읽은 라이브 값의 지문이 `expected` 와 같을 때만 쓴다. 자동 전환은 기대 상태를
    /// 확인한 뒤에도 이 읽기와 쓰기 사이의 값을 그 기대값으로 다시 검증한다 — 형식만 보면 그사이 끝난
    /// 새 agy 로그인을 덮는다(리뷰 1회차 Codex P1-3). 다르면 `liveChangedBeforeWrite`.
    public func writeLiveSecretData(_ data: Data, ifLiveFingerprint expected: Data?) throws {
        try write(data, requiringLiveFingerprint: .some(expected))
    }

    public func writeLiveSecretData(_ data: Data, ifLiveFingerprint expected: Data?,
                                    stillValid: () -> Bool) throws {
        try write(data, requiringLiveFingerprint: .some(expected), stillValid: stillValid)
    }

    /// 이 저장본을 지금 라이브에 쓸 수 있는 로그인 종류인가(표시 파일 확인만 — 키체인을 읽지 않는다). 자동 전환이
    /// 쓸 수 없는 후보를 고르지 않게 미리 본다. 최종 확인은 쓰기 경로가 다시 한다.
    public func matchesCurrentSlot(_ data: Data) -> Bool {
        guard let cred = AntigravitySecret.parse(data), let slot = try? currentSlot() else { return false }
        return cred.isUnified == (slot == .unified)
    }

    private func write(_ data: Data, requiringLiveFingerprint expected: Data??,
                       stillValid: () -> Bool = { true }) throws {
        guard !isLiveStateUnknown else { throw AntigravityConfigError.liveStateUnknown }
        guard let target = AntigravitySecret.parse(data) else { throw AntigravityConfigError.unrecognizedSecret }
        let slot = try currentSlot()
        guard target.isUnified == (slot == .unified) else { throw AntigravityConfigError.loginKindMismatch }
        let live = try readLiveSecretData(slot: slot)
        if case .some(let want) = expected, live.map(AntigravitySecret.fingerprint) != want {
            throw AntigravityConfigError.liveChangedBeforeWrite
        }
        // 마지막 읽기 뒤, 실제 쓰기 바로 앞에서 다시 본다(설정·활성 리비전·대상 등록).
        guard stillValid() else { throw AntigravityConfigError.liveChangedBeforeWrite }
        guard !isLiveStateUnknown else { throw AntigravityConfigError.liveStateUnknown }
        if let live, !AntigravitySecret.sameShape(live, data) {
            throw AntigravityConfigError.liveFormatChanged
        }
        // 읽는 사이에 agy 가 다른 항목으로 옮겨 갔으면(로그인·로그아웃) 쓰지 않는다.
        guard try currentSlot() == slot else { throw AntigravityConfigError.liveChangedBeforeWrite }
        do {
            try keychain.write(service: service, account: slot.keychainAccount, data: data)
        } catch CLIKeychainError.valueNotSendable {
            throw CLIKeychainError.valueNotSendable   // 보내지 않았다 — 항목은 그대로다
        } catch {
            let now = clock()
            lock.withLock {
                writeFailures += 1
                unknown = true
                unknownSlot = slot
                unknownAttempts = 0
                unknownNextCheck = now.addingTimeInterval(Self.unknownCheckSchedule[0])
                hasCache = false
            }
            throw error
        }
        // Mobius 자신이 쓴 뒤에는 캐시를 비운다(다음 liveEmail 이 값을 읽는다). 지문은 방금 쓴
        // 값으로 맞춘다 — 자기 쓰기를 "외부 변경"으로 다시 세지 않게.
        lock.withLock {
            hasCache = false
            fingerprint = AntigravitySecret.fingerprint(data)
            changedValue = nil
        }
    }
}
