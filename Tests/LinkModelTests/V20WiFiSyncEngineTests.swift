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
        .appendingPathComponent("plaud-wifi-engine-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let suite = "test.plaudplus.wifi.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let store = RecordingSyncStore(exportDirectory: dir, defaults: defaults)
    return (store, dir, suite)
}

private final class MockBleBridge: V20WiFiBleBridge, @unchecked Sendable {
    private let lock = NSLock()
    let context: V20WiFiBleSessionContext
    var openResponse: V20BleOpenWiFiResponse
    var bleConnected: Bool
    private(set) var openCalls = 0
    private(set) var closeCalls = 0

    init(
        context: V20WiFiBleSessionContext,
        openResponse: V20BleOpenWiFiResponse = V20BleOpenWiFiResponse(rawStatus: 0, dynamicPassword: "DynP5678"),
        bleConnected: Bool = true
    ) {
        self.context = context
        self.openResponse = openResponse
        self.bleConnected = bleConnected
    }

    func prepareAuthenticatedContext() async throws -> V20WiFiBleSessionContext {
        context
    }

    func sendOpenWiFi(isOTA: Bool, hotspotPassword: String?) async throws -> V20BleOpenWiFiResponse {
        lock.withLock { openCalls += 1 }
        return openResponse
    }

    func sendCloseWiFi() async -> Bool {
        lock.withLock {
            closeCalls += 1
            return bleConnected
        }
    }

    func isBleConnected() async -> Bool {
        lock.withLock { bleConnected }
    }
}

private final class LoopbackNetworkMonitor: V20WiFiNetworkMonitor, @unchecked Sendable {
    let loopbackBindIP: String? = "127.0.0.1"
    let loopbackBindPort: UInt16? = 0
    private let onListen: @Sendable (String, UInt16) -> Void

    init(onListen: @escaping @Sendable (String, UInt16) -> Void) {
        self.onListen = onListen
    }

    func snapshotInterfaces() -> [V20NetworkInterface] {
        [
            V20NetworkInterface(name: "en0", ipv4Address: "192.168.31.100"),
            V20NetworkInterface(name: "utun6", ipv4Address: "100.64.0.2"),
            V20NetworkInterface(name: "en1", ipv4Address: "192.168.4.2")
        ]
    }

    func defaultInterfaceName() -> String { "en1" }

    func notifyListening(ip: String, port: UInt16) {
        onListen(ip, port)
    }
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

private func waitGroup(_ group: DispatchGroup) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        group.notify(queue: .global()) {
            cont.resume()
        }
    }
}

private func makeBleSessionContext(
    privKey: SecKey,
    serial: String = "8820000012345678",
    bindToken32: String = V20JWTInspector.deriveBindToken(subject: "uid_engine_test", protocolVersion: 20),
    wifiUseAES: Bool = true
) throws -> (context: V20WiFiBleSessionContext, devCipher: V20WiFiSessionCipher) {
    let key = Data((0..<32).map { UInt8(($0 * 13 + 7) & 0xFF) })
    let nonce = Data((0..<12).map { UInt8(($0 + 19) & 0xFF) })
    let aad = Data((0..<12).map { UInt8(($0 + 41) & 0xFF) })

    let bleCipher = try V20SessionCipher(key: key, nonce: nonce, aad: aad)
    // Simulate a couple of BLE commands (txSeq=3, rxSeq=-1 -> advance via makeWiFiCipher)
    _ = try bleCipher.seal(Data([0x01, 0x0A, 0x00, 0x00]))
    let txAfterOpen = bleCipher.currentTxSeq // 2
    let rxAfterOpen = bleCipher.currentRxSeq // -1

    let devCipher = try V20WiFiSessionCipher(
        key: key,
        nonce: nonce,
        aad: aad,
        bleTxSeq: 0,
        bleRxSeq: Int64(txAfterOpen),
        wifiUseAES: wifiUseAES,
        model: .notePinS,
        allowInitialRxSeqResync: false
    )
    let ctx = V20WiFiBleSessionContext(
        serialNumber: serial,
        model: .notePinS,
        protocolVersion: 20,
        channels: 1,
        bindToken32: bindToken32,
        privateKey: privKey,
        wifiUseAES: wifiUseAES,
        makeWiFiCipher: {
            try bleCipher.makeWiFiCipher(wifiUseAES: wifiUseAES, model: .notePinS, allowInitialRxSeqResync: false)
        }
    )
    _ = rxAfterOpen
    return (ctx, devCipher)
}

// MARK: - 1. Full Scheme B Progression + Loopback 8081 + Real-Time Speed + Shared RecordingSyncStore Deduplication

