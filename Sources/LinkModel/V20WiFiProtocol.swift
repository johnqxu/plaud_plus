// SPDX-License-Identifier: MPL-2.0
import CoreWLAN
import CryptoKit
import Darwin
import Foundation
import Security

// MARK: - Wi-Fi Fast Transfer Stage & Errors

public enum V20WiFiProbeStage: String, Equatable, Sendable {
    case openAndList = "open-and-list"
    case pullOne = "pull-one"
}

public enum V20WiFiSafetyError: Error, Equatable, CustomStringConvertible, Sendable {
    case destructiveBleCommandForbidden(UInt16)
    case destructiveWiFiCommandForbidden(UInt16)
    case wifiCommandNotAllowedInStage(UInt16, V20WiFiProbeStage)
    case invalidHotspotPassword(String)
    case malformedFrame(String)
    case openWiFiRefused(status: UInt8, detail: String)
    case cryptoFailure(String)
    case replayOrAuthFailed
    case handshakeRefused(status: Int)
    case fileSyncRefused(status: Int)
    case incompleteTransfer(received: Int, expected: Int)
    case interfaceUnavailable(String)
    case socketFailure(String)
    case portInUse(UInt16)
    case webSocketProtocolError(String)
    case ioFailure(String)

    public var description: String {
        switch self {
        case .destructiveBleCommandForbidden(let cmd):
            return String(format: "安全拦截：硬禁止发送破坏性 BLE 指令 cmd=0x%04X (%u)。", cmd, cmd)
        case .destructiveWiFiCommandForbidden(let cmd):
            return String(format: "安全拦截：硬禁止发送破坏性 Wi-Fi 指令 type=%u（含删文件 type=14）。", cmd)
        case .wifiCommandNotAllowedInStage(let cmd, let stage):
            return "安全拦截：当前阶段 --stage \(stage.rawValue) 不允许发送 Wi-Fi 指令 type=\(cmd)。"
        case .invalidHotspotPassword(let detail):
            return "热点密码参数非法：\(detail)"
        case .malformedFrame(let detail):
            return "Wi-Fi 协议帧格式异常：\(detail)"
        case .openWiFiRefused(let status, let detail):
            return "设备拒绝开启 Wi-Fi 热点（status=\(status)：\(detail)）。"
        case .cryptoFailure(let detail):
            return "Wi-Fi 通道加密/解密失败：\(detail)"
        case .replayOrAuthFailed:
            return "Wi-Fi AEAD 鉴权失败或收到重放序号帧。"
        case .handshakeRefused(let status):
            return "Wi-Fi 应用层握手被设备拒绝（HandshakeResponse status=\(status)）。"
        case .fileSyncRefused(let status):
            return "Wi-Fi 文件同步请求被设备拒绝（FileSyncStatus status=\(status)）。"
        case .incompleteTransfer(let received, let expected):
            return "Wi-Fi 文件分片不完整（已收 \(received) B，预期 \(expected) B）。"
        case .interfaceUnavailable(let detail):
            return "Wi-Fi 网卡不可用：\(detail)"
        case .socketFailure(let detail):
            return "本地 8081 Socket 失败：\(detail)"
        case .portInUse(let port):
            return "本地端口 \(port) 已被占用，请先排查占用进程（例如运行 lsof -iTCP:\(port) -sTCP:LISTEN）后重试。"
        case .webSocketProtocolError(let detail):
            return "WebSocket 协议错误：\(detail)"
        case .ioFailure(let detail):
            return "文件写入失败：\(detail)"
        }
    }

    /// Whether a failed single-file pull may be safely retried on the SAME live connection
    /// by re-sending `FileSyncRequest` from the contiguous received offset.
    /// Connection-level death (EOF, device WifiClose, crypto/auth failures) is never retryable.
    public var isRetryableTransferError: Bool {
        switch self {
        case .fileSyncRefused:
            // Device busy / transient refusal: a fresh FileSyncRequest usually succeeds.
            return true
        case .incompleteTransfer:
            // Final reassembly found gaps: resuming from the contiguous offset recovers it.
            return true
        case .socketFailure(let detail):
            // Idle / IO timeouts while the socket is still alive (contains "超时").
            return detail.contains("超时")
        case .webSocketProtocolError(let detail):
            return detail.contains("超时")
        default:
            return false
        }
    }
}


public enum V20WiFiBleCommand {
    public static let openWiFi: UInt16 = 10
    public static let closeWiFi: UInt16 = 13
    public static let devNewFeature: UInt16 = 138
}

public enum V20WiFiCommand {
    public static let universalErr: UInt16 = 0
    public static let handshake: UInt16 = 1
    public static let sayHello: UInt16 = 2
    public static let heartbeat: UInt16 = 3
    public static let wifiClose: UInt16 = 4
    public static let tips: UInt16 = 5
    public static let getFileList: UInt16 = 11
    public static let fileSync: UInt16 = 12
    public static let fileSyncContent: UInt16 = 13
    /// DESTRUCTIVE: `FileDeleteRequest` — permanently hard-blocked in read-only probe and auto-sync paths.
    public static let fileDelete: UInt16 = 14
    public static let fileSyncStop: UInt16 = 15
    public static let extendExitTime: UInt16 = 16
    public static let wifiRateTest: UInt16 = 100
}

// MARK: - Hard Safety Command Guard (BLE + Wi-Fi)

public enum V20WiFiCommandGuard {
    /// BLE commands allowed during read-only Wi-Fi fast transfer setup/teardown.
    public static let allowedBleCommands: Set<UInt16> = [
        V20BleCommand.handshake,
        V20BleCommand.getState,
        V20BleCommand.getStorage,
        V20BleCommand.getBattery,
        V20BleCommand.event,
        V20BleCommand.getFileList,
        V20BleCommand.syncFileStop,
        V20WiFiBleCommand.openWiFi,
        V20WiFiBleCommand.closeWiFi,
        V20WiFiBleCommand.devNewFeature
    ]

    /// Permanently forbidden Wi-Fi commands (destructive deletion / reset / clear).
    public static let forbiddenDestructiveWiFiCommands: Set<UInt16> = [
        V20WiFiCommand.fileDelete
    ]

    public static let openAndListAllowedWiFiCommands: Set<UInt16> = [
        V20WiFiCommand.handshake,
        V20WiFiCommand.heartbeat,
        V20WiFiCommand.wifiClose,
        V20WiFiCommand.getFileList,
        V20WiFiCommand.extendExitTime
    ]

    public static let pullOneAllowedWiFiCommands: Set<UInt16> = openAndListAllowedWiFiCommands.union([
        V20WiFiCommand.fileSync,
        V20WiFiCommand.fileSyncStop
    ])

    public static func validateBindState(_ state: PlaudBindState) throws {
        try V20BleCommandGuard.validateBindState(state)
    }

    public static func validateOutboundBleCommand(_ cmd: UInt16) throws {
        if V20BleCommandGuard.forbiddenDestructiveCommands.contains(cmd) {
            throw V20WiFiSafetyError.destructiveBleCommandForbidden(cmd)
        }
        guard allowedBleCommands.contains(cmd) else {
            throw V20WiFiSafetyError.destructiveBleCommandForbidden(cmd)
        }
    }

    public static func validateOutboundWiFiCommand(type: UInt16, stage: V20WiFiProbeStage) throws {
        if forbiddenDestructiveWiFiCommands.contains(type) {
            throw V20WiFiSafetyError.destructiveWiFiCommandForbidden(type)
        }
        let allowed = (stage == .openAndList) ? openAndListAllowedWiFiCommands : pullOneAllowedWiFiCommands
        guard allowed.contains(type) else {
            throw V20WiFiSafetyError.wifiCommandNotAllowedInStage(type, stage)
        }
    }
}

// MARK: - BLE Wi-Fi Control Codec (cmd 10, cmd 13, cmd 138)

public enum V20BleOpenWiFiStatus: Equatable, Sendable {
    case ok
    case recordingActive
    case usbMassStorage
    case deviceBusy
    case lowBattery
    case unknown(UInt8)

    public init(rawStatus: UInt8) {
        switch rawStatus {
        case 0: self = .ok
        case 1: self = .recordingActive
        case 2: self = .usbMassStorage
        case 3: self = .deviceBusy
        case 4: self = .lowBattery
        default: self = .unknown(rawStatus)
        }
    }

    public var rawValue: UInt8 {
        switch self {
        case .ok: 0
        case .recordingActive: 1
        case .usbMassStorage: 2
        case .deviceBusy: 3
        case .lowBattery: 4
        case .unknown(let v): v
        }
    }

