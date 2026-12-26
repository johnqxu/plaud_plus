// SPDX-License-Identifier: MPL-2.0
import Foundation
import Darwin

// MARK: - Bridge Errors & Process Runner Abstraction

public enum SpeechBridgeError: Error, Equatable, CustomStringConvertible, Sendable {
    case externalDiskUnavailable(String)
    case cloudEngineNotEnabled(String)
    case invalidConfiguration(String)
    case orbitConfirmationRequired
    case processFailed(exitCode: Int32, detail: String)
    case invalidOutput(String)
    case cancelled

    public var description: String {
        switch self {
        case .externalDiskUnavailable(let reason): return reason
        case .cloudEngineNotEnabled(let reason): return reason
        case .invalidConfiguration(let reason): return reason
        case .orbitConfirmationRequired:
            return "安全护栏：归档到 Obsidian 需要用户显式确认目标路径，已阻止自动写入。"
        case .processFailed(let code, let detail):
            return "语音引擎执行失败（退出码 \(code)）：\(detail)"
        case .invalidOutput(let detail):
            return "语音引擎输出解析失败：\(detail)"
        case .cancelled:
            return "已取消转写任务并清理子进程内存。"
        }
    }
}

public struct SpeechProcessResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol SpeechWorkerProcessRunning: Sendable {
    func run(
        scriptPath: String,
        arguments: [String],
        environment: [String: String],
        onProgressStage: (@Sendable (String) -> Void)?
    ) async throws -> SpeechProcessResult
}

/// Real POSIX process-group runner: spawns `speech-worker/scripts/run_worker.sh` in its own
/// process group (macOS Foundation) so cooperative cancellation cleanly terminates the entire child
/// process tree (shell + python + diarizen subprocess) without leaving zombie processes holding RAM.
public final class ProcessSpeechWorkerRunner: SpeechWorkerProcessRunning, @unchecked Sendable {
    public init() {}

    public func run(
        scriptPath: String,
        arguments: [String],
        environment: [String: String],
        onProgressStage: (@Sendable (String) -> Void)?
    ) async throws -> SpeechProcessResult {
        try Task.checkCancellation()

        // Foundation creates a process group on macOS. Verify it before signalling.
        final class SharedProcessBox: @unchecked Sendable {
            let lock = NSLock()
            var process: Process?
            var cancelled = false
            func cancel() {
                let pid: pid_t? = lock.withLock {
                    cancelled = true
                    guard let proc = process, proc.isRunning else { return nil }
                    return proc.processIdentifier
                }
                guard let pid, pid > 1 else { return }
                if getpgid(pid) == pid {
                    kill(-pid, SIGTERM)
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                        if kill(-pid, 0) == 0 { kill(-pid, SIGKILL) }
                    }
                } else {
                    kill(pid, SIGTERM)
                }
            }
            var stdoutData = Data()
            var stderrData = Data()
            var stderrBuffer = ""
        }

        let box = SharedProcessBox()

