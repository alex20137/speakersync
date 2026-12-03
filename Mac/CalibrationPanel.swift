import SwiftUI

struct CalibrationPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var showCheck = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Sync & Calibration").font(.title3.weight(.semibold))

            Text("Bluetooth speakers lag by 100–300 ms. SpeakerSync delays the faster speakers so everything lands at your ears together — the slowest speaker sets the pace.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            phase

            // iPhone
            GroupBox {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "iphone.radiowaves.left.and.right")
                        .font(.title2)
                        .foregroundStyle(model.phones.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    VStack(alignment: .leading, spacing: 4) {
                        if model.phones.isEmpty {
                            Text("No iPhone connected").font(.headline)
                            Text("Open SpeakerSync Remote on your iPhone (same Wi-Fi), sit where you listen, and tap Calibrate. Best accuracy.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text(model.phones.joined(separator: ", ")).font(.headline)
                            Text("Connected — calibrate from the phone at your listening spot.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            // Mac mic
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Or use this Mac's microphone").font(.headline)
                    Text("Put the Mac roughly where you sit. Plays a few chirps and one sweep on each speaker, one at a time, at your volume.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button {
                            model.beginCalibration(verify: false, phone: nil)
                        } label: {
                            Label("Calibrate", systemImage: "waveform.badge.mic")
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Verify sync") {
                            model.beginCalibration(verify: true, phone: nil)
                        }
                        .help("Plays chirps with the current delays applied and fine-tunes what's left")
                        .disabled(!model.isCalibrated)
                    }
                    .disabled(busy || model.activeDevices.isEmpty)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Calibrating also sets").font(.subheadline.weight(.semibold))
                Toggle("Loudness, so all speakers are equally loud (iPhone only)", isOn: $model.matchLevels)
                    .help("Turns louder speakers down (max 10 dB) so all of them reach you at the same level. Only used when calibrating from your seat with the iPhone: the Mac's mic sits next to its own speakers.")
                Toggle("Tone, so the speakers sound alike", isOn: $model.tone.on)
                    .help("Measures each speaker's bass, mids and treble with a sweep and EQs them towards the group's average sound. Cuts up to 9 dB, boosts up to 4 dB, never boosts what a speaker can't play. Best from your seat with the iPhone.")
                Toggle("Bass speaker crossover and level", isOn: $model.tone.autoBass)
                    .help("Sets the crossover just above where the smallest speaker runs out of bass, and the bass level so the bass speaker's low end matches the rest.")
                    .disabled(!model.bass.on)
            }

            if !model.lastMeasurements.isEmpty {
                results
            }

            ToneSummary()

            HStack {
                Button {
                    showCheck = true
                } label: {
                    Label("Surround check", systemImage: "dot.radiowaves.left.and.right")
                }
                .disabled(!model.running || model.activeDevices.count < 2 || busy)
                Text("Test noise goes around you, one speaker at a time. Trim levels by ear.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .sheet(isPresented: $showCheck) {
                SurroundCheckView().environmentObject(model)
            }

            Divider()

            VideoSyncControls()

            Divider()

            SurroundControls()

            Divider()

            BassControls()

            Divider()

            EqualizerControls()

            Divider()

            Picker("Clock", selection: Binding(get: { model.clockUID ?? "" }, set: { model.clockUID = $0.isEmpty ? nil : $0 })) {
                Text("Automatic (built-in)").tag("")
                ForEach(model.activeDevices.filter { !$0.isBluetooth }) { d in Text(d.name).tag(d.uid) }
            }
            .help("The device whose clock the others follow (with drift correction)")

            Button("Reset delays to reported latencies") {
                model.applyLatencyEstimate()
            }
            .disabled(model.activeDevices.isEmpty)
        }
    }

    private var busy: Bool {
        switch model.calibPhase {
        case .waitingForPhone, .recording, .analyzing: true
        default: false
        }
    }

    @ViewBuilder
    private var phase: some View {
        switch model.calibPhase {
        case .idle:
            EmptyView()
        case .waitingForPhone:
            Label("Waiting for iPhone to start recording…", systemImage: "iphone")
                .foregroundStyle(.secondary)
        case .recording(let start, let duration, let viaPhone):
            TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
                VStack(alignment: .leading, spacing: 6) {
                    Label(viaPhone ? "Recording on iPhone — stay quiet" : "Listening — stay quiet",
                          systemImage: "mic.fill")
                        .foregroundStyle(.red)
                    ProgressView(value: min(1, ctx.date.timeIntervalSince(start) / duration))
                }
            }
        case .analyzing:
            HStack { ProgressView().controlSize(.small); Text("Analyzing…") }
        case .done:
            VStack(alignment: .leading, spacing: 4) {
                Label("Calibrated — speakers aligned", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if let s = model.lastSetupSummary {
                    Text(s).font(.caption).foregroundStyle(.secondary)
                }
            }
        case .failed(let msg):
            VStack(alignment: .leading, spacing: 6) {
                Label(msg, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if model.privacyHint == .microphone {
                    Button("Open Microphone settings") { model.openPrivacySettings(.microphone) }
                }
            }
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Last measurement").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                GridRow {
                    Text("Speaker"); Text("Arrives"); Text("Level"); Text("")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                ForEach(model.lastMeasurements) { m in
                    GridRow {
                        Text(m.name).lineLimit(1)
                        Text(String(format: "+%.1f ms", m.offsetMs)).monospacedDigit()
                        Text(String(format: "%.1f dB", m.levelDB)).monospacedDigit()
                        Image(systemName: m.statusSymbol)
                            .foregroundStyle(!m.ok ? .red : m.driftMsPerSec != nil ? .yellow : .green)
                            .help(m.driftNote ?? String(format: "SNR %.0f dB, spread %.1f ms", m.snrDB, m.jitterMs))
                    }
                    .font(.callout)
                }
            }
            ForEach(model.lastMeasurements.compactMap(\.driftNote), id: \.self) { note in
                Label(note, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Receiver-style sound field controls.
struct SurroundControls: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.source.isSurround {
                SurroundInputPanel()
                Divider()
            }
            Text("Sound field").font(.headline)
            Picker("Mode", selection: $model.upmix.mode) {
                ForEach(UpmixMode.allCases) { m in Text(m.label).tag(m) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(model.upmix.mode == .surround
                 ? "Each sound is placed where it sits in the mix, and room ambience wraps around you — like a receiver's upmixer."
                 : "Left-side speakers play L, right-side play R, a centered pair (MacBook) plays L/R. No processing — cleanest sound.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            slider("Stage width", value: $model.upmix.stageWidth, range: 20...150,
                   text: "\(Int(model.upmix.stageWidth))°",
                   help: "Where hard-left/right sounds land. Past 90° the stage wraps around you (\"panorama\").")

            if model.upmix.mode == .surround {
                slider("Surround level", value: $model.upmix.surroundLevel, range: 0...1.5,
                       text: "\(Int(model.upmix.surroundLevel * 100))%",
                       help: "How much ambience the side/rear speakers get.")
                slider("Rear steering", value: $model.upmix.rearSteering, range: 0...1,
                       text: "\(Int(model.upmix.rearSteering * 100))%",
                       help: "Sends out-of-phase sounds (surround-encoded movies, very wide effects) behind you.")
                slider("Rear delay", value: $model.upmix.rearDelayMs, range: 0...30,
                       text: "\(Int(model.upmix.rearDelayMs)) ms",
                       help: "A little extra delay on speakers behind you keeps voices anchored in front.")
            }
            if !model.bass.on {
                Toggle("Bass to all speakers", isOn: $model.upmix.bassToAll)
                    .help("Like a receiver's bass management: low bass plays from every speaker, so the small ones add up.")
            }

            Button {
                model.setOrbit(model.source != .orbit)
            } label: {
                Label(model.source == .orbit ? "Stop circling sound" : "Play circling test sound",
                      systemImage: "arrow.triangle.2.circlepath")
            }
            .help("Noise that travels around you once every 5 seconds — check your speaker placement by ear.")
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, text: String, help: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(text).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
        .help(help)
    }
}

/// Format picker + live per-channel meters for discrete surround input.
struct SurroundInputPanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Surround input").font(.headline)
            Picker("Format", selection: $model.surroundFormat) {
                ForEach(SurroundFormat.allCases) { f in Text(f.rawValue).tag(f) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("The speaker system macOS will think it's playing to. 7.1.4 lets Dolby Atmos send height channels (folded onto your speakers).")

            if model.running {
                LiveMeters { m in
                    Label(m.discrete ? "Receiving real surround — channels placed around you"
                                     : "Only stereo arriving — using 3D upmix",
                          systemImage: m.discrete ? "checkmark.circle.fill" : "waveform")
                        .font(.caption)
                        .foregroundStyle(m.discrete ? .green : .secondary)
                }
            }

            let chans = model.surroundFormat.channels
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(chans.indices, id: \.self) { i in
                    LiveMeters { m in
                        let level = i < m.inChannels.count ? m.inChannels[i] : 0
                        VStack(spacing: 3) {
                            LevelBar(level: level).frame(height: 5)
                            Text(chans[i].name).font(.caption2.monospaced()).foregroundStyle(level > 0.001 ? .primary : .secondary)
                        }
                    }
                }
            }
        }
    }
}

/// Lip-sync: tells video players how late the speakers really are, so they hold the picture back.
struct VideoSyncControls: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $model.lipSyncOn) {
                Text("Video lip-sync").font(.headline)
            }
            .toggleStyle(.switch)
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.lipSyncOn {
                HStack {
                    Text("Video delay")
                    Spacer()
                    Text(model.videoDelayMs > 0 ? String(format: "%.0f ms", model.videoDelayMs) : "—")
                        .monospacedDigit().bold()
                }
                HStack(spacing: 8) {
                    Text("Adjust").frame(width: 50, alignment: .leading)
                    Slider(value: $model.videoAdjustMs, in: -200...300, step: 5)
                    Text(String(format: "%+.0f ms", model.videoAdjustMs))
                        .monospacedDigit().frame(width: 60, alignment: .trailing)
                }
                .help("If lips move before you hear the voice, drag right (+). If you hear the voice first, drag left (−).")
                if model.videoAdjustMs != 0 {
                    Button("Reset adjustment") { model.videoAdjustMs = 0 }
                        .controlSize(.small)
                }
            }
        }
    }

    private var caption: String {
        if !model.lipSyncOn { return "Off: videos may run ahead of the sound." }
        if model.source != .system { return "Works with the System audio source." }
        if !model.running { return "When playing, the Mac's output becomes \"SpeakerSync\" so video players (Safari, Chrome, TV, QuickTime, IINA) hold the picture back to match. It switches back when you stop." }
        return "Mac output is set to \"SpeakerSync\" so videos wait for the speakers. Use SpeakerSync's volume; the keyboard volume keys don't control it."
    }
}

/// 10-band graphic EQ for everything SpeakerSync plays (all apps, not just Music).
struct EqualizerControls: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle(isOn: $model.eq.on) { Text("Equalizer").font(.headline) }
                    .toggleStyle(.switch)
                Spacer()
                Menu(model.eq.preset) {
                    ForEach(EQSettings.presets) { p in
                        Button(p.name) { model.eq.apply(p) }
                    }
                }
                .fixedSize()
                .disabled(!model.eq.on)
            }
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .bottom, spacing: 2) {
                band(label: "Pre", value: Binding(
                    get: { model.eq.preampDB },
                    set: { model.eq.preampDB = $0; model.eq.preset = "Custom" }))
                    .padding(.trailing, 6)
                ForEach(0..<EQSettings.bands.count, id: \.self) { i in
                    band(label: EQSettings.bandNames[i], value: Binding(
                        get: { model.eq.gainsDB[i] },
                        set: { model.eq.gainsDB[i] = $0; model.eq.preset = "Custom" }))
                }
            }
            .frame(height: 150)
            .disabled(!model.eq.on)
            .opacity(model.eq.on ? 1 : 0.45)
        }
    }

    private var caption: String {
        if !model.eq.on { return "Off: speakers play the source as-is." }
        if let p = EQSettings.presets.first(where: { $0.name == model.eq.preset }) { return p.help }
        return "Custom curve. Keep the preamp at about minus your biggest boost to avoid distortion."
    }

    private func band(label: String, value: Binding<Double>) -> some View {
        VStack(spacing: 4) {
            Text(String(format: "%+.0f", value.wrappedValue))
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(.secondary)
                .onTapGesture(count: 2) { value.wrappedValue = 0 }
            VerticalSlider(value: value, range: -12...12)
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .help("\(label): double-click the number to reset")
    }
}

