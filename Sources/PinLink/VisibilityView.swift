// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import LinkModel

struct VisibilityView: View {
    @ObservedObject var ble: Bluetooth
    @State private var prepared = false
    private let teal = Color(red: 0, green: 0.44, blue: 0.45)
    private var state: VisibilityTrial.State { ble.visibility }
    private var current: VisibilityTrial.Leg? {
        switch state {
        case .settle(let leg, _), .sample(let leg, _), .confirm(let leg, _): leg
        default: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("静止对照").font(.title.bold())
                Spacer()
                if state.busy {
                    Button("取消对照") { ble.stop() }.controlSize(.large)
                } else {
                    Button("跳过对照") { ble.switchMode(.movement) }.buttonStyle(.link)
                }
            }
            VStack(spacing: 16) {
                HStack(spacing: 8) {
                    ForEach(VisibilityTrial.Leg.allCases, id: \.rawValue) { leg in
                        let active = leg == current
                        Text(["1  遮挡前", "2  遮挡时", "3  解除后"][leg.rawValue])
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .foregroundStyle(active ? Color.white : .primary)
                            .background(active ? teal : Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                Spacer(minLength: 0)
                switch state {
                case .ready:
                    Text("将 NotePin S 放在 Mac 旁，先不要遮挡。")
                        .font(.title3.weight(.medium))
                    Text("只用已有的合适被动屏蔽袋，不用干扰器。\n没有屏蔽袋可直接跳过，无需购买。\n按提示遮挡、再解除。每段采样 10 秒，全程最多 80 秒。")
                        .foregroundStyle(.secondary)
                case .waiting:
                    ProgressView().controlSize(.small)
                    Text("等待蓝牙就绪").font(.title3.bold())
                    Text("如有权限提示，请自行决定是否允许。就绪后开始第一段。")
                case .settle(_, let remaining):
                    countdown("保持原位，准备采样", remaining)
                    Text("正在等待放置动作结束，暂不计入样本。").foregroundStyle(.secondary)
                case .sample(let leg, let remaining):
                    countdown(leg == .covered ? "保持遮挡" : "保持无遮挡", remaining)
                    ProgressView(value: Double(remaining), total: Double(VisibilityTrial.sampling)).tint(teal)
                    Text("正在采样，请保持静止，等下一步提示。").foregroundStyle(.secondary)
                case .confirm(let leg, let remaining):
                    let cover = leg == .covered
                    Text(cover ? "请用被动屏蔽袋遮挡 NotePin S" : "请解除遮挡，将 NotePin S 放回原位")
                        .font(.title3.bold())
                    Text("只操作自己的设备，尽量保持位置不变。\n暂不采样，请在 \(remaining) 秒内确认。").foregroundStyle(.secondary)
                    Button(cover ? "已遮挡，继续" : "已解除，继续") { ble.confirmVisibility(leg) }
                        .buttonStyle(.borderedProminent).controlSize(.large).tint(teal)
                case .finished(let report):
                    result(report)
                case .stopped(let message):
                    Text("对照已停止").font(.title3.bold())
                    Text(message + "\n若仍有遮挡，请取出设备。").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if !state.busy {
                    HStack {
                        Toggle("已放好，未遮挡、未录音且未充电", isOn: $prepared)
                            .toggleStyle(.checkbox)
                        Spacer()
                        Button(state == .ready ? "开始对照" : "重新对照") {
                            prepared = false
                            ble.scan()
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large).tint(teal)
                        .disabled(!prepared)
                    }
                }
            }
            .multilineTextAlignment(.center).lineSpacing(4)
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
            Label("只比较本轮信号是否消失后重现，结束即清除临时关联。\n结果不能确认身份或归属，不会连接设备。", systemImage: "hand.raised")
                .font(.callout).foregroundStyle(.secondary).lineSpacing(3)
        }
    }

    private func countdown(_ instruction: String, _ remaining: Int) -> some View {
        HStack {
            Text(instruction).font(.title2.bold())
            Spacer()
            Text("\(remaining) 秒").monospacedDigit()
                .font(.system(size: 38, weight: .semibold, design: .rounded))
        }
    }

    private func result(_ report: VisibilityTrial.Report) -> some View {
        let counts = report.secondsWithEvents
        return VStack(spacing: 12) {
            switch report.outcome {
            case .possible(let count):
                Text("\(count) 组信号在遮挡期间消失，解除后重现").font(.title3.bold())
                Text("这与操作时间一致，也可能是偶发漏收。\n无法确定是否来自 NotePin S。")
            case .noEvents:
                Text("三段均无发现回调").font(.title3.bold())
                Text("无法确认 NotePin S 是否可见。")
            case .controlGap:
                Text("遮挡期间缺少对照信号").font(.title3.bold())
                Text("无法排除整体漏收，无法确认 NotePin S 是否可见。")
            case .insufficient:
                Text("前后两段缺少稳定样本").font(.title3.bold())
                Text("没有同一组信号在前后两段都稳定出现，无法确认。")
            case .noPattern:
                Text("未观察到完整的消失与重现").font(.title3.bold())
                Text("这无法确认 NotePin S 是否可见，也可能是遮挡不充分。")
            }
            Text("各段有任意回调的秒数   \(counts[0])/10   ·   \(counts[1])/10   ·   \(counts[2])/10")
                .monospacedDigit().font(.callout).foregroundStyle(.secondary)
        }
    }
}
