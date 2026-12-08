import SwiftUI
import Network
import UIKit
import AVFoundation

struct FoundMac: Identifiable, Hashable {
    let id: String
    let endpoint: NWEndpoint
}

enum PhoneCalib: Equatable {
    case idle
    case requesting
    case recording(start: Date, duration: Double)
    case analyzing
    case sent
    case applied
    case failed(String)

    var busy: Bool {
        switch self {
        case .requesting, .recording, .analyzing, .sent: true
        default: false
        }
    }
}

/// Separate observable object for 12 Hz live telemetry so high-rate meter/radar redraws
/// stay scoped strictly to tiny `RemoteLiveMeters` views.
final class RemoteMeters: ObservableObject {
    @Published var snapshot: MeterSnapshot?
}

final class RemoteModel: ObservableObject {
    @Published var found: [FoundMac] = []
    @Published var connectedName: String?
    @Published var connectingTo: String?
    @Published var state: SessionState?
    @Published var calib: PhoneCalib = .idle
    @Published var lastResult: [SlotMeasurement] = []
    @Published var banner: String?
    @Published var browseError: String?
    @Published var localNetworkDenied = false
    @Published var reconnecting = false
    /// Whether the calibration in progress is a full one (not a quick check): only a full one
    /// leads straight on to finding the speaker positions.
    private(set) var calibIsFull = false

    let meters = RemoteMeters()

    private var browser: NWBrowser?
    private var conn: LineConnection<ServerMessage>?
    private var connectTimeoutWorkItem: DispatchWorkItem?
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectAttempt = 0
    private var userDisconnected = false
    private var lastTarget: (id: String, endpoint: NWEndpoint, saveLastMac: Bool)?
    private var recorder: MicRecorder?
    private var wantsMeters = true
    private var directionOrientation: AVAudioSession.StereoOrientation?
    private var directionDone: ((Result<(planID: UUID, cues: [DirectionCue]), Error>) -> Void)?
    private var lastMac: String? {
        get { UserDefaults.standard.string(forKey: "lastMac") }
        set { UserDefaults.standard.set(newValue, forKey: "lastMac") }
    }
    private var lastManualHost: String? {
        get { UserDefaults.standard.string(forKey: "lastManualHost") }
        set { UserDefaults.standard.set(newValue, forKey: "lastManualHost") }
    }

    var enabledSlots: [SlotInfo] {
        (state?.slots ?? []).filter(\.isEnabled)
    }

