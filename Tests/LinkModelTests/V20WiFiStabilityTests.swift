// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Darwin
import Foundation
import Security
import Testing
import LinkModel

// MARK: - Ephemeral In-Memory Test Fixtures (Zero Real BLE / Wi-Fi / Keychain)

private func makeEphemeralRSAKeys() throws -> (priv: SecKey, pub: SecKey) {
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

private func makeSyntheticEncryptedRecording(pubKey: SecKey, seed: UInt8, frameCount: Int = 90) throws -> (encrypted: Data, expectedOgg: Data) {
    var bare = Data()
    for i in 0..<frameCount {
        var frame = Data(repeating: UInt8((Int(seed) + i * 5) & 0xFF), count: 80)
        frame[0] = 0xB8 // 16 kHz mono 20 ms Opus TOC
        bare.append(frame)
    }
    let expectedOgg = V20OggOpusPackager.wrap(rawOpus: bare, frameBytes: 80, channels: 1)
    #expect(V20OggOpusPackager.verifyCompleteOgg(expectedOgg))

    let contentKey = Data((0..<32).map { UInt8((Int(seed) + $0 * 7) & 0xFF) })
    let nonce = Data((0..<12).map { UInt8((Int(seed) + $0 * 3 + 1) & 0xFF) })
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

private func makeIsolatedSyncStore() throws -> (store: RecordingSyncStore, dir: URL, suiteName: String) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("plaud-wifi-stability-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let suite = "test.plaudplus.wifistab.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let store = RecordingSyncStore(exportDirectory: dir, defaults: defaults)
    return (store, dir, suite)
}

private final class MockBleBridge: V20WiFiBleBridge, @unchecked Sendable {
    let context: V20WiFiBleSessionContext
    var bleConnected: Bool

    init(context: V20WiFiBleSessionContext, bleConnected: Bool = true) {
        self.context = context
        self.bleConnected = bleConnected
    }

    func prepareAuthenticatedContext() async throws -> V20WiFiBleSessionContext { context }
    func sendOpenWiFi(isOTA: Bool, hotspotPassword: String?) async throws -> V20BleOpenWiFiResponse {
        V20BleOpenWiFiResponse(rawStatus: 0, dynamicPassword: "DynP5678")
    }
    func sendCloseWiFi() async -> Bool { bleConnected }
    func isBleConnected() async -> Bool { bleConnected }
}

private final class LoopbackNetworkMonitor: V20WiFiNetworkMonitor, @unchecked Sendable {
    let loopbackBindIP: String? = "127.0.0.1"
    let loopbackBindPort: UInt16? = 0
    private let onListen: @Sendable (String, UInt16) -> Void
    init(onListen: @escaping @Sendable (String, UInt16) -> Void) { self.onListen = onListen }
    func snapshotInterfaces() -> [V20NetworkInterface] { [] }
    func defaultInterfaceName() -> String { "en1" }
    func notifyListening(ip: String, port: UInt16) { onListen(ip, port) }
}

private func openLoopbackWSClient(port: UInt16) throws -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard fd >= 0 else { throw V20WiFiSafetyError.socketFailure("loopback socket failed") }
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
        guard n == 1 else {
            Darwin.close(fd)
            throw V20WiFiSafetyError.webSocketProtocolError("EOF during WS upgrade")
        }
        rsp.append(b)
    }
    guard let text = String(data: rsp, encoding: .utf8), text.contains("101 Switching Protocols") else {
        Darwin.close(fd)
        throw V20WiFiSafetyError.webSocketProtocolError("missing 101")
    }
    return fd
}

private final class LockedRecorder<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.withLock { items.append(item) } }
    func snapshot() -> [T] { lock.withLock { items } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

private func waitGroup(_ group: DispatchGroup) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        group.notify(queue: .global()) { cont.resume() }
    }
}

