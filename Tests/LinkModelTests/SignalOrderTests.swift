// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import LinkModel

private func scanningSession() -> Session {
    var session = Session()
    session.requestScan()
    session.ready()
    return session
}

@Test func signalOrderKeepsTiesAndUnknownsStable() {
    var session = scanningSession()
    for signal in [127, -75, -35, -128, -35, -127, 20, 21, 0, -75] {
        session.discover(id: UUID(), advertised: nil, cached: nil, rssi: signal, connectable: nil)
    }
    let order = [7, 9, 3, 5, 2, 10, 6, 1, 4, 8]
    #expect(session.filtered().map(\.number) == order)
    #expect(session.filtered().map(\.signal) == [20, 0, -35, -35, -75, -75, -127, nil, nil, nil])
    session.finishScan(expired: true)
    #expect(session.filtered().map(\.number) == order)
    #expect(session.anonymousCount == order.count)
    #expect(session.devices.map(\.number) == Array(1...order.count))
}

@Test func signalOrderAppliesToSearchCluesAndEarlyStop() {
    var session = scanningSession()
    session.discover(id: UUID(), advertised: "NotePin", cached: "Test", rssi: 127, connectable: true)
    session.discover(id: UUID(), advertised: "Test", cached: nil, rssi: -45, connectable: false)
    session.discover(id: UUID(), advertised: "Test", cached: nil, rssi: -70, connectable: nil, sawPlaudCompany: true)
    session.discover(id: UUID(), advertised: "Plaud Test", cached: nil, rssi: -50, connectable: true)
    session.discover(id: UUID(), advertised: nil, cached: nil, rssi: -30, connectable: false, sawPlaudCompany: true)
    for _ in 0..<2 {
        #expect(session.filtered().map(\.number) == [5, 2, 4, 3, 1])
        #expect(session.filtered(search: "Test").map(\.number) == [2, 4, 3, 1])
        #expect(session.filtered(brandOnly: true).map(\.number) == [5, 4, 3, 1])
        #expect(session.filtered(search: "test", brandOnly: true).map(\.number) == [4, 3, 1])
        session.finishScan(expired: false)
    }
    #expect(session.status == .partial)
}

@Test func signalOrderFollowsIdentityAcrossSnapshotAndFinalReorder() throws {
    var live = scanningSession()
    let a = UUID(), b = UUID()
    live.discover(id: a, advertised: "Same", cached: nil, rssi: -75, connectable: true)
    live.discover(id: b, advertised: "Same", cached: nil, rssi: -35, connectable: true)
    let snapshot = live
    let original = try #require(snapshot.filtered().first)
    #expect(original.id == b)
    live.discover(id: a, advertised: nil, cached: nil, rssi: -10, connectable: true)
    live.discover(id: b, advertised: nil, cached: nil, rssi: 127, connectable: true)
    #expect(snapshot.filtered().map(\.id) == [b, a])
    #expect(live.filtered().map(\.id) == [a, b])
    #expect(live.selected(original.id, search: "same", brandOnly: false)?.signal == nil)
    #expect(live.selected(original.id, search: "", brandOnly: true) == nil)
    live.discover(id: b, advertised: nil, cached: nil, rssi: -10, connectable: true)
    live.finishScan(expired: false)
    #expect(live.filtered().map(\.id) == [a, b])
    let current = try #require(live.selected(original.id, search: "", brandOnly: false))
    #expect(current.id == b)
    #expect(current.signal == -10)
    #expect(live.phase == .idle)
    #expect(live.connect(original, ownershipConfirmed: true) == false)
    #expect(live.connect(current, ownershipConfirmed: false) == false)
    #expect(live.connect(current, ownershipConfirmed: true) == true)
    #expect(live.phase == .connecting(b))
}

@Test func signalOrderDoesNotSubstituteHiddenOrUnavailableSelection() throws {
    var s = scanningSession()
    let a = UUID(), b = UUID()
    s.discover(id: a, advertised: "Test", cached: nil, rssi: -30, connectable: true)
    s.discover(id: b, advertised: "Test", cached: nil, rssi: -55, connectable: true)
    let selected = try #require(s.filtered(search: "Test").first)
    s.discover(id: a, advertised: "Other", cached: nil, rssi: 127, connectable: false)
    s.finishScan(expired: true)
    #expect(s.filtered(search: "Test").map(\.id) == [b])
    #expect(s.selected(selected.id, search: "Test", brandOnly: false) == nil)
    #expect(s.selected(selected.id, search: "", brandOnly: false)?.canRequestConnection == false)
    #expect(s.connect(selected, ownershipConfirmed: true) == false)
    s.requestScan()
    #expect(s.selected(selected.id, search: "", brandOnly: false) == nil)
}
