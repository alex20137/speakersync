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
    /// Low-shelf bass EQ (below ~250 Hz), dB.
    var bassDB: Double = 0
    /// Legacy 9-band tone-matching EQ from calibration: dB per `ToneMatch.eqBands`. nil = none.
    var toneDB: [Double]?
    /// Schroeder-aware parametric Room EQ filters (up to 9 bands). Preferred over `toneDB` when present.
    var toneFilters: [ParametricBand]?
    /// CoreAudio reported latency (ms) at the time this speaker was last calibrated (detects BT shifts).
    var calibratedReportedLatencyMs: Double?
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
        bassDB = try c.decodeIfPresent(Double.self, forKey: .bassDB) ?? bassDB
        toneDB = try c.decodeIfPresent([Double].self, forKey: .toneDB)
        toneFilters = try c.decodeIfPresent([ParametricBand].self, forKey: .toneFilters)
        calibratedReportedLatencyMs = try c.decodeIfPresent(Double.self, forKey: .calibratedReportedLatencyMs)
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
        case .noise: "Test sound"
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
    var isSpeakerSyncDriver: Bool {
        if case .surround(let uid, _) = self { return uid == SpeakerSyncDriver.uid }
        return false
    }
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
    @Published var testSoundBirds = false { didSet { pushParams(); save(); scheduleBroadcast() } }
    /// What the last calibration set besides timing, e.g. "Room EQ 3 speakers · Bass 90 Hz, +2 dB".
    @Published var lastSetupSummary: String?
    /// Surround check: the speaker playing test noise right now, and whether it stays on it.
    @Published private(set) var checkUID: String?
    @Published var checkHold = false
    private var checkTimer: Timer?
    private var lastBass: (BassSettings, Int, Double, Double, Double?)?
    private var lastEQ: (EQSettings, Double)?
    private var lastToneKey: String?
    private var lastSlotBassDB: [Double] = []
    private var lastSlotBassRate: Double = 0
    private var lastAutoLevel: AutoLevelSettings?
    private var lastDiscreteFormat: SurroundFormat?
    private var lastLipSyncKey: String?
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
    private var previousDefaultSystemOutput: AudioObjectID?
    @Published var fileURL: URL?
    @Published var filePlaying = true { didSet { pushParams(); scheduleBroadcast() } }
    @Published var clockUID: String? { didSet { if oldValue != clockUID { save(); if running { start() } } } }
    @Published var calibPhase: CalibPhase = .idle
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
    /// Pull surround audio over `'ssau'` custom property instead of opening a CoreAudio input stream,
    /// avoiding the macOS orange microphone privacy indicator during playback.
    @Published var hideMicIndicator = false {
        didSet {
            save()
            if running && source.isSpeakerSyncDriver && !starting { start() }
        }
    }
    /// Warning when macOS's default mic is one of our active Bluetooth speakers (HFP mono downgrade risk).
    @Published var hfpMicWarning: String?
    /// Actionable prompt suggesting a 2.5 s Quick Re-Sync after a Bluetooth reconnect or latency shift.
    @Published var resyncPrompt: String? { didSet { scheduleBroadcast() } }
    /// Bluetooth speakers temporarily dropped during playback (uid -> name) that will auto-rejoin on return.
    @Published private(set) var detachedSpeakers: [String: String] = [:]
    /// Undoable toast shown when Bluetooth auto-switching activates a `RoomProfile`.
    @Published var autoSwitchToast: (name: String, previous: RoomProfile)?
    /// True when the native `SpeakerSync.driver` HAL plugin is installed.
    @Published private(set) var driverInstalled = SpeakerSyncDriver.isInstalled
    /// Whether macOS Accessibility trust is granted for the fallback `CGEventTap` volume keys.
    @Published private(set) var volumeKeysGranted = VolumeKeyTap.hasPermission
    /// Local IP:port where the iPhone remote server is listening (shown when no phone is connected).
    @Published private(set) var remoteAddress: String?
    /// Number of seat positions averaged into current calibration (1 = single-seat, 2+ = multi-seat).
    @Published private(set) var seatCount: Int = 0

    let lipSync = LipSyncDevice()
    let profileStore = RoomProfileStore()
    private let volumeKeyTap = VolumeKeyTap()
    private var driverVolumeObserver: SpeakerSyncDriver.VolumeObserver?
    private var syncingFromDriver = false
    private var lastSentDriverDB: Float?
    private var lastSentDriverMuted: Bool?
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
    private var pendingCalibration: (verify: Bool, phone: LineConnection<ClientMessage>?)?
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
    private var startToken: UInt64 = 0
    private var latencyCompMsByUID: [String: Double] = [:]
    private var seatHistory: [String: [SlotMeasurement]] = [:]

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
        refreshProcesses()
        restoreInitialSource()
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
        }
        server.onReady = { [weak self] c in
            guard let self else { return }
            c.send(ServerMessage.state(self.sessionState()))
        }
        server.onListeningPortChanged = { [weak self] port in
            guard let self else { return }
            if let ip = RemoteServer.localIPv4Address() {
                self.remoteAddress = "\(ip):\(port)"
            } else {
                self.remoteAddress = ":\(port)"
            }
        }
        server.start()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in self?.tickMeters() }
        // Clean up at quit even when no window ever appeared (menu-bar-only use).
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.shutdown()
        }
        loading = false
    }

    // MARK: Volume keys & Native HAL Driver Volume Sync

    private var hudBadge: String {
        if bypassMode == .originalBuiltIn { return "Original" }
        if source.isSurround && meters.discrete { return surroundFormat.rawValue }
        return upmix.mode == .surround ? "3D" : "Stereo"
    }

    private var isRoutingThroughVirtualDriver: Bool {
        lipSync.usingVirtualDriver || (running && source.isSpeakerSyncDriver && SpeakerSyncDriver.isInstalled)
    }

    private func setupVolumeKeys() {
        // Yield automatically when the native SpeakerSync.driver HAL volume control is handling F10/F11/F12 + macOS OSD.
        volumeKeyTap.isActive = { [weak self] in
            guard let self else { return false }
            return self.running && !self.isRoutingThroughVirtualDriver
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
            guard let self, self.running, self.isRoutingThroughVirtualDriver else { return }
            let isOwnVolumeEcho = self.lastSentDriverDB.map { abs($0 - db) < 0.05 } ?? false
            let isAtCeilingWhileBoosted = (db >= -0.05 && self.masterDB > 0.05)
            self.syncingFromDriver = true
            var resetDriverCeiling = false
            if !isOwnVolumeEcho && !isAtCeilingWhileBoosted {
                if self.masterDB > 0.05 && (self.lastSentDriverDB ?? 0) >= -0.05 && db < -0.05 && db >= -4.5 {
                    let stepped = max(-40.0, min(12.0, ((self.masterDB + Double(db)) * 8).rounded() / 8))
                    self.masterDB = stepped
                    if stepped > 0.05 {
                        resetDriverCeiling = true
                    } else {
                        self.lastSentDriverDB = db
                    }
                } else {
                    let clamped = max(-40.0, min(12.0, Double(db)))
                    if abs(self.masterDB - clamped) > 0.05 {
                        self.masterDB = clamped
                        self.lastSentDriverDB = db
                    }
                }
            }
            if self.lastSentDriverMuted != muted && self.masterMuted != muted {
                self.masterMuted = muted
            }
            self.lastSentDriverMuted = muted
            self.syncingFromDriver = false
            if resetDriverCeiling {
                self.syncVolumeToDriverIfNeeded()
            }
        }
    }

    private func syncVolumeToDriverIfNeeded() {
        guard !syncingFromDriver, running, isRoutingThroughVirtualDriver else { return }
        let targetDB = Float(max(-40, min(0, masterDB)))
        if lastSentDriverDB == nil || abs(lastSentDriverDB! - targetDB) > 0.02 {
            lastSentDriverDB = targetDB
            SpeakerSyncDriver.setVolumeDB(targetDB)
        }
        if lastSentDriverMuted != masterMuted {
            lastSentDriverMuted = masterMuted
            SpeakerSyncDriver.setMuted(masterMuted)
        }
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
            let used = list.compactMap { cfgs[$0.uid]?.azimuth }
            cfgs[d.uid] = Self.defaultConfig(for: d, existingAngles: used)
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

            // 2. Detect enabled speakers present in macOS that aren't in the running engine yet
            //    (returning detached speakers, or speakers powered on while already playing).
            let activeSet = Set(activeUIDs)
            let unjoined = activeDevices.prefix(RenderState.maxSlots).filter { !activeSet.contains($0.uid) }
            if !unjoined.isEmpty {
                reconnectWorkItem?.cancel()
                let unjoinedUIDs = unjoined.map(\.uid)
                let item = DispatchWorkItem { [weak self] in
                    self?.handleSpeakerRejoin(unjoinedUIDs)
                }
                reconnectWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
            }

            // 2b. Detect active speaker whose CoreAudio AudioObjectID was replaced in-place (short BT blip < 1s).
            let liveByUID = Dictionary(uniqueKeysWithValues: list.map { ($0.uid, $0) })
            let replacedNames: [String] = engine.slots.compactMap { slot in
                guard activeUIDs.contains(slot.uid),
                      let live = liveByUID[slot.uid],
                      live.objectID != slot.objectID else { return nil }
                return live.name
            }
            if !replacedNames.isEmpty && lostUIDs.isEmpty {
                reconnectWorkItem?.cancel()
                let label = replacedNames.joined(separator: ", ")
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.running, !self.starting else { return }
                    self.status = "\(label) reconnected — rejoining…"
                    self.resyncPrompt = "\(label) reconnected — Bluetooth delay may have shifted."
                    self.start()
                    self.scheduleBroadcast()
                }
                reconnectWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: item)
            }
        } else if !running && !starting {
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

    private func handleSpeakerRejoin(_ joiningUIDs: [String]) {
        guard running, !starting else { return }
        let activeSet = Set(activeUIDs)
        let ready = activeDevices.prefix(RenderState.maxSlots).filter {
            joiningUIDs.contains($0.uid) && !activeSet.contains($0.uid)
        }
        guard !ready.isEmpty else { return }

        for d in ready { detachedSpeakers.removeValue(forKey: d.uid) }
        let label = ready.map(\.name).joined(separator: ", ")
        resyncPrompt = "\(label) connected — Bluetooth delay may have shifted."
        status = "\(label) connected — joining…"
        start()
        scheduleBroadcast()
    }

    private func handleBluetoothLatencyChange(uid: String, reportedMs: Double) {
        applyBluetoothLatencyCompensation(uid: uid, reportedMs: reportedMs)
    }

    private func applyBluetoothLatencyCompensation(uid: String, reportedMs: Double) {
        let name = devices.first { $0.uid == uid }?.name ?? "Bluetooth speaker"
        guard let calMs = configs[uid]?.calibratedReportedLatencyMs else { return }
        let delta = reportedMs - calMs
        if abs(delta) > 2.0 {
            let comp = max(-150.0, min(150.0, (-delta * 10).rounded() / 10))
            if latencyCompMsByUID[uid] != comp {
                latencyCompMsByUID[uid] = comp
                if running {
                    pushParams()
                    scheduleLipSync()
                }
            }
            resyncPrompt = String(format: "%@ latency shifted %+.0f ms — auto-compensated. Tap Quick Sync to verify.", name, delta)
        } else if latencyCompMsByUID.removeValue(forKey: uid) != nil, running {
            pushParams()
            scheduleLipSync()
        }
    }

    private func refreshHFPWarning() {
        let uids = running ? activeUIDs : activeDevices.map(\.uid)
        let prev = hfpMicWarning
        hfpMicWarning = SyncEngine.defaultInputIsBluetoothOutput(uids)
        if prev != hfpMicWarning { scheduleBroadcast() }
    }

    func switchDefaultInputToBuiltInMic() {
        if let mic = CA.builtInInputDevice() {
            CA.setDefaultInput(mic)
        }
        refreshHFPWarning()
    }

    /// Generic default placement: built-in speakers form the front stereo center; newly discovered
    /// external speakers start disabled at clean non-overlapping angles so users opt in intentionally.
    static func defaultConfig(for d: AudioDeviceInfo, existingAngles: [Double] = []) -> SpeakerConfig {
        var c = SpeakerConfig()
        if d.isBuiltIn {
            c.enabled = true; c.azimuth = 0; c.stereoPair = true; c.spread = 15
            return c
        }
        let candidates: [Double] = [-135, 135, -45, 45, -90, 90, 180]
        let pick = candidates.first { cand in
            existingAngles.allSatisfy { ang in
                let diff = abs(((cand - ang + 540).truncatingRemainder(dividingBy: 360)) - 180)
                return diff >= 20
            }
        } ?? 45
        c.azimuth = pick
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
            lastUsed: Date()
        )
    }

    @discardableResult
    func saveCurrentAsProfile(name: String, icon: String = "hifispeaker.2.fill", autoSwitch: Bool = false) -> RoomProfile {
        let p = profileStore.save(snapshotCurrentProfile(name: name, icon: icon, autoSwitch: autoSwitch))
        profileStore.markUsed(p.id)
        scheduleBroadcast()
        return p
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
        upmix = profile.upmix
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
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        let capture = tapBlocked ? SyncEngine.Capture.none : source.capture
        let clock = clockUID
        let hideMic = hideMicIndicator
        if source.isSurround { configureSurroundDevice() } else { restoreDefaultOutput() }
        startToken &+= 1
        let token = startToken
        starting = true
        status = "Starting…"
        engineQueue.async { [weak self, engine] in
            do {
                try engine.start(slots: devs, clockUID: clock, capture: capture, hideMicIndicator: hideMic)
                DispatchQueue.main.async { self?.didStart(token: token) }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.startToken == token else { return }
                    self.starting = false
                    self.running = false
                    self.status = error.localizedDescription
                    self.scheduleBroadcast()
                }
            }
        }
    }

    private func didStart(token: UInt64) {
        guard token == startToken else { return }
        lastLayout = nil
        lastEQ = nil
        lastBass = nil
        lastToneKey = nil
        lastSlotBassDB = []
        lastSlotBassRate = 0
        lastAutoLevel = nil
        lastDiscreteFormat = nil
        lastLipSyncKey = nil
        lastSentDriverDB = nil
        lastSentDriverMuted = nil
        starting = false
        running = true
        activeUIDs = engine.slots.map(\.uid)
        for uid in activeUIDs { detachedSpeakers.removeValue(forKey: uid) }
        for d in engine.slots where d.isBluetooth {
            applyBluetoothLatencyCompensation(uid: d.uid, reportedMs: d.latencyMs)
        }
        if !isCalibrated { applyLatencyEstimate(markUncalibrated: false) }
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
        // If user toggled "Hide macOS mic indicator" while the engine was starting, apply it now.
        if source.isSpeakerSyncDriver {
            let wantPull = hideMicIndicator && SpeakerSyncDriver.supportsAudioPull
            if wantPull != engine.usingAudioPull {
                start()
                return
            }
        }
        if let p = pendingCalibration {
            pendingCalibration = nil
            // Give Bluetooth speakers a second to wake up before chirping.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.beginCalibration(verify: p.verify, phone: p.phone) }
        }
        // Catch any speaker that appeared or disappeared while the engine was starting up.
        if Set(activeDevices.prefix(RenderState.maxSlots).map(\.uid)) != Set(activeUIDs) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.refreshDevices()
            }
        }
    }

    private var didShutDown = false

    func stop() {
        startToken &+= 1
        // Pause playback first so audio doesn't carry on unheard or burst out of the MacBook speakers.
        if running || starting { MediaControl.pause(reason: "stop") }
        disconnectGraceWorkItem?.cancel()
        reconnectWorkItem?.cancel()
        engine.rs.cancelCalibration()
        calibPreAttenDB = [:]
        if let rec = micRecorder {
            _ = rec.stop()
            micRecorder = nil
        }
        if let rec = macDualRecorder {
            _ = rec.stop()
            macDualRecorder = nil
        }
        quickResyncInProgress = false
        lastSentDriverDB = nil
        lastSentDriverMuted = nil
        lastLipSyncKey = nil
        detachedSpeakers.removeAll()
        stopSurroundCheck()
        engine.restoreHardwareVolumes()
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
        engine.restoreHardwareVolumes()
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
            SpeakerSyncDriver.setLayout(surroundFormat)
            switchDefaultAndSystemOutput(to: dev)
            return
        }
        // Take any non-surround lip-sync device out first so it isn't remembered as the output to go back to.
        engineQueue.sync { lipSync.deactivate() }
        videoDelayMs = 0
        let chans = CA.channelCount(dev, scope: kAudioObjectPropertyScopeOutput)
        let err = CA.setPreferredLayout(dev, format: surroundFormat, totalChannels: chans)
        if err != noErr { print("SpeakerSync: couldn't set speaker layout (\(err))") }
        switchDefaultAndSystemOutput(to: dev)
    }

    /// Switches both Default Output and System Alerts Output to `dev` so macOS notification bonks
    /// never fire raw at 100% straight into an external Bluetooth speaker.
    private func switchDefaultAndSystemOutput(to dev: AudioObjectID) {
        let current = CA.defaultOutput()
        if current != dev {
            if previousDefaultOutput == nil { previousDefaultOutput = current }
            CA.setDefaultOutput(dev)
        }
        let curSys = CA.defaultSystemOutput()
        if curSys != dev {
            if previousDefaultSystemOutput == nil { previousDefaultSystemOutput = curSys }
            CA.setDefaultSystemOutput(dev)
        }
    }

    private func restoreDefaultOutput() {
        let live = CA.ids(CA.system, CA.addr(kAudioHardwarePropertyDevices))
        let drvID = SpeakerSyncDriver.deviceID
        let builtIn = CA.outputDevices().first(where: \.isBuiltIn)?.objectID
        if let prev = previousDefaultOutput {
            previousDefaultOutput = nil
            if live.contains(prev) { CA.setDefaultOutput(prev) }
        }
        if let drvID, CA.defaultOutput() == drvID, let builtIn {
            CA.setDefaultOutput(builtIn)
        }
        if let prevSys = previousDefaultSystemOutput {
            previousDefaultSystemOutput = nil
            if live.contains(prevSys) { CA.setDefaultSystemOutput(prevSys) }
        }
        if let drvID, CA.defaultSystemOutput() == drvID, let builtIn {
            CA.setDefaultSystemOutput(builtIn)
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
        guard !loading else { return }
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
        save()
        scheduleBroadcast()
    }

    func pushParams() {
        let rs = engine.rs
        let rate = engine.sampleRate
        var layout: [SlotLayout] = []
        let eff = effectiveDelays()
        let bi = bassSlotIndex ?? -1
        var builtInSlot: Int32 = -1
        var newSlotBassDB: [Double] = []
        let bassRateChanged = abs(lastSlotBassRate - rate) > 0.5
        for (i, uid) in activeUIDs.enumerated() where i < RenderState.maxSlots {
            let c = configs[uid] ?? SpeakerConfig()
            let slotDev = engine.slots.first { $0.uid == uid }
            let chs = slotDev?.outputChannels ?? 2
            let isSubOnly = bass.on && bass.subOnly && i == bi
            layout.append(SlotLayout(azimuth: c.azimuth, stereoPair: c.stereoPair, spread: c.spread, channels: chs, subOnly: isSubOnly))
            rs.targetGain[i] = c.muted ? 0 : Float(pow(10, c.gainDB / 20))
            rs.slotIsBluetooth[i] = slotDev?.isBluetooth ?? false
            if slotDev?.isBuiltIn == true && builtInSlot < 0 { builtInSlot = Int32(i) }
            if bassRateChanged || i >= lastSlotBassDB.count || lastSlotBassDB[i] != c.bassDB {
                rs.setBass(slot: i, db: c.bassDB)
            }
            newSlotBassDB.append(c.bassDB)
            let frames = Int((eff[uid] ?? 0) / 1000 * rate)
            rs.targetDelay[i] = Int32(min(frames, RenderState.maxDelayFrames))
        }
        lastSlotBassDB = newSlotBassDB
        lastSlotBassRate = rate
        // With a bass speaker, "bass to all" has nothing left to do (the crossover already took the bass).
        var up = upmix
        if bass.on && bassSlotIndex != nil { up.bassToAll = false }
        if lastLayout == nil || lastLayout!.0 != layout || lastLayout!.1 != up {
            rs.setLayout(layout, settings: up)
            lastLayout = (layout, up)
        }
        let subHz = effectiveBassSubsonicHz
        let ceilDB = effectiveBassCeilingDB
        if lastBass == nil || lastBass!.0 != bass || lastBass!.1 != bi || lastBass!.2 != engine.sampleRate
            || lastBass!.3 != subHz || lastBass!.4 != ceilDB {
            rs.setBassManagement(
                on: bass.on && bi >= 0,
                slot: bi,
                crossoverHz: bass.crossoverHz,
                levelDB: bass.levelDB,
                subOnly: bass.subOnly,
                steep: bass.steepCrossover,
                virtualBass: bass.virtualBass,
                keepFrontBass: bass.keepFrontBass,
                protection: bass.protection,
                polarity: bass.polarityInverted ? -1 : 1,
                phaseDelayMs: bass.phaseDelayMs,
                subsonicHz: subHz,
                ceilingDB: ceilDB,
                sampleRate: engine.sampleRate
            )
            lastBass = (bass, bi, engine.sampleRate, subHz, ceilDB)
        }
        rs.dynEQ = bass.dynEQ
        rs.upmixPreset = upmixPreset
        rs.testSoundMode = testSoundBirds ? 2 : 0
        if lastAutoLevel != autoLevel {
            rs.setAutoLevel(on: autoLevel.on, targetLUFS: autoLevel.targetLUFS)
            lastAutoLevel = autoLevel
        }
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
        if source == .channelWalk {
            lastDiscreteFormat = nil
        } else if lastDiscreteFormat != surroundFormat {
            rs.setDiscreteChannels(surroundFormat.channels.map { ($0.azimuth, $0.kind, $0.gain) })
            lastDiscreteFormat = surroundFormat
        }
        let lipSyncKey = Self.buildLipSyncKey(
            running: running,
            starting: starting,
            lipSyncOn: lipSyncOn,
            tapBlocked: tapBlocked,
            sourceID: source.sourceID,
            surroundFormat: surroundFormat.rawValue,
            videoAdjustMs: videoAdjustMs,
            activeUIDs: activeUIDs,
            effDelays: eff,
            sampleRate: rate,
            ioBufferFrames: engine.ioBufferFrames,
            aggLatencyMs: engine.aggregateOutputLatencyMs,
            bridgeFill: rs.surroundBridgeTargetFill,
            builtIn: devices.first(where: \.isBuiltIn),
            driverInstalled: SpeakerSyncDriver.isInstalled
        )
        if lastLipSyncKey != lipSyncKey {
            lastLipSyncKey = lipSyncKey
            scheduleLipSync()
        }
    }

    private static func buildLipSyncKey(
        running: Bool,
        starting: Bool,
        lipSyncOn: Bool,
        tapBlocked: Bool,
        sourceID: String,
        surroundFormat: String,
        videoAdjustMs: Double,
        activeUIDs: [String],
        effDelays: [String: Double],
        sampleRate: Double,
        ioBufferFrames: Int,
        aggLatencyMs: Double,
        bridgeFill: Int,
        builtIn: AudioDeviceInfo?,
        driverInstalled: Bool
    ) -> String {
        let delayStr = activeUIDs.map { "\($0):\(Int(((effDelays[$0] ?? 0) * 10).rounded()))" }.joined(separator: ",")
        let builtInStr = builtIn.map { "\($0.uid):\(Int(($0.latencyMs * 10).rounded()))" } ?? "none"
        return "\(running)|\(starting)|\(lipSyncOn)|\(tapBlocked)|\(sourceID)|\(surroundFormat)|\(Int((videoAdjustMs * 10).rounded()))|\(delayStr)|\(Int(sampleRate.rounded()))|\(ioBufferFrames)|\(Int((aggLatencyMs * 10).rounded()))|\(bridgeFill)|\(builtInStr)|\(driverInstalled)"
    }

    /// Resets messy sound tweaks (per-speaker bass shelves, Sub power, Front punch, EQ, lip-sync adjust)
    /// while preserving calibrated timing delays, level-matching, Room EQ filters, and room placement.
    func resetSoundTweaks() {
        loading = true
        var cfgs = configs
        for uid in cfgs.keys {
            cfgs[uid]?.bassDB = 0
        }
        configs = cfgs
        bass.levelDB = 0
        bass.virtualBass = 0.25
        bass.steepCrossover = false
        bass.keepFrontBass = true
        bass.polarityInverted = false
        bass.phaseDelayMs = 0
        eq.on = false
        upmix.surroundLevel = 1.0
        upmix.stageWidth = 80
        videoAdjustMs = 0
        loading = false
        save()
        pushParams()
        updateLipSync()
        scheduleBroadcast()
        status = "Sound tweaks reset (calibration kept)"
    }

    // MARK: Bass management

    /// The speaker that plays the deep bass: your pick if it's on, otherwise the most capable guess
    /// (subwoofer/soundbar first, then wired/external full-size speakers, built-in speakers, and compact/pocket BT speakers last).
    var bassSpeakerUID: String? {
        let on = running ? activeUIDs : activeDevices.map(\.uid)
        guard on.count > 1 else { return nil }
        if let u = bass.speakerUID, on.contains(u) { return u }
        return Self.autoBassSpeaker(on.compactMap { uid in devices.first { $0.uid == uid } })
    }

    static func autoBassSpeaker(_ devs: [AudioDeviceInfo]) -> String? {
        let subWords: Set<String> = ["sub", "subwoofer", "woofer", "lfe", "soundbar"]
        let tinyWords: Set<String> = ["go", "go2", "go3", "go4", "clip", "micro", "pocket", "nano", "airpods", "buds", "earbuds", "headphones"]
        func score(_ d: AudioDeviceInfo) -> Int {
            let tokens = Set(d.name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
            if !tokens.isDisjoint(with: subWords) { return 4 }
            if !d.isBuiltIn && !d.isBluetooth && tokens.isDisjoint(with: tinyWords) { return 3 }
            if !d.isBuiltIn && tokens.isDisjoint(with: tinyWords) { return 2 }
            if d.isBuiltIn { return 1 }
            return 0
        }
        return devs.max { score($0) < score($1) }?.uid
    }

    static func isSmallBluetoothBassSpeaker(_ d: AudioDeviceInfo) -> Bool {
        guard d.isBluetooth else { return false }
        let subWords: Set<String> = ["sub", "subwoofer", "woofer", "lfe", "soundbar"]
        let tokens = Set(d.name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return tokens.isDisjoint(with: subWords)
    }

    var activeBassDevice: AudioDeviceInfo? {
        guard let uid = bassSpeakerUID else { return nil }
        return engine.slots.first(where: { $0.uid == uid }) ?? devices.first(where: { $0.uid == uid })
    }

    var autoBassSubsonicHz: Double {
        (activeBassDevice.map(Self.isSmallBluetoothBassSpeaker) ?? false) ? 58.0 : 42.0
    }

    var effectiveBassSubsonicHz: Double {
        max(35.0, min(80.0, bass.subsonicHz ?? autoBassSubsonicHz))
    }

    var autoBassCeilingDB: Double? {
        guard let d = activeBassDevice, Self.isSmallBluetoothBassSpeaker(d) else { return nil }
        let trim = configs[d.uid]?.gainDB ?? 0
        return max(-22.0, min(-17.5, -17.0 + min(0.0, trim) * 0.25))
    }

    var effectiveBassCeilingDB: Double? {
        bass.ceilingDB.map { max(-30.0, min(-1.0, $0)) } ?? autoBassCeilingDB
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
            raw[u] = c.alignMs + c.trimMs + (latencyCompMsByUID[u] ?? 0)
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

    /// Total acoustic arrival time relative to macOS output handoff (including 5 ms lookahead limiter).
    func autoVideoDelayMs(builtIn: AudioDeviceInfo?) -> Double {
        let eff = effectiveDelays()
        let baseOutMs = max(engine.aggregateOutputLatencyMs, builtIn?.latencyMs ?? 0)
        let arrival: Double
        if let builtIn, activeUIDs.contains(builtIn.uid), let d = eff[builtIn.uid] {
            arrival = baseOutMs + d
        } else {
            arrival = baseOutMs + (eff.values.max() ?? 0)
        }
        let rate = max(engine.sampleRate, 1)
        // 1 output IO cycle + decoupled bridge buffer (~23 ms if surround) + driver loopback + 5 ms limiter + margin.
        // (Aggregate subdevice floor is already in `aggregateOutputLatencyMs`.)
        let bridgeMs = source.isSurround ? Double(engine.rs.surroundBridgeTargetFill) / rate * 1000 : 0
        let pipeline = Double(engine.ioBufferFrames) / rate * 1000 + bridgeMs + RenderState.limiterLookaheadMs + 22
        return arrival + pipeline
    }

    func updateLipSync() {
        guard running, !starting, lipSyncOn, !tapBlocked else {
            videoDelayMs = 0
            let keepDriverDefault = running && !starting && source.isSpeakerSyncDriver && !tapBlocked
            engineQueue.async { [lipSync] in lipSync.deactivate(restoreDefault: !keepDriverDefault) }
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
        if markUncalibrated {
            calibratedSet = []
            lastMeasurements = []
            seatHistory.removeAll()
            seatCount = 0
        }
        latencyCompMsByUID.removeAll()
        configs = cfgs
    }

    func identify(_ uid: String, seconds: Double = 1.5) {
        guard running, let i = activeUIDs.firstIndex(of: uid) else { return }
        let rs = engine.rs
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
            plan.direction = true
            plan.reps = 3
        } else if verify {
            plan.reps = 3
            plan.spacing = 0.95
        } else {
            plan.spacing = 0.90
            if tone.on || tone.autoBass {
                plan.sweepDuration = 1.15
                plan.warmSweep = true
            }
        }
        dispatchCalibrationPlan(plan, phone: phone)
    }

    /// Multi-seat Room EQ & Sofa timing pass: sweeps only (2 quick reps for timing), averaged into prior seat(s).
    func beginAddSeatCalibration(phone: LineConnection<ClientMessage>?) {
        guard running, !starting, !engineStalled else {
            phone?.send(ServerMessage.error("Start SpeakerSync on the Mac first."))
            return
        }
        let targetPhone = phone ?? server.clients.first
        let names = activeUIDs.map { uid in engine.slots.first { $0.uid == uid }?.name ?? uid }
        var plan = CalibrationPlan(id: UUID(), slotIDs: activeUIDs, slotNames: names, useCurrentDelays: false)
        plan.reps = 2
        plan.spacing = 0.80
        plan.sweepDuration = 1.15
        plan.warmSweep = true
        plan.addSeat = true
        dispatchCalibrationPlan(plan, phone: targetPhone)
    }

    /// Fast timing-only Quick Sync recorded directly on the iPhone (preserving existing Room EQ & levels).
    func beginPhoneQuickSync(phone: LineConnection<ClientMessage>) {
        guard running, !starting, !engineStalled else {
            phone.send(ServerMessage.error("Start SpeakerSync on the Mac first."))
            return
        }
        let names = activeUIDs.map { uid in engine.slots.first { $0.uid == uid }?.name ?? uid }
        var plan = CalibrationPlan(id: UUID(), slotIDs: activeUIDs, slotNames: names, useCurrentDelays: false)
        plan.reps = 2
        plan.spacing = 0.75
        plan.chirpDuration = 0.08
        plan.preroll = 0.65
        plan.sweepDuration = nil
        dispatchCalibrationPlan(plan, phone: phone)
    }

    private func dispatchCalibrationPlan(_ plan: CalibrationPlan, phone: LineConnection<ClientMessage>?) {
        stopSurroundCheck()
        currentPlan = plan
        planFromPhone = phone != nil
        lastMacDualOffsets = [:]
        calibPreAttenDB = [:]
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
                let preAtten = self.calibrationPreAttenDB(for: plan.slotIDs)
                self.calibPreAttenDB = preAtten
                guard self.engine.startCalibration(plan, slotGainDB: preAtten) else {
                    _ = rec.stop()
                    self.micRecorder = nil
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
        plan.spacing = 0.75
        plan.chirpDuration = 0.08
        plan.preroll = 0.65
        plan.useCurrentDelays = false
        plan.sweepDuration = nil

        let rawGeom: [String: Double] = Dictionary(uniqueKeysWithValues: ids.compactMap { uid in
            configs[uid]?.macMicGeomOffsetMs.map { (uid, $0) }
        })
        let geomOffsets: [String: Double] = {
            guard rawGeom.count == ids.count,
                  let lo = rawGeom.values.min(), let hi = rawGeom.values.max(),
                  hi - lo <= 30.0 else { return [:] }
            return rawGeom
        }()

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
            let preAtten = self.calibrationPreAttenDB(for: plan.slotIDs)
            guard self.engine.startCalibration(plan, slotGainDB: preAtten) else {
                _ = rec.stop()
                self.micRecorder = nil
                self.quickResyncInProgress = false
                self.calibPhase = .failed("A speaker dropped out before re-syncing. Try again.")
                return
            }
            let dur = plan.preroll + Double(ids.count * plan.reps) * plan.spacing + 0.90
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
                            let summary = ids.compactMap { uid in
                                offsets[uid].map {
                                    let nm = self.engine.slots.first { $0.uid == uid }?.name ?? uid
                                    return String(format: "%@=%.1fms", nm, maxO - $0)
                                }
                            }.joined(separator: ", ")
                            Self.log.notice("quick resync: \(summary, privacy: .public)")
                            var cfgs = self.configs
                            for (uid, off) in offsets {
                                cfgs[uid]?.alignMs = ((maxO - off) * 10).rounded() / 10
                                cfgs[uid]?.trimMs = 0
                                if let dev = self.devices.first(where: { $0.uid == uid }) {
                                    cfgs[uid]?.calibratedReportedLatencyMs = dev.latencyMs
                                }
                            }
                            self.configs = cfgs
                            self.calibratedSet.formUnion(offsets.keys)
                            self.latencyCompMsByUID.removeAll()
                            self.resyncPrompt = nil
                            let geomNote = geomOffsets.count == ids.count ? " (seat-compensated)" : ""
                            self.status = "Quick synced \(offsets.count) speakers\(geomNote)"
                            self.calibPhase = .done
                            self.save()
                            self.scheduleBroadcast()
                        }
                    } catch {
                        Self.log.error("quick resync failed: \(error.localizedDescription, privacy: .public)")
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
        guard !plan.useCurrentDelays, plan.direction != true, plan.addSeat != true, plan.sweepDuration != nil else { return }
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
                    if k < full.lowComplexResponses.count {
                        enriched.measurements[k].lowComplex = full.lowComplexResponses[k]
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
    private var calibPreAttenDB: [String: Double] = [:]

    private func calibrationPreAttenDB(for slotIDs: [String]) -> [String: Double] {
        var out: [String: Double] = [:]
        for uid in slotIDs {
            let g = configs[uid]?.gainDB ?? 0
            out[uid] = max(CalibrationAnalyzer.maxCalibrationPreAttenDB, min(0.0, g.isFinite ? g : 0.0))
        }
        return out
    }

    private static func powerAverageSpectrum(_ list: [[Double?]]) -> [Double?]? {
        guard let count = list.first?.count, count > 0 else { return nil }
        return (0..<count).map { b -> Double? in
            let vals = list.compactMap { $0.count == count ? $0[b] : nil }
            guard !vals.isEmpty else { return nil }
            let meanPow = vals.map { pow(10.0, $0 / 10.0) }.reduce(0, +) / Double(vals.count)
            return 10.0 * log10(max(meanPow, 1e-12))
        }
    }

    private static func averageComplexBins(_ list: [[ComplexBin?]]) -> [ComplexBin?]? {
        guard let count = list.first?.count, count > 0 else { return nil }
        return (0..<count).map { b -> ComplexBin? in
            let vals = list.compactMap { $0.count == count ? $0[b] : nil }
            guard !vals.isEmpty else { return nil }
            let inv = 1.0 / Double(vals.count)
            return ComplexBin(
                re: vals.map(\.re).reduce(0, +) * inv,
                im: vals.map(\.im).reduce(0, +) * inv
            )
        }
    }

    /// Delay every speaker so its sound arrives at the mic at the same moment as the slowest one,
    /// fit Schroeder-aware parametric Room EQ, then finalize post-EQ K-weighted level matching.
    func applyCalibration(_ result: CalibrationResult, thdByBand: [[Double?]?]? = nil) {
        guard let plan = currentPlan, plan.id == result.planID else { return }

        let compensated = CalibrationResult(
            planID: result.planID,
            sampleRate: result.sampleRate,
            measurements: CalibrationAnalyzer.compensatePreAttenuation(result.measurements, preAttenDB: calibPreAttenDB)
        )
        let bad = compensated.measurements.filter { !$0.ok }
        let rawGood = compensated.measurements.filter(\.ok)
        guard rawGood.count >= 2 || (rawGood.count == 1 && compensated.measurements.count == 1) else {
            lastMeasurements = compensated.measurements
            calibPhase = .failed(CalibrationError.speakersNotHeard(bad.map(\.name)).localizedDescription)
            server.broadcast(.error(CalibrationError.speakersNotHeard(bad.map(\.name)).localizedDescription))
            return
        }

        // Multi-seat aggregation: average Room EQ, levels, complex sub/mains phase, and midpoint delays.
        var appliedResult = compensated
        if plan.addSeat == true {
            for m in rawGood {
                seatHistory[m.id, default: []].append(m)
            }
            var merged = compensated.measurements.map { m -> SlotMeasurement in
                guard m.ok, let seats = seatHistory[m.id], !seats.isEmpty else { return m }
                var out = m
                let resps = seats.compactMap(\.responseDB)
                if let avgResp = Self.powerAverageSpectrum(resps) { out.responseDB = avgResp }
                let fines = seats.compactMap(\.fineResponseDB)
                if let avgFine = Self.powerAverageSpectrum(fines) { out.fineResponseDB = avgFine }
                let cxs = seats.compactMap(\.lowComplex)
                if let avgCx = Self.averageComplexBins(cxs) { out.lowComplex = avgCx }
                let lvls = seats.map(\.levelDB).filter { $0.isFinite && $0 > -119 }
                if !lvls.isEmpty {
                    let pMean = lvls.map { pow(10.0, $0 / 10.0) }.reduce(0, +) / Double(lvls.count)
                    out.levelDB = 10.0 * log10(max(pMean, 1e-12))
                }
                let absLvls = seats.compactMap(\.loudnessDB).filter { $0.isFinite && $0 > -119 }
                if !absLvls.isEmpty {
                    let pMeanAbs = absLvls.map { pow(10.0, $0 / 10.0) }.reduce(0, +) / Double(absLvls.count)
                    out.loudnessDB = 10.0 * log10(max(pMeanAbs, 1e-12))
                }
                let offs = seats.map(\.offsetMs)
                if let lo = offs.min(), let hi = offs.max() {
                    out.offsetMs = (lo + hi) * 0.5
                }
                return out
            }
            let goodMerged = merged.filter(\.ok)
            if let minO = goodMerged.map(\.offsetMs).min(), let maxL = goodMerged.map(\.levelDB).max() {
                for i in merged.indices where merged[i].ok {
                    merged[i].offsetMs -= minO
                    merged[i].levelDB -= maxL
                }
            }
            appliedResult = CalibrationResult(planID: compensated.planID, sampleRate: compensated.sampleRate, measurements: merged)
            seatCount = max(seatCount + 1, merged.compactMap { seatHistory[$0.id]?.count }.max() ?? 1)
        } else if plan.sweepDuration != nil {
            seatHistory.removeAll()
            for m in rawGood { seatHistory[m.id] = [m] }
            seatCount = 1
        }

        let good = appliedResult.measurements.filter(\.ok)
        lastMeasurements = appliedResult.measurements
        for m in appliedResult.measurements where m.ok {
            if let r = m.responseDB { lastResponsesByUID[m.id] = r }
            if let imp = m.impulseEnvelope { lastImpulsesByUID[m.id] = imp }
            if let reps = m.repOffsetsMs { lastRepOffsetsByUID[m.id] = reps }
            if let thd = m.thdBassPct { lastTHDBassByUID[m.id] = thd }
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
            }
        }
        if planFromPhone, !plan.useCurrentDelays, plan.addSeat != true, plan.sweepDuration != nil {
            let diffs = good.compactMap { m in lastMacDualOffsets[m.id].map { (m.id, m.offsetMs - $0) } }
            if good.count == plan.slotIDs.count && diffs.count == good.count,
               let minDiff = diffs.map(\.1).min(), let maxDiff = diffs.map(\.1).max(),
               maxDiff - minDiff <= 30.0 {
                for (id, d) in diffs {
                    cfgs[id]?.macMicGeomOffsetMs = ((d - minDiff) * 10).rounded() / 10
                }
            } else {
                for id in plan.slotIDs {
                    cfgs[id]?.macMicGeomOffsetMs = nil
                }
            }
        }

        // Preserve existing Room EQ, bass, and speaker levels on timing-only Quick Sync.
        let isTimingOnlyQuickSync = (plan.sweepDuration == nil && !plan.useCurrentDelays && plan.addSeat != true)
        var summary: String?
        if !isTimingOnlyQuickSync {
            // 1. Run Schroeder-aware parametric Room EQ, bass phase & automatic bass setup BEFORE finalizing loudness.
            summary = applyToneAndBass(appliedResult, thdByBand: plan.addSeat == true ? nil : thdByBand, into: &cfgs)

            // 2. Post-EQ ITU-R BS.1770 K-weighted loudness matching (iPhone calibration / multi-seat; never on Verify).
            if matchLevels && planFromPhone && !plan.useCurrentDelays {
                var filters: [String: [ParametricBand]] = [:]
                if tone.on {
                    for m in good { if let f = cfgs[m.id]?.toneFilters { filters[m.id] = f } }
                }
                let pairIDs = Set(good.compactMap { cfgs[$0.id]?.stereoPair == true ? $0.id : nil })
                let gains = ToneMatch.levelMatchGains(good, filters: filters, sampleRate: engine.sampleRate, stereoPairIDs: pairIDs)
                for (id, g) in gains { cfgs[id]?.gainDB = g }
            }
        }

        configs = cfgs
        calibratedSet = Set(good.map(\.id))
        latencyCompMsByUID.removeAll()
        resyncPrompt = nil
        if let summary, plan.sweepDuration != nil {
            lastSetupSummary = plan.addSeat == true ? "\(seatCount)-seat avg · \(summary)" : summary
        } else if isTimingOnlyQuickSync {
            status = "Quick synced \(good.count) speakers via iPhone"
        }
        save()
        calibPhase = bad.isEmpty ? .done
            : .failed("Synced \(good.count) speakers. Couldn't reliably hear \(bad.map(\.name).joined(separator: ", ")) — turn it up and calibrate again.")
        server.broadcast(.calibrationApplied(appliedResult.measurements))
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
        let maxXo: Double = bi.map { abs(Placement.normalize(cfgs[ms[$0].id]?.azimuth ?? 0)) > 30 ? 80.0 : 100.0 } ?? 100.0
        func computeSystemMidDB(filters: [[ParametricBand]?]?) -> Double? {
            let goodIndices = ms.indices.filter { ms[$0].ok }
            guard !goodIndices.isEmpty else { return nil }
            let willLevelMatch = matchLevels && planFromPhone && !(currentPlan?.useCurrentDelays ?? false)
            var postLevels: [Double] = []
            for k in goodIndices {
                guard let baseLoud = ms[k].loudnessDB, baseLoud.isFinite, baseLoud > -119 else { return nil }
                var lvl = baseLoud
                if let filters, k < filters.count, let f = filters[k], !f.isEmpty,
                   let resp = ms[k].responseDB, resp.count == ToneMatch.analysisBands.count,
                   let after = ToneMatch.kWeightedLevelDB(response: resp, filters: f, sampleRate: engine.sampleRate),
                   let before = ToneMatch.kWeightedLevelDB(response: resp, filters: nil, sampleRate: engine.sampleRate) {
                    lvl += after - before
                }
                if !willLevelMatch {
                    lvl += cfgs[ms[k].id]?.gainDB ?? 0
                }
                postLevels.append(lvl)
            }
            guard let quietest = postLevels.min(), let loudest = postLevels.max() else { return nil }
            return willLevelMatch
                ? max(quietest, loudest + ToneMatch.maxLevelMatchCutDB)
                : postLevels.reduce(0, +) / Double(postLevels.count)
        }
        let preSystemMidDB = computeSystemMidDB(filters: nil)
        var setup: (crossoverHz: Double, levelDB: Double)?
        if tone.autoBass, bass.on, let bi {
            setup = ToneMatch.bassSetup(responses, bassIndex: bi, thdByBand: thdByBand,
                                        systemMidDB: preSystemMidDB, sampleRate: engine.sampleRate, maxCrossoverHz: maxXo)
        }
        let crossover = setup?.crossoverHz ?? bass.crossoverHz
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
        // Re-evaluate bass level after the bass speaker's own room-boom cuts below crossover x 1.3 and post-EQ mains loudness.
        if let s0 = setup, let bi {
            let bf = bi < filters.count ? filters[bi]?.filter({ $0.gainDB < -0.05 && $0.freq < s0.crossoverHz * 1.3 }) : nil
            let postSystemMidDB = computeSystemMidDB(filters: tone.on ? filters : nil)
            if (bf != nil && !bf!.isEmpty) || postSystemMidDB != nil {
                setup = ToneMatch.bassSetup(responses, bassIndex: bi, thdByBand: thdByBand,
                                            systemMidDB: postSystemMidDB ?? preSystemMidDB, bassFilters: bf,
                                            sampleRate: engine.sampleRate, maxCrossoverHz: maxXo) ?? setup
            }
        }
        if let setup, let bi {
            var b = bass
            b.crossoverHz = setup.crossoverHz
            b.levelDB = setup.levelDB
            if let phaseOpt = ToneMatch.optimizeBassPhase(
                complexResponses: ms.map { $0.ok ? $0.lowComplex : nil },
                bassIndex: bi,
                crossoverHz: setup.crossoverHz
            ) {
                b.polarityInverted = phaseOpt.invertPolarity
                b.phaseDelayMs = phaseOpt.delayMs
                let polLabel = phaseOpt.invertPolarity ? "inverted" : "normal"
                parts.append(String(format: "Bass: %@ ≤ %.0f Hz, %+.1f dB (phase %@, %+.2f ms)",
                                    ms[bi].name, setup.crossoverHz, setup.levelDB, polLabel, phaseOpt.delayMs))
            } else {
                b.polarityInverted = false
                b.phaseDelayMs = 0
                parts.append(String(format: "Bass: %@ ≤ %.0f Hz, %+.1f dB", ms[bi].name, setup.crossoverHz, setup.levelDB))
            }
            bass = b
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
            let preAtten = calibrationPreAttenDB(for: plan.slotIDs)
            calibPreAttenDB = preAtten
            guard engine.startCalibration(plan, slotGainDB: preAtten) else {
                let msg = "A speaker dropped out before calibrating. Try again."
                calibPhase = .failed(msg)
                conn.send(ServerMessage.error(msg))
                return
            }
            startMacDualRecordIfSafe(plan: plan)
            calibPhase = .recording(start: Date(), duration: plan.recordDuration, viaPhone: true)
            // If the phone vanishes mid-calibration, don't stay stuck "Recording on iPhone".
            DispatchQueue.main.asyncAfter(deadline: .now() + plan.recordDuration + 30) { [weak self] in
                guard let self, self.currentPlan?.id == plan.id, case .recording(_, _, true) = self.calibPhase else { return }
                self.calibPhase = .failed("No result from the iPhone.")
            }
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
            if ms.isFinite { configs[id]?.trimMs = max(-400, min(400, ms)) }
        case .setGain(let id, let db):
            if db.isFinite { configs[id]?.gainDB = max(-30, min(6, db)) }
        case .setMuted(let id, let muted):
            configs[id]?.muted = muted
        case .identify(let id):
            if id.isEmpty { engine.rs.identifySlot = -1 } else { identify(id) }
        case .setAzimuth(let id, let az):
            if az.isFinite { configs[id]?.azimuth = Placement.normalize(az.rounded()) }
        case .setMaster(let db):
            if db.isFinite { masterDB = max(-40, min(12, db)) }
        case .setMasterMuted(let muted):
            masterMuted = muted
        case .setBypass(let mode):
            bypassMode = mode
        case .setSlotEnabled(let id, let enabled):
            configs[id]?.enabled = enabled
        case .setSlotBass(let id, let db):
            if db.isFinite { configs[id]?.bassDB = max(-12, min(12, db)) }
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
            if adjustMs.isFinite { videoAdjustMs = max(-200, min(300, adjustMs)) }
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
            beginPhoneQuickSync(phone: conn)
        case .startAddSeatCalibration:
            beginAddSeatCalibration(phone: conn)
        case .setMeterSubscription(let on):
            let key = ObjectIdentifier(conn)
            if on { meterSubscribers.insert(key) } else { meterSubscribers.remove(key) }
        case .setAutoLevel(let a):
            autoLevel = a
        case .setTestSoundBirds(let on):
            testSoundBirds = on
        case .setRunning(let on):
            if on && !running && !starting { start() } else if !on && (running || starting) { stop() }
        case .setUpmix(let u):
            upmix = u
        case .orbitTest(let on):
            setOrbit(on)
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
                bassDB: c.bassDB,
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
            testSoundBirds: testSoundBirds,
            seatCount: seatCount > 0 ? seatCount : nil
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
        d.set(masterMuted, forKey: "masterMuted")
        d.set(surroundFormat.rawValue, forKey: "surroundFormat")
        d.set(clockUID, forKey: "clockUID")
        d.set(matchLevels, forKey: "matchLevels")
        d.set(Array(calibratedSet), forKey: "calibratedSet")
        d.set(lipSyncOn, forKey: "lipSyncOn")
        d.set(hideDockIcon, forKey: "hideDockIcon")
        d.set(hideMicIndicator, forKey: "hideMicIndicator.v1")
        d.set(testSoundBirds, forKey: "testSoundBirds.v1")
        if let data = try? JSONEncoder().encode(eq) { d.set(data, forKey: "eq.v1") }
        if let data = try? JSONEncoder().encode(bass) { d.set(data, forKey: "bass.v1") }
        if let data = try? JSONEncoder().encode(tone) { d.set(data, forKey: "tone.v1") }
        if let data = try? JSONEncoder().encode(autoLevel) { d.set(data, forKey: "autolevel.v1") }
        d.set(videoAdjustMs, forKey: "videoAdjustMs")
        switch source {
        case .system: d.set("system", forKey: "source.v1")
        case .surround(let uid, _): d.set("surround:\(uid)", forKey: "source.v1")
        case .app, .file, .noise, .orbit, .channelWalk: break
        }
    }

    private func restoreInitialSource() {
        let savedSource = UserDefaults.standard.string(forKey: "source.v1")
        if savedSource == "system" {
            source = .system
            return
        }
        if let saved = savedSource, saved.hasPrefix("surround:") {
            let uid = String(saved.dropFirst("surround:".count))
            if let dev = surroundInputs.first(where: { $0.uid == uid }) {
                source = .surround(dev.uid, dev.name)
                return
            }
        }
        if let dev = surroundInputs.first(where: { $0.uid == SpeakerSyncDriver.uid })
            ?? surroundInputs.first(where: { $0.name.localizedCaseInsensitiveContains("BlackHole") })
            ?? surroundInputs.first {
            source = .surround(dev.uid, dev.name)
        }
    }

    private func load() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "configs.v2"), var c = try? JSONDecoder().decode([String: SpeakerConfig].self, from: data) {
            for k in c.keys {
                if !c[k]!.gainDB.isFinite {
                    c[k]!.gainDB = 0
                } else {
                    c[k]!.gainDB = max(-30, min(6, c[k]!.gainDB))
                }
            }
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
        masterMuted = false // Launch unmuted so audio never starts silently dead.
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
        hideMicIndicator = d.bool(forKey: "hideMicIndicator.v1")
        testSoundBirds = d.bool(forKey: "testSoundBirds.v1")
        videoAdjustMs = d.double(forKey: "videoAdjustMs")
    }
}