    public var isSuccess: Bool { self == .ok }

    public var description: String {
        switch self {
        case .ok:
            return "允许开启热点"
        case .recordingActive:
            return "设备正在录音（或 Wi-Fi 模块暂不可用）"
        case .usbMassStorage:
            return "设备处于 U 盘模式（或 Wi-Fi 热点已开启）"
        case .deviceBusy:
            return "设备忙碌（请等待同步/操作结束后重试）"
        case .lowBattery:
            return "设备电量过低，禁止开启 Wi-Fi 热点"
        case .unknown(let code):
            return "未知拒绝状态码 \(code)"
        }
    }
}

public struct V20BleOpenWiFiResponse: Equatable, Sendable {
    public let rawStatus: UInt8
    public let status: V20BleOpenWiFiStatus
    public let dynamicPassword: String?

    public init(rawStatus: UInt8, dynamicPassword: String?) {
        self.rawStatus = rawStatus
        self.status = V20BleOpenWiFiStatus(rawStatus: rawStatus)
        self.dynamicPassword = dynamicPassword
    }
}

public struct V20BleCloseWiFiResponse: Equatable, Sendable {
    public let rawStatus: UInt8

    public var succeeded: Bool { rawStatus == 0 }
    public var wasNotOpen: Bool { rawStatus == 1 }

    public var statusDescription: String {
        switch rawStatus {
        case 0: "Wi-Fi 热点已关闭"
        case 1: "Wi-Fi 热点原本未开启"
        default: "关闭 Wi-Fi 返回状态码 \(rawStatus)"
        }
    }

    public init(rawStatus: UInt8) {
        self.rawStatus = rawStatus
    }
}

public struct V20BleNewFeatureFlags: Equatable, Sendable {
    public let rawPayload: Data
    public let wifiUseAES: Bool
    /// Bit 7 (`0x80`) of byte 0 — verified in iOS `PlaudBleSDK-Swift.h`.
    public let isBeaconWakeupSupported: Bool

    public init(rawPayload: Data) {
        self.rawPayload = rawPayload
        let b0 = rawPayload.first ?? 0
        self.wifiUseAES = (b0 & 0x08) != 0
        self.isBeaconWakeupSupported = (b0 & 0x80) != 0
    }
}

public struct V20HotspotCredentials: Equatable, Sendable {
    public enum PasswordSource: String, Equatable, Sendable {
        case dynamicFromDevice = "dynamic_j4"
        case customRequested = "custom_i4"
        case fallbackSerialLast8 = "fallback_sn8"
    }

    public let ssid: String
    public let password: String
    public let passwordSource: PasswordSource

    public init(ssid: String, password: String, passwordSource: PasswordSource) {
        self.ssid = ssid
        self.password = password
        self.passwordSource = passwordSource
    }
}

public enum V20WiFiBleCodec {
    /// - Without password (4 B): `[0x01][0A 00][isOTA: u8]`
    /// - With 8-byte ASCII password (12 B): `[0x01][0A 00][isOTA: u8][wifiPass: 8 B US-ASCII]`
    public static func encodeOpenWiFi(isOTA: Bool = false, hotspotPassword: String? = nil) throws -> Data {
        try V20WiFiCommandGuard.validateOutboundBleCommand(V20WiFiBleCommand.openWiFi)
        var params: [UInt8] = [isOTA ? 1 : 0]
        if let pass = hotspotPassword {
            guard let ascii = pass.data(using: .ascii), ascii.count == 8 else {
                throw V20WiFiSafetyError.invalidHotspotPassword("OpenWiFiReq hotspotPassword 必须为恰好 8 字节 US-ASCII")
            }
            params.append(contentsOf: ascii)
        }
        return Data([0x01] + V20WireCodec.u16LE(V20WiFiBleCommand.openWiFi) + params)
    }

    /// `[0x01][0A 00][status: u8]` (4 B) or `[0x01][0A 00][status: u8][wifiPass: 8 B US-ASCII]` (12+ B).
    public static func decodeOpenWiFiResponse(_ packet: Data) throws -> V20BleOpenWiFiResponse {
        guard packet.count >= 4,
              packet[packet.startIndex] == 0x01,
              V20WireCodec.readU16LE(packet, at: 1) == V20WiFiBleCommand.openWiFi else {
            throw V20WiFiSafetyError.malformedFrame("非合法 OpenWiFiRsp (cmd 10) 响应帧")
        }
        let status = packet[packet.startIndex + 3]
        var dynamicPass: String? = nil
        if packet.count >= 12 {
            let slice = Data(packet[(packet.startIndex + 4)..<(packet.startIndex + 12)])
            if slice.contains(where: { $0 != 0 }),
               let str = String(data: slice, encoding: .ascii),
               str.count == 8,
               str.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) {
                dynamicPass = str
            }
        }
        return V20BleOpenWiFiResponse(rawStatus: status, dynamicPassword: dynamicPass)
    }

    public static func encodeCloseWiFi() throws -> Data {
        try V20WiFiCommandGuard.validateOutboundBleCommand(V20WiFiBleCommand.closeWiFi)
        return Data([0x01] + V20WireCodec.u16LE(V20WiFiBleCommand.closeWiFi))
    }

    public static func decodeCloseWiFiResponse(_ packet: Data) throws -> V20BleCloseWiFiResponse {
        guard packet.count >= 4,
              packet[packet.startIndex] == 0x01,
              V20WireCodec.readU16LE(packet, at: 1) == V20WiFiBleCommand.closeWiFi else {
            throw V20WiFiSafetyError.malformedFrame("非合法 CloseWiFiRsp (cmd 13) 响应帧")
        }
        return V20BleCloseWiFiResponse(rawStatus: packet[packet.startIndex + 3])
    }

    /// Decodes `DEV_NEW_FEATURE_REQ` (`cmd 138`, `0x8A 00`): `[0x01][8A 00][featureBytes...]`.
    public static func decodeNewFeatureRequest(_ packet: Data) throws -> V20BleNewFeatureFlags {
        guard packet.count >= 3,
              packet[packet.startIndex] == 0x01,
              V20WireCodec.readU16LE(packet, at: 1) == V20WiFiBleCommand.devNewFeature else {
            throw V20WiFiSafetyError.malformedFrame("非合法 DEV_NEW_FEATURE_REQ (cmd 138) 帧")
        }
        let payload = Data(packet[(packet.startIndex + 3)..<packet.endIndex])
        return V20BleNewFeatureFlags(rawPayload: payload)
    }

    public static func encodeNewFeatureResponse(mask: UInt8 = 0xFF) throws -> Data {
        try V20WiFiCommandGuard.validateOutboundBleCommand(V20WiFiBleCommand.devNewFeature)
        return Data([0x01] + V20WireCodec.u16LE(V20WiFiBleCommand.devNewFeature) + [mask])
    }

    /// - `882` (NotePin S): `"Plaud" + SN.takeLast(4)` (mixed case)
    /// - `881` (Note Pro): `protVersion >= 20 ? "Plaud" : "PLAUD"` + `SN.takeLast(4)`
    /// - `880` (NotePin) / `888` (Note): `"PLAUD" + SN.takeLast(4)` (uppercase)
    /// - Password priority: `j4` 8-byte dynamic password > custom requested 8-byte password > `SN.takeLast(8)`.
    public static func deriveHotspotCredentials(
        serialNumber: String,
        model: PlaudDeviceModel,
        protocolVersion: Int = 20,
        dynamicPassword: String? = nil,
        customPassword: String? = nil
    ) throws -> V20HotspotCredentials {
        let sn = serialNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sn.count >= 8 else {
            throw V20WiFiSafetyError.malformedFrame("设备序列号长度不足 8 位，无法推导热点参数")
        }
        let prefix: String
        switch model {
        case .notePinS:
            prefix = "Plaud"
        case .notePro:
            prefix = protocolVersion >= 20 ? "Plaud" : "PLAUD"
        case .notePin, .note, .plaudOne:
            prefix = "PLAUD"
        }
        let ssid = prefix + String(sn.suffix(4))

        if let dyn = dynamicPassword, dyn.data(using: .ascii)?.count == 8 {
            return V20HotspotCredentials(ssid: ssid, password: dyn, passwordSource: .dynamicFromDevice)
        }
        if let custom = customPassword, custom.data(using: .ascii)?.count == 8 {
            return V20HotspotCredentials(ssid: ssid, password: custom, passwordSource: .customRequested)
        }
        return V20HotspotCredentials(ssid: ssid, password: String(sn.suffix(8)), passwordSource: .fallbackSerialLast8)
    }
}

