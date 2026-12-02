import SwiftUI
import CoreMotion
import UIKit

/// Reads which way the top of the phone points (like a compass, but relative and drift-corrected).
final class HeadingReader: ObservableObject {
    @Published private(set) var yaw: Double = 0          // radians, counter-clockwise from above
    @Published private(set) var tiltDeg: Double = 0      // 0 = flat, 90 = upright
    private let motion = CMMotionManager()

    var available: Bool { motion.isDeviceMotionAvailable }
    /// Heading is only reliable while the phone is held fairly flat.
    var flatEnough: Bool { tiltDeg < 55 }

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30
        // Gyro + magnetometer correction: no drift while you turn around, no location permission needed.
        let frames = CMMotionManager.availableAttitudeReferenceFrames()
        let frame: CMAttitudeReferenceFrame = frames.contains(.xArbitraryCorrectedZVertical)
            ? .xArbitraryCorrectedZVertical : .xArbitraryZVertical
        motion.startDeviceMotionUpdates(using: frame, to: .main) { [weak self] m, _ in
            guard let self, let m else { return }
            self.yaw = m.attitude.yaw
            self.tiltDeg = acos(max(-1, min(1, -m.gravity.z))) * 180 / .pi
        }
    }

    func stop() { motion.stopDeviceMotionUpdates() }
}

/// Point-to-place: point at the front, then at each speaker while it plays, and the Mac's map is set.
struct PlaceSpeakersView: View {
    @EnvironmentObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var heading = HeadingReader()

    let slots: [SlotInfo]
    @State private var frontYaw: Double?
    @State private var index = 0
    @State private var placed: [String: Double] = [:]
    @State private var identifyTimer: Timer?

    private var current: SlotInfo? { frontYaw != nil && index < slots.count ? slots[index] : nil }
    private var done: Bool { frontYaw != nil && index >= slots.count }
    private var relative: Double { frontYaw.map { Placement.azimuth(frontYaw: $0, yaw: heading.yaw) } ?? 0 }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                header
                if !done {
                    Dial(angle: frontYaw == nil ? 0 : relative, placed: placed, slots: slots)
                        .frame(width: 220, height: 220)
                    if !heading.flatEnough {
                        Label("Hold the phone flatter, screen up", systemImage: "iphone.gen3.radiowaves.left.and.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                } else {
                    summary
                }
                Spacer()
                buttons
            }
            .padding()
            .navigationTitle("Place speakers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .onAppear {
            heading.start()
            UIApplication.shared.isIdleTimerDisabled = true
            if model.state?.running == false { model.send(.setRunning(true)) }
        }
        .onDisappear {
            heading.stop()
            identifyTimer?.invalidate()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    @ViewBuilder private var header: some View {
        VStack(spacing: 8) {
            if frontYaw == nil {
                Text("Sit in your listening spot")
                    .font(.title2.bold())
                Text("Hold the phone flat, screen up, like a compass. Point its top at what you face (your TV or the MacBook) and tap **This is front**.")
            } else if let s = current {
                Text("Step \(index + 1) of \(slots.count)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(s.name)
                    .font(.title2.bold())
                Text("It's playing a hiss now. Point the top of the phone at it and tap **Here**.")
            } else {
                Text("All placed")
                    .font(.title2.bold())
                Text("The Mac's map now matches your room. Calibrate next so the timing matches too.")
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var summary: some View {
        VStack(spacing: 10) {
            ForEach(slots) { s in
                HStack {
                    Text(s.name).lineLimit(1)
                    Spacer()
                    Text(placed[s.id].map { Placement.name(for: $0) } ?? "Skipped")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var buttons: some View {
        VStack(spacing: 12) {
            if frontYaw == nil {
                Button {
                    frontYaw = heading.yaw
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    startIdentify()
                } label: {
                    Text("This is front").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!heading.flatEnough)
            } else if let s = current {
                Button {
                    let az = relative
                    placed[s.id] = az
                    model.send(.setAzimuth(slotID: s.id, azimuth: az))
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    next()
                } label: {
                    Text("Here · \(Placement.name(for: relative))").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!heading.flatEnough)
                Button("Skip this speaker") { next() }
            } else {
                Button {
                    dismiss()
                    model.calibrate(verify: false)
                } label: {
                    Text("Calibrate timing now").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                Button("Done") { dismiss() }
            }
        }
    }

    private func next() {
        index += 1
        if index >= slots.count {
            identifyTimer?.invalidate()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else {
            startIdentify()
        }
    }

    /// Keeps the current speaker hissing (each identify lasts 1.5 s) until you tap.
    private func startIdentify() {
        identifyTimer?.invalidate()
        guard let s = current else { return }
        let remote = model   // capture the object itself, not this view struct
        remote.send(.identify(slotID: s.id))
        identifyTimer = Timer.scheduledTimer(withTimeInterval: 1.3, repeats: true) { _ in
            remote.send(.identify(slotID: s.id))
        }
    }
}

/// Top-down view: you in the middle, the arrow is where the phone points, dots are placed speakers.
private struct Dial: View {
    let angle: Double
    let placed: [String: Double]
    let slots: [SlotInfo]

    var body: some View {
        GeometryReader { g in
            let r = min(g.size.width, g.size.height) / 2
            let c = CGPoint(x: g.size.width / 2, y: g.size.height / 2)
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 2)
                Text("FRONT").font(.caption2.bold()).foregroundStyle(.secondary)
                    .position(x: c.x, y: c.y - r + 14)
                ForEach(slots) { s in
                    if let a = placed[s.id] {
                        Circle().fill(.blue).frame(width: 12, height: 12)
                            .position(point(a, r - 8, c))
                    }
                }
                Image(systemName: "location.north.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.tint)
                    .rotationEffect(.degrees(angle))
                    .position(c)
                    .animation(.easeOut(duration: 0.1), value: angle)
            }
        }
        .accessibilityLabel("Pointing \(Placement.name(for: angle))")
    }

    private func point(_ az: Double, _ r: Double, _ c: CGPoint) -> CGPoint {
        let a = az * .pi / 180
        return CGPoint(x: c.x + r * sin(a), y: c.y - r * cos(a))
    }
}
