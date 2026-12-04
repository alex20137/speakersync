import SwiftUI
import Network
import UIKit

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
    /// Whether the calibration in progress is a full one (not a quick check): only a full one
    /// leads straight on to finding the speaker positions.
    private(set) var calibIsFull = false

    let meters = RemoteMeters()

    private var browser: NWBrowser?
    private var conn: LineConnection<ServerMessage>?
    private var recorder: MicRecorder?
    private var wantsMeters = true
    /// Bumped whenever a calibration run is abandoned (reconnect, timeout, new run), so late
    /// timers and analysis results from an old run can tell they're stale.
    private var calibToken = UUID()
    /// Set while a quick re-sync request waits to learn whether the Mac wants the phone's mic.
    private var quickResyncWait: (token: UUID, promptBefore: String?, stateSeen: Bool)?
    @Published private var direction: DirectionPass?
    private var lastMac: String? {
        get { UserDefaults.standard.string(forKey: "lastMac") }
        set { UserDefaults.standard.set(newValue, forKey: "lastMac") }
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
            if case .failed = s {
                self?.browser?.cancel()
                self?.browser = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.startBrowsing() }
            }
        }
        b.start(queue: .main)
        browser = b
        MicRecorder.requestPermission { _ in }
    }

    func connect(_ mac: FoundMac) {
        conn?.cancel()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let lc = LineConnection<ServerMessage>(NWConnection(to: mac.endpoint, using: params))
        lc.onMessage = { [weak self] m in self?.handle(m) }
        lc.onStateChange = { [weak self, weak lc] s in
            guard let self, let lc, self.conn === lc else { return }
            switch s {
            case .ready:
                self.connectedName = mac.id
                self.connectingTo = nil
                self.lastMac = mac.id
                lc.send(ClientMessage.hello(deviceName: UIDevice.current.name))
                if self.wantsMeters {
                    lc.send(ClientMessage.setMeterSubscription(true))
                }
            case .failed(let e):
                self.banner = "Connection lost: \(e.localizedDescription)"
                self.reset()
            case .cancelled:
                self.reset()
            case .waiting(let e):
                self.banner = "Waiting for network: \(e.localizedDescription)"
            default:
                break
            }
        }
        conn = lc
        connectingTo = mac.id
        lc.start()
    }

    func disconnect() {
        lastMac = nil
        conn?.cancel()
        reset()
    }

    private func reset() {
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
        calibToken = UUID()
        quickResyncWait = nil
        if calib.busy { calib = .idle }
        if let pass = direction {
            direction = nil
            if let rec = pass.recorder { _ = rec.stop(); pass.recorder = nil }
            pass.done(.failure(RemoteError("Lost the connection to the Mac.")))
        }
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
            if var wait = quickResyncWait, wait.token == calibToken, calib == .requesting {
                wait.stateSeen = true
                quickResyncWait = wait
                // The Mac re-synced with its own mic and cleared its re-sync prompt.
                if wait.promptBefore != nil, s.resyncPrompt == nil { finishQuickResyncOnMac() }
            }
        case .meters(let snap):
            meters.snapshot = snap
        case .calibrationPlan(let plan):
            if plan.direction == true {
                if let pass = direction, pass.plan == nil {
                    recordDirection(plan, pass: pass)
                } else {
                    // Nobody is waiting for it (the pass was cancelled): tell the Mac to stop.
                    send(.calibrationFailed(planID: plan.id, reason: "Cancelled on the iPhone."))
                }
            } else if calib == .requesting {
                quickResyncWait = nil
                record(plan)
            } else {
                send(.calibrationFailed(planID: plan.id, reason: "The iPhone wasn't ready to record."))
            }
        case .calibrationApplied(let ms):
            lastResult = ms
            calib = .applied
            calibToken = UUID()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .error(let msg):
            if let pass = direction, pass.plan == nil {
                // Arrived before the direction plan: the Mac refused to start the pass.
                direction = nil
                pass.done(.failure(RemoteError(msg)))
            } else if calib.busy, direction == nil {
                calib = .failed(msg)
                calibToken = UUID()
                quickResyncWait = nil
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            } else {
                banner = msg
            }
        }
    }

    // MARK: Calibration

    func calibrate(verify: Bool) {
        guard !calib.busy, direction == nil else { return }
        calibIsFull = !verify
        MicRecorder.requestPermission { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.calib = .failed(MicRecorder.RecorderError.denied.localizedDescription)
                return
            }
            guard !self.calib.busy, self.direction == nil else { return }
            self.beginRequest()
            self.send(.startCalibration(verify: verify))
        }
    }

    /// Quick re-sync: the Mac either does it with its own mic (and just sends new state), or —
    /// without seat geometry — answers with a calibration plan for the phone to record.
    func quickResync() {
        guard !calib.busy, direction == nil else { return }
        calibIsFull = false
        // Without mic permission a returned plan fails to record and says so; the Mac may not need it.
        MicRecorder.requestPermission { [weak self] _ in
            guard let self, !self.calib.busy, self.direction == nil else { return }
            let token = self.beginRequest(failOnTimeout: false)
            self.quickResyncWait = (token, self.state?.resyncPrompt, false)
            self.send(.quickResync)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.calibToken == token, self.calib == .requesting,
                      let wait = self.quickResyncWait, wait.token == token else { return }
                if wait.stateSeen {
                    // No plan came back but the Mac is alive: it re-synced with its own mic.
                    self.finishQuickResyncOnMac()
                } else {
                    self.quickResyncWait = nil
                    self.calib = .failed("The Mac didn't respond. Is SpeakerSync running there?")
                }
            }
        }
    }

    private func finishQuickResyncOnMac() {
        quickResyncWait = nil
        calibToken = UUID()
        calib = .idle
        banner = "Quick sync ran on the Mac's microphone."
    }

    /// Puts the phone in the requesting state so a returned plan is recorded; times out after 10 s.
    @discardableResult
    private func beginRequest(failOnTimeout: Bool = true) -> UUID {
        let token = UUID()
        calibToken = token
        calib = .requesting
        if failOnTimeout {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.calibToken == token, self.calib == .requesting else { return }
                self.calib = .failed("The Mac didn't respond. Is SpeakerSync running there?")
            }
        }
        return token
    }

    /// Fails the current run if it's still in `phase` after `seconds` (and nothing newer started).
    private func failIfStuck(_ phase: PhoneCalib, token: UUID, after seconds: Double, _ message: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.calibToken == token, self.calib == phase else { return }
            self.calibToken = UUID()
            self.calib = .failed(message)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    struct RemoteError: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    private func record(_ plan: CalibrationPlan) {
        let token = UUID()
        calibToken = token
        if let old = recorder { _ = old.stop(); recorder = nil }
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
            // A reconnect or newer run may have stopped this recorder already.
            guard let self, self.recorder === rec, self.calibToken == token else { return }
            let samples = rec.stop()
            self.recorder = nil
            UIApplication.shared.isIdleTimerDisabled = false
            self.calib = .analyzing
            self.failIfStuck(.analyzing, token: token, after: 45, "Analyzing took too long. Try again.")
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
                        if k < full.impulses.count, let imp = full.impulses[k], imp.valid {
                            enriched.measurements[k].impulseEnvelope = CalibrationAnalyzer.analyzeImpulseEnvelope(
                                imp.rir, peakIndex: imp.peakIndex, sampleRate: sr, durationMs: 30.0, points: 96
                            )
                        }
                    }
                    DispatchQueue.main.async {
                        guard self.calibToken == token, self.calib == .analyzing else { return }
                        self.lastResult = enriched.measurements
                        self.calib = .sent
                        self.send(.calibrationResult(enriched))
                        self.failIfStuck(.sent, token: token, after: 20, "No answer from the Mac.")
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard self.calibToken == token, self.calib == .analyzing else { return }
                        self.calibToken = UUID()
                        self.calib = .failed(error.localizedDescription)
                        self.send(.calibrationFailed(planID: plan.id, reason: error.localizedDescription))
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                    }
                }
            }
        }
    }

    // MARK: Turn-around direction pass

    /// One "turn around once" placement pass: the phone records mono while the user turns a full
    /// circle; the heading timeline tells the analyzer which way the phone faced at each chirp.
    final class DirectionPass {
        let id = UUID()
        var plan: CalibrationPlan?
        var recorder: MicRecorder?
        let started: (CalibrationPlan) -> Void
        let headings: () -> [HeadingSample]
        let done: (Result<DirectionOutcome, Error>) -> Void
        init(started: @escaping (CalibrationPlan) -> Void,
             headings: @escaping () -> [HeadingSample],
             done: @escaping (Result<DirectionOutcome, Error>) -> Void) {
            self.started = started
            self.headings = headings
            self.done = done
        }
    }

    struct DirectionOutcome {
        var planID: UUID
        var cues: [DirectionCue]
        /// Azimuths sent to the Mac (rounded to 5°), by slot ID.
        var placed: [String: Double]
    }

    var directionActive: Bool { direction != nil }

    /// Asks the Mac for a direction pass and records it. `started` runs on the main thread right
    /// after the mic starts (t = 0 of the heading timeline); `headings` is read when it stops.
    func startTurnAround(started: @escaping (CalibrationPlan) -> Void,
                         headings: @escaping () -> [HeadingSample],
                         done: @escaping (Result<DirectionOutcome, Error>) -> Void) {
        guard direction == nil, !calib.busy, recorder == nil else {
            done(.failure(RemoteError("A calibration is still running. Wait for it to finish.")))
            return
        }
        let pass = DirectionPass(started: started, headings: headings, done: done)
        direction = pass
        MicRecorder.requestPermission { [weak self] ok in
            guard let self, self.direction === pass else { return }
            guard ok else {
                self.direction = nil
                done(.failure(MicRecorder.RecorderError.denied))
                return
            }
            self.send(.startDirectionPass)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.direction === pass, pass.plan == nil else { return }
                self.direction = nil
                done(.failure(RemoteError("The Mac didn't respond. Is SpeakerSync playing there?")))
            }
        }
    }

    /// Cancels the direction pass (only its own recording) and tells the Mac to stop waiting.
    func cancelDirection() {
        guard let pass = direction else { return }
        direction = nil
        if let rec = pass.recorder {
            _ = rec.stop()
            pass.recorder = nil
        }
        if let plan = pass.plan {
            send(.calibrationFailed(planID: plan.id, reason: "Cancelled on the iPhone."))
        }
    }

    private func recordDirection(_ plan: CalibrationPlan, pass: DirectionPass) {
        pass.plan = plan
        let rec = MicRecorder()
        do {
            try rec.start()
        } catch {
            direction = nil
            send(.calibrationFailed(planID: plan.id, reason: error.localizedDescription))
            pass.done(.failure(error))
            return
        }
        pass.recorder = rec
        pass.started(plan)
        send(.recordingStarted(planID: plan.id))
        DispatchQueue.main.asyncAfter(deadline: .now() + plan.recordDuration + 0.3) { [weak self] in
            guard let self, self.direction === pass, pass.recorder === rec else { return }
            let samples = rec.stop()
            pass.recorder = nil
            let headings = pass.headings()
            let sr = rec.sampleRate
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result {
                    try CalibrationAnalyzer.turnAroundDirections(recording: samples, sampleRate: sr,
                                                                 plan: plan, headings: headings)
                }
                DispatchQueue.main.async {
                    guard self.direction === pass else { return }
                    self.direction = nil
                    switch result {
                    case .failure(let e):
                        self.send(.calibrationFailed(planID: plan.id, reason: e.localizedDescription))
                        pass.done(.failure(e))
                    case .success(let cues):
                        var placed: [String: Double] = [:]
                        for c in cues {
                            guard let az = c.azimuthDeg, az.isFinite else { continue }
                            let rounded = Placement.normalize((az / 5).rounded() * 5)
                            placed[c.slotID] = rounded
                            self.send(.setAzimuth(slotID: c.slotID, azimuth: rounded))
                        }
                        let turned = headings.last?.turnDeg ?? 0
                        self.send(.directionPassDone(planID: plan.id, headingDeg: turned, cues: cues))
                        pass.done(.success(DirectionOutcome(planID: plan.id, cues: cues, placed: placed)))
                    }
                }
            }
        }
    }
}
