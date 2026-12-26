// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Represents a local `.ogg` recording synced into the Plaud Plus export directory.
public struct LocalAudioRecording: Equatable, Identifiable, Sendable {
    public let url: URL
    public let fileName: String
    public let stem: String
    public let sessionId: UInt32?
    public let byteSize: UInt64
    public let modifiedAt: Date
    public var cachedTranscript: TranscriptDocument?

    public var id: String { url.standardizedFileURL.path }

    public var displayTitle: String {
        if let sid = sessionId {
            return V20RecordingNaming.displayTimestamp(for: sid)
        }
        return stem
    }

    public init(
        url: URL,
        fileName: String,
        stem: String,
        sessionId: UInt32?,
        byteSize: UInt64,
        modifiedAt: Date,
        cachedTranscript: TranscriptDocument? = nil
    ) {
        self.url = url
        self.fileName = fileName
        self.stem = stem
        self.sessionId = sessionId
        self.byteSize = byteSize
        self.modifiedAt = modifiedAt
        self.cachedTranscript = cachedTranscript
    }
}

/// Manages local transcript JSON caches stored alongside the Plaud Plus `.ogg` export directory
/// (under `.plaud-transcripts/<stem>.transcript.json`) so original `.ogg` files are never touched
/// and reopening Plaud Plus loads historical transcripts instantaneously.
public final class TranscriptionStore: @unchecked Sendable {
    public static let cacheFolderName = ".plaud-transcripts"

    private let lock = NSLock()
    private let fileManager: FileManager
    private var _exportDirectory: URL

    public var exportDirectory: URL {
        lock.withLock { _exportDirectory }
    }

    public var transcriptCacheDirectory: URL {
        exportDirectory.appendingPathComponent(Self.cacheFolderName, isDirectory: true)
    }

    public init(exportDirectory: URL, fileManager: FileManager = .default) {
        self._exportDirectory = exportDirectory.standardizedFileURL
        self.fileManager = fileManager
    }

    public func setExportDirectory(_ url: URL) {
        lock.withLock {
            _exportDirectory = url.standardizedFileURL
        }
    }

    public func transcriptJSONURL(for audioURL: URL) -> URL {
        let stem = audioURL.deletingPathExtension().lastPathComponent
        return transcriptCacheDirectory.appendingPathComponent("\(stem).transcript.json", isDirectory: false)
    }

    public func hasCachedTranscript(for audioURL: URL) -> Bool {
        fileManager.fileExists(atPath: transcriptJSONURL(for: audioURL).path)
    }

    public func loadTranscript(for audioURL: URL) -> TranscriptDocument? {
        let jsonURL = transcriptJSONURL(for: audioURL)
        guard let data = try? Data(contentsOf: jsonURL) else { return nil }
        return try? JSONDecoder().decode(TranscriptDocument.self, from: data)
    }

    @discardableResult
    public func saveTranscript(_ document: TranscriptDocument, for audioURL: URL) throws -> URL {
        let cacheDir = transcriptCacheDirectory
        try fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let targetURL = transcriptJSONURL(for: audioURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)
        try data.write(to: targetURL, options: .atomic)
        return targetURL
    }

