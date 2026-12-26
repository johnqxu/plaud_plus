// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Foundation
import Security
import Testing
import LinkModel

// MARK: - Ephemeral RSA-2048 Test Fixture Helpers (Zero Real Keys)

private func generateEphemeralTestRSAKeyPair() throws -> (priv: SecKey, pub: SecKey) {
    let attrs: [CFString: Any] = [
        kSecAttrKeyType: kSecAttrKeyTypeRSA,
        kSecAttrKeySizeInBits: 2048
    ]
    var err: Unmanaged<CFError>?
    guard let priv = SecKeyCreateRandomKey(attrs as CFDictionary, &err),
          let pub = SecKeyCopyPublicKey(priv) else {
        throw V20BleSafetyError.rsaDecryptFailed("ephemeral test RSA key generation failed")
    }
    return (priv, pub)
}

private func rsaEncryptPKCS1(_ plain: Data, pub: SecKey) throws -> Data {
    var err: Unmanaged<CFError>?
    guard let ct = SecKeyCreateEncryptedData(pub, .rsaEncryptionPKCS1, plain as CFData, &err) as Data? else {
        throw V20BleSafetyError.rsaDecryptFailed("RSA test encrypt failed")
    }
    return ct
}

private func makeSyntheticEncryptedRecording(
    plaintextAudio: Data,
    pubKey: SecKey,
    segmentSize: UInt32,
    counter: UInt32 = 0,
    channels: UInt16 = 1
) throws -> Data {
    let contentKey = Data((0..<32).map { UInt8(($0 * 13 + 7) & 0xFF) })
    let nonce = Data((0..<12).map { UInt8(($0 * 5 + 3) & 0xFF) })
    let keyCipher = try rsaEncryptPKCS1(contentKey, pub: pubKey)
    #expect(keyCipher.count == 256)

    var header = Data(repeating: 0, count: 512)
    header.replaceSubrange(0..<8, with: Data("PLAUD.AI".utf8))
    header.replaceSubrange(0x008..<0x00A, with: V20WireCodec.u16LE(1))       // version 1 = RSA
    header.replaceSubrange(0x00A..<0x00C, with: V20WireCodec.u16LE(512))     // headerSizeValue
    header.replaceSubrange(0x032..<0x034, with: V20WireCodec.u16LE(channels))
    header.replaceSubrange(0x036..<0x03A, with: V20WireCodec.u32LE(4))       // duration 4s
    header.replaceSubrange(0x080..<0x084, with: V20WireCodec.u32LE(counter))
    header.replaceSubrange(0x084..<0x090, with: nonce)
    header.replaceSubrange(0x090..<0x094, with: V20WireCodec.u32LE(segmentSize))
    header.replaceSubrange(0x100..<0x200, with: keyCipher)

    let bodyCipher: Data
    if segmentSize == 0 {
        bodyCipher = try V20E2EEDecryptor.chacha20(plaintextAudio, key: contentKey, nonce: nonce, counter: counter)
    } else {
        let seg = Int(segmentSize)
        var out = Data(capacity: plaintextAudio.count)
        var off = plaintextAudio.startIndex
        while off < plaintextAudio.endIndex {
            let end = min(off + seg, plaintextAudio.endIndex)
            out.append(try V20E2EEDecryptor.chacha20(Data(plaintextAudio[off..<end]), key: contentKey, nonce: nonce, counter: 0))
            off = end
        }
        bodyCipher = out
    }
    return header + bodyCipher
}

// MARK: - Hard Safety Guardrail Tests

