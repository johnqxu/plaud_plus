// SPDX-License-Identifier: MPL-2.0
import Foundation

public struct GattCharacteristicSummary: Equatable, Identifiable, Sendable {
    public let uuid: String
    public let properties: [String]

    public var id: String { uuid }

    public init(uuid: String, properties: [String]) {
        self.uuid = uuid.uppercased()
        self.properties = properties
    }

    public var label: String {
        properties.isEmpty ? uuid : "\(uuid) [\(properties.joined(separator: ", "))]"
    }
}

public enum GattInspectionStage: Equatable, Sendable {
    case idle
    case discoveringServices
    case discoveringCharacteristics
    case ready
    case failed(String)

    public var label: String {
        switch self {
        case .idle: "待检查"
        case .discoveringServices: "正在发现 GATT 服务…"
        case .discoveringCharacteristics: "正在发现特征与电量…"
        case .ready: "只读 GATT 检查完成"
        case let .failed(reason): "GATT 检查失败：\(reason)"
        }
    }
}

/// Pure read-only GATT inspection summary for an active BLE connection.
/// Never represents or triggers writes to Plaud's 0x2BB1 control characteristic.
public struct GattInspection: Equatable, Sendable {
    public static let plaudServiceUUID = "1910"
    public static let plaudNotifyUUID = "2BB0"
    public static let plaudWriteUUID = "2BB1"
    public static let batteryServiceUUID = "180F"
    public static let batteryLevelUUID = "2A19"
    public static let findMyServiceUUID = "87290102-3C51-43B1-A1A9-11B9DC38478B"

    public private(set) var stage: GattInspectionStage = .idle
    public private(set) var mtuWriteWithResponse: Int?
    public private(set) var mtuWriteWithoutResponse: Int?
    public private(set) var serviceUUIDs: [String] = []
    public private(set) var plaudCharacteristics: [GattCharacteristicSummary] = []
    public private(set) var batteryLevel: Int?
    public private(set) var hasBatteryService: Bool = false
    public private(set) var hasPlaudService: Bool = false
    public private(set) var hasFindMyService: Bool = false

    public init() {}

    public var hasNotify2BB0: Bool {
        plaudCharacteristics.contains { $0.uuid == Self.plaudNotifyUUID }
    }

    public var hasWrite2BB1: Bool {
        plaudCharacteristics.contains { $0.uuid == Self.plaudWriteUUID }
    }

    public var batteryLabel: String {
        if let batteryLevel { return "\(batteryLevel)%" }
        return hasBatteryService ? "读取中…" : "未提供"
    }

    public var plaudServiceLabel: String {
        if !hasPlaudService {
            return stage == .ready ? "未发现" : "待检查"
        }
        if hasNotify2BB0 && hasWrite2BB1 {
            return "0x1910 (2BB0/2BB1)"
        }
        return "0x1910"
    }

    public mutating func begin(mtuWriteWithResponse: Int? = nil, mtuWriteWithoutResponse: Int? = nil) {
        self = GattInspection()
        self.mtuWriteWithResponse = mtuWriteWithResponse
        self.mtuWriteWithoutResponse = mtuWriteWithoutResponse
        stage = .discoveringServices
    }

    public mutating func recordServices(_ uuids: [String]) {
        let normalized = uuids.map { Self.shortUUID($0) }
        serviceUUIDs = normalized
        hasPlaudService = normalized.contains(Self.plaudServiceUUID)
        hasBatteryService = normalized.contains(Self.batteryServiceUUID)
        hasFindMyService = normalized.contains(Self.findMyServiceUUID)
        stage = (hasPlaudService || hasBatteryService) ? .discoveringCharacteristics : .ready
    }

    public mutating func recordPlaudCharacteristics(_ characteristics: [GattCharacteristicSummary]) {
        plaudCharacteristics = characteristics.map {
            GattCharacteristicSummary(uuid: Self.shortUUID($0.uuid), properties: $0.properties)
        }
    }

    public mutating func recordBatteryData(_ data: Data?) {
        guard let first = data?.first, first <= 100 else { return }
        batteryLevel = Int(first)
    }

    public mutating func markReady() {
        if case .failed = stage { return }
        stage = .ready
    }

    public mutating func fail(_ reason: String) {
        stage = .failed(reason)
    }

    public mutating func reset() {
        self = GattInspection()
    }

    public static func shortUUID(_ raw: String) -> String {
        let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if upper.count == 36, upper.hasPrefix("0000"), upper.hasSuffix("-0000-1000-8000-00805F9B34FB") {
            return String(upper.dropFirst(4).prefix(4))
        }
        return upper
    }
}
