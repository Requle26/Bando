// swiftc Sources/Bando/AudioSpectrumAnalyzer.swift Tests/AudioSpectrumTests.swift -o .build/audio-tests && .build/audio-tests
import CoreAudio
import Foundation

@main
struct AudioSpectrumTests {
    static func main() {
        for rate in [44_100, 48_000, 96_000] {
            let analyzer = AudioSpectrumAnalyzer(sampleRate: Double(rate))!
            let hop = Int((Double(rate) / 120).rounded())
            let tone = (0..<4096).map { Float(sin(2 * Double.pi * 440 * Double($0) / Double(rate))) }

            // Changing channel count starts a new window. Inverted channels must not cancel out.
            let mono = push(tone, channels: 1, to: analyzer)!
            let stereo = push(tone.flatMap { [$0, -$0] }, channels: 2, to: analyzer)!
            precondition(mono[5] == mono.max() && mono[5] > 0.8)
            for bar in 0..<AudioSpectrumAnalyzer.barCount {
                precondition(abs(mono[bar] - stereo[bar]) < 0.00001)
            }
            let silence = [Float](repeating: 0, count: 2 * (hop - 1))
            for _ in 0..<120 {
                precondition(push(silence, channels: 2, to: analyzer) == nil)
                precondition(push([0, 0], channels: 2, to: analyzer) != nil)
            }
            precondition(push(tone.map { _ in 0 }, channels: 1, to: analyzer) == .zero)
        }
        print("Audio spectrum checks passed")
    }

    private static func push(_ samples: [Float], channels: UInt32, to analyzer: AudioSpectrumAnalyzer) -> SIMD32<Float>? {
        samples.withUnsafeBytes { bytes in
            let buffer = AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(bytes.count),
                                     mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress))
            var input = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
            return analyzer.consume(&input)
        }
    }
}
