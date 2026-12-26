// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import LinkModel

struct TranscriptionDetailView: View {
    let recording: LocalAudioRecording
    @ObservedObject var transcription: TranscriptionController
    @ObservedObject var playback: AudioPlaybackController
    @Environment(\.dismiss) private var dismiss

    @State private var document: TranscriptDocument
    @State private var showTiming = false
    @State private var preferRefined: Bool = true
    @State private var showMinutesPanel: Bool = false
    @State private var isRefining: Bool = false
    @State private var refineError: String?

    // Speaker rename + voiceprint enrollment sheet
    @State private var editingSpeaker: TranscriptSpeakerSummary?
    @State private var renameInput: String = ""
    @State private var saveVoiceprintToggle: Bool = true
    @State private var isSavingSpeaker: Bool = false
    @State private var enrollmentError: String?
    @State private var speakerSaveMessage: String?

    // Obsidian orbit confirmation sheet
    @State private var showOrbitConfirmSheet: Bool = false
    @State private var orbitPreview: OrbitExportPreview?
    @State private var orbitTitleInput: String = ""
    @State private var isPreparingOrbit: Bool = false
    @State private var isExportingOrbit: Bool = false
    @State private var orbitReceipt: OrbitExportReceipt?
    @State private var orbitError: String?

    private let teal = Color(red: 0, green: 0.44, blue: 0.45)
    private let speakerPalette: [Color] = [
        Color(red: 0.0, green: 0.45, blue: 0.48),
        Color(red: 0.25, green: 0.42, blue: 0.85),
        Color(red: 0.68, green: 0.30, blue: 0.62),
        Color(red: 0.82, green: 0.45, blue: 0.12),
        Color(red: 0.18, green: 0.58, blue: 0.34),
        Color(red: 0.72, green: 0.24, blue: 0.30),
    ]

    init(
        recording: LocalAudioRecording,
        document: TranscriptDocument,
        transcription: TranscriptionController
    ) {
        self.recording = recording
        self.transcription = transcription
        self.playback = transcription.playback
        self._document = State(initialValue: document)
        self._preferRefined = State(initialValue: document.hasRefinedText)
        self._showMinutesPanel = State(initialValue: document.refinement?.hasStructuredMinutes == true)
    }

    private var activeSegmentIndex: Int? {
        guard playback.isPlaying || playback.currentTime > 0 else { return nil }
        return document.activeSegmentIndex(at: playback.currentTime)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            playbackBar
            speakerSummaryStrip

            if showMinutesPanel {
                minutesPanel
            }

            if let msg = speakerSaveMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(msg).font(.caption)
                    Spacer()
                    Button("关闭") { speakerSaveMessage = nil }.controlSize(.mini)
                }
                .padding(8)
                .background(Color.green.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            if let err = refineError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(err).font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("关闭") { refineError = nil }.controlSize(.mini)
                }
                .padding(8)
                .background(Color.orange.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            if let warning = document.warnings.first ?? document.refinement?.error {
                Text(warning).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            timelineList
        }
        .padding(20)
        .frame(minWidth: 860, idealWidth: 960, minHeight: 640, idealHeight: 720)
        .task {
            await playback.load(audioURL: recording.url)
        }
        .onChange(of: transcription.cachedTranscript(for: recording.url)) { _, newDoc in
            guard let newDoc else { return }
            document = newDoc
            preferRefined = newDoc.hasRefinedText
        }
        .onDisappear {
            playback.pause()
        }
        .sheet(item: $editingSpeaker) { speaker in
            speakerRenameSheet(speaker).interactiveDismissDisabled(isSavingSpeaker)
        }
        .sheet(isPresented: $showOrbitConfirmSheet) {
            orbitExportSheet
        }
    }

    // MARK: - Header & Action Controls

