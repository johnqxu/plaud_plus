// SPDX-License-Identifier: MPL-2.0
import AppKit
import SwiftUI
import LinkModel

struct WiFiFastTransferCard: View {
    @ObservedObject var ble: Bluetooth
    @State private var copiedPassword = false

    private let teal = Color(red: 0, green: 0.44, blue: 0.45)

    private static let stepTitles = [
        "1. 开启热点",
        "2. 切入热点",
        "3. 8081 连入",
        "4. 高速同步",
        "5. 关闭热点"
    ]

    var body: some View {
        let phase = ble.wifiPhase
        VStack(alignment: .leading, spacing: 10) {
            headerRow(phase)

            if phase.stepIndex > 0 {
                stepBar(activeStep: phase.stepIndex, isCompleted: {
                    if case .completed = phase { return true }
                    return false
                }())
            }

            switch phase {
            case .idle:
                EmptyView()

            case .bleAuthenticating:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在确认蓝牙 V20 鉴权与会话密钥…")
                        .font(.callout)
                }

            case .openingHotspot:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在向 NotePin S 发送开启热点指令（BLE cmd 10），请保持设备靠近 Mac…")
                        .font(.callout)
                }

            case .waitingForWiFiJoin(let ssid, let password, let source, let iface, let port):
                hotspotGuideView(
                    ssid: ssid,
                    password: password,
                    passwordSource: source,
                    interfaceName: iface,
                    localIP: nil,
                    port: port
                )

            case .listeningForDevice(let ssid, let password, let localIP, let port, let iface):
                hotspotGuideView(
                    ssid: ssid,
                    password: password,
                    passwordSource: nil,
                    interfaceName: iface,
                    localIP: localIP,
                    port: port
                )

            case .wifiHandshaking(let peerIP, let cipherAlgo):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("NotePin S（\(peerIP)）已连入 8081，正在完成 \(cipherAlgo) 加密握手与读取文件列表…")
                        .font(.callout)
                }

            case .syncing(let progress):
                syncingView(progress)

