// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Foundation
import Security
import Testing
import LinkModel

// MARK: - Ephemeral Test Helpers (Zero Real Credentials / Zero Real Keychain)

private func makeEphemeralTestRSAKeyPair() throws -> (privPEM: String, pubPEM: String, privPKCS1DER: Data) {
    let attrs: [CFString: Any] = [
        kSecAttrKeyType: kSecAttrKeyTypeRSA,
        kSecAttrKeySizeInBits: 2048
    ]
    var err: Unmanaged<CFError>?
    guard let priv = SecKeyCreateRandomKey(attrs as CFDictionary, &err),
          let pub = SecKeyCopyPublicKey(priv),
          let privDER = SecKeyCopyExternalRepresentation(priv, &err) as Data?,
          let pubDER = SecKeyCopyExternalRepresentation(pub, &err) as Data? else {
        throw V20APIError.invalidRSAKey("failed to generate ephemeral RSA-2048 test pair")
    }
    let privPEM = "-----BEGIN RSA PRIVATE KEY-----\n\(privDER.base64EncodedString())\n-----END RSA PRIVATE KEY-----"
    let pubPEM = "-----BEGIN RSA PUBLIC KEY-----\n\(pubDER.base64EncodedString())\n-----END RSA PUBLIC KEY-----"
    return (privPEM, pubPEM, privDER)
}

private func makeSyntheticJWT(payload: [String: Any]) -> String {
    let headerData = try! JSONSerialization.data(withJSONObject: ["alg": "HS256", "typ": "JWT"])
    let payloadData = try! JSONSerialization.data(withJSONObject: payload)
    return "\(V20Fernet.base64urlEncode(headerData)).\(V20Fernet.base64urlEncode(payloadData)).syntheticSig12345"
}

private final class MockHTTPTransport: V20HTTPTransport, @unchecked Sendable {
    private let handler: @Sendable (URLRequest) throws -> (Int, [String: String], Data)
    private let lock = NSLock()
    private(set) var recordedPaths: [String] = []

    init(handler: @escaping @Sendable (URLRequest) throws -> (Int, [String: String], Data)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            recordedPaths.append("\(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "")")
        }
        let (status, headers, body) = try handler(request)
        let http = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        return (body, http)
    }
}

// MARK: - Keychain Mock CRUD & Zero-Persistence Tests

@Test func credentialStoreSavesLoadsOverwritesAndClearsViaInMemoryMockWithoutPersistingCookie() async throws {
    let mockKeychain = InMemoryKeychainStorage()
    let store = V20CredentialStore(storage: mockKeychain)
    #expect(try store.load() == nil)
    #expect(try store.loadSummary() == nil)

    let fernetKey = V20Fernet.base64urlEncode(Data((0..<32).map { UInt8(($0 * 7 + 11) & 0xFF) }))
    let (privPEM, pubPEM, _) = try makeEphemeralTestRSAKeyPair()
    let syntheticSerial = "8820000000000009"
    let syntheticSig = Data((0..<256).map { UInt8(($0 * 5 + 1) & 0xFF) })
    let syntheticCookie = makeSyntheticJWT(payload: [
        "sub": "user_cn_998877",
        "region": "aws:cn-northwest-1",
        "exp": 4_100_000_000
    ])

    let transport = MockHTTPTransport { req in
        let path = req.url?.path ?? ""
        switch path {
        case "/user-app/profile/account/me":
            let body = try JSONSerialization.data(withJSONObject: ["status": 0, "data": ["id": "user_cn_998877"]])
            return (200, [:], body)
        case "/device-app/device/list":
            let body = try JSONSerialization.data(withJSONObject: [
                "status": 0,
                "data_devices": [
                    ["sn": syntheticSerial, "model": "882", "name": "784894"]
                ]
            ])
            return (200, [:], body)
        case "/device-app/device/sn-sign":
            let plain = try JSONSerialization.data(withJSONObject: [
                "status": 0,
                "data": ["signature": [syntheticSerial: syntheticSig.base64EncodedString()]]
            ])
            let enc = try V20Fernet.encrypt(plaintext: plain, keyBase64URL: fernetKey)
            return (200, ["x-encrypt-response": "1"], Data(enc.utf8))
        case "/device-app/e2ee/gen_key":
            let plain = try JSONSerialization.data(withJSONObject: [
                "status": 0,
                "data": [
                    "private_key_base64": Data(privPEM.utf8).base64EncodedString(),
                    "public_key_base64": Data(pubPEM.utf8).base64EncodedString()
                ]
            ])
            let enc = try V20Fernet.encrypt(plaintext: plain, keyBase64URL: fernetKey)
            return (200, ["x-encrypt-response": "1"], Data(enc.utf8))
        default:
            return (404, [:], Data())
        }
    }

    let importer = V20CredentialImporter(transport: transport, fernetKey: fernetKey)
    let summary = try await importer.importAndStore(
        rawUserToken: "Bearer \(syntheticCookie)",
        preferredRegion: .cn,
        into: store
    )

    #expect(summary.region == .cn)
    #expect(summary.resolvedHost == "https://api.plaud.cn")
    #expect(summary.deviceModel == .notePinS)
    #expect(summary.deviceName == "784894")
    #expect(summary.privateKeyBits == 2048)
    #expect(summary.matches(serialNumber: syntheticSerial))
    #expect(!summary.matches(serialNumber: "8820000000000001"))

    // Verify stored payload in mock Keychain NEVER contains plaud-UT cookie or plaintext 16-char SN
    let rawKeychainBytes = try #require(mockKeychain.rawPayload(service: store.service, account: store.account))
    let rawText = String(data: rawKeychainBytes, encoding: .utf8) ?? ""
    #expect(!rawText.contains(syntheticCookie))
    #expect(!rawText.contains("syntheticSig12345"))
    #expect(!rawText.contains(syntheticSerial))
    #expect(!summary.description.contains(syntheticSerial))

    // Verify reload reconstructs valid 256 B signature, 32-char bindToken, and working RSA-2048 SecKey
    let reloaded = try #require(try store.load())
    #expect(reloaded.snSignature == syntheticSig)
    #expect(reloaded.bindToken32 == "user_cn_998877000000000000000000")
    let secKey = try reloaded.makePrivateSecKey()
    #expect(SecKeyGetBlockSize(secKey) * 8 == 2048)

    // Overwrite and clear work cleanly
    try store.save(reloaded)
    #expect(mockKeychain.count == 1)
    try store.clear()
    #expect(try store.load() == nil)
    #expect(mockKeychain.count == 0)
}

