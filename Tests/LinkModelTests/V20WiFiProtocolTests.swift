// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Darwin
import Foundation
import Security
import Testing
import LinkModel

// MARK: - Ephemeral Test Helpers (Zero Real Keys, Zero Real Keychain, Zero BLE/Wi-Fi)

private func generateEphemeralRSAKeyPair() throws -> (priv: SecKey, pub: SecKey) {
    let attrs: [CFString: Any] = [
        kSecAttrKeyType: kSecAttrKeyTypeRSA,
        kSecAttrKeySizeInBits: 2048
    ]
    var err: Unmanaged<CFError>?
    guard let priv = SecKeyCreateRandomKey(attrs as CFDictionary, &err),
          let pub = SecKeyCopyPublicKey(priv) else {
        throw V20BleSafetyError.rsaDecryptFailed("ephemeral RSA generation failed")
    }
    return (priv, pub)
}

private func makeSyntheticPlaudAIEncryptedOgg(pubKey: SecKey) throws -> (encrypted: Data, expectedOgg: Data) {
    var bare = Data()
    for i in 0..<75 {
        var frame = Data(repeating: UInt8((i * 7 + 3) & 0xFF), count: 80)
        frame[0] = 0xB8 // 16 kHz mono 20 ms Opus TOC
        bare.append(frame)
    }
    let expectedOgg = V20OggOpusPackager.wrap(rawOpus: bare, frameBytes: 80, channels: 1)
    #expect(V20OggOpusPackager.verifyCompleteOgg(expectedOgg))

    let contentKey = Data((0..<32).map { UInt8(($0 * 11 + 5) & 0xFF) })
    let nonce = Data((0..<12).map { UInt8(($0 * 3 + 9) & 0xFF) })
    var err: Unmanaged<CFError>?
    guard let keyCipher = SecKeyCreateEncryptedData(pubKey, .rsaEncryptionPKCS1, contentKey as CFData, &err) as Data? else {
        throw V20BleSafetyError.rsaDecryptFailed("RSA test encrypt failed")
    }

    var hdr = Data(repeating: 0, count: 512)
    hdr.replaceSubrange(0..<8, with: Data("PLAUD.AI".utf8))
    hdr.replaceSubrange(0x008..<0x00A, with: V20WireCodec.u16LE(1))
    hdr.replaceSubrange(0x00A..<0x00C, with: V20WireCodec.u16LE(512))
    hdr.replaceSubrange(0x032..<0x034, with: V20WireCodec.u16LE(1))
    hdr.replaceSubrange(0x084..<0x090, with: nonce)
    hdr.replaceSubrange(0x100..<0x200, with: keyCipher)

    let ct = try V20E2EEDecryptor.chacha20(expectedOgg, key: contentKey, nonce: nonce, counter: 0)
    return (hdr + ct, expectedOgg)
}

private func connectLoopbackClient(port: UInt16) throws -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard fd >= 0 else { throw V20WiFiSafetyError.socketFailure("client socket failed") }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
    let res = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard res == 0 else {
        Darwin.close(fd)
        throw V20WiFiSafetyError.socketFailure("loopback connect failed errno=\(errno)")
    }
    let upgrade = "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    try V20WiFiWebSocketServer.writeAll(fd: fd, data: Data(upgrade.utf8))

    var rsp = Data()
    let delim = Data("\r\n\r\n".utf8)
    while rsp.range(of: delim) == nil {
        var b: UInt8 = 0
        let n = Darwin.recv(fd, &b, 1, 0)
        guard n == 1 else { Darwin.close(fd); throw V20WiFiSafetyError.webSocketProtocolError("EOF during client upgrade") }
        rsp.append(b)
    }
    let rspStr = String(data: rsp, encoding: .utf8) ?? ""
    guard rspStr.contains("101 Switching Protocols"),
          rspStr.contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") else { // RFC 6455 test vector accept value
        Darwin.close(fd)
        throw V20WiFiSafetyError.webSocketProtocolError("Invalid 101 response")
    }
    return fd
}

// MARK: - 1. BLE cmd 10 / 13 / 138 Encode & Decode + Error Codes + SSID Derivation

