// SPDX-License-Identifier: MPL-2.0
import Foundation
import Security
import Testing
import LinkModel

// MARK: - Synthetic Test Helpers (Zero Real Credentials)

private func makeSyntheticJWT(payload: [String: Any]) throws -> String {
    let headerData = try JSONSerialization.data(withJSONObject: ["alg": "HS256", "typ": "JWT"])
    let payloadData = try JSONSerialization.data(withJSONObject: payload)
    let sigData = Data("synthetic-signature-bytes".utf8)
    func b64u(_ d: Data) -> String {
        V20Fernet.base64urlEncode(d).replacingOccurrences(of: "=", with: "")
    }
    return "\(b64u(headerData)).\(b64u(payloadData)).\(b64u(sigData))"
}

private func makeSyntheticFernetKey() -> String {
    // 32 deterministic synthetic bytes (not a real service key)
    let raw = Data((0..<32).map { UInt8(($0 * 7 + 13) & 0xFF) })
    return V20Fernet.base64urlEncode(raw)
}

private func derLength(_ count: Int) -> [UInt8] {
    if count < 0x80 { return [UInt8(count)] }
    var lenBytes: [UInt8] = []
    var n = count
    while n > 0 {
        lenBytes.insert(UInt8(n & 0xFF), at: 0)
        n >>= 8
    }
    return [UInt8(0x80 | lenBytes.count)] + lenBytes
}

private func derWrap(tag: UInt8, content: Data) -> Data {
    var out = Data([tag])
    out.append(contentsOf: derLength(content.count))
    out.append(content)
    return out
}

private func makeEphemeralRSA2048PEMPair() throws -> (privatePKCS8PEM: String, publicSPKIPEM: String) {
    let attrs: [CFString: Any] = [
        kSecAttrKeyType: kSecAttrKeyTypeRSA,
        kSecAttrKeySizeInBits: 2048
    ]
    var err: Unmanaged<CFError>?
    guard let privKey = SecKeyCreateRandomKey(attrs as CFDictionary, &err),
          let pubKey = SecKeyCopyPublicKey(privKey),
          let pkcs1Priv = SecKeyCopyExternalRepresentation(privKey, &err) as Data?,
          let pkcs1Pub = SecKeyCopyExternalRepresentation(pubKey, &err) as Data?
    else {
        throw V20APIError.invalidRSAKey("failed to generate ephemeral test RSA-2048 key")
    }

    // rsaEncryption OID (1.2.840.113549.1.1.1) + NULL
    let rsaAlgID = Data([0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])

    // PKCS#8 PrivateKeyInfo ::= SEQUENCE { INTEGER 0, AlgorithmIdentifier, OCTET STRING pkcs1Priv }
    var pkcs8Inner = Data([0x02, 0x01, 0x00])
    pkcs8Inner.append(rsaAlgID)
    pkcs8Inner.append(derWrap(tag: 0x04, content: pkcs1Priv))
    let pkcs8DER = derWrap(tag: 0x30, content: pkcs8Inner)

    // SPKI SubjectPublicKeyInfo ::= SEQUENCE { AlgorithmIdentifier, BIT STRING (0x00 || pkcs1Pub) }
    var bitStringContent = Data([0x00])
    bitStringContent.append(pkcs1Pub)
    var spkiInner = Data(rsaAlgID)
    spkiInner.append(derWrap(tag: 0x03, content: bitStringContent))
    let spkiDER = derWrap(tag: 0x30, content: spkiInner)

    let privPEM = "-----BEGIN PRIVATE KEY-----\n\(pkcs8DER.base64EncodedString())\n-----END PRIVATE KEY-----"
    let pubPEM = "-----BEGIN PUBLIC KEY-----\n\(spkiDER.base64EncodedString())\n-----END PUBLIC KEY-----"
    return (privPEM, pubPEM)
}

// MARK: - JWT, Region & BindToken Tests