    func startBrowsing() {
        guard browser == nil else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: ServiceInfo.bonjourType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            self.found = results.compactMap { r in
                if case let .service(name, _, _, _) = r.endpoint { return FoundMac(id: name, endpoint: r.endpoint) }
                return nil
            }
            .sorted { $0.id < $1.id }
            if self.conn == nil, self.connectingTo == nil, let last = self.lastMac,
               let mac = self.found.first(where: { $0.id == last }) {
                self.connect(mac)
            }
        }
        b.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready:
                self?.browseError = nil
                self?.localNetworkDenied = false
            case .waiting(let e):
                if Self.isLocalNetworkPolicyDenied(e) {
                    self?.localNetworkDenied = true
                    self?.browseError = "Local Network access is off for SpeakerSync."
                } else {
                    self?.browseError = e.localizedDescription
                }
            case .failed(let e):
                self?.browseError = e.localizedDescription
                self?.browser?.cancel()
                self?.browser = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.startBrowsing() }
            default:
                break
            }
        }
        b.start(queue: .main)
        browser = b
        MicRecorder.requestPermission { _ in }
    }

    func restartBrowsing() {
        browser?.cancel()
        browser = nil
        browseError = nil
        startBrowsing()
    }

    func connect(_ mac: FoundMac) {
        userDisconnected = false
        connectEndpoint(id: mac.id, endpoint: mac.endpoint, saveLastMac: true)
    }

    func connectManual(address: String) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let parts = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        let port: UInt16
        if parts.count == 2 {
            let portStr = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = UInt16(portStr), parsed > 0 else {
                banner = "Invalid port in \"\(trimmed)\". Use IP or IP:port (default 52525)."
                return
            }
            port = parsed
        } else {
            port = 52525
        }
        guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            banner = "Enter a valid Mac IP address (e.g. 10.20.72.78)."
            return
        }
        userDisconnected = false
        lastManualHost = trimmed
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        connectEndpoint(id: "\(host):\(port)", endpoint: endpoint, saveLastMac: false)
    }

    func handleOpenURL(_ url: URL) {
        guard url.scheme?.lowercased() == "speakersync", let host = url.host, !host.isEmpty else { return }
        let addr = url.port.map { "\(host):\($0)" } ?? host
        connectManual(address: addr)
    }

    func handleForeground() {
        guard !userDisconnected else { return }
        if reconnecting {
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            reconnectAttempt = 0
            attemptReconnectNow()
        } else if conn == nil && connectingTo == nil {
            restartBrowsing()
            if let last = lastMac, let mac = found.first(where: { $0.id == last }) {
                connect(mac)
            } else if let host = lastManualHost, !host.isEmpty, connectedName == nil, lastTarget != nil {
                connectManual(address: host)
            }
        }
    }

    private func connectEndpoint(id: String, endpoint: NWEndpoint, saveLastMac: Bool, isReconnect: Bool = false) {
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        let oldConn = conn
        conn = nil
        oldConn?.cancel()
        lastTarget = (id, endpoint, saveLastMac)
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let lc = LineConnection<ServerMessage>(NWConnection(to: endpoint, using: params))
        lc.onMessage = { [weak self] m in self?.handle(m) }
        lc.onStateChange = { [weak self, weak lc] s in
            guard let self, let lc, self.conn === lc else { return }
            switch s {
            case .ready:
                self.connectTimeoutWorkItem?.cancel()
                self.connectTimeoutWorkItem = nil
                self.reconnectWorkItem?.cancel()
                self.reconnectWorkItem = nil
                self.reconnectAttempt = 0
                self.reconnecting = false
                self.localNetworkDenied = false
                self.connectedName = id
                self.connectingTo = nil
                if saveLastMac { self.lastMac = id }
                lc.send(ClientMessage.hello(deviceName: UIDevice.current.name))
                if self.wantsMeters {
                    lc.send(ClientMessage.setMeterSubscription(true))
                }
            case .failed(let e):
                self.connectTimeoutWorkItem?.cancel()
                self.connectTimeoutWorkItem = nil
                if (self.state != nil || isReconnect), !self.userDisconnected {
                    self.conn = nil
                    self.connectingTo = nil
                    lc.cancel()
                    self.scheduleReconnect()
                } else {
                    self.banner = "Connection lost: \(e.localizedDescription)"
                    self.reset()
                }
            case .cancelled:
                self.connectTimeoutWorkItem?.cancel()
                self.connectTimeoutWorkItem = nil
                if !self.reconnecting {
                    self.reset()
                }
            case .waiting(let e):
                if Self.isLocalNetworkPolicyDenied(e) {
                    self.localNetworkDenied = true
                    self.browseError = "Local Network access is off for SpeakerSync."
                }
            default:
                break
            }
        }
        conn = lc
        if !isReconnect {
            connectingTo = id
        }
        let timeout = DispatchWorkItem { [weak self, weak lc] in
            guard let self, let lc, self.conn === lc else { return }
            self.conn = nil
            lc.cancel()
            if (self.state != nil || isReconnect), !self.userDisconnected {
                self.connectingTo = nil
                self.scheduleReconnect()
            } else {
                self.reset()
                self.banner = "Couldn't reach Mac at \(id). Check Wi-Fi and Local Network permission."
            }
        }
        connectTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + (isReconnect ? 5 : 10), execute: timeout)
        lc.start()
    }

    private func scheduleReconnect() {
        guard !userDisconnected, lastTarget != nil || lastManualHost != nil else {
            reconnecting = false
            reset()
            return
        }
        reconnecting = true
        let delays: [Double] = [1.0, 2.0, 4.0, 6.0, 8.0]
        let delay = delays[min(reconnectAttempt, delays.count - 1)]
        reconnectAttempt += 1
        reconnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.attemptReconnectNow()
        }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func attemptReconnectNow() {
        guard !userDisconnected else { return }
        if let target = lastTarget {
            if let liveMac = found.first(where: { $0.id == target.id }) {
                connectEndpoint(id: liveMac.id, endpoint: liveMac.endpoint, saveLastMac: target.saveLastMac, isReconnect: true)
            } else {
                connectEndpoint(id: target.id, endpoint: target.endpoint, saveLastMac: target.saveLastMac, isReconnect: true)
            }
        } else if let host = lastManualHost, !host.isEmpty {
            connectManual(address: host)
        }
    }

    private static func isLocalNetworkPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error, code == -65570 { return true }
        let msg = error.localizedDescription
        return msg.contains("-65570") || msg.localizedCaseInsensitiveContains("policy")
    }

    func disconnect() {
        userDisconnected = true
        lastMac = nil
        lastTarget = nil
        reconnecting = false
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        conn?.cancel()
        reset()
    }

    private func reset() {
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        reconnecting = false
        conn = nil
        connectedName = nil
        connectingTo = nil
        state = nil
        meters.snapshot = nil
        if let rec = recorder {
            _ = rec.stop()
            recorder = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
        if calib.busy { calib = .idle }
    }

    func send(_ m: ClientMessage) { conn?.send(m) }

    func setMeterSubscription(_ active: Bool) {
        wantsMeters = active
        send(.setMeterSubscription(active))
    }

    func setAutoLevel(_ settings: AutoLevelSettings) {
        send(.setAutoLevel(settings))
    }

    private func handle(_ m: ServerMessage) {
        switch m {
        case .state(let s):
            state = s
        case .meters(let snap):
            meters.snapshot = snap
        case .calibrationPlan(let plan):
            if plan.direction == true {
                if directionDone != nil { recordDirection(plan) }
            } else if calib == .requesting {
                record(plan)
            }
        case .calibrationApplied(let ms):
            lastResult = ms
            calib = .applied
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .error(let msg):
            if let done = directionDone {
                directionDone = nil
                done(.failure(RemoteError(msg)))
            } else if calib.busy {
                calib = .failed(msg)
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            } else {
                banner = msg
            }
        }
    }

    // MARK: Calibration

    func calibrate(verify: Bool) {
        requestPhoneCalibration(isFull: !verify, message: .startCalibration(verify: verify))
    }

    func quickSync() {
        requestPhoneCalibration(isFull: false, message: .quickResync)
    }

    func addSeat() {
        requestPhoneCalibration(isFull: false, message: .startAddSeatCalibration)
    }

    private func requestPhoneCalibration(isFull: Bool, message: ClientMessage) {
        guard !calib.busy, directionDone == nil else { return }
        calibIsFull = isFull
        MicRecorder.requestPermission { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.calib = .failed(MicRecorder.RecorderError.denied.localizedDescription)
                return
            }
            guard !self.calib.busy, self.directionDone == nil else { return }
            self.calib = .requesting
            self.send(message)
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                if self?.calib == .requesting { self?.calib = .failed("The Mac didn't respond. Is SpeakerSync playing there?") }
            }
        }
    }

    struct RemoteError: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    func measureDirection(orientation: AVAudioSession.StereoOrientation,
                          done: @escaping (Result<(planID: UUID, cues: [DirectionCue]), Error>) -> Void) {
        MicRecorder.requestPermission { [weak self] ok in
            guard let self else { return }
            guard ok else { done(.failure(MicRecorder.RecorderError.denied)); return }
            self.directionOrientation = orientation
            self.directionDone = done
            self.send(.startDirectionPass)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                if self.directionDone != nil && self.recorder == nil {
                    self.directionDone = nil
                    done(.failure(RemoteError("The Mac didn't respond. Is SpeakerSync playing there?")))
                }
            }
        }
    }

    func cancelDirection() {
        directionDone = nil
        directionOrientation = nil
        if let rec = recorder {
            _ = rec.stop()
            recorder = nil
        }
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func recordDirection(_ plan: CalibrationPlan) {
        guard let orientation = directionOrientation, let done = directionDone else { return }
        let rec = MicRecorder()
        do {
            try rec.start(stereoOrientation: orientation)
        } catch {
            directionDone = nil
            send(.calibrationFailed(planID: plan.id, reason: error.localizedDescription))
            done(.failure(error))
            return
        }
        recorder = rec
        send(.recordingStarted(planID: plan.id))
        UIApplication.shared.isIdleTimerDisabled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + plan.recordDuration + 0.3) { [weak self] in
            guard let self, self.recorder === rec else { return }
            let (l, r) = rec.stopStereo()
            self.recorder = nil
            UIApplication.shared.isIdleTimerDisabled = false
            let sr = rec.sampleRate
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { (planID: plan.id, cues: try CalibrationAnalyzer.directionCues(left: l, right: r, sampleRate: sr, plan: plan)) }
                DispatchQueue.main.async {
                    guard self.directionDone != nil else { return }
                    self.directionDone = nil
                    if case .failure(let e) = result {
                        self.send(.calibrationFailed(planID: plan.id, reason: e.localizedDescription))
                    }
                    done(result)
                }
            }
        }
    }

    private func record(_ plan: CalibrationPlan) {
        let rec = MicRecorder()
        do {
            try rec.start()
        } catch {
            calib = .failed(error.localizedDescription)
            send(.calibrationFailed(planID: plan.id, reason: error.localizedDescription))
            return
        }
        recorder = rec
        // The Mac schedules the chirps when this arrives, so the recording always starts first.
        send(.recordingStarted(planID: plan.id))
        calib = .recording(start: Date(), duration: plan.recordDuration)
        UIApplication.shared.isIdleTimerDisabled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + plan.recordDuration + 0.3) { [weak self] in
            guard let self, self.recorder === rec else { return }
            let samples = rec.stop()
            self.recorder = nil
            UIApplication.shared.isIdleTimerDisabled = false
            self.calib = .analyzing
            let sr = rec.sampleRate
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let full = try CalibrationAnalyzer.analyzeFull(recording: samples, sampleRate: sr, plan: plan)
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
                                imp.rir, peakIndex: imp.peakIndex, sampleRate: sr, durationMs: 30.0, points: 96
                            )
                        }
                    }
                    DispatchQueue.main.async {
                        self.lastResult = enriched.measurements
                        self.calib = .sent
                        self.send(.calibrationResult(enriched))
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.calib = .failed(error.localizedDescription)
                        self.send(.calibrationFailed(planID: plan.id, reason: error.localizedDescription))
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                    }
                }
            }
        }
    }
}