@Test func wifiSyncEngineRunsSchemeBProgressionDeduplicatesWithBLEAndClosesHotspotCleanly() async throws {
    let (priv, pub) = try makeEphemeralRSAKeys()
    let (store, dir, suite) = try makeIsolatedSyncStore()
    defer {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    let sid1: UInt32 = 1_760_300_100 // Pre-synced via BLE -> MUST be skipped by Wi-Fi
    let sid2: UInt32 = 1_760_300_200 // Pulled via Wi-Fi
    let sid3: UInt32 = 1_760_300_300 // Pulled via Wi-Fi

    let rec1 = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 1, frameCount: 40)
    let rec2 = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 2, frameCount: 100)
    let rec3 = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 3, frameCount: 120)

    // Pre-sync sid1 via BLE path into the SAME RecordingSyncStore
    let bleEntry1 = V20BleFileEntry(sessionId: sid1, size: UInt32(rec1.encrypted.count), scene: 1, attribute: 0)
    let preSynced = try store.saveDecryptedRecording(entry: bleEntry1, rawEncryptedAudio: rec1.encrypted, privateKey: priv)
    #expect(store.isSynced(sessionId: sid1))

    let (ctx, devCipher) = try makeBleSessionContext(privKey: priv, wifiUseAES: true)
    let bridge = MockBleBridge(context: ctx)

    let receivedClientCmds = LockedRecorder<UInt16>()
    let requestedPullSessionIds = LockedRecorder<UInt32>()
    let simErrBox = LockedRecorder<String>()
    let devDone = DispatchGroup()

    let filesBySession: [UInt32: (data: Data, scene: UInt16)] = [
        sid1: (rec1.encrypted, 1),
        sid2: (rec2.encrypted, 2),
        sid3: (rec3.encrypted, 1)
    ]

    let monitor = LoopbackNetworkMonitor { _, port in
        devDone.enter()
        DispatchQueue.global().async {
            defer { devDone.leave() }
            do {
                let fd = try openLoopbackWSClient(port: port)
                defer { Darwin.close(fd) }

                func sendDev(_ type: UInt16, _ json: [String: Any], _ bin: Data = Data()) throws {
                    let j = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
                    let pdu = try V20WiFiPDU(type: type, jsonData: j, binaryPayload: bin).encode()
                    let sealed = try devCipher.seal(pdu)
                    try V20WiFiWebSocketServer.writeAll(
                        fd: fd,
                        data: V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: sealed, masked: true)
                    )
                }
                func recvDev(timeout: TimeInterval = 10) throws -> V20WiFiPDU {
                    let frame = try V20WiFiWebSocketServer.readFrame(fd: fd, timeoutSeconds: timeout)
                    let opened = try devCipher.open(frame.payload)
                    let pdu = try V20WiFiPDU.decode(opened.pduData)
                    receivedClientCmds.append(pdu.type)
                    return pdu
                }

                // 1. SayHello (type 2)
                try sendDev(V20WiFiCommand.sayHello, ["sn": ctx.serialNumber, "version": "V1.2.7", "token": ctx.bindToken32, "pVer": 20])
                // 2. HandshakeRequest -> HandshakeResponse
                let hs = try recvDev()
                guard hs.type == V20WiFiCommand.handshake else { throw V20WiFiSafetyError.malformedFrame("expected hs") }
                try sendDev(V20WiFiCommand.handshake, ["status": 0, "session": "ok"])
                // 3. HeartbeatPing -> expect Pong + GetFileList
                try sendDev(V20WiFiCommand.heartbeat, ["battery": 88, "charging": 0, "voltage": 4050])
                var gotPong = false
                var gotList = false
                while !(gotPong && gotList) {
                    let p = try recvDev()
                    if p.type == V20WiFiCommand.heartbeat { gotPong = true }
                    else if p.type == V20WiFiCommand.getFileList { gotList = true }
                }
                // Return all 3 files (sid1 already synced by BLE, sid2 & sid3 unsynced)
                let tail = Data(
                    V20WireCodec.u32LE(sid1) + V20WireCodec.u32LE(UInt32(rec1.encrypted.count)) + V20WireCodec.u16LE(1) +
                    V20WireCodec.u32LE(sid2) + V20WireCodec.u32LE(UInt32(rec2.encrypted.count)) + V20WireCodec.u16LE(2) +
                    V20WireCodec.u32LE(sid3) + V20WireCodec.u32LE(UInt32(rec3.encrypted.count)) + V20WireCodec.u16LE(1)
                )
                try sendDev(V20WiFiCommand.getFileList, ["status": 0, "count": 3, "uid": 1, "offset": 0], tail)

                // 4. Serve FileSync requests until WifiClose (type 4) arrives
                while true {
                    let req = try recvDev(timeout: 10)
                    if req.type == V20WiFiCommand.wifiClose {
                        break
                    }
                    if req.type == V20WiFiCommand.fileSyncStop {
                        continue
                    }
                    if req.type == V20WiFiCommand.fileSync {
                        let obj = try req.jsonDictionary()
                        let sid = UInt32((obj["session"] as? NSNumber)?.uint64Value ?? 0)
                        requestedPullSessionIds.append(sid)
                        guard let item = filesBySession[sid] else { continue }
                        try sendDev(V20WiFiCommand.fileSync, ["session": UInt64(sid), "status": 0, "total": UInt64(item.data.count)])
                        var off = 0
                        let step = 1200
                        while off < item.data.count {
                            let end = min(off + step, item.data.count)
                            let chunk = Data(item.data[off..<end])
                            let isLast = end >= item.data.count ? 1 : 0
                            try sendDev(
                                V20WiFiCommand.fileSyncContent,
                                ["session": UInt64(sid), "offset": UInt64(off), "length": chunk.count, "last": isLast],
                                chunk
                            )
                            off = end
                        }
                    }
                }
            } catch {
                simErrBox.append(String(describing: error))
            }
        }
    }

    let phases = LockedRecorder<V20WiFiSyncPhase>()
    let syncedCallbacks = LockedRecorder<UInt32>()

    let engine = V20WiFiSyncEngine()
    let config = V20WiFiSyncConfiguration(
        interfaceName: "en1",
        port: 8081,
        wifiJoinTimeoutSeconds: 10,
        ioTimeoutSeconds: 10,
        keepaliveIntervalSeconds: 25,
        autoFallbackToBLE: true
    )

    let knownFiles = [
        V20BleFileEntry(sessionId: sid1, size: UInt32(rec1.encrypted.count), scene: 1, attribute: 0),
        V20BleFileEntry(sessionId: sid2, size: UInt32(rec2.encrypted.count), scene: 2, attribute: 0),
        V20BleFileEntry(sessionId: sid3, size: UInt32(rec3.encrypted.count), scene: 1, attribute: 0)
    ]

    let finalPhase = await engine.run(
        target: .allUnsynced,
        knownDeviceFiles: knownFiles,
        bleBridge: bridge,
        recordingStore: store,
        networkMonitor: monitor,
        config: config,
        onPhaseChange: { phases.append($0) },
        onFileSynced: { sid, _ in syncedCallbacks.append(sid) }
    )
    await waitGroup(devDone)

    #expect(simErrBox.snapshot().isEmpty)
    guard case .completed(let summary) = finalPhase else {
        Issue.record("Expected .completed, got \(finalPhase)")
        return
    }

    // Verify dedup: sid1 skipped (already synced by BLE), only sid3 & sid2 pulled (newest-first)
    #expect(summary.syncedCount == 2)
    #expect(summary.skippedAlreadySyncedCount == 1)
    #expect(summary.totalBytesTransferred == rec2.encrypted.count + rec3.encrypted.count)
    #expect(summary.averageBytesPerSec > 0)
    #expect(summary.cipherAlgorithm == V20WiFiCipherAlgorithm.aes256GCM.rawValue)
    #expect(summary.hotspotClosedViaWiFi == true)
    #expect(summary.hotspotClosedViaBLE == true)
    #expect(bridge.openCalls == 1)
    #expect(bridge.closeCalls == 1)

    let pulledIds = requestedPullSessionIds.snapshot()
    #expect(pulledIds == [sid3, sid2])
    #expect(!pulledIds.contains(sid1))
    #expect(syncedCallbacks.snapshot() == [sid3, sid2])

    // Verify all expected state machine phases occurred in order
    let observedPhases = phases.snapshot()
    #expect(observedPhases.contains(.bleAuthenticating))
    #expect(observedPhases.contains(.openingHotspot))
    #expect(observedPhases.contains(where: { if case .waitingForWiFiJoin(let ssid, let pass, .dynamicFromDevice, "en1", 8081) = $0 { return ssid == "Plaud5678" && pass == "DynP5678" }; return false }))
    #expect(observedPhases.contains(where: { if case .listeningForDevice = $0 { return true }; return false }))
    #expect(observedPhases.contains(where: { if case .wifiHandshaking = $0 { return true }; return false }))
    #expect(observedPhases.contains(where: { if case .syncing(let p) = $0 { return p.totalCount == 2 && p.averageBytesPerSec > 0 }; return false }))
    #expect(observedPhases.contains(.closingHotspot))

    // Verify Wi-Fi NEVER sent type 14 (FileDelete), and DID send WifiClose (type 4)
    let cmds = receivedClientCmds.snapshot()
    #expect(!cmds.contains(V20WiFiCommand.fileDelete))
    #expect(cmds.contains(V20WiFiCommand.wifiClose))
    #expect(cmds.contains(V20WiFiCommand.heartbeat))

    // Verify shared RecordingSyncStore has valid .ogg files for all 3 and BLE sees ZERO unsynced entries!
    #expect(store.isSynced(sessionId: sid1))
    #expect(store.isSynced(sessionId: sid2))
    #expect(store.isSynced(sessionId: sid3))
    #expect(try Data(contentsOf: store.syncedFileURL(for: sid2)!) == rec2.expectedOgg)
    #expect(try Data(contentsOf: store.syncedFileURL(for: sid3)!) == rec3.expectedOgg)

    var bleSM = V20SyncStateMachine()
    let unsyncedForBLE = bleSM.applyFileList(knownFiles, syncedMap: store.verifiedSyncedMap(for: knownFiles.map(\.sessionId)))
    #expect(unsyncedForBLE.isEmpty)
    #expect(bleSM.syncedCount == 3 && bleSM.unsyncedCount == 0)
    #expect(store.syncedFileURL(for: sid1)?.lastPathComponent == preSynced.fileName)
}

