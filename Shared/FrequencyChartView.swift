import SwiftUI
import Charts

/// Input data for one speaker's measured and predicted post-EQ frequency response.
/// Works seamlessly with both legacy 9-band graphic EQ (`graphicGainsDB`) and
/// Schroeder-aware parametric IIR filters (`eqDeltaDB` pre-evaluated at `frequencies`).
struct FrequencyCurveSeries: Identifiable, Equatable {
    let id: String
    let name: String
    /// Analysis frequencies (Hz); defaults to `ToneMatch.analysisBands` (1/3-octave, 40 Hz–16 kHz).
    var frequencies: [Double] = ToneMatch.analysisBands
    /// Measured response per frequency in dB (`nil` = below room noise floor).
    /// May be raw or already midrange-normalized; `FrequencyChartView` normalizes automatically when `alreadyNormalized == false`.
    var measuredDB: [Double?]
    var alreadyNormalized: Bool = false
    /// Optional legacy 9-band octave peaking EQ gains (`ToneMatch.eqBands`).
    var graphicGainsDB: [Double]? = nil
    /// Optional pre-evaluated EQ correction curve (dB) aligned 1:1 with `frequencies` (e.g. from parametric biquads).
    /// Takes precedence over `graphicGainsDB` when present.
    var eqDeltaDB: [Double]? = nil
    /// Optional usable bandwidth (Hz) outside which the speaker rolls off (shaded on single-speaker view).
    var usableRangeHz: ClosedRange<Double>? = nil
    /// Optional sample rate for computing `graphicGainsDB` transfer function.
    var sampleRate: Double = 48000

    /// Midrange-normalized measured response (0 dB ≈ 300 Hz–3.2 kHz mean).
    func normalizedMeasured() -> [Double?] {
        if alreadyNormalized { return measuredDB }
        if frequencies == ToneMatch.analysisBands, let n = ToneMatch.normalized(measuredDB) {
            return n
        }
        let midVals = zip(frequencies, measuredDB).compactMap { f, v -> Double? in
            guard f >= 300, f <= 3200 else { return nil }
            return v
        }
        guard !midVals.isEmpty else { return measuredDB }
        let mean = midVals.reduce(0, +) / Double(midVals.count)
        return measuredDB.map { $0.map { $0 - mean } }
    }

    /// EQ gain contribution (dB) at index `i` (frequency `frequencies[i]`).
    func eqGainDB(at index: Int) -> Double {
        if let delta = eqDeltaDB, index < delta.count {
            return delta[index]
        }
        if let gains = graphicGainsDB, !gains.isEmpty, index < frequencies.count {
            return ToneMatch.responseDB(gains: gains, at: frequencies[index], sampleRate: sampleRate)
        }
        return 0
    }

    /// Predicted post-EQ response (`measured + eqDelta`) per frequency.
    func predictedAfter(eqEnabled: Bool) -> [Double?] {
        let base = normalizedMeasured()
        guard eqEnabled else { return base }
        return base.indices.map { i in
            guard let b = base[i] else { return nil }
            return b + eqGainDB(at: i)
        }
    }

    /// Inferred usable range (Hz) when not explicitly provided.
    func resolvedUsableRangeHz() -> ClosedRange<Double>? {
        if let usableRangeHz { return usableRangeHz }
        let norm = normalizedMeasured()
        guard frequencies == ToneMatch.analysisBands else { return nil }
        let idxRange = ToneMatch.usableRange(norm)
        guard idxRange.lowerBound < frequencies.count, idxRange.upperBound < frequencies.count else { return nil }
        return frequencies[idxRange.lowerBound]...frequencies[idxRange.upperBound]
    }
}

/// Interactive Audyssey / REW-style logarithmic frequency response graph (40 Hz–16 kHz)
/// shared across macOS 14+ and iOS 17+.
struct FrequencyChartView: View {
    let series: [FrequencyCurveSeries]
    /// Optional target curve aligned to `ToneMatch.analysisBands` (e.g. Harman / Flat / Group average).
    /// When `nil`, the group average across `series` is computed automatically.
    var targetDB: [Double?]? = nil
    var targetLabel: String = "Target"
    /// Optional bass crossover frequency (Hz) drawn as a vertical rule mark.
    var crossoverHz: Double? = nil
    var eqEnabled: Bool = true
    var height: CGFloat = 220

    @State private var selectedSpeakerID: String? = nil // nil = All speakers
    @State private var showBefore = true
    @State private var showAfter = true
    @State private var showTarget = true
    @State private var inspectedFreq: Double? = nil

