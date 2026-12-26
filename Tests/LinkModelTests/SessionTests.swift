// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import LinkModel

private func makeDevice(_ name: String? = "PLAUD NotePin S", id: UUID = UUID(), cached: String? = nil,
                        signal: Int = -59, available: Bool = true) -> Candidate? {
    Candidate(id: id, advertised: name, cached: cached, rssi: signal, connectable: available)
}

@Test func namesAndSignal() {
    #expect(makeDevice("Note-Pin S")?.matchesBrand == true)
    #expect(makeDevice("pLaUd-1234")?.matchesBrand == true)
    #expect(makeDevice("Short", cached: "PLAUD")?.matchesBrand == true)
    #expect(makeDevice("Headphones", cached: "Other")?.matchesBrand == false)
    #expect(makeDevice(nil, cached: "NotePin", signal: 127)?.signal == nil)
    #expect(makeDevice(nil)?.anonymous == true)
}

private func scanning() -> Session {
    var s = Session()
    s.requestScan()
    s.ready()
    return s
}

private extension Session {
    mutating func found(_ device: Candidate) {
        _ = discover(id: device.id, advertised: device.name, cached: nil,
                     rssi: device.signal ?? 127, connectable: device.connectable)
    }
}

@Test func discoveryDoesNotConnect() throws {
    var s = scanning()
    let peer = try #require(makeDevice())
    let updated = try #require(makeDevice(id: peer.id, signal: -48))
    s.found(peer)
    s.found(updated)
    #expect(s.devices == [updated])
    #expect(s.phase == .scanning)
    s.finishScan(expired: true)
    s.found(peer)
    #expect(s.devices == [updated])
    #expect(s.phase == .idle)
    #expect(s.connect(peer, ownershipConfirmed: true) == false)
    #expect(s.connect(updated, ownershipConfirmed: true) == true)
}

@Test func preventsInvalidConnections() throws {
    var s = scanning()
    let unavailable = try #require(makeDevice(available: false))
    let unknown = try #require(makeDevice())
    s.found(unavailable)
    #expect(s.connect(unavailable, ownershipConfirmed: true) == false)
    #expect(s.connect(unknown, ownershipConfirmed: true) == false)
    s.found(unknown)
    s.reset("蓝牙已关闭")
    #expect(s.devices.isEmpty)
    #expect(s.connect(unknown, ownershipConfirmed: true) == false)
    #expect(s.connected(unknown.id) == false)
}

@Test func noScanAfterWaitCancelled() {
    var s = Session()
    s.requestScan()
    s.finishScan(expired: false)
    s.ready()
    #expect(s.phase == .idle)
}

@Test func timeoutRejectsLateSuccess() throws {
    var s = scanning()
    let peer = try #require(makeDevice())
    s.found(peer)
    #expect(s.connect(peer, ownershipConfirmed: true) == true)
    #expect(s.close(timedOut: true) == peer.id)
    #expect(s.connected(peer.id) == false)
    #expect(s.connect(peer, ownershipConfirmed: true) == false)
    s.ended(peer.id)
    #expect(s.phase == .idle)
    #expect(s.message.contains("超时"))
}

@Test func userCancelsBeforeConnection() throws {
    var s = scanning()
    let peer = try #require(makeDevice())
    s.found(peer)
    #expect(s.connect(peer, ownershipConfirmed: true) == true)
    #expect(s.close() == peer.id)
    #expect(s.connected(peer.id) == false)
    s.ended(peer.id)
    #expect(s.phase == .idle)
}

@Test func successfulBLEOnly() throws {
    var s = scanning()
    let peer = try #require(makeDevice())
    s.found(peer)
    #expect(s.connect(peer, ownershipConfirmed: true) == true)
    #expect(s.connected(UUID()) == false)
    #expect(s.phase == .connecting(peer.id))
    #expect(s.connected(peer.id) == true)
    #expect(s.message.contains("录音访问仍未授权"))
    #expect(s.close(timedOut: true) == nil)
    s.ended(UUID())
    #expect(s.phase == .connected(peer.id))
    #expect(s.close() == peer.id)
    s.ended(peer.id)
    #expect(s.phase == .idle)
}