private func makeBleSessionContext(privKey: SecKey, wifiUseAES: Bool) throws -> (context: V20WiFiBleSessionContext, devCipher: V20WiFiSessionCipher) {
    let key = Data((0..<32).map { UInt8(($0 * 13 + 7) & 0xFF) })
    let nonce = Data((0..<12).map { UInt8(($0 + 19) & 0xFF) })
    let aad = Data((0..<12).map { UInt8(($0 + 41) & 0xFF) })
    let bleCipher = try V20SessionCipher(key: key, nonce: nonce, aad: aad)
    _ = try bleCipher.seal(Data([0x01, 0x0A, 0x00, 0x00]))
    let devCipher = try V20WiFiSessionCipher(
        key: key, nonce: nonce, aad: aad,
        bleTxSeq: 0, bleRxSeq: Int64(bleCipher.currentTxSeq),
        wifiUseAES: wifiUseAES, model: .notePinS, allowInitialRxSeqResync: false
    )
    let ctx = V20WiFiBleSessionContext(
        serialNumber: "8820000012345678",
        model: .notePinS,
        protocolVersion: 20,
        channels: 1,
        bindToken32: V20JWTInspector.deriveBindToken(subject: "uid_stability_test", protocolVersion: 20),
        privateKey: privKey,
        wifiUseAES: wifiUseAES,
        makeWiFiCipher: {
            try bleCipher.makeWiFiCipher(wifiUseAES: wifiUseAES, model: .notePinS, allowInitialRxSeqResync: false)
        }
    )
    return (ctx, devCipher)
}

/// Scripted NotePin S simulator speaking AEAD PDUs over the loopback WebSocket.
private final class ScriptedDevice {
    let fd: Int32
    let cipher: V20WiFiSessionCipher
    let serial: String
    let bindToken: String

    init(fd: Int32, cipher: V20WiFiSessionCipher, serial: String, bindToken: String) {
        self.fd = fd
        self.cipher = cipher
        self.serial = serial
        self.bindToken = bindToken
    }

    func send(_ type: UInt16, _ json: [String: Any], _ bin: Data = Data()) throws {
        let j = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        let pdu = try V20WiFiPDU(type: type, jsonData: j, binaryPayload: bin).encode()
        let sealed = try cipher.seal(pdu)
        try V20WiFiWebSocketServer.writeAll(
            fd: fd,
            data: V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: sealed, masked: true)
        )
    }

    func recv(timeout: TimeInterval = 15) throws -> V20WiFiPDU {
        let frame = try V20WiFiWebSocketServer.readFrame(fd: fd, timeoutSeconds: timeout)
        let opened = try cipher.open(frame.payload)
        return try V20WiFiPDU.decode(opened.pduData)
    }

    func sessionId(of pdu: V20WiFiPDU) -> UInt32 {
        UInt32((try? pdu.jsonDictionary()["session"] as? NSNumber)?.uint64Value ?? 0)
    }

    func startOffset(of pdu: V20WiFiPDU) -> UInt64 {
        (try? pdu.jsonDictionary()["start"] as? NSNumber)?.uint64Value ?? 0
    }

    /// Serve `data` for `sid` in `step`-byte chunks starting at `fromOffset`, flagging the last one.
    func serveContent(sid: UInt32, data: Data, fromOffset: Int = 0, step: Int = 1500, trickleDelay: TimeInterval = 0) throws {
        var off = fromOffset
        while off < data.count {
            let end = min(off + step, data.count)
            let chunk = Data(data[off..<end])
            let isLast = end >= data.count ? 1 : 0
            try send(
                V20WiFiCommand.fileSyncContent,
                ["session": UInt64(sid), "offset": UInt64(off), "length": chunk.count, "last": isLast],
                chunk
            )
            off = end
            if trickleDelay > 0, off < data.count {
                Thread.sleep(forTimeInterval: trickleDelay)
            }
        }
    }
}

// MARK: - 1. Three-File Run: Stale Status Echo + Busy Refusal Retry + Mid-File Stall Resume (multi-MB file)

