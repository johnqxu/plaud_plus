// SPDX-License-Identifier: MPL-2.0
import CommonCrypto
import CryptoKit
import Foundation
import Security

// MARK: - Stage & Safety Guardrails

public enum V20AuthStage: String, Equatable, Sendable {
    case readOnly = "read-only"
    case genKeyProbe = "gen-key-probe"
}

public enum V20GuardrailError: Error, Equatable, CustomStringConvertible, Sendable {
    case cliTokenArgumentForbidden(String)
    case endpointBlockedInStage(method: String, path: String, stage: V20AuthStage)
    case genKeyRiskFlagRequired
    case genKeyInteractiveTTYRequired
    case genKeyConfirmationMismatch
    case nonFirstPartyDomain(String)
    case redirectLoop

    public var description: String {
        switch self {
        case .cliTokenArgumentForbidden(let arg):
            return "安全拦截：禁止通过命令行参数 \(arg) 传入凭据。"
        case .endpointBlockedInStage(let method, let path, let stage):
            return "安全拦截：当前阶段 --stage \(stage.rawValue) 禁止调用 \(method) \(path)。"
        case .genKeyRiskFlagRequired:
            return "安全拦截：未通过操作授权检查。"
        case .genKeyInteractiveTTYRequired:
            return "安全拦截：未通过操作授权检查。"
        case .genKeyConfirmationMismatch:
            return "安全拦截：未通过操作授权检查。"
        case .nonFirstPartyDomain(let domain):
            return "安全拦截：拒绝跳转到非 Plaud 官方 HTTPS 域名（\(domain)）。"
        case .redirectLoop:
            return "安全拦截：区域重定向超过单次上限（疑似重定向循环），已中止。"
        }
    }
}

public enum V20EndpointGuardrail {
    public static let genKeyConfirmationPhrase = "PROBE GEN_KEY"

    public static let readOnlyAllowed: Set<String> = [
        "GET /user-app/profile/account/me",
        "GET /device-app/device/list",
        "POST /device-app/device/check-sn-info",
        "POST /device-app/device/sn-sign"
    ]

    public static let genKeyProbeAllowed: Set<String> = readOnlyAllowed.union([
        "POST /device-app/e2ee/gen_key"
    ])

    private static let forbiddenTokenFlags: Set<String> = [
        "--token", "-t", "--user-token", "--access-token", "--bearer", "--pld-ut", "--plaud-ut"
    ]

    public static func validateCLIArguments(_ args: [String]) throws {
        for arg in args {
            let lower = arg.lowercased()
            if forbiddenTokenFlags.contains(lower) {
                throw V20GuardrailError.cliTokenArgumentForbidden(arg)
            }
            for flag in forbiddenTokenFlags where flag.hasPrefix("--") && lower.hasPrefix(flag + "=") {
                throw V20GuardrailError.cliTokenArgumentForbidden(flag)
            }
        }
    }

    public static func normalizedPath(_ rawPath: String) -> String {
        let noQuery = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath
        return noQuery.hasPrefix("/") ? noQuery : "/" + noQuery
    }

    public static func validateEndpoint(method: String, path: String, stage: V20AuthStage) throws {
        let key = "\(method.uppercased()) \(normalizedPath(path))"
        let allowed = (stage == .readOnly) ? readOnlyAllowed : genKeyProbeAllowed
        guard allowed.contains(key) else {
            throw V20GuardrailError.endpointBlockedInStage(
                method: method.uppercased(),
                path: normalizedPath(path),
                stage: stage
            )
        }
    }

    public static func validateGenKeyProbeGate(
        acknowledgedRiskFlag: Bool,
        isInteractiveTTY: Bool,
        confirmationInput: String?
    ) throws {
        guard acknowledgedRiskFlag else {
            throw V20GuardrailError.genKeyRiskFlagRequired
        }
        guard isInteractiveTTY else {
            throw V20GuardrailError.genKeyInteractiveTTYRequired
        }
        guard confirmationInput?.trimmingCharacters(in: .whitespacesAndNewlines) == genKeyConfirmationPhrase else {
            throw V20GuardrailError.genKeyConfirmationMismatch
        }
    }
}

// MARK: - Mandatory Redaction Helpers

public enum V20Redactor {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Prefix(_ data: Data, hexChars: Int = 8) -> String {
        String(sha256Hex(data).prefix(max(4, min(64, hexChars))))
    }

    public static func sha256Prefix(_ text: String, hexChars: Int = 8) -> String {
        sha256Prefix(Data(text.utf8), hexChars: hexChars)
    }

