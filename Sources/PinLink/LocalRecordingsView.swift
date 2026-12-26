// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import LinkModel

struct LocalRecordingsView: View {
    @ObservedObject var ble: Bluetooth
    @ObservedObject var transcription: TranscriptionController
    @State private var showVoiceprints = false
    @State private var showSettings = false
    @State private var searchText = ""

    private let teal = Color(red: 0, green: 0.44, blue: 0.45)

    private var filteredRecordings: [LocalAudioRecording] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return transcription.localRecordings }
        return transcription.localRecordings.filter { rec in
            rec.fileName.lowercased().contains(q)
                || rec.displayTitle.lowercased().contains(q)
                || (rec.cachedTranscript?.rawFullText.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            storageAndEngineHeader

            if let error = transcription.bannerError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                    Spacer()
                    Button("关闭") { transcription.bannerError = nil }
                        .controlSize(.mini)
                }
                .padding(8)
                .background(Color.red.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 10) {
                TextField("搜索本地录音文件名、时间或转写内容", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                Button {
                    transcription.refreshStorageHealth()
                    transcription.refreshLocalRecordings()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                Button {
                    showVoiceprints = true
                } label: {
                    Label("声纹库管理", systemImage: "person.wave.2")
                }
                Button {
                    showSettings = true
                } label: {
                    Label("转写设置", systemImage: "slider.horizontal.3")
                }
            }

            recordingsList
        }
        .onAppear {
            transcription.refreshStorageHealth()
            transcription.refreshLocalRecordings()
        }
        .sheet(isPresented: $showVoiceprints) {
            VoiceprintManagerSheet(transcription: transcription)
        }
        .sheet(isPresented: $showSettings) {
            SpeechSettingsSheet(transcription: transcription)
        }
    }

    private var storageAndEngineHeader: some View {
        HStack(spacing: 12) {
            // External disk & worker status card
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: transcription.storageHealth.isReady ? "externaldrive.fill.badge.checkmark" : "externaldrive.badge.exclamationmark")
                        .foregroundStyle(transcription.storageHealth.isReady ? teal : .red)
                    Text(transcription.storageHealth.summary)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(transcription.storageHealth.isReady ? teal : .red)
                    Spacer()
                    Text("语音环境存储检查")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(teal.opacity(0.12))
                        .foregroundStyle(teal)
                        .clipShape(Capsule())
                }
                Text(verbatim: transcription.storageHealth.speechRootPath)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let reason = transcription.storageHealth.blockingReason {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else {
                    Text("默认引擎锁定 G2（DiariZen + Qwen3-ASR MLX）· 子进程隔离释放内存")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(transcription.storageHealth.isReady ? Color.secondary.opacity(0.2) : Color.red.opacity(0.4)))

            // Engine & quick switches card
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("转写引擎")
                        .font(.subheadline.weight(.semibold))
                    Picker("转写引擎", selection: $transcription.config.selectedEngine) {
                        Section("本机语音引擎") {
                            ForEach(SpeechEngineOption.localOptions) { opt in
                                Text(opt.shortLabel).tag(opt)
                            }
                        }
                        Section("预留云端双引擎（默认关闭）") {
                            ForEach(SpeechEngineOption.cloudOptions) { opt in
                                Text(opt.shortLabel).tag(opt)
                            }
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                }
                HStack(spacing: 14) {
                    Toggle("同步后自动转写", isOn: $transcription.config.autoTranscribeAfterSync)
                        .font(.caption)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                    Toggle("本机 LLM 校对/纪要", isOn: $transcription.config.enableLocalLLMRefinement)
                        .font(.caption)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                Text(verbatim: "本地目录：\(ble.exportDirectory.path)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
        }
    }

    private var recordingsList: some View {
        Group {
            if filteredRecordings.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "waveform.badge.magnifyingglass")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(transcription.localRecordings.isEmpty ? "本地目录暂无已同步的 .ogg 录音" : "没有匹配的录音")
                        .font(.title3.weight(.medium))
                    Text("请先在「扫描与同步」通过 Wi-Fi 快传或蓝牙同步 NotePin S 录音，或在目录设置中选择已有 .ogg 所在目录。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredRecordings) { rec in
                    let status = transcription.status(for: rec.url)
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(verbatim: rec.displayTitle)
                                    .font(.headline.monospacedDigit())
                                transcriptionBadge(status)
                                if let doc = rec.cachedTranscript, doc.refinement?.status == "ok" {
                                    Text("含纪要")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.purple.opacity(0.14))
                                        .foregroundStyle(.purple)
                                        .clipShape(Capsule())
                                }
                            }
                            HStack(spacing: 8) {
                                Text(verbatim: rec.fileName)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("·")
                                Text(verbatim: V20RecordingNaming.formatByteSize(rec.byteSize))
                                if let doc = rec.cachedTranscript {
                                    Text("·")
                                    Text(verbatim: "\(doc.engine.engineId) · RTF \(String(format: "%.2f", doc.metrics.rtf))")
                                }
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)

                            if let issue = rec.cachedTranscript?.warnings.first {
                                Text(issue).font(.caption2).foregroundStyle(.orange).lineLimit(2)
                            }
                            if case .failed(let reason) = status {
                                Text(reason)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                            }
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 6) {
                            if status.isRunning {
                                if rec.cachedTranscript != nil {
                                    Button("查看转写") { transcription.openDetail(for: rec.url) }.controlSize(.small)
                                }
                                if case .running = status { ProgressView().controlSize(.small) }
                                Button("取消") {
                                    transcription.cancelTranscription(for: rec.url)
                                }
                                .controlSize(.small)
                            } else if rec.cachedTranscript != nil {
                                Button("查看转写") {
                                    transcription.openDetail(for: rec.url)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(teal)
                                .controlSize(.small)

                                Button("重跑") {
                                    transcription.startTranscription(for: rec.url)
                                }
                                .controlSize(.small)
                                .disabled(!transcription.storageHealth.isReady)
                            } else {
                                Button("转写") {
                                    transcription.startTranscription(for: rec.url)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(teal)
                                .controlSize(.small)
                                .disabled(!transcription.storageHealth.isReady)
                            }

                            Button("在访达中显示") {
                                transcription.revealInFinder(rec.url)
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 5)
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
    }

    private func transcriptionBadge(_ status: TranscriptionTaskStatus) -> some View {
        let color: Color = switch status {
        case .notTranscribed: .secondary
        case .queued: .blue
        case .running: teal
        case .completed: .green
        case .failed: .red
        }
        return Text(status.badgeText)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}
