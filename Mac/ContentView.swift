import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var profileStore: RoomProfileStore
    @State private var showSaveProfile = false

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    banners
                    StageView()
                        .frame(height: 410)
                    HStack {
                        Text("Speakers")
                            .font(.title3.weight(.semibold))
                        Spacer()
                        if !model.detachedSpeakers.isEmpty {
                            Label("Waiting for \(model.detachedSpeakers.values.joined(separator: ", "))…",
                                  systemImage: "antenna.radiowaves.left.and.right")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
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
                    .padding(.horizontal, 20)
                    .padding(.top, 28)
                    .padding(.bottom, 20)
            }
            .frame(width: 360)
            .background(.background.secondary)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { StatusBar() }
        .sheet(isPresented: $model.showSurroundHelp) { SurroundSetupSheet() }
        .sheet(isPresented: $showSaveProfile) { SaveProfileSheet() }
        .toolbar { TransportBar(showSaveProfile: $showSaveProfile) }
    }

    @ViewBuilder
    private var banners: some View {
        if let prompt = model.resyncPrompt {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)
                Text(prompt)
                    .font(.callout)
                Spacer()
                Button("Quick Sync (2.5 s)") { model.quickResyncWithMacMic() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("Dismiss") { model.resyncPrompt = nil }
                    .controlSize(.small)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.14)))
        }

        if let hfp = model.hfpMicWarning {
            HStack(spacing: 10) {
                Image(systemName: "mic.slash.fill").foregroundStyle(.red)
                Text("macOS default input is \"\(hfp)\" — opening its microphone forces Bluetooth into low-quality mono HFP. Switch Sound › Input to MacBook Microphone.")
                    .font(.caption)
                Spacer()
                Button("Sound settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.12)))
        }

        if let layoutWarning = model.surroundLayoutWarning {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(layoutWarning + ". Check Audio MIDI Setup › Configure Speakers.")
                    .font(.caption)
                Spacer()
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.14)))
        }

        if let toast = model.autoSwitchToast {
            HStack(spacing: 10) {
                Image(systemName: "sparkles").foregroundStyle(.tint)
                Text("Switched to profile \"\(toast.name)\"").font(.callout)
                Spacer()
                Button("Undo") { model.undoAutoProfileSwitch() }
                    .controlSize(.small)
                Button {
                    model.autoSwitchToast = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.12)))
        }

        if model.running && !model.driverInstalled && !model.volumeKeysGranted {
            HStack(spacing: 10) {
                Image(systemName: "keyboard").foregroundStyle(.secondary)
                Text("Allow Accessibility permission so your Mac's F10/F11/F12 volume keys control SpeakerSync directly.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Enable volume keys") { model.requestVolumeKeyPermission() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
        }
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
            if model.driverInstalled {
                Label("HAL Driver", systemImage: "checkmark.shield.fill")
                    .foregroundStyle(.green)
                    .help("SpeakerSync.driver installed: native 7.1.4 Atmos, Lip-Sync, and keyboard volume keys active.")
            }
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

// MARK: - Transport / source / A-B-C bypass / profiles

struct TransportBar: ToolbarContent {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var profileStore: RoomProfileStore
    @Binding var showSaveProfile: Bool

    private enum ABChoice: Hashable {
        case surround, stereo, original
    }

    private var abBinding: Binding<ABChoice> {
        Binding(
            get: {
                if model.bypassMode == .originalBuiltIn { return .original }
                return model.upmix.mode == .surround ? .surround : .stereo
            },
            set: { choice in
                switch choice {
                case .surround:
                    model.bypassMode = .normal
                    model.upmix.mode = .surround
                case .stereo:
                    model.bypassMode = .normal
                    model.upmix.mode = .stereo
                case .original:
                    model.bypassMode = .originalBuiltIn
                }
            }
        )
    }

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
                    .frame(minWidth: 74)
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
                Divider()
                Section("Built-in test suite") {
                    Button("Channel walk (\(model.surroundFormat.rawValue))") { model.setChannelWalk(true) }
                    Button("Circling test sound") { model.setOrbit(true) }
                    Button("Pink noise (test)") { model.source = .noise }
                }
                Divider()
                Button("Audio file…") {
                    model.source = .file
                    model.pickFile()
                }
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

            // Instant A/B/C comparison pill (3D | Stereo | Original built-in)
            Picker("Compare", selection: abBinding) {
                Text("3D").tag(ABChoice.surround)
                Text("Stereo").tag(ABChoice.stereo)
                Text("Original").tag(ABChoice.original)
            }
            .pickerStyle(.segmented)
            .frame(width: 184)
            .help("Compare 3D Surround, Stereo, and Original (the Mac's own speakers alone, without the upmix, Room EQ or the other speakers). All modes are level-matched, so the comparison is fair.")

            // Profile switcher
            Menu {
                if profileStore.profiles.isEmpty {
                    Button("Create starter presets (Movies, Music, Late Night)") {
                        model.seedStarterProfilesIfEmpty()
                    }
                } else {
                    ForEach(profileStore.profiles) { p in
                        Button {
                            model.applyProfile(p.id)
                        } label: {
                            Label(p.name + (p.calibratedHere ? " · Calibrated here" : "") + (p.autoSwitch ? " · Auto" : ""),
                                  systemImage: p.id == profileStore.activeProfileID ? "checkmark" : p.icon)
                        }
                    }
                    Divider()
                    Menu("Manage profiles") {
                        ForEach(profileStore.profiles) { p in
                            Menu(p.name) {
                                Toggle("Auto-switch on Bluetooth connect", isOn: Binding(
                                    get: { p.autoSwitch },
                                    set: { profileStore.setAutoSwitch(p.id, enabled: $0) }
                                ))
                                Button("Delete \"\(p.name)\"", role: .destructive) {
                                    model.confirmDeleteProfile(p.id)
                                }
                            }
                        }
                    }
                }
                Divider()
                Button("Save current as profile…") { showSaveProfile = true }
            } label: {
                Label(profileStore.activeProfile?.name ?? "Profiles",
                      systemImage: profileStore.activeProfile?.icon ?? "slider.horizontal.3")
                    .labelStyle(.titleAndIcon)
            }
            .fixedSize()
        }
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 6) {
                Button {
                    model.masterMuted.toggle()
                } label: {
                    Image(systemName: model.masterMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(model.masterMuted ? .red : .secondary)
                }
                .buttonStyle(.plain)
                .help("Mute master output")
                Slider(value: $model.masterDB, in: -40...6)
                    .frame(width: 120)
                    .disabled(model.masterMuted)
                Text(model.masterMuted ? "Mute" : String(format: "%+.0f dB", model.masterDB))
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
        case .channelWalk: "dot.radiowaves.left.and.right"
        case .surround: "hifispeaker.2.fill"
        }
    }
}

