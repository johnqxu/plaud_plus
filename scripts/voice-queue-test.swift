// SPDX-License-Identifier: MPL-2.0
// After swift build (single-object SwiftPM builds), run from the repository root.
// swiftc -I .build/debug .build/debug/LinkModel.o Sources/PinLink/TranscriptionController.swift scripts/voice-queue-test.swift -o .build/voice-queue-test && .build/voice-queue-test
import Foundation
import LinkModel

@main struct VoiceQueueTest {
    @MainActor static func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw SpeechBridgeError.invalidOutput("Queue did not make progress in six seconds")
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let suite = "test.queue." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let root = URL(fileURLWithPath: "/tmp/" + suite)
        defer { try? fm.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        for path in ["venv/bin/python", "venv-diarizen/bin/python"] {
            let target = root.appendingPathComponent(path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: target.path, withDestinationPath: "/usr/bin/false")
        }
        let script = root.appendingPathComponent("run.sh")
        let source = #"""
        cd "$PLAUD_SPEECH_ROOT"
        if [ "$1" = refine ]; then
          echo refine >> events
          sleep .5
          exit 0
        fi
        if [ "$1" = voiceprint ]; then echo 'Missing weights' >&2; exit 1; fi
        basename "$2" >> events
        case "$2" in
            *cancel.ogg)
                (trap '' TERM; exec sleep 12) &
                echo $! > leaf
                wait ;;
            *fail.ogg) exit 3 ;;
            *) cp fixture "$8" ;;
        esac
        """#
        try source.write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let doc = TranscriptDocument(sourceAudioPath: "fixture",
            segments: [.init(index: 0, start: 0, end: 5, rawText: "Test")],
            metrics: .init(audioDurationSec: 5), engine: .init(engineId: "g2_diarizen", engineName: "Test"))
        try JSONEncoder().encode(doc).write(to: root.appendingPathComponent("fixture"))
        let c = TranscriptionController(exportDirectory: root, defaults: defaults)
        c.config = SpeechWorkerConfiguration(speechRootPath: root.path, workerScriptPath: script.path,
            autoTranscribeAfterSync: true, enableVoiceprintMatching: false, enableLocalLLMRefinement: true)
        let urls = ["cancel", "skip", "fail", "ok"].map { root.appendingPathComponent($0 + ".ogg") }
        for url in urls { try Data().write(to: url) }
        c.startTranscription(for: urls[0])
        c.handleNewlySyncedRecording(url: urls[1])
        c.startTranscription(for: urls[2])
        c.handleNewlySyncedRecording(url: urls[3])
        c.startTranscription(for: urls[3])
        precondition(c.status(for: urls[3]) == .queued && c.activeRunningCount == 4)
        c.cancelTranscription(for: urls[1])
        let leaf = root.appendingPathComponent("leaf")
        try await waitFor { fm.fileExists(atPath: leaf.path) }
        let pid = Int32(try String(contentsOf: leaf, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        c.cancelTranscription(for: urls[0])
        try await waitFor { c.refining.contains(urls[3].path) }
        precondition(c.cachedTranscript(for: urls[3]) != nil)
        do {
            _ = try await c.renameSpeaker(for: urls[3], speakerId: "SPEAKER_01", newName: "Failed", enrollVoiceprint: true)
            fatalError("registration must fail")
        } catch { precondition(c.cachedTranscript(for: urls[3])?.segments.first?.speakerName == nil) }
        _ = try await c.renameSpeaker(for: urls[3], speakerId: "SPEAKER_01", newName: "Edited", enrollVoiceprint: false)
        try await waitFor { c.activeRunningCount == 0 && kill(pid, 0) != 0 }
        let events = try String(contentsOf: root.appendingPathComponent("events"), encoding: .utf8)
        precondition(events == "cancel.ogg\nfail.ogg\nok.ogg\nrefine\n")
        guard case .failed = c.status(for: urls[2]) else { fatalError("failure lost") }
        precondition(c.cachedTranscript(for: urls[3])?.segments.first?.speakerName == "Edited")
        print("PASS FIFO, deduplication, queued/active cancellation, child cleanup, failure recovery, early result, failed enrollment and edit preservation")
    }
}
