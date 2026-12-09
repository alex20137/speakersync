import SwiftUI
import CoreImage.CIFilterBuiltins

struct CalibrationPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var showCheck = false
    @State private var showInspector = false
    @State private var showAdvanced = false
    @State private var showQR = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 1. Sync & Setup
            VStack(alignment: .leading, spacing: 12) {
                Text("Sync & Setup").font(.title3.weight(.semibold))

                phase

                // Compact iPhone status
                HStack(spacing: 8) {
                    Image(systemName: "iphone.radiowaves.left.and.right")
                        .foregroundStyle(model.phones.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    if model.phones.isEmpty {
                        Text("Open iPhone Remote on same Wi-Fi")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let addr = model.remoteAddress {
                            Text(addr)
                                .font(.caption2.monospacedDigit())
                                .textSelection(.enabled)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(.quaternary.opacity(0.6)))
                                .foregroundStyle(.secondary)
                                .help("Enter this address under Connect by IP on iPhone if Wi-Fi blocks automatic discovery.")
                            Button {
                                showQR.toggle()
                            } label: {
                                Image(systemName: "qrcode")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .help("Show QR code for instant iPhone pairing")
                            .popover(isPresented: $showQR) {
                                QRPairingPopover(address: addr)
                            }
                        }
                    } else {
                        Text("iPhone: \(model.phones.joined(separator: ", "))")
                            .font(.caption.weight(.medium))
                        Spacer()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.45)))

                HStack(spacing: 8) {
                    Button {
                        model.beginCalibration(verify: false, phone: nil)
                    } label: {
                        Label("Calibrate", systemImage: "waveform.badge.mic")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    Button {
                        model.quickResyncWithMacMic()
                    } label: {
                        Label("Quick Sync", systemImage: "bolt.fill")
                    }
                    .help("Fast timing-only re-sync using the Mac mic (no sweeps, preserves EQ and levels)")
                    .disabled(!model.running)
                }
                .disabled(busy || model.activeDevices.isEmpty)

                HStack(spacing: 8) {
                    Button {
                        showCheck = true
                    } label: {
                        Label("Surround check", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .disabled(!model.running || model.activeDevices.count < 2 || busy)

                    Button {
                        model.setChannelWalk(model.source != .channelWalk)
                    } label: {
                        Label(model.source == .channelWalk ? "Stop walk" : "7.1 Walk",
                              systemImage: "hifispeaker.2.fill")
                    }

                    if model.isCalibrated {
                        Button {
                            model.beginAddSeatCalibration(phone: nil)
                        } label: {
                            Label(model.seatCount >= 2 ? "Add seat (\(model.seatCount))" : "Add seat",
                                  systemImage: "person.2.wave.2")
                        }
                        .disabled(!model.running || busy)
                        .help("Measure another seating position and average Room EQ & timing across seats (useful when friends pull up a chair).")
                    }

                    if !model.lastResponsesByUID.isEmpty || !model.lastMeasurements.isEmpty {
                        Button {
                            showInspector = true
                        } label: {
                            Label("Inspect", systemImage: "chart.xyaxis.line")
                        }
                    }
                }
                .controlSize(.small)

                if !model.lastMeasurements.isEmpty {
                    results
                }
            }
            .sheet(isPresented: $showCheck) {
                SurroundCheckView().environmentObject(model)
            }
            .sheet(isPresented: $showInspector) {
                CalibrationInspectorSheet().environmentObject(model)
            }

            Divider()

            // 2. Sound (Essential Daily Controls)
            VStack(alignment: .leading, spacing: 14) {
                if model.source.isSurround || model.source == .channelWalk {
                    SurroundInputPanel()
                    Divider()
                }

                HStack {
                    Text("Sound").font(.title3.weight(.semibold))
                    Spacer()
                    Button("Reset") { model.resetSoundTweaks() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("Reset EQ, speaker bass shelves, Front punch, and lip-sync adjust to clean defaults (keeps calibration timing & Room EQ).")
                }

                Picker("Mode", selection: $model.upmix.mode) {
                    ForEach(UpmixMode.allCases) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if model.upmix.mode == .surround {
                    Picker("Voicing", selection: $model.upmixPreset) {
                        Text("Music").tag(UpmixPreset.music)
                        Text("Balanced").tag(UpmixPreset.balanced)
                        Text("Cinema").tag(UpmixPreset.cinema)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .help("Music: tighter front anchor. Balanced: natural wrap. Cinema: stronger dialogue lock & wider surround.")

                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Rear surround")
                            Spacer()
                            Text("\(Int(model.upmix.surroundLevel * 100))%")
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                        Slider(value: $model.upmix.surroundLevel, in: 0...2.0, step: 0.05)
                    }
                    .help("How loud the side and rear speakers play surround channels in both 3D Surround and Dolby Atmos (up to 200%).")

                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Vocal clarity")
                            Spacer()
                            let vb = model.upmix.vocalBoostDB ?? 0
                            Text(vb < 0.05 ? "Off" : String(format: "+%.1f dB", vb))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                        Slider(value: Binding(
                            get: { model.upmix.vocalBoostDB ?? 0 },
                            set: { model.upmix.vocalBoostDB = $0 < 0.05 ? nil : ($0 * 2).rounded() / 2 }
                        ), in: 0...6, step: 0.5)
                    }
                    .help("Lifts the Center channel in Dolby Atmos and centered vocals in 3D Surround so voices cut clearly through dense mixes.")
                }

                VStack(alignment: .leading, spacing: 8) {
                    Toggle(isOn: $model.bass.on) {
                        Text("Sub-bass boost")
                    }
                    .toggleStyle(.switch)
                    if model.bass.on {
                        HStack(spacing: 8) {
                            Text("Sub power").font(.caption).foregroundStyle(.secondary).frame(width: 68, alignment: .leading)
                            Slider(value: $model.bass.levelDB, in: -24...24, step: 0.5)
                            Text(String(format: "%+.1f dB", model.bass.levelDB))
                                .font(.caption.monospacedDigit()).frame(width: 54, alignment: .trailing)
                        }
                        .help("Deep non-localizable sub-bass output level on the bass speaker.")
                        Toggle("Subwoofer only (bass isolated)", isOn: $model.bass.subOnly)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .help("Sends only deep bass below crossover to the bass speaker so you can turn up bass without pulling voices or treble.")
                        HStack {
                            Text("Pop protection").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Picker("Pop protection", selection: $model.bass.protection) {
                                ForEach(BassProtection.allCases) { p in Text(p.label).tag(p) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                            .frame(width: 186)
                        }
                        .help("Limits sudden sub-bass spikes to stop small speakers popping. Use Gentle or Off for larger powered subwoofers.")
                        if model.bass.protection != .off {
                            HStack(spacing: 8) {
                                Text("Bass limit").font(.caption).foregroundStyle(.secondary).frame(width: 68, alignment: .leading)
                                Slider(value: Binding(
                                    get: { model.effectiveBassCeilingDB ?? -12.0 },
                                    set: { model.bass.ceilingDB = $0.rounded() }
                                ), in: -30...(-1), step: 1)
                                Text(bassLimitLabel)
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 64, alignment: .trailing)
                                if model.bass.ceilingDB != nil {
                                    Button("Auto") { model.bass.ceilingDB = nil }
                                        .controlSize(.mini)
                                }
                            }
                            .help("Max digital ceiling for the bass lane. Raise until the speaker pops, then back off 3 dB. Auto adapts to small Bluetooth speakers.")
                        }
                    }
                }

                HStack {
                    Toggle("Equalizer", isOn: $model.eq.on)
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

                HStack {
                    Toggle("Auto-level songs", isOn: $model.autoLevel.on)
                        .toggleStyle(.switch)
                    Spacer()
                    if model.autoLevel.on && model.running {
                        LiveMeters { m in
                            Text(String(format: "%+.1f dB", m.autoLevelGainDB))
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                .foregroundStyle(.secondary)
                                .help(String(format: "Live loudness: %.1f LUFS (target %.0f LUFS)", m.autoLevelLUFS, model.autoLevel.targetLUFS))
                        }
                    }
                }
                .help("Automatically matches loudness across quiet and loud songs without squashing dynamics.")

                if model.running {
                    LiveMeters { m in
                        if m.limiterGainReductionDB < -1.5 {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                Text(String(format: "Limiter %.1f dB", m.limiterGainReductionDB))
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                            .foregroundStyle(.orange)
                            .help("Headroom protection active — lowering a speaker's Level or Fine-tune Bass restores dynamic punch.")
                        }
                    }
                }
            }

            Divider()

            // 3. Advanced (Collapsed by Default)
            DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 16) {
                    // Calibration options
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Calibration options").font(.headline)
                        HStack(spacing: 8) {
                            Button("Verify sync") {
                                model.beginCalibration(verify: true, phone: nil)
                            }
                            .disabled(busy || !model.isCalibrated)
                            Button {
                                model.setOrbit(model.source != .orbit)
                            } label: {
                                Label(model.source == .orbit ? "Stop orbit" : "Orbit test",
                                      systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        .controlSize(.small)

                        Toggle("Post-EQ loudness matching (iPhone only)", isOn: $model.matchLevels)
                        Toggle("Room EQ (Schroeder parametric)", isOn: $model.tone.on)
                        if model.tone.on {
                            HStack {
                                Text("Target curve").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Picker("Target", selection: $model.tone.targetCurve) {
                                    ForEach(TargetCurve.allCases) { t in Text(t.label).tag(t) }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(width: 196)
                            }
                        }
                        Toggle("Auto bass crossover & level", isOn: $model.tone.autoBass)
                            .disabled(!model.bass.on)
                    }

                    ToneSummary(showInspector: $showInspector)

                    Divider()

                    SurroundAdvancedControls()

                    Divider()

                    BassAdvancedControls()

                    Divider()

                    EqualizerBandsOnly()

                    if model.autoLevel.on {
                        Divider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Target loudness").font(.headline)
                            Picker("Target loudness", selection: $model.autoLevel.targetLUFS) {
                                Text("Dynamic −18").tag(-18.0)
                                Text("Balanced −16").tag(-16.0)
                                Text("Loud −14").tag(-14.0)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            Text("Matches volume across songs using LUFS loudness without squashing dynamics.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Divider()

                    VideoSyncControls()

                    if model.driverInstalled {
                        Divider()

                        VStack(alignment: .leading, spacing: 6) {
                            Toggle("Hide macOS mic indicator", isOn: $model.hideMicIndicator)
                                .help("Reads audio from SpeakerSync.driver via a private property instead of an input stream so macOS won't show the orange mic dot during playback. Adds ~20 ms latency.")
                            if model.hideMicIndicator && !SpeakerSyncDriver.supportsAudioPull {
                                Text("Re-run ./Scripts/install-driver.sh to update SpeakerSync.driver and activate mic-indicator-free mode.")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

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
                .padding(.top, 10)
            }
            .font(.headline)
        }
    }

    private var busy: Bool {
        switch model.calibPhase {
        case .waitingForPhone, .recording, .analyzing: true
        default: false
        }
    }

    private var bassLimitLabel: String {
        if let c = model.bass.ceilingDB { return String(format: "%.0f dBFS", c) }
        if let a = model.autoBassCeilingDB { return String(format: "Auto %.0f", a) }
        return "Auto"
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
                    ProgressView(value: min(1, ctx.date.timeIntervalSince(start) / max(0.1, duration)))
                }
            }
        case .analyzing:
            HStack { ProgressView().controlSize(.small); Text("Analyzing RIR & Room EQ…") }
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
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                GridRow {
                    Text("Speaker"); Text("Arrives"); Text("Measured"); Text("Trim"); Text("")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                ForEach(model.lastMeasurements) { m in
                    let trim = model.configs[m.id]?.gainDB ?? 0
                    GridRow {
                        Text(m.name).lineLimit(1)
                        Text(String(format: "+%.1f ms", m.offsetMs)).monospacedDigit()
                        Text(String(format: "%.1f dB", m.levelDB)).monospacedDigit().foregroundStyle(.secondary)
                        Text(String(format: "%+.1f dB", trim)).monospacedDigit()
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

/// Advanced surround tuning parameters.
struct SurroundAdvancedControls: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Surround tuning").font(.headline)
            if model.upmix.mode == .surround {
                slider("Stage width", value: $model.upmix.stageWidth, range: 20...150,
                       text: "\(Int(model.upmix.stageWidth))°",
                       help: "Where hard-left/right sounds land. Past 90° wraps around you.")
                slider("Rear steering", value: $model.upmix.rearSteering, range: 0...1,
                       text: "\(Int(model.upmix.rearSteering * 100))%",
                       help: "Sends out-of-phase surround content behind you.")
                slider("Rear delay", value: $model.upmix.rearDelayMs, range: 0...30,
                       text: "\(Int(model.upmix.rearDelayMs)) ms",
                       help: "Precedence delay on rear speakers keeps voices anchored in front.")
            }
            if !model.bass.on {
                Toggle("Bass to all speakers", isOn: $model.upmix.bassToAll)
                    .font(.callout)
            }
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, text: String, help: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.callout)
                Spacer()
                Text(text).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
        .help(help)
    }
}

/// Format picker + live per-channel meters for discrete surround input & built-in Channel Walk.
struct SurroundInputPanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.source == .channelWalk ? "Channel walk format" : "Surround input").font(.headline)
            Picker("Format", selection: $model.surroundFormat) {
                ForEach(SurroundFormat.allCases) { f in Text(f.rawValue).tag(f) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if model.running && model.source.isSurround {
                let stereo = model.upmix.mode == .stereo
                LiveMeters { m in
                    let label: String = switch (m.discrete, stereo) {
                    case (true, true): "Receiving surround — folded to clean stereo"
                    case (true, false): "Receiving real surround — channels placed around you"
                    case (false, true): "Only stereo arriving — playing clean stereo"
                    case (false, false): "Only stereo arriving — using 3D upmix"
                    }
                    Label(label, systemImage: m.discrete ? "checkmark.circle.fill" : "waveform")
                        .font(.caption)
                        .foregroundStyle(m.discrete ? .green : .secondary)
                }
            }

            let chans = model.surroundFormat.channels
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(chans.indices, id: \.self) { i in
                    LiveMeters { m in
                        let level = i < m.inChannels.count ? m.inChannels[i] : 0
                        let active = m.testChannelIndex == i
                        VStack(spacing: 3) {
                            LevelBar(level: level).frame(height: 5)
                            Text(chans[i].name)
                                .font(.caption2.monospaced())
                                .fontWeight(active ? .bold : .regular)
                                .foregroundStyle(active ? .orange : (level > 0.001 ? .primary : .secondary))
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
        VStack(alignment: .leading, spacing: 8) {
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
                    Text("Video delay").font(.callout)
                    Spacer()
                    Text(model.videoDelayMs > 0 ? String(format: "%.0f ms", model.videoDelayMs) : "—")
                        .font(.callout).monospacedDigit().bold()
                }
                HStack(spacing: 8) {
                    Text("Adjust").font(.callout).frame(width: 50, alignment: .leading)
                    Slider(value: $model.videoAdjustMs, in: -200...300, step: 5)
                    Text(String(format: "%+.0f ms", model.videoAdjustMs))
                        .font(.callout).monospacedDigit().frame(width: 60, alignment: .trailing)
                }
                if model.videoAdjustMs != 0 {
                    Button("Reset adjustment") { model.videoAdjustMs = 0 }
                        .controlSize(.small)
                }
            }
        }
    }

    private var caption: String {
        if !model.lipSyncOn { return "Off: videos may run ahead of the sound." }
        if model.source != .system && !model.source.isSurround { return "Works with System audio and Surround (Atmos) sources." }
        if model.driverInstalled {
            return "Active via native SpeakerSync.driver — supports Stereo and 7.1.4 Atmos with native volume keys."
        }
        return "Active via aggregate lip-sync device."
    }
}

/// 10-band graphic EQ sliders (shown inside Advanced).
struct EqualizerBandsOnly: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("10-Band EQ Sliders").font(.headline)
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
            .frame(height: 140)
            .disabled(!model.eq.on)
            .opacity(model.eq.on ? 1 : 0.45)
        }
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
    }
}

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

/// Advanced bass management controls (shown inside Advanced).
struct BassAdvancedControls: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bass management").font(.headline)
            if model.bass.on {
                Picker("Plays the bass", selection: Binding(
                    get: { model.bass.speakerUID ?? "" },
                    set: { model.bass.speakerUID = $0.isEmpty ? nil : $0 })) {
                    Text("Automatic (\(autoName))").tag("")
                    ForEach(model.activeDevices) { d in Text(d.name).tag(d.uid) }
                }
                .font(.callout)
                row("Crossover", value: $model.bass.crossoverHz, range: 60...140, step: 5,
                    text: "\(Int(model.bass.crossoverHz)) Hz",
                    help: "Keep ≤95 Hz so sub-bass stays invisible and non-localizable.")
                HStack(spacing: 8) {
                    Text("Low cut").font(.callout).frame(width: 74, alignment: .leading)
                    Slider(value: Binding(
                        get: { model.effectiveBassSubsonicHz },
                        set: { model.bass.subsonicHz = $0.rounded() }
                    ), in: 40...75, step: 1)
                    Text(model.bass.subsonicHz == nil ? "Auto \(Int(model.autoBassSubsonicHz)) Hz" : "\(Int(model.effectiveBassSubsonicHz)) Hz")
                        .font(.callout).monospacedDigit().frame(minWidth: 64, alignment: .trailing)
                    if model.bass.subsonicHz != nil {
                        Button("Auto") { model.bass.subsonicHz = nil }
                            .controlSize(.mini)
                    }
                }
                .help("4th-order subsonic filter removes ultra-low frequencies that small passive-radiator speakers can't play without popping (Auto: 58 Hz for small Bluetooth, 42 Hz otherwise).")
                Toggle("Keep front bass (Sub assist)", isOn: $model.bass.keepFrontBass)
                    .font(.callout)
                    .help("Keeps full-range bass on front speakers while boosting deep non-localizable sub-bass (<crossover) on the bass speaker.")
                Toggle("LR8 steep crossover (48 dB/oct)", isOn: $model.bass.steepCrossover)
                    .font(.callout)
                row("Front punch", value: $model.bass.virtualBass, range: 0...1, step: 0.05,
                    text: "\(Int(model.bass.virtualBass * 100))%",
                    help: "MaxxBass missing-fundamental harmonics routed strictly to front speakers.")
                Toggle("Dynamic loudness (ISO 226 DynEQ)", isOn: $model.bass.dynEQ)
                    .font(.callout)
                Toggle("Subwoofer only (isolated bass)", isOn: $model.bass.subOnly)
                    .font(.callout)
                Toggle("Invert bass polarity (180°)", isOn: $model.bass.polarityInverted)
                    .font(.callout)
                    .help("Flips the bass speaker's polarity by 180° to fix crossover cancellation against mains.")
                row("Bass phase align", value: $model.bass.phaseDelayMs, range: -6.25...6.25, step: 0.25,
                    text: String(format: "%+.2f ms", model.bass.phaseDelayMs),
                    help: "Fine sub-cycle delay for the bass lane relative to mains at the crossover.")
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Bass pop protection").font(.callout)
                        Spacer()
                        Picker("Bass pop protection", selection: $model.bass.protection) {
                            ForEach(BassProtection.allCases) { p in Text(p.label).tag(p) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 196)
                    }
                    Text("Strong stops small Bluetooth speakers from popping on sudden drops; Gentle or Off unlocks full dynamics for powered subwoofers.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Turn on Sub-bass boost above to configure crossover & sub assist.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
            Text(label).font(.callout).frame(width: 74, alignment: .leading)
            Slider(value: value, in: range, step: step)
            Text(text).font(.callout).monospacedDigit().frame(width: 64, alignment: .trailing)
        }
        .help(help)
    }
}

/// Compact Room EQ summary + button to open the Audyssey/REW-style Calibration Inspector sheet.
struct ToneSummary: View {
    @EnvironmentObject var model: AppModel
    @Binding var showInspector: Bool

    var body: some View {
        let rows = model.activeDevices.compactMap { d in model.configs[d.uid]?.toneDB.map { (d.name, $0) } }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Room EQ").font(.headline)
                    Spacer()
                    if !model.lastResponsesByUID.isEmpty {
                        Button("Graph…") { showInspector = true }
                            .controlSize(.small)
                    }
                    Button("Reset") { model.resetTone() }
                        .controlSize(.small)
                }
                ForEach(rows, id: \.0) { name, gains in
                    HStack(spacing: 10) {
                        Text(name).font(.caption).lineLimit(1).frame(width: 110, alignment: .leading)
                        ToneBars(gains: gains)
                            .frame(height: 26)
                            .opacity(model.tone.on ? 1 : 0.35)
                    }
                }
                HStack(spacing: 0) {
                    Spacer().frame(width: 120)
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
                }
            }
        }
    }
}

/// Audyssey / REW-style Calibration Inspector showing Before/Target/After FR, aligned RIR envelopes, and BT drift.
struct CalibrationInspectorSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Calibration Inspector", systemImage: "chart.xyaxis.line").font(.title2.weight(.semibold))
                Spacer()
                Picker("", selection: $tab) {
                    Text("Frequency Response").tag(0)
                    Text("Impulse & Drift").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
            }

            if tab == 0 {
                FrequencyChartView(
                    series: frequencySeries(),
                    targetDB: targetCurveValues(),
                    targetLabel: model.tone.targetCurve.label,
                    crossoverHz: model.bass.on ? model.bass.crossoverHz : nil,
                    eqEnabled: model.tone.on,
                    height: 300
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Aligned Impulse Envelopes (Farina ESS RIR)").font(.headline)
                            ImpulseEnvelopeChartView(series: impulseSeries(), height: 150)
                        }
                        if !driftSeries().isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Chirp Repetition Drift (ms)").font(.headline)
                                RepetitionDriftChartView(series: driftSeries(), height: 130)
                            }
                        }
                        if !model.lastMeasurements.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Measured Metrics").font(.headline)
                                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                                    GridRow {
                                        Text("Speaker"); Text("Offset"); Text("SNR"); Text("Spread"); Text("Bass THD")
                                    }
                                    .font(.caption).foregroundStyle(.secondary)
                                    ForEach(model.lastMeasurements) { m in
                                        GridRow {
                                            Text(m.name).lineLimit(1)
                                            Text(String(format: "+%.1f ms", m.offsetMs)).monospacedDigit()
                                            Text(String(format: "%.0f dB", m.snrDB)).monospacedDigit()
                                            Text(String(format: "%.1f ms", m.jitterMs)).monospacedDigit()
                                            Text(m.thdBassPct.map { String(format: "%.1f%%", $0) } ?? "—").monospacedDigit()
                                        }
                                        .font(.callout)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680, height: 470)
    }

    private func frequencySeries() -> [FrequencyCurveSeries] {
        model.activeDevices.compactMap { d in
            guard let resp = model.lastResponsesByUID[d.uid] else { return nil }
            let cfg = model.configs[d.uid]
            let delta: [Double]? = cfg?.toneFilters.map { filters in
                ToneMatch.analysisBands.map { f in ToneMatch.responseDB(filters: filters, at: f, sampleRate: model.engine.sampleRate) }
            }
            return FrequencyCurveSeries(
                id: d.uid,
                name: d.name,
                frequencies: ToneMatch.analysisBands,
                measuredDB: resp,
                graphicGainsDB: cfg?.toneDB,
                eqDeltaDB: delta,
                sampleRate: model.engine.sampleRate
            )
        }
    }

    private func targetCurveValues() -> [Double?]? {
        switch model.tone.targetCurve {
        case .harman:
            return ToneMatch.harmanTarget(bands: ToneMatch.analysisBands).map { Optional($0) }
        case .flat:
            return Array(repeating: 0.0, count: ToneMatch.analysisBands.count)
        case .matchFront:
            return nil
        }
    }

    private func impulseSeries() -> [ImpulseEnvelopeSeries] {
        model.activeDevices.compactMap { d in
            guard let etcDB = model.lastImpulsesByUID[d.uid], !etcDB.isEmpty else { return nil }
            let n = etcDB.count
            let times = (0..<n).map { i in -2.0 + 32.0 * Double(i) / Double(max(1, n - 1)) }
            let amps = etcDB.map { Float(pow(10.0, $0 / 20.0)) }
            return ImpulseEnvelopeSeries(id: d.uid, name: d.name, timesMs: times, amplitudes: amps)
        }
    }

    private func driftSeries() -> [RepetitionDriftSeries] {
        model.activeDevices.compactMap { d in
            guard let reps = model.lastRepOffsetsByUID[d.uid], reps.count >= 2 else { return nil }
            let base = reps[0]
            let drift = model.lastMeasurements.first { $0.id == d.uid }?.driftMsPerSec
            return RepetitionDriftSeries(id: d.uid, name: d.name, repOffsetsMs: reps.map { $0 - base }, driftMsPerSec: drift)
        }
    }
}

/// Receiver-style surround check: chimes or birdsong visit each speaker in turn at its real level.
struct SurroundCheckView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Surround check").font(.title2.weight(.semibold))
                Spacer()
                Picker("Sound", selection: $model.testSoundBirds) {
                    Text("Chimes").tag(false)
                    Text("Birdsong").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 170)
            }
            Text("Sit in your listening spot. Gentle chimes or birdsong play on each speaker in turn. They should all sound **equally loud** and come from **where the map shows**. Use − and + to even them out.")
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

private struct QRPairingPopover: View {
    let address: String
    private static let ciContext = CIContext()

    var body: some View {
        VStack(spacing: 10) {
            Text("Scan with iPhone Camera")
                .font(.headline)
            if let img = makeQRCode(for: "speakersync://\(address)") {
                Image(nsImage: img)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 168, height: 168)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Text("speakersync://\(address)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding(16)
    }

    private func makeQRCode(for string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cg = Self.ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}
