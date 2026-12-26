// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import LinkModel

// MARK: - Deterministic Mocks (Zero real disk/orbit/keychain/network side effects)

private final class MockSpeechProcessRunner: SpeechWorkerProcessRunning, @unchecked Sendable {
    struct Invocation: Sendable {
        let scriptPath: String
        let arguments: [String]
        let environment: [String: String]
    }

    private let lock = NSLock()
    private var _invocations: [Invocation] = []
    var invocations: [Invocation] { lock.withLock { _invocations } }

    var handler: (@Sendable (String, [String], [String: String], (@Sendable (String) -> Void)?) async throws -> SpeechProcessResult)?

    func run(
        scriptPath: String,
        arguments: [String],
        environment: [String: String],
        onProgressStage: (@Sendable (String) -> Void)?
    ) async throws -> SpeechProcessResult {
        lock.withLock {
            _invocations.append(Invocation(scriptPath: scriptPath, arguments: arguments, environment: environment))
        }
        if let handler {
            return try await handler(scriptPath, arguments, environment, onProgressStage)
        }
        return SpeechProcessResult(exitCode: 0, stdout: "{}", stderr: "")
    }
}

private final class MockAudioTranscoder: AudioTranscoding, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    var callCount: Int { lock.withLock { _callCount } }

    func transcodeToPlayableWAV(sourceURL: URL, destinationURL: URL) async throws {
        lock.withLock { _callCount += 1 }
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("RIFF0000WAVE".utf8).write(to: destinationURL)
    }
}

