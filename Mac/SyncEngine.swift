import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import os

/// Builds one private aggregate device containing every selected speaker (plus, optionally,
/// a process tap that captures system audio), and drives it with a single IOProc.
///
/// - One aggregate = one clock. Non-clock speakers get CoreAudio drift compensation,
///   so they can't slowly wander apart over a long listening session.
/// - The tap is created with `muteBehavior = .muted`, so the original system output is
///   silenced and only our re-routed, delay-aligned copy is heard.
final class SyncEngine {
    static let aggregateUIDPrefix = "com.speakersync.aggregate"
    static let log = Logger(subsystem: "com.speakersync.mac", category: "engine")

    enum Capture: Equatable {
        case none
        case system
        case process(AudioObjectID)
        /// Read discrete channels from another device's input (e.g. BlackHole set up as 7.1.4).
        case device(String)
    }

    struct EngineError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let rs = RenderState()
    private(set) var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private(set) var sampleRate: Double = 48000
    private(set) var slots: [AudioDeviceInfo] = []
    private(set) var clockName = ""
    /// Frames per IO cycle of the running aggregate (for the lip-sync latency estimate).
    private(set) var ioBufferFrames = 512
    /// Called on the main queue if the clock device's sample rate changes while running.
    var onRateChange: (() -> Void)?
    private var rateListener: (AudioObjectID, AudioObjectPropertyListenerBlock)?
    var isRunning: Bool { procID != nil }

    deinit { stop() }

