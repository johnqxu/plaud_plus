// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import Testing
import LinkModel
@testable import PinLink

private struct UnexpectedKeychain: KeychainStorage {
    func read(service: String, account: String) throws -> Data? {
        Issue.record("Local startup must not read Keychain")
        return nil
    }
    func write(_ data: Data, service: String, account: String) throws { Issue.record("Unexpected write") }
    func delete(service: String, account: String) throws { Issue.record("Unexpected delete") }
}

@MainActor @Test func noTransportStartsInLocalWorkspace() throws {
    let suite = "local-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    let ble = Bluetooth(
        credentialStore: V20CredentialStore(storage: UnexpectedKeychain()),
        credentialImporter: V20CredentialImporter(fernetKey: nil),
        recordingStore: RecordingSyncStore(exportDirectory: folder, defaults: defaults)
    )
    #expect(ble.mode == .localRecordings)
    #expect(ble.session.phase == .idle)
    #expect(ble.radio == nil)
}

// Only use temporary folders, generated audio and an isolated defaults domain.
@MainActor @Test(.enabled(if: FFmpegAudioTranscoder().locateFFmpeg() != nil))
func localPlaybackWithoutAccountOrSpeechModels() async throws {
    let suite = "playback-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    let folder = root.appendingPathComponent("recordings")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    let url = folder.appendingPathComponent("tone.ogg")
    let generator = Process()
    generator.executableURL = URL(fileURLWithPath: try #require(FFmpegAudioTranscoder().locateFFmpeg()))
    generator.arguments = ["-loglevel", "error", "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
                           "-c:a", "libopus", url.path]
    try generator.run()
    generator.waitUntilExit()
    try #require(generator.terminationStatus == 0)
    let original = try Data(contentsOf: url)

    let config = SpeechWorkerConfiguration(speechRootPath: root.appendingPathComponent("missing").path)
    defaults.set(try JSONEncoder().encode(config), forKey: TranscriptionController.configDefaultsKey)
    let ble = Bluetooth(
        credentialStore: V20CredentialStore(storage: UnexpectedKeychain()),
        credentialImporter: V20CredentialImporter(fernetKey: "malformed"),
        recordingStore: RecordingSyncStore(exportDirectory: root, defaults: defaults, loadIndexOnInit: false)
    )
    let tr = TranscriptionController(exportDirectory: root, deferLocalAccess: !ble.canImportCredentials, defaults: defaults)
    defer { tr.shutdown() }
    ble.onExportDirectoryChanged = { tr.updateExportDirectory($0) }
    let host = NSHostingView(rootView: ContentView(ble: ble, transcription: tr))
    #expect(host.fittingSize.width > 0)
    #expect(ble.mode == .localRecordings)
    #expect(!tr.hasOpenFolder && !tr.didCheckStorage)
    ble.selectExportDirectory(folder)
    #expect(tr.localRecordings.map(\.fileName) == ["tone.ogg"])
    #expect(!tr.didCheckStorage)
    #expect(tr.localRecordings.first?.cachedTranscript == nil)
    tr.startTranscription(for: url)
    #expect(tr.bannerError != nil)
    #expect(tr.activeRunningCount == 0)
    await tr.playback.load(audioURL: url)
    try #require(tr.playback.duration > 1.9)
    tr.playback.seek(to: 1, autoPlay: false)
    await tr.playback.setEnhanced(true)
    #expect(tr.playback.enhanced)
    #expect(tr.playback.errorMessage == nil)
    #expect(!tr.playback.isPlaying)
    #expect(try Data(contentsOf: url) == original)
    #expect(ble.radio == nil)
}