@Test func encodesAndDecodesBleWiFiControlCommandsErrorCodesAndHotspotCredentials() throws {
    // cmd 10 OpenWiFiReq without password (4 B) & with 8-byte ASCII password (12 B)
    let reqNoPass = try V20WiFiBleCodec.encodeOpenWiFi(isOTA: false, hotspotPassword: nil)
    #expect(Array(reqNoPass) == [0x01, 0x0A, 0x00, 0x00])

    let reqOTA = try V20WiFiBleCodec.encodeOpenWiFi(isOTA: true, hotspotPassword: "Pass1234")
    #expect(reqOTA.count == 12)
    #expect(Array(reqOTA.prefix(4)) == [0x01, 0x0A, 0x00, 0x01])
    #expect(String(data: reqOTA.suffix(8), encoding: .ascii) == "Pass1234")

    // Invalid password length rejected
    #expect(throws: V20WiFiSafetyError.self) {
        _ = try V20WiFiBleCodec.encodeOpenWiFi(isOTA: false, hotspotPassword: "short")
    }

    // cmd 10 OpenWiFiRsp (4 B without dynamic pass, 12 B with dynamic pass, and error statuses)
    let rspOkNoPass = try V20WiFiBleCodec.decodeOpenWiFiResponse(Data([0x01, 0x0A, 0x00, 0x00]))
    #expect(rspOkNoPass.status == .ok && rspOkNoPass.status.isSuccess && rspOkNoPass.dynamicPassword == nil)

    let rspOkDyn = try V20WiFiBleCodec.decodeOpenWiFiResponse(Data([0x01, 0x0A, 0x00, 0x00]) + Data("Xy98Zw76".utf8))
    #expect(rspOkDyn.status == .ok && rspOkDyn.dynamicPassword == "Xy98Zw76")

    let rspRecording = try V20WiFiBleCodec.decodeOpenWiFiResponse(Data([0x01, 0x0A, 0x00, 0x01]))
    #expect(rspRecording.status == .recordingActive && !rspRecording.status.isSuccess)

    let rspUSB = try V20WiFiBleCodec.decodeOpenWiFiResponse(Data([0x01, 0x0A, 0x00, 0x02]))
    #expect(rspUSB.status == .usbMassStorage)

    let rspBusy = try V20WiFiBleCodec.decodeOpenWiFiResponse(Data([0x01, 0x0A, 0x00, 0x03]))
    #expect(rspBusy.status == .deviceBusy)

    let rspLowBat = try V20WiFiBleCodec.decodeOpenWiFiResponse(Data([0x01, 0x0A, 0x00, 0x04]))
    #expect(rspLowBat.status == .lowBattery)

    // cmd 13 CloseWiFiReq / CloseWiFiRsp
    let closeReq = try V20WiFiBleCodec.encodeCloseWiFi()
    #expect(Array(closeReq) == [0x01, 0x0D, 0x00])
    let closeOk = try V20WiFiBleCodec.decodeCloseWiFiResponse(Data([0x01, 0x0D, 0x00, 0x00]))
    #expect(closeOk.succeeded && !closeOk.wasNotOpen)
    let closeNotOpen = try V20WiFiBleCodec.decodeCloseWiFiResponse(Data([0x01, 0x0D, 0x00, 0x01]))
    #expect(!closeNotOpen.succeeded && closeNotOpen.wasNotOpen)

    // cmd 138 DEV_NEW_FEATURE_REQ (bit 3 = 0x08 -> wifiUseAES, bit 7 = 0x80 -> beacon)
    let featAES = try V20WiFiBleCodec.decodeNewFeatureRequest(Data([0x01, 0x8A, 0x00, 0x88]))
    #expect(featAES.wifiUseAES == true && featAES.isBeaconWakeupSupported == true)
    let featChaCha = try V20WiFiBleCodec.decodeNewFeatureRequest(Data([0x01, 0x8A, 0x00, 0x07]))
    #expect(featChaCha.wifiUseAES == false && featChaCha.isBeaconWakeupSupported == false)
    let featAck = try V20WiFiBleCodec.encodeNewFeatureResponse()
    #expect(Array(featAck) == [0x01, 0x8A, 0x00, 0xFF])

    // Model SSID & password derivation (882 mixed-case "Plaud" vs 880/888 uppercase "PLAUD")
    let cred882Fallback = try V20WiFiBleCodec.deriveHotspotCredentials(serialNumber: "8820000012345678", model: .notePinS)
    #expect(cred882Fallback == V20HotspotCredentials(ssid: "Plaud5678", password: "12345678", passwordSource: .fallbackSerialLast8))

    let cred882Dyn = try V20WiFiBleCodec.deriveHotspotCredentials(
        serialNumber: "8820000012345678",
        model: .notePinS,
        dynamicPassword: "Xy98Zw76",
        customPassword: "Pass1234"
    )
    #expect(cred882Dyn == V20HotspotCredentials(ssid: "Plaud5678", password: "Xy98Zw76", passwordSource: .dynamicFromDevice))

    let cred880 = try V20WiFiBleCodec.deriveHotspotCredentials(serialNumber: "8800000011112222", model: .notePin)
    #expect(cred880.ssid == "PLAUD2222")
    let cred881V20 = try V20WiFiBleCodec.deriveHotspotCredentials(serialNumber: "8810000011113333", model: .notePro, protocolVersion: 20)
    #expect(cred881V20.ssid == "Plaud3333")
    let cred881Legacy = try V20WiFiBleCodec.deriveHotspotCredentials(serialNumber: "8810000011113333", model: .notePro, protocolVersion: 17)
    #expect(cred881Legacy.ssid == "PLAUD3333")
}

