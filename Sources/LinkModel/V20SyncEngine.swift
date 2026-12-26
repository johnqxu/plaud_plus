// SPDX-License-Identifier: MPL-2.0
import Foundation

// MARK: - Auto-Sync Transport Policy (BLE connected + V20 authenticated)

public enum V20AutoSyncTransport: String, Equatable, Sendable {
    /// Wi-Fi Fast Transfer first: BLE stays connected only for cmd 10/13 control and never streams audio.
    case wifiFastTransfer = "wifi-fast-transfer"
    /// Legacy BLE incremental pull (slow, kept as explicit fallback).
    case bleIncremental = "ble-incremental"
}

public enum V20AutoSyncPolicy {
    /// Default after connecting & authenticating NotePin S: prefer Wi-Fi Fast Transfer and
    /// NEVER auto-start the slow BLE audio pull. Returns `nil` when there is nothing to sync.
    public static func resolve(
        preferWiFiFastTransfer: Bool,
        unsyncedCount: Int,
        wifiCapable: Bool = true
    ) -> V20AutoSyncTransport? {
        guard unsyncedCount > 0 else { return nil }
        if preferWiFiFastTransfer && wifiCapable { return .wifiFastTransfer }
        return .bleIncremental
    }
}

// MARK: - V20 BLE Auth & Recording Sync State Machine

public enum V20AuthPhase: Equatable, Sendable {
    case idle
    case connecting
    case preHandshake
    case handshaking
    case authenticated(V20HandshakeResponse)
    case recordingActive
    case blockedUnbound(PlaudBindState)
    case failed(String)

    public var isAuthenticated: Bool {
        if case .authenticated = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .idle: "未鉴权"
        case .connecting: "正在建立 BLE 连接…"
        case .preHandshake: "正在验证设备签名（0xFE10/0xFE12）…"
        case .handshaking: "正在完成加密握手（cmd 1）…"
        case .authenticated(let rsp):
            "V\(rsp.protocolVersion) 鉴权就绪"
        case .recordingActive:
            "设备正在录音，暂不打断同步"
        case .blockedUnbound(let state):
            "已拦截：设备为「\(state.label)」，仅支持已绑定（bindCode=1）设备"
        case .failed(let reason):
            "鉴权失败：\(reason)"
        }
    }
}

public enum V20RecordingRowStatus: Equatable, Sendable {
    case notSynced
    case queued
    case syncing(receivedBytes: Int, totalBytes: Int, bytesPerSecond: Double)
    case synced(fileName: String)
    case deleting
    case failed(String)

    public var isSynced: Bool {
        if case .synced = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .notSynced:
            return "未同步"
        case .queued:
            return "排队中"
        case .syncing(let rx, let total, _):
            let pct = total > 0 ? min(100, Int((Double(rx) / Double(total)) * 100.0)) : 0
            return "同步中 \(pct)%"
        case .synced:
            return "已同步"
        case .deleting:
            return "删除中…"
        case .failed(let msg):
            return "失败：\(msg)"
        }
    }
}

public struct V20BatchSyncProgress: Equatable, Sendable {
    public let currentIndex: Int
    public let totalCount: Int
    public let currentSessionId: UInt32
    public let receivedBytes: Int
    public let totalBytes: Int
    public let bytesPerSecond: Double
    public let completedCount: Int
    public let failedCount: Int

    public var fractionCompleted: Double {
        guard totalCount > 0 else { return 0 }
        let fileFraction = totalBytes > 0 ? min(1.0, Double(receivedBytes) / Double(totalBytes)) : 0
        let completedBase = Double(max(0, currentIndex - 1))
        return min(1.0, (completedBase + fileFraction) / Double(totalCount))
    }

    public var speedLabel: String {
        if bytesPerSecond <= 0 { return "计算中…" }
        return "\(V20RecordingNaming.formatByteSize(UInt64(bytesPerSecond)))/s"
    }

    public init(
        currentIndex: Int,
        totalCount: Int,
        currentSessionId: UInt32,
        receivedBytes: Int,
        totalBytes: Int,
        bytesPerSecond: Double,
        completedCount: Int,
        failedCount: Int
    ) {
        self.currentIndex = currentIndex
        self.totalCount = totalCount
        self.currentSessionId = currentSessionId
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.completedCount = completedCount
        self.failedCount = failedCount
    }
}