@Test func inspectsUserTokenDerivesPaddedBindTokenAndRedactsDescription() throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let jwt = try makeSyntheticJWT(payload: [
        "sub": "user_synthetic_123",
        "typ": "UT",
        "region": "aws:ap-southeast-1",
        "exp": 1_760_100_000
    ])
    let wrapped = "Bearer \"\(jwt)\""

    let material = try V20JWTInspector.inspect(wrapped, now: now)
    #expect(material.rawToken == jwt)
    #expect(material.summary.isUserToken)
    #expect(!material.summary.isWorkspaceToken)
    #expect(!material.summary.isExpired)
    #expect(material.summary.inferredBaseURL == "https://api-apse1.plaud.ai")
    #expect(material.bindToken32 == "user_synthetic_12300000000000000")
    #expect(material.bindToken32.count == 32)
    #expect(!material.description.contains(jwt))
    #expect(!material.description.contains("user_synthetic_123"))
}

@Test func flagsWorkspaceTokenAndExpiredTokenAndNormalizesJsonWrapper() throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let jwt = try makeSyntheticJWT(payload: [
        "sub": "ws_user_999",
        "wid": "workspace_abc",
        "region": "aws:eu-central-1",
        "exp": 1_750_000_000
    ])
    let jsonBlob = #"{"tokenstr": "Bearer \#(jwt)"}"#

    let material = try V20JWTInspector.inspect(jsonBlob, now: now)
    #expect(material.summary.isWorkspaceToken)
    #expect(!material.summary.isUserToken)
    #expect(material.summary.isExpired)
    #expect(material.summary.inferredBaseURL == "https://api-euc1.plaud.ai")
}

// MARK: - X-Encrypt-Response (Fernet) Decryption Tests

@Test func fernetEncryptAndDecryptRoundTripWorksAndRejectsTampering() throws {
    let key = makeSyntheticFernetKey()
    let iv = Data((0..<16).map { UInt8($0 + 1) })
    let plaintext = Data(#"{"status":0,"data":{"ok":true}}"#.utf8)

    let token = try V20Fernet.encrypt(plaintext: plaintext, keyBase64URL: key, timestamp: 1_760_000_000, iv: iv)
    let decrypted = try V20Fernet.decrypt(token: token, keyBase64URL: key)
    #expect(decrypted == plaintext)

    // Tamper last byte (HMAC failure)
    var tamperedChars = Array(token)
    tamperedChars[tamperedChars.count - 2] = (tamperedChars[tamperedChars.count - 2] == "A") ? "B" : "A"
    #expect(throws: V20FernetError.invalidHMAC) {
        _ = try V20Fernet.decrypt(token: String(tamperedChars), keyBase64URL: key)
    }

    // Wrong version byte (0x81 instead of 0x80)
    var raw = try #require(V20Fernet.base64urlDecode(token))
    raw[0] = 0x81
    #expect(throws: V20FernetError.invalidTokenFormat) {
        _ = try V20Fernet.decrypt(token: V20Fernet.base64urlEncode(raw), keyBase64URL: key)
    }

    // Wrong key length
    #expect(throws: V20FernetError.invalidKeyLength) {
        _ = try V20Fernet.decrypt(token: token, keyBase64URL: "short")
    }
}

// MARK: - Response Parsing, Domain Redirect & Error Code Tests