// MARK: - 2. Dual AEAD (AES-256-GCM & ChaCha20-Poly1305), Fallback & 882 Shared Seq

@Test func encryptsDecryptsBothAESGCMAndChaCha20With882SharedSeqAndReplayProtection() throws {
    let key = Data((0..<32).map { UInt8(($0 * 3 + 1) & 0xFF) })
    let nonce = Data((0..<12).map { UInt8(($0 + 17) & 0xFF) })
    let aad = Data((0..<12).map { UInt8(($0 + 49) & 0xFF) })

    // 882 (NotePin S) shares BLE txSeq/rxSeq (starts at bleTxSeq=14 -> first Wi-Fi send uses seq=15)
    let appAES = try V20WiFiSessionCipher(key: key, nonce: nonce, aad: aad, bleTxSeq: 14, bleRxSeq: 12, wifiUseAES: true, model: .notePinS)
    let devAES = try V20WiFiSessionCipher(key: key, nonce: nonce, aad: aad, bleTxSeq: 12, bleRxSeq: 14, wifiUseAES: true, model: .notePinS)

    let pdu = try V20WiFiPDUCodec.encodeHandshakeRequest(bindToken32: "uid_12345", timestamp: 1_760_000_000)
    let sealedAES = try appAES.seal(pdu)
    #expect(appAES.currentTxSeq == 15)

    let openedAES = try devAES.open(sealedAES)
    #expect(openedAES.pduData == pdu)
    #expect(openedAES.sequence == 15)
    #expect(openedAES.algorithm == .aes256GCM)

    // Replay of exact same packet MUST fail
    #expect(throws: V20WiFiSafetyError.replayOrAuthFailed) {
        _ = try devAES.open(sealedAES)
    }

    // Tampered tag MUST fail
    var badAES = try appAES.seal(pdu)
    badAES[badAES.count - 1] ^= 0xFF
    #expect(throws: V20WiFiSafetyError.replayOrAuthFailed) {
        _ = try devAES.open(badAES)
    }

    // ChaCha20-Poly1305 path + automatic fallback when peer uses alternate AEAD
    let appChaCha = try V20WiFiSessionCipher(key: key, nonce: nonce, aad: aad, bleTxSeq: 20, bleRxSeq: 19, wifiUseAES: false, model: .notePinS)
    let devPrefersAES = try V20WiFiSessionCipher(key: key, nonce: nonce, aad: aad, bleTxSeq: 19, bleRxSeq: 20, wifiUseAES: true, model: .notePinS)
    let sealedChaCha = try appChaCha.seal(pdu)
    let fallbackOpened = try devPrefersAES.open(sealedChaCha)
    #expect(fallbackOpened.pduData == pdu)
    #expect(fallbackOpened.sequence == 21)
    #expect(fallbackOpened.algorithm == .chacha20Poly1305)

    // 881 (Note Pro) resets independent Wi-Fi seq to 1 -> pre-incremented 2
    let app881 = try V20WiFiSessionCipher(key: key, nonce: nonce, aad: aad, bleTxSeq: 99, bleRxSeq: 88, wifiUseAES: false, model: .notePro)
    #expect(app881.currentTxSeq == 1 && app881.currentRxSeq == -1)
    _ = try app881.seal(pdu)
    #expect(app881.currentTxSeq == 2)
}