@Test func bleGuardrailsHardBlockUnboundDeviceFE11DeleteFileAndDestructiveCommands() throws {
    // Only bindCode=1 (.bound) is permitted
    try V20BleCommandGuard.validateBindState(.bound)
    #expect(throws: V20BleSafetyError.unboundDeviceRefused(.unbound)) {
        try V20BleCommandGuard.validateBindState(.unbound)
    }
    #expect(throws: V20BleSafetyError.unboundDeviceRefused(.unknown)) {
        try V20BleCommandGuard.validateBindState(.unknown)
    }

    // Inbound pre-handshake: 0xFE12 allowed; 0xFE11 (write pubkey) & 0xFE30 (V30) hard-blocked
    try V20BleCommandGuard.validateInboundPreHandshake(cmd: V20BleCommand.preHandshakeSecret)
    #expect(throws: V20BleSafetyError.publicKeyUploadForbidden) {
        try V20BleCommandGuard.validateInboundPreHandshake(cmd: V20BleCommand.preHandshakeNeedPubKey)
    }
    #expect(throws: V20BleSafetyError.protocolVersionUnsupported(30)) {
        try V20BleCommandGuard.validateInboundPreHandshake(cmd: V20BleCommand.eccStartV30)
    }

    // Outbound pre-handshake: ONLY 0xFE10 allowed; 0xFE12 (upload pubkey) & 0xFE20 (force clear) hard-blocked
    try V20BleCommandGuard.validateOutboundPreHandshake(cmd: V20BleCommand.preHandshakeSnSign)
    #expect(throws: V20BleSafetyError.publicKeyUploadForbidden) {
        try V20BleCommandGuard.validateOutboundPreHandshake(cmd: V20BleCommand.preHandshakeSecret)
    }
    #expect(throws: V20BleSafetyError.destructiveCommandForbidden(V20BleCommand.preHandshakeForceClear)) {
        try V20BleCommandGuard.validateOutboundPreHandshake(cmd: V20BleCommand.preHandshakeForceClear)
    }

    // Destructive business commands hard-blocked in BOTH stages
    for forbidden in [V20BleCommand.deleteFileReq, V20BleCommand.deleteFileRsp, V20BleCommand.clearAllFiles, 4, 8, 20, 23, 107] {
        #expect(throws: V20BleSafetyError.destructiveCommandForbidden(forbidden)) {
            try V20BleCommandGuard.validateOutboundCommand(cmd: forbidden, stage: .handshakeList)
        }
        #expect(throws: V20BleSafetyError.destructiveCommandForbidden(forbidden)) {
            try V20BleCommandGuard.validateOutboundCommand(cmd: forbidden, stage: .pullOne)
        }
    }

    // syncFileStart (cmd 28) is blocked in handshake-list, allowed in pull-one
    #expect(throws: V20BleSafetyError.commandNotAllowedInStage(V20BleCommand.syncFileStart, .handshakeList)) {
        try V20BleCommandGuard.validateOutboundCommand(cmd: V20BleCommand.syncFileStart, stage: .handshakeList)
    }
    try V20BleCommandGuard.validateOutboundCommand(cmd: V20BleCommand.syncFileStart, stage: .pullOne)
    try V20BleCommandGuard.validateOutboundCommand(cmd: V20BleCommand.getFileList, stage: .handshakeList)
}

// MARK: - FE10 Chunking, FE12 Session Establishment & ChaCha20-Poly1305 Framing Tests

