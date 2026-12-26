// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import LinkModel

struct MotionView: View {
    @ObservedObject var ble: Bluetooth
    private let teal = Color(red: 0, green: 0.44, blue: 0.45)
    private var state: MotionSession.State { ble.movement }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("移动 NotePin S").font(.title.bold())
                Spacer()
                if state.busy {
                    Button("取消测试") { ble.stop() }.controlSize(.large)
                } else {
                    Button(state == .ready ? "开始测试" : "重新测试") { ble.scan() }
                        .buttonStyle(.borderedProminent).controlSize(.large).tint(teal)
                }
            }
            VStack(spacing: 14) {
                switch state {
                case .ready:
                    steps(current: nil)
                    Text("全程 \(MotionTrial.duration) 秒，只移动 NotePin S")
                        .font(.title3.weight(.semibold))
                    Text("手机和其他蓝牙设备留在原处。\n每段用 5 秒移动，再保持不动 8 秒，无需按键。")
                        .foregroundStyle(.secondary)
                case .waiting:
                    ProgressView()
                    Text("等待 Mac 蓝牙就绪").font(.title3.weight(.semibold))
                    Text("如有系统提示，请决定是否允许。就绪后自动开始倒计时。")
                        .foregroundStyle(.secondary)
                case .running(let step):
                    activeStep(step)
                case .finished(let result):
                    resultView(result)
                    if let summary = ble.movementSummary {
                        coverage(summary)
                    }
                case .stopped(let reason):
                    notice("测试已停止", reason, icon: "pause.circle")
                }
            }
            .multilineTextAlignment(.center).lineSpacing(4)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
            Label("包含无名信号，只在本轮临时比较。信号变化不能证明归属，\n辅助模式不会连接设备。", systemImage: "hand.raised")
                .font(.callout).foregroundStyle(.secondary).lineSpacing(3)
        }
    }

    private func steps(current: Int?) -> some View {
        HStack(spacing: 8) {
            ForEach(0..<3) { leg in
                let selected = current == leg
                let far = leg == 1
                VStack(spacing: 7) {
                    HStack(spacing: 5) {
                        Image(systemName: "laptopcomputer").font(.title2)
                        Capsule().frame(width: far ? 36 : 6, height: 1).opacity(0.55)
                        Capsule().frame(width: 5, height: 15)
                    }
                    Text(["1  移近", "2  移远", "3  移回"][leg]).font(.headline)
                    Text(far ? "2–3 米" : "约 10 厘米").font(.callout)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .foregroundStyle(selected ? Color.white : .primary)
                .background(selected ? teal : Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
            }
        }
    }

    private func activeStep(_ step: MotionTrial.Step) -> some View {
        let action = ["移到 Mac 旁", "移到 2–3 米外", "移回原来的位置"][step.leg]
        let location = step.leg == 1 ? "距离 Mac 2–3 米" : "距离 Mac 约 10 厘米"
        return VStack(spacing: 12) {
            steps(current: step.leg)
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(step.moving ? action : "保持不动")
                        .font(.system(size: 29, weight: .bold))
                    Text(step.moving ? "移动中，暂不采样" : "正在采样 · " + location)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(step.remaining) 秒").monospacedDigit()
                    .font(.system(size: 38, weight: .semibold, design: .rounded))
            }
            let total = step.moving ? MotionTrial.moveSeconds : MotionTrial.sampleSeconds
            ProgressView(value: Double(step.remaining), total: Double(total)).tint(teal)
        }
    }

    @ViewBuilder private func resultView(_ result: MotionTrial.Result) -> some View {
        switch result {
        case .noEvents:
            notice("静止采样期间没有发现回调", "移动阶段未计入。无法判断 NotePin S 是否在广播。", icon: "antenna.radiowaves.left.and.right.slash")
        case .insufficient:
            notice("三段有效样本不足", "收到发现回调，但没有同一组信号在三段都达到采样要求。", icon: "chart.bar")
        case .noPattern:
            notice("没有信号通过全部条件", "部分信号覆盖了三段，无法确定其中是否有 NotePin S。", icon: "waveform")
        case .single(let drop, let rebound):
            notice("1 组信号符合移动规律", "移远时减弱 \(drop) dB，移回时增强 \(rebound) dB。\n这条线索无法确认设备型号或归属。", icon: "waveform.path")
        case .ambiguous(let count):
            notice("\(count) 组信号符合移动规律", "无法区分哪组来自你的设备。\n如需重试，确保其他蓝牙设备保持静止。", icon: "questionmark.circle")
        }
    }

    private func coverage(_ summary: MotionTrial.Summary) -> some View {
        let legs = summary.legCoverage
        return VStack(spacing: 5) {
            Text("各段达到 4 个有效采样秒的信号组数").font(.callout)
            Text("近 \(legs[0])　远 \(legs[1])　回 \(legs[2])　同时达标 \(summary.complete)")
                .font(.headline)
            Text("覆盖不足 \(summary.incomplete)　波动过大 \(summary.unstable)　方向或回位不符 \(summary.inconsistent)　变化偏小 \(summary.weakChange)")
                .font(.callout)
            Text("仅统计有有效读数的信号，每组只计首个未通过条件。").font(.caption)
        }
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    private func notice(_ title: String, _ detail: String, icon: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 34)).foregroundStyle(.secondary)
            Text(title).font(.title2.bold())
            Text(detail).foregroundStyle(.secondary)
        }
    }
}
