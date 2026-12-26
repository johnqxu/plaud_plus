// SPDX-License-Identifier: MPL-2.0
import Foundation

public enum PlaudDeviceModel: String, Equatable, Sendable {
    case notePinS = "notepins"
    case notePro = "notepro"
    case notePin = "notepin"
    case note = "note"
    case plaudOne = "plaudone"

    public var displayName: String {
        switch self {
        case .notePinS: "Plaud NotePin S"
        case .notePro: "Plaud Note Pro"
        case .notePin: "Plaud NotePin"
        case .note: "Plaud Note"
        case .plaudOne: "Plaud One"
        }
    }

    public static func from(snPrefix: String) -> PlaudDeviceModel? {
        switch snPrefix {
        case "882": .notePinS
        case "881": .notePro
        case "880": .notePin
        case "888": .note
        case "860": .plaudOne
        default: nil
        }
    }
}

public enum PlaudBindState: Equatable, Sendable {
    case unbound
    case bound
    case unknown

    public var label: String {
        switch self {
        case .unbound: "未绑定"
        case .bound: "已绑定"
        case .unknown: "绑定态未知"
        }
    }
}

/// Parsed Plaud/Tinnotech u4 BLE manufacturerData advertisement payload.
/// Keeps the full serial number strictly in memory for local user verification;
/// `description` and `redactedSerialNumber` always redact the serial number.
public struct PlaudAdvertisement: Equatable, Sendable, CustomStringConvertible {
    public static let plaudCompanyID: UInt16 = 0x0FB2
    public static let realtekCompanyID: UInt16 = 0x005D

    public let companyID: UInt16
    public let model: PlaudDeviceModel
    public let projectCode: Int?
    public let firmwareVersion: String?
    public let protocolVersion: Int?
    public let bindState: PlaudBindState
    public let serialNumber: String

    public init(companyID: UInt16, model: PlaudDeviceModel, projectCode: Int?,
                firmwareVersion: String?, protocolVersion: Int?,
                bindState: PlaudBindState, serialNumber: String) {
        self.companyID = companyID
        self.model = model
        self.projectCode = projectCode
        self.firmwareVersion = firmwareVersion
        self.protocolVersion = protocolVersion
        self.bindState = bindState
        self.serialNumber = serialNumber
    }

    public var isPlaudCompanyID: Bool { companyID == Self.plaudCompanyID }
    public var isRealtekCompanyID: Bool { companyID == Self.realtekCompanyID }

    public var companyLabel: String {
        switch companyID {
        case Self.plaudCompanyID: "0x0FB2 · PLAUD Inc."
        case Self.realtekCompanyID: "0x005D · Realtek"
        default: String(format: "0x%04X", companyID)
        }
    }

    public var protocolLabel: String? {
        protocolVersion.map { "Protocol V\($0)" }
    }

    /// Redacted representation safe for logs and diagnostic summaries.
    public var redactedSerialNumber: String {
        let prefix = String(serialNumber.prefix(3))
        let stars = String(repeating: "*", count: max(0, serialNumber.count - prefix.count))
        return "\(prefix)\(stars)（\(serialNumber.count) 位）"
    }

    public var description: String {
        let parts = [
            model.displayName,
            firmwareVersion,
            protocolLabel,
            bindState.label,
            "SN \(redactedSerialNumber)",
            "CID \(companyLabel)"
        ].compactMap { $0 }
        return parts.joined(separator: " · ")
    }

