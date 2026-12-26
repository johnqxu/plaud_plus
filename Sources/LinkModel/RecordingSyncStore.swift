// SPDX-License-Identifier: MPL-2.0
import Foundation
import Security

// MARK: - Recording Naming & Timestamp Helpers (sessionId = Unix Epoch Seconds)

public enum V20RecordingNaming {
    /// 2020-01-01T00:00:00Z ..< 2100-01-01T00:00:00Z.
    public static let minPlausibleEpochSeconds: UInt32 = 1_577_836_800
    public static let maxPlausibleEpochSeconds: UInt32 = 4_102_444_800

    public static func isPlausibleEpochSeconds(_ sessionId: UInt32) -> Bool {
        sessionId >= minPlausibleEpochSeconds && sessionId <= maxPlausibleEpochSeconds
    }

    public static func recordingDate(for sessionId: UInt32) -> Date? {
        guard isPlausibleEpochSeconds(sessionId) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(sessionId))
    }

    /// Generates `plaud_YYYYMMDD_HHmmss_<sessionId>.ogg` when `sessionId` is a plausible Unix Epoch timestamp,
    /// gracefully falling back to `plaud_<sessionId>.ogg` otherwise.
    public static func suggestedFilename(for sessionId: UInt32, timeZone: TimeZone = .current) -> String {
        guard let date = recordingDate(for: sessionId) else {
            return "plaud_\(sessionId).ogg"
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let y = c.year ?? 1970
        let mo = c.month ?? 1
        let d = c.day ?? 1
        let h = c.hour ?? 0
        let mi = c.minute ?? 0
        let s = c.second ?? 0
        return String(format: "plaud_%04d%02d%02d_%02d%02d%02d_%u.ogg", y, mo, d, h, mi, s, sessionId)
    }

    public static func displayTimestamp(for sessionId: UInt32, timeZone: TimeZone = .current) -> String {
        guard let date = recordingDate(for: sessionId) else {
            return "会话 #\(sessionId)"
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    public static func sceneLabel(_ scene: UInt8) -> String {
        switch scene {
        case 1: "面对面"
        case 2: "通话"
        case 3: "会议"
        default: "场景 \(scene)"
        }
    }

    public static func formatByteSize(_ bytes: UInt64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024 { return String(format: "%.2f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }
}

// MARK: - Sync Store Errors & Index Records

public enum RecordingSyncStoreError: Error, Equatable, CustomStringConvertible, Sendable {
    case incompleteDownload(expected: Int, actual: Int)
    case crc16Mismatch(expected: UInt16, actual: UInt16)
    case invalidOggOutput
    case ioFailure(String)

    public var description: String {
        switch self {
        case .incompleteDownload(let expected, let actual):
            return "音频下载不完整（收到 \(actual)/\(expected) B），已丢弃未落盘。"
        case .crc16Mismatch(let expected, let actual):
            return String(format: "传输 CRC-16 校验失败（设备 0x%04X vs 本机 0x%04X），已丢弃未落盘。", expected, actual)
        case .invalidOggOutput:
            return "解密后的 .ogg 音频流魔数或页 CRC-32 校验未通过，已阻止写入损坏文件。"
        case .ioFailure(let reason):
            return "本地文件写入失败：\(reason)"
        }
    }
}

/// Strictly non-sensitive sync ledger entry (never contains credentials, tokens, or full serial numbers).
public struct SyncedRecordingRecord: Codable, Equatable, Sendable {
    public let sessionId: UInt32
    public let fileName: String
    public let deviceByteSize: UInt32
    public let oggByteSize: Int
    public let oggSHA256Prefix: String
    public let syncedAt: Date

    public init(
        sessionId: UInt32,
        fileName: String,
        deviceByteSize: UInt32,
        oggByteSize: Int,
        oggSHA256Prefix: String,
        syncedAt: Date
    ) {
        self.sessionId = sessionId
        self.fileName = fileName
        self.deviceByteSize = deviceByteSize
        self.oggByteSize = oggByteSize
        self.oggSHA256Prefix = oggSHA256Prefix
        self.syncedAt = syncedAt
    }
}

private struct SyncIndexDocument: Codable {
    let schemaVersion: Int
    let records: [SyncedRecordingRecord]
}

// MARK: - RecordingSyncStore

/// Manages the local export directory, incremental `sessionId` deduplication index (verified against disk presence),
/// and atomic `.ogg` write-then-rename persistence. Shared safely across BLE and Wi-Fi Fast Transfer engines.
public final class RecordingSyncStore: @unchecked Sendable {
    public static let indexFileName = ".plaud-plus-sync-index.json"
    public static let exportDirectoryDefaultsKey = "plaudplus.exportDirectoryPath"
    public static let autoSyncDefaultsKey = "plaudplus.autoIncrementalSyncEnabled"
    public static let preferWiFiOnAutoSyncDefaultsKey = "plaudplus.preferWiFiFastTransferOnAutoSync"

    private let lock = NSLock()
    private let fileManager: FileManager
    private let defaults: UserDefaults
    private var _exportDirectory: URL
    public var exportDirectory: URL {
        lock.withLock { _exportDirectory }
    }
    private var recordsBySession: [UInt32: SyncedRecordingRecord] = [:]

    public static func defaultExportDirectory(fileManager: FileManager = .default) -> URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Documents", isDirectory: true)
        return docs.appendingPathComponent("Plaud Plus", isDirectory: true)
    }

    public init(
        exportDirectory: URL? = nil,
        defaults: UserDefaults = .standard,
        loadIndexOnInit: Bool = true,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        self.defaults = defaults
        if let explicit = exportDirectory {
            self._exportDirectory = explicit
        } else if let saved = defaults.string(forKey: Self.exportDirectoryDefaultsKey), !saved.isEmpty {
            self._exportDirectory = URL(fileURLWithPath: saved, isDirectory: true)
        } else {
            self._exportDirectory = Self.defaultExportDirectory(fileManager: fileManager)
        }
        if loadIndexOnInit { reloadIndex() }
    }

    public var autoSyncEnabled: Bool {
        get {
            if defaults.object(forKey: Self.autoSyncDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.autoSyncDefaultsKey)
        }
        set {
            defaults.set(newValue, forKey: Self.autoSyncDefaultsKey)
        }
    }

    /// Whether auto-sync after connect should launch Wi-Fi Fast Transfer (default `true`)
    /// instead of immediately streaming audio over slow BLE.
    public var preferWiFiOnAutoSync: Bool {
        get {
            if defaults.object(forKey: Self.preferWiFiOnAutoSyncDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.preferWiFiOnAutoSyncDefaultsKey)
        }
        set {
            defaults.set(newValue, forKey: Self.preferWiFiOnAutoSyncDefaultsKey)
        }
    }

    public var indexFileURL: URL {
        exportDirectory.appendingPathComponent(Self.indexFileName, isDirectory: false)
    }

    public func setExportDirectory(_ url: URL) {
        let standardized = url.standardizedFileURL
        lock.withLock {
            _exportDirectory = standardized
        }
        defaults.set(standardized.path, forKey: Self.exportDirectoryDefaultsKey)
        reloadIndex()
    }

    public func ensureExportDirectoryExists() throws {
        let dir = exportDirectory
        do {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw RecordingSyncStoreError.ioFailure(error.localizedDescription)
        }
    }

    public func reloadIndex() {
        lock.withLock {
            recordsBySession.removeAll()
            let idxURL = _exportDirectory.appendingPathComponent(Self.indexFileName, isDirectory: false)
            guard let data = try? Data(contentsOf: idxURL) else { return }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let doc = try? decoder.decode(SyncIndexDocument.self, from: data) else { return }
            for rec in doc.records {
                recordsBySession[rec.sessionId] = rec
            }
        }
    }

    /// Returns the local `.ogg` URL ONLY if the session is indexed AND the target file still exists on disk (non-empty).
    /// If the user deleted the local `.ogg` file, returns `nil` so incremental sync can pull it again.
    public func syncedFileURL(for sessionId: UInt32) -> URL? {
        let candidate: URL? = lock.withLock {
            guard let record = recordsBySession[sessionId] else { return nil }
            return _exportDirectory.appendingPathComponent(record.fileName, isDirectory: false)
        }
        guard let fileURL = candidate else { return nil }
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        if let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber, size.intValue > 0 {
            return fileURL
        }
        return nil
    }

    public func isSynced(sessionId: UInt32) -> Bool {
        syncedFileURL(for: sessionId) != nil
    }

    /// Returns a map of `sessionId -> fileName` for all sessions currently verified present on disk.
    public func verifiedSyncedMap(for sessionIds: [UInt32]) -> [UInt32: String] {
        var result: [UInt32: String] = [:]
        for sid in sessionIds {
            if let url = syncedFileURL(for: sid) {
                result[sid] = url.lastPathComponent
            }
        }
        return result
    }

    /// Filters device entries to only those not currently present locally on disk.
    public func unsyncedEntries(from entries: [V20BleFileEntry]) -> [V20BleFileEntry] {
        entries.filter { !isSynced(sessionId: $0.sessionId) }
    }

    public func record(for sessionId: UInt32) -> SyncedRecordingRecord? {
        guard isSynced(sessionId: sessionId) else { return nil }
        return lock.withLock { recordsBySession[sessionId] }
    }

    /// Validates completeness, decrypts the 512 B `PLAUD.AI` E2EE payload into a verified `.ogg` stream,
    /// writes to a same-directory temporary file, and atomically moves it into place before updating the index.
    @discardableResult
    public func saveDecryptedRecording(
        entry: V20BleFileEntry,
        rawEncryptedAudio: Data,
        privateKey: SecKey,
        defaultChannels: Int = 1,
        expectedCRC16: UInt16? = nil,
        strictCRC16: Bool = false,
        timeZone: TimeZone = .current,
        now: Date = Date(),
        beforeCommitHook: ((URL) throws -> Void)? = nil
    ) throws -> SyncedRecordingRecord {
        if entry.size > 0 && rawEncryptedAudio.count != Int(entry.size) {
            throw RecordingSyncStoreError.incompleteDownload(expected: Int(entry.size), actual: rawEncryptedAudio.count)
        }
        if strictCRC16, let expected = expectedCRC16, expected != 0xFFFF {
            let actual = V20WireCodec.crc16CCITT(rawEncryptedAudio)
            if actual != expected {
                throw RecordingSyncStoreError.crc16Mismatch(expected: expected, actual: actual)
            }
        }

        let decrypted = try V20E2EEDecryptor.decryptRecording(
            rawEncryptedAudio,
            privateKey: privateKey,
            defaultChannels: defaultChannels
        )
        guard decrypted.oggData.prefix(4) == Data("OggS".utf8), decrypted.oggCRCValid else {
            throw RecordingSyncStoreError.invalidOggOutput
        }

        let dir = exportDirectory
        try ensureExportDirectoryExists()

        let finalName = V20RecordingNaming.suggestedFilename(for: entry.sessionId, timeZone: timeZone)
        let finalURL = dir.appendingPathComponent(finalName, isDirectory: false)
        let tempURL = dir.appendingPathComponent(
            ".plaud-tmp-\(entry.sessionId)-\(UUID().uuidString).ogg.part",
            isDirectory: false
        )

        var committed = false
        defer {
            if !committed {
                try? fileManager.removeItem(at: tempURL)
            }
        }

        do {
            try decrypted.oggData.write(to: tempURL, options: [.withoutOverwriting])
            if let beforeCommitHook {
                try beforeCommitHook(tempURL)
            }
            if fileManager.fileExists(atPath: finalURL.path) {
                _ = try fileManager.replaceItemAt(finalURL, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: finalURL)
            }
            committed = true
        } catch let e as RecordingSyncStoreError {
            throw e
        } catch {
            throw RecordingSyncStoreError.ioFailure(error.localizedDescription)
        }

        let record = SyncedRecordingRecord(
            sessionId: entry.sessionId,
            fileName: finalName,
            deviceByteSize: entry.size,
            oggByteSize: decrypted.oggData.count,
            oggSHA256Prefix: V20Redactor.sha256Prefix(decrypted.oggData),
            syncedAt: now
        )
        try lock.withLock {
            recordsBySession[entry.sessionId] = record
            try persistIndexLocked()
        }
        return record
    }

    private func persistIndexLocked() throws {
        // Only keep records whose files actually exist on disk to prevent unbounded stale index growth
        let dir = _exportDirectory
        let liveRecords = recordsBySession.values
            .filter { fileManager.fileExists(atPath: dir.appendingPathComponent($0.fileName).path) }
            .sorted { $0.sessionId > $1.sessionId }
        recordsBySession = Dictionary(uniqueKeysWithValues: liveRecords.map { ($0.sessionId, $0) })

        let doc = SyncIndexDocument(schemaVersion: 1, records: liveRecords)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let idxURL = dir.appendingPathComponent(Self.indexFileName, isDirectory: false)
        do {
            let data = try encoder.encode(doc)
            try data.write(to: idxURL, options: .atomic)
        } catch {
            throw RecordingSyncStoreError.ioFailure(error.localizedDescription)
        }
    }
}
