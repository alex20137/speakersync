import SwiftUI

struct CalibrationPanel: View {
    @EnvironmentObject var model: AppModel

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
                    Text("Put the Mac roughly where you sit. Plays a few chirps on each speaker, one at a time.")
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

            Toggle("Match loudness when calibrating", isOn: $model.matchLevels)
                .help("Turns louder speakers down so all of them reach you at the same level")

            if !model.lastMeasurements.isEmpty {
                results
            }

            Divider()

            Text("Mix").font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Left/Right width")
                    Spacer()
                    Text(String(format: "%.0f%%", model.width * 100)).monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: $model.width, in: 0...2)
                Text("Above 100% pushes the side speakers wider while the center keeps the full stereo image.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Picker("Clock", selection: Binding(get: { model.clockUID ?? "" }, set: { model.clockUID = $0.isEmpty ? nil : $0 })) {
                Text("Automatic (built-in)").tag("")
                ForEach(model.activeDevices) { d in Text(d.name).tag(d.uid) }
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
            Label("Calibrated — speakers aligned", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed(let msg):
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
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
                        Image(systemName: m.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(m.ok ? .green : .red)
                            .help(String(format: "SNR %.0f dB, spread %.1f ms", m.snrDB, m.jitterMs))
                    }
                    .font(.callout)
                }
            }
        }
    }
}