@Test func decodesEncryptedResponseAndFollowsFirstPartyDomainRedirectsOnly() throws {
    let key = makeSyntheticFernetKey()
    let redirectPayload = Data(#"{"status":-302,"data":{"domains":{"api":"https://api-apse1.plaud.ai/"}}}"#.utf8)
    let fernetBody = try V20Fernet.encrypt(plaintext: redirectPayload, keyBase64URL: key)

    let outcome = try V20ResponseDecoder.decodeEnvelope(
        httpStatus: 200,
        headers: ["X-Encrypt-Response": "1"],
        body: Data(fernetBody.utf8),
        fernetKey: key
    )
    if case .regionRedirect(let newBaseURL, let wasEncrypted) = outcome {
        #expect(newBaseURL == "https://api-apse1.plaud.ai")
        #expect(wasEncrypted)
    } else {
        Issue.record("Expected regionRedirect outcome")
    }

    // Also supports fallback `data.domain` shape from Plaud.app 4.6.0
    let fallbackPayload = Data(#"{"status":-302,"data":{"domain":"https://api-use1.plaud.ai"}}"#.utf8)
    let fallbackOutcome = try V20ResponseDecoder.decodeEnvelope(
        httpStatus: 200,
        headers: [:],
        body: fallbackPayload,
        fernetKey: nil
    )
    if case .regionRedirect(let newBaseURL, let wasEncrypted) = fallbackOutcome {
        #expect(newBaseURL == "https://api-use1.plaud.ai")
        #expect(!wasEncrypted)
    } else {
        Issue.record("Expected fallback regionRedirect outcome")
    }

    // Reject third-party or non-HTTPS redirect targets
    let evilPayload = Data(#"{"status":-302,"data":{"domains":{"api":"https://evil.example.com"}}}"#.utf8)
    #expect(throws: V20GuardrailError.nonFirstPartyDomain("https://evil.example.com")) {
        _ = try V20ResponseDecoder.decodeEnvelope(httpStatus: 200, headers: [:], body: evilPayload, fernetKey: nil)
    }
    let httpPayload = Data(#"{"status":-302,"data":{"domains":{"api":"http://api-apse1.plaud.ai"}}}"#.utf8)
    #expect(throws: V20GuardrailError.nonFirstPartyDomain("http://api-apse1.plaud.ai")) {
        _ = try V20ResponseDecoder.decodeEnvelope(httpStatus: 200, headers: [:], body: httpPayload, fernetKey: nil)
    }
}

@Test func mapsBusinessAndHttpErrorsAndScrubsSensitiveErrorText() throws {
    let jwt = try makeSyntheticJWT(payload: ["sub": "secret_sub_42", "typ": "UT"])
    let errBody = Data(#"{"status":-3900,"msg":"bad token \#(jwt) for 8821234567890123 owner@example.com"}"#.utf8)
    do {
        _ = try V20ResponseDecoder.decodeEnvelope(httpStatus: 200, headers: [:], body: errBody, fernetKey: nil)
        Issue.record("Expected invalidToken error")
    } catch let error as V20APIError {
        guard case .invalidToken(let status, let msg) = error else {
            Issue.record("Unexpected error: \(error)")
            return
        }
        #expect(status == -3900)
        #expect(!msg.contains(jwt))
        #expect(!msg.contains("8821234567890123"))
        #expect(!msg.contains("owner@example.com"))
        #expect(msg.contains("<redacted-jwt>"))
        #expect(msg.contains("<redacted-sn>"))
        #expect(msg.contains("<redacted-email>"))
    }

    #expect(throws: V20APIError.unauthorized(status: -401, message: "expired")) {
        _ = try V20ResponseDecoder.decodeEnvelope(
            httpStatus: 200,
            headers: [:],
            body: Data(#"{"status":-401,"msg":"expired"}"#.utf8),
            fernetKey: nil
        )
    }

    #expect(throws: V20APIError.httpStatus(429, "Rate Limited（请求过于频繁，请稍后重试）")) {
        _ = try V20ResponseDecoder.decodeEnvelope(httpStatus: 429, headers: [:], body: Data(), fernetKey: nil)
    }
}

@Test func parsesDeviceListCheckSnInfoSnSignAndGenKeyWithStrictRedaction() throws {
    let syntheticSN = "8820000000000042"
    let deviceListJSON: [String: Any] = [
        "status": 0,
        "data_devices": [
            ["sn": syntheticSN, "name": "My NotePin S", "version_name": "V1.2.7"]
        ]
    ]
    let devices = V20ResponseDecoder.parseDeviceList(deviceListJSON)
    #expect(devices.count == 1)
    #expect(devices[0].model == .notePinS)
    #expect(!devices[0].description.contains(syntheticSN))
    #expect(devices[0].description.contains("882*************"))

    let bindToken = V20JWTInspector.deriveBindToken(subject: "uid_987654")
    let checkSnJSON: [String: Any] = [
        "status": 0,
        "data": [
            "is_bind": true,
            "token_list": [bindToken],
            "email": "alice@example.com"
        ]
    ]
    let checkSummary = V20ResponseDecoder.parseCheckSnInfo(
        checkSnJSON,
        expectedSubject: "uid_987654",
        expectedBindToken: bindToken
    )
    #expect(checkSummary.isBound == true)
    #expect(checkSummary.tokenListCount == 1)
    #expect(checkSummary.bindTokenMatched == true)
    #expect(!checkSummary.description.contains("alice@example.com"))
    #expect(!checkSummary.description.contains("uid_987654"))

    // sn-sign: 256-byte RSA-2048 signature
    let sigBytes = Data((0..<256).map { UInt8($0) })
    let sigB64 = sigBytes.base64EncodedString()
    let snSignJSON: [String: Any] = [
        "status": 0,
        "data": ["signature": [syntheticSN: sigB64]]
    ]
    let sigSummary = try V20ResponseDecoder.parseSnSign(snSignJSON, serial: syntheticSN)
    #expect(sigSummary.decodedByteCount == 256)
    #expect(sigSummary.isRSA2048Length)
    #expect(!sigSummary.description.contains(sigB64))

    // Wrong signature length rejected
    let shortSignJSON: [String: Any] = [
        "status": 0,
        "data": ["signature": [syntheticSN: Data(repeating: 0xAA, count: 128).base64EncodedString()]]
    ]
    #expect(throws: V20APIError.invalidSignatureLength(expected: 256, actual: 128)) {
        _ = try V20ResponseDecoder.parseSnSign(shortSignJSON, serial: syntheticSN)
    }

    // gen_key: ephemeral RSA-2048 PKCS#8 + SPKI pair consistency check
    let (privPEM, pubPEM) = try makeEphemeralRSA2048PEMPair()
    let genKeyJSON: [String: Any] = [
        "status": 0,
        "data": [
            "private_key_base64": Data(privPEM.utf8).base64EncodedString(),
            "public_key_base64": Data(pubPEM.utf8).base64EncodedString()
        ]
    ]
    let keySummary = try V20ResponseDecoder.parseGenKey(genKeyJSON)
    #expect(keySummary.privateKeyPEMType == "PRIVATE KEY")
    #expect(keySummary.privateKeyBits == 2048)
    #expect(keySummary.publicKeyPEMType == "PUBLIC KEY")
    #expect(keySummary.publicKeyMatchesPrivateKey)
    #expect(!keySummary.description.contains("BEGIN PRIVATE KEY"))
    #expect(!keySummary.description.contains(privPEM))
}

// MARK: - Safety Guardrail Tests

@Test func guardrailsBlockCliTokensWriteEndpointsAndUnconfirmedGenKey() throws {
    // Reject CLI --token arguments
    #expect(throws: V20GuardrailError.cliTokenArgumentForbidden("--token")) {
        try V20EndpointGuardrail.validateCLIArguments(["--stage", "read-only", "--token", "secret"])
    }
    #expect(throws: V20GuardrailError.cliTokenArgumentForbidden("--user-token")) {
        try V20EndpointGuardrail.validateCLIArguments(["--user-token=secret"])
    }
    try V20EndpointGuardrail.validateCLIArguments(["--stage", "read-only", "--self-test"])

    // read-only stage allows only confirmed read-only endpoints
    try V20EndpointGuardrail.validateEndpoint(method: "GET", path: "/user-app/profile/account/me?fields=passport", stage: .readOnly)
    try V20EndpointGuardrail.validateEndpoint(method: "GET", path: "/device-app/device/list", stage: .readOnly)
    try V20EndpointGuardrail.validateEndpoint(method: "POST", path: "/device-app/device/check-sn-info", stage: .readOnly)
    try V20EndpointGuardrail.validateEndpoint(method: "POST", path: "/device-app/device/sn-sign", stage: .readOnly)

    // read-only stage hard-blocks gen_key and all write/bind/unbind/delete endpoints
    #expect(throws: V20GuardrailError.endpointBlockedInStage(method: "POST", path: "/device-app/e2ee/gen_key", stage: .readOnly)) {
        try V20EndpointGuardrail.validateEndpoint(method: "POST", path: "/device-app/e2ee/gen_key", stage: .readOnly)
    }
    #expect(throws: V20GuardrailError.endpointBlockedInStage(method: "POST", path: "/device-app/device/unbind", stage: .readOnly)) {
        try V20EndpointGuardrail.validateEndpoint(method: "POST", path: "/device-app/device/unbind", stage: .readOnly)
    }
    #expect(throws: V20GuardrailError.endpointBlockedInStage(method: "POST", path: "/device-app/device/bind", stage: .genKeyProbe)) {
        try V20EndpointGuardrail.validateEndpoint(method: "POST", path: "/device-app/device/bind", stage: .genKeyProbe)
    }

    // gen-key-probe requires risk flag + interactive TTY + exact confirmation phrase
    #expect(throws: V20GuardrailError.genKeyRiskFlagRequired) {
        try V20EndpointGuardrail.validateGenKeyProbeGate(
            acknowledgedRiskFlag: false,
            isInteractiveTTY: true,
            confirmationInput: "PROBE GEN_KEY"
        )
    }
    #expect(throws: V20GuardrailError.genKeyInteractiveTTYRequired) {
        try V20EndpointGuardrail.validateGenKeyProbeGate(
            acknowledgedRiskFlag: true,
            isInteractiveTTY: false,
            confirmationInput: "PROBE GEN_KEY"
        )
    }
    #expect(throws: V20GuardrailError.genKeyConfirmationMismatch) {
        try V20EndpointGuardrail.validateGenKeyProbeGate(
            acknowledgedRiskFlag: true,
            isInteractiveTTY: true,
            confirmationInput: "yes"
        )
    }
    try V20EndpointGuardrail.validateGenKeyProbeGate(
        acknowledgedRiskFlag: true,
        isInteractiveTTY: true,
        confirmationInput: "  PROBE GEN_KEY \n"
    )
}

