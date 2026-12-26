// SPDX-License-Identifier: MPL-2.0
import AppKit
import Foundation
import SwiftUI
import LinkModel

@MainActor
final class TranscriptionController: ObservableObject {
    static let configDefaultsKey = "plaudplus.speechWorkerConfig.v1"

    @Published var config: SpeechWorkerConfiguration {
        didSet {
            saveConfig()
            refreshStorageHealth()
        }
    }
    @Published private(set) var hasOpenFolder: Bool
    private(set) var didCheckStorage: Bool
    @Published private(set) var storageHealth: ExternalStorageHealth
    @Published private(set) var localRecordings: [LocalAudioRecording] = []
    @Published private(set) var taskStatuses: [String: TranscriptionTaskStatus] = [:]
    @Published private(set) var voiceprints: [VoiceprintProfileRecord] = []
    @Published private(set) var isLoadingVoiceprints: Bool = false
    @Published var activeDetailRecordingID: String?
    @Published var bannerError: String?

    let store: TranscriptionStore
    let bridge: SpeechTranscriptionBridge
    let playback: AudioPlaybackController

    private let defaults: UserDefaults
    private var pending: [(URL, SpeechWorkerConfiguration)] = []
    private var active: (id: UUID, url: URL, task: Task<Void, Never>)?
    @Published private(set) var refining = Set<String>()
    @Published private(set) var savingSpeaker = false

    private func scheduled(_ key: String) -> Bool {
        active?.url.path == key || pending.contains { $0.0.path == key }
    }

    init(
        exportDirectory: URL,
        deferLocalAccess: Bool = false,
        bridge: SpeechTranscriptionBridge = SpeechTranscriptionBridge(),
        defaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        self.store = TranscriptionStore(exportDirectory: exportDirectory)
        self.bridge = bridge

        let loadedConfig: SpeechWorkerConfiguration = {
            if let data = defaults.data(forKey: Self.configDefaultsKey),
               let decoded = try? JSONDecoder().decode(SpeechWorkerConfiguration.self, from: data) {
                return decoded
            }
            return SpeechWorkerConfiguration()
        }()
        let root = URL(fileURLWithPath: (loadedConfig.speechRootPath as NSString).expandingTildeInPath)
        self.hasOpenFolder = !deferLocalAccess
        self.didCheckStorage = !deferLocalAccess
        self.config = loadedConfig
        let health = deferLocalAccess ? ExternalStorageHealth(
            isReady: false, speechRootPath: loadedConfig.speechRootPath, resolvedWorkerScriptPath: nil,
            externalVolumeMounted: false, isSafeOutsideHome: false, venvReady: false, diarizenVenvReady: false,
            summary: "仅回放无需语音模型", blockingReason: "转写前请检查语音环境。"
        ) : bridge.inspectHealth(config: loadedConfig)
        self.storageHealth = health
        let parent = health.isReady ? root.appendingPathComponent("cache/tmp") : FileManager.default.temporaryDirectory
        let cache = parent.appendingPathComponent("playback-" + UUID().uuidString)
        self.playback = AudioPlaybackController(cache: AudioPlaybackCache(cacheDirectory: cache))
        refreshLocalRecordings()
    }

    var activeDetailRecording: LocalAudioRecording? {
        guard let id = activeDetailRecordingID else { return nil }
        return localRecordings.first { $0.id == id }
    }

    var activeRunningCount: Int {
        taskStatuses.values.filter(\.isRunning).count
    }

    func updateExportDirectory(_ url: URL) {
        if url.standardizedFileURL != store.exportDirectory {
            cancelAll()
            playback.cleanupTemporaryFiles()
            activeDetailRecordingID = nil
        }
        hasOpenFolder = true
        store.setExportDirectory(url)
        refreshLocalRecordings()
    }

    func refreshStorageHealth() {
        didCheckStorage = true
        storageHealth = bridge.inspectHealth(config: config)
    }

    func refreshLocalRecordings() {
        guard hasOpenFolder else { return }
        let scanned = store.scanLocalRecordings()
        localRecordings = scanned
        for rec in scanned {
            let key = rec.id
            if scheduled(key) { continue }
            if let doc = rec.cachedTranscript {
                taskStatuses[key] = .completed(
                    speakerCount: doc.speakerCount,
                    durationSec: doc.metrics.audioDurationSec,
                    engineId: doc.engine.engineId
                )
            } else if case .failed = taskStatuses[key] {
                // Keep visible failure badge until user retries
            } else {
                taskStatuses[key] = .notTranscribed
            }
        }
    }

