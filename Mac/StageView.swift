import SwiftUI

/// Top-down 360° view of the room with a GPU-accelerated Live Sound-Field Radar.
/// Drag speakers around you to tell the upmixer where they are.
struct StageView: View {
    @EnvironmentObject var model: AppModel
    @State private var dragging: String?

    private func point(_ az: Double, _ r: Double, _ c: CGPoint) -> CGPoint {
        let a = az * .pi / 180
        return CGPoint(x: c.x + r * sin(a), y: c.y - r * cos(a))
    }

    private func angle(of p: CGPoint, from c: CGPoint) -> Double {
        var az = atan2(p.x - c.x, -(p.y - c.y)) * 180 / .pi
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
            let bypassed = model.bypassMode == .originalBuiltIn
            ZStack {
                RoundedRectangle(cornerRadius: 18)
                    .fill(LinearGradient(colors: [Color.accentColor.opacity(0.10), Color.accentColor.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                RoundedRectangle(cornerRadius: 18).strokeBorder(.quaternary)

                // Speaker ring & inner reference ring
                Circle()
                    .stroke(.quaternary, style: StrokeStyle(lineWidth: 1, dash: [4, 5]))
                    .frame(width: R * 2, height: R * 2)
                    .position(c)
                Circle()
                    .stroke(.quaternary.opacity(0.5), lineWidth: 0.75)
                    .frame(width: R * 1.1, height: R * 1.1)
                    .position(c)

                // GPU-accelerated Live Sound-Field Radar Canvas (36-bin polar lobe + ambience halo + sub pulse)
                LiveMeters { m in
                    // Read every value once, here: the lobe and the orbit dot are drawn from the same snapshot,
                    // so they can't point different ways.
                    let bins = m.radarDirect
                    let orbitAz = m.orbitAzimuth
                    Canvas { ctx, _ in
                        guard model.running && !bypassed else { return }

                        // 1. Audio-reactive purple ambience cloud
                        if surround && model.upmix.surroundLevel > 0.05 {
                            let ambStrength = max(0.05, Double(m.radarAmbience))
                            let ambRadius = R * (0.72 + 0.16 * ambStrength)
                            let ambRect = CGRect(x: c.x - ambRadius, y: c.y - ambRadius, width: ambRadius * 2, height: ambRadius * 2)
                            ctx.stroke(
                                Path(ellipseIn: ambRect),
                                with: .color(Color.purple.opacity(0.10 + 0.35 * ambStrength)),
                                style: StrokeStyle(lineWidth: 5 + 10 * ambStrength, dash: [3, 6])
                            )
                        }

                        // 2. Center sub-bass pulse ring
                        if m.radarSub > 0.01 {
                            let subR = R * (0.18 + 0.18 * Double(min(1, m.radarSub * 1.8)))
                            let subRect = CGRect(x: c.x - subR, y: c.y - subR, width: subR * 2, height: subR * 2)
                            ctx.fill(
                                Path(ellipseIn: subRect),
                                with: .color(Color.orange.opacity(0.12 + 0.28 * Double(min(1, m.radarSub * 1.5))))
                            )
                        }

                        // 3. 36-bin polar direct energy lobe
                        if bins.count == RenderState.radarBins, bins.contains(where: { $0 > 0.015 }) {
                            let minR = R * 0.20
                            let maxExtra = R * 0.62
                            var pts: [CGPoint] = []
                            pts.reserveCapacity(bins.count)
                            for i in 0..<bins.count {
                                // Smooth slight neighbor average for organic lobe silhouette
                                let prev = bins[(i - 1 + bins.count) % bins.count]
                                let cur = bins[i]
                                let next = bins[(i + 1) % bins.count]
                                let v = Double(min(1, 0.2 * prev + 0.6 * cur + 0.2 * next))
                                let az = Double(i) * (360.0 / Double(bins.count))
                                pts.append(point(az, minR + maxExtra * pow(v, 0.7), c))
                            }
                            var path = Path()
                            if let first = pts.first, let last = pts.last {
                                let mid0 = CGPoint(x: (last.x + first.x) / 2, y: (last.y + first.y) / 2)
                                path.move(to: mid0)
                                for i in 0..<pts.count {
                                    let next = pts[(i + 1) % pts.count]
                                    let mid = CGPoint(x: (pts[i].x + next.x) / 2, y: (pts[i].y + next.y) / 2)
                                    path.addQuadCurve(to: mid, control: pts[i])
                                }
                                path.closeSubpath()
                            }
                            ctx.fill(
                                path,
                                with: .radialGradient(
                                    Gradient(colors: [Color.accentColor.opacity(0.06), Color.cyan.opacity(0.32)]),
                                    center: c,
                                    startRadius: minR * 0.5,
                                    endRadius: R * 0.85
                                )
                            )
                            ctx.stroke(path, with: .color(Color.cyan.opacity(0.75)), lineWidth: 1.6)
                        }

                        // Orbit test sound: where the circling sound is now.
                        if let oa = orbitAz {
                            let p = point(oa, R * 0.66, c)
                            let dot = Path(ellipseIn: CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16))
                            var glow = ctx
                            glow.addFilter(.shadow(color: .orange, radius: 10))
                            glow.fill(dot, with: .color(.orange))
                        }

                        // 4. Discrete / Channel Walk active beam
                        if let walkAz = m.testChannelAzimuth {
                            let targetPt = m.testChannelIsLFE ? c : point(walkAz, R * 0.78, c)
                            if m.testChannelIsLFE {
                                let rr = R * 0.44
                                let rect = CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)
                                ctx.stroke(Path(ellipseIn: rect), with: .color(.orange), lineWidth: 3)
                            } else {
                                var beam = Path()
                                beam.move(to: c)
                                beam.addLine(to: targetPt)
                                ctx.stroke(
                                    beam,
                                    with: .color(m.testChannelIsOverhead ? .purple : .orange),
                                    style: StrokeStyle(lineWidth: 3, lineCap: .round)
                                )
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }

                // Front stage arc (where stereo sounds are placed)
                Path { p in
                    p.addArc(center: c, radius: R * 0.5,
                             startAngle: .degrees(-90 - W), endAngle: .degrees(-90 + W), clockwise: false)
                }
                .stroke(Color.accentColor.opacity(bypassed ? 0.18 : 0.42), style: StrokeStyle(lineWidth: 9, lineCap: .round))

                // Static ambience halo when stopped
                if !model.running && surround && model.upmix.surroundLevel > 0.05 {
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

                // Discrete 5.1/7.1/7.1.4 channel pips (when receiving discrete surround or running Channel Walk)
                if model.source.isSurround || model.source == .channelWalk {
                    let chans = model.surroundFormat.channels
                    LiveMeters { m in
                        if m.discrete || model.source == .channelWalk {
                            ForEach(chans.indices, id: \.self) { i in
                                let ch = chans[i]
                                let lvl = i < m.inChannels.count ? Double(m.inChannels[i]) : 0
                                let activeWalk = m.testChannelIndex == i
                                let rad = ch.kind == .lfe ? 0.0 : (ch.kind == .overhead ? R * 0.62 : R * 0.78)
                                let pos = ch.kind == .lfe ? CGPoint(x: c.x, y: c.y + 34) : point(ch.azimuth, rad, c)
                                Text(ch.name)
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(
                                        Capsule().fill(
                                            activeWalk
                                                ? (ch.kind == .overhead ? Color.purple : Color.orange)
                                                : (ch.kind == .overhead ? Color.purple : Color.cyan).opacity(0.15 + min(0.75, lvl * 2.2))
                                        )
                                    )
                                    .foregroundStyle(activeWalk || lvl > 0.05 ? .white : .secondary)
                                    .scaleEffect(activeWalk ? 1.25 : 1.0)
                                    .position(pos)
                            }
                        }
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
                                    delayMs: model.effectiveDelays()[d.uid] ?? max(0, cfg.alignMs + cfg.trimMs),
                                    level: m.slot[d.uid] ?? 0,
                                    measured: model.calibratedSet.contains(d.uid),
                                    isBass: model.bass.on && model.bassSpeakerUID == d.uid,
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
                        VStack(alignment: .leading, spacing: 4) {
                            LiveMeters { m in
                                let pill = stageModePill(discrete: m.discrete, surround: surround, bypassed: bypassed)
                                Label(pill.text, systemImage: pill.icon)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(pill.color.opacity(0.16)))
                                    .foregroundStyle(pill.color)
                            }
                            Text("Drag speakers to where they really are")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) {
                            Label(model.isCalibrated ? "Synced (measured)" : "Synced (estimated) — calibrate",
                                  systemImage: model.isCalibrated ? "checkmark.seal.fill" : "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(model.isCalibrated ? .green : .orange)
                            if model.running && !bypassed {
                                LiveMeters { m in
                                    if m.limiterGainReductionDB < -1.5 {
                                        Label(String(format: "Limiter %.1f dB", m.limiterGainReductionDB),
                                              systemImage: "exclamationmark.triangle.fill")
                                            .font(.caption2.monospacedDigit().weight(.semibold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                                            .foregroundStyle(.orange)
                                            .help("Headroom protection active — lowering a speaker's Level or Fine-tune Bass restores dynamic punch.")
                                    }
                                }
                            }
                        }
                    }
                    Spacer()
                    HStack(spacing: 14) {
                        legend(Color.cyan.opacity(0.7), "Sound-field radar")
                        if surround { legend(Color.purple.opacity(0.6), "Ambience") }
                        if model.bass.on { legend(Color.orange.opacity(0.7), "Sub bass") }
                        Spacer()
                        if model.source == .channelWalk {
                            LiveMeters { m in
                                let chans = model.surroundFormat.channels
                                if let idx = m.testChannelIndex, idx >= 0, idx < chans.count {
                                    Text("Channel Walk: \(chans[idx].name)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }
                .padding(12)
            }
            .coordinateSpace(name: "stage")
        }
    }

    private func stageModePill(discrete: Bool, surround: Bool, bypassed: Bool) -> (text: String, icon: String, color: Color) {
        if bypassed {
            return ("Original (A/B)", "arrow.uturn.backward.circle", .orange)
        }
        if model.source == .channelWalk {
            return ("Channel Walk · \(model.surroundFormat.rawValue)", "dot.radiowaves.left.and.right", .orange)
        }
        if model.source.isSurround && discrete && surround {
            return ("Dolby \(model.surroundFormat.rawValue)", "hifispeaker.2.fill", .green)
        }
        if surround {
            return ("3D · \(model.upmixPreset.label)", "dot.radiowaves.left.and.right", .accentColor)
        }
        return ("Stereo (clean)", "speaker.wave.2", .teal)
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
    let delayMs: Double
    let level: Float
    let measured: Bool
    var isBass = false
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
                    .overlay(Circle().strokeBorder(isBass ? Color.orange : Color.accentColor, lineWidth: highlighted ? 3 : 2))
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
                if isBass {
                    Text("SUB")
                        .font(.system(size: 8, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.25)))
                        .foregroundStyle(.orange)
                }
                Text(String(format: "+%.0f ms", delayMs))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(measured ? .primary : .secondary)
            }
        }
        .contentShape(Rectangle())
    }
}
