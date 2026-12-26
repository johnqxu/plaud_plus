// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import LinkModel

@Test func parsesRealtekNotePinSHexTLVAndRedactsLogs() throws {
    // Synthetic u4 payload matching live NotePin S structure:
    // 0x005D (LE: 5D 00) + len=4 'V' 07 02 01 (V1.2.7) + len=8 16-hex SN (882...) + 44 + protV=20 (14 00) + tail + 01 01 (bound)
    let raw = Data([
        0x5D, 0x00,
        0x04, 0x56, 0x07, 0x02, 0x01,
        0x08, 0x88, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
        0x44, 0x14, 0x00, 0x04, 0x01, 0x02, 0x03, 0x04,
        0x01, 0x01
    ])

    let adv = try #require(PlaudAdvertisement.parse(manufacturerData: raw))
    #expect(adv.companyID == 0x005D)
    #expect(adv.isRealtekCompanyID)
    #expect(!adv.isPlaudCompanyID)
    #expect(adv.model == .notePinS)
    #expect(adv.projectCode == 882)
    #expect(adv.firmwareVersion == "V1.2.7")
    #expect(adv.protocolVersion == 20)
    #expect(adv.protocolLabel == "Protocol V20")
    #expect(adv.bindState == .bound)
    #expect(adv.serialNumber == "8820000000000001")
    #expect(adv.redactedSerialNumber == "882*************（16 位）")
    #expect(!adv.description.contains("8820000000000001"))
    #expect(adv.description.contains("882*************"))
}

@Test func parsesPlaudCompanyAsciiTLVAndUnboundState() throws {
    var raw = Data([0xB2, 0x0F, 0x02, 0x72, 0x03, 0x03, 0x56, 0x78, 0x00, 0x10])
    raw.append(contentsOf: "8820000000000099".utf8)
    raw.append(contentsOf: [0x01, 0x00])

    let adv = try #require(PlaudAdvertisement.parse(manufacturerData: raw))
    #expect(adv.companyID == 0x0FB2)
    #expect(adv.isPlaudCompanyID)
    #expect(adv.model == .notePinS)
    #expect(adv.firmwareVersion == "V120")
    #expect(adv.bindState == .unbound)
    #expect(adv.serialNumber == "8820000000000099")
}

@Test func ignoresNonPlaudAndMalformedManufacturerData() {
    // Apple Find My / Continuity packet (0x004C)
    let apple = Data([0x4C, 0x00, 0x12, 0x19, 0x20, 0xA5, 0xE7, 0x71, 0x57, 0x27, 0x0A, 0x21])
    #expect(PlaudAdvertisement.parse(manufacturerData: apple) == nil)
    // Short / empty
    #expect(PlaudAdvertisement.parse(manufacturerData: nil) == nil)
    #expect(PlaudAdvertisement.parse(manufacturerData: Data([0x5D, 0x00, 0x04])) == nil)
    // Realtek 0x005D but unknown SN prefix 999
    let nonPlaudRealtek = Data([
        0x5D, 0x00,
        0x04, 0x56, 0x07, 0x02, 0x01,
        0x08, 0x99, 0x90, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
        0x44, 0x14, 0x00, 0x04, 0x01, 0x02, 0x03, 0x04,
        0x01, 0x01
    ])
    #expect(PlaudAdvertisement.parse(manufacturerData: nonPlaudRealtek) == nil)
}

@Test func sessionKeepsAllDevicesSortedByRSSIAndSurfacesNotePinSClue() throws {
    let advData = Data([
        0x5D, 0x00,
        0x04, 0x56, 0x07, 0x02, 0x01,
        0x08, 0x88, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02,
        0x44, 0x14, 0x00, 0x04, 0x01, 0x02, 0x03, 0x04,
        0x01, 0x01
    ])
    let adv = try #require(PlaudAdvertisement.parse(manufacturerData: advData))

    var s = Session()
    s.requestScan()
    s.ready()
    let otherStrong = UUID()
    let notePin = UUID()
    let otherWeak = UUID()
    s.discover(id: otherWeak, advertised: "Speaker", cached: nil, rssi: -80, connectable: true)
    s.discover(id: notePin, advertised: nil, cached: nil, rssi: -54, connectable: true, plaudAdv: adv)
    // Scan response updates localName to Find My style name
    s.discover(id: notePin, advertised: "784894 - Find My", cached: nil, rssi: -54, connectable: true)
    s.discover(id: otherStrong, advertised: "Keyboard", cached: nil, rssi: -40, connectable: true)
    s.finishScan(expired: true)

    // Default list keeps ALL devices sorted by RSSI descending
    #expect(s.filtered().map(\.id) == [otherStrong, notePin, otherWeak])
    #expect(s.tlvCount == 1)
    #expect(s.status == .matched)

    // Clues filter and model/SN search find NotePin S even when localName lacks "Plaud"
    #expect(s.filtered(brandOnly: true).map(\.id) == [notePin])
    #expect(s.filtered(search: "NotePin S").map(\.id) == [notePin])
    #expect(s.filtered(search: "882").map(\.id) == [notePin])

    let found = try #require(s.filtered(brandOnly: true).first)
    #expect(found.plaudAdv == adv)
    #expect(found.canRequestConnection)
    #expect(s.connect(found, ownershipConfirmed: true) == true)
    #expect(s.connected(notePin) == true)
    #expect(s.connectedDevice?.id == notePin)
}

@Test func gattInspectionTracksReadOnlyServicesAndBatteryLevel() {
    var gatt = GattInspection()
    #expect(gatt.stage == .idle)

    gatt.begin(mtuWriteWithResponse: 512, mtuWriteWithoutResponse: 20)
    #expect(gatt.stage == .discoveringServices)

    gatt.recordServices([
        "87290102-3C51-43B1-A1A9-11B9DC38478B",
        "00001804-0000-1000-8000-00805F9B34FB",
        "00001910-0000-1000-8000-00805F9B34FB",
        "0000180F-0000-1000-8000-00805F9B34FB"
    ])
    #expect(gatt.stage == .discoveringCharacteristics)
    #expect(gatt.hasPlaudService)
    #expect(gatt.hasBatteryService)
    #expect(gatt.hasFindMyService)
    #expect(gatt.serviceUUIDs == ["87290102-3C51-43B1-A1A9-11B9DC38478B", "1804", "1910", "180F"])

    gatt.recordPlaudCharacteristics([
        GattCharacteristicSummary(uuid: "B001", properties: ["read"]),
        GattCharacteristicSummary(uuid: "00002BB1-0000-1000-8000-00805F9B34FB", properties: ["writeNoResp", "write"]),
        GattCharacteristicSummary(uuid: "00002BB0-0000-1000-8000-00805F9B34FB", properties: ["notify"]),
        GattCharacteristicSummary(uuid: "B004", properties: ["indicate"])
    ])
    #expect(gatt.hasNotify2BB0)
    #expect(gatt.hasWrite2BB1)
    #expect(gatt.plaudServiceLabel == "0x1910 (2BB0/2BB1)")

    gatt.recordBatteryData(Data([0x5A]))
    #expect(gatt.batteryLevel == 90)
    #expect(gatt.batteryLabel == "90%")

    // Invalid >100 battery reading is ignored
    gatt.recordBatteryData(Data([0xFF]))
    #expect(gatt.batteryLevel == 90)

    gatt.markReady()
    #expect(gatt.stage == .ready)

    gatt.reset()
    #expect(gatt.stage == .idle)
    #expect(gatt.batteryLevel == nil)
    #expect(gatt.serviceUUIDs.isEmpty)
}
