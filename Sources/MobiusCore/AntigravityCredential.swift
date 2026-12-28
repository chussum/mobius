import CryptoKit
import Foundation

/// agy 키체인 값에서 꺼낸 자격증명. 실측(agy 1.5.12, 2026-11-19) 형태:
/// `go-keyring-base64:` + base64(JSON)
/// `{"token":{"access_token","token_type","refresh_token","expiry"(RFC3339),"expires_in"},
///   "auth_method":"consumer","id_token_email":"…"}`
public struct AntigravityCredential: Equatable, Sendable {
    public let email: String
    public let accessToken: String
    public let refreshToken: String
    public let tokenType: String
    public let expiry: Date
    /// JSON 최상위 키 집합 — 설치 전 라이브 값과 형식이 같은지 비교하는 데 쓴다(설계 5절).
    public let topLevelKeys: Set<String>
    /// agy 1.5.30+ 의 통합 로그인(`"unified": true`)인가. 저장 슬롯(`AntigravitySlot`)과 토큰을 갱신할 수
    /// 있는 OAuth client 가 옛 로그인과 다르다.
    public let isUnified: Bool

    /// 토큰이 만료됐고 **agy 만** 갱신할 수 있는가. 통합 로그인의 refresh 토큰은 Mobius 가 아는 옛 client 로
    /// 갱신되지 않는다는 보고가 있어(`unauthorized_client` — 직접 확인하지 않음) 요청을 보내지 않고 agy 가 키체인에 새
    /// 토큰을 쓸 때까지 기다린다.
    public func awaitsAgyRefresh(now: Date) -> Bool {
        isUnified && expiry <= now.addingTimeInterval(AntigravityTokenSource.expiryMargin)
    }
}

/// agy 가 자격증명을 두는 키체인 항목. agy 1.5.30+ 는 표시 파일(`~/.gemini/antigravity-unified-session`)이
/// 있으면 통합 항목만, 없으면 옛 항목만 읽는다. 다른 쪽 항목이 남아 있어도 낡은 값일 수 있으므로 대신 읽지 않는다.
public enum AntigravitySlot: Equatable, Sendable {
    case legacy, unified

    public var keychainAccount: String {
        self == .unified ? AntigravitySecret.unifiedKeychainAccount : AntigravitySecret.keychainAccount
    }

    /// 표시 파일로 슬롯을 고른다(파일 확인 한 번 — 승인창 없음). "없음"은 ENOENT·ENOTDIR 뿐이고, 권한 오류 등
    /// 확인할 수 없는 경우는 옛 항목으로 넘겨짚지 않고 throw 한다.
    public static func current(marker: URL) throws -> AntigravitySlot {
        var st = stat()
        if stat(marker.path, &st) == 0 { return .unified }
        let code = errno
        guard code == ENOENT || code == ENOTDIR else { throw AntigravityConfigError.slotUnreadable(errno: code) }
        return .legacy
    }
}

/// agy 키체인 값의 형태 검증과 해석(순수 함수). 저장·조회·설치가 모두 이 함수를 쓴다(설계 4.1).
/// **실측한 형태만 받는다** — 다른 값이 나오면 등록하지 않고, 실측 뒤에 넓힌다.
public enum AntigravitySecret {
    public static let prefix = "go-keyring-base64:"
    public static let keychainService = "gemini"
    /// 옛 항목(agy 1.5.29 이하, 또는 표시 파일이 없을 때).
    public static let keychainAccount = "antigravity"
    /// 통합 로그인 항목(agy 1.5.30+, 표시 파일이 있을 때).
    public static let unifiedKeychainAccount = "antigravity-unified"
    /// 통합 로그인에서 없을 수 있는 최상위 키(agy 1.5.30·1.6.4 바이너리의 omitempty 필드).
    /// 통합 로그인끼리의 형식 비교에서만 빼고, 저장·설치하는 바이트에는 그대로 남는다.
    static let unifiedOptionalKeys: Set<String> = ["writer_id", "user_tier", "tier_display_name", "id_token_hd"]

