import SwiftUI
import CoreAudio
import AppKit
import UniformTypeIdentifiers
import AVFoundation
import os

struct SpeakerConfig: Codable, Equatable {
    var enabled = false
    /// Where the speaker sits around you: 0 = ahead, -90 = left, 90 = right, 180 = behind.
    var azimuth: Double = 180
    /// Treat a 2-channel device as two speakers (e.g. MacBook left/right drivers).
    var stereoPair = false
    var spread: Double = 15
    var gainDB: Double = 0
    var trimMs: Double = 0
    var alignMs: Double = 0
    var muted = false
    /// Low-shelf bass EQ (below ~150 Hz), dB.
    var bassDB: Double = 0
    /// Tone-matching EQ from the last calibration: dB per `ToneMatch.eqBands`. nil = none.
    var toneDB: [Double]?
}

extension SpeakerConfig {
    // Tolerant decoding so settings saved by older versions (missing keys) still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
        azimuth = try c.decodeIfPresent(Double.self, forKey: .azimuth) ?? azimuth
        stereoPair = try c.decodeIfPresent(Bool.self, forKey: .stereoPair) ?? stereoPair
        spread = try c.decodeIfPresent(Double.self, forKey: .spread) ?? spread
        gainDB = try c.decodeIfPresent(Double.self, forKey: .gainDB) ?? gainDB
        trimMs = try c.decodeIfPresent(Double.self, forKey: .trimMs) ?? trimMs
        alignMs = try c.decodeIfPresent(Double.self, forKey: .alignMs) ?? alignMs
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? muted
        bassDB = try c.decodeIfPresent(Double.self, forKey: .bassDB) ?? bassDB
        toneDB = try c.decodeIfPresent([Double].self, forKey: .toneDB)
    }
}

enum SourceChoice: Hashable {
    case system
    case app(AudioObjectID, String)
    case file
    case noise
    case orbit
    /// Discrete 5.1 / 7.1 / 7.1.4 from a virtual surround device (uid, name).
    case surround(String, String)

    var label: String {
        switch self {
        case .system: "System audio"
        case .app(_, let name): name
        case .file: "Audio file"
        case .noise: "Test noise"
        case .orbit: "Circling test sound"
        case .surround(_, let name): "Surround in: \(name)"
        }
    }

    var isSurround: Bool { if case .surround = self { return true } else { return false } }

    var capture: SyncEngine.Capture {
        switch self {
        case .system: .system
        case .app(let obj, _): .process(obj)
        case .file, .noise, .orbit: .none
        case .surround(let uid, _): .device(uid)
        }
    }
}

enum CalibPhase: Equatable {
    case idle
    case waitingForPhone
    case recording(start: Date, duration: Double, viaPhone: Bool)
    case analyzing
    case done
    case failed(String)
}

final class Meters: ObservableObject {
    @Published var slot: [String: Float] = [:]
    @Published var input: Float = 0
    @Published var fileProgress: Double = 0
    @Published var orbitAzimuth: Double?
    @Published var inChannels: [Float] = []
    @Published var discrete = false
}

final class AppModel: ObservableObject {
    @Published var devices: [AudioDeviceInfo] = []
    @Published var configs: [String: SpeakerConfig] = [:] {
        didSet { configsChanged(oldValue) }
    }
    @Published var running = false
    @Published var starting = false
    @Published var status = "Stopped"
    @Published var source: SourceChoice = .system {
        didSet { sourceChanged(oldValue) }
    }
    @Published var processes: [AudioProcessInfo] = []
    @Published var masterDB: Double = -3 { didSet { pushParams(); save(); scheduleBroadcast() } }
    @Published var upmix = UpmixSettings() { didSet { pushParams(); save(); scheduleBroadcast() } }
    @Published var eq = EQSettings() { didSet { pushParams(); save() } }
    @Published var bass = BassSettings() { didSet { pushParams(); save() } }
    @Published var tone = ToneSettings() { didSet { pushParams(); save() } }
    /// What the last calibration set besides timing, e.g. "Tone matched 3 speakers · Bass 130 Hz, +2 dB".
    @Published var lastSetupSummary: String?
    /// Surround check: the speaker playing test noise right now, and whether it stays on it.
    @Published private(set) var checkUID: String?
    @Published var checkHold = false
    private var checkTimer: Timer?
    private var lastBass: (BassSettings, Int, Double)?
    private var lastEQ: (EQSettings, Double)?
    private var lastTone: ([[Double]?], Double)?
    @Published var surroundInputs: [InputDeviceInfo] = []
    @Published var surroundFormat: SurroundFormat = .s714 {
        didSet { save(); if source.isSurround { configureSurroundDevice(); pushParams() } }
    }
    @Published var showSurroundHelp = false
    private var previousDefaultOutput: AudioObjectID?
    @Published var fileURL: URL?
    @Published var filePlaying = true { didSet { pushParams() } }
    @Published var clockUID: String? { didSet { if oldValue != clockUID { save(); if running { start() } } } }
    @Published var calibPhase: CalibPhase = .idle
    @Published var lastMeasurements: [SlotMeasurement] = []
    @Published var matchLevels = true { didSet { save() } }
    @Published var phones: [String] = []
    @Published var calibratedSet: Set<String> = []
    /// Make video players hold the picture back to match the speakers.
    @Published var lipSyncOn = true { didSet { save(); updateLipSync() } }
    /// Manual correction on top of the automatic video delay (ms; + = hold video back more).
    @Published var videoAdjustMs: Double = 0 { didSet { save(); scheduleLipSync() } }
    /// Total delay video players are told about (0 when lip-sync is off).
    @Published private(set) var videoDelayMs: Double = 0
    let lipSync = LipSyncDevice()
    private var lipSyncScheduled = false
    private static let log = Logger(subsystem: "com.speakersync.mac", category: "model")
    // Watchdog: CoreAudio can silently stop calling us (a Bluetooth speaker reconnecting, a rate change).
    private var lastFrame: Int64 = -1
    private var lastFrameChange = Date()
    private var stallRestarts: [Date] = []
    /// macOS is blocking the system-audio tap (it stops the whole engine). Speakers then run without
    /// it, so calibration and test sounds still work. Cleared when you press Start.
    @Published private(set) var tapBlocked = false
    private static let tapBlockedMessage = "macOS is blocking system-audio capture. Turn SpeakerSync on under Privacy & Security › Screen & System Audio Recording (if it's on, switch it off and on), then press Start. Calibration and test sounds work meanwhile."