    public static func redactSerial(_ serial: String) -> String {
        let trimmed = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "<empty SN>" }
        let prefix = trimmed.count >= 3 ? String(trimmed.prefix(3)) : ""
        let stars = String(repeating: "*", count: max(3, trimmed.count - prefix.count))
        return "\(prefix)\(stars) (\(trimmed.count) chars, sha256:\(sha256Prefix(trimmed)))"
    }

    public static func redactToken(_ token: String) -> String {
        "<redacted-token len=\(token.count) sha256:\(sha256Prefix(token))>"
    }

    public static func redactBindToken(_ bindToken: String) -> String {
        "<redacted-bindToken len=\(bindToken.count) sha256:\(sha256Prefix(bindToken))>"
    }

    public static func redactEmail(_ email: String) -> String {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "<empty email>" }
        return "<redacted-email sha256:\(sha256Prefix(trimmed.lowercased()))>"
    }

    /// Strips JWTs, PEM blocks, emails, 16-char Plaud serial numbers, and long Base64 blobs
    /// from error messages before printing to logs or stdout.
    public static func scrubErrorMessage(_ raw: String, maxLength: Int = 180) -> String {
        var text = raw.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        let patterns: [(String, String)] = [
            ("-----BEGIN [A-Z ]+-----[^-]*-----END [A-Z ]+-----", "<redacted-pem>"),
            ("eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}", "<redacted-jwt>"),
            ("[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}", "<redacted-email>"),
            ("\\b8[68][01238][0-9A-Za-z]{13}\\b", "<redacted-sn>"),
            ("[A-Za-z0-9+/=_-]{40,}", "<redacted-blob>")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
            }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > maxLength {
            return String(text.prefix(maxLength)) + "…"
        }
        return text
    }
}

// MARK: - First-Party Region Domain Guard

public enum V20PlaudRegion: String, Equatable, Sendable {
    case auto = "auto"
    case cn = "cn"
    case global = "global"
}

public enum V20DomainGuard {
    public static let defaultBaseURL = "https://api.plaud.ai"
    public static let defaultGlobalBaseURL = "https://api.plaud.ai"
    public static let defaultCNBaseURL = "https://api.plaud.cn"

    public static let regionHostMap: [String: String] = [
        "aws:ap-southeast-1": "https://api-apse1.plaud.ai",
        "aws:us-east-1": "https://api-use1.plaud.ai",
        "aws:eu-central-1": "https://api-euc1.plaud.ai",
        "aws:us-west-2": "https://api-usw2.plaud.ai",
        "aws:cn-northwest-1": "https://api.plaud.cn",
        "aws:cn-north-1": "https://api.plaud.cn"
    ]

    public static func isCNRegionClaim(_ region: String?) -> Bool {
        guard let raw = region?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return false
        }
        if ["cn", "china", "zh", "zh-cn", "zh_cn"].contains(raw) { return true }
        if raw.hasPrefix("cn-") || raw.hasPrefix("cn_")
            || raw.hasPrefix("aliyun:") || raw.hasPrefix("alicloud:")
            || raw.hasPrefix("aws:cn-") || raw.hasPrefix("tencent:")
            || raw.hasPrefix("huawei:cn-") {
            return true
        }
        return raw.contains(":cn-")
    }

    public static func host(forRegionClaim region: String?, preferredRegion: V20PlaudRegion = .auto) -> String {
        switch preferredRegion {
        case .cn:
            return defaultCNBaseURL
        case .global:
            guard let region else { return defaultGlobalBaseURL }
            return regionHostMap[region.lowercased()] ?? defaultGlobalBaseURL
        case .auto:
            guard let region else { return defaultGlobalBaseURL }
            let lower = region.lowercased()
            if let mapped = regionHostMap[lower] { return mapped }
            if isCNRegionClaim(lower) { return defaultCNBaseURL }
            return defaultGlobalBaseURL
        }
    }

    public static func detectedRegion(forBaseURL rawURL: String) -> V20PlaudRegion? {
        guard let comps = URLComponents(string: rawURL),
              let host = comps.host?.lowercased()
        else { return nil }
        if host == "api.plaud.cn" || (host.hasPrefix("api-") && host.hasSuffix(".plaud.cn")) {
            return .cn
        }
        if host == "api.plaud.ai" || (host.hasPrefix("api-") && host.hasSuffix(".plaud.ai")) {
            return .global
        }
        return nil
    }

    private static func matchesPlaudAPIHost(_ host: String, suffix: String) -> Bool {
        if host == "api" + suffix { return true }
        guard host.hasPrefix("api-"), host.hasSuffix(suffix) else { return false }
        let label = host.dropLast(suffix.count)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        return !label.isEmpty && label.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    public static func isFirstPartyPlaudAPI(_ rawURL: String, region: V20PlaudRegion = .auto) -> Bool {
        guard let comps = URLComponents(string: rawURL),
              comps.scheme?.lowercased() == "https",
              comps.user == nil,
              comps.password == nil,
              comps.port == nil,
              let host = comps.host?.lowercased(),
              comps.query == nil,
              comps.fragment == nil,
              comps.path.isEmpty || comps.path == "/"
        else { return false }

        switch region {
        case .global:
            return matchesPlaudAPIHost(host, suffix: ".plaud.ai")
        case .cn:
            return matchesPlaudAPIHost(host, suffix: ".plaud.cn")
        case .auto:
            return matchesPlaudAPIHost(host, suffix: ".plaud.ai")
                || matchesPlaudAPIHost(host, suffix: ".plaud.cn")
        }
    }

    public static func normalizeBaseURL(_ rawURL: String, region: V20PlaudRegion = .auto) throws -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard isFirstPartyPlaudAPI(trimmed, region: region) else {
            throw V20GuardrailError.nonFirstPartyDomain(V20Redactor.scrubErrorMessage(trimmed, maxLength: 80))
        }
        return trimmed
    }

    public static func resolveInitialTarget(
        preferredRegion: V20PlaudRegion,
        baseURLOverride: String?,
        tokenRegionClaim: String?
    ) throws -> (baseURL: String, effectiveRegion: V20PlaudRegion) {
        if let override = baseURLOverride {
            let normalized = try normalizeBaseURL(override, region: preferredRegion)
            let effective = preferredRegion == .auto ? (detectedRegion(forBaseURL: normalized) ?? .auto) : preferredRegion
            return (normalized, effective)
        }
        switch preferredRegion {
        case .cn:
            return (defaultCNBaseURL, .cn)
        case .global:
            return (host(forRegionClaim: tokenRegionClaim, preferredRegion: .global), .global)
        case .auto:
            let inferred = host(forRegionClaim: tokenRegionClaim, preferredRegion: .auto)
            let effective: V20PlaudRegion = isCNRegionClaim(tokenRegionClaim) ? .cn : .auto
            return (inferred, effective)
        }
    }
}