    public static func parse(_ data: Data) -> AntigravityCredential? {
        guard let text = String(data: data, encoding: .utf8), text.hasPrefix(prefix),
              let decoded = Data(base64Encoded: String(text.dropFirst(prefix.count))),
              let obj = (try? JSONSerialization.jsonObject(with: decoded)) as? [String: Any],
              let token = obj["token"] as? [String: Any],
              let access = token["access_token"] as? String, !access.isEmpty,
              let refresh = token["refresh_token"] as? String, !refresh.isEmpty,
              let type = token["token_type"] as? String, !type.isEmpty,
              let expiryText = token["expiry"] as? String,
              let expiry = RFC3339.date(from: expiryText),
              let email = obj["id_token_email"] as? String, email.contains("@"),
              obj["auth_method"] as? String == "consumer"
        else { return nil }
        // expires_in 은 있으면 숫자여야 한다(Bool 이 NSNumber 로 오는 것은 거른다).
        if let raw = token["expires_in"] {
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        }
        // unified 도 있으면 Bool 이어야 한다. 없으면 옛 로그인이다(omitempty).
        var unified = false
        if let raw = obj["unified"] {
            guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
            unified = n.boolValue
        }
        return AntigravityCredential(email: email, accessToken: access, refreshToken: refresh,
                                     tokenType: type, expiry: expiry,
                                     topLevelKeys: Set(obj.keys), isUnified: unified)
    }

    public static func recognizes(_ data: Data) -> Bool { parse(data) != nil }

    /// 라이브 값과 설치할 값의 형식이 같은가 — 접두사, 로그인 종류(unified), 최상위 키 집합 비교.
    /// 통합 로그인은 `unifiedOptionalKeys` 의 유무만 다른 것을 같은 형식으로 본다. 옛 로그인은 정확히 같아야 한다.
    /// agy 업데이트로 값 형식이 바뀌었으면 설치를 멈춘다(설계 5절 마지막 행).
    public static func sameShape(_ a: Data, _ b: Data) -> Bool {
        guard let x = parse(a), let y = parse(b) else { return false }
        guard x.isUnified == y.isUnified else { return false }
        let ignored = x.isUnified ? unifiedOptionalKeys : []
        return x.topLevelKeys.subtracting(ignored) == y.topLevelKeys.subtracting(ignored)
    }

    /// 값 비교용 지문(SHA-256). 메모리에만 두고 출력하지 않는다.
    public static func fingerprint(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    /// refresh 토큰이 거부된 계정의 게이지 백오프. **거부된 그 저장값**의 지문을 함께 쥔다 —
    /// 사용자가 `agy` 로 다시 로그인해 저장값이 바뀌면 백오프가 끝나기 전이라도 풀린다.
    /// UUID 만으로 막으면 재로그인한 계정이 24시간 동안 게이지·폴·후보 확인에서 빠진다
    /// (실패 기록 19 와 같은 래치 — 켜는 경로만 있고 끄는 경로가 없다).
    public struct DeadMark: Equatable, Sendable {
        public let until: Date
        public let fingerprint: Data
        public init(until: Date, secret: Data) {
            self.until = until
            self.fingerprint = AntigravitySecret.fingerprint(secret)
        }
        /// 지금 저장된 값으로 조회를 막는가.
        public func blocks(now: Date, currentSecret: Data) -> Bool {
            now < until && AntigravitySecret.fingerprint(currentSecret) == fingerprint
        }
    }

    /// 테스트·격리 환경용 값 생성기 (실측 형태 그대로).
    public static func make(email: String, accessToken: String = "at", refreshToken: String = "rt",
                            expiry: String = "2026-11-19T23:11:25.245645+09:00",
                            authMethod: String = "consumer", extra: [String: Any] = [:]) -> Data {
        var json: [String: Any] = [
            "token": ["access_token": accessToken, "token_type": "Bearer",
                      "refresh_token": refreshToken, "expiry": expiry, "expires_in": 3599],
            "auth_method": authMethod,
            "id_token_email": email,
        ]
        json.merge(extra) { _, new in new }
        let body = try! JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        return Data((prefix + body.base64EncodedString()).utf8)
    }
}

/// RFC3339 시각 해석 — 소수부가 있는 형태(자릿수 무관)와 없는 형태를 모두 받는다.
/// `ISO8601DateFormatter` 하나로는 둘 다 읽지 못하고, 6자리 소수부(실측 `.245645`)도 옵션에 따라
/// 실패한다. 소수부를 떼어 정수 초로 해석한 뒤 더한다(설계 4.3 「시각 해석」).
public enum RFC3339 {
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func date(from text: String) -> Date? {
        guard let tIndex = text.firstIndex(where: { $0 == "T" || $0 == "t" }),
              let dot = text[tIndex...].firstIndex(of: ".") else {
            return formatter.date(from: text)
        }
        let afterDot = text.index(after: dot)
        let digitsEnd = text[afterDot...].firstIndex(where: { !$0.isNumber }) ?? text.endIndex
        let digits = text[afterDot..<digitsEnd]
        guard !digits.isEmpty, let fraction = Double("0." + digits) else { return nil }
        let whole = String(text[..<dot]) + String(text[digitsEnd...])
        return formatter.date(from: whole)?.addingTimeInterval(fraction)
    }
}
