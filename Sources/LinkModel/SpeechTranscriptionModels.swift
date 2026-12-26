// SPDX-License-Identifier: MPL-2.0
import Foundation

// MARK: - Engine Selection & Configuration

public enum SpeechEngineOption: String, CaseIterable, Codable, Identifiable, Sendable {
    case g2Diarizen = "g2_diarizen"
    case g3Moss = "g3_moss"
    case g4Funasr = "g4_funasr"
    case g1Pyannote = "g1_pyannote"
    case cloudAliyunBailian = "cloud_aliyun_bailian"
    case cloudVolcengineDoubao = "cloud_volcengine_doubao"

    public var id: String { rawValue }

    public var isCloud: Bool {
        self == .cloudAliyunBailian || self == .cloudVolcengineDoubao
    }

    public var isDefault: Bool {
        self == .g2Diarizen
    }

    public var requiresHFToken: Bool {
        self == .g1Pyannote
    }

    public var displayName: String {
        switch self {
        case .g2Diarizen: return "G2 主力：DiariZen + Qwen3-ASR MLX"
        case .g3Moss: return "G3 极速：MOSS-Transcribe-Diarize MLX"
        case .g4Funasr: return "G4 基线：FunASR Paraformer + CAM++"
        case .g1Pyannote: return "G1 可选：pyannote community-1 + Qwen3-ASR"
        case .cloudAliyunBailian: return "云端预留：阿里云通义听悟 / 百炼"
        case .cloudVolcengineDoubao: return "云端预留：火山引擎豆包语音"
        }
    }

    public var shortLabel: String {
        switch self {
        case .g2Diarizen: return "G2 DiariZen+Qwen3"
        case .g3Moss: return "G3 MOSS"
        case .g4Funasr: return "G4 FunASR"
        case .g1Pyannote: return "G1 pyannote"
        case .cloudAliyunBailian: return "云端·通义听悟"
        case .cloudVolcengineDoubao: return "云端·豆包语音"
        }
    }

    public var subtitle: String {
        switch self {
        case .g2Diarizen: return "默认主力 · 远场中文多人分离最准 · 中英混说词级对齐"
        case .g3Moss: return "备选快扫 · 单模型端到端极速 · 内存占用最低"
        case .g4Funasr: return "经典基线 · ModelScope 免门控 · 纯中文稳定"
        case .g1Pyannote: return "需自行配置 HF_TOKEN 并在 HuggingFace 同意门控协议"
        case .cloudAliyunBailian: return "默认关闭 · 预留接口（未来 API Key 仅存系统钥匙串）"
        case .cloudVolcengineDoubao: return "默认关闭 · 预留接口（未来 API Key 仅存系统钥匙串）"
        }
    }

    public static var localOptions: [SpeechEngineOption] {
        [.g2Diarizen, .g3Moss, .g4Funasr, .g1Pyannote]
    }

    public static var cloudOptions: [SpeechEngineOption] {
        [.cloudAliyunBailian, .cloudVolcengineDoubao]
    }
}

/// Non-secret reserved cloud engine settings. API keys are NEVER persisted here;
/// future cloud enablement will store secrets exclusively in macOS Keychain.
public struct CloudSpeechProviderSettings: Codable, Equatable, Sendable {
    public var aliyunEnabled: Bool
    public var aliyunModel: String
    public var aliyunEndpoint: String
    public var volcengineEnabled: Bool
    public var volcengineResourceId: String
    public var volcengineEndpoint: String

    public init(
        aliyunEnabled: Bool = false,
        aliyunModel: String = "paraformer-v2",
        aliyunEndpoint: String = "https://dashscope.aliyuncs.com/api/v1/services/audio/asr/transcription",
        volcengineEnabled: Bool = false,
        volcengineResourceId: String = "volc.bigasr.auc",
        volcengineEndpoint: String = "https://openspeech.bytedance.com/api/v3/auc/bigmodel/submit"
    ) {
        self.aliyunEnabled = aliyunEnabled
        self.aliyunModel = aliyunModel
        self.aliyunEndpoint = aliyunEndpoint
        self.volcengineEnabled = volcengineEnabled
        self.volcengineResourceId = volcengineResourceId
        self.volcengineEndpoint = volcengineEndpoint
    }
}

