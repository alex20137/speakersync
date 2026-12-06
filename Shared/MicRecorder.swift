import Foundation
import AVFoundation
#if os(macOS)
import CoreAudio
import AudioToolbox
#endif

/// Records audio from the default microphone into memory: mono, or (iPhone) stereo from the
/// built-in mic array for finding speaker directions.
final class MicRecorder {
    private var engine: AVAudioEngine?
    private var samples: [Float] = []
    private var samplesR: [Float] = []
    /// True when the recording really has two channels (stereo was asked for and is supported).
    private(set) var isStereo = false
    private let lock = NSLock()
    private(set) var sampleRate: Double = 48000

    enum RecorderError: LocalizedError {
        case noInput
        case denied
        case noStereo
        var errorDescription: String? {
            switch self {
            case .noInput: "No microphone input is available."
            case .denied: "Microphone access was denied. Enable it in Settings > Privacy > Microphone."
            case .noStereo: "This iPhone can't record in stereo, so it can't hear which way speakers are."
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

    #if os(iOS)
    /// `stereoOrientation`: record in stereo from the back mics, with left/right as seen by someone
    /// holding the phone in that orientation (like filming video). nil = mono, measurement mode.
    func start(stereoOrientation: AVAudioSession.StereoOrientation? = nil) throws {
        let session = AVAudioSession.sharedInstance()
        isStereo = false
        if let orientation = stereoOrientation {
            // Stereo capture needs the normal mode; .measurement only offers one mic.
            // Activate the session first so built-in mic data sources and polar patterns apply.
            try session.setCategory(.record, mode: .default, options: [])
            try session.setActive(true)
            guard let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }),
                  let source = mic.dataSources?.first(where: { $0.orientation == .back })
                    ?? mic.dataSources?.first(where: { $0.supportedPolarPatterns?.contains(.stereo) == true }),
                  source.supportedPolarPatterns?.contains(.stereo) == true else { throw RecorderError.noStereo }
            try session.setPreferredInput(mic)
            try source.setPreferredPolarPattern(.stereo)
            try mic.setPreferredDataSource(source)
            try session.setPreferredInputOrientation(orientation)
        } else {
            // .measurement turns off AGC / noise suppression so timing and levels are honest.
            try session.setCategory(.record, mode: .measurement, options: [])
            try session.setActive(true)
        }
        try startEngine(wantStereo: stereoOrientation != nil)
    }
    #else
    func start() throws { try startEngine(wantStereo: false) }
    #endif

    private func startEngine(wantStereo: Bool) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        #if os(macOS)
        // Pin Mac-mic calibration & Quick Sync to the Mac's built-in microphone so opening the mic
        // never drags Bluetooth devices (e.g. AirPods Pro) into HFP/eSCO and breaks speaker sync.
        if let builtInID = Self.builtInInputDeviceID(), let audioUnit = input.audioUnit {
            var dev = builtInID
            AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &dev,
                UInt32(MemoryLayout<AudioObjectID>.size)
            )
        }
        #endif
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInput }
        sampleRate = format.sampleRate
        if wantStereo && format.channelCount < 2 { throw RecorderError.noStereo }
        isStereo = wantStereo
        let stereo = isStereo
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        samplesR.removeAll(keepingCapacity: true)
        samples.reserveCapacity(Int(format.sampleRate * 30))
        lock.unlock()
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self, let ch = buffer.floatChannelData else { return }
            let n = Int(buffer.frameLength)
            self.lock.lock()
            self.samples.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: n))
            if stereo { self.samplesR.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: n)) }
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

    /// Left and right channels of a stereo recording (call instead of `stop()`).
    func stopStereo() -> (left: [Float], right: [Float]) {
        let l = stop()
        lock.lock()
        defer { lock.unlock() }
        return (l, samplesR)
    }

    #if os(macOS)
    private static func builtInInputDeviceID() -> AudioObjectID? {
        var devsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &devsAddr, 0, nil, &size) == noErr,
              size > 0 else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.stride
        var devs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &devsAddr, 0, nil, &size, &devs) == noErr else {
            return nil
        }
        for dev in devs {
            var trAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var tr: UInt32 = 0
            var trSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(dev, &trAddr, 0, nil, &trSize, &tr) == noErr,
                  tr == kAudioDeviceTransportTypeBuiltIn else { continue }
            var cfgAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfgSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(dev, &cfgAddr, 0, nil, &cfgSize) == noErr, cfgSize > 0 else { continue }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(cfgSize), alignment: 16)
            defer { raw.deallocate() }
            guard AudioObjectGetPropertyData(dev, &cfgAddr, 0, nil, &cfgSize, raw) == noErr else { continue }
            let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            let chs = abl.reduce(0) { $0 + Int($1.mNumberChannels) }
            if chs > 0 { return dev }
        }
        return nil
    }
    #endif
}