@Test func multiFileTransferSurvivesStaleStatusBusyRefusalAndMidFileStall() async throws {
    let (priv, pub) = try makeEphemeralRSAKeys()
    let (store, dir, suite) = try makeIsolatedSyncStore()
    defer {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    let sidA: UInt32 = 1_761_000_300 // newest -> pulled first
    let sidB: UInt32 = 1_761_000_200 // busy refusal on 1st attempt -> retry
    let sidC: UInt32 = 1_761_000_100 // ~1 MB -> mid-file stall -> resume from offset
    let recA = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 5, frameCount: 30)
    let recB = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 6, frameCount: 50)
    let recC = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 7, frameCount: 13_000) // ~1.04 MB

    let (ctx, devCipher) = try makeBleSessionContext(privKey: priv, wifiUseAES: true)
    let bridge = MockBleBridge(context: ctx)
    let devDone = DispatchGroup()
    let simErrBox = LockedRecorder<String>()
    let requestLog = LockedRecorder<(sid: UInt32, start: UInt64)>()
    let bCounter = Counter()
    let cCounter = Counter()
    let cStallPrefix: Int

    // Chunk plan for C's first attempt: two 1000-byte chunks, then silence to force an idle-timeout retry.
    let cChunk0 = 1000
    let cChunk1 = 1000
    cStallPrefix = cChunk0 + cChunk1

    let filesBySession: [UInt32: (data: Data, scene: UInt16)] = [
        sidA: (recA.encrypted, 1),
        sidB: (recB.encrypted, 2),
        sidC: (recC.encrypted, 1)
    ]

    let monitor = LoopbackNetworkMonitor { _, port in
        devDone.enter()
        DispatchQueue.global().async {
            defer { devDone.leave() }
            do {
                let fd = try openLoopbackWSClient(port: port)
                defer { Darwin.close(fd) }
                let dev = ScriptedDevice(fd: fd, cipher: devCipher, serial: ctx.serialNumber, bindToken: ctx.bindToken32)

                try dev.send(V20WiFiCommand.sayHello, ["sn": ctx.serialNumber, "version": "V1.2.7", "token": ctx.bindToken32, "pVer": 20])
                _ = try dev.recv() // handshake
                try dev.send(V20WiFiCommand.handshake, ["status": 0, "session": "ok"])
                _ = try dev.recv() // getFileList
                let tail = Data(
                    filesBySession
                        .sorted { $0.key > $1.key }
                        .flatMap { (sid, item) in
                            V20WireCodec.u32LE(sid) + V20WireCodec.u32LE(UInt32(item.data.count)) + V20WireCodec.u16LE(item.scene)
                        }
                )
                try dev.send(V20WiFiCommand.getFileList, ["status": 0, "count": 3, "uid": 1, "offset": 0], tail)

                while true {
                    let req = try dev.recv(timeout: 30)
                    switch req.type {
                    case V20WiFiCommand.wifiClose:
                        return
                    case V20WiFiCommand.fileSyncStop, V20WiFiCommand.extendExitTime:
                        continue
                    case V20WiFiCommand.fileSync:
                        let sid = dev.sessionId(of: req)
                        let start = dev.startOffset(of: req)
                        requestLog.append((sid: sid, start: start))
                        guard let item = filesBySession[sid] else { continue }

                        if sid == sidB {
                            if bCounter.next() == 1 {
                                // 1) Stale status echo from the PREVIOUS file (must be ignored),
                                // 2) then a busy refusal (status=3) to force a client retry.
                                try dev.send(V20WiFiCommand.fileSync, ["session": UInt64(sidA), "status": 0, "total": UInt64(recA.encrypted.count)])
                                try dev.send(V20WiFiCommand.fileSync, ["session": UInt64(sidB), "status": 3, "total": 0])
                                continue
                            }
                            try dev.send(V20WiFiCommand.fileSync, ["session": UInt64(sidB), "status": 0, "total": UInt64(item.data.count)])
                            try dev.serveContent(sid: sidB, data: item.data)
                            continue
                        }
                        if sid == sidC {
                            let attemptNo = cCounter.next()
                            try dev.send(V20WiFiCommand.fileSync, ["session": UInt64(sidC), "status": 0, "total": UInt64(item.data.count)])
                            if attemptNo == 1 && start == 0 {
                                // Serve a partial prefix then go silent: the engine's idle timeout fires,
                                // and the retry must resume from the contiguous prefix (cStallPrefix).
                                let head0 = Data(item.data[0..<cChunk0])
                                try dev.send(V20WiFiCommand.fileSyncContent, ["session": UInt64(sidC), "offset": 0, "length": head0.count, "last": 0], head0)
                                let head1 = Data(item.data[cChunk0..<cStallPrefix])
                                try dev.send(V20WiFiCommand.fileSyncContent, ["session": UInt64(sidC), "offset": UInt64(cChunk0), "length": head1.count, "last": 0], head1)
                                continue
                            }
                            // Resume attempt: serve the remainder from the requested offset.
                            try dev.serveContent(sid: sidC, data: item.data, fromOffset: Int(start))
                            continue
                        }
                        // sidA: plain serve.
                        try dev.send(V20WiFiCommand.fileSync, ["session": UInt64(sid), "status": 0, "total": UInt64(item.data.count)])
                        try dev.serveContent(sid: sid, data: item.data)
                    default:
                        continue
                    }
                }
            } catch {
                simErrBox.append(String(describing: error))
            }
        }
    }

    let engine = V20WiFiSyncEngine()
    let config = V20WiFiSyncConfiguration(
        interfaceName: "en1",
        port: 8081,
        wifiJoinTimeoutSeconds: 10,
        ioTimeoutSeconds: 1.0, // tight idle timeout so the stall triggers quickly
        keepaliveIntervalSeconds: 25,
        autoFallbackToBLE: true,
        maxAttemptsPerFile: 3,
        retryBackoffSeconds: 0.2,
        interFileDelaySeconds: 0.1
    )
    let knownFiles = [
        V20BleFileEntry(sessionId: sidA, size: UInt32(recA.encrypted.count), scene: 1, attribute: 0),
        V20BleFileEntry(sessionId: sidB, size: UInt32(recB.encrypted.count), scene: 2, attribute: 0),
        V20BleFileEntry(sessionId: sidC, size: UInt32(recC.encrypted.count), scene: 1, attribute: 0)
    ]

    let finalPhase = await engine.run(
        target: .allUnsynced,
        knownDeviceFiles: knownFiles,
        bleBridge: bridge,
        recordingStore: store,
        networkMonitor: monitor,
        config: config,
        onPhaseChange: { _ in }
    )
    await waitGroup(devDone)

    #expect(simErrBox.snapshot().isEmpty)
    guard case .completed(let summary) = finalPhase else {
        Issue.record("Expected .completed, got \(finalPhase)")
        return
    }
    #expect(summary.syncedCount == 3)
    #expect(summary.failedCount == 0)
    #expect(summary.totalBytesTransferred == recA.encrypted.count + recB.encrypted.count + recC.encrypted.count)

    // All three .ogg files are valid and byte-identical to expectations.
    #expect(store.isSynced(sessionId: sidA))
    #expect(store.isSynced(sessionId: sidB))
    #expect(store.isSynced(sessionId: sidC))
    #expect(try Data(contentsOf: store.syncedFileURL(for: sidA)!) == recA.expectedOgg)
    #expect(try Data(contentsOf: store.syncedFileURL(for: sidB)!) == recB.expectedOgg)
    #expect(try Data(contentsOf: store.syncedFileURL(for: sidC)!) == recC.expectedOgg)

    // B was requested twice (busy refusal -> retry); C's second request resumed from the stall prefix.
    let requests = requestLog.snapshot()
    #expect(requests.filter { $0.sid == sidB }.count == 2)
    let cRequests = requests.filter { $0.sid == sidC }
    #expect(cRequests.count == 2)
    #expect(cRequests[0].start == 0)
    #expect(cRequests[1].start == UInt64(cStallPrefix))

    // Diagnostics captured the stale-status suppression and the resume retries.
    let diag = engine.diagnostics.snapshot().map(\.message).joined(separator: "\n")
    #expect(diag.contains("残留 FileSyncStatus"))
    #expect(diag.contains("续传重试"))
    #expect(diag.contains("第 3/3 条"))
    #expect(!diag.contains(String(sidC)))
    #expect(!diag.contains(".ogg"))
    #expect(!diag.contains("127.0.0.1"))
}

