import AudioToolbox
import CoreAudio
import Foundation

enum AudioCaptureError: LocalizedError {
    case failed(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case let .failed(step, status):
            return String(format: NSLocalizedString("System audio could not be captured (%@, error %d). Check “System Audio Recording” in System Settings → Privacy & Security.", comment: "Audio error"), step, Int(status))
        }
    }
}

/// Captures the Mac's sound through a Core Audio process tap (macOS 14.2+).
/// With a `deviceUID` (the iMac audio output) it captures only what apps play to that
/// output, so the sound reaches the iMac when the user picks it, like HDMI speakers.
/// Without one it captures everything, muted on the Mac, so the iMac plays it alone.
final class SystemAudioCapturer {
    /// Called on the audio queue with interleaved Float32 samples.
    var onFormat: ((AudioFormatMessage) -> Void)?
    var onSamples: ((Data) -> Void)?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "imacdisplay.sender.audio", qos: .userInteractive)

    func start(deviceUID: String? = nil) throws {
        stop()

        let description: CATapDescription
        if let deviceUID {
            description = CATapDescription(__excludingProcesses: [], andDeviceUID: deviceUID, withStream: 0)
            description.muteBehavior = .unmuted
        } else {
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            description.muteBehavior = .mutedWhenTapped
        }
        description.uuid = UUID()
        description.name = "iMacDisplay"
        description.isPrivate = true

        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw AudioCaptureError.failed("tap", status) }

        let outputUID = try deviceUID ?? Self.defaultOutputDeviceUID()
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "iMacDisplay Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID],
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                ],
            ],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID)
        guard status == noErr else {
            stop()
            throw AudioCaptureError.failed("aggregate device", status)
        }

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        guard status == noErr else {
            stop()
            throw AudioCaptureError.failed("format", status)
        }
        guard format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else {
            stop()
            throw AudioCaptureError.failed("unsupported format", -1)
        }

        let channels = Int(format.mChannelsPerFrame)
        let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let message = AudioFormatMessage(sampleRate: format.mSampleRate, channels: channels)
        queue.async { [weak self] in self?.onFormat?(message) }

        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, inputData, _, _, _ in
            self?.process(inputData, channels: channels, nonInterleaved: nonInterleaved)
        }
        guard status == noErr, let procID else {
            stop()
            throw AudioCaptureError.failed("io proc", status)
        }
        Self.readOnlyTheTap(aggregateID, procID)
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else {
            stop()
            throw AudioCaptureError.failed("start", status)
        }
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    /// The aggregate also gets the output device's own inputs (the iMac's microphone, a
    /// headset's mic): they come before the tap. Turn them off for this IOProc, so only the
    /// tap is read and the app isn't treated as recording a microphone.
    private static func readOnlyTheTap(_ device: AudioObjectID, _ procID: AudioDeviceIOProcID) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        guard count > 1, let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) else { return }
        let length = offset + count * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 8)
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(procID, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(count)
        let isOn = (raw + offset).bindMemory(to: UInt32.self, capacity: count)
        for index in 0..<count { isOn[index] = index == count - 1 ? 1 : 0 }
        address.mSelector = kAudioDevicePropertyIOProcStreamUsage
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(length), raw)
        NSLog("iMacDisplay: capture reads input stream %d of %d (status %d)", count, count, status)
    }

    private func process(_ inputData: UnsafePointer<AudioBufferList>, channels: Int, nonInterleaved: Bool) {
        // The tap's buffers are the last ones; earlier ones belong to the device's own inputs.
        let all = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        let buffers = Array(all.suffix(nonInterleaved ? channels : 1))
        guard channels > 0, buffers.count > 0 else { return }

        if !nonInterleaved {
            let buffer = buffers[0]
            guard let source = buffer.mData, buffer.mDataByteSize > 0 else { return }
            onSamples?(Data(bytes: source, count: Int(buffer.mDataByteSize)))
            return
        }

        let frames = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
        guard frames > 0 else { return }
        var interleaved = Data(count: frames * channels * MemoryLayout<Float>.size)
        interleaved.withUnsafeMutableBytes { raw in
            let destination = raw.bindMemory(to: Float.self)
            for channel in 0..<min(channels, buffers.count) {
                guard let source = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else { continue }
                for frame in 0..<frames {
                    destination[frame * channels + channel] = source[frame]
                }
            }
        }
        onSamples?(interleaved)
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr else { throw AudioCaptureError.failed("output device", status) }

        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioDevicePropertyDeviceUID
        status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid)
        guard status == noErr, let value = uid?.takeRetainedValue() else {
            throw AudioCaptureError.failed("output device UID", status)
        }
        return value as String
    }
}
