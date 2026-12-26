// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Foundation
import Security

// MARK: - Probe Stage & Hard Safety Guardrails

public enum V20BleProbeStage: String, Equatable, Sendable {
    case handshakeList = "handshake-list"
    case pullOne = "pull-one"
}

public enum V20BleSafetyError: Error, Equatable, CustomStringConvertible, Sendable {
    case unboundDeviceRefused(PlaudBindState)
    case publicKeyUploadForbidden
    case destructiveCommandForbidden(UInt16)
    case commandNotAllowedInStage(UInt16, V20BleProbeStage)
    case protocolVersionUnsupported(Int)
    case malformedFrame(String)
    case rsaDecryptFailed(String)
    case sessionVerificationFailed(String)
    case replayOrAuthFailed
    case handshakeRefused(status: UInt8)
    case e2eeDecryptFailed(String)
    case deletionConfirmationRequired
    case unsyncedDeletionRiskNotAcknowledged

    public var description: String {
        switch self {
        case .unboundDeviceRefused(let state):
            return "安全拦截：目标设备当前绑定态为 \(state.label)（非 bindCode=1 已绑定态），禁止发起路径 A 复用握手，已安全中止。"
        case .publicKeyUploadForbidden:
            return "安全拦截：硬件返回 0xFE11（要求写入/覆盖用户公钥），本工具硬禁止写入公钥或覆盖既有绑定，已立即断开。"
        case .destructiveCommandForbidden(let cmd):
            return String(format: "安全拦截：硬禁止发送破坏性/写状态指令 cmd=0x%04X (%u)。", cmd, cmd)
        case .commandNotAllowedInStage(let cmd, let stage):
            return String(format: "安全拦截：当前阶段 --stage %@ 不允许发送指令 cmd=0x%04X (%u)。", stage.rawValue, cmd, cmd)
        case .protocolVersionUnsupported(let v):
            return "安全拦截：设备协议版本 V\(v) 不受本 V20 探针支持，已立即断开。"
        case .malformedFrame(let msg):
            return "协议帧格式异常：\(msg)"
        case .rsaDecryptFailed(let msg):
            return "RSA PKCS#1 v1.5 解密失败：\(msg)"
        case .sessionVerificationFailed(let msg):
            return "V20 会话密钥校验失败：\(msg)"
        case .replayOrAuthFailed:
            return "ChaCha20-Poly1305 鉴权失败或收到重放序号包。"
        case .handshakeRefused(let status):
            return "设备拒绝业务握手（HandShakeRsp status=\(status)；1=bindToken 不匹配，2=录音中，3=设备拒绝，4=SSN 失败，255=非配对态）。"
        case .e2eeDecryptFailed(let msg):
            return "PLAUD.AI E2EE 录音解密失败：\(msg)"
        case .deletionConfirmationRequired:
            return "安全拦截：单条删除机身录音必须经过用户显式二次确认。"
        case .unsyncedDeletionRiskNotAcknowledged:
            return "安全拦截：该录音尚未同步到本地，必须明确确认不可恢复风险后才允许删除机身文件。"
        }
    }
}

public enum V20BleCommand {
    public static let handshake: UInt16 = 1
    public static let getSsn: UInt16 = 2
    public static let getState: UInt16 = 3
    public static let getStorage: UInt16 = 6
    public static let getBattery: UInt16 = 9
    public static let event: UInt16 = 19
    public static let getFileList: UInt16 = 26
    public static let syncFileStart: UInt16 = 28
    public static let syncFileTail: UInt16 = 29
    public static let syncFileStop: UInt16 = 29
    public static let syncFileStopRsp: UInt16 = 30

    // Explicitly tracked forbidden destructive commands (NEVER allowed in read/sync paths)
    public static let depair: UInt16 = 5
    public static let resetPassword: UInt16 = 7
    public static let deleteFileReq: UInt16 = 30
    public static let deleteFileRsp: UInt16 = 31
    public static let clearAllFiles: UInt16 = 104
    public static let resetFindMy: UInt16 = 128

    // Pre-handshake opcodes (raw, no 0x01 prefix)
    public static let preHandshakeSnSign: UInt16 = 0xFE10
    public static let preHandshakeNeedPubKey: UInt16 = 0xFE11
    public static let preHandshakeSecret: UInt16 = 0xFE12
    public static let preHandshakeForceClear: UInt16 = 0xFE20
    public static let eccStartV30: UInt16 = 0xFE30
}

public enum V20BleCommandGuard {
    /// Commands permanently forbidden for all general / automatic sync paths.
    /// Single-file deletion (`cmd 30`) is ONLY exposed via `ConfirmedSingleFileDeletion` + `V20WireCodec.encodeConfirmedDeleteFile`.
    /// `depair (5)`, `resetPassword (7)`, `clearAllFiles (104)`, `resetFindMy (128)`, `0xFE11`, `0xFE20`, `0xFE30` have NO encoder at all.
    public static let forbiddenDestructiveCommands: Set<UInt16> = [
        V20BleCommand.depair,
        V20BleCommand.resetPassword,
        V20BleCommand.deleteFileReq,
        V20BleCommand.deleteFileRsp,
        V20BleCommand.clearAllFiles,
        V20BleCommand.resetFindMy,
        V20BleCommand.preHandshakeNeedPubKey,
        V20BleCommand.preHandshakeSecret,
        V20BleCommand.preHandshakeForceClear,
        V20BleCommand.eccStartV30,
        20, 21, 22, 23, // recording start/pause/resume/stop
        4, 8, 107       // clock write, settings write, rename
    ]

    public static let handshakeListAllowedCommands: Set<UInt16> = [
        V20BleCommand.handshake,
        V20BleCommand.getState,
        V20BleCommand.getStorage,
        V20BleCommand.getBattery,
        V20BleCommand.event,
        V20BleCommand.getFileList
    ]

    public static let pullOneAllowedCommands: Set<UInt16> = handshakeListAllowedCommands.union([
        V20BleCommand.syncFileStart,
        V20BleCommand.syncFileStop
    ])

