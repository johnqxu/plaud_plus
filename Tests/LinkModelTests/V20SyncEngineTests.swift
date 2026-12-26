// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import LinkModel

// MARK: - Controlled Single-File Delete (cmd 30 / cmd 31) & Permanent Guardrail Tests

@Test func controlledDeleteRequiresExplicitConfirmationAndMatchesExpectedLayout() throws {
    // 1. Without userConfirmed == true -> blocked
    #expect(throws: V20BleSafetyError.deletionConfirmationRequired) {
        _ = try ConfirmedSingleFileDeletion(
            sessionId: 1_609_459_200,
            fileSize: 34_816,
            wasSyncedLocally: true,
            acknowledgedUnsyncedRisk: false,
            userConfirmed: false
        )
    }

    // 2. Unsynced file without acknowledging irreversible risk -> blocked
    #expect(throws: V20BleSafetyError.unsyncedDeletionRiskNotAcknowledged) {
        _ = try ConfirmedSingleFileDeletion(
            sessionId: 1_609_459_200,
            fileSize: 34_816,
            wasSyncedLocally: false,
            acknowledgedUnsyncedRisk: false,
            userConfirmed: true
        )
    }

    // 3. Confirmed synced deletion encodes exact w6 7-byte wire frame: [0x01][1E 00][sessionId u32 LE]
    let proofSynced = try ConfirmedSingleFileDeletion(
        sessionId: 0x6B2E_1234,
        fileSize: 34_816,
        wasSyncedLocally: true,
        acknowledgedUnsyncedRisk: false,
        userConfirmed: true
    )
    let frame = V20WireCodec.encodeConfirmedDeleteFile(proofSynced)
    #expect(frame == Data([0x01, 0x1E, 0x00, 0x34, 0x12, 0x2E, 0x6B]))

    // 4. Unsynced file WITH explicit risk acknowledgment also succeeds
    let proofUnsynced = try ConfirmedSingleFileDeletion(
        sessionId: 0x6B2E_1234,
        fileSize: 34_816,
        wasSyncedLocally: false,
        acknowledgedUnsyncedRisk: true,
        userConfirmed: true
    )
    #expect(V20WireCodec.encodeConfirmedDeleteFile(proofUnsynced) == frame)

    // 5. Decode x6 SyncRecFileDelRsp (cmd 31 = 0x1F 0x00) for V20 (8 bytes) & legacy < v7 (4 bytes)
    let rspOk = try V20WireCodec.decodeDeleteFileResponse(
        Data([0x01, 0x1F, 0x00, 0x34, 0x12, 0x2E, 0x6B, 0x00]),
        protocolVersion: 20
    )
    #expect(rspOk.sessionId == 0x6B2E_1234 && rspOk.status == 0 && rspOk.succeeded)

    let rspBusy = try V20WireCodec.decodeDeleteFileResponse(
        Data([0x01, 0x1F, 0x00, 0x34, 0x12, 0x2E, 0x6B, 0x02]),
        protocolVersion: 20
    )
    #expect(rspBusy.sessionId == 0x6B2E_1234 && rspBusy.status == 2 && !rspBusy.succeeded)

    let rspLegacy = try V20WireCodec.decodeDeleteFileResponse(
        Data([0x01, 0x1F, 0x00, 0x00]),
        protocolVersion: 6
    )
    #expect(rspLegacy.sessionId == nil && rspLegacy.succeeded)

    // Wrong command ID (e.g. 30 instead of 31) rejected
    #expect(throws: V20BleSafetyError.self) {
        _ = try V20WireCodec.decodeDeleteFileResponse(Data([0x01, 0x1E, 0x00, 0, 0, 0, 0, 0]), protocolVersion: 20)
    }

    // 6. Permanent hard-forbidden list still blocks depair (5), resetPassword (7), delete (30/31), clearAll (104), resetFindMy (128)
    for cmd: UInt16 in [
        V20BleCommand.depair,
        V20BleCommand.resetPassword,
        V20BleCommand.deleteFileReq,
        V20BleCommand.deleteFileRsp,
        V20BleCommand.clearAllFiles,
        V20BleCommand.resetFindMy,
        V20BleCommand.preHandshakeNeedPubKey,
        V20BleCommand.preHandshakeForceClear,
        V20BleCommand.eccStartV30
    ] {
        #expect(throws: V20BleSafetyError.destructiveCommandForbidden(cmd)) {
            try V20BleCommandGuard.validateOutboundCommand(cmd: cmd, stage: .handshakeList)
        }
        #expect(throws: V20BleSafetyError.destructiveCommandForbidden(cmd)) {
            try V20BleCommandGuard.validateOutboundCommand(cmd: cmd, stage: .pullOne)
        }
    }
}