// MARK: - 2. Failure & Seamless BLE Fallback: cmd 10 Refused (Low Battery / Busy / Recording / USB)

@Test func openWiFiRefusalMapsChineseReasonAndFallsBackSeamlesslyToBLE() async throws {
    let (priv, _) = try makeEphemeralRSAKeys()
    let (store, dir, suite) = try makeIsolatedSyncStore()
    defer {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    let knownFiles = [
        V20BleFileEntry(sessionId: 1_760_400_100, size: 2048, scene: 1, attribute: 0),
        V20BleFileEntry(sessionId: 1_760_400_200, size: 4096, scene: 1, attribute: 0)
    ]

    for (rawStatus, expectedKeyword) in [(UInt8(1), "录音"), (UInt8(2), "U 盘"), (UInt8(3), "忙碌"), (UInt8(4), "电量过低")] {
        let (ctx, _) = try makeBleSessionContext(privKey: priv, wifiUseAES: false)
        let bridge = MockBleBridge(
            context: ctx,
            openResponse: V20BleOpenWiFiResponse(rawStatus: rawStatus, dynamicPassword: nil)
        )
        let engine = V20WiFiSyncEngine()
        let autoCfg = V20WiFiSyncConfiguration(interfaceName: "en1", wifiJoinTimeoutSeconds: 2, autoFallbackToBLE: true)
        let phase = await engine.run(
            target: .allUnsynced,
            knownDeviceFiles: knownFiles,
            bleBridge: bridge,
            recordingStore: store,
            networkMonitor: LoopbackNetworkMonitor { _, _ in },
            config: autoCfg,
            onPhaseChange: { _ in }
        )

        guard case .fallingBackToBLE(let reason, let remaining, let completed) = phase else {
            Issue.record("Expected .fallingBackToBLE for status=\(rawStatus), got \(phase)")
            return
        }
        #expect(reason.contains(expectedKeyword))
        #expect(remaining == [1_760_400_200, 1_760_400_100])
        #expect(completed == 0)
        // Hotspot was never opened, so no spurious BLE close needed
        #expect(bridge.closeCalls == 0)
    }

    // With autoFallbackToBLE == false -> stays in .failed(canFallbackToBLE: true) for manual one-click fallback
    let (ctx2, _) = try makeBleSessionContext(privKey: priv, wifiUseAES: false)
    let bridge2 = MockBleBridge(context: ctx2, openResponse: V20BleOpenWiFiResponse(rawStatus: 4, dynamicPassword: nil))
    let manualPhase = await V20WiFiSyncEngine().run(
        target: .allUnsynced,
        knownDeviceFiles: knownFiles,
        bleBridge: bridge2,
        recordingStore: store,
        networkMonitor: LoopbackNetworkMonitor { _, _ in },
        config: V20WiFiSyncConfiguration(interfaceName: "en1", wifiJoinTimeoutSeconds: 2, autoFallbackToBLE: false),
        onPhaseChange: { _ in }
    )
    guard case .failed(let reason, let canFallback, let remaining, let completed) = manualPhase else {
        Issue.record("Expected .failed(canFallbackToBLE: true), got \(manualPhase)")
        return
    }
    #expect(reason.contains("电量过低"))
    #expect(canFallback == true)
    #expect(remaining == [1_760_400_200, 1_760_400_100])
    #expect(completed == 0)
}

// MARK: - 3. Failure & Seamless BLE Fallback: Wait-for-Hotspot Timeout Closes Hotspot via BLE cmd 13

@Test func waitForHotspotTimeoutClosesHotspotAndFallsBackToBLE() async throws {
    let (priv, _) = try makeEphemeralRSAKeys()
    let (store, dir, suite) = try makeIsolatedSyncStore()
    defer {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    let (ctx, _) = try makeBleSessionContext(privKey: priv, wifiUseAES: true)
    let bridge = MockBleBridge(context: ctx)
    let knownFiles = [V20BleFileEntry(sessionId: 1_760_500_100, size: 1024, scene: 1, attribute: 0)]

    // No device ever connects to loopback port -> triggers timeout
    let engine = V20WiFiSyncEngine()
    let config = V20WiFiSyncConfiguration(
        interfaceName: "en1",
        wifiJoinTimeoutSeconds: 0.25,
        ioTimeoutSeconds: 2,
        autoFallbackToBLE: true
    )

    let phase = await engine.run(
        target: .allUnsynced,
        knownDeviceFiles: knownFiles,
        bleBridge: bridge,
        recordingStore: store,
        networkMonitor: LoopbackNetworkMonitor { _, _ in },
        config: config,
        onPhaseChange: { _ in }
    )

    guard case .fallingBackToBLE(let reason, let remaining, let completed) = phase else {
        Issue.record("Expected .fallingBackToBLE on timeout, got \(phase)")
        return
    }
    #expect(reason.contains("超时"))
    #expect(remaining == [1_760_500_100])
    #expect(completed == 0)
    #expect(bridge.closeCalls == 1) // BLE cmd 13 MUST be sent to close the opened hotspot!
}

// MARK: - 4. Mid-Transfer Disconnect Preserves Completed File & Hands Only Remaining File to BLE

@Test func midTransferDisconnectPreservesAtomicallySavedFileAndHandsOnlyRemainingToBLE() async throws {
    let (priv, pub) = try makeEphemeralRSAKeys()
    let (store, dir, suite) = try makeIsolatedSyncStore()
    defer {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    let sidA: UInt32 = 1_760_600_100 // older -> pulled second -> abrupt drop mid-transfer!
    let sidB: UInt32 = 1_760_600_200 // newer -> pulled first -> succeeds completely!
    let recA = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 11, frameCount: 80)
    let recB = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 22, frameCount: 60)

    let (ctx, devCipher) = try makeBleSessionContext(privKey: priv, wifiUseAES: false) // ChaCha20-Poly1305
    let bridge = MockBleBridge(context: ctx)
    let devDone = DispatchGroup()

    let monitor = LoopbackNetworkMonitor { _, port in
        devDone.enter()
        DispatchQueue.global().async {
            defer { devDone.leave() }
            guard let fd = try? openLoopbackWSClient(port: port) else { return }
            defer { Darwin.close(fd) }

            func sendDev(_ type: UInt16, _ json: [String: Any], _ bin: Data = Data()) throws {
                let j = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
                let pdu = try V20WiFiPDU(type: type, jsonData: j, binaryPayload: bin).encode()
                let sealed = try devCipher.seal(pdu)
                try V20WiFiWebSocketServer.writeAll(
                    fd: fd,
                    data: V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: sealed, masked: true)
                )
            }
            func recvDev() throws -> V20WiFiPDU {
                let frame = try V20WiFiWebSocketServer.readFrame(fd: fd, timeoutSeconds: 10)
                let opened = try devCipher.open(frame.payload)
                return try V20WiFiPDU.decode(opened.pduData)
            }

            do {
                try sendDev(V20WiFiCommand.sayHello, ["sn": ctx.serialNumber, "version": "V1.2.7", "token": ctx.bindToken32, "pVer": 20])
                _ = try recvDev() // handshake
                try sendDev(V20WiFiCommand.handshake, ["status": 0, "session": "ok"])
                _ = try recvDev() // getFileList
                let tail = Data(
                    V20WireCodec.u32LE(sidA) + V20WireCodec.u32LE(UInt32(recA.encrypted.count)) + V20WireCodec.u16LE(1) +
                    V20WireCodec.u32LE(sidB) + V20WireCodec.u32LE(UInt32(recB.encrypted.count)) + V20WireCodec.u16LE(1)
                )
                try sendDev(V20WiFiCommand.getFileList, ["status": 0, "count": 2, "uid": 1, "offset": 0], tail)

                // First pull: sidB (succeeds 100%)
                _ = try recvDev() // fileSync sidB
                try sendDev(V20WiFiCommand.fileSync, ["session": UInt64(sidB), "status": 0, "total": UInt64(recB.encrypted.count)])
                try sendDev(
                    V20WiFiCommand.fileSyncContent,
                    ["session": UInt64(sidB), "offset": UInt64(0), "length": recB.encrypted.count, "last": 1],
                    recB.encrypted
                )
                _ = try recvDev() // fileSyncStop sidB

                // Second pull: sidA -> send partial chunk then drop connection abruptly!
                _ = try recvDev() // fileSync sidA
                try sendDev(V20WiFiCommand.fileSync, ["session": UInt64(sidA), "status": 0, "total": UInt64(recA.encrypted.count)])
                let partial = Data(recA.encrypted.prefix(512))
                try sendDev(
                    V20WiFiCommand.fileSyncContent,
                    ["session": UInt64(sidA), "offset": UInt64(0), "length": partial.count, "last": 0],
                    partial
                )
                // Immediately close socket without finishing sidA
            } catch {}
        }
    }

    let knownFiles = [
        V20BleFileEntry(sessionId: sidA, size: UInt32(recA.encrypted.count), scene: 1, attribute: 0),
        V20BleFileEntry(sessionId: sidB, size: UInt32(recB.encrypted.count), scene: 1, attribute: 0)
    ]
    let phase = await V20WiFiSyncEngine().run(
        target: .allUnsynced,
        knownDeviceFiles: knownFiles,
        bleBridge: bridge,
        recordingStore: store,
        networkMonitor: monitor,
        config: V20WiFiSyncConfiguration(interfaceName: "en1", wifiJoinTimeoutSeconds: 5, ioTimeoutSeconds: 5, autoFallbackToBLE: true),
        onPhaseChange: { _ in }
    )
    await waitGroup(devDone)

    guard case .fallingBackToBLE(_, let remaining, let completedCount) = phase else {
        Issue.record("Expected .fallingBackToBLE after mid-transfer drop, got \(phase)")
        return
    }
    #expect(completedCount == 1)
    #expect(remaining == [sidA]) // ONLY sidA remains; sidB is already saved!
    #expect(bridge.closeCalls == 1)

    // Verify sidB is intact on disk, sidA has no corrupt file or leftover .part temp file
    #expect(store.isSynced(sessionId: sidB))
    #expect(!store.isSynced(sessionId: sidA))
    #expect(try Data(contentsOf: store.syncedFileURL(for: sidB)!) == recB.expectedOgg)
    let dirEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    #expect(!dirEntries.contains(where: { $0.hasSuffix(".part") || $0.hasSuffix(".tmp") }))

    // Feed remaining into BLE V20SyncStateMachine -> ONLY sidA is queued!
    var bleSM = V20SyncStateMachine()
    let okRsp = V20HandshakeResponse(
        status: 0, protocolVersion: 20, timezoneHours: 8, timezoneMinutes: 0,
        channels: 1, supportsWiFi: true, noNsAgc: false, isOggAudio: true, firmwareLabel: "V1.2.7"
    )
    bleSM.applyHandshakeResponse(okRsp)
    bleSM.applyFileList(knownFiles, syncedMap: store.verifiedSyncedMap(for: knownFiles.map(\.sessionId)))
    let queuedForBLE = bleSM.enqueueSessions(remaining)
    #expect(queuedForBLE == [sidA])
}

