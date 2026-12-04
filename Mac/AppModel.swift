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
    /// Low-shelf bass EQ (below ~250 Hz), dB, ±6.
    var bassDB: Double = 0
    /// Legacy 9-band tone-matching EQ from calibration: dB per `ToneMatch.eqBands`. nil = none.
    var toneDB: [Double]?
    /// Schroeder-aware parametric Room EQ filters (up to 9 bands). Preferred over `toneDB` when present.
    var toneFilters: [ParametricBand]?
    /// CoreAudio reported latency (ms) at the time this speaker was last calibrated (detects BT shifts).
    var calibratedReportedLatencyMs: Double?
    /// Same, without the I/O buffer term (`CA.outputLatencyFramesExcludingBuffer`): what reconnect shifts compare.
    var calibratedTransportLatencyMs: Double?
    /// Seat-minus-Mac-mic arrival difference (ms) measured during dual-record iPhone calibration,
    /// enabling 2.5-second no-iPhone Mac-mic Quick Re-Sync after Bluetooth reconnects.
    var macMicGeomOffsetMs: Double?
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
        bassDB = max(-6, min(6, try c.decodeIfPresent(Double.self, forKey: .bassDB) ?? bassDB))
        toneDB = try c.decodeIfPresent([Double].self, forKey: .toneDB)
        toneFilters = try c.decodeIfPresent([ParametricBand].self, forKey: .toneFilters)
        calibratedReportedLatencyMs = try c.decodeIfPresent(Double.self, forKey: .calibratedReportedLatencyMs)
        calibratedTransportLatencyMs = try c.decodeIfPresent(Double.self, forKey: .calibratedTransportLatencyMs)
        macMicGeomOffsetMs = try c.decodeIfPresent(Double.self, forKey: .macMicGeomOffsetMs)
    }
}

enum SourceChoice: Hashable {
    case system
    case app(AudioObjectID, String)
    case file
    case noise
    case orbit
    case channelWalk
    /// Discrete 5.1 / 7.1 / 7.1.4 from a virtual surround device (uid, name).
    case surround(String, String)

    var label: String {
        switch self {
        case .system: "System audio"
        case .app(_, let name): name
        case .file: "Audio file"
        case .noise: "Test noise"
        case .orbit: "Circling test sound"
        case .channelWalk: "Channel walk"
        case .surround(_, let name): "Surround in: \(name)"
        }
    }

    var sourceID: String {
        switch self {
        case .system: "system"
        case .app(let obj, _): "app:\(obj)"
        case .file: "file"
        case .noise: "noise"
        case .orbit: "orbit"
        case .channelWalk: "channelWalk"
        case .surround(let uid, _): "surround:\(uid)"
        }
    }

    var isSurround: Bool { if case .surround = self { return true } else { return false } }
    var isTestSource: Bool { self == .orbit || self == .channelWalk || self == .noise }

    var capture: SyncEngine.Capture {
        switch self {
        case .system: .system
        case .app(let obj, _): .process(obj)
        case .file, .noise, .orbit, .channelWalk: .none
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

    var inProgress: Bool {
        switch self {
        case .waitingForPhone, .recording, .analyzing: true
        default: false
        }
    }
}

final class Meters: ObservableObject {
    @Published var slot: [String: Float] = [:]
    @Published var input: Float = 0
    @Published var fileProgress: Double = 0
    @Published var orbitAzimuth: Double?
    @Published var inChannels: [Float] = []
    @Published var discrete = false
    /// 36 angular bins (10° each, 0° = front, 90° = right) of real-time spatial energy.
    @Published var radarDirect: [Float] = Array(repeating: 0, count: RenderState.radarBins)
    @Published var radarAmbience: Float = 0
    @Published var radarSub: Float = 0
    /// Built-in 5.1/7.1/7.1.4 channel walk active target.
    @Published var testChannelIndex: Int? = nil
    @Published var testChannelAzimuth: Double? = nil
    @Published var testChannelIsLFE = false
    @Published var testChannelIsOverhead = false
    @Published var autoLevelGainDB: Float = 0
    @Published var limiterGainReductionDB: Float = 0
    @Published var autoLevelLUFS: Float = -70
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
    @Published var masterDB: Double = -3 {
        didSet {
            pushParams(); save(); scheduleBroadcast()
            syncVolumeToDriverIfNeeded()
        }
    }
    @Published var masterMuted = false {
        didSet {
            pushParams(); save(); scheduleBroadcast()
            syncVolumeToDriverIfNeeded()
        }
    }
    @Published var bypassMode: BypassMode = .normal {
        didSet { pushParams(); scheduleBroadcast() }
    }
    @Published var upmix = UpmixSettings() { didSet { pushParams(); save(); scheduleBroadcast() } }
    @Published var upmixPreset: UpmixPreset = .balanced { didSet { pushParams(); save(); scheduleBroadcast() } }
    @Published var eq = EQSettings() { didSet { pushParams(); save(); scheduleBroadcast() } }
    @Published var bass = BassSettings() { didSet { pushParams(); save(); scheduleBroadcast() } }
    @Published var tone = ToneSettings() { didSet { pushParams(); save(); scheduleBroadcast() } }
    @Published var autoLevel = AutoLevelSettings() { didSet { pushParams(); save(); scheduleBroadcast() } }
    /// What the last calibration set besides timing, e.g. "Room EQ 3 speakers · Bass 90 Hz, +2 dB".
    @Published var lastSetupSummary: String?
    /// Surround check: the speaker playing test noise right now, and whether it stays on it.
    @Published private(set) var checkUID: String?
    @Published var checkHold = false
    private var checkTimer: Timer?
    private var lastBass: (BassSettings, Int, Double)?
    private var lastEQ: (EQSettings, Double)?
    private var lastToneKey: String?
    @Published var surroundInputs: [InputDeviceInfo] = []
    @Published var surroundFormat: SurroundFormat = .s714 {
        didSet {
            save()
            if source.isSurround { configureSurroundDevice(); pushParams() }
            if source == .channelWalk { engine.rs.startChannelWalk(format: surroundFormat) }
            scheduleBroadcast()
        }
    }
    @Published var showSurroundHelp = false
    private var previousDefaultOutput: AudioObjectID?
    @Published var fileURL: URL?
    @Published var filePlaying = true { didSet { pushParams(); scheduleBroadcast() } }
    @Published var clockUID: String? { didSet { if oldValue != clockUID { save(); if running { start() } } } }
    @Published var calibPhase: CalibPhase = .idle {
        didSet {
            // A calibration that raised the bass speaker's volume but didn't finish puts it back.
            switch calibPhase {
            case .failed, .idle: restoreBassSpeakerVolume()
            default: break
            }
            // A phone that asked for a quick re-sync hears how it ended.
            if let c = quickResyncRequester {
                if case .failed(let msg) = calibPhase { c.send(ServerMessage.error(msg)); quickResyncRequester = nil }
                else if calibPhase == .done { quickResyncRequester = nil }
            }
        }
    }
    private var headroomRestore: (dev: AudioObjectID, volume: Float)?
    private weak var quickResyncRequester: LineConnection<ClientMessage>?
    @Published var lastMeasurements: [SlotMeasurement] = []
    @Published var lastResponsesByUID: [String: [Double?]] = [:]
    @Published var lastImpulsesByUID: [String: [Double]] = [:]
    @Published var lastRepOffsetsByUID: [String: [Double]] = [:]
    @Published var lastTHDBassByUID: [String: Double] = [:]
    @Published var matchLevels = true { didSet { save() } }
    @Published var phones: [String] = []
    @Published var calibratedSet: Set<String> = []
    /// Make video players hold the picture back to match the speakers.
    @Published var lipSyncOn = true { didSet { save(); updateLipSync(); scheduleBroadcast() } }
    /// Manual correction on top of the automatic video delay (ms; + = hold video back more).
    @Published var videoAdjustMs: Double = 0 { didSet { save(); scheduleLipSync(); scheduleBroadcast() } }
    /// Total delay video players are told about (0 when lip-sync is off).
    @Published private(set) var videoDelayMs: Double = 0
    /// Hide the Dock icon when the main window is closed (menu-bar-only mode).
    @Published var hideDockIcon = false { didSet { save(); applyActivationPolicy() } }
    /// Warning when macOS's default mic is one of our active Bluetooth speakers (HFP mono downgrade risk).
    @Published var hfpMicWarning: String?
    /// Set when the surround input device didn't take the chosen 5.1/7.1/7.1.4 layout
    /// (e.g. "Surround device is set to 5.1 — rears/heights may be silent").
    @Published var surroundLayoutWarning: String?
    /// Bumped on every layout request so a late read-back of an older request is ignored.
    private var surroundLayoutCheckGen = 0
    /// Actionable prompt suggesting a 2.5 s Quick Re-Sync after a Bluetooth reconnect or latency shift.
    @Published var resyncPrompt: String? { didSet { scheduleBroadcast() } }
    /// Bluetooth speakers temporarily dropped during playback (uid -> name) that will auto-rejoin on return.
    @Published private(set) var detachedSpeakers: [String: String] = [:]
    /// Undoable toast shown when Bluetooth auto-switching activates a `RoomProfile`.
    @Published var autoSwitchToast: (name: String, previous: RoomProfile)?
    /// Optional placement tip after the turn-around pass (a wide gap across your left or right side).
    @Published private(set) var speakerHint: String? { didSet { scheduleBroadcast() } }
    /// True when the native `SpeakerSync.driver` HAL plugin is installed.
    @Published private(set) var driverInstalled = SpeakerSyncDriver.isInstalled
    /// Whether macOS Accessibility trust is granted for the fallback `CGEventTap` volume keys.
    @Published private(set) var volumeKeysGranted = VolumeKeyTap.hasPermission

    let lipSync = LipSyncDevice()
    let profileStore = RoomProfileStore()
    private let volumeKeyTap = VolumeKeyTap()
    private var driverVolumeObserver: SpeakerSyncDriver.VolumeObserver?
    private var syncingFromDriver = false
    private var lipSyncScheduled = false
    private static let log = Logger(subsystem: "com.speakersync.mac", category: "model")

    // Watchdog: CoreAudio can silently stop calling us (a Bluetooth speaker reconnecting, a rate change).
    private var lastFrame: Int64 = -1
    private var lastFrameChange = Date()
    private var stallRestarts: [Date] = []
    @Published private(set) var tapBlocked = false
    private static let tapBlockedMessage = "macOS is blocking system-audio capture. Turn SpeakerSync on under Privacy & Security › Screen & System Audio Recording (if it's on, switch it off and on), then press Start. Calibration and test sounds work meanwhile."

    let meters = Meters()
    let engine = SyncEngine()
    private let server = RemoteServer()
    private(set) var activeUIDs: [String] = []
    private var currentPlan: CalibrationPlan?
    private var micRecorder: MicRecorder?
    private var macDualRecorder: MicRecorder?
    private var lastMacDualOffsets: [String: Double] = [:]
    private var quickResyncInProgress = false
    private var pendingCalibration: (verify: Bool, phone: LineConnection<ClientMessage>?, direction: Bool)?
    /// The phone recording the current plan, so a dropped connection doesn't leave the Mac stuck.
    private weak var planPhone: LineConnection<ClientMessage>?
    private var fileData: (url: URL, rate: Double)?
    private var lastLayout: ([SlotLayout], UpmixSettings)?
    private var sourceBeforeTest: SourceChoice = .system
    private var meterTimer: Timer?
    private var broadcastScheduled = false
    private var saveScheduled = false
    private var loading = true
    private let engineQueue = DispatchQueue(label: "speakersync.engine", qos: .userInitiated)
    private var meterSubscribers = Set<ObjectIdentifier>()
    private var lastMeterBroadcast = Date.distantPast
    private var disconnectGraceWorkItem: DispatchWorkItem?
    private var reconnectWorkItem: DispatchWorkItem?
    private var autoSwitchWorkItem: DispatchWorkItem?
    private var lastConnectedUIDSet: Set<String> = []

    var activeDevices: [AudioDeviceInfo] { devices.filter { configs[$0.uid]?.enabled == true } }
    var isCalibrated: Bool { !activeUIDs.isEmpty && Set(activeUIDs).isSubset(of: calibratedSet) }
    var hasMacMicGeometry: Bool {
        let uids = running ? activeUIDs : activeDevices.map(\.uid)
        return !uids.isEmpty && uids.allSatisfy { configs[$0]?.macMicGeomOffsetMs != nil }
    }

    init() {
        LipSyncDevice.cleanUpStale()
        load()
        refreshDevices()
        migrateBassLane()
        refreshProcesses()
        lastConnectedUIDSet = Set(devices.map(\.uid))

        var a = CA.addr(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(CA.system, &a, .main) { [weak self] _, _ in
            self?.refreshDevices()
        }
        var inAddr = CA.addr(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(CA.system, &inAddr, .main) { [weak self] _, _ in
            self?.refreshHFPWarning()
        }

        engine.onRateChange = { [weak self] in
            guard let self else { return }
            self.pushParams()
            self.status = "Sample rate changed to \(Int(self.engine.sampleRate / 1000)) kHz — delays updated"
            if self.source == .file { self.prepareFile() }
        }
        engine.onLatencyChange = { [weak self] uid, newMs in
            self?.handleBluetoothLatencyChange(uid: uid, reportedMs: newMs)
        }

        setupVolumeKeys()
        setupDriverVolumeObserver()

        server.onMessage = { [weak self] m, c in self?.handle(m, from: c) }
        server.onClientsChanged = { [weak self] in
            guard let self else { return }
            let alive = Set(self.server.clients.map { ObjectIdentifier($0) })
            self.meterSubscribers.formIntersection(alive)
            self.phones = self.server.clients.map(\.peerName)
            // The phone doing the current calibration went away: don't wait for it forever.
            if self.planFromPhone, self.planPhone == nil || !alive.contains(ObjectIdentifier(self.planPhone!)) {
                switch self.calibPhase {
                case .waitingForPhone, .recording(_, _, true):
                    self.engine.rs.cancelCalibration()
                    self.calibPhase = .failed("The iPhone disconnected during calibration.")
                default: break
                }
            }
        }
        server.onReady = { [weak self] c in
            guard let self else { return }
            c.send(ServerMessage.state(self.sessionState()))
        }
        server.start()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in self?.tickMeters() }
        restoreSource()
        // Clean up at quit even when no window ever appeared (menu-bar-only use).
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.shutdown()
        }
        loading = false
    }

    /// The bass speaker's bass lane used to ride on its level-matching gain; now it doesn't. Fold that
    /// gain into the bass level once, so existing setups don't suddenly get louder bass.
    /// (After devices are known: the bass speaker is picked from them.)
    private func migrateBassLane() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "bassLaneIndependent.v1") else { return }
        if d.data(forKey: "bass.v1") != nil, let u = bassSpeakerUID, let g = configs[u]?.gainDB, g < 0 {
            bass.levelDB = max(-14, bass.levelDB + g)
            if let data = try? JSONEncoder().encode(bass) { d.set(data, forKey: "bass.v1") }
        }
        d.set(true, forKey: "bassLaneIndependent.v1")
    }

