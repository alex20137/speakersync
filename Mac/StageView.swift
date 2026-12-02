import SwiftUI

/// Top-down view of the virtual layout: where each speaker sits and how much it's delayed.
struct StageView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var meters: Meters

    private func anchor(_ role: SpeakerRole) -> CGPoint {
        switch role {
        case .left: CGPoint(x: 0.16, y: 0.26)
        case .center, .centerMono: CGPoint(x: 0.5, y: 0.17)
        case .right: CGPoint(x: 0.84, y: 0.26)
        case .surroundLeft: CGPoint(x: 0.1, y: 0.82)
        case .surroundRight: CGPoint(x: 0.9, y: 0.82)
        case .mono: CGPoint(x: 0.5, y: 0.45)
        }
    }

    private struct Placed: Identifiable {
        let device: AudioDeviceInfo
        let config: SpeakerConfig
        let point: CGPoint
        var id: String { device.uid }
    }

    private func placed(in size: CGSize) -> [Placed] {
        let active = model.activeDevices
        var byRole: [SpeakerRole: [AudioDeviceInfo]] = [:]
        for d in active { byRole[model.configs[d.uid]?.role ?? .mono, default: []].append(d) }
        var out: [Placed] = []
        for (role, list) in byRole {
            let a = anchor(role)
            for (i, d) in list.enumerated() {
                let shift = (Double(i) - Double(list.count - 1) / 2) * 130
                out.append(Placed(device: d, config: model.configs[d.uid] ?? SpeakerConfig(),
                                  point: CGPoint(x: a.x * size.width + shift, y: a.y * size.height)))
            }
        }
        return out
    }

    var body: some View {
        GeometryReader { g in
            let items = placed(in: g.size)
            let listener = CGPoint(x: g.size.width * 0.5, y: g.size.height * 0.72)
            ZStack {
                RoundedRectangle(cornerRadius: 18)
                    .fill(LinearGradient(colors: [Color.accentColor.opacity(0.10), Color.accentColor.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(.quaternary)

                // Sound paths
                ForEach(items) { p in
                    let level = Double(meters.slot[p.device.uid] ?? 0)
                    Path { path in
                        path.move(to: p.point)
                        path.addLine(to: listener)
                    }
                    .stroke(Color.accentColor.opacity(0.15 + min(0.7, level * 2)),
                            style: StrokeStyle(lineWidth: 2 + min(4, level * 10), dash: [6, 6]))
                }

                // Listener
                VStack(spacing: 4) {
                    Image(systemName: "person.fill")
                        .font(.system(size: 26))
                        .padding(12)
                        .background(Circle().fill(.background))
                        .overlay(Circle().strokeBorder(.tint, lineWidth: 2))
                    Text("You").font(.caption).foregroundStyle(.secondary)
                }
                .position(listener)

                ForEach(items) { p in
                    SpeakerNode(device: p.device, config: p.config,
                                level: meters.slot[p.device.uid] ?? 0,
                                measured: model.calibratedSet.contains(p.device.uid))
                        .position(p.point)
                }

                if items.isEmpty {
                    Text("Turn on speakers below to place them in the room.")
                        .foregroundStyle(.secondary)
                }

                VStack {
                    Spacer()
                    HStack {
                        Label(model.isCalibrated ? "Synced from measurement" : "Synced from reported latency — calibrate for accuracy",
                              systemImage: model.isCalibrated ? "checkmark.seal.fill" : "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(model.isCalibrated ? .green : .orange)
                        Spacer()
                        if let worst = items.map({ $0.config.alignMs + $0.config.trimMs }).max(), model.running {
                            Text("Total added latency ≈ \(Int(worst + (model.activeDevices.map(\.latencyMs).min() ?? 0))) ms")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }
}

struct SpeakerNode: View {
    let device: AudioDeviceInfo
    let config: SpeakerConfig
    let level: Float
    let measured: Bool

    var body: some View {
        VStack(spacing: 5) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12 + min(0.5, Double(level) * 1.5)))
                    .frame(width: 58, height: 58)
                    .scaleEffect(1 + min(0.25, CGFloat(level) * 0.6))
                    .animation(.easeOut(duration: 0.1), value: level)
                Circle()
                    .fill(.background)
                    .frame(width: 46, height: 46)
                    .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2))
                Image(systemName: device.symbol)
                    .font(.system(size: 20))
                    .foregroundStyle(config.muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            }
            Text(device.name)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: 130)
            HStack(spacing: 4) {
                Text(config.role.short)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                Text(String(format: "+%.0f ms", max(0, config.alignMs + config.trimMs)))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(measured ? .primary : .secondary)
            }
        }
    }
}