    public func deleteCachedTranscript(for audioURL: URL) throws {
        let url = transcriptJSONURL(for: audioURL)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    /// Lists all `.ogg` files in `exportDirectory` sorted newest-first, attaching cached transcripts when present.
    public func scanLocalRecordings() -> [LocalAudioRecording] {
        let dir = exportDirectory
        guard let items = try? fileManager.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var recordings: [LocalAudioRecording] = []
        for url in items where url.pathExtension.lowercased() == "ogg" {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile != false else { continue }
            let fileName = url.lastPathComponent
            let stem = url.deletingPathExtension().lastPathComponent
            let sessionId = Self.extractSessionId(fromStem: stem)
            let size = UInt64(max(0, values?.fileSize ?? 0))
            let mtime = values?.contentModificationDate ?? Date.distantPast
            let cached = loadTranscript(for: url)
            recordings.append(
                LocalAudioRecording(
                    url: url.standardizedFileURL,
                    fileName: fileName,
                    stem: stem,
                    sessionId: sessionId,
                    byteSize: size,
                    modifiedAt: mtime,
                    cachedTranscript: cached
                )
            )
        }

        return recordings.sorted { lhs, rhs in
            if let l = lhs.sessionId, let r = rhs.sessionId, l != r {
                return l > r
            }
            if lhs.modifiedAt != rhs.modifiedAt {
                return lhs.modifiedAt > rhs.modifiedAt
            }
            return lhs.fileName > rhs.fileName
        }
    }

    public static func extractSessionId(fromStem stem: String) -> UInt32? {
        let parts = stem.split(separator: "_")
        guard let last = parts.last, let sid = UInt32(last), V20RecordingNaming.isPlausibleEpochSeconds(sid) else {
            return nil
        }
        return sid
    }
}

// MARK: - External Storage & Orbit Vault Path Safety Guards

public enum SpeechStorageGuard {
    /// Returns true if `path` resolves inside the current user's home directory (`~/`).
    public static func isUnderHomeDirectory(_ path: String, homePath: String = NSHomeDirectory()) -> Bool {
        let resolvedHome = URL(fileURLWithPath: homePath).standardizedFileURL.resolvingSymlinksInPath().path
        let expanded = (path as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
        if resolved == resolvedHome { return true }
        let prefix = resolvedHome.hasSuffix("/") ? resolvedHome : resolvedHome + "/"
        return resolved.hasPrefix(prefix)
    }

    /// Validates external-disk storage and speech-worker script availability without ever touching `~/`.
    public static func inspectHealth(
        config: SpeechWorkerConfiguration,
        fileManager: FileManager = .default,
        homePath: String = NSHomeDirectory(),
        searchBaseDirectories: [URL]? = nil
    ) -> ExternalStorageHealth {
        let speechRoot = (config.speechRootPath as NSString).expandingTildeInPath
        let safeOutsideHome = !isUnderHomeDirectory(speechRoot, homePath: homePath)
        if !safeOutsideHome {
            return ExternalStorageHealth(
                isReady: false,
                speechRootPath: speechRoot,
                resolvedWorkerScriptPath: nil,
                externalVolumeMounted: false,
                isSafeOutsideHome: false,
                venvReady: false,
                diarizenVenvReady: false,
                summary: "存储路径不安全（位于内置盘主目录）",
                blockingReason: "安全红线拦截：语音模型与缓存目录不可位于用户主目录 ~/ 下，请使用外置盘 /Volumes/Speech/Models/speech。"
            )
        }

        let volumePrefix = SpeechWorkerConfiguration.defaultExternalVolumePath
        let requiresDefaultVolume = speechRoot.hasPrefix(volumePrefix)
        let volumeMounted = !requiresDefaultVolume || fileManager.fileExists(atPath: volumePrefix)
        if !volumeMounted {
            return ExternalStorageHealth(
                isReady: false,
                speechRootPath: speechRoot,
                resolvedWorkerScriptPath: nil,
                externalVolumeMounted: false,
                isSafeOutsideHome: true,
                venvReady: false,
                diarizenVenvReady: false,
                summary: "外置盘未挂载",
                blockingReason: "未检测到外置盘 \(volumePrefix) 挂载。为保护内置盘空间，已安全拦截转写任务，请先连接外置盘后重试。"
            )
        }

        let rootExists = fileManager.fileExists(atPath: speechRoot)
        let venvPython = URL(fileURLWithPath: speechRoot).appendingPathComponent("venv/bin/python").path
        let diarizenPython = URL(fileURLWithPath: speechRoot).appendingPathComponent("venv-diarizen/bin/python").path
        let venvReady = fileManager.isExecutableFile(atPath: venvPython)
        let diarizenReady = fileManager.isExecutableFile(atPath: diarizenPython)
        let resolvedScript = resolveWorkerScriptPath(
            explicitPath: config.workerScriptPath,
            fileManager: fileManager,
            searchBaseDirectories: searchBaseDirectories
        )

        if !rootExists || !venvReady {
            return ExternalStorageHealth(
                isReady: false,
                speechRootPath: speechRoot,
                resolvedWorkerScriptPath: resolvedScript,
                externalVolumeMounted: volumeMounted,
                isSafeOutsideHome: true,
                venvReady: venvReady,
                diarizenVenvReady: diarizenReady,
                summary: "外置盘语音环境未初始化",
                blockingReason: "外置盘已挂载，但未找到语音运行环境 \(venvPython)。请先运行 speech-worker/scripts/setup_env.sh。"
            )
        }

        if resolvedScript == nil {
            return ExternalStorageHealth(
                isReady: false,
                speechRootPath: speechRoot,
                resolvedWorkerScriptPath: nil,
                externalVolumeMounted: volumeMounted,
                isSafeOutsideHome: true,
                venvReady: venvReady,
                diarizenVenvReady: diarizenReady,
                summary: "未找到 speech-worker 脚本",
                blockingReason: "未定位到 speech-worker/scripts/run_worker.sh，请在「转写设置」中指定 speech-worker 脚本路径。"
            )
        }

        if config.selectedEngine == .g2Diarizen && !diarizenReady {
            return ExternalStorageHealth(
                isReady: false,
                speechRootPath: speechRoot,
                resolvedWorkerScriptPath: resolvedScript,
                externalVolumeMounted: volumeMounted,
                isSafeOutsideHome: true,
                venvReady: venvReady,
                diarizenVenvReady: false,
                summary: "缺少 DiariZen 隔离环境",
                blockingReason: "G2 主力引擎需要外置盘隔离环境 \(diarizenPython)，请运行 setup_env.sh 或临时切换 G3/G4。"
            )
        }

        return ExternalStorageHealth(
            isReady: true,
            speechRootPath: speechRoot,
            resolvedWorkerScriptPath: resolvedScript,
            externalVolumeMounted: volumeMounted,
            isSafeOutsideHome: true,
            venvReady: venvReady,
            diarizenVenvReady: diarizenReady,
            summary: "外置盘已就绪（G2/G3/G4 可用）",
            blockingReason: nil
        )
    }

    public static func resolveWorkerScriptPath(
        explicitPath: String,
        fileManager: FileManager = .default,
        searchBaseDirectories: [URL]? = nil
    ) -> String? {
        // Packaged previews always run their signed, version-matched Python sources.
        if searchBaseDirectories == nil, let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("speech-worker/scripts/run_worker.sh"),
           fileManager.isExecutableFile(atPath: bundled.path) {
            return bundled.path
        }
        let trimmed = explicitPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if fileManager.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }

        var bases: [URL] = []
        if let custom = searchBaseDirectories {
            bases.append(contentsOf: custom)
        } else {
            bases.append(URL(fileURLWithPath: fileManager.currentDirectoryPath))
            if let bundleExec = Bundle.main.executableURL {
                var cursor = bundleExec.deletingLastPathComponent()
                for _ in 0..<8 {
                    bases.append(cursor)
                    cursor = cursor.deletingLastPathComponent()
                }
            }
            if let resURL = Bundle.main.resourceURL {
                bases.append(resURL)
            }
        }

        let relativeCandidates = [
            "speech-worker/scripts/run_worker.sh",
            "scripts/run_worker.sh",
        ]

        for base in bases {
            for rel in relativeCandidates {
                let candidate = base.appendingPathComponent(rel).standardizedFileURL.path
                if fileManager.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }
}

public enum OrbitPathGuard {
    /// Validates that an Orbit archive destination is explicitly confirmed by the user before writing.
    public static func validateExportAuthorization(
        outRoot: String,
        userExplicitlyConfirmed: Bool
    ) throws {
        let trimmed = outRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SpeechBridgeError.invalidConfiguration("请先配置 Obsidian orbit 归档目录。")
        }
        guard userExplicitlyConfirmed else {
            throw SpeechBridgeError.orbitConfirmationRequired
        }
    }
}
