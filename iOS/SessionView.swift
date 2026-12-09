import SwiftUI

/// Scoped 12 Hz meter observer so high-rate radar & level updates never redraw whole lists.
struct RemoteLiveMeters<Content: View>: View {
    @ObservedObject var meters: RemoteMeters
    @ViewBuilder let content: (MeterSnapshot?) -> Content
    var body: some View { content(meters.snapshot) }
}

struct RemoteLevelBar: View {
    var level: Float
    var body: some View {
        GeometryReader { g in
            let db = 20 * log10(max(Double(level), 1e-5))
            let frac = max(0, min(1, (db + 60) / 60))
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(db > -3 ? Color.red : (db > -12 ? Color.yellow : Color.green))
                    .frame(width: g.size.width * frac)
            }
        }
    }
}

/// 4-Tab AV Receiver Remote + Persistent Mini-Transport Bar.
struct SessionView: View {
    @EnvironmentObject var model: RemoteModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = 0
    @State private var finding = false
    @State private var checking = false

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                RoomTabView()
                    .navigationTitle(model.connectedName ?? "SpeakerSync")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { disconnectToolbar }
                    .safeAreaInset(edge: .bottom, spacing: 0) { miniTransport }
            }
            .tabItem { Label("Room", systemImage: "dot.radiowaves.left.and.right") }
            .tag(0)

            NavigationStack {
                SpeakersTabView()
                    .navigationTitle("Speakers")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { disconnectToolbar }
                    .safeAreaInset(edge: .bottom, spacing: 0) { miniTransport }
            }
            .tabItem { Label("Speakers", systemImage: "hifispeaker.2.fill") }
            .tag(1)

            NavigationStack {
                SoundTabView()
                    .navigationTitle("Sound & DSP")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { disconnectToolbar }
                    .safeAreaInset(edge: .bottom, spacing: 0) { miniTransport }
            }
            .tabItem { Label("Sound", systemImage: "slider.vertical.3") }
            .tag(2)

            NavigationStack {
                SetupTabView(finding: $finding, checking: $checking)
                    .navigationTitle("Setup & Test")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { disconnectToolbar }
                    .safeAreaInset(edge: .bottom, spacing: 0) { miniTransport }
            }
            .tabItem { Label("Setup", systemImage: "waveform.badge.mic") }
            .tag(3)
        }
        .sheet(isPresented: $finding) {
            FindPositionsView().environmentObject(model)
        }
        .sheet(isPresented: $checking) {
            SurroundCheckSheet().environmentObject(model)
        }
        .onChange(of: scenePhase) { _, phase in
            model.setMeterSubscription(phase == .active)
            if phase == .active { model.handleForeground() }
        }
        .disabled(model.reconnecting)
        .opacity(model.reconnecting ? 0.72 : 1.0)
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.reconnecting {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Reconnecting to \(model.connectedName ?? "Mac")…")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Button("Cancel") { model.disconnect() }
                        .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
                .overlay(Divider(), alignment: .bottom)
            }
        }
        .onAppear {
            model.setMeterSubscription(true)
        }
        .onDisappear {
            model.setMeterSubscription(false)
        }
    }

    @ViewBuilder
    private var miniTransport: some View {
        if let s = model.state {
            MiniTransportBar(state: s)
        }
    }

    @ToolbarContentBuilder
    private var disconnectToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("Disconnect") { model.disconnect() }
        }
    }
}

// MARK: - Persistent Mini-Transport Bar

private struct MiniTransportBar: View {
    @EnvironmentObject var model: RemoteModel
    let state: SessionState
    @State private var volumeDB: Double = -3
    @State private var editing = false

    private enum ABChoice: Hashable { case surround, stereo, original }

    private var abChoice: Binding<ABChoice> {
        Binding(
            get: {
                if state.bypassMode == .originalBuiltIn { return .original }
                return state.upmix.mode == .surround ? .surround : .stereo
            },
            set: { c in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                switch c {
                case .surround:
                    model.send(.setBypass(.normal))
                    var u = state.upmix; u.mode = .surround
                    model.send(.setUpmix(u))
                case .stereo:
                    model.send(.setBypass(.normal))
                    var u = state.upmix; u.mode = .stereo
                    model.send(.setUpmix(u))
                case .original:
                    model.send(.setBypass(.originalBuiltIn))
                }
            }
        )
    }

    var body: some View {
        let muted = state.masterMuted ?? false
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    model.send(.setRunning(!state.running))
                } label: {
                    Image(systemName: state.running ? "stop.fill" : "play.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(state.running ? Color.red : Color.accentColor))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.running ? state.sourceName : "Stopped")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(state.running ? "\(Int(state.sampleRate / 1000)) kHz · \(model.enabledSlots.count) spk" : "Tap play to start")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Picker("Mode", selection: abChoice) {
                    Text("3D").tag(ABChoice.surround)
                    Text("St").tag(ABChoice.stereo)
                    Text("Orig").tag(ABChoice.original)
                }
                .pickerStyle(.segmented)
                .frame(width: 148)
            }
            HStack(spacing: 8) {
                Button {
                    model.send(.setMasterMuted(!muted))
                } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(muted ? .red : .secondary)
                        .frame(width: 22)
                }
                Slider(value: $volumeDB, in: -40...12) { editing = $0 }
                    .disabled(muted)
                Text(muted ? "Mute" : String(format: "%+.0f dB", volumeDB))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) { Divider() }
        .onAppear { volumeDB = state.masterDB }
        .onChange(of: state.masterDB) { _, v in if !editing { volumeDB = v } }
        .onChange(of: volumeDB) { _, v in if editing { model.send(.setMaster(db: v)) } }
    }
}

