// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Foundation
import Security

// MARK: - Keychain Errors & Protocol

public enum V20CredentialStoreError: Error, Equatable, CustomStringConvertible, Sendable {
    case keychainError(OSStatus)
    case encodingFailed
    case decodingFailed
    case invalidCredentialData(String)
    case transportUnavailable
    case workspaceTokenRejected
    case noPlaudDeviceFound
    case privateKeyPairMismatch

    public var description: String {
        switch self {
        case .keychainError(let status):
            return "macOS 钥匙串读写失败（OSStatus=\(status)）。"
        case .encodingFailed:
            return "凭据序列化失败。"
        case .decodingFailed:
            return "钥匙串中的凭据格式已损坏或版本不兼容，请清除后重新导入。"
        case .invalidCredentialData(let detail):
            return "凭据完整性校验失败：\(detail)"
        case .transportUnavailable:
            return "本机传输配置缺失或无效，无法导入授权。仍可使用「本地录音与转写」。"
        case .workspaceTokenRejected:
            return "检测到 Workspace Token（工作区令牌），请使用匹配的个人账号授权。"
        case .noPlaudDeviceFound:
            return "当前账号下未查到已绑定的 Plaud 设备（NotePin S）。"
        case .privateKeyPairMismatch:
            return "云端返回的 RSA 公私钥配对校验失败，已中止保存。"
        }
    }
}

/// Abstract Keychain storage so unit tests inject an in-memory mock and NEVER touch the user's real macOS Keychain.
public protocol KeychainStorage: Sendable {
    func read(service: String, account: String) throws -> Data?
    func write(_ data: Data, service: String, account: String) throws
    func delete(service: String, account: String) throws
}

/// Production macOS Keychain storage backed by Security.framework (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`).
public final class MacOSKeychainStorage: KeychainStorage {
    public init() {}

    public func read(service: String, account: String) throws -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: kCFBooleanFalse as Any,
            kSecReturnData: kCFBooleanTrue as Any,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw V20CredentialStoreError.keychainError(status)
        }
        return data
    }

    public func write(_ data: Data, service: String, account: String) throws {
        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: kCFBooleanFalse as Any
        ]
        var addQuery = baseQuery
        addQuery[kSecValueData] = data
        addQuery[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        addQuery[kSecAttrLabel] = "Plaud Plus V20 Offline Credentials"

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }
        if addStatus == errSecDuplicateItem {
            let updateAttrs: [CFString: Any] = [
                kSecValueData: data,
                kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            ]
            let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw V20CredentialStoreError.keychainError(updateStatus)
            }
            return
        }
        throw V20CredentialStoreError.keychainError(addStatus)
    }

    public func delete(service: String, account: String) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: kCFBooleanFalse as Any
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw V20CredentialStoreError.keychainError(status)
        }
    }
}

/// Thread-safe in-memory Keychain mock for offline unit tests.
public final class InMemoryKeychainStorage: KeychainStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: Data] = [:]

    public init() {}

    private func key(_ service: String, _ account: String) -> String {
        "\(service)::\(account)"
    }

    public func read(service: String, account: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return entries[key(service, account)]
    }

    public func write(_ data: Data, service: String, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        entries[key(service, account)] = data
    }

    public func delete(service: String, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        entries.removeValue(forKey: key(service, account))
    }

    /// Inspection helper for unit tests to verify raw stored blobs never contain `plaud-UT` or plaintext SNs.
    public func rawPayload(service: String, account: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return entries[key(service, account)]
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }
}

// MARK: - Redacted Credential Summary & Stored Material

/// Strictly redacted credential metadata safe for UI display, logs, and diagnostics.
/// NEVER stores `plaud-UT`, raw secrets, or full 16-char serial numbers.
public struct V20CredentialSummary: Codable, Equatable, Sendable, CustomStringConvertible {
    public let regionRaw: String
    public let resolvedHost: String
    public let deviceModelRaw: String
    public let deviceName: String?
    public let serialPrefix: String
    public let serialLength: Int
    public let serialSHA256Hex: String
    public let snSignSHA256Prefix: String
    public let privateKeySHA256Prefix: String
    public let privateKeyBits: Int
    public let bindTokenSHA256Prefix: String
    public let importedAt: Date