    func status(for audioURL: URL) -> TranscriptionTaskStatus {
        let key = audioURL.standardizedFileURL.path
        if let existing = taskStatuses[key] {
            return existing
        }
        if let doc = store.loadTranscript(for: audioURL) {
            return .completed(
                speakerCount: doc.speakerCount,
                durationSec: doc.metrics.audioDurationSec,
                engineId: doc.engine.engineId
            )
        }
        return .notTranscribed
    }

    func cachedTranscript(for audioURL: URL) -> TranscriptDocument? {
        let key = audioURL.standardizedFileURL.path
        if let rec = localRecordings.first(where: { $0.id == key }), let doc = rec.cachedTranscript {
            return doc
        }
        return store.loadTranscript(for: audioURL)
    }

    func openDetail(for audioURL: URL) {
        refreshLocalRecordings()
        let key = audioURL.standardizedFileURL.path
        if localRecordings.contains(where: { $0.id == key }) {
            activeDetailRecordingID = key
        }
    }

    /// Hook called by `Bluetooth` whenever BLE or Wi-Fi sync finishes writing a `.ogg` file.
    func handleNewlySyncedRecording(url: URL) {
        hasOpenFolder = true
        refreshLocalRecordings()
        guard config.autoTranscribeAfterSync else { return }
        guard !store.hasCachedTranscript(for: url) else { return }
        startTranscription(for: url)
    }

    func startTranscription(for audioURL: URL) {
        let normalized = audioURL.standardizedFileURL
        let key = normalized.path
        guard !scheduled(key), !refining.contains(key) else { return }
        refreshStorageHealth()
        guard storageHealth.isReady else {
            let msg = storageHealth.blockingReason ?? "请检查外置盘语音环境。"
            taskStatuses[key] = .failed(msg)
            bannerError = msg
            return
        }
        bannerError = nil
        pending.append((normalized, config))
        taskStatuses[key] = .queued
        startNext()
    }

    private func startNext() {
        guard active == nil, !pending.isEmpty, refining.isEmpty, !savingSpeaker else { return }
        let (url, settings) = pending.removeFirst()
        let id = UUID()
        taskStatuses[url.path] = .running(phase: "启动引擎")
        let task = Task { [weak self] in
            guard let self else { return }
            await self.process(url, settings: settings, id: id)
        }
        active = (id, url, task)
    }

    private func process(_ url: URL, settings: SpeechWorkerConfiguration, id: UUID) async {
        let key = url.path
        let old = store.loadTranscript(for: url)
        let start = ProcessInfo.processInfo.systemUptime
        var failure: String?
        var published = false
        defer {
            active = nil
            taskStatuses[key] = .notTranscribed
            refreshLocalRecordings()
            if let failure {
                bannerError = failure
                if !published { taskStatuses[key] = .failed(failure) }
            }
            startNext()
        }
        do {
            try Task.checkCancellation()
            let scratch = try workDirectory(settings)
            defer { try? FileManager.default.removeItem(at: scratch) }
            var raw = settings
            raw.enableLocalLLMRefinement = false
            var doc = try await bridge.transcribe(
                audioURL: url, outputJSONURL: scratch.appendingPathComponent("transcript.json"),
                config: raw, onProgress: { [weak self] label in
                    Task { @MainActor [weak self] in
                        guard let self, self.active?.id == id,
                              self.active?.task.isCancelled == false, !self.refining.contains(key) else { return }
                        self.taskStatuses[key] = .running(phase: label)
                    }
                })
            try Task.checkCancellation()
            guard store.loadTranscript(for: url) == old else {
                throw SpeechBridgeError.invalidOutput("转写期间已编辑本文件，已保留编辑内容。")
            }
            // Do not propagate an old identity by ordinal if diarization changed.
            if let old {
                // Older builds stored a manual rename as matched with confidence 1.
                let named = old.segments.filter {
                    $0.matchStatus == "manual" || ($0.matchConfidence == 1 && $0.speakerName != nil)
                }
                for person in Set(named.map(\.speakerId)) {
                    let original = old.segments.filter { $0.speakerId == person }
                    let replacement = doc.segments.filter { $0.speakerId == person }
                    guard original.elementsEqual(replacement, by: {
                        $0.index == $1.index && $0.start == $1.start && $0.end == $1.end && $0.rawText == $1.rawText
                    }) else {
                        throw SpeechBridgeError.invalidOutput("重新转写改变了分段，已保留原有手动姓名和转写。")
                    }
                    if let name = named.first(where: { $0.speakerId == person })?.speakerName {
                        doc = doc.renamingSpeaker(speakerId: person, to: name)
                    }
                }
            }
            recordTiming(&doc, start: start, key: "transcription_sec")
            try store.saveTranscript(doc, for: url)
            published = true
            refreshLocalRecordings()
            if settings.enableLocalLLMRefinement {
                taskStatuses[key] = .running(phase: "原文可查看，后台校对中")
                _ = try await refine(url, settings: settings, glossary: [])
            }
        } catch {
            if !Task.isCancelled && (error as? SpeechBridgeError) != .cancelled {
                failure = published ? "原文已保存。校对失败：\(error)" : String(describing: error)
            }
        }
    }