// MARK: - Tab 1: Room (360° Interactive Radar Stage, Profiles, Source, Lip-Sync)

private struct RoomTabView: View {
    @EnvironmentObject var model: RemoteModel
    @State private var adjustMs: Double = 0
    @State private var editingLip = false

    var body: some View {
        List {
            if let s = model.state {
                if let prompt = s.resyncPrompt {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(prompt, systemImage: "arrow.triangle.2.circlepath.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.orange)
                            Button {
                                model.quickSync()
                            } label: {
                                Label("Quick Sync", systemImage: "bolt.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 4)
                    }
                }

                if let hfp = s.hfpMicWarning {
                    Section {
                        Label("Mac default input is \"\(hfp)\" (Bluetooth HFP mono risk). Switch Mac Sound › Input to MacBook Mic.",
                              systemImage: "mic.slash.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    RemoteStageView(state: s)
                        .frame(height: 290)
                        .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
                } footer: {
                    Text("Drag speakers on the map to match your room. Tap a speaker to chime it.")
                }

                if let profiles = s.profiles, !profiles.isEmpty {
                    Section("Room Profiles") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(profiles) { p in
                                    let active = s.activeProfileID == p.id
                                    Button {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        model.send(.selectProfile(p.id))
                                    } label: {
                                        Label(p.name, systemImage: p.icon)
                                            .font(.subheadline.weight(active ? .semibold : .regular))
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(Capsule().fill(active ? Color.accentColor : Color.secondary.opacity(0.14)))
                                            .foregroundStyle(active ? .white : .primary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section("Source & Surround Format") {
                    if let sources = s.availableSources, !sources.isEmpty {
                        Picker("Source", selection: Binding(
                            get: { s.sourceID ?? "system" },
                            set: { model.send(.setSource(id: $0)) }
                        )) {
                            ForEach(sources) { opt in
                                Text(opt.isPlaying ? "\(opt.label) ♪" : opt.label).tag(opt.id)
                            }
                        }
                    } else {
                        LabeledContent("Source", value: s.sourceName)
                    }
                    if let fmt = s.surroundFormatRaw {
                        Picker("Format", selection: Binding(
                            get: { fmt },
                            set: { model.send(.setSurroundFormat($0)) }
                        )) {
                            Text("5.1").tag("5.1")
                            Text("7.1").tag("7.1")
                            Text("7.1.4 Atmos").tag("7.1.4")
                        }
                        .pickerStyle(.segmented)
                    }
                    if s.sourceID == "file" {
                        Button {
                            model.send(.setFilePlaying(!(s.filePlaying ?? true)))
                        } label: {
                            Label((s.filePlaying ?? true) ? "Pause Audio File" : "Play Audio File",
                                  systemImage: (s.filePlaying ?? true) ? "pause.fill" : "play.fill")
                        }
                    }
                }

                Section("Video Lip-Sync") {
                    let lipOn = s.lipSyncOn ?? true
                    Toggle(isOn: Binding(
                        get: { lipOn },
                        set: { model.send(.setLipSync(on: $0, adjustMs: s.videoAdjustMs ?? 0)) }
                    )) {
                        Label("Video Lip-Sync", systemImage: "play.rectangle.on.rectangle")
                    }
                    if lipOn {
                        LabeledContent("Reported video delay",
                                       value: (s.videoDelayMs ?? 0) > 0 ? String(format: "%.0f ms", s.videoDelayMs ?? 0) : "—")
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Manual adjust")
                                Spacer()
                                Text(String(format: "%+.0f ms", adjustMs))
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            Slider(value: $adjustMs, in: -200...300, step: 5) { editingLip = $0 }
                        }
                        .onAppear { adjustMs = s.videoAdjustMs ?? 0 }
                        .onChange(of: s.videoAdjustMs ?? 0) { _, v in if !editingLip { adjustMs = v } }
                        .onChange(of: adjustMs) { _, v in
                            if editingLip { model.send(.setLipSync(on: lipOn, adjustMs: v)) }
                        }
                    }
                }
            }
        }
    }
}

/// Interactive 360° Room Stage & Live Sound-Field Radar for iPhone.
private struct RemoteStageView: View {
    @EnvironmentObject var model: RemoteModel
    let state: SessionState
    @State private var dragging: String?

    private func point(_ az: Double, _ r: Double, _ c: CGPoint) -> CGPoint {
        let a = az * .pi / 180
        return CGPoint(x: c.x + r * sin(a), y: c.y - r * cos(a))
    }

    private func angle(of p: CGPoint, from c: CGPoint) -> Double {
        var az = atan2(p.x - c.x, -(p.y - c.y)) * 180 / .pi
        if let preset = Placement.presets.first(where: { abs(Placement.normalize($0.azimuth - az)) < 6 }) {
            return preset.azimuth
        }
        az = (az / 5).rounded() * 5
        return Placement.normalize(az)
    }

    var body: some View {
        GeometryReader { g in
            let c = CGPoint(x: g.size.width / 2, y: g.size.height / 2 + 4)
            let R = max(55, min(g.size.width / 2 - 58, g.size.height / 2 - 44))
            let enabled = state.slots.filter(\.isEnabled)
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(LinearGradient(colors: [Color.accentColor.opacity(0.10), Color.accentColor.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))

                Circle()
                    .stroke(.quaternary, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .frame(width: R * 2, height: R * 2)
                    .position(c)

                // Live 12 Hz Radar Canvas
                RemoteLiveMeters(meters: model.meters) { snap in
                    Canvas { ctx, _ in
                        guard state.running, state.bypassMode != .originalBuiltIn, let snap else { return }
                        if let ambByte = snap.radarAmbience, state.upmix.mode == .surround {
                            let amb = Double(ambByte) / 255.0
                            let rad = R * (0.72 + 0.14 * amb)
                            ctx.stroke(
                                Path(ellipseIn: CGRect(x: c.x - rad, y: c.y - rad, width: rad * 2, height: rad * 2)),
                                with: .color(Color.purple.opacity(0.12 + 0.35 * amb)),
                                style: StrokeStyle(lineWidth: 4 + 8 * amb, dash: [3, 5])
                            )
                        }
                        if let subByte = snap.radarSub, subByte > 3 {
                            let sub = Double(subByte) / 255.0
                            let sr = R * (0.18 + 0.16 * sub)
                            ctx.fill(
                                Path(ellipseIn: CGRect(x: c.x - sr, y: c.y - sr, width: sr * 2, height: sr * 2)),
                                with: .color(Color.orange.opacity(0.16 + 0.25 * sub))
                            )
                        }
                        if let bins = snap.radarDirect, bins.count >= 36, bins.contains(where: { $0 > 4 }) {
                            let minR = R * 0.20, maxExtra = R * 0.60
                            var pts: [CGPoint] = []
                            for i in 0..<36 {
                                let v = Double(bins[i]) / 255.0
                                pts.append(point(Double(i) * 10.0, minR + maxExtra * pow(v, 0.7), c))
                            }
                            var path = Path()
                            let mid0 = CGPoint(x: (pts[35].x + pts[0].x) / 2, y: (pts[35].y + pts[0].y) / 2)
                            path.move(to: mid0)
                            for i in 0..<36 {
                                let next = pts[(i + 1) % 36]
                                path.addQuadCurve(to: CGPoint(x: (pts[i].x + next.x) / 2, y: (pts[i].y + next.y) / 2), control: pts[i])
                            }
                            path.closeSubpath()
                            ctx.fill(path, with: .color(Color.cyan.opacity(0.24)))
                            ctx.stroke(path, with: .color(Color.cyan.opacity(0.8)), lineWidth: 1.5)
                        }
                        if let walkAz = snap.testChannelAzimuth {
                            var beam = Path()
                            beam.move(to: c)
                            beam.addLine(to: point(Double(walkAz), R * 0.78, c))
                            ctx.stroke(beam, with: .color(.orange), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        }
                    }
                    .allowsHitTesting(false)
                }

                // Orbit indicator
                RemoteLiveMeters(meters: model.meters) { snap in
                    if let oa = snap?.orbitAzimuth {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 14, height: 14)
                            .position(point(Double(oa), R * 0.66, c))
                    }
                }

                Image(systemName: "person.fill")
                    .font(.system(size: 16))
                    .padding(8)
                    .background(Circle().fill(.background))
                    .overlay(Circle().strokeBorder(.tint, lineWidth: 1.5))
                    .position(c)

                ForEach(enabled) { slot in
                    let pos = point(slot.azimuth, R, c)
                    RemoteLiveMeters(meters: model.meters) { snap in
                        let lvl = snap?.slots[slot.id] ?? 0
                        VStack(spacing: 2) {
                            ZStack {
                                Circle()
                                    .fill(Color.accentColor.opacity(0.14 + min(0.45, Double(lvl) * 1.4)))
                                    .frame(width: 38, height: 38)
                                Circle()
                                    .fill(.background)
                                    .frame(width: 30, height: 30)
                                    .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: dragging == slot.id ? 2.5 : 1.5))
                                Image(systemName: slot.isBluetooth ? "hifispeaker.fill" : "laptopcomputer")
                                    .font(.system(size: 13))
                                    .foregroundStyle(slot.muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                            }
                            Text(Placement.shortName(for: slot.azimuth))
                                .font(.system(size: 9, weight: .bold))
                            Text(slot.name)
                                .font(.system(size: 9))
                                .lineLimit(1)
                                .frame(maxWidth: 74)
                        }
                    }
                    .position(pos)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        model.send(.identify(slotID: slot.id))
                    }
                    .gesture(
                        DragGesture(minimumDistance: 4, coordinateSpace: .named("ios-stage"))
                            .onChanged { v in
                                dragging = slot.id
                                model.send(.setAzimuth(slotID: slot.id, azimuth: angle(of: v.location, from: c)))
                            }
                            .onEnded { _ in dragging = nil }
                    )
                }

                VStack {
                    HStack {
                        Text(state.bypassMode == .originalBuiltIn ? "Original Bypass" : (state.upmix.mode == .surround ? "3D Radar" : "Stereo"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(state.calibrated ? "Synced" : "Uncalibrated")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(state.calibrated ? .green : .orange)
                    }
                    Spacer()
                }
                .padding(8)
            }
            .coordinateSpace(name: "ios-stage")
        }
    }
}

// MARK: - Tab 2: Speakers

private struct SpeakersTabView: View {
    @EnvironmentObject var model: RemoteModel

    var body: some View {
        List {
            if let s = model.state {
                Section {
                    ForEach(s.slots) { slot in
                        SlotRow(slot: slot)
                    }
                    if s.slots.isEmpty {
                        Text("No output devices found on your Mac.")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Toggle speakers on/off, adjust individual level and 250 Hz bass shelf, or nudge timing in 1 ms / 5 ms steps.")
                }
            }
        }
    }
}

struct SlotRow: View {
    @EnvironmentObject var model: RemoteModel
    let slot: SlotInfo
    @State private var gain: Double = 0
    @State private var bass: Double = 0
    @State private var editingGain = false
    @State private var editingBass = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { slot.isEnabled },
                    set: { model.send(.setSlotEnabled(slotID: slot.id, enabled: $0)) }
                ))
                .labelsHidden()
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(slot.name).font(.body.weight(.medium)).lineLimit(1)
                        if slot.isDetached {
                            Text("Reconnecting")
                                .font(.caption2.bold())
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.orange.opacity(0.2)))
                                .foregroundStyle(.orange)
                        }
                    }
                    Text("\(slot.positionName) · delay \(String(format: "%.1f", slot.totalDelayMs)) ms")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.send(.identify(slotID: slot.id))
                } label: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                }
                .buttonStyle(.borderless)
                .disabled(!slot.isEnabled)
                Button {
                    model.send(.setMuted(slotID: slot.id, muted: !slot.muted))
                } label: {
                    Image(systemName: slot.muted ? "speaker.slash.fill" : "speaker.wave.2")
                        .foregroundStyle(slot.muted ? .red : .accentColor)
                }
                .buttonStyle(.borderless)
                .disabled(!slot.isEnabled)
            }

            if slot.isEnabled {
                RemoteLiveMeters(meters: model.meters) { snap in
                    RemoteLevelBar(level: snap?.slots[slot.id] ?? 0)
                        .frame(height: 5)
                }
                HStack {
                    Text("Level").font(.caption).foregroundStyle(.secondary).frame(width: 44, alignment: .leading)
                    Slider(value: $gain, in: -24...6, step: 0.5) { editingGain = $0 }
                    Text(String(format: "%+.1f dB", gain)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 54, alignment: .trailing)
                }
                HStack {
                    Text("Bass").font(.caption).foregroundStyle(.secondary).frame(width: 44, alignment: .leading)
                    Slider(value: $bass, in: -12...12, step: 0.5) { editingBass = $0 }
                    Text(String(format: "%+.1f dB", bass)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 54, alignment: .trailing)
                }
                HStack {
                    Text("Nudge").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("−5") { sendTrim(slot.trimMs - 5) }.buttonStyle(.bordered).controlSize(.mini)
                    Button("−1") { sendTrim(slot.trimMs - 1) }.buttonStyle(.bordered).controlSize(.mini)
                    Text(String(format: "%+.0f ms", slot.trimMs))
                        .font(.caption.monospacedDigit())
                        .frame(width: 52, alignment: .center)
                    Button("+1") { sendTrim(slot.trimMs + 1) }.buttonStyle(.bordered).controlSize(.mini)
                    Button("+5") { sendTrim(slot.trimMs + 5) }.buttonStyle(.bordered).controlSize(.mini)
                }
            }
        }
        .padding(.vertical, 4)
        .onAppear {
            gain = slot.gainDB
            bass = slot.bassDB ?? 0
        }
        .onChange(of: slot.gainDB) { _, v in if !editingGain { gain = v } }
        .onChange(of: slot.bassDB ?? 0) { _, v in if !editingBass { bass = v } }
        .onChange(of: gain) { _, v in if editingGain { model.send(.setGain(slotID: slot.id, gainDB: v)) } }
        .onChange(of: bass) { _, v in if editingBass { model.send(.setSlotBass(slotID: slot.id, bassDB: v)) } }
    }

    private func sendTrim(_ val: Double) {
        let clamped = max(-400, min(400, val))
        if clamped == 0 { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
        model.send(.setTrim(slotID: slot.id, trimMs: clamped))
    }
}

