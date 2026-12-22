import CoreAudio
import Foundation
import QuartzCore

final class SystemAudioMeter {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private let lock = NSLock()
    private var levels = SIMD32<Float>.zero
    private var lastSampleTime: CFTimeInterval = 0

    func start() throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "Bando Audio Visualizer"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        do {
            try check(AudioHardwareCreateProcessTap(description, &tap))
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout.size(ofValue: format))
            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format))
            guard format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0 else {
                throw MeterError.unsupportedFormat
            }
            guard let analyzer = AudioSpectrumAnalyzer(sampleRate: format.mSampleRate) else {
                throw MeterError.spectrumUnavailable
            }
            let configuration: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Bando Audio Visualizer",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]],
                kAudioAggregateDeviceTapAutoStartKey: true,
            ]
            try check(AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &device))
            try check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, device, nil) { [weak self] _, input, _, _, _ in
                guard let self, let levels = analyzer.consume(input) else { return }
                self.publish(levels)
            })
            try check(AudioDeviceStart(device, ioProc))
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let ioProc {
            AudioDeviceStop(device, ioProc)
            AudioDeviceDestroyIOProcID(device, ioProc)
            self.ioProc = nil
        }
        if device != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(device)
            device = AudioObjectID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
        lock.lock()
        levels = .zero
        lastSampleTime = 0
        lock.unlock()
    }

    func currentLevels() -> SIMD32<Float> {
        lock.lock()
        defer { lock.unlock() }
        return CACurrentMediaTime() - lastSampleTime < 0.25 ? levels : .zero
    }

    private func publish(_ next: SIMD32<Float>) {
        guard lock.try() else { return }
        levels = next
        lastSampleTime = CACurrentMediaTime()
        lock.unlock()
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw MeterError.coreAudio(status) }
    }

    private enum MeterError: LocalizedError {
        case coreAudio(OSStatus)
        case unsupportedFormat
        case spectrumUnavailable

        var errorDescription: String? {
            switch self {
            case .coreAudio(let status): return "시스템 오디오를 읽을 수 없습니다 (Core Audio: \(status))."
            case .unsupportedFormat: return "현재 시스템 오디오 형식을 읽을 수 없습니다."
            case .spectrumUnavailable: return "시스템 오디오의 주파수 분석을 시작할 수 없습니다."
            }
        }
    }
}
