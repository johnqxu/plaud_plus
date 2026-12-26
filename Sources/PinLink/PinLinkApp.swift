// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import CoreBluetooth
import LinkModel

@main
struct PinLinkApp: App {
    @StateObject private var bluetooth: Bluetooth
    @StateObject private var transcription: TranscriptionController

    init() {
        let ble = Bluetooth()
        let tr = TranscriptionController(exportDirectory: ble.exportDirectory, deferLocalAccess: !ble.canImportCredentials)
        ble.onRecordingSynced = { [weak tr] url in
            tr?.handleNewlySyncedRecording(url: url)
        }
        ble.onExportDirectoryChanged = { [weak tr] dir in
            tr?.updateExportDirectory(dir)
        }
        _bluetooth = StateObject(wrappedValue: ble)
        _transcription = StateObject(wrappedValue: tr)
    }

    var body: some Scene {
        Window("Plaud Plus", id: "main") {
            ContentView(ble: bluetooth, transcription: transcription)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    if bluetooth.mode != .localRecordings {
                        bluetooth.refreshPermission()
                        bluetooth.reconcileLocalSyncIndex()
                    }
                    if transcription.didCheckStorage { transcription.refreshStorageHealth() }
                    transcription.refreshLocalRecordings()
                }
                .onDisappear {
                    bluetooth.shutdown()
                    transcription.shutdown()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    bluetooth.shutdown()
                    transcription.shutdown()
                }
        }
        .defaultSize(width: 1080, height: 740)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
    }
}

struct ContentView: View {
    @ObservedObject var ble: Bluetooth
    @ObservedObject var transcription: TranscriptionController
    @State private var selection: UUID?
    @State private var confirmingConnect: Candidate?
    @State private var showImportSheet = false
    @State private var showClearCredentialsAlert = false
    @State private var pendingDeleteEntry: V20BleFileEntry?
    @State private var search = ""
    @State private var brandOnly = false
    @State private var showAdvanced = false

    private let teal = Color(red: 0, green: 0.44, blue: 0.45)

    private var visible: [Candidate] {
        ble.session.filtered(search: search, brandOnly: brandOnly)
    }
    private var phase: Phase { ble.session.phase }
    private var selected: Candidate? {
        ble.session.selected(selection, search: search, brandOnly: brandOnly)
    }
    private var searching: Bool { phase == .scanning || phase == .waiting }

    private var transcriptDetailBinding: Binding<IdentifiableTranscriptDetail?> {
        Binding(
            get: {
                guard let rec = transcription.activeDetailRecording,
                      let doc = rec.cachedTranscript ?? transcription.cachedTranscript(for: rec.url) else {
                    return nil
                }
                return IdentifiableTranscriptDetail(recording: rec, document: doc)
            },
            set: { if $0 == nil { transcription.activeDetailRecordingID = nil } }
        )
    }