    let meters = Meters()
    let engine = SyncEngine()
    private let server = RemoteServer()
    private(set) var activeUIDs: [String] = []
    private var currentPlan: CalibrationPlan?
    private var micRecorder: MicRecorder?
    private var pendingCalibration: (verify: Bool, phone: LineConnection<ClientMessage>?)?
    private var fileData: (url: URL, rate: Double)?
    private var lastLayout: ([SlotLayout], UpmixSettings)?
    private var sourceBeforeOrbit: SourceChoice = .system
    private var meterTimer: Timer?
    private var broadcastScheduled = false
    private var loading = true
    private let engineQueue = DispatchQueue(label: "speakersync.engine", qos: .userInitiated)

    var activeDevices: [AudioDeviceInfo] { devices.filter { configs[$0.uid]?.enabled == true } }
    var isCalibrated: Bool { !activeUIDs.isEmpty && Set(activeUIDs).isSubset(of: calibratedSet) }

    init() {
        LipSyncDevice.cleanUpStale()
        load()
        refreshDevices()
        refreshProcesses()
        var a = CA.addr(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(CA.system, &a, .main) { [weak self] _, _ in
            self?.refreshDevices()
        }
        engine.onRateChange = { [weak self] in
            guard let self else { return }
            self.pushParams()
            self.status = "Sample rate changed to \(Int(self.engine.sampleRate / 1000)) kHz — delays updated"
            if self.source == .file { self.prepareFile() }
        }
        server.onMessage = { [weak self] m, c in self?.handle(m, from: c) }
        server.onClientsChanged = { [weak self] in
            self?.phones = self?.server.clients.map(\.peerName) ?? []
        }
        server.onReady = { [weak self] c in
            guard let self else { return }
            c.send(ServerMessage.state(self.sessionState()))
        }
        server.start()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in self?.tickMeters() }
        loading = false
    }

    // MARK: Devices

    func refreshDevices() {
        let list = CA.outputDevices()
        var cfgs = configs
        for d in list where cfgs[d.uid] == nil {
            cfgs[d.uid] = Self.defaultConfig(for: d)
        }
        devices = list
        surroundInputs = CA.surroundCapableInputs()
        if cfgs != configs { configs = cfgs }
        if running {
            let present = Set(list.map(\.uid))
            if let lost = activeUIDs.first(where: { !present.contains($0) }) {
                let name = engine.slots.first { $0.uid == lost }?.name ?? "A speaker"
                stop()
                status = "\(name) disconnected. Reconnect it and press Start."
            }
        }
    }

    /// Your setup by default: JBL on the left, MacBook in the middle (stereo), Spark on the right.
    static func defaultConfig(for d: AudioDeviceInfo) -> SpeakerConfig {
        var c = SpeakerConfig()
        let n = d.name.lowercased()
        if d.isBuiltIn {
            c.enabled = true; c.azimuth = 0; c.stereoPair = true; c.spread = 15
        } else if n.contains("jbl") || n.contains("go 4") || n.contains("go4") {
            c.enabled = true; c.azimuth = -45
        } else if n.contains("spark") {
            c.enabled = true; c.azimuth = 45
        }
        return c
    }

    func refreshProcesses() {
        processes = CA.audioProcesses()
    }

    // MARK: Engine control

    func start() {
        let devs = activeDevices
        guard !devs.isEmpty else {
            status = "Turn on at least one speaker."
            return
        }
        if devs.count > RenderState.maxSlots {
            status = "Max \(RenderState.maxSlots) speakers."
        }
        let capture = tapBlocked ? SyncEngine.Capture.none : source.capture
        let clock = clockUID
        if source.isSurround { configureSurroundDevice() } else { restoreDefaultOutput() }
        starting = true
        status = "Starting…"
        engineQueue.async { [weak self, engine] in
            do {
                try engine.start(slots: devs, clockUID: clock, capture: capture)
                DispatchQueue.main.async { self?.didStart() }
            } catch {
                DispatchQueue.main.async {
                    self?.starting = false
                    self?.running = false
                    self?.status = error.localizedDescription
                    self?.scheduleBroadcast()
                }
            }
        }
    }

