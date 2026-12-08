import SwiftUI
import Combine
import CoreMotion
import AVFoundation
import simd
#if canImport(ARKit)
import ARKit
#endif

/// How the phone is held: sideways (landscape) and upright like filming video, which way its
/// back camera faces, gimbal-lock-free pointing yaw, and whether it's being held still.
final class PoseReader: ObservableObject {
    /// Direction the back camera faces, degrees counter-clockwise seen from above (arbitrary zero).
    @Published private(set) var headingDeg: Double = 0
    /// Gimbal-lock-free horizontal pointing angle (radians, counter-clockwise from above) derived
    /// by projecting the phone's top edge (+Y) onto the horizontal ground plane via quaternion `q`.
    /// Falls back smoothly to the back-camera vector (-Z) when held nearly vertical (>75° pitch).
    @Published private(set) var yawRad: Double = 0
    @Published private(set) var sideways = false
    @Published private(set) var steady = false
    /// Stereo orientation that makes the recording's left channel the holder's left.
    @Published private(set) var orientation: AVAudioSession.StereoOrientation = .landscapeRight
    private let motion = CMMotionManager()
    private var sum = SIMD2<Double>(0, 0)
    private var averaging = false

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30
        let frames = CMMotionManager.availableAttitudeReferenceFrames()
        let frame: CMAttitudeReferenceFrame = frames.contains(.xArbitraryCorrectedZVertical) ? .xArbitraryCorrectedZVertical : .xArbitraryZVertical
        motion.startDeviceMotionUpdates(using: frame, to: .main) { [weak self] m, _ in
            guard let self, let m else { return }
            self.update(m)
        }
    }

    func stop() { motion.stopDeviceMotionUpdates() }

    /// Average heading over a recording (the hand wobbles a little).
    func beginAveraging() { sum = .zero; averaging = true }
    func endAveraging() -> Double {
        averaging = false
        return sum == .zero ? headingDeg : atan2(sum.y, sum.x) * 180 / .pi
    }

    private func update(_ m: CMDeviceMotion) {
        let g = SIMD3(m.gravity.x, m.gravity.y, m.gravity.z)
        let q = simd_quatd(ix: m.attitude.quaternion.x, iy: m.attitude.quaternion.y,
                           iz: m.attitude.quaternion.z, r: m.attitude.quaternion.w)
        // Which way the attitude quaternion maps (device → reference or back) is checked against
        // gravity every update rather than assumed: the right one predicts gravity in device axes.
        let down = SIMD3<Double>(0, 0, -1)
        let deviceToRef = simd_dot(q.inverse.act(down), g) >= simd_dot(q.act(down), g)

        // Gimbal-lock-free pointing direction: project phone top edge (+Y) onto horizontal XY plane.
        // Unlike raw Euler `attitude.yaw`, this stays smooth and flip-free even when aiming upright.
        let topVec = deviceToRef ? q.act(SIMD3<Double>(0, 1, 0)) : q.inverse.act(SIMD3<Double>(0, 1, 0))
        let back = deviceToRef ? q.act(SIMD3<Double>(0, 0, -1)) : q.inverse.act(SIMD3<Double>(0, 0, -1))
        let topHorizSq = topVec.x * topVec.x + topVec.y * topVec.y
        if topHorizSq > 0.06 {
            yawRad = atan2(topVec.y, topVec.x)
        } else if topVec.z > 0, (back.x * back.x + back.y * back.y) > 0.06 {
            // Held nearly vertical (screen facing user): back camera (-Z) shares the same horizontal forward axis.
            yawRad = atan2(back.y, back.x)
        }

        if back.x * back.x + back.y * back.y > 0.1 {
            headingDeg = atan2(back.y, back.x) * 180 / .pi
            if averaging { sum += SIMD2(back.x, back.y) / max(1e-9, (back.x * back.x + back.y * back.y).squareRoot()) }
        }
        sideways = abs(g.x) > 0.75 && abs(g.z) < 0.65
        // Gravity towards the phone's left edge: the top is on the left, the port on the right.
        orientation = g.x < 0 ? .landscapeRight : .landscapeLeft
        let r = m.rotationRate
        steady = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot() < 0.35
    }
}

// MARK: - ARKit Synthetic-Aperture Localization

/// One timestamped horizontal phone position relative to the listener's starting forward look direction.
struct AperturePoseSample: Equatable {
    /// Time in seconds since ARKit tracking began.
    var time: TimeInterval
    /// Meters to the listener's right (+X).
    var x: Double
    /// Meters toward the front of the room (+Y).
    var y: Double
}

