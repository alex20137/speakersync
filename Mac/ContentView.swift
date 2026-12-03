import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    StageView()
                        .frame(height: 400)
                    Text("Speakers")
                        .font(.title3.weight(.semibold))
                    ForEach(model.devices) { d in
                        SpeakerRow(device: d)
                    }
                    if model.devices.isEmpty {
                        Text("No output devices found. Connect your Bluetooth speakers in System Settings › Bluetooth.")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(20)
            }
            Divider()
            ScrollView {
                CalibrationPanel()
                    .padding(20)
            }
            .frame(width: 340)
            .background(.background.secondary)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { StatusBar() }
        .sheet(isPresented: $model.showSurroundHelp) { SurroundSetupSheet() }
        .toolbar { TransportBar() }
    }
}

struct StatusBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(model.running ? Color.green : (model.starting ? Color.yellow : Color.secondary))
                .frame(width: 8, height: 8)
            Text(model.status)
                .lineLimit(1)
                .truncationMode(.tail)
            if model.privacyHint == .systemAudio {
                Button("Open settings") { model.openPrivacySettings(.systemAudio) }
                    .controlSize(.small)
            }
            Spacer()
            Text("Input").foregroundStyle(.secondary)
            LiveMeters { LevelBar(level: $0.input) }
                .frame(width: 120, height: 6)
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

// MARK: - Transport / source

struct TransportBar: ToolbarContent {
    @EnvironmentObject var model: AppModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 8) {
                Image(systemName: "hifispeaker.2.fill")
                    .foregroundStyle(.tint)
                Text("SpeakerSync").font(.headline)
            }
        }
        ToolbarItemGroup(placement: .principal) {
            Button {
                model.toggle()
            } label: {
                Label(model.running ? "Stop" : (model.starting ? "Starting…" : "Start"),
                      systemImage: model.running ? "stop.fill" : "play.fill")
                    .frame(minWidth: 80)
            }
            .labelStyle(.titleAndIcon)
            .buttonStyle(.borderedProminent)
            .tint(model.running ? .red : .accentColor)
            .keyboardShortcut(.space, modifiers: [])

            Menu {
                Button("System audio (all apps)") { model.source = .system }
                Menu("Single app") {
                    ForEach(model.processes) { p in
                        Button(p.isPlaying ? "\(p.name)  ♪" : p.name) { model.source = .app(p.objectID, p.name) }
                    }
                    Divider()
                    Button("Refresh list") { model.refreshProcesses() }
                }
                Section("Surround input (5.1 / 7.1 / Atmos)") {
                    ForEach(model.surroundInputs) { d in
                        Button(d.name) { model.source = .surround(d.uid, d.name) }
                    }
                    Button(model.surroundInputs.isEmpty ? "Set up surround input…" : "How surround input works…") {
                        model.showSurroundHelp = true
                    }
                }
                Button("Audio file…") {
                    model.source = .file
                    model.pickFile()
                }
                Button("Pink noise (test)") { model.source = .noise }
                Button("Circling test sound") { model.setOrbit(true) }
            } label: {
                Label(sourceLabel, systemImage: sourceIcon)
                    .labelStyle(.titleAndIcon)
            }
            .fixedSize()

            if model.source == .file {
                Button {
                    model.filePlaying.toggle()
                } label: {
                    Image(systemName: model.filePlaying ? "pause.fill" : "play.fill")
                }
            }

        }
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 6) {
                Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                Slider(value: $model.masterDB, in: -40...6)
                    .frame(width: 140)
                Text(String(format: "%+.0f dB", model.masterDB))
                    .monospacedDigit()
                    .frame(width: 48, alignment: .trailing)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var sourceLabel: String {
        if model.source == .file, let url = model.fileURL { return url.lastPathComponent }
        return model.source.label
    }

    private var sourceIcon: String {
        switch model.source {
        case .system: "macwindow.on.rectangle"
        case .app: "app.badge"
        case .file: "music.note"
        case .noise: "waveform"
        case .orbit: "arrow.triangle.2.circlepath"
        case .surround: "hifispeaker.2.fill"
        }
    }
}

/// The only views that watch the meters (updated 15×/s). Keep them small: everything inside
/// redraws on every tick, so whole rows or panels must not observe `Meters` themselves.
struct LiveMeters<Content: View>: View {
    @EnvironmentObject private var meters: Meters
    @ViewBuilder let content: (Meters) -> Content
    var body: some View { content(meters) }
}

struct LevelBar: View {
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

// MARK: - Speaker row

struct SpeakerRow: View {
    @EnvironmentObject var model: AppModel
    let device: AudioDeviceInfo

    private var config: Binding<SpeakerConfig> {
        Binding(get: { model.configs[device.uid] ?? SpeakerConfig() },
                set: { model.configs[device.uid] = $0 })
    }

