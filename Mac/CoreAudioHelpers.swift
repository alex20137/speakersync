import Foundation
import CoreAudio
import AudioToolbox
import AppKit

struct AudioDeviceInfo: Identifiable, Hashable {
    var id: String { uid }
    let objectID: AudioObjectID
    let uid: String
    let name: String
    let transport: UInt32
    let outputChannels: Int
    let nominalRate: Double
    let availableRates: [Double]
    /// Device + stream latency + safety offset + buffer, as reported by CoreAudio (frames).
    let latencyFrames: Int

    var latencyMs: Double { nominalRate > 0 ? Double(latencyFrames) / nominalRate * 1000 : 0 }
    var isBluetooth: Bool { transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE }
    var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
    var symbol: String {
        if isBuiltIn { return "laptopcomputer" }
        if isBluetooth { return "hifispeaker.fill" }
        return "speaker.wave.2.fill"
    }
    var transportName: String {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: "Built-in"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: "Bluetooth"
        case kAudioDeviceTransportTypeUSB: "USB"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: "Display"
        default: "Other"
        }
    }
}

struct AudioProcessInfo: Identifiable, Hashable {
    var id: AudioObjectID { objectID }
    let objectID: AudioObjectID
    let pid: pid_t
    let name: String
    let bundleID: String
    let isPlaying: Bool
}

enum CA {
    static func addr(_ sel: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                     _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: element)
    }

    static func value<T>(_ obj: AudioObjectID, _ address: AudioObjectPropertyAddress, _ fallback: T) -> T {
        var a = address
        var v = fallback
        var size = UInt32(MemoryLayout<T>.size)
        let err = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
        return err == noErr ? v : fallback
    }

    @discardableResult
    static func set<T>(_ obj: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: T) -> OSStatus {
        var a = address
        var v = value
        return withUnsafeMutablePointer(to: &v) {
            AudioObjectSetPropertyData(obj, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0)
        }
    }

    static func string(_ obj: AudioObjectID, _ address: AudioObjectPropertyAddress) -> String? {
        var a = address
        var s: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = withUnsafeMutablePointer(to: &s) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
        guard err == noErr, let s else { return nil }
        return s.takeRetainedValue() as String
    }

    static func array<T>(_ obj: AudioObjectID, _ address: AudioObjectPropertyAddress, zero: T) -> [T] {
        var a = address
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        var arr = [T](repeating: zero, count: count)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &arr) == noErr else { return [] }
        return Array(arr.prefix(Int(size) / MemoryLayout<T>.stride))
    }

    static func ids(_ obj: AudioObjectID, _ address: AudioObjectPropertyAddress) -> [AudioObjectID] {
        array(obj, address, zero: AudioObjectID(0))
    }

    static let system = AudioObjectID(kAudioObjectSystemObject)

    // MARK: Devices

    static func uid(_ dev: AudioObjectID) -> String? { string(dev, addr(kAudioDevicePropertyDeviceUID)) }

    static func nominalRate(_ dev: AudioObjectID) -> Double {
        value(dev, addr(kAudioDevicePropertyNominalSampleRate), Float64(0))
    }

    @discardableResult
    static func setNominalRate(_ dev: AudioObjectID, _ rate: Double) -> Bool {
        return set(dev, addr(kAudioDevicePropertyNominalSampleRate), Float64(rate)) == noErr
    }

    /// Channel count of each stream in the given scope, in stream order.
    static func streamChannelCounts(_ dev: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int] {
        ids(dev, addr(kAudioDevicePropertyStreams, scope)).map { stream in
            let fmt = value(stream, addr(kAudioStreamPropertyVirtualFormat), AudioStreamBasicDescription())
            return Int(fmt.mChannelsPerFrame)
        }
    }

    static func channelCount(_ dev: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var a = addr(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func outputLatencyFrames(_ dev: AudioObjectID) -> Int {
        let out = kAudioObjectPropertyScopeOutput
        let devLatency = value(dev, addr(kAudioDevicePropertyLatency, out), UInt32(0))
        let safety = value(dev, addr(kAudioDevicePropertySafetyOffset, out), UInt32(0))
        let buffer = value(dev, addr(kAudioDevicePropertyBufferFrameSize, out), UInt32(0))
        let streams = ids(dev, addr(kAudioDevicePropertyStreams, out))
        let streamLatency = streams.first.map { value($0, addr(kAudioStreamPropertyLatency), UInt32(0)) } ?? 0
        return Int(devLatency + safety + buffer + streamLatency)
    }

    static func outputDevices() -> [AudioDeviceInfo] {
        let all = ids(system, addr(kAudioHardwarePropertyDevices))
        var result: [AudioDeviceInfo] = []
        for dev in all {
            let channels = channelCount(dev, scope: kAudioObjectPropertyScopeOutput)
            guard channels > 0, let uid = uid(dev) else { continue }
            if uid.hasPrefix(SyncEngine.aggregateUIDPrefix) { continue }
            let transport = value(dev, addr(kAudioDevicePropertyTransportType), UInt32(0))
            // Skip virtual/aggregate devices (Multi-Output etc.) and AirPlay (seconds of latency, can't be aggregated).
            let skip: Set<UInt32> = [kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate,
                                     kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAirPlay]
            if skip.contains(transport) { continue }
            let name = string(dev, addr(kAudioObjectPropertyName)) ?? uid
            let ranges = array(dev, addr(kAudioDevicePropertyAvailableNominalSampleRates), zero: AudioValueRange())
            var rates: [Double] = []
            for r in ranges {
                for c in [44100.0, 48000.0, 88200.0, 96000.0] where c >= r.mMinimum - 1 && c <= r.mMaximum + 1 {
                    rates.append(c)
                }
            }
            result.append(AudioDeviceInfo(objectID: dev, uid: uid, name: name, transport: transport,
                                          outputChannels: channels, nominalRate: nominalRate(dev),
                                          availableRates: Array(Set(rates)).sorted(),
                                          latencyFrames: outputLatencyFrames(dev)))
        }
        return result.sorted { a, b in
            if a.isBuiltIn != b.isBuiltIn { return a.isBuiltIn }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    // MARK: Processes (for per-app capture)

    static func processObject(for pid: pid_t) -> AudioObjectID {
        var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var p = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<pid_t>.size), &p, &size, &obj)
        return err == noErr ? obj : AudioObjectID(kAudioObjectUnknown)
    }

    static func audioProcesses() -> [AudioProcessInfo] {
        let me = getpid()
        return ids(system, addr(kAudioHardwarePropertyProcessObjectList)).compactMap { obj in
            let pid = value(obj, addr(kAudioProcessPropertyPID), pid_t(-1))
            guard pid > 0, pid != me else { return nil }
            let bundle = string(obj, addr(kAudioProcessPropertyBundleID)) ?? ""
            let app = NSRunningApplication(processIdentifier: pid)
            let name = app?.localizedName ?? (bundle.isEmpty ? "PID \(pid)" : bundle)
            let playing = value(obj, addr(kAudioProcessPropertyIsRunningOutput), UInt32(0)) != 0
            // Only regular apps (skip daemons) unless they're actively playing
            if app?.activationPolicy != .regular && !playing { return nil }
            return AudioProcessInfo(objectID: obj, pid: pid, name: name, bundleID: bundle, isPlaying: playing)
        }
        .sorted { ($0.isPlaying ? 0 : 1, $0.name) < ($1.isPlaying ? 0 : 1, $1.name) }
    }
}