    /// Parses CoreBluetooth `CBAdvertisementDataManufacturerDataKey` bytes according to
    /// the Tinnotech/Plaud `u4` little-endian TLV layout verified on NotePin S and official AAR.
    public static func parse(manufacturerData data: Data?) -> PlaudAdvertisement? {
        guard let data, data.count >= 6 else { return nil }
        let bytes = Array(data)
        let companyID = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        let payload = Array(bytes.dropFirst(2))

        var projectCode: Int?
        var versionType: String?
        var firmwareVersion: String?
        var serialNumber: String?
        var protocolVersion: Int?
        var bindCode: Int?

        if payload.count >= 4 {
            var len = Int(payload[0])
            var pos = 1
            if len > 0, pos + len < payload.count {
                if len == 2 {
                    projectCode = readUIntLE(payload, offset: pos, count: 2)
                    let nextPos = pos + len
                    len = Int(payload[nextPos])
                    pos = nextPos + 1
                }
                if len >= 1, pos + 1 < payload.count {
                    let vtByte = payload[pos]
                    if vtByte >= 0x41 && vtByte <= 0x5A { // uppercase ASCII version prefix e.g. 'V'
                        versionType = String(UnicodeScalar(vtByte))
                    }
                    let verLen = len - 1
                    if pos + 1 + verLen < payload.count {
                        if let vt = versionType, verLen == 3 {
                            // Little-endian [patch, minor, major] verified on NotePin S (07 02 01 -> V1.2.7)
                            let patch = payload[pos + 1]
                            let minor = payload[pos + 2]
                            let major = payload[pos + 3]
                            firmwareVersion = "\(vt)\(major).\(minor).\(patch)"
                        } else if let vt = versionType, verLen > 0, verLen <= 4,
                                  let code = readUIntLE(payload, offset: pos + 1, count: verLen) {
                            firmwareVersion = "\(vt)\(code)"
                        }

                        let snLenPos = pos + 1 + verLen
                        let snLen = Int(payload[snLenPos])
                        let snStart = snLenPos + 1
                        if snLen > 0, snStart + snLen <= payload.count {
                            let snBytes = Array(payload[snStart..<(snStart + snLen)])
                            if snLen >= 10, snBytes.contains(where: { $0 != 0 }) {
                                let ascii = String(bytes: snBytes, encoding: .utf8)?
                                    .filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
                                if let ascii, !ascii.isEmpty {
                                    serialNumber = ascii
                                }
                                let afterSn = snStart + snLen
                                if afterSn + 1 < payload.count, payload[afterSn] == 1 {
                                    bindCode = Int(payload[afterSn + 1])
                                }
                            } else if snLen == 8 {
                                serialNumber = snBytes.map { String(format: "%02X", $0) }.joined()
                                let protOffset = (projectCode == 888 || projectCode == 881) ? 18 : 15
                                if protOffset + 2 <= payload.count {
                                    let pv = readUIntLE(payload, offset: protOffset, count: 2)
                                    if let pv, (1...100).contains(pv) {
                                        protocolVersion = pv
                                    }
                                }
                                if payload.count >= 2, payload[payload.count - 2] == 1 {
                                    bindCode = Int(payload[payload.count - 1])
                                }
                            }
                        }
                    }
                }
            }
        }

        // Strict validation: require recognized 3-digit Plaud SN prefix + 16-char SN length.
        guard let sn = serialNumber, sn.count == 16 else { return nil }
        let prefix = String(sn.prefix(3))
        guard let model = PlaudDeviceModel.from(snPrefix: prefix) else { return nil }
        // Require either Realtek (0x005D) or PLAUD (0x0FB2) Company ID to prevent accidental false positives.
        guard companyID == Self.realtekCompanyID || companyID == Self.plaudCompanyID else { return nil }

        let resolvedProject = Int(prefix) ?? projectCode
        let bindState: PlaudBindState = switch bindCode {
        case 0: .unbound
        case 1: .bound
        default: .unknown
        }

        return PlaudAdvertisement(
            companyID: companyID,
            model: model,
            projectCode: resolvedProject,
            firmwareVersion: firmwareVersion,
            protocolVersion: protocolVersion,
            bindState: bindState,
            serialNumber: sn
        )
    }

    private static func readUIntLE(_ data: [UInt8], offset: Int, count: Int) -> Int? {
        guard offset >= 0, count > 0, count <= 4, offset + count <= data.count else { return nil }
        var val = 0
        for i in 0..<count {
            val |= Int(data[offset + i]) << (8 * i)
        }
        return val
    }
}
