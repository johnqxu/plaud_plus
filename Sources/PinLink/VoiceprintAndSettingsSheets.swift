// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import LinkModel

struct VoiceprintManagerSheet: View {
    @ObservedObject var transcription: TranscriptionController
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?
    @State private var showEnrollment = false
    @State private var success: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("本地声纹库管理（3D-Speaker ERes2NetV2）")
                        .font(.headline)
                    Text("外置盘持久化存储：\(transcription.config.speechRootPath)/voiceprints")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("添加声纹") {
                    success = nil
                    showEnrollment = true
                }
                .buttonStyle(.borderedProminent)
                Button {
                    Task { await transcription.refreshVoiceprints() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            }

            if let success { Text(success).font(.caption).foregroundStyle(.green) }
            if let err = errorMessage ?? transcription.bannerError {
                Text(err).font(.caption).foregroundStyle(.red)
            }

            Group {
                if transcription.isLoadingVoiceprints {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("正在读取外置盘声纹库…").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if transcription.voiceprints.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "person.wave.2")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("尚未注册任何说话人声纹")
                            .font(.subheadline.weight(.medium))
                        Text("在转写详情页点击任意说话人标签改名，并勾选「保存声纹以便后续录音自动认人」即可自动入库。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(transcription.voiceprints) { vp in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(vp.name).font(.headline)
                                Text(verbatim: "样本数 \(vp.sampleCount) · 模型 \(vp.modelId) · 更新于 \(vp.updatedAt)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                Task {
                                    do {
                                        try await transcription.deleteVoiceprint(uuid: vp.speakerUuid)
                                    } catch {
                                        errorMessage = "删除失败：\(error)"
                                    }
                                }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .controlSize(.small)
                        }
                        .padding(.vertical, 3)
                    }
                    .listStyle(.inset)
                }
            }
            .frame(minHeight: 240)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))

            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: 450)
        .sheet(isPresented: $showEnrollment) {
            VoiceprintEnrollment(transcription: transcription, success: $success)
        }
        .task {
            await transcription.refreshVoiceprints()
        }
    }
}

struct VoiceprintEnrollment: View {
    @ObservedObject var transcription: TranscriptionController
    @Binding var success: String?
    @Environment(\.dismiss) private var dismiss
    @State private var recordingID = ""
    @State private var speakerID = ""
    @State private var name = ""
    @State private var error: String?
    @State private var saving = false

    private var recordings: [LocalAudioRecording] {
        transcription.localRecordings.filter { $0.cachedTranscript?.segments.isEmpty == false }
    }