/// Tracks a ~40 cm horizontal waving trajectory via ARKit Visual-Inertial Odometry (VIO)
/// for single-microphone `.measurement`-mode Synthetic Aperture TDOA localization —
/// immune to iPhone 15–17 Pro `.stereo` coincident beamforming and Bluetooth clock drift.
final class SyntheticApertureTracker: NSObject, ObservableObject {
    @Published private(set) var isTracking = false
    @Published private(set) var apertureCm: Double = 0
    @Published private(set) var speedMps: Double = 0
    @Published private(set) var tooFast = false
    @Published private(set) var statusNote: String = "Ready"
    @Published private(set) var samples: [AperturePoseSample] = []

    /// Whether ARKit world tracking is supported on this device (false on Simulator).
    static var isSupported: Bool {
        #if canImport(ARKit)
        return ARWorldTrackingConfiguration.isSupported
        #else
        return false
        #endif
    }

    #if canImport(ARKit)
    private var session: ARSession?
    #endif
    private var startTime: TimeInterval?
    private var originPos: SIMD3<Double>?
    private var basisRight = SIMD3<Double>(1, 0, 0)
    private var basisForward = SIMD3<Double>(0, 0, -1)
    private var minX = 0.0, maxX = 0.0, minY = 0.0, maxY = 0.0

    func start() {
        reset()
        #if canImport(ARKit)
        guard ARWorldTrackingConfiguration.isSupported else {
            statusNote = "ARKit is not supported on this device."
            return
        }
        let s = ARSession()
        s.delegate = self
        let cfg = ARWorldTrackingConfiguration()
        cfg.worldAlignment = .gravity
        s.run(cfg, options: [.resetTracking, .removeExistingAnchors])
        session = s
        isTracking = true
        statusNote = "Move phone smoothly in a 40 cm circle…"
        #else
        statusNote = "ARKit unavailable."
        #endif
    }

    func stop() {
        #if canImport(ARKit)
        session?.pause()
        session = nil
        #endif
        isTracking = false
    }

    func reset() {
        samples.removeAll(keepingCapacity: true)
        startTime = nil
        originPos = nil
        minX = 0; maxX = 0; minY = 0; maxY = 0
        apertureCm = 0
        speedMps = 0
        tooFast = false
    }

    /// Interpolates the listener-frame horizontal position `(x, y)` at `time` (seconds since start).
    func position(at time: TimeInterval) -> (x: Double, y: Double)? {
        guard !samples.isEmpty else { return nil }
        if time <= samples.first!.time { return (samples.first!.x, samples.first!.y) }
        if time >= samples.last!.time { return (samples.last!.x, samples.last!.y) }
        var lo = 0, hi = samples.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if samples[mid].time <= time { lo = mid } else { hi = mid }
        }
        let a = samples[lo], b = samples[hi]
        let dt = max(1e-6, b.time - a.time)
        let frac = (time - a.time) / dt
        return (a.x + (b.x - a.x) * frac, a.y + (b.y - a.y) * frac)
    }

    /// 4-parameter linear least-squares TDOA solver for a single speaker:
    /// `tau_i = tau0 + alpha * t_i + a * x_i + b * y_i`
    /// where `a = -sin(theta)/c`, `b = -cos(theta)/c`, yielding 360° azimuth `theta = atan2(-a, -b)`
    /// with zero front/back ambiguity and full immunity to linear Bluetooth clock drift (`alpha`).
    static func solveAzimuth(
        observations: [(time: Double, x: Double, y: Double, arrivalSec: Double)],
        speedOfSound c: Double = 343.0
    ) -> (azimuthDeg: Double, driftMsPerSec: Double, residualMs: Double)? {
        guard observations.count >= 5 else { return nil }
        var ata = simd_double4x4(0)
        var atb = SIMD4<Double>(0, 0, 0, 0)
        for o in observations {
            let r = SIMD4<Double>(1.0, o.time, o.x, o.y)
            for col in 0..<4 {
                ata[col] += r * r[col]
            }
            atb += r * o.arrivalSec
        }
        // Small ridge regularization on tau0/drift only if near-singular; check determinant first.
        guard abs(ata.determinant) > 1e-18 else { return nil }
        let sol = ata.inverse * atb
        let a = sol[2], b = sol[3]
        let slowness = (a * a + b * b).squareRoot()
        // Physical sanity check: slowness should be near 1/c (~0.00292 s/m), allow generous acoustic margin.
        let expected = 1.0 / c
        guard slowness > expected * 0.25, slowness < expected * 3.0 else { return nil }
        let thetaRad = atan2(-a, -b)
        let az = Placement.normalize(thetaRad * 180.0 / .pi)
        let driftMsPerSec = sol[1] * 1000.0
        var sumSq = 0.0
        for o in observations {
            let pred = sol[0] + sol[1] * o.time + a * o.x + b * o.y
            let err = (o.arrivalSec - pred) * 1000.0
            sumSq += err * err
        }
        let rmsMs = (sumSq / Double(observations.count)).squareRoot()
        return (az, driftMsPerSec, rmsMs)
    }
}

