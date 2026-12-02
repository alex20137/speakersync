import Foundation
import AVFoundation

/// Records mono audio from the default microphone into memory.
final class MicRecorder {
    private var engine: AVAudioEngine?
    private var samples: [Float] = []
    private let lock = NSLock()
    private(set) var sampleRate: Double = 48000

    enum RecorderError: LocalizedError {
        case noInput
        case denied
        var errorDescription: String? {
            switch self {
            case .noInput: "No microphone input is available."
            case .denied: "Microphone access was denied. Enable it in Settings > Privacy > Microphone."
            }
        }
    }

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        #if os(iOS)
        AVAudioApplication.requestRecordPermission { ok in DispatchQueue.main.async { done(ok) } }
        #else
        AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        #endif
    }

    func start() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        // .measurement turns off AGC / noise suppression so timing and levels are honest.
        try session.setCategory(.record, mode: .measurement, options: [])
        try session.setActive(true)
        #endif
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInput }
        sampleRate = format.sampleRate
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        samples.reserveCapacity(Int(format.sampleRate * 20))
        lock.unlock()
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self, let ch = buffer.floatChannelData else { return }
            let n = Int(buffer.frameLength)
            self.lock.lock()
            self.samples.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: n))
            self.lock.unlock()
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    func stop() -> [Float] {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        lock.lock()
        defer { lock.unlock() }
        return samples
    }
}