    var body: some View {
        let selected = recordings.first { $0.id == recordingID }
        let speakers = selected?.cachedTranscript?.speakerSummaries ?? []
        VStack(alignment: .leading, spacing: 14) {
            Text("从转写录音添加声纹").font(.headline)
            if recordings.isEmpty {
                Text("请先在本地录音列表完成转写，再回来选择说话人。")
            } else {
                Picker("录音", selection: $recordingID) {
                    Text("请选择已转写的录音").tag("")
                    ForEach(recordings) { Text($0.fileName).tag($0.id) }
                }
                .onChange(of: recordingID) { speakerID = ""; error = nil }
                Picker("说话人", selection: $speakerID) {
                    Text("请选择说话人").tag("")
                    ForEach(speakers) { person in
                        Text("\(person.displayName) · \(person.id) · \(person.segmentCount) 段 · \(Int(person.totalDurationSec)) 秒").tag(person.id)
                    }
                }
                .disabled(selected == nil)
                TextField("输入姓名，同名将追加样本", text: $name).textFieldStyle(.roundedBorder)
                Text("需要至少 1.5 秒清晰的单人发言。可先在转写详情中试听确认。保存后，新转写会按设置匹配，旧录音需重新转写。")
                    .font(.caption).foregroundStyle(.secondary)
                if !transcription.config.enableVoiceprintMatching {
                    Text("自动匹配已关闭，可在转写设置中开启。").foregroundStyle(.orange)
                }
            }
            if let error { Text(error).foregroundStyle(.red).font(.caption).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.disabled(saving)
                Button(saving ? "正在登记…" : "保存声纹") {
                    guard let selected else { return }
                    saving = true
                    error = nil
                    Task {
                        defer { saving = false }
                        do {
                            _ = try await transcription.renameSpeaker(for: selected.url, speakerId: speakerID,
                                                                      newName: name, enrollVoiceprint: true)
                            success = "已登记「\(name)」，下次转写将使用更新后的声纹库。"
                            dismiss()
                        } catch { self.error = String(describing: error) }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || selected == nil || !speakers.contains { $0.id == speakerID }
                          || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .padding(22).frame(width: 510)
    }
}

struct SpeechSettingsSheet: View {
    @ObservedObject var transcription: TranscriptionController
    @Environment(\.dismiss) private var dismiss

    private let teal = Color(red: 0, green: 0.44, blue: 0.45)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("语音转写与归档设置（Plaud Plus 0.8.0）")
                .font(.headline)

            Form {
                Section("本地默认引擎与外置盘护栏") {
                    Picker("默认引擎", selection: $transcription.config.selectedEngine) {
                        ForEach(SpeechEngineOption.localOptions) { opt in
                            Text(opt.displayName).tag(opt)
                        }
                    }
                    Text(transcription.config.selectedEngine.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("外置盘路径")
                        Spacer()
                        Text(verbatim: transcription.config.speechRootPath)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("挂载与环境状态")
                        Spacer()
                        Text(transcription.storageHealth.summary)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(transcription.storageHealth.isReady ? teal : .red)
                    }
                    HStack {
                        Text("speech-worker 脚本")
                        Spacer()
                        Text(verbatim: transcription.storageHealth.resolvedWorkerScriptPath ?? "未定位")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if Bundle.main.url(forResource: "run_worker", withExtension: "sh", subdirectory: "speech-worker/scripts") != nil {
                            Text("随应用提供").font(.caption)
                        } else {
                            Button("选择…") { transcription.chooseWorkerScript() }.controlSize(.small)
                        }
                    }
                }

                Section("自动化与本机 LLM 增强") {
                    Toggle("同步完成后自动转写新录音", isOn: $transcription.config.autoTranscribeAfterSync)
                    Toggle("转写后自动匹配本地声纹库（ERes2NetV2）", isOn: $transcription.config.enableVoiceprintMatching)
                    Toggle("启用本机 LLM 轻校对与会议纪要（OMLX :8003 / MTPLX :8002）", isOn: $transcription.config.enableLocalLLMRefinement)
                }

                Section("Obsidian orbit 归档设置（仅在手动确认时写入）") {
                    HStack {
                        Text("orbit 根目录")
                        Spacer()
                        Text(verbatim: transcription.config.orbitVaultPath.isEmpty ? "请选择归档目录" : transcription.config.orbitVaultPath)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("更改…") { transcription.chooseOrbitVaultDirectory() }
                            .controlSize(.small)
                    }
                    TextField("客户端标识（clientId）", text: $transcription.config.orbitClientId)
                }

                Section("预留云端双引擎（默认关闭 · 未来 API Key 仅存 macOS 钥匙串）") {
                    HStack {
                        Label("阿里云通义听悟 / 百炼（Paraformer-v2）", systemImage: "cloud")
                        Spacer()
                        Text("预留接口 · 默认关闭")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Label("火山引擎豆包语音大模型", systemImage: "cloud")
                        Spacer()
                        Text("预留接口 · 默认关闭")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("默认语音引擎在本机处理。如开启校对，转写文字和说话人标签会发给本机配置的服务。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("重新检测外置盘") {
                    transcription.refreshStorageHealth()
                }
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(teal)
            }
        }
        .padding(20)
        .frame(width: 620, height: 560)
    }
}