private func makeMockExternalEnvironment(baseDir: URL) throws -> (SpeechWorkerConfiguration, URL) {
    let fm = FileManager.default
    let speechRoot = baseDir.appendingPathComponent("mock-external-speech", isDirectory: true)
    let venvPython = speechRoot.appendingPathComponent("venv/bin/python")
    let diarizenPython = speechRoot.appendingPathComponent("venv-diarizen/bin/python")
    let scriptURL = baseDir.appendingPathComponent("speech-worker/scripts/run_worker.sh")

    for url in [venvPython, diarizenPython, scriptURL] {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    let config = SpeechWorkerConfiguration(
        speechRootPath: speechRoot.path,
        workerScriptPath: scriptURL.path,
        selectedEngine: .g2Diarizen,
        autoTranscribeAfterSync: false,
        enableVoiceprintMatching: true,
        enableLocalLLMRefinement: true,
        orbitVaultPath: baseDir.appendingPathComponent("dryrun-orbit", isDirectory: true).path,
        orbitClientId: "plaud-plus"
    )
    return (config, scriptURL)
}

private func sampleTranscriptDocument(audioPath: String) -> TranscriptDocument {
    TranscriptDocument(
        sourceAudioPath: audioPath,
        sampleRate: 16000,
        channels: 1,
        language: "zh",
        segments: [
            TranscriptSegmentRecord(
                index: 0,
                start: 0.5,
                end: 4.2,
                speakerId: "SPEAKER_01",
                rawText: "大家好，开始 Plaud Plus 零点八测试。",
                refinedText: "大家好，开始 Plaud Plus 0.8 测试。"
            ),
            TranscriptSegmentRecord(
                index: 1,
                start: 4.5,
                end: 8.8,
                speakerId: "SPEAKER_02",
                isOverlap: true,
                rawText: "收到，G2 主力引擎已经就绪。"
            ),
            TranscriptSegmentRecord(
                index: 2,
                start: 9.0,
                end: 12.0,
                speakerId: "SPEAKER_01",
                rawText: "好的，我们继续。"
            ),
        ],
        speakers: ["SPEAKER_01", "SPEAKER_02"],
        rawFullText: "大家好，开始 Plaud Plus 零点八测试。\n收到，G2 主力引擎已经就绪。\n好的，我们继续。",
        refinedFullText: "大家好，开始 Plaud Plus 0.8 测试。\n收到，G2 主力引擎已经就绪。\n好的，我们继续。",
        metrics: TranscriptEngineMetrics(audioDurationSec: 12.24, elapsedSec: 5.7, rtf: 0.466, peakRssMb: 2750),
        engine: TranscriptEngineMetadata(
            engineId: "g2_diarizen",
            engineName: "G2: Qwen3-ASR-1.7B + ForcedAligner-0.6B (MLX) + DiariZen",
            asrModel: "mlx-community/Qwen3-ASR-1.7B-8bit",
            diarizerModel: "BUT-FIT/diarizen-wavlm-large-s80-md-v2"
        ),
        refinement: TranscriptRefinement(
            status: "ok",
            endpoint: "http://127.0.0.1:8003/v1",
            model: "example-model",
            summary: "确认 Plaud Plus 0.8 默认启用 G2 引擎。",
            keyTopics: ["G2 主力引擎"],
            decisions: ["锁定 G2 默认配置"],
            actionItems: [TranscriptActionItem(owner: "Speaker 1", task: "完成回归测试", timestamp: "00:00:09")],
            correctionsCount: 1
        )
    )
}

// MARK: - Tests

@Test func storageGuardBlocksHomeDirectoryAndMissingExternalVolume() {
    let fakeHome = "/tmp/example-home"
    let badHomeConfig = SpeechWorkerConfiguration(speechRootPath: "\(fakeHome)/.cache/speech")
    let homeHealth = SpeechStorageGuard.inspectHealth(config: badHomeConfig, homePath: fakeHome)
    #expect(!homeHealth.isReady)
    #expect(!homeHealth.isSafeOutsideHome)
    #expect((homeHealth.blockingReason ?? "").contains("安全红线拦截"))

    let missingExt = SpeechWorkerConfiguration(speechRootPath: "/Volumes/Speech/nonexistent-speech-dir-\(UUID().uuidString)")
    let extHealth = SpeechStorageGuard.inspectHealth(config: missingExt, homePath: fakeHome)
    #expect(!extHealth.isReady)
    #expect(extHealth.isSafeOutsideHome)
}

@Test func transcriptionStoreScansOggSavesCacheAndBatchRenamesSpeakers() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("plaud-store-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

    let ogg1 = tmp.appendingPathComponent("plaud_20210101_080000_1609459200.ogg")
    let ogg2 = tmp.appendingPathComponent("plaud_20210101_080001_1609459201.ogg")
    try Data("OggS-stub-1".utf8).write(to: ogg1)
    try Data("OggS-stub-2".utf8).write(to: ogg2)

    let store = TranscriptionStore(exportDirectory: tmp)
    let doc = sampleTranscriptDocument(audioPath: ogg2.path)
    let renamed = doc.renamingSpeaker(speakerId: "SPEAKER_01", to: "老板")
    #expect(renamed.segments[0].displaySpeaker == "老板")
    #expect(renamed.segments[1].displaySpeaker == "Speaker 2")
    #expect(renamed.segments[2].displaySpeaker == "老板")
    #expect(renamed.activeSegmentIndex(at: 5.0) == 1)

    let savedURL = try store.saveTranscript(renamed, for: ogg2)
    #expect(FileManager.default.fileExists(atPath: savedURL.path))
    // Original .ogg files remain untouched
    #expect(try Data(contentsOf: ogg2) == Data("OggS-stub-2".utf8))

    let recordings = store.scanLocalRecordings()
    #expect(recordings.count == 2)
    #expect(recordings[0].sessionId == 1609459201)
    #expect(recordings[0].cachedTranscript?.segments[0].displaySpeaker == "老板")
    #expect(recordings[1].cachedTranscript == nil)
}

@Test func bridgeTranscribesWithG2DefaultReportsProgressAndEnforcesExternalEnv() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("plaud-bridge-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let (config, _) = try makeMockExternalEnvironment(baseDir: tmp)
    let oggURL = tmp.appendingPathComponent("plaud_20210101_080001_1609459201.ogg")
    try Data("OggS".utf8).write(to: oggURL)
    let outJSON = tmp.appendingPathComponent(".plaud-transcripts/out.json")

    let runner = MockSpeechProcessRunner()
    runner.handler = { _, args, env, onStage in
        #expect(args.contains("g2_diarizen"))
        #expect(args.contains("--match-voiceprints"))
        #expect(args.contains("--refine"))
        #expect(env["HF_HOME"]?.hasPrefix(config.speechRootPath) == true)
        #expect(env["MODELSCOPE_CACHE"]?.hasPrefix(config.speechRootPath) == true)
        onStage?("preparing_audio")
        onStage?("running_engine:g2_diarizen")
        onStage?("completed")

        let doc = sampleTranscriptDocument(audioPath: oggURL.path)
        let data = try JSONEncoder().encode(doc)
        try data.write(to: outJSON)
        return SpeechProcessResult(exitCode: 0, stdout: "{\"status\":\"ok\"}", stderr: "")
    }

    let bridge = SpeechTranscriptionBridge(runner: runner, homePath: "/tmp/example-home")
    final class ProgressBox: @unchecked Sendable {
        let lock = NSLock()
        var stages: [String] = []
    }
    let progressBox = ProgressBox()

    let result = try await bridge.transcribe(
        audioURL: oggURL,
        outputJSONURL: outJSON,
        config: config,
        onProgress: { label in
            progressBox.lock.withLock { progressBox.stages.append(label) }
        }
    )

    #expect(result.engine.engineId == "g2_diarizen")
    #expect(result.speakerCount == 2)
    #expect(progressBox.stages.contains("16kHz 重采样"))
    #expect(progressBox.stages.contains("DiariZen 分人 + Qwen3 转写"))

    // Reserved cloud engine must be safely rejected without spawning any process
    var cloudConfig = config
    cloudConfig.selectedEngine = .cloudAliyunBailian
    await #expect(throws: SpeechBridgeError.self) {
        _ = try await bridge.transcribe(audioURL: oggURL, outputJSONURL: outJSON, config: cloudConfig)
    }
    #expect(runner.invocations.count == 1)
}