// MARK: - Offline JWT Inspector & BindToken Derivation

public enum V20TokenError: Error, Equatable, CustomStringConvertible, Sendable {
    case emptyToken
    case malformedJWT
    case unreadablePayload
    case missingSubject

    public var description: String {
        switch self {
        case .emptyToken: return "未提供会话 Token。"
        case .malformedJWT: return "Token 不是合法的三段式 JWT（header.payload.signature）。"
        case .unreadablePayload: return "无法解码 JWT Payload（Base64URL 或 JSON 非法）。"
        case .missingSubject: return "JWT Payload 缺少 sub（user_id）字段，无法推导 bindToken。"
        }
    }
}

/// Strictly redacted summary safe for printing or logging.
public struct V20TokenSummary: Equatable, Sendable, CustomStringConvertible {
    public let tokenLength: Int
    public let tokenSHA256Prefix: String
    public let tokenType: String?
    public let isUserToken: Bool
    public let isWorkspaceToken: Bool
    public let regionClaim: String?
    public let inferredBaseURL: String
    public let expiresAt: Date?
    public let isExpired: Bool
    public let subjectLength: Int
    public let subjectSHA256Prefix: String
    public let bindTokenLength: Int
    public let bindTokenSHA256Prefix: String

    public var description: String {
        let kind: String
        if isUserToken { kind = "UT (User Token)" }
        else if isWorkspaceToken { kind = "WT (Workspace Token - 不适用于 /device-app/device/sn-sign)" }
        else { kind = tokenType ?? "unknown" }
        let expText = isExpired ? "EXPIRED" : (expiresAt != nil ? "valid" : "no-exp")
        return "tokenLen=\(tokenLength) sha256:\(tokenSHA256Prefix) type=\(kind) region=\(regionClaim ?? "none") -> \(inferredBaseURL) exp=\(expText) bindToken(len=\(bindTokenLength), sha256:\(bindTokenSHA256Prefix))"
    }
}

/// Holds live secret material strictly in memory; `description` is always redacted.
public struct V20TokenMaterial: Sendable, CustomStringConvertible {
    public let rawToken: String
    public let rawSubject: String
    public let bindToken32: String
    public let summary: V20TokenSummary

    public var description: String { summary.description }
}

public enum V20JWTInspector {
    /// Accepts raw JWT, quoted string, `Bearer <jwt>`, or JSON blob copied from browser storage.
    public static func normalizeTokenInput(_ raw: String) -> String {
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.hasPrefix("{"), let data = token.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["plaud-UT", "plaud_ut", "pld_ut", "pld_tokenstr", "tokenstr", "user_token", "access_token", "token", "accessToken"] {
                if let val = obj[key] as? String, !val.isEmpty {
                    token = val.trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
        }
        var changed = true
        while changed {
            changed = false
            if token.count >= 2,
               (token.hasPrefix("\"") && token.hasSuffix("\"")) || (token.hasPrefix("'") && token.hasSuffix("'")) {
                token = String(token.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
            }
            if token.lowercased().hasPrefix("bearer ") {
                token = String(token.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
            }
        }
        return token
    }

    /// Derives the 32-character Protocol V20 BLE `bindToken` (`user_id` right-padded with `'0'`).
    public static func deriveBindToken(subject: String, protocolVersion: Int = 20) -> String {
        let targetLength = protocolVersion >= 9 ? 32 : 16
        if subject.count >= targetLength {
            return String(subject.prefix(targetLength))
        }
        return subject + String(repeating: "0", count: targetLength - subject.count)
    }

    public static func inspect(_ rawInput: String, now: Date = Date()) throws -> V20TokenMaterial {
        let token = normalizeTokenInput(rawInput)
        guard !token.isEmpty else { throw V20TokenError.emptyToken }

        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty }) else {
            throw V20TokenError.malformedJWT
        }
        guard let payloadData = V20Fernet.base64urlDecode(String(parts[1])),
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
        else {
            throw V20TokenError.unreadablePayload
        }
        guard let sub = payload["sub"] as? String, !sub.isEmpty else {
            throw V20TokenError.missingSubject
        }

        let typ = payload["typ"] as? String
        let wid = payload["wid"] as? String
        let mid = payload["mid"] as? String
        let region = payload["region"] as? String
        let isWorkspaceToken = (wid != nil && !(wid?.isEmpty ?? true)) || (mid != nil && !(mid?.isEmpty ?? true))
            || (typ?.uppercased() == "WT")
        let isUserToken = (typ?.uppercased() == "UT") && !isWorkspaceToken

        var expiresAt: Date? = nil
        if let expNum = payload["exp"] as? NSNumber {
            let secs = expNum.doubleValue
            if secs.isFinite && secs > 0 {
                expiresAt = Date(timeIntervalSince1970: secs > 10_000_000_000 ? secs / 1000.0 : secs)
            }
        }
        let isExpired = expiresAt.map { $0 <= now } ?? false
        let bindToken = deriveBindToken(subject: sub, protocolVersion: 20)

        let summary = V20TokenSummary(
            tokenLength: token.count,
            tokenSHA256Prefix: V20Redactor.sha256Prefix(token),
            tokenType: typ,
            isUserToken: isUserToken,
            isWorkspaceToken: isWorkspaceToken,
            regionClaim: region,
            inferredBaseURL: V20DomainGuard.host(forRegionClaim: region),
            expiresAt: expiresAt,
            isExpired: isExpired,
            subjectLength: sub.count,
            subjectSHA256Prefix: V20Redactor.sha256Prefix(sub),
            bindTokenLength: bindToken.count,
            bindTokenSHA256Prefix: V20Redactor.sha256Prefix(bindToken)
        )
        return V20TokenMaterial(rawToken: token, rawSubject: sub, bindToken32: bindToken, summary: summary)
    }
}

// MARK: - Fernet (`X-Encrypt-Response: 1`) Decryption

public enum V20FernetError: Error, Equatable, CustomStringConvertible, Sendable {
    case missingKey
    case invalidKeyLength
    case invalidBase64
    case invalidTokenFormat
    case invalidHMAC
    case cryptoFailure(Int32)