    public var region: V20PlaudRegion {
        V20PlaudRegion(rawValue: regionRaw) ?? .cn
    }

    public var deviceModel: PlaudDeviceModel {
        PlaudDeviceModel(rawValue: deviceModelRaw) ?? .notePinS
    }

    public var serialSHA256Prefix: String {
        String(serialSHA256Hex.prefix(8))
    }

    public var redactedSerialLabel: String {
        let stars = String(repeating: "*", count: max(3, serialLength - serialPrefix.count))
        return "\(serialPrefix)\(stars)（\(serialLength) 位 · sha256:\(serialSHA256Prefix)）"
    }

    public var regionDisplayLabel: String {
        switch region {
        case .cn: "中文版（plaud.cn）"
        case .global: "海外版（plaud.ai）"
        case .auto: "自动（\(resolvedHost)）"
        }
    }

    public func matches(serialNumber: String) -> Bool {
        let normalized = serialNumber.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !normalized.isEmpty else { return false }
        return V20Redactor.sha256Hex(Data(normalized.utf8)) == serialSHA256Hex
    }

    public init(
        region: V20PlaudRegion,
        resolvedHost: String,
        deviceModel: PlaudDeviceModel,
        deviceName: String?,
        serialPrefix: String,
        serialLength: Int,
        serialSHA256Hex: String,
        snSignSHA256Prefix: String,
        privateKeySHA256Prefix: String,
        privateKeyBits: Int,
        bindTokenSHA256Prefix: String,
        importedAt: Date = Date()
    ) {
        self.regionRaw = region.rawValue
        self.resolvedHost = resolvedHost
        self.deviceModelRaw = deviceModel.rawValue
        self.deviceName = deviceName
        self.serialPrefix = serialPrefix
        self.serialLength = serialLength
        self.serialSHA256Hex = serialSHA256Hex
        self.snSignSHA256Prefix = snSignSHA256Prefix
        self.privateKeySHA256Prefix = privateKeySHA256Prefix
        self.privateKeyBits = privateKeyBits
        self.bindTokenSHA256Prefix = bindTokenSHA256Prefix
        self.importedAt = importedAt
    }

    public var description: String {
        "\(deviceModel.displayName) \(redactedSerialLabel) · \(regionDisplayLabel) · sign:\(snSignSHA256Prefix) · key:\(privateKeyBits)b/\(privateKeySHA256Prefix) · bind:\(bindTokenSHA256Prefix)"
    }
}

/// Complete offline V20 BLE credentials stored in macOS Keychain.
/// Structurally CANNOT hold `plaud-UT`: only stores `sn-sign` (256 B), RSA-2048 private key DER, 32-char `bindToken`, and redacted summary.
public struct V20StoredCredentials: Codable, Equatable, Sendable, CustomStringConvertible {
    public let schemaVersion: Int
    public let summary: V20CredentialSummary
    public let snSignature: Data
    public let privateKeyPKCS1DER: Data
    public let bindToken32: String

    public init(
        summary: V20CredentialSummary,
        snSignature: Data,
        privateKeyPKCS1DER: Data,
        bindToken32: String
    ) throws {
        guard snSignature.count == 256 else {
            throw V20CredentialStoreError.invalidCredentialData("sn-sign 长度必须为 256 字节（当前 \(snSignature.count) B）")
        }
        guard bindToken32.count == 32 else {
            throw V20CredentialStoreError.invalidCredentialData("bindToken 长度必须为 32 字符（当前 \(bindToken32.count)）")
        }
        let secKey = try Self.importSecKey(pkcs1DER: privateKeyPKCS1DER)
        let bits = SecKeyGetBlockSize(secKey) * 8
        guard bits == 2048 else {
            throw V20CredentialStoreError.invalidCredentialData("RSA 私钥必须为 2048-bit（当前 \(bits)-bit）")
        }
        self.schemaVersion = 1
        self.summary = summary
        self.snSignature = snSignature
        self.privateKeyPKCS1DER = privateKeyPKCS1DER
        self.bindToken32 = bindToken32
    }