@Test func preHandshakeFE10ChunkingFE12SessionNegotiationAndReplayProtectionWork() throws {
    // 256 B sn-sign splits into 3 chunks: 100, 100, 56 bytes (+ 4 B header each)
    let sig = Data((0..<256).map { UInt8($0) })
    let chunks = try V20WireCodec.chunkPreHandshake(cmd: V20BleCommand.preHandshakeSnSign, payload: sig)
    #expect(chunks.count == 3)
    #expect(chunks[0].count == 104 && chunks[0][0] == 0x10 && chunks[0][1] == 0xFE && chunks[0][2] == 3 && chunks[0][3] == 0)
    #expect(chunks[1].count == 104 && chunks[1][3] == 1)
    #expect(chunks[2].count == 60 && chunks[2][3] == 2)

    // Simulate device FE12: key[32] || nonce[12] || aad[12] || ChaChaPoly("PLAUD.AI") encrypted with RSA PKCS#1 v1.5
    let (priv, pub) = try generateEphemeralTestRSAKeyPair()
    let (wrongPriv, _) = try generateEphemeralTestRSAKeyPair()
    let sKey = Data((0..<32).map { UInt8(($0 + 1) & 0xFF) })
    let sNonce = Data((0..<12).map { UInt8(($0 + 21) & 0xFF) })
    let sAAD = Data((0..<12).map { UInt8(($0 + 41) & 0xFF) })
    let verifyBox = try ChaChaPoly.seal(
        Data("PLAUD.AI".utf8),
        using: SymmetricKey(data: sKey),
        nonce: try ChaChaPoly.Nonce(data: sNonce),
        authenticating: sAAD
    )
    let secretPlain = sKey + sNonce + sAAD + verifyBox.ciphertext + verifyBox.tag
    #expect(secretPlain.count == 80)
    let secretCipher = try rsaEncryptPKCS1(secretPlain, pub: pub)
    #expect(secretCipher.count == 256)

    // Deliver out-of-order 0xFE12 chunks to verify sorting by index byte
    let fe12Pkts: [Data] = [
        Data(V20WireCodec.u16LE(V20BleCommand.preHandshakeSecret) + [3, 2]) + secretCipher[200..<256],
        Data(V20WireCodec.u16LE(V20BleCommand.preHandshakeSecret) + [3, 0]) + secretCipher[0..<100],
        Data(V20WireCodec.u16LE(V20BleCommand.preHandshakeSecret) + [3, 1]) + secretCipher[100..<200]
    ]
    let reassembled = try V20WireCodec.reassembleFE12(fe12Pkts)
    #expect(reassembled == secretCipher)

    // Wrong RSA key must fail cleanly
    #expect(throws: V20BleSafetyError.self) {
        _ = try V20SessionCipher.establishFromFE12(ciphertext: reassembled, privateKey: wrongPriv)
    }

    // Correct RSA key establishes session; seal starts txSeq at 2 and rejects replays
    let appSession = try V20SessionCipher.establishFromFE12(ciphertext: reassembled, privateKey: priv)
    let devSession = try V20SessionCipher(key: sKey, nonce: sNonce, aad: sAAD)

    let msg1 = Data([0x01, 0x01, 0x00, 0x02, 0x00, 0x00])
    let sealed1 = try appSession.seal(msg1)
    let opened1 = try devSession.open(sealed1)
    #expect(opened1 == msg1)

    // Verify wire txSeq on first packet == 2
    let rawBox = try ChaChaPoly.SealedBox(
        nonce: try ChaChaPoly.Nonce(data: sNonce),
        ciphertext: sealed1.prefix(sealed1.count - 16),
        tag: sealed1.suffix(16)
    )
    let framed1 = try ChaChaPoly.open(rawBox, using: SymmetricKey(data: sKey), authenticating: sAAD)
    #expect(V20WireCodec.readU32LE(framed1, at: 0) == 2)

    // Replay of same packet must be rejected
    #expect(throws: V20BleSafetyError.replayOrAuthFailed) {
        _ = try devSession.open(sealed1)
    }

    // Tampered tag must be rejected
    var tampered = try appSession.seal(Data([0x01, 0x1A, 0x00]))
    tampered[tampered.count - 1] ^= 0xFF
    #expect(throws: V20BleSafetyError.replayOrAuthFailed) {
        _ = try devSession.open(tampered)
    }
}

// MARK: - Business Command Encode / Decode Tests

@Test func encodesAndDecodesHandshakeFileListAndSyncFrames() throws {
    // cmd 1 HandShakeReq (P=0 and P=1)
    let hs1 = try V20WireCodec.encodeHandshake(bindToken: "uid_12345", protocolVersion: 20, second: false)
    #expect(hs1.count == 3 + 3 + 32)
    #expect(Array(hs1.prefix(6)) == [0x01, 0x01, 0x00, 0x02, 0x00, 0x00])
    #expect(String(data: hs1.suffix(32), encoding: .utf8) == "uid_1234500000000000000000000000")

    let hs2 = try V20WireCodec.encodeHandshake(bindToken: "uid_12345", protocolVersion: 20, second: true)
    #expect(hs2[5] == 0x01)

    // cmd 1 HandShakeRsp (matching real Note Pro sample: 010100 00 1400 05 1e 01 01 00 01 56 07 02 01)
    let rspBytes = Data([0x01, 0x01, 0x00, 0x00, 0x14, 0x00, 0x08, 0x00, 0x01, 0x01, 0x00, 0x01, 0x56, 0x07, 0x02, 0x01])
    let rsp = try V20WireCodec.decodeHandshakeResponse(rspBytes)
    #expect(rsp.status == 0)
    #expect(rsp.protocolVersion == 20)
    #expect(rsp.timezoneHours == 8)
    #expect(rsp.channels == 1)
    #expect(rsp.supportsWiFi)
    #expect(rsp.isOggAudio)
    #expect(rsp.firmwareLabel == "V1.2.7")

    // cmd 26 GetFileListReq + GetFileListRsp (10-byte entries)
    let flReq = try V20WireCodec.encodeGetFileList(now: 1_760_000_000, startSessionId: 0, onlyOne: false)
    #expect(flReq.count == 12 && flReq[0] == 0x01 && flReq[1] == 26 && flReq[2] == 0)

    var flRsp = Data([0x01, 26, 0x00])
    flRsp.append(contentsOf: V20WireCodec.u32LE(1_760_000_000))
    flRsp.append(contentsOf: V20WireCodec.u16LE(1))
    flRsp.append(contentsOf: V20WireCodec.u16LE(0))
    flRsp.append(contentsOf: V20WireCodec.u32LE(1_760_000_123)) // sessionId
    flRsp.append(contentsOf: V20WireCodec.u32LE(34_816))        // size
    flRsp.append(contentsOf: [2, 1])                            // scene=2, attribute=1
    let page = try V20WireCodec.decodeFileListPage(flRsp, protocolVersion: 20)
    #expect(page.totalCount == 1 && page.firstIndex == 0 && page.entries.count == 1)
    #expect(page.entries[0] == V20BleFileEntry(sessionId: 1_760_000_123, size: 34_816, scene: 2, attribute: 1))

    // cmd 28 head, type 2 data + end marker, cmd 29 tail
    let head = try V20WireCodec.decodeSyncFileHead(Data([0x01, 28, 0] + V20WireCodec.u32LE(99) + [0]))
    #expect(head.sessionId == 99 && head.status == 0)

    let dataPkt = Data([0x02] + V20WireCodec.u32LE(99) + V20WireCodec.u32LE(128) + [3, 0xAA, 0xBB, 0xCC])
    let chunk = try V20WireCodec.decodeSyncFileData(dataPkt, protocolVersion: 20)
    #expect(chunk == .data(sessionId: 99, offset: 128, payload: Data([0xAA, 0xBB, 0xCC])))

    let endPkt = Data([0x02] + V20WireCodec.u32LE(99) + V20WireCodec.u32LE(0xFFFF_FFFF) + [1])
    #expect(try V20WireCodec.decodeSyncFileData(endPkt, protocolVersion: 20) == .endMarker(sessionId: 99, code: 1))

    let tail = try V20WireCodec.decodeSyncFileTail(Data([0x01, 29, 0] + V20WireCodec.u32LE(99) + V20WireCodec.u16LE(0xFFFF)))
    #expect(tail.sessionId == 99 && tail.crc == 0xFFFF)
}