// MARK: - 2. Slow-Trickle Large File: Idle Timeout (Per-PDU), NOT a Fixed Total-Transfer Cap

@Test func slowTrickleLargeFileDoesNotTripTotalDurationTimeout() async throws {
    let (priv, pub) = try makeEphemeralRSAKeys()
    let (store, dir, suite) = try makeIsolatedSyncStore()
    defer {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    let sid: UInt32 = 1_761_100_100
    let rec = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 9, frameCount: 300) // ~24 KB
    let (ctx, devCipher) = try makeBleSessionContext(privKey: priv, wifiUseAES: false)
    let bridge = MockBleBridge(context: ctx)
    let devDone = DispatchGroup()
    let simErrBox = LockedRecorder<String>()

    let monitor = LoopbackNetworkMonitor { _, port in
        devDone.enter()
        DispatchQueue.global().async {
            defer { devDone.leave() }
            do {
                let fd = try openLoopbackWSClient(port: port)
                defer { Darwin.close(fd) }
                let dev = ScriptedDevice(fd: fd, cipher: devCipher, serial: ctx.serialNumber, bindToken: ctx.bindToken32)
                try dev.send(V20WiFiCommand.sayHello, ["sn": ctx.serialNumber, "version": "V1.2.7", "token": ctx.bindToken32, "pVer": 20])
                _ = try dev.recv()
                try dev.send(V20WiFiCommand.handshake, ["status": 0, "session": "ok"])
                _ = try dev.recv()
                let tail = Data(V20WireCodec.u32LE(sid) + V20WireCodec.u32LE(UInt32(rec.encrypted.count)) + V20WireCodec.u16LE(1))
                try dev.send(V20WiFiCommand.getFileList, ["status": 0, "count": 1, "uid": 1, "offset": 0], tail)
                while true {
                    let req = try dev.recv(timeout: 30)
                    switch req.type {
                    case V20WiFiCommand.wifiClose:
                        return
                    case V20WiFiCommand.fileSync:
                        let s = dev.sessionId(of: req)
                        try dev.send(V20WiFiCommand.fileSync, ["session": UInt64(s), "status": 0, "total": UInt64(rec.encrypted.count)])
                        // Trickle: 800-byte chunks with 0.3s gaps -> total > 9s with ioTimeout = 1s.
                        try dev.serveContent(sid: s, data: rec.encrypted, step: 800, trickleDelay: 0.3)
                    default:
                        continue
                    }
                }
            } catch {
                simErrBox.append(String(describing: error))
            }
        }
    }

    let engine = V20WiFiSyncEngine()
    let startedAt = Date()
    let finalPhase = await engine.run(
        target: .allUnsynced,
        knownDeviceFiles: [V20BleFileEntry(sessionId: sid, size: UInt32(rec.encrypted.count), scene: 1, attribute: 0)],
        bleBridge: bridge,
        recordingStore: store,
        networkMonitor: monitor,
        config: V20WiFiSyncConfiguration(
            interfaceName: "en1",
            wifiJoinTimeoutSeconds: 10,
            ioTimeoutSeconds: 1.0,
            keepaliveIntervalSeconds: 25,
            autoFallbackToBLE: true
        ),
        onPhaseChange: { _ in }
    )
    await waitGroup(devDone)
    let elapsed = Date().timeIntervalSince(startedAt)

    #expect(simErrBox.snapshot().isEmpty)
    // Total wall time far exceeds the 1s ioTimeout: proves it is an idle timeout, not a total cap.
    #expect(elapsed > 5.0)
    guard case .completed(let summary) = finalPhase else {
        Issue.record("Expected .completed for slow trickle, got \(finalPhase)")
        return
    }
    #expect(summary.syncedCount == 1)
    #expect(summary.failedCount == 0)
    #expect(try Data(contentsOf: store.syncedFileURL(for: sid)!) == rec.expectedOgg)
}