@Test func bridgeVoiceprintEnrollListDeleteAndOrbitConfirmationGuard() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("plaud-vp-orbit-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let (config, _) = try makeMockExternalEnvironment(baseDir: tmp)
    let oggURL = tmp.appendingPathComponent("plaud_20210101_080001_1609459201.ogg")
    let jsonURL = tmp.appendingPathComponent("transcript.json")
    try Data("OggS".utf8).write(to: oggURL)
    try JSONEncoder().encode(sampleTranscriptDocument(audioPath: oggURL.path)).write(to: jsonURL)

    let runner = MockSpeechProcessRunner()
    runner.handler = { _, args, _, _ in
        if args.starts(with: ["voiceprint", "enroll-speaker"]) {
            return SpeechProcessResult(
                exitCode: 0,
                stdout: """
                {"speaker_uuid":"u-1","name":"示例A","model_id":"iic/speech_eres2netv2_sv_zh-cn_16k-common","sample_count":1,"created_at":"2021-01-01T17:50:00+08:00","updated_at":"2021-01-01T17:50:00+08:00","color_tag":"#4F46E5"}
                """,
                stderr: ""
            )
        }
        if args.starts(with: ["voiceprint", "list"]) {
            return SpeechProcessResult(
                exitCode: 0,
                stdout: """
                [{"speaker_uuid":"u-1","name":"示例A","model_id":"iic/speech_eres2netv2_sv_zh-cn_16k-common","sample_count":1,"created_at":"2021-01-01T17:50:00+08:00","updated_at":"2021-01-01T17:50:00+08:00","color_tag":"#4F46E5"}]
                """,
                stderr: ""
            )
        }
        if args.starts(with: ["voiceprint", "delete"]) {
            return SpeechProcessResult(exitCode: 0, stdout: "{\"deleted\":true}", stderr: "")
        }
        if args.starts(with: ["export-orbit"]) && args.contains("--preview-only") {
            return SpeechProcessResult(
                exitCode: 0,
                stdout: """
                {"package_dir":"\(config.orbitVaultPath)/Inbox/PLAUD/plaud-plus/2021-01-01/uuid-1","relative_package_path":"Inbox/PLAUD/plaud-plus/2021-01-01/uuid-1","record_uuid":"uuid-1","title":"测试","files":["来源.md","转写.md"],"collision_avoided":false,"audio_excluded":true}
                """,
                stderr: ""
            )
        }
        if args.starts(with: ["export-orbit"]) {
            return SpeechProcessResult(
                exitCode: 0,
                stdout: """
                {"package_dir":"\(config.orbitVaultPath)/Inbox/PLAUD/plaud-plus/2021-01-01/uuid-1","source_md":"来源.md","transcript_md":"转写.md","summary_md":null,"record_uuid":"uuid-1"}
                """,
                stderr: ""
            )
        }
        return SpeechProcessResult(exitCode: 0, stdout: "{}", stderr: "")
    }

    let bridge = SpeechTranscriptionBridge(runner: runner, homePath: "/tmp/example-home")
    let enrolled = try await bridge.enrollSpeakerVoiceprint(
        transcriptJSONURL: jsonURL,
        audioURL: oggURL,
        speakerId: "SPEAKER_01",
        name: "示例A",
        config: config
    )
    #expect(enrolled.name == "示例A")
    #expect(enrolled.modelId.contains("eres2netv2"))

    let listed = try await bridge.listVoiceprints(config: config)
    #expect(listed.count == 1)
    #expect(try await bridge.deleteVoiceprint(uuid: "u-1", config: config) == true)

    // Orbit export MUST hard-block when userExplicitlyConfirmed == false
    await #expect(throws: SpeechBridgeError.orbitConfirmationRequired) {
        _ = try await bridge.exportToOrbit(
            transcriptJSONURL: jsonURL,
            config: config,
            userExplicitlyConfirmed: false
        )
    }

    let preview = try await bridge.previewOrbitExport(transcriptJSONURL: jsonURL, config: config)
    #expect(preview.audioExcluded == true)
    #expect(preview.files.contains("来源.md"))

    let receipt = try await bridge.exportToOrbit(
        transcriptJSONURL: jsonURL,
        config: config,
        userExplicitlyConfirmed: true
    )
    #expect(receipt.recordUuid == "uuid-1")

    #expect(SpeechWorkerConfiguration().orbitVaultPath.isEmpty)
    #expect(throws: SpeechBridgeError.self) {
        try OrbitPathGuard.validateExportAuthorization(outRoot: "", userExplicitlyConfirmed: true)
    }
}