@Test func connectionFailureAndDrop() throws {
    var s = scanning()
    let peer = try #require(makeDevice())
    s.found(peer)
    #expect(s.connect(peer, ownershipConfirmed: true) == true)
    s.ended(peer.id, error: "测试错误")
    #expect(s.message.contains("测试错误"))
    #expect(s.connect(peer, ownershipConfirmed: true) == true)
    #expect(s.connected(peer.id) == true)
    s.ended(peer.id)
    #expect(s.phase == .idle)
    #expect(s.message.contains("断开"))
}

@Test func matchingSystemNameIsNotMasked() {
    var s = scanning()
    s.discover(id: UUID(), advertised: "Short", cached: "NotePin S", rssi: -80, connectable: true)
    #expect(s.filtered(search: "note").first?.name == "Short")
    #expect(s.filtered(search: "SHORT").first?.systemName == "NotePin S")
    #expect(s.filtered(brandOnly: true).count == 1)
    #expect(s.filtered(search: "other", brandOnly: true).isEmpty)
    #expect(s.filtered().count == 1)
}

@Test func noDiscoveryCallbacksAreReportedSeparately() {
    var s = scanning()
    s.finishScan(expired: true)
    #expect(s.message.contains("未收到蓝牙发现回调"))
}

@Test func delayedNameAndDuplicateCallbacks() throws {
    var s = scanning()
    let id = UUID()
    _ = s.discover(id: id, advertised: "  ", cached: nil, rssi: -40, connectable: true)
    #expect(s.anonymousCount == 1)
    #expect(s.counts.unnamed == 1)
    _ = s.discover(id: id, advertised: nil, cached: "NotePin S", rssi: -45, connectable: false)
    #expect(s.devices.first?.systemNameOnly == true)
    _ = s.discover(id: id, advertised: "PLAUD", cached: "Short", rssi: -49, connectable: true)
    _ = s.discover(id: id, advertised: nil, cached: nil, rssi: -52, connectable: true)
    #expect(s.devices.count == 1)
    #expect(s.devices.first?.name == "PLAUD")
    #expect(s.devices.first?.systemNameOnly == false)
    #expect(s.counts.callbacks == 4)
    #expect(s.counts.withoutAdvertisementName == 3)
    #expect(s.counts.unnamed == 2)
    s.finishScan(expired: true)
    #expect(s.status == .matched)
    #expect(s.phase == .idle)
}

@Test func identifiersOnlyDuringScanAndFreshRound() {
    var s = scanning()
    var idReads = 0
    func readID() -> UUID { idReads += 1; return UUID() }
    _ = s.discover(id: readID(), advertised: "Other", cached: "Different", rssi: -1, connectable: true)
    _ = s.discover(id: readID(), advertised: nil, cached: nil, rssi: -2, connectable: true)
    s.finishScan(expired: false)
    _ = s.discover(id: readID(), advertised: "PLAUD", cached: nil, rssi: -50, connectable: true)
    #expect(idReads == 2)
    #expect(s.counts.callbacks == 2)
    #expect(s.counts.unnamed == 1)
    #expect(s.devices.count == 2)
    #expect(s.status == .partial)
    s.requestScan()
    #expect(s.devices.isEmpty)
    #expect(s.counts.callbacks == 0)
    #expect(s.counts.unnamed == 0)
    s.finishScan(expired: false)
    #expect(!s.message.contains("回调"))
}

@Test func onlyAnonymousAndAdapterReset() {
    var s = scanning()
    _ = s.discover(id: UUID(), advertised: "\0", cached: " \n", rssi: -1, connectable: true)
    s.finishScan(expired: true)
    #expect(s.counts.unnamed == 1)
    #expect(s.status == .unrecognized)
    #expect(s.anonymousCount == 1)
    s.reset("蓝牙关闭")
    #expect(s.counts.callbacks == 0)
    #expect(s.message == "蓝牙关闭")
}