// MARK: - Wi-Fi AEAD Session Cipher (AES-256-GCM / ChaCha20-Poly1305 + 882 Shared Seq)

public enum V20WiFiCipherAlgorithm: String, Equatable, Sendable {
    case chacha20Poly1305 = "ChaCha20-Poly1305"
    case aes256GCM = "AES-256-GCM"
}

public struct V20WiFiDecryptedFrame: Equatable, Sendable {
    public let pduData: Data
    public let sequence: UInt32?
    public let algorithm: V20WiFiCipherAlgorithm?
    public let didResyncInitialRxSeq: Bool
}

/// Manages Wi-Fi outer AEAD framing (`seq(u32 LE) || inner_pdu`) reusing BLE `0xFE12` key/nonce/aad.
/// - `881` (Note Pro) resets independent Wi-Fi `txSeq = 1` (pre-incremented to 2) and `rxSeq = -1`.
public final class V20WiFiSessionCipher: @unchecked Sendable {
    private let lock = NSLock()
    private let key: SymmetricKey
    private let nonce: Data
    private let aad: Data
    public let preferAES: Bool
    public let model: PlaudDeviceModel
    public let allowInitialRxSeqResync: Bool

    private var txSeq: UInt32
    private var rxSeq: Int64
    private var hasReceivedEncryptedFrame = false

    public var preferredAlgorithm: V20WiFiCipherAlgorithm {
        preferAES ? .aes256GCM : .chacha20Poly1305
    }

    public var currentTxSeq: UInt32 {
        lock.lock(); defer { lock.unlock() }
        return txSeq
    }

    public var currentRxSeq: Int64 {
        lock.lock(); defer { lock.unlock() }
        return rxSeq
    }

    public init(
        key: Data,
        nonce: Data,
        aad: Data,
        bleTxSeq: UInt32,
        bleRxSeq: Int64,
        wifiUseAES: Bool,
        model: PlaudDeviceModel = .notePinS,
        allowInitialRxSeqResync: Bool = false
    ) throws {
        guard key.count == 32, nonce.count == 12, aad.count == 12 else {
            throw V20WiFiSafetyError.cryptoFailure("Wi-Fi 会话密钥长度非法（需 key=32, nonce=12, aad=12）")
        }
        self.key = SymmetricKey(data: key)
        self.nonce = nonce
        self.aad = aad
        self.preferAES = wifiUseAES
        self.model = model
        self.allowInitialRxSeqResync = allowInitialRxSeqResync
        if model == .notePro {
            self.txSeq = 1
            self.rxSeq = -1
        } else {
            // Verified for 882 (NotePin S): continues BLE global txSeq/rxSeq.
            self.txSeq = bleTxSeq
            self.rxSeq = bleRxSeq
        }
    }

    /// Encrypts `innerPDU` by prepending pre-incremented `txSeq` (`u32 LE`) and applying the active AEAD algorithm.
    public func seal(_ innerPDU: Data) throws -> Data {
        let nextSeq: UInt32 = lock.withLock {
            txSeq &+= 1
            return txSeq
        }
        var framed = Data(V20WireCodec.u32LE(nextSeq))
        framed.append(innerPDU)
        return try encryptRaw(framed, algorithm: preferredAlgorithm)
    }

    /// Opens an incoming Wi-Fi binary frame:
    /// 1. Detects unencrypted legacy PDU frames (`type <= 200` with valid 8 B PDU lengths).
    /// 2. Otherwise tries `preferredAlgorithm` first and falls back to the alternate AEAD (matching official SDK `decryptWithFallback`).
    /// 3. Validates monotonic `seq > rxSeq` replay protection.
    public func open(_ wireFrame: Data) throws -> V20WiFiDecryptedFrame {
        guard wireFrame.count >= 8 else {
            throw V20WiFiSafetyError.malformedFrame("Wi-Fi 入站帧不足 8 字节")
        }
        if Self.looksLikePlaintextPDU(wireFrame) {
            return V20WiFiDecryptedFrame(pduData: wireFrame, sequence: nil, algorithm: nil, didResyncInitialRxSeq: false)
        }
        guard wireFrame.count >= 20 else { // 4 B seq + 16 B tag minimum
            throw V20WiFiSafetyError.replayOrAuthFailed
        }

        let primary = preferredAlgorithm
        let fallback: V20WiFiCipherAlgorithm = (primary == .aes256GCM) ? .chacha20Poly1305 : .aes256GCM
        let plain: Data
        let usedAlgo: V20WiFiCipherAlgorithm
        if let p = try? decryptRaw(wireFrame, algorithm: primary) {
            plain = p
            usedAlgo = primary
        } else if let p = try? decryptRaw(wireFrame, algorithm: fallback) {
            plain = p
            usedAlgo = fallback
        } else {
            throw V20WiFiSafetyError.replayOrAuthFailed
        }

        guard plain.count >= 12, let seqU32 = V20WireCodec.readU32LE(plain, at: 0) else {
            throw V20WiFiSafetyError.replayOrAuthFailed
        }
        let seq64 = Int64(seqU32)
        let didResync: Bool = try lock.withLock {
            if seq64 > rxSeq {
                rxSeq = seq64
                hasReceivedEncryptedFrame = true
                return false
            }
            if !hasReceivedEncryptedFrame && allowInitialRxSeqResync {
                rxSeq = seq64
                hasReceivedEncryptedFrame = true
                return true
            }
            throw V20WiFiSafetyError.replayOrAuthFailed
        }

        let inner = Data(plain[(plain.startIndex + 4)..<plain.endIndex])
        return V20WiFiDecryptedFrame(pduData: inner, sequence: seqU32, algorithm: usedAlgo, didResyncInitialRxSeq: didResync)
    }

    private func encryptRaw(_ plaintext: Data, algorithm: V20WiFiCipherAlgorithm) throws -> Data {
        switch algorithm {
        case .chacha20Poly1305:
            let box = try ChaChaPoly.seal(
                plaintext,
                using: key,
                nonce: try ChaChaPoly.Nonce(data: nonce),
                authenticating: aad
            )
            return box.ciphertext + box.tag
        case .aes256GCM:
            let box = try AES.GCM.seal(
                plaintext,
                using: key,
                nonce: try AES.GCM.Nonce(data: nonce),
                authenticating: aad
            )
            return box.ciphertext + box.tag
        }
    }

    private func decryptRaw(_ wire: Data, algorithm: V20WiFiCipherAlgorithm) throws -> Data {
        let ct = wire.prefix(wire.count - 16)
        let tag = wire.suffix(16)
        switch algorithm {
        case .chacha20Poly1305:
            let box = try ChaChaPoly.SealedBox(
                nonce: try ChaChaPoly.Nonce(data: nonce),
                ciphertext: ct,
                tag: tag
            )
            return try ChaChaPoly.open(box, using: key, authenticating: aad)
        case .aes256GCM:
            let box = try AES.GCM.SealedBox(
                nonce: try AES.GCM.Nonce(data: nonce),
                ciphertext: ct,
                tag: tag
            )
            return try AES.GCM.open(box, using: key, authenticating: aad)
        }
    }

    public static func looksLikePlaintextPDU(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        let s = data.startIndex
        let pduSize = Int(data[s]) | (Int(data[s + 1]) << 8) | (Int(data[s + 2]) << 16)
        let version = data[s + 3]
        let type = UInt16(data[s + 4]) | (UInt16(data[s + 5]) << 8)
        let jsonSize = Int(data[s + 6]) | (Int(data[s + 7]) << 8)
        guard type <= 200, version >= 1, version <= 10,
              pduSize == data.count,
              8 + jsonSize <= pduSize,
              jsonSize >= 2 else {
            return false
        }
        return data[s + 8] == UInt8(ascii: "{")
    }
}

// MARK: - Wi-Fi Inner PDU Wire Format (8-byte LE header + UTF-8 JSON + optional binary tail)

public struct V20WiFiPDU: Equatable, Sendable {
    public let pduVersion: UInt8
    public let type: UInt16
    public let jsonData: Data
    public let binaryPayload: Data

    public init(pduVersion: UInt8 = 1, type: UInt16, jsonData: Data, binaryPayload: Data = Data()) {
        self.pduVersion = pduVersion
        self.type = type
        self.jsonData = jsonData
        self.binaryPayload = binaryPayload
    }