// MARK: - 3. Engine Is Reusable After a Connection-Level Failure (Clean State Reset)

@Test func engineReusableAfterConnectionFailureRunCompletesOnSecondAttempt() async throws {
    let (priv, pub) = try makeEphemeralRSAKeys()
    let (store, dir, suite) = try makeIsolatedSyncStore()
    defer {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    let sid: UInt32 = 1_761_200_100
    let rec = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 12, frameCount: 40)
    let (ctx, devCipher) = try makeBleSessionContext(privKey: priv, wifiUseAES: true)
    let bridge = MockBleBridge(context: ctx)
    let engine = V20WiFiSyncEngine()

    // Run 1: device says hello then drops the connection abruptly -> non-retryable EOF.
    let dropDone = DispatchGroup()
    let dropMonitor = LoopbackNetworkMonitor { _, port in
        dropDone.enter()
        DispatchQueue.global().async {
            defer { dropDone.leave() }
            guard let fd = try? openLoopbackWSClient(port: port) else { return }
            // SayHello then immediately close without answering the handshake.
            do {
                let j = try JSONSerialization.data(withJSONObject: ["sn": ctx.serialNumber, "version": "V1.2.7", "token": ctx.bindToken32, "pVer": 20], options: [.sortedKeys])
                let pdu = try V20WiFiPDU(type: V20WiFiCommand.sayHello, jsonData: j).encode()
                let sealed = try devCipher.seal(pdu)
                try V20WiFiWebSocketServer.writeAll(fd: fd, data: V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: sealed, masked: true))
            } catch {}
            Darwin.close(fd)
        }
    }

    let phase1 = await engine.run(
        target: .allUnsynced,
        knownDeviceFiles: [V20BleFileEntry(sessionId: sid, size: UInt32(rec.encrypted.count), scene: 1, attribute: 0)],
        bleBridge: bridge,
        recordingStore: store,
        networkMonitor: dropMonitor,
        config: V20WiFiSyncConfiguration(interfaceName: "en1", wifiJoinTimeoutSeconds: 10, ioTimeoutSeconds: 2, autoFallbackToBLE: false),
        onPhaseChange: { _ in }
    )
    await waitGroup(dropDone)
    guard case .failed = phase1 else {
        Issue.record("Expected .failed on abrupt drop, got \(phase1)")
        return
    }

    // Run 2: SAME engine instance, healthy device -> must complete cleanly.
    let devDone = DispatchGroup()
    let simErrBox = LockedRecorder<String>()
    let okMonitor = LoopbackNetworkMonitor { _, port in
        devDone.enter()
        DispatchQueue.global().async {
            defer { devDone.leave() }
            do {
                let fd = try openLoopbackWSClient(port: port)
                defer { Darwin.close(fd) }
                let dev = ScriptedDevice(fd: fd, cipher: devCipher, serial: ctx.serialNumber, bindToken: ctx.bindToken32)
                try dev.send(V20WiFiCommand.sayHello, ["sn": ctx.serialNumber, "version": "V1.2.7", "token": ctx.bindToken32, "pVer": 20])
                _ = try dev.recv()
                try dev.send(V20WiFiCommand.handshake, ["status": 0, "session": "ok"])
                _ = try dev.recv()
                let tail = Data(V20WireCodec.u32LE(sid) + V20WireCodec.u32LE(UInt32(rec.encrypted.count)) + V20WireCodec.u16LE(1))
                try dev.send(V20WiFiCommand.getFileList, ["status": 0, "count": 1, "uid": 1, "offset": 0], tail)
                while true {
                    let req = try dev.recv(timeout: 30)
                    switch req.type {
                    case V20WiFiCommand.wifiClose:
                        return
                    case V20WiFiCommand.fileSync:
                        let s = dev.sessionId(of: req)
                        try dev.send(V20WiFiCommand.fileSync, ["session": UInt64(s), "status": 0, "total": UInt64(rec.encrypted.count)])
                        try dev.serveContent(sid: s, data: rec.encrypted)
                    default:
                        continue
                    }
                }
            } catch {
                simErrBox.append(String(describing: error))
            }
        }
    }

    let phase2 = await engine.run(
        target: .allUnsynced,
        knownDeviceFiles: [V20BleFileEntry(sessionId: sid, size: UInt32(rec.encrypted.count), scene: 1, attribute: 0)],
        bleBridge: bridge,
        recordingStore: store,
        networkMonitor: okMonitor,
        config: V20WiFiSyncConfiguration(interfaceName: "en1", wifiJoinTimeoutSeconds: 10, ioTimeoutSeconds: 5, autoFallbackToBLE: true),
        onPhaseChange: { _ in }
    )
    await waitGroup(devDone)

    #expect(simErrBox.snapshot().isEmpty)
    guard case .completed(let summary) = phase2 else {
        Issue.record("Expected .completed on second run, got \(phase2)")
        return
    }
    #expect(summary.syncedCount == 1)
    #expect(try Data(contentsOf: store.syncedFileURL(for: sid)!) == rec.expectedOgg)
}