// MARK: - Sync State Machine Tests (Recording status=2, Auto-Connect Guard, Multi-File Serial Scheduling)

@Test func syncStateMachineHandlesRecordingActiveUnboundRefusalAndSerialIncrementalQueue() throws {
    var sm = V20SyncStateMachine()
    let targetSN = "8820000000000009"
    let creds = V20CredentialSummary(
        region: .cn,
        resolvedHost: "https://api.plaud.cn",
        deviceModel: .notePinS,
        deviceName: "784894",
        serialPrefix: "882",
        serialLength: 16,
        serialSHA256Hex: V20Redactor.sha256Hex(Data(targetSN.utf8)),
        snSignSHA256Prefix: "aaaaaaaa",
        privateKeySHA256Prefix: "bbbbbbbb",
        privateKeyBits: 2048,
        bindTokenSHA256Prefix: "cccccccc"
    )
    let boundAdv = PlaudAdvertisement(
        companyID: PlaudAdvertisement.realtekCompanyID,
        model: .notePinS,
        projectCode: 882,
        firmwareVersion: "V1.2.7",
        protocolVersion: 20,
        bindState: .bound,
        serialNumber: targetSN
    )
    let unboundAdv = PlaudAdvertisement(
        companyID: PlaudAdvertisement.realtekCompanyID,
        model: .notePinS,
        projectCode: 882,
        firmwareVersion: "V1.2.7",
        protocolVersion: 20,
        bindState: .unbound,
        serialNumber: targetSN
    )
    let boundCandidate = Candidate(id: UUID(), advertised: "784894 - Find My", cached: nil, rssi: -55, connectable: true, plaudAdv: boundAdv)
    let unboundCandidate = Candidate(id: UUID(), advertised: "784894", cached: nil, rssi: -55, connectable: true, plaudAdv: unboundAdv)

    // Auto-connect allows matching bound device, refuses unbound or disabled
    #expect(sm.shouldAutoConnect(candidate: boundCandidate, credentials: creds, autoSyncEnabled: true))
    #expect(!sm.shouldAutoConnect(candidate: boundCandidate, credentials: creds, autoSyncEnabled: false))
    #expect(!sm.shouldAutoConnect(candidate: unboundCandidate, credentials: creds, autoSyncEnabled: true))
    #expect(!sm.shouldAutoConnect(candidate: boundCandidate, credentials: nil, autoSyncEnabled: true))

    // Unbound handshake check is refused cleanly
    let unboundAllowed = sm.validateBindStateForHandshake(.unbound)
    #expect(!unboundAllowed)
    #expect(sm.authPhase == .blockedUnbound(.unbound))
    #expect(sm.autoSyncSuppressedUntilRescan)

    // Fresh scan resets suppression; status=2 (recording active) produces gentle non-interrupting state
    sm.resetOnDisconnect()
    sm.resetForFreshScan()
    let boundAllowed = sm.validateBindStateForHandshake(.bound)
    #expect(boundAllowed)
    let recordingRsp = V20HandshakeResponse(
        status: 2, protocolVersion: 20, timezoneHours: 8, timezoneMinutes: 0,
        channels: 1, supportsWiFi: true, noNsAgc: false, isOggAudio: true, firmwareLabel: "V1.2.7"
    )
    let recordingAccepted = sm.applyHandshakeResponse(recordingRsp)
    #expect(!recordingAccepted)
    #expect(sm.authPhase == .recordingActive)
    #expect(sm.statusMessage.contains("正在录音"))
    #expect(sm.autoSyncSuppressedUntilRescan) // prevents reconnect loop while recording!

    // Authenticated status=0 -> incremental multi-file serial scheduling
    let okRsp = V20HandshakeResponse(
        status: 0, protocolVersion: 20, timezoneHours: 8, timezoneMinutes: 0,
        channels: 1, supportsWiFi: true, noNsAgc: false, isOggAudio: true, firmwareLabel: "V1.2.7"
    )
    let okAccepted = sm.applyHandshakeResponse(okRsp)
    #expect(okAccepted)
    #expect(sm.authPhase.isAuthenticated)

    let f1 = V20BleFileEntry(sessionId: 1_609_459_100, size: 1000, scene: 1, attribute: 0)
    let f2 = V20BleFileEntry(sessionId: 1_609_459_200, size: 2000, scene: 1, attribute: 0)
    let f3 = V20BleFileEntry(sessionId: 1_609_459_300, size: 3000, scene: 2, attribute: 0)
    let unsynced = sm.applyFileList([f1, f2, f3], syncedMap: [f2.sessionId: "plaud_20210101_000000_1609459200.ogg"])

    // Sorted newest-first, f2 already synced -> only f3 and f1 are unsynced
    #expect(sm.deviceFiles.map(\.sessionId) == [f3.sessionId, f2.sessionId, f1.sessionId])
    #expect(unsynced.map(\.sessionId) == [f3.sessionId, f1.sessionId])
    #expect(sm.syncedCount == 1 && sm.unsyncedCount == 2)

    let queued = sm.enqueueAllUnsynced()
    #expect(queued == [f3.sessionId, f1.sessionId])
    #expect(sm.isSyncing)

    // Pop first file (f3), update progress, complete
    let first = sm.popNextToSync()
    #expect(first == f3)
    sm.updateTransferProgress(sessionId: f3.sessionId, receivedBytes: 1500, totalBytes: 3000, bytesPerSecond: 15_000)
    #expect(sm.batchProgress?.currentIndex == 1)
    #expect(sm.batchProgress?.totalCount == 2)
    sm.completeActiveFile(sessionId: f3.sessionId, savedFileName: "plaud_f3.ogg")
    #expect(sm.rowStatuses[f3.sessionId] == .synced(fileName: "plaud_f3.ogg"))

    // Pop second file (f1), complete -> batch finishes, ALL 3 device files still preserved!
    let second = sm.popNextToSync()
    #expect(second == f1)
    sm.completeActiveFile(sessionId: f1.sessionId, savedFileName: "plaud_f1.ogg")
    #expect(!sm.isSyncing)
    #expect(sm.syncedCount == 3 && sm.unsyncedCount == 0)
    #expect(sm.deviceFiles.count == 3)

    // Controlled manual deletion state transition: non-zero status keeps file, status=0 removes it
    let startedDel1 = sm.beginDeleting(sessionId: f1.sessionId)
    #expect(startedDel1)
    sm.finishDeleting(sessionId: f1.sessionId, response: V20DeleteFileResponse(sessionId: f1.sessionId, status: 2), fallbackSyncedFileName: "plaud_f1.ogg")
    #expect(sm.deviceFiles.count == 3)
    #expect(sm.rowStatuses[f1.sessionId] == .synced(fileName: "plaud_f1.ogg"))

    let startedDel2 = sm.beginDeleting(sessionId: f1.sessionId)
    #expect(startedDel2)
    sm.finishDeleting(sessionId: f1.sessionId, response: V20DeleteFileResponse(sessionId: f1.sessionId, status: 0), fallbackSyncedFileName: "plaud_f1.ogg")
    #expect(sm.deviceFiles.count == 2)
    #expect(!sm.deviceFiles.contains(where: { $0.sessionId == f1.sessionId }))
}