    /// Path A requires an already-bound device (`bindCode == 1`) so we never overwrite or re-bind flash keys.
    public static func validateBindState(_ state: PlaudBindState) throws {
        guard state == .bound else {
            throw V20BleSafetyError.unboundDeviceRefused(state)
        }
    }

    /// Outbound pre-handshake ONLY allows `0xFE10` (SN signature). Sending `0xFE12` (public key upload)
    /// or `0xFE20` (force clear lock) is strictly forbidden.
    public static func validateOutboundPreHandshake(cmd: UInt16) throws {
        if cmd == V20BleCommand.preHandshakeNeedPubKey || cmd == V20BleCommand.preHandshakeSecret {
            throw V20BleSafetyError.publicKeyUploadForbidden
        }
        guard cmd == V20BleCommand.preHandshakeSnSign else {
            throw V20BleSafetyError.destructiveCommandForbidden(cmd)
        }
    }

    /// Inbound pre-handshake ONLY accepts `0xFE12` (session secret encrypted to existing key).
    /// `0xFE11` (requesting public key write) and `0xFE30` (V30 ECC) trigger immediate safe abort.
    public static func validateInboundPreHandshake(cmd: UInt16) throws {
        if cmd == V20BleCommand.preHandshakeNeedPubKey {
            throw V20BleSafetyError.publicKeyUploadForbidden
        }
        if cmd == V20BleCommand.eccStartV30 {
            throw V20BleSafetyError.protocolVersionUnsupported(30)
        }
        guard cmd == V20BleCommand.preHandshakeSecret else {
            throw V20BleSafetyError.malformedFrame(String(format: "意外的预握手响应码 0x%04X", cmd))
        }
    }

    public static func validateOutboundCommand(cmd: UInt16, stage: V20BleProbeStage) throws {
        if forbiddenDestructiveCommands.contains(cmd) {
            throw V20BleSafetyError.destructiveCommandForbidden(cmd)
        }
        let allowed = (stage == .handshakeList) ? handshakeListAllowedCommands : pullOneAllowedCommands
        guard allowed.contains(cmd) else {
            throw V20BleSafetyError.commandNotAllowedInStage(cmd, stage)
        }
    }
}


public struct V20HandshakeResponse: Equatable, Sendable {
    public let status: UInt8
    public let protocolVersion: Int
    public let timezoneHours: Int8
    public let timezoneMinutes: UInt8
    public let channels: Int
    public let supportsWiFi: Bool
    public let noNsAgc: Bool
    public let isOggAudio: Bool
    public let firmwareLabel: String?

    public init(
        status: UInt8,
        protocolVersion: Int,
        timezoneHours: Int8,
        timezoneMinutes: UInt8,
        channels: Int,
        supportsWiFi: Bool,
        noNsAgc: Bool,
        isOggAudio: Bool,
        firmwareLabel: String?
    ) {
        self.status = status
        self.protocolVersion = protocolVersion
        self.timezoneHours = timezoneHours
        self.timezoneMinutes = timezoneMinutes
        self.channels = channels
        self.supportsWiFi = supportsWiFi
        self.noNsAgc = noNsAgc
        self.isOggAudio = isOggAudio
        self.firmwareLabel = firmwareLabel
    }
}

public struct V20BleFileEntry: Equatable, Sendable {
    public let sessionId: UInt32
    public let size: UInt32
    public let scene: UInt8
    public let attribute: UInt8

    public init(sessionId: UInt32, size: UInt32, scene: UInt8, attribute: UInt8) {
        self.sessionId = sessionId
        self.size = size
        self.scene = scene
        self.attribute = attribute
    }
}

public struct V20FileListPage: Equatable, Sendable {
    public let echoedTimestamp: UInt32
    public let totalCount: Int
    public let firstIndex: Int
    public let entries: [V20BleFileEntry]
}

public enum V20SyncDataChunk: Equatable, Sendable {
    case data(sessionId: UInt32, offset: UInt32, payload: Data)
    case endMarker(sessionId: UInt32, code: UInt8)
}

/// Explicit user-confirmed credential required to encode an outbound `cmd 30` (`deleteFile`) frame.
/// Automatic sync paths never construct this type, guaranteeing accidental auto-deletion is impossible.
public struct ConfirmedSingleFileDeletion: Equatable, Sendable {
    public let sessionId: UInt32
    public let fileSize: UInt32
    public let wasSyncedLocally: Bool
    public let acknowledgedUnsyncedRisk: Bool
    public let confirmedAt: Date

    public init(
        sessionId: UInt32,
        fileSize: UInt32,
        wasSyncedLocally: Bool,
        acknowledgedUnsyncedRisk: Bool,
        userConfirmed: Bool,
        confirmedAt: Date = Date()
    ) throws {
        guard userConfirmed else {
            throw V20BleSafetyError.deletionConfirmationRequired
        }
        if !wasSyncedLocally && !acknowledgedUnsyncedRisk {
            throw V20BleSafetyError.unsyncedDeletionRiskNotAcknowledged
        }
        self.sessionId = sessionId
        self.fileSize = fileSize
        self.wasSyncedLocally = wasSyncedLocally
        self.acknowledgedUnsyncedRisk = acknowledgedUnsyncedRisk
        self.confirmedAt = confirmedAt
    }
}

public struct V20DeleteFileResponse: Equatable, Sendable {
    public let sessionId: UInt32?
    public let status: UInt8

    public var succeeded: Bool { status == 0 }

    public var statusDescription: String {
        switch status {
        case 0:
            return "已从 NotePin S 机身删除。"
        case 1:
            return "机身拒绝删除（status=1，文件可能不存在或不可删除）。"
        case 2:
            return "机身正在录音或忙碌（status=2），已拒绝删除。"
        default:
            return "机身删除失败（status=\(status)）。"
        }
    }

    public init(sessionId: UInt32?, status: UInt8) {
        self.sessionId = sessionId
        self.status = status
    }
}

