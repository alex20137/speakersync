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

    /// A device's own output volume (0…1), from its main control or else its first channel.
    static func outputVolume(_ dev: AudioObjectID) -> (scalar: Float, element: UInt32)? {
        for el in [kAudioObjectPropertyElementMain, 1] {
            var a = addr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el)
            guard AudioObjectHasProperty(dev, &a) else { continue }
            var settable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(dev, &a, &settable) == noErr, settable.boolValue else { continue }
            var v: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v) == noErr { return (v, el) }
        }
        return nil
    }

    /// Sets a device's own output volume (all channels when it has no main control).
    @discardableResult
    static func setOutputVolume(_ dev: AudioObjectID, _ scalar: Float) -> Bool {
        guard let (_, el) = outputVolume(dev) else { return false }
        let v = Float32(max(0, min(1, scalar)))
        if el == kAudioObjectPropertyElementMain {
            return set(dev, addr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el), v) == noErr
        }
        var ok = false
        for ch in UInt32(1)...UInt32(2) {
            ok = (set(dev, addr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, ch), v) == noErr) || ok
        }
        return ok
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

    /// Reads a variable-length property of plain-value elements (IDs, ranges…).
    static func array<T: BitwiseCopyable>(_ obj: AudioObjectID, _ address: AudioObjectPropertyAddress, zero: T) -> [T] {
        var a = address
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        var arr = [T](repeating: zero, count: count)
        let err = arr.withUnsafeMutableBytes { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0.baseAddress!) }
        guard err == noErr else { return [] }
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

    /// Output latency without the I/O buffer term (device + safety offset + stream), so a buffer-size
    /// change isn't mistaken for the speaker itself playing later.
    static func outputLatencyFramesExcludingBuffer(_ dev: AudioObjectID) -> Int {
        let out = kAudioObjectPropertyScopeOutput
        let devLatency = value(dev, addr(kAudioDevicePropertyLatency, out), UInt32(0))
        let safety = value(dev, addr(kAudioDevicePropertySafetyOffset, out), UInt32(0))
        let streams = ids(dev, addr(kAudioDevicePropertyStreams, out))
        let streamLatency = streams.first.map { value($0, addr(kAudioStreamPropertyLatency), UInt32(0)) } ?? 0
        return Int(devLatency + safety + streamLatency)
    }

    /// Devices macOS or SpeakerSync create behind the scenes (tap helpers, the lip-sync output).
    static func isInternalDevice(_ uid: String) -> Bool {
        uid.hasPrefix("CADefaultDeviceAggregate") || uid == "com.speakersync.lipsync"
    }

    static func outputDevices() -> [AudioDeviceInfo] {
        let all = ids(system, addr(kAudioHardwarePropertyDevices))
        var result: [AudioDeviceInfo] = []
        for dev in all {
            let channels = channelCount(dev, scope: kAudioObjectPropertyScopeOutput)
            guard channels > 0, let uid = uid(dev) else { continue }
            if uid.hasPrefix(SyncEngine.aggregateUIDPrefix) || isInternalDevice(uid) { continue }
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

// MARK: - Surround input helpers

struct InputDeviceInfo: Identifiable, Hashable {
    var id: String { uid }
    let objectID: AudioObjectID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
}

/// The speaker layouts SpeakerSync can ask macOS to render into a virtual surround device.
enum SurroundFormat: String, Codable, CaseIterable, Identifiable {
    case s51 = "5.1"
    case s71 = "7.1"
    case s714 = "7.1.4"
    var id: String { rawValue }

    struct Channel {
        let label: AudioChannelLabel
        let name: String
        let azimuth: Double
        let kind: RenderState.ChannelKind
        let gain: Float
    }

    /// Channel order matches what Audio MIDI Setup / Dolby use (L R C LFE Ls Rs Lrs Rrs + heights).
    var channels: [Channel] {
        var c: [Channel] = [
            Channel(label: kAudioChannelLabel_Left, name: "L", azimuth: -30, kind: .speaker, gain: 1),
            Channel(label: kAudioChannelLabel_Right, name: "R", azimuth: 30, kind: .speaker, gain: 1),
            Channel(label: kAudioChannelLabel_Center, name: "C", azimuth: 0, kind: .speaker, gain: 1),
            Channel(label: kAudioChannelLabel_LFEScreen, name: "LFE", azimuth: 0, kind: .lfe, gain: 1),
        ]
        if self == .s51 {
            c += [Channel(label: kAudioChannelLabel_LeftSurround, name: "Ls", azimuth: -110, kind: .speaker, gain: 1),
                  Channel(label: kAudioChannelLabel_RightSurround, name: "Rs", azimuth: 110, kind: .speaker, gain: 1)]
        } else {
            c += [Channel(label: kAudioChannelLabel_LeftSurround, name: "Lss", azimuth: -90, kind: .speaker, gain: 1),
                  Channel(label: kAudioChannelLabel_RightSurround, name: "Rss", azimuth: 90, kind: .speaker, gain: 1),
                  Channel(label: kAudioChannelLabel_RearSurroundLeft, name: "Lrs", azimuth: -145, kind: .speaker, gain: 1),
                  Channel(label: kAudioChannelLabel_RearSurroundRight, name: "Rrs", azimuth: 145, kind: .speaker, gain: 1)]
        }
        if self == .s714 {
            // Height channels: tagged `.overhead` and played at their own azimuth (front heights
            // at ±30°, rear heights at ±145°). RenderState gives them a gentle directional-band
            // "air" treatment (broad lift around 7-8 kHz, mild dip around 5-6 kHz) and a short
            // all-pass decorrelation so they don't sum coherently with the bed channel at the
            // same azimuth. Labels match kAudioChannelLayoutTag_Atmos_7_1_4 (Vhl Vhr Ltr Rtr =
            // 13, 15, 52, 54).
            c += [Channel(label: kAudioChannelLabel_VerticalHeightLeft, name: "Ltf", azimuth: -30, kind: .overhead, gain: 0.75),
                  Channel(label: kAudioChannelLabel_VerticalHeightRight, name: "Rtf", azimuth: 30, kind: .overhead, gain: 0.75),
                  Channel(label: kAudioChannelLabel_LeftTopRear, name: "Ltr", azimuth: -145, kind: .overhead, gain: 0.75),
                  Channel(label: kAudioChannelLabel_RightTopRear, name: "Rtr", azimuth: 145, kind: .overhead, gain: 0.75)]
        }
        return c
    }

    /// Which of our formats a device's channel labels describe (by which speakers are named, not how
    /// many). Rear heights are accepted as either LeftTopRear/RightTopRear (52/54, Atmos 7.1.4 tag) or
    /// TopBackLeft/TopBackRight (16/18, what drivers installed before this change report).
    /// Returns nil for plain stereo / unrecognised layouts.
    static func detect(labels: [AudioChannelLabel]) -> SurroundFormat? {
        let set = Set(labels)
        let heights: Set<AudioChannelLabel> = [kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight,
                                               kAudioChannelLabel_LeftTopRear, kAudioChannelLabel_RightTopRear,
                                               kAudioChannelLabel_TopBackLeft, kAudioChannelLabel_TopBackRight,
                                               kAudioChannelLabel_LeftTopMiddle, kAudioChannelLabel_RightTopMiddle]
        let rears: Set<AudioChannelLabel> = [kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
                                             kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_RightSurroundDirect]
        let fives: Set<AudioChannelLabel> = [kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
                                             kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        if !set.isDisjoint(with: heights) { return .s714 }
        if !set.isDisjoint(with: rears) { return .s71 }
        if !set.isDisjoint(with: fives) { return .s51 }
        return nil
    }

    /// What the user loses when the device is set to `actual` instead of `self`.
    func missingDescription(actual: SurroundFormat?) -> String {
        switch (self, actual) {
        case (.s714, .s71?): return "heights may be silent"
        case (.s714, _): return "rears/heights may be silent"
        case (.s71, .s714?): return "height content may be dropped"
        case (.s71, _): return "rear surrounds may be silent"
        case (.s51, .s71?), (.s51, .s714?): return "rear/height content may be dropped"
        default: return "surrounds may be silent"
        }
    }
}

extension CA {
    /// Channel labels of a device's preferred layout (expanding layout tags / bitmaps), or nil if unreadable.
    static func preferredLayoutLabels(_ dev: AudioObjectID,
                                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput) -> [AudioChannelLabel]? {
        var a = addr(kAudioDevicePropertyPreferredChannelLayout, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioChannelLayout>.size) else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return nil }
        return labels(of: raw.assumingMemoryBound(to: AudioChannelLayout.self), byteSize: Int(size))
    }

    /// Expands an AudioChannelLayout (descriptions, bitmap or tag) to its channel labels.
    static func labels(of layout: UnsafePointer<AudioChannelLayout>, byteSize: Int) -> [AudioChannelLabel]? {
        func descriptionLabels(_ l: UnsafePointer<AudioChannelLayout>, _ bytes: Int) -> [AudioChannelLabel] {
            let offset = MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions) ?? 12
            let avail = max(0, (bytes - offset) / MemoryLayout<AudioChannelDescription>.stride)
            let n = min(Int(l.pointee.mNumberChannelDescriptions), avail)
            let descs = (UnsafeRawPointer(l) + offset).assumingMemoryBound(to: AudioChannelDescription.self)
            return (0..<n).map { descs[$0].mChannelLabel }
        }
        let tag = layout.pointee.mChannelLayoutTag
        if tag == kAudioChannelLayoutTag_UseChannelDescriptions { return descriptionLabels(layout, byteSize) }
        // Tag or bitmap: let AudioToolbox expand it to descriptions.
        var tagSpec = tag
        var bitmapSpec = layout.pointee.mChannelBitmap
        let useBitmap = tag == kAudioChannelLayoutTag_UseChannelBitmap
        let property = useBitmap ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag
        func withSpec<R>(_ body: (UInt32, UnsafeRawPointer) -> R) -> R {
            useBitmap
                ? withUnsafeBytes(of: &bitmapSpec) { body(UInt32($0.count), $0.baseAddress!) }
                : withUnsafeBytes(of: &tagSpec) { body(UInt32($0.count), $0.baseAddress!) }
        }
        var outSize: UInt32 = 0
        guard withSpec({ AudioFormatGetPropertyInfo(property, $0, $1, &outSize) }) == noErr, outSize > 0 else { return nil }
        let out = UnsafeMutableRawPointer.allocate(byteCount: Int(outSize), alignment: 16)
        defer { out.deallocate() }
        guard withSpec({ AudioFormatGetProperty(property, $0, $1, &outSize, out) }) == noErr else { return nil }
        // The expanded layout keeps the original tag but has its descriptions filled in.
        let labels = descriptionLabels(UnsafePointer(out.assumingMemoryBound(to: AudioChannelLayout.self)), Int(outSize))
        return labels.isEmpty ? nil : labels
    }

    /// Devices with enough input channels to carry surround (e.g. BlackHole 16ch).
    static func surroundCapableInputs() -> [InputDeviceInfo] {
        ids(system, addr(kAudioHardwarePropertyDevices)).compactMap { dev in
            guard let uid = uid(dev), !uid.hasPrefix(SyncEngine.aggregateUIDPrefix) else { return nil }
            let inputs = channelCount(dev, scope: kAudioObjectPropertyScopeInput)
            let outputs = channelCount(dev, scope: kAudioObjectPropertyScopeOutput)
            let transport = value(dev, addr(kAudioDevicePropertyTransportType), UInt32(0))
            guard inputs >= 6, outputs >= 6, transport != kAudioDeviceTransportTypeAggregate else { return nil }
            return InputDeviceInfo(objectID: dev, uid: uid, name: string(dev, addr(kAudioObjectPropertyName)) ?? uid,
                                   inputChannels: inputs, outputChannels: outputs)
        }
    }

    static func device(forUID uid: String) -> AudioObjectID? {
        ids(system, addr(kAudioHardwarePropertyDevices)).first { CA.uid($0) == uid }
    }

    static func defaultOutput() -> AudioObjectID {
        value(system, addr(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(kAudioObjectUnknown))
    }

    @discardableResult
    static func setDefaultOutput(_ dev: AudioObjectID) -> Bool {
        set(system, addr(kAudioHardwarePropertyDefaultOutputDevice), dev) == noErr
    }

    /// Tell macOS which speaker each channel of `dev` is (what Audio MIDI Setup › Configure Speakers does),
    /// so apps and the system's Dolby Atmos renderer send real discrete surround channels to it.
    @discardableResult
    static func setPreferredLayout(_ dev: AudioObjectID, format: SurroundFormat, totalChannels: Int) -> OSStatus {
        let labels = format.channels.map(\.label)
        let n = max(totalChannels, labels.count)
        let offset = MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions) ?? 12
        let size = offset + n * MemoryLayout<AudioChannelDescription>.stride
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { raw.deallocate() }
        memset(raw, 0, size)
        let layout = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
        layout.pointee.mChannelBitmap = AudioChannelBitmap(rawValue: 0)
        layout.pointee.mNumberChannelDescriptions = UInt32(n)
        let descs = (raw + offset).assumingMemoryBound(to: AudioChannelDescription.self)
        for i in 0..<n {
            descs[i] = AudioChannelDescription(mChannelLabel: i < labels.count ? labels[i] : kAudioChannelLabel_Unused,
                                               mChannelFlags: AudioChannelFlags(rawValue: 0),
                                               mCoordinates: (0, 0, 0))
        }
        var a = addr(kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput)
        return AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(size), raw)
    }
}