    public func makePrivateSecKey() throws -> SecKey {
        try Self.importSecKey(pkcs1DER: privateKeyPKCS1DER)
    }

    private static func importSecKey(pkcs1DER: Data) throws -> SecKey {
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate
        ]
        var cfErr: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1DER as CFData, attrs as CFDictionary, &cfErr) else {
            throw V20CredentialStoreError.invalidCredentialData("RSA 私钥 DER 导入失败")
        }
        return key
    }

    /// Always redacted; never leaks secrets.
    public var description: String { summary.description }
}

// MARK: - V20CredentialStore

public final class V20CredentialStore: Sendable {
    public static let defaultService = "local.plaudplus.public.v20.credentials"
    public static let defaultAccount = "default-notepins"

    private let storage: KeychainStorage
    public let service: String
    public let account: String

    public init(
        storage: KeychainStorage = MacOSKeychainStorage(),
        service: String = V20CredentialStore.defaultService,
        account: String = V20CredentialStore.defaultAccount
    ) {
        self.storage = storage
        self.service = service
        self.account = account
    }

    public func load() throws -> V20StoredCredentials? {
        guard let raw = try storage.read(service: service, account: account) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(V20StoredCredentials.self, from: raw) else {
            throw V20CredentialStoreError.decodingFailed
        }
        // Re-validate invariants on load
        _ = try V20StoredCredentials(
            summary: decoded.summary,
            snSignature: decoded.snSignature,
            privateKeyPKCS1DER: decoded.privateKeyPKCS1DER,
            bindToken32: decoded.bindToken32
        )
        return decoded
    }

    public func loadSummary() throws -> V20CredentialSummary? {
        try load()?.summary
    }

    public func save(_ credentials: V20StoredCredentials) throws {
        // Re-verify invariants before writing
        _ = try V20StoredCredentials(
            summary: credentials.summary,
            snSignature: credentials.snSignature,
            privateKeyPKCS1DER: credentials.privateKeyPKCS1DER,
            bindToken32: credentials.bindToken32
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(credentials) else {
            throw V20CredentialStoreError.encodingFailed
        }
        try storage.write(data, service: service, account: account)
    }

    public func clear() throws {
        try storage.delete(service: service, account: account)
    }
}

// MARK: - Ephemeral Cloud Importer (One-Time plaud-UT Exchange)

public protocol V20HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public final class EphemeralURLSessionTransport: V20HTTPTransport {
    private let session: URLSession

    public init(timeoutSeconds: TimeInterval = 20) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.urlCredentialStorage = nil
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = timeoutSeconds + 10
        self.session = URLSession(configuration: cfg)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw V20APIError.httpStatus(0, "无有效 HTTP 响应")
        }
        return (data, http)
    }
}