public enum V20WireCodec {
    public static func u16LE(_ v: UInt16) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]
    }

    public static func u32LE(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    public static func readU16LE(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let s = data.startIndex + offset
        return UInt16(data[s]) | (UInt16(data[s + 1]) << 8)
    }

    public static func readU32LE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let s = data.startIndex + offset
        return UInt32(data[s])
            | (UInt32(data[s + 1]) << 8)
            | (UInt32(data[s + 2]) << 16)
            | (UInt32(data[s + 3]) << 24)
    }

    /// Pre-handshake bare chunking: `[cmd u16 LE][total u8][index u8][slice <= 100 B]` (no `0x01` prefix).
    public static func chunkPreHandshake(cmd: UInt16, payload: Data, maxChunkBytes: Int = 100) throws -> [Data] {
        try V20BleCommandGuard.validateOutboundPreHandshake(cmd: cmd)
        guard !payload.isEmpty, maxChunkBytes > 0 else {
            throw V20BleSafetyError.malformedFrame("预握手载荷为空或分片上限非法")
        }
        let total = (payload.count + maxChunkBytes - 1) / maxChunkBytes
        guard total <= 255 else {
            throw V20BleSafetyError.malformedFrame("预握手分片数超出 uint8 上限")
        }
        var chunks: [Data] = []
        chunks.reserveCapacity(total)
        for index in 0..<total {
            let start = payload.startIndex + index * maxChunkBytes
            let end = min(start + maxChunkBytes, payload.endIndex)
            var pkt = Data(u16LE(cmd) + [UInt8(total), UInt8(index)])
            pkt.append(payload[start..<end])
            chunks.append(pkt)
        }
        return chunks
    }

    /// Reassembles device `0xFE12` chunks sorted by byte 3 (`index`), stripping the 4-byte header per chunk.
    public static func reassembleFE12(_ packets: [Data]) throws -> Data {
        guard !packets.isEmpty else {
            throw V20BleSafetyError.malformedFrame("未收到任何 0xFE12 会话密钥分片")
        }
        var byIndex: [Int: Data] = [:]
        var expectedTotal: Int? = nil
        for pkt in packets {
            guard pkt.count >= 4, let cmd = readU16LE(pkt, at: 0) else {
                throw V20BleSafetyError.malformedFrame("0xFE12 分片长度不足 4 字节")
            }
            try V20BleCommandGuard.validateInboundPreHandshake(cmd: cmd)
            let total = Int(pkt[pkt.startIndex + 2])
            let idx = Int(pkt[pkt.startIndex + 3])
            guard total > 0, idx < total else {
                throw V20BleSafetyError.malformedFrame("0xFE12 分片头 total=\(total) index=\(idx) 非法")
            }
            if let exp = expectedTotal, exp != total {
                throw V20BleSafetyError.malformedFrame("0xFE12 分片 total 不一致（\(exp) vs \(total)）")
            }
            expectedTotal = total
            byIndex[idx] = Data(pkt[(pkt.startIndex + 4)..<pkt.endIndex])
        }
        guard let total = expectedTotal, byIndex.count == total else {
            throw V20BleSafetyError.malformedFrame("0xFE12 分片不完整（收到 \(byIndex.count)/\(expectedTotal ?? 0)）")
        }
        var out = Data()
        for idx in 0..<total {
            guard let slice = byIndex[idx] else {
                throw V20BleSafetyError.malformedFrame("0xFE12 缺失分片 index=\(idx)")
            }
            out.append(slice)
        }
        return out
    }

    public static func encodeCommand(_ cmd: UInt16, params: [UInt8] = [], stage: V20BleProbeStage) throws -> Data {
        try V20BleCommandGuard.validateOutboundCommand(cmd: cmd, stage: stage)
        return Data([0x01] + u16LE(cmd) + params)
    }

    public static func encodeHandshake(
        bindToken: String,
        protocolVersion: Int = 20,
        second: Bool
    ) throws -> Data {
        let padded = V20JWTInspector.deriveBindToken(subject: bindToken, protocolVersion: protocolVersion)
        var params: [UInt8] = [0x02, 0x00]
        if protocolVersion >= 3 {
            params.append(second ? 1 : 0)
        }
        params.append(contentsOf: padded.utf8)
        return try encodeCommand(V20BleCommand.handshake, params: params, stage: .handshakeList)
    }

    public static func decodeHandshakeResponse(_ packet: Data) throws -> V20HandshakeResponse {
        guard packet.count >= 7, packet[packet.startIndex] == 0x01,
              readU16LE(packet, at: 1) == V20BleCommand.handshake else {
            throw V20BleSafetyError.malformedFrame("非合法 HandShakeRsp (cmd 1) 响应帧")
        }
        let s = packet.startIndex
        let status = packet[s + 3]
        let pv = Int(readU16LE(packet, at: 4) ?? 0)
        let tzH = Int8(bitPattern: packet[s + 6])
        let tzM = packet.count >= 8 ? packet[s + 7] : 0
        let channels = packet.count >= 9 ? Int(packet[s + 8]) : 1
        let wifi = packet.count >= 10 ? (packet[s + 9] == 1) : false
        let noNsAgc = packet.count >= 11 ? (packet[s + 10] == 1) : false
        let isOgg = packet.count >= 12 ? (packet[s + 11] == 1) : false
        var fw: String? = nil
        if packet.count >= 16 {
            let tail = packet.endIndex - 4
            let typeByte = packet[tail]
            let typeChar = (typeByte >= 0x20 && typeByte <= 0x7E) ? String(UnicodeScalar(typeByte)) : "V"
            let patch = packet[tail + 1]
            let minor = packet[tail + 2]
            let major = packet[tail + 3]
            fw = "\(typeChar)\(major).\(minor).\(patch)"
        }
        return V20HandshakeResponse(
            status: status,
            protocolVersion: pv,
            timezoneHours: tzH,
            timezoneMinutes: tzM,
            channels: max(1, channels),
            supportsWiFi: wifi,
            noNsAgc: noNsAgc,
            isOggAudio: isOgg,
            firmwareLabel: fw
        )
    }

    public static func encodeGetFileList(
        now: UInt32 = UInt32(Date().timeIntervalSince1970),
        startSessionId: UInt32 = 0,
        onlyOne: Bool = false
    ) throws -> Data {
        let params = u32LE(now) + u32LE(startSessionId) + [onlyOne ? 1 : 0]
        return try encodeCommand(V20BleCommand.getFileList, params: params, stage: .handshakeList)
    }

    /// `[0x01][1A 00][ts u32][total u16][firstIndex u16][entries...]`
    /// For `protVersion >= 7`, each entry is 10 bytes: `sessionId(u32) || size(u32) || scene(u8) || attribute(u8)`.
    public static func decodeFileListPage(_ packet: Data, protocolVersion: Int = 20) throws -> V20FileListPage {
        guard packet.count >= 11, packet[packet.startIndex] == 0x01,
              readU16LE(packet, at: 1) == V20BleCommand.getFileList,
              let ts = readU32LE(packet, at: 3),
              let total = readU16LE(packet, at: 7),
              let firstIndex = readU16LE(packet, at: 9) else {
            throw V20BleSafetyError.malformedFrame("非合法 GetFileListRsp (cmd 26) 响应帧")
        }
        let entrySize = protocolVersion == 1 ? 8 : (protocolVersion <= 6 ? 9 : 10)
        var entries: [V20BleFileEntry] = []
        var off = 11
        while off + entrySize <= packet.count {
            guard let sid = readU32LE(packet, at: off),
                  let size = readU32LE(packet, at: off + 4) else { break }
            let scene: UInt8
            let attr: UInt8
            if entrySize == 10 {
                scene = packet[packet.startIndex + off + 8]
                attr = packet[packet.startIndex + off + 9]
            } else if entrySize == 9 {
                scene = 0
                attr = packet[packet.startIndex + off + 8]
            } else {
                scene = 0
                attr = 0
            }
            entries.append(V20BleFileEntry(sessionId: sid, size: size, scene: scene, attribute: attr))
            off += entrySize
        }
        return V20FileListPage(
            echoedTimestamp: ts,
            totalCount: Int(total),
            firstIndex: Int(firstIndex),
            entries: entries
        )
    }

    public static func encodeSyncFileStart(
        sessionId: UInt32,
        startOffset: UInt32,
        endOffset: UInt32
    ) throws -> Data {
        let params = u32LE(sessionId) + u32LE(startOffset) + u32LE(endOffset)
        return try encodeCommand(V20BleCommand.syncFileStart, params: params, stage: .pullOne)
    }

    public static func encodeSyncFileStop() throws -> Data {
        try encodeCommand(V20BleCommand.syncFileStop, params: [], stage: .pullOne)
    }

    public static func decodeSyncFileHead(_ packet: Data) throws -> (sessionId: UInt32, status: UInt8) {
        guard packet.count >= 8, packet[packet.startIndex] == 0x01,
              readU16LE(packet, at: 1) == V20BleCommand.syncFileStart,
              let sid = readU32LE(packet, at: 3) else {
            throw V20BleSafetyError.malformedFrame("非合法 SyncFileHeadRsp (cmd 28) 帧")
        }
        return (sid, packet[packet.startIndex + 7])
    }

    /// Type `0x02` audio data frame (`protVersion >= 7`): `[0x02][sessionId u32][offset u32][len u8][payload]`
    public static func decodeSyncFileData(_ packet: Data, protocolVersion: Int = 20) throws -> V20SyncDataChunk {
        guard packet.count >= 6, packet[packet.startIndex] == 0x02 else {
            throw V20BleSafetyError.malformedFrame("非合法音频数据帧（type != 0x02）")
        }
        let sid: UInt32
        let offPos: Int
        if protocolVersion >= 7 {
            guard packet.count >= 10, let s = readU32LE(packet, at: 1) else {
                throw V20BleSafetyError.malformedFrame("V7+ 数据帧长度不足")
            }
            sid = s
            offPos = 5
        } else {
            sid = 0
            offPos = 1
        }
        guard let offset = readU32LE(packet, at: offPos) else {
            throw V20BleSafetyError.malformedFrame("数据帧缺少 offset")
        }
        let codeOrLen = packet[packet.startIndex + offPos + 4]
        if offset == 0xFFFF_FFFF {
            return .endMarker(sessionId: sid, code: codeOrLen)
        }
        let payloadStart = packet.startIndex + offPos + 5
        let payloadEnd = min(payloadStart + Int(codeOrLen), packet.endIndex)
        return .data(sessionId: sid, offset: offset, payload: Data(packet[payloadStart..<payloadEnd]))
    }

    public static func decodeSyncFileTail(_ packet: Data) throws -> (sessionId: UInt32, crc: UInt16) {
        guard packet.count >= 9, packet[packet.startIndex] == 0x01,
              readU16LE(packet, at: 1) == V20BleCommand.syncFileTail,
              let sid = readU32LE(packet, at: 3),
              let crc = readU16LE(packet, at: 7) else {
            throw V20BleSafetyError.malformedFrame("非合法 SyncFileTailRsp (cmd 29) 帧")
        }
        return (sid, crc)
    }

    /// `[0x01][1E 00][sessionId: u32 LE]` (7 bytes).
    /// Requires a validated `ConfirmedSingleFileDeletion` proof; cannot be called from automatic sync paths.
    public static func encodeConfirmedDeleteFile(_ confirmation: ConfirmedSingleFileDeletion) -> Data {
        Data([0x01] + u16LE(V20BleCommand.deleteFileReq) + u32LE(confirmation.sessionId))
    }

    /// - `protocolVersion >= 7`: `[0x01][1F 00][sessionId: u32 LE][status: u8]` (8 bytes)
    /// - `protocolVersion < 7`:  `[0x01][1F 00][status: u8]` (4 bytes)
    public static func decodeDeleteFileResponse(_ packet: Data, protocolVersion: Int = 20) throws -> V20DeleteFileResponse {
        guard packet.count >= 4, packet[packet.startIndex] == 0x01,
              readU16LE(packet, at: 1) == V20BleCommand.deleteFileRsp else {
            throw V20BleSafetyError.malformedFrame("非合法 SyncRecFileDelRsp (cmd 31) 帧")
        }
        if protocolVersion >= 7 {
            guard packet.count >= 8, let sid = readU32LE(packet, at: 3) else {
                throw V20BleSafetyError.malformedFrame("V7+ SyncRecFileDelRsp (cmd 31) 长度不足 8 字节")
            }
            return V20DeleteFileResponse(sessionId: sid, status: packet[packet.startIndex + 7])
        } else {
            return V20DeleteFileResponse(sessionId: nil, status: packet[packet.startIndex + 3])
        }
    }

    /// `cmd 19` (`event` ACK): `[0x01][13 00][4-byte event id]`
    public static func encodeEventAck(eventHeader: [UInt8]) throws -> Data {
        try encodeCommand(V20BleCommand.event, params: eventHeader, stage: .handshakeList)
    }

    /// CRC-16/CCITT (polynomial 0x1021, initial value 0x0000, big-endian shift; matches `tnt_get_crc`).
    public static func crc16CCITT(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : (crc << 1)
            }
        }
        return crc
    }
}