public struct SpeechWorkerConfiguration: Codable, Equatable, Sendable {
    public static let defaultSpeechRootPath = "/Volumes/Speech/Models/speech"
    public static let defaultExternalVolumePath = "/Volumes/Speech"
    public static let defaultOrbitVaultPath = ""
    public static let defaultOrbitClientId = "plaud-plus"

    public var speechRootPath: String
    public var workerScriptPath: String
    public var selectedEngine: SpeechEngineOption
    public var autoTranscribeAfterSync: Bool
    public var enableVoiceprintMatching: Bool
    public var enableLocalLLMRefinement: Bool
    public var orbitVaultPath: String
    public var orbitClientId: String
    public var cloudSettings: CloudSpeechProviderSettings

    public init(
        speechRootPath: String = SpeechWorkerConfiguration.defaultSpeechRootPath,
        workerScriptPath: String = "",
        selectedEngine: SpeechEngineOption = .g2Diarizen,
        autoTranscribeAfterSync: Bool = false,
        enableVoiceprintMatching: Bool = true,
        enableLocalLLMRefinement: Bool = true,
        orbitVaultPath: String = SpeechWorkerConfiguration.defaultOrbitVaultPath,
        orbitClientId: String = SpeechWorkerConfiguration.defaultOrbitClientId,
        cloudSettings: CloudSpeechProviderSettings = CloudSpeechProviderSettings()
    ) {
        self.speechRootPath = speechRootPath
        self.workerScriptPath = workerScriptPath
        self.selectedEngine = selectedEngine
        self.autoTranscribeAfterSync = autoTranscribeAfterSync
        self.enableVoiceprintMatching = enableVoiceprintMatching
        self.enableLocalLLMRefinement = enableLocalLLMRefinement
        self.orbitVaultPath = orbitVaultPath
        self.orbitClientId = orbitClientId
        self.cloudSettings = cloudSettings
    }

    public func cacheEnvironmentDictionary() -> [String: String] {
        let root = URL(fileURLWithPath: speechRootPath).standardizedFileURL.path
        return [
            "PLAUD_SPEECH_ROOT": root,
            "HF_HOME": "\(root)/cache/hf",
            "HUGGINGFACE_HUB_CACHE": "\(root)/cache/hf/hub",
            "MODELSCOPE_CACHE": "\(root)/cache/modelscope",
            "TORCH_HOME": "\(root)/cache/torch",
            "UV_CACHE_DIR": "\(root)/cache/uv",
            "PIP_CACHE_DIR": "\(root)/cache/pip",
            "XDG_CACHE_HOME": "\(root)/cache/xdg",
            "TMPDIR": "\(root)/cache/tmp",
        ]
    }
}

public struct ExternalStorageHealth: Equatable, Sendable {
    public let isReady: Bool
    public let speechRootPath: String
    public let resolvedWorkerScriptPath: String?
    public let externalVolumeMounted: Bool
    public let isSafeOutsideHome: Bool
    public let venvReady: Bool
    public let diarizenVenvReady: Bool
    public let summary: String
    public let blockingReason: String?

    public init(
        isReady: Bool,
        speechRootPath: String,
        resolvedWorkerScriptPath: String?,
        externalVolumeMounted: Bool,
        isSafeOutsideHome: Bool,
        venvReady: Bool,
        diarizenVenvReady: Bool,
        summary: String,
        blockingReason: String?
    ) {
        self.isReady = isReady
        self.speechRootPath = speechRootPath
        self.resolvedWorkerScriptPath = resolvedWorkerScriptPath
        self.externalVolumeMounted = externalVolumeMounted
        self.isSafeOutsideHome = isSafeOutsideHome
        self.venvReady = venvReady
        self.diarizenVenvReady = diarizenVenvReady
        self.summary = summary
        self.blockingReason = blockingReason
    }
}