    private var deleteEntryBinding: Binding<IdentifiableEntry?> {
        Binding(
            get: { pendingDeleteEntry.map { IdentifiableEntry(entry: $0) } },
            set: { if $0 == nil { pendingDeleteEntry = nil } }
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            VStack(alignment: .leading, spacing: 14) {
                Picker("工作区", selection: Binding(
                    get: { ble.mode == .localRecordings ? Bluetooth.Mode.localRecordings : .standard },
                    set: switchMode
                )) {
                    Text("扫描与同步").tag(Bluetooth.Mode.standard)
                    Text("本地录音与转写（\(transcription.localRecordings.count)）").tag(Bluetooth.Mode.localRecordings)
                }
                .pickerStyle(.segmented).labelsHidden().disabled(!ble.canSwitch)

                if ble.mode != .localRecordings && phase.peer == nil {
                    identificationOptions
                }

                switch ble.mode {
                case .localRecordings:
                    LocalRecordingsView(ble: ble, transcription: transcription)
                case .visibility:
                    VisibilityView(ble: ble)
                case .movement:
                    MotionView(ble: ble)
                case .standard:
                    standardWorkspace
                }
            }
            .padding(.horizontal, 24).padding(.top, 38).padding(.bottom, 22)
        }
        .frame(minWidth: 940, minHeight: 680)
        .ignoresSafeArea(.container, edges: .top)
        .sheet(isPresented: $showImportSheet) {
            CredentialImportSheet(ble: ble)
        }
        .sheet(item: transcriptDetailBinding) { detail in
            TranscriptionDetailView(
                recording: detail.recording,
                document: detail.document,
                transcription: transcription
            )
        }
        .sheet(item: deleteEntryBinding) { wrapper in
            DeleteDeviceRecordingSheet(
                entry: wrapper.entry,
                syncedFileName: ble.syncedFileURL(for: wrapper.entry.sessionId)?.lastPathComponent,
                onConfirm: { proof in
                    pendingDeleteEntry = nil
                    ble.deleteDeviceRecording(proof)
                },
                onCancel: {
                    pendingDeleteEntry = nil
                }
            )
        }
        .alert(
            "清除钥匙串凭据？",
            isPresented: $showClearCredentialsAlert
        ) {
            Button("取消", role: .cancel) {}
            Button("确认清除", role: .destructive) { ble.clearCredentials() }
        } message: {
            Text("将从本机 macOS 钥匙串删除已保存的设备签名、RSA 私钥与 bindToken，不会删除已导出的本地 .ogg 文件或机身录音。")
        }
        .alert(
            "确认连接蓝牙设备？",
            isPresented: Binding(get: { confirmingConnect != nil }, set: { if !$0 { confirmingConnect = nil } }),
            presenting: confirmingConnect
        ) { candidate in
            Button("取消", role: .cancel) {}
            Button("确认连接") { ble.connect(candidate, ownershipConfirmed: true, autoSync: false) }
        } message: { candidate in
            if let adv = candidate.plaudAdv {
                let matchNote: String = {
                    if let summary = ble.credentialSummary {
                        return summary.matches(serialNumber: adv.serialNumber)
                            ? "与钥匙串已存设备指纹匹配，连接后将自动执行 V20 鉴权与只读列表读取（默认保留机身录音）。"
                            : "与当前钥匙串设备指纹不匹配，将仅执行只读 GATT 与电量检查。"
                    }
                    return "尚未导入钥匙串凭据，将先建立只读 GATT 与电量连接。"
                }()
                Text("\(adv.model.displayName)（广播名：\(candidate.name)）\n脱敏标识：\(V20Redactor.redactSerial(adv.serialNumber))\n固件：\(adv.firmwareVersion ?? "未知") · \(adv.protocolLabel ?? "协议未知") · \(adv.bindState.label)\n\n\(matchNote)")
            } else {
                Text("\(candidate.name)\n\n\(candidate.systemNameOnly ? "仅有系统名称，可能是旧名称。" : "")请用名称和信号之外的独立信息核实设备归属。无法确认时请取消。")
            }
        }
    }

    private func switchMode(_ mode: Bluetooth.Mode) {
        guard ble.canSwitch, mode != ble.mode else { return }
        selection = nil
        confirmingConnect = nil
        search = ""
        brandOnly = false
        ble.switchMode(mode)
    }