// MARK: - Protocol V20 Session Cipher (ChaCha20-Poly1305 + Replay Sequence Counter)

public final class V20SessionCipher: @unchecked Sendable {
    private let lock = NSLock()
    private let keyData: Data
    private let key: SymmetricKey
    private let nonce: Data
    private let aad: Data
    private var txSeq: UInt32 = 1
    private var rxSeq: Int64 = -1

    public var currentTxSeq: UInt32 { lock.withLock { txSeq } }
    public var currentRxSeq: Int64 { lock.withLock { rxSeq } }

    public init(key: Data, nonce: Data, aad: Data) throws {
        guard key.count == 32, nonce.count == 12, aad.count == 12 else {
            throw V20BleSafetyError.sessionVerificationFailed("会话密钥材料长度非法（需 key=32, nonce=12, aad=12）")
        }
        self.keyData = key
        self.key = SymmetricKey(data: key)
        self.nonce = nonce
        self.aad = aad
    }

    /// Creates a `V20WiFiSessionCipher` reusing the active BLE `0xFE12` key/nonce/aad and current `txSeq`/`rxSeq`
    /// without exposing raw session key bytes to callers.
    public func makeWiFiCipher(
        wifiUseAES: Bool,
        model: PlaudDeviceModel = .notePinS,
        allowInitialRxSeqResync: Bool = true
    ) throws -> V20WiFiSessionCipher {
        let (curTx, curRx) = lock.withLock { (txSeq, rxSeq) }
        return try V20WiFiSessionCipher(
            key: keyData,
            nonce: nonce,
            aad: aad,
            bleTxSeq: curTx,
            bleRxSeq: curRx,
            wifiUseAES: wifiUseAES,
            model: model,
            allowInitialRxSeqResync: allowInitialRxSeqResync
        )
    }