/// A standard Slider turned upright.
struct VerticalSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>

    var body: some View {
        GeometryReader { g in
            Slider(value: $value, in: range, step: 0.5)
                .controlSize(.mini)
                .frame(width: g.size.height)
                .rotationEffect(.degrees(-90))
                .position(x: g.size.width / 2, y: g.size.height / 2)
        }
        .frame(minWidth: 18)
    }
}

/// Receiver-style bass management: deep bass from every channel goes to one capable speaker.
struct BassControls: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $model.bass.on) { Text("Bass speaker").font(.headline) }
                .toggleStyle(.switch)
            Text(model.bass.on
                 ? "Deep bass can't be heard from a direction, so it all goes to one speaker and the others skip it. Small speakers sound cleaner and less boomy."
                 : "Off: every speaker plays its own bass.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.bass.on {
                Picker("Plays the bass", selection: Binding(
                    get: { model.bass.speakerUID ?? "" },
                    set: { model.bass.speakerUID = $0.isEmpty ? nil : $0 })) {
                    Text("Automatic (\(autoName))").tag("")
                    ForEach(model.activeDevices) { d in Text(d.name).tag(d.uid) }
                }
                row("Crossover", value: $model.bass.crossoverHz, range: 60...200, step: 5,
                    text: "\(Int(model.bass.crossoverHz)) Hz",
                    help: "Bass below this goes only to the bass speaker. Lower = more directional sound from the small speakers; higher = less boom from them. 100-150 Hz suits small Bluetooth speakers.")
                row("Bass level", value: $model.bass.levelDB, range: -12...12, step: 0.5,
                    text: String(format: "%+.1f dB", model.bass.levelDB),
                    help: "How loud the bass speaker plays the deep bass.")
            }
        }
    }

    private var autoName: String {
        let uid = AppModel.autoBassSpeaker(model.activeDevices)
        return model.activeDevices.first { $0.uid == uid }?.name ?? "none"
    }

    private func row(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double,
                     text: String, help: String) -> some View {
        HStack(spacing: 8) {
            Text(label).frame(width: 74, alignment: .leading)
            Slider(value: value, in: range, step: step)
            Text(text).monospacedDigit().frame(width: 64, alignment: .trailing)
        }
        .help(help)
    }
}

