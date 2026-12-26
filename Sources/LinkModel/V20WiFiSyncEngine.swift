// SPDX-License-Identifier: MPL-2.0
import Foundation
import Security

// MARK: - Wi-Fi Fast Transfer Types, Progress & State Machine

public enum V20WiFiSyncTarget: Equatable, Sendable {
    case allUnsynced
    case single(sessionId: UInt32)
}

public enum V20WiFiSpeedFormatter {
    public static func format(bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "计算中…" }
        let kb = bytesPerSecond / 1024.0
        if kb < 1024.0 {
            return String(format: "%.1f KB/s", kb)
        }
        return String(format: "%.2f MB/s", kb / 1024.0)
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return String(format: "%.1f 秒", clamped)
        }
        let mins = Int(clamped) / 60
        let secs = Int(clamped) % 60
        return "\(mins) 分 \(secs) 秒"
    }
}

public struct V20WiFiSyncProgress: Equatable, Sendable {
    public let currentSessionId: UInt32
    public let currentFileReceivedBytes: Int
    public let currentFileTotalBytes: Int
    public let totalReceivedBytes: Int
    public let totalExpectedBytes: Int
    public let completedCount: Int
    public let totalCount: Int
    public let speedBytesPerSec: Double
    public let averageBytesPerSec: Double
    public let elapsedSeconds: TimeInterval
    public let cipherAlgorithm: String

    public var currentIndex: Int {
        min(max(1, totalCount), completedCount + 1)
    }

    public var remainingCount: Int {
        max(0, totalCount - completedCount)
    }

    public var fractionCompleted: Double {
        if totalExpectedBytes > 0 {
            return min(1.0, max(0.0, Double(totalReceivedBytes) / Double(totalExpectedBytes)))
        }
        guard totalCount > 0 else { return 0 }
        let currentFrac = currentFileTotalBytes > 0
            ? min(1.0, Double(currentFileReceivedBytes) / Double(currentFileTotalBytes))
            : 0
        return min(1.0, (Double(completedCount) + currentFrac) / Double(totalCount))
    }

    public var speedLabel: String {
        V20WiFiSpeedFormatter.format(bytesPerSecond: speedBytesPerSec > 0 ? speedBytesPerSec : averageBytesPerSec)
    }

    public var averageSpeedLabel: String {
        V20WiFiSpeedFormatter.format(bytesPerSecond: averageBytesPerSec)
    }

    public init(
        currentSessionId: UInt32,
        currentFileReceivedBytes: Int,
        currentFileTotalBytes: Int,
        totalReceivedBytes: Int,
        totalExpectedBytes: Int,
        completedCount: Int,
        totalCount: Int,
        speedBytesPerSec: Double,
        averageBytesPerSec: Double,
        elapsedSeconds: TimeInterval,
        cipherAlgorithm: String
    ) {
        self.currentSessionId = currentSessionId
        self.currentFileReceivedBytes = currentFileReceivedBytes
        self.currentFileTotalBytes = currentFileTotalBytes
        self.totalReceivedBytes = totalReceivedBytes
        self.totalExpectedBytes = totalExpectedBytes
        self.completedCount = completedCount
        self.totalCount = totalCount
        self.speedBytesPerSec = speedBytesPerSec
        self.averageBytesPerSec = averageBytesPerSec
        self.elapsedSeconds = elapsedSeconds
        self.cipherAlgorithm = cipherAlgorithm
    }
}

public struct V20WiFiSyncSummary: Equatable, Sendable {
    public let syncedCount: Int
    public let skippedAlreadySyncedCount: Int
    public let failedCount: Int
    public let totalBytesTransferred: Int
    public let elapsedSeconds: TimeInterval
    public let averageBytesPerSec: Double
    public let cipherAlgorithm: String
    public let hotspotClosedViaWiFi: Bool
    public let hotspotClosedViaBLE: Bool
    public let savedFileNames: [String]

    public var averageSpeedLabel: String {
        V20WiFiSpeedFormatter.format(bytesPerSecond: averageBytesPerSec)
    }

    public var durationLabel: String {
        V20WiFiSpeedFormatter.formatDuration(elapsedSeconds)
    }

    public init(
        syncedCount: Int,
        skippedAlreadySyncedCount: Int,
        failedCount: Int,
        totalBytesTransferred: Int,
        elapsedSeconds: TimeInterval,
        averageBytesPerSec: Double,
        cipherAlgorithm: String,
        hotspotClosedViaWiFi: Bool,
        hotspotClosedViaBLE: Bool,
        savedFileNames: [String]
    ) {
        self.syncedCount = syncedCount
        self.skippedAlreadySyncedCount = skippedAlreadySyncedCount
        self.failedCount = failedCount
        self.totalBytesTransferred = totalBytesTransferred
        self.elapsedSeconds = elapsedSeconds
        self.averageBytesPerSec = averageBytesPerSec
        self.cipherAlgorithm = cipherAlgorithm
        self.hotspotClosedViaWiFi = hotspotClosedViaWiFi
        self.hotspotClosedViaBLE = hotspotClosedViaBLE
        self.savedFileNames = savedFileNames
    }
}

public enum V20WiFiSyncPhase: Equatable, Sendable {
    case idle
    case bleAuthenticating
    case openingHotspot
    case waitingForWiFiJoin(
        ssid: String,
        password: String,
        passwordSource: V20HotspotCredentials.PasswordSource,
        interfaceName: String,
        port: UInt16
    )
    case listeningForDevice(
        ssid: String,
        password: String,
        localIP: String,
        port: UInt16,
        interfaceName: String
    )
    case wifiHandshaking(peerIP: String, cipherAlgorithm: String)
    case syncing(V20WiFiSyncProgress)
    case closingHotspot
    case completed(V20WiFiSyncSummary)
    case fallingBackToBLE(reason: String, remainingSessionIds: [UInt32], completedCount: Int)
    case failed(reason: String, canFallbackToBLE: Bool, remainingSessionIds: [UInt32], completedCount: Int)

    public var isActive: Bool {
        switch self {
        case .bleAuthenticating, .openingHotspot, .waitingForWiFiJoin,
             .listeningForDevice, .wifiHandshaking, .syncing, .closingHotspot:
            return true
        case .idle, .completed, .fallingBackToBLE, .failed:
            return false
        }
    }

    public var stepIndex: Int {
        switch self {
        case .idle: 0
        case .bleAuthenticating, .openingHotspot: 1
        case .waitingForWiFiJoin: 2
        case .listeningForDevice, .wifiHandshaking: 3
        case .syncing: 4
        case .closingHotspot, .completed: 5
        case .fallingBackToBLE, .failed: 0
        }
    }