    /// Decrypts reassembled `0xFE12` RSA-2048 ciphertext using PKCS#1 v1.5 (`RSA/ECB/PKCS1Padding`),
    /// extracts `key[32] || nonce[12] || aad[12]`, and verifies `ChaCha20-Poly1305(plain[56...]) == "PLAUD.AI"`.
    public static func establishFromFE12(ciphertext: Data, privateKey: SecKey) throws -> V20SessionCipher {
        var cfErr: Unmanaged<CFError>?
        guard let plain = SecKeyCreateDecryptedData(privateKey, .rsaEncryptionPKCS1, ciphertext as CFData, &cfErr) as Data? else {
            let reason = cfErr?.takeRetainedValue().localizedDescription ?? "SecKey decrypt error"
            throw V20BleSafetyError.rsaDecryptFailed(reason)
        }
        guard plain.count >= 72 else {
            throw V20BleSafetyError.sessionVerificationFailed("RSA 解密长度不足（实际 \(plain.count) B，预期 >=72 B；可能私钥与机身公钥不匹配）")
        }
        let s = plain.startIndex
        let key = Data(plain[s..<(s + 32)])
        let nonce = Data(plain[(s + 32)..<(s + 44)])
        let aad = Data(plain[(s + 44)..<(s + 56)])
        let verifyBlob = Data(plain[(s + 56)..<plain.endIndex])
        guard verifyBlob.count >= 16 else {
            throw V20BleSafetyError.sessionVerificationFailed("缺少 PLAUD.AI 校验密文段")
        }
        let ct = verifyBlob.prefix(verifyBlob.count - 16)
        let tag = verifyBlob.suffix(16)
        do {
            let box = try ChaChaPoly.SealedBox(nonce: try ChaChaPoly.Nonce(data: nonce), ciphertext: ct, tag: tag)
            let check = try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: aad)
            guard check == Data("PLAUD.AI".utf8) else {
                throw V20BleSafetyError.sessionVerificationFailed("0xFE12 校验明文不等于 PLAUD.AI")
            }
        } catch let e as V20BleSafetyError {
            throw e
        } catch {
            throw V20BleSafetyError.sessionVerificationFailed("0xFE12 ChaCha20-Poly1305 校验失败")
        }
        return try V20SessionCipher(key: key, nonce: nonce, aad: aad)
    }

    public func seal(_ plaintext: Data) throws -> Data {
        let seq = lock.withLock { () -> UInt32 in
            txSeq &+= 1
            return txSeq
        }
        var framed = Data(V20WireCodec.u32LE(seq))
        framed.append(plaintext)
        let box = try ChaChaPoly.seal(
            framed,
            using: key,
            nonce: try ChaChaPoly.Nonce(data: nonce),
            authenticating: aad
        )
        return box.ciphertext + box.tag
    }

    public func open(_ ciphertextWithTag: Data) throws -> Data {
        guard ciphertextWithTag.count >= 16 else {
            throw V20BleSafetyError.replayOrAuthFailed
        }
        let ct = ciphertextWithTag.prefix(ciphertextWithTag.count - 16)
        let tag = ciphertextWithTag.suffix(16)
        let plain: Data
        do {
            let box = try ChaChaPoly.SealedBox(nonce: try ChaChaPoly.Nonce(data: nonce), ciphertext: ct, tag: tag)
            plain = try ChaChaPoly.open(box, using: key, authenticating: aad)
        } catch {
            throw V20BleSafetyError.replayOrAuthFailed
        }
        guard plain.count >= 4, let seqU32 = V20WireCodec.readU32LE(plain, at: 0) else {
            throw V20BleSafetyError.replayOrAuthFailed
        }
        let seq = Int64(seqU32)
        try lock.withLock {
            guard seq > rxSeq else {
                throw V20BleSafetyError.replayOrAuthFailed
            }
            rxSeq = seq
        }
        return Data(plain[(plain.startIndex + 4)..<plain.endIndex])
    }
}

