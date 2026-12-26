// SPDX-License-Identifier: MPL-2.0
import AVFoundation
import Foundation

/// Playback only, on the mono 16 kHz decode. No lookahead delay or sample insertion.
struct VoiceEnhancer {
    private var gain: Float = 1

    mutating func process(_ samples: UnsafeMutableBufferPointer<Float>) {
        for i in stride(from: 0, to: samples.count, by: 320) {
            let end = min(i + 320, samples.count)
            let energy = samples[i..<end].reduce(Float.zero) { $0 + $1 * $1 }
            let rms = sqrt(energy / Float(end - i))
            // Don't turn room tone into speech. Ramp gradually through the noise floor.
            let gate = min(1, max(0, (rms - 0.002) / 0.006))
            let boost = min(5, max(1, pow(0.085 / max(rms, 0.0001), 0.78)))
            // A broad unity region avoids attenuating ordinary conversation.
            let compression = rms > 0.25 ? max(0.70, sqrt(0.25 / rms)) : 1
            let target = (1 + gate * (boost - 1)) * compression
            let coefficient: Float = target < gain ? 0.014 : 0.0012
            for j in i..<end {
                gain += (target - gain) * coefficient
                let x = samples[j] * gain
                // Soft knee for transients before the envelope has settled.
                if abs(x) > 0.76 {
                    samples[j] = copysign(0.76 + 0.18 * tanh((abs(x) - 0.76) / 0.18), x)
                } else {
                    samples[j] = x
                }
            }
        }
    }

    static func render(_ src: URL, to dst: URL) throws {
        let input = try AVAudioFile(forReading: src)
        let format = input.processingFormat
        guard format.channelCount == 1, format.sampleRate == 16000,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000) else {
            throw AudioPlaybackError.decodeFailed("人声增强需要单声道 16 kHz 回放副本。")
        }
        let output = try AVAudioFile(forWriting: dst, settings: input.fileFormat.settings)
        var processor = VoiceEnhancer()
        while input.framePosition < input.length {
            try Task.checkCancellation()
            try input.read(into: buffer)
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else {
                throw AudioPlaybackError.decodeFailed("回放副本读取不完整。")
            }
            processor.process(.init(start: channel, count: Int(buffer.frameLength)))
            try output.write(from: buffer)
        }
    }
}