    public var shortLabel: String {
        switch self {
        case .idle: "空闲"
        case .bleAuthenticating: "蓝牙鉴权中…"
        case .openingHotspot: "正在开启热点…"
        case .waitingForWiFiJoin: "等待切入热点"
        case .listeningForDevice: "8081 等待设备连入"
        case .wifiHandshaking: "Wi-Fi 加密握手中"
        case .syncing(let p): "Wi-Fi 快传 \(p.speedLabel)"
        case .closingHotspot: "正在关闭热点…"
        case .completed: "快传完成"
        case .fallingBackToBLE: "已回退蓝牙"
        case .failed: "快传中断"
        }
    }
}

// MARK: - BLE Bridge & Network Monitor Protocols (In-Memory Mockable)

/// Holds active BLE V20 session context required to open NotePin S SoftAP and derive the Wi-Fi AEAD cipher.
/// Never prints plaintext keys, tokens, or full serial numbers.
public struct V20WiFiBleSessionContext: @unchecked Sendable, CustomStringConvertible {
    public let serialNumber: String
    public let model: PlaudDeviceModel
    public let protocolVersion: Int
    public let channels: Int
    public let bindToken32: String
    public let privateKey: SecKey
    public let wifiUseAES: Bool
    public let makeWiFiCipher: @Sendable () throws -> V20WiFiSessionCipher

    public init(
        serialNumber: String,
        model: PlaudDeviceModel,
        protocolVersion: Int = 20,
        channels: Int = 1,
        bindToken32: String,
        privateKey: SecKey,
        wifiUseAES: Bool,
        makeWiFiCipher: @escaping @Sendable () throws -> V20WiFiSessionCipher
    ) {
        self.serialNumber = serialNumber
        self.model = model
        self.protocolVersion = protocolVersion
        self.channels = max(1, channels)
        self.bindToken32 = bindToken32
        self.privateKey = privateKey
        self.wifiUseAES = wifiUseAES
        self.makeWiFiCipher = makeWiFiCipher
    }

    public var description: String {
        "V20WiFiBleSessionContext(model=\(model.rawValue), sn=\(V20Redactor.redactSerial(serialNumber)), pv=\(protocolVersion), wifiUseAES=\(wifiUseAES))"
    }
}

public protocol V20WiFiBleBridge: Sendable {
    func prepareAuthenticatedContext() async throws -> V20WiFiBleSessionContext
    func sendOpenWiFi(isOTA: Bool, hotspotPassword: String?) async throws -> V20BleOpenWiFiResponse
    func sendCloseWiFi() async -> Bool
    func isBleConnected() async -> Bool
}

public protocol V20WiFiNetworkMonitor: Sendable {
    func snapshotInterfaces() -> [V20NetworkInterface]
    func defaultInterfaceName() -> String
    var loopbackBindIP: String? { get }
    var loopbackBindPort: UInt16? { get }
    func notifyListening(ip: String, port: UInt16)
}

public extension V20WiFiNetworkMonitor {
    var loopbackBindIP: String? { nil }
    var loopbackBindPort: UInt16? { nil }
    func notifyListening(ip: String, port: UInt16) {}
}

public struct SystemV20WiFiNetworkMonitor: V20WiFiNetworkMonitor {
    public init() {}

    public func snapshotInterfaces() -> [V20NetworkInterface] {
        V20WiFiInterfaceSelector.snapshotIPv4Interfaces()
    }

    public func defaultInterfaceName() -> String {
        V20WiFiInterfaceSelector.defaultWiFiInterfaceName()
    }
}

public struct V20WiFiSyncConfiguration: Equatable, Sendable {
    public var interfaceName: String
    public var port: UInt16
    public var wifiJoinTimeoutSeconds: TimeInterval
    /// Per-PDU idle timeout (NOT a total-transfer cap): any incoming frame resets it,
    /// so multi-MB files streaming slowly are never aborted merely for taking long.
    public var ioTimeoutSeconds: TimeInterval
    public var keepaliveIntervalSeconds: TimeInterval
    public var autoFallbackToBLE: Bool
    public var excludedWiredInterfaces: Set<String>
    /// Per-file pull attempts on the SAME connection (1st try + retries with resume).
    public var maxAttemptsPerFile: Int
    /// Base backoff between retries; multiplied by the attempt number.
    public var retryBackoffSeconds: TimeInterval
    /// Politeness gap after `FileSyncStop` before requesting the next file,
    /// giving the firmware time to finish tearing down the previous stream.
    public var interFileDelaySeconds: TimeInterval

    public init(
        interfaceName: String = V20WiFiInterfaceSelector.defaultWiFiInterfaceName(),
        port: UInt16 = 8081,
        wifiJoinTimeoutSeconds: TimeInterval = 120,
        ioTimeoutSeconds: TimeInterval = 30,
        keepaliveIntervalSeconds: TimeInterval = 25,
        autoFallbackToBLE: Bool = true,
        excludedWiredInterfaces: Set<String> = ["en0"],
        maxAttemptsPerFile: Int = 3,
        retryBackoffSeconds: TimeInterval = 0.8,
        interFileDelaySeconds: TimeInterval = 0.25
    ) {
        self.interfaceName = interfaceName
        self.port = port
        self.wifiJoinTimeoutSeconds = wifiJoinTimeoutSeconds
        self.ioTimeoutSeconds = ioTimeoutSeconds
        self.keepaliveIntervalSeconds = keepaliveIntervalSeconds
        self.autoFallbackToBLE = autoFallbackToBLE
        self.excludedWiredInterfaces = excludedWiredInterfaces
        self.maxAttemptsPerFile = max(1, maxAttemptsPerFile)
        self.retryBackoffSeconds = retryBackoffSeconds
        self.interFileDelaySeconds = interFileDelaySeconds
    }
}

// MARK: - V20WiFiSyncEngine (Scheme B: Guided Join + en1:8081 Reverse WebSocket + Shared RecordingSyncStore)

/// Orchestrates Plaud NotePin S Wi-Fi Fast Transfer strictly in read-only mode:
/// - Permanently forbids Wi-Fi `type 14` (`FileDelete`) and all destructive BLE commands.
/// - Reuses `V20WiFiProtocol` (BLE `cmd 10`/`13`/`138`, AES-256-GCM / ChaCha20-Poly1305 AEAD, 882 shared `seq`).
/// - Shares `RecordingSyncStore` with BLE so `.ogg` atomic writes and `sessionId` deduplication are unified.
/// - Always attempts best-effort Wi-Fi `WifiClose (4)` + BLE `cmd 13` teardown on completion, cancel, error, or app quit.
public final class V20WiFiSyncEngine: @unchecked Sendable {
    private enum StopRequest {
        case none
        case userCancelled
        case userRequestedBLEFallback
    }