// MARK: - Unified Transcript Schema (1:1 with speech-worker/src/plaud_speech/models.py)

public struct TranscriptWord: Codable, Equatable, Sendable {
    public var word: String
    public var start: Double
    public var end: Double
    public var confidence: Double?
    public var speakerId: String?

    enum CodingKeys: String, CodingKey {
        case word, start, end, confidence
        case speakerId = "speaker_id"
    }

    public init(word: String, start: Double, end: Double, confidence: Double? = nil, speakerId: String? = nil) {
        self.word = word
        self.start = start
        self.end = end
        self.confidence = confidence
        self.speakerId = speakerId
    }
}

public struct TranscriptSegmentRecord: Codable, Equatable, Identifiable, Sendable {
    public var index: Int
    public var start: Double
    public var end: Double
    public var speakerId: String
    public var speakerName: String?
    public var matchStatus: String
    public var matchConfidence: Double?
    public var confidence: Double?
    public var isOverlap: Bool
    public var rawText: String
    public var refinedText: String?
    public var words: [TranscriptWord]

    public var id: Int { index }

    enum CodingKeys: String, CodingKey {
        case index, start, end, confidence, words
        case speakerId = "speaker_id"
        case speakerName = "speaker_name"
        case matchStatus = "match_status"
        case matchConfidence = "match_confidence"
        case isOverlap = "is_overlap"
        case rawText = "raw_text"
        case refinedText = "refined_text"
    }

    public init(
        index: Int,
        start: Double,
        end: Double,
        speakerId: String = "SPEAKER_01",
        speakerName: String? = nil,
        matchStatus: String = "unknown",
        matchConfidence: Double? = nil,
        confidence: Double? = nil,
        isOverlap: Bool = false,
        rawText: String,
        refinedText: String? = nil,
        words: [TranscriptWord] = []
    ) {
        self.index = index
        self.start = start
        self.end = end
        self.speakerId = speakerId
        self.speakerName = speakerName
        self.matchStatus = matchStatus
        self.matchConfidence = matchConfidence
        self.confidence = confidence
        self.isOverlap = isOverlap
        self.rawText = rawText
        self.refinedText = refinedText
        self.words = words
    }

    public var displaySpeaker: String {
        if let name = speakerName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return matchStatus == "suggested" ? "\(name)?" : name
        }
        return SpeechTimeFormatting.formatSpeakerLabel(speakerId)
    }

    public func effectiveText(preferRefined: Bool) -> String {
        if preferRefined, let refined = refinedText, !refined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return refined
        }
        return rawText
    }

    public var formattedTimeRange: String {
        "\(SpeechTimeFormatting.formatHHMMSS(start)) — \(SpeechTimeFormatting.formatHHMMSS(end))"
    }
}

public struct TranscriptActionItem: Codable, Equatable, Identifiable, Sendable {
    public var owner: String?
    public var task: String
    public var timestamp: String?

    public var id: String { "\(owner ?? "")|\(timestamp ?? "")|\(task)" }

    public init(owner: String? = nil, task: String, timestamp: String? = nil) {
        self.owner = owner
        self.task = task
        self.timestamp = timestamp
    }
}

public struct TranscriptRefinement: Codable, Equatable, Sendable {
    public var status: String
    public var endpoint: String?
    public var model: String?
    public var summary: String
    public var keyTopics: [String]
    public var decisions: [String]
    public var actionItems: [TranscriptActionItem]
    public var correctionsCount: Int
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case status, endpoint, model, summary, decisions, error
        case keyTopics = "key_topics"
        case actionItems = "action_items"
        case correctionsCount = "corrections_count"
    }

    public init(
        status: String = "disabled",
        endpoint: String? = nil,
        model: String? = nil,
        summary: String = "",
        keyTopics: [String] = [],
        decisions: [String] = [],
        actionItems: [TranscriptActionItem] = [],
        correctionsCount: Int = 0,
        error: String? = nil
    ) {
        self.status = status
        self.endpoint = endpoint
        self.model = model
        self.summary = summary
        self.keyTopics = keyTopics
        self.decisions = decisions
        self.actionItems = actionItems
        self.correctionsCount = correctionsCount
        self.error = error
    }

    public var hasStructuredMinutes: Bool {
        !summary.isEmpty || !keyTopics.isEmpty || !decisions.isEmpty || !actionItems.isEmpty
    }
}