/// Pure, deterministic state machine for Plaud Plus 0.6.0 BLE V20 authentication,
/// incremental multi-file sync scheduling, recording-active handling (`status=2`),
/// and anti-reconnect-loop cooldown control.
public struct V20SyncStateMachine: Equatable, Sendable {
    public static let autoSyncCooldownSeconds: TimeInterval = 30
    /// Threshold (5 MB) above which the UI gently recommends Wi-Fi Fast Transfer over BLE.
    public static let wifiRecommendedThresholdBytes: UInt64 = 5 * 1024 * 1024

    public private(set) var authPhase: V20AuthPhase = .idle
    public private(set) var deviceFiles: [V20BleFileEntry] = []
    public private(set) var rowStatuses: [UInt32: V20RecordingRowStatus] = [:]
    public private(set) var pendingQueue: [UInt32] = []
    public private(set) var activeSessionId: UInt32?
    public private(set) var batchTotalCount: Int = 0
    public private(set) var batchCompletedCount: Int = 0
    public private(set) var batchFailedCount: Int = 0
    public private(set) var activeReceivedBytes: Int = 0
    public private(set) var activeTotalBytes: Int = 0
    public private(set) var activeBytesPerSecond: Double = 0
    public private(set) var isRefreshingList: Bool = false
    public private(set) var deletingSessionId: UInt32?
    public private(set) var statusMessage: String = "就绪"
    public private(set) var autoSyncSuppressedUntilRescan: Bool = false
    public private(set) var autoSyncCooldownUntil: Date?

    public init() {}

    public var isSyncing: Bool {
        activeSessionId != nil || !pendingQueue.isEmpty
    }

    public var isBusy: Bool {
        isSyncing || isRefreshingList || deletingSessionId != nil
    }

    public var unsyncedCount: Int {
        deviceFiles.filter { !(rowStatuses[$0.sessionId]?.isSynced ?? false) }.count
    }

    public var unsyncedTotalBytes: UInt64 {
        deviceFiles.reduce(UInt64(0)) { acc, entry in
            if rowStatuses[entry.sessionId]?.isSynced ?? false {
                return acc
            }
            return acc + UInt64(entry.size)
        }
    }

    public var shouldRecommendWiFi: Bool {
        authPhase.isAuthenticated && unsyncedCount > 0 && unsyncedTotalBytes >= Self.wifiRecommendedThresholdBytes
    }

    public var syncedCount: Int {
        deviceFiles.filter { rowStatuses[$0.sessionId]?.isSynced ?? false }.count
    }

    public var batchProgress: V20BatchSyncProgress? {
        guard let activeId = activeSessionId, batchTotalCount > 0 else { return nil }
        let idx = min(batchTotalCount, batchCompletedCount + batchFailedCount + 1)
        return V20BatchSyncProgress(
            currentIndex: idx,
            totalCount: batchTotalCount,
            currentSessionId: activeId,
            receivedBytes: activeReceivedBytes,
            totalBytes: activeTotalBytes,
            bytesPerSecond: activeBytesPerSecond,
            completedCount: batchCompletedCount,
            failedCount: batchFailedCount
        )
    }

    // MARK: - Auto-Connect Guard (Never Infinite-Loops Fighting Phone App)

    public func shouldAutoConnect(
        candidate: Candidate,
        credentials: V20CredentialSummary?,
        autoSyncEnabled: Bool,
        now: Date = Date()
    ) -> Bool {
        guard autoSyncEnabled,
              !autoSyncSuppressedUntilRescan,
              authPhase == .idle,
              let credentials,
              candidate.canRequestConnection,
              let adv = candidate.plaudAdv,
              adv.bindState == .bound,
              credentials.matches(serialNumber: adv.serialNumber) else {
            return false
        }
        if let cooldown = autoSyncCooldownUntil, now < cooldown {
            return false
        }
        return true
    }

    public mutating func resetForFreshScan() {
        autoSyncSuppressedUntilRescan = false
        autoSyncCooldownUntil = nil
    }

    // MARK: - Connection & Handshake Transitions

    public mutating func beginConnecting(now: Date = Date()) {
        authPhase = .connecting
        autoSyncCooldownUntil = now.addingTimeInterval(Self.autoSyncCooldownSeconds)
        statusMessage = "正在连接 NotePin S…"
    }

