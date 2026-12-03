import SwiftUI

/// Top-down 360° view of the room. Drag speakers around you to tell the upmixer where they are.
struct StageView: View {
    @EnvironmentObject var model: AppModel
    @State private var dragging: String?

    private func point(_ az: Double, _ r: Double, _ c: CGPoint) -> CGPoint {
        let a = az * .pi / 180
        return CGPoint(x: c.x + r * sin(a), y: c.y - r * cos(a))
    }

    private func angle(of p: CGPoint, from c: CGPoint) -> Double {
        var az = atan2(p.x - c.x, -(p.y - c.y)) * 180 / .pi
        // Snap to presets, otherwise to 5°.
        if let preset = Placement.presets.first(where: { abs(Placement.normalize($0.azimuth - az)) < 5 }) {
            return preset.azimuth
        }
        az = (az / 5).rounded() * 5
        return Placement.normalize(az)
    }

    var body: some View {
        GeometryReader { g in
            let c = CGPoint(x: g.size.width / 2, y: g.size.height / 2 + 4)
            let R = max(60, min(g.size.width / 2 - 90, g.size.height / 2 - 62))
            let surround = model.upmix.mode == .surround
            let W = model.upmix.stageWidth
            ZStack {
                RoundedRectangle(cornerRadius: 18)
                    .fill(LinearGradient(colors: [Color.accentColor.opacity(0.10), Color.accentColor.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                RoundedRectangle(cornerRadius: 18).strokeBorder(.quaternary)

                // Speaker ring
                Circle()
                    .stroke(.quaternary, style: StrokeStyle(lineWidth: 1, dash: [4, 5]))
                    .frame(width: R * 2, height: R * 2)
                    .position(c)

                // Front stage arc (where stereo sounds are placed)
                Path { p in
                    p.addArc(center: c, radius: R * 0.5,
                             startAngle: .degrees(-90 - W), endAngle: .degrees(-90 + W), clockwise: false)
                }
                .stroke(Color.accentColor.opacity(0.45), style: StrokeStyle(lineWidth: 10, lineCap: .round))

                // Ambience halo when surround is on
                if surround && model.upmix.surroundLevel > 0.05 {
                    Circle()
                        .stroke(Color.purple.opacity(0.08 + 0.14 * model.upmix.surroundLevel / 1.5),
                                style: StrokeStyle(lineWidth: 6, dash: [2, 6]))
                        .frame(width: R * 1.64, height: R * 1.64)
                        .position(c)
                }

                Text("FRONT").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                    .position(x: c.x, y: c.y - R * 0.5 + 16)
                Text("BEHIND").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                    .position(x: c.x, y: c.y + R + 40)

                // Orbit test sound
                LiveMeters { m in
                    if let oa = m.orbitAzimuth {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 16, height: 16)
                            .shadow(color: .orange, radius: 10)
                            .position(point(oa, R * 0.66, c))
                    }
                }

                // Listener
                Image(systemName: "person.fill")
                    .font(.system(size: 22))
                    .padding(11)
                    .background(Circle().fill(.background))
                    .overlay(Circle().strokeBorder(.tint, lineWidth: 2))
                    .position(c)

                ForEach(model.activeDevices) { d in
                    let cfg = model.configs[d.uid] ?? SpeakerConfig()
                    let pos = point(cfg.azimuth, R, c)
                    // Stereo-pair drivers
                    if cfg.stereoPair && d.outputChannels >= 2 {
                        ForEach([-1.0, 1.0], id: \.self) { side in
                            Circle()
                                .fill(Color.accentColor.opacity(0.6))
                                .frame(width: 7, height: 7)
                                .position(point(cfg.azimuth + side * cfg.spread, R, c))
                        }
                    }
                    LiveMeters { m in
                        Path { p in
                            p.move(to: pos)
                            p.addLine(to: c)
                        }
                        .stroke(Color.accentColor.opacity(0.12 + min(0.6, Double(m.slot[d.uid] ?? 0) * 2)),
                                style: StrokeStyle(lineWidth: 2, dash: [5, 6]))
                    }

                    LiveMeters { m in
                        SpeakerNode(device: d, config: cfg,
                                    level: m.slot[d.uid] ?? 0,
                                    measured: model.calibratedSet.contains(d.uid),
                                    highlighted: dragging == d.uid)
                    }
                        .position(pos)
                        .gesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .named("stage"))
                                .onChanged { v in
                                    dragging = d.uid
                                    let az = angle(of: v.location, from: c)
                                    if model.configs[d.uid]?.azimuth != az { model.configs[d.uid]?.azimuth = az }
                                }
                                .onEnded { _ in dragging = nil }
                        )
                        .help("Drag around the circle to match where this speaker really is")
                }

                if model.activeDevices.isEmpty {
                    Text("Turn on speakers below, then drag them to where they sit around you.")
                        .foregroundStyle(.secondary)
                }

                VStack {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(surround ? "3D Surround" : "Stereo", systemImage: surround ? "dot.radiowaves.left.and.right" : "speaker.wave.2")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text("Drag speakers to where they really are")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Label(model.isCalibrated ? "Synced (measured)" : "Synced (estimated) — calibrate",
                              systemImage: model.isCalibrated ? "checkmark.seal.fill" : "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(model.isCalibrated ? .green : .orange)
                    }
                    Spacer()
                    HStack(spacing: 14) {
                        legend(Color.accentColor.opacity(0.6), "Front stage")
                        if surround { legend(Color.purple.opacity(0.5), "Ambience") }
                        Spacer()
                    }
                }
                .padding(12)
            }
            .coordinateSpace(name: "stage")
        }
    }
}

private func legend(_ color: Color, _ text: String) -> some View {
    HStack(spacing: 5) {
        Capsule().fill(color).frame(width: 14, height: 5)
        Text(text).font(.caption2).foregroundStyle(.secondary)
    }
}

struct SpeakerNode: View {
    let device: AudioDeviceInfo
    let config: SpeakerConfig
    let level: Float
    let measured: Bool
    var highlighted = false

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12 + min(0.5, Double(level) * 1.5)))
                    .frame(width: 54, height: 54)
                    .scaleEffect(1 + min(0.25, CGFloat(level) * 0.6))
                Circle()
                    .fill(.background)
                    .frame(width: 42, height: 42)
                    .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: highlighted ? 3 : 2))
                Image(systemName: device.symbol)
                    .font(.system(size: 18))
                    .foregroundStyle(config.muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            }
            Text(device.name)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: 120)
            HStack(spacing: 4) {
                Text(Placement.shortName(for: config.azimuth))
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                Text(String(format: "+%.0f ms", max(0, config.alignMs + config.trimMs)))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(measured ? .primary : .secondary)
            }
        }
        .contentShape(Rectangle())
    }
}