/// Each speaker's tone-matching EQ as a small bar chart (cut down, boost up).
struct ToneSummary: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let rows = model.activeDevices.compactMap { d in model.configs[d.uid]?.toneDB.map { (d.name, $0) } }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Tone matching").font(.headline)
                    Spacer()
                    Button("Reset") { model.resetTone() }
                        .controlSize(.small)
                        .help("Remove the tone-matching EQ from every speaker")
                }
                ForEach(rows, id: \.0) { name, gains in
                    HStack(spacing: 10) {
                        Text(name).font(.caption).lineLimit(1).frame(width: 120, alignment: .leading)
                        ToneBars(gains: gains)
                            .frame(height: 30)
                            .opacity(model.tone.on ? 1 : 0.35)
                    }
                }
                HStack(spacing: 0) {
                    Spacer().frame(width: 130)
                    ForEach(["63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"], id: \.self) { l in
                        Text(l).font(.system(size: 8)).foregroundStyle(.tertiary).frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }
}

struct ToneBars: View {
    let gains: [Double]
    var body: some View {
        GeometryReader { g in
            let w = g.size.width / CGFloat(max(gains.count, 1))
            let mid = g.size.height / 2
            let scale = mid / 9
            ZStack(alignment: .topLeading) {
                Path { p in p.move(to: CGPoint(x: 0, y: mid)); p.addLine(to: CGPoint(x: g.size.width, y: mid)) }
                    .stroke(.quaternary)
                ForEach(gains.indices, id: \.self) { i in
                    let h = CGFloat(gains[i]) * scale
                    Rectangle()
                        .fill(gains[i] >= 0 ? Color.accentColor : Color.orange)
                        .frame(width: max(2, w * 0.6), height: max(1, abs(h)))
                        .position(x: w * (CGFloat(i) + 0.5), y: mid - h / 2)
                        .help(String(format: "%+.1f dB", gains[i]))
                }
            }
        }
    }
}