    public func encode() throws -> Data {
        let total = 8 + jsonData.count + binaryPayload.count
        guard total <= 0xFF_FFFF else {
            throw V20WiFiSafetyError.malformedFrame("Wi-Fi PDU 长度超出 uint24 上限（\(total) B）")
        }
        guard jsonData.count <= Int(UInt16.max) else {
            throw V20WiFiSafetyError.malformedFrame("Wi-Fi PDU JSON 长度超出 uint16 上限")
        }
        var out = Data(capacity: total)
        out.append(UInt8(total & 0xFF))
        out.append(UInt8((total >> 8) & 0xFF))
        out.append(UInt8((total >> 16) & 0xFF))
        out.append(pduVersion)
        out.append(contentsOf: V20WireCodec.u16LE(type))
        out.append(contentsOf: V20WireCodec.u16LE(UInt16(jsonData.count)))
        out.append(jsonData)
        out.append(binaryPayload)
        return out
    }

    public static func decode(_ data: Data) throws -> V20WiFiPDU {
        guard data.count >= 8 else {
            throw V20WiFiSafetyError.malformedFrame("Wi-Fi PDU 长度不足 8 字节")
        }
        let s = data.startIndex
        let pduSize = Int(data[s]) | (Int(data[s + 1]) << 8) | (Int(data[s + 2]) << 16)
        let version = data[s + 3]
        let type = UInt16(data[s + 4]) | (UInt16(data[s + 5]) << 8)
        let jsonSize = Int(data[s + 6]) | (Int(data[s + 7]) << 8)
        guard pduSize >= 8, pduSize <= data.count, 8 + jsonSize <= pduSize else {
            throw V20WiFiSafetyError.malformedFrame("Wi-Fi PDU 长度字段越界（pduSize=\(pduSize), jsonSize=\(jsonSize), actual=\(data.count)）")
        }
        let jsonSlice = Data(data[(s + 8)..<(s + 8 + jsonSize)])
        let binSlice = Data(data[(s + 8 + jsonSize)..<(s + pduSize)])
        return V20WiFiPDU(pduVersion: version, type: type, jsonData: jsonSlice, binaryPayload: binSlice)
    }

    public func jsonDictionary() throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw V20WiFiSafetyError.malformedFrame("Wi-Fi PDU JSON 体不是对象（type=\(type)）")
        }
        return obj
    }
}

// MARK: - Typed Wi-Fi Messages

public struct V20WiFiSayHello: Equatable, Sendable {
    public let sn: String
    public let version: String
    public let token: String
    public let protocolVersion: Int
    public let pduVersion: UInt8

    public init(sn: String, version: String, token: String, protocolVersion: Int, pduVersion: UInt8) {
        self.sn = sn
        self.version = version
        self.token = token
        self.protocolVersion = protocolVersion
        self.pduVersion = pduVersion
    }

    /// Verifies device token against either `bindToken32` (`WifiAgentImpl`) or lowercase `MD5(sn)` (`proto.x7` / `s7.c`).
    public func matchesExpectedToken(bindToken32: String, serialNumber: String) -> Bool {
        if token == bindToken32 { return true }
        let md5Hex = Insecure.MD5.hash(data: Data(serialNumber.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return token.lowercased() == md5Hex
    }
}

public struct V20WiFiHandshakeResponse: Equatable, Sendable {
    public let status: Int
    public let session: String?
    public var succeeded: Bool { status == 0 }

    public init(status: Int, session: String?) {
        self.status = status
        self.session = session
    }
}

public struct V20WiFiHeartbeatPing: Equatable, Sendable {
    public let battery: Int?
    public let charging: Bool?
    public let voltage: Int?

    public init(battery: Int?, charging: Bool?, voltage: Int?) {
        self.battery = battery
        self.charging = charging
        self.voltage = voltage
    }
}

public struct V20WiFiCloseNotice: Equatable, Sendable {
    public let status: Int
    public let reason: String?

    public init(status: Int, reason: String?) {
        self.status = status
        self.reason = reason
    }
}

public struct V20WiFiUniversalError: Equatable, Sendable {
    public let cmd: Int?
    public let status: Int?
    public let message: String?

    public init(cmd: Int?, status: Int?, message: String?) {
        self.cmd = cmd
        self.status = status
        self.message = message
    }

    public var isBenign: Bool {
        cmd == Int(V20WiFiCommand.extendExitTime) && status == 0
    }
}

public struct V20WiFiFileEntry: Equatable, Sendable {
    public let sessionId: UInt32
    public let size: UInt32
    public let scene: UInt16

    public init(sessionId: UInt32, size: UInt32, scene: UInt16) {
        self.sessionId = sessionId
        self.size = size
        self.scene = scene
    }
}

public struct V20WiFiFileListPage: Equatable, Sendable {
    public let status: Int
    public let totalCount: Int
    public let uid: Int64
    public let offset: Int
    public let entries: [V20WiFiFileEntry]

    public init(status: Int, totalCount: Int, uid: Int64, offset: Int, entries: [V20WiFiFileEntry]) {
        self.status = status
        self.totalCount = totalCount
        self.uid = uid
        self.offset = offset
        self.entries = entries
    }
}

public struct V20WiFiFileSyncStatus: Equatable, Sendable {
    public let sessionId: UInt32
    public let status: Int
    public let totalSize: UInt64
    public var succeeded: Bool { status == 0 }

    public init(sessionId: UInt32, status: Int, totalSize: UInt64) {
        self.sessionId = sessionId
        self.status = status
        self.totalSize = totalSize
    }
}

public struct V20WiFiFileSyncContent: Equatable, Sendable {
    public let sessionId: UInt32
    public let offset: UInt64
    public let length: Int
    public let isLast: Bool
    public let payload: Data

    public init(sessionId: UInt32, offset: UInt64, length: Int, isLast: Bool, payload: Data) {
        self.sessionId = sessionId
        self.offset = offset
        self.length = length
        self.isLast = isLast
        self.payload = payload
    }
}

public enum V20WiFiPDUCodec {
    /// Generic guarded encoder — enforces `V20WiFiCommandGuard` before producing any outbound wire bytes.
    public static func encodeGuarded(
        type: UInt16,
        jsonObject: [String: Any],
        binaryPayload: Data = Data(),
        pduVersion: UInt8 = 1,
        stage: V20WiFiProbeStage
    ) throws -> Data {
        try V20WiFiCommandGuard.validateOutboundWiFiCommand(type: type, stage: stage)
        let json = try JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys])
        return try V20WiFiPDU(pduVersion: pduVersion, type: type, jsonData: json, binaryPayload: binaryPayload).encode()
    }

    public static func encodeHandshakeRequest(
        bindToken32: String,
        timestamp: Int64 = Int64(Date().timeIntervalSince1970),
        pduVersion: UInt8 = 1,
        stage: V20WiFiProbeStage = .openAndList
    ) throws -> Data {
        let padded = V20JWTInspector.deriveBindToken(subject: bindToken32, protocolVersion: 20)
        return try encodeGuarded(
            type: V20WiFiCommand.handshake,
            jsonObject: ["token": padded, "stamp": timestamp],
            pduVersion: pduVersion,
            stage: stage
        )
    }

    public static func encodeHeartbeatPong(
        timestamp: Int64 = Int64(Date().timeIntervalSince1970),
        pduVersion: UInt8 = 1,
        stage: V20WiFiProbeStage = .openAndList
    ) throws -> Data {
        try encodeGuarded(
            type: V20WiFiCommand.heartbeat,
            jsonObject: ["stamp": timestamp],
            pduVersion: pduVersion,
            stage: stage
        )
    }

    public static func encodeGetFileList(
        uid: Int64 = Int64(Date().timeIntervalSince1970),
        startSessionId: UInt32 = 0,
        single: Bool = false,
        pduVersion: UInt8 = 1,
        stage: V20WiFiProbeStage = .openAndList
    ) throws -> Data {
        try encodeGuarded(
            type: V20WiFiCommand.getFileList,
            jsonObject: ["uid": uid, "start": UInt64(startSessionId), "single": single ? 1 : 0],
            pduVersion: pduVersion,
            stage: stage
        )
    }

