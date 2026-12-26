// SPDX-License-Identifier: MPL-2.0
import AppKit
import CoreBluetooth
import Security
import SwiftUI
import LinkModel

private enum BleAsyncError: Error, CustomStringConvertible {
    case notConnected
    case missingCharacteristics
    case timeout(String)
    case transferFailed(String)
    case disconnected

    var description: String {
        switch self {
        case .notConnected: return "蓝牙尚未连接。"
        case .missingCharacteristics: return "未发现 Plaud 0x1910 主服务或 0x2BB0/0x2BB1 特征。"
        case .timeout(let label): return "\(label)超时，请靠近设备后重试。"
        case .transferFailed(let detail): return detail
        case .disconnected: return "蓝牙连接已断开。"
        }
    }
}

@MainActor
final class Bluetooth: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    enum Mode { case standard, localRecordings, movement, visibility }

    var onRecordingSynced: ((URL) -> Void)?
    var onExportDirectoryChanged: ((URL) -> Void)?

    @Published private(set) var mode: Mode = .standard
    @Published private(set) var visibility: VisibilityTrial.State = .ready
    private var comparison = VisibilityTrial()
    @Published private(set) var movement: MotionSession.State = .ready
    private var motion = MotionSession()
    var movementSummary: MotionTrial.Summary? { motion.summary }

    @Published private(set) var session = Session()
    @Published private(set) var inspection = GattInspection()
    @Published private(set) var syncState = V20SyncStateMachine()
    @Published private(set) var wifiPhase: V20WiFiSyncPhase = .idle
    @Published var selectedWiFiInterface: String
    @Published private(set) var availableWiFiInterfaces: [String]
    @Published var autoFallbackToBLE: Bool = true
    @Published private(set) var credentialSummary: V20CredentialSummary?
    @Published private(set) var credentialErrorMessage: String?
    @Published private(set) var exportDirectory: URL
    @Published var autoSyncEnabled: Bool {
        didSet {
            recordingStore.autoSyncEnabled = autoSyncEnabled
        }
    }
    /// When auto-sync triggers after connect, launch Wi-Fi Fast Transfer first (default)
    /// instead of immediately streaming audio over slow BLE. BLE stays as manual fallback.
    @Published var preferWiFiOnAutoSync: Bool {
        didSet {
            recordingStore.preferWiFiOnAutoSync = preferWiFiOnAutoSync
        }
    }
    /// Sanitized diagnostics of the last Wi-Fi Fast Transfer run (surfaced in the card UI).
    @Published private(set) var wifiDiagnostics: [V20WiFiDiagnosticEntry] = []

    var isWiFiBusy: Bool { wifiPhase.isActive }

    // Keep all scan callbacks, publishing a coherent snapshot once per second.
    private var collecting: Session?
    @Published private(set) var authorization: CBManagerAuthorization = .notDetermined
    @Published private(set) var radio: CBManagerState?

    private let credentialStore: V20CredentialStore
    private let credentialImporter: V20CredentialImporter
    var canImportCredentials: Bool { credentialImporter.canImport }
    private var deviceWorkspaceOpened = false
    private let recordingStore: RecordingSyncStore

    private var central: CBCentralManager?
    private var peripherals = [UUID: CBPeripheral]()
    private var activePeripheral: CBPeripheral?
    private var notifyChar2BB0: CBCharacteristic?
    private var writeChar2BB1: CBCharacteristic?
    private var pendingCharServices = 0
    private var timer: Task<Void, Never>?

    // V20 active encrypted BLE session state
    private var v20Cipher: V20SessionCipher?
    private var v20PrivateKey: SecKey?
    private var v20ProtocolVersion: Int = 20
    private var v20Channels: Int = 1
    private var v20WifiUseAES: Bool = false
    private var v20SerialNumber: String?
    private var v20DeviceModel: PlaudDeviceModel = .notePinS
    private var v20BindToken32: String?
    private var v20SupportsWiFi = false
    private var autoSyncTriggeredForConnection = false
    private var v20Task: Task<Void, Never>?

    // V20 Wi-Fi Fast Transfer engine & seamless BLE fallback state
    private var wifiEngine: V20WiFiSyncEngine?
    private var wifiTask: Task<Void, Never>?
    private var pendingBLEFallbackSessionIds: [UInt32] = []
    private var fallbackScanTask: Task<Void, Never>?

    // Async bridge queues & single-slot continuations (always on @MainActor)
    private var rxQueue: [Data] = []
    private var rxWaiter: CheckedContinuation<Data, Error>?
    private var notifyWaiter: CheckedContinuation<Void, Error>?
    private var writeWaiter: CheckedContinuation<Void, Error>?

    private static let plaudServiceCBUUID = CBUUID(string: "00001910-0000-1000-8000-00805f9b34fb")
    private static let plaudNotifyCBUUID = CBUUID(string: "00002BB0-0000-1000-8000-00805f9b34fb")
    private static let plaudWriteCBUUID = CBUUID(string: "00002BB1-0000-1000-8000-00805f9b34fb")
    private static let batteryServiceCBUUID = CBUUID(string: "0000180F-0000-1000-8000-00805f9b34fb")
    private static let batteryLevelCBUUID = CBUUID(string: "00002A19-0000-1000-8000-00805f9b34fb")

    init(
        credentialStore: V20CredentialStore = V20CredentialStore(),
        credentialImporter: V20CredentialImporter = V20CredentialImporter(),
        recordingStore: RecordingSyncStore? = nil
    ) {
        let recordingStore = recordingStore ?? RecordingSyncStore(loadIndexOnInit: credentialImporter.canImport)
        self.credentialStore = credentialStore
        self.credentialImporter = credentialImporter
        self.recordingStore = recordingStore
        self.exportDirectory = recordingStore.exportDirectory
        self.autoSyncEnabled = recordingStore.autoSyncEnabled
        self.preferWiFiOnAutoSync = recordingStore.preferWiFiOnAutoSync
        self.selectedWiFiInterface = ""
        self.availableWiFiInterfaces = []
        super.init()
        if canImportCredentials {
            openDeviceWorkspace()
        } else {
            mode = .localRecordings
        }
    }

    private func openDeviceWorkspace() {
        guard !deviceWorkspaceOpened else { return }
        deviceWorkspaceOpened = true
        authorization = CBManager.authorization
        refreshAvailableWiFiInterfaces()
        reloadCredentialSummary()
    }

    func refreshAvailableWiFiInterfaces() {
        let defaultIface = V20WiFiInterfaceSelector.defaultWiFiInterfaceName()
        let list = V20WiFiInterfaceSelector.selectableInterfaceNames(defaultInterface: defaultIface)
        availableWiFiInterfaces = list
        if !list.contains(selectedWiFiInterface) {
            selectedWiFiInterface = defaultIface
        }
    }

    var permission: String {
        switch authorization {
        case .allowedAlways: "已允许"
        case .denied: "已拒绝"
        case .restricted: "受系统限制"
        case .notDetermined: "待询问"
        @unknown default: "未知"
        }
    }

    var radioLabel: String {
        switch radio {
        case .poweredOn: "已开启"
        case .poweredOff: "已关闭"
        case .resetting: "重置中"
        case .unauthorized: "未授权"
        case .unsupported: "不支持 BLE"
        case .none: "待检查"
        default: "状态未知"
        }
    }

    func refreshPermission() {
        authorization = CBManager.authorization
        if authorization == .denied || authorization == .restricted {
            invalidate("请检查「系统设置 → 隐私与安全性 → 蓝牙」中的访问权限。")
        }
    }

    var canSwitch: Bool { !visibility.busy && !movement.busy && session.phase == .idle && !isWiFiBusy }

    // MARK: - Keychain Credential Management

    func reloadCredentialSummary() {
        do {
            credentialSummary = try credentialStore.loadSummary()
            credentialErrorMessage = nil
        } catch {
            credentialSummary = nil
            credentialErrorMessage = String(describing: error)
        }
    }

    func importCredentials(
        rawToken: String,
        region: V20PlaudRegion
    ) async throws -> V20CredentialSummary {
        let summary = try await credentialImporter.importAndStore(
            rawUserToken: rawToken,
            preferredRegion: region,
            into: credentialStore
        )
        credentialSummary = summary
        credentialErrorMessage = nil
        syncState.resetForFreshScan()
        // If already connected to the matching bound NotePin S, immediately kick off V20 auth!
        if case .connected = session.phase, !syncState.authPhase.isAuthenticated,
           notifyChar2BB0 != nil, writeChar2BB1 != nil {
            startV20AuthFlow(autoStartIncrementalSync: false)
        }
        return summary
    }

    func clearCredentials() {
        do {
            try credentialStore.clear()
            credentialSummary = nil
            credentialErrorMessage = nil
            if case .connected = session.phase {
                disconnect()
            } else {
                resetV20SessionState(disconnectMessage: "已清除钥匙串凭据。")
            }
        } catch {
            credentialErrorMessage = String(describing: error)
        }
    }

    // MARK: - Export Folder & Finder Helpers

    func chooseExportDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择本地 .ogg 录音与同步保存文件夹"
        panel.prompt = "选择文件夹"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = exportDirectory
        if panel.runModal() == .OK, let selected = panel.url {
            selectExportDirectory(selected)
        }
    }

    func selectExportDirectory(_ selected: URL) {
        recordingStore.setExportDirectory(selected)
        exportDirectory = recordingStore.exportDirectory
        reconcileLocalSyncIndex()
        onExportDirectoryChanged?(exportDirectory)
    }

    func openExportDirectoryInFinder() {
        try? recordingStore.ensureExportDirectoryExists()
        NSWorkspace.shared.open(exportDirectory)
    }

    func syncedFileURL(for sessionId: UInt32) -> URL? {
        recordingStore.syncedFileURL(for: sessionId)
    }

    func revealSyncedFileInFinder(sessionId: UInt32) {
        if let url = recordingStore.syncedFileURL(for: sessionId) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            reconcileLocalSyncIndex()
            openExportDirectoryInFinder()
        }
    }

    func reconcileLocalSyncIndex() {
        recordingStore.reloadIndex()
        let ids = syncState.deviceFiles.map(\.sessionId)
        guard !ids.isEmpty else { return }
        let syncedMap = recordingStore.verifiedSyncedMap(for: ids)
        syncState.applyFileList(syncState.deviceFiles, syncedMap: syncedMap)
    }

    // MARK: - Mode & Standard Scan

    func switchMode(_ next: Mode) {
        guard canSwitch, next != mode else { return }
        peripherals.removeAll()
        inspection.reset()
        resetV20SessionState()
        pendingCharServices = 0
        session = Session()
        motion = MotionSession()
        movement = motion.state
        comparison = VisibilityTrial()
        visibility = comparison.state
        mode = next
        if next == .standard { openDeviceWorkspace() }
    }

    func scan() {
        guard canSwitch, mode != .localRecordings else { return }
        fallbackScanTask?.cancel()
        fallbackScanTask = nil
        if !wifiPhase.isActive, case .completed = wifiPhase {
            wifiPhase = .idle
        }
        refreshPermission()
        guard authorization != .denied && authorization != .restricted else { return }
        peripherals.removeAll()
        inspection.reset()
        resetV20SessionState()
        syncState.resetForFreshScan()
        pendingCharServices = 0
        switch mode {
        case .localRecordings:
            return
        case .visibility:
            comparison.request()
            visibility = comparison.state
        case .movement:
            motion.request()
            movement = motion.state
        case .standard:
            session.requestScan()
        }
        schedule(after: 30) { manager in
            manager.resetManager("等待蓝牙就绪超时，请检查系统权限后重试。")
        }
        central?.delegate = nil
        radio = nil
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
    }

    func stop() {
        guard visibility.busy || movement.busy || session.phase == .waiting || session.phase == .scanning else { return }
        timer?.cancel()
        if central?.isScanning == true { central?.stopScan() }
        if mode == .visibility {
            comparison.stop("已取消对照，本轮样本已清除。")
            visibility = comparison.state
            return
        }
        if mode == .movement {
            motion.stop("已取消测试，本轮样本已清除。")
            movement = motion.state
            return
        }
        finishStandardScan(expired: false)
    }

    func connect(_ candidate: Candidate, ownershipConfirmed: Bool, autoSync: Bool = false) {
        guard mode == .standard, session.phase == .idle,
              let central, central.state == .poweredOn, CBManager.authorization == .allowedAlways,
              let peripheral = peripherals[candidate.id],
              session.connect(candidate, ownershipConfirmed: ownershipConfirmed) else { return }
        if central.isScanning { central.stopScan() }
        inspection.reset()
        resetV20SessionState()
        autoSyncTriggeredForConnection = autoSync
        syncState.beginConnecting()
        activePeripheral = peripheral
        notifyChar2BB0 = nil
        writeChar2BB1 = nil
        pendingCharServices = 0
        peripheral.delegate = self
        schedule(after: Session.connectSeconds) { $0.disconnect(timedOut: true) }
        central.connect(peripheral, options: nil)
    }

    func disconnect(timedOut: Bool = false) {
        cancelOngoingSync(userInitiated: !timedOut)
        guard let id = session.close(timedOut: timedOut), let peripheral = peripherals[id] else { return }
        peripheral.delegate = nil
        inspection.reset()
        resetV20SessionState(
            disconnectMessage: timedOut ? "连接超时，已取消。" : "正在断开连接…",
            suppressAutoSync: true
        )
        pendingCharServices = 0
        central?.cancelPeripheralConnection(peripheral)
        schedule(after: 5) { manager in
            manager.resetManager((timedOut ? "连接超时。" : "") + "未收到断开确认，已释放本地会话。请重新扫描。")
        }
    }

    func shutdown() {
        fallbackScanTask?.cancel()
        fallbackScanTask = nil
        // Best-effort emergency teardown: send Wi-Fi WifiClose (4) + stop 8081 + BLE cmd 13 BEFORE closing BLE.
        if let engine = wifiEngine {
            _ = engine.emergencyCloseHotspotSync { [weak self] in
                self?.sendCloseWiFiFireAndForgetSync() ?? false
            }
        }
        wifiTask?.cancel()
        wifiTask = nil
        wifiEngine = nil
        v20Task?.cancel()
        v20Task = nil
        failAllWaiters(BleAsyncError.disconnected)
        if let id = session.phase.peer, let peripheral = peripherals[id] {
            peripheral.delegate = nil
            central?.cancelPeripheralConnection(peripheral)
        }
        resetManager("窗口已关闭。")
    }

    // MARK: - V20 Wi-Fi Fast Transfer Actions (Scheme B + Seamless BLE Fallback)

    func startWiFiSyncAllNew() {
        guard case .connected = session.phase, syncState.authPhase.isAuthenticated,
              !syncState.isBusy, !isWiFiBusy, syncState.unsyncedCount > 0 else { return }
        startWiFiSync(target: .allUnsynced)
    }

    func startWiFiSyncSingle(sessionId: UInt32) {
        guard case .connected = session.phase, syncState.authPhase.isAuthenticated,
              !syncState.isBusy, !isWiFiBusy else { return }
        startWiFiSync(target: .single(sessionId: sessionId))
    }

    func cancelWiFiSyncAndCloseHotspot() {
        fallbackScanTask?.cancel()
        fallbackScanTask = nil
        pendingBLEFallbackSessionIds.removeAll()
        wifiEngine?.cancel()
    }

    func fallbackWiFiToBLE() {
        if wifiPhase.isActive {
            wifiEngine?.requestFallbackToBLE()
            return
        }
        if case .failed(_, true, let remaining, _) = wifiPhase {
            executeBLEFallback(remainingSessionIds: remaining, reason: "已切换至蓝牙同步")
        }
    }

    func dismissWiFiBanner() {
        guard !wifiPhase.isActive else { return }
        wifiPhase = .idle
    }

    private func startWiFiSync(target: V20WiFiSyncTarget) {
        refreshAvailableWiFiInterfaces()
        pendingBLEFallbackSessionIds.removeAll()
        fallbackScanTask?.cancel()
        fallbackScanTask = nil

        let engine = V20WiFiSyncEngine()
        wifiEngine = engine
        let knownFiles = syncState.deviceFiles
        let bridge = BluetoothWiFiBleBridge(owner: self)
        let config = V20WiFiSyncConfiguration(
            interfaceName: selectedWiFiInterface,
            port: 8081,
            wifiJoinTimeoutSeconds: 120,
            ioTimeoutSeconds: 30,
            keepaliveIntervalSeconds: 25,
            autoFallbackToBLE: autoFallbackToBLE
        )

        wifiTask?.cancel()
        wifiDiagnostics = []
        wifiTask = Task { [weak self] in
            guard let self else { return }
            let finalPhase = await engine.run(
                target: target,
                knownDeviceFiles: knownFiles,
                bleBridge: bridge,
                recordingStore: self.recordingStore,
                networkMonitor: SystemV20WiFiNetworkMonitor(),
                config: config,
                onPhaseChange: { [weak self] phase in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.wifiPhase = phase
                        self.wifiDiagnostics = engine.diagnostics.snapshot()
                    }
                },
                onFileSynced: { [weak self] sid, fileName in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.syncState.markFileSyncedExternally(sessionId: sid, fileName: fileName)
                        let fileURL = self.exportDirectory.appendingPathComponent(fileName, isDirectory: false)
                        self.onRecordingSynced?(fileURL)
                    }
                }
            )
            self.wifiPhase = finalPhase
            self.wifiDiagnostics = engine.diagnostics.snapshot()
            self.wifiEngine = nil
            self.wifiTask = nil
            self.reconcileLocalSyncIndex()

            if case .fallingBackToBLE(let reason, let remaining, _) = finalPhase {
                self.executeBLEFallback(remainingSessionIds: remaining, reason: reason)
            }
        }
    }

    private func executeBLEFallback(remainingSessionIds: [UInt32], reason: String) {
        reconcileLocalSyncIndex()
        let filteredRemaining = remainingSessionIds.filter { !recordingStore.isSynced(sessionId: $0) }

        if case .connected = session.phase, syncState.authPhase.isAuthenticated, !syncState.isBusy {
            let queued: [UInt32]
            if !filteredRemaining.isEmpty {
                queued = syncState.enqueueSessions(filteredRemaining)
            } else {
                queued = syncState.enqueueAllUnsynced()
            }
            if !queued.isEmpty {
                v20Task?.cancel()
                v20Task = Task { [weak self] in
                    await self?.drainSyncQueue()
                }
            }
            return
        }

        // BLE disconnected when NotePin S switched 2.4 GHz radio to SoftAP:
        // Queue remaining sessions and auto-scan shortly after hotspot closes so BLE seamlessly resumes.
        pendingBLEFallbackSessionIds = filteredRemaining
        guard !filteredRemaining.isEmpty else { return }

        fallbackScanTask?.cancel()
        fallbackScanTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            if self.session.phase == .idle && !self.isWiFiBusy {
                self.syncState.resetForFreshScan()
                self.scan()
            }
        }
        _ = reason
    }

    fileprivate func prepareWiFiBleContext() throws -> V20WiFiBleSessionContext {
        guard case .connected = session.phase, syncState.authPhase.isAuthenticated,
              let cipher = v20Cipher,
              let privKey = v20PrivateKey,
              let serial = v20SerialNumber,
              let bindToken = v20BindToken32 else {
            throw BleAsyncError.transferFailed("当前未建立已鉴权的 V20 BLE 会话，请先连接 NotePin S。")
        }
        let useAES = v20WifiUseAES
        let model = v20DeviceModel
        let pv = v20ProtocolVersion
        let channels = v20Channels
        return V20WiFiBleSessionContext(
            serialNumber: serial,
            model: model,
            protocolVersion: pv,
            channels: channels,
            bindToken32: bindToken,
            privateKey: privKey,
            wifiUseAES: useAES,
            makeWiFiCipher: {
                try cipher.makeWiFiCipher(wifiUseAES: useAES, model: model, allowInitialRxSeqResync: true)
            }
        )
    }

    fileprivate func sendBleOpenWiFiForEngine(isOTA: Bool, hotspotPassword: String?) async throws -> V20BleOpenWiFiResponse {
        guard case .connected = session.phase, v20Cipher != nil else {
            throw BleAsyncError.notConnected
        }
        if syncState.isSyncing {
            cancelOngoingSync(userInitiated: false)
            try? await Task.sleep(for: .milliseconds(300))
        }
        clearRxBuffer()
        let frame = try V20WiFiBleCodec.encodeOpenWiFi(isOTA: isOTA, hotspotPassword: hotspotPassword)
        try await sendFrame(frame)
        let rspPkt = try await waitForCommand([V20WiFiBleCommand.openWiFi], timeout: 12.0)
        return try V20WiFiBleCodec.decodeOpenWiFiResponse(rspPkt)
    }

    fileprivate func sendBleCloseWiFiForEngine() async -> Bool {
        guard case .connected = session.phase,
              let peripheral = activePeripheral, peripheral.state == .connected,
              v20Cipher != nil else {
            return false
        }
        do {
            let frame = try V20WiFiBleCodec.encodeCloseWiFi()
            try await sendFrame(frame)
            _ = try? await waitForCommand([V20WiFiBleCommand.closeWiFi], timeout: 2.5)
            return true
        } catch {
            return false
        }
    }

    private func sendCloseWiFiFireAndForgetSync() -> Bool {
        guard let peripheral = activePeripheral, peripheral.state == .connected,
              let writeChar = writeChar2BB1,
              let cipher = v20Cipher,
              let raw = try? V20WiFiBleCodec.encodeCloseWiFi(),
              let sealed = try? cipher.seal(raw) else {
            return false
        }
        let type: CBCharacteristicWriteType = writeChar.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(sealed, for: writeChar, type: type)
        return true
    }

    // MARK: - V20 Public Actions (Refresh List, Incremental Sync, Single Sync, Cancel, Controlled Delete)

    func refreshFileList() {
        guard case .connected = session.phase, syncState.authPhase.isAuthenticated, !syncState.isBusy, !isWiFiBusy else { return }
        v20Task?.cancel()
        v20Task = Task { [weak self] in
            guard let self else { return }
            await self.performFetchFileList(autoStartIncrementalSync: false)
        }
    }

    func syncAllNewRecordings() {
        guard case .connected = session.phase, syncState.authPhase.isAuthenticated, !syncState.isBusy, !isWiFiBusy else { return }
        let queued = syncState.enqueueAllUnsynced()
        guard !queued.isEmpty else { return }
        v20Task?.cancel()
        v20Task = Task { [weak self] in
            guard let self else { return }
            await self.drainSyncQueue()
        }
    }

    func syncSingleRecording(sessionId: UInt32) {
        guard case .connected = session.phase, syncState.authPhase.isAuthenticated, !syncState.isBusy, !isWiFiBusy else { return }
        guard syncState.enqueueSingle(sessionId: sessionId) else { return }
        v20Task?.cancel()
        v20Task = Task { [weak self] in
            guard let self else { return }
            await self.drainSyncQueue()
        }
    }

    func cancelOngoingSync(userInitiated: Bool = true) {
        let wasSyncing = syncState.isSyncing
        v20Task?.cancel()
        v20Task = nil
        failAllWaiters(CancellationError())
        syncState.cancelSync(userInitiated: userInitiated)
        if wasSyncing, case .connected = session.phase, v20Cipher != nil {
            // Best-effort polite stop frame so the firmware stops streaming 0x02 packets
            if let stopFrame = try? V20WireCodec.encodeSyncFileStop() {
                Task { [weak self] in
                    try? await self?.sendFrame(stopFrame)
                }
            }
        }
    }

    /// Sends a single `cmd 30` (`deleteFile`) ONLY when passed a validated
    /// `ConfirmedSingleFileDeletion` proof constructed from the user's explicit UI confirmation.
    func deleteDeviceRecording(_ confirmation: ConfirmedSingleFileDeletion) {
        guard case .connected = session.phase, syncState.authPhase.isAuthenticated, !syncState.isBusy else { return }
        guard syncState.beginDeleting(sessionId: confirmation.sessionId) else { return }
        let fallbackName = recordingStore.syncedFileURL(for: confirmation.sessionId)?.lastPathComponent

        v20Task?.cancel()
        v20Task = Task { [weak self] in
            guard let self else { return }
            do {
                self.clearRxBuffer()
                let deleteFrame = V20WireCodec.encodeConfirmedDeleteFile(confirmation)
                try await self.sendFrame(deleteFrame)
                let rspPkt = try await self.waitForCommand([V20BleCommand.deleteFileRsp], timeout: 15.0)
                let decoded = try V20WireCodec.decodeDeleteFileResponse(rspPkt, protocolVersion: self.v20ProtocolVersion)
                self.syncState.finishDeleting(
                    sessionId: confirmation.sessionId,
                    response: decoded,
                    fallbackSyncedFileName: fallbackName
                )
                if decoded.succeeded {
                    await self.performFetchFileList(autoStartIncrementalSync: false)
                }
            } catch is CancellationError {
                self.syncState.failDeleting(
                    sessionId: confirmation.sessionId,
                    reason: "已取消",
                    fallbackSyncedFileName: fallbackName
                )
            } catch {
                self.syncState.failDeleting(
                    sessionId: confirmation.sessionId,
                    reason: V20Redactor.scrubErrorMessage(String(describing: error)),
                    fallbackSyncedFileName: fallbackName
                )
            }
        }
    }

    // MARK: - Internal V20 Handshake, List & Transfer Engine

    private func startV20AuthFlow(autoStartIncrementalSync: Bool) {
        guard case .connected = session.phase else { return }
        guard let peer = session.connectedDevice else { return }
        guard let adv = peer.plaudAdv else {
            syncState.failAuth("当前设备未携带 Plaud u4 广播信息，仅支持只读 GATT 检查。", suppressAutoSync: true)
            return
        }
        // HARD GUARDRAIL: Path A strictly requires bindCode == 1 (.bound)
        guard syncState.validateBindStateForHandshake(adv.bindState) else {
            return
        }
        if let pv = adv.protocolVersion, pv != 20 {
            syncState.failAuth(V20BleSafetyError.protocolVersionUnsupported(pv).description, suppressAutoSync: true)
            return
        }
        let stored: V20StoredCredentials
        do {
            guard let loaded = try credentialStore.load() else {
                if !canImportCredentials {
                    syncState.resetOnDisconnect(reason: V20CredentialStoreError.transportUnavailable.description)
                    return
                }
                syncState.resetOnDisconnect(reason: "已建立只读连接。请先在上方导入账号授权 存入钥匙串，再开启 V20 同步。")
                return
            }
            stored = loaded
        } catch {
            syncState.failAuth(String(describing: error), suppressAutoSync: true)
            return
        }
        guard stored.summary.matches(serialNumber: adv.serialNumber) else {
            syncState.failAuth("当前 NotePin S 与钥匙串中保存的设备不匹配，请重新导入对应账号的账号授权。", suppressAutoSync: true)
            return
        }
        guard let notifyChar = notifyChar2BB0, writeChar2BB1 != nil, let peripheral = activePeripheral else {
            syncState.failAuth(BleAsyncError.missingCharacteristics.description, suppressAutoSync: true)
            return
        }

        v20Task?.cancel()
        v20Task = Task { [weak self] in
            guard let self else { return }
            do {
                self.v20Cipher = nil
                self.v20PrivateKey = try stored.makePrivateSecKey()
                self.v20ProtocolVersion = adv.protocolVersion ?? 20
                self.v20WifiUseAES = false
                self.v20SerialNumber = adv.serialNumber
                self.v20DeviceModel = adv.model
                self.v20BindToken32 = stored.bindToken32
                self.clearRxBuffer()

                // 1. Subscribe to 0x2BB0 notify
                self.syncState.beginPreHandshake()
                if !notifyChar.isNotifying {
                    try await self.enableNotify(for: notifyChar, on: peripheral)
                }

                // 2. Send 0xFE10 (256 B sn-sign in <=100 B chunks) -> receive 0xFE12
                let fe10Chunks = try V20WireCodec.chunkPreHandshake(
                    cmd: V20BleCommand.preHandshakeSnSign,
                    payload: stored.snSignature
                )
                var fe12Packets: [Data] = []
                var expectedTotal: Int? = nil

                for (index, chunk) in fe10Chunks.enumerated() {
                    try Task.checkCancellation()
                    try await self.sendFrame(chunk)
                    if index < fe10Chunks.count - 1 {
                        if let early = try? await self.nextPacket(timeout: 0.30) {
                            try self.collectFE12Packet(early, packets: &fe12Packets, expectedTotal: &expectedTotal)
                        }
                    }
                }
                while expectedTotal == nil || fe12Packets.count < (expectedTotal ?? 1) {
                    try Task.checkCancellation()
                    let pkt = try await self.nextPacket(timeout: 10.0)
                    try self.collectFE12Packet(pkt, packets: &fe12Packets, expectedTotal: &expectedTotal)
                }

                let reassembled = try V20WireCodec.reassembleFE12(fe12Packets)
                guard let privKey = self.v20PrivateKey else {
                    throw V20BleSafetyError.rsaDecryptFailed("缺少 RSA 私钥")
                }
                self.v20Cipher = try V20SessionCipher.establishFromFE12(ciphertext: reassembled, privateKey: privKey)

                // 3. Encrypted cmd 1 HandShakeReq (P=0, then P=1 if cmd 2 GetSsnRsp received)
                self.syncState.beginCommandHandshake()
                try await self.sendFrame(
                    try V20WireCodec.encodeHandshake(
                        bindToken: stored.bindToken32,
                        protocolVersion: self.v20ProtocolVersion,
                        second: false
                    )
                )
                var hsPacket = try await self.waitForCommand([V20BleCommand.handshake, V20BleCommand.getSsn], timeout: 10.0)
                if V20WireCodec.readU16LE(hsPacket, at: 1) == V20BleCommand.getSsn {
                    try await self.sendFrame(
                        try V20WireCodec.encodeHandshake(
                            bindToken: stored.bindToken32,
                            protocolVersion: self.v20ProtocolVersion,
                            second: true
                        )
                    )
                    hsPacket = try await self.waitForCommand([V20BleCommand.handshake], timeout: 10.0)
                }

                let hsRsp = try V20WireCodec.decodeHandshakeResponse(hsPacket)
                let ok = self.syncState.applyHandshakeResponse(hsRsp)
                guard ok else {
                    // status=2 (recording active) or refusal -> leave device untouched and do not loop
                    return
                }
                if hsRsp.protocolVersion > 0 {
                    self.v20ProtocolVersion = hsRsp.protocolVersion
                }
                self.v20Channels = max(1, hsRsp.channels)
                self.v20SupportsWiFi = hsRsp.supportsWiFi

                // 4. Fetch file list (cmd 26) and optionally start incremental sync
                await self.performFetchFileList(autoStartIncrementalSync: autoStartIncrementalSync)
            } catch is CancellationError {
                return
            } catch let safety as V20BleSafetyError {
                self.syncState.failAuth(safety.description, suppressAutoSync: true)
                if case .publicKeyUploadForbidden = safety {
                    self.disconnect()
                }
            } catch {
                self.syncState.failAuth(V20Redactor.scrubErrorMessage(String(describing: error)), suppressAutoSync: true)
            }
        }
    }

    private func collectFE12Packet(_ pkt: Data, packets: inout [Data], expectedTotal: inout Int?) throws {
        guard pkt.count >= 4, let cmd = V20WireCodec.readU16LE(pkt, at: 0) else { return }
        try V20BleCommandGuard.validateInboundPreHandshake(cmd: cmd)
        expectedTotal = Int(pkt[pkt.startIndex + 2])
        let idx = Int(pkt[pkt.startIndex + 3])
        if !packets.contains(where: { $0.count >= 4 && Int($0[$0.startIndex + 3]) == idx }) {
            packets.append(pkt)
        }
    }

    private func performFetchFileList(autoStartIncrementalSync: Bool) async {
        syncState.setRefreshingList(true)
        do {
            clearRxBuffer()
            try await sendFrame(try V20WireCodec.encodeGetFileList())
            var collected: [V20BleFileEntry] = []
            var seen = Set<UInt32>()
            var expectedTotal: Int? = nil

            while expectedTotal == nil || collected.count < (expectedTotal ?? 0) {
                try Task.checkCancellation()
                let pkt = try await waitForCommand([V20BleCommand.getFileList], timeout: 15.0)
                let page = try V20WireCodec.decodeFileListPage(pkt, protocolVersion: v20ProtocolVersion)
                if expectedTotal == nil {
                    expectedTotal = page.totalCount
                }
                if page.totalCount == 0 { break }
                if page.firstIndex != collected.count && !page.entries.isEmpty {
                    // Ignore duplicate/out-of-sequence page echoes
                    if page.entries.allSatisfy({ seen.contains($0.sessionId) }) {
                        continue
                    }
                }
                for entry in page.entries where seen.insert(entry.sessionId).inserted {
                    collected.append(entry)
                }
                if page.entries.isEmpty { break }
            }

            recordingStore.reloadIndex()
            let syncedMap = recordingStore.verifiedSyncedMap(for: collected.map(\.sessionId))
            let unsynced = syncState.applyFileList(collected, syncedMap: syncedMap)

            if !pendingBLEFallbackSessionIds.isEmpty {
                let fallbackIds = pendingBLEFallbackSessionIds
                pendingBLEFallbackSessionIds.removeAll()
                let queued = syncState.enqueueSessions(fallbackIds)
                if !queued.isEmpty {
                    await drainSyncQueue()
                }
            } else if autoStartIncrementalSync && autoSyncEnabled && !unsynced.isEmpty {
                // Default policy: after BLE connect + V20 auth, prefer Wi-Fi Fast Transfer and
                // NEVER race ahead with the slow BLE audio pull. BLE stays as explicit fallback.
                switch V20AutoSyncPolicy.resolve(
                    preferWiFiFastTransfer: preferWiFiOnAutoSync,
                    unsyncedCount: unsynced.count,
                    wifiCapable: v20SupportsWiFi
                ) {
                case .wifiFastTransfer:
                    startWiFiSyncAllNew()
                case .bleIncremental, nil:
                    let queued = syncState.enqueueAllUnsynced()
                    if !queued.isEmpty {
                        await drainSyncQueue()
                    }
                }
            }
        } catch is CancellationError {
            syncState.setRefreshingList(false)
        } catch {
            syncState.setRefreshingList(false)
            syncState.failAuth("读取文件列表失败：\(V20Redactor.scrubErrorMessage(String(describing: error)))", suppressAutoSync: false)
        }
    }

    private func drainSyncQueue() async {
        guard let privKey = v20PrivateKey else {
            syncState.cancelSync(userInitiated: false)
            return
        }
        while !Task.isCancelled, let entry = syncState.popNextToSync() {
            do {
                let (rawAudio, tailCRC) = try await pullSingleRecording(entry)
                let saved = try recordingStore.saveDecryptedRecording(
                    entry: entry,
                    rawEncryptedAudio: rawAudio,
                    privateKey: privKey,
                    defaultChannels: v20Channels,
                    expectedCRC16: tailCRC,
                    strictCRC16: false
                )
                syncState.completeActiveFile(sessionId: entry.sessionId, savedFileName: saved.fileName)
                let savedURL = exportDirectory.appendingPathComponent(saved.fileName, isDirectory: false)
                onRecordingSynced?(savedURL)
            } catch is CancellationError {
                syncState.cancelSync(userInitiated: true)
                return
            } catch {
                syncState.failActiveFile(
                    sessionId: entry.sessionId,
                    reason: V20Redactor.scrubErrorMessage(String(describing: error), maxLength: 100)
                )
                if case .connected = session.phase {
                    continue
                } else {
                    return
                }
            }
        }
    }

    private func pullSingleRecording(_ entry: V20BleFileEntry) async throws -> (Data, UInt16?) {
        var collected = Data(capacity: Int(entry.size))
        var restarts = 0
        var lastProgressBytes = 0
        let startTime = Date()
        var lastUIUpdate = Date.distantPast

        while true {
            try Task.checkCancellation()
            clearRxBuffer()
            try await sendFrame(
                try V20WireCodec.encodeSyncFileStart(
                    sessionId: entry.sessionId,
                    startOffset: UInt32(collected.count),
                    endOffset: entry.size
                )
            )
            let headPkt = try await waitForCommand([V20BleCommand.syncFileStart], timeout: 15.0)
            let head = try V20WireCodec.decodeSyncFileHead(headPkt)
            guard head.status == 0 else {
                throw BleAsyncError.transferFailed("设备拒绝拉取该录音（status=\(head.status)）")
            }

            var finished = false
            var tailCRC: UInt16? = nil

            packetLoop: while true {
                try Task.checkCancellation()
                let pkt: Data
                do {
                    pkt = try await nextPacket(timeout: 20.0)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    break packetLoop
                }

                if pkt.count >= 3, pkt[pkt.startIndex] == 0x01, let cmd = V20WireCodec.readU16LE(pkt, at: 1) {
                    if cmd == V20BleCommand.syncFileTail {
                        let tail = try? V20WireCodec.decodeSyncFileTail(pkt)
                        tailCRC = tail?.crc
                        finished = true
                        break packetLoop
                    }
                    if cmd == V20BleCommand.event, pkt.count >= 8, pkt[pkt.startIndex + 7] == 1 {
                        let eventHdr = Array(pkt[(pkt.startIndex + 3)..<(pkt.startIndex + 7)])
                        if let ack = try? V20WireCodec.encodeEventAck(eventHeader: eventHdr) {
                            try? await sendFrame(ack)
                        }
                    }
                    continue packetLoop
                }

                guard pkt.count >= 6, pkt[pkt.startIndex] == 0x02 else { continue packetLoop }
                let chunk = try V20WireCodec.decodeSyncFileData(pkt, protocolVersion: v20ProtocolVersion)
                switch chunk {
                case .endMarker(let sid, _):
                    if v20ProtocolVersion < 7 || sid == entry.sessionId {
                        finished = true
                    }
                case .data(let sid, let offset, let payload):
                    if v20ProtocolVersion >= 7 && sid != entry.sessionId { continue packetLoop }
                    let offInt = Int(offset)
                    if offInt < collected.count { continue packetLoop }
                    if offInt > collected.count {
                        // Gap detected -> exit inner loop to resume cleanly from collected.count
                        finished = false
                        break packetLoop
                    }
                    collected.append(payload)
                    let now = Date()
                    if now.timeIntervalSince(lastUIUpdate) >= 0.15 || collected.count == Int(entry.size) {
                        let elapsed = max(0.1, now.timeIntervalSince(startTime))
                        syncState.updateTransferProgress(
                            sessionId: entry.sessionId,
                            receivedBytes: collected.count,
                            totalBytes: Int(entry.size),
                            bytesPerSecond: Double(collected.count) / elapsed
                        )
                        lastUIUpdate = now
                    }
                }
                if finished { break packetLoop }
            }

            if finished && (entry.size == 0 || collected.count == Int(entry.size)) {
                let elapsed = max(0.1, Date().timeIntervalSince(startTime))
                syncState.updateTransferProgress(
                    sessionId: entry.sessionId,
                    receivedBytes: collected.count,
                    totalBytes: Int(entry.size),
                    bytesPerSecond: Double(collected.count) / elapsed
                )
                return (collected, tailCRC)
            }

            if collected.count > lastProgressBytes {
                restarts = 0
                lastProgressBytes = collected.count
            }
            restarts += 1
            guard restarts <= 3 else {
                if let stop = try? V20WireCodec.encodeSyncFileStop() {
                    try? await sendFrame(stop)
                }
                throw BleAsyncError.transferFailed("传输中断且重试失败（已收 \(collected.count)/\(entry.size) B）")
            }
            if let stop = try? V20WireCodec.encodeSyncFileStop() {
                try? await sendFrame(stop)
                _ = try? await waitForCommand([V20BleCommand.syncFileStopRsp], timeout: 3.0)
            }
        }
    }

    // MARK: - Low-Level CoreBluetooth Async Helpers

    private func enableNotify(for characteristic: CBCharacteristic, on peripheral: CBPeripheral) async throws {
        try await withTimeout(seconds: 10, label: "订阅 0x2BB0 通知") { [weak self] in
            guard let self else { throw BleAsyncError.disconnected }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.notifyWaiter = cont
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
    }

    private func sendFrame(_ raw: Data) async throws {
        guard let peripheral = activePeripheral, let writeChar = writeChar2BB1,
              peripheral.state == .connected else {
            throw BleAsyncError.notConnected
        }
        let payload = try v20Cipher?.seal(raw) ?? raw
        let maxNoResp = peripheral.maximumWriteValueLength(for: .withoutResponse)
        if payload.count <= maxNoResp && writeChar.properties.contains(.writeWithoutResponse) {
            peripheral.writeValue(payload, for: writeChar, type: .withoutResponse)
        } else if writeChar.properties.contains(.write) {
            try await withTimeout(seconds: 10, label: "BLE 写入") { [weak self] in
                guard let self else { throw BleAsyncError.disconnected }
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    self.writeWaiter = cont
                    peripheral.writeValue(payload, for: writeChar, type: .withResponse)
                }
            }
        } else {
            throw BleAsyncError.transferFailed("指令长度 \(payload.count) B 超出 MTU \(maxNoResp) B")
        }
    }

    private func waitForCommand(_ cmds: Set<UInt16>, timeout: TimeInterval) async throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw BleAsyncError.timeout("等待设备指令响应")
            }
            let pkt = try await nextPacket(timeout: remaining)
            if pkt.count >= 3, pkt[pkt.startIndex] == 0x01, let cmd = V20WireCodec.readU16LE(pkt, at: 1) {
                if cmd == V20BleCommand.event, pkt.count >= 8, pkt[pkt.startIndex + 7] == 1 {
                    let eventHdr = Array(pkt[(pkt.startIndex + 3)..<(pkt.startIndex + 7)])
                    if let ack = try? V20WireCodec.encodeEventAck(eventHeader: eventHdr) {
                        try? await sendFrame(ack)
                    }
                    continue
                }
                if cmd == V20WiFiBleCommand.devNewFeature {
                    if let flags = try? V20WiFiBleCodec.decodeNewFeatureRequest(pkt) {
                        self.v20WifiUseAES = flags.wifiUseAES
                    }
                    if let ack = try? V20WiFiBleCodec.encodeNewFeatureResponse(mask: 0xFF) {
                        try? await sendFrame(ack)
                    }
                    if cmds.contains(cmd) { return pkt }
                    continue
                }
                if cmds.contains(cmd) {
                    return pkt
                }
            }
        }
    }

    private func nextPacket(timeout: TimeInterval) async throws -> Data {
        if !rxQueue.isEmpty {
            return rxQueue.removeFirst()
        }
        return try await withTimeout(seconds: timeout, label: "等待设备数据包") { [weak self] in
            guard let self else { throw BleAsyncError.disconnected }
            if !self.rxQueue.isEmpty {
                return self.rxQueue.removeFirst()
            }
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                self.rxWaiter = cont
            }
        }
    }

    private func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        label: String,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0.05, seconds)))
            guard !Task.isCancelled, let self else { return }
            self.failAllWaiters(BleAsyncError.timeout(label))
        }
        defer { timeoutTask.cancel() }
        return try await withTaskCancellationHandler {
            try await operation()
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failAllWaiters(CancellationError())
            }
        }
    }

    private func clearRxBuffer() {
        rxQueue.removeAll()
    }

    private func failAllWaiters(_ error: Error) {
        if let w = rxWaiter { rxWaiter = nil; w.resume(throwing: error) }
        if let w = notifyWaiter { notifyWaiter = nil; w.resume(throwing: error) }
        if let w = writeWaiter { writeWaiter = nil; w.resume(throwing: error) }
    }

    private func resetV20SessionState(disconnectMessage: String? = nil, suppressAutoSync: Bool = false) {
        v20Task?.cancel()
        v20Task = nil
        failAllWaiters(BleAsyncError.disconnected)
        rxQueue.removeAll()
        v20Cipher = nil
        v20PrivateKey = nil
        v20WifiUseAES = false
        v20SerialNumber = nil
        v20BindToken32 = nil
        v20SupportsWiFi = false
        activePeripheral = nil
        notifyChar2BB0 = nil
        writeChar2BB1 = nil
        autoSyncTriggeredForConnection = false
        syncState.resetOnDisconnect(reason: disconnectMessage, suppressAutoSync: suppressAutoSync)
    }

    // MARK: - Scan Timers & Lifecycle

    private func schedule(after seconds: Int, action: @escaping @MainActor (Bluetooth) -> Void) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            action(self)
        }
    }

    private func invalidate(_ message: String) {
        timer?.cancel()
        collecting = nil
        if central?.state == .poweredOn && central?.isScanning == true { central?.stopScan() }
        for peripheral in peripherals.values { peripheral.delegate = nil }
        peripherals.removeAll()
        inspection.reset()
        resetV20SessionState(disconnectMessage: message, suppressAutoSync: true)
        pendingCharServices = 0
        session.reset(message)
        if mode == .movement {
            motion.stop(message)
            movement = motion.state
        } else if mode == .visibility {
            comparison.stop(message)
            visibility = comparison.state
        }
    }

    private func resetManager(_ message: String) {
        central?.delegate = nil
        central = nil
        radio = nil
        invalidate(message)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard self.central === central else { return }
        radio = central.state
        authorization = CBManager.authorization
        switch central.state {
        case .poweredOn:
            guard session.phase == .waiting || movement == .waiting || visibility == .waiting else { return }
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            if mode != .standard {
                runAssistedTest()
                return
            }
            runStandardScan()
        case .poweredOff: invalidate("蓝牙已关闭。请开启 Mac 蓝牙后重新扫描。")
        case .unsupported: invalidate("当前 Mac 不支持 BLE 中央设备模式。")
        case .unauthorized: invalidate("蓝牙未获授权。请检查「系统设置 → 隐私与安全性 → 蓝牙」。")
        default:
            if session.phase != .waiting && movement != .waiting && visibility != .waiting {
                invalidate("系统蓝牙暂不可用，请稍后重试。")
            }
        }
    }

    private func runStandardScan() {
        timer?.cancel()
        session.ready()
        collecting = session
        let deadline = ContinuousClock.now.advanced(by: .seconds(Session.scanSeconds))
        timer = Task { [weak self] in
            while !Task.isCancelled {
                let tick = min(ContinuousClock.now.advanced(by: .seconds(1)), deadline)
                do { try await Task.sleep(until: tick, clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self, let snapshot = self.collecting else { return }
                if ContinuousClock.now >= deadline {
                    self.central?.stopScan()
                    self.finishStandardScan(expired: true)
                    return
                }
                if snapshot.counts.callbacks != self.session.counts.callbacks {
                    self.session = snapshot
                }
            }
        }
    }

    private func finishStandardScan(expired: Bool) {
        var latest = collecting ?? session
        collecting = nil
        latest.finishScan(expired: expired)
        session = latest
    }

    func confirmVisibility(_ leg: VisibilityTrial.Leg) {
        guard mode == .visibility, visibility.busy else { return }
        comparison.confirm(leg, at: .now)
        visibility = comparison.state
        if !visibility.busy {
            timer?.cancel()
            central?.stopScan()
        }
    }

    private func runAssistedTest() {
        timer?.cancel()
        if mode == .visibility {
            comparison.begin(at: .now)
            visibility = comparison.state
        } else {
            motion.begin(at: .now)
            movement = motion.state
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if self.mode == .visibility {
                    self.comparison.tick(at: .now)
                    if self.comparison.state != self.visibility { self.visibility = self.comparison.state }
                } else {
                    self.motion.tick(at: .now)
                    if self.motion.state != self.movement { self.movement = self.motion.state }
                }
                if !self.visibility.busy && !self.movement.busy {
                    self.central?.stopScan()
                    return
                }
            }
        }
    }

    // MARK: - CoreBluetooth Discovery & Connection Delegates

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.central === central else { return }
        if mode == .visibility {
            comparison.observe(id: peripheral.identifier, at: .now)
            return
        }
        if mode == .movement {
            motion.observe(id: peripheral.identifier, rssi: RSSI.intValue, at: .now)
            return
        }
        guard collecting != nil else { return }
        let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let sawPlaudCompany = PlaudCompany.isDeclared(in: mfgData)
        let plaudAdv = PlaudAdvertisement.parse(manufacturerData: mfgData)
        let id = collecting?.discover(
            id: peripheral.identifier,
            advertised: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
            cached: peripheral.name,
            rssi: RSSI.intValue,
            connectable: (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue,
            sawPlaudCompany: sawPlaudCompany,
            plaudAdv: plaudAdv
        )
        if let id, let candidate = collecting?.devices.first(where: { $0.id == id }) {
            peripherals[id] = candidate.canRequestConnection ? peripheral : nil

            // Auto-connect for incremental sync ONLY when enabled (or resuming BLE fallback), Keychain matches exact SN SHA-256, and bindCode == 1.
            let shouldReconnectForFallback = !pendingBLEFallbackSessionIds.isEmpty
            if syncState.shouldAutoConnect(
                candidate: candidate,
                credentials: credentialSummary,
                autoSyncEnabled: autoSyncEnabled || shouldReconnectForFallback
            ) {
                timer?.cancel()
                if central.isScanning { central.stopScan() }
                finishStandardScan(expired: false)
                if let flushed = session.devices.first(where: { $0.id == id }) {
                    connect(flushed, ownershipConfirmed: true, autoSync: true)
                }
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.central === central else { return }
        if session.connected(peripheral.identifier) {
            timer?.cancel()
            activePeripheral = peripheral
            peripheral.delegate = self
            pendingCharServices = 0
            inspection.begin(
                mtuWriteWithResponse: peripheral.maximumWriteValueLength(for: .withResponse),
                mtuWriteWithoutResponse: peripheral.maximumWriteValueLength(for: .withoutResponse)
            )
            peripheral.discoverServices(nil)
        } else if session.phase != .connected(peripheral.identifier) {
            peripheral.delegate = nil
            central.cancelPeripheralConnection(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        ended(central, peripheral, error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        ended(central, peripheral, error)
    }

    private func ended(_ central: CBCentralManager, _ peripheral: CBPeripheral, _ error: Error?) {
        guard self.central === central, session.phase.peer == peripheral.identifier else { return }
        timer?.cancel()
        peripheral.delegate = nil
        inspection.reset()
        pendingCharServices = 0
        if isWiFiBusy {
            // NotePin S commonly drops BLE when switching its 2.4 GHz radio to SoftAP.
            // Preserve the active Wi-Fi Fast Transfer task and clear only BLE transport handles!
            v20Task?.cancel()
            v20Task = nil
            failAllWaiters(BleAsyncError.disconnected)
            rxQueue.removeAll()
            v20Cipher = nil
            activePeripheral = nil
            notifyChar2BB0 = nil
            writeChar2BB1 = nil
            session.ended(peripheral.identifier, error: nil)
            return
        }
        let msg = error == nil ? "BLE 连接已断开。" : "BLE 连接异常断开（设备可能已被手机接管或超出范围）。"
        resetV20SessionState(disconnectMessage: msg, suppressAutoSync: true)
        session.ended(peripheral.identifier, error: error == nil ? nil : "系统报告蓝牙连接错误。")
    }

    // MARK: - CBPeripheralDelegate (GATT Discovery, Battery, and V20 0x2BB0/0x2BB1 Channel)

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard session.phase == .connected(peripheral.identifier) else { return }
        if let error {
            inspection.fail(error.localizedDescription)
            syncState.failAuth("服务发现失败：\(V20Redactor.scrubErrorMessage(error.localizedDescription))")
            return
        }
        let services = peripheral.services ?? []
        inspection.recordServices(services.map(\.uuid.uuidString))
        let targetServices = services.filter {
            $0.uuid == Self.plaudServiceCBUUID || $0.uuid == Self.batteryServiceCBUUID
        }
        pendingCharServices = targetServices.count
        if targetServices.isEmpty {
            inspection.markReady()
            return
        }
        for service in targetServices {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard session.phase == .connected(peripheral.identifier) else { return }
        defer {
            pendingCharServices = max(0, pendingCharServices - 1)
            if pendingCharServices == 0 {
                inspection.markReady()
                if inspection.hasPlaudService, notifyChar2BB0 != nil, writeChar2BB1 != nil {
                    startV20AuthFlow(autoStartIncrementalSync: autoSyncTriggeredForConnection)
                }
            }
        }
        if let error {
            inspection.fail(error.localizedDescription)
            return
        }
        let chars = service.characteristics ?? []
        if service.uuid == Self.plaudServiceCBUUID {
            let summaries = chars.map {
                GattCharacteristicSummary(uuid: $0.uuid.uuidString, properties: Self.propertyLabels($0.properties))
            }
            inspection.recordPlaudCharacteristics(summaries)
            for ch in chars {
                if ch.uuid == Self.plaudNotifyCBUUID { notifyChar2BB0 = ch }
                if ch.uuid == Self.plaudWriteCBUUID { writeChar2BB1 = ch }
            }
        } else if service.uuid == Self.batteryServiceCBUUID {
            for ch in chars where ch.uuid == Self.batteryLevelCBUUID {
                if ch.properties.contains(.read) {
                    peripheral.readValue(for: ch)
                }
                if ch.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: ch)
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard session.phase == .connected(peripheral.identifier) else { return }
        if characteristic.uuid == Self.plaudNotifyCBUUID, let waiter = notifyWaiter {
            notifyWaiter = nil
            if let error {
                waiter.resume(throwing: error)
            } else {
                waiter.resume(returning: ())
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard session.phase == .connected(peripheral.identifier) else { return }
        if characteristic.uuid == Self.plaudWriteCBUUID, let waiter = writeWaiter {
            writeWaiter = nil
            if let error {
                waiter.resume(throwing: error)
            } else {
                waiter.resume(returning: ())
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard session.phase == .connected(peripheral.identifier), error == nil else { return }
        if characteristic.uuid == Self.batteryLevelCBUUID {
            inspection.recordBatteryData(characteristic.value)
            return
        }
        if characteristic.uuid == Self.plaudNotifyCBUUID, let raw = characteristic.value {
            let frame: Data
            if let cipher = v20Cipher {
                guard let opened = try? cipher.open(raw) else { return }
                frame = opened
            } else {
                frame = raw
            }
            // Capture unsolicited cmd 138 (DEV_NEW_FEATURE_REQ) whenever idle so wifiUseAES is always accurate
            if v20Cipher != nil, rxWaiter == nil, frame.count >= 3,
               frame[frame.startIndex] == 0x01,
               V20WireCodec.readU16LE(frame, at: 1) == V20WiFiBleCommand.devNewFeature {
                if let flags = try? V20WiFiBleCodec.decodeNewFeatureRequest(frame) {
                    v20WifiUseAES = flags.wifiUseAES
                }
                if let ack = try? V20WiFiBleCodec.encodeNewFeatureResponse(mask: 0xFF) {
                    Task { [weak self] in try? await self?.sendFrame(ack) }
                }
                return
            }
            if let waiter = rxWaiter {
                rxWaiter = nil
                waiter.resume(returning: frame)
            } else {
                rxQueue.append(frame)
            }
        }
    }

    private static func propertyLabels(_ props: CBCharacteristicProperties) -> [String] {
        var labels: [String] = []
        if props.contains(.read) { labels.append("read") }
        if props.contains(.writeWithoutResponse) { labels.append("writeNoResp") }
        if props.contains(.write) { labels.append("write") }
        if props.contains(.notify) { labels.append("notify") }
        if props.contains(.indicate) { labels.append("indicate") }
        return labels
    }
}

private final class BluetoothWiFiBleBridge: V20WiFiBleBridge, @unchecked Sendable {
    private weak var owner: Bluetooth?

    init(owner: Bluetooth) {
        self.owner = owner
    }

    func prepareAuthenticatedContext() async throws -> V20WiFiBleSessionContext {
        try await MainActor.run {
            guard let owner else { throw BleAsyncError.disconnected }
            return try owner.prepareWiFiBleContext()
        }
    }

    func sendOpenWiFi(isOTA: Bool, hotspotPassword: String?) async throws -> V20BleOpenWiFiResponse {
        guard let owner else { throw BleAsyncError.disconnected }
        return try await owner.sendBleOpenWiFiForEngine(isOTA: isOTA, hotspotPassword: hotspotPassword)
    }

    func sendCloseWiFi() async -> Bool {
        guard let owner else { return false }
        return await owner.sendBleCloseWiFiForEngine()
    }

    func isBleConnected() async -> Bool {
        await MainActor.run {
            guard let owner else { return false }
            if case .connected = owner.session.phase { return true }
            return false
        }
    }
}
