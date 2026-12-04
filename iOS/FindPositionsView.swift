import SwiftUI
import CoreMotion
import simd

/// Which way the phone points (gimbal-lock-free), plus a heading timeline for the turn-around pass.
final class PoseReader: ObservableObject {
    /// Gimbal-lock-free horizontal pointing angle (radians, counter-clockwise from above) derived
    /// by projecting the phone's top edge (+Y) onto the horizontal ground plane via quaternion `q`.
    /// Falls back smoothly to the back-camera vector (-Z) when held nearly vertical (>75° pitch).
    @Published private(set) var yawRad: Double = 0
    /// Clockwise turn since `beginTimeline()` (degrees, unwrapped: a full circle right is +360).
    @Published private(set) var turnDeg: Double = 0
    /// How much of the circle has been swept since `beginTimeline()` (0...360).
    @Published private(set) var coveredDeg: Double = 0
    /// Smoothed turning speed (degrees per second, either direction).
    @Published private(set) var turnRateDps: Double = 0

    var available: Bool { motion.isDeviceMotionAvailable }

    private let motion = CMMotionManager()
    private var hasYaw = false
    private var timelineStart: TimeInterval?
    private var lastYaw = 0.0
    private var lastTime = 0.0
    private var minTurn = 0.0, maxTurn = 0.0
    private var timeline: [HeadingSample] = []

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

    func stop() {
        motion.stopDeviceMotionUpdates()
        timelineStart = nil
    }

    /// Starts a heading timeline now (t = 0, facing the front). `CMDeviceMotion.timestamp` and
    /// `systemUptime` share the same clock (seconds since boot).
    func beginTimeline() {
        let now = ProcessInfo.processInfo.systemUptime
        timelineStart = now
        lastYaw = yawRad
        lastTime = now
        minTurn = 0; maxTurn = 0
        turnDeg = 0; coveredDeg = 0; turnRateDps = 0
        timeline = [HeadingSample(t: 0, turnDeg: 0)]
        timeline.reserveCapacity(1200)
    }

    /// Stops the timeline and returns it.
    func endTimeline() -> [HeadingSample] {
        timelineStart = nil
        return timeline
    }

    private func update(_ m: CMDeviceMotion) {
        let g = SIMD3(m.gravity.x, m.gravity.y, m.gravity.z)
        let q = simd_quatd(ix: m.attitude.quaternion.x, iy: m.attitude.quaternion.y,
                           iz: m.attitude.quaternion.z, r: m.attitude.quaternion.w)
        // Which way the attitude quaternion maps (device → reference or back) is checked against
        // gravity every update rather than assumed: the right one predicts gravity in device axes.
        let down = SIMD3<Double>(0, 0, -1)
        let deviceToRef = simd_dot(q.inverse.act(down), g) >= simd_dot(q.act(down), g)

        // Project the phone's top edge (+Y) onto the horizontal plane. Unlike raw Euler
        // `attitude.yaw`, this stays smooth and flip-free even when the phone is held upright.
        let topVec = deviceToRef ? q.act(SIMD3<Double>(0, 1, 0)) : q.inverse.act(SIMD3<Double>(0, 1, 0))
        let back = deviceToRef ? q.act(SIMD3<Double>(0, 0, -1)) : q.inverse.act(SIMD3<Double>(0, 0, -1))
        let topHorizSq = topVec.x * topVec.x + topVec.y * topVec.y
        if topHorizSq > 0.06 {
            yawRad = atan2(topVec.y, topVec.x)
            hasYaw = true
        } else if topVec.z > 0, (back.x * back.x + back.y * back.y) > 0.06 {
            // Held upright, screen facing the user: the back camera (-Z) points the same way.
            yawRad = atan2(back.y, back.x)
            hasYaw = true
        }

        guard let t0 = timelineStart, m.timestamp > t0 else { return }
        // The turn is the gyro's rotation about the vertical (gravity) axis, integrated. Unlike a
        // heading taken from where the phone's top edge points, this doesn't depend on how the phone
        // is held: tilting it toward you while upright can't flip it 180°.
        // rotationRate and gravity are both in device axes; gravity points down, so ω·ĝ is the
        // clockwise-from-above rate (turning right = positive).
        let dt = max(1e-3, m.timestamp - lastTime)
        let step: Double
        if let s = Placement.turnStepDeg(rotationRate: (m.rotationRate.x, m.rotationRate.y, m.rotationRate.z),
                                         gravity: (g.x, g.y, g.z), dt: dt) {
            step = s
        } else if hasYaw {
            step = Placement.azimuth(frontYaw: lastYaw, yaw: yawRad)
        } else {
            step = 0
        }
        lastYaw = yawRad
        lastTime = m.timestamp
        let turn = turnDeg + step
        turnDeg = turn
        minTurn = min(minTurn, turn)
        maxTurn = max(maxTurn, turn)
        coveredDeg = min(360, maxTurn - minTurn)
        turnRateDps = 0.85 * turnRateDps + 0.15 * abs(step) / dt
        timeline.append(HeadingSample(t: m.timestamp - t0, turnDeg: turn))
    }
}