#if canImport(ARKit)
extension SyntheticApertureTracker: ARSessionDelegate {
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let t = frame.timestamp
        let col3 = frame.camera.transform.columns.3
        let pos = SIMD3<Double>(Double(col3.x), Double(col3.y), Double(col3.z))

        if originPos == nil {
            originPos = pos
            startTime = t
            // Project initial camera forward (-Z in camera space) onto horizontal XZ plane (ARKit Y is up).
            let fwdCol = frame.camera.transform.columns.2
            var fwd = SIMD3<Double>(-Double(fwdCol.x), 0, -Double(fwdCol.z))
            let fl = simd_length(fwd)
            if fl > 1e-4 { fwd /= fl } else { fwd = SIMD3<Double>(0, 0, -1) }
            // Right = forward × up(0,1,0)
            let right = simd_normalize(simd_cross(fwd, SIMD3<Double>(0, 1, 0)))
            basisForward = fwd
            basisRight = right
        }

        guard let origin = originPos, let t0 = startTime else { return }
        let rel = pos - origin
        let x = simd_dot(rel, basisRight)
        let y = simd_dot(rel, basisForward)
        let elapsed = t - t0
        let sample = AperturePoseSample(time: elapsed, x: x, y: y)

        DispatchQueue.main.async {
            if let prev = self.samples.last {
                let dt = max(1e-3, sample.time - prev.time)
                let dist = hypot(sample.x - prev.x, sample.y - prev.y)
                let v = dist / dt
                self.speedMps = 0.7 * self.speedMps + 0.3 * v
                self.tooFast = self.speedMps > 0.35
            }
            self.samples.append(sample)
            self.minX = min(self.minX, x); self.maxX = max(self.maxX, x)
            self.minY = min(self.minY, y); self.maxY = max(self.maxY, y)
            let span = hypot(self.maxX - self.minX, self.maxY - self.minY)
            self.apertureCm = span * 100.0
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.statusNote = error.localizedDescription
            self.isTracking = false
        }
    }
}
#endif

/// Speaker placement: Point-to-Place (default, silent unless Identify tapped, gimbal-lock-free),
/// optional ARKit Synthetic-Aperture waving localization, and stereo-mic ITD detection.
struct FindPositionsView: View {
    @EnvironmentObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var pose = PoseReader()
    @StateObject private var aperture = SyntheticApertureTracker()

    /// Optional Wave 2 hook for executing a rapid-chirp single-mic `.measurement` pass paired with ARKit VIO.
    var onSyntheticAperturePass: ((SyntheticApertureTracker, @escaping (Result<[String: Double], Error>) -> Void) -> Void)? = nil