    private let stateLock = NSLock()
    private var stopRequest: StopRequest = .none
    private var activeServer: V20WiFiWebSocketServer?
    private var activeCipher: V20WiFiSessionCipher?
    private var activePDUVersion: UInt8 = 1
    private var hotspotOpened = false
    private var wifiCloseSent = false
    private var bleCloseSent = false

    private let ioQueue = DispatchQueue(label: "local.plaudplus.wifi.sync.io", qos: .userInitiated)

    /// Sanitized diagnostic ring buffer mirrored to os_log (no keys / tokens / passwords).
    public let diagnostics = V20WiFiSyncDiagnostics()

    public init() {}

    /// User clicked "取消并关闭热点": interrupts waiting/transfer immediately and sends polite `WifiClose (4)`.
    public func cancel() {
        let shouldSendClose: Bool = stateLock.withLock {
            guard stopRequest == .none else { return false }
            stopRequest = .userCancelled
            return true
        }
        if shouldSendClose {
            _ = sendWiFiCloseBestEffort(reason: "user_cancelled")
            stopActiveServer()
        }
    }

    /// User clicked "改用蓝牙同步": interrupts Wi-Fi, closes hotspot, and yields `.fallingBackToBLE`.
    public func requestFallbackToBLE() {
        let shouldSendClose: Bool = stateLock.withLock {
            guard stopRequest == .none else { return false }
            stopRequest = .userRequestedBLEFallback
            return true
        }
        if shouldSendClose {
            _ = sendWiFiCloseBestEffort(reason: "fallback_to_ble")
            stopActiveServer()
        }
    }

    /// Synchronous best-effort emergency teardown for `onDisappear` / `applicationWillTerminate`.
    /// Sends Wi-Fi `WifiClose (4)`, stops local 8081 server, and invokes `bleCloseHook` to issue BLE `cmd 13`.
    @discardableResult
    public func emergencyCloseHotspotSync(bleCloseHook: (() -> Bool)? = nil) -> (wifiCloseSent: Bool, bleCloseSent: Bool) {
        stateLock.withLock {
            if stopRequest == .none {
                stopRequest = .userCancelled
            }
        }
        let wifiSent = sendWiFiCloseBestEffort(reason: "app_terminating")
        stopActiveServer()
        let needBle: Bool = stateLock.withLock {
            guard hotspotOpened && !bleCloseSent else { return false }
            return true
        }
        var bleSent = false
        if needBle, let hook = bleCloseHook {
            bleSent = hook()
            if bleSent {
                stateLock.withLock { bleCloseSent = true }
            }
        }
        return (wifiSent, bleSent)
    }