// MARK: - Tab 3: Sound & DSP (Sound Field, Bass, Room EQ Chart, 10-Band EQ)

private struct SoundTabView: View {
    @EnvironmentObject var model: RemoteModel
    @State private var showEQBands = false

    var body: some View {
        List {
            if let s = model.state {
                Section("Sound Field") {
                    SoundFieldControls(upmix: s.upmix, preset: s.upmixPreset ?? .balanced, bassOn: s.bass?.on ?? false)
                }

                if let bass = s.bass {
                    Section("Bass Speaker") {
                        RemoteBassControls(bass: bass, slots: s.slots.filter(\.isEnabled))
                    }
                }

                if let tone = s.tone {
                    Section("Room EQ (Calibration)") {
                        Toggle("Room EQ active", isOn: Binding(
                            get: { tone.on },
                            set: { var t = tone; t.on = $0; model.send(.setTone(t)) }
                        ))
                        if tone.on {
                            Picker("Target curve", selection: Binding(
                                get: { tone.targetCurve },
                                set: { var t = tone; t.targetCurve = $0; model.send(.setTone(t)) }
                            )) {
                                ForEach(TargetCurve.allCases) { t in Text(t.label).tag(t) }
                            }
                            .pickerStyle(.segmented)
                        }
                        let series = buildFrequencySeries(state: s)
                        if !series.isEmpty {
                            FrequencyChartView(
                                series: series,
                                targetDB: tone.targetCurve == .harman ? ToneMatch.harmanTarget().map { Optional($0) }
                                    : (tone.targetCurve == .flat ? Array(repeating: 0.0, count: ToneMatch.analysisBands.count) : nil),
                                targetLabel: tone.targetCurve.label,
                                crossoverHz: (s.bass?.on == true) ? s.bass?.crossoverHz : nil,
                                eqEnabled: tone.on,
                                height: 190
                            )
                            .padding(.vertical, 6)
                        }
                        if s.slots.contains(where: { $0.toneDB != nil || $0.toneFilters != nil }) {
                            Button("Reset Room EQ", role: .destructive) {
                                model.send(.resetTone)
                            }
                        }
                    }
                }

                if let eq = s.eq {
                    Section("10-Band Equalizer") {
                        RemoteEQControls(eq: eq, expanded: $showEQBands)
                    }
                }

                if let al = s.autoLevel {
                    Section {
                        Toggle(isOn: Binding(
                            get: { al.on },
                            set: { var next = al; next.on = $0; model.setAutoLevel(next) }
                        )) {
                            HStack {
                                Text("Auto-level songs")
                                Spacer()
                                if al.on && s.running {
                                    RemoteLiveMeters(meters: model.meters) { snap in
                                        if let db = snap?.autoLevelGainDB {
                                            let lufsStr = snap?.autoLevelLUFS.map { $0 > -65 ? String(format: "%.0f LUFS · ", $0) : "" } ?? ""
                                            Text("\(lufsStr)\(String(format: "%+.1f dB", db))")
                                                .font(.caption.monospacedDigit())
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                        if al.on {
                            Picker("Target loudness", selection: Binding(
                                get: { al.targetLUFS },
                                set: { var next = al; next.targetLUFS = $0; model.setAutoLevel(next) }
                            )) {
                                Text("Dynamic −18").tag(-18.0)
                                Text("Balanced −16").tag(-16.0)
                                Text("Loud −14").tag(-14.0)
                            }
                            .pickerStyle(.segmented)
                        }
                    } header: {
                        Text("Loudness Normalization")
                    } footer: {
                        Text("Matches volume across songs using LUFS loudness without squashing dynamics.")
                    }
                }

                if s.running {
                    RemoteLiveMeters(meters: model.meters) { snap in
                        if let gr = snap?.limiterGainReductionDB, gr < -1.5 {
                            Section {
                                Label(String(format: "Limiter %.1f dB — lower a speaker's Level or Bass to restore punch.", gr),
                                      systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
            }
        }
    }

    private func buildFrequencySeries(state: SessionState) -> [FrequencyCurveSeries] {
        state.slots.filter(\.isEnabled).compactMap { slot in
            guard let resp = slot.responseDB else { return nil }
            let delta: [Double]? = slot.toneFilters.map { filters in
                ToneMatch.analysisBands.map { f in ToneMatch.responseDB(filters: filters, at: f, sampleRate: state.sampleRate) }
            }
            return FrequencyCurveSeries(
                id: slot.id,
                name: slot.name,
                frequencies: ToneMatch.analysisBands,
                measuredDB: resp,
                graphicGainsDB: slot.toneDB,
                eqDeltaDB: delta,
                sampleRate: state.sampleRate
            )
        }
    }
}

struct SoundFieldControls: View {
    @EnvironmentObject var model: RemoteModel
    let upmix: UpmixSettings
    let preset: UpmixPreset
    let bassOn: Bool
    @State private var local = UpmixSettings()
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Mode", selection: Binding(get: { local.mode }, set: { local.mode = $0; push() })) {
                ForEach(UpmixMode.allCases) { m in Text(m.label).tag(m) }
            }
            .pickerStyle(.segmented)
            if local.mode == .surround {
                Picker("Voicing", selection: Binding(
                    get: { preset },
                    set: { model.send(.setUpmixPreset($0)) }
                )) {
                    ForEach(UpmixPreset.allCases) { p in Text(p.label).tag(p) }
                }
                .pickerStyle(.segmented)
                row("Stage width", "\(Int(local.stageWidth))°", value: \.stageWidth, range: 20...150)
                row("Surround", "\(Int(local.surroundLevel * 100))%", value: \.surroundLevel, range: 0...2.0)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Vocal clarity")
                        Spacer()
                        let vb = local.vocalBoostDB ?? 0
                        Text(vb < 0.05 ? "Off" : String(format: "+%.1f dB", vb))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: Binding(
                        get: { local.vocalBoostDB ?? 0 },
                        set: { local.vocalBoostDB = $0 < 0.05 ? nil : ($0 * 2).rounded() / 2; push() }
                    ), in: 0...6, step: 0.5) { editing = $0 }
                }
                row("Rear steering", "\(Int(local.rearSteering * 100))%", value: \.rearSteering, range: 0...1)
                row("Rear delay", "\(Int(local.rearDelayMs)) ms", value: \.rearDelayMs, range: 0...30)
            }
            if !bassOn {
                Toggle("Bass to all speakers", isOn: Binding(get: { local.bassToAll }, set: { local.bassToAll = $0; push() }))
            }
        }
        .padding(.vertical, 4)
        .onAppear { local = upmix }
        .onChange(of: upmix) { _, v in if !editing { local = v } }
    }

    private func push() { model.send(.setUpmix(local)) }

    private func row(_ title: String, _ text: String, value: WritableKeyPath<UpmixSettings, Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(text).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { local[keyPath: value] }, set: { local[keyPath: value] = $0; push() }),
                   in: range) { editing = $0 }
        }
    }
}

private struct RemoteBassControls: View {
    @EnvironmentObject var model: RemoteModel
    let bass: BassSettings
    let slots: [SlotInfo]
    @State private var local = BassSettings()
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Bass speaker", isOn: Binding(get: { local.on }, set: { local.on = $0; push() }))
            if local.on {
                Picker("Plays the bass", selection: Binding(
                    get: { local.speakerUID ?? "" },
                    set: { local.speakerUID = $0.isEmpty ? nil : $0; push() }
                )) {
                    Text("Automatic").tag("")
                    ForEach(slots) { s in Text(s.name).tag(s.id) }
                }
                sliderRow("Crossover", "\(Int(local.crossoverHz)) Hz", value: \.crossoverHz, range: 60...140, step: 5)
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Auto low cut", isOn: Binding(
                        get: { local.subsonicHz == nil },
                        set: { local.subsonicHz = $0 ? nil : 58; push() }
                    ))
                    if let subHz = local.subsonicHz {
                        HStack {
                            Text("Low cut")
                            Spacer()
                            Text("\(Int(subHz)) Hz").monospacedDigit().foregroundStyle(.secondary)
                        }
                        Slider(value: Binding(
                            get: { local.subsonicHz ?? 58 },
                            set: { local.subsonicHz = $0.rounded(); push() }
                        ), in: 40...75, step: 1) { editing = $0 }
                    }
                }
                sliderRow("Sub power", String(format: "%+.1f dB", local.levelDB), value: \.levelDB, range: -24...24, step: 0.5)
                sliderRow("Front punch (MaxxBass)", "\(Int(local.virtualBass * 100))%", value: \.virtualBass, range: 0...1, step: 0.05)
                Toggle("Keep front bass (Sub assist)", isOn: Binding(get: { local.keepFrontBass }, set: { local.keepFrontBass = $0; push() }))
                Toggle("LR8 steep crossover (48 dB/oct)", isOn: Binding(get: { local.steepCrossover }, set: { local.steepCrossover = $0; push() }))
                Toggle("Dynamic loudness (DynEQ)", isOn: Binding(get: { local.dynEQ }, set: { local.dynEQ = $0; push() }))
                Toggle("Subwoofer only (isolated bass)", isOn: Binding(get: { local.subOnly }, set: { local.subOnly = $0; push() }))
                Toggle("Invert bass polarity (180°)", isOn: Binding(get: { local.polarityInverted }, set: { local.polarityInverted = $0; push() }))
                sliderRow("Bass phase align", String(format: "%+.2f ms", local.phaseDelayMs), value: \.phaseDelayMs, range: -6.25...6.25, step: 0.25)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Bass pop protection")
                    Picker("Bass pop protection", selection: Binding(
                        get: { local.protection },
                        set: { local.protection = $0; push() }
                    )) {
                        ForEach(BassProtection.allCases) { p in Text(p.label).tag(p) }
                    }
                    .pickerStyle(.segmented)
                }
                if local.protection != .off {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Auto bass limit", isOn: Binding(
                            get: { local.ceilingDB == nil },
                            set: { local.ceilingDB = $0 ? nil : -20; push() }
                        ))
                        if let ceilDB = local.ceilingDB {
                            HStack {
                                Text("Bass limit")
                                Spacer()
                                Text(String(format: "%.0f dBFS", ceilDB)).monospacedDigit().foregroundStyle(.secondary)
                            }
                            Slider(value: Binding(
                                get: { local.ceilingDB ?? -20 },
                                set: { local.ceilingDB = $0.rounded(); push() }
                            ), in: -30...(-1), step: 1) { editing = $0 }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .onAppear { local = bass }
        .onChange(of: bass) { _, v in if !editing { local = v } }
    }

    private func push() { model.send(.setBass(local)) }

    private func sliderRow(_ title: String, _ text: String, value: WritableKeyPath<BassSettings, Double>, range: ClosedRange<Double>, step: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(text).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { local[keyPath: value] }, set: { local[keyPath: value] = $0; push() }),
                   in: range, step: step) { editing = $0 }
        }
    }
}