    func start(slots requested: [AudioDeviceInfo], clockUID: String?, capture: Capture) throws {
        stop()
        guard !requested.isEmpty else { throw EngineError(message: "Turn on at least one speaker.") }
        let slots = Array(requested.prefix(RenderState.maxSlots))
        // Never let a Bluetooth speaker be the clock if anything wired/built-in is available:
        // Bluetooth clocks are derived from radio packet timing and wobble.
        let requested = slots.first { $0.uid == clockUID }
        let clock = (requested.map { !$0.isBluetooth } == true ? requested : nil)
            ?? slots.first { $0.isBuiltIn } ?? slots.first { !$0.isBluetooth } ?? requested ?? slots[0]
        clockName = clock.name

        // 1. Common sample rate (aggregates are happiest when every sub-device runs at the same rate).
        let rate = Self.chooseRate(slots, clock: clock)
        for d in slots { CA.setNominalRate(d.objectID, rate) }
        for _ in 0..<40 where slots.contains(where: { abs(CA.nominalRate($0.objectID) - rate) > 1 && $0.availableRates.contains(rate) }) {
            Thread.sleep(forTimeInterval: 0.05)
        }

        // 2. Process tap for system / app audio.
        var tapUUID: String?
        var surroundUID: String?
        if case .device(let uid) = capture {
            surroundUID = uid
        } else if capture != .none {
            let desc: CATapDescription
            if case .process(let obj) = capture {
                desc = CATapDescription(stereoMixdownOfProcesses: [obj])
            } else {
                let me = CA.processObject(for: getpid())
                if me != AudioObjectID(kAudioObjectUnknown) {
                    desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
                } else {
                    // Fallback: explicitly list every other process so we never capture ourselves (feedback).
                    let others = CA.ids(CA.system, CA.addr(kAudioHardwarePropertyProcessObjectList)).filter {
                        CA.value($0, CA.addr(kAudioProcessPropertyPID), pid_t(-1)) != getpid()
                    }
                    desc = CATapDescription(stereoMixdownOfProcesses: others)
                }
            }
            desc.uuid = UUID()
            desc.name = "SpeakerSync Capture"
            desc.isPrivate = true
            desc.muteBehavior = .muted
            var tid = AudioObjectID(kAudioObjectUnknown)
            let err = AudioHardwareCreateProcessTap(desc, &tid)
            guard err == noErr else {
                throw EngineError(message: "Couldn't capture system audio (error \(err)). Allow SpeakerSync in System Settings › Privacy & Security › Screen & System Audio Recording, then press Start again.")
            }
            tapID = tid
            tapUUID = desc.uuid.uuidString
        }

        // 3. Private aggregate device: clock speaker first, others drift-compensated.
        let ordered = [clock] + slots.filter { $0.uid != clock.uid }
        var subs: [[String: Any]] = ordered.map { d in
            [kAudioSubDeviceUIDKey: d.uid,
             kAudioSubDeviceDriftCompensationKey: d.uid == clock.uid ? 0 : 1,
             kAudioSubDeviceDriftCompensationQualityKey: kAudioAggregateDriftCompensationMaxQuality]
        }
        if let surroundUID, !ordered.contains(where: { $0.uid == surroundUID }) {
            subs.append([kAudioSubDeviceUIDKey: surroundUID, kAudioSubDeviceDriftCompensationKey: 1])
        }
        let expectedSubs = subs.count
        var desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SpeakerSync Engine",
            kAudioAggregateDeviceUIDKey: "\(Self.aggregateUIDPrefix).\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: clock.uid,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceSubDeviceListKey: subs,
        ]
        if let tapUUID {
            desc[kAudioAggregateDeviceTapAutoStartKey] = 1
            desc[kAudioAggregateDeviceTapListKey] = [[kAudioSubTapUIDKey: tapUUID,
                                                      kAudioSubTapDriftCompensationKey: 1]]
        }
        var agg = AudioObjectID(kAudioObjectUnknown)
        let aggErr = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg)
        guard aggErr == noErr, agg != AudioObjectID(kAudioObjectUnknown) else {
            stop()
            throw EngineError(message: "Couldn't create the multi-speaker device (error \(aggErr)).")
        }
        aggregateID = agg

        // Give CoreAudio a moment to bring all sub-devices online.
        var active: [AudioObjectID] = []
        for _ in 0..<20 {
            active = CA.ids(agg, CA.addr(kAudioAggregateDevicePropertyActiveSubDeviceList))
            if active.count >= expectedSubs { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        CA.setNominalRate(agg, rate)
        // Rate changes are asynchronous: wait until the aggregate actually reports the new rate,
        // otherwise every delay would be computed with the wrong frames-per-ms.
        for _ in 0..<40 where abs(CA.nominalRate(agg) - rate) > 1 {
            Thread.sleep(forTimeInterval: 0.05)
        }
        sampleRate = CA.nominalRate(agg)
        if sampleRate <= 0 { sampleRate = rate }

        // 4. Map aggregate output buffers -> our speaker slots.
        rs.configure(sampleRate: sampleRate)
        var b = 0
        var subInputStreams = 0
        var surroundStreams = 0..<0
        var mapped = Set<Int>()
        rs.surroundInputBuffer = -1
        for sub in active {
            let uid = CA.uid(sub) ?? ""
            let slot = slots.firstIndex { $0.uid == uid } ?? -1
            if uid == surroundUID {
                let n = CA.streamChannelCounts(sub, scope: kAudioObjectPropertyScopeInput).count
                rs.surroundInputBuffer = subInputStreams
                surroundStreams = subInputStreams..<(subInputStreams + n)
                subInputStreams += n
            }
            let outStreams = CA.streamChannelCounts(sub, scope: kAudioObjectPropertyScopeOutput)
            var offset = 0
            for chs in outStreams {
                if b < RenderState.maxBuffers {
                    rs.bufferSlot[b] = Int32(slot)
                    rs.bufferChanOffset[b] = Int32(offset)
                }
                offset += chs
                b += 1
            }
            if slot >= 0 {
                rs.slotChannels[slot] = Int32(max(offset, 1))
                mapped.insert(slot)
                if uid != surroundUID {
                    subInputStreams += CA.streamChannelCounts(sub, scope: kAudioObjectPropertyScopeInput).count
                }
            }
        }
        rs.bufferCount = min(b, RenderState.maxBuffers)
        rs.tapInputBuffer = subInputStreams
        let missing = slots.indices.filter { !mapped.contains($0) }.map { slots[$0].name }
        self.slots = slots

        // 5. IOProc on the aggregate.
        let rs = self.rs
        var pid: AudioDeviceIOProcID?
        let ioErr = AudioDeviceCreateIOProcIDWithBlock(&pid, agg, nil) { _, inData, _, outData, _ in
            rs.render(inData, outData)
        }
        guard ioErr == noErr, let pid else {
            stop()
            throw EngineError(message: "Couldn't create the audio callback (error \(ioErr)).")
        }
        procID = pid

        // Don't open speaker microphones (that would force Bluetooth speakers into low-quality
        // hands-free mode). Only the tap's input stream stays on.
        let totalInputs = CA.ids(agg, CA.addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)).count
        if totalInputs > 0 {
            Self.setInputStreamUsage(agg, pid, (0..<totalInputs).map {
                ($0 >= subInputStreams && tapUUID != nil) || surroundStreams.contains($0)
            })
        }

        let startErr = AudioDeviceStart(agg, pid)
        ioBufferFrames = Int(CA.value(agg, CA.addr(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput), UInt32(512)))
        Self.log.notice("""
            start: clock \(clock.name, privacy: .public), rate \(self.sampleRate), subs \(active.count)/\(expectedSubs), \
            buffers \(b), tap \(tapUUID != nil), io \(self.ioBufferFrames), err \(startErr)
            """)
        guard startErr == noErr else {
            stop()
            throw EngineError(message: "Couldn't start audio (error \(startErr)).")
        }
        // The aggregate runs at its main (clock) device's rate. Double-check it once IO is running,
        // since a late rate change from elsewhere would otherwise skew every delay.
        Thread.sleep(forTimeInterval: 0.15)
        let clockRate = CA.nominalRate(clock.objectID)
        if clockRate > 0 && abs(clockRate - sampleRate) > 1 {
            Self.log.notice("rate changed under us (\(self.sampleRate) -> \(clockRate))")
            sampleRate = clockRate
        }
        var rateAddr = CA.addr(kAudioDevicePropertyNominalSampleRate)
        let clockID = clock.objectID
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let r = CA.nominalRate(clockID)
            if r > 0 && abs(r - self.sampleRate) > 1 {
                self.sampleRate = r
                self.onRateChange?()
            }
        }
        if AudioObjectAddPropertyListenerBlock(clockID, &rateAddr, .main, listener) == noErr {
            rateListener = (clockID, listener)
        }
        if !missing.isEmpty {
            Self.log.error("not mapped: \(missing, privacy: .public)")
        }
    }

    func stop() {
        if let (dev, block) = rateListener {
            var a = CA.addr(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(dev, &a, .main, block)
            rateListener = nil
        }
        if let p = procID {
            AudioDeviceStop(aggregateID, p)
            AudioDeviceDestroyIOProcID(aggregateID, p)
        }
        procID = nil
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    func startCalibration(_ plan: CalibrationPlan) {
        let order = plan.slotIDs.compactMap { id in slots.firstIndex { $0.uid == id } }
        rs.startCalibration(slotOrder: order, plan: plan, leadFrames: Int(plan.preroll * sampleRate))
    }

    // MARK: Helpers

    static func chooseRate(_ slots: [AudioDeviceInfo], clock: AudioDeviceInfo) -> Double {
        for r in [48000.0, 44100.0] where slots.allSatisfy({ $0.availableRates.isEmpty || $0.availableRates.contains(r) }) {
            return r
        }
        // Bluetooth devices usually only offer one rate; follow the first one.
        return slots.first { $0.isBluetooth }?.nominalRate ?? clock.nominalRate
    }

    private static func setInputStreamUsage(_ dev: AudioObjectID, _ proc: AudioDeviceIOProcID, _ on: [Bool]) {
        let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \AudioHardwareIOProcStreamUsage.mStreamIsOn) ?? 12
        let size = offset + on.count * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(on.count), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for (i, v) in on.enumerated() {
            raw.storeBytes(of: UInt32(v ? 1 : 0), toByteOffset: offset + i * 4, as: UInt32.self)
        }
        var a = CA.addr(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let err = AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(size), raw)
        if err != noErr { print("SpeakerSync: stream usage error \(err)") }
    }
}

enum AudioFileLoader {
    /// Decodes a whole file to stereo Float32 at `sampleRate`.
    static func load(_ url: URL, sampleRate: Double) throws -> (left: [Float], right: [Float]) {
        let file = try AVAudioFile(forReading: url)
        let inFmt = file.processingFormat
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw SyncEngine.EngineError(message: "File is too large.")
        }
        try file.read(into: inBuf)
        guard let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false),
              let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            throw SyncEngine.EngineError(message: "Unsupported audio format.")
        }
        if inFmt.channelCount == 1 { conv.channelMap = [0, 0] }
        let cap = AVAudioFrameCount(Double(inBuf.frameLength) * sampleRate / inFmt.sampleRate) + 8192
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else {
            throw SyncEngine.EngineError(message: "Out of memory.")
        }
        var fed = false
        var err: NSError?
        conv.convert(to: outBuf, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        if let err { throw err }
        let n = Int(outBuf.frameLength)
        guard let ch = outBuf.floatChannelData else { throw SyncEngine.EngineError(message: "Decode failed.") }
        return (Array(UnsafeBufferPointer(start: ch[0], count: n)), Array(UnsafeBufferPointer(start: ch[1], count: n)))
    }
}