    public static func encodeFileSyncRequest(
        sessionId: UInt32,
        scene: UInt16,
        startOffset: UInt64 = 0,
        endOffset: UInt64 = 0,
        pduVersion: UInt8 = 1,
        stage: V20WiFiProbeStage
    ) throws -> Data {
        try encodeGuarded(
            type: V20WiFiCommand.fileSync,
            jsonObject: [
                "session": UInt64(sessionId),
                "scene": Int(scene),
                "start": startOffset,
                "end": endOffset
            ],
            pduVersion: pduVersion,
            stage: stage
        )
    }

    public static func encodeFileSyncStop(
        sessionId: UInt32,
        scene: UInt16,
        pduVersion: UInt8 = 1,
        stage: V20WiFiProbeStage
    ) throws -> Data {
        try encodeGuarded(
            type: V20WiFiCommand.fileSyncStop,
            jsonObject: ["session": UInt64(sessionId), "scene": Int(scene)],
            pduVersion: pduVersion,
            stage: stage
        )
    }

    public static func encodeExtendExitTime(
        pduVersion: UInt8 = 1,
        stage: V20WiFiProbeStage = .openAndList
    ) throws -> Data {
        try encodeGuarded(
            type: V20WiFiCommand.extendExitTime,
            jsonObject: [:],
            pduVersion: pduVersion,
            stage: stage
        )
    }

    public static func encodeWifiClose(
        status: Int = 0,
        reason: String = "client_close",
        pduVersion: UInt8 = 1,
        stage: V20WiFiProbeStage = .openAndList
    ) throws -> Data {
        try encodeGuarded(
            type: V20WiFiCommand.wifiClose,
            jsonObject: ["status": status, "reason": reason],
            pduVersion: pduVersion,
            stage: stage
        )
    }

    // MARK: Decoders

    public static func decodeSayHello(_ pdu: V20WiFiPDU) throws -> V20WiFiSayHello {
        guard pdu.type == V20WiFiCommand.sayHello else {
            throw V20WiFiSafetyError.malformedFrame("非 SayHello (type=2) PDU")
        }
        let obj = try pdu.jsonDictionary()
        let sn = (obj["sn"] as? String) ?? ""
        let version = (obj["version"] as? String) ?? ""
        let token = (obj["token"] as? String) ?? ""
        let pVer = intValue(obj["pVer"]) ?? 20
        return V20WiFiSayHello(sn: sn, version: version, token: token, protocolVersion: pVer, pduVersion: pdu.pduVersion)
    }

    public static func decodeHandshakeResponse(_ pdu: V20WiFiPDU) throws -> V20WiFiHandshakeResponse {
        guard pdu.type == V20WiFiCommand.handshake else {
            throw V20WiFiSafetyError.malformedFrame("非 HandshakeResponse (type=1) PDU")
        }
        let obj = try pdu.jsonDictionary()
        guard let status = intValue(obj["status"]) else {
            throw V20WiFiSafetyError.malformedFrame("HandshakeResponse 缺少 status 字段")
        }
        return V20WiFiHandshakeResponse(status: status, session: obj["session"] as? String)
    }

    public static func decodeHeartbeatPing(_ pdu: V20WiFiPDU) throws -> V20WiFiHeartbeatPing {
        guard pdu.type == V20WiFiCommand.heartbeat else {
            throw V20WiFiSafetyError.malformedFrame("非 HeartbeatPing (type=3) PDU")
        }
        let obj = try pdu.jsonDictionary()
        let battery = intValue(obj["battery"]) ?? intValue(obj["volume"])
        let charging = intValue(obj["charging"]).map { $0 != 0 } ?? (obj["charging"] as? Bool)
        let voltage = intValue(obj["voltage"])
        return V20WiFiHeartbeatPing(battery: battery, charging: charging, voltage: voltage)
    }

    public static func decodeWifiCloseNotice(_ pdu: V20WiFiPDU) throws -> V20WiFiCloseNotice {
        guard pdu.type == V20WiFiCommand.wifiClose else {
            throw V20WiFiSafetyError.malformedFrame("非 WifiClose (type=4) PDU")
        }
        let obj = try pdu.jsonDictionary()
        return V20WiFiCloseNotice(status: intValue(obj["status"]) ?? 0, reason: obj["reason"] as? String)
    }

    public static func decodeUniversalError(_ pdu: V20WiFiPDU) throws -> V20WiFiUniversalError {
        guard pdu.type == V20WiFiCommand.universalErr else {
            throw V20WiFiSafetyError.malformedFrame("非 UniversalErr (type=0) PDU")
        }
        let obj = try pdu.jsonDictionary()
        return V20WiFiUniversalError(
            cmd: intValue(obj["cmd"]) ?? intValue(obj["code"]),
            status: intValue(obj["status"]),
            message: obj["msg"] as? String
        )
    }

    /// Decodes `FileListResponse` (`type 11`):
    /// JSON `{status, count, uid, offset}` + trailing 10-byte records: `sessionId(u32 LE) || fileSize(u32 LE) || scene(u16 LE)`.
    public static func decodeFileListPage(_ pdu: V20WiFiPDU) throws -> V20WiFiFileListPage {
        guard pdu.type == V20WiFiCommand.getFileList else {
            throw V20WiFiSafetyError.malformedFrame("非 FileListResponse (type=11) PDU")
        }
        let obj = try pdu.jsonDictionary()
        let status = intValue(obj["status"]) ?? 0
        let totalCount = intValue(obj["count"]) ?? 0
        let uid = int64Value(obj["uid"]) ?? 0
        let offset = intValue(obj["offset"]) ?? 0

        var entries: [V20WiFiFileEntry] = []
        let tail = pdu.binaryPayload
        var off = 0
        while off + 10 <= tail.count {
            guard let sid = V20WireCodec.readU32LE(tail, at: off),
                  let sz = V20WireCodec.readU32LE(tail, at: off + 4),
                  let scene = V20WireCodec.readU16LE(tail, at: off + 8) else { break }
            entries.append(V20WiFiFileEntry(sessionId: sid, size: sz, scene: scene))
            off += 10
        }
        return V20WiFiFileListPage(status: status, totalCount: totalCount, uid: uid, offset: offset, entries: entries)
    }

    public static func decodeFileSyncStatus(_ pdu: V20WiFiPDU) throws -> V20WiFiFileSyncStatus {
        guard pdu.type == V20WiFiCommand.fileSync else {
            throw V20WiFiSafetyError.malformedFrame("非 FileSyncStatus (type=12) PDU")
        }
        let obj = try pdu.jsonDictionary()
        guard let sid = uint64Value(obj["session"]),
              let status = intValue(obj["status"]) else {
            throw V20WiFiSafetyError.malformedFrame("FileSyncStatus 缺少 session/status")
        }
        let total = uint64Value(obj["total"]) ?? 0
        return V20WiFiFileSyncStatus(sessionId: UInt32(truncatingIfNeeded: sid), status: status, totalSize: total)
    }

    public static func decodeFileSyncContent(_ pdu: V20WiFiPDU) throws -> V20WiFiFileSyncContent {
        guard pdu.type == V20WiFiCommand.fileSyncContent else {
            throw V20WiFiSafetyError.malformedFrame("非 FileSyncContent (type=13) PDU")
        }
        let obj = try pdu.jsonDictionary()
        guard let sid = uint64Value(obj["session"]),
              let offset = uint64Value(obj["offset"]) else {
            throw V20WiFiSafetyError.malformedFrame("FileSyncContent 缺少 session/offset")
        }
        let length = intValue(obj["length"]) ?? pdu.binaryPayload.count
        guard length >= 0, length <= pdu.binaryPayload.count else {
            throw V20WiFiSafetyError.malformedFrame("FileSyncContent length=\(length) 超出二进制尾长度 \(pdu.binaryPayload.count)")
        }
        let isLast = (intValue(obj["last"]) ?? 0) != 0 || ((obj["last"] as? Bool) == true)
        let payload = Data(pdu.binaryPayload.prefix(length))
        return V20WiFiFileSyncContent(
            sessionId: UInt32(truncatingIfNeeded: sid),
            offset: offset,
            length: length,
            isLast: isLast,
            payload: payload
        )
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let v = raw as? Int { return v }
        if let v = raw as? NSNumber { return v.intValue }
        if let s = raw as? String, let v = Int(s) { return v }
        return nil
    }

    private static func int64Value(_ raw: Any?) -> Int64? {
        if let v = raw as? Int64 { return v }
        if let v = raw as? Int { return Int64(v) }
        if let v = raw as? NSNumber { return v.int64Value }
        if let s = raw as? String, let v = Int64(s) { return v }
        return nil
    }