private struct RemoteEQControls: View {
    @EnvironmentObject var model: RemoteModel
    let eq: EQSettings
    @Binding var expanded: Bool
    @State private var local = EQSettings()
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Equalizer", isOn: Binding(get: { local.on }, set: { local.on = $0; push() }))
            if local.on {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(EQSettings.presets) { p in
                            let active = local.preset == p.name
                            Button(p.name) {
                                local.apply(p)
                                push()
                            }
                            .font(.caption.weight(active ? .semibold : .regular))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Capsule().fill(active ? Color.accentColor : Color.secondary.opacity(0.14)))
                            .foregroundStyle(active ? .white : .primary)
                            .buttonStyle(.plain)
                        }
                    }
                }
                DisclosureGroup("Band sliders (\(local.preset))", isExpanded: $expanded) {
                    VStack(spacing: 8) {
                        bandRow(title: "Preamp", value: Binding(
                            get: { local.preampDB },
                            set: { local.preampDB = $0; local.preset = "Custom"; push() }
                        ))
                        ForEach(0..<EQSettings.bands.count, id: \.self) { i in
                            bandRow(title: EQSettings.bandNames[i] + " Hz", value: Binding(
                                get: { i < local.gainsDB.count ? local.gainsDB[i] : 0 },
                                set: {
                                    if i < local.gainsDB.count {
                                        local.gainsDB[i] = $0
                                        local.preset = "Custom"
                                        push()
                                    }
                                }
                            ))
                        }
                    }
                    .padding(.top, 6)
                }
            }
        }
        .padding(.vertical, 4)
        .onAppear { local = eq }
        .onChange(of: eq) { _, v in if !editing { local = v } }
    }

    private func push() { model.send(.setEQ(local)) }

    private func bandRow(title: String, value: Binding<Double>) -> some View {
        HStack {
            Text(title).font(.caption).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
            Slider(value: value, in: -12...12, step: 0.5) { editing = $0 }
            Text(String(format: "%+.1f", value.wrappedValue)).font(.caption.monospacedDigit()).frame(width: 38, alignment: .trailing)
        }
    }
}