@Test func detectsMismatchedRsaKeyPairAndMissingFernetKey() throws {
    let pairA = try makeEphemeralRSA2048PEMPair()
    let pairB = try makeEphemeralRSA2048PEMPair()
    let mismatchSummary = try V20RSAKeyValidator.validatePair(
        privatePEM: pairA.privatePKCS8PEM,
        publicPEM: pairB.publicSPKIPEM
    )
    #expect(mismatchSummary.privateKeyBits == 2048)
    #expect(!mismatchSummary.publicKeyMatchesPrivateKey)

    #expect(throws: V20FernetError.missingKey) {
        _ = try V20ResponseDecoder.decodeEnvelope(
            httpStatus: 200,
            headers: ["x-encrypt-response": "1"],
            body: Data("gAAAAABfake".utf8),
            fernetKey: nil
        )
    }

    // 2x sn-sign idempotency comparison
    let sn = "8820000000000077"
    let sigA = Data(repeating: 0x11, count: 256).base64EncodedString()
    let sigB = Data(repeating: 0x22, count: 256).base64EncodedString()
    let r1 = try V20ResponseDecoder.parseSnSign(["status": 0, "data": ["signature": [sn: sigA]]], serial: sn)
    let r2 = try V20ResponseDecoder.parseSnSign(["status": 0, "data": ["signature": [sn: sigA]]], serial: sn)
    let r3 = try V20ResponseDecoder.parseSnSign(["status": 0, "data": ["signature": [sn: sigB]]], serial: sn)
    #expect(r1.sha256Full == r2.sha256Full)
    #expect(r1.sha256Full != r3.sha256Full)
}

