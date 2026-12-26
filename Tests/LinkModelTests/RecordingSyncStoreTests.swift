// SPDX-License-Identifier: MPL-2.0
import Foundation
import Security
import Testing
import LinkModel

private func makeSyncTestRSAKeyPair() throws -> (priv: SecKey, pub: SecKey) {
    let attrs: [CFString: Any] = [
        kSecAttrKeyType: kSecAttrKeyTypeRSA,
        kSecAttrKeySizeInBits: 2048
    ]
    var err: Unmanaged<CFError>?
    guard let priv = SecKeyCreateRandomKey(attrs as CFDictionary, &err),
          let pub = SecKeyCopyPublicKey(priv) else {
        throw V20BleSafetyError.rsaDecryptFailed("test rsa failed")
    }
    return (priv, pub)
}

private func makeEncryptedOggFixture(pub: SecKey, frameCount: Int = 15) throws -> Data {
    var bareOpus = Data(capacity: frameCount * 80)
    for idx in 0..<frameCount {
        var f = Data(repeating: UInt8((idx + 3) & 0x7F), count: 80)
        f[0] = 0xB8
        bareOpus.append(f)
    }
    let ogg = V20OggOpusPackager.wrap(rawOpus: bareOpus, frameBytes: 80, channels: 1)

    let contentKey = Data((0..<32).map { UInt8(($0 * 17 + 3) & 0xFF) })
    let nonce = Data((0..<12).map { UInt8(($0 * 3 + 9) & 0xFF) })
    var err: Unmanaged<CFError>?
    guard let keyCipher = SecKeyCreateEncryptedData(pub, .rsaEncryptionPKCS1, contentKey as CFData, &err) as Data? else {
        throw V20BleSafetyError.rsaDecryptFailed("encrypt failed")
    }

    var hdr = Data(repeating: 0, count: 512)
    hdr.replaceSubrange(0..<8, with: Data("PLAUD.AI".utf8))
    hdr.replaceSubrange(0x008..<0x00A, with: V20WireCodec.u16LE(1))
    hdr.replaceSubrange(0x00A..<0x00C, with: V20WireCodec.u16LE(512))
    hdr.replaceSubrange(0x032..<0x034, with: V20WireCodec.u16LE(1))
    hdr.replaceSubrange(0x084..<0x090, with: nonce)
    hdr.replaceSubrange(0x100..<0x200, with: keyCipher)
    let body = try V20E2EEDecryptor.chacha20(ogg, key: contentKey, nonce: nonce, counter: 0)
    return hdr + body
}

// MARK: - sessionId Filename Generation & Fallback Tests

@Test func generatesTimestampedOggFilenameAndFallsBackGracefullyForInvalidEpochs() {
    let utc = TimeZone(secondsFromGMT: 0)!
    // 2021-01-01 00:00:00 UTC = 1609459200
    let validSessionId: UInt32 = 1_609_459_200
    #expect(V20RecordingNaming.isPlausibleEpochSeconds(validSessionId))
    #expect(V20RecordingNaming.suggestedFilename(for: validSessionId, timeZone: utc) == "plaud_20210101_000000_1609459200.ogg")
    #expect(V20RecordingNaming.displayTimestamp(for: validSessionId, timeZone: utc) == "2021-01-01 00:00:00")

    let shanghai = TimeZone(secondsFromGMT: 8 * 3600)!
    #expect(V20RecordingNaming.suggestedFilename(for: validSessionId, timeZone: shanghai) == "plaud_20210101_080000_1609459200.ogg")

    // Out-of-range timestamps fall back cleanly
    for bad: UInt32 in [0, 42, 1_000_000, 4_200_000_000] {
        #expect(!V20RecordingNaming.isPlausibleEpochSeconds(bad))
        #expect(V20RecordingNaming.suggestedFilename(for: bad, timeZone: utc) == "plaud_\(bad).ogg")
        #expect(V20RecordingNaming.displayTimestamp(for: bad, timeZone: utc) == "会话 #\(bad)")
    }
}

// MARK: - Incremental Deduplication, Disk Reconciliation & Atomic Write Tests

@Test func syncStoreDeduplicatesReconcilesDeletedFilesAndLeavesNoDirtyFilesOnAtomicFailure() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("plaud-plus-sync-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let suiteName = "plaudplus.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = RecordingSyncStore(exportDirectory: tempDir, defaults: defaults)
    let (priv, pub) = try makeSyncTestRSAKeyPair()
    let encBlob = try makeEncryptedOggFixture(pub: pub)

    let entry1 = V20BleFileEntry(sessionId: 1_609_459_200, size: UInt32(encBlob.count), scene: 1, attribute: 0)
    let entry2 = V20BleFileEntry(sessionId: 1_609_459_500, size: UInt32(encBlob.count), scene: 2, attribute: 0)

    // 1. Simulated failure before atomic commit MUST leave zero .ogg or .part files
    struct SimulatedDiskCrash: Error {}
    #expect(throws: RecordingSyncStoreError.self) {
        try store.saveDecryptedRecording(
            entry: entry1,
            rawEncryptedAudio: encBlob,
            privateKey: priv,
            timeZone: TimeZone(secondsFromGMT: 0)!,
            beforeCommitHook: { tempURL in
                #expect(FileManager.default.fileExists(atPath: tempURL.path))
                throw SimulatedDiskCrash()
            }
        )
    }
    let filesAfterCrash = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []
    #expect(filesAfterCrash.isEmpty)
    #expect(!store.isSynced(sessionId: entry1.sessionId))

    // 2. Truncated download rejected with zero files written
    #expect(throws: RecordingSyncStoreError.incompleteDownload(expected: encBlob.count, actual: 100)) {
        try store.saveDecryptedRecording(entry: entry1, rawEncryptedAudio: encBlob.prefix(100), privateKey: priv)
    }
    #expect(!store.isSynced(sessionId: entry1.sessionId))

    // 3. Normal atomic save writes valid .ogg & updates index without secrets
    let rec1 = try store.saveDecryptedRecording(
        entry: entry1,
        rawEncryptedAudio: encBlob,
        privateKey: priv,
        timeZone: TimeZone(secondsFromGMT: 0)!
    )
    #expect(rec1.fileName == "plaud_20210101_000000_1609459200.ogg")
    #expect(store.isSynced(sessionId: entry1.sessionId))
    let savedURL = try #require(store.syncedFileURL(for: entry1.sessionId))
    let savedOgg = try Data(contentsOf: savedURL)
    #expect(savedOgg.prefix(4) == Data("OggS".utf8))
    #expect(V20OggOpusPackager.verifyCompleteOgg(savedOgg))

    // Incremental filter returns ONLY entry2
    let remaining = store.unsyncedEntries(from: [entry1, entry2])
    #expect(remaining == [entry2])

    // Reloading store from disk remembers entry1
    let reloadedStore = RecordingSyncStore(exportDirectory: tempDir, defaults: defaults)
    #expect(reloadedStore.isSynced(sessionId: entry1.sessionId))

    // 4. If user deletes local .ogg file, store marks it unsynced so it can be re-synced
    try FileManager.default.removeItem(at: savedURL)
    #expect(!reloadedStore.isSynced(sessionId: entry1.sessionId))
    #expect(reloadedStore.unsyncedEntries(from: [entry1, entry2]) == [entry1, entry2])
}