// MARK: - 4. Auto-Sync Policy: Wi-Fi First by Default, BLE Only on Explicit Opt-Out

@Test func autoSyncPolicyDefaultsToWiFiFastTransferAndRespectsOptOut() throws {
    // Default: Wi-Fi first, never auto-BLE-pull.
    #expect(V20AutoSyncPolicy.resolve(preferWiFiFastTransfer: true, unsyncedCount: 3) == .wifiFastTransfer)
    // Explicit opt-out -> legacy BLE incremental.
    #expect(V20AutoSyncPolicy.resolve(preferWiFiFastTransfer: false, unsyncedCount: 3) == .bleIncremental)
    // Nothing to sync -> no transport.
    #expect(V20AutoSyncPolicy.resolve(preferWiFiFastTransfer: true, unsyncedCount: 0) == nil)
    // Device without Wi-Fi capability -> BLE even when Wi-Fi is preferred.
    #expect(V20AutoSyncPolicy.resolve(preferWiFiFastTransfer: true, unsyncedCount: 3, wifiCapable: false) == .bleIncremental)

    // Preference persists through RecordingSyncStore (default ON).
    let suite = "test.plaudplus.policy.\(UUID().uuidString)"
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let defaults = UserDefaults(suiteName: suite)!
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("plaud-policy-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = RecordingSyncStore(exportDirectory: dir, defaults: defaults)
    #expect(store.preferWiFiOnAutoSync == true)
    store.preferWiFiOnAutoSync = false
    #expect(store.preferWiFiOnAutoSync == false)
}

// Replay the decoded control event between two chunks of the second file.
// An optional extension reply must never count as file completion or reset the stream.
private enum ExtensionReply: CaseIterable, Sendable {
    case missingStatus, codeAlias, zero, refused, unrelated, unsolicited, afterAck

    var shouldFinish: Bool {
        switch self {
        case .missingStatus, .codeAlias, .zero: true
        default: false
        }
    }
}

@Test(arguments: ExtensionReply.allCases)
private func midBatchExtensionReply(_ reply: ExtensionReply) async throws {
    let (priv, pub) = try makeEphemeralRSAKeys()
    let (store, dir, suite) = try makeIsolatedSyncStore()
    defer {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }
    let sample = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 13, frameCount: 24)
    let files = [UInt32(300), 200, 100].map {
        V20BleFileEntry(sessionId: $0, size: UInt32(sample.encrypted.count), scene: 1, attribute: 0)
    }
    let (ctx, cipher) = try makeBleSessionContext(privKey: priv, wifiUseAES: false)
    let done = DispatchGroup()
    let requests = LockedRecorder<UInt32>()
    let events = LockedRecorder<String>()
    let monitor = LoopbackNetworkMonitor { _, port in
        done.enter()
        DispatchQueue.global().async {
            defer { done.leave() }
            do {
                let fd = try openLoopbackWSClient(port: port)
                defer { Darwin.close(fd) }
                let dev = ScriptedDevice(fd: fd, cipher: cipher, serial: ctx.serialNumber, bindToken: ctx.bindToken32)
                try dev.send(V20WiFiCommand.sayHello, ["sn": ctx.serialNumber, "version": "V1", "token": ctx.bindToken32, "pVer": 20])
                _ = try dev.recv()
                try dev.send(V20WiFiCommand.handshake, ["status": 0, "session": "ok"])
                _ = try dev.recv()
                let tail = Data(files.flatMap {
                    V20WireCodec.u32LE($0.sessionId) + V20WireCodec.u32LE($0.size) + V20WireCodec.u16LE(1)
                })
                try dev.send(V20WiFiCommand.getFileList, ["status": 0, "count": files.count, "offset": 0], tail)

                while true {
                    let req = try dev.recv(timeout: 3)
                    switch req.type {
                    case V20WiFiCommand.wifiClose:
                        events.append("close")
                        return
                    case V20WiFiCommand.extendExitTime:
                        try dev.send(V20WiFiCommand.extendExitTime, ["status": 0])
                    case V20WiFiCommand.fileSync:
                        let sid = dev.sessionId(of: req)
                        requests.append(sid)
                        try dev.send(V20WiFiCommand.fileSync, ["session": sid, "status": 0, "total": sample.encrypted.count])
                        guard sid == 200 else {
                            try dev.serveContent(sid: sid, data: sample.encrypted)
                            continue
                        }
                        let prefix = sample.encrypted.prefix(512)
                        try dev.send(V20WiFiCommand.fileSyncContent, ["session": sid, "offset": 0, "length": prefix.count, "last": 0], prefix)
                        if reply != .unsolicited {
                            let extensionRequest = try dev.recv(timeout: 2)
                            #expect(extensionRequest.type == V20WiFiCommand.extendExitTime)
                        }
                        if reply == .afterAck { try dev.send(V20WiFiCommand.extendExitTime, ["status": 0]) }
                        var notice = ["cmd": 16]
                        switch reply {
                        case .codeAlias: notice = ["code": 16]
                        case .zero: notice["status"] = 0
                        case .refused: notice["status"] = 3
                        case .unrelated: notice["cmd"] = 12
                        default: break
                        }
                        try dev.send(V20WiFiCommand.universalErr, notice)
                        events.append("notice")
                        if reply.shouldFinish {
                            try dev.send(V20WiFiCommand.heartbeat, ["battery": 90])
                            try dev.serveContent(sid: sid, data: sample.encrypted, fromOffset: prefix.count)
                        }
                    case V20WiFiCommand.heartbeat:
                        events.append("pong")
                    default: continue
                    }
                }
            } catch { events.append("simulator error") }
        }
    }
    let engine = V20WiFiSyncEngine()
    let result = await engine.run(
        target: .allUnsynced, knownDeviceFiles: files, bleBridge: MockBleBridge(context: ctx),
        recordingStore: store, networkMonitor: monitor,
        config: V20WiFiSyncConfiguration(
            ioTimeoutSeconds: 3, keepaliveIntervalSeconds: reply == .unsolicited ? 25 : 0.1,
            autoFallbackToBLE: true, interFileDelaySeconds: 0.15
        ),
        onPhaseChange: { _ in }
    )
    await waitGroup(done)
    #expect(store.isSynced(sessionId: 300))
    let log = engine.diagnostics.snapshot().map(\.message)
    #expect(log.contains { $0.contains("已发送热点续期请求") } == (reply != .unsolicited))
    #expect(log.contains { $0.contains("继续等待文件数据") } == (reply == .missingStatus || reply == .codeAlias))
    if reply.shouldFinish {
        guard case .completed(let summary) = result else {
            Issue.record("Expected Wi-Fi completion, got \(result)")
            return
        }
        #expect(summary.syncedCount == 3)
        #expect(summary.failedCount == 0)
        #expect(requests.snapshot() == [300, 200, 100])
        #expect(events.snapshot() == ["notice", "pong", "close"])
        let saved = try #require(store.syncedFileURL(for: 200))
        #expect(try Data(contentsOf: saved) == sample.expectedOgg)
    } else {
        guard case .fallingBackToBLE(let reason, let remaining, let completed) = result else {
            Issue.record("Expected BLE fallback")
            return
        }
        #expect(reason.contains("设备返回通用错误"))
        #expect(completed == 1)
        #expect(remaining == [200, 100])
        #expect(requests.snapshot() == [300, 200])
        #expect(events.snapshot() == ["notice", "close"])
    }
}