public struct TranscriptEngineMetadata: Codable, Equatable, Sendable {
    public var engineId: String
    public var engineName: String
    public var mode: String
    public var asrModel: String?
    public var alignerModel: String?
    public var diarizerModel: String?
    public var voiceprintModel: String?

    enum CodingKeys: String, CodingKey {
        case mode
        case engineId = "engine_id"
        case engineName = "engine_name"
        case asrModel = "asr_model"
        case alignerModel = "aligner_model"
        case diarizerModel = "diarizer_model"
        case voiceprintModel = "voiceprint_model"
    }

    public init(
        engineId: String,
        engineName: String,
        mode: String = "local",
        asrModel: String? = nil,
        alignerModel: String? = nil,
        diarizerModel: String? = nil,
        voiceprintModel: String? = nil
    ) {
        self.engineId = engineId
        self.engineName = engineName
        self.mode = mode
        self.asrModel = asrModel
        self.alignerModel = alignerModel
        self.diarizerModel = diarizerModel
        self.voiceprintModel = voiceprintModel
    }
}

public struct TranscriptEngineMetrics: Codable, Equatable, Sendable {
    public var audioDurationSec: Double
    public var elapsedSec: Double
    public var rtf: Double
    public var peakRssMb: Double
    public var stageTimingsSec: [String: Double]

    enum CodingKeys: String, CodingKey {
        case rtf
        case audioDurationSec = "audio_duration_sec"
        case elapsedSec = "elapsed_sec"
        case peakRssMb = "peak_rss_mb"
        case stageTimingsSec = "stage_timings_sec"
    }

    public init(
        audioDurationSec: Double = 0,
        elapsedSec: Double = 0,
        rtf: Double = 0,
        peakRssMb: Double = 0,
        stageTimingsSec: [String: Double] = [:]
    ) {
        self.audioDurationSec = audioDurationSec
        self.elapsedSec = elapsedSec
        self.rtf = rtf
        self.peakRssMb = peakRssMb
        self.stageTimingsSec = stageTimingsSec
    }
}

public struct TranscriptSpeakerSummary: Equatable, Identifiable, Sendable {
    public let speakerId: String
    public let displayName: String
    public let segmentCount: Int
    public let totalDurationSec: Double
    public let matchStatus: String
    public let matchConfidence: Double?

    public var id: String { speakerId }
}

public struct TranscriptDocument: Codable, Equatable, Sendable {
    public var sourceAudioPath: String
    public var preparedWavPath: String?
    public var sampleRate: Int
    public var channels: Int
    public var language: String
    public var segments: [TranscriptSegmentRecord]
    public var speakers: [String]
    public var rawFullText: String
    public var refinedFullText: String?
    public var metrics: TranscriptEngineMetrics
    public var engine: TranscriptEngineMetadata
    public var refinement: TranscriptRefinement?
    public var warnings: [String]

    enum CodingKeys: String, CodingKey {
        case channels, language, segments, speakers, metrics, engine, refinement, warnings
        case sourceAudioPath = "source_audio_path"
        case preparedWavPath = "prepared_wav_path"
        case sampleRate = "sample_rate"
        case rawFullText = "raw_full_text"
        case refinedFullText = "refined_full_text"
    }

    public init(
        sourceAudioPath: String,
        preparedWavPath: String? = nil,
        sampleRate: Int = 16000,
        channels: Int = 1,
        language: String = "zh",
        segments: [TranscriptSegmentRecord] = [],
        speakers: [String] = [],
        rawFullText: String = "",
        refinedFullText: String? = nil,
        metrics: TranscriptEngineMetrics = TranscriptEngineMetrics(),
        engine: TranscriptEngineMetadata,
        refinement: TranscriptRefinement? = nil,
        warnings: [String] = []
    ) {
        self.sourceAudioPath = sourceAudioPath
        self.preparedWavPath = preparedWavPath
        self.sampleRate = sampleRate
        self.channels = channels
        self.language = language
        self.segments = segments
        self.speakers = speakers
        self.rawFullText = rawFullText
        self.refinedFullText = refinedFullText
        self.metrics = metrics
        self.engine = engine
        self.refinement = refinement
        self.warnings = warnings
    }

