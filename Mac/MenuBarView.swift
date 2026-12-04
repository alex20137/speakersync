import SwiftUI

/// Compact AV-receiver popover hosted inside macOS `MenuBarExtra(.window)`.
struct MenuBarView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var profileStore: RoomProfileStore
    @Environment(\.openWindow) private var openWindow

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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header: Status + Start/Stop
            HStack(spacing: 10) {
                Circle()
                    .fill(model.running ? Color.green : (model.starting ? Color.yellow : Color.secondary))
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 1) {
                    Text(headerTitle).font(.headline).lineLimit(1)
                    Text(headerSubtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button {
                    model.toggle()
                } label: {
                    Label(model.running ? "Stop" : (model.starting ? "Starting" : "Start"),
                          systemImage: model.running ? "stop.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(model.running ? .red : .accentColor)
                .controlSize(.small)
            }

            // Actionable banners (BT reconnect / HFP mic trap / Accessibility)
            if let prompt = model.resyncPrompt {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(prompt).font(.caption).lineLimit(2)
                    Spacer()
                    Button("Quick Sync") { model.quickResyncWithMacMic() }
                        .controlSize(.mini)
                        .buttonStyle(.borderedProminent)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.14)))
            }

            if let hfp = model.hfpMicWarning {
                HStack(spacing: 8) {
                    Image(systemName: "mic.slash.fill").foregroundStyle(.red)
                    Text("Input mic is \(hfp) (HFP mono risk)").font(.caption).lineLimit(2)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.12)))
            }

            if let layoutWarning = model.surroundLayoutWarning {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(layoutWarning).font(.caption).lineLimit(2)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.14)))
            }

            Divider()

            // Master volume + Mute
            HStack(spacing: 8) {
                Button {
                    model.masterMuted.toggle()
                } label: {
                    Image(systemName: model.masterMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(model.masterMuted ? .red : .secondary)
                        .frame(width: 20)
                }
                .buttonStyle(.plain)
                Slider(value: $model.masterDB, in: -40...6)
                    .disabled(model.masterMuted)
                Text(model.masterMuted ? "Mute" : String(format: "%+.0f dB", model.masterDB))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 46, alignment: .trailing)
            }

            // Instant A/B/C Mode
            Picker("Mode", selection: abBinding) {
                Text("3D").tag(ABChoice.surround)
                Text("Stereo").tag(ABChoice.stereo)
                Text("Original").tag(ABChoice.original)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("Original: the Mac's own speakers alone, without the upmix, Room EQ or the other speakers. All modes are level-matched, so louder never wins by default.")

            // Profile + Source
            HStack {
                Text("Profile").font(.caption).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
                Menu {
                    if profileStore.profiles.isEmpty {
                        Button("Create starter presets") { model.seedStarterProfilesIfEmpty() }
                    } else {
                        ForEach(profileStore.profiles) { p in
                            Button {
                                model.applyProfile(p.id)
                            } label: {
                                Label(p.name, systemImage: p.id == profileStore.activeProfileID ? "checkmark" : p.icon)
                            }
                        }
                    }
                } label: {
                    HStack {
                        Text(profileStore.activeProfile?.name ?? "Custom")
                            .lineLimit(1)
                        Spacer()
                    }
                }
                .controlSize(.small)
            }

            HStack {
                Text("Source").font(.caption).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
                Menu {
                    Button("System audio") { model.source = .system }
                    if !model.surroundInputs.isEmpty {
                        Divider()
                        ForEach(model.surroundInputs) { d in
                            Button("Surround: \(d.name)") { model.source = .surround(d.uid, d.name) }
                        }
                    }
                    Divider()
                    Button(model.source == .channelWalk ? "Stop Channel Walk" : "Channel Walk (\(model.surroundFormat.rawValue))") {
                        model.setChannelWalk(model.source != .channelWalk)
                    }
                    Button(model.source == .orbit ? "Stop Circling Sound" : "Circling Test Sound") {
                        model.setOrbit(model.source != .orbit)
                    }
                } label: {
                    HStack {
                        Text(model.source.label).lineLimit(1)
                        Spacer()
                    }
                }
                .controlSize(.small)
            }

            // Quick receiver toggles
            HStack(spacing: 14) {
                Toggle("Lip-sync", isOn: $model.lipSyncOn)
                    .toggleStyle(.checkbox)
                Toggle("Bass spk", isOn: $model.bass.on)
                    .toggleStyle(.checkbox)
                Spacer()
                if !model.phones.isEmpty {
                    Label(model.phones.count == 1 ? "iPhone" : "\(model.phones.count) iPhones", systemImage: "iphone")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)

            if !model.driverInstalled && !model.volumeKeysGranted {
                Button {
                    model.requestVolumeKeyPermission()
                } label: {
                    Label("Enable F10/F11/F12 volume keys…", systemImage: "keyboard")
                        .font(.caption)
                }
                .buttonStyle(.link)
            }

            Divider()

            Toggle("Hide Dock icon when window is closed", isOn: $model.hideDockIcon)
                .toggleStyle(.checkbox)
                .font(.caption)

            HStack {
                Button("Open SpeakerSync…") {
                    NSApp.setActivationPolicy(.regular)
                    openWindow(id: "main")
                    NSApp.activate()
                }
                .keyboardShortcut("o", modifiers: .command)
                Spacer()
                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 316)
    }

    private var headerTitle: String {
        if !model.running { return model.starting ? "Starting…" : "SpeakerSync Stopped" }
        if model.bypassMode == .originalBuiltIn { return "Original (Bypass)" }
        if model.source.isSurround { return "Surround · \(model.surroundFormat.rawValue)" }
        if model.source == .channelWalk { return "Channel Walk · \(model.surroundFormat.rawValue)" }
        return model.upmix.mode == .surround ? "3D Surround (\(model.upmixPreset.label))" : "Stereo"
    }

    private var headerSubtitle: String {
        if !model.running { return "\(model.activeDevices.count) speaker\(model.activeDevices.count == 1 ? "" : "s") ready" }
        let delay = model.videoDelayMs > 0 ? String(format: " · lip-sync %.0f ms", model.videoDelayMs) : ""
        let bt = model.bluetoothAddedMs.map { String(format: " · Bluetooth adds ~%.0f ms", $0) } ?? ""
        return "\(model.activeUIDs.count) speakers · \(Int(model.engine.sampleRate / 1000)) kHz\(delay)\(bt)"
    }
}