// MARK: - PlaudEncryptHeader (512 B) + E2EE Recording Decryptor + Ogg Opus Packager

public struct V20EncryptHeader: Equatable, Sendable {
    public static let headerSize = 512
    public static let magicBytes = Data("PLAUD.AI".utf8)

    public let version: UInt16
    public let headerSizeValue: UInt16
    public let crc: UInt32
    public let fileType: UInt16
    public let channel: UInt16
    public let encryptType: UInt16
    public let durationSeconds: UInt32
    public let counter: UInt32
    public let nonce: Data
    public let segmentSize: UInt32
    public let keyCipher: Data

    public static func isEncrypted(_ data: Data) -> Bool {
        data.count >= headerSize && data.prefix(8) == magicBytes
    }

    public static func parse(_ data: Data) throws -> V20EncryptHeader {
        guard isEncrypted(data) else {
            throw V20BleSafetyError.e2eeDecryptFailed("文件不含 512 字节 PLAUD.AI 加密头")
        }
        guard let version = V20WireCodec.readU16LE(data, at: 0x008),
              let headerSizeValue = V20WireCodec.readU16LE(data, at: 0x00A),
              let crc = V20WireCodec.readU32LE(data, at: 0x00C),
              let fileType = V20WireCodec.readU16LE(data, at: 0x030),
              let channel = V20WireCodec.readU16LE(data, at: 0x032),
              let encryptType = V20WireCodec.readU16LE(data, at: 0x034),
              let duration = V20WireCodec.readU32LE(data, at: 0x036),
              let counter = V20WireCodec.readU32LE(data, at: 0x080),
              let segment = V20WireCodec.readU32LE(data, at: 0x090) else {
            throw V20BleSafetyError.e2eeDecryptFailed("PLAUD.AI 头部字段读取越界")
        }
        let s = data.startIndex
        let nonce = Data(data[(s + 0x084)..<(s + 0x090)])
        let keyCipher = Data(data[(s + 0x100)..<(s + 0x200)])
        return V20EncryptHeader(
            version: version,
            headerSizeValue: headerSizeValue,
            crc: crc,
            fileType: fileType,
            channel: channel,
            encryptType: encryptType,
            durationSeconds: duration,
            counter: counter,
            nonce: nonce,
            segmentSize: segment,
            keyCipher: keyCipher
        )
    }
}

public struct V20DecryptedAudio: Sendable {
    public let oggData: Data
    public let wasEncrypted: Bool
    public let wasAlreadyOgg: Bool
    public let oggCRCValid: Bool
    public let header: V20EncryptHeader?
    public let bareOpusFrameCount: Int?
}

