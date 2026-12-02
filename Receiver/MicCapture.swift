import AVFoundation

/// The iMac's microphone for the Mac. It runs only while an app on the Mac uses the iMac
/// as its input (the Mac says so with micControl), converted to the format the Mac's
/// audio driver plays: 48 kHz mono Float32.
final class MicCapture {
    /// Called on an audio thread with Float32 samples.
    var onSamples: ((Data) -> Void)?

    private var engine: AVAudioEngine?

    /// Asks for the Microphone permission; call before any connection, while the iMac can
    /// still click (once connected its keyboard and mouse belong to the Mac).
    static func requestAccess() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
    }

    /// Call on the main thread.
    func start() {
        guard engine == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
              let outFormat = AVAudioFormat(standardFormatWithSampleRate: MicFormat.sampleRate, channels: 1),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else { return }
        converter.downmix = true
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * MicFormat.sampleRate / inFormat.sampleRate) + 16
            guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var handedOver = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                // One buffer per call; "no data now" keeps the resampler's state for the next.
                if handedOver {
                    status.pointee = .noDataNow
                    return nil
                }
                handedOver = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, output.frameLength > 0, let samples = output.floatChannelData?[0] else { return }
            self?.onSamples?(Data(bytes: samples, count: Int(output.frameLength) * MemoryLayout<Float>.size))
        }
        do {
            try engine.start()
            self.engine = engine
        } catch {
            input.removeTap(onBus: 0)
            NSLog("iMacDisplay Receiver: microphone failed to start: \(error)")
        }
    }

    /// Call on the main thread.
    func stop() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }
}