/// Exchanges a one-time `plaud-UT` / `pld_ut` cookie strictly in memory for offline BLE V20 credentials
/// (`sn-sign`, RSA-2048 private key DER, 32-char `bindToken`), and immediately discards the cookie.
public final class V20CredentialImporter: Sendable {
    public static let defaultFernetKey: String? = {
        // Packaged apps must never read configuration from the build checkout.
        let url: URL?
        if Bundle.main.bundleURL.pathExtension == "app" {
            url = Bundle.main.url(forResource: "transport", withExtension: "txt")
        } else {
            url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/.local-transport/primary")
        }
        guard let url, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    private static let allowedImportEndpoints: Set<String> = [
        "GET /user-app/profile/account/me",
        "GET /device-app/device/list",
        "POST /device-app/device/sn-sign",
        "POST /device-app/e2ee/gen_key"
    ]

    private let transport: V20HTTPTransport
    private let fernetKey: String?
    public var canImport: Bool { fernetKey != nil }

    public init(
        transport: V20HTTPTransport = EphemeralURLSessionTransport(),
        fernetKey: String? = V20CredentialImporter.defaultFernetKey
    ) {
        self.transport = transport
        self.fernetKey = fernetKey.flatMap { value in
            V20Fernet.base64urlDecode(value)?.count == 32 ? value : nil
        }
    }

    /// Performs the one-time cloud exchange and returns validated offline credentials.
    /// `rawUserToken` is never persisted and is cleared from the local mutable copy before returning.
    public func exchangeUserToken(
        _ rawUserToken: String,
        preferredRegion: V20PlaudRegion = .cn,
        preferredSerial: String? = nil,
        now: Date = Date()
    ) async throws -> V20StoredCredentials {
        guard canImport else { throw V20CredentialStoreError.transportUnavailable }
        var ephemeralInput = rawUserToken
        defer { ephemeralInput.removeAll(keepingCapacity: false) }

        let tokenMaterial = try V20JWTInspector.inspect(ephemeralInput, now: now)
        guard !tokenMaterial.summary.isWorkspaceToken else {
            throw V20CredentialStoreError.workspaceTokenRejected
        }

        let target = try V20DomainGuard.resolveInitialTarget(
            preferredRegion: preferredRegion,
            baseURLOverride: nil,
            tokenRegionClaim: tokenMaterial.summary.regionClaim
        )
        var currentHost = target.baseURL
        let effectiveRegion = target.effectiveRegion

        var bearerToken = tokenMaterial.rawToken
        defer { bearerToken.removeAll(keepingCapacity: false) }

        // Step 1: Verify account & resolve any -302 regional shard
        _ = try await callJSON(
            method: "GET",
            path: "/user-app/profile/account/me",
            body: nil,
            bearerToken: bearerToken,
            baseURL: &currentHost,
            region: effectiveRegion
        )

        // Step 2: Fetch bound device list & select NotePin S (882*) first
        let listJSON = try await callJSON(
            method: "GET",
            path: "/device-app/device/list",
            body: nil,
            bearerToken: bearerToken,
            baseURL: &currentHost,
            region: effectiveRegion
        )
        let devices = V20ResponseDecoder.parseDeviceList(listJSON)
        let selectedDevice: V20DeviceRecord
        if let wanted = preferredSerial?.trimmingCharacters(in: .whitespacesAndNewlines), !wanted.isEmpty {
            if let matched = devices.first(where: { $0.serial.caseInsensitiveCompare(wanted) == .orderedSame }) {
                selectedDevice = matched
            } else {
                selectedDevice = V20DeviceRecord(
                    serial: wanted,
                    model: PlaudDeviceModel.from(snPrefix: String(wanted.prefix(3))),
                    rawModelCode: String(wanted.prefix(3)),
                    name: nil,
                    firmwareVersion: nil,
                    itemKeys: []
                )
            }
        } else if let notePinS = devices.first(where: { $0.model == .notePinS || $0.serial.hasPrefix("882") }) {
            selectedDevice = notePinS
        } else if let first = devices.first {
            selectedDevice = first
        } else {
            throw V20CredentialStoreError.noPlaudDeviceFound
        }

        // Step 3: Fetch static 256 B sn-sign
        let signJSON = try await callJSON(
            method: "POST",
            path: "/device-app/device/sn-sign",
            body: ["sns": [selectedDevice.serial]],
            bearerToken: bearerToken,
            baseURL: &currentHost,
            region: effectiveRegion
        )
        let (snSignData, snSignSummary) = try V20ResponseDecoder.extractSnSignRaw(signJSON, serial: selectedDevice.serial)

        // Step 4: Fetch idempotent RSA-2048 private key (PKCS#1 DER)
        let genKeyJSON = try await callJSON(
            method: "POST",
            path: "/device-app/e2ee/gen_key",
            body: [:],
            bearerToken: bearerToken,
            baseURL: &currentHost,
            region: effectiveRegion
        )
        let (privDER, keySummary) = try V20ResponseDecoder.extractGenKeyMaterial(genKeyJSON)
        guard keySummary.publicKeyMatchesPrivateKey else {
            throw V20CredentialStoreError.privateKeyPairMismatch
        }
        guard keySummary.privateKeyBits == 2048 else {
            throw V20CredentialStoreError.invalidCredentialData("云端返回私钥位数异常：\(keySummary.privateKeyBits)-bit")
        }

        let resolvedBindToken = V20JWTInspector.deriveBindToken(
            subject: tokenMaterial.rawSubject,
            protocolVersion: 20
        )

        let normalizedSerial = selectedDevice.serial.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let serialPrefix = String(normalizedSerial.prefix(3))
        let serialSHA256 = V20Redactor.sha256Hex(Data(normalizedSerial.utf8))

        let summary = V20CredentialSummary(
            region: effectiveRegion,
            resolvedHost: currentHost,
            deviceModel: selectedDevice.model ?? .notePinS,
            deviceName: selectedDevice.name,
            serialPrefix: serialPrefix,
            serialLength: normalizedSerial.count,
            serialSHA256Hex: serialSHA256,
            snSignSHA256Prefix: snSignSummary.sha256Prefix,
            privateKeySHA256Prefix: keySummary.privateKeySHA256Prefix,
            privateKeyBits: keySummary.privateKeyBits,
            bindTokenSHA256Prefix: V20Redactor.sha256Prefix(resolvedBindToken),
            importedAt: now
        )

        return try V20StoredCredentials(
            summary: summary,
            snSignature: snSignData,
            privateKeyPKCS1DER: privDER,
            bindToken32: resolvedBindToken
        )
    }

    /// Convenience helper: exchanges `plaud-UT`, saves offline credentials to Keychain, and returns only the redacted summary.
    public func importAndStore(
        rawUserToken: String,
        preferredRegion: V20PlaudRegion = .cn,
        preferredSerial: String? = nil,
        into store: V20CredentialStore,
        now: Date = Date()
    ) async throws -> V20CredentialSummary {
        let credentials = try await exchangeUserToken(
            rawUserToken,
            preferredRegion: preferredRegion,
            preferredSerial: preferredSerial,
            now: now
        )
        try store.save(credentials)
        return credentials.summary
    }

    private func callJSON(
        method: String,
        path: String,
        body: [String: Any]?,
        bearerToken: String,
        baseURL: inout String,
        region: V20PlaudRegion
    ) async throws -> [String: Any] {
        let key = "\(method.uppercased()) \(V20EndpointGuardrail.normalizedPath(path))"
        guard Self.allowedImportEndpoints.contains(key) else {
            throw V20GuardrailError.endpointBlockedInStage(method: method, path: path, stage: .genKeyProbe)
        }

        var redirected = false
        while true {
            let safeBase = try V20DomainGuard.normalizeBaseURL(baseURL, region: region)
            guard let url = URL(string: safeBase + path) else {
                throw V20GuardrailError.nonFirstPartyDomain(safeBase)
            }
            var req = URLRequest(url: url)
            req.httpMethod = method.uppercased()
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            req.setValue("web", forHTTPHeaderField: "app-platform")
            if region == .cn || safeBase.hasSuffix(".plaud.cn") {
                req.setValue("web", forHTTPHeaderField: "App-Platform")
            }
            req.setValue("web", forHTTPHeaderField: "edit-from")
            req.setValue("1", forHTTPHeaderField: "X-Encrypt-Response")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("PlaudPlus/0.7.0", forHTTPHeaderField: "User-Agent")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }

            let (data, http) = try await transport.send(req)
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                headers[String(describing: k)] = String(describing: v)
            }

            let outcome = try V20ResponseDecoder.decodeEnvelope(
                httpStatus: http.statusCode,
                headers: headers,
                body: data,
                fernetKey: fernetKey,
                region: region
            )
            switch outcome {
            case .ok(let json, _):
                return json
            case .regionRedirect(let newHost, _):
                guard !redirected else { throw V20GuardrailError.redirectLoop }
                baseURL = newHost
                redirected = true
            }
        }
    }
}