    private static func uint64Value(_ raw: Any?) -> UInt64? {
        if let v = raw as? UInt64 { return v }
        if let v = raw as? Int, v >= 0 { return UInt64(v) }
        if let v = raw as? NSNumber, v.int64Value >= 0 { return v.uint64Value }
        if let s = raw as? String, let v = UInt64(s) { return v }
        return nil
    }
}

// MARK: - Chunk Reassembly, Throughput Metrics & Atomic E2EE .ogg Export

public struct V20WiFiTransferMetrics: Equatable, Sendable, CustomStringConvertible {
    public let bytesTransferred: Int
    public let elapsedSeconds: TimeInterval

    public var kilobytesPerSecond: Double {
        guard elapsedSeconds > 0 else { return 0 }
        return (Double(bytesTransferred) / 1024.0) / elapsedSeconds
    }

    public var megabytesPerSecond: Double {
        kilobytesPerSecond / 1024.0
    }

    public func speedupVsBLE(baselineKBps: Double = 30.0) -> Double {
        guard baselineKBps > 0 else { return 0 }
        return kilobytesPerSecond / baselineKBps
    }

    public init(bytesTransferred: Int, elapsedSeconds: TimeInterval) {
        self.bytesTransferred = bytesTransferred
        self.elapsedSeconds = max(0.000_001, elapsedSeconds)
    }

    public var description: String {
        String(
            format: "%d B (%.2f KB) / %.3f s = %.1f KB/s (%.2f MB/s, ~%.1fx vs 30 KB/s BLE)",
            bytesTransferred,
            Double(bytesTransferred) / 1024.0,
            elapsedSeconds,
            kilobytesPerSecond,
            megabytesPerSecond,
            speedupVsBLE()
        )
    }
}

/// Reassembles `FileSyncContent` (`type 13`) chunks by byte offset into a contiguous raw recording buffer.
public struct V20WiFiFileAssembler: Sendable {
    public let sessionId: UInt32
    public let expectedTotalSize: Int
    private var chunks: [UInt64: Data] = [:]
    private var highestEndOffset: Int = 0
    public private(set) var receivedLastFlag = false

    public init(sessionId: UInt32, expectedTotalSize: Int) {
        self.sessionId = sessionId
        self.expectedTotalSize = expectedTotalSize
    }

    public var uniqueReceivedBytes: Int {
        chunks.values.reduce(0) { $0 + $1.count }
    }

    /// Length of the contiguous prefix starting at offset 0 — the correct resume offset
    /// for a retrying `FileSyncRequest` after an idle timeout or device refusal.
    public var contiguousReceivedBytes: Int {
        var cursor: UInt64 = 0
        for offset in chunks.keys.sorted() {
            guard let data = chunks[offset] else { continue }
            if offset > cursor { break }
            let skip = Int(cursor - offset)
            if skip < data.count {
                cursor = offset + UInt64(data.count)
            }
        }
        return Int(cursor)
    }

    public mutating func append(_ chunk: V20WiFiFileSyncContent) throws {
        guard chunk.sessionId == sessionId else {
            throw V20WiFiSafetyError.malformedFrame("收到其他会话的分片（期望 \(sessionId)，实际 \(chunk.sessionId)）")
        }
        if !chunk.payload.isEmpty {
            chunks[chunk.offset] = chunk.payload
            highestEndOffset = max(highestEndOffset, Int(chunk.offset) + chunk.payload.count)
        }
        if chunk.isLast {
            receivedLastFlag = true
        }
    }

    /// Assembles contiguous bytes starting at offset 0 and verifies no gaps exist.
    public func finalize() throws -> Data {
        let targetSize = expectedTotalSize > 0 ? expectedTotalSize : highestEndOffset
        guard targetSize > 0 else {
            throw V20WiFiSafetyError.incompleteTransfer(received: 0, expected: expectedTotalSize)
        }
        var out = Data()
        out.reserveCapacity(targetSize)
        var cursor: UInt64 = 0
        for offset in chunks.keys.sorted() {
            guard let data = chunks[offset] else { continue }
            if offset > cursor {
                throw V20WiFiSafetyError.incompleteTransfer(received: out.count, expected: targetSize)
            }
            let skip = Int(cursor - offset)
            if skip < data.count {
                out.append(data.dropFirst(skip))
                cursor = offset + UInt64(data.count)
            }
        }
        if expectedTotalSize > 0 && out.count < expectedTotalSize {
            throw V20WiFiSafetyError.incompleteTransfer(received: out.count, expected: expectedTotalSize)
        }
        if expectedTotalSize > 0 && out.count > expectedTotalSize {
            return Data(out.prefix(expectedTotalSize))
        }
        return out
    }
}

public struct V20WiFiExportResult: Sendable {
    public let outputURL: URL
    public let rawCiphertextSHA256Prefix: String
    public let decrypted: V20DecryptedAudio
    public let metrics: V20WiFiTransferMetrics
}

public enum V20WiFiAudioExporter {
    /// Decrypts raw Wi-Fi recording bytes via existing `V20E2EEDecryptor` + `V20OggOpusPackager`,
    /// verifies OggS magic & page CRC-32, and atomically writes `plaud_wifi_<sessionId>.ogg`.
    public static func decryptAndWriteAtomically(
        rawRecordingData: Data,
        sessionId: UInt32,
        privateKey: SecKey,
        outputDirectory: URL,
        elapsedSeconds: TimeInterval,
        defaultChannels: Int = 1
    ) throws -> V20WiFiExportResult {
        let decrypted = try V20E2EEDecryptor.decryptRecording(
            rawRecordingData,
            privateKey: privateKey,
            defaultChannels: defaultChannels
        )
        guard decrypted.oggCRCValid else {
            throw V20BleSafetyError.e2eeDecryptFailed("导出 Ogg Opus 校验失败（OggS 魔数或页 CRC-32 不通过）")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let baseName = "plaud_wifi_\(sessionId)"
        var finalURL = outputDirectory.appendingPathComponent("\(baseName).ogg")
        var suffix = 2
        while fm.fileExists(atPath: finalURL.path) {
            finalURL = outputDirectory.appendingPathComponent("\(baseName)_\(suffix).ogg")
            suffix += 1
        }

        let tmpURL = outputDirectory.appendingPathComponent(".\(baseName).\(UUID().uuidString).tmp")
        do {
            try decrypted.oggData.write(to: tmpURL, options: [.atomic])
            try fm.moveItem(at: tmpURL, to: finalURL)
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw V20WiFiSafetyError.ioFailure(error.localizedDescription)
        }

        let sha = SHA256.hash(data: rawRecordingData).prefix(4).map { String(format: "%02x", $0) }.joined()
        let metrics = V20WiFiTransferMetrics(bytesTransferred: rawRecordingData.count, elapsedSeconds: elapsedSeconds)
        return V20WiFiExportResult(
            outputURL: finalURL,
            rawCiphertextSHA256Prefix: sha,
            decrypted: decrypted,
            metrics: metrics
        )
    }
}

// MARK: - Network Interface Filtering & en1 Hotspot Detection

public struct V20NetworkInterface: Equatable, Sendable {
    public let name: String
    public let ipv4Address: String
    public let netmask: String
    public let isUp: Bool
    public let isRunning: Bool
    public let isLoopback: Bool
    public let ifIndex: UInt32

    public init(
        name: String,
        ipv4Address: String,
        netmask: String = "255.255.255.0",
        isUp: Bool = true,
        isRunning: Bool = true,
        isLoopback: Bool = false,
        ifIndex: UInt32 = 0
    ) {
        self.name = name
        self.ipv4Address = ipv4Address
        self.netmask = netmask
        self.isUp = isUp
        self.isRunning = isRunning
        self.isLoopback = isLoopback
        self.ifIndex = ifIndex
    }
}

public enum V20WiFiInterfaceSelector {
    private static let excludedPrefixes = [
        "utun", "lo", "awdl", "llw", "bridge", "ap", "anpi", "ipsec", "ppp", "gif", "stf", "vmnet", "feth"
    ]

    /// Dynamically discovers the active macOS Wi-Fi BSD interface name (e.g. `en1` on Desktop Macs, `en0` on MacBooks).
    /// Read-only; does not require Location Services and never mutates Wi-Fi state.
    public static func defaultWiFiInterfaceName() -> String {
        if let name = CWWiFiClient.shared().interface()?.interfaceName, !name.isEmpty {
            return name
        }
        return "en1"
    }

    public static func isExcludedInterface(_ name: String) -> Bool {
        let lower = name.lowercased()
        return excludedPrefixes.contains { lower.hasPrefix($0) }
    }