    public func run(
        target: V20WiFiSyncTarget,
        knownDeviceFiles: [V20BleFileEntry],
        bleBridge: V20WiFiBleBridge,
        recordingStore: RecordingSyncStore,
        networkMonitor: V20WiFiNetworkMonitor = SystemV20WiFiNetworkMonitor(),
        config: V20WiFiSyncConfiguration = V20WiFiSyncConfiguration(),
        onPhaseChange: @escaping @Sendable (V20WiFiSyncPhase) -> Void,
        onFileSynced: (@Sendable (UInt32, String) -> Void)? = nil
    ) async -> V20WiFiSyncPhase {
        resetRunState()
        diagnostics.reset()
        switch target {
        case .allUnsynced:
            diagnostics.log("开始 Wi-Fi 快传：全部未同步录音（机身文件列表 \(knownDeviceFiles.count) 条）")
        case .single:
            diagnostics.log("开始 Wi-Fi 快传：单条录音")
        }

        func emit(_ phase: V20WiFiSyncPhase) {
            onPhaseChange(phase)
        }

        // Track candidate session IDs & live totals under a lock for Swift 6 Sendable safety
        final class RunTracker: @unchecked Sendable {
            private let lock = NSLock()
            var plannedSessionIds: [UInt32]
            var completedSessionIds = Set<UInt32>()
            var savedFileNames: [String] = []
            var skippedAlreadySyncedCount = 0
            var totalBytesTransferred = 0
            var observedCipherAlgorithm = V20WiFiCipherAlgorithm.chacha20Poly1305.rawValue
            var transferStartDate = Date()

            init(initialPlanned: [UInt32]) {
                self.plannedSessionIds = initialPlanned
            }

            func setPlanned(_ ids: [UInt32]) { lock.withLock { plannedSessionIds = ids } }
            func setSkipped(_ count: Int) { lock.withLock { skippedAlreadySyncedCount = count } }
            func setCipher(_ algo: String) { lock.withLock { observedCipherAlgorithm = algo } }
            func setStart(_ date: Date) { lock.withLock { transferStartDate = date } }
            func recordCompleted(sid: UInt32, fileName: String, bytes: Int) {
                lock.withLock {
                    completedSessionIds.insert(sid)
                    savedFileNames.append(fileName)
                    totalBytesTransferred += bytes
                }
            }
            func completedCount() -> Int { lock.withLock { completedSessionIds.count } }
            func startDate() -> Date { lock.withLock { transferStartDate } }
            func cipherAlgorithm() -> String { lock.withLock { observedCipherAlgorithm } }
            func remaining(store: RecordingSyncStore) -> [UInt32] {
                let (planned, done) = lock.withLock { (plannedSessionIds, completedSessionIds) }
                return planned.filter { sid in
                    !done.contains(sid) && !store.isSynced(sessionId: sid)
                }
            }
        }

        recordingStore.reloadIndex()
        let initialPlanned: [UInt32] = {
            switch target {
            case .single(let sid):
                return [sid]
            case .allUnsynced:
                return knownDeviceFiles
                    .filter { !recordingStore.isSynced(sessionId: $0.sessionId) }
                    .sorted { $0.sessionId > $1.sessionId }
                    .map(\.sessionId)
            }
        }()
        let tracker = RunTracker(initialPlanned: initialPlanned)

        func finishWithError(reason: String, allowAutoFallback: Bool) async -> V20WiFiSyncPhase {
            let stopReq = currentStopRequest()
            let wasHotspotOpened = stateLock.withLock { hotspotOpened }
            if wasHotspotOpened {
                emit(.closingHotspot)
            }
            _ = await closeHotspotBestEffort(bleBridge: bleBridge, reason: stopReq == .userRequestedBLEFallback ? "fallback_to_ble" : "sync_aborted")
            let remaining = tracker.remaining(store: recordingStore)
            let doneCount = tracker.completedCount()
            let fallback = stopReq == .userRequestedBLEFallback ||
                (stopReq == .none && allowAutoFallback && config.autoFallbackToBLE)
            diagnostics.log("快传停止（已完成 \(doneCount) 条，剩余 \(remaining.count) 条，回退蓝牙 \(fallback ? "是" : "否")）")

            if stopReq == .userRequestedBLEFallback {
                let phase = V20WiFiSyncPhase.fallingBackToBLE(
                    reason: "已关闭热点并切换至蓝牙同步。",
                    remainingSessionIds: remaining,
                    completedCount: doneCount
                )
                emit(phase)
                return phase
            }
            if stopReq == .userCancelled {
                let phase = V20WiFiSyncPhase.failed(
                    reason: "已取消 Wi-Fi 快传并尝试关闭设备热点（已完成 \(doneCount) 条，机身原文件完好保留）。",
                    canFallbackToBLE: !remaining.isEmpty,
                    remainingSessionIds: remaining,
                    completedCount: doneCount
                )
                emit(phase)
                return phase
            }
            if allowAutoFallback && config.autoFallbackToBLE {
                let phase = V20WiFiSyncPhase.fallingBackToBLE(
                    reason: reason,
                    remainingSessionIds: remaining,
                    completedCount: doneCount
                )
                emit(phase)
                return phase
            }
            let phase = V20WiFiSyncPhase.failed(
                reason: reason,
                canFallbackToBLE: true,
                remainingSessionIds: remaining,
                completedCount: doneCount
            )
            emit(phase)
            return phase
        }

        // Step 1: Ensure BLE V20 authentication & session context
        emit(.bleAuthenticating)
        let context: V20WiFiBleSessionContext
        do {
            try checkStopNotRequested()
            context = try await bleBridge.prepareAuthenticatedContext()
            tracker.setCipher(context.wifiUseAES ? V20WiFiCipherAlgorithm.aes256GCM.rawValue : V20WiFiCipherAlgorithm.chacha20Poly1305.rawValue)
        } catch {
            return await finishWithError(
                reason: "BLE 鉴权未就绪：\(V20Redactor.scrubErrorMessage(String(describing: error)))",
                allowAutoFallback: false
            )
        }

        // Record pre-hotspot IPv4 on selected Wi-Fi interface before opening SoftAP
        let initialInterface = V20WiFiInterfaceSelector.selectBindInterface(
            from: networkMonitor.snapshotInterfaces(),
            preferredInterface: config.interfaceName,
            excludedWiredInterfaces: config.excludedWiredInterfaces
        )
        let previousIP = initialInterface?.ipv4Address

        // Step 2: Send BLE cmd 10 OpenWiFiReq (isOTA = false)
        emit(.openingHotspot)
        let openRsp: V20BleOpenWiFiResponse
        do {
            try checkStopNotRequested()
            openRsp = try await bleBridge.sendOpenWiFi(isOTA: false, hotspotPassword: nil)
        } catch {
            return await finishWithError(
                reason: "发送 BLE 开启热点指令（cmd 10）失败：\(V20Redactor.scrubErrorMessage(String(describing: error)))",
                allowAutoFallback: true
            )
        }

        guard openRsp.status.isSuccess else {
            return await finishWithError(
                reason: "设备拒绝开启 Wi-Fi 热点（status=\(openRsp.rawStatus)：\(openRsp.status.description)）。",
                allowAutoFallback: true
            )
        }

        stateLock.withLock { hotspotOpened = true }
        diagnostics.log("设备已同意开启 Wi-Fi 热点（status=0），等待 Mac 切入热点…")

        // Derive hotspot SSID & password + Wi-Fi AEAD cipher reusing BLE 0xFE12 key material & 882 shared seq
        let hotspot: V20HotspotCredentials
        let wifiCipher: V20WiFiSessionCipher
        do {
            hotspot = try V20WiFiBleCodec.deriveHotspotCredentials(
                serialNumber: context.serialNumber,
                model: context.model,
                protocolVersion: context.protocolVersion,
                dynamicPassword: openRsp.dynamicPassword
            )
            wifiCipher = try context.makeWiFiCipher()
            stateLock.withLock { activeCipher = wifiCipher }
            tracker.setCipher(wifiCipher.preferredAlgorithm.rawValue)
        } catch {
            return await finishWithError(
                reason: "初始化 Wi-Fi 热点参数或加密会话失败：\(V20Redactor.scrubErrorMessage(String(describing: error)))",
                allowAutoFallback: true
            )
        }

        // Step 3: Scheme B — Guide user to join NotePin S SoftAP while monitoring Wi-Fi interface & binding <ip>:8081
        emit(.waitingForWiFiJoin(
            ssid: hotspot.ssid,
            password: hotspot.password,
            passwordSource: hotspot.passwordSource,
            interfaceName: config.interfaceName,
            port: config.port
        ))

        let waitResult: Result<(server: V20WiFiWebSocketServer, peerIP: String), Error> = await runBlocking { [weak self] in
            guard let self else { throw CancellationError() }
            return try self.waitForHotspotAndAcceptDevice(
                hotspot: hotspot,
                previousIP: previousIP,
                networkMonitor: networkMonitor,
                config: config,
                onPhaseChange: onPhaseChange
            )
        }

        let acceptedServer: V20WiFiWebSocketServer
        let peerIP: String
        switch waitResult {
        case .success(let pair):
            acceptedServer = pair.server
            peerIP = pair.peerIP
            diagnostics.log("NotePin S 已连入本地服务，开始加密握手…")
        case .failure(let error):
            diagnostics.log("等待设备连入失败：\(V20WiFiSyncDiagnostics.failureLabel(error))")
            return await finishWithError(
                reason: V20Redactor.scrubErrorMessage(String(describing: error)),
                allowAutoFallback: true
            )
        }

        // Step 4..6: Wi-Fi Handshake -> FileList -> Incremental/Single Pull -> E2EE Decrypt & Atomic Save
        emit(.wifiHandshaking(peerIP: peerIP, cipherAlgorithm: tracker.cipherAlgorithm()))

        let sessionOutcome: Result<TransferRunResult, Error> = await runBlocking { [weak self] in
            guard let self else { throw CancellationError() }
            return try self.runEncryptedWiFiTransfer(
                server: acceptedServer,
                cipher: wifiCipher,
                context: context,
                target: target,
                recordingStore: recordingStore,
                config: config,
                onPlannedSessions: { ids in
                    tracker.setPlanned(ids)
                },
                onSkippedCount: { skipped in
                    tracker.setSkipped(skipped)
                },
                onFileCompleted: { sid, fileName, bytes in
                    tracker.recordCompleted(sid: sid, fileName: fileName, bytes: bytes)
                    onFileSynced?(sid, fileName)
                },
                onProgress: { progress in
                    tracker.setCipher(progress.cipherAlgorithm)
                    onPhaseChange(.syncing(progress))
                },
                onStartTimer: { start in
                    tracker.setStart(start)
                }
            )
        }

        switch sessionOutcome {
        case .success(let transferResult):
            emit(.closingHotspot)
            diagnostics.log("传输阶段完成：成功 \(transferResult.syncedCount) 条，失败 \(transferResult.failedCount) 条，共 \(transferResult.totalBytes) B，开始关闭热点…")
            let (wifiClosed, bleClosed) = await closeHotspotBestEffort(bleBridge: bleBridge, reason: "sync_complete")
            let elapsed = max(0.001, Date().timeIntervalSince(tracker.startDate()))
            let avgSpeed = transferResult.totalBytes > 0 ? Double(transferResult.totalBytes) / elapsed : 0
            let summary = V20WiFiSyncSummary(
                syncedCount: transferResult.syncedCount,
                skippedAlreadySyncedCount: transferResult.skippedCount,
                failedCount: transferResult.failedCount,
                totalBytesTransferred: transferResult.totalBytes,
                elapsedSeconds: elapsed,
                averageBytesPerSec: avgSpeed,
                cipherAlgorithm: transferResult.cipherAlgorithm,
                hotspotClosedViaWiFi: wifiClosed,
                hotspotClosedViaBLE: bleClosed,
                savedFileNames: transferResult.savedFileNames
            )
            let completedPhase = V20WiFiSyncPhase.completed(summary)
            emit(completedPhase)
            return completedPhase

        case .failure(let error):
            diagnostics.log("传输阶段异常终止：\(V20WiFiSyncDiagnostics.failureLabel(error))")
            return await finishWithError(
                reason: V20Redactor.scrubErrorMessage(String(describing: error)),
                allowAutoFallback: true
            )
        }
    }