    /// The source chosen last time; otherwise a surround virtual input (BlackHole preferred) so
    /// 5.1/7.1/Atmos works out of the box; otherwise system audio.
    private func restoreSource() {
        let saved = UserDefaults.standard.string(forKey: "source.v1")
        if saved == "system" { return }
        if let saved, saved.hasPrefix("surround:") {
            let uid = String(saved.dropFirst("surround:".count))
            if let d = surroundInputs.first(where: { $0.uid == uid }) { source = .surround(d.uid, d.name); return }
        }
        // Our own driver first (volume keys, lip-sync latency), then BlackHole, then anything else.
        if let d = surroundInputs.first(where: { $0.uid == SpeakerSyncDriver.uid })
            ?? surroundInputs.first(where: { $0.name.localizedCaseInsensitiveContains("BlackHole") })
            ?? surroundInputs.first {
            source = .surround(d.uid, d.name)
        }
    }

    // MARK: Volume keys & Native HAL Driver Volume Sync

    private var hudBadge: String {
        if bypassMode == .originalBuiltIn { return "Original" }
        if source.isSurround && meters.discrete { return surroundFormat.rawValue }
        return upmix.mode == .surround ? "3D" : "Stereo"
    }

    private func setupVolumeKeys() {
        // Yield automatically when the native SpeakerSync.driver HAL volume control is handling F10/F11/F12 + macOS OSD.
        volumeKeyTap.isActive = { [weak self] in
            guard let self else { return false }
            return self.running && !self.lipSync.usingVirtualDriver
        }
        volumeKeyTap.onVolumeStep = { [weak self] step in
            guard let self else { return }
            if self.masterMuted && step > 0 { self.masterMuted = false }
            self.masterDB = VolumeKeyTap.steppedDB(from: self.masterDB, stepDelta: step)
            Task { @MainActor in
                VolumeHUD.shared.show(db: self.masterDB, muted: self.masterMuted, badge: self.hudBadge)
            }
        }
        volumeKeyTap.onMuteToggle = { [weak self] in
            guard let self else { return }
            self.masterMuted.toggle()
            Task { @MainActor in
                VolumeHUD.shared.show(db: self.masterDB, muted: self.masterMuted, badge: self.hudBadge)
            }
        }
        if VolumeKeyTap.hasPermission {
            volumeKeyTap.start()
        }
        volumeKeysGranted = VolumeKeyTap.hasPermission
    }