@Test func audioPlaybackCacheDecodesOggReusesCacheClampsSeekAndCleansUp() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("plaud-playback-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

    let ogg = tmp.appendingPathComponent("clip.ogg")
    let wav = tmp.appendingPathComponent("clip.wav")
    try Data("OggS-fake".utf8).write(to: ogg)
    try Data("RIFF-fake".utf8).write(to: wav)

    let transcoder = MockAudioTranscoder()
    let cacheDir = tmp.appendingPathComponent("cache", isDirectory: true)
    let cache = AudioPlaybackCache(cacheDirectory: cacheDir, transcoder: transcoder)

    // .wav passes straight through without transcoding
    let directWav = try await cache.preparePlayableURL(for: wav)
    #expect(directWav == wav.standardizedFileURL)
    #expect(transcoder.callCount == 0)

    // .ogg decodes once and reuses cached .wav on repeated calls
    let decoded1 = try await cache.preparePlayableURL(for: ogg)
    let decoded2 = try await cache.preparePlayableURL(for: ogg)
    #expect(decoded1 == decoded2)
    #expect(decoded1.pathExtension == "wav")
    #expect(transcoder.callCount == 1)

    // Clamped seek boundaries
    #expect(AudioPlaybackCache.clampedSeekTime(-5, duration: 10) == 0)
    #expect(AudioPlaybackCache.clampedSeekTime(5.25, duration: 10) == 5.25)
    #expect(AudioPlaybackCache.clampedSeekTime(12.0, duration: 10) == 9.98)

    // Cleanup removes temporary decoded cache directory while preserving source .ogg
    cache.cleanupAll()
    #expect(!FileManager.default.fileExists(atPath: cacheDir.path))
    #expect(FileManager.default.fileExists(atPath: ogg.path))
}

@Test func processRunnerCancelsCleanlyAndResolvesWorkerFromPreviewAppBundle() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("plaud-cancel-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let fm = FileManager.default

    // Verify preview bundle ancestor lookup resolves speech-worker/scripts/run_worker.sh
    let workerScript = tmp.appendingPathComponent("speech-worker/scripts/run_worker.sh")
    try fm.createDirectory(at: workerScript.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\nsleep 10\n".utf8).write(to: workerScript)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: workerScript.path)

    let fakeBundleExecDir = tmp.appendingPathComponent("dist/preview/Plaud Plus 0.8.0.app/Contents/MacOS", isDirectory: true)
    var ancestors: [URL] = []
    var cursor = fakeBundleExecDir
    for _ in 0..<8 {
        ancestors.append(cursor)
        cursor = cursor.deletingLastPathComponent()
    }
    let resolved = SpeechStorageGuard.resolveWorkerScriptPath(explicitPath: "", searchBaseDirectories: ancestors)
    #expect(resolved == workerScript.standardizedFileURL.path)

    // Verify cooperative Task cancellation terminates running subprocess promptly
    let runner = ProcessSpeechWorkerRunner()
    let task = Task {
        try await runner.run(
            scriptPath: workerScript.path,
            arguments: [],
            environment: [:],
            onProgressStage: nil
        )
    }
    try await Task.sleep(for: .milliseconds(150))
    task.cancel()
    do {
        _ = try await task.value
        Issue.record("Expected cancellation error")
    } catch SpeechBridgeError.cancelled {
        // expected
    } catch is CancellationError {
        // also acceptable if cancelled before launch
    }
}