// MARK: - 5. Cancel & Emergency Termination Send WifiClose (4) + BLE cmd 13

@Test func cancelAndEmergencyTerminationSendBothWiFiCloseAndBLEClose() async throws {
    let (priv, pub) = try makeEphemeralRSAKeys()
    let (store, dir, suite) = try makeIsolatedSyncStore()
    defer {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    let sid: UInt32 = 1_760_700_100
    let rec = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 33, frameCount: 60)
    let (ctx, devCipher) = try makeBleSessionContext(privKey: priv, wifiUseAES: true)
    let bridge = MockBleBridge(context: ctx)
    let engine = V20WiFiSyncEngine()

    let devReceivedCmds = LockedRecorder<UInt16>()
    let devDone = DispatchGroup()
    let reachedSyncSem = DispatchSemaphore(value: 0)

    let monitor = LoopbackNetworkMonitor { _, port in
        devDone.enter()
        DispatchQueue.global().async {
            defer { devDone.leave() }
            guard let fd = try? openLoopbackWSClient(port: port) else { return }
            defer { Darwin.close(fd) }

            func sendDev(_ type: UInt16, _ json: [String: Any], _ bin: Data = Data()) throws {
                let j = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
                let pdu = try V20WiFiPDU(type: type, jsonData: j, binaryPayload: bin).encode()
                let sealed = try devCipher.seal(pdu)
                try V20WiFiWebSocketServer.writeAll(
                    fd: fd,
                    data: V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: sealed, masked: true)
                )
            }
            func recvDev() throws -> V20WiFiPDU {
                let frame = try V20WiFiWebSocketServer.readFrame(fd: fd, timeoutSeconds: 5)
                let opened = try devCipher.open(frame.payload)
                let pdu = try V20WiFiPDU.decode(opened.pduData)
                devReceivedCmds.append(pdu.type)
                return pdu
            }

            do {
                try sendDev(V20WiFiCommand.sayHello, ["sn": ctx.serialNumber, "version": "V1.2.7", "token": ctx.bindToken32, "pVer": 20])
                _ = try recvDev() // handshake
                try sendDev(V20WiFiCommand.handshake, ["status": 0, "session": "ok"])
                _ = try recvDev() // getFileList
                let tail = Data(V20WireCodec.u32LE(sid) + V20WireCodec.u32LE(UInt32(rec.encrypted.count)) + V20WireCodec.u16LE(1))
                try sendDev(V20WiFiCommand.getFileList, ["status": 0, "count": 1, "uid": 1, "offset": 0], tail)
                _ = try recvDev() // fileSync
                try sendDev(V20WiFiCommand.fileSync, ["session": UInt64(sid), "status": 0, "total": UInt64(rec.encrypted.count)])
                // Signal test to cancel mid-transfer, then wait for WifiClose (type 4)
                reachedSyncSem.signal()
                while true {
                    let next = try recvDev()
                    if next.type == V20WiFiCommand.wifiClose { break }
                }
            } catch {}
        }
    }

    let knownFiles = [V20BleFileEntry(sessionId: sid, size: UInt32(rec.encrypted.count), scene: 1, attribute: 0)]
    let cancelTask = Task {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                _ = reachedSyncSem.wait(timeout: .now() + 5)
                cont.resume()
            }
        }
        engine.cancel()
    }

    let phase = await engine.run(
        target: .single(sessionId: sid),
        knownDeviceFiles: knownFiles,
        bleBridge: bridge,
        recordingStore: store,
        networkMonitor: monitor,
        config: V20WiFiSyncConfiguration(interfaceName: "en1", wifiJoinTimeoutSeconds: 5, ioTimeoutSeconds: 5, autoFallbackToBLE: true),
        onPhaseChange: { _ in }
    )
    await cancelTask.value
    await waitGroup(devDone)

    guard case .failed(let reason, let canFallback, let remaining, let completed) = phase else {
        Issue.record("Expected .failed on user cancel, got \(phase)")
        return
    }
    #expect(reason.contains("已取消"))
    #expect(canFallback == true)
    #expect(remaining == [sid])
    #expect(completed == 0)
    #expect(devReceivedCmds.snapshot().contains(V20WiFiCommand.wifiClose))
    #expect(bridge.closeCalls == 1)
}

