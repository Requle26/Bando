import Accelerate
import CoreAudio
import Foundation

final class AudioSpectrumAnalyzer {
    private static let bandEdges: [Double] = [
        30, 60, 100, 150, 220, 320, 460, 650, 900, 1_300, 1_800, 2_600, 3_800, 4_550, 5_500, 8_500, 12_000, 18_000,
    ]
    static let barCount = bandEdges.count - 1

    private static let logSize: vDSP_Length = 12
    private static let fftSize = 1 << Int(logSize)

    private let hop: Int
    private let setup: FFTSetup
    private let bands: [Range<Int>]
    private let window: [Float]
    private var samples = [Float](repeating: 0, count: 2 * fftSize)
    private var real = [Float](repeating: 0, count: fftSize / 2)
    private var imaginary = [Float](repeating: 0, count: fftSize / 2)
    private var bufferedFrames = 0
    private var channelCount = 0

    init?(sampleRate: Double) {
        guard sampleRate.isFinite, sampleRate > 0,
              let setup = vDSP_create_fftsetup(Self.logSize, FFTRadix(kFFTRadix2)) else { return nil }
        self.setup = setup
        // Analyze approximately one window per 120 Hz frame at the device sample rate.
        hop = Int(min(Double(Self.fftSize), max(1, (sampleRate / 120).rounded())))
        let binWidth = sampleRate / Double(Self.fftSize)
        let edges = Self.bandEdges.map { frequency in
            Int(max(1, min(Double(Self.fftSize / 2), ceil(frequency / binWidth))))
        }
        bands = zip(edges, edges.dropFirst()).map { $0..<$1 }

        var window = [Float](repeating: 0, count: Self.fftSize)
        vDSP_hann_window(&window, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
        self.window = window
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    func consume(_ input: UnsafePointer<AudioBufferList>) -> SIMD32<Float>? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        var left: ChannelInput?
        var right: ChannelInput?
        for buffer in buffers {
            let stride = Int(buffer.mNumberChannels)
            guard let data = buffer.mData, stride > 0 else { continue }
            let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride / stride
            guard frames > 0 else { continue }
            let first = ChannelInput(samples: data.assumingMemoryBound(to: Float.self), stride: stride, frames: frames)
            if left == nil {
                left = first
                if stride > 1 {
                    right = ChannelInput(samples: first.samples + 1, stride: stride, frames: frames)
                }
            } else {
                right = first
            }
            if right != nil { break }
        }
        guard let left else { return nil }
        let channels = right == nil ? 1 : 2
        if channelCount != channels {
            channelCount = channels
            bufferedFrames = 0
        }

        let frameCount = min(left.frames, right?.frames ?? left.frames)
        let size = Self.fftSize
        var offset = 0
        var latest: SIMD32<Float>?
        while offset < frameCount {
            let destination = bufferedFrames
            let count = min(frameCount - offset, size - destination)
            samples.withUnsafeMutableBufferPointer { storage in
                let base = storage.baseAddress!
                left.copy(from: offset, count: count, to: base + destination)
                right?.copy(from: offset, count: count, to: base + size + destination)
            }
            offset += count
            bufferedFrames += count
            if bufferedFrames == size {
                // Only the newest completed window is published per audio callback.
                if frameCount - offset < hop { latest = measureBands() }
                // Keep the same frequency resolution while refreshing more often.
                bufferedFrames = size - hop
                let bytes = bufferedFrames * MemoryLayout<Float>.stride
                samples.withUnsafeMutableBufferPointer { storage in
                    let base = storage.baseAddress!
                    memmove(base, base + hop, bytes)
                    if channels == 2 {
                        memmove(base + size, base + size + hop, bytes)
                    }
                }
            }
        }
        return latest
    }

    private func measureBands() -> SIMD32<Float> {
        let size = Self.fftSize
        var power = SIMD32<Float>.zero
        for channel in 0..<channelCount {
            let base = channel * size
            // Apply the window directly into the even and odd inputs of the real FFT.
            samples.withUnsafeBufferPointer { input in
                window.withUnsafeBufferPointer { weights in
                    let source = input.baseAddress! + base
                    let hann = weights.baseAddress!
                    let count = vDSP_Length(size / 2)
                    vDSP_vmul(source, 2, hann, 2, &real, 1, count)
                    vDSP_vmul(source + 1, 2, hann + 1, 2, &imaginary, 1, count)
                }
            }
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, Self.logSize, FFTDirection(FFT_FORWARD))
                    for (bar, bins) in bands.enumerated() where !bins.isEmpty {
                        var re: Float = 0, im: Float = 0
                        let count = vDSP_Length(bins.count)
                        vDSP_svesq(split.realp + bins.lowerBound, 1, &re, count)
                        vDSP_svesq(split.imagp + bins.lowerBound, 1, &im, count)
                        power[bar] += re + im
                    }
                }
            }
        }

        // Sum power per channel so out-of-phase stereo audio still registers.
        let scale = 1 / Float(size * size * channelCount)
        for bar in bands.indices {
            let decibels = 10 * log10(max(power[bar] * scale, 0.000001))
            power[bar] = min(1, max(0, (decibels + 60) / 54))
        }
        return power
    }

    private struct ChannelInput {
        let samples: UnsafePointer<Float>
        let stride: Int
        let frames: Int

        func copy(from offset: Int, count: Int, to target: UnsafeMutablePointer<Float>) {
            let start = samples + offset * stride
            if stride == 1 {
                target.update(from: start, count: count)
                return
            }
            for frame in 0..<count {
                target[frame] = start[frame * stride]
            }
        }
    }
}