    var body: some View {
        let c = config.wrappedValue
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Toggle("", isOn: config.enabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                Image(systemName: device.symbol)
                    .font(.title2)
                    .frame(width: 32)
                    .foregroundStyle(c.enabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name).font(.headline)
                    Text("\(device.transportName) · \(device.outputChannels) ch · reports \(Int(device.latencyMs)) ms")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    ForEach(Placement.presets, id: \.name) { p in
                        Button(p.name) { config.wrappedValue.azimuth = p.azimuth }
                    }
                } label: {
                    Label(Placement.name(for: c.azimuth), systemImage: "location.north.circle")
                }
                .frame(width: 170)
                .disabled(!c.enabled)
                .help("Where this speaker sits around you — or drag it on the map")
                Button {
                    model.identify(device.uid)
                } label: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                }
                .help("Play a short noise burst on this speaker only")
                .accessibilityLabel("Identify speaker")
                .disabled(!model.running || !c.enabled)
            }
            if c.enabled {
                HStack(spacing: 18) {
                    labeled("Level") {
                        Slider(value: config.gainDB, in: -24...6)
                        Text(String(format: "%+.1f dB", c.gainDB)).monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                    labeled("Bass") {
                        Slider(value: config.bassDB, in: -12...12, step: 0.5)
                        Text(String(format: "%+.0f dB", c.bassDB)).monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                    .help("This speaker's low end below ~250 Hz. Turn it down if the speaker sounds boomy or boxy, up if it sounds thin.")
                }
                HStack(spacing: 18) {
                    labeled("Nudge") {
                        Slider(value: config.trimMs, in: -400...400, step: 1)
                        Stepper("", value: config.trimMs, in: -400...400, step: 1).labelsHidden()
                            .help("Fine-tune 1 ms at a time")
                        Text(String(format: "%+.0f ms", c.trimMs)).monospacedDigit().frame(width: 56, alignment: .trailing)
                    }
                    if device.outputChannels >= 2 {
                        Toggle("L/R pair", isOn: config.stereoPair)
                            .toggleStyle(.checkbox)
                            .help("Use this device's two channels as two separate speakers (good for the MacBook's left/right drivers). Leave off for single-box speakers.")
                    }
                    Toggle(isOn: config.muted) { Image(systemName: "speaker.slash") }
                        .toggleStyle(.button)
                        .help("Mute")
                }
                HStack(spacing: 10) {
                    Text("Delay applied: ")
                        .foregroundStyle(.secondary)
                    + Text(String(format: "%.1f ms", model.effectiveDelays()[device.uid] ?? max(0, c.alignMs + c.trimMs))).bold()
                    + Text(model.calibratedSet.contains(device.uid) ? "  (measured)" : "  (estimated from reported latency)")
                        .foregroundStyle(.secondary)
                    Spacer()
                    LiveMeters { LevelBar(level: $0.slot[device.uid] ?? 0) }
                        .frame(width: 160, height: 6)
                }
                .font(.caption)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(.background.secondary))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(c.enabled ? Color.accentColor.opacity(0.35) : Color.clear))
        .opacity(c.enabled ? 1 : 0.75)
    }

    @ViewBuilder
    private func labeled<V: View>(_ title: String, @ViewBuilder _ content: () -> V) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary).frame(width: 40, alignment: .leading)
            content()
        }
    }
}

struct SurroundSetupSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    private let command = "brew install --cask blackhole-16ch"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Real surround input", systemImage: "hifispeaker.2.fill").font(.title2.weight(.semibold))
            Text("Apps never get the raw Dolby stream on a Mac. macOS decodes it and renders it for whatever speaker system the output device says it is. So SpeakerSync uses a virtual 16-channel device, tells macOS it's a 5.1 / 7.1 / 7.1.4 system, and places each discrete channel at its real angle around you.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                step(1, "Install the free BlackHole 16ch driver (asks for your password):")
                HStack {
                    Text(command).font(.system(.body, design: .monospaced))
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                }
                .padding(.leading, 28)
                step(2, "Pick \"BlackHole 16ch\" under Source › Surround input. SpeakerSync switches your Mac's output to it while playing and switches back when you stop.")
                step(3, "Play something in surround. The channel meters show what's really arriving. Plain stereo is upmixed in 3D automatically.")
            }
            Text("Works best with the Apple TV and Music apps (Dolby Atmos). Netflix in a browser often only sends stereo; the meters will tell you.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Check again") { model.refreshDevices() }
                Spacer()
                if let d = model.surroundInputs.first {
                    Button("Use \(d.name)") {
                        model.source = .surround(d.uid, d.name)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 540)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)")
                .font(.caption.weight(.bold))
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.accentColor.opacity(0.25)))
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