    private var headerBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: recording.displayTitle)
                    .font(.title3.bold().monospacedDigit())
                Text(verbatim: "\(recording.fileName) · \(document.engine.engineName) · \(document.speakerCount) 位说话人 · RTF \(String(format: "%.2f", document.metrics.rtf))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if document.hasRefinedText {
                Picker("文本模式", selection: $preferRefined) {
                    Text("原文").tag(false)
                    Text("LLM 轻校对").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
            }

            Button {
                if document.refinement?.hasStructuredMinutes == true {
                    showMinutesPanel.toggle()
                } else {
                    triggerLocalLLMRefinement()
                }
            } label: {
                if isRefining || transcription.refining.contains(recording.id) {
                    ProgressView().controlSize(.small)
                } else {
                    Label(
                        document.refinement?.hasStructuredMinutes == true
                            ? (showMinutesPanel ? "隐藏纪要" : "查看纪要")
                            : "本机 LLM 校对/纪要",
                        systemImage: "sparkles"
                    )
                }
            }
            .disabled(isRefining || transcription.refining.contains(recording.id))

            Button {
                openOrbitExportPreview()
            } label: {
                Label("归档到 Obsidian", systemImage: "tray.and.arrow.down.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(teal)

            Button("关闭") {
                playback.pause()
                dismiss()
            }
        }
    }

    // MARK: - Playback Bar

    private var timingRows: [(key: String, label: String, seconds: Double)] {
        let labels = [("decode_sec", "解码"), ("diarizen_sec", "分离（含启动）"),
                      ("diarizen_cpu_sec", "　CPU 推理"), ("diarizen_mps_sec", "　MPS 推理"),
                      ("qwen3_asr_sec", "识别"), ("qwen3_align_sec", "强制对齐"),
                      ("voiceprint_sec", "声纹"), ("refine_sec", "校对与纪要"), ("total_sec", "总耗时")]
        return labels.compactMap { key, label in
            guard let seconds = document.metrics.stageTimingsSec[key] else { return nil }
            return (key, label, seconds)
        }
    }

    private var playbackBar: some View {
        RecordingPlaybackBar(playback: playback) {
            Button {
                showTiming.toggle()
            } label: {
                Label(String(format: "%.1f 秒", document.metrics.elapsedSec), systemImage: "timer")
            }
            .disabled(timingRows.isEmpty)
            .help("查看阶段耗时")
            .popover(isPresented: $showTiming) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("本地处理耗时").font(.headline)
                    ForEach(timingRows, id: \.key) { row in
                        HStack {
                            Text(row.label)
                            Spacer()
                            Text(String(format: "%.2f 秒", row.seconds)).monospacedDigit()
                        }
                    }
                }.padding().frame(width: 260)
            }
        }
    }

    // MARK: - Speaker Summary Pills (Click to Batch Rename + Enroll Voiceprint)

    private var speakerSummaryStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text("说话人（点击改名/存声纹）：")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(Array(document.speakerSummaries.enumerated()), id: \.element.id) { idx, spk in
                    let color = speakerColor(for: spk.speakerId, fallbackIndex: idx)
                    Button {
                        enrollmentError = nil
                        editingSpeaker = spk
                        renameInput = spk.matchStatus == "unknown" ? "" : spk.displayName.replacingOccurrences(of: "?", with: "")
                        saveVoiceprintToggle = true
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(color).frame(width: 8, height: 8)
                            Text(spk.displayName)
                                .font(.caption.weight(.semibold))
                            Text("\(spk.segmentCount)段")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if spk.matchStatus == "matched" {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(color.opacity(0.12))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Structured Local LLM Minutes Panel

    @ViewBuilder
    private var minutesPanel: some View {
        if let ref = document.refinement {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("本机 LLM 会议纪要与行动项", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.purple)
                    if let model = ref.model {
                        Text(verbatim: "（\(model) · 校对 \(ref.correctionsCount) 处）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重新生成") { triggerLocalLLMRefinement() }
                        .controlSize(.mini)
                        .disabled(isRefining || transcription.refining.contains(recording.id))
                }

                if !ref.summary.isEmpty {
                    Text(ref.summary)
                        .font(.callout)
                        .textSelection(.enabled)
                }

                HStack(alignment: .top, spacing: 16) {
                    if !ref.keyTopics.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("关键议题").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(ref.keyTopics, id: \.self) { topic in
                                Text("• \(topic)").font(.caption)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !ref.decisions.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("关键结论").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(ref.decisions, id: \.self) { dec in
                                Text("• \(dec)").font(.caption)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !ref.actionItems.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("行动项").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(ref.actionItems) { item in
                                HStack(alignment: .top, spacing: 4) {
                                    Text("☐").font(.caption)
                                    Text("\(item.owner.map { "\($0)：" } ?? "")\(item.task)")
                                        .font(.caption)
                                    if let ts = item.timestamp {
                                        Text("[\(ts)]")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(teal)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(12)
            .background(Color.purple.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.purple.opacity(0.22)))
        }
    }

    // MARK: - Multi-Speaker Timeline

    private var timelineList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(document.segments) { seg in
                        let isActive = activeSegmentIndex == seg.index
                        let color = speakerColor(for: seg.speakerId, fallbackIndex: seg.index)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Button {
                                    if let spk = document.speakerSummaries.first(where: { $0.speakerId == seg.speakerId }) {
                                        enrollmentError = nil
                                        editingSpeaker = spk
                                        renameInput = spk.matchStatus == "unknown" ? "" : spk.displayName.replacingOccurrences(of: "?", with: "")
                                        saveVoiceprintToggle = true
                                    }
                                } label: {
                                    Text(seg.displaySpeaker)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(color.opacity(0.18))
                                        .foregroundStyle(color)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)

                                Text(seg.formattedTimeRange)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)

                                if seg.isOverlap {
                                    Text("重叠")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.orange.opacity(0.16))
                                        .foregroundStyle(.orange)
                                        .clipShape(Capsule())
                                }

                                Spacer()

                                if isActive {
                                    Label("播放中", systemImage: "speaker.wave.2.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(teal)
                                }
                            }

                            Text(seg.effectiveText(preferRefined: preferRefined))
                                .font(.body)
                                .lineSpacing(3)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(10)
                        .background(isActive ? teal.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(isActive ? teal.opacity(0.6) : Color.secondary.opacity(0.18), lineWidth: isActive ? 1.5 : 1)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            playback.seek(to: seg.start, autoPlay: true)
                        }
                        .id(seg.index)
                    }
                }
                .padding(4)
            }
            .onChange(of: activeSegmentIndex) { _, newIdx in
                if let newIdx, playback.isPlaying {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(newIdx, anchor: .center)
                    }
                }
            }
        }
    }

    // MARK: - Speaker Rename & Voiceprint Enrollment Sheet

    private func speakerRenameSheet(_ speaker: TranscriptSpeakerSummary) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("重命名说话人 · \(speaker.displayName)")
                .font(.headline)
            Text("将把本录音中属于 \(speaker.speakerId) 的全部 \(speaker.segmentCount) 段发言批量更新为新姓名。")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("输入真实姓名（如：老板 / 张三）", text: $renameInput)
                .textFieldStyle(.roundedBorder)

            Toggle("保存声纹以便后续录音自动认人（3D-Speaker ERes2NetV2）", isOn: $saveVoiceprintToggle)
                .font(.callout)
            Text("请选择至少有 1.5 秒清晰单人发言的说话人。勾选后同名追加样本，新录音转写时匹配。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if let enrollmentError {
                Text(enrollmentError).foregroundStyle(.red).font(.caption).textSelection(.enabled)
            }
            HStack {
                if isSavingSpeaker { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { editingSpeaker = nil }.disabled(isSavingSpeaker)
                Button("保存") {
                    enrollmentError = nil
                    isSavingSpeaker = true
                    let targetName = renameInput
                    let enroll = saveVoiceprintToggle
                    Task {
                        do {
                            let updated = try await transcription.renameSpeaker(
                                for: recording.url,
                                speakerId: speaker.speakerId,
                                newName: targetName,
                                enrollVoiceprint: enroll
                            )
                            document = updated
                            speakerSaveMessage = enroll
                                ? "已将 \(speaker.speakerId) 重命名为「\(targetName)」并存入本地声纹库。"
                                : "已将 \(speaker.speakerId) 重命名为「\(targetName)」。"
                            editingSpeaker = nil
                        } catch {
                            enrollmentError = "保存说话人/声纹失败：\(error)"
                        }
                        isSavingSpeaker = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(teal)
                .disabled(isSavingSpeaker || renameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
        .disabled(isSavingSpeaker)
    }

    // MARK: - Obsidian Orbit Export Confirmation Sheet

    private var orbitExportSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("确认归档到 Obsidian（orbit 规范）")
                .font(.headline)

            if isPreparingOrbit {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在生成目标路径预览…").font(.callout)
                }
            } else if let receipt = orbitReceipt {
                VStack(alignment: .leading, spacing: 8) {
                    Label("归档成功（音频原件外留，未入 Git）", systemImage: "checkmark.seal.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.green)
                    Text(verbatim: receipt.packageDir)
                        .font(.caption.monospacedDigit())
                        .textSelection(.enabled)
                        .padding(8)
                        .background(Color(nsColor: .controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    HStack {
                        Button("在访达中打开归档目录") {
                            transcription.openFolderInFinder(receipt.packageDir)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(teal)
                        Spacer()
                        Button("完成") {
                            showOrbitConfirmSheet = false
                            orbitReceipt = nil
                        }
                    }
                }
            } else {
                TextField("笔记标题（可选）", text: $orbitTitleInput)
                    .textFieldStyle(.roundedBorder)

                if let preview = orbitPreview {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("目标归档路径预览：")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(verbatim: preview.packageDir)
                            .font(.caption.monospacedDigit())
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 6))

                        Text("将生成文件：\(preview.files.joined(separator: "、"))")
                            .font(.caption)
                        Text("安全护栏：原始 .ogg 音频留在本地目录不入 Git；若同路径已存在将自动换新 UUID 防止重名覆写。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if let err = orbitError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack {
                    Spacer()
                    Button("取消") { showOrbitConfirmSheet = false }
                    Button("确认归档") {
                        performOrbitExport()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(teal)
                    .disabled(isExportingOrbit || orbitPreview == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    // MARK: - Actions

    private func triggerLocalLLMRefinement() {
        isRefining = true
        refineError = nil
        Task {
            do {
                let updated = try await transcription.runLocalLLMRefinement(for: recording.url)
                document = updated
                if updated.hasRefinedText { preferRefined = true }
                if updated.refinement?.hasStructuredMinutes == true {
                    showMinutesPanel = true
                }
                if updated.refinement?.status == "degraded", let err = updated.refinement?.error {
                    refineError = "本机 LLM 服务已降级：\(err)"
                }
            } catch {
                refineError = "本机 LLM 轻校对/纪要失败：\(error)"
            }
            isRefining = false
        }
    }

    private func openOrbitExportPreview() {
        orbitReceipt = nil
        orbitError = nil
        orbitPreview = nil
        isPreparingOrbit = true
        showOrbitConfirmSheet = true
        Task {
            do {
                let preview = try await transcription.previewOrbitExport(
                    for: recording.url,
                    title: orbitTitleInput.isEmpty ? nil : orbitTitleInput
                )
                orbitPreview = preview
                if orbitTitleInput.isEmpty {
                    orbitTitleInput = preview.title
                }
            } catch {
                orbitError = "生成归档预览失败：\(error)"
            }
            isPreparingOrbit = false
        }
    }

    private func performOrbitExport() {
        isExportingOrbit = true
        orbitError = nil
        Task {
            do {
                let receipt = try await transcription.exportToOrbit(
                    for: recording.url,
                    title: orbitTitleInput.isEmpty ? nil : orbitTitleInput,
                    useRefined: preferRefined,
                    userExplicitlyConfirmed: true
                )
                orbitReceipt = receipt
            } catch {
                orbitError = "归档失败：\(error)"
            }
            isExportingOrbit = false
        }
    }

    private func speakerColor(for speakerId: String, fallbackIndex: Int) -> Color {
        if let idx = document.speakerSummaries.firstIndex(where: { $0.speakerId == speakerId }) {
            return speakerPalette[idx % speakerPalette.count]
        }
        return speakerPalette[abs(fallbackIndex) % speakerPalette.count]
    }
}

struct RecordingPlaybackBar<Accessory: View>: View {
    @ObservedObject var playback: AudioPlaybackController
    @ViewBuilder var accessory: Accessory
    private let teal = Color(red: 0, green: 0.44, blue: 0.45)

    var body: some View {
        HStack(spacing: 12) {
            Button {
                playback.togglePlayPause()
            } label: {
                Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(teal)
            }
            .buttonStyle(.plain)
            .disabled(playback.isPreparing || playback.duration <= 0)

            accessory
            Toggle("人声增强", isOn: Binding(
                get: { playback.enhanced },
                set: { enabled in Task { await playback.setEnhanced(enabled) } }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(playback.isPreparing || playback.duration <= 0)
            .help("仅增强回放中的弱人声，不更改原录音、转写和声纹。")
            if playback.isPreparing {
                ProgressView().controlSize(.small)
                Text("正在准备播放副本…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let err = playback.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                Text(SpeechTimeFormatting.formatHHMMSS(playback.currentTime))
                    .font(.caption.monospacedDigit())
                    .frame(width: 60, alignment: .trailing)

                Slider(
                    value: Binding(
                        get: { playback.currentTime },
                        set: { playback.seek(to: $0, autoPlay: playback.isPlaying) }
                    ),
                    in: 0...max(playback.duration, 0.1)
                )
                .tint(teal)

                Text(SpeechTimeFormatting.formatHHMMSS(playback.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 60, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
    }
}
