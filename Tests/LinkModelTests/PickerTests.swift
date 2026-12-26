// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import LinkModel

@Test func ordinaryScanIncludesEveryDiscoveredPeripheralByDefault() {
    var s = Session()
    s.requestScan()
    s.ready()
    for name in ["Example", nil, "NotePin S"] {
        _ = s.discover(id: UUID(), advertised: name, cached: nil, rssi: -121, connectable: false)
    }
    s.finishScan(expired: true)
    #expect(s.devices.count == 3)
    #expect(s.counts.callbacks == 3)
}

@Test func earlyStopIsNotComplete() {
    var s = Session()
    s.requestScan()
    s.ready()
    s.finishScan(expired: false)
    #expect(s.message.contains("未完成"))
    #expect(!s.message.contains("未收到蓝牙发现回调"))
}

@Test func listPreservesAnonymousPositionsAndLatestReadings() {
    var s = Session()
    s.requestScan()
    s.ready()
    let a = UUID(), b = UUID()
    s.discover(id: a, advertised: nil, cached: nil, rssi: 127, connectable: nil)
    s.discover(id: b, advertised: "", cached: nil, rssi: -127, connectable: false)
    s.discover(id: a, advertised: " ", cached: nil, rssi: -120, connectable: true)
    #expect(s.filtered().map(\.name) == ["无名设备 1", "无名设备 2"])
    #expect(s.devices.map(\.signal) == [-120, -127])
    s.discover(id: a, advertised: "A", cached: nil, rssi: -60, connectable: false)
    s.discover(id: a, advertised: "B", cached: nil, rssi: -65, connectable: nil)
    s.finishScan(expired: true)
    #expect(s.filtered().map(\.name) == ["B", "无名设备 2"])
    #expect(s.devices.map(\.availability) == ["可连接性未知", "不可连接"])
    #expect(s.devices.map(\.signal) == [-65, -127])
    #expect(s.counts.callbacks == 5)
    #expect(s.anonymousCount == 1)
    #expect(s.status == .unrecognized)
    s.requestScan()
    s.ready()
    s.discover(id: a, advertised: nil, cached: nil, rssi: 127, connectable: nil)
    #expect(s.filtered().map(\.name) == ["无名设备 1"])
    #expect(s.devices.first?.signal == nil)
}

@Test func noLimitOrImplicitBrandFilterAndStableOrder() {
    var s = Session()
    s.requestScan()
    s.ready()
    let ids = (0..<200).map { _ in UUID() }
    for id in ids {
        s.discover(id: id, advertised: "Same", cached: nil, rssi: -125, connectable: false)
    }
    for id in ids.reversed() {
        s.discover(id: id, advertised: nil, cached: nil, rssi: -98, connectable: false)
    }
    s.finishScan(expired: true)
    #expect(s.counts.callbacks == 400)
    #expect(s.filtered(brandOnly: true).isEmpty)
    #expect(s.filtered(search: "am").count == 200)
    #expect(s.filtered().map(\.id) == ids)
    #expect(s.phase == .idle)
}

@Test func requiresNamedConnectablePeerAndIndependentConfirmation() {
    var s = Session()
    s.requestScan()
    s.ready()
    s.discover(id: UUID(), advertised: nil, cached: nil, rssi: -40, connectable: true)
    s.discover(id: UUID(), advertised: "Example", cached: nil, rssi: -57, connectable: nil)
    s.discover(id: UUID(), advertised: "Example", cached: nil, rssi: -57, connectable: false)
    s.discover(id: UUID(), advertised: "Example", cached: nil, rssi: -57, connectable: true)
    s.finishScan(expired: true)
    for device in s.devices {
        #expect(s.connect(device, ownershipConfirmed: false) == false)
        if device.number < 4 {
            #expect(s.connect(device, ownershipConfirmed: true) == false)
        }
    }
    #expect(s.phase == .idle)
    #expect(s.connect(s.devices[3], ownershipConfirmed: true) == true)
}

