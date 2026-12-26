// SPDX-License-Identifier: MPL-2.0
import Foundation

public enum PlaudCompany {
    // Bluetooth SIG Assigned Numbers, PLAUD Inc. 0x0FB2, uint16 little-endian.
    // Only compare the standard Company Identifier. Never inspect the payload.
    public static func isDeclared(in manufacturerData: Data?) -> Bool {
        manufacturerData?.starts(with: [0xB2, 0x0F]) == true
    }
}

public struct Candidate: Identifiable, Equatable {
    // Core Bluetooth's local key is used only within the current scan.
    public let id: UUID
    public let number: Int
    public private(set) var advertised: String
    public private(set) var systemName: String
    public private(set) var signal: Int?
    public private(set) var connectable: Bool?
    public private(set) var sawPlaudCompany: Bool
    public private(set) var plaudAdv: PlaudAdvertisement?

    public var anonymous: Bool { advertised.isEmpty && systemName.isEmpty }
    public var systemNameOnly: Bool { advertised.isEmpty && !systemName.isEmpty }
    public var matchesTLV: Bool { plaudAdv != nil }
    public var name: String {
        if anonymous { return "无名设备 \(number)" }
        return advertised.isEmpty ? systemName : advertised
    }
    public var canRequestConnection: Bool { (!anonymous || matchesTLV) && connectable == true }
    public var availability: String {
        switch connectable {
        case true: "可连接"
        case false: "不可连接"
        case nil: "可连接性未知"
        }
    }
    fileprivate static func compact(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    public var matchesBrand: Bool {
        [advertised, systemName].contains { value in
            let compact = Self.compact(value)
            return compact.contains("plaud") || compact.contains("notepin")
        }
    }
    public var hasClue: Bool { matchesBrand || sawPlaudCompany || matchesTLV }

    fileprivate static func strongerFirst(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
        if lhs.signal == rhs.signal { return lhs.number < rhs.number }
        return (lhs.signal ?? Int.min) > (rhs.signal ?? Int.min)
    }

    fileprivate func matchesName(_ query: String, compactQuery: String) -> Bool {
        let fields = [name, systemName, plaudAdv?.model.displayName ?? "", plaudAdv?.serialNumber ?? ""]
        return fields.contains { value in
            !value.isEmpty && (value.localizedCaseInsensitiveContains(query) ||
                (!compactQuery.isEmpty && Self.compact(value).contains(compactQuery)))
        }
    }

    fileprivate static func cleaned(_ name: String?) -> String {
        (name ?? "").components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(id: UUID, number: Int = 1, advertised: String?, cached: String?,
                rssi: Int, connectable: Bool?, sawPlaudCompany: Bool = false,
                plaudAdv: PlaudAdvertisement? = nil) {
        self.id = id
        self.number = number
        self.advertised = Self.cleaned(advertised)
        systemName = Self.cleaned(cached)
        signal = (-127...20).contains(rssi) ? rssi : nil
        self.connectable = connectable
        self.sawPlaudCompany = sawPlaudCompany
        self.plaudAdv = plaudAdv
    }

    fileprivate mutating func update(with reading: Candidate) {
        // A later event can omit a previously received name. A nonempty
        // replacement updates the same row, even for two identically named peers.
        if !reading.advertised.isEmpty { advertised = reading.advertised }
        if !reading.systemName.isEmpty { systemName = reading.systemName }
        signal = reading.signal
        connectable = reading.connectable
        sawPlaudCompany = sawPlaudCompany || reading.sawPlaudCompany
        if let adv = reading.plaudAdv { plaudAdv = adv }
    }
}

public enum ScanStatus: Equatable {
    case initial, waiting, scanning, unavailable, partial, empty, unrecognized, matched
}

public struct ScanCounts: Equatable {
    public fileprivate(set) var callbacks = 0
    public fileprivate(set) var withoutAdvertisementName = 0
    public fileprivate(set) var unnamed = 0
}

public enum Phase: Equatable {
    case idle, waiting, scanning
    case connecting(UUID), connected(UUID), closing(UUID, timedOut: Bool)

    public var peer: UUID? {
        switch self {
        case let .connecting(id), let .connected(id), let .closing(id, _): id
        default: nil
        }
    }

    public var label: String {
        switch self {
        case .idle, .waiting, .scanning: "未连接"
        case .connecting: "连接中"
        case .connected: "已连接"
        case .closing(_, true): "超时，正在取消"
        case .closing: "正在断开"
        }
    }
}

public struct Session {
    public static let scanSeconds = 15
    public static let connectSeconds = 12
    public private(set) var phase: Phase = .idle
    public private(set) var devices: [Candidate] = []
    public private(set) var counts = ScanCounts()
    public private(set) var status: ScanStatus = .initial
    private var positions: [UUID: Int] = [:]
    public var brandCount: Int { devices.filter(\.matchesBrand).count }
    public var companyCount: Int { devices.filter(\.sawPlaudCompany).count }
    public var tlvCount: Int { devices.filter(\.matchesTLV).count }
    public var anonymousCount: Int { devices.filter(\.anonymous).count }

    public var connectedDevice: Candidate? {
        guard case let .connected(id) = phase else { return nil }
        return devices.first { $0.id == id }
    }

    public func filtered(search: String = "", brandOnly: Bool = false) -> [Candidate] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let compactQuery = Candidate.compact(query)
        // Keep the discovery array and its UUID -> position map in insertion order.
        let matches = devices.filter {
            (!brandOnly || $0.hasClue) && (query.isEmpty ||
                $0.matchesName(query, compactQuery: compactQuery))
        }
        return matches.sorted(by: Candidate.strongerFirst)
    }

    public func selected(_ id: UUID?, search: String, brandOnly: Bool) -> Candidate? {
        guard let id else { return nil }
        return filtered(search: search, brandOnly: brandOnly).first { $0.id == id }
    }
    public private(set) var message = "点击「开始扫描」检查蓝牙权限。"

    public init() {}

    public mutating func requestScan() {
        guard phase == .idle else { return }
        devices.removeAll()
        counts = ScanCounts()
        positions.removeAll()
        status = .waiting
        phase = .waiting
        message = "等待系统蓝牙就绪，如有提示请决定是否允许访问。"
    }

    public mutating func ready() {
        guard phase == .waiting else { return }
        status = .scanning
        phase = .scanning
        message = "正在扫描附近的蓝牙设备…"
    }

    @discardableResult
    public mutating func discover(id: @autoclosure () -> UUID, advertised: String?, cached: String?,
                                  rssi: Int, connectable: Bool?, sawPlaudCompany: Bool = false,
                                  plaudAdv: PlaudAdvertisement? = nil) -> UUID? {
        guard phase == .scanning else { return nil }
        let key = id()
        let reading = Candidate(id: key, number: devices.count + 1, advertised: advertised,
                                cached: cached, rssi: rssi, connectable: connectable,
                                sawPlaudCompany: sawPlaudCompany, plaudAdv: plaudAdv)
        counts.callbacks += 1
        if reading.advertised.isEmpty { counts.withoutAdvertisementName += 1 }
        if reading.anonymous { counts.unnamed += 1 }
        if let index = positions[key] {
            devices[index].update(with: reading)
        } else {
            positions[key] = devices.count
            devices.append(reading)
        }
        return key
    }

    public mutating func finishScan(expired: Bool) {
        guard phase == .scanning || phase == .waiting else { return }
        let started = phase == .scanning
        phase = .idle
        positions.removeAll()
        if !started {
            status = .initial
            message = "已取消等待，尚未开始扫描。"
        } else if !expired {
            status = .partial
            message = "扫描未完成，已保留停止前的结果。"
        } else if devices.isEmpty {
            status = .empty
            message = "扫描结束（15 秒）。未收到蓝牙发现回调。"
        } else if tlvCount > 0 {
            status = .matched
            message = "已通过 u4 广播 TLV 识别到 \(tlvCount) 台 Plaud 设备。请核对设备标识后连接。"
        } else if brandCount == 0 && companyCount == 0 {
            status = .unrecognized
            message = "本轮未见品牌名、公司编号或 u4 TLV 线索，无法判断 NotePin S 是否在列表中。"
        } else {
            status = .matched
            message = "品牌名和公司编号仅供参考，无法确认型号或归属。"
        }
    }

    public mutating func reset(_ reason: String) {
        phase = .idle
        devices.removeAll()
        counts = ScanCounts()
        positions.removeAll()
        status = .unavailable
        message = reason
    }

    public mutating func connect(_ candidate: Candidate, ownershipConfirmed: Bool) -> Bool {
        guard phase == .idle || phase == .scanning,
              ownershipConfirmed, candidate.canRequestConnection, devices.contains(candidate) else { return false }
        phase = .connecting(candidate.id)
        message = "正在连接，最多等待 \(Self.connectSeconds) 秒。"
        return true
    }

    public mutating func connected(_ id: UUID) -> Bool {
        guard phase == .connecting(id) else { return false }
        phase = .connected(id)
        message = "已建立只读 BLE 连接，正在检查 GATT 服务与电量。录音访问仍未授权，等待 V20 鉴权。"
        return true
    }

    public mutating func close(timedOut: Bool = false) -> UUID? {
        guard let id = phase.peer,
              phase == .connecting(id) || (!timedOut && phase == .connected(id)) else { return nil }
        phase = .closing(id, timedOut: timedOut)
        message = timedOut ? "连接超时，正在取消请求。" : "正在结束本应用的连接…"
        return id
    }

    public mutating func ended(_ id: UUID, error: String? = nil) {
        guard phase.peer == id else { return }
        switch phase {
        case .closing(_, true): message = "连接超时，已取消。请靠近设备后重试。"
        case .closing: message = "已断开或取消连接。"
        case .connecting: message = "连接失败。" + (error ?? "请重新扫描。")
        default: message = "连接已断开。" + (error ?? "")
        }
        phase = .idle
    }
}