    func requestVolumeKeyPermission() {
        _ = VolumeKeyTap.requestPermissionPrompt()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            self.volumeKeysGranted = VolumeKeyTap.hasPermission
            if self.volumeKeysGranted { _ = self.volumeKeyTap.start() }
        }
    }

    func refreshVolumeKeyPermission() {
        volumeKeysGranted = VolumeKeyTap.hasPermission
        if volumeKeysGranted && !volumeKeyTap.isRunning {
            _ = volumeKeyTap.start()
        }
    }

    private func setupDriverVolumeObserver() {
        driverVolumeObserver?.invalidate()
        driverVolumeObserver = nil
        guard SpeakerSyncDriver.isInstalled else { return }
        driverVolumeObserver = SpeakerSyncDriver.observeVolume(queue: .main) { [weak self] db, muted in
            guard let self, self.running, self.lipSync.usingVirtualDriver else { return }
            self.syncingFromDriver = true
            let clamped = max(-40.0, min(6.0, Double(db)))
            if abs(self.masterDB - clamped) > 0.05 { self.masterDB = clamped }
            if self.masterMuted != muted { self.masterMuted = muted }
            self.syncingFromDriver = false
        }
    }

    private func syncVolumeToDriverIfNeeded() {
        guard !syncingFromDriver, running, lipSync.usingVirtualDriver else { return }
        SpeakerSyncDriver.setVolumeDB(Float(max(-40, min(0, masterDB))))
        SpeakerSyncDriver.setMuted(masterMuted)
    }

    // MARK: Activation Policy (Menu Bar Mode)

    func applyActivationPolicy() {
        let hasMainWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }
        if hideDockIcon && !hasMainWindow {
            NSApp.setActivationPolicy(.accessory)
        } else {
            NSApp.setActivationPolicy(.regular)
        }
    }

    // MARK: Devices, Auto-Reconnect & Profile Auto-Switch

    func refreshDevices() {
        let list = CA.outputDevices()
        let wasDriver = driverInstalled
        driverInstalled = SpeakerSyncDriver.isInstalled
        if driverInstalled && !wasDriver { setupDriverVolumeObserver() }

        var cfgs = configs
        for d in list where cfgs[d.uid] == nil {
            cfgs[d.uid] = Self.defaultConfig(for: d)
        }
        devices = list
        surroundInputs = CA.surroundCapableInputs()
        if cfgs != configs { configs = cfgs }

        let present = Set(list.map(\.uid))
        refreshHFPWarning()

        if running && !starting {
            // 1. Detect dropped active speaker(s) with 1.0 s grace period (degraded mode instead of hard stop).
            let lostUIDs = activeUIDs.filter { !present.contains($0) }
            if !lostUIDs.isEmpty {
                disconnectGraceWorkItem?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    self?.handleConfirmedDisconnect(lostUIDs)
                }
                disconnectGraceWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
            } else {
                disconnectGraceWorkItem?.cancel()
                disconnectGraceWorkItem = nil
            }

            // 2. Detect returning detached speaker(s) -> auto-rejoin after 1.2 s BT settle + suggest Quick Sync.
            let returned = detachedSpeakers.keys.filter { present.contains($0) }
            if !returned.isEmpty {
                reconnectWorkItem?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    self?.handleDetachedRejoin(returned)
                }
                reconnectWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
            }
        } else {
            detachedSpeakers.removeAll()
        }

        // 3. Debounced Bluetooth RoomProfile auto-switching (1.5 s).
        if present != lastConnectedUIDSet {
            lastConnectedUIDSet = present
            scheduleAutoProfileSwitch(connected: present)
        }
        scheduleBroadcast()
    }

    private func handleConfirmedDisconnect(_ lostUIDs: [String]) {
        guard running, !starting else { return }
        let present = Set(devices.map(\.uid))
        let stillLost = lostUIDs.filter { !present.contains($0) }
        guard !stillLost.isEmpty else { return }

        var lostNames: [String] = []
        for uid in stillLost {
            let name = engine.slots.first { $0.uid == uid }?.name ?? "Bluetooth speaker"
            detachedSpeakers[uid] = name
            lostNames.append(name)
        }

        let remaining = activeDevices.filter { present.contains($0.uid) }
        if remaining.isEmpty {
            stop()
            status = "\(lostNames.joined(separator: ", ")) disconnected. Reconnect and press Start."
        } else {
            status = "\(lostNames.joined(separator: ", ")) disconnected — playing on \(remaining.count) speaker\(remaining.count == 1 ? "" : "s") · Waiting to reconnect…"
            start()
        }
        scheduleBroadcast()
    }

    private func handleDetachedRejoin(_ returnedUIDs: [String]) {
        let present = Set(devices.map(\.uid))
        let ready = returnedUIDs.filter { present.contains($0) && detachedSpeakers[$0] != nil }
        guard !ready.isEmpty else { return }

        let names = ready.compactMap { detachedSpeakers.removeValue(forKey: $0) }
        let label = names.joined(separator: ", ")
        resyncPrompt = "\(label) reconnected — Bluetooth delay may have shifted."
        // If a speaker now reports a different latency than when it was calibrated, apply that
        // difference right away (the prompt still suggests a Quick Sync to confirm).
        applyReportedLatencyShifts(ready)
        if running && !starting {
            status = "\(label) reconnected — rejoining…"
            start()
        }
        scheduleBroadcast()
    }

    private func handleBluetoothLatencyChange(uid: String, reportedMs: Double) {
        applyReportedLatencyShift(uid: uid, reportedMs: reportedMs)
    }

    /// Applies `applyReportedLatencyShift` for these speakers with their currently reported latency.
    private func applyReportedLatencyShifts(_ uids: [String]) {
        for uid in uids {
            guard let d = devices.first(where: { $0.uid == uid }), d.isBluetooth else { continue }
            applyReportedLatencyShift(uid: uid, reportedMs: d.latencyMs)
        }
    }

    /// A calibrated speaker now reports `reportedMs` instead of the latency it had when it was
    /// aligned: it plays that much later (or earlier). Shift its alignment by the difference as a
    /// provisional correction (delay changes crossfade, so this is click-free) and still suggest a
    /// Quick Sync, since reported latency is only an estimate of the real shift.
    private func applyReportedLatencyShift(uid: String, reportedMs: Double) {
        guard calibratedSet.contains(uid), var c = configs[uid], reportedMs.isFinite else { return }
        // Compare without the I/O buffer term, so a buffer-size difference between the calibration
        // snapshot and now doesn't count as a shift. Calibrations from before this field only prompt.
        guard let calMs = c.calibratedTransportLatencyMs,
              let dev = devices.first(where: { $0.uid == uid }), let nowMs = Self.transportLatencyMs(dev) else {
            if let old = c.calibratedReportedLatencyMs, abs(reportedMs - old) > 2.0 {
                let name = devices.first { $0.uid == uid }?.name ?? "Bluetooth speaker"
                resyncPrompt = String(format: "%@ latency shifted by %+.0f ms — run Quick Sync.", name, reportedMs - old)
            }
            return
        }
        let delta = nowMs - calMs
        guard abs(delta) > 2.0 else { return }
        let name = devices.first { $0.uid == uid }?.name ?? "Bluetooth speaker"
        guard abs(delta) <= 250 else {
            resyncPrompt = String(format: "%@ latency shifted by %+.0f ms — run Quick Sync.", name, delta)
            return
        }
        c.alignMs = ((c.alignMs - delta) * 10).rounded() / 10
        c.calibratedReportedLatencyMs = reportedMs
        c.calibratedTransportLatencyMs = nowMs
        var cfgs = configs
        cfgs[uid] = c
        // Keep stored alignments non-negative (effectiveDelays normalises anyway).
        let minAlign = calibratedSet.compactMap { cfgs[$0]?.alignMs }.min() ?? 0
        if minAlign < 0 { for u in calibratedSet where cfgs[u] != nil { cfgs[u]!.alignMs = ((cfgs[u]!.alignMs - minAlign) * 10).rounded() / 10 } }
        configs = cfgs
        resyncPrompt = String(format: "%@ latency shifted by %+.0f ms — corrected for now; run Quick Sync to confirm.", name, delta)
        Self.log.notice("latency shift \(name, privacy: .public): \(delta, format: .fixed(precision: 1)) ms applied to alignment")
    }

    static func transportLatencyMs(_ dev: AudioDeviceInfo) -> Double? {
        let r = CA.nominalRate(dev.objectID)
        guard r > 0 else { return nil }
        return Double(CA.outputLatencyFramesExcludingBuffer(dev.objectID)) / r * 1000
    }

    private func refreshHFPWarning() {
        let uids = running ? activeUIDs : activeDevices.map(\.uid)
        let prev = hfpMicWarning
        hfpMicWarning = SyncEngine.defaultInputIsBluetoothOutput(uids)
        if prev != hfpMicWarning { scheduleBroadcast() }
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

    // MARK: Room Profiles

    func snapshotCurrentProfile(name: String, icon: String = "hifispeaker.2.fill", autoSwitch: Bool = false) -> RoomProfile {
        RoomProfile(
            name: name,
            icon: icon,
            speakerUIDs: Set(activeDevices.map(\.uid)),
            autoSwitch: autoSwitch,
            configs: configs,
            upmix: upmix,
            eq: eq,
            bass: bass,
            tone: tone,
            lipSyncOn: lipSyncOn,
            videoAdjustMs: videoAdjustMs,
            surroundFormat: surroundFormat,
            lastUsed: Date(),
            calibratedHere: upmix.seatCalibrated ?? false
        )
    }

    @discardableResult
    func saveCurrentAsProfile(name: String, icon: String = "hifispeaker.2.fill", autoSwitch: Bool = false) -> RoomProfile {
        let p = profileStore.save(snapshotCurrentProfile(name: name, icon: icon, autoSwitch: autoSwitch))
        profileStore.markUsed(p.id)
        scheduleBroadcast()
        return p
    }

    /// Seat picker: saves the current setup as a named seat ("Sofa", "At the Mac"…) and makes it
    /// active. Seats share the same speakers, so Bluetooth auto-switching stays off for them.
    /// The "calibrated here" seal carries over only in the "calibrate, then tap +" flow (no seat was
    /// active). Saving while another seat is active means you moved: that seat's measurements are
    /// a starting point, not a calibration of this one, so the new seat starts unsealed.
    @discardableResult
    func saveSeat(name: String, icon: String = "sofa.fill") -> RoomProfile {
        if profileStore.activeProfileID != nil, upmix.seatCalibrated == true {
            upmix.seatCalibrated = false
            lastDelayCalFromPhone = false
        }
        return saveCurrentAsProfile(name: name, icon: icon, autoSwitch: false)
    }

    /// Deletes a seat / profile and tells the iPhone.
    func deleteProfile(_ id: UUID) {
        profileStore.delete(id)
        scheduleBroadcast()
    }

    /// Asks first: a seat holds its own measured delays, levels and speaker positions.
    func confirmDeleteProfile(_ id: UUID) {
        guard let p = profileStore.profile(for: id) else { return }
        let a = NSAlert()
        a.messageText = "Delete \u{201C}\(p.name)\u{201D}?"
        a.informativeText = "Its delays, levels and speaker positions are removed. This can't be undone."
        a.alertStyle = .warning
        a.addButton(withTitle: "Delete").hasDestructiveAction = true
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { deleteProfile(id) }
    }

    /// Whether the delays now in use were measured at the listening seat (iPhone calibration).
    /// The turn-around pass only seals a seat when they were; after a Mac-mic calibration the delays
    /// are right for the Mac, not for where you turned around.
    private var lastDelayCalFromPhone = false

    func renameProfile(_ id: UUID, to name: String) {
        profileStore.rename(id, to: name)
        scheduleBroadcast()
    }

    /// The listener's seat was (re)measured (`calibrated` true), measured somewhere else (false: the
    /// Mac's own mic), or only re-timed (nil: Quick Re-Sync keeps the flag). Updates
    /// `UpmixSettings.seatCalibrated` and stores the measured per-speaker configs in the active seat
    /// profile, so switching away and back restores this calibration rather than an older one.
    private func recordSeatCalibration(calibrated: Bool?) {
        if let calibrated, (upmix.seatCalibrated ?? false) != calibrated {
            upmix.seatCalibrated = calibrated
        }
        if let id = profileStore.activeProfileID {
            profileStore.storeSeatCalibration(id, configs: configs, calibratedHere: calibrated)
        }
        scheduleBroadcast()
    }

    /// After the turn-around pass: if two neighbouring speakers are more than 110° apart and the gap
    /// covers your left (−90°) or right (+90°), suggest a small speaker there. Same speaker positions
    /// the renderer uses (stereo pairs at ± spread, Sub-only bass speaker left out).
    static func speakerHint(azimuths: [Double]) -> String? {
        let az = azimuths.map(Placement.normalize).sorted()
        guard az.count >= 2 else { return nil }
        var left = false, right = false
        for i in az.indices {
            let a = az[i]
            var b = az[(i + 1) % az.count]
            if b <= a { b += 360 }
            guard b - a > 110 else { continue }
            func covers(_ t: Double) -> Bool {
                let tt = t <= a ? t + 360 : t
                return tt > a && tt < b
            }
            if covers(-90) { left = true }
            if covers(90) { right = true }
        }
        switch (left, right) {
        case (true, true): return "Small speakers at your left and right (about 90°) would give you real sides."
        case (true, false): return "A small speaker at your left (about 90°) would give you a real left side."
        case (false, true): return "A small speaker at your right (about 90°) would give you a real right side."
        default: return nil
        }
    }

    private static let dismissedHintKey = "speakerHintDismissed.v1"

    private func refreshSpeakerHint() {
        var az: [Double] = []
        let bi = bassSlotIndex ?? -1
        for (i, uid) in activeUIDs.enumerated() {
            let c = configs[uid] ?? SpeakerConfig()
            if bass.on && bass.subOnly && i == bi { continue }
            let chs = engine.slots.first { $0.uid == uid }?.outputChannels ?? 2
            if c.stereoPair && chs >= 2 {
                az.append(c.azimuth - c.spread); az.append(c.azimuth + c.spread)
            } else {
                az.append(c.azimuth)
            }
        }
        let hint = Self.speakerHint(azimuths: az)
        let dismissed = UserDefaults.standard.string(forKey: Self.dismissedHintKey)
        speakerHint = hint == dismissed ? nil : hint
    }

    /// Hides the tip; the same tip doesn't come back after later turn-around passes.
    func dismissSpeakerHint() {
        if let h = speakerHint { UserDefaults.standard.set(h, forKey: Self.dismissedHintKey) }
        speakerHint = nil
    }

    func seedStarterProfilesIfEmpty() {
        guard profileStore.profiles.isEmpty else { return }
        let presets = RoomProfileStore.starterPresets(
            configs: configs,
            speakerUIDs: Set(activeDevices.map(\.uid)),
            baseBass: bass,
            baseTone: tone
        )
        for p in presets { _ = profileStore.save(p) }
        scheduleBroadcast()
    }

    func applyProfile(_ id: UUID, fromAutoSwitch: Bool = false) {
        guard let profile = profileStore.profile(for: id) else { return }
        let previous = fromAutoSwitch ? snapshotCurrentProfile(name: "Previous") : nil
        loading = true
        // Preserve per-device entries not in the profile, and update those stored in the profile.
        var merged = configs
        for (uid, cfg) in profile.configs {
            merged[uid] = cfg
        }
        // Only enable speakers that were enabled in the profile (if profile saved speaker configs).
        if !profile.speakerUIDs.isEmpty {
            for uid in merged.keys {
                if !profile.speakerUIDs.contains(uid) && profile.configs[uid] == nil {
                    merged[uid]?.enabled = false
                }
            }
        }
        configs = merged
        // Seat picker: one assignment, so the renderer sees the seat's settings and its
        // "calibrated at this seat" flag together.
        var seatUpmix = profile.upmix
        seatUpmix.seatCalibrated = profile.calibratedHere
        seatUpmix.widerSides = upmix.widerSides   // a listening preference, not part of the seat
        lastDelayCalFromPhone = profile.calibratedHere
        upmix = seatUpmix
        eq = profile.eq
        bass = profile.bass
        tone = profile.tone
        lipSyncOn = profile.lipSyncOn
        videoAdjustMs = profile.videoAdjustMs
        surroundFormat = profile.surroundFormat
        loading = false

        profileStore.markUsed(id)
        save()
        if running && !starting {
            let enabledNow = Set(activeDevices.map(\.uid))
            if enabledNow != Set(activeUIDs) {
                start()
            } else {
                pushParams()
            }
        } else {
            pushParams()
        }
        if let prev = previous {
            autoSwitchToast = (profile.name, prev)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                if self?.autoSwitchToast?.name == profile.name {
                    self?.autoSwitchToast = nil
                }
            }
        }
        scheduleBroadcast()
    }

    func undoAutoProfileSwitch() {
        guard let toast = autoSwitchToast else { return }
        autoSwitchToast = nil
        let prev = toast.previous
        loading = true
        configs = prev.configs
        upmix = prev.upmix
        eq = prev.eq
        bass = prev.bass
        tone = prev.tone
        lipSyncOn = prev.lipSyncOn
        videoAdjustMs = prev.videoAdjustMs
        surroundFormat = prev.surroundFormat
        loading = false
        profileStore.activeProfileID = nil
        save()
        if running { start() } else { pushParams() }
        scheduleBroadcast()
    }

    private func scheduleAutoProfileSwitch(connected: Set<String>) {
        autoSwitchWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard let match = self.profileStore.bestAutoMatch(forConnectedUIDs: connected),
                  match.id != self.profileStore.activeProfileID else { return }
            self.applyProfile(match.id, fromAutoSwitch: true)
        }
        autoSwitchWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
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
        refreshVolumeKeyPermission()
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
        lastToneKey = nil
        starting = false
        running = true
        activeUIDs = engine.slots.map(\.uid)
        if !isCalibrated { applyLatencyEstimate(markUncalibrated: false) } else { applyReportedLatencyShifts(activeUIDs) }
        silentTapSince = nil
        lastFrame = -1
        lastFrameChange = Date()
        if source == .file { prepareFile() }
        if source == .channelWalk { engine.rs.startChannelWalk(format: surroundFormat) }
        pushParams()
        refreshHFPWarning()
        let rate = Int(engine.sampleRate / 1000)
        if detachedSpeakers.isEmpty {
            status = "Playing on \(activeUIDs.count) speaker\(activeUIDs.count == 1 ? "" : "s") · \(rate) kHz · clock: \(engine.clockName)"
        }
        if tapBlocked {
            status = Self.tapBlockedMessage
            privacyHint = .systemAudio
        }
        scheduleBroadcast()
        if let p = pendingCalibration {
            pendingCalibration = nil
            // Give Bluetooth speakers a second to wake up before chirping.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.beginCalibration(verify: p.verify, phone: p.phone, direction: p.direction) }
        }
    }

    private var didShutDown = false

    func stop() {
        // Pause playback first, so it doesn't carry on unheard or burst out of the MacBook
        // speakers when the Mac's output goes back.
        if running || starting { MediaControl.pause(reason: "stop") }
        disconnectGraceWorkItem?.cancel()
        reconnectWorkItem?.cancel()
        detachedSpeakers.removeAll()
        stopSurroundCheck()
        restoreDefaultOutput()
        videoDelayMs = 0
        engineQueue.async { [engine, lipSync] in
            lipSync.deactivate()
            engine.stop()
        }
        running = false
        starting = false
        activeUIDs = []
        status = "Stopped"
        if calibPhase != .idle && calibPhase != .done { calibPhase = .idle }
        scheduleBroadcast()
    }

    /// Called at quit: put the Mac's output back and tear everything down synchronously.
    func shutdown() {
        guard !didShutDown else { return }
        didShutDown = true
        if running || starting { MediaControl.pause(reason: "quit") }
        volumeKeyTap.stop()
        driverVolumeObserver?.invalidate()
        saveNow()
        restoreDefaultOutput()
        engineQueue.sync {
            lipSync.deactivate()
            engine.stop()
        }
    }

    /// Makes the virtual device a 5.1/7.1/7.1.4 "speaker system" and routes the Mac's audio into it.
    private func configureSurroundDevice() {
        guard case .surround(let uid, _) = source, let dev = CA.device(forUID: uid) else { return }
        if uid == SpeakerSyncDriver.uid && SpeakerSyncDriver.isInstalled {
            let ok = SpeakerSyncDriver.setLayout(surroundFormat)
            if !ok { print("SpeakerSync: driver rejected layout \(surroundFormat.rawValue)") }
            verifySurroundLayout(dev, isDriver: true, setOK: ok)
            let current = CA.defaultOutput()
            if current != dev {
                if previousDefaultOutput == nil { previousDefaultOutput = current }
                CA.setDefaultOutput(dev)
            }
            return
        }
        // Take any non-surround lip-sync device out first so it isn't remembered as the output to go back to.
        // Async: waiting here would block the main thread (and with it every volume/media key, via the
        // key tap) behind an engine start that can take seconds.
        engineQueue.async { [weak self, lipSync] in
            lipSync.deactivate()
            DispatchQueue.main.async { self?.finishSurroundDevice(dev) }
        }
    }

    private func finishSurroundDevice(_ dev: AudioObjectID) {
        guard source.isSurround else { return }
        videoDelayMs = 0
        let chans = CA.channelCount(dev, scope: kAudioObjectPropertyScopeOutput)
        let err = CA.setPreferredLayout(dev, format: surroundFormat, totalChannels: chans)
        if err != noErr { print("SpeakerSync: couldn't set speaker layout (\(err))") }
        verifySurroundLayout(dev, isDriver: false, setOK: err == noErr)
        let current = CA.defaultOutput()
        if current != dev {
            if previousDefaultOutput == nil { previousDefaultOutput = current }
            CA.setDefaultOutput(dev)
        }
    }

    /// Reads the device's layout back after asking for `surroundFormat` and warns if it doesn't match.
    /// The driver applies a layout through an asynchronous configuration change, so the read-back waits
    /// a moment (and tries once more) before warning.
    private func verifySurroundLayout(_ dev: AudioObjectID, isDriver: Bool, setOK: Bool) {
        surroundLayoutCheckGen += 1
        let gen = surroundLayoutCheckGen
        let wanted = surroundFormat
        func check(_ attempt: Int) {
            guard gen == surroundLayoutCheckGen, source.isSurround else { return }
            let labels = CA.preferredLayoutLabels(dev)
            let actual = labels.flatMap(SurroundFormat.detect(labels:))
            let driverString = isDriver ? SpeakerSyncDriver.layout() : nil
            var matches = actual == wanted
            if isDriver, let driverString { matches = matches && driverString == wanted.rawValue }
            if labels == nil && driverString == nil { matches = setOK }  // nothing readable: trust the setter
            if matches {
                if surroundLayoutWarning != nil { surroundLayoutWarning = nil; scheduleBroadcast() }
                return
            }
            if attempt == 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { check(1) }
                return
            }
            let shown = actual?.rawValue ?? driverString ?? "stereo"
            let msg = setOK
                ? "Surround device is set to \(shown), not \(wanted.rawValue) — \(wanted.missingDescription(actual: actual))"
                : "Couldn't set the surround device to \(wanted.rawValue) (it's \(shown)) — \(wanted.missingDescription(actual: actual))"
            print("SpeakerSync: \(msg)")
            surroundLayoutWarning = msg
            status = msg
            scheduleBroadcast()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { check(0) }
    }

    private func restoreDefaultOutput() {
        surroundLayoutCheckGen += 1
        surroundLayoutWarning = nil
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
        // A speaker moved by hand: an old "add a speaker" tip may no longer apply (never adds a new tip
        // outside the turn-around pass).
        if speakerHint != nil, old.mapValues(\.azimuth) != configs.mapValues(\.azimuth) {
            refreshSpeakerHint()
        }
        if running && !starting {
            let enabledNow = Set(activeDevices.map(\.uid))
            if enabledNow != Set(activeUIDs) {
                // New speaker set: restart with fresh latency estimates for anything uncalibrated.
                start()
            }
        }
    }

    private func sourceChanged(_ old: SourceChoice) {
        switch source {
        case .system, .surround: save()
        default: break   // test sounds, files and single apps are temporary
        }
        if source == .file && fileURL == nil {
            DispatchQueue.main.async { self.pickFile() }
        }
        if old.isSurround && !source.isSurround { restoreDefaultOutput() }
        if running && source.capture != old.capture {
            start()
        } else {
            if source == .file { prepareFile() }
            if source == .channelWalk { engine.rs.startChannelWalk(format: surroundFormat) }
            pushParams()
        }
        scheduleBroadcast()
    }

    func pushParams() {
        let rs = engine.rs
        let rate = engine.sampleRate
        var layout: [SlotLayout] = []
        let eff = effectiveDelays()
        let bi = bassSlotIndex ?? -1
        var builtInSlot: Int32 = -1
        for (i, uid) in activeUIDs.enumerated() where i < RenderState.maxSlots {
            let c = configs[uid] ?? SpeakerConfig()
            let slotDev = engine.slots.first { $0.uid == uid }
            let chs = slotDev?.outputChannels ?? 2
            let isSubOnly = bass.on && bass.subOnly && i == bi
            layout.append(SlotLayout(azimuth: c.azimuth, stereoPair: c.stereoPair, spread: c.spread, channels: chs, subOnly: isSubOnly))
            rs.targetGain[i] = c.muted ? 0 : Float(pow(10, c.gainDB / 20))
            rs.slotIsBluetooth[i] = slotDev?.isBluetooth ?? false
            if slotDev?.isBuiltIn == true && builtInSlot < 0 { builtInSlot = Int32(i) }
            // The bass speaker's "Bass" control is the bass-lane level (bass.levelDB); its own shelf
            // stays flat so a stale value can't come back as a boom when Sub-only is turned off.
            rs.setBass(slot: i, db: bass.on && i == bi ? 0 : Self.clampSlotBass(c.bassDB))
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
        if lastBass == nil || lastBass!.0 != bass || lastBass!.1 != bi || lastBass!.2 != engine.sampleRate {
            rs.setBassManagement(
                on: bass.on && bi >= 0,
                slot: bi,
                crossoverHz: bass.crossoverHz,
                levelDB: bass.levelDB,
                subOnly: bass.subOnly,
                steep: bass.steepCrossover,
                virtualBass: bass.virtualBass,
                keepFrontBass: bass.keepFrontBass,
                sampleRate: engine.sampleRate
            )
            lastBass = (bass, bi, engine.sampleRate)
        }
        rs.dynEQ = bass.dynEQ
        rs.upmixPreset = upmixPreset
        rs.setAutoLevel(on: autoLevel.on, targetLUFS: autoLevel.targetLUFS)
        rs.masterTarget = Float(pow(10, masterDB / 20))
        rs.masterMuted = masterMuted
        if bypassMode == .originalBuiltIn {
            rs.bypassToBuiltInSlot = builtInSlot >= 0 ? builtInSlot : (activeUIDs.isEmpty ? -1 : 0)
        } else {
            rs.bypassToBuiltInSlot = -1
        }

        // Push parametric Room EQ filters when available, falling back to legacy 9-band graphic toneDB.
        let toneKey = activeUIDs.prefix(RenderState.maxSlots).map { uid -> String in
            guard tone.on else { return "off" }
            if let f = configs[uid]?.toneFilters, !f.isEmpty {
                return "p:" + f.map { "\($0.freq),\($0.q),\($0.gainDB)" }.joined(separator: ";")
            }
            if let g = configs[uid]?.toneDB {
                return "g:" + g.map { String(format: "%.1f", $0) }.joined(separator: ",")
            }
            return "none"
        }.joined(separator: "|") + "@\(Int(engine.sampleRate))"
        if lastToneKey != toneKey {
            for (i, uid) in activeUIDs.prefix(RenderState.maxSlots).enumerated() {
                if !tone.on {
                    rs.setTone(slot: i, gainsDB: nil, sampleRate: engine.sampleRate)
                } else if let filters = configs[uid]?.toneFilters, !filters.isEmpty {
                    rs.setToneFilters(
                        slot: i,
                        bands: filters.map { ($0.freq, $0.q, $0.gainDB) },
                        sampleRate: engine.sampleRate
                    )
                } else {
                    rs.setTone(slot: i, gainsDB: configs[uid]?.toneDB, sampleRate: engine.sampleRate)
                }
            }
            lastToneKey = toneKey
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
        case .channelWalk:
            if rs.source != .channelWalk { rs.startChannelWalk(format: surroundFormat) }
        case .surround: rs.source = .multichannel
        }
        if source != .channelWalk {
            rs.setDiscreteChannels(surroundFormat.channels.map { ($0.azimuth, $0.kind, $0.gain) })
        }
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

    /// Bass headroom: a Bluetooth bass speaker can only play as loud as its own volume allows, so
    /// powerful bass used to mean turning it up and putting up with loud treble. Before a full
    /// calibration, turn its own volume all the way up; calibration then measures it, level matching
    /// brings its full-range sound down to match the others, and the bass path (set separately)
    /// keeps the headroom. Only when level matching is on, so it can't stay too loud.
    private func raiseBassSpeakerHeadroom() {
        guard bass.on, tone.autoBass, matchLevels, let uid = bassSpeakerUID,
              let d = engine.slots.first(where: { $0.uid == uid }), d.isBluetooth,
              let (vol, _) = CA.outputVolume(d.objectID), vol < 0.99 else { return }
        if CA.setOutputVolume(d.objectID, 1) {
            headroomRestore = (d.objectID, vol)
            Self.log.notice("bass headroom: \(d.name, privacy: .public) volume \(vol, format: .fixed(precision: 2)) -> 1.0")
        }
    }

    private func restoreBassSpeakerVolume() {
        guard let r = headroomRestore else { return }
        headroomRestore = nil
        CA.setOutputVolume(r.dev, r.volume)
    }

    /// Per-speaker bass shelf range: ±6 dB (more turns a "bass" control into a boxy 100–250 Hz boost).
    static let slotBassRange: ClosedRange<Double> = -6...6
    static func clampSlotBass(_ db: Double) -> Double { max(slotBassRange.lowerBound, min(slotBassRange.upperBound, db)) }

    /// True when `uid` is the speaker playing the managed bass lane.
    func isBassSpeaker(_ uid: String) -> Bool { bass.on && bassSpeakerUID == uid }

    /// A speaker's "Bass" control: on the bass speaker it sets the bass-lane level (the shelf would be
    /// skipped on a sub-only speaker), elsewhere the speaker's own low shelf, clamped to ±6 dB.
    func setSlotBass(_ uid: String, _ db: Double) {
        if isBassSpeaker(uid) {
            var b = bass
            b.levelDB = max(-12, min(12, (db * 2).rounded() / 2))
            bass = b
        } else {
            configs[uid]?.bassDB = Self.clampSlotBass(db)
        }
    }

    private var bassSlotIndex: Int? {
        guard let u = bassSpeakerUID, let i = activeUIDs.firstIndex(of: u), i < RenderState.maxSlots else { return nil }
        return i
    }

    /// Measured alignment + manual nudge per speaker, normalised to the active speakers so the
    /// least-delayed one is always at 0 ms: relative alignment is unchanged, and a delay left over
    /// from a speaker that is now off (MacBook-only after calibrating with Bluetooth) is removed.
    /// A negative nudge on the slowest speaker therefore delays all the others instead.
    func effectiveDelays() -> [String: Double] {
        let uids = running ? activeUIDs : activeDevices.map(\.uid)
        var raw: [String: Double] = [:]
        for u in uids {
            let c = configs[u] ?? SpeakerConfig()
            raw[u] = c.alignMs + c.trimMs
        }
        let shift = raw.values.min() ?? 0
        return raw.mapValues { min($0 - shift, Double(RenderState.maxDelayFrames) / max(engine.sampleRate, 1) * 1000) }
    }

    /// How long the wired / built-in speakers wait for the Bluetooth ones (their alignment delay),
    /// i.e. roughly how much lower the latency would be without Bluetooth. nil unless both kinds play.
    var bluetoothAddedMs: Double? {
        let uids = running ? activeUIDs : activeDevices.map(\.uid)
        let isBT: (String) -> Bool = { uid in self.devices.first { $0.uid == uid }?.isBluetooth == true }
        guard uids.contains(where: isBT), uids.contains(where: { !isBT($0) }) else { return nil }
        let eff = effectiveDelays()
        guard let m = uids.filter({ !isBT($0) }).compactMap({ eff[$0] }).max(), m >= 1 else { return nil }
        return m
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

    /// Total acoustic arrival time relative to macOS output handoff (including 5 ms lookahead limiter).
    func autoVideoDelayMs(builtIn: AudioDeviceInfo?) -> Double {
        let eff = effectiveDelays()
        let arrival: Double
        if let builtIn, activeUIDs.contains(builtIn.uid), let d = eff[builtIn.uid] {
            arrival = builtIn.latencyMs + d
        } else {
            arrival = activeUIDs.compactMap { uid in
                devices.first { $0.uid == uid }.map { $0.latencyMs + (eff[uid] ?? 0) }
            }.max() ?? (builtIn?.latencyMs ?? 0)
        }
        let rate = max(engine.sampleRate, 1)
        // Tap -> engine -> speaker costs ~2 IO cycles + 5 ms brickwall lookahead limiter. The 3D upmix
        // is time-domain and adds no latency (its ring is written at `inCount - N` and read at
        // `now - processingLatency`, which cancel), so there is no extra 3D term.
        let pipeline = 2 * Double(engine.ioBufferFrames) / rate * 1000 + RenderState.limiterLookaheadMs + 5
        return arrival + pipeline
    }

    func updateLipSync() {
        guard running, !starting, lipSyncOn, !tapBlocked else {
            videoDelayMs = 0
            engineQueue.async { [lipSync] in lipSync.deactivate() }
            return
        }
        let builtIn = devices.first(where: \.isBuiltIn)
        let totalArrival = autoVideoDelayMs(builtIn: builtIn) + videoAdjustMs
        let fallbackRate = engine.sampleRate

        // Case 1: Surround input (SpeakerSync.driver OR BlackHole 16ch wrapped with extra output latency).
        if case .surround(let uid, _) = source {
            let fmt = surroundFormat
            let extra = max(0, totalArrival)
            if uid == SpeakerSyncDriver.uid && SpeakerSyncDriver.isInstalled {
                engineQueue.async { [weak self, lipSync] in
                    lipSync.activate(extraMs: extra, sampleRate: fallbackRate, layout: fmt.rawValue)
                    let applied = lipSync.isActive ? lipSync.appliedMs : 0
                    DispatchQueue.main.async {
                        guard let self, self.running, self.lipSyncOn else { return }
                        self.videoDelayMs = applied
                        self.syncVolumeToDriverIfNeeded()
                        self.scheduleBroadcast()
                    }
                }
            } else {
                engineQueue.async { [weak self, lipSync] in
                    lipSync.activateSurround(surroundSubUID: uid, format: fmt, extraMs: extra, sampleRate: fallbackRate)
                    let applied = lipSync.isActive ? lipSync.appliedMs : 0
                    DispatchQueue.main.async {
                        guard let self, self.running, self.lipSyncOn else { return }
                        self.videoDelayMs = applied
                        self.scheduleBroadcast()
                    }
                }
            }
            return
        }

        // Case 2: System audio source.
        guard source == .system else {
            videoDelayMs = 0
            engineQueue.async { [lipSync] in lipSync.deactivate() }
            return
        }

        if SpeakerSyncDriver.isInstalled {
            let extra = max(0, totalArrival)
            engineQueue.async { [weak self, lipSync] in
                lipSync.activate(extraMs: extra, sampleRate: fallbackRate, layout: "2.0")
                let applied = lipSync.isActive ? lipSync.appliedMs : 0
                DispatchQueue.main.async {
                    guard let self, self.running, self.lipSyncOn else { return }
                    self.videoDelayMs = applied
                    self.syncVolumeToDriverIfNeeded()
                    self.scheduleBroadcast()
                }
            }
            return
        }

        guard let builtIn else {
            videoDelayMs = 0
            engineQueue.async { [lipSync] in lipSync.deactivate() }
            return
        }
        let extra = max(0, totalArrival - builtIn.latencyMs)
        let builtInLatency = builtIn.latencyMs
        let builtInID = builtIn.objectID
        let builtInUID = builtIn.uid
        engineQueue.async { [weak self, lipSync] in
            let rate = CA.nominalRate(builtInID)
            lipSync.activate(subUID: builtInUID, extraMs: extra, sampleRate: rate > 0 ? rate : fallbackRate)
            let total = lipSync.isActive ? builtInLatency + lipSync.appliedMs : 0
            DispatchQueue.main.async {
                guard let self, self.running, self.lipSyncOn else { return }
                self.videoDelayMs = total
                self.scheduleBroadcast()
            }
        }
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
                pendingCalibration = (plan.useCurrentDelays, nil, false)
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

    /// Test-sound style for identify / surround check: chimes (default) or birdsong. Saved under its own key.
    @Published var testSoundBirds: Bool = UserDefaults.standard.bool(forKey: "testSoundBirds.v1") {
        didSet { UserDefaults.standard.set(testSoundBirds, forKey: "testSoundBirds.v1") }
    }

    /// `locate`: the brighter, faster chimes made for placing a speaker by ear.
    func identify(_ uid: String, seconds: Double = 1.5, locate: Bool = false) {
        guard running, let i = activeUIDs.firstIndex(of: uid) else { return }
        let rs = engine.rs
        rs.testSoundMode = locate ? 1 : (testSoundBirds ? 2 : 0)
        rs.identifyEnd = rs.frameCounter + Int64(seconds * engine.sampleRate)
        rs.identifySlot = Int32(i)
    }

    // MARK: Surround check & Built-in Test Suite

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
        for k in cfgs.keys {
            cfgs[k]?.toneDB = nil
            cfgs[k]?.toneFilters = nil
        }
        configs = cfgs
        lastSetupSummary = nil
    }

    func setOrbit(_ on: Bool) {
        if on {
            if !source.isTestSource { sourceBeforeTest = source }
            source = .orbit
            if !running && !starting { start() }
        } else if source == .orbit {
            source = sourceBeforeTest.isTestSource ? .system : sourceBeforeTest
        }
    }

    func setChannelWalk(_ on: Bool, format: SurroundFormat? = nil) {
        if let format { surroundFormat = format }
        if on {
            if !source.isTestSource { sourceBeforeTest = source }
            source = .channelWalk
            if !running && !starting {
                start()
            } else {
                engine.rs.startChannelWalk(format: surroundFormat)
            }
        } else if source == .channelWalk {
            source = sourceBeforeTest.isTestSource ? .system : sourceBeforeTest
        }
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

    // MARK: Calibration & 2.5s Mac-Mic Quick Re-Sync

    func beginCalibration(verify: Bool, phone: LineConnection<ClientMessage>?, direction: Bool = false) {
        if direction && !running {
            phone?.send(ServerMessage.error("Start SpeakerSync on the Mac first."))
            return
        }
        if !running {
            pendingCalibration = (verify, phone, direction)
            if !starting { start() }
            return
        }
        guard !starting else { return }
        if quickResyncInProgress || calibPhase.inProgress {
            phone?.send(ServerMessage.error("A calibration is already running."))
            return
        }
        if engineStalled {
            Self.log.error("engine not running at calibration start; restarting")
            pendingCalibration = (verify, phone, direction)
            start()
            return
        }
        let names = activeUIDs.map { uid in engine.slots.first { $0.uid == uid }?.name ?? uid }
        var plan = direction ? CalibrationPlan.turnAround(slotIDs: activeUIDs, names: names)
            : CalibrationPlan(id: UUID(), slotIDs: activeUIDs, slotNames: names, useCurrentDelays: verify)
        if direction {
            plan.direction = true
        } else if verify {
            plan.reps = 3
            plan.spacing = 0.95
        } else if tone.on || tone.autoBass {
            plan.sweepDuration = 1.5
        }
        stopSurroundCheck()
        if !verify && !direction && phone != nil { raiseBassSpeakerHeadroom() }
        currentPlan = plan
        planFromPhone = phone != nil
        planPhone = phone
        lastMacDualOffsets = [:]
        if let phone {
            calibPhase = .waitingForPhone
            phone.send(ServerMessage.calibrationPlan(plan))
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                if self?.calibPhase == .waitingForPhone, self?.currentPlan?.id == plan.id {
                    let msg = "The iPhone didn't start recording. Check microphone permission."
                    self?.calibPhase = .failed(msg)
                    phone.send(ServerMessage.error(msg))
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
                guard self.engine.startCalibration(plan) else {
                    _ = rec.stop(); self.micRecorder = nil
                    self.calibPhase = .failed("A speaker dropped out before calibrating. Try again.")
                    return
                }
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

    /// 2.5-second No-iPhone Mac-Mic Quick Re-Sync: catches Bluetooth reconnect latency shifts using
    /// 2 rapid chirps per speaker + stored seat-to-Mac geometric offsets (`macMicGeomOffsetMs`).
    /// Never overwrites loudness or Room EQ.
    func quickResyncWithMacMic() {
        guard running, !starting, !quickResyncInProgress else { return }
        // Refuse to open mic if default input is one of our active Bluetooth speakers (HFP trap!).
        if let hfp = SyncEngine.defaultInputIsBluetoothOutput(activeUIDs) {
            calibPhase = .failed("Your Mac's input mic is set to \(hfp). Switch System Settings › Sound › Input to MacBook Microphone before Quick Re-Sync.")
            return
        }
        let ids = activeUIDs
        let names = ids.map { uid in engine.slots.first { $0.uid == uid }?.name ?? uid }
        var plan = CalibrationPlan(id: UUID(), slotIDs: ids, slotNames: names)
        plan.reps = 2
        plan.spacing = 0.40
        plan.chirpDuration = 0.08
        plan.preroll = 0.25
        plan.useCurrentDelays = false
        plan.sweepDuration = nil

        let geomOffsets: [String: Double] = Dictionary(uniqueKeysWithValues: ids.compactMap { uid in
            configs[uid]?.macMicGeomOffsetMs.map { (uid, $0) }
        })

        MicRecorder.requestPermission { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.calibPhase = .failed(MicRecorder.RecorderError.denied.localizedDescription)
                return
            }
            let rec = MicRecorder()
            do {
                try rec.start()
            } catch {
                self.calibPhase = .failed(error.localizedDescription)
                return
            }
            self.stopSurroundCheck()
            self.quickResyncInProgress = true
            self.micRecorder = rec
            guard self.engine.startCalibration(plan) else {
                _ = rec.stop(); self.micRecorder = nil
                self.quickResyncInProgress = false
                self.calibPhase = .failed("A speaker dropped out before re-syncing. Try again.")
                return
            }
            let dur = plan.preroll + Double(ids.count * plan.reps) * plan.spacing + 0.65
            self.calibPhase = .recording(start: Date(), duration: dur, viaPhone: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + dur) { [weak self] in
                guard let self, self.micRecorder === rec else { return }
                let samples = rec.stop()
                self.micRecorder = nil
                self.calibPhase = .analyzing
                let sr = rec.sampleRate
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let offsets = try CalibrationAnalyzer.quickTimingOffsets(
                            recording: samples,
                            sampleRate: sr,
                            plan: plan,
                            geometricOffsetsMs: geomOffsets
                        )
                        DispatchQueue.main.async {
                            self.quickResyncInProgress = false
                            let maxO = offsets.values.max() ?? 0
                            var cfgs = self.configs
                            for (uid, off) in offsets {
                                cfgs[uid]?.alignMs = ((maxO - off) * 10).rounded() / 10
                                cfgs[uid]?.trimMs = 0
                                if let dev = self.devices.first(where: { $0.uid == uid }) {
                                    cfgs[uid]?.calibratedReportedLatencyMs = dev.latencyMs
                                    cfgs[uid]?.calibratedTransportLatencyMs = Self.transportLatencyMs(dev)
                                }
                            }
                            self.configs = cfgs
                            self.calibratedSet.formUnion(offsets.keys)
                            self.resyncPrompt = nil
                            let geomNote = geomOffsets.count == ids.count ? " (seat-compensated)" : ""
                            self.status = "Quick re-synced \(offsets.count) speakers in 2.5 s\(geomNote)"
                            self.calibPhase = .done
                            self.save()
                            // Re-timed only (seat-compensated via the stored seat-to-Mac offsets):
                            // keep the seat's flag, store the new delays in the active seat.
                            self.recordSeatCalibration(calibrated: nil)
                            self.scheduleBroadcast()
                        }
                    } catch {
                        DispatchQueue.main.async {
                            self.quickResyncInProgress = false
                            self.calibPhase = .failed(error.localizedDescription)
                        }
                    }
                }
            }
        }
    }

    /// Dual-records on the Mac's built-in mic alongside an iPhone full calibration to learn
    /// the physical seat-to-Mac geometric timing offset (`macMicGeomOffsetMs`) per speaker.
    private func startMacDualRecordIfSafe(plan: CalibrationPlan) {
        guard !plan.useCurrentDelays, plan.direction != true else { return }
        guard SyncEngine.defaultInputIsBluetoothOutput(activeUIDs) == nil else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let rec = MicRecorder()
        guard (try? rec.start()) != nil else { return }
        macDualRecorder = rec
        let chirpDuration = plan.preroll + Double(plan.slotIDs.count * plan.reps) * plan.spacing + 0.8
        DispatchQueue.main.asyncAfter(deadline: .now() + chirpDuration) { [weak self] in
            guard let self, self.macDualRecorder === rec else { return }
            let samples = rec.stop()
            self.macDualRecorder = nil
            let sr = rec.sampleRate
            var timingOnly = plan
            timingOnly.sweepDuration = nil
            DispatchQueue.global(qos: .utility).async {
                if let res = try? CalibrationAnalyzer.analyze(recording: samples, sampleRate: sr, plan: timingOnly) {
                    var map: [String: Double] = [:]
                    for m in res.measurements where m.ok { map[m.id] = m.offsetMs }
                    DispatchQueue.main.async { self.lastMacDualOffsets = map }
                }
            }
        }
    }

    enum PrivacyPane: String {
        case microphone = "Privacy_Microphone"
        case systemAudio = "Privacy_ScreenCapture"
        case accessibility = "Privacy_Accessibility"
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
        if (samples.lazy.map { abs($0) }.max() ?? 0) < 1e-5 {
            privacyHint = .microphone
            calibPhase = .failed("The microphone recorded pure silence — macOS is blocking it. Allow SpeakerSync under Privacy & Security › Microphone, then calibrate again.")
            return
        }
        calibPhase = .analyzing
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let full = try CalibrationAnalyzer.analyzeFull(recording: samples, sampleRate: sampleRate, plan: plan)
                var enriched = full.result
                for k in enriched.measurements.indices {
                    if k < full.repOffsetsMs.count, !full.repOffsetsMs[k].isEmpty {
                        enriched.measurements[k].repOffsetsMs = full.repOffsetsMs[k]
                    }
                    if k < full.thdBassPct.count {
                        enriched.measurements[k].thdBassPct = full.thdBassPct[k]
                    }
                    if k < full.fineResponsesDB.count {
                        enriched.measurements[k].fineResponseDB = full.fineResponsesDB[k]
                    }
                    if k < full.impulses.count, let imp = full.impulses[k], imp.valid {
                        enriched.measurements[k].impulseEnvelope = CalibrationAnalyzer.analyzeImpulseEnvelope(
                            imp.rir, peakIndex: imp.peakIndex, sampleRate: sampleRate, durationMs: 30.0, points: 96
                        )
                    }
                }
                for m in enriched.measurements {
                    Self.log.notice("measured \(m.name, privacy: .public): \(m.offsetMs) ms, \(m.levelDB) dB, snr \(m.snrDB), jitter \(m.jitterMs), thd \(m.thdBassPct ?? -1), ok \(m.ok)")
                }
                DispatchQueue.main.async {
                    self?.applyCalibration(enriched, thdByBand: full.thdByBand)
                }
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

    private var planFromPhone = false

    /// Delay every speaker so its sound arrives at the mic at the same moment as the slowest one,
    /// fit Schroeder-aware parametric Room EQ, then finalize post-EQ K-weighted level matching.
    func applyCalibration(_ result: CalibrationResult, thdByBand: [[Double?]?]? = nil) {
        guard let plan = currentPlan, plan.id == result.planID else { return }
        lastMeasurements = result.measurements
        for m in result.measurements where m.ok {
            if let r = m.responseDB { lastResponsesByUID[m.id] = r }
            if let imp = m.impulseEnvelope { lastImpulsesByUID[m.id] = imp }
            if let reps = m.repOffsetsMs { lastRepOffsetsByUID[m.id] = reps }
            if let thd = m.thdBassPct { lastTHDBassByUID[m.id] = thd }
        }

        let bad = result.measurements.filter { !$0.ok }
        let good = result.measurements.filter(\.ok)
        guard good.count >= 2 || (good.count == 1 && result.measurements.count == 1) else {
            calibPhase = .failed(CalibrationError.speakersNotHeard(bad.map(\.name)).localizedDescription)
            let msg = CalibrationError.speakersNotHeard(bad.map(\.name)).localizedDescription
            if let p = planPhone { p.send(ServerMessage.error(msg)) } else { server.broadcast(.error(msg)) }
            return
        }

        let maxO = good.map(\.offsetMs).max() ?? 0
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
            if let dev = devices.first(where: { $0.uid == m.id }) {
                cfgs[m.id]?.calibratedReportedLatencyMs = dev.latencyMs
                cfgs[m.id]?.calibratedTransportLatencyMs = Self.transportLatencyMs(dev)
            }
            if planFromPhone, !plan.useCurrentDelays, let macOff = lastMacDualOffsets[m.id] {
                cfgs[m.id]?.macMicGeomOffsetMs = ((m.offsetMs - macOff) * 10).rounded() / 10
            }
        }

        // 1. Run Schroeder-aware parametric Room EQ & automatic bass setup BEFORE finalizing loudness.
        let summary = applyToneAndBass(result, thdByBand: thdByBand, into: &cfgs)

        // 2. Post-EQ ITU-R BS.1770 K-weighted loudness matching (iPhone full calibration only; never on Verify).
        if matchLevels && planFromPhone && !plan.useCurrentDelays {
            // One level scale for every speaker (the analyzer's), plus each speaker's Room EQ.
            var filters: [String: [ParametricBand]] = [:]
            if tone.on { for m in good { if let f = cfgs[m.id]?.toneFilters { filters[m.id] = f } } }
            let gains = ToneMatch.levelMatchGains(good, filters: filters, sampleRate: engine.sampleRate)
            for (id, g) in gains { cfgs[id]?.gainDB = g }
            // Measured at full volume and now matched: keep the bass speaker's raised volume.
            if let u = bassSpeakerUID, gains[u] != nil { headroomRestore = nil }
        }

        configs = cfgs
        calibratedSet = Set(good.map(\.id))
        resyncPrompt = nil
        if plan.sweepDuration != nil { lastSetupSummary = summary }
        // Seat flag: measured at the seat with the iPhone → calibrated here (only if every speaker
        // was heard). The Mac's own mic measures at the Mac, not necessarily where you sit → not
        // seat-calibrated, so at-the-seat-only rendering stays off.
        if !plan.useCurrentDelays { lastDelayCalFromPhone = planFromPhone }
        recordSeatCalibration(calibrated: planFromPhone ? (bad.isEmpty ? true : nil) : false)
        save()
        calibPhase = bad.isEmpty ? .done
            : .failed("Synced \(good.count) speakers. Couldn't reliably hear \(bad.map(\.name).joined(separator: ", ")) — turn it up and calibrate again.")
        server.broadcast(.calibrationApplied(result.measurements))
        scheduleBroadcast()
    }

    /// Schroeder-aware parametric Room EQ and automatic THD-protected bass setup from the sweeps.
    private func applyToneAndBass(_ result: CalibrationResult, thdByBand: [[Double?]?]?, into cfgs: inout [String: SpeakerConfig]) -> String? {
        let ms = result.measurements
        let responses = ms.map { $0.ok ? $0.responseDB : nil }
        guard responses.contains(where: { $0 != nil }) else { return nil }
        let thdBass = ms.map(\.thdBassPct)
        var parts: [String] = []
        let bi = bassSpeakerUID.flatMap { uid in ms.firstIndex { $0.id == uid } }
        // 1. Crossover first (it only depends on the other speakers' bass reach), so the Room EQ knows
        // what the bass speaker plays.
        var setup: (crossoverHz: Double, levelDB: Double)?
        if tone.autoBass, bass.on, let bi {
            setup = ToneMatch.bassSetup(responses, bassIndex: bi, thdByBand: thdByBand, sampleRate: engine.sampleRate)
        }
        let crossover = setup?.crossoverHz ?? bass.crossoverHz
        // 2. Room EQ. Front (|azimuth| ≤ 75°) and rear (≥ 100°) roles: the fronts' treble cuts stay
        // small and the rears' treble aims at the fronts.
        var filters: [[ParametricBand]?] = []
        if tone.on {
            var front = Set<Int>(), rear = Set<Int>()
            for (k, m) in ms.enumerated() {
                guard let az = cfgs[m.id]?.azimuth else { continue }
                let a = abs(Placement.normalize(az))
                if a <= 75 { front.insert(k) } else if a >= 100 { rear.insert(k) }
            }
            filters = ToneMatch.parametricCorrections(
                responses: responses,
                fineResponses: ms.map { $0.ok ? $0.fineResponseDB : nil },
                thdBassPct: thdBass,
                thdByBand: thdByBand,
                bassIndex: bass.on ? bi : nil,
                crossoverHz: bass.on && bi != nil ? crossover : nil,
                target: tone.targetCurve,
                frontIndices: front,
                rearIndices: rear,
                sampleRate: engine.sampleRate
            )
        }
        // 3. Bass level after the bass speaker's own room-boom cuts, so the level accounts for them.
        // Only what the bass lane actually applies: cuts below crossover x 1.3 (RenderState).
        if let s0 = setup, let bi, bi < filters.count,
           let bf = filters[bi]?.filter({ $0.gainDB < -0.05 && $0.freq < s0.crossoverHz * 1.3 }), !bf.isEmpty {
            setup = ToneMatch.bassSetup(responses, bassIndex: bi, thdByBand: thdByBand, bassFilters: bf,
                                        sampleRate: engine.sampleRate) ?? setup
        }
        if let setup, let bi {
            var b = bass
            b.crossoverHz = setup.crossoverHz
            b.levelDB = setup.levelDB
            bass = b
            parts.append(String(format: "Bass: %@ ≤ %.0f Hz, %+.1f dB", ms[bi].name, setup.crossoverHz, setup.levelDB))
        }
        if tone.on {
            var n = 0
            for (k, m) in ms.enumerated() {
                guard k < filters.count, let f = filters[k] else { continue }
                cfgs[m.id]?.toneFilters = f
                // Populate legacy 9-band summary for quick bar charts / older remote clients.
                cfgs[m.id]?.toneDB = ToneMatch.eqBands.map { fc in
                    (ToneMatch.responseDB(filters: f, at: fc, sampleRate: engine.sampleRate) * 10).rounded() / 10
                }
                n += 1
                Self.log.notice("peq \(m.name, privacy: .public) [\(self.tone.targetCurve.rawValue, privacy: .public)]: \(f.count) bands")
            }
            if n > 0 { parts.insert("Room EQ (\(tone.targetCurve.label)) \(n) speaker\(n == 1 ? "" : "s")", at: 0) }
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
            guard engine.startCalibration(plan) else {
                let msg = "A speaker dropped out before calibrating. Try again."
                calibPhase = .failed(msg)
                conn.send(ServerMessage.error(msg))
                return
            }
            startMacDualRecordIfSafe(plan: plan)
            calibPhase = .recording(start: Date(), duration: plan.recordDuration, viaPhone: true)
            // If the phone never answers (app closed, Wi-Fi dropped), don't stay "Recording on iPhone".
            DispatchQueue.main.asyncAfter(deadline: .now() + plan.recordDuration + 30) { [weak self] in
                guard let self, self.currentPlan?.id == plan.id, case .recording(_, _, true) = self.calibPhase else { return }
                self.calibPhase = .failed("No result from the iPhone.")
            }
        case .calibrationResult(let r):
            applyCalibration(r)
        case .calibrationFailed(let planID, let reason):
            guard planID == currentPlan?.id else { return }
            engine.rs.cancelCalibration()   // stop the chirps the phone no longer listens to
            calibPhase = .failed(reason)
        case .startDirectionPass:
            beginCalibration(verify: false, phone: conn, direction: true)
        case .directionPassDone(let id, let heading, let cues):
            for c in cues {
                let name = engine.slots.first { $0.uid == c.slotID }?.name ?? c.slotID
                Self.log.notice("direction \(name, privacy: .public): azimuth \(c.azimuthDeg ?? .nan) deg, confidence \(c.confidence ?? .nan), turned \(heading)")
            }
            if currentPlan?.id == id {
                calibPhase = calibratedSet.isEmpty ? .idle : .done
                // The azimuths (sent just before this message) were measured at this seat.
                // Seal the seat only if the delays were also measured here (iPhone); otherwise keep the flag.
                if cues.contains(where: { $0.azimuthDeg?.isFinite == true }) {
                    recordSeatCalibration(calibrated: lastDelayCalFromPhone ? true : nil)
                }
                refreshSpeakerHint()
            }
        case .setTrim(let id, let ms):
            configs[id]?.trimMs = max(-400, min(400, ms))
        case .setGain(let id, let db):
            configs[id]?.gainDB = db
        case .setMuted(let id, let muted):
            configs[id]?.muted = muted
        case .identify(let id):
            if id.isEmpty { engine.rs.identifySlot = -1 } else { identify(id) }
        case .identifyToLocate(let id):
            if id.isEmpty { engine.rs.identifySlot = -1 } else { identify(id, seconds: 2.5, locate: true) }
        case .setAzimuth(let id, let az):
            configs[id]?.azimuth = Placement.normalize(az.rounded())
        case .setMaster(let db):
            masterDB = db
        case .setMasterMuted(let muted):
            masterMuted = muted
        case .setBypass(let mode):
            bypassMode = mode
        case .setSlotEnabled(let id, let enabled):
            configs[id]?.enabled = enabled
        case .setSlotBass(let id, let db):
            setSlotBass(id, db)
        case .setEQ(let newEQ):
            eq = newEQ
        case .setBass(let newBass):
            bass = newBass
        case .setTone(let newTone):
            tone = newTone
        case .resetTone:
            resetTone()
        case .setUpmixPreset(let preset):
            upmixPreset = preset
        case .setLipSync(let on, let adjustMs):
            lipSyncOn = on
            videoAdjustMs = max(-200, min(300, adjustMs))
        case .setSource(let id):
            selectSource(id: id)
        case .setSurroundFormat(let raw):
            if let f = SurroundFormat(rawValue: raw) { surroundFormat = f }
        case .setFilePlaying(let playing):
            filePlaying = playing
        case .selectProfile(let id):
            applyProfile(id)
        case .setTestMode(let mode):
            switch mode {
            case .none:
                setOrbit(false)
                setChannelWalk(false)
            case .orbit:
                setOrbit(true)
            case .channelWalk(let raw):
                setChannelWalk(true, format: SurroundFormat(rawValue: raw))
            }
        case .quickResync:
            quickResyncRequester = conn
            if hasMacMicGeometry {
                quickResyncWithMacMic()
            } else {
                beginCalibration(verify: true, phone: conn)
            }
        case .setMeterSubscription(let on):
            let key = ObjectIdentifier(conn)
            if on { meterSubscribers.insert(key) } else { meterSubscribers.remove(key) }
        case .setAutoLevel(let a):
            autoLevel = a
        case .setRunning(let on):
            if on && !running { start() } else if !on && running { stop() }
        case .setUpmix(var u):
            // The seat flag is the Mac's (seat picker); older remotes don't send it.
            u.seatCalibrated = upmix.seatCalibrated
            u.widerSides = upmix.widerSides     // Mac-only option; the iPhone doesn't show or send it
            upmix = u
        case .orbitTest(let on):
            setOrbit(on)
        case .saveSeat(let name, let icon):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            saveSeat(name: trimmed.isEmpty ? "Seat" : String(trimmed.prefix(40)), icon: icon)
        case .renameProfile(let id, let name):
            renameProfile(id, to: String(name.prefix(40)))
        case .dismissSpeakerHint:
            dismissSpeakerHint()
        }
    }

    func selectSource(id: String) {
        if id == "system" {
            source = .system
        } else if id == "file" {
            source = .file
        } else if id == "noise" {
            source = .noise
        } else if id == "orbit" {
            setOrbit(true)
        } else if id == "channelWalk" {
            setChannelWalk(true)
        } else if id.hasPrefix("surround:") {
            let uid = String(id.dropFirst("surround:".count))
            if let d = surroundInputs.first(where: { $0.uid == uid }) {
                source = .surround(d.uid, d.name)
            }
        } else if id.hasPrefix("app:"), let raw = UInt32(id.dropFirst("app:".count)) {
            if let p = processes.first(where: { $0.objectID == raw }) {
                source = .app(p.objectID, p.name)
            }
        }
    }

    func availableSourceOptions() -> [SourceOption] {
        var opts: [SourceOption] = [
            SourceOption(id: "system", label: "System audio", kind: .system)
        ]
        for d in surroundInputs {
            opts.append(SourceOption(id: "surround:\(d.uid)", label: "Surround: \(d.name)", kind: .surround))
        }
        for p in processes.prefix(12) {
            opts.append(SourceOption(id: "app:\(p.objectID)", label: p.name, kind: .app, isPlaying: p.isPlaying))
        }
        if let url = fileURL {
            opts.append(SourceOption(id: "file", label: url.lastPathComponent, kind: .file, isPlaying: filePlaying))
        }
        return opts
    }

    var activeTestMode: TestMode {
        switch source {
        case .orbit: .orbit
        case .channelWalk: .channelWalk(formatRaw: surroundFormat.rawValue)
        default: .none
        }
    }

    func sessionState() -> SessionState {
        let eff = effectiveDelays()
        let slots = devices.map { d -> SlotInfo in
            let c = configs[d.uid] ?? SpeakerConfig()
            return SlotInfo(
                id: d.uid,
                name: d.name,
                azimuth: c.azimuth,
                stereoPair: c.stereoPair,
                isBluetooth: d.isBluetooth,
                alignMs: c.alignMs,
                trimMs: c.trimMs,
                gainDB: c.gainDB,
                muted: c.muted,
                reportedLatencyMs: d.latencyMs,
                effectiveDelayMs: eff[d.uid],
                enabled: c.enabled,
                bassDB: isBassSpeaker(d.uid) ? bass.levelDB : Self.clampSlotBass(c.bassDB),
                toneDB: c.toneDB,
                toneFilters: c.toneFilters,
                responseDB: lastResponsesByUID[d.uid],
                detached: detachedSpeakers[d.uid] != nil
            )
        }
        return SessionState(
            macName: Host.current().localizedName ?? "Mac",
            running: running,
            sampleRate: engine.sampleRate,
            masterDB: masterDB,
            sourceName: source.label,
            calibrated: isCalibrated,
            upmix: upmix,
            orbitTest: source == .orbit,
            slots: slots,
            masterMuted: masterMuted,
            bypassMode: bypassMode,
            eq: eq,
            bass: bass,
            tone: tone,
            upmixPreset: upmixPreset,
            lipSyncOn: lipSyncOn,
            videoDelayMs: videoDelayMs,
            videoAdjustMs: videoAdjustMs,
            sourceID: source.sourceID,
            availableSources: availableSourceOptions(),
            surroundFormatRaw: surroundFormat.rawValue,
            profiles: profileStore.summaries,
            activeProfileID: profileStore.activeProfileID,
            resyncPrompt: resyncPrompt,
            activeTest: activeTestMode,
            filePlaying: filePlaying,
            hfpMicWarning: hfpMicWarning,
            autoLevel: autoLevel,
            seatCalibratedProfileIDs: profileStore.profiles.filter(\.calibratedHere).map(\.id),
            speakerHint: speakerHint
        )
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

    // MARK: Meters & 12 Hz iOS Telemetry

    private func tickMeters() {
        guard running else {
            if meters.input != 0 || !meters.slot.isEmpty {
                meters.input = 0
                meters.slot = [:]
                meters.radarAmbience = 0
                meters.radarSub = 0
                meters.orbitAzimuth = nil
                meters.testChannelIndex = nil
                meters.autoLevelGainDB = 0
                meters.limiterGainReductionDB = 0
                meters.autoLevelLUFS = -70
            }
            return
        }
        checkEngineAlive()
        let rs = engine.rs
        let visible = NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
        let needTelemetry = visible || !meterSubscribers.isEmpty

        if needTelemetry {
            var slotMap: [String: Float] = [:]
            for (i, uid) in activeUIDs.enumerated() where i < RenderState.maxSlots {
                slotMap[uid] = rs.slotPeak[i]
            }
            let bins = (0..<RenderState.radarBins).map { rs.radarDirect[$0] }
            let walkIdx: Int? = source == .channelWalk ? Int(rs.testChannelIndex) : nil
            let walkAz: Double? = source == .channelWalk ? Double(rs.testChannelAzimuth) : nil
            let inCh: [Float] = (source.isSurround || source == .channelWalk)
                ? (0..<surroundFormat.channels.count).map { rs.inChPeak[$0] }
                : []

            if visible {
                setIfChanged(\.slot, slotMap)
                setIfChanged(\.input, rs.inputPeak)
                setIfChanged(\.fileProgress, rs.fileProgress)
                setIfChanged(\.orbitAzimuth, source == .orbit ? Double(rs.orbitAzimuth) : nil)
                setIfChanged(\.radarDirect, bins)
                setIfChanged(\.radarAmbience, rs.radarAmbience)
                setIfChanged(\.radarSub, rs.radarSub)
                setIfChanged(\.testChannelIndex, walkIdx)
                setIfChanged(\.testChannelAzimuth, walkAz)
                setIfChanged(\.testChannelIsLFE, source == .channelWalk && rs.testChannelIsLFE)
                setIfChanged(\.testChannelIsOverhead, source == .channelWalk && rs.testChannelIsOverhead)
                setIfChanged(\.autoLevelGainDB, rs.autoLevelGainDB)
                setIfChanged(\.limiterGainReductionDB, rs.limiterGainReductionDB)
                setIfChanged(\.autoLevelLUFS, rs.autoLevelLUFS)
                if source.isSurround || source == .channelWalk {
                    setIfChanged(\.inChannels, inCh)
                    setIfChanged(\.discrete, source == .channelWalk ? true : rs.discreteActive)
                }
            }

            if !meterSubscribers.isEmpty, Date().timeIntervalSince(lastMeterBroadcast) >= 1.0 / 12.0 {
                lastMeterBroadcast = Date()
                let snap = MeterSnapshot(
                    input: rs.inputPeak,
                    slots: slotMap,
                    inChannels: inCh.isEmpty ? nil : inCh,
                    discrete: source == .channelWalk ? true : rs.discreteActive,
                    orbitAzimuth: source == .orbit ? rs.orbitAzimuth : nil,
                    testChannelIndex: walkIdx,
                    testChannelAzimuth: walkAz.map { Float($0) },
                    radarDirect: bins.map { UInt8(max(0, min(255, ($0 * 255).rounded()))) },
                    radarAmbience: UInt8(max(0, min(255, (rs.radarAmbience * 255).rounded()))),
                    radarSub: UInt8(max(0, min(255, (rs.radarSub * 255).rounded()))),
                    autoLevelGainDB: rs.autoLevelGainDB,
                    limiterGainReductionDB: rs.limiterGainReductionDB,
                    autoLevelLUFS: rs.autoLevelLUFS
                )
                for client in server.clients where meterSubscribers.contains(ObjectIdentifier(client)) {
                    client.send(ServerMessage.meters(snap))
                }
            }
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
    }

    private func setIfChanged<T: Equatable>(_ key: ReferenceWritableKeyPath<Meters, T>, _ value: T) {
        if meters[keyPath: key] != value { meters[keyPath: key] = value }
    }

    // MARK: Persistence

    private func save() {
        guard !loading, !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.saveNow()
        }
    }

    private func saveNow() {
        saveScheduled = false
        guard !loading else { return }
        let d = UserDefaults.standard
        if let data = try? JSONEncoder().encode(configs) { d.set(data, forKey: "configs.v2") }
        if let data = try? JSONEncoder().encode(upmix) { d.set(data, forKey: "upmix.v2") }
        d.set(upmixPreset.rawValue, forKey: "upmixPreset")
        d.set(masterDB, forKey: "masterDB")
        switch source {
        case .system: d.set("system", forKey: "source.v1")
        case .surround(let uid, _): d.set("surround:\(uid)", forKey: "source.v1")
        default: break
        }
        d.set(surroundFormat.rawValue, forKey: "surroundFormat")
        d.set(clockUID, forKey: "clockUID")
        d.set(matchLevels, forKey: "matchLevels")
        d.set(Array(calibratedSet), forKey: "calibratedSet")
        d.set(lipSyncOn, forKey: "lipSyncOn")
        d.set(hideDockIcon, forKey: "hideDockIcon")
        if let data = try? JSONEncoder().encode(eq) { d.set(data, forKey: "eq.v1") }
        if let data = try? JSONEncoder().encode(bass) { d.set(data, forKey: "bass.v1") }
        if let data = try? JSONEncoder().encode(tone) { d.set(data, forKey: "tone.v1") }
        if let data = try? JSONEncoder().encode(autoLevel) { d.set(data, forKey: "autolevel.v1") }
        d.set(videoAdjustMs, forKey: "videoAdjustMs")
    }

    private func load() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "configs.v2"), var c = try? JSONDecoder().decode([String: SpeakerConfig].self, from: data) {
            for k in c.keys where c[k]!.gainDB <= -20 { c[k]!.gainDB = 0 }
            for k in c.keys where CA.isInternalDevice(k) { c[k] = nil }
            configs = c
        }
        if let data = d.data(forKey: "upmix.v2"), let u = try? JSONDecoder().decode(UpmixSettings.self, from: data) {
            upmix = u
        }
        if d.object(forKey: "upmixPreset") != nil, let p = UpmixPreset(rawValue: Int32(d.integer(forKey: "upmixPreset"))) {
            upmixPreset = p
        }
        if d.object(forKey: "masterDB") != nil { masterDB = d.double(forKey: "masterDB") }
        d.removeObject(forKey: "masterMuted")
        if let f = d.string(forKey: "surroundFormat").flatMap(SurroundFormat.init(rawValue:)) { surroundFormat = f }
        if d.object(forKey: "matchLevels") != nil { matchLevels = d.bool(forKey: "matchLevels") }
        clockUID = d.string(forKey: "clockUID")
        calibratedSet = Set(d.stringArray(forKey: "calibratedSet") ?? [])
        if let data = d.data(forKey: "eq.v1"), let e = try? JSONDecoder().decode(EQSettings.self, from: data) { eq = e }
        if let data = d.data(forKey: "bass.v1"), let b = try? JSONDecoder().decode(BassSettings.self, from: data) { bass = b }
        if let data = d.data(forKey: "tone.v1"), let t = try? JSONDecoder().decode(ToneSettings.self, from: data) { tone = t }
        if let data = d.data(forKey: "autolevel.v1"), let a = try? JSONDecoder().decode(AutoLevelSettings.self, from: data) { autoLevel = a }
        if d.object(forKey: "lipSyncOn") != nil { lipSyncOn = d.bool(forKey: "lipSyncOn") }
        hideDockIcon = d.bool(forKey: "hideDockIcon")
        videoAdjustMs = d.double(forKey: "videoAdjustMs")
    }
}
