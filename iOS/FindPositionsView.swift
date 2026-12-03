import SwiftUI
import CoreMotion
import AVFoundation
import simd

/// How the phone is held: sideways (landscape) and upright like filming video, which way its
/// back camera faces, and whether it's being held still.
final class PoseReader: ObservableObject {
    /// Direction the back camera faces, degrees counter-clockwise seen from above (arbitrary zero).
    @Published private(set) var headingDeg: Double = 0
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
        let back = deviceToRef ? q.act(SIMD3(0, 0, -1)) : q.inverse.act(SIMD3(0, 0, -1))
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

/// Automatic speaker placement, like a receiver with a stereo calibration mic: two short stereo
/// recordings from the seat (facing the front, then turned a quarter to the right) give each
/// speaker's direction. No pointing.
struct FindPositionsView: View {
    @EnvironmentObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var pose = PoseReader()

    enum Step: Equatable {
        case front, measuringFront, turn, measuringTurn
        case done([String: Double])
        case failed(String)
    }
    @State private var step: Step = .front
    @State private var stableSince: Date?
    @State private var first: (heading: Double, cues: [DirectionCue])?
    private let tick = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private var slots: [SlotInfo] { model.state?.slots ?? [] }
    /// Clockwise turn since the first recording (degrees).
    private var turned: Double {
        guard let h = first?.heading else { return 0 }
        return Placement.azimuth(frontYaw: h * .pi / 180, yaw: pose.headingDeg * .pi / 180)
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
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent).controlSize(.large)
        case .failed(let msg):
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 44)).foregroundStyle(.orange)
            Text(msg).multilineTextAlignment(.center)
            Button("Try again") { first = nil; step = .front }
                .buttonStyle(.borderedProminent)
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