    public var hasRefinedText: Bool {
        segments.contains { seg in
            guard let refined = seg.refinedText else { return false }
            return !refined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public var speakerCount: Int {
        let fromSegments = Set(segments.map(\.speakerId))
        return max(fromSegments.count, speakers.count)
    }

    public var speakerSummaries: [TranscriptSpeakerSummary] {
        var order: [String] = []
        var grouped: [String: [TranscriptSegmentRecord]] = [:]
        for seg in segments {
            if grouped[seg.speakerId] == nil {
                order.append(seg.speakerId)
            }
            grouped[seg.speakerId, default: []].append(seg)
        }
        return order.map { spkId in
            let list = grouped[spkId] ?? []
            let first = list.first
            let totalDur = list.reduce(0.0) { $0 + max(0.0, $1.end - $1.start) }
            return TranscriptSpeakerSummary(
                speakerId: spkId,
                displayName: first?.displaySpeaker ?? SpeechTimeFormatting.formatSpeakerLabel(spkId),
                segmentCount: list.count,
                totalDurationSec: totalDur,
                matchStatus: first?.matchStatus ?? "unknown",
                matchConfidence: first?.matchConfidence
            )
        }
    }

    /// Returns a copy with all segments belonging to `speakerId` renamed to `newName`.
    public func renamingSpeaker(speakerId: String, to newName: String) -> TranscriptDocument {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        var copy = self
        copy.segments = segments.map { seg in
            guard seg.speakerId == speakerId else { return seg }
            var updated = seg
            if trimmed.isEmpty {
                updated.speakerName = nil
                updated.matchStatus = "unknown"
                updated.matchConfidence = nil
            } else {
                updated.speakerName = trimmed
                updated.matchStatus = "manual"
                updated.matchConfidence = nil
            }
            return updated
        }
        return copy
    }

    /// Finds the active segment index at playback `time` (seconds), returning nil when outside all segments.
    public func activeSegmentIndex(at time: TimeInterval) -> Int? {
        guard !segments.isEmpty else { return nil }
        if let exact = segments.first(where: { time >= $0.start && time <= max($0.end, $0.start + 0.15) }) {
            return exact.index
        }
        // Fallback: most recent segment started before `time` within 0.4s tolerance
        let prior = segments.filter { $0.start <= time && time - $0.end <= 0.4 }.last
        return prior?.index
    }
}

// MARK: - Voiceprints & Orbit Export

public struct VoiceprintProfileRecord: Codable, Equatable, Identifiable, Sendable {
    public let speakerUuid: String
    public let name: String
    public let modelId: String
    public let sampleCount: Int
    public let createdAt: String
    public let updatedAt: String
    public let colorTag: String

    public var id: String { speakerUuid }

    enum CodingKeys: String, CodingKey {
        case name
        case speakerUuid = "speaker_uuid"
        case modelId = "model_id"
        case sampleCount = "sample_count"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case colorTag = "color_tag"
    }

    public init(
        speakerUuid: String,
        name: String,
        modelId: String,
        sampleCount: Int,
        createdAt: String,
        updatedAt: String,
        colorTag: String = "#4F46E5"
    ) {
        self.speakerUuid = speakerUuid
        self.name = name
        self.modelId = modelId
        self.sampleCount = sampleCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.colorTag = colorTag
    }
}

public struct OrbitExportPreview: Codable, Equatable, Sendable {
    public let packageDir: String
    public let relativePackagePath: String
    public let recordUuid: String
    public let title: String
    public let files: [String]
    public let collisionAvoided: Bool
    public let audioExcluded: Bool

    enum CodingKeys: String, CodingKey {
        case title, files
        case packageDir = "package_dir"
        case relativePackagePath = "relative_package_path"
        case recordUuid = "record_uuid"
        case collisionAvoided = "collision_avoided"
        case audioExcluded = "audio_excluded"
    }

    public init(
        packageDir: String,
        relativePackagePath: String,
        recordUuid: String,
        title: String,
        files: [String],
        collisionAvoided: Bool,
        audioExcluded: Bool
    ) {
        self.packageDir = packageDir
        self.relativePackagePath = relativePackagePath
        self.recordUuid = recordUuid
        self.title = title
        self.files = files
        self.collisionAvoided = collisionAvoided
        self.audioExcluded = audioExcluded
    }
}

public struct OrbitExportReceipt: Codable, Equatable, Sendable {
    public let packageDir: String
    public let sourceMd: String
    public let transcriptMd: String
    public let summaryMd: String?
    public let recordUuid: String
    public let relativePackagePath: String?

    enum CodingKeys: String, CodingKey {
        case packageDir = "package_dir"
        case sourceMd = "source_md"
        case transcriptMd = "transcript_md"
        case summaryMd = "summary_md"
        case recordUuid = "record_uuid"
        case relativePackagePath = "relative_package_path"
    }

    public init(
        packageDir: String,
        sourceMd: String,
        transcriptMd: String,
        summaryMd: String? = nil,
        recordUuid: String,
        relativePackagePath: String? = nil
    ) {
        self.packageDir = packageDir
        self.sourceMd = sourceMd
        self.transcriptMd = transcriptMd
        self.summaryMd = summaryMd
        self.recordUuid = recordUuid
        self.relativePackagePath = relativePackagePath
    }
}

// MARK: - Task Status & Formatting Helpers

public enum TranscriptionTaskStatus: Equatable, Sendable {
    case notTranscribed
    case queued
    case running(phase: String)
    case completed(speakerCount: Int, durationSec: Double, engineId: String)
    case failed(String)

    public var isRunning: Bool {
        if case .running = self { return true }
        if case .queued = self { return true }
        return false
    }

    public var badgeText: String {
        switch self {
        case .notTranscribed:
            return "未转写"
        case .queued:
            return "排队转写"
        case .running(let phase):
            return "转写中 · \(phase)"
        case .completed(let speakers, let duration, _):
            let durStr = SpeechTimeFormatting.formatShortDuration(duration)
            return "已转写 · \(max(1, speakers))人 · \(durStr)"
        case .failed:
            return "转写失败"
        }
    }
}

public enum SpeechTimeFormatting {
    public static func formatHHMMSS(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    public static func formatShortDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)秒" }
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    public static func formatSpeakerLabel(_ speakerId: String) -> String {
        let trimmed = speakerId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Speaker 1" }
        let upper = trimmed.uppercased()
        for prefix in ["SPEAKER_", "SPEAKER ", "SPK_", "SPK", "S"] {
            if upper.hasPrefix(prefix) {
                let tail = String(upper.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if let num = Int(tail) {
                    return "Speaker \(num >= 1 ? num : num + 1)"
                }
            }
        }
        if let num = Int(trimmed) {
            return "Speaker \(num >= 1 ? num : num + 1)"
        }
        return trimmed
    }

    public static func localizedProgressPhase(_ rawStage: String) -> String {
        let stage = rawStage.trimmingCharacters(in: .whitespacesAndNewlines)
        if stage == "preparing_audio" { return "16kHz 重采样" }
        if stage.hasPrefix("running_engine:g2") { return "DiariZen 分人 + Qwen3 转写" }
        if stage.hasPrefix("running_engine:g3") { return "MOSS 联合转写" }
        if stage.hasPrefix("running_engine:g4") { return "FunASR + CAM++ 转写" }
        if stage.hasPrefix("running_engine:") { return "本地引擎推理" }
        if stage == "matching_voiceprints" { return "ERes2NetV2 声纹匹配" }
        if stage == "refining_llm" { return "本机 LLM 轻校对与纪要" }
        if stage == "completed" { return "完成" }
        return stage.isEmpty ? "处理中" : stage
    }
}