// MARK: - 3. Wi-Fi PDU Codec, Chunk Reassembly & Hard Safety Guardrails (BLE + Wi-Fi)

@Test func validatesWiFiPDUCodecReassemblyAndHardBlocksDestructiveCommands() throws {
    // BLE hard guardrails
    try V20WiFiCommandGuard.validateBindState(.bound)
    #expect(throws: V20BleSafetyError.unboundDeviceRefused(.unbound)) {
        try V20WiFiCommandGuard.validateBindState(.unbound)
    }
    for badBle in [V20BleCommand.depair, V20BleCommand.resetPassword, V20BleCommand.deleteFileReq, V20BleCommand.deleteFileRsp, V20BleCommand.clearAllFiles, V20BleCommand.resetFindMy, V20BleCommand.preHandshakeNeedPubKey, V20BleCommand.preHandshakeForceClear, V20BleCommand.eccStartV30] {
        #expect(throws: V20WiFiSafetyError.destructiveBleCommandForbidden(badBle)) {
            try V20WiFiCommandGuard.validateOutboundBleCommand(badBle)
        }
    }

    // Wi-Fi hard guardrails: type 14 (FileDelete) permanently forbidden in BOTH stages
    for stage in [V20WiFiProbeStage.openAndList, .pullOne] {
        #expect(throws: V20WiFiSafetyError.destructiveWiFiCommandForbidden(V20WiFiCommand.fileDelete)) {
            _ = try V20WiFiPDUCodec.encodeGuarded(type: V20WiFiCommand.fileDelete, jsonObject: ["session": 1, "scene": 1], stage: stage)
        }
    }
    // type 12 (FileSync) blocked in open-and-list, allowed in pull-one
    #expect(throws: V20WiFiSafetyError.wifiCommandNotAllowedInStage(V20WiFiCommand.fileSync, .openAndList)) {
        _ = try V20WiFiPDUCodec.encodeFileSyncRequest(sessionId: 100, scene: 1, startOffset: 0, endOffset: 512, stage: .openAndList)
    }
    let syncReqBytes = try V20WiFiPDUCodec.encodeFileSyncRequest(sessionId: 100, scene: 2, startOffset: 64, endOffset: 512, stage: .pullOne)
    let syncReqPDU = try V20WiFiPDU.decode(syncReqBytes)
    #expect(syncReqPDU.type == V20WiFiCommand.fileSync)

    // FileListResponse (type 11) with 2 × 10-byte entries
    let tail = Data(
        V20WireCodec.u32LE(1_760_000_100) + V20WireCodec.u32LE(4096) + V20WireCodec.u16LE(1) +
        V20WireCodec.u32LE(1_760_000_200) + V20WireCodec.u32LE(8192) + V20WireCodec.u16LE(2)
    )
    let flJSON = try JSONSerialization.data(withJSONObject: ["status": 0, "count": 2, "uid": 999, "offset": 0])
    let flWire = try V20WiFiPDU(type: V20WiFiCommand.getFileList, jsonData: flJSON, binaryPayload: tail).encode()
    let flPage = try V20WiFiPDUCodec.decodeFileListPage(try V20WiFiPDU.decode(flWire))
    #expect(flPage.totalCount == 2 && flPage.entries.count == 2)
    #expect(flPage.entries[0] == V20WiFiFileEntry(sessionId: 1_760_000_100, size: 4096, scene: 1))
    #expect(flPage.entries[1] == V20WiFiFileEntry(sessionId: 1_760_000_200, size: 8192, scene: 2))

    // SayHello token verification (both bindToken32 and MD5(sn))
    let sn = "8820000012345678"
    let bind32 = V20JWTInspector.deriveBindToken(subject: "uid_99", protocolVersion: 20)
    let md5SN = Insecure.MD5.hash(data: Data(sn.utf8)).map { String(format: "%02x", $0) }.joined()
    #expect(V20WiFiSayHello(sn: sn, version: "V1.2.7", token: bind32, protocolVersion: 20, pduVersion: 1).matchesExpectedToken(bindToken32: bind32, serialNumber: sn))
    #expect(V20WiFiSayHello(sn: sn, version: "V1.2.7", token: md5SN, protocolVersion: 20, pduVersion: 1).matchesExpectedToken(bindToken32: bind32, serialNumber: sn))

    // Out-of-order chunk reassembly & gap detection
    var asm = V20WiFiFileAssembler(sessionId: 42, expectedTotalSize: 6)
    try asm.append(V20WiFiFileSyncContent(sessionId: 42, offset: 3, length: 3, isLast: true, payload: Data([4, 5, 6])))
    #expect(throws: V20WiFiSafetyError.incompleteTransfer(received: 0, expected: 6)) {
        _ = try asm.finalize()
    }
    try asm.append(V20WiFiFileSyncContent(sessionId: 42, offset: 0, length: 3, isLast: false, payload: Data([1, 2, 3])))
    #expect(try asm.finalize() == Data([1, 2, 3, 4, 5, 6]))
}