    private func didStart() {
        lastLayout = nil
        lastEQ = nil
        lastBass = nil
        lastTone = nil
        starting = false
        running = true
        activeUIDs = engine.slots.map(\.uid)
        if !isCalibrated { applyLatencyEstimate(markUncalibrated: false) }
        silentTapSince = nil
        lastFrame = -1
        lastFrameChange = Date()
        if source == .file { prepareFile() }
        pushParams()
        let rate = Int(engine.sampleRate / 1000)
        status = "Playing on \(activeUIDs.count) speaker\(activeUIDs.count == 1 ? "" : "s") · \(rate) kHz · clock: \(engine.clockName)"
        if tapBlocked {
            status = Self.tapBlockedMessage
            privacyHint = .systemAudio
        }
        scheduleBroadcast()
        if let p = pendingCalibration {
            pendingCalibration = nil
            // Give Bluetooth speakers a second to wake up before chirping.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.beginCalibration(verify: p.verify, phone: p.phone) }
        }
    }

    func stop() {
        stopSurroundCheck()
        restoreDefaultOutput()
        lipSync.deactivate()
        videoDelayMs = 0
        engineQueue.async { [engine] in engine.stop() }
        running = false
        starting = false
        activeUIDs = []
        status = "Stopped"
        if calibPhase != .idle && calibPhase != .done { calibPhase = .idle }
        scheduleBroadcast()
    }

    /// Called at quit: put the Mac's output back and tear everything down synchronously.
    func shutdown() {
        restoreDefaultOutput()
        lipSync.deactivate()
        engine.stop()
    }

    /// Makes the virtual device a 5.1/7.1/7.1.4 "speaker system" and routes the Mac's audio into it.
    private func configureSurroundDevice() {
        guard case .surround(let uid, _) = source, let dev = CA.device(forUID: uid) else { return }
        // Take the lip-sync device out first so it isn't remembered as the output to go back to.
        lipSync.deactivate()
        videoDelayMs = 0
        let chans = CA.channelCount(dev, scope: kAudioObjectPropertyScopeOutput)
        let err = CA.setPreferredLayout(dev, format: surroundFormat, totalChannels: chans)
        if err != noErr { print("SpeakerSync: couldn't set speaker layout (\(err))") }
        let current = CA.defaultOutput()
        if current != dev {
            if previousDefaultOutput == nil { previousDefaultOutput = current }
            CA.setDefaultOutput(dev)
        }
    }

    private func restoreDefaultOutput() {
        guard let prev = previousDefaultOutput else { return }
        previousDefaultOutput = nil
        if CA.ids(CA.system, CA.addr(kAudioHardwarePropertyDevices)).contains(prev) {
            CA.setDefaultOutput(prev)
        }
    }

    func toggle() {
        if running || starting {
            stop()
        } else {
            tapBlocked = false
            stallRestarts.removeAll()
            start()
        }
    }

    private func configsChanged(_ old: [String: SpeakerConfig]) {
        guard !loading else { return }
        save()
        pushParams()
        scheduleBroadcast()
        if running && !starting {
            let enabledNow = Set(activeDevices.map(\.uid))
            if enabledNow != Set(activeUIDs) {
                // New speaker set: restart with fresh latency estimates for anything uncalibrated.
                start()
            }
        }
    }

    private func sourceChanged(_ old: SourceChoice) {
        if source == .file && fileURL == nil {
            DispatchQueue.main.async { self.pickFile() }
        }
        if old.isSurround && !source.isSurround { restoreDefaultOutput() }
        if running && source.capture != old.capture {
            start()
        } else {
            if source == .file { prepareFile() }
            pushParams()
        }
        scheduleBroadcast()
    }

    func pushParams() {
        let rs = engine.rs
        let rate = engine.sampleRate
        var layout: [SlotLayout] = []
        let eff = effectiveDelays()
        for (i, uid) in activeUIDs.enumerated() where i < RenderState.maxSlots {
            let c = configs[uid] ?? SpeakerConfig()
            let chs = engine.slots.first { $0.uid == uid }?.outputChannels ?? 2
            layout.append(SlotLayout(azimuth: c.azimuth, stereoPair: c.stereoPair, spread: c.spread, channels: chs))
            rs.targetGain[i] = c.muted ? 0 : Float(pow(10, c.gainDB / 20))
            rs.setBass(slot: i, db: c.bassDB)
            let frames = Int((eff[uid] ?? 0) / 1000 * rate)
            rs.targetDelay[i] = Int32(min(frames, RenderState.maxDelayFrames))
        }
        // With a bass speaker, "bass to all" has nothing left to do (the crossover already took the bass).
        var up = upmix
        if bass.on && bassSlotIndex != nil { up.bassToAll = false }
        if lastLayout == nil || lastLayout!.0 != layout || lastLayout!.1 != up {
            rs.setLayout(layout, settings: up)
            lastLayout = (layout, up)
        }
        let bi = bassSlotIndex ?? -1
        if lastBass == nil || lastBass!.0 != bass || lastBass!.1 != bi || lastBass!.2 != engine.sampleRate {
            rs.setBassManagement(on: bass.on && bi >= 0, slot: bi, crossoverHz: bass.crossoverHz,
                                 levelDB: bass.levelDB, sampleRate: engine.sampleRate)
            lastBass = (bass, bi, engine.sampleRate)
        }
        rs.masterTarget = Float(pow(10, masterDB / 20))
        let toneGains = activeUIDs.prefix(RenderState.maxSlots).map { tone.on ? configs[$0]?.toneDB : nil }
        if lastTone == nil || lastTone!.0 != toneGains || lastTone!.1 != engine.sampleRate {
            for (i, g) in toneGains.enumerated() { rs.setTone(slot: i, gainsDB: g, sampleRate: engine.sampleRate) }
            lastTone = (toneGains, engine.sampleRate)
        }
        if lastEQ == nil || lastEQ!.0 != eq || lastEQ!.1 != engine.sampleRate {
            rs.setMasterEQ(eq, sampleRate: engine.sampleRate)
            lastEQ = (eq, engine.sampleRate)
        }
        rs.filePlaying = filePlaying
        switch source {
        case .system, .app: rs.source = .tap
        case .file: rs.source = fileData == nil ? .silence : .file
        case .noise: rs.source = .noise
        case .orbit: rs.source = .orbit
        case .surround: rs.source = .multichannel
        }
        rs.setDiscreteChannels(surroundFormat.channels.map { ($0.azimuth, $0.kind, $0.gain) })
        scheduleLipSync()
    }