            case .closingHotspot:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在发送关闭热点指令（WifiClose + BLE cmd 13），保护设备电量…")
                        .font(.callout)
                }

            case .completed(let summary):
                completedView(summary)

            case .fallingBackToBLE(let reason, let remaining, let completedCount):
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("已无缝回退至蓝牙增量同步")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.orange)
                            Text("\(reason)（Wi-Fi 已落盘 \(completedCount) 条，剩余 \(remaining.count) 条由蓝牙接续拉取，机身原文件完好保留）")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    diagnosticsDisclosure()
                }

            case .failed(let reason, let canFallback, let remaining, let completedCount):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Wi-Fi 快传已中止")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.red)
                            Text(reason)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if completedCount > 0 {
                                Text("已成功原子落盘的 \(completedCount) 条 .ogg 录音已保留，不会重复拉取。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack(spacing: 8) {
                        if canFallback {
                            Button {
                                ble.fallbackWiFiToBLE()
                            } label: {
                                Label(
                                    remaining.isEmpty ? "改用蓝牙同步" : "改用蓝牙续传剩余 \(remaining.count) 条",
                                    systemImage: "wave.3.right"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(teal)
                            .controlSize(.small)
                        }
                        Button("关闭提示") {
                            ble.dismissWiFiBanner()
                        }
                        .controlSize(.small)
                    }
                    diagnosticsDisclosure()
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground(phase))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(cardBorder(phase)))
    }

    // MARK: - Subviews

    private func headerRow(_ phase: V20WiFiSyncPhase) -> some View {
        HStack(spacing: 10) {
            Label("Wi-Fi 快传（方案 B · 8081 反向高速通道）", systemImage: "wifi")
                .font(.headline)
                .foregroundStyle(teal)
            Spacer()

            HStack(spacing: 6) {
                Text("监听网卡")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("监听网卡", selection: $ble.selectedWiFiInterface) {
                    ForEach(ble.availableWiFiInterfaces, id: \.self) { iface in
                        Text(iface).tag(iface)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 78)
                .disabled(phase.isActive)
            }

            if phase.isActive {
                Button("改用蓝牙同步") {
                    ble.fallbackWiFiToBLE()
                }
                .controlSize(.small)

                Button("取消并关闭热点", role: .destructive) {
                    ble.cancelWiFiSyncAndCloseHotspot()
                }
                .controlSize(.small)
            } else {
                Button("关闭") {
                    ble.dismissWiFiBanner()
                }
                .controlSize(.small)
            }
        }
    }

    private func stepBar(activeStep: Int, isCompleted: Bool) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(Self.stepTitles.enumerated()), id: \.offset) { idx, title in
                let stepNum = idx + 1
                let done = isCompleted || stepNum < activeStep
                let current = !isCompleted && stepNum == activeStep
                HStack(spacing: 4) {
                    Image(systemName: done ? "checkmark.circle.fill" : (current ? "circle.inset.filled" : "circle"))
                        .font(.caption)
                    Text(title)
                        .font(.caption.weight(current ? .semibold : .regular))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    done ? Color.green.opacity(0.14) : (current ? teal.opacity(0.16) : Color.secondary.opacity(0.08))
                )
                .foregroundStyle(done ? .green : (current ? teal : .secondary))
                .clipShape(Capsule())
            }
            Spacer()
        }
    }

    private func hotspotGuideView(
        ssid: String,
        password: String,
        passwordSource: V20HotspotCredentials.PasswordSource?,
        interfaceName: String,
        localIP: String?,
        port: UInt16
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("临时热点名称（SSID）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: ssid)
                        .font(.title3.bold().monospaced())
                        .textSelection(.enabled)
                }
                Divider().frame(height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("热点密码\(passwordSource == .dynamicFromDevice ? "（设备动态下发）" : "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: password)
                        .font(.title3.bold().monospaced())
                        .textSelection(.enabled)
                }
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(password, forType: .string)
                    copiedPassword = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copiedPassword = false
                    }
                } label: {
                    Label(copiedPassword ? "已复制密码" : "一键复制密码", systemImage: copiedPassword ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .tint(teal)
                .controlSize(.regular)
            }
            .padding(10)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(teal.opacity(0.28)))

            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                if let ip = localIP {
                    Text("已在网卡 \(interfaceName) 绑定 \(ip):\(port) 监听，请在右上角菜单栏 Wi-Fi 切入「\(ssid)」后等待 NotePin S 自动连入（有线网络保持不断）。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text("请点击右上角菜单栏 Wi-Fi 图标切入「\(ssid)」并粘贴密码；切入后将自动在 \(interfaceName):\(port) 接收设备连入（有线网络保持不断）。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func syncingView(_ progress: V20WiFiSyncProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("正在高速拉取解密（第 \(progress.currentIndex) / \(progress.totalCount) 条，剩余 \(progress.remainingCount) 条）· \(V20RecordingNaming.displayTimestamp(for: progress.currentSessionId))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(progress.cipherAlgorithm)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(teal.opacity(0.14))
                    .foregroundStyle(teal)
                    .clipShape(Capsule())
            }
            ProgressView(value: progress.fractionCompleted)
                .tint(teal)
            HStack {
                Text("已传输 \(V20RecordingNaming.formatByteSize(UInt64(progress.totalReceivedBytes))) / \(V20RecordingNaming.formatByteSize(UInt64(progress.totalExpectedBytes)))")
                Spacer()
                Text("实时速率 \(progress.speedLabel) · 平均 \(progress.averageSpeedLabel) · 用时 \(V20WiFiSpeedFormatter.formatDuration(progress.elapsedSeconds))")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private func completedView(_ summary: V20WiFiSyncSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Wi-Fi 快传完成：本次同步 \(summary.syncedCount) 条 .ogg 录音（跳过已同步 \(summary.skippedAlreadySyncedCount) 条）")
                        .font(.subheadline.weight(.semibold))
                    Text("共 \(V20RecordingNaming.formatByteSize(UInt64(summary.totalBytesTransferred))) · 耗时 \(summary.durationLabel) · 平均速率 \(summary.averageSpeedLabel) · \(summary.cipherAlgorithm)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("在访达中打开") {
                    ble.openExportDirectoryInFinder()
                }
                .controlSize(.small)
                Button("完成") {
                    ble.dismissWiFiBanner()
                }
                .buttonStyle(.borderedProminent)
                .tint(teal)
                .controlSize(.small)
            }
            Text("已关闭设备热点，可切回日常 Wi-Fi，请核对保存的录音。")
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
            diagnosticsDisclosure()
        }
    }

    /// Sanitized per-run diagnostics (os_log mirror) so transfer failures are self-explainable.
    private func diagnosticsDisclosure() -> some View {
        let entries = ble.wifiDiagnostics
        guard !entries.isEmpty else { return AnyView(EmptyView()) }
        return AnyView(
            DisclosureGroup("诊断日志（\(entries.count) 条 · 已脱敏）") {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                            Text(entry.stampedLine)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxHeight: 150)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        )
    }

    private func cardBackground(_ phase: V20WiFiSyncPhase) -> Color {
        switch phase {
        case .completed: Color.green.opacity(0.08)
        case .failed: Color.red.opacity(0.07)
        case .fallingBackToBLE: Color.orange.opacity(0.08)
        default: teal.opacity(0.07)
        }
    }

    private func cardBorder(_ phase: V20WiFiSyncPhase) -> Color {
        switch phase {
        case .completed: Color.green.opacity(0.32)
        case .failed: Color.red.opacity(0.32)
        case .fallingBackToBLE: Color.orange.opacity(0.35)
        default: teal.opacity(0.32)
        }
    }
}