    private func workDirectory(_ settings: SpeechWorkerConfiguration) throws -> URL {
        guard bridge.inspectHealth(config: settings).isReady else {
            throw SpeechBridgeError.externalDiskUnavailable("外置语音环境不可用。")
        }
        let root = (settings.speechRootPath as NSString).expandingTildeInPath
        let dir = URL(fileURLWithPath: root).appendingPathComponent("cache/tmp/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func recordTiming(_ doc: inout TranscriptDocument, start: Double, key: String) {
        let seconds = ProcessInfo.processInfo.systemUptime - start
        let raw = doc.metrics.stageTimingsSec["transcription_sec"] ?? doc.metrics.elapsedSec
        doc.metrics.stageTimingsSec[key] = seconds
        doc.metrics.elapsedSec = key == "refine_sec" ? raw + seconds : seconds
        doc.metrics.stageTimingsSec["total_sec"] = doc.metrics.elapsedSec
        doc.metrics.rtf = doc.metrics.elapsedSec / max(0.001, doc.metrics.audioDurationSec)
    }

    func cancelTranscription(for audioURL: URL) {
        let key = audioURL.standardizedFileURL.path
        pending.removeAll { $0.0.path == key }
        if active?.url.path == key {
            taskStatuses[key] = .running(phase: "正在取消")
            active?.task.cancel()
        } else {
            taskStatuses[key] = .notTranscribed
            refreshLocalRecordings()
        }
    }

    func cancelAll() {
        for (url, _) in pending { taskStatuses[url.path] = .notTranscribed }
        pending.removeAll()
        active?.task.cancel()
        refreshLocalRecordings()
    }

    func renameSpeaker(
        for audioURL: URL,
        speakerId: String,
        newName: String,
        enrollVoiceprint: Bool
    ) async throws -> TranscriptDocument {
        let normalized = audioURL.standardizedFileURL
        guard !scheduled(normalized.path) || refining.contains(normalized.path) else {
            throw SpeechBridgeError.invalidConfiguration("录音正在重新转写，请完成或取消后再登记。")
        }
        guard let existing = cachedTranscript(for: normalized) else {
            throw SpeechBridgeError.invalidOutput("未找到该录音的转写缓存。")
        }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !savingSpeaker, !name.isEmpty, existing.segments.contains(where: { $0.speakerId == speakerId }) else {
            throw SpeechBridgeError.invalidConfiguration("请选择当前录音的说话人并输入姓名，等待上次保存完成。")
        }
        savingSpeaker = true
        defer { savingSpeaker = false; startNext() }
        let savedURL = store.transcriptJSONURL(for: normalized)
        if enrollVoiceprint {
            let profile = try await bridge.enrollSpeakerVoiceprint(
                transcriptJSONURL: savedURL, audioURL: normalized, speakerId: speakerId,
                name: name, config: config
            )
            guard profile.name == name, profile.sampleCount > 0 else {
                throw SpeechBridgeError.invalidOutput("未能确认声纹保存结果，请刷新声纹库。")
            }
            await refreshVoiceprints()
        }
        guard savedURL == store.transcriptJSONURL(for: normalized),
              let current = store.loadTranscript(for: normalized),
              current.segments.map(\.speakerId) == existing.segments.map(\.speakerId),
              current.rawFullText == existing.rawFullText else {
            throw SpeechBridgeError.invalidOutput(enrollVoiceprint ? "声纹已登记，但录音已更改，请重新打开确认姓名。" : "录音已更改，请重新打开。")
        }
        let updated = current.renamingSpeaker(speakerId: speakerId, to: name)
        do { try store.saveTranscript(updated, for: normalized) }
        catch {
            if enrollVoiceprint { throw SpeechBridgeError.invalidOutput("声纹已登记，录音改名失败：\(error)") }
            throw error
        }
        refreshLocalRecordings()
        return updated
    }

    func runLocalLLMRefinement(for audioURL: URL, glossary: [String] = []) async throws -> TranscriptDocument {
        guard active == nil, pending.isEmpty, refining.isEmpty, !savingSpeaker else {
            throw SpeechBridgeError.invalidConfiguration("队列正在处理录音，请等待当前任务完成。")
        }
        defer { startNext() }
        return try await refine(audioURL.standardizedFileURL, settings: config, glossary: glossary)
    }

    private func refine(_ url: URL, settings: SpeechWorkerConfiguration, glossary: [String]) async throws -> TranscriptDocument {
        let destination = store.transcriptJSONURL(for: url)
        guard let original = store.loadTranscript(for: url), refining.insert(url.path).inserted else {
            throw SpeechBridgeError.invalidOutput("未找到原文或校对已在进行中。")
        }
        defer { refining.remove(url.path) }
        let scratch = try workDirectory(settings)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("refine.json")
        try JSONEncoder().encode(original).write(to: input)
        let start = ProcessInfo.processInfo.systemUptime
        var result = try await bridge.refineTranscript(transcriptJSONURL: input, config: settings, glossary: glossary)
        try Task.checkCancellation()
        guard destination == store.transcriptJSONURL(for: url), store.loadTranscript(for: url) == original else {
            throw SpeechBridgeError.invalidOutput("原文或姓名已修改，已丢弃旧校对结果。")
        }
        recordTiming(&result, start: start, key: "refine_sec")
        try store.saveTranscript(result, for: url)
        refreshLocalRecordings()
        return result
    }

    func previewOrbitExport(for audioURL: URL, title: String?) async throws -> OrbitExportPreview {
        let jsonURL = store.transcriptJSONURL(for: audioURL.standardizedFileURL)
        return try await bridge.previewOrbitExport(
            transcriptJSONURL: jsonURL,
            config: config,
            title: title
        )
    }

    func exportToOrbit(
        for audioURL: URL,
        title: String?,
        useRefined: Bool,
        userExplicitlyConfirmed: Bool
    ) async throws -> OrbitExportReceipt {
        let jsonURL = store.transcriptJSONURL(for: audioURL.standardizedFileURL)
        return try await bridge.exportToOrbit(
            transcriptJSONURL: jsonURL,
            config: config,
            title: title,
            useRefined: useRefined,
            userExplicitlyConfirmed: userExplicitlyConfirmed
        )
    }

    func refreshVoiceprints() async {
        refreshStorageHealth()
        guard storageHealth.isReady else { return }
        isLoadingVoiceprints = true
        defer { isLoadingVoiceprints = false }
        do {
            voiceprints = try await bridge.listVoiceprints(config: config)
        } catch {
            bannerError = "读取声纹库失败：\(error)"
        }
    }

    func deleteVoiceprint(uuid: String) async throws {
        _ = try await bridge.deleteVoiceprint(uuid: uuid, config: config)
        await refreshVoiceprints()
    }

    func chooseOrbitVaultDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择 Obsidian orbit 知识库根目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if !config.orbitVaultPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (config.orbitVaultPath as NSString).expandingTildeInPath)
        }
        if panel.runModal() == .OK, let url = panel.url {
            config.orbitVaultPath = url.path
        }
    }

    func chooseWorkerScript() {
        let panel = NSOpenPanel()
        panel.title = "选择 speech-worker/scripts/run_worker.sh"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            config.workerScriptPath = url.path
        }
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openFolderInFinder(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    }

    func shutdown() {
        cancelAll()
        playback.cleanupTemporaryFiles()
    }

    private func saveConfig() {
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: Self.configDefaultsKey)
        }
    }
}