// MARK: - 4. Network Interface Selection & en0 / utun* Isolation

@Test func selectsWiFiInterfaceEn1AndStrictlyExcludesWiredEn0AndVpnUtunInterfaces() {
    let snapshot: [V20NetworkInterface] = [
        V20NetworkInterface(name: "lo0", ipv4Address: "127.0.0.1", isLoopback: true),
        V20NetworkInterface(name: "en0", ipv4Address: "192.168.31.100"),
        V20NetworkInterface(name: "utun6", ipv4Address: "100.64.0.2"),
        V20NetworkInterface(name: "utun1024", ipv4Address: "198.18.0.1"),
        V20NetworkInterface(name: "en1", ipv4Address: "169.254.12.34"), // APIPA must be rejected
        V20NetworkInterface(name: "en1", ipv4Address: "192.168.31.153")
    ]

    // Excludes APIPA, en0, utun*; returns en1 current private IP when requireIPChange == false
    let initial = V20WiFiInterfaceSelector.selectBindInterface(from: snapshot, preferredInterface: "en1")
    #expect(initial?.name == "en1" && initial?.ipv4Address == "192.168.31.153")

    // When requireIPChange == true and en1 hasn't switched yet, returns nil
    let unchanged = V20WiFiInterfaceSelector.selectBindInterface(
        from: snapshot,
        preferredInterface: "en1",
        previousIPv4: "192.168.31.153",
        requireIPChange: true
    )
    #expect(unchanged == nil)

    // Once en1 joins NotePin S SoftAP and gets DHCP 192.168.4.2, selects it immediately while en0 stays untouched
    let switchedSnapshot = Array(snapshot.dropLast()) + [V20NetworkInterface(name: "en1", ipv4Address: "192.168.4.2")]
    let switched = V20WiFiInterfaceSelector.selectBindInterface(
        from: switchedSnapshot,
        preferredInterface: "en1",
        previousIPv4: "192.168.31.153",
        requireIPChange: true
    )
    #expect(switched?.name == "en1" && switched?.ipv4Address == "192.168.4.2")

    // Rejects selecting VPN utun* even if explicitly passed as preferredInterface
    #expect(V20WiFiInterfaceSelector.selectBindInterface(from: snapshot, preferredInterface: "utun6") == nil)
    #expect(!V20WiFiInterfaceSelector.isPrivateHotspotIPv4("169.254.1.2"))
    #expect(!V20WiFiInterfaceSelector.isPrivateHotspotIPv4("100.64.0.2"))
    #expect(!V20WiFiInterfaceSelector.isPrivateHotspotIPv4("198.18.0.1"))
    #expect(V20WiFiInterfaceSelector.isPrivateHotspotIPv4("192.168.4.2"))
    #expect(V20WiFiInterfaceSelector.isPrivateHotspotIPv4("10.0.1.5"))
}

// MARK: - 5. End-to-End Local Loopback Reverse WebSocket + E2EE Decrypt + Atomic .ogg Export