    private static let majorTicks: [Double] = [50, 100, 250, 500, 1000, 2000, 4000, 8000, 16000]
    private static let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal, .indigo, .mint]

    private struct ChartPoint: Identifiable {
        let id: String
        let seriesKey: String
        let speakerName: String
        let kind: Kind
        let freq: Double
        let db: Double

        enum Kind: String { case before, after, target }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if series.isEmpty {
                Text("Run a full calibration with sweeps to inspect each speaker's frequency response.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                speakerPicker
                controlsRow
                chartBody
                inspectionReadout
            }
        }
    }

    private var speakerPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip(title: "All", color: nil, active: selectedSpeakerID == nil) {
                    selectedSpeakerID = nil
                }
                ForEach(Array(series.enumerated()), id: \.element.id) { idx, item in
                    chip(
                        title: item.name,
                        color: color(for: idx),
                        active: selectedSpeakerID == item.id
                    ) {
                        selectedSpeakerID = item.id
                    }
                }
            }
        }
    }

    private func chip(title: String, color: Color?, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let color {
                    Circle().fill(color).frame(width: 7, height: 7)
                }
                Text(title).lineLimit(1)
            }
            .font(.caption.weight(active ? .semibold : .regular))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(active ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.10))
            )
            .overlay(
                Capsule().strokeBorder(active ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var controlsRow: some View {
        HStack(spacing: 12) {
            legendToggle("Before", dashed: true, isOn: $showBefore)
            legendToggle(eqEnabled ? "After EQ" : "Current", dashed: false, isOn: $showAfter)
            legendToggle(targetLabel, dotted: true, isOn: $showTarget)
            Spacer()
            if let xover = crossoverHz {
                Label("\(Int(xover)) Hz X-over", systemImage: "line.diagonal")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func legendToggle(_ title: String, dashed: Bool = false, dotted: Bool = false, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 5) {
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 4))
                    p.addLine(to: CGPoint(x: 16, y: 4))
                }
                .stroke(
                    isOn.wrappedValue ? Color.primary : Color.secondary.opacity(0.4),
                    style: StrokeStyle(
                        lineWidth: dashed || dotted ? 1.5 : 2.2,
                        dash: dotted ? [2, 2] : (dashed ? [4, 2.5] : [])
                    )
                )
                .frame(width: 16, height: 8)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(isOn.wrappedValue ? .primary : .tertiary)
            }
        }
        .buttonStyle(.plain)
    }

    private var activeSeries: [(index: Int, item: FrequencyCurveSeries)] {
        let indexed = Array(series.enumerated()).map { (index: $0.offset, item: $0.element) }
        if let id = selectedSpeakerID {
            let filtered = indexed.filter { $0.item.id == id }
            if !filtered.isEmpty { return filtered }
        }
        return indexed
    }

    private var resolvedTarget: [(freq: Double, db: Double)] {
        let freqs = series.first?.frequencies ?? ToneMatch.analysisBands
        if let targetDB, targetDB.count == freqs.count {
            return zip(freqs, targetDB).compactMap { f, v in v.map { (f, $0) } }
        }
        let norms = series.map { $0.normalizedMeasured() }
        return freqs.indices.compactMap { b in
            let vals = norms.compactMap { b < $0.count ? $0[b] : nil }
            guard !vals.isEmpty else { return nil }
            return (freqs[b], vals.reduce(0, +) / Double(vals.count))
        }
    }

    private var chartBody: some View {
        let active = activeSeries
        let singleUsable = active.count == 1 ? active[0].item.resolvedUsableRangeHz() : nil
        let targetPts = showTarget ? resolvedTarget : []

        return Chart {
            // Roll-off shading when inspecting a single speaker
            if let usable = singleUsable {
                if usable.lowerBound > 40 {
                    RectangleMark(
                        xStart: .value("LowStart", 40.0),
                        xEnd: .value("LowEnd", usable.lowerBound),
                        yStart: .value("YMin", -18.0),
                        yEnd: .value("YMax", 12.0)
                    )
                    .foregroundStyle(.secondary.opacity(0.08))
                }
                if usable.upperBound < 16000 {
                    RectangleMark(
                        xStart: .value("HiStart", usable.upperBound),
                        xEnd: .value("HiEnd", 16000.0),
                        yStart: .value("YMin", -18.0),
                        yEnd: .value("YMax", 12.0)
                    )
                    .foregroundStyle(.secondary.opacity(0.08))
                }
            }

            // 0 dB reference line
            RuleMark(y: .value("Zero", 0))
                .foregroundStyle(.secondary.opacity(0.35))
                .lineStyle(StrokeStyle(lineWidth: 1))

            // Bass crossover line
            if let xover = crossoverHz, xover >= 40, xover <= 16000 {
                RuleMark(x: .value("Crossover", xover))
                    .foregroundStyle(.orange.opacity(0.75))
                    .lineStyle(StrokeStyle(lineWidth: 1.2, dash: [4, 4]))
            }

            // Target curve
            ForEach(targetPts, id: \.freq) { pt in
                LineMark(
                    x: .value("Hz", pt.freq),
                    y: .value("dB", clampDB(pt.db)),
                    series: .value("Series", "target")
                )
                .foregroundStyle(.secondary.opacity(0.75))
                .lineStyle(StrokeStyle(lineWidth: 1.3, dash: [2, 3]))
                .interpolationMethod(.monotone)
            }

            // Per-speaker Before & After curves
            ForEach(active, id: \.item.id) { entry in
                let c = color(for: entry.index)
                let before = entry.item.normalizedMeasured()
                let after = entry.item.predictedAfter(eqEnabled: eqEnabled)

                if showBefore {
                    ForEach(entry.item.frequencies.indices, id: \.self) { i in
                        if i < before.count, let v = before[i] {
                            LineMark(
                                x: .value("Hz", entry.item.frequencies[i]),
                                y: .value("dB", clampDB(v)),
                                series: .value("Series", "before-\(entry.item.id)")
                            )
                            .foregroundStyle(c.opacity(active.count == 1 ? 0.55 : 0.35))
                            .lineStyle(StrokeStyle(lineWidth: 1.4, dash: [4, 3]))
                            .interpolationMethod(.monotone)
                        }
                    }
                }

                if showAfter {
                    ForEach(entry.item.frequencies.indices, id: \.self) { i in
                        if i < after.count, let v = after[i] {
                            LineMark(
                                x: .value("Hz", entry.item.frequencies[i]),
                                y: .value("dB", clampDB(v)),
                                series: .value("Series", "after-\(entry.item.id)")
                            )
                            .foregroundStyle(c)
                            .lineStyle(StrokeStyle(lineWidth: active.count == 1 ? 2.4 : 1.9))
                            .interpolationMethod(.monotone)
                        }
                    }
                }
            }

            // Interactive inspection crosshair
            if let f = inspectedFreq {
                RuleMark(x: .value("Inspect", f))
                    .foregroundStyle(.primary.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
        }
        .chartXScale(domain: 40...16000, type: .log)
        .chartYScale(domain: -18...12)
        .chartXSelection(value: $inspectedFreq)
        .chartXAxis {
            AxisMarks(values: Self.majorTicks) { value in
                AxisGridLine().foregroundStyle(.quaternary)
                AxisTick()
                AxisValueLabel {
                    if let f = value.as(Double.self) {
                        Text(Self.formatFreq(f)).font(.system(size: 9).monospacedDigit())
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: [-18, -12, -6, 0, 6, 12]) { value in
                AxisGridLine().foregroundStyle(.quaternary)
                AxisValueLabel {
                    if let db = value.as(Double.self) {
                        Text(String(format: "%+.0f", db)).font(.system(size: 9).monospacedDigit())
                    }
                }
            }
        }
        .frame(height: height)
    }

    @ViewBuilder
    private var inspectionReadout: some View {
        if let f = inspectedFreq, let first = activeSeries.first?.item, !first.frequencies.isEmpty {
            let idx = nearestIndex(to: f, in: first.frequencies)
            let snapFreq = first.frequencies[idx]
            HStack(spacing: 12) {
                Text(Self.formatFreq(snapFreq) + " Hz")
                    .font(.caption.weight(.semibold).monospacedDigit())
                if activeSeries.count == 1 {
                    let s = activeSeries[0].item
                    let norm = s.normalizedMeasured()
                    let b = idx < norm.count ? norm[idx] : nil
                    let d = eqEnabled ? s.eqGainDB(at: idx) : 0
                    if let b {
                        Text(String(format: "Before %+.1f dB", b))
                            .foregroundStyle(.secondary)
                        Text(String(format: "After %+.1f dB", b + d))
                            .foregroundStyle(.primary)
                        Text(String(format: "EQ %+.1f dB", d))
                            .foregroundStyle(abs(d) < 0.1 ? .secondary : (d > 0 ? Color.accentColor : .orange))
                    } else {
                        Text("Below noise floor").foregroundStyle(.secondary)
                    }
                } else {
                    Text("Select a speaker chip above to inspect Before / After / EQ delta.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .font(.caption2.monospacedDigit())
        }
    }

    private func nearestIndex(to freq: Double, in freqs: [Double]) -> Int {
        let logF = log2(max(1, freq))
        return freqs.indices.min {
            abs(log2(max(1, freqs[$0])) - logF) < abs(log2(max(1, freqs[$1])) - logF)
        } ?? 0
    }

    private func clampDB(_ v: Double) -> Double {
        max(-18, min(12, v))
    }

    private func color(for index: Int) -> Color {
        Self.palette[index % Self.palette.count]
    }

    private static func formatFreq(_ f: Double) -> String {
        if f >= 1000 {
            let k = f / 1000
            return abs(k - k.rounded()) < 0.05 ? "\(Int(k.rounded()))k" : String(format: "%.1fk", k)
        }
        return "\(Int(f.rounded()))"
    }
}

// MARK: - Timing, Impulse & Drift Inspector Charts

/// Compact aligned impulse envelope data (e.g. -5 ms to +15 ms around each speaker's direct peak).
struct ImpulseEnvelopeSeries: Identifiable, Equatable {
    let id: String
    let name: String
    /// Relative time in milliseconds for each point (0 ms = direct arrival peak).
    var timesMs: [Double]
    /// Normalized envelope amplitude (`0...1`).
    var amplitudes: [Float]
}

/// Overlays speakers' direct-arrival impulse envelopes around `0 ms` to verify crisp phase/time alignment.
struct ImpulseEnvelopeChartView: View {
    let series: [ImpulseEnvelopeSeries]
    var height: CGFloat = 140
    private static let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal]

    var body: some View {
        if series.isEmpty {
            Text("Impulse envelopes appear after running a calibration.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Chart {
                RuleMark(x: .value("Aligned", 0.0))
                    .foregroundStyle(.secondary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                ForEach(Array(series.enumerated()), id: \.element.id) { idx, item in
                    let c = Self.palette[idx % Self.palette.count]
                    let n = min(item.timesMs.count, item.amplitudes.count)
                    ForEach(0..<n, id: \.self) { i in
                        LineMark(
                            x: .value("Time (ms)", item.timesMs[i]),
                            y: .value("Level", Double(item.amplitudes[i])),
                            series: .value("Speaker", item.name)
                        )
                        .foregroundStyle(c)
                        .lineStyle(StrokeStyle(lineWidth: 1.8))
                    }
                }
            }
            .chartYScale(domain: 0...1.05)
            .chartXAxisLabel("ms relative to direct peak", alignment: .trailing)
            .frame(height: height)
        }
    }
}

/// Per-repetition timing offsets for one speaker, making Bluetooth clock drift visually obvious.
struct RepetitionDriftSeries: Identifiable, Equatable {
    let id: String
    let name: String
    /// Offset deviation (ms) for each chirp repetition relative to rep 0 or median.
    var repOffsetsMs: [Double]
    var driftMsPerSec: Double?
}

/// Sparkline chart comparing repetition arrival-time stability across speakers.
struct RepetitionDriftChartView: View {
    let series: [RepetitionDriftSeries]
    var height: CGFloat = 120
    private static let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal]

    var body: some View {
        if series.isEmpty {
            EmptyView()
        } else {
            Chart {
                RuleMark(y: .value("Zero", 0.0))
                    .foregroundStyle(.secondary.opacity(0.4))
                ForEach(Array(series.enumerated()), id: \.element.id) { idx, item in
                    let c = Self.palette[idx % Self.palette.count]
                    ForEach(item.repOffsetsMs.indices, id: \.self) { rep in
                        LineMark(
                            x: .value("Rep", rep + 1),
                            y: .value("Drift (ms)", item.repOffsetsMs[rep]),
                            series: .value("Speaker", item.name)
                        )
                        .foregroundStyle(c)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        PointMark(
                            x: .value("Rep", rep + 1),
                            y: .value("Drift (ms)", item.repOffsetsMs[rep])
                        )
                        .foregroundStyle(c)
                        .symbolSize(24)
                    }
                }
            }
            .chartXAxisLabel("Chirp repetition", alignment: .trailing)
            .chartYAxisLabel("ms")
            .frame(height: height)
        }
    }
}