public enum V20E2EEDecryptor {
    public static func importPrivateKey(pem: String) throws -> SecKey {
        let (pemType, der) = try V20RSAKeyValidator.decodePEM(pem)
        let pkcs1: Data
        if pemType == "RSA PRIVATE KEY" {
            pkcs1 = der
        } else if pemType == "PRIVATE KEY" {
            pkcs1 = try V20RSAKeyValidator.unwrapPKCS8PrivateKey(der)
        } else {
            throw V20BleSafetyError.rsaDecryptFailed("不支持的私钥 PEM 类型：\(pemType)")
        }
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate
        ]
        var cfErr: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attrs as CFDictionary, &cfErr) else {
            throw V20BleSafetyError.rsaDecryptFailed(cfErr?.takeRetainedValue().localizedDescription ?? "SecKey 导入失败")
        }
        return key
    }

    /// Plain RFC 7539 / RFC 8439 ChaCha20 stream cipher (32-byte key, 12-byte nonce, 32-bit block counter).
    public static func chacha20(_ input: Data, key: Data, nonce: Data, counter: UInt32) throws -> Data {
        guard key.count == 32, nonce.count == 12 else {
            throw V20BleSafetyError.e2eeDecryptFailed("ChaCha20 密钥或 Nonce 长度非法")
        }
        func toWords(_ d: Data) -> [UInt32] {
            var out: [UInt32] = []
            out.reserveCapacity(d.count / 4)
            var idx = d.startIndex
            while idx < d.endIndex {
                let w = UInt32(d[idx])
                    | (UInt32(d[idx + 1]) << 8)
                    | (UInt32(d[idx + 2]) << 16)
                    | (UInt32(d[idx + 3]) << 24)
                out.append(w)
                idx += 4
            }
            return out
        }
        @inline(__always) func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }
        @inline(__always) func qr(_ s: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            s[a] = s[a] &+ s[b]; s[d] = rotl(s[d] ^ s[a], 16)
            s[c] = s[c] &+ s[d]; s[b] = rotl(s[b] ^ s[c], 12)
            s[a] = s[a] &+ s[b]; s[d] = rotl(s[d] ^ s[a], 8)
            s[c] = s[c] &+ s[d]; s[b] = rotl(s[b] ^ s[c], 7)
        }

        let kWords = toWords(key)
        let nWords = toWords(nonce)
        let bytes = Array(input)
        var output = [UInt8](repeating: 0, count: bytes.count)
        var blockCounter = counter
        var offset = 0
        var state = [UInt32](repeating: 0, count: 16)
        state[0] = 0x6170_7865
        state[1] = 0x3320_646E
        state[2] = 0x7962_2D32
        state[3] = 0x6B20_6574
        for i in 0..<8 { state[4 + i] = kWords[i] }
        for i in 0..<3 { state[13 + i] = nWords[i] }

        while offset < bytes.count {
            state[12] = blockCounter
            var w = state
            for _ in 0..<10 {
                qr(&w, 0, 4, 8, 12); qr(&w, 1, 5, 9, 13); qr(&w, 2, 6, 10, 14); qr(&w, 3, 7, 11, 15)
                qr(&w, 0, 5, 10, 15); qr(&w, 1, 6, 11, 12); qr(&w, 2, 7, 8, 13); qr(&w, 3, 4, 9, 14)
            }
            let take = min(64, bytes.count - offset)
            for j in 0..<take {
                let word = w[j >> 2] &+ state[j >> 2]
                let ksByte = UInt8((word >> ((j & 3) * 8)) & 0xFF)
                output[offset + j] = bytes[offset + j] ^ ksByte
            }
            offset += take
            blockCounter &+= 1
        }
        return Data(output)
    }

    public static func decryptRecording(
        _ rawData: Data,
        privateKey: SecKey,
        defaultChannels: Int = 1
    ) throws -> V20DecryptedAudio {
        let oggMagic = Data("OggS".utf8)
        guard V20EncryptHeader.isEncrypted(rawData) else {
            if rawData.prefix(4) == oggMagic {
                return V20DecryptedAudio(
                    oggData: rawData,
                    wasEncrypted: false,
                    wasAlreadyOgg: true,
                    oggCRCValid: V20OggOpusPackager.verifyCompleteOgg(rawData),
                    header: nil,
                    bareOpusFrameCount: nil
                )
            }
            let frameBytes = max(1, defaultChannels) * 80
            let wrapped = V20OggOpusPackager.wrap(rawOpus: rawData, frameBytes: frameBytes, channels: UInt8(max(1, defaultChannels)))
            return V20DecryptedAudio(
                oggData: wrapped,
                wasEncrypted: false,
                wasAlreadyOgg: false,
                oggCRCValid: V20OggOpusPackager.verifyCompleteOgg(wrapped),
                header: nil,
                bareOpusFrameCount: rawData.count / frameBytes
            )
        }

        let header = try V20EncryptHeader.parse(rawData)
        guard header.version == 1 else {
            throw V20BleSafetyError.e2eeDecryptFailed("不支持的 PLAUD.AI 加密头版本 v\(header.version)（仅支持 V20 RSA v1）")
        }
        let headerLen = max(V20EncryptHeader.headerSize, Int(header.headerSizeValue))
        guard headerLen <= rawData.count else {
            throw V20BleSafetyError.e2eeDecryptFailed("文件长度小于加密头声明大小（\(rawData.count) < \(headerLen)）")
        }

        var cfErr: Unmanaged<CFError>?
        guard var contentKey = SecKeyCreateDecryptedData(privateKey, .rsaEncryptionPKCS1, header.keyCipher as CFData, &cfErr) as Data? else {
            throw V20BleSafetyError.rsaDecryptFailed(cfErr?.takeRetainedValue().localizedDescription ?? "keyCipher 解密失败")
        }
        if contentKey.count > 32 { contentKey = Data(contentKey.suffix(32)) }
        guard contentKey.count == 32 else {
            throw V20BleSafetyError.e2eeDecryptFailed("解出的内容密钥长度异常（\(contentKey.count) B，预期 32 B）")
        }

        let ciphertext = Data(rawData[(rawData.startIndex + headerLen)..<rawData.endIndex])
        let decrypted: Data
        if header.segmentSize == 0 {
            decrypted = try chacha20(ciphertext, key: contentKey, nonce: header.nonce, counter: header.counter)
        } else {
            let seg = Int(header.segmentSize)
            guard seg > 0, seg <= 4096 else {
                throw V20BleSafetyError.e2eeDecryptFailed("不支持的分段大小 segment=\(seg)")
            }
            var clear = Data(capacity: ciphertext.count)
            var off = ciphertext.startIndex
            while off < ciphertext.endIndex {
                let end = min(off + seg, ciphertext.endIndex)
                clear.append(try chacha20(Data(ciphertext[off..<end]), key: contentKey, nonce: header.nonce, counter: 0))
                off = end
            }
            decrypted = clear
        }

        if decrypted.prefix(4) == oggMagic {
            return V20DecryptedAudio(
                oggData: decrypted,
                wasEncrypted: true,
                wasAlreadyOgg: true,
                oggCRCValid: V20OggOpusPackager.verifyCompleteOgg(decrypted),
                header: header,
                bareOpusFrameCount: nil
            )
        }

        let channels = header.channel > 0 ? Int(header.channel) : max(1, defaultChannels)
        let frameBytes = header.segmentSize > 0 ? Int(header.segmentSize) : channels * 80
        guard looksLikeBareOpusFrames(decrypted, frameBytes: frameBytes) else {
            throw V20BleSafetyError.e2eeDecryptFailed("解密后既非 OggS 亦非有效 16kHz Opus 裸帧（密钥或参数可能不匹配）")
        }
        let wrapped = V20OggOpusPackager.wrap(rawOpus: decrypted, frameBytes: frameBytes, channels: UInt8(channels))
        return V20DecryptedAudio(
            oggData: wrapped,
            wasEncrypted: true,
            wasAlreadyOgg: false,
            oggCRCValid: V20OggOpusPackager.verifyCompleteOgg(wrapped),
            header: header,
            bareOpusFrameCount: decrypted.count / frameBytes
        )
    }

    public static func looksLikeBareOpusFrames(_ data: Data, frameBytes: Int) -> Bool {
        guard frameBytes > 0, data.count >= frameBytes else { return false }
        let bytes = Array(data)
        var nonZero = 0
        var valid = 0
        var i = 0
        while i + frameBytes <= bytes.count {
            let slice = bytes[i..<(i + frameBytes)]
            if slice.contains(where: { $0 != 0 }) {
                nonZero += 1
                // Standard Plaud 16 kHz 20 ms CELT Opus TOC byte: 0xB8 / 0xB9 (mono) or 0xBC / 0xBD (stereo)
                let toc = bytes[i]
                if toc == 0xB8 || toc == 0xB9 || toc == 0xBC || toc == 0xBD {
                    valid += 1
                }
            }
            i += frameBytes
        }
        return nonZero > 0 && (nonZero - valid) < 5
    }
}

