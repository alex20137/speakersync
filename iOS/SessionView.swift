import SwiftUI

struct SessionView: View {
    @EnvironmentObject var model: RemoteModel
    @State private var placing = false

    var body: some View {
        NavigationStack {
            List {
                if let st = model.state, !st.slots.isEmpty {
                    Section {
                        Button {
                            placing = true
                        } label: {
                            Label("Place speakers by pointing", systemImage: "location.north.circle")
                                .font(.headline)
                        }
                    } footer: {
                        Text("Step 1: from your seat, point the phone at each speaker while it plays. The Mac's map is set for you.")
                    }
                    .sheet(isPresented: $placing) {
                        PlaceSpeakersView(slots: st.slots)
                            .environmentObject(model)
                    }
                }

                Section {
                    CalibrateCard()
                } footer: {
                    Text("Step 2: sit where you normally listen, hold the phone at ear height and keep the room quiet. Each speaker plays a few chirps in turn; your phone works out how late each one arrives.")
                }

                if !model.lastResult.isEmpty {
                    Section("Measured at your seat") {
                        ForEach(model.lastResult) { m in
                            HStack {
                                Image(systemName: m.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                    .foregroundStyle(m.ok ? .green : .red)
                                Text(m.name).lineLimit(1)
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(String(format: "+%.1f ms", m.offsetMs)).monospacedDigit()
                                    Text(String(format: "%.1f dB", m.levelDB))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                            }
                        }
                    }
                }

                if let s = model.state {
                    Section {
                        ForEach(s.slots) { slot in
                            SlotRow(slot: slot)
                        }
                        if s.slots.isEmpty {
                            Text("No speakers are turned on in the Mac app.")
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Speakers")
                    } footer: {
                        Text("Nudge a speaker later (+) if it sounds early, earlier (−) if it sounds late. Tap the waves to hear which speaker is which.")
                    }

                    Section {
                        SoundFieldControls(upmix: s.upmix)
                        Toggle(isOn: Binding(get: { s.orbitTest }, set: { model.send(.orbitTest($0)) })) {
                            Label("Circling test sound", systemImage: "arrow.triangle.2.circlepath")
                        }
                    } header: {
                        Text("Sound field")
                    } footer: {
                        Text("The circling sound should travel smoothly around you. If it jumps or skips a spot, move that speaker on the Mac's map.")
                    }

                    Section("Playback") {
                        Toggle(isOn: Binding(get: { s.running }, set: { model.send(.setRunning($0)) })) {
                            Label(s.running ? "Playing · \(s.sourceName)" : "Stopped", systemImage: s.running ? "play.circle.fill" : "stop.circle")
                        }
                        MasterSlider(db: s.masterDB)
                    }
                }
            }
            .navigationTitle(model.connectedName ?? "SpeakerSync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Disconnect") { model.disconnect() }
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
                    ProgressView(value: min(1, ctx.date.timeIntervalSince(start) / duration))
                        .tint(.red)
                }
            }
            Button {
                model.calibrate(verify: false)
            } label: {
                Text("Calibrate")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.calib.busy)

            Button {
                model.calibrate(verify: true)
            } label: {
                Text("Verify & fine-tune")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(model.calib.busy || model.state?.calibrated != true)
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
        case .analyzing: "Analyzing…"
        case .sent: "Applying on the Mac…"
        case .applied: "Synced!"
        case .failed: "Calibration failed"
        }
    }

    private var subtitle: String {
        switch model.calib {
        case .idle: model.state?.calibrated == true ? "Run Verify to double-check from your seat." : "Takes about 12 seconds."
        case .requesting: "Starting the microphone."
        case .recording: "Each speaker chirps in turn."
        case .analyzing: "Finding each chirp's arrival time."
        case .sent: "Sending delays to your Mac."
        case .applied: "Delays and levels were applied on your Mac."
        case .failed(let msg): msg
        }
    }
}

struct SlotRow: View {
    @EnvironmentObject var model: RemoteModel
    let slot: SlotInfo
    @State private var gain: Double = 0
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: slot.isBluetooth ? "hifispeaker.fill" : "laptopcomputer")
                    .foregroundStyle(.tint)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(slot.name).font(.body.weight(.medium)).lineLimit(1)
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
                Button {
                    model.send(.setMuted(slotID: slot.id, muted: !slot.muted))
                } label: {
                    Image(systemName: slot.muted ? "speaker.slash.fill" : "speaker.wave.2")
                        .foregroundStyle(slot.muted ? .red : .accentColor)
                }
                .buttonStyle(.borderless)
            }
            Stepper {
                HStack {
                    Text("Nudge")
                    Spacer()
                    Text(String(format: "%+.0f ms", slot.trimMs)).monospacedDigit().foregroundStyle(.secondary)
                }
            } onIncrement: {
                model.send(.setTrim(slotID: slot.id, trimMs: min(400, slot.trimMs + 5)))
            } onDecrement: {
                model.send(.setTrim(slotID: slot.id, trimMs: max(-400, slot.trimMs - 5)))
            }
            HStack {
                Text("Level").frame(width: 50, alignment: .leading)
                Slider(value: $gain, in: -24...6) { editing = $0 }
                Text(String(format: "%+.0f dB", gain)).monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
            }
        }
        .padding(.vertical, 4)
        .onAppear { gain = slot.gainDB }
        .onChange(of: slot.gainDB) { _, v in if !editing { gain = v } }
        .onChange(of: gain) { _, v in if editing { model.send(.setGain(slotID: slot.id, gainDB: v)) } }
    }
}

struct MasterSlider: View {
    @EnvironmentObject var model: RemoteModel
    let db: Double
    @State private var value: Double = 0
    @State private var editing = false

    var body: some View {
        HStack {
            Image(systemName: "speaker.fill").foregroundStyle(.secondary)
            Slider(value: $value, in: -40...6) { editing = $0 }
            Text(String(format: "%+.0f dB", value)).monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
        }
        .onAppear { value = db }
        .onChange(of: db) { _, v in if !editing { value = v } }
        .onChange(of: value) { _, v in if editing { model.send(.setMaster(db: v)) } }
    }
}

struct SoundFieldControls: View {
    @EnvironmentObject var model: RemoteModel
    let upmix: UpmixSettings
    @State private var local = UpmixSettings()
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Mode", selection: Binding(get: { local.mode }, set: { local.mode = $0; push() })) {
                ForEach(UpmixMode.allCases) { m in Text(m.label).tag(m) }
            }
            .pickerStyle(.segmented)
            row("Stage width", "\(Int(local.stageWidth))°", value: \.stageWidth, range: 20...150)
            if local.mode == .surround {
                row("Surround", "\(Int(local.surroundLevel * 100))%", value: \.surroundLevel, range: 0...1.5)
                row("Rear steering", "\(Int(local.rearSteering * 100))%", value: \.rearSteering, range: 0...1)
            }
            Toggle("Bass to all speakers", isOn: Binding(get: { local.bassToAll }, set: { local.bassToAll = $0; push() }))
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