// MARK: - 5b. Emergency App Termination Cleanup & Manual "Switch to BLE" Request

@Test func emergencyTerminationAndManualFallbackCloseHotspotViaWiFiAndBLE() async throws {
    let (priv, pub) = try makeEphemeralRSAKeys()
    let (store, dir, suite) = try makeIsolatedSyncStore()
    defer {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    let sid: UInt32 = 1_760_750_100
    let rec = try makeSyntheticEncryptedRecording(pubKey: pub, seed: 44, frameCount: 40)
    let (ctx, devCipher) = try makeBleSessionContext(privKey: priv, wifiUseAES: false)
    let bridge = MockBleBridge(context: ctx)
    let engine = V20WiFiSyncEngine()

    let devReceivedCmds = LockedRecorder<UInt16>()
    let devDone = DispatchGroup()
    let readySem = DispatchSemaphore(value: 0)

    let monitor = LoopbackNetworkMonitor { _, port in
        devDone.enter()
        DispatchQueue.global().async {
            defer { devDone.leave() }
            guard let fd = try? openLoopbackWSClient(port: port) else { return }
            defer { Darwin.close(fd) }
            func sendDev(_ type: UInt16, _ json: [String: Any], _ bin: Data = Data()) throws {
                let j = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
                let pdu = try V20WiFiPDU(type: type, jsonData: j, binaryPayload: bin).encode()
                let sealed = try devCipher.seal(pdu)
                try V20WiFiWebSocketServer.writeAll(fd: fd, data: V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: sealed, masked: true))
            }
            func recvDev() throws -> V20WiFiPDU {
                let frame = try V20WiFiWebSocketServer.readFrame(fd: fd, timeoutSeconds: 5)
                let opened = try devCipher.open(frame.payload)
                let pdu = try V20WiFiPDU.decode(opened.pduData)
                devReceivedCmds.append(pdu.type)
                return pdu
            }
            do {
                try sendDev(V20WiFiCommand.sayHello, ["sn": ctx.serialNumber, "version": "V1.2.7", "token": ctx.bindToken32, "pVer": 20])
                _ = try recvDev()
                try sendDev(V20WiFiCommand.handshake, ["status": 0, "session": "ok"])
                _ = try recvDev()
                let tail = Data(V20WireCodec.u32LE(sid) + V20WireCodec.u32LE(UInt32(rec.encrypted.count)) + V20WireCodec.u16LE(1))
                try sendDev(V20WiFiCommand.getFileList, ["status": 0, "count": 1, "uid": 1, "offset": 0], tail)
                _ = try recvDev()
                try sendDev(V20WiFiCommand.fileSync, ["session": UInt64(sid), "status": 0, "total": UInt64(rec.encrypted.count)])
                readySem.signal()
                while true {
                    let next = try recvDev()
                    if next.type == V20WiFiCommand.wifiClose { break }
                }
            } catch {}
        }
    }

    let emergencyResultBox = LockedRecorder<(Bool, Bool)>()
    let triggerTask = Task {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                _ = readySem.wait(timeout: .now() + 5)
                cont.resume()
            }
        }
        let res = engine.emergencyCloseHotspotSync { true }
        emergencyResultBox.append(res)
    }

    let knownFiles = [V20BleFileEntry(sessionId: sid, size: UInt32(rec.encrypted.count), scene: 1, attribute: 0)]
    _ = await engine.run(
        target: .single(sessionId: sid),
        knownDeviceFiles: knownFiles,
        bleBridge: bridge,
        recordingStore: store,
        networkMonitor: monitor,
        config: V20WiFiSyncConfiguration(interfaceName: "en1", wifiJoinTimeoutSeconds: 5, ioTimeoutSeconds: 5, autoFallbackToBLE: false),
        onPhaseChange: { _ in }
    )
    await triggerTask.value
    await waitGroup(devDone)

    let em = emergencyResultBox.snapshot().first
    #expect(em?.0 == true) // Wi-Fi WifiClose (4) sent
    #expect(em?.1 == true) // BLE cmd 13 hook invoked
    #expect(devReceivedCmds.snapshot().contains(V20WiFiCommand.wifiClose))

    // Also verify user-requested manual fallback ("改用蓝牙同步") yields .fallingBackToBLE + BLE cmd 13
    let (ctx2, _) = try makeBleSessionContext(privKey: priv, wifiUseAES: true)
    let bridge2 = MockBleBridge(context: ctx2)
    let engine2 = V20WiFiSyncEngine()
    let listeningSem = DispatchSemaphore(value: 0)
    let monitor2 = LoopbackNetworkMonitor { _, _ in listeningSem.signal() }
    let fbTask = Task {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                _ = listeningSem.wait(timeout: .now() + 5)
                cont.resume()
            }
        }
        engine2.requestFallbackToBLE()
    }
    let fbPhase = await engine2.run(
        target: .allUnsynced,
        knownDeviceFiles: knownFiles,
        bleBridge: bridge2,
        recordingStore: store,
        networkMonitor: monitor2,
        config: V20WiFiSyncConfiguration(interfaceName: "en1", wifiJoinTimeoutSeconds: 5, ioTimeoutSeconds: 5, autoFallbackToBLE: false),
        onPhaseChange: { _ in }
    )
    await fbTask.value
    guard case .fallingBackToBLE(_, let remaining, let completed) = fbPhase else {
        Issue.record("Expected .fallingBackToBLE on manual switch, got \(fbPhase)")
        return
    }
    #expect(remaining == [sid] && completed == 0)
    #expect(bridge2.closeCalls == 1)
}