    public mutating func validateBindStateForHandshake(_ bindState: PlaudBindState) -> Bool {
        do {
            try V20BleCommandGuard.validateBindState(bindState)
            return true
        } catch {
            authPhase = .blockedUnbound(bindState)
            autoSyncSuppressedUntilRescan = true
            statusMessage = "安全拦截：设备绑定态为「\(bindState.label)」（非 bindCode=1），已拒绝握手以保护设备。"
            return false
        }
    }

    public mutating func beginPreHandshake() {
        authPhase = .preHandshake
        statusMessage = "正在校验设备静态签名与会话密钥（0xFE10 → 0xFE12）…"
    }

    public mutating func beginCommandHandshake() {
        authPhase = .handshaking
        statusMessage = "正在完成 V20 加密握手（cmd 1）…"
    }

    @discardableResult
    public mutating func applyHandshakeResponse(_ response: V20HandshakeResponse) -> Bool {
        switch response.status {
        case 0:
            authPhase = .authenticated(response)
            statusMessage = "V\(response.protocolVersion) 鉴权成功，准备读取机身录音清单。"
            return true
        case 2:
            authPhase = .recordingActive
            autoSyncSuppressedUntilRescan = true
            statusMessage = "设备正在录音，暂不打断同步。请停止录音后再刷新或重新连接。"
            return false
        case 1:
            authPhase = .failed("bindToken 不匹配（status=1），请确认导入的是当前绑定账号的账号授权。")
            autoSyncSuppressedUntilRescan = true
            statusMessage = authPhase.label
            return false
        default:
            authPhase = .failed("设备拒绝握手（status=\(response.status)）。")
            autoSyncSuppressedUntilRescan = true
            statusMessage = authPhase.label
            return false
        }
    }

    public mutating func failAuth(_ reason: String, suppressAutoSync: Bool = true) {
        authPhase = .failed(reason)
        if suppressAutoSync {
            autoSyncSuppressedUntilRescan = true
        }
        statusMessage = "V20 鉴权失败：\(reason)"
    }

    // MARK: - Device File List & Incremental Queue Scheduling

    public mutating func setRefreshingList(_ refreshing: Bool) {
        isRefreshingList = refreshing
        if refreshing {
            statusMessage = "正在读取 NotePin S 机身录音列表（cmd 26）…"
        }
    }

    /// Updates the device file list (deduplicated, sorted newest-first) and reconciles local disk sync state.
    /// Returns the ordered list of unsynced entries eligible for incremental sync.
    @discardableResult
    public mutating func applyFileList(
        _ entries: [V20BleFileEntry],
        syncedMap: [UInt32: String]
    ) -> [V20BleFileEntry] {
        isRefreshingList = false
        var uniqueById: [UInt32: V20BleFileEntry] = [:]
        for entry in entries {
            uniqueById[entry.sessionId] = entry
        }
        let sorted = uniqueById.values.sorted { $0.sessionId > $1.sessionId }
        deviceFiles = sorted

        var nextStatuses: [UInt32: V20RecordingRowStatus] = [:]
        for entry in sorted {
            if let fileName = syncedMap[entry.sessionId] {
                nextStatuses[entry.sessionId] = .synced(fileName: fileName)
            } else if activeSessionId == entry.sessionId, let existing = rowStatuses[entry.sessionId] {
                nextStatuses[entry.sessionId] = existing
            } else if pendingQueue.contains(entry.sessionId) {
                nextStatuses[entry.sessionId] = .queued
            } else {
                nextStatuses[entry.sessionId] = .notSynced
            }
        }
        rowStatuses = nextStatuses

        let unsynced = sorted.filter { !(nextStatuses[$0.sessionId]?.isSynced ?? false) }
        if sorted.isEmpty {
            statusMessage = "机身当前没有录音文件。"
        } else if unsynced.isEmpty {
            statusMessage = "机身共 \(sorted.count) 条录音，已全部同步到本地。"
        } else {
            statusMessage = "机身共 \(sorted.count) 条录音，其中 \(unsynced.count) 条未同步。"
        }
        return unsynced
    }

