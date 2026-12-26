// SPDX-License-Identifier: MPL-2.0
import Foundation
import AVFoundation

// MARK: - Audio Decoding Helper for `.ogg` Playback & Millisecond Seeking

public enum AudioPlaybackError: Error, Equatable, CustomStringConvertible, Sendable {
    case fileNotFound(String)
    case ffmpegNotFound
    case decodeFailed(String)
    case playerInitFailed(String)

    public var description: String {
        switch self {
        case .fileNotFound(let path): return "未找到本地音频文件：\(path)"
        case .ffmpegNotFound: return "未检测到本机 ffmpeg，无法解码 .ogg 音频播放。请通过 brew install ffmpeg 安装。"
        case .decodeFailed(let detail): return "音频解码失败：\(detail)"
        case .playerInitFailed(let detail): return "音频播放器初始化失败：\(detail)"
        }
    }
}

public protocol AudioTranscoding: Sendable {
    func transcodeToPlayableWAV(sourceURL: URL, destinationURL: URL) async throws
}

/// Decodes NotePin S `.ogg` (Ogg Opus) to standard PCM16 `.wav` via local `ffmpeg`
/// so macOS `AVAudioPlayer` can play reliably and perform millisecond-accurate seeking.
public final class FFmpegAudioTranscoder: AudioTranscoding, @unchecked Sendable {
    private let explicitFFmpegPath: String?
    private let fileManager: FileManager

    public init(ffmpegPath: String? = nil, fileManager: FileManager = .default) {
        self.explicitFFmpegPath = ffmpegPath
        self.fileManager = fileManager
    }

    public func locateFFmpeg() -> String? {
        if let explicit = explicitFFmpegPath, fileManager.isExecutableFile(atPath: explicit) {
            return explicit
        }
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
        ]
        for path in candidates where fileManager.isExecutableFile(atPath: path) {
            return path
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/ffmpeg"
                if fileManager.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    public func transcodeToPlayableWAV(sourceURL: URL, destinationURL: URL) async throws {
        guard let ffmpeg = locateFFmpeg() else {
            throw AudioPlaybackError.ffmpegNotFound
        }
        try fileManager.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpeg)
            proc.arguments = [
                "-hide_banner", "-loglevel", "error", "-y",
                "-i", sourceURL.standardizedFileURL.path,
                "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
                "-f", "wav", destinationURL.standardizedFileURL.path,
            ]
            let errPipe = Pipe()
            proc.standardError = errPipe

            proc.terminationHandler = { finished in
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                if finished.terminationStatus == 0 {
                    continuation.resume(returning: ())
                } else {
                    let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "ffmpeg exit \(finished.terminationStatus)"
                    continuation.resume(throwing: AudioPlaybackError.decodeFailed(msg))
                }
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(throwing: AudioPlaybackError.decodeFailed(error.localizedDescription))
            }
        }
    }
}

/// Manages temporary decoded `.wav` cache files for `.ogg` playback and cleans them up on demand.
public final class AudioPlaybackCache: @unchecked Sendable {
    private let lock = NSLock()
    private let cacheDirectory: URL
    private let fileManager: FileManager
    private let transcoder: AudioTranscoding
    private var cachedURLsByKey: [String: URL] = [:]

    public init(
        cacheDirectory: URL? = nil,
        transcoder: AudioTranscoding = FFmpegAudioTranscoder(),
        fileManager: FileManager = .default
    ) {
        self.cacheDirectory = cacheDirectory
            ?? fileManager.temporaryDirectory.appendingPathComponent("plaud-plus-playback-cache", isDirectory: true)
        self.transcoder = transcoder
        self.fileManager = fileManager
    }

    /// Returns a playable URL for `sourceURL` (`.wav`/`.m4a` pass straight through; `.ogg` is
    /// decoded once into a temporary `.wav` keyed by path + size + mtime).
    public func preparePlayableURL(for sourceURL: URL, enhanced: Bool = false) async throws -> URL {
        let src = sourceURL.standardizedFileURL
        guard fileManager.fileExists(atPath: src.path) else {
            throw AudioPlaybackError.fileNotFound(src.path)
        }
        if enhanced {
            let original = try await preparePlayableURL(for: src)
            let enhancedKey = "enhanced|" + original.path
            if let url = lock.withLock({ cachedURLsByKey[enhancedKey] }),
               fileManager.fileExists(atPath: url.path) { return url }
            let dst = cacheDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            do {
                try VoiceEnhancer.render(original, to: dst)
                lock.withLock { cachedURLsByKey[enhancedKey] = dst }
                return dst
            } catch {
                try? fileManager.removeItem(at: dst)
                throw error
            }
        }
        let ext = src.pathExtension.lowercased()
        if ext == "wav" || ext == "m4a" || ext == "mp3" || ext == "aiff" {
            return src
        }

        let attrs = try? fileManager.attributesOfItem(atPath: src.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let mtime = Int(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0))
        let cacheKey = "\(src.path)|\(size)|\(mtime)"

        if let existing = lock.withLock({ cachedURLsByKey[cacheKey] }),
           fileManager.fileExists(atPath: existing.path) {
            return existing
        }

        try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let dst = cacheDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        do {
            try await transcoder.transcodeToPlayableWAV(sourceURL: src, destinationURL: dst)
        } catch {
            try? fileManager.removeItem(at: dst)
            throw error
        }

        lock.withLock {
            cachedURLsByKey[cacheKey] = dst
        }
        return dst
    }