// MARK: - PlaudEncryptHeader (512 B) + E2EE Decryption + Ogg Opus Packaging Tests

@Test func decryptsPlaudAIE2EEOggStreamAndBareOpusSegmentsIntoValidOgg() throws {
    let (priv, pub) = try generateEphemeralTestRSAKeyPair()

    // Synthesize 60 bare 16 kHz mono 20 ms Opus frames (80 bytes each, TOC=0xB8)
    var bareOpus = Data(capacity: 60 * 80)
    for idx in 0..<60 {
        var frame = Data(repeating: UInt8((idx + 1) & 0x7F), count: 80)
        frame[0] = 0xB8
        bareOpus.append(frame)
    }

    // Case A: segment == 0 wrapping an already-Ogg Opus stream (Note Pro / V20 Ogg layout)
    let originalOgg = V20OggOpusPackager.wrap(rawOpus: bareOpus, frameBytes: 80, channels: 1)
    #expect(V20OggOpusPackager.verifyCompleteOgg(originalOgg))
    let encOggFile = try makeSyntheticEncryptedRecording(plaintextAudio: originalOgg, pubKey: pub, segmentSize: 0, counter: 0)
    let decOgg = try V20E2EEDecryptor.decryptRecording(encOggFile, privateKey: priv)
    #expect(decOgg.wasEncrypted)
    #expect(decOgg.wasAlreadyOgg)
    #expect(decOgg.oggCRCValid)
    #expect(decOgg.oggData == originalOgg)

    // Case B: segment == 80 encrypting bare Opus frames (per-segment counter=0 -> auto-wrapped into valid Ogg Opus)
    let encSegFile = try makeSyntheticEncryptedRecording(plaintextAudio: bareOpus, pubKey: pub, segmentSize: 80, counter: 0)
    let decSeg = try V20E2EEDecryptor.decryptRecording(encSegFile, privateKey: priv)
    #expect(decSeg.wasEncrypted)
    #expect(!decSeg.wasAlreadyOgg)
    #expect(decSeg.oggCRCValid)
    #expect(decSeg.bareOpusFrameCount == 60)
    #expect(decSeg.oggData.prefix(4) == Data("OggS".utf8))
    #expect(V20OggOpusPackager.verifyCompleteOgg(decSeg.oggData))

    // Wrong private key must fail cleanly
    let (wrongPriv, _) = try generateEphemeralTestRSAKeyPair()
    #expect(throws: V20BleSafetyError.self) {
        _ = try V20E2EEDecryptor.decryptRecording(encOggFile, privateKey: wrongPriv)
    }
}