public enum V20OggOpusPackager {
    // Ogg CRC-32: polynomial 0x04C11DB7, non-reflected, init 0.
    private static let crcTable: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n) << 24
        for _ in 0..<8 {
            c = (c & 0x8000_0000) != 0 ? (c << 1) ^ 0x04C1_1DB7 : (c << 1)
        }
        return c
    }

    private static func le16(_ v: UInt16) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
    private static func le32(_ v: UInt32) -> Data { Data(V20WireCodec.u32LE(v)) }
    private static func le64(_ v: UInt64) -> Data {
        var x = v.littleEndian
        return withUnsafeBytes(of: &x) { Data($0) }
    }

    private static func buildPage(
        serial: UInt32,
        seq: UInt32,
        granule: UInt64,
        packets: [Data],
        headerType: UInt8
    ) -> Data {
        var lacing: [UInt8] = []
        for p in packets {
            lacing.append(contentsOf: Array(repeating: UInt8(255), count: p.count / 255))
            lacing.append(UInt8(p.count % 255))
        }
        var out = Data("OggS".utf8)
        out.append(contentsOf: [0, headerType])
        out.append(le64(granule))
        out.append(le32(serial))
        out.append(le32(seq))
        out.append(contentsOf: [0, 0, 0, 0, UInt8(lacing.count)])
        out.append(contentsOf: lacing)
        for p in packets { out.append(p) }
        var crc: UInt32 = 0
        for b in out {
            crc = (crc << 8) ^ crcTable[Int(((crc >> 24) ^ UInt32(b)) & 0xFF)]
        }
        out.replaceSubrange(22..<26, with: le32(crc))
        return out
    }

    /// Wraps bare 20 ms CBR Opus frames (default 16 kHz mono, 80 B/frame) into a standard Ogg Opus stream.
    public static func wrap(
        rawOpus: Data,
        frameBytes: Int = 80,
        channels: UInt8 = 1,
        inputRate: UInt32 = 16_000
    ) -> Data {
        let bytes = Array(rawOpus)
        var frames: [Data] = []
        if frameBytes > 0, bytes.count >= frameBytes {
            frames.reserveCapacity(bytes.count / frameBytes)
            var i = 0
            while i + frameBytes <= bytes.count {
                frames.append(Data(bytes[i..<(i + frameBytes)]))
                i += frameBytes
            }
        }
        let serial: UInt32 = 0x504C_4144 // "PLAD"
        var opusHead = Data("OpusHead".utf8)
        opusHead.append(contentsOf: [1, max(1, channels)])
        opusHead.append(le16(312)) // pre-skip
        opusHead.append(le32(inputRate))
        opusHead.append(contentsOf: [0, 0, 0]) // output gain + channel mapping family 0

        let vendor = Data("PlaudPlus".utf8)
        var opusTags = Data("OpusTags".utf8)
        opusTags.append(le32(UInt32(vendor.count)))
        opusTags.append(vendor)
        opusTags.append(le32(0)) // user comment list length

        var out = buildPage(serial: serial, seq: 0, granule: 0, packets: [opusHead], headerType: 0x02)
        out.append(buildPage(serial: serial, seq: 1, granule: 0, packets: [opusTags], headerType: frames.isEmpty ? 0x04 : 0x00))

        var seq: UInt32 = 2
        var granule: UInt64 = 0
        var idx = 0
        while idx < frames.count {
            let chunk = Array(frames[idx..<min(idx + 50, frames.count)])
            granule += 960 * UInt64(chunk.count) // 20 ms at 48 kHz Opus clock
            let isLast = (idx + 50 >= frames.count)
            out.append(buildPage(serial: serial, seq: seq, granule: granule, packets: chunk, headerType: isLast ? 0x04 : 0x00))
            seq += 1
            idx += 50
        }
        return out
    }

    /// Validates that `data` is a contiguous Ogg stream with valid CRC-32 on every page and EOS flag on the final page.
    public static func verifyCompleteOgg(_ data: Data) -> Bool {
        let d = Array(data)
        guard !d.isEmpty else { return false }
        var i = 0
        var lastHeaderType: UInt8 = 0
        while i < d.count {
            guard i + 27 <= d.count,
                  d[i] == 0x4F, d[i + 1] == 0x67, d[i + 2] == 0x67, d[i + 3] == 0x53 else {
                return false
            }
            let segments = Int(d[i + 26])
            guard i + 27 + segments <= d.count else { return false }
            let bodyLen = d[(i + 27)..<(i + 27 + segments)].reduce(0) { $0 + Int($1) }
            let pageLen = 27 + segments + bodyLen
            guard i + pageLen <= d.count else { return false }
            let stored = UInt32(d[i + 22])
                | (UInt32(d[i + 23]) << 8)
                | (UInt32(d[i + 24]) << 16)
                | (UInt32(d[i + 25]) << 24)
            var crc: UInt32 = 0
            for k in i..<(i + pageLen) {
                let byte: UInt8 = (k >= i + 22 && k < i + 26) ? 0 : d[k]
                crc = (crc << 8) ^ crcTable[Int(((crc >> 24) ^ UInt32(byte)) & 0xFF)]
            }
            guard crc == stored else { return false }
            lastHeaderType = d[i + 5]
            i += pageLen
        }
        return (lastHeaderType & 0x04) != 0
    }
}