/// Receiver-style surround check: noise visits each speaker in turn at its real level.
struct SurroundCheckView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Surround check").font(.title2.weight(.semibold))
            Text("Sit in your listening spot. Noise plays on each speaker in turn. They should all sound **equally loud** and come from **where the map shows**. Use − and + to even them out.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 6) {
                ForEach(model.activeDevices) { d in
                    let playing = model.checkUID == d.uid
                    let c = model.configs[d.uid] ?? SpeakerConfig()
                    HStack(spacing: 10) {
                        Image(systemName: playing ? "speaker.wave.3.fill" : "speaker.fill")
                            .foregroundStyle(playing ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(d.name).fontWeight(playing ? .semibold : .regular)
                            Text(Placement.name(for: c.azimuth)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { model.nudgeGain(d.uid, by: -0.5) } label: { Image(systemName: "minus") }
                        Text(String(format: "%+.1f dB", c.gainDB))
                            .monospacedDigit()
                            .frame(width: 64)
                        Button { model.nudgeGain(d.uid, by: 0.5) } label: { Image(systemName: "plus") }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(playing ? Color.accentColor.opacity(0.12) : .clear))
                    .contentShape(Rectangle())
                    .onTapGesture { model.selectCheck(d.uid) }
                }
            }

            HStack {
                Button { model.stepSurroundCheck(-1) } label: { Label("Previous", systemImage: "chevron.left") }
                Toggle("Stay on this speaker", isOn: $model.checkHold).toggleStyle(.checkbox)
                Button { model.stepSurroundCheck(1) } label: { Label("Next", systemImage: "chevron.right") }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { model.startSurroundCheck() }
        .onDisappear { model.stopSurroundCheck() }
    }
}