    /// Returns true only for RFC 1918 private LAN IPv4 addresses (10/8, 172.16/12, 192.168/16),
    /// rejecting APIPA (169.254/16), loopback (127/8), Tailscale CGNAT (100.64/10), and proxy fake-IP (198.18/15).
    public static func isPrivateHotspotIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        let (a, b) = (parts[0], parts[1])
        if a == 192 && b == 168 { return true }
        if a == 10 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        return false
    }

    /// Pure read-only snapshot of active IPv4 interfaces via `getifaddrs`.
    public static func snapshotIPv4Interfaces() -> [V20NetworkInterface] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        var result: [V20NetworkInterface] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ip = String(decoding: hostBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)

            var mask = "255.255.255.0"
            if let maskAddr = current.pointee.ifa_netmask {
                var maskBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(maskAddr, socklen_t(maskAddr.pointee.sa_len), &maskBuf, socklen_t(maskBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    mask = String(decoding: maskBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                }
            }
            let idx = if_nametoindex(name)
            result.append(V20NetworkInterface(
                name: name,
                ipv4Address: ip,
                netmask: mask,
                isUp: isUp,
                isRunning: isRunning,
                isLoopback: isLoopback,
                ifIndex: idx
            ))
        }
        return result
    }

    /// Lists candidate physical network interface names (excluding VPN `utun*`, loopback, AWDL, bridge, etc.),
    /// always placing the detected default Wi-Fi interface (e.g. `en1`) first.
    public static func selectableInterfaceNames(
        from interfaces: [V20NetworkInterface] = snapshotIPv4Interfaces(),
        defaultInterface: String = defaultWiFiInterfaceName()
    ) -> [String] {
        var names: [String] = []
        if !defaultInterface.isEmpty && !isExcludedInterface(defaultInterface) {
            names.append(defaultInterface)
        }
        let detected = Set(interfaces.compactMap { iface -> String? in
            guard !isExcludedInterface(iface.name), !iface.isLoopback else { return nil }
            return iface.name
        })
        for name in detected.sorted() where !names.contains(name) {
            names.append(name)
        }
        if names.isEmpty {
            names.append("en1")
        }
        return names
    }

    /// Selects the exact Wi-Fi interface IPv4 to bind `<wifi_ip>:8081`, strictly isolating away wired Ethernet (`en0`)
    /// and VPN/TUN interfaces (`utun*`).
    public static func selectBindInterface(
        from interfaces: [V20NetworkInterface],
        preferredInterface: String = "en1",
        excludedWiredInterfaces: Set<String> = ["en0"],
        previousIPv4: String? = nil,
        requireIPChange: Bool = false
    ) -> V20NetworkInterface? {
        let effectiveExcludedWired = excludedWiredInterfaces.filter { $0 != preferredInterface }
        let candidates = interfaces.filter { iface in
            guard iface.name == preferredInterface else { return false }
            guard !isExcludedInterface(iface.name), !effectiveExcludedWired.contains(iface.name) else { return false }
            guard iface.isUp, iface.isRunning, !iface.isLoopback else { return false }
            guard isPrivateHotspotIPv4(iface.ipv4Address) else { return false }
            if requireIPChange, let prev = previousIPv4, !prev.isEmpty {
                return iface.ipv4Address != prev
            }
            return true
        }
        return candidates.first
    }
}

// MARK: - Minimal POSIX RFC 6455 Binary WebSocket Server (Interface-Bound & Loopback-Testable)

/// Lightweight RFC 6455 WebSocket Server supporting explicit `<ip>:<port>` binding and `IP_BOUND_IF`
/// interface isolation (`en1`), as well as `127.0.0.1:0` ephemeral port binding for offline loopback tests.
public final class V20WiFiWebSocketServer: @unchecked Sendable {
    public let bindIP: String
    public let bindInterfaceName: String?
    public private(set) var boundPort: UInt16 = 0

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var isStopped = false

    public init(bindIP: String, port: UInt16, bindInterfaceName: String? = nil) {
        self.bindIP = bindIP
        self.boundPort = port
        self.bindInterfaceName = bindInterfaceName
    }

    deinit {
        stop()
    }