struct SaveProfileSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var icon = "hifispeaker.2.fill"
    @State private var autoSwitch = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Room Profile").font(.title3.weight(.semibold))
            TextField("Profile name (e.g. Desk 3-Speaker, Late Night)", text: $name)
                .textFieldStyle(.roundedBorder)
            HStack(spacing: 8) {
                ForEach(RoomProfileStore.availableIcons, id: \.symbol) { item in
                    Button {
                        icon = item.symbol
                    } label: {
                        Image(systemName: item.symbol)
                            .frame(width: 30, height: 30)
                            .background(RoundedRectangle(cornerRadius: 8).fill(icon == item.symbol ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .help(item.name)
                }
            }
            Toggle("Auto-switch when these \(model.activeDevices.count) speakers connect", isOn: $autoSwitch)
                .font(.callout)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    model.saveCurrentAsProfile(name: name.isEmpty ? "Room Profile" : name, icon: icon, autoSwitch: autoSwitch)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 400)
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
    @State private var showFineTune = false

    private var config: Binding<SpeakerConfig> {
        Binding(get: { model.configs[device.uid] ?? SpeakerConfig() },
                set: { model.configs[device.uid] = $0 })
    }

    var body: some View {
        let c = config.wrappedValue
        let isDetached = model.detachedSpeakers[device.uid] != nil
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
                    HStack(spacing: 6) {
                        Text(device.name).font(.headline)
                        if isDetached {
                            Text("Reconnecting…")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.orange.opacity(0.2)))
                                .foregroundStyle(.orange)
                        }
                        if let filters = c.toneFilters, !filters.isEmpty, model.tone.on {
                            Text("\(filters.count) PEQ")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                .foregroundStyle(.secondary)
                        }
                    }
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
                .help("Play a few soft chimes on this speaker only")
                .accessibilityLabel("Identify speaker")
                .disabled(!model.running || !c.enabled)
            }
            if c.enabled {
                HStack(spacing: 14) {
                    labeled("Level") {
                        Slider(value: config.gainDB, in: -24...6)
                        Text(String(format: "%+.1f dB", c.gainDB)).monospacedDigit().frame(width: 58, alignment: .trailing)
                    }
                    Toggle(isOn: config.muted) { Image(systemName: "speaker.slash") }
                        .toggleStyle(.button)
                        .help("Mute")
                    LiveMeters { LevelBar(level: $0.slot[device.uid] ?? 0) }
                        .frame(width: 120, height: 6)
                }
                DisclosureGroup("Fine-tune", isExpanded: $showFineTune) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 18) {
                            labeled("Nudge") {
                                Slider(value: config.trimMs, in: -400...400, step: 1)
                                Stepper("", value: config.trimMs, in: -400...400, step: 1).labelsHidden()
                                    .help("Fine-tune 1 ms at a time")
                                Text(String(format: "%+.0f ms", c.trimMs)).monospacedDigit().frame(width: 56, alignment: .trailing)
                            }
                            if model.isBassSpeaker(device.uid) {
                                labeled("Bass") {
                                    Slider(value: Binding(get: { model.bass.levelDB },
                                                          set: { model.setSlotBass(device.uid, $0) }),
                                           in: -12...12, step: 0.5)
                                    Text(String(format: "%+.1f dB", model.bass.levelDB)).monospacedDigit().frame(width: 48, alignment: .trailing)
                                }
                                .help("This is the bass speaker: this sets the level of the deep bass it plays for everyone (the same control as Bass level in Calibration).")
                            } else {
                                labeled("Bass") {
                                    Slider(value: config.bassDB, in: AppModel.slotBassRange, step: 0.5)
                                    Text(String(format: "%+.0f dB", c.bassDB)).monospacedDigit().frame(width: 48, alignment: .trailing)
                                }
                                .help("This speaker's low end below ~250 Hz (±6 dB). Turn it down if the speaker sounds boomy or boxy, up if it sounds thin.")
                            }
                        }
                        HStack(spacing: 12) {
                            Text("Delay applied: ")
                                .foregroundStyle(.secondary)
                            + Text(String(format: "%.1f ms", model.effectiveDelays()[device.uid] ?? max(0, c.alignMs + c.trimMs))).bold()
                            + Text(model.calibratedSet.contains(device.uid) ? "  (measured)" : "  (estimated)")
                                .foregroundStyle(.secondary)
                            Spacer()
                            if device.outputChannels >= 2 {
                                Toggle("L/R pair", isOn: config.stereoPair)
                                    .toggleStyle(.checkbox)
                                    .help("Use this device's two channels as two separate speakers (good for the MacBook's left/right drivers). Leave off for single-box speakers.")
                            }
                            Button("Reset") {
                                config.wrappedValue.bassDB = 0
                                config.wrappedValue.trimMs = 0
                            }
                            .controlSize(.mini)
                            .disabled(c.bassDB == 0 && c.trimMs == 0)
                            .help("Reset Bass EQ and Nudge to 0")
                        }
                        .font(.caption)
                    }
                    .padding(.top, 6)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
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
    private let driverCmd = "./Scripts/install-driver.sh"
    private let blackholeCmd = "brew install --cask blackhole-16ch"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Real surround input (5.1 / 7.1 / Dolby Atmos)", systemImage: "hifispeaker.2.fill").font(.title2.weight(.semibold))
            Text("Apps never get the raw Dolby stream on a Mac — macOS decodes Atmos and renders it for whatever speaker layout the virtual output device reports.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)

            GroupBox("Recommended: Built-in SpeakerSync Virtual Driver") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Combines 7.1.4 Dolby Atmos, dynamic Video Lip-Sync, and native Mac keyboard volume keys (F10/F11/F12) in a single lightweight HAL driver:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text(driverCmd).font(.system(.callout, design: .monospaced))
                            .padding(6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(driverCmd, forType: .string)
                        }
                        if model.driverInstalled {
                            Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                        }
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Alternative: BlackHole 16ch") {
                HStack {
                    Text(blackholeCmd).font(.system(.callout, design: .monospaced))
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(blackholeCmd, forType: .string)
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text("Real surround comes from the TV app (5.1, sometimes 7.1.4), Apple Music Dolby Atmos (set Music › Settings › Playback › Dolby Atmos to Automatic), QuickTime and players like IINA or Infuse. Netflix, Disney+, Prime Video, Max and YouTube send only stereo on a Mac; SpeakerSync's 3D upmix spreads that around you. Press Start before you press play: apps choose stereo or surround when playback starts. Try Source › Channel Walk anytime to check the speakers.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Check again") { model.refreshDevices() }
                Spacer()
                if let d = model.surroundInputs.first(where: { $0.uid == SpeakerSyncDriver.uid }) ?? model.surroundInputs.first {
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
        .frame(width: 560)
    }
}

// MARK: - Seat picker (room profile = seat)

/// One-tap seat picker: each room profile is a seat ("Sofa", "At the Mac"…). Tapping one applies its
/// delays, levels and positions in one go and tells the renderer whether this seat was calibrated
/// where you sit (`UpmixSettings.seatCalibrated`). Right-click a seat to rename or delete it.
struct SeatPicker: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var profileStore: RoomProfileStore
    /// Menu bar popover: smaller controls, no footnote.
    var compact = false

    @State private var adding = false
    @State private var renamingID: UUID?
    @State private var draftName = ""
    @State private var draftIcon = "sofa.fill"
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(profileStore.profiles) { p in seatButton(p) }
                    Button {
                        startAdding()
                    } label: {
                        Label("New seat", systemImage: "plus")
                            .labelStyle(.iconOnly)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Capsule().fill(Color.secondary.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .help("Save the current setup as a new seat (e.g. after calibrating there)")
                }
                .padding(.vertical, 1)
            }
            if adding || renamingID != nil { nameEditor }
            if !compact {
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .controlSize(compact ? .small : .regular)
    }

    private var statusText: String {
        let calibrated = model.upmix.seatCalibrated ?? false
        let seat = profileStore.activeProfile?.name
        let head: String
        if let seat {
            head = calibrated ? "\(seat): calibrated at this seat. If you move, pick your new seat here so sound stays placed around you." : "\(seat): not calibrated at this seat yet — sit there and calibrate with the iPhone (or turn around once) for the full effect."
        } else {
            head = calibrated ? "Calibrated where you sit. Tap + to save it as a seat." : "Pick your seat, or tap + to save one after calibrating there."
        }
        return head + " Quick 2.5s uses the Mac's mic: most accurate when you're sitting at the Mac."
    }

    private func seatButton(_ p: RoomProfile) -> some View {
        let active = p.id == profileStore.activeProfileID
        return Button {
            model.applyProfile(p.id)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: p.icon)
                Text(p.name).lineLimit(1)
                if p.calibratedHere {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.green))
                        .help("Calibrated at this seat")
                }
            }
            .font(compact ? .caption.weight(active ? .semibold : .regular) : .callout.weight(active ? .semibold : .regular))
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(active ? Color.accentColor : Color.secondary.opacity(0.12)))
            .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Rename…") {
                adding = false
                renamingID = p.id
                draftName = p.name
                nameFocused = true
            }
            Button("Delete \"\(p.name)\"", role: .destructive) {
                model.confirmDeleteProfile(p.id)
            }
        }
    }

    private var nameEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField(adding ? "Seat name (Sofa, At the Mac…)" : "New name", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .onSubmit(commit)
                Button("Cancel") { adding = false; renamingID = nil }
                Button(adding ? "Save" : "Rename", action: commit)
                    .buttonStyle(.borderedProminent)
                    .disabled(draftName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if adding {
                HStack(spacing: 6) {
                    ForEach(RoomProfileStore.seatSuggestions, id: \.name) { s in
                        Button {
                            draftName = s.name
                            draftIcon = s.symbol
                        } label: {
                            Label(s.name, systemImage: s.symbol)
                                .font(.caption)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(Capsule().fill(draftIcon == s.symbol ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.10)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func startAdding() {
        renamingID = nil
        adding = true
        draftName = ""
        draftIcon = "sofa.fill"
        nameFocused = true
    }

    private func commit() {
        let name = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let id = renamingID {
            model.renameProfile(id, to: name)
        } else if adding {
            model.saveSeat(name: name, icon: draftIcon)
        }
        adding = false
        renamingID = nil
    }
}

/// Dismissible placement tip after the turn-around pass (e.g. a wide gap across your left side).
struct SpeakerHintBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let hint = model.speakerHint {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lightbulb.fill").foregroundStyle(.yellow)
                Text(hint)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button {
                    model.dismissSpeakerHint()
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Hide this tip")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.12)))
        }
    }
}