    /// Enqueues all currently unsynced recordings for serial BLE pull (never auto-deletes any device file).
    @discardableResult
    public mutating func enqueueAllUnsynced() -> [UInt32] {
        guard authPhase.isAuthenticated, !isSyncing, deletingSessionId == nil else { return [] }
        let ids = deviceFiles
            .filter { !(rowStatuses[$0.sessionId]?.isSynced ?? false) }
            .map(\.sessionId)
        guard !ids.isEmpty else {
            statusMessage = "所有机身录音均已同步，无需重复拉取。"
            return []
        }
        pendingQueue = ids
        batchTotalCount = ids.count
        batchCompletedCount = 0
        batchFailedCount = 0
        for id in ids {
            rowStatuses[id] = .queued
        }
        statusMessage = "已排队 \(ids.count) 条新录音，准备开始增量同步…"
        return ids
    }

    /// Enqueues a specific ordered subset of recordings for serial BLE pull (used when seamlessly falling back from Wi-Fi).
    @discardableResult
    public mutating func enqueueSessions(_ sessionIds: [UInt32]) -> [UInt32] {
        guard authPhase.isAuthenticated, !isSyncing, deletingSessionId == nil else { return [] }
        let knownIds = Set(deviceFiles.map(\.sessionId))
        var ordered: [UInt32] = []
        var seen = Set<UInt32>()
        for id in sessionIds where knownIds.contains(id) && seen.insert(id).inserted {
            if !(rowStatuses[id]?.isSynced ?? false) {
                ordered.append(id)
            }
        }
        guard !ordered.isEmpty else {
            statusMessage = "目标录音均已同步，无需重复拉取。"
            return []
        }
        pendingQueue = ordered
        batchTotalCount = ordered.count
        batchCompletedCount = 0
        batchFailedCount = 0
        for id in ordered {
            rowStatuses[id] = .queued
        }
        statusMessage = "已回退蓝牙同步：排队 \(ordered.count) 条剩余录音…"
        return ordered
    }

    /// Marks a recording as synced when completed by an external transport (e.g. Wi-Fi Fast Transfer)
    /// sharing the same `RecordingSyncStore`.
    public mutating func markFileSyncedExternally(sessionId: UInt32, fileName: String) {
        if deviceFiles.contains(where: { $0.sessionId == sessionId }) {
            rowStatuses[sessionId] = .synced(fileName: fileName)
        }
    }

    /// Enqueues a single recording for manual pull (even if re-syncing after local deletion).
    @discardableResult
    public mutating func enqueueSingle(sessionId: UInt32) -> Bool {
        guard authPhase.isAuthenticated, !isSyncing, deletingSessionId == nil,
              deviceFiles.contains(where: { $0.sessionId == sessionId }) else {
            return false
        }
        pendingQueue = [sessionId]
        batchTotalCount = 1
        batchCompletedCount = 0
        batchFailedCount = 0
        rowStatuses[sessionId] = .queued
        statusMessage = "准备同步录音 \(V20RecordingNaming.displayTimestamp(for: sessionId))…"
        return true
    }

    public mutating func popNextToSync() -> V20BleFileEntry? {
        guard activeSessionId == nil else { return nil }
        while !pendingQueue.isEmpty {
            let nextId = pendingQueue.removeFirst()
            if let entry = deviceFiles.first(where: { $0.sessionId == nextId }) {
                activeSessionId = nextId
                activeReceivedBytes = 0
                activeTotalBytes = Int(entry.size)
                activeBytesPerSecond = 0
                rowStatuses[nextId] = .syncing(receivedBytes: 0, totalBytes: Int(entry.size), bytesPerSecond: 0)
                statusMessage = "正在同步第 \(batchCompletedCount + batchFailedCount + 1)/\(max(1, batchTotalCount)) 条录音…"
                return entry
            }
        }
        finishBatchIfIdle()
        return nil
    }

    public mutating func updateTransferProgress(
        sessionId: UInt32,
        receivedBytes: Int,
        totalBytes: Int,
        bytesPerSecond: Double
    ) {
        guard activeSessionId == sessionId else { return }
        activeReceivedBytes = receivedBytes
        activeTotalBytes = totalBytes
        activeBytesPerSecond = bytesPerSecond
        rowStatuses[sessionId] = .syncing(
            receivedBytes: receivedBytes,
            totalBytes: totalBytes,
            bytesPerSecond: bytesPerSecond
        )
    }