    // MARK: - Blocking Socket & Protocol Execution (Runs strictly off MainActor on ioQueue)

    private struct TransferRunResult: Sendable {
        let syncedCount: Int
        let skippedCount: Int
        let failedCount: Int
        let totalBytes: Int
        let cipherAlgorithm: String
        let savedFileNames: [String]
    }

    private func waitForHotspotAndAcceptDevice(
        hotspot: V20HotspotCredentials,
        previousIP: String?,
        networkMonitor: V20WiFiNetworkMonitor,
        config: V20WiFiSyncConfiguration,
        onPhaseChange: @Sendable (V20WiFiSyncPhase) -> Void
    ) throws -> (server: V20WiFiWebSocketServer, peerIP: String) {
        let deadline = Date().addingTimeInterval(config.wifiJoinTimeoutSeconds)
        var currentServer: V20WiFiWebSocketServer? = nil
        var currentBoundIP: String? = nil

        while true {
            try checkStopNotRequested()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw V20WiFiSafetyError.socketFailure(
                    "等待切入热点「\(hotspot.ssid)」并接收 NotePin S 连接超时（\(Int(config.wifiJoinTimeoutSeconds)) 秒）。"
                )
            }

            if let loopbackIP = networkMonitor.loopbackBindIP {
                if currentServer == nil {
                    let portToUse = networkMonitor.loopbackBindPort ?? config.port
                    let srv = V20WiFiWebSocketServer(bindIP: loopbackIP, port: portToUse, bindInterfaceName: nil)
                    try srv.start()
                    stateLock.withLock { activeServer = srv }
                    currentServer = srv
                    currentBoundIP = loopbackIP
                    networkMonitor.notifyListening(ip: loopbackIP, port: srv.boundPort)
                    onPhaseChange(.listeningForDevice(
                        ssid: hotspot.ssid,
                        password: hotspot.password,
                        localIP: loopbackIP,
                        port: srv.boundPort,
                        interfaceName: config.interfaceName
                    ))
                }
            } else {
                let snap = networkMonitor.snapshotInterfaces()
                let changed = V20WiFiInterfaceSelector.selectBindInterface(
                    from: snap,
                    preferredInterface: config.interfaceName,
                    excludedWiredInterfaces: config.excludedWiredInterfaces,
                    previousIPv4: previousIP,
                    requireIPChange: true
                )
                let anyValid = V20WiFiInterfaceSelector.selectBindInterface(
                    from: snap,
                    preferredInterface: config.interfaceName,
                    excludedWiredInterfaces: config.excludedWiredInterfaces,
                    previousIPv4: previousIP,
                    requireIPChange: false
                )
                let chosen = changed ?? anyValid
                if let iface = chosen, iface.ipv4Address != currentBoundIP {
                    currentServer?.stop()
                    let srv = V20WiFiWebSocketServer(bindIP: iface.ipv4Address, port: config.port, bindInterfaceName: iface.name)
                    try srv.start()
                    stateLock.withLock { activeServer = srv }
                    currentServer = srv
                    currentBoundIP = iface.ipv4Address
                    networkMonitor.notifyListening(ip: iface.ipv4Address, port: srv.boundPort)
                    onPhaseChange(.listeningForDevice(
                        ssid: hotspot.ssid,
                        password: hotspot.password,
                        localIP: iface.ipv4Address,
                        port: srv.boundPort,
                        interfaceName: iface.name
                    ))
                }
            }

            if let srv = currentServer {
                do {
                    if let peerIP = try srv.tryAcceptClient(timeoutSeconds: min(0.25, remaining)) {
                        return (srv, peerIP)
                    }
                } catch {
                    try checkStopNotRequested()
                    throw error
                }
            } else {
                Thread.sleep(forTimeInterval: min(0.2, max(0.02, remaining)))
            }
        }
    }

    private func runEncryptedWiFiTransfer(
        server: V20WiFiWebSocketServer,
        cipher: V20WiFiSessionCipher,
        context: V20WiFiBleSessionContext,
        target: V20WiFiSyncTarget,
        recordingStore: RecordingSyncStore,
        config: V20WiFiSyncConfiguration,
        onPlannedSessions: ([UInt32]) -> Void,
        onSkippedCount: (Int) -> Void,
        onFileCompleted: (UInt32, String, Int) -> Void,
        onProgress: (V20WiFiSyncProgress) -> Void,
        onStartTimer: (Date) -> Void
    ) throws -> TransferRunResult {
        var observedAlgo = cipher.preferredAlgorithm.rawValue
        var negotiatedPDUVersion: UInt8 = 1
        var lastKeepaliveAt = Date()
        // Scoped to this WebSocket, not to an individual file. The reply may
        // arrive after a file boundary, interleaved with the next stream.
        var awaitingExtensionReply = false

        func sendGuardedPDU(_ pduData: Data) throws {
            try checkStopNotRequested()
            let sealed = try cipher.seal(pduData)
            try server.sendBinary(sealed)
        }

        func receiveNextPDU(timeout: TimeInterval) throws -> V20WiFiPDU {
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                try checkStopNotRequested()
                let rem = deadline.timeIntervalSinceNow
                guard rem > 0 else {
                    throw V20WiFiSafetyError.socketFailure("等待设备 Wi-Fi 协议响应超时（\(Int(timeout)) 秒）")
                }
                let raw = try server.receiveBinary(timeoutSeconds: rem)
                let decrypted = try cipher.open(raw)
                if let algo = decrypted.algorithm {
                    observedAlgo = algo.rawValue
                }
                let pdu = try V20WiFiPDU.decode(decrypted.pduData)

                if pdu.type == V20WiFiCommand.heartbeat {
                    let pong = try V20WiFiPDUCodec.encodeHeartbeatPong(
                        pduVersion: negotiatedPDUVersion,
                        stage: .pullOne
                    )
                    try sendGuardedPDU(pong)
                    lastKeepaliveAt = Date()
                    continue
                }
                if pdu.type == V20WiFiCommand.extendExitTime {
                    awaitingExtensionReply = false
                    continue
                }
                if pdu.type == V20WiFiCommand.tips {
                    continue
                }
                if pdu.type == V20WiFiCommand.wifiClose {
                    let notice = try? V20WiFiPDUCodec.decodeWifiCloseNotice(pdu)
                    diagnostics.log("设备关闭热点（status=\(notice?.status ?? -1)）")
                    throw V20WiFiSafetyError.webSocketProtocolError(
                        "设备主动关闭了 Wi-Fi 热点（status=\(notice?.status ?? -1)\(notice?.reason.map { ", \($0)" } ?? "")）。"
                    )
                }
                if pdu.type == V20WiFiCommand.universalErr {
                    let err = try V20WiFiPDUCodec.decodeUniversalError(pdu)
                    let fields = "cmd=\(err.cmd.map(String.init) ?? "?"), status=\(err.status.map(String.init) ?? "?")"
                    if err.isBenign {
                        awaitingExtensionReply = false
                        continue
                    }
                    // Some devices reply to the optional ExtendExitTime with
                    // type 0 and no numeric status. This does not acknowledge
                    // any file data. Keep the original receive deadline and
                    // require the normal chunks, integrity checks and save.
                    if awaitingExtensionReply, err.cmd == Int(V20WiFiCommand.extendExitTime), err.status == nil {
                        awaitingExtensionReply = false
                        diagnostics.log("热点续期回复（\(fields)），继续等待文件数据")
                        continue
                    }
                    diagnostics.log("设备返回通用错误（\(fields)）")
                    throw V20WiFiSafetyError.webSocketProtocolError(
                        "设备返回通用错误（\(fields)）。"
                    )
                }
                return pdu
            }
        }

        // 1. SayHello (type 2)
        let helloPDU = try receiveNextPDU(timeout: config.ioTimeoutSeconds)
        guard helloPDU.type == V20WiFiCommand.sayHello else {
            throw V20WiFiSafetyError.malformedFrame("预期设备首包 SayHello(type=2)，实际收到 type=\(helloPDU.type)")
        }
        let hello = try V20WiFiPDUCodec.decodeSayHello(helloPDU)
        negotiatedPDUVersion = hello.pduVersion
        stateLock.withLock { activePDUVersion = negotiatedPDUVersion }

        // 2. HandshakeRequest (type 1) -> HandshakeResponse (type 1)
        let hsReq = try V20WiFiPDUCodec.encodeHandshakeRequest(
            bindToken32: context.bindToken32,
            pduVersion: negotiatedPDUVersion,
            stage: .pullOne
        )
        try sendGuardedPDU(hsReq)
        let hsPDU = try receiveNextPDU(timeout: config.ioTimeoutSeconds)
        let hsRsp = try V20WiFiPDUCodec.decodeHandshakeResponse(hsPDU)
        guard hsRsp.succeeded else {
            throw V20WiFiSafetyError.handshakeRefused(status: hsRsp.status)
        }

        // 3. GetFileList (type 11) with pagination
        var allFiles: [V20WiFiFileEntry] = []
        var seenIds = Set<UInt32>()
        var expectedTotal: Int? = nil
        var nextStart: UInt32 = 0

        for _ in 0..<64 {
            let listReq = try V20WiFiPDUCodec.encodeGetFileList(
                startSessionId: nextStart,
                single: false,
                pduVersion: negotiatedPDUVersion,
                stage: .pullOne
            )
            try sendGuardedPDU(listReq)
            let listPDU = try receiveNextPDU(timeout: config.ioTimeoutSeconds)
            let page = try V20WiFiPDUCodec.decodeFileListPage(listPDU)
            if expectedTotal == nil {
                expectedTotal = page.totalCount
            }
            for entry in page.entries where seenIds.insert(entry.sessionId).inserted {
                allFiles.append(entry)
            }
            if page.entries.isEmpty || allFiles.count >= (expectedTotal ?? 0) {
                break
            }
            if let lastId = page.entries.last?.sessionId {
                nextStart = lastId
            } else {
                break
            }
        }

        // Reconcile against shared RecordingSyncStore (sorted newest-first to match BLE)
        recordingStore.reloadIndex()
        let sortedFiles = allFiles.sorted { $0.sessionId > $1.sessionId }
        let pullList: [V20WiFiFileEntry]
        let skippedCount: Int

        switch target {
        case .allUnsynced:
            let unsynced = sortedFiles.filter { !recordingStore.isSynced(sessionId: $0.sessionId) }
            skippedCount = sortedFiles.count - unsynced.count
            pullList = unsynced
        case .single(let sid):
            skippedCount = 0
            if let match = sortedFiles.first(where: { $0.sessionId == sid }) {
                pullList = [match]
            } else {
                throw V20WiFiSafetyError.malformedFrame("设备 Wi-Fi 列表中未找到目标录音（sessionId=\(sid)）。")
            }
        }

        onPlannedSessions(pullList.map(\.sessionId))
        onSkippedCount(skippedCount)

        let transferStart = Date()
        onStartTimer(transferStart)

        guard !pullList.isEmpty else {
            return TransferRunResult(
                syncedCount: 0,
                skippedCount: skippedCount,
                failedCount: 0,
                totalBytes: 0,
                cipherAlgorithm: observedAlgo,
                savedFileNames: []
            )
        }

        // 4. Pull each file sequentially via FileSyncRequest (12) -> FileSyncStatus (12) -> FileSyncContent (13) -> FileSyncStop (15)
        //    - Per-file attempts with RESUME: a retry re-sends FileSyncRequest from the contiguous
        //      received offset on the SAME WebSocket, recovering device-busy refusals and idle stalls
        //      without touching already-saved previous files.
        //    - FileSyncStatus is validated against the ACTIVE sessionId so a stale status echo from
        //      the previous file can no longer corrupt the next file's expected size.
        //    - A short inter-file pause lets the firmware finish tearing down the previous stream.
        let batchTotalExpectedBytes = pullList.reduce(0) { $0 + Int($1.size) }
        var batchReceivedBytes = 0
        var completedCount = 0
        var failedCount = 0
        var savedFileNames: [String] = []
        let maxAttempts = max(1, config.maxAttemptsPerFile)

        // Sliding window for real-time speed estimation
        var speedSamples: [(time: Date, bytes: Int)] = [(transferStart, 0)]

        func computeInstantSpeed(now: Date, currentBytes: Int) -> Double {
            speedSamples.append((now, currentBytes))
            let cutoff = now.addingTimeInterval(-1.0)
            while speedSamples.count > 2 && speedSamples[1].time < cutoff {
                speedSamples.removeFirst()
            }
            guard let oldest = speedSamples.first else { return 0 }
            let dt = now.timeIntervalSince(oldest.time)
            guard dt >= 0.05 else {
                let totalDt = max(0.05, now.timeIntervalSince(transferStart))
                return Double(currentBytes) / totalDt
            }
            return Double(max(0, currentBytes - oldest.bytes)) / dt
        }

        func emitBatchProgress(currentSessionId: UInt32, currentFileReceived: Int, currentFileTotal: Int) {
            let now = Date()
            let elapsed = max(0.001, now.timeIntervalSince(transferStart))
            onProgress(V20WiFiSyncProgress(
                currentSessionId: currentSessionId,
                currentFileReceivedBytes: currentFileReceived,
                currentFileTotalBytes: currentFileTotal,
                totalReceivedBytes: batchReceivedBytes,
                totalExpectedBytes: max(batchTotalExpectedBytes, batchReceivedBytes),
                completedCount: completedCount,
                totalCount: pullList.count,
                speedBytesPerSec: computeInstantSpeed(now: now, currentBytes: batchReceivedBytes),
                averageBytesPerSec: Double(batchReceivedBytes) / elapsed,
                elapsedSeconds: elapsed,
                cipherAlgorithm: observedAlgo
            ))
        }

        for (fileIndex, entry) in pullList.enumerated() {
            try checkStopNotRequested()

            let fileLabel = "第 \(fileIndex + 1)/\(pullList.count) 条"
            var assembler = V20WiFiFileAssembler(sessionId: entry.sessionId, expectedTotalSize: Int(entry.size))
            var expectedFileSize = Int(entry.size)
            var fileReceived = 0
            var fileDone = false
            var fileFailed = false
            var attempt = 0

            while !fileDone {
                attempt += 1
                let resumeOffset = assembler.contiguousReceivedBytes
                diagnostics.log("请求文件 \(fileLabel)（第 \(attempt) 次尝试，续传偏移 \(resumeOffset)/\(expectedFileSize) B）")
                do {
                    var lastProgressEmit = Date.distantPast
                    let syncReq = try V20WiFiPDUCodec.encodeFileSyncRequest(
                        sessionId: entry.sessionId,
                        scene: entry.scene,
                        startOffset: UInt64(resumeOffset),
                        endOffset: UInt64(max(expectedFileSize, resumeOffset)),
                        pduVersion: negotiatedPDUVersion,
                        stage: .pullOne
                    )
                    try sendGuardedPDU(syncReq)

                    var innerDone = false
                    while !innerDone {
                        try checkStopNotRequested()
                        let now = Date()
                        if now.timeIntervalSince(lastKeepaliveAt) >= config.keepaliveIntervalSeconds {
                            let keepalive = try V20WiFiPDUCodec.encodeExtendExitTime(
                                pduVersion: negotiatedPDUVersion,
                                stage: .pullOne
                            )
                            try sendGuardedPDU(keepalive)
                            awaitingExtensionReply = true
                            diagnostics.log("已发送热点续期请求（cmd=16，\(fileLabel)，已收 \(fileReceived) B）")
                            lastKeepaliveAt = now
                        }

                        let pdu = try receiveNextPDU(timeout: config.ioTimeoutSeconds)
                        if pdu.type == V20WiFiCommand.fileSync {
                            let statusRsp = try V20WiFiPDUCodec.decodeFileSyncStatus(pdu)
                            guard statusRsp.sessionId == entry.sessionId else {
                                // Stale status echo from the previous file: must NOT touch
                                // this file's expected size or assembler.
                                diagnostics.log("忽略上一文件的残留 FileSyncStatus（当前为\(fileLabel)）")
                                continue
                            }
                            guard statusRsp.succeeded else {
                                throw V20WiFiSafetyError.fileSyncRefused(status: statusRsp.status)
                            }
                            if statusRsp.totalSize > 0, statusRsp.totalSize <= UInt64(Int.max) {
                                let declared = Int(statusRsp.totalSize)
                                if declared != expectedFileSize {
                                    diagnostics.log("设备声明文件大小 \(declared) B（列表预期 \(expectedFileSize) B），以设备为准")
                                    expectedFileSize = declared
                                }
                                if assembler.expectedTotalSize != expectedFileSize && assembler.uniqueReceivedBytes == 0 {
                                    assembler = V20WiFiFileAssembler(sessionId: entry.sessionId, expectedTotalSize: expectedFileSize)
                                }
                            }
                            continue
                        }
                        guard pdu.type == V20WiFiCommand.fileSyncContent else { continue }
                        let chunk = try V20WiFiPDUCodec.decodeFileSyncContent(pdu)
                        if chunk.sessionId != entry.sessionId {
                            diagnostics.log("忽略其他会话的分片（当前为\(fileLabel)）")
                            continue
                        }

                        let prevUnique = assembler.uniqueReceivedBytes
                        try assembler.append(chunk)
                        let delta = max(0, assembler.uniqueReceivedBytes - prevUnique)
                        fileReceived += delta
                        batchReceivedBytes += delta

                        let tickNow = Date()
                        let finishedNow = chunk.isLast || (expectedFileSize > 0 && fileReceived >= expectedFileSize)
                        if finishedNow || tickNow.timeIntervalSince(lastProgressEmit) >= 0.12 {
                            emitBatchProgress(
                                currentSessionId: entry.sessionId,
                                currentFileReceived: fileReceived,
                                currentFileTotal: expectedFileSize
                            )
                            lastProgressEmit = tickNow
                        }

                        if finishedNow {
                            innerDone = true
                        }
                    }
                    fileDone = true
                } catch {
                    let scrubbed = V20WiFiSyncDiagnostics.failureLabel(error)
                    let retryable = (error as? V20WiFiSafetyError)?.isRetryableTransferError ?? false
                    guard retryable, attempt < maxAttempts else {
                        if retryable {
                            // Retries exhausted for THIS file only: record the failure and move on,
                            // keeping every previously saved file intact.
                            diagnostics.log("\(fileLabel) 重试 \(maxAttempts) 次仍失败（\(scrubbed)），跳过该条继续后续文件")
                            failedCount += 1
                            fileFailed = true
                            fileDone = true
                            break
                        }
                        diagnostics.log("\(fileLabel) 遇到不可恢复错误（已收 \(fileReceived)/\(expectedFileSize) B）：\(scrubbed)")
                        throw error
                    }
                    let backoff = config.retryBackoffSeconds * Double(attempt)
                    diagnostics.log("\(fileLabel) 第 \(attempt) 次尝试失败（\(scrubbed)），\(String(format: "%.1f", backoff))s 后按偏移 \(assembler.contiguousReceivedBytes) B 续传重试")
                    Thread.sleep(forTimeInterval: backoff)
                }
            }

            guard !fileFailed else { continue }
            guard assembler.uniqueReceivedBytes > 0 else {
                // Defensive: nothing received but not marked failed (cannot happen for size>0 files).
                failedCount += 1
                continue
            }

            // Polite FileSyncStop (type 15) after each file
            if let stopPDU = try? V20WiFiPDUCodec.encodeFileSyncStop(
                sessionId: entry.sessionId,
                scene: entry.scene,
                pduVersion: negotiatedPDUVersion,
                stage: .pullOne
            ) {
                try? sendGuardedPDU(stopPDU)
            }

            let rawEncrypted: Data
            do {
                rawEncrypted = try assembler.finalize()
            } catch {
                // Reassembly gap on a "completed" file: treat as retryable failure and skip the file.
                let scrubbed = V20WiFiSyncDiagnostics.failureLabel(error)
                diagnostics.log("\(fileLabel) 分片重组失败：\(scrubbed)")
                failedCount += 1
                continue
            }
            let bleEquivalentEntry = V20BleFileEntry(
                sessionId: entry.sessionId,
                size: UInt32(rawEncrypted.count),
                scene: UInt8(truncatingIfNeeded: entry.scene),
                attribute: 0
            )
            do {
                let savedRecord = try recordingStore.saveDecryptedRecording(
                    entry: bleEquivalentEntry,
                    rawEncryptedAudio: rawEncrypted,
                    privateKey: context.privateKey,
                    defaultChannels: context.channels
                )
                completedCount += 1
                savedFileNames.append(savedRecord.fileName)
                diagnostics.log("\(fileLabel) 已解密并原子落盘（\(rawEncrypted.count) B）")
                onFileCompleted(entry.sessionId, savedRecord.fileName, rawEncrypted.count)
            } catch {
                diagnostics.log("\(fileLabel) 解密/落盘失败：\(V20WiFiSyncDiagnostics.failureLabel(error))")
                failedCount += 1
                continue
            }

            emitBatchProgress(
                currentSessionId: entry.sessionId,
                currentFileReceived: expectedFileSize,
                currentFileTotal: expectedFileSize
            )

            // Inter-file politeness pause so the firmware can finish tearing down the previous stream.
            if fileIndex < pullList.count - 1 {
                Thread.sleep(forTimeInterval: config.interFileDelaySeconds)
            }
        }

        return TransferRunResult(
            syncedCount: completedCount,
            skippedCount: skippedCount,
            failedCount: failedCount,
            totalBytes: batchReceivedBytes,
            cipherAlgorithm: observedAlgo,
            savedFileNames: savedFileNames
        )
    }

    // MARK: - Hotspot Teardown & Concurrency Helpers

    private func resetRunState() {
        stateLock.withLock {
            stopRequest = .none
            activeServer = nil
            activeCipher = nil
            activePDUVersion = 1
            hotspotOpened = false
            wifiCloseSent = false
            bleCloseSent = false
        }
    }

    private func currentStopRequest() -> StopRequest {
        stateLock.withLock { stopRequest }
    }

    private func checkStopNotRequested() throws {
        if Task.isCancelled || currentStopRequest() != .none {
            throw CancellationError()
        }
    }

    private func sendWiFiCloseBestEffort(reason: String) -> Bool {
        let snapshot: (server: V20WiFiWebSocketServer?, cipher: V20WiFiSessionCipher?, pduVer: UInt8, alreadySent: Bool) = stateLock.withLock {
            let s = (activeServer, activeCipher, activePDUVersion, wifiCloseSent)
            if activeServer?.hasActiveClient == true && activeCipher != nil && !wifiCloseSent {
                wifiCloseSent = true
            }
            return s
        }
        guard !snapshot.alreadySent,
              let server = snapshot.server,
              server.hasActiveClient,
              let cipher = snapshot.cipher else {
            return snapshot.alreadySent
        }
        do {
            let closePDU = try V20WiFiPDUCodec.encodeWifiClose(
                status: 0,
                reason: reason,
                pduVersion: snapshot.pduVer,
                stage: .pullOne
            )
            let sealed = try cipher.seal(closePDU)
            try server.sendBinary(sealed)
            return true
        } catch {
            return false
        }
    }

    private func stopActiveServer() {
        let srv: V20WiFiWebSocketServer? = stateLock.withLock {
            let s = activeServer
            activeServer = nil
            return s
        }
        srv?.stop()
    }

    private func closeHotspotBestEffort(bleBridge: V20WiFiBleBridge, reason: String) async -> (wifiCloseSent: Bool, bleCloseSent: Bool) {
        let wifiSent = sendWiFiCloseBestEffort(reason: reason)
        if wifiSent {
            // Brief grace pause so the encrypted WifiClose (type 4) frame flushes cleanly before TCP close
            try? await Task.sleep(for: .milliseconds(60))
        }
        stopActiveServer()

        let needBleClose: Bool = stateLock.withLock { hotspotOpened && !bleCloseSent }
        var bleSent = stateLock.withLock { bleCloseSent }
        if needBleClose {
            let sent = await bleBridge.sendCloseWiFi()
            if sent {
                stateLock.withLock { bleCloseSent = true }
                bleSent = true
            }
        }
        return (wifiSent, bleSent)
    }

    private func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async -> Result<T, Error> {
        await withCheckedContinuation { cont in
            ioQueue.async {
                do {
                    let value = try work()
                    cont.resume(returning: .success(value))
                } catch {
                    cont.resume(returning: .failure(error))
                }
            }
        }
    }
}
