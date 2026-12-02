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

final class RemoteModel: ObservableObject {
    @Published var found: [FoundMac] = []
    @Published var connectedName: String?
    @Published var connectingTo: String?
    @Published var state: SessionState?
    @Published var calib: PhoneCalib = .idle
    @Published var lastResult: [SlotMeasurement] = []
    @Published var banner: String?

    private var browser: NWBrowser?
    private var conn: LineConnection<ServerMessage>?
    private var recorder: MicRecorder?
    private var lastMac: String? {
        get { UserDefaults.standard.string(forKey: "lastMac") }
        set { UserDefaults.standard.set(newValue, forKey: "lastMac") }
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
        if calib.busy { calib = .idle }
    }

    func send(_ m: ClientMessage) { conn?.send(m) }

    private func handle(_ m: ServerMessage) {
        switch m {
        case .state(let s):
            state = s
        case .calibrationPlan(let plan):
            record(plan)
        case .calibrationApplied(let ms):
            lastResult = ms
            calib = .applied
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .error(let msg):
            if calib.busy {
                calib = .failed(msg)
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            } else {
                banner = msg
            }
        }
    }

    // MARK: Calibration

    func calibrate(verify: Bool) {
        MicRecorder.requestPermission { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.calib = .failed(MicRecorder.RecorderError.denied.localizedDescription)
                return
            }
            self.calib = .requesting
            self.send(.startCalibration(verify: verify))
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                if self.calib == .requesting { self.calib = .failed("The Mac didn't respond. Is SpeakerSync running there?") }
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
                    let result = try CalibrationAnalyzer.analyze(recording: samples, sampleRate: sr, plan: plan)
                    DispatchQueue.main.async {
                        self.lastResult = result.measurements
                        self.calib = .sent
                        self.send(.calibrationResult(result))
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
