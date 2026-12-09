import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import os

/// C-compatible IOProc callback invoked directly on CoreAudio's real-time audio thread.
/// Uses an unretained raw pointer to `RenderState` so there is zero Swift closure allocation
/// or ARC retain/release traffic on the real-time thread.
private func syncEngineIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let ptr = inClientData else { return noErr }
    Unmanaged<RenderState>.fromOpaque(ptr).takeUnretainedValue().render(inInputData, outOutputData)
    return noErr
}

/// Separate RT producer IOProc for the virtual surround input device (`SpeakerSync.driver` or BlackHole).
/// Running this on its own device (outside the output aggregate) prevents `coreaudiod` from inheriting
/// `SpeakerSync.driver`'s lip-sync latency onto the output aggregate.
private func surroundInputIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let ptr = inClientData else { return noErr }
    Unmanaged<RenderState>.fromOpaque(ptr).takeUnretainedValue().pushSurroundInput(inInputData)
    return noErr
}

/// Bridge to the optional native CoreAudio HAL driver (`Driver/SpeakerSyncDriver.c`,
/// installed at `/Library/Audio/Plug-Ins/HAL/SpeakerSync.driver`).
///
/// When installed, `"SpeakerSync"` provides a single 16-channel virtual loopback device with:
/// - Switchable 2.0 / 5.1 / 7.1 / 7.1.4 Dolby Atmos preferred channel layout (`'ssly'`)
/// - Dynamic Output-scope lip-sync latency (`'sslt'`) with 0-frame Input-scope loopback delay
/// - Telemetry-only master Output Volume & Mute controls enabling native macOS keyboard keys & HUD
enum SpeakerSyncDriver {
    static let uid = "com.speakersync.driver"
    static let loopbackUID = "com.speakersync.driver.loopback"
    /// Custom property: CFPropertyList (CFNumber SInt32) output latency in frames.
    static let latencySelector: AudioObjectPropertySelector = 0x7373_6C74 // 'sslt'
    /// Custom property: CFString ("2.0", "5.1", "7.1", "7.1.4").
    static let layoutSelector: AudioObjectPropertySelector = 0x7373_6C79  // 'ssly'
    /// Custom property: CFPropertyList (CFDataRef header + interleaved Float32) loopback pull.
    static let audioPullSelector: AudioObjectPropertySelector = 0x7373_6175 // 'ssau'

    static var deviceID: AudioObjectID? { CA.device(forUID: uid) }
    static var loopbackDeviceID: AudioObjectID? { CA.device(forUID: loopbackUID) }
    static var isInstalled: Bool { deviceID != nil }
    static var supportsAudioPull: Bool {
        guard let dev = deviceID else { return false }
        var addr = CA.addr(audioPullSelector)
        return AudioObjectHasProperty(dev, &addr)
    }