    public var description: String {
        switch self {
        case .missingKey: return "响应头包含 x-encrypt-response: 1，但未提供 Fernet 解密密钥。"
        case .invalidKeyLength: return "Fernet 密钥解码长度非法（必须为 32 字节）。"
        case .invalidBase64: return "Fernet 令牌 Base64URL 解码失败。"
        case .invalidTokenFormat: return "Fernet 令牌版本字节或长度非法（需 >=73 字节且首字节为 0x80）。"
        case .invalidHMAC: return "Fernet HMAC-SHA256 校验失败（密钥不匹配或密文被篡改）。"
        case .cryptoFailure(let status): return "AES-128-CBC 加解密失败（CCCryptorStatus=\(status)）。"
        }
    }
}

public enum V20Fernet {
    public static func base64urlDecode(_ s: String) -> Data? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = t.count % 4
        if rem == 1 { return nil }
        if rem > 0 { t += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: t)
    }

    public static func base64urlEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    public static func decrypt(token: String, keyBase64URL: String) throws -> Data {
        guard let key = base64urlDecode(keyBase64URL), key.count == 32 else {
            throw V20FernetError.invalidKeyLength
        }
        guard let raw = base64urlDecode(token) else {
            throw V20FernetError.invalidBase64
        }
        // 1 (version) + 8 (timestamp) + 16 (IV) + >=16 (1 AES block) + 32 (HMAC-SHA256) = 73 bytes
        guard raw.count >= 73, raw[raw.startIndex] == 0x80 else {
            throw V20FernetError.invalidTokenFormat
        }
        let body = raw.prefix(raw.count - 32)
        let mac = raw.suffix(32)
        let signingKey = SymmetricKey(data: key.prefix(16))
        guard HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: body, using: signingKey) else {
            throw V20FernetError.invalidHMAC
        }
        let ivStart = raw.startIndex.advanced(by: 9)
        let ivEnd = raw.startIndex.advanced(by: 25)
        let ctEnd = raw.startIndex.advanced(by: raw.count - 32)
        let iv = raw.subdata(in: ivStart..<ivEnd)
        let ct = raw.subdata(in: ivEnd..<ctEnd)
        guard !ct.isEmpty, ct.count % kCCBlockSizeAES128 == 0 else {
            throw V20FernetError.invalidTokenFormat
        }
        return try aes128CBC(operation: CCOperation(kCCDecrypt), input: ct, key: Data(key.suffix(16)), iv: iv)
    }

    /// Standard Fernet encryption helper used by offline self-tests and unit tests.
    public static func encrypt(
        plaintext: Data,
        keyBase64URL: String,
        timestamp: UInt64 = UInt64(Date().timeIntervalSince1970),
        iv: Data? = nil
    ) throws -> String {
        guard let key = base64urlDecode(keyBase64URL), key.count == 32 else {
            throw V20FernetError.invalidKeyLength
        }
        let actualIV: Data
        if let iv {
            guard iv.count == kCCBlockSizeAES128 else { throw V20FernetError.invalidTokenFormat }
            actualIV = iv
        } else {
            var bytes = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            actualIV = Data(bytes)
        }
        let ct = try aes128CBC(operation: CCOperation(kCCEncrypt), input: plaintext, key: Data(key.suffix(16)), iv: actualIV)
        var body = Data([0x80])
        var tsBE = timestamp.bigEndian
        withUnsafeBytes(of: &tsBE) { body.append(contentsOf: $0) }
        body.append(actualIV)
        body.append(ct)
        let mac = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: key.prefix(16)))
        body.append(contentsOf: mac)
        return base64urlEncode(body)
    }

    private static func aes128CBC(operation: CCOperation, input: Data, key: Data, iv: Data) throws -> Data {
        var out = Data(count: input.count + kCCBlockSizeAES128)
        let outCapacity = out.count
        var moved = 0
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outBuf in
            input.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress, key.count,
                            ivBuf.baseAddress,
                            inBuf.baseAddress, input.count,
                            outBuf.baseAddress, outCapacity,
                            &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw V20FernetError.cryptoFailure(status)
        }
        out.removeSubrange(moved..<out.count)
        return out
    }
}