// MARK: - Chinese Edition (plaud.cn) Region & Domain Isolation Tests

@Test func supportsChinesePlaudDomainsRegionClaimsAndEnforcesRegionIsolation() throws {
    // 1. Official CN production & shard HTTPS domains allowed in .auto and .cn
    #expect(V20DomainGuard.isFirstPartyPlaudAPI("https://api.plaud.cn", region: .auto))
    #expect(V20DomainGuard.isFirstPartyPlaudAPI("https://api.plaud.cn", region: .cn))
    #expect(V20DomainGuard.isFirstPartyPlaudAPI("https://api-cn1.plaud.cn", region: .cn))
    #expect(try V20DomainGuard.normalizeBaseURL("https://api.plaud.cn/", region: .cn) == "https://api.plaud.cn")

    // 2. Strict region isolation mirroring Plaud.app 4.6.0 firstPartyDomain:
    //    .plaud.ai is rejected under .cn, and .plaud.cn is rejected under .global
    #expect(!V20DomainGuard.isFirstPartyPlaudAPI("https://api.plaud.ai", region: .cn))
    #expect(!V20DomainGuard.isFirstPartyPlaudAPI("https://api-apse1.plaud.ai", region: .cn))
    #expect(!V20DomainGuard.isFirstPartyPlaudAPI("https://api.plaud.cn", region: .global))

    // 3. Rejects spoofed / non-API / non-HTTPS CN hosts
    #expect(!V20DomainGuard.isFirstPartyPlaudAPI("http://api.plaud.cn", region: .cn))
    #expect(!V20DomainGuard.isFirstPartyPlaudAPI("https://evil.plaud.cn", region: .cn))
    #expect(!V20DomainGuard.isFirstPartyPlaudAPI("https://api.plaud.cn.evil.com", region: .cn))
    #expect(!V20DomainGuard.isFirstPartyPlaudAPI("https://api.plaud.cn:8443", region: .cn))

    // 4. CN JWT region claim auto-detection & pld_tokenstr normalization
    for claim in ["cn", "china", "zh-cn", "aliyun:cn-shanghai", "aws:cn-north-1", "cn-shenzhen"] {
        #expect(V20DomainGuard.isCNRegionClaim(claim))
        #expect(V20DomainGuard.host(forRegionClaim: claim, preferredRegion: .auto) == "https://api.plaud.cn")
    }
    let cnJWT = try makeSyntheticJWT(payload: [
        "sub": "cn_user_001",
        "typ": "UT",
        "region": "aliyun:cn-shanghai",
        "exp": 4_102_444_800
    ])
    let cnMaterial = try V20JWTInspector.inspect(#"{"pld_tokenstr": "Bearer \#(cnJWT)"}"#)
    #expect(cnMaterial.summary.inferredBaseURL == "https://api.plaud.cn")
    #expect(cnMaterial.summary.isUserToken)

    // 5. Initial target resolution: --region cn overrides missing region claim,
    //    and --base-url https://api.plaud.cn auto-locks region to .cn
    let cnExplicit = try V20DomainGuard.resolveInitialTarget(
        preferredRegion: .cn,
        baseURLOverride: nil,
        tokenRegionClaim: nil
    )
    #expect(cnExplicit.baseURL == "https://api.plaud.cn")
    #expect(cnExplicit.effectiveRegion == .cn)

    let cnFromURL = try V20DomainGuard.resolveInitialTarget(
        preferredRegion: .auto,
        baseURLOverride: "https://api.plaud.cn/",
        tokenRegionClaim: nil
    )
    #expect(cnFromURL.baseURL == "https://api.plaud.cn")
    #expect(cnFromURL.effectiveRegion == .cn)

    // 6. -302 redirect handling for CN shards and cross-region rejection
    let cnRedirect = Data(#"{"status":-302,"data":{"domains":{"api":"https://api-cn1.plaud.cn/"}}}"#.utf8)
    let outcome = try V20ResponseDecoder.decodeEnvelope(
        httpStatus: 200,
        headers: [:],
        body: cnRedirect,
        fernetKey: nil,
        region: .cn
    )
    if case .regionRedirect(let host, _) = outcome {
        #expect(host == "https://api-cn1.plaud.cn")
    } else {
        Issue.record("Expected CN regionRedirect")
    }

    let crossRegionRedirect = Data(#"{"status":-302,"data":{"domains":{"api":"https://api-apse1.plaud.ai"}}}"#.utf8)
    #expect(throws: V20GuardrailError.nonFirstPartyDomain("https://api-apse1.plaud.ai")) {
        _ = try V20ResponseDecoder.decodeEnvelope(
            httpStatus: 200,
            headers: [:],
            body: crossRegionRedirect,
            fernetKey: nil,
            region: .cn
        )
    }
}

@Test func handlesSyntheticCnPlaudUtCharacteristicsConsumerModelCodeAndPlainPemGenKey() throws {
    // 1. Synthetic CN plaud-UT JWT shape: no `typ` field, `region = aws:cn-northwest-1`, no `wid`/`mid`
    let cnTestJWT = try makeSyntheticJWT(payload: [
        "sub": "cn_live_sub_001",
        "region": "aws:cn-northwest-1",
        "exp": 4_102_444_800
    ])
    let mat = try V20JWTInspector.inspect(#"{"plaud-UT": "\#(cnTestJWT)"}"#)
    #expect(!mat.summary.isWorkspaceToken)
    #expect(mat.summary.tokenType == nil)
    #expect(mat.summary.inferredBaseURL == "https://api.plaud.cn")
    #expect(mat.bindToken32.count == 32)

    // 2. Rejects --plaud-ut CLI flag
    #expect(throws: V20GuardrailError.cliTokenArgumentForbidden("--plaud-ut")) {
        try V20EndpointGuardrail.validateCLIArguments(["--region", "cn", "--plaud-ut", "secret"])
    }

    // 3. Consumer check-sn-info model code uses device/list raw `model` or 3-digit prefix ("882"), NOT "notepins"
    let listWithModel: [String: Any] = [
        "status": 0,
        "data_devices": [
            ["sn": "8820000000000091", "name": "Sample Device", "model": 882],
            ["sn": "8820000000000092", "name": "Fallback"]
        ]
    ]
    let parsed = V20ResponseDecoder.parseDeviceList(listWithModel)
    #expect(parsed.count == 2)
    #expect(parsed[0].rawModelCode == "882")
    #expect(parsed[0].consumerModelCode == "882")
    #expect(parsed[1].rawModelCode == nil)
    #expect(parsed[1].consumerModelCode == "882")

    // 4. gen_key fallback: supports plain PEM in `private_key` / `public_key` and full 64-hex SHA-256 comparison
    let (privPEM, pubPEM) = try makeEphemeralRSA2048PEMPair()
    let plainPemJSON: [String: Any] = [
        "status": 0,
        "data": ["private_key": privPEM, "public_key": pubPEM]
    ]
    let summary = try V20ResponseDecoder.parseGenKey(plainPemJSON)
    #expect(summary.privateKeyBits == 2048)
    #expect(summary.publicKeyMatchesPrivateKey)
    #expect(summary.privateKeySHA256Full.count == 64)
    #expect(summary.publicKeySHA256Full.count == 64)
    #expect(summary.privateKeySHA256Prefix.count == 8)
}

@Test func checkSnInfoDistinguishesNotReturnedFromMismatchAndLogsOnlyKeyNames() {
    let bindToken = V20JWTInspector.deriveBindToken(subject: "uid_cn_001")

    // Empty / omitted token_list must report NOT_RETURNED (never false-positive MISMATCH)
    let omittedJSON: [String: Any] = [
        "status": 0,
        "data": ["is_bind": true, "phone": "13800138000"]
    ]
    let omitted = V20ResponseDecoder.parseCheckSnInfo(
        omittedJSON,
        expectedSubject: "uid_cn_001",
        expectedBindToken: bindToken
    )
    #expect(omitted.isBound == true)
    #expect(omitted.tokenListCount == 0)
    #expect(omitted.bindTokenMatchStatus == .notReturned)
    #expect(omitted.bindTokenMatched == nil)
    #expect(omitted.responseTopKeys == ["data", "status"])
    #expect(omitted.dataKeys == ["is_bind", "phone"])
    #expect(omitted.description.contains("bindToken_match=NOT_RETURNED"))
    #expect(!omitted.description.contains("MISMATCH"))
    #expect(!omitted.description.contains("13800138000"))

    // Explicit non-empty token_list without our bindToken must report MISMATCH
    let otherToken = V20JWTInspector.deriveBindToken(subject: "uid_other_999")
    let mismatchJSON: [String: Any] = [
        "status": 0,
        "data": ["is_bind": true, "token_list": [otherToken]]
    ]
    let mismatch = V20ResponseDecoder.parseCheckSnInfo(
        mismatchJSON,
        expectedSubject: "uid_cn_001",
        expectedBindToken: bindToken
    )
    #expect(mismatch.bindTokenMatchStatus == .mismatch)
    #expect(mismatch.bindTokenMatched == false)
    #expect(mismatch.description.contains("bindToken_match=MISMATCH"))
    #expect(!mismatch.description.contains("uid_other_999"))

    // Device list itemKeys only exposes sorted field names, never secret values
    let devices = V20ResponseDecoder.parseDeviceList([
        "status": 0,
        "data_devices": [["sn": "8820000000000099", "model": "882", "name": "Sample Device", "bind_token": "secret_val"]]
    ])
    #expect(devices.count == 1)
    #expect(devices[0].itemKeys == ["bind_token", "model", "name", "sn"])
    #expect(!devices[0].description.contains("secret_val"))
}
