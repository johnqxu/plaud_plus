// SPDX-License-Identifier: MPL-2.0
import Foundation
import OSLog

// MARK: - Sanitized Wi-Fi Fast Transfer Diagnostics (os_log + In-Memory Ring Buffer)

/// A single sanitized diagnostic event. Never carries keys, tokens, passwords, or full serial numbers.
public struct V20WiFiDiagnosticEntry: Equatable, Sendable {
    public let timestamp: Date
    public let message: String

    public init(timestamp: Date, message: String) {
        self.timestamp = timestamp
        self.message = message
    }

    public var stampedLine: String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return "\(f.string(from: timestamp))  \(message)"
    }
}

/// Thread-safe ring buffer mirrored to the unified log. Only pass event labels,
/// numeric protocol fields, batch positions and counters, never error text.
public final class V20WiFiSyncDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [V20WiFiDiagnosticEntry] = []
    private let logger = Logger(subsystem: "local.plaudplus.PinLink", category: "WiFiSync")
    public let maxEntries: Int

    public init(maxEntries: Int = 240) {
        self.maxEntries = max(1, maxEntries)
    }

    /// Device descriptions and filesystem errors can contain names, paths or
    /// network identifiers. Use a closed set of labels for public diagnostics.
    static func failureLabel(_ error: Error) -> String {
        if error is CancellationError { return "已取消" }
        guard let failure = error as? V20WiFiSafetyError else { return "其他错误" }
        switch failure {
        case .destructiveBleCommandForbidden, .destructiveWiFiCommandForbidden, .wifiCommandNotAllowedInStage:
            return "指令被拦截"
        case .invalidHotspotPassword: return "热点参数错误"
        case .malformedFrame: return "协议帧格式错误"
        case .openWiFiRefused(let status, _): return "热点开启被拒（status=\(status)）"
        case .cryptoFailure: return "加解密失败"
        case .replayOrAuthFailed: return "鉴权或序号校验失败"
        case .handshakeRefused, .fileSyncRefused, .incompleteTransfer, .portInUse:
            return failure.description // Only numeric associated values.
        case .interfaceUnavailable: return "网络接口不可用"
        case .socketFailure: return failure.isRetryableTransferError ? "套接字超时" : "套接字错误"
        case .webSocketProtocolError(let detail):
            if detail.contains("EOF") { return "对端断开（EOF）" }
            if detail.contains("对端主动关闭") { return "对端关闭 WebSocket" }
            return "WebSocket 协议错误"
        case .ioFailure: return "文件读写错误"
        }
    }

    public func log(_ message: String) {
        let entry = V20WiFiDiagnosticEntry(timestamp: Date(), message: message)
        lock.withLock {
            entries.append(entry)
            if entries.count > maxEntries {
                entries.removeFirst(entries.count - maxEntries)
            }
        }
        logger.log("[WiFiSync] \(message, privacy: .public)")
    }

    public func snapshot() -> [V20WiFiDiagnosticEntry] {
        lock.withLock { entries }
    }

    public func reset() {
        lock.withLock { entries.removeAll() }
    }
}