    private var identificationOptions: some View {
        HStack(alignment: .firstTextBaseline) {
            DisclosureGroup("高级功能", isExpanded: $showAdvanced) {
                HStack {
                    Button("静止对照") { switchMode(.visibility) }
                        .disabled(ble.mode == .visibility)
                    Button("移动辅助识别") { switchMode(.movement) }
                        .disabled(ble.mode == .movement)
                }
                .disabled(!ble.canSwitch)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if ble.mode != .standard {
                Button("返回扫描与同步") { switchMode(.standard) }
                    .disabled(!ble.canSwitch)
            }
        }
    }

    // MARK: - Standard Mode Workspace

    @ViewBuilder private var standardWorkspace: some View {
        credentialAndDirectoryBar
        if ble.wifiPhase != .idle {
            WiFiFastTransferCard(ble: ble)
        }
        if case .connected = phase {
            connectedSyncPanel
        } else {
            scanListPanel
        }
    }

    // MARK: - Credential & Directory Bar

    private var credentialAndDirectoryBar: some View {
        HStack(spacing: 12) {
            // Keychain credential card
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if ble.credentialSummary != nil {
                        Label("钥匙串凭据已就绪", systemImage: "checkmark.seal.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(teal)
                    } else {
                        Label("尚未配置离线凭据", systemImage: "key.slash.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Button(ble.credentialSummary == nil ? "导入账号授权" : "重新导入") {
                        showImportSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(teal)
                    .controlSize(.small)
                    .disabled(!ble.canImportCredentials)
                    if ble.credentialSummary != nil {
                        Button("清除") {
                            showClearCredentialsAlert = true
                        }
                        .controlSize(.small)
                    }
                }
                if !ble.canImportCredentials {
                    Text(V20CredentialStoreError.transportUnavailable.description)
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let summary = ble.credentialSummary {
                    Text(verbatim: "\(summary.deviceModel.displayName) · \(summary.redactedSerialLabel) · \(summary.regionDisplayLabel)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: "指纹：sign:\(summary.snSignSHA256Prefix) · key:\(summary.privateKeyBits)b/\(summary.privateKeySHA256Prefix) · bind:\(summary.bindTokenSHA256Prefix)（不存 Cookie）")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if ble.canImportCredentials || ble.credentialErrorMessage != nil {
                    Text(ble.credentialErrorMessage ?? "导入个人账号授权，设备凭据将保存在本机钥匙串。")
                        .font(.caption)
                        .foregroundStyle(ble.credentialErrorMessage == nil ? Color.secondary : Color.red)
                        .lineLimit(2)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))

            // Export directory & auto-sync card
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Label("本地 .ogg 保存目录", systemImage: "folder.fill")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("选择文件夹") { ble.chooseExportDirectory() }
                        .controlSize(.small)
                    Button("在访达中打开") { ble.openExportDirectoryInFinder() }
                        .controlSize(.small)
                }
                Text(verbatim: ble.exportDirectory.path)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(ble.exportDirectory.path)
                Toggle("发现 NotePin S 自动增量同步（不删机身文件）", isOn: $ble.autoSyncEnabled)
                    .font(.caption.weight(.medium))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Toggle("自动同步优先走 Wi-Fi 快传（关闭则改用蓝牙慢速同步）", isOn: $ble.preferWiFiOnAutoSync)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Toggle("Wi-Fi 快传异常/被拒时自动无缝回退蓝牙", isOn: $ble.autoFallbackToBLE)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
        }
    }

    // MARK: - BLE Scan List Panel (Preserves All Devices + RSSI Descending)

    @ViewBuilder private var scanListPanel: some View {
        let items = visible
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("附近的蓝牙设备").font(.title2.bold())
                Label("显示全部设备 · 信号从强到弱 · 未知置底", systemImage: "arrow.down")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                if searching {
                    ble.stop()
                } else {
                    selection = nil
                    search = ""
                    brandOnly = false
                    ble.scan()
                }
            } label: {
                Label(
                    searching ? "停止扫描" : (ble.credentialSummary != nil && ble.autoSyncEnabled ? "扫描并自动同步" : "开始扫描"),
                    systemImage: searching ? "stop.fill" : "antenna.radiowaves.left.and.right"
                )
                .frame(minWidth: 112)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).tint(teal)
            .disabled(phase.peer != nil || ble.isWiFiBusy)
        }

        HStack(spacing: 10) {
            TextField("搜索本轮名称、型号或前缀（如 882）", text: $search)
                .textFieldStyle(.roundedBorder)
                .disableAutocorrection(true)
            Toggle("仅看 Plaud 线索", isOn: $brandOnly)
            if brandOnly || !search.isEmpty {
                Button("显示全部") { search = ""; brandOnly = false }
            }
        }
        .disabled(phase.peer != nil)
        .onChange(of: search) { selection = nil }
        .onChange(of: brandOnly) { selection = nil }

        HStack {
            Text("回调 \(ble.session.counts.callbacks) 次　去重 \(ble.session.devices.count) 项　u4 识别 \(ble.session.tlvCount) 项　品牌名 \(ble.session.brandCount) 项")
            Spacer()
            Text(brandOnly || !search.isEmpty ? "显示 \(items.count) 项" : "全部 \(items.count) 项")
                .fontWeight(.medium)
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)

        scanResultsList(items)
            .onChange(of: items.map(\.id)) { _, ids in
                if let id = selection, !ids.contains(id) { selection = nil }
            }

        HStack(spacing: 12) {
            if searching { ProgressView().controlSize(.small) }
            Text(ble.session.message)
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            connectionAction.controlSize(.large)
        }
        .frame(minHeight: 40)
    }

    private func scanResultsList(_ items: [Candidate]) -> some View {
        Group {
            if items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: searching ? "antenna.radiowaves.left.and.right" : "dot.radiowaves.left.and.right")
                        .font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
                    Text(emptyScanState.title).font(.title3.weight(.medium))
                    Text(emptyScanState.hint)
                        .multilineTextAlignment(.center).lineSpacing(3).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items, selection: $selection) { device in
                    let isCredentialMatch = device.plaudAdv.map { adv in
                        ble.credentialSummary?.matches(serialNumber: adv.serialNumber) == true
                    } ?? false
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(verbatim: device.name).font(.headline)
                                if let adv = device.plaudAdv {
                                    Text(adv.model.displayName)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(teal.opacity(0.16))
                                        .foregroundStyle(teal)
                                        .clipShape(Capsule())
                                }
                                if isCredentialMatch {
                                    Text("钥匙串匹配")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Color.green.opacity(0.16))
                                        .foregroundStyle(.green)
                                        .clipShape(Capsule())
                                }
                            }
                            if let adv = device.plaudAdv {
                                let meta = [
                                    adv.firmwareVersion,
                                    adv.protocolLabel,
                                    adv.bindState.label,
                                    adv.companyLabel
                                ].compactMap { $0 }.joined(separator: " · ")
                                Text(verbatim: meta).font(.caption).foregroundStyle(teal)
                                Text(verbatim: "标识 \(V20Redactor.redactSerial(adv.serialNumber))")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            } else if device.anonymous {
                                Text("仅供观察").font(.caption).foregroundStyle(.secondary)
                            } else if device.systemNameOnly {
                                Text("仅系统名称，可能已过期").font(.caption).foregroundStyle(.secondary)
                            } else if !device.systemName.isEmpty && device.systemName != device.name {
                                Text(verbatim: "系统名称 · " + device.systemName).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Text(device.signal.map { "\($0) dBm" } ?? "信号未知")
                            .monospacedDigit().fixedSize()
                        Text(device.availability).frame(width: 82, alignment: .trailing)
                    }
                    .padding(.vertical, 5)
                    .tag(device.id)
                }
                .listStyle(.inset)
                .transaction { $0.disablesAnimations = true }
                .disabled(phase.peer != nil)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
    }

    // MARK: - Connected V20 Sync & Recording List Panel

    @ViewBuilder private var connectedSyncPanel: some View {
        let peer = ble.session.connectedDevice
        let gatt = ble.inspection
        let st = ble.syncState

        // Device connection & V20 auth header card
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label(st.authPhase.label, systemImage: authStatusIcon(st.authPhase))
                    .font(.headline)
                    .foregroundStyle(authStatusColor(st.authPhase))
                Spacer()
                if let battery = gatt.batteryLevel {
                    Label("电量 \(battery)%", systemImage: batteryIcon(battery))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(teal)
                }
                if let wResp = gatt.mtuWriteWithResponse, let wNoResp = gatt.mtuWriteWithoutResponse {
                    Text("MTU \(wResp)/\(wNoResp)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button("断开连接") { ble.disconnect() }
                    .controlSize(.small)
            }

            if let adv = peer?.plaudAdv {
                Text(verbatim: "\(adv.model.displayName) · \(adv.firmwareVersion ?? "版本未知") · \(adv.protocolLabel ?? "协议未知") · \(adv.bindState.label) · \(V20Redactor.redactSerial(adv.serialNumber))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if st.authPhase == .recordingActive {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.circle.fill").foregroundStyle(.orange)
                    Text("设备正在录音，暂不打断同步。请先停止 NotePin S 录音，再重新连接同步。")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                }
            } else if case .blockedUnbound = st.authPhase {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised.fill").foregroundStyle(.red)
                    Text(st.statusMessage)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.red)
                }
            } else if ble.credentialSummary == nil {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill").foregroundStyle(.orange)
                    if ble.canImportCredentials {
                        Text("已建立只读 BLE 连接，请导入匹配的账号授权以尝试鉴权与增量同步。")
                            .font(.callout)
                        Spacer()
                        Button("导入账号授权") { showImportSheet = true }
                            .buttonStyle(.borderedProminent)
                            .tint(teal)
                            .controlSize(.small)
                    } else {
                        Text(V20CredentialStoreError.transportUnavailable.description).font(.callout)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(teal.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(teal.opacity(0.28)))

        // Live sync progress card
        if let progress = st.batchProgress {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("正在增量同步（第 \(progress.currentIndex) / \(progress.totalCount) 条）· \(V20RecordingNaming.displayTimestamp(for: progress.currentSessionId))")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(V20RecordingNaming.formatByteSize(UInt64(progress.receivedBytes))) / \(V20RecordingNaming.formatByteSize(UInt64(progress.totalBytes))) · \(progress.speedLabel)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("取消同步") { ble.cancelOngoingSync(userInitiated: true) }
                        .controlSize(.small)
                }
                ProgressView(value: progress.fractionCompleted)
                    .tint(teal)
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(teal.opacity(0.35)))
        }

        // Subtle recommendation banner when unsynced recordings >= 5 MB
        if st.shouldRecommendWiFi && !st.isSyncing && ble.wifiPhase == .idle {
            HStack(spacing: 10) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .foregroundStyle(teal)
                    .font(.title3)
                Text("检测到 \(st.unsyncedCount) 条未同步录音（共 \(V20RecordingNaming.formatByteSize(st.unsyncedTotalBytes))），推荐使用 Wi-Fi 快传大幅提速（机身只读，失败可无缝回退蓝牙）。")
                    .font(.callout)
                Spacer()
                Button {
                    ble.startWiFiSyncAllNew()
                } label: {
                    Label("使用 Wi-Fi 快传", systemImage: "wifi")
                }
                .buttonStyle(.borderedProminent)
                .tint(teal)
                .controlSize(.small)
            }
            .padding(10)
            .background(teal.opacity(0.09))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(teal.opacity(0.3)))
        }

        // Toolbar above recording list
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("机身录音清单（\(st.deviceFiles.count) 条）")
                    .font(.headline)
                Text("已同步 \(st.syncedCount) 条 · 未同步 \(st.unsyncedCount) 条 · 默认保留机身原文件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if st.isRefreshingList {
                ProgressView().controlSize(.small)
            }
            Button {
                ble.refreshFileList()
            } label: {
                Label("刷新列表", systemImage: "arrow.clockwise")
            }
            .disabled(!st.authPhase.isAuthenticated || st.isBusy || ble.isWiFiBusy)

            if st.isSyncing {
                Button("取消同步") { ble.cancelOngoingSync(userInitiated: true) }
            } else {
                Button {
                    ble.syncAllNewRecordings()
                } label: {
                    Label("蓝牙同步（\(st.unsyncedCount)）", systemImage: "arrow.down.circle")
                }
                .disabled(!st.authPhase.isAuthenticated || st.isBusy || ble.isWiFiBusy || st.unsyncedCount == 0)

                Button {
                    ble.startWiFiSyncAllNew()
                } label: {
                    Label("Wi-Fi 快传同步新录音（\(st.unsyncedCount)）", systemImage: "wifi")
                }
                .buttonStyle(.borderedProminent)
                .tint(teal)
                .disabled(!st.authPhase.isAuthenticated || st.isBusy || ble.isWiFiBusy || st.unsyncedCount == 0)
            }
        }

        // Recording list
        recordingListView(st)

        // Bottom status bar
        HStack {
            Text(st.statusMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
        }
        .frame(minHeight: 24)
    }

    private func recordingListView(_ st: V20SyncStateMachine) -> some View {
        Group {
            if st.deviceFiles.isEmpty {
                VStack(spacing: 10) {
                    if st.isRefreshingList || st.authPhase == .preHandshake || st.authPhase == .handshaking {
                        ProgressView()
                        Text(st.statusMessage).foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "waveform")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(.secondary)
                        Text(st.authPhase.isAuthenticated ? "机身暂无录音文件" : "等待 V20 鉴权完成")
                            .font(.title3.weight(.medium))
                        Text(st.statusMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(st.deviceFiles, id: \.sessionId) { entry in
                    let status = st.rowStatuses[entry.sessionId] ?? .notSynced
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(verbatim: V20RecordingNaming.displayTimestamp(for: entry.sessionId))
                                    .font(.headline.monospacedDigit())
                                Text(verbatim: V20RecordingNaming.sceneLabel(entry.scene))
                                    .font(.caption)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.14))
                                    .clipShape(Capsule())
                                statusPill(status)
                                if case .synced = status, let syncedURL = ble.syncedFileURL(for: entry.sessionId) {
                                    transcriptionStatusPill(transcription.status(for: syncedURL))
                                }
                            }
                            HStack(spacing: 10) {
                                Text(verbatim: "sessionId \(entry.sessionId)")
                                Text("·")
                                Text(verbatim: V20RecordingNaming.formatByteSize(UInt64(entry.size)))
                                if case .synced(let fileName) = status {
                                    Text("·")
                                    Text(verbatim: fileName)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 6) {
                            if case .synced = status, let syncedURL = ble.syncedFileURL(for: entry.sessionId) {
                                let tStatus = transcription.status(for: syncedURL)
                                if tStatus.isRunning {
                                    if transcription.cachedTranscript(for: syncedURL) != nil {
                                        Button("查看转写") { transcription.openDetail(for: syncedURL) }.controlSize(.small)
                                    }
                                    if case .running = tStatus { ProgressView().controlSize(.small) }
                                    Button("取消转写") {
                                        transcription.cancelTranscription(for: syncedURL)
                                    }
                                    .controlSize(.small)
                                } else if transcription.cachedTranscript(for: syncedURL) != nil {
                                    Button("查看转写") {
                                        transcription.openDetail(for: syncedURL)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(teal)
                                    .controlSize(.small)
                                } else {
                                    Button("转写") {
                                        transcription.startTranscription(for: syncedURL)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(teal)
                                    .controlSize(.small)
                                    .disabled(!transcription.storageHealth.isReady)
                                }

                                Button("在访达中显示") {
                                    ble.revealSyncedFileInFinder(sessionId: entry.sessionId)
                                }
                                .controlSize(.small)
                            } else if case .synced = status {
                                Button("在访达中显示") {
                                    ble.revealSyncedFileInFinder(sessionId: entry.sessionId)
                                }
                                .controlSize(.small)
                            } else {
                                Button("Wi-Fi 快传") {
                                    ble.startWiFiSyncSingle(sessionId: entry.sessionId)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(teal)
                                .controlSize(.small)
                                .disabled(!st.authPhase.isAuthenticated || st.isBusy || ble.isWiFiBusy)

                                Button("蓝牙同步") {
                                    ble.syncSingleRecording(sessionId: entry.sessionId)
                                }
                                .controlSize(.small)
                                .disabled(!st.authPhase.isAuthenticated || st.isBusy || ble.isWiFiBusy)
                            }

                            Button(role: .destructive) {
                                pendingDeleteEntry = entry
                            } label: {
                                Label("删除机身文件", systemImage: "trash")
                            }
                            .controlSize(.small)
                            .disabled(!st.authPhase.isAuthenticated || st.isBusy || ble.isWiFiBusy)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
    }

    private func statusPill(_ status: V20RecordingRowStatus) -> some View {
        let color: Color = switch status {
        case .synced: .green
        case .syncing: teal
        case .queued: .blue
        case .deleting: .orange
        case .failed: .red
        case .notSynced: .secondary
        }
        return Text(status.label)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    private func transcriptionStatusPill(_ status: TranscriptionTaskStatus) -> some View {
        let color: Color = switch status {
        case .notTranscribed: .secondary
        case .queued: .blue
        case .running: teal
        case .completed: .purple
        case .failed: .red
        }
        return Text(status.badgeText)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Plaud Plus").font(.system(size: 18, weight: .semibold, design: .rounded))
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.8.0")
                    .font(.callout).foregroundStyle(.white.opacity(0.75))
            }
            Spacer(minLength: 10)
            PinIllustration().frame(maxWidth: .infinity)
            Text("NotePin S").font(.system(size: 28, weight: .bold, design: .rounded))
            Text("Wi-Fi 快传 · BLE 同步 · 本地转写").foregroundStyle(.white.opacity(0.72)).padding(.top, 4)
            Spacer(minLength: 20)
            VStack(spacing: 12) {
                if ble.mode == .localRecordings {
                    statusRow("录音目录", transcription.hasOpenFolder ? "已选择" : "待选择")
                    statusRow("本地录音", String(transcription.localRecordings.count))
                } else {
                    statusRow("蓝牙权限", ble.permission)
                    statusRow("Mac 蓝牙", ble.radioLabel)
                    statusRow("钥匙串凭据", ble.credentialSummary != nil ? "已就绪" : "未配置", highlight: ble.credentialSummary != nil)
                    statusRow("自动同步", ble.autoSyncEnabled ? "开启" : "关闭")
                    statusRow("Wi-Fi 网卡", ble.selectedWiFiInterface)
                }
                Rectangle().fill(.white.opacity(0.18)).frame(height: 1)
                statusRow("语音外置盘", transcription.storageHealth.isReady ? "已就绪" : (transcription.didCheckStorage ? "未就绪" : "待检查"), highlight: transcription.storageHealth.isReady)
                statusRow("默认引擎", transcription.config.selectedEngine.shortLabel, highlight: transcription.config.selectedEngine == .g2Diarizen)
                if ble.mode != .localRecordings { statusRow("BLE 连接", phase.label, highlight: phase.label == "已连接") }
                if ble.wifiPhase != .idle {
                    statusRow("Wi-Fi 快传", ble.wifiPhase.shortLabel, highlight: ble.wifiPhase.isActive)
                }
                if case .connected = phase {
                    statusRow("V20 鉴权", ble.syncState.authPhase.isAuthenticated ? "已鉴权" : (ble.syncState.authPhase == .recordingActive ? "录音中" : "处理中"), highlight: ble.syncState.authPhase.isAuthenticated)
                    statusRow("设备电量", ble.inspection.batteryLabel)
                }
            }
        }
        .padding(.top, 42).padding(.horizontal, 22).padding(.bottom, 26)
        .frame(width: 240).frame(maxHeight: .infinity)
        .foregroundStyle(.white)
        .background(Color(red: 0.075, green: 0.176, blue: 0.235))
    }

    private func statusRow(_ title: String, _ value: String, highlight: Bool = false) -> some View {
        HStack {
            Text(title).foregroundStyle(.white.opacity(0.75))
            Spacer()
            Text(value).fontWeight(.medium)
                .foregroundStyle(highlight ? Color.mint : Color.white)
        }
        .font(.callout)
    }

    @ViewBuilder private var connectionAction: some View {
        switch phase {
        case .connecting:
            Button("取消连接") { ble.disconnect() }
        case .connected:
            Button("断开连接") { ble.disconnect() }
        case .closing:
            ProgressView().controlSize(.small)
        default:
            Button("连接所选设备") {
                guard let previous = selected else { return }
                if searching { ble.stop() }
                guard let current = selected, current.id == previous.id,
                      current.canRequestConnection else { return }
                confirmingConnect = current
            }.disabled(selected?.canRequestConnection != true)
        }
    }

    private var emptyScanState: (title: String, hint: String) {
        if !ble.session.devices.isEmpty {
            return ("筛选后没有结果", "点「显示全部」查看本轮所有外设，无需重新扫描。")
        }
        if ble.authorization == .denied || ble.authorization == .restricted {
            return ("蓝牙访问受限", "请检查「系统设置 → 隐私与安全性 → 蓝牙」中的权限。")
        }
        switch ble.session.status {
        case .waiting, .unavailable:
            return ("蓝牙未就绪", "请查看左侧的蓝牙权限与 Mac 蓝牙状态。")
        case .initial:
            return ("准备查找附近的 BLE 外设", "扫描 15 秒，显示全部设备并按信号强度从强到弱排序；开启自动同步后命中 NotePin S 将自动增量导出 .ogg。")
        case .scanning:
            return ("扫描中，等待发现", "扫描持续 15 秒，如手机 Plaud App 正在连接 NotePin S 请先断开。")
        case .partial:
            return ("扫描未完成", "停止前尚未收到发现回调。")
        case .empty:
            return ("本轮没有发现外设", "仅说明 Mac 未收到发现回调，请确认设备电量与蓝牙状态。")
        case .matched, .unrecognized:
            return ("本轮没有可显示的结果", "")
        }
    }

    private func authStatusIcon(_ phase: V20AuthPhase) -> String {
        switch phase {
        case .authenticated: return "checkmark.shield.fill"
        case .recordingActive: return "waveform.circle.fill"
        case .blockedUnbound, .failed: return "exclamationmark.triangle.fill"
        default: return "dot.radiowaves.left.and.right"
        }
    }

    private func authStatusColor(_ phase: V20AuthPhase) -> Color {
        switch phase {
        case .authenticated: return teal
        case .recordingActive: return .orange
        case .blockedUnbound, .failed: return .red
        default: return .secondary
        }
    }

    private func batteryIcon(_ level: Int) -> String {
        switch level {
        case 76...100: return "battery.100"
        case 51...75: return "battery.75"
        case 26...50: return "battery.50"
        case 11...25: return "battery.25"
        default: return "battery.0"
        }
    }
}

private struct IdentifiableEntry: Identifiable {
    let entry: V20BleFileEntry
    var id: UInt32 { entry.sessionId }
}

private struct IdentifiableTranscriptDetail: Identifiable {
    let recording: LocalAudioRecording
    let document: TranscriptDocument
    var id: String { recording.id }
}

private struct PinIllustration: View {
    var body: some View {
        ZStack {
            ForEach(1...3, id: \.self) { i in
                Circle().stroke(.mint.opacity(0.30 - Double(i) * 0.065), lineWidth: 1)
                    .frame(width: CGFloat(70 + 40 * i))
            }
            ZStack {
                Capsule()
                    .fill(LinearGradient(colors: [.gray, .white, .gray, .white.opacity(0.9), .gray],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: 49, height: 146)
                Capsule()
                    .fill(LinearGradient(colors: [.white, Color(white: 0.69)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 44, height: 141)
                Circle().fill(Color(white: 0.25)).frame(width: 4).offset(y: -48)
                Capsule().stroke(.black.opacity(0.28), lineWidth: 1).frame(width: 18, height: 44)
                    .overlay(Circle().fill(.black.opacity(0.5)).frame(width: 3))
            }
            .rotationEffect(.degrees(22)).shadow(color: .black.opacity(0.35), radius: 9, y: 8)
        }
        .accessibilityHidden(true)
    }
}