    static func pullAudio(from dev: AudioObjectID) -> (data: Data, frames: Int, channels: Int, outActive: Bool)? {
        var addr = CA.addr(audioPullSelector)
        var raw: Unmanaged<CFData>?
        var size = UInt32(MemoryLayout<Unmanaged<CFData>?>.size)
        let err = withUnsafeMutablePointer(to: &raw) { ptr in
            AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, ptr)
        }
        guard err == noErr, let retained = raw else { return nil }
        let data = retained.takeRetainedValue() as Data
        guard data.count >= 16 else { return nil }
        let (magic, channels, frames, flags) = data.withUnsafeBytes { buf -> (UInt32, UInt32, UInt32, UInt32) in
            (
                buf.loadUnaligned(fromByteOffset: 0, as: UInt32.self),
                buf.loadUnaligned(fromByteOffset: 4, as: UInt32.self),
                buf.loadUnaligned(fromByteOffset: 8, as: UInt32.self),
                buf.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
            )
        }
        guard magic == 0x5353_4155, channels >= 1, channels <= 16 else { return nil }
        let expectedBytes = 16 + Int(frames) * Int(channels) * MemoryLayout<Float>.size
        guard data.count >= expectedBytes else { return nil }
        return (data, Int(frames), Int(channels), (flags & 1) != 0)
    }

    @discardableResult
    static func setOutputLatency(frames: Int) -> Bool {
        guard let dev = deviceID else { return false }
        let clamped = Int32(clamping: max(0, frames))
        let num = NSNumber(value: clamped)
        var ref: Unmanaged<CFNumber> = Unmanaged.passUnretained(num as CFNumber)
        var addr = CA.addr(latencySelector)
        return withUnsafePointer(to: &ref) {
            AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Unmanaged<CFNumber>>.size), $0)
        } == noErr
    }

    static func outputLatencyFrames() -> Int {
        guard let dev = deviceID else { return 0 }
        return Int(CA.value(dev, CA.addr(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput), UInt32(0)))
    }

    @discardableResult
    static func setLayout(_ layout: String) -> Bool {
        guard let dev = deviceID else { return false }
        var ref: Unmanaged<CFString> = Unmanaged.passUnretained(layout as CFString)
        var addr = CA.addr(layoutSelector)
        return withUnsafePointer(to: &ref) {
            AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>>.size), $0)
        } == noErr
    }

    @discardableResult
    static func setLayout(_ format: SurroundFormat) -> Bool {
        setLayout(format.rawValue)
    }

    static func layout() -> String? {
        guard let dev = deviceID else { return nil }
        return CA.string(dev, CA.addr(layoutSelector))
    }

    static func volumeScalar() -> Float? {
        guard let dev = deviceID else { return nil }
        var addr = CA.addr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(dev, &addr) else { return nil }
        return CA.value(dev, addr, Float32(1.0))
    }

    @discardableResult
    static func setVolumeScalar(_ scalar: Float) -> Bool {
        guard let dev = deviceID else { return false }
        let clamped = Float32(max(0, min(1, scalar)))
        return CA.set(dev, CA.addr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput), clamped) == noErr
    }

    static func volumeDB() -> Float? {
        guard let dev = deviceID else { return nil }
        var addr = CA.addr(kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(dev, &addr) else { return nil }
        return CA.value(dev, addr, Float32(0.0))
    }

    @discardableResult
    static func setVolumeDB(_ db: Float) -> Bool {
        guard let dev = deviceID else { return false }
        return CA.set(dev, CA.addr(kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput), Float32(db)) == noErr
    }

    static func isMuted() -> Bool? {
        guard let dev = deviceID else { return nil }
        var addr = CA.addr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(dev, &addr) else { return nil }
        return CA.value(dev, addr, UInt32(0)) != 0
    }

    @discardableResult
    static func setMuted(_ muted: Bool) -> Bool {
        guard let dev = deviceID else { return false }
        return CA.set(dev, CA.addr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput), UInt32(muted ? 1 : 0)) == noErr
    }

    final class VolumeObserver {
        private let deviceID: AudioObjectID
        private let queue: DispatchQueue
        private var entries: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

        fileprivate init(deviceID: AudioObjectID, queue: DispatchQueue,
                         onChange: @escaping (_ volumeDB: Float, _ muted: Bool) -> Void) {
            self.deviceID = deviceID
            self.queue = queue
            let selectors: [AudioObjectPropertySelector] = [
                kAudioDevicePropertyVolumeScalar,
                kAudioDevicePropertyVolumeDecibels,
                kAudioDevicePropertyMute,
            ]
            for sel in selectors {
                var addr = CA.addr(sel, kAudioObjectPropertyScopeOutput)
                guard AudioObjectHasProperty(deviceID, &addr) else { continue }
                let block: AudioObjectPropertyListenerBlock = { _, _ in
                    let db = SpeakerSyncDriver.volumeDB() ?? 0
                    let muted = SpeakerSyncDriver.isMuted() ?? false
                    onChange(db, muted)
                }
                if AudioObjectAddPropertyListenerBlock(deviceID, &addr, queue, block) == noErr {
                    entries.append((addr, block))
                }
            }
        }

        func invalidate() {
            for (var addr, block) in entries {
                AudioObjectRemovePropertyListenerBlock(deviceID, &addr, queue, block)
            }
            entries.removeAll()
        }

        deinit { invalidate() }
    }

    static func observeVolume(queue: DispatchQueue = .main,
                              onChange: @escaping (_ volumeDB: Float, _ muted: Bool) -> Void) -> VolumeObserver? {
        guard let dev = deviceID else { return nil }
        return VolumeObserver(deviceID: dev, queue: queue, onChange: onChange)
    }
}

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
        /// Read discrete channels from another device's input (e.g. BlackHole or SpeakerSync.driver 7.1.4).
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
    private var surroundDevID = AudioObjectID(kAudioObjectUnknown)
    private var surroundProcID: AudioDeviceIOProcID?
    private var audioPullTimer: DispatchSourceTimer?
    private let audioPullQueue = DispatchQueue(label: "com.speakersync.audioPull", qos: .userInteractive)
    private let audioPullActive = OSAllocatedUnfairLock(initialState: false)
    private(set) var usingAudioPull = false
    /// Written on the engine queue, read on main: guarded so a read never sees a half-written array.
    private let stateLock = NSLock()
    private var _sampleRate: Double = 48000
    private var _slots: [AudioDeviceInfo] = []
    private var _ioBufferFrames = 512
    private var _aggregateOutputLatencyMs: Double = 0
    private(set) var sampleRate: Double {
        get { stateLock.withLock { _sampleRate } }
        set { stateLock.withLock { _sampleRate = newValue } }
    }
    private(set) var slots: [AudioDeviceInfo] {
        get { stateLock.withLock { _slots } }
        set { stateLock.withLock { _slots = newValue } }
    }
    private(set) var clockName = ""
    /// Frames per IO cycle of the running aggregate (for the lip-sync latency estimate).
    private(set) var ioBufferFrames: Int {
        get { stateLock.withLock { _ioBufferFrames } }
        set { stateLock.withLock { _ioBufferFrames = newValue } }
    }
    /// Measured output latency of the running aggregate (ms), including CoreAudio's slowest-subdevice floor.
    private(set) var aggregateOutputLatencyMs: Double {
        get { stateLock.withLock { _aggregateOutputLatencyMs } }
        set { stateLock.withLock { _aggregateOutputLatencyMs = newValue } }
    }
    /// Called on the main queue if the clock device's sample rate changes while running.
    var onRateChange: (() -> Void)?
    /// Called on the main queue if an active Bluetooth speaker's CoreAudio-reported output latency changes
    /// (device UID, new total output latency in ms).
    var onLatencyChange: ((String, Double) -> Void)?
    private var rateListener: (AudioObjectID, AudioObjectPropertyListenerBlock)?
    private var surroundRateListener: (AudioObjectID, AudioObjectPropertyListenerBlock)?
    private var latencyListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var _lastReportedLatencyMs: [String: Double] = [:]
    private var savedHardwareVolumes: [(dev: AudioObjectID, sel: AudioObjectPropertySelector, elem: AudioObjectPropertyElement, scalar: Float32)] = []
    private func reportedLatency(_ uid: String) -> Double? { stateLock.withLock { _lastReportedLatencyMs[uid] } }
    private func setReportedLatency(_ uid: String, _ ms: Double?) { stateLock.withLock { _lastReportedLatencyMs[uid] = ms } }
    var isRunning: Bool { procID != nil }

    deinit { stop() }

    func start(slots requested: [AudioDeviceInfo], clockUID: String?, capture: Capture, hideMicIndicator: Bool = false) throws {
        stop()
        guard !requested.isEmpty else { throw EngineError(message: "Turn on at least one speaker.") }
        let slots = Array(requested.prefix(RenderState.maxSlots))
        // Never let a Bluetooth speaker be the clock if anything wired/built-in is available:
        // Bluetooth clocks are derived from radio packet timing and wobble.
        let requestedClock = slots.first { $0.uid == clockUID }
        let clock = (requestedClock.map { !$0.isBluetooth } == true ? requestedClock : nil)
            ?? slots.first { $0.isBuiltIn } ?? slots.first { !$0.isBluetooth } ?? requestedClock ?? slots[0]
        clockName = clock.name

        // 1. Common sample rate (aggregates are happiest when every sub-device runs at the same rate).
        let rate = Self.chooseRate(slots, clock: clock)
        for d in slots {
            CA.setNominalRate(d.objectID, rate)
            unmuteSubdevice(d)
        }
        var surroundDevice: AudioObjectID?
        if case .device(let uid) = capture, let sdev = CA.device(forUID: uid) {
            CA.setNominalRate(sdev, rate)
            surroundDevice = sdev
        }
        for _ in 0..<40 {
            let slotBusy = slots.contains(where: { abs(CA.nominalRate($0.objectID) - rate) > 1 && $0.availableRates.contains(rate) })
            let surBusy = surroundDevice.map { abs(CA.nominalRate($0) - rate) > 1 } ?? false
            if !slotBusy && !surBusy { break }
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
        // Bluetooth subdevices use HighQuality (instead of MaxQuality) to reduce HAL SRC filter
        // length and CPU spikes on high-drift BT clocks without audible loss over A2DP.
        let ordered = [clock] + slots.filter { $0.uid != clock.uid }
        let subs: [[String: Any]] = ordered.map { d in
            let quality = d.isBluetooth
                ? kAudioAggregateDriftCompensationHighQuality
                : kAudioAggregateDriftCompensationMaxQuality
            return [
                kAudioSubDeviceUIDKey: d.uid,
                kAudioSubDeviceDriftCompensationKey: d.uid == clock.uid ? 0 : 1,
                kAudioSubDeviceDriftCompensationQualityKey: quality,
            ]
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
            desc[kAudioAggregateDeviceTapListKey] = [[
                kAudioSubTapUIDKey: tapUUID,
                kAudioSubTapDriftCompensationKey: 1,
                kAudioSubTapDriftCompensationQualityKey: kAudioAggregateDriftCompensationMediumQuality,
            ]]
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

        // 5. C-function IOProc on the aggregate (zero Swift closure / ARC on CoreAudio's RT thread).
        var pid: AudioDeviceIOProcID?
        let ioErr = AudioDeviceCreateIOProcID(agg, syncEngineIOProc, Unmanaged.passUnretained(rs).toOpaque(), &pid)
        guard ioErr == noErr, let pid else {
            stop()
            throw EngineError(message: "Couldn't create the audio callback (error \(ioErr)).")
        }
        procID = pid

        // Don't open speaker microphones (that would force Bluetooth speakers into low-quality
        // hands-free mode). Only the tap's input stream stays on.
        let totalInputs = CA.ids(agg, CA.addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)).count
        if totalInputs > 0 {
            Self.setStreamUsage(agg, pid, scope: kAudioObjectPropertyScopeInput, (0..<totalInputs).map {
                $0 >= subInputStreams && tapUUID != nil
            })
        }
        let _ = surroundStreams

        // Attach surround virtual input device (`SpeakerSync Loopback` / legacy duplex driver / BlackHole):
        // either via the `'ssau'` custom property (no CoreAudio input stream -> hides the macOS orange
        // mic dot during playback) or via its own independent IOProc + lock-free bridge.
        var monitoredSurroundRateDev: AudioObjectID?
        if surroundUID == SpeakerSyncDriver.uid && hideMicIndicator && SpeakerSyncDriver.supportsAudioPull,
           let dev = SpeakerSyncDriver.deviceID {
            CA.setNominalRate(dev, rate)
            monitoredSurroundRateDev = dev
            rs.surroundBridgeTargetFill = 2048
            rs.resetSurroundBridge()
            rs.useSurroundBridge = true
            usingAudioPull = true

            audioPullActive.withLock { $0 = true }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: audioPullQueue)
            var lastSilenceHostTime = mach_continuous_time()
            var lastActiveAudioHostTime = mach_continuous_time()
            var silenceFracFrames = 0.0
            var tb = mach_timebase_info_data_t()
            mach_timebase_info(&tb)
            let ticksToSeconds = tb.denom > 0 ? Double(tb.numer) / (Double(tb.denom) * 1.0e9) : 1.0e-9

            func pushElapsedSilence(_ now: UInt64, channels: Int) {
                let dt = min(0.05, max(0.0, Double(now &- lastSilenceHostTime) * ticksToSeconds))
                lastSilenceHostTime = now
                silenceFracFrames += dt * self.sampleRate
                let whole = Int(silenceFracFrames)
                if whole > 0 {
                    silenceFracFrames -= Double(whole)
                    rs.pushSurroundSilence(frames: whole, channels: channels)
                }
            }

            timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self, rs] in
                guard let self, self.audioPullActive.withLock({ $0 }) else { return }
                let now = mach_continuous_time()
                guard let pulled = SpeakerSyncDriver.pullAudio(from: dev) else {
                    pushElapsedSilence(now, channels: RenderState.maxInputChannels)
                    return
                }
                if pulled.outActive {
                    if pulled.frames > 0 {
                        lastActiveAudioHostTime = now
                        lastSilenceHostTime = now
                        silenceFracFrames = 0
                        pulled.data.withUnsafeBytes { rawBuf in
                            guard let base = rawBuf.baseAddress else { return }
                            let floatPtr = base.advanced(by: 16).assumingMemoryBound(to: Float.self)
                            rs.pushSurroundInterleaved(floatPtr, frames: pulled.frames, channels: pulled.channels)
                        }
                    } else if Double(now &- lastActiveAudioHostTime) * ticksToSeconds > 0.035 {
                        // Producer stopped producing for >35 ms while active IO is claimed: feed silence cleanly.
                        pushElapsedSilence(now, channels: pulled.channels)
                    }
                } else {
                    pushElapsedSilence(now, channels: pulled.channels)
                }
            }
            audioPullTimer = timer
            timer.resume()
        } else {
            rs.surroundBridgeTargetFill = RenderState.mcBridgeTargetFill
            usingAudioPull = false
            let captureDev = surroundUID.flatMap { uid -> AudioObjectID? in
                if uid == SpeakerSyncDriver.uid {
                    return SpeakerSyncDriver.loopbackDeviceID ?? CA.device(forUID: uid)
                }
                return CA.device(forUID: uid)
            }
            if let sdev = captureDev {
                CA.setNominalRate(sdev, rate)
                monitoredSurroundRateDev = sdev
                rs.resetSurroundBridge()
                rs.useSurroundBridge = true
                var spid: AudioDeviceIOProcID?
                let sErr = AudioDeviceCreateIOProcID(sdev, surroundInputIOProc, Unmanaged.passUnretained(rs).toOpaque(), &spid)
                guard sErr == noErr, let spid else {
                    stop()
                    throw EngineError(message: "Couldn't attach surround input (error \(sErr)).")
                }
                surroundDevID = sdev
                surroundProcID = spid
                let sOut = CA.ids(sdev, CA.addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)).count
                if sOut > 0 {
                    Self.setStreamUsage(sdev, spid, scope: kAudioObjectPropertyScopeOutput, [Bool](repeating: false, count: sOut))
                }
                let sIn = CA.ids(sdev, CA.addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)).count
                if sIn > 0 {
                    Self.setStreamUsage(sdev, spid, scope: kAudioObjectPropertyScopeInput, [Bool](repeating: true, count: sIn))
                }
                let sStartErr = AudioDeviceStart(sdev, spid)
                guard sStartErr == noErr else {
                    stop()
                    throw EngineError(message: "Couldn't start surround input (error \(sStartErr)).")
                }
            } else {
                rs.useSurroundBridge = false
            }
        }

        let hasBluetooth = slots.contains(where: \.isBluetooth)
        if hasBluetooth {
            // Give Bluetooth A2DP + drift-compensation resampling a 1024-frame (~21-23 ms) buffer
            // instead of 512 frames (~11 ms) to prevent packet-boundary underruns / crackling.
            let ranges = CA.array(agg, CA.addr(kAudioDevicePropertyBufferFrameSizeRange, kAudioObjectPropertyScopeOutput), zero: AudioValueRange())
            let wanted: Double = 1024
            if let r = ranges.first {
                let clamped = UInt32(max(r.mMinimum, min(r.mMaximum, wanted)))
                CA.set(agg, CA.addr(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput), clamped)
            } else {
                CA.set(agg, CA.addr(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput), UInt32(1024))
            }
        }
        maximizeHardwareVolumes(slots)
        let startErr = AudioDeviceStart(agg, pid)
        ioBufferFrames = Int(CA.value(agg, CA.addr(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput), UInt32(512)))
        if rs.useSurroundBridge {
            rs.surroundBridgeTargetFill = max(rs.surroundBridgeTargetFill, ioBufferFrames + max(1024, ioBufferFrames))
        }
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
            rs.updateSampleRate(clockRate)
        }
        // CoreAudio aligns all output subdevices in the aggregate to the slowest real output subdevice.
        // Never query CA.outputLatencyFrames(agg): surroundUID (SpeakerSync.driver) carries lip-sync
        // output latency that would leak back into agg and create a runaway feedback loop.
        let maxSubFrames = slots.map { CA.outputLatencyFrames($0.objectID) }.max() ?? 0
        let maxSubMs = sampleRate > 0 ? Double(maxSubFrames) / sampleRate * 1000 : (slots.map(\.latencyMs).max() ?? 0)
        aggregateOutputLatencyMs = maxSubMs
        Self.log.notice("aggregate output latency (real subs): \(self.aggregateOutputLatencyMs, format: .fixed(precision: 1)) ms (\(maxSubFrames) frames)")
        logSubdeviceDiagnostics(slots)
        installClockRateListener(clockID: clock.objectID)
        if let sRateDev = monitoredSurroundRateDev {
            installSurroundRateListener(deviceID: sRateDev)
        }
        installBluetoothLatencyListeners(slots)
        if let hfpTrap = Self.defaultInputIsBluetoothOutput(slots.map(\.uid)) {
            Self.log.warning("default input device is active Bluetooth output \(hfpTrap, privacy: .public) (HFP mic trap risk)")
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
        if let (dev, block) = surroundRateListener {
            var a = CA.addr(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(dev, &a, .main, block)
            surroundRateListener = nil
        }
        for (obj, var addr, block) in latencyListeners {
            AudioObjectRemovePropertyListenerBlock(obj, &addr, .main, block)
        }
        latencyListeners.removeAll()
        stateLock.withLock { _lastReportedLatencyMs.removeAll() }
        audioPullActive.withLock { $0 = false }
        if let t = audioPullTimer {
            t.cancel()
            audioPullTimer = nil
        }
        audioPullQueue.sync {}
        usingAudioPull = false
        rs.surroundBridgeTargetFill = RenderState.mcBridgeTargetFill
        if let sp = surroundProcID, surroundDevID != AudioObjectID(kAudioObjectUnknown) {
            AudioDeviceStop(surroundDevID, sp)
            AudioDeviceDestroyIOProcID(surroundDevID, sp)
        }
        surroundProcID = nil
        surroundDevID = AudioObjectID(kAudioObjectUnknown)
        if rs.mcBridgeUnderruns > 0 || rs.mcBridgeOverruns > 0 {
            Self.log.notice("surround bridge underruns=\(self.rs.mcBridgeUnderruns) overruns=\(self.rs.mcBridgeOverruns)")
        }
        rs.useSurroundBridge = false
        if let p = procID {
            AudioDeviceStop(aggregateID, p)
            AudioDeviceDestroyIOProcID(aggregateID, p)
        }
        procID = nil
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        aggregateOutputLatencyMs = 0
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        restoreHardwareVolumes()
    }

    private func unmuteSubdevice(_ d: AudioDeviceInfo) {
        for elem in [AudioObjectPropertyElement(kAudioObjectPropertyElementMain), 1, 2] {
            var muteAddr = CA.addr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, elem)
            var settable: DarwinBoolean = false
            if AudioObjectHasProperty(d.objectID, &muteAddr),
               AudioObjectIsPropertySettable(d.objectID, &muteAddr, &settable) == noErr,
               settable.boolValue,
               CA.value(d.objectID, muteAddr, UInt32(0)) != 0 {
                let err = CA.set(d.objectID, muteAddr, UInt32(0))
                Self.log.notice("unmuted hardware-muted subdevice \(d.name, privacy: .public) elem \(elem) (err \(err))")
            }
        }
    }

    private func maximizeHardwareVolumes(_ slots: [AudioDeviceInfo]) {
        var raised: [(dev: AudioObjectID, sel: AudioObjectPropertySelector, elem: AudioObjectPropertyElement, scalar: Float32)] = []
        let mainElem = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
        for d in slots {
            unmuteSubdevice(d)
            var foundScalar = false
            for elem in [mainElem, 1, 2] {
                var volAddr = CA.addr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, elem)
                var settable: DarwinBoolean = false
                guard AudioObjectHasProperty(d.objectID, &volAddr),
                      AudioObjectIsPropertySettable(d.objectID, &volAddr, &settable) == noErr,
                      settable.boolValue else { continue }
                foundScalar = true
                let cur = CA.value(d.objectID, volAddr, Float32(1.0))
                if cur < 0.99 {
                    let err = CA.set(d.objectID, volAddr, Float32(1.0))
                    if err == noErr {
                        raised.append((d.objectID, kAudioDevicePropertyVolumeScalar, elem, cur))
                        Self.log.notice("raised subdevice \(d.name, privacy: .public) elem \(elem) hardware volume \(cur, format: .fixed(precision: 3)) -> 1.000")
                    }
                }
            }
            if !foundScalar {
                var vmAddr = CA.addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput, mainElem)
                var settable: DarwinBoolean = false
                if AudioObjectHasProperty(d.objectID, &vmAddr),
                   AudioObjectIsPropertySettable(d.objectID, &vmAddr, &settable) == noErr,
                   settable.boolValue {
                    let cur = CA.value(d.objectID, vmAddr, Float32(1.0))
                    if cur < 0.99 {
                        let err = CA.set(d.objectID, vmAddr, Float32(1.0))
                        if err == noErr {
                            raised.append((d.objectID, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mainElem, cur))
                            Self.log.notice("raised subdevice \(d.name, privacy: .public) virtual main volume \(cur, format: .fixed(precision: 3)) -> 1.000")
                        }
                    }
                }
            }
        }
        if !raised.isEmpty {
            stateLock.withLock {
                for entry in raised where !savedHardwareVolumes.contains(where: { $0.dev == entry.dev && $0.sel == entry.sel && $0.elem == entry.elem }) {
                    savedHardwareVolumes.append(entry)
                }
            }
        }
    }

    func restoreHardwareVolumes() {
        let entries = stateLock.withLock {
            let copy = savedHardwareVolumes
            savedHardwareVolumes.removeAll()
            return copy
        }
        for (dev, sel, elem, scalar) in entries {
            var volAddr = CA.addr(sel, kAudioObjectPropertyScopeOutput, elem)
            var settable: DarwinBoolean = false
            guard AudioObjectHasProperty(dev, &volAddr),
                  AudioObjectIsPropertySettable(dev, &volAddr, &settable) == noErr,
                  settable.boolValue else { continue }
            let err = CA.set(dev, volAddr, scalar)
            Self.log.notice("restored subdevice \(dev) elem \(elem) hardware volume -> \(scalar, format: .fixed(precision: 3)) (err \(err))")
        }
    }

    /// Returns false (and plays nothing) if a planned speaker isn't in the running engine: dropping
    /// it would shift every later chirp and sweep one slot early while the analyzer expects the plan.
    @discardableResult
    func startCalibration(_ plan: CalibrationPlan, slotGainDB: [String: Double] = [:]) -> Bool {
        let currentSlots = slots
        let order = plan.slotIDs.compactMap { id in currentSlots.firstIndex { $0.uid == id } }
        guard order.count == plan.slotIDs.count else { return false }
        maximizeHardwareVolumes(currentSlots)
        var bySlot: [Int: Double] = [:]
        for (id, slotIdx) in zip(plan.slotIDs, order) {
            if let db = slotGainDB[id] { bySlot[slotIdx] = db }
        }
        rs.startCalibration(slotOrder: order, plan: plan, leadFrames: Int(plan.preroll * sampleRate), slotGainDB: bySlot)
        return true
    }

    // MARK: Listeners & Diagnostics

    private func installClockRateListener(clockID: AudioObjectID) {
        var rateAddr = CA.addr(kAudioDevicePropertyNominalSampleRate)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let r = CA.nominalRate(clockID)
            if r > 0 && abs(r - self.sampleRate) > 1 {
                self.sampleRate = r
                self.rs.updateSampleRate(r)
                self.onRateChange?()
            }
        }
        if AudioObjectAddPropertyListenerBlock(clockID, &rateAddr, .main, listener) == noErr {
            rateListener = (clockID, listener)
        }
    }

    private func installSurroundRateListener(deviceID devID: AudioObjectID) {
        var rateAddr = CA.addr(kAudioDevicePropertyNominalSampleRate)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let targetRate = self.sampleRate
            let curRate = CA.nominalRate(devID)
            if curRate > 0 && targetRate > 0 && abs(curRate - targetRate) > 1 {
                Self.log.notice("surround device rate shifted (\(curRate) Hz) -> restoring \(targetRate) Hz")
                CA.setNominalRate(devID, targetRate)
            }
        }
        if AudioObjectAddPropertyListenerBlock(devID, &rateAddr, .main, listener) == noErr {
            surroundRateListener = (devID, listener)
        }
    }

    private func installBluetoothLatencyListeners(_ slots: [AudioDeviceInfo]) {
        for d in slots where d.isBluetooth {
            let devID = d.objectID
            let uid = d.uid
            let name = d.name
            let initialRate = CA.nominalRate(devID)
            let initialMs = initialRate > 0 ? Double(CA.outputLatencyFrames(devID)) / initialRate * 1000 : d.latencyMs
            setReportedLatency(uid, initialMs)

            func makeBlock() -> AudioObjectPropertyListenerBlock {
                { [weak self] _, _ in
                    guard let self else { return }
                    let r = CA.nominalRate(devID)
                    let rate = r > 0 ? r : self.sampleRate
                    guard rate > 0 else { return }
                    let ms = Double(CA.outputLatencyFrames(devID)) / rate * 1000
                    let prev = self.reportedLatency(uid) ?? ms
                    guard abs(ms - prev) > 0.1 else { return }
                    self.setReportedLatency(uid, ms)
                    Self.log.notice("BT latency change on \(name, privacy: .public): \(prev, format: .fixed(precision: 1)) -> \(ms, format: .fixed(precision: 1)) ms")
                    self.onLatencyChange?(uid, ms)
                }
            }

            let deviceAddrs = [
                CA.addr(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput),
                CA.addr(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput),
            ]
            for var addr in deviceAddrs {
                let block = makeBlock()
                if AudioObjectAddPropertyListenerBlock(devID, &addr, .main, block) == noErr {
                    latencyListeners.append((devID, addr, block))
                }
            }
            for streamID in CA.ids(devID, CA.addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)) {
                var addr = CA.addr(kAudioStreamPropertyLatency)
                let block = makeBlock()
                if AudioObjectAddPropertyListenerBlock(streamID, &addr, .main, block) == noErr {
                    latencyListeners.append((streamID, addr, block))
                }
            }
        }
    }

    private func logSubdeviceDiagnostics(_ slots: [AudioDeviceInfo]) {
        let out = kAudioObjectPropertyScopeOutput
        for d in slots {
            let dev = d.objectID
            let rate = CA.nominalRate(dev)
            let buf = CA.value(dev, CA.addr(kAudioDevicePropertyBufferFrameSize, out), UInt32(0))
            let safety = CA.value(dev, CA.addr(kAudioDevicePropertySafetyOffset, out), UInt32(0))
            let totalFrames = CA.outputLatencyFrames(dev)
            let ms = rate > 0 ? Double(totalFrames) / rate * 1000 : 0
            Self.log.notice("""
                subdevice \(d.name, privacy: .public) [bt=\(d.isBluetooth)]: \
                rate \(rate, format: .fixed(precision: 0)) Hz, buf \(buf), safety \(safety), \
                totalLatency \(totalFrames)f (\(ms, format: .fixed(precision: 1)) ms)
                """)
        }
    }

    // MARK: Helpers

    /// Picks a common sample rate across all speakers. When Bluetooth speakers are active and all of
    /// them natively run at 44.1 kHz (and wired speakers support 44.1 kHz), prefers 44.1 kHz to
    /// eliminate a second real-time resampling stage inside `coreaudiod`'s Bluetooth A2DP encoder.
    static func chooseRate(_ slots: [AudioDeviceInfo], clock: AudioDeviceInfo) -> Double {
        let btSlots = slots.filter(\.isBluetooth)
        if !btSlots.isEmpty,
           btSlots.allSatisfy({ abs($0.nominalRate - 44100.0) < 1.0 }),
           slots.allSatisfy({ $0.availableRates.isEmpty || $0.availableRates.contains(44100.0) }) {
            return 44100.0
        }
        for r in [48000.0, 44100.0] where slots.allSatisfy({ $0.availableRates.isEmpty || $0.availableRates.contains(r) }) {
            return r
        }
        // Bluetooth devices usually only offer one rate; follow the first one.
        return btSlots.first?.nominalRate ?? clock.nominalRate
    }

    /// Returns the default input device's name if macOS's default input is a Bluetooth microphone while
    /// SpeakerSync has any active Bluetooth speaker (using any BT mic switches the Mac's Bluetooth radio
    /// to HFP/eSCO and disrupts sync across connected Bluetooth speakers).
    static func defaultInputIsBluetoothOutput(_ activeUIDs: [String]) -> String? {
        guard !activeUIDs.isEmpty else { return nil }
        let inDev = CA.value(CA.system, CA.addr(kAudioHardwarePropertyDefaultInputDevice), AudioObjectID(kAudioObjectUnknown))
        guard inDev != AudioObjectID(kAudioObjectUnknown) else { return nil }
        let inTransport = CA.value(inDev, CA.addr(kAudioDevicePropertyTransportType), UInt32(0))
        guard inTransport == kAudioDeviceTransportTypeBluetooth || inTransport == kAudioDeviceTransportTypeBluetoothLE else {
            return nil
        }
        let inUID = CA.uid(inDev) ?? ""
        let inBase = bluetoothBaseUID(inUID)
        let activeBases = Set(activeUIDs.map(bluetoothBaseUID))
        let hasActiveBT = activeUIDs.contains { uid in
            guard let dev = CA.device(forUID: uid) else { return false }
            let t = CA.value(dev, CA.addr(kAudioDevicePropertyTransportType), UInt32(0))
            return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
        }
        if hasActiveBT || activeUIDs.contains(inUID) || (!inBase.isEmpty && activeBases.contains(inBase)) {
            return CA.string(inDev, CA.addr(kAudioObjectPropertyName)) ?? inUID
        }
        return nil
    }

    private static func bluetoothBaseUID(_ uid: String) -> String {
        for suffix in [":input", ":output"] where uid.hasSuffix(suffix) {
            return String(uid.dropLast(suffix.count))
        }
        return uid
    }

    private static func setStreamUsage(_ dev: AudioObjectID, _ proc: AudioDeviceIOProcID,
                                       scope: AudioObjectPropertyScope, _ on: [Bool]) {
        let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \AudioHardwareIOProcStreamUsage.mStreamIsOn) ?? 12
        let size = offset + on.count * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(on.count), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for (i, v) in on.enumerated() {
            raw.storeBytes(of: UInt32(v ? 1 : 0), toByteOffset: offset + i * 4, as: UInt32.self)
        }
        var a = CA.addr(kAudioDevicePropertyIOProcStreamUsage, scope)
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