    // MARK: Bass management

    /// The speaker that plays the deep bass: your pick if it's on, otherwise the most capable guess
    /// (a Spark, then the built-in speakers, then anything that isn't a tiny "Go" or "Clip" speaker).
    var bassSpeakerUID: String? {
        let on = running ? activeUIDs : activeDevices.map(\.uid)
        guard on.count > 1 else { return nil }
        if let u = bass.speakerUID, on.contains(u) { return u }
        return Self.autoBassSpeaker(on.compactMap { uid in devices.first { $0.uid == uid } })
    }

    static func autoBassSpeaker(_ devs: [AudioDeviceInfo]) -> String? {
        func score(_ d: AudioDeviceInfo) -> Int {
            let n = d.name.lowercased()
            if n.contains("spark") { return 3 }
            if d.isBuiltIn { return 2 }
            if n.contains("go") || n.contains("clip") || n.contains("mini") { return 0 }
            return 1
        }
        return devs.max { score($0) < score($1) }?.uid
    }

    private var bassSlotIndex: Int? {
        guard let u = bassSpeakerUID, let i = activeUIDs.firstIndex(of: u), i < RenderState.maxSlots else { return nil }
        return i
    }

    /// Measured alignment + manual nudge per speaker, shifted so the earliest is 0 ms.
    /// A negative nudge on the slowest speaker therefore delays all the others instead.
    func effectiveDelays() -> [String: Double] {
        let uids = running ? activeUIDs : activeDevices.map(\.uid)
        var raw: [String: Double] = [:]
        for u in uids {
            let c = configs[u] ?? SpeakerConfig()
            raw[u] = c.alignMs + c.trimMs
        }
        let shift = min(0, raw.values.min() ?? 0)
        return raw.mapValues { min($0 - shift, Double(RenderState.maxDelayFrames) / max(engine.sampleRate, 1) * 1000) }
    }

    // MARK: Video lip-sync

