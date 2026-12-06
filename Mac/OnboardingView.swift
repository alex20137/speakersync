import SwiftUI

extension Notification.Name {
    static let speakerSyncShowOnboarding = Notification.Name("SpeakerSyncShowOnboarding")
}

/// Guided 4-step setup wizard shown on first launch (and re-openable anytime from the toolbar or Help menu).
struct OnboardingView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var onComplete: () -> Void

    enum Step: Int, CaseIterable {
        case speakers, driver, placement, calibrate

        var title: String {
            switch self {
            case .speakers: "Pick your speakers"
            case .driver: "Virtual audio driver (optional)"
            case .placement: "Where are your speakers?"
            case .calibrate: "Sync & calibrate"
            }
        }
    }

    @State private var step: Step = .speakers
    @State private var copiedDriverCmd = false
    private let driverCmd = "./Scripts/install-driver.sh"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            Group {
                switch step {
                case .speakers: speakersStep
                case .driver: driverStep
                case .placement: placementStep
                case .calibrate: calibrateStep
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            footer
        }
        .frame(width: 660, height: 560)
    }

    // MARK: - Header & Footer

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 10) {
                    Image(systemName: "hifispeaker.2.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Welcome to SpeakerSync").font(.headline)
                        Text(step.title).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Skip") {
                    onComplete()
                    dismiss()
                }
                .controlSize(.small)
            }

            HStack(spacing: 6) {
                ForEach(Step.allCases, id: \.rawValue) { s in
                    Capsule()
                        .fill(s.rawValue <= step.rawValue ? Color.accentColor : Color.secondary.opacity(0.25))
                        .frame(height: 4)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var footer: some View {
        HStack {
            if let prev = Step(rawValue: step.rawValue - 1) {
                Button("Back") { step = prev }
            }
            Spacer()
            Text("Step \(step.rawValue + 1) of \(Step.allCases.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if let next = Step(rawValue: step.rawValue + 1) {
                Button("Next") { step = next }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Finish & Explore") {
                    onComplete()
                    dismiss()
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    // MARK: - Step 1: Pick speakers

    private var speakersStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose 2 or more speakers to sync together (built-in, Bluetooth, USB, or AirPlay).")
                .foregroundStyle(.secondary)

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(model.devices) { d in
                        speakerPickRow(d)
                    }
                    if model.devices.isEmpty {
                        Text("No output devices found. Pair your speakers in Bluetooth Settings and press Refresh.")
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 24)
                    }
                }
            }
            .frame(maxHeight: 210)

            HStack(spacing: 10) {
                Button {
                    model.refreshDevices()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                Button("Open Bluetooth Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Spacer()
                if model.activeDevices.count < 2 {
                    Text("Enable at least 2 speakers to sync them together.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .controlSize(.small)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Bass speaker size").font(.callout.weight(.medium))
                    Spacer()
                    Picker("Bass speaker size", selection: $model.bass.protection) {
                        Text("Compact / BT").tag(BassProtection.strong)
                        Text("Medium").tag(BassProtection.gentle)
                        Text("Sub / Large").tag(BassProtection.off)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 270)
                }
                Text("Protects small portable speakers from popping on sudden bass drops; pick Sub / Large for powered subwoofers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func speakerPickRow(_ d: AudioDeviceInfo) -> some View {
        let enabled = Binding<Bool>(
            get: { model.configs[d.uid]?.enabled ?? false },
            set: { val in
                var cfg = model.configs[d.uid] ?? SpeakerConfig()
                cfg.enabled = val
                model.configs[d.uid] = cfg
            }
        )
        return HStack(spacing: 12) {
            Toggle("", isOn: enabled)
                .toggleStyle(.switch)
                .labelsHidden()
            Image(systemName: d.symbol)
                .font(.title3)
                .frame(width: 26)
                .foregroundStyle(enabled.wrappedValue ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            VStack(alignment: .leading, spacing: 2) {
                Text(d.name).font(.callout.weight(.medium))
                Text("\(d.transportName) · \(d.outputChannels) ch · reports \(Int(d.latencyMs)) ms")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(enabled.wrappedValue ? 0.5 : 0.25)))
    }

    // MARK: - Step 2: Virtual audio driver

    private var driverStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.driverInstalled {
                GroupBox {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.title2)
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("SpeakerSync.driver is installed")
                                .font(.headline)
                            Text("Native 7.1.4 Dolby Atmos surround input, automatic Video Lip-Sync, Mac keyboard volume keys (F10/F11/F12), and system alert routing are active.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("SpeakerSync works right away using macOS System Audio capture. Installing the lightweight virtual HAL driver unlocks extra features:")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Automatic video lip-sync (Netflix, YouTube, QuickTime, IINA)", systemImage: "film")
                        Label("True 5.1 / 7.1 / 7.1.4 Dolby Atmos surround input (Apple TV, Music)", systemImage: "hifispeaker.2.fill")
                        Label("Native Mac keyboard volume keys & HUD + system alert routing", systemImage: "speaker.wave.3")
                    }
                    .font(.callout)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Installed via DMG? Open \"Install Driver.command\" inside the SpeakerSync disk image. Building from source? Run once in Terminal from the repo folder:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text(driverCmd)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
                        Button(copiedDriverCmd ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(driverCmd, forType: .string)
                            copiedDriverCmd = true
                        }
                        Spacer()
                        Button("Check again") { model.refreshDevices() }
                    }
                }
            }

            Spacer()

            Text("You can also install or manage the driver anytime via Source › Surround input in the toolbar.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Step 3: Place speakers

    private var placementStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Drag each speaker around the listening circle to match your room.")
                    .foregroundStyle(.secondary)
                Spacer()
                if !model.running && !model.activeDevices.isEmpty {
                    Button("Start audio to test chimes") { model.start() }
                        .controlSize(.small)
                }
            }

            StageView()
                .frame(height: 270)

            if !model.activeDevices.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.activeDevices) { d in
                            Button {
                                model.identify(d.uid)
                            } label: {
                                Label(d.name, systemImage: "dot.radiowaves.left.and.right")
                                    .lineLimit(1)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!model.running)
                            .help(model.running ? "Play a gentle chime on \(d.name) only" : "Press Start audio to chime this speaker")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Step 4: Calibrate

    private var calibrateStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("SpeakerSync plays brief chirps to measure each speaker's exact delay so audio lands together with zero echo.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 14) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Mac Microphone (~15 s)", systemImage: "laptopcomputer")
                            .font(.headline)
                        Text("Measures sub-millisecond speaker alignment right from your Mac's built-in mic — no extra device required.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("iPhone Remote (Best)", systemImage: "iphone.radiowaves.left.and.right")
                            .font(.headline)
                        Text("Sit in your listening spot for timing, loudness matching, Schroeder Room EQ, and automatic speaker angles.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !model.phones.isEmpty {
                            Label("Connected: \(model.phones.joined(separator: ", "))", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else if let addr = model.remoteAddress {
                            Text("Same Wi-Fi · Manual IP: \(addr)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
                }
            }

            HStack(spacing: 12) {
                Button {
                    onComplete()
                    dismiss()
                    model.beginCalibration(verify: false, phone: nil)
                } label: {
                    Label("Start & Calibrate with Mac Mic", systemImage: "waveform.badge.mic")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.activeDevices.isEmpty)

                Spacer()
            }

            Text("Tip: Calibration chirps play at 40% volume. You can re-run Quick Sync (Mac mic) or Full Calibration anytime from the right sidebar.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