// MARK: - Tab 4: Setup & Built-in Test Suite

private struct SetupTabView: View {
    @EnvironmentObject var model: RemoteModel
    @Binding var finding: Bool
    @Binding var checking: Bool

    var body: some View {
        List {
            Section {
                CalibrateCard()
            } footer: {
                Text("Sit where you listen, hold the iPhone upright pointing at the ceiling at ear height, and keep the room quiet. Measures Farina ESS impulse responses, Schroeder Room EQ, bass crossover, and full-band K-weighted loudness.")
            }

            if let st = model.state, model.enabledSlots.count >= 2 {
                Section("Guided Tools") {
                    Button {
                        finding = true
                    } label: {
                        Label("Find speaker positions", systemImage: "scope")
                    }
                    .disabled(!st.running)

                    Button {
                        checking = true
                    } label: {
                        Label("Surround check (trim levels by ear)", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .disabled(!st.running)
                }

                Section("Built-In Receiver Test Suite") {
                    Picker("Test sound", selection: Binding(
                        get: { st.testSoundBirds ?? false },
                        set: { model.send(.setTestSoundBirds($0)) }
                    )) {
                        Text("Chimes").tag(false)
                        Text("Birdsong").tag(true)
                    }
                    .pickerStyle(.segmented)
                    let walkActive: Bool = {
                        if case .channelWalk = st.activeTest { return true }
                        return false
                    }()
                    Toggle(isOn: Binding(
                        get: { walkActive },
                        set: { model.send(.setTestMode($0 ? .channelWalk(formatRaw: st.surroundFormatRaw ?? "7.1.4") : .none)) }
                    )) {
                        Label("Channel Walk (\(st.surroundFormatRaw ?? "7.1.4"))", systemImage: "hifispeaker.2.fill")
                    }
                    Toggle(isOn: Binding(
                        get: { st.orbitTest },
                        set: { model.send(.setTestMode($0 ? .orbit : .none)) }
                    )) {
                        Label("Circling 360° test sound", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }

            if !model.lastResult.isEmpty {
                Section("Measured at your seat") {
                    ForEach(model.lastResult) { m in
                        HStack {
                            Image(systemName: m.statusSymbol)
                                .foregroundStyle(!m.ok ? .red : m.driftMsPerSec != nil ? .yellow : .green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.name).lineLimit(1)
                                if let thd = m.thdBassPct {
                                    Text(String(format: "SNR %.0f dB · Bass THD %.1f%%", m.snrDB, thd))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(String(format: "+%.1f ms", m.offsetMs)).monospacedDigit()
                                if let trim = model.state?.slots.first(where: { $0.id == m.id })?.gainDB {
                                    Text(String(format: "Trim %+.1f dB · raw %.1f dB", trim, m.levelDB))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                } else {
                                    Text(String(format: "Measured %.1f dB", m.levelDB))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

struct CalibrateCard: View {
    @EnvironmentObject var model: RemoteModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 30))
                    .foregroundStyle(tint)
                    .frame(width: 40)
                    .symbolEffect(.pulse, isActive: model.calib.busy)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if case .recording(let start, let duration) = model.calib {
                TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
                    ProgressView(value: min(1, ctx.date.timeIntervalSince(start) / max(0.1, duration)))
                        .tint(.red)
                }
            }
            Button {
                model.calibrate(verify: false)
            } label: {
                Text("Full Calibrate")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.calib.busy)

            HStack(spacing: 10) {
                Button {
                    model.calibrate(verify: true)
                } label: {
                    Text("Verify sync")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.calib.busy || model.state?.calibrated != true)

                Button {
                    model.quickSync()
                } label: {
                    Label("Quick Sync", systemImage: "bolt.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.calib.busy || model.state?.running != true)
            }

            if model.state?.calibrated == true {
                let seats = model.state?.seatCount ?? 1
                Button {
                    model.addSeat()
                } label: {
                    Label(seats >= 2 ? "Add seat (\(seats) averaged)" : "Add another seat",
                          systemImage: "person.2.wave.2")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.calib.busy || model.state?.running != true)
            }
        }
        .padding(.vertical, 6)
    }

    private var icon: String {
        switch model.calib {
        case .idle: model.state?.calibrated == true ? "checkmark.seal.fill" : "waveform.badge.mic"
        case .requesting, .sent: "antenna.radiowaves.left.and.right"
        case .recording: "mic.fill"
        case .analyzing: "waveform.path.ecg"
        case .applied: "checkmark.seal.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch model.calib {
        case .recording: .red
        case .applied: .green
        case .failed: .orange
        case .idle: model.state?.calibrated == true ? .green : .accentColor
        default: .accentColor
        }
    }

    private var title: String {
        switch model.calib {
        case .idle: model.state?.calibrated == true ? "Speakers are synced" : "Not calibrated yet"
        case .requesting: "Asking the Mac…"
        case .recording: "Listening — stay quiet"
        case .analyzing: "Analyzing RIR & Room EQ…"
        case .sent: "Applying on the Mac…"
        case .applied: "Synced!"
        case .failed: "Calibration failed"
        }
    }

    private var subtitle: String {
        switch model.calib {
        case .idle: model.state?.calibrated == true ? "Run Quick Sync (timing only, no sweeps) after a Bluetooth reconnect." : "Takes ~18 s (warm chirps & gentle sweeps)."
        case .requesting: "Starting the microphone."
        case .recording: "Playing soft chirps and sweeps in turn."
        case .analyzing: "Extracting impulse response and room modes."
        case .sent: "Sending delays and curves to your Mac."
        case .applied: "Timing, Room EQ, and post-EQ loudness applied."
        case .failed(let msg): msg
        }
    }
}

/// Receiver-style surround check from the listening seat: gentle chimes or birdsong visit each speaker in turn.
struct SurroundCheckSheet: View {
    @EnvironmentObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @State private var current = 0
    @State private var hold = false
    @State private var timer: Timer?

    private var slots: [SlotInfo] { model.enabledSlots }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Sound", selection: Binding(
                        get: { model.state?.testSoundBirds ?? false },
                        set: { model.send(.setTestSoundBirds($0)) }
                    )) {
                        Text("Chimes").tag(false)
                        Text("Birdsong").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    ForEach(Array(slots.enumerated()), id: \.element.id) { i, slot in
                        HStack(spacing: 12) {
                            Image(systemName: i == current ? "speaker.wave.3.fill" : "speaker.fill")
                                .foregroundStyle(i == current ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(slot.name).fontWeight(i == current ? .semibold : .regular).lineLimit(1)
                                Text(slot.positionName).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { setGain(slot, slot.gainDB - 0.5) } label: { Image(systemName: "minus.circle.fill") }
                                .buttonStyle(.borderless)
                            Text(String(format: "%+.1f", slot.gainDB))
                                .monospacedDigit()
                                .frame(width: 44)
                            Button { setGain(slot, slot.gainDB + 0.5) } label: { Image(systemName: "plus.circle.fill") }
                                .buttonStyle(.borderless)
                        }
                        .font(.title3)
                        .contentShape(Rectangle())
                        .onTapGesture { play(i) }
                    }
                } footer: {
                    Text("Each speaker plays gentle chimes or birdsong in turn. They should sound equally loud and come from where they are. Tap a speaker to jump to it.")
                }
                Section {
                    Toggle("Stay on this speaker", isOn: $hold)
                }
            }
            .navigationTitle("Surround check")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            play(0)
            let remote = model
            timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                Task { @MainActor in advance(remote) }
            }
        }
        .onDisappear {
            timer?.invalidate()
            model.send(.identify(slotID: ""))
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func advance(_ remote: RemoteModel) {
        let s = remote.enabledSlots
        guard !s.isEmpty else { return }
        if !hold { current = (current + 1) % s.count }
        remote.send(.identify(slotID: s[min(current, s.count - 1)].id))
    }

    private func play(_ i: Int) {
        guard i < slots.count else { return }
        current = i
        model.send(.identify(slotID: slots[i].id))
        timer?.fireDate = Date().addingTimeInterval(2.0)
    }

    private func setGain(_ slot: SlotInfo, _ db: Double) {
        model.send(.setGain(slotID: slot.id, gainDB: max(-30, min(6, db))))
    }
}