    public mutating func completeActiveFile(sessionId: UInt32, savedFileName: String) {
        guard activeSessionId == sessionId else { return }
        activeSessionId = nil
        activeReceivedBytes = 0
        activeTotalBytes = 0
        activeBytesPerSecond = 0
        batchCompletedCount += 1
        rowStatuses[sessionId] = .synced(fileName: savedFileName)
        finishBatchIfIdle()
    }

    public mutating func failActiveFile(sessionId: UInt32, reason: String) {
        guard activeSessionId == sessionId else { return }
        activeSessionId = nil
        activeReceivedBytes = 0
        activeTotalBytes = 0
        activeBytesPerSecond = 0
        batchFailedCount += 1
        rowStatuses[sessionId] = .failed(reason)
        finishBatchIfIdle()
    }

    public mutating func cancelSync(userInitiated: Bool = true) {
        if let active = activeSessionId, case .syncing = rowStatuses[active] {
            rowStatuses[active] = .notSynced
        }
        for queued in pendingQueue where rowStatuses[queued] == .queued {
            rowStatuses[queued] = .notSynced
        }
        activeSessionId = nil
        pendingQueue.removeAll()
        batchTotalCount = 0
        batchCompletedCount = 0
        batchFailedCount = 0
        activeReceivedBytes = 0
        activeTotalBytes = 0
        activeBytesPerSecond = 0
        if userInitiated {
            autoSyncSuppressedUntilRescan = true
            statusMessage = "已取消当前同步（机身原文件完好保留）。"
        }
    }

    private mutating func finishBatchIfIdle() {
        guard activeSessionId == nil, pendingQueue.isEmpty else { return }
        if batchTotalCount > 0 {
            if batchFailedCount == 0 {
                statusMessage = "增量同步完成：成功导出 \(batchCompletedCount) 条 .ogg 录音（机身原文件保留）。"
            } else {
                statusMessage = "同步结束：成功 \(batchCompletedCount) 条，失败 \(batchFailedCount) 条。"
            }
            batchTotalCount = 0
            batchCompletedCount = 0
            batchFailedCount = 0
        }
    }

    // MARK: - Controlled Manual Deletion State

    public mutating func beginDeleting(sessionId: UInt32) -> Bool {
        guard authPhase.isAuthenticated, !isSyncing, deletingSessionId == nil,
              deviceFiles.contains(where: { $0.sessionId == sessionId }) else {
            return false
        }
        deletingSessionId = sessionId
        rowStatuses[sessionId] = .deleting
        statusMessage = "正在发送单条删除指令（cmd 30）…"
        return true
    }

    public mutating func finishDeleting(sessionId: UInt32, response: V20DeleteFileResponse, fallbackSyncedFileName: String?) {
        guard deletingSessionId == sessionId else { return }
        deletingSessionId = nil
        if response.succeeded {
            deviceFiles.removeAll { $0.sessionId == sessionId }
            rowStatuses.removeValue(forKey: sessionId)
            statusMessage = "已从 NotePin S 机身删除录音（sessionId=\(sessionId)）。"
        } else {
            if let fileName = fallbackSyncedFileName {
                rowStatuses[sessionId] = .synced(fileName: fileName)
            } else {
                rowStatuses[sessionId] = .failed(response.statusDescription)
            }
            statusMessage = response.statusDescription
        }
    }

    public mutating func failDeleting(sessionId: UInt32, reason: String, fallbackSyncedFileName: String?) {
        guard deletingSessionId == sessionId else { return }
        deletingSessionId = nil
        if let fileName = fallbackSyncedFileName {
            rowStatuses[sessionId] = .synced(fileName: fileName)
        } else {
            rowStatuses[sessionId] = .failed(reason)
        }
        statusMessage = "删除机身录音失败：\(reason)"
    }

    public mutating func resetOnDisconnect(reason: String? = nil, suppressAutoSync: Bool = false) {
        cancelSync(userInitiated: false)
        isRefreshingList = false
        deletingSessionId = nil
        deviceFiles.removeAll()
        rowStatuses.removeAll()
        authPhase = .idle
        if suppressAutoSync {
            autoSyncSuppressedUntilRescan = true
        }
        if let reason, !reason.isEmpty {
            statusMessage = reason
        } else {
            statusMessage = "已断开连接。"
        }
    }
}