/// Speaker placement. Default: "turn around once" — the phone records mono while the user turns a
/// full circle and the analyzer matches each speaker's chirps to the heading. Fallback: silent
/// Point-to-Place (the speakers only play when Identify is tapped).
struct FindPositionsView: View {
    @EnvironmentObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var pose = PoseReader()

    struct FlowSlot: Equatable { var id: String; var name: String }

    enum Step: Equatable {
        case turnReady, turnWaiting
        case turnRecording(start: Date, duration: Double)
        case turnAnalyzing
        case pointFront, pointSpeaker(Int)
        case done([String: Double], auto: Bool)
        case failed(String)
    }
    @State private var step: Step = .turnReady
    /// Speakers of the flow in progress, snapshotted when it starts (the live list can change).
    @State private var flowSlots: [FlowSlot] = []
    @State private var pointFrontYaw: Double = 0
    @State private var pointPlaced: [String: Double] = [:]
    @State private var finalCovered: Double = 0

    /// Current pointing angle relative to `pointFrontYaw` (degrees, + = right).
    private var pointAzimuth: Double {
        Placement.normalize((Placement.azimuth(frontYaw: pointFrontYaw, yaw: pose.yawRad) / 5).rounded() * 5)
    }

    private var turnInProgress: Bool {
        switch step {
        case .turnWaiting, .turnRecording, .turnAnalyzing: true
        default: false
        }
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
                ToolbarItem(placement: .cancellationAction) {
                    Button(turnInProgress ? "Cancel" : "Close") { dismiss() }
                }
            }
        }
        .interactiveDismissDisabled(turnInProgress)
        .onAppear {
            pose.start()
            snapshotSlots()
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            pose.stop()
            // Only cancels this sheet's own direction pass, never a running calibration.
            model.cancelDirection()
            model.send(.identify(slotID: ""))
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func snapshotSlots() {
        flowSlots = model.enabledSlots.map { FlowSlot(id: $0.id, name: $0.name) }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .turnReady:
            instructions(icon: "arrow.clockwise.circle",
                         title: "Turn around once",
                         text: "Hold the phone in front of your chest, screen facing you, and slowly turn all the way around in your seat (about 20 seconds). Start facing the front.")
            Button("Start") { startTurnAround() }
                .buttonStyle(.borderedProminent).controlSize(.large)
            pointInsteadButton
        case .turnWaiting:
            ProgressView().controlSize(.large)
            Text("Face the front…").font(.title3.weight(.semibold))
            Text("Starting the microphone.").foregroundStyle(.secondary)
        case .turnRecording(let start, let duration):
            TimelineView(.periodic(from: start, by: 0.1)) { ctx in
                turnProgress(elapsed: ctx.date.timeIntervalSince(start), duration: duration)
            }
            Button("Cancel") { cancelTurn() }
                .buttonStyle(.bordered)
        case .turnAnalyzing:
            ProgressView().controlSize(.large)
            Text("Working out where each speaker is…").font(.title3.weight(.semibold))
        case .pointFront:
            instructions(icon: "scope",
                         title: "Point at the front",
                         text: "Sit in your listening spot and point the top of your iPhone straight ahead (at your MacBook), then tap Set front.")
            Button("Set front") {
                pointFrontYaw = pose.yawRad
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                step = flowSlots.isEmpty ? .done([:], auto: false) : .pointSpeaker(0)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            Button("Turn around instead") { step = .turnReady }
                .buttonStyle(.bordered)
        case .pointSpeaker(let idx):
            if idx < flowSlots.count {
                let s = flowSlots[idx]
                instructions(icon: "scope",
                             title: "Point at \(s.name)",
                             text: "Point the top of your iPhone at \(s.name) (\(idx + 1) of \(flowSlots.count)), then tap Save.")
                Text(Placement.name(for: pointAzimuth))
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .monospacedDigit()
                HStack(spacing: 12) {
                    Button {
                        // Brighter chimes for placing by ear, if the Mac knows them.
                        model.send(model.state?.seatCalibratedProfileIDs != nil
                                   ? .identifyToLocate(slotID: s.id) : .identify(slotID: s.id))
                    } label: {
                        Label("Identify", systemImage: "speaker.wave.2")
                    }
                    .buttonStyle(.bordered)
                    Button("Save") {
                        let az = pointAzimuth
                        pointPlaced[s.id] = az
                        model.send(.setAzimuth(slotID: s.id, azimuth: az))
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        if idx + 1 < flowSlots.count {
                            step = .pointSpeaker(idx + 1)
                        } else {
                            model.send(.identify(slotID: ""))
                            step = .done(pointPlaced, auto: false)
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .controlSize(.large)
            }
        case .done(let placed, let auto):
            Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
            Text("Speakers placed").font(.title2.bold())
            VStack(spacing: 8) {
                ForEach(flowSlots, id: \.id) { s in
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
            if let hint = model.state?.speakerHint {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lightbulb.fill").foregroundStyle(.yellow)
                    Text(hint).font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        model.send(.dismissSpeakerHint)
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Hide tip")
                }
                .padding(12)
                .background(Color.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            }
            if auto, finalCovered < 300 {
                Text(String(format: "You turned about %.0f°. A full circle gives the best result.", finalCovered))
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                Button("Retry") {
                    pointPlaced = [:]
                    step = auto ? .turnReady : .pointFront
                }
                .buttonStyle(.bordered)
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            if auto { pointInsteadButton }
        case .failed(let msg):
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 44)).foregroundStyle(.orange)
            Text(msg).multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("Retry") { step = .turnReady }
                    .buttonStyle(.borderedProminent)
                pointInsteadButton
            }
        }
    }

    private var pointInsteadButton: some View {
        Button("Place by pointing instead") {
            snapshotSlots()
            pointPlaced = [:]
            step = .pointFront
        }
        .buttonStyle(.bordered)
    }

    private func turnProgress(elapsed: Double, duration: Double) -> some View {
        let covered = pose.coveredDeg
        let progress = min(1, covered / 360)
        let paceDps = 360 / max(5, duration)
        let behind = covered < 360 * min(1, elapsed / max(0.1, duration)) - 70
        let tooFast = pose.turnRateDps > paceDps * 2.2
        let hint: (text: String, color: Color) =
            covered >= 355 ? ("Full circle — face the front and hold still", .green)
            : tooFast ? ("Turn slower", .orange)
            : behind ? ("Keep going — keep turning", .orange)
            : ("Good pace — keep turning slowly", .primary)
        return VStack(spacing: 18) {
            ZStack {
                Circle()
                    .stroke(.quaternary, lineWidth: 12)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(tooFast ? Color.orange : Color.accentColor,
                            style: StrokeStyle(lineWidth: 12, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    // Grow the ring the way the user is turning.
                    .scaleEffect(x: pose.turnDeg < 0 ? -1 : 1, y: 1)
                    .animation(.easeOut(duration: 0.12), value: progress)
                VStack(spacing: 2) {
                    Text(String(format: "%.0f°", covered))
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("of 360°").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 180, height: 180)
            Text(hint.text).font(.headline).foregroundStyle(hint.color)
            ProgressView(value: min(1, max(0, elapsed / max(0.1, duration))))
                .frame(maxWidth: 220)
            Text("Keep the phone in front of your chest, screen facing you.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    private func startTurnAround() {
        guard pose.available else {
            step = .failed("This iPhone can't track its heading. Place the speakers by pointing instead.")
            return
        }
        snapshotSlots()
        finalCovered = 0
        step = .turnWaiting
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        model.startTurnAround(started: { plan in
            // The plan's speakers are the ones the analyzer will look for.
            flowSlots = zip(plan.slotIDs, plan.slotNames).map { FlowSlot(id: $0, name: $1) }
            pose.beginTimeline()
            step = .turnRecording(start: Date(), duration: plan.recordDuration)
        }, headings: {
            finalCovered = pose.coveredDeg
            step = .turnAnalyzing
            return pose.endTimeline()
        }, done: { result in
            switch result {
            case .failure(let e):
                step = .failed(e.localizedDescription)
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            case .success(let r):
                if r.placed.isEmpty {
                    step = .failed("Couldn't tell where the speakers are. Turn them up a little and try again, turning slowly all the way around.")
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                } else {
                    step = .done(r.placed, auto: true)
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            }
        })
    }

    private func cancelTurn() {
        model.cancelDirection()
        _ = pose.endTimeline()
        step = .turnReady
    }

    private func instructions(icon: String, title: String, text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 56)).foregroundStyle(.tint)
            Text(title).font(.title2.bold())
            Text(text).multilineTextAlignment(.center).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