    enum Step: Equatable {
        case front, measuringFront, turn, measuringTurn
        case pointFront, pointSpeaker(Int)
        case arkitReady, arkitScanning
        case done([String: Double])
        case failed(String)
    }
    @State private var step: Step = .pointFront
    @State private var stableSince: Date?
    @State private var first: (heading: Double, cues: [DirectionCue])?
    @State private var pointFrontYaw: Double = 0
    @State private var pointPlaced: [String: Double] = [:]
    private let tick = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private var slots: [SlotInfo] { model.enabledSlots }
    /// Clockwise turn since the first recording (degrees).
    private var turned: Double {
        guard let h = first?.heading else { return 0 }
        return Placement.azimuth(frontYaw: h * .pi / 180, yaw: pose.headingDeg * .pi / 180)
    }
    /// Current pointing angle relative to `pointFrontYaw` (degrees, + = right).
    private var pointAzimuth: Double {
        Placement.normalize((Placement.azimuth(frontYaw: pointFrontYaw, yaw: pose.yawRad) / 5).rounded() * 5)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer(minLength: 0)
                content
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("Find speaker positions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .onAppear {
            pose.start()
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            pose.stop()
            aperture.stop()
            model.cancelDirection()
            model.send(.identify(slotID: ""))
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onReceive(tick) { _ in autoStart() }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .front:
            instructions(icon: "iphone.landscape",
                         title: "Hold the phone sideways",
                         text: "Sit in your listening spot. Hold the phone sideways at chest height, screen facing you, like you're filming the front of the room. Keep still and it starts by itself.")
            poseStatus
            Button("Point at speakers instead") {
                pointPlaced = [:]
                step = .pointFront
            }
            .buttonStyle(.bordered)
        case .measuringFront, .measuringTurn:
            ProgressView().controlSize(.large)
            Text("Listening… keep still").font(.title3.weight(.semibold))
            Text("Each speaker plays a few chirps.").foregroundStyle(.secondary)
        case .turn:
            instructions(icon: "arrow.turn.up.right",
                         title: "Now turn a quarter to your right",
                         text: "Keep the phone sideways and in front of you, and turn your body (or chair) about 90° to the right. Keep still and it starts by itself.")
            Text(String(format: "Turned %.0f°", turned))
                .font(.system(size: 44, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(turnOK ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))
            poseStatus
        case .pointFront:
            instructions(icon: "scope",
                         title: "Point at the front",
                         text: "Sit in your listening spot and point the top of your iPhone straight ahead (at your MacBook), then tap Set front.")
            Button("Set front") {
                pointFrontYaw = pose.yawRad
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                step = slots.isEmpty ? .done([:]) : .pointSpeaker(0)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            VStack(spacing: 10) {
                Text("Tip: You can also drag speakers directly on the Room map without pointing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if SyntheticApertureTracker.isSupported, onSyntheticAperturePass != nil {
                    Button {
                        step = .arkitReady
                    } label: {
                        Label("Auto-detect by waving iPhone (ARKit)", systemImage: "arkit")
                    }
                    .buttonStyle(.bordered)
                }
                Button("Or detect with stereo mic") {
                    first = nil
                    step = .front
                }
                .buttonStyle(.bordered)
            }
        case .pointSpeaker(let idx):
            if idx < slots.count {
                let s = slots[idx]
                instructions(icon: "scope",
                             title: "Point at \(s.name)",
                             text: "Point the top of your iPhone at \(s.name) (\(idx + 1) of \(slots.count)), then tap Save.")
                Text(Placement.name(for: pointAzimuth))
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .monospacedDigit()
                HStack(spacing: 12) {
                    Button {
                        model.send(.identify(slotID: s.id))
                    } label: {
                        Label("Identify", systemImage: "speaker.wave.2")
                    }
                    .buttonStyle(.bordered)
                    Button("Save") {
                        let az = pointAzimuth
                        pointPlaced[s.id] = az
                        model.send(.setAzimuth(slotID: s.id, azimuth: az))
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        if idx + 1 < slots.count {
                            step = .pointSpeaker(idx + 1)
                        } else {
                            model.send(.identify(slotID: ""))
                            step = .done(pointPlaced)
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .controlSize(.large)
            } else {
                Button("Finish") {
                    model.send(.identify(slotID: ""))
                    step = .done(pointPlaced)
                }
                .buttonStyle(.borderedProminent)
            }
        case .arkitReady:
            instructions(icon: "arkit",
                         title: "Wave iPhone to detect speakers",
                         text: "Sit in your listening spot facing the front. Tap Start and smoothly move your iPhone in a slow ~40 cm horizontal circle while each speaker plays quick chirps.")
            Button("Start 8-second scan") {
                beginARKitScan()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Button("Back to Point-to-Place") {
                step = .pointFront
            }
            .buttonStyle(.bordered)
        case .arkitScanning:
            let progress = min(1.0, aperture.apertureCm / 40.0)
            ZStack {
                Circle()
                    .stroke(.quaternary, lineWidth: 10)
                    .frame(width: 140, height: 140)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(aperture.tooFast ? Color.orange : Color.accentColor,
                            style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 140, height: 140)
                    .animation(.easeOut(duration: 0.12), value: progress)
                VStack(spacing: 2) {
                    Text(String(format: "%.0f cm", aperture.apertureCm))
                        .font(.title2.bold().monospacedDigit())
                    Text("of 40 cm").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(aperture.tooFast ? "Move slightly slower" : "Keep waving smoothly in a circle…")
                .font(.headline)
                .foregroundStyle(aperture.tooFast ? .orange : .primary)
            Text(aperture.statusNote)
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Cancel") {
                aperture.stop()
                step = .pointFront
            }
            .buttonStyle(.bordered)
        case .done(let placed):
            Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
            Text("Speakers placed").font(.title2.bold())
            VStack(spacing: 8) {
                ForEach(slots) { s in
                    HStack {
                        Text(s.name).lineLimit(1)
                        Spacer()
                        Text(placed[s.id].map { Placement.name(for: $0) } ?? "Not found")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding()
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            HStack(spacing: 12) {
                Button("Point instead") {
                    pointPlaced = [:]
                    step = .pointFront
                }
                .buttonStyle(.bordered)
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
        case .failed(let msg):
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 44)).foregroundStyle(.orange)
            Text(msg).multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("Try again") { first = nil; step = .front }
                    .buttonStyle(.bordered)
                Button("Point instead") {
                    pointPlaced = [:]
                    step = .pointFront
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func beginARKitScan() {
        guard SyntheticApertureTracker.isSupported else {
            step = .failed("ARKit motion tracking is not available on this device.")
            return
        }
        guard Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil else {
            step = .failed("Camera permission description is not enabled in this build yet. Use Point-to-Place instead.")
            return
        }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .denied || status == .restricted {
            step = .failed("Camera access is needed for ARKit motion tracking. Enable it in Settings or use Point-to-Place.")
            return
        }
        let launch: () -> Void = {
            aperture.start()
            step = .arkitScanning
            if let hook = onSyntheticAperturePass {
                hook(aperture) { result in
                    aperture.stop()
                    switch result {
                    case .success(let placed):
                        for (id, az) in placed {
                            model.send(.setAzimuth(slotID: id, azimuth: Placement.normalize((az / 5).rounded() * 5)))
                        }
                        step = placed.isEmpty ? .failed("Couldn't resolve speaker directions from the motion pass.") : .done(placed)
                        UINotificationFeedbackGenerator().notificationOccurred(placed.isEmpty ? .error : .success)
                    case .failure(let err):
                        step = .failed(err.localizedDescription)
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                    }
                }
            } else {
                // Rapid-chirp Mac synchronization pass is wired in Wave 2; fail gracefully with clear fallback.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    guard step == .arkitScanning else { return }
                    aperture.stop()
                    step = .failed("ARKit rapid-chirp pass requires an updated Mac host. Use Point-to-Place for now.")
                }
            }
        }
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { launch() } else {
                        step = .failed("Camera access was denied. Use Point-to-Place instead.")
                    }
                }
            }
        } else {
            launch()
        }
    }

    private func instructions(icon: String, title: String, text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 56)).foregroundStyle(.tint)
            Text(title).font(.title2.bold())
            Text(text).multilineTextAlignment(.center).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var poseStatus: some View {
        Label(!pose.sideways ? "Turn the phone sideways, screen facing you"
              : !pose.steady ? "Hold still…" : "Starting…",
              systemImage: pose.sideways && pose.steady ? "checkmark.circle.fill" : "iphone.gen3")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(pose.sideways && pose.steady ? .green : .orange)
    }

    private var turnOK: Bool { abs(turned) >= 60 && abs(turned) <= 120 }

    /// Starts a recording once the phone has been held right and still for a second.
    private func autoStart() {
        let ready: Bool
        switch step {
        case .front: ready = pose.sideways && pose.steady
        case .turn: ready = pose.sideways && pose.steady && turnOK
        default: stableSince = nil; return
        }
        guard ready else { stableSince = nil; return }
        if stableSince == nil { stableSince = Date(); return }
        guard Date().timeIntervalSince(stableSince!) > 1.2 else { return }
        stableSince = nil
        measure(turnedPass: step == .turn)
    }

    private func measure(turnedPass: Bool) {
        step = turnedPass ? .measuringTurn : .measuringFront
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        pose.beginAveraging()
        model.measureDirection(orientation: pose.orientation) { result in
            let heading = pose.endAveraging()
            switch result {
            case .failure(let e):
                step = .failed(e.localizedDescription)
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            case .success(let r):
                model.send(.directionPassDone(planID: r.planID, headingDeg: heading, cues: r.cues))
                if !turnedPass {
                    first = (heading, r.cues)
                    step = .turn
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } else if let f = first {
                    let turn = Placement.azimuth(frontYaw: f.heading * .pi / 180, yaw: heading * .pi / 180)
                    var placed: [String: Double] = [:]
                    for c1 in f.cues {
                        guard let i1 = c1.itdMs, let i2 = r.cues.first(where: { $0.slotID == c1.slotID })?.itdMs,
                              let az = Placement.azimuth(itdFront: i1, itdTurned: i2, turnDeg: turn) else { continue }
                        let rounded = Placement.normalize((az / 5).rounded() * 5)
                        placed[c1.slotID] = rounded
                        model.send(.setAzimuth(slotID: c1.slotID, azimuth: rounded))
                    }
                    step = placed.isEmpty ? .failed("Couldn't tell where the speakers are. Turn them up a little and try again.") : .done(placed)
                    UINotificationFeedbackGenerator().notificationOccurred(placed.isEmpty ? .error : .success)
                }
            }
        }
    }
}