// MARK: - API Response Decoding & Domain Parsers

public enum V20APIError: Error, Equatable, CustomStringConvertible, Sendable {
    case httpStatus(Int, String)
    case malformedJSON
    case unauthorized(status: Int, message: String)
    case invalidToken(status: Int, message: String)
    case businessError(status: Int, message: String)
    case missingField(String)
    case invalidSignatureLength(expected: Int, actual: Int)
    case invalidRSAKey(String)

    public var description: String {
        switch self {
        case .httpStatus(let code, let hint): return "HTTP \(code): \(hint)"
        case .malformedJSON: return "响应体不是合法 JSON 对象。"
        case .unauthorized(let status, let msg): return "鉴权失效 (status=\(status)): \(msg)"
        case .invalidToken(let status, let msg): return "Token 无效或类型不匹配 (status=\(status)): \(msg)"
        case .businessError(let status, let msg): return "业务错误 (status=\(status)): \(msg)"
        case .missingField(let field): return "响应缺少预期字段：\(field)"
        case .invalidSignatureLength(let expected, let actual): return "sn-sign 签名长度异常（预期 \(expected) B，实际 \(actual) B）。"
        case .invalidRSAKey(let detail): return "RSA 密钥校验失败：\(detail)"
        }
    }
}

public enum V20EnvelopeOutcome {
    case ok(json: [String: Any], wasEncrypted: Bool)
    case regionRedirect(newBaseURL: String, wasEncrypted: Bool)
}

public struct V20DeviceRecord: Equatable, Sendable, CustomStringConvertible {
    public let serial: String
    public let model: PlaudDeviceModel?
    public let rawModelCode: String?
    public let name: String?
    public let firmwareVersion: String?
    public let itemKeys: [String]

    public var redactedSerial: String { V20Redactor.redactSerial(serial) }

    /// Consumer `/device-app/device/check-sn-info` expects the 3-digit model code (e.g. `"882"`,
    /// per Plaud.app 4.6.0 `DEVICE_MODEL_ICON[device.model]`) or the raw `model` value from `device/list`,
    /// NOT the B2B Partner SDK slug `"notepins"` (which returns `-16037: invalid model`).
    public var consumerModelCode: String {
        if let raw = rawModelCode?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        return String(serial.prefix(3))
    }

    public var description: String {
        let modelLabel = model?.displayName ?? "Unknown"
        let rawModel = rawModelCode.map { " rawModel=\($0)" } ?? ""
        let nameLabel = name.map { "name=\($0)" } ?? "name=<none>"
        let fwLabel = firmwareVersion.map { " fw=\($0)" } ?? ""
        let keysLabel = itemKeys.isEmpty ? "" : " keys=[\(itemKeys.joined(separator: ","))]"
        return "\(modelLabel)\(rawModel) \(redactedSerial) \(nameLabel)\(fwLabel)\(keysLabel)"
    }
}

public enum V20BindTokenMatchStatus: String, Equatable, Sendable {
    case match = "MATCH"
    case mismatch = "MISMATCH"
    case notReturned = "NOT_RETURNED"
    case notChecked = "N/A"
}

public struct V20CheckSnSummary: Equatable, Sendable, CustomStringConvertible {
    public let isBound: Bool?
    public let tokenListCount: Int
    public let bindTokenMatchStatus: V20BindTokenMatchStatus
    public let ownerEmailRedacted: String?
    public let responseTopKeys: [String]
    public let dataKeys: [String]

    public var bindTokenMatched: Bool? {
        switch bindTokenMatchStatus {
        case .match: return true
        case .mismatch: return false
        case .notReturned, .notChecked: return nil
        }
    }

    public var description: String {
        let bound = isBound.map { $0 ? "true" : "false" } ?? "unknown"
        let owner = ownerEmailRedacted ?? "<none>"
        let topStr = responseTopKeys.joined(separator: ",")
        let dataStr = dataKeys.joined(separator: ",")
        return "is_bind=\(bound) token_list_count=\(tokenListCount) bindToken_match=\(bindTokenMatchStatus.rawValue) owner=\(owner) topKeys=[\(topStr)] dataKeys=[\(dataStr)]"
    }
}

public struct V20SnSignSummary: Equatable, Sendable, CustomStringConvertible {
    public let decodedByteCount: Int
    public let isRSA2048Length: Bool
    public let sha256Full: String

    public var sha256Prefix: String { String(sha256Full.prefix(8)) }

    public var description: String {
        "bytes=\(decodedByteCount) rsa2048Valid=\(isRSA2048Length) sha256:\(sha256Prefix)"
    }
}

public struct V20RSAKeyPairSummary: Equatable, Sendable, CustomStringConvertible {
    public let privateKeyPEMType: String
    public let privateKeyBits: Int
    public let privateKeySHA256Full: String
    public let publicKeyPEMType: String
    public let publicKeySHA256Full: String
    public let publicKeyMatchesPrivateKey: Bool