        let job = UUID().uuidString
        let scratch = environment["TMPDIR"].map { URL(fileURLWithPath: $0).appendingPathComponent(job) }
        defer {
            if let scratch { try? FileManager.default.removeItem(at: scratch) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/bash")
                proc.arguments = [scriptPath] + arguments

                var env = ProcessInfo.processInfo.environment
                for (k, v) in environment {
                    env[k] = v
                }
                env["PLAUD_WORKER_JOB"] = job
                proc.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                let drained = DispatchGroup()
                let reader: @Sendable (Data) -> Void = { chunk in
                    let linesToEmit: [String] = box.lock.withLock {
                        box.stderrData.append(chunk)
                        guard let text = String(data: chunk, encoding: .utf8) else { return [] }
                        box.stderrBuffer.append(text)
                        var stages: [String] = []
                        while let nl = box.stderrBuffer.firstIndex(of: "\n") {
                            let line = String(box.stderrBuffer[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                            box.stderrBuffer = String(box.stderrBuffer[box.stderrBuffer.index(after: nl)...])
                            if line.hasPrefix("PROGRESS:") {
                                stages.append(String(line.dropFirst("PROGRESS:".count)))
                            }
                        }
                        return stages
                    }
                    if let onProgressStage {
                        for stage in linesToEmit {
                            onProgressStage(stage)
                        }
                    }
                }

                proc.terminationHandler = { finished in
                    drained.wait()
                    let (wasCancelled, outStr, errStr): (Bool, String, String) = box.lock.withLock {
                        if box.cancelled && finished.processIdentifier > 1 {
                            // A child may have ignored SIGTERM and closed its pipes.
                            kill(-finished.processIdentifier, SIGKILL)
                        }
                        box.process = nil
                        return (
                            box.cancelled,
                            String(data: box.stdoutData, encoding: .utf8) ?? "",
                            String(data: box.stderrData, encoding: .utf8) ?? ""
                        )
                    }

                    if wasCancelled {
                        continuation.resume(throwing: SpeechBridgeError.cancelled)
                    } else {
                        continuation.resume(
                            returning: SpeechProcessResult(
                                exitCode: finished.terminationStatus,
                                stdout: outStr,
                                stderr: errStr
                            )
                        )
                    }
                }

                do {
                    // Register both drains before starting: even an instant exit must wait for EOF.
                    drained.enter()
                    drained.enter()
                    try proc.run()
                    let wasCancelled = box.lock.withLock {
                        box.process = proc
                        return box.cancelled
                    }
                    if wasCancelled { box.cancel() }
                    DispatchQueue.global(qos: .utility).async {
                        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                        box.lock.withLock { box.stdoutData = data }
                        drained.leave()
                    }
                    DispatchQueue.global(qos: .utility).async {
                        while true {
                            let data = stderrPipe.fileHandleForReading.availableData
                            if data.isEmpty { break }
                            reader(data)
                        }
                        drained.leave()
                    }
                } catch {
                    drained.leave()
                    drained.leave()
                    continuation.resume(throwing: SpeechBridgeError.processFailed(exitCode: -1, detail: error.localizedDescription))
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}

// MARK: - SpeechTranscriptionBridge

/// Managed Swift bridge over `speech-worker/scripts/run_worker.sh`.
/// Every operation runs in a short-lived child process that exits cleanly and frees MLX/PyTorch RAM.
public final class SpeechTranscriptionBridge: @unchecked Sendable {
    private let runner: SpeechWorkerProcessRunning
    private let fileManager: FileManager
    private let homePath: String
    private let searchBaseDirectories: [URL]?

    public init(
        runner: SpeechWorkerProcessRunning = ProcessSpeechWorkerRunner(),
        fileManager: FileManager = .default,
        homePath: String = NSHomeDirectory(),
        searchBaseDirectories: [URL]? = nil
    ) {
        self.runner = runner
        self.fileManager = fileManager
        self.homePath = homePath
        self.searchBaseDirectories = searchBaseDirectories
    }

    public func inspectHealth(config: SpeechWorkerConfiguration) -> ExternalStorageHealth {
        SpeechStorageGuard.inspectHealth(
            config: config,
            fileManager: fileManager,
            homePath: homePath,
            searchBaseDirectories: searchBaseDirectories
        )
    }

    private func requireReadyScript(config: SpeechWorkerConfiguration) throws -> String {
        let health = inspectHealth(config: config)
        guard health.isReady, let script = health.resolvedWorkerScriptPath else {
            throw SpeechBridgeError.externalDiskUnavailable(
                health.blockingReason ?? "外置盘语音引擎未就绪，请检查 /Volumes/Speech/Models/speech。"
            )
        }
        return script
    }

    /// Runs local transcription & speaker diarization on `audioURL`, writing structured JSON to `outputJSONURL`.
    public func transcribe(
        audioURL: URL,
        outputJSONURL: URL,
        config: SpeechWorkerConfiguration,
        language: String = "zh",
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> TranscriptDocument {
        if config.selectedEngine.isCloud {
            throw SpeechBridgeError.cloudEngineNotEnabled(
                "\(config.selectedEngine.displayName) 为预留云端接口（默认关闭）。请切换本地主力引擎 G2，或待后续版本在钥匙串配置云端 API Key 后启用。"
            )
        }
        let script = try requireReadyScript(config: config)
        try fileManager.createDirectory(at: outputJSONURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var args = [
            "transcribe",
            audioURL.standardizedFileURL.path,
            "--engine", config.selectedEngine.rawValue,
            "--language", language,
            "--output", outputJSONURL.standardizedFileURL.path,
        ]
        if config.enableVoiceprintMatching {
            args.append("--match-voiceprints")
        }
        if config.enableLocalLLMRefinement {
            args.append("--refine")
        }

        let procResult = try await runner.run(
            scriptPath: script,
            arguments: args,
            environment: config.cacheEnvironmentDictionary(),
            onProgressStage: { raw in
                onProgress?(SpeechTimeFormatting.localizedProgressPhase(raw))
            }
        )

        guard procResult.exitCode == 0 else {
            throw SpeechBridgeError.processFailed(
                exitCode: procResult.exitCode,
                detail: Self.compactErrorSummary(stderr: procResult.stderr, stdout: procResult.stdout)
            )
        }

        guard let data = try? Data(contentsOf: outputJSONURL) else {
            throw SpeechBridgeError.invalidOutput("未找到引擎输出的转写文件：\(outputJSONURL.lastPathComponent)")
        }
        do {
            return try JSONDecoder().decode(TranscriptDocument.self, from: data)
        } catch {
            throw SpeechBridgeError.invalidOutput(error.localizedDescription)
        }
    }

    /// Runs local OMLX/MTPLX light proofreading and meeting minutes on an existing transcript JSON.
    public func refineTranscript(
        transcriptJSONURL: URL,
        config: SpeechWorkerConfiguration,
        glossary: [String] = []
    ) async throws -> TranscriptDocument {
        let script = try requireReadyScript(config: config)
        var args = [
            "refine",
            transcriptJSONURL.standardizedFileURL.path,
            "--output", transcriptJSONURL.standardizedFileURL.path,
        ]
        if !glossary.isEmpty {
            args.append("--glossary")
            args.append(contentsOf: glossary)
        }

        let procResult = try await runner.run(
            scriptPath: script,
            arguments: args,
            environment: config.cacheEnvironmentDictionary(),
            onProgressStage: nil
        )
        guard procResult.exitCode == 0 else {
            throw SpeechBridgeError.processFailed(
                exitCode: procResult.exitCode,
                detail: Self.compactErrorSummary(stderr: procResult.stderr, stdout: procResult.stdout)
            )
        }
        guard let data = try? Data(contentsOf: transcriptJSONURL),
              let doc = try? JSONDecoder().decode(TranscriptDocument.self, from: data) else {
            throw SpeechBridgeError.invalidOutput("校对完成后无法重新读取转写 JSON。")
        }
        return doc
    }

    /// Lists all enrolled local speaker voiceprints stored on the external disk.
    public func listVoiceprints(config: SpeechWorkerConfiguration) async throws -> [VoiceprintProfileRecord] {
        let script = try requireReadyScript(config: config)
        let procResult = try await runner.run(
            scriptPath: script,
            arguments: ["voiceprint", "list"],
            environment: config.cacheEnvironmentDictionary(),
            onProgressStage: nil
        )
        guard procResult.exitCode == 0 else {
            throw SpeechBridgeError.processFailed(
                exitCode: procResult.exitCode,
                detail: Self.compactErrorSummary(stderr: procResult.stderr, stdout: procResult.stdout)
            )
        }
        return try Self.decodeJSON([VoiceprintProfileRecord].self, fromOutput: procResult.stdout)
    }

    /// Enrolls a speaker into the external-disk 3D-Speaker ERes2NetV2 voiceprint store using
    /// clean non-overlapping segments from `transcriptJSONURL`.
    public func enrollSpeakerVoiceprint(
        transcriptJSONURL: URL,
        audioURL: URL,
        speakerId: String,
        name: String,
        config: SpeechWorkerConfiguration
    ) async throws -> VoiceprintProfileRecord {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            throw SpeechBridgeError.invalidConfiguration("说话人姓名不能为空。")
        }
        let script = try requireReadyScript(config: config)
        let args = [
            "voiceprint", "enroll-speaker",
            "--transcript-json", transcriptJSONURL.standardizedFileURL.path,
            "--speaker-id", speakerId,
            "--name", cleanName,
            "--audio", audioURL.standardizedFileURL.path,
        ]
        let procResult = try await runner.run(
            scriptPath: script,
            arguments: args,
            environment: config.cacheEnvironmentDictionary(),
            onProgressStage: nil
        )
        guard procResult.exitCode == 0 else {
            throw SpeechBridgeError.processFailed(
                exitCode: procResult.exitCode,
                detail: Self.compactErrorSummary(stderr: procResult.stderr, stdout: procResult.stdout)
            )
        }
        return try Self.decodeJSON(VoiceprintProfileRecord.self, fromOutput: procResult.stdout)
    }

    /// Deletes a stored speaker voiceprint by UUID.
    public func deleteVoiceprint(uuid: String, config: SpeechWorkerConfiguration) async throws -> Bool {
        let script = try requireReadyScript(config: config)
        let procResult = try await runner.run(
            scriptPath: script,
            arguments: ["voiceprint", "delete", "--uuid", uuid],
            environment: config.cacheEnvironmentDictionary(),
            onProgressStage: nil
        )
        guard procResult.exitCode == 0 else {
            throw SpeechBridgeError.processFailed(
                exitCode: procResult.exitCode,
                detail: Self.compactErrorSummary(stderr: procResult.stderr, stdout: procResult.stdout)
            )
        }
        struct DeleteResponse: Decodable { let deleted: Bool }
        let decoded = try Self.decodeJSON(DeleteResponse.self, fromOutput: procResult.stdout)
        return decoded.deleted
    }

    /// Previews exact Obsidian `orbit` destination paths without writing any files.
    public func previewOrbitExport(
        transcriptJSONURL: URL,
        config: SpeechWorkerConfiguration,
        title: String? = nil
    ) async throws -> OrbitExportPreview {
        guard !config.orbitVaultPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SpeechBridgeError.invalidConfiguration("请先在转写设置中选择归档目录。")
        }
        let script = try requireReadyScript(config: config)
        var args = [
            "export-orbit",
            transcriptJSONURL.standardizedFileURL.path,
            "--out-root", (config.orbitVaultPath as NSString).expandingTildeInPath,
            "--client-id", config.orbitClientId,
            "--preview-only",
        ]
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["--title", title])
        }
        let procResult = try await runner.run(
            scriptPath: script,
            arguments: args,
            environment: config.cacheEnvironmentDictionary(),
            onProgressStage: nil
        )
        guard procResult.exitCode == 0 else {
            throw SpeechBridgeError.processFailed(
                exitCode: procResult.exitCode,
                detail: Self.compactErrorSummary(stderr: procResult.stderr, stdout: procResult.stdout)
            )
        }
        return try Self.decodeJSON(OrbitExportPreview.self, fromOutput: procResult.stdout)
    }

    /// Exports a transcript package into Obsidian `orbit` format ONLY after explicit user confirmation.
    public func exportToOrbit(
        transcriptJSONURL: URL,
        config: SpeechWorkerConfiguration,
        title: String? = nil,
        useRefined: Bool = true,
        userExplicitlyConfirmed: Bool
    ) async throws -> OrbitExportReceipt {
        let outRoot = (config.orbitVaultPath as NSString).expandingTildeInPath
        try OrbitPathGuard.validateExportAuthorization(
            outRoot: outRoot,
            userExplicitlyConfirmed: userExplicitlyConfirmed
        )
        let script = try requireReadyScript(config: config)

        var args = [
            "export-orbit",
            transcriptJSONURL.standardizedFileURL.path,
            "--out-root", outRoot,
            "--client-id", config.orbitClientId,
        ]
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["--title", title])
        }
        if !useRefined {
            args.append("--raw-only")
        }
        // Only unlock real orbit vault flag after explicit UI confirmation gate passes.
        if userExplicitlyConfirmed {
            args.append("--allow-real-orbit-vault")
        }

        let procResult = try await runner.run(
            scriptPath: script,
            arguments: args,
            environment: config.cacheEnvironmentDictionary(),
            onProgressStage: nil
        )
        guard procResult.exitCode == 0 else {
            throw SpeechBridgeError.processFailed(
                exitCode: procResult.exitCode,
                detail: Self.compactErrorSummary(stderr: procResult.stderr, stdout: procResult.stdout)
            )
        }
        return try Self.decodeJSON(OrbitExportReceipt.self, fromOutput: procResult.stdout)
    }

    // MARK: - Helpers

    public static func decodeJSON<T: Decodable>(_ type: T.Type, fromOutput output: String) throws -> T {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8), let direct = try? JSONDecoder().decode(T.self, from: data) {
            return direct
        }
        // Fallback: extract last top-level JSON object or array if libraries printed logs to stdout.
        let openChar: Character = (trimmed.last == "]") ? "[" : "{"
        if let start = trimmed.lastIndex(of: openChar) {
            let slice = String(trimmed[start...])
            if let data = slice.data(using: .utf8), let parsed = try? JSONDecoder().decode(T.self, from: data) {
                return parsed
            }
        }
        throw SpeechBridgeError.invalidOutput(String(trimmed.prefix(240)))
    }

    private static func compactErrorSummary(stderr: String, stdout: String) -> String {
        let lines = (stderr + "\n" + stdout)
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("PROGRESS:") }
        return lines.suffix(4).joined(separator: " | ")
    }
}