@Test func loopbackReverseWebSocketRunsHandshakeListPullDecryptAndAtomicOggExport() throws {
    let (priv, pub) = try generateEphemeralRSAKeyPair()
    let (encryptedRecording, expectedOgg) = try makeSyntheticPlaudAIEncryptedOgg(pubKey: pub)

    let key = Data((0..<32).map { UInt8(($0 * 9 + 2) & 0xFF) })
    let nonce = Data((0..<12).map { UInt8(($0 + 21) & 0xFF) })
    let aad = Data((0..<12).map { UInt8(($0 + 63) & 0xFF) })
    let testSN = "8820000012345678"
    let bindToken32 = V20JWTInspector.deriveBindToken(subject: "uid_loopback", protocolVersion: 20)
    let sessionId: UInt32 = 1_760_222_333

    let server = V20WiFiWebSocketServer(bindIP: "127.0.0.1", port: 0)
    try server.start()
    defer { server.stop() }
    #expect(server.boundPort > 0)

    let appCipher = try V20WiFiSessionCipher(key: key, nonce: nonce, aad: aad, bleTxSeq: 5, bleRxSeq: 4, wifiUseAES: true, model: .notePinS)
    let devCipher = try V20WiFiSessionCipher(key: key, nonce: nonce, aad: aad, bleTxSeq: 4, bleRxSeq: 5, wifiUseAES: true, model: .notePinS)

    // Simulated NotePin S WebSocket Client connects to 127.0.0.1:<ephemeral_port>
    let port = server.boundPort
    let group = DispatchGroup()
    group.enter()
    nonisolated(unsafe) var simError: Error?

    DispatchQueue.global().async {
        defer { group.leave() }
        do {
            let fd = try connectLoopbackClient(port: port)
            defer { Darwin.close(fd) }

            func sendFromDevice(type: UInt16, json: [String: Any], binary: Data = Data()) throws {
                let j = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
                let pdu = try V20WiFiPDU(type: type, jsonData: j, binaryPayload: binary).encode()
                let sealed = try devCipher.seal(pdu)
                let frame = V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: sealed, masked: true)
                try V20WiFiWebSocketServer.writeAll(fd: fd, data: frame)
            }
            func recvAtDevice() throws -> V20WiFiPDU {
                let f = try V20WiFiWebSocketServer.readFrame(fd: fd, timeoutSeconds: 10)
                let opened = try devCipher.open(f.payload)
                return try V20WiFiPDU.decode(opened.pduData)
            }

            // 1. Device -> App: SayHello (type 2)
            try sendFromDevice(type: V20WiFiCommand.sayHello, json: ["sn": testSN, "version": "V1.2.7", "token": bindToken32, "pVer": 20])
            // 2. App -> Device: HandshakeRequest (type 1)
            let hs = try recvAtDevice()
            guard hs.type == V20WiFiCommand.handshake else { throw V20WiFiSafetyError.malformedFrame("expected handshake") }
            try sendFromDevice(type: V20WiFiCommand.handshake, json: ["status": 0, "session": "loopback"])

            // 3. App -> Device: GetFileList (type 11)
            let fl = try recvAtDevice()
            guard fl.type == V20WiFiCommand.getFileList else { throw V20WiFiSafetyError.malformedFrame("expected getFileList") }
            let listTail = Data(V20WireCodec.u32LE(sessionId) + V20WireCodec.u32LE(UInt32(encryptedRecording.count)) + V20WireCodec.u16LE(1))
            try sendFromDevice(type: V20WiFiCommand.getFileList, json: ["status": 0, "count": 1, "uid": 1, "offset": 0], binary: listTail)

            // 4. App -> Device: FileSyncRequest (type 12) -> Device streams Status (12) + multi-chunk Content (13)
            let syncReq = try recvAtDevice()
            guard syncReq.type == V20WiFiCommand.fileSync else { throw V20WiFiSafetyError.malformedFrame("expected fileSync") }
            try sendFromDevice(type: V20WiFiCommand.fileSync, json: ["session": UInt64(sessionId), "status": 0, "total": UInt64(encryptedRecording.count)])

            var off = 0
            let step = 1500
            while off < encryptedRecording.count {
                let end = min(off + step, encryptedRecording.count)
                let chunk = Data(encryptedRecording[off..<end])
                let lastFlag = (end >= encryptedRecording.count) ? 1 : 0
                try sendFromDevice(
                    type: V20WiFiCommand.fileSyncContent,
                    json: ["session": UInt64(sessionId), "offset": UInt64(off), "length": chunk.count, "last": lastFlag],
                    binary: chunk
                )
                off = end
            }
            _ = try? recvAtDevice() // FileSyncStop (type 15)
        } catch {
            simError = error
        }
    }

    // Server side (App) runs full encrypted protocol
    let peerIP = try server.acceptClient(timeoutSeconds: 10)
    #expect(peerIP == "127.0.0.1")

    let helloFrame = try appCipher.open(try server.receiveBinary(timeoutSeconds: 10))
    #expect(helloFrame.algorithm == .aes256GCM)
    let hello = try V20WiFiPDUCodec.decodeSayHello(try V20WiFiPDU.decode(helloFrame.pduData))
    #expect(hello.sn == testSN && hello.matchesExpectedToken(bindToken32: bindToken32, serialNumber: testSN))

    let hsReq = try V20WiFiPDUCodec.encodeHandshakeRequest(bindToken32: bindToken32, stage: .pullOne)
    try server.sendBinary(try appCipher.seal(hsReq))
    let hsRsp = try V20WiFiPDUCodec.decodeHandshakeResponse(try V20WiFiPDU.decode(try appCipher.open(try server.receiveBinary()).pduData))
    #expect(hsRsp.succeeded)

    let flReq = try V20WiFiPDUCodec.encodeGetFileList(stage: .pullOne)
    try server.sendBinary(try appCipher.seal(flReq))
    let flPage = try V20WiFiPDUCodec.decodeFileListPage(try V20WiFiPDU.decode(try appCipher.open(try server.receiveBinary()).pduData))
    #expect(flPage.entries.count == 1 && flPage.entries[0].sessionId == sessionId)

    let start = Date()
    let syncReq = try V20WiFiPDUCodec.encodeFileSyncRequest(sessionId: sessionId, scene: 1, startOffset: 0, endOffset: UInt64(encryptedRecording.count), stage: .pullOne)
    try server.sendBinary(try appCipher.seal(syncReq))

    let statusRsp = try V20WiFiPDUCodec.decodeFileSyncStatus(try V20WiFiPDU.decode(try appCipher.open(try server.receiveBinary()).pduData))
    #expect(statusRsp.succeeded && statusRsp.totalSize == UInt64(encryptedRecording.count))

    var assembler = V20WiFiFileAssembler(sessionId: sessionId, expectedTotalSize: encryptedRecording.count)
    while !assembler.receivedLastFlag {
        let pdu = try V20WiFiPDU.decode(try appCipher.open(try server.receiveBinary()).pduData)
        let chunk = try V20WiFiPDUCodec.decodeFileSyncContent(pdu)
        try assembler.append(chunk)
    }
    let elapsed = Date().timeIntervalSince(start)
    try server.sendBinary(try appCipher.seal(try V20WiFiPDUCodec.encodeFileSyncStop(sessionId: sessionId, scene: 1, stage: .pullOne)))

    group.wait()
    if let e = simError { throw e }

    let rawPulled = try assembler.finalize()
    #expect(rawPulled == encryptedRecording)

    // Decrypt + atomic .ogg export to temp directory
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("plaud-wifi-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let exported = try V20WiFiAudioExporter.decryptAndWriteAtomically(
        rawRecordingData: rawPulled,
        sessionId: sessionId,
        privateKey: priv,
        outputDirectory: tmpDir,
        elapsedSeconds: elapsed
    )
    #expect(exported.decrypted.wasEncrypted)
    #expect(exported.decrypted.oggCRCValid)
    #expect(exported.metrics.bytesTransferred == encryptedRecording.count)
    #expect(exported.metrics.kilobytesPerSecond > 0)
    #expect(try Data(contentsOf: exported.outputURL) == expectedOgg)
    // Ensure zero leftover .tmp files in output directory
    let dirContents = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
    #expect(dirContents == ["plaud_wifi_\(sessionId).ogg"])
}