    public var privateKeySHA256Prefix: String { String(privateKeySHA256Full.prefix(8)) }
    public var publicKeySHA256Prefix: String { String(publicKeySHA256Full.prefix(8)) }

    public var description: String {
        "priv=(\(privateKeyPEMType), \(privateKeyBits)-bit, sha256:\(privateKeySHA256Prefix)) pub=(\(publicKeyPEMType), sha256:\(publicKeySHA256Prefix)) pairMatch=\(publicKeyMatchesPrivateKey)"
    }
}

public enum V20ResponseDecoder {
    public static func headerValue(_ headers: [String: String], name: String) -> String? {
        let target = name.lowercased()
        for (k, v) in headers where k.lowercased() == target {
            return v
        }
        return nil
    }

    public static func decodeEnvelope(
        httpStatus: Int,
        headers: [String: String],
        body: Data,
        fernetKey: String?,
        region: V20PlaudRegion = .auto
    ) throws -> V20EnvelopeOutcome {
        switch httpStatus {
        case 401:
            throw V20APIError.httpStatus(401, "Unauthorized（Token 已过期或无效）")
        case 403:
            throw V20APIError.httpStatus(403, "Forbidden（权限拒绝或风控拦截）")
        case 429:
            throw V20APIError.httpStatus(429, "Rate Limited（请求过于频繁，请稍后重试）")
        case 200...299:
            break
        default:
            throw V20APIError.httpStatus(httpStatus, "Unexpected HTTP status")
        }

        let encryptedHeader = headerValue(headers, name: "x-encrypt-response")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let wasEncrypted = (encryptedHeader == "1")
        let jsonData: Data
        if wasEncrypted {
            guard let fernetKey, !fernetKey.isEmpty else {
                throw V20FernetError.missingKey
            }
            let tokenText = String(data: body, encoding: .utf8) ?? ""
            jsonData = try V20Fernet.decrypt(token: tokenText, keyBase64URL: fernetKey)
        } else {
            jsonData = body
        }

        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw V20APIError.malformedJSON
        }

        let status = (obj["status"] as? Int) ?? (obj["code"] as? Int) ?? 0
        if status == -302 {
            let dataObj = obj["data"] as? [String: Any]
            let domainsObj = dataObj?["domains"] as? [String: Any]
            let rawDomain = (domainsObj?["api"] as? String) ?? (dataObj?["domain"] as? String) ?? ""
            let validated = try V20DomainGuard.normalizeBaseURL(rawDomain, region: region)
            return .regionRedirect(newBaseURL: validated, wasEncrypted: wasEncrypted)
        }