    public func start() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw V20WiFiSafetyError.socketFailure("socket() 失败 errno=\(errno)")
        }
        do {
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            var rcvBuf: Int32 = 512 * 1024
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

            if let ifName = bindInterfaceName, !ifName.isEmpty, bindIP != "127.0.0.1" {
                var ifIdx = if_nametoindex(ifName)
                if ifIdx == 0 {
                    throw V20WiFiSafetyError.interfaceUnavailable("找不到网卡 \(ifName)")
                }
                if setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size)) != 0 {
                    throw V20WiFiSafetyError.socketFailure("IP_BOUND_IF(\(ifName)) 失败 errno=\(errno)")
                }
            }

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = boundPort.bigEndian
            guard inet_pton(AF_INET, bindIP, &addr.sin_addr) == 1 else {
                throw V20WiFiSafetyError.socketFailure("无效 IPv4 地址：\(bindIP)")
            }

            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindRes != 0 {
                if errno == EADDRINUSE {
                    throw V20WiFiSafetyError.portInUse(boundPort)
                }
                throw V20WiFiSafetyError.socketFailure("bind(\(bindIP):\(boundPort)) 失败 errno=\(errno)")
            }

            if Darwin.listen(fd, 4) != 0 {
                throw V20WiFiSafetyError.socketFailure("listen() 失败 errno=\(errno)")
            }

            var boundAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &addrLen)
                }
            }
            if nameRes == 0 {
                boundPort = UInt16(bigEndian: boundAddr.sin_port)
            }

            lock.withLock {
                listenFD = fd
                isStopped = false
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    public var hasActiveClient: Bool {
        lock.withLock { clientFD >= 0 }
    }

    /// Waits for a single NotePin S WebSocket client connection and performs RFC 6455 HTTP Upgrade.
    /// Throws on timeout (preserved for backward compatibility with existing callers/tests).
    public func acceptClient(timeoutSeconds: TimeInterval) throws -> String {
        guard let peerIP = try tryAcceptClient(timeoutSeconds: timeoutSeconds) else {
            throw V20WiFiSafetyError.socketFailure("等待 NotePin S 连入 \(bindIP):\(boundPort) 超时（\(Int(timeoutSeconds))s）")
        }
        return peerIP
    }

    /// Non-throwing timeout variant of `acceptClient`: returns `nil` when `poll()` times out so
    /// callers can re-check Wi-Fi interface IP changes or cancellation cooperatively.
    public func tryAcceptClient(timeoutSeconds: TimeInterval) throws -> String? {
        let fd = lock.withLock { listenFD }
        guard fd >= 0 else { throw V20WiFiSafetyError.socketFailure("WebSocket Server 尚未启动") }

        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let waitMs = Int32(max(20, min(timeoutSeconds * 1000.0, Double(Int32.max))))
        let ready = Darwin.poll(&pfd, 1, waitMs)
        if ready == 0 {
            return nil
        }
        guard ready > 0, (pfd.revents & Int16(POLLIN)) != 0 else {
            throw V20WiFiSafetyError.socketFailure("监听套接字已中断")
        }

        var peer = sockaddr_in()
        var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let cfd = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(fd, $0, &peerLen)
            }
        }
        guard cfd >= 0 else {
            throw V20WiFiSafetyError.socketFailure("accept() 失败 errno=\(errno)")
        }

        var one: Int32 = 1
        _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var rcvBuf: Int32 = 512 * 1024
        _ = setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var addrCopy = peer.sin_addr
        let peerIP = inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(ipBuf.count)).map { _ in
            String(decoding: ipBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        } ?? "unknown"

        do {
            try performServerHandshake(fd: cfd)
        } catch {
            Darwin.close(cfd)
            throw error
        }

        lock.withLock {
            if clientFD >= 0 { Darwin.close(clientFD) }
            clientFD = cfd
        }
        return peerIP
    }

    public func sendBinary(_ payload: Data) throws {
        let cfd = lock.withLock { clientFD }
        guard cfd >= 0 else { throw V20WiFiSafetyError.socketFailure("无活动的 WebSocket 客户端连接") }
        let frame = Self.encodeFrame(opcode: 0x02, payload: payload, masked: false)
        try Self.writeAll(fd: cfd, data: frame)
    }

    /// Reads the next complete Binary WebSocket message (automatically answers Ping frames with Pong).
    public func receiveBinary(timeoutSeconds: TimeInterval = 30.0) throws -> Data {
        let cfd = lock.withLock { clientFD }
        guard cfd >= 0 else { throw V20WiFiSafetyError.socketFailure("无活动的 WebSocket 客户端连接") }

        var fragmented = Data()
        var inFragment = false
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        while true {
            let rem = deadline.timeIntervalSinceNow
            guard rem > 0 else {
                throw V20WiFiSafetyError.socketFailure("读取 WebSocket 帧超时")
            }
            let frame = try Self.readFrame(fd: cfd, timeoutSeconds: rem)
            switch frame.opcode {
            case 0x08: // Close
                let closeReply = Self.encodeFrame(opcode: 0x08, payload: Data(), masked: false)
                try? Self.writeAll(fd: cfd, data: closeReply)
                throw V20WiFiSafetyError.webSocketProtocolError("对端主动关闭 WebSocket 连接")
            case 0x09: // Ping -> auto Pong
                let pong = Self.encodeFrame(opcode: 0x0A, payload: frame.payload, masked: false)
                try Self.writeAll(fd: cfd, data: pong)
                continue
            case 0x0A: // Pong
                continue
            case 0x01: // Text (ignored per Plaud SDK)
                continue
            case 0x02: // Binary
                if frame.fin && !inFragment {
                    return frame.payload
                }
                fragmented = frame.payload
                inFragment = true
                if frame.fin {
                    return fragmented
                }
            case 0x00: // Continuation
                guard inFragment else {
                    throw V20WiFiSafetyError.webSocketProtocolError("收到孤立的 Continuation 帧")
                }
                fragmented.append(frame.payload)
                if frame.fin {
                    return fragmented
                }
            default:
                continue
            }
        }
    }

    public func closeClient() {
        let cfd: Int32 = lock.withLock {
            let f = clientFD
            clientFD = -1
            return f
        }
        if cfd >= 0 {
            let closeFrame = Self.encodeFrame(opcode: 0x08, payload: Data([0x03, 0xE8]), masked: false)
            try? Self.writeAll(fd: cfd, data: closeFrame)
            Darwin.shutdown(cfd, SHUT_RDWR)
            Darwin.close(cfd)
        }
    }

    public func stop() {
        closeClient()
        let lfd: Int32 = lock.withLock {
            isStopped = true
            let f = listenFD
            listenFD = -1
            return f
        }
        if lfd >= 0 {
            Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
    }

    // MARK: RFC 6455 Helpers

    private func performServerHandshake(fd: Int32) throws {
        var headerData = Data()
        let delimiter = Data("\r\n\r\n".utf8)
        let deadline = Date().addingTimeInterval(10.0)
        while headerData.range(of: delimiter) == nil {
            let rem = deadline.timeIntervalSinceNow
            guard rem > 0 else { throw V20WiFiSafetyError.webSocketProtocolError("读取 HTTP Upgrade 请求头超时") }
            guard headerData.count < 16_384 else { throw V20WiFiSafetyError.webSocketProtocolError("HTTP 请求头过大") }
            var byte: UInt8 = 0
            try Self.readExact(fd: fd, into: &byte, count: 1, timeoutSeconds: rem)
            headerData.append(byte)
        }
        guard let reqText = String(data: headerData, encoding: .utf8) else {
            throw V20WiFiSafetyError.webSocketProtocolError("HTTP Upgrade 请求头非 UTF-8")
        }
        var wsKey: String?
        for line in reqText.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 && parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "sec-websocket-key" {
                wsKey = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        guard let key = wsKey, !key.isEmpty else {
            throw V20WiFiSafetyError.webSocketProtocolError("HTTP Upgrade 缺少 Sec-WebSocket-Key")
        }
        let accept = Self.computeAcceptKey(for: key)
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        try Self.writeAll(fd: fd, data: Data(response.utf8))
    }

    public static func computeAcceptKey(for secWebSocketKey: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((secWebSocketKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        return Data(digest).base64EncodedString()
    }

    public struct RawWSFrame: Sendable {
        public let fin: Bool
        public let opcode: UInt8
        public let payload: Data
    }

    public static func encodeFrame(opcode: UInt8, payload: Data, masked: Bool) -> Data {
        var out = Data()
        out.append(0x80 | (opcode & 0x0F))
        let maskBit: UInt8 = masked ? 0x80 : 0x00
        let count = payload.count
        if count < 126 {
            out.append(maskBit | UInt8(count))
        } else if count <= Int(UInt16.max) {
            out.append(maskBit | 126)
            out.append(UInt8((count >> 8) & 0xFF))
            out.append(UInt8(count & 0xFF))
        } else {
            out.append(maskBit | 127)
            var lenBE = UInt64(count).bigEndian
            withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        }
        if masked {
            let maskKey: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
            out.append(contentsOf: maskKey)
            var maskedPayload = [UInt8](repeating: 0, count: count)
            for (idx, b) in payload.enumerated() {
                maskedPayload[idx] = b ^ maskKey[idx & 3]
            }
            out.append(contentsOf: maskedPayload)
        } else {
            out.append(payload)
        }
        return out
    }

    public static func readFrame(fd: Int32, timeoutSeconds: TimeInterval) throws -> RawWSFrame {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var head = [UInt8](repeating: 0, count: 2)
        try readExactArray(fd: fd, buffer: &head, timeoutSeconds: max(0.05, deadline.timeIntervalSinceNow))
        let fin = (head[0] & 0x80) != 0
        let opcode = head[0] & 0x0F
        let masked = (head[1] & 0x80) != 0
        var payloadLen = UInt64(head[1] & 0x7F)
        if payloadLen == 126 {
            var ext = [UInt8](repeating: 0, count: 2)
            try readExactArray(fd: fd, buffer: &ext, timeoutSeconds: max(0.05, deadline.timeIntervalSinceNow))
            payloadLen = (UInt64(ext[0]) << 8) | UInt64(ext[1])
        } else if payloadLen == 127 {
            var ext = [UInt8](repeating: 0, count: 8)
            try readExactArray(fd: fd, buffer: &ext, timeoutSeconds: max(0.05, deadline.timeIntervalSinceNow))
            payloadLen = ext.reduce(0) { ($0 << 8) | UInt64($1) }
        }
        guard payloadLen <= 64 * 1024 * 1024 else {
            throw V20WiFiSafetyError.webSocketProtocolError("单帧长度异常过大（\(payloadLen) B）")
        }
        var maskKey = [UInt8](repeating: 0, count: 4)
        if masked {
            try readExactArray(fd: fd, buffer: &maskKey, timeoutSeconds: max(0.05, deadline.timeIntervalSinceNow))
        }
        var payload = [UInt8](repeating: 0, count: Int(payloadLen))
        if payloadLen > 0 {
            try readExactArray(fd: fd, buffer: &payload, timeoutSeconds: max(0.05, deadline.timeIntervalSinceNow))
            if masked {
                for i in 0..<payload.count {
                    payload[i] ^= maskKey[i & 3]
                }
            }
        }
        return RawWSFrame(fin: fin, opcode: opcode, payload: Data(payload))
    }

    public static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw V20WiFiSafetyError.socketFailure("send() 失败 errno=\(errno)")
                }
            }
        }
    }

    private static func readExact(fd: Int32, into byte: inout UInt8, count: Int, timeoutSeconds: TimeInterval) throws {
        var arr = [UInt8](repeating: 0, count: count)
        try readExactArray(fd: fd, buffer: &arr, timeoutSeconds: timeoutSeconds)
        byte = arr[0]
    }

    private static func readExactArray(fd: Int32, buffer: inout [UInt8], timeoutSeconds: TimeInterval) throws {
        let total = buffer.count
        var got = 0
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while got < total {
            let rem = deadline.timeIntervalSinceNow
            guard rem > 0 else {
                throw V20WiFiSafetyError.socketFailure("读取套接字数据超时")
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(max(10, min(rem * 1000.0, Double(Int32.max))))
            let ready = Darwin.poll(&pfd, 1, waitMs)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                throw V20WiFiSafetyError.socketFailure("poll() 失败 errno=\(errno)")
            }
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: got), total - got, 0)
            }
            if n > 0 {
                got += n
            } else if n == 0 {
                throw V20WiFiSafetyError.webSocketProtocolError("连接已被对端关闭（EOF）")
            } else if errno == EINTR {
                continue
            } else {
                throw V20WiFiSafetyError.socketFailure("recv() 失败 errno=\(errno)")
            }
        }
    }
}
