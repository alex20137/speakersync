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
    /// Whether the calibration in progress is a full one (not a quick check): only a full one
    /// leads straight on to finding the speaker positions.
    private(set) var calibIsFull = false

    let meters = RemoteMeters()

    private var browser: NWBrowser?
    private var conn: LineConnection<ServerMessage>?
    private var recorder: MicRecorder?
    private var wantsMeters = true
    private var directionOrientation: AVAudioSession.StereoOrientation?
    private var directionDone: ((Result<(planID: UUID, cues: [DirectionCue]), Error>) -> Void)?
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
        calibIsFull = !verify
        MicRecorder.requestPermission { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.calib = .failed(MicRecorder.RecorderError.denied.localizedDescription)
                return
            }
            self.calib = .requesting
            self.send(.startCalibration(verify: verify))
            DispatchQueue.main.asyncAfter(deadline: .now() + 14) {
                if self.calib == .requesting { self.calib = .failed("The Mac didn't respond. Is SpeakerSync running there?") }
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
            guard let self else { return }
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
