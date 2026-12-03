import SwiftUI

struct SessionView: View {
    @EnvironmentObject var model: RemoteModel
    @State private var finding = false
    @State private var checking = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    CalibrateCard()
                } footer: {
                    Text("Step 1: sit where you normally listen, hold the phone at ear height and keep the room quiet. Each speaker plays a few chirps and a sweep in turn. That sets timing, loudness, tone matching and the bass speaker in one go, then finds where each speaker is.")
                }

                if let st = model.state, st.slots.count >= 2 {
                    Section {
                        Button {
                            finding = true
                        } label: {
                            Label("Find speaker positions", systemImage: "scope")
                                .font(.headline)
                        }
                        .disabled(!st.running)
                    } footer: {
                        Text("Step 2 (starts by itself after calibrating): hold the phone sideways like filming the front, then turn a quarter to your right. Its microphones hear which way each speaker is.")
                    }
                }

                if let st = model.state, st.slots.count >= 2 {
                    Section {
                        Button {
                            checking = true
                        } label: {
                            Label("Surround check", systemImage: "dot.radiowaves.left.and.right")
                                .font(.headline)
                        }
                        .disabled(!st.running)
                    } footer: {
                        Text("Step 3: noise goes around you, one speaker at a time. Even out any that sound louder or quieter.")
                    }
                    .sheet(isPresented: $checking) {
                        SurroundCheckSheet()
                            .environmentObject(model)
                    }
                }

                if !model.lastResult.isEmpty {
                    Section("Measured at your seat") {
                        ForEach(model.lastResult) { m in
                            HStack {
                                Image(systemName: m.statusSymbol)
                                    .foregroundStyle(!m.ok ? .red : m.driftMsPerSec != nil ? .yellow : .green)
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
            .sheet(isPresented: $finding) {
                FindPositionsView()
                    .environmentObject(model)
            }
            .onChange(of: model.calib) { old, new in
                // Like a receiver's setup: right after a full calibration, go on to the positions.
                if old == .sent, new == .applied, model.calibIsFull,
                   let st = model.state, st.slots.count >= 2, st.running {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { finding = true }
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

/// Receiver-style surround check from the listening seat: noise visits each speaker in turn.
struct SurroundCheckSheet: View {
    @EnvironmentObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @State private var current = 0
    @State private var hold = false
    @State private var timer: Timer?

    private var slots: [SlotInfo] { model.state?.slots ?? [] }

    var body: some View {
        NavigationStack {
            List {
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
                    Text("Each speaker plays noise for a moment. They should sound equally loud and come from where they are. Tap a speaker to jump to it.")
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
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func advance(_ remote: RemoteModel) {
        let n = remote.state?.slots.count ?? 0
        guard n > 0 else { return }
        if !hold { current = (current + 1) % n }
        if let s = remote.state?.slots[min(current, n - 1)] { remote.send(.identify(slotID: s.id)) }
    }

    private func play(_ i: Int) {
        guard i < slots.count else { return }
        current = i
        model.send(.identify(slotID: slots[i].id))
    }

    private func setGain(_ slot: SlotInfo, _ db: Double) {
        model.send(.setGain(slotID: slot.id, gainDB: max(-30, min(6, db))))
    }
}