@Test func credentialImporterRejectsWorkspaceTokenAndValidatesInvariants() async throws {
    let mockKeychain = InMemoryKeychainStorage()
    let store = V20CredentialStore(storage: mockKeychain)
    let transport = MockHTTPTransport { _ in (500, [:], Data()) }
    let importer = V20CredentialImporter(transport: transport, fernetKey: V20Fernet.base64urlEncode(Data(repeating: 1, count: 32)))

    let workspaceJWT = makeSyntheticJWT(payload: [
        "sub": "user_1",
        "typ": "WT",
        "wid": "workspace_999"
    ])
    await #expect(throws: V20CredentialStoreError.workspaceTokenRejected) {
        _ = try await importer.importAndStore(rawUserToken: workspaceJWT, preferredRegion: .cn, into: store)
    }
    #expect(mockKeychain.count == 0)

    // Invalid signature length / bindToken length rejected before Keychain write
    let (_, _, privDER) = try makeEphemeralTestRSAKeyPair()
    let summary = V20CredentialSummary(
        region: .cn,
        resolvedHost: "https://api.plaud.cn",
        deviceModel: .notePinS,
        deviceName: nil,
        serialPrefix: "882",
        serialLength: 16,
        serialSHA256Hex: V20Redactor.sha256Hex(Data("8820000000000009".utf8)),
        snSignSHA256Prefix: "11223344",
        privateKeySHA256Prefix: "55667788",
        privateKeyBits: 2048,
        bindTokenSHA256Prefix: "99aabbcc"
    )
    #expect(throws: V20CredentialStoreError.self) {
        _ = try V20StoredCredentials(
            summary: summary,
            snSignature: Data(repeating: 1, count: 128), // not 256 B
            privateKeyPKCS1DER: privDER,
            bindToken32: String(repeating: "0", count: 32)
        )
    }
    #expect(throws: V20CredentialStoreError.self) {
        _ = try V20StoredCredentials(
            summary: summary,
            snSignature: Data(repeating: 1, count: 256),
            privateKeyPKCS1DER: privDER,
            bindToken32: "too_short"
        )
    }
}

@Test func missingOrMalformedTransportNeverSendsAuthorization() async throws {
    let transport = MockHTTPTransport { _ in (500, [:], Data()) }
    let store = InMemoryKeychainStorage()
    let token = makeSyntheticJWT(payload: ["sub": "fixture", "exp": 4_100_000_000])
    for value in [nil, "", "   ", "malformed"] {
        let importer = V20CredentialImporter(transport: transport, fernetKey: value)
        #expect(!importer.canImport)
        await #expect(throws: V20CredentialStoreError.transportUnavailable) {
            _ = try await importer.importAndStore(rawUserToken: token, into: V20CredentialStore(storage: store))
        }
    }
    #expect(transport.recordedPaths.isEmpty)
    #expect(store.count == 0)
}