        let rawMsg = (obj["msg"] as? String) ?? (obj["err_msg"] as? String) ?? (obj["detail"] as? String) ?? "unknown"
        let safeMsg = V20Redactor.scrubErrorMessage(rawMsg)
        switch status {
        case 0:
            return .ok(json: obj, wasEncrypted: wasEncrypted)
        case -401:
            throw V20APIError.unauthorized(status: status, message: safeMsg)
        case -3900:
            throw V20APIError.invalidToken(status: status, message: safeMsg)
        default:
            throw V20APIError.businessError(status: status, message: safeMsg)
        }
    }

    public static func parseDeviceList(_ json: [String: Any]) -> [V20DeviceRecord] {
        let rawList: [[String: Any]]
        if let top = json["data_devices"] as? [[String: Any]] {
            rawList = top
        } else if let dataObj = json["data"] as? [String: Any],
                  let nested = (dataObj["devices"] as? [[String: Any]]) ?? (dataObj["data_devices"] as? [[String: Any]]) {
            rawList = nested
        } else {
            rawList = []
        }

        return rawList.compactMap { item in
            let sn = (item["sn"] as? String) ?? (item["serial_number"] as? String) ?? ""
            guard !sn.isEmpty else { return nil }
            let prefix = String(sn.prefix(3))
            let name = item["name"] as? String
            let fw = (item["version_name"] as? String)
                ?? (item["firmware_version"] as? String)
                ?? (item["version_number"] as? CustomStringConvertible).map { String(describing: $0) }
            let rawModel: String?
            if let mStr = item["model"] as? String, !mStr.isEmpty {
                rawModel = mStr
            } else if let mNum = item["model"] as? NSNumber {
                rawModel = mNum.stringValue
            } else {
                rawModel = nil
            }
            return V20DeviceRecord(
                serial: sn,
                model: PlaudDeviceModel.from(snPrefix: prefix),
                rawModelCode: rawModel,
                name: name,
                firmwareVersion: fw,
                itemKeys: item.keys.sorted()
            )
        }
    }

    public static func parseCheckSnInfo(
        _ json: [String: Any],
        expectedSubject: String? = nil,
        expectedBindToken: String? = nil
    ) -> V20CheckSnSummary {
        let nestedData = json["data"] as? [String: Any]
        let dataObj = nestedData ?? json
        let isBound: Bool?
        if let b = dataObj["is_bind"] as? Bool {
            isBound = b
        } else if let n = dataObj["is_bind"] as? Int {
            isBound = n != 0
        } else {
            isBound = nil
        }

        let tokens = (dataObj["token_list"] as? [String])
            ?? (dataObj["bind_token_list"] as? [String])
            ?? (dataObj["bind_history"] as? [String])
            ?? []
        let matchStatus: V20BindTokenMatchStatus
        if expectedBindToken == nil {
            matchStatus = .notChecked
        } else if tokens.isEmpty {
            // Empty or omitted token_list is NOT a mismatch (e.g., server omits history when is_bind=true or for privacy).
            matchStatus = .notReturned
        } else {
            let candidates = Set([expectedBindToken, expectedSubject].compactMap { $0 })
            let found = tokens.contains { entry in
                candidates.contains(entry) || candidates.contains(V20JWTInspector.deriveBindToken(subject: entry, protocolVersion: 20))
            }
            matchStatus = found ? .match : .mismatch
        }

        let owner = (dataObj["email"] as? String).flatMap { $0.isEmpty ? nil : V20Redactor.redactEmail($0) }
        return V20CheckSnSummary(
            isBound: isBound,
            tokenListCount: tokens.count,
            bindTokenMatchStatus: matchStatus,
            ownerEmailRedacted: owner,
            responseTopKeys: json.keys.sorted(),
            dataKeys: nestedData?.keys.sorted() ?? []
        )
    }

    public static func extractSnSignRaw(_ json: [String: Any], serial: String) throws -> (signature: Data, summary: V20SnSignSummary) {
        guard let dataObj = json["data"] as? [String: Any],
              let sigMap = dataObj["signature"] as? [String: Any],
              let sigB64 = sigMap[serial] as? String,
              !sigB64.isEmpty
        else {
            throw V20APIError.missingField("data.signature[<sn>]")
        }
        guard let rawSig = Data(base64Encoded: sigB64.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw V20APIError.missingField("data.signature[<sn>] (invalid Base64)")
        }
        guard rawSig.count == 256 else {
            throw V20APIError.invalidSignatureLength(expected: 256, actual: rawSig.count)
        }
        let summary = V20SnSignSummary(
            decodedByteCount: rawSig.count,
            isRSA2048Length: rawSig.count == 256,
            sha256Full: V20Redactor.sha256Hex(rawSig)
        )
        return (rawSig, summary)
    }

    public static func parseSnSign(_ json: [String: Any], serial: String) throws -> V20SnSignSummary {
        try extractSnSignRaw(json, serial: serial).summary
    }

    public static func extractGenKeyMaterial(_ json: [String: Any]) throws -> (privateKeyPKCS1DER: Data, summary: V20RSAKeyPairSummary) {
        guard let dataObj = json["data"] as? [String: Any] else {
            throw V20APIError.missingField("data")
        }
        func decodePEMField(base64Key: String, plainKey: String) -> String? {
            if let b64 = dataObj[base64Key] as? String,
               let decoded = Data(base64Encoded: b64.trimmingCharacters(in: .whitespacesAndNewlines)),
               let pem = String(data: decoded, encoding: .utf8),
               pem.contains("-----BEGIN ") {
                return pem
            }
            if let plain = dataObj[plainKey] as? String {
                let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.contains("-----BEGIN ") { return trimmed }
                if let decoded = Data(base64Encoded: trimmed),
                   let pem = String(data: decoded, encoding: .utf8),
                   pem.contains("-----BEGIN ") {
                    return pem
                }
            }
            return nil
        }
        guard let privPEM = decodePEMField(base64Key: "private_key_base64", plainKey: "private_key"),
              let pubPEM = decodePEMField(base64Key: "public_key_base64", plainKey: "public_key")
        else {
            let keys = dataObj.keys.sorted().joined(separator: ",")
            throw V20APIError.missingField("data.private_key_base64 / data.public_key_base64 (keys=[\(keys)])")
        }
        let summary = try V20RSAKeyValidator.validatePair(privatePEM: privPEM, publicPEM: pubPEM)
        let (privType, privDER) = try V20RSAKeyValidator.decodePEM(privPEM)
        let pkcs1 = (privType == "RSA PRIVATE KEY") ? privDER : try V20RSAKeyValidator.unwrapPKCS8PrivateKey(privDER)
        return (pkcs1, summary)
    }

    public static func parseGenKey(_ json: [String: Any]) throws -> V20RSAKeyPairSummary {
        try extractGenKeyMaterial(json).summary
    }
}

// MARK: - RSA-2048 PEM & Key Pair Consistency Validator

public enum V20RSAKeyValidator {
    public static func validatePair(privatePEM: String, publicPEM: String) throws -> V20RSAKeyPairSummary {
        let (privType, privDER) = try decodePEM(privatePEM)
        let pkcs1Priv: Data
        if privType == "RSA PRIVATE KEY" {
            pkcs1Priv = privDER
        } else if privType == "PRIVATE KEY" {
            pkcs1Priv = try unwrapPKCS8PrivateKey(privDER)
        } else {
            throw V20APIError.invalidRSAKey("不支持的私钥 PEM 类型：\(privType)")
        }

        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate
        ]
        var cfErr: Unmanaged<CFError>?
        guard let secPriv = SecKeyCreateWithData(pkcs1Priv as CFData, attrs as CFDictionary, &cfErr) else {
            throw V20APIError.invalidRSAKey("SecKey 导入私钥失败")
        }
        let bits = SecKeyGetBlockSize(secPriv) * 8