// MARK: - 6. Permanent Wi-Fi Read-Only Guardrail & Large-File Wi-Fi Recommendation Threshold

@Test func enforcesPermanentWiFiReadOnlyGuardrailAndLargeSyncRecommendationThreshold() throws {
    // type 14 (FileDelete) MUST ALWAYS be blocked across all stages
    for stage in [V20WiFiProbeStage.openAndList, .pullOne] {
        #expect(throws: V20WiFiSafetyError.destructiveWiFiCommandForbidden(V20WiFiCommand.fileDelete)) {
            _ = try V20WiFiPDUCodec.encodeGuarded(
                type: V20WiFiCommand.fileDelete,
                jsonObject: ["session": 123, "scene": 1],
                stage: stage
            )
        }
    }

    // type 4 (WifiClose) is permitted for safe hotspot teardown
    let closeWire = try V20WiFiPDUCodec.encodeWifiClose(status: 0, reason: "sync_complete", stage: .pullOne)
    let closePDU = try V20WiFiPDU.decode(closeWire)
    #expect(closePDU.type == V20WiFiCommand.wifiClose)

    // Verify 5 MB Wi-Fi recommendation threshold in V20SyncStateMachine
    var sm = V20SyncStateMachine()
    let okRsp = V20HandshakeResponse(
        status: 0, protocolVersion: 20, timezoneHours: 8, timezoneMinutes: 0,
        channels: 1, supportsWiFi: true, noNsAgc: false, isOggAudio: true, firmwareLabel: "V1.2.7"
    )
    sm.applyHandshakeResponse(okRsp)

    let smallFile = V20BleFileEntry(sessionId: 1_760_800_100, size: 2 * 1024 * 1024, scene: 1, attribute: 0)
    sm.applyFileList([smallFile], syncedMap: [:])
    #expect(!sm.shouldRecommendWiFi)

    let largeFile = V20BleFileEntry(sessionId: 1_760_800_200, size: 4 * 1024 * 1024, scene: 1, attribute: 0)
    sm.applyFileList([smallFile, largeFile], syncedMap: [:])
    #expect(sm.unsyncedTotalBytes == 6 * 1024 * 1024)
    #expect(sm.shouldRecommendWiFi)

    // Once largeFile is synced externally via Wi-Fi, recommendation drops below 5 MB immediately!
    sm.markFileSyncedExternally(sessionId: largeFile.sessionId, fileName: "plaud_large.ogg")
    #expect(sm.unsyncedTotalBytes == 2 * 1024 * 1024)
    #expect(!sm.shouldRecommendWiFi)
}