    public func cleanupAll() {
        let dir = cacheDirectory
        lock.withLock {
            cachedURLsByKey.removeAll()
        }
        try? fileManager.removeItem(at: dir)
    }

    public static func clampedSeekTime(_ seconds: TimeInterval, duration: TimeInterval) -> TimeInterval {
        guard duration > 0 else { return 0 }
        return min(max(0, seconds), max(0, duration - 0.02))
    }
}

/// Main-actor observable audio player supporting NotePin S `.ogg` playback, millisecond seeking,
/// and live playback position tracking for transcript segment highlighting.
@MainActor
public final class AudioPlaybackController: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published public private(set) var loadedSourceURL: URL?
    @Published public private(set) var isPreparing: Bool = false
    @Published public private(set) var isPlaying: Bool = false
    @Published public private(set) var currentTime: TimeInterval = 0
    @Published public private(set) var duration: TimeInterval = 0
    @Published public private(set) var errorMessage: String?

    @Published public private(set) var enhanced = false
    private var generation = UUID()
    private let cache: AudioPlaybackCache
    private var player: AVAudioPlayer?
    private var pollTimer: Timer?

    public init(cache: AudioPlaybackCache = AudioPlaybackCache()) {
        self.cache = cache
        super.init()
    }

    public func load(audioURL: URL) async {
        let target = audioURL.standardizedFileURL
        if loadedSourceURL == target, player != nil, !enhanced {
            return
        }
        stop()
        let token = generation
        isPreparing = true
        errorMessage = nil
        do {
            let playableURL = try await cache.preparePlayableURL(for: target)
            guard token == generation else { return }
            let audioPlayer = try AVAudioPlayer(contentsOf: playableURL)
            audioPlayer.delegate = self
            audioPlayer.prepareToPlay()
            self.player = audioPlayer
            self.loadedSourceURL = target
            self.duration = audioPlayer.duration
            self.currentTime = 0
            self.isPreparing = false
        } catch let e as AudioPlaybackError {
            guard token == generation else { return }
            self.errorMessage = e.description
            self.isPreparing = false
        } catch {
            guard token == generation else { return }
            self.errorMessage = AudioPlaybackError.playerInitFailed(error.localizedDescription).description
            self.isPreparing = false
        }
    }

    public func setEnhanced(_ enabled: Bool) async {
        guard !isPreparing, let source = loadedSourceURL, let previous = player, enabled != enhanced else { return }
        let token = generation
        isPreparing = true
        errorMessage = nil
        defer { if generation == token { isPreparing = false } }
        do {
            let url = try await cache.preparePlayableURL(for: source, enhanced: enabled)
            guard token == generation else { return }
            let next = try AVAudioPlayer(contentsOf: url)
            next.delegate = self
            next.prepareToPlay()
            if isPlaying {
                previous.setVolume(0, fadeDuration: 0.04)
                try? await Task.sleep(for: .milliseconds(45))
            }
            guard token == generation else { return }
            let resume = isPlaying
            let position = previous.currentTime
            previous.stop()
            player = next
            next.currentTime = position
            currentTime = position
            enhanced = enabled
            if resume {
                next.volume = 0
                play()
                next.setVolume(1, fadeDuration: 0.06)
            }
        } catch {
            if token == generation { errorMessage = "增强切换失败，保留原播放模式：\(error)" }
        }
    }

    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func play() {
        guard let player else { return }
        if player.play() {
            isPlaying = true
            startPolling()
        }
    }

    public func pause() {
        player?.pause()
        isPlaying = false
        stopPolling()
        if let player {
            currentTime = player.currentTime
        }
    }

    public func seek(to seconds: TimeInterval, autoPlay: Bool = true) {
        guard let player else { return }
        let clamped = AudioPlaybackCache.clampedSeekTime(seconds, duration: player.duration)
        player.currentTime = clamped
        currentTime = clamped
        if autoPlay {
            play()
        }
    }

    public func stop() {
        generation = UUID()
        enhanced = false
        isPreparing = false
        stopPolling()
        player?.stop()
        player = nil
        loadedSourceURL = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    public func cleanupTemporaryFiles() {
        stop()
        cache.cleanupAll()
    }

    public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard self.player === player else { return }
        isPlaying = false
        stopPolling()
        currentTime = duration
    }

    private func startPolling() {
        stopPolling()
        let timer = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                if !player.isPlaying && self.isPlaying {
                    self.isPlaying = false
                    self.stopPolling()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }
}