        let (pubType, pubDER) = try decodePEM(publicPEM)
        let pkcs1Pub: Data
        if pubType == "RSA PUBLIC KEY" {
            pkcs1Pub = pubDER
        } else if pubType == "PUBLIC KEY" {
            pkcs1Pub = try unwrapSPKIPublicKey(pubDER)
        } else {
            throw V20APIError.invalidRSAKey("不支持的公钥 PEM 类型：\(pubType)")
        }

        var pairMatches = false
        if let derivedPub = SecKeyCopyPublicKey(secPriv),
           let derivedDER = SecKeyCopyExternalRepresentation(derivedPub, nil) as Data? {
            pairMatches = (derivedDER == pkcs1Pub)
        }

        return V20RSAKeyPairSummary(
            privateKeyPEMType: privType,
            privateKeyBits: bits,
            privateKeySHA256Full: V20Redactor.sha256Hex(pkcs1Priv),
            publicKeyPEMType: pubType,
            publicKeySHA256Full: V20Redactor.sha256Hex(pkcs1Pub),
            publicKeyMatchesPrivateKey: pairMatches
        )
    }

    public static func decodePEM(_ pem: String) throws -> (type: String, der: Data) {
        let lines = pem.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = lines.first, first.hasPrefix("-----BEGIN "), first.hasSuffix("-----"),
              let last = lines.last, last.hasPrefix("-----END "), last.hasSuffix("-----")
        else {
            throw V20APIError.invalidRSAKey("缺少合法 PEM 头尾标记")
        }
        let beginType = String(first.dropFirst("-----BEGIN ".count).dropLast("-----".count))
        let endType = String(last.dropFirst("-----END ".count).dropLast("-----".count))
        guard beginType == endType, !beginType.isEmpty else {
            throw V20APIError.invalidRSAKey("PEM 头尾类型不匹配")
        }
        let body = lines.dropFirst().dropLast().joined()
        guard let der = Data(base64Encoded: body), !der.isEmpty else {
            throw V20APIError.invalidRSAKey("PEM 内容 Base64 解码失败")
        }
        return (beginType, der)
    }

    /// Extracts PKCS#1 RSAPrivateKey DER from PKCS#8 PrivateKeyInfo DER.
    public static func unwrapPKCS8PrivateKey(_ der: Data) throws -> Data {
        var idx = 0
        let bytes = Array(der)
        let seq = try readDERElement(bytes, index: &idx)
        guard seq.tag == 0x30 else { throw V20APIError.invalidRSAKey("PKCS#8 外层非 SEQUENCE") }
        idx = seq.contentStart
        let ver = try readDERElement(bytes, index: &idx)
        guard ver.tag == 0x02 else { throw V20APIError.invalidRSAKey("PKCS#8 缺少 version INTEGER") }
        let alg = try readDERElement(bytes, index: &idx)
        guard alg.tag == 0x30 else { throw V20APIError.invalidRSAKey("PKCS#8 缺少 AlgorithmIdentifier") }
        let oct = try readDERElement(bytes, index: &idx)
        guard oct.tag == 0x04 else { throw V20APIError.invalidRSAKey("PKCS#8 缺少私钥 OCTET STRING") }
        return Data(bytes[oct.contentStart..<(oct.contentStart + oct.length)])
    }

    /// Extracts PKCS#1 RSAPublicKey DER from X.509 SubjectPublicKeyInfo (SPKI) DER.
    public static func unwrapSPKIPublicKey(_ der: Data) throws -> Data {
        var idx = 0
        let bytes = Array(der)
        let seq = try readDERElement(bytes, index: &idx)
        guard seq.tag == 0x30 else { throw V20APIError.invalidRSAKey("SPKI 外层非 SEQUENCE") }
        idx = seq.contentStart
        let alg = try readDERElement(bytes, index: &idx)
        guard alg.tag == 0x30 else { throw V20APIError.invalidRSAKey("SPKI 缺少 AlgorithmIdentifier") }
        let bitStr = try readDERElement(bytes, index: &idx)
        guard bitStr.tag == 0x03, bitStr.length >= 2, bytes[bitStr.contentStart] == 0x00 else {
            throw V20APIError.invalidRSAKey("SPKI 缺少有效 BIT STRING")
        }
        return Data(bytes[(bitStr.contentStart + 1)..<(bitStr.contentStart + bitStr.length)])
    }

    private struct DERElement {
        let tag: UInt8
        let contentStart: Int
        let length: Int
    }

    private static func readDERElement(_ bytes: [UInt8], index: inout Int) throws -> DERElement {
        guard index + 2 <= bytes.count else { throw V20APIError.invalidRSAKey("DER 数据被截断") }
        let tag = bytes[index]
        index += 1
        var length = Int(bytes[index])
        index += 1
        if (length & 0x80) != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4, index + count <= bytes.count else {
                throw V20APIError.invalidRSAKey("DER 长度编码非法")
            }
            length = 0
            for _ in 0..<count {
                length = (length << 8) | Int(bytes[index])
                index += 1
            }
        }
        let contentStart = index
        guard length >= 0, contentStart + length <= bytes.count else {
            throw V20APIError.invalidRSAKey("DER 长度越界")
        }
        index += length
        return DERElement(tag: tag, contentStart: contentStart, length: length)
    }
}
