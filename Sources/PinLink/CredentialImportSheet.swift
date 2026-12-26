// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import LinkModel

struct CredentialImportSheet: View {
    @ObservedObject var ble: Bluetooth
    @Environment(\.dismiss) private var dismiss

    @State private var region: V20PlaudRegion = .cn
    @State private var tokenInput: String = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    private let teal = Color(red: 0, green: 0.44, blue: 0.45)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("导入账号授权", systemImage: "key.fill")
                    .font(.title3.bold())
                Spacer()
                Button("关闭") { clearAndDismiss() }
                    .disabled(isSubmitting)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("账号区域").font(.subheadline.weight(.semibold))
                Picker("账号区域", selection: $region) {
                    Text("中文版").tag(V20PlaudRegion.cn)
                    Text("海外版").tag(V20PlaudRegion.global)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(isSubmitting)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("请仅使用有权访问的个人账号与已绑定设备。")
                SecureField("个人账号授权凭据", text: $tokenInput)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isSubmitting)
            }

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(teal)
                Text("导入会连接所选区域的 PLAUD 服务，换取设备凭据并保存在本机钥匙串。请勿分享授权信息。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button("取消") { clearAndDismiss() }
                    .disabled(isSubmitting)
                Button {
                    submit()
                } label: {
                    if isSubmitting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在安全换取并写入钥匙串…")
                        }
                    } else {
                        Text("导入并保存到钥匙串")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(teal)
                .disabled(isSubmitting || tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 540)
        .onDisappear {
            tokenInput = ""
        }
    }

    private func submit() {
        let tokenSnapshot = tokenInput
        tokenInput = ""
        errorMessage = nil
        isSubmitting = true

        Task {
            defer { isSubmitting = false }
            do {
                _ = try await ble.importCredentials(
                    rawToken: tokenSnapshot,
                    region: region
                )
                dismiss()
            } catch {
                errorMessage = V20Redactor.scrubErrorMessage(String(describing: error), maxLength: 220)
            }
        }
    }

    private func clearAndDismiss() {
        tokenInput = ""
        dismiss()
    }
}

struct DeleteDeviceRecordingSheet: View {
    let entry: V20BleFileEntry
    let syncedFileName: String?
    let onConfirm: (ConfirmedSingleFileDeletion) -> Void
    let onCancel: () -> Void

    @State private var acknowledgedUnsyncedRisk = false

    private var isSyncedLocally: Bool { syncedFileName != nil }
    private var canConfirm: Bool { isSyncedLocally || acknowledgedUnsyncedRisk }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "trash.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("确认删除 NotePin S 机身录音？").font(.title3.bold())
                    Text("该操作将发送单条删除指令（cmd 30），仅删除机身这一条录音。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                infoRow("录制时间", V20RecordingNaming.displayTimestamp(for: entry.sessionId))
                infoRow("会话 ID", "\(entry.sessionId)")
                infoRow("文件大小", V20RecordingNaming.formatByteSize(UInt64(entry.size)))
                infoRow("录音场景", V20RecordingNaming.sceneLabel(entry.scene))
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            if let syncedFileName {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("本条录音已同步至本地（\(syncedFileName)）。本次操作仅删除 NotePin S 机身文件，不会删除本地 .ogg 副本。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundStyle(.red)
                        Text("该录音尚未同步到本地，删除后无法恢复！")
                            .font(.headline.bold())
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Toggle(isOn: $acknowledgedUnsyncedRisk) {
                        Text("我已知晓该录音尚未同步到本地，确认永久从机身删除")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.red)
                    }
                    .toggleStyle(.checkbox)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.35)))
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel) { onCancel() }
                Button("确认删除机身文件", role: .destructive) {
                    if let proof = try? ConfirmedSingleFileDeletion(
                        sessionId: entry.sessionId,
                        fileSize: entry.size,
                        wasSyncedLocally: isSyncedLocally,
                        acknowledgedUnsyncedRisk: acknowledgedUnsyncedRisk,
                        userConfirmed: true
                    ) {
                        onConfirm(proof)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(!canConfirm)
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
            Text(verbatim: value).fontWeight(.medium).monospacedDigit()
        }
        .font(.callout)
    }
}