@Test func distinguishReadinessAndPartialResultsFromEmptyScan() {
    var s = Session()
    #expect(s.status == .initial)
    s.requestScan()
    #expect(s.status == .waiting)
    s.reset("未就绪")
    #expect(s.status == .unavailable)
    s.requestScan()
    s.ready()
    #expect(s.status == .scanning)
    s.finishScan(expired: true)
    #expect(s.status == .empty)
    s.requestScan()
    s.ready()
    s.discover(id: UUID(), advertised: "Example", cached: nil, rssi: -45, connectable: nil)
    s.finishScan(expired: false)
    #expect(s.status == .partial)
    #expect(s.filtered().count == 1)
}

@Test func nameSearchAgreesWithBrandFilterAcrossSeparatorsAndMissingUpdates() {
    var s = Session()
    s.requestScan()
    s.ready()
    let id = UUID()
    s.discover(id: id, advertised: "Note-Pin S", cached: "P L A U D", rssi: -55, connectable: true)
    s.discover(id: id, advertised: nil, cached: " ", rssi: -54, connectable: true)
    s.finishScan(expired: true)
    #expect(s.devices.first?.advertised == "Note-Pin S")
    #expect(s.devices.first?.systemName == "P L A U D")
    #expect(s.filtered(brandOnly: true).count == 1)
    #expect(s.filtered(search: "NotePin").count == 1)
    #expect(s.filtered(search: "plaud").count == 1)
    #expect(s.filtered(search: "note pin s").count == 1)
    #expect(s.filtered(search: "!!").isEmpty)
}

@Test func companyOnlyMatchesStandardPrefix() {
    #expect(!PlaudCompany.isDeclared(in: nil))
    #expect(!PlaudCompany.isDeclared(in: Data()))
    #expect(!PlaudCompany.isDeclared(in: Data([0xB2])))
    #expect(!PlaudCompany.isDeclared(in: Data([0x0F, 0xB2])))
    #expect(!PlaudCompany.isDeclared(in: Data([0, 0, 0xB2, 0x0F])))
    #expect(PlaudCompany.isDeclared(in: Data([0xB2, 0x0F])))
    #expect(PlaudCompany.isDeclared(in: Data([0xB2, 0x0F, 0, 0])))
}

@Test func companyAloneIsOnlyAClueAndCannotUnlockAnonymousPeer() throws {
    var s = Session()
    let id = UUID()
    s.requestScan()
    s.ready()
    s.discover(id: id, advertised: nil, cached: nil, rssi: -50, connectable: true)
    s.discover(id: id, advertised: nil, cached: nil, rssi: -55, connectable: true, sawPlaudCompany: true)
    s.discover(id: id, advertised: nil, cached: nil, rssi: -60, connectable: true)
    s.discover(id: UUID(), advertised: "Example", cached: nil, rssi: -52, connectable: true)
    s.finishScan(expired: true)
    #expect(s.status == .matched)
    #expect(s.filtered().count == 2)
    #expect(s.filtered(brandOnly: true).count == 1)
    #expect(s.companyCount == 1)
    #expect(s.brandCount == 0)
    #expect(s.filtered(search: "Plaud").isEmpty)
    let peer = try #require(s.filtered(brandOnly: true).first)
    #expect(peer.anonymous && peer.sawPlaudCompany)
    #expect(s.connect(peer, ownershipConfirmed: true) == false)
    s.requestScan()
    s.ready()
    s.discover(id: id, advertised: nil, cached: nil, rssi: -60, connectable: true)
    #expect(s.companyCount == 0)
    #expect(s.filtered(brandOnly: true).isEmpty)
}

@Test func overlappingCluesDoNotDuplicateOrAutoConnect() throws {
    var s = Session()
    s.requestScan()
    s.ready()
    s.discover(id: UUID(), advertised: "Short", cached: "NotePin", rssi: -20,
               connectable: true, sawPlaudCompany: true)
    s.finishScan(expired: true)
    #expect(s.filtered(brandOnly: true).count == 1)
    #expect(s.companyCount == 1)
    #expect(s.brandCount == 1)
    #expect(s.phase == .idle)
    let peer = try #require(s.devices.first)
    #expect(s.connect(peer, ownershipConfirmed: false) == false)
}