    private func scheduleLipSync() {
        guard !lipSyncScheduled else { return }
        lipSyncScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.lipSyncScheduled = false
            self?.updateLipSync()
        }
    }

    /// How long after a player hands audio to the Mac it is actually heard, minus what the
    /// built-in speakers already report. All speakers are aligned, so the built-in speakers'
    /// arrival time (their own latency + the delay we add) is everyone's arrival time.
    func autoVideoDelayMs(builtIn: AudioDeviceInfo) -> Double {
        let eff = effectiveDelays()
        let arrival: Double
        if activeUIDs.contains(builtIn.uid), let d = eff[builtIn.uid] {
            arrival = builtIn.latencyMs + d
        } else {
            arrival = activeUIDs.compactMap { uid in
                devices.first { $0.uid == uid }.map { $0.latencyMs + (eff[uid] ?? 0) }
            }.max() ?? builtIn.latencyMs
        }
        let rate = max(engine.sampleRate, 1)
        // Tap -> engine -> speaker costs about two IO cycles; 3D mode adds the STFT window.
        var pipeline = 2 * Double(engine.ioBufferFrames) / rate * 1000 + 5
        if upmix.mode == .surround { pipeline += Double(RenderState.processingLatency) / rate * 1000 }
        return arrival + pipeline - builtIn.latencyMs
    }

    func updateLipSync() {
        guard running, !starting, lipSyncOn, source == .system, !tapBlocked,
              let builtIn = devices.first(where: \.isBuiltIn) else {
            lipSync.deactivate()
            videoDelayMs = 0
            return
        }
        let extra = max(0, autoVideoDelayMs(builtIn: builtIn) + videoAdjustMs)
        let rate = CA.nominalRate(builtIn.objectID)
        lipSync.activate(subUID: builtIn.uid, extraMs: extra, sampleRate: rate > 0 ? rate : engine.sampleRate)
        videoDelayMs = lipSync.isActive ? builtIn.latencyMs + lipSync.appliedMs : 0
    }

    // MARK: Watchdog

    private var engineStalled: Bool { running && !starting && lastFrame >= 0 && Date().timeIntervalSince(lastFrameChange) > 0.5 }

    private func checkEngineAlive() {
        guard running, !starting else { return }
        let f = engine.rs.frameCounter
        if f != lastFrame {
            lastFrame = f
            lastFrameChange = Date()
            return
        }
        guard Date().timeIntervalSince(lastFrameChange) > 2 else { return }
        stallRestarts.removeAll { Date().timeIntervalSince($0) > 60 }
        Self.log.error("engine stalled at frame \(f); restarts in the last minute: \(self.stallRestarts.count)")
        if stallRestarts.count >= 3 {
            stop()
            status = "Audio stopped flowing and restarting didn't help. Check the speakers are on and connected, then press Start."
            return
        }
        // A tap macOS won't allow keeps the aggregate from ever running (frame 0). Run without it.
        if f == 0, !tapBlocked, source.capture != .none {
            Self.log.error("no IO with the system-audio tap; restarting without it (permission?)")
            tapBlocked = true
            stallRestarts.removeAll()
        }
        stallRestarts.append(Date())
        if case .recording(_, _, let viaPhone) = calibPhase {
            if viaPhone {
                calibPhase = .failed("Audio hiccup during calibration — calibrate again.")
            } else if let plan = currentPlan {
                _ = micRecorder?.stop()
                micRecorder = nil
                pendingCalibration = (plan.useCurrentDelays, nil)
            }
        }
        status = "Audio stopped flowing — restarting…"
        start()
    }

    /// Before calibration: align using the latencies CoreAudio reports (often decent for Bluetooth, never exact).
    func applyLatencyEstimate(markUncalibrated: Bool = true) {
        let devs = activeDevices
        let maxL = devs.map(\.latencyMs).max() ?? 0
        var cfgs = configs
        for d in devs {
            cfgs[d.uid]?.alignMs = (maxL - d.latencyMs).rounded()
            if markUncalibrated { cfgs[d.uid]?.trimMs = 0 }
        }
        if markUncalibrated { calibratedSet = []; lastMeasurements = [] }
        configs = cfgs
    }

    func identify(_ uid: String, seconds: Double = 1.5) {
        guard running, let i = activeUIDs.firstIndex(of: uid) else { return }
        let rs = engine.rs
        rs.identifyEnd = rs.frameCounter + Int64(seconds * engine.sampleRate)
        rs.identifySlot = Int32(i)
    }

    // MARK: Surround check

    /// Receiver-style test: noise plays on each speaker in turn (through its level and EQ), so you
    /// can hear that they're equally loud and come from where the map says, and trim by ear.
    func startSurroundCheck() {
        guard running, let first = activeUIDs.first else { return }
        checkHold = false
        playCheck(first)
        checkTimer?.invalidate()
        checkTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, let cur = self.checkUID else { return }
            self.playCheck(self.checkHold ? cur : self.neighbour(of: cur, step: 1))
        }
    }

    func stopSurroundCheck() {
        checkTimer?.invalidate()
        checkTimer = nil
        checkUID = nil
        engine.rs.identifySlot = -1
    }

    /// Jump to the previous/next speaker (and restart the 2 s rhythm from there).
    func stepSurroundCheck(_ step: Int) {
        guard let cur = checkUID else { return }
        playCheck(neighbour(of: cur, step: step))
        checkTimer?.fireDate = Date().addingTimeInterval(2.0)
    }

    func selectCheck(_ uid: String) {
        guard checkUID != nil else { return }
        playCheck(uid)
        checkTimer?.fireDate = Date().addingTimeInterval(2.0)
    }

    private func playCheck(_ uid: String) {
        guard running else { stopSurroundCheck(); return }
        checkUID = uid
        identify(uid, seconds: 1.6)
    }

    private func neighbour(of uid: String, step: Int) -> String {
        let ids = activeUIDs
        guard let i = ids.firstIndex(of: uid), !ids.isEmpty else { return ids.first ?? uid }
        return ids[((i + step) % ids.count + ids.count) % ids.count]
    }

    func nudgeGain(_ uid: String, by db: Double) {
        guard var c = configs[uid] else { return }
        c.gainDB = max(-30, min(6, ((c.gainDB + db) * 10).rounded() / 10))
        configs[uid] = c
    }

    func resetTone() {
        var cfgs = configs
        for k in cfgs.keys { cfgs[k]?.toneDB = nil }
        configs = cfgs
        lastSetupSummary = nil
    }

    // MARK: File source

    func pickFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            fileURL = url
            fileData = nil
            prepareFile()
        } else if fileURL == nil {
            source = .noise
        }
    }

    private func prepareFile() {
        guard let url = fileURL else { return }
        let rate = running ? engine.sampleRate : 48000
        if let f = fileData, f.url == url, f.rate == rate { return }
        status = "Loading \(url.lastPathComponent)…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let (l, r) = try AudioFileLoader.load(url, sampleRate: rate)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.engine.rs.setFile(left: l, right: r)
                    self.fileData = (url, rate)
                    self.pushParams()
                    self.status = self.running ? "Playing \(url.lastPathComponent)" : "Loaded \(url.lastPathComponent)"
                }
            } catch {
                DispatchQueue.main.async { self?.status = "Couldn't open file: \(error.localizedDescription)" }
            }
        }
    }

    // MARK: Calibration

    func beginCalibration(verify: Bool, phone: LineConnection<ClientMessage>?, direction: Bool = false) {
        if direction && !running {
            phone?.send(ServerMessage.error("Start SpeakerSync on the Mac first."))
            return
        }
        if !running {
            pendingCalibration = (verify, phone)
            if !starting { start() }
            return
        }
        guard !starting else { return }
        if engineStalled {
            Self.log.error("engine not running at calibration start; restarting")
            pendingCalibration = (verify, phone)
            start()
            return
        }
        let names = activeUIDs.map { uid in engine.slots.first { $0.uid == uid }?.name ?? uid }
        var plan = CalibrationPlan(id: UUID(), slotIDs: activeUIDs, slotNames: names, useCurrentDelays: verify)
        if direction {
            // Short pass the phone records in stereo to hear which way each speaker is.
            plan.direction = true
            plan.reps = 3
        } else if !verify && (tone.on || tone.autoBass) {
            // Full setup: a sweep per speaker for tone matching and the bass crossover/level.
            plan.sweepDuration = 1.5
        }
        stopSurroundCheck()
        currentPlan = plan
        planFromPhone = phone != nil
        if let phone {
            calibPhase = .waitingForPhone
            phone.send(ServerMessage.calibrationPlan(plan))
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                if self?.calibPhase == .waitingForPhone, self?.currentPlan?.id == plan.id {
                    self?.calibPhase = .failed("The iPhone didn't start recording. Check microphone permission.")
                }
            }
        } else {
            MicRecorder.requestPermission { [weak self] ok in
                guard let self else { return }
                guard ok else { self.calibPhase = .failed(MicRecorder.RecorderError.denied.localizedDescription); return }
                let rec = MicRecorder()
                do {
                    try rec.start()
                } catch {
                    self.calibPhase = .failed(error.localizedDescription)
                    return
                }
                self.micRecorder = rec
                self.engine.startCalibration(plan)
                self.calibPhase = .recording(start: Date(), duration: plan.recordDuration, viaPhone: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + plan.recordDuration) {
                    guard self.micRecorder === rec else { return }
                    let samples = rec.stop()
                    self.micRecorder = nil
                    self.analyze(samples, sampleRate: rec.sampleRate, plan: plan)
                }
            }
        }
    }

    enum PrivacyPane: String {
        case microphone = "Privacy_Microphone"
        case systemAudio = "Privacy_ScreenCapture"
    }
    @Published var privacyHint: PrivacyPane?
    private var silentTapSince: Date?

    func openPrivacySettings(_ pane: PrivacyPane) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func analyze(_ samples: [Float], sampleRate: Double, plan: CalibrationPlan) {
        let peak = samples.lazy.map { abs($0) }.max() ?? 0
        Self.log.notice("calibration recording: \(samples.count) samples @ \(sampleRate), peak \(peak), engine frame \(self.engine.rs.frameCounter)")
        DispatchQueue.global(qos: .utility).async { Self.saveDebugRecording(samples, sampleRate: sampleRate) }
        // A permission problem shows up as perfect digital silence, not as quiet sound.
        if (samples.lazy.map { abs($0) }.max() ?? 0) < 1e-5 {
            privacyHint = .microphone
            calibPhase = .failed("The microphone recorded pure silence — macOS is blocking it. Allow SpeakerSync under Privacy & Security › Microphone, then calibrate again.")
            return
        }
        calibPhase = .analyzing
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let result = try CalibrationAnalyzer.analyze(recording: samples, sampleRate: sampleRate, plan: plan)
                for m in result.measurements {
                    Self.log.notice("measured \(m.name, privacy: .public): \(m.offsetMs) ms, \(m.levelDB) dB, snr \(m.snrDB), jitter \(m.jitterMs), ok \(m.ok)")
                }
                DispatchQueue.main.async { self?.applyCalibration(result) }
            } catch {
                DispatchQueue.main.async { self?.calibPhase = .failed(error.localizedDescription) }
            }
        }
    }

    /// Last Mac-mic calibration recording, for debugging: ~/Library/Caches/SpeakerSync/last-calibration.wav
    private static func saveDebugRecording(_ samples: [Float], sampleRate: Double) {
        guard !samples.isEmpty,
              let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent("SpeakerSync", isDirectory: true),
              let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("last-calibration.wav")
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try? FileManager.default.removeItem(at: url)
        if let f = try? AVAudioFile(forWriting: url, settings: fmt.settings) { try? f.write(from: buf) }
    }

    /// Delay every speaker so its sound arrives at the mic at the same moment as the slowest one.
    /// Whether the plan being measured is recorded on the iPhone (at the listening spot).
    private var planFromPhone = false

    func applyCalibration(_ result: CalibrationResult) {
        guard let plan = currentPlan, plan.id == result.planID else { return }
        lastMeasurements = result.measurements
        let bad = result.measurements.filter { !$0.ok }
        let good = result.measurements.filter(\.ok)
        // Apply whatever was measured well; only give up if fewer than two speakers were heard.
        guard good.count >= 2 || (good.count == 1 && result.measurements.count == 1) else {
            calibPhase = .failed(CalibrationError.speakersNotHeard(bad.map(\.name)).localizedDescription)
            server.broadcast(.error(CalibrationError.speakersNotHeard(bad.map(\.name)).localizedDescription))
            return
        }
        let maxO = good.map(\.offsetMs).max() ?? 0
        let minLevel = good.map(\.levelDB).min() ?? 0
        var newDelay: [String: Double] = [:]
        let eff = effectiveDelays()
        for m in good {
            let applied = plan.useCurrentDelays ? (eff[m.id] ?? 0) : 0
            newDelay[m.id] = applied + maxO - m.offsetMs
        }
        let minD = newDelay.values.min() ?? 0
        var cfgs = configs
        for m in good {
            cfgs[m.id]?.alignMs = (((newDelay[m.id] ?? 0) - minD) * 10).rounded() / 10
            cfgs[m.id]?.trimMs = 0
            // Only trust levels measured at the listening spot (iPhone). The Mac's mic sits next to
            // the MacBook speakers and would wildly overestimate them. Cap the correction too.
            if matchLevels && planFromPhone {
                cfgs[m.id]?.gainDB = max(-10, min(0, ((minLevel - m.levelDB) * 10).rounded() / 10))
            }
        }
        let summary = applyToneAndBass(result, into: &cfgs)
        configs = cfgs
        calibratedSet = Set(good.map(\.id))
        if plan.sweepDuration != nil { lastSetupSummary = summary }
        save()
        calibPhase = bad.isEmpty ? .done
            : .failed("Synced \(good.count) speakers. Couldn't reliably hear \(bad.map(\.name).joined(separator: ", ")) — turn it up and calibrate again.")
        server.broadcast(.calibrationApplied(result.measurements))
        scheduleBroadcast()
    }

    /// Tone matching and automatic bass setup from the sweeps. Returns a one-line summary.
    private func applyToneAndBass(_ result: CalibrationResult, into cfgs: inout [String: SpeakerConfig]) -> String? {
        let ms = result.measurements
        let responses = ms.map { $0.ok ? $0.responseDB : nil }
        guard responses.contains(where: { $0 != nil }) else { return nil }
        var parts: [String] = []
        let bi = bassSpeakerUID.flatMap { uid in ms.firstIndex { $0.id == uid } }
        if tone.autoBass, bass.on, let bi, let setup = ToneMatch.bassSetup(responses, bassIndex: bi) {
            var b = bass
            b.crossoverHz = setup.crossoverHz
            b.levelDB = setup.levelDB
            bass = b
            parts.append(String(format: "Bass: %@ below %.0f Hz, %+.1f dB", ms[bi].name, setup.crossoverHz, setup.levelDB))
        }
        if tone.on {
            let corr = ToneMatch.corrections(responses, bassIndex: bass.on ? bi : nil,
                                             crossoverHz: bass.on && bi != nil ? bass.crossoverHz : nil)
            var n = 0
            for (k, m) in ms.enumerated() {
                guard let c = corr[k] else { continue }
                cfgs[m.id]?.toneDB = c
                n += 1
                Self.log.notice("tone \(m.name, privacy: .public): \(c.map { String(format: "%+.1f", $0) }.joined(separator: " "), privacy: .public)")
            }
            if n > 0 { parts.insert("Tone matched \(n) speaker\(n == 1 ? "" : "s")", at: 0) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: iPhone remote

    private func handle(_ msg: ClientMessage, from conn: LineConnection<ClientMessage>) {
        switch msg {
        case .hello(let name):
            conn.peerName = name
            phones = server.clients.map(\.peerName)
            conn.send(ServerMessage.state(sessionState()))
        case .startCalibration(let verify):
            beginCalibration(verify: verify, phone: conn)
        case .recordingStarted(let id):
            guard let plan = currentPlan, plan.id == id else { return }
            engine.startCalibration(plan)
            calibPhase = .recording(start: Date(), duration: plan.recordDuration, viaPhone: true)
        case .calibrationResult(let r):
            applyCalibration(r)
        case .calibrationFailed(_, let reason):
            calibPhase = .failed(reason)
        case .startDirectionPass:
            beginCalibration(verify: false, phone: conn, direction: true)
        case .directionPassDone(let id, let heading, let cues):
            for c in cues {
                let name = engine.slots.first { $0.uid == c.slotID }?.name ?? c.slotID
                Self.log.notice("direction \(name, privacy: .public): itd \(c.itdMs ?? .nan) ms, ild \(c.ildDB ?? .nan) dB, heading \(heading)")
            }
            if currentPlan?.id == id { calibPhase = calibratedSet.isEmpty ? .idle : .done }
        case .setTrim(let id, let ms):
            configs[id]?.trimMs = max(-400, min(400, ms))
        case .setGain(let id, let db):
            configs[id]?.gainDB = db
        case .setMuted(let id, let muted):
            configs[id]?.muted = muted
        case .identify(let id):
            identify(id)
        case .setAzimuth(let id, let az):
            configs[id]?.azimuth = Placement.normalize(az.rounded())
        case .setMaster(let db):
            masterDB = db
        case .setRunning(let on):
            if on && !running { start() } else if !on && running { stop() }
        case .setUpmix(let u):
            upmix = u
        case .orbitTest(let on):
            setOrbit(on)
        }
    }

    func setOrbit(_ on: Bool) {
        if on {
            if source != .orbit { sourceBeforeOrbit = source }
            source = .orbit
            if !running && !starting { start() }
        } else if source == .orbit {
            source = sourceBeforeOrbit == .orbit ? .system : sourceBeforeOrbit
        }
    }

    func sessionState() -> SessionState {
        let slots = activeDevices.map { d -> SlotInfo in
            let c = configs[d.uid] ?? SpeakerConfig()
            return SlotInfo(id: d.uid, name: d.name, azimuth: c.azimuth, stereoPair: c.stereoPair, isBluetooth: d.isBluetooth,
                            alignMs: c.alignMs, trimMs: c.trimMs, gainDB: c.gainDB, muted: c.muted,
                            reportedLatencyMs: d.latencyMs)
        }
        return SessionState(macName: Host.current().localizedName ?? "Mac", running: running,
                            sampleRate: engine.sampleRate, masterDB: masterDB, sourceName: source.label,
                            calibrated: isCalibrated, upmix: upmix, orbitTest: source == .orbit, slots: slots)
    }

    private func scheduleBroadcast() {
        guard !broadcastScheduled else { return }
        broadcastScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.broadcastScheduled = false
            self.server.broadcast(.state(self.sessionState()))
        }
    }

    // MARK: Meters

    private func tickMeters() {
        guard running else {
            if meters.input != 0 { meters.input = 0; meters.slot = [:] }
            return
        }
        checkEngineAlive()
        let rs = engine.rs
        // Meters only drive the window. When it's hidden, minimised or covered, skip them:
        // redrawing them is most of the app's CPU while it plays.
        let visible = NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
        if visible {
            var m: [String: Float] = [:]
            for (i, uid) in activeUIDs.enumerated() where i < RenderState.maxSlots { m[uid] = rs.slotPeak[i] }
            setIfChanged(\.slot, m)
            setIfChanged(\.input, rs.inputPeak)
        }
        // System audio capture that stays at exact zero usually means the permission is missing.
        if case .system = source, rs.inputPeak == 0 {
            if silentTapSince == nil { silentTapSince = Date() }
            if let t = silentTapSince, Date().timeIntervalSince(t) > 6, privacyHint == nil {
                privacyHint = .systemAudio
                status = "No system audio arriving. Play something — or allow SpeakerSync under Privacy & Security › Screen & System Audio Recording."
            }
        } else {
            silentTapSince = nil
            if privacyHint == .systemAudio { privacyHint = nil }
        }
        guard visible else { return }
        setIfChanged(\.fileProgress, rs.fileProgress)
        setIfChanged(\.orbitAzimuth, source == .orbit ? Double(rs.orbitAzimuth) : nil)
        if source.isSurround {
            setIfChanged(\.inChannels, (0..<surroundFormat.channels.count).map { rs.inChPeak[$0] })
            setIfChanged(\.discrete, rs.discreteActive)
        }
    }

    /// Publishing an unchanged value still makes every meter view redraw.
    private func setIfChanged<T: Equatable>(_ key: ReferenceWritableKeyPath<Meters, T>, _ value: T) {
        if meters[keyPath: key] != value { meters[keyPath: key] = value }
    }

    // MARK: Persistence

    private func save() {
        guard !loading else { return }
        let d = UserDefaults.standard
        if let data = try? JSONEncoder().encode(configs) { d.set(data, forKey: "configs.v2") }
        if let data = try? JSONEncoder().encode(upmix) { d.set(data, forKey: "upmix.v2") }
        d.set(masterDB, forKey: "masterDB")
        d.set(surroundFormat.rawValue, forKey: "surroundFormat")
        d.set(clockUID, forKey: "clockUID")
        d.set(matchLevels, forKey: "matchLevels")
        d.set(Array(calibratedSet), forKey: "calibratedSet")
        d.set(lipSyncOn, forKey: "lipSyncOn")
        if let data = try? JSONEncoder().encode(eq) { d.set(data, forKey: "eq.v1") }
        if let data = try? JSONEncoder().encode(bass) { d.set(data, forKey: "bass.v1") }
        if let data = try? JSONEncoder().encode(tone) { d.set(data, forKey: "tone.v1") }
        d.set(videoAdjustMs, forKey: "videoAdjustMs")
    }

    private func load() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "configs.v2"), var c = try? JSONDecoder().decode([String: SpeakerConfig].self, from: data) {
            // Undo the bad Mac-mic level matching from earlier versions.
            for k in c.keys where c[k]!.gainDB <= -20 { c[k]!.gainDB = 0 }
            // Drop settings saved for macOS-internal helper devices by older versions.
            for k in c.keys where CA.isInternalDevice(k) { c[k] = nil }
            configs = c
        }
        if let data = d.data(forKey: "upmix.v2"), let u = try? JSONDecoder().decode(UpmixSettings.self, from: data) {
            upmix = u
        }
        if d.object(forKey: "masterDB") != nil { masterDB = d.double(forKey: "masterDB") }
        if let f = d.string(forKey: "surroundFormat").flatMap(SurroundFormat.init(rawValue:)) { surroundFormat = f }
        if d.object(forKey: "matchLevels") != nil { matchLevels = d.bool(forKey: "matchLevels") }
        clockUID = d.string(forKey: "clockUID")
        calibratedSet = Set(d.stringArray(forKey: "calibratedSet") ?? [])
        if let data = d.data(forKey: "eq.v1"), let e = try? JSONDecoder().decode(EQSettings.self, from: data) { eq = e }
        if let data = d.data(forKey: "bass.v1"), let b = try? JSONDecoder().decode(BassSettings.self, from: data) { bass = b }
        if let data = d.data(forKey: "tone.v1"), let t = try? JSONDecoder().decode(ToneSettings.self, from: data) { tone = t }
        if d.object(forKey: "lipSyncOn") != nil { lipSyncOn = d.bool(forKey: "lipSyncOn") }
        videoAdjustMs = d.double(forKey: "videoAdjustMs")
    }
}
