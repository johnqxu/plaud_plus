// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import LinkModel

@Test func enhancementIsGatedLimitedAndKeepsFrames() {
    var processor = VoiceEnhancer()
    func render(_ amplitude: Float) -> [Float] {
        var signal = (0..<16000).map { amplitude * sin(Float($0) * 2 * .pi * 200 / 16000) }
        signal.withUnsafeMutableBufferPointer { processor.process($0) }
        return signal
    }
    let silence = render(0)
    let noise = render(0.0005)
    let weak = render(0.012)
    let loud = render(0.999)
    #expect(silence.allSatisfy { $0 == 0 })
    #expect(noise.max()! <= 0.00051)
    #expect(weak.count == 16000 && weak.suffix(4000).max()! > 0.035)
    #expect(loud.map(abs).max()! <= 0.941)
    #expect(render(0.0005).suffix(4000).max()! <= 0.00051)
}
