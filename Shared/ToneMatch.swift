import Foundation

/// Single parametric biquad band (peaking EQ) for room correction.
struct ParametricBand: Codable, Equatable {
    var freq: Double
    var q: Double
    var gainDB: Double
}

/// Target in-room frequency response curve for room EQ.
enum TargetCurve: String, Codable, CaseIterable, Identifiable {
    case harman = "Harman"
    case matchFront = "Match front"
    case flat = "Flat"
    var id: String { rawValue }
}

/// Tone matching ("speaker difference calibration"), Schroeder-aware parametric room EQ,
/// ITU-R BS.1770 K-weighted loudness matching, and automatic bass setup.
///
/// Every speaker's response is normalised to its own midrange (level matching is separate).
/// Corrections are limited to protect small drivers and avoid chasing non-minimum-phase room nulls.
enum ToneMatch {
    static let sweepF0 = 40.0, sweepF1 = 16000.0
    /// 1/3-octave bands the response is measured in (kept for protocol & chart compatibility).
    static let analysisBands: [Double] = [40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800,
                                          1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000,
                                          10000, 12500, 16000]
    /// 1/12-octave analysis grid (40 Hz–16 kHz) for high-resolution FDW RIR analysis and modal EQ.
    static let fineBands: [Double] = {
        var out: [Double] = []
        var i = 0
        while true {
            let f = 40.0 * pow(2.0, Double(i) / 12.0)
            if f > 16001.0 { break }
            out.append((f * 10).rounded() / 10)
            i += 1
        }
        return out
    }()
    /// 1/12-octave low-frequency grid (40–255 Hz) used for crossover phase & polarity optimization.
    static let lowPhaseBands: [Double] = fineBands.filter { $0 <= 255.0 }
    /// Legacy fixed octave peaking filters (Q 1.41).
    static let eqBands: [Double] = [63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let eqQ = 1.41
    static let maxCut = -9.0, maxBoost = 4.0
    /// Schroeder transition frequency separating modal room EQ (<300 Hz) from broad tonal EQ (>300 Hz).
    static let schroederHz = 300.0
    static let modalMaxCut = -12.0, modalMaxBoost = 2.5
    /// Above Schroeder the measurement is a mix of the speaker and the seat's comb ripple, so
    /// boosts stay small and broad (+2 dB, Q ≤ 1): a +4 dB Q1.5 boost into a desk/screen notch
    /// was heard as a nasal 1 kHz honk. Cuts are broad too.
    static let highMaxCut = -4.0, highMaxBoost = 2.0
    static let highMaxQ = 1.0
    /// Upper modal zone (150 Hz…Schroeder): single-seat modal data is least reliable here and the
    /// low-mid body lives here, so cuts stay ≥ −6 dB at Q ≤ 3 (no −12 dB Q6 scoops).
    static let upperModalHz = 150.0, upperModalMaxCut = -6.0, upperModalMaxQ = 3.0
    /// Narrow modal "fill" boosts (Q > 3) between deep cuts make a jagged comb: boosts stay at Q ≤ 3.
    static let modalBoostMaxQ = 3.0
    /// Treble (≥ 2 kHz): front speakers cut at most 3 dB (they carry the vocals' presence);
    /// rear speakers aim at the front speakers' corrected response, within ±3 dB of the target.
    static let trebleMatchHz = 2000.0, frontTrebleMaxCut = -3.0, rearTrebleMatchRangeDB = 3.0

    /// Smoothing for room-EQ fitting: Var smoothing in the modal zone, 1/3 octave above Schroeder
    /// (so the broad tonal filters follow the tonal balance, not comb ripple).
    static func fitSmooth(_ response: [Double?], bands: [Double] = analysisBands) -> [Double?] {
        guard response.count == bands.count else { return response }
        let v = varSmooth(response, bands: bands)
        let logF = bands.map { log2(max($0, 1.0)) }
        let linPow: [Double?] = response.map { $0.map { pow(10.0, $0 / 10.0) } }
        let sigma = (1.0 / 3.0) / 2.35482, cutoff = sigma * 3.5
        return bands.indices.map { i -> Double? in
            guard bands[i] >= schroederHz, linPow[i] != nil else { return v[i] }
            var wSum = 0.0, pSum = 0.0
            for j in bands.indices {
                guard let pj = linPow[j] else { continue }
                let d = abs(logF[j] - logF[i])
                if d > cutoff { continue }
                let w = exp(-0.5 * (d / sigma) * (d / sigma))
                wSum += w; pSum += w * pj
            }
            guard wSum > 0, pSum > 0 else { return v[i] }
            return 10.0 * log10(pSum / wSum)
        }
    }

    /// A speaker's response relative to its own 300 Hz–3 kHz average, or nil without enough data.
    static func normalized(_ r: [Double?], bands: [Double] = analysisBands) -> [Double?]? {
        guard r.count == bands.count else { return nil }
        let mid = bands.indices.filter { bands[$0] >= 300 && bands[$0] <= 3200 }
            .compactMap { r[$0] }
        guard mid.count >= 5 else { return nil }
        let m = mid.reduce(0, +) / Double(mid.count)
        return r.map { $0.map { $0 - m } }
    }

    /// Backwards-compatible overload matching the original single-parameter signature.
    static func normalized(_ r: [Double?]) -> [Double?]? {
        normalized(r, bands: analysisBands)
    }

    /// The range a speaker really plays: bands from its low limit to its high limit, where the
    /// response stays within `drop` dB of its midrange (walking outwards from ~1 kHz).
    static func usableRange(_ n: [Double?], drop: Double = 10, bands: [Double] = analysisBands) -> ClosedRange<Int> {
        let k1 = bands.indices.min { abs(bands[$0] - 1000) < abs(bands[$1] - 1000) } ?? (bands.count / 2)
        var lo = k1, hi = k1
        while lo > 0, let v = n[lo - 1], v > -drop { lo -= 1 }
        while hi < n.count - 1, let v = n[hi + 1], v > -drop { hi += 1 }
        return lo...hi
    }

    /// Backwards-compatible overload matching the original signature.
    static func usableRange(_ n: [Double?], drop: Double = 10) -> ClosedRange<Int> {
        usableRange(n, drop: drop, bands: analysisBands)
    }

    // MARK: Smoothing & Target Curves

    /// REW-style Variable (Var) smoothing: 1/48-oct below 100 Hz (preserves sharp room modes),
    /// transitioning logarithmically to 1/6-oct at 1 kHz and 1/3-oct at >= 10 kHz.
    static func varSmooth(_ response: [Double?], bands: [Double] = analysisBands) -> [Double?] {
        guard response.count == bands.count else { return response }
        let logF = bands.map { log2(max($0, 1.0)) }
        let linPow: [Double?] = response.map { $0.map { pow(10.0, $0 / 10.0) } }
        return bands.indices.map { i -> Double? in
            guard linPow[i] != nil else { return nil }
            let f = bands[i]
            let bwOct: Double
            if f <= 100.0 {
                bwOct = 1.0 / 48.0
            } else if f < 1000.0 {
                let t = log10(f / 100.0) / log10(1000.0 / 100.0)
                bwOct = (1.0 / 48.0) + t * (1.0 / 6.0 - 1.0 / 48.0)
            } else if f < 10000.0 {
                let t = log10(f / 1000.0) / log10(10000.0 / 1000.0)
                bwOct = (1.0 / 6.0) + t * (1.0 / 3.0 - 1.0 / 6.0)
            } else {
                bwOct = 1.0 / 3.0
            }
            let sigma = max(bwOct / 2.35482, 1e-4)
            let cutoff = sigma * 3.5
            var wSum = 0.0, pSum = 0.0
            for j in bands.indices {
                guard let pj = linPow[j] else { continue }
                let d = abs(logF[j] - logF[i])
                if d > cutoff { continue }
                let w = exp(-0.5 * (d / sigma) * (d / sigma))
                wSum += w
                pSum += w * pj
            }
            guard wSum > 0, pSum > 0 else { return response[i] }
            return 10.0 * log10(pSum / wSum)
        }
    }

    /// REW-style Psychoacoustic smoothing (cubic-mean peak weighting, 1/3-oct <100 Hz -> 1/6-oct >=1 kHz).
    /// Useful for visualising perceived tonal balance (not for direct auto-EQ fitting).
    static func psychoacousticSmooth(_ response: [Double?], bands: [Double] = analysisBands) -> [Double?] {
        guard response.count == bands.count else { return response }
        let logF = bands.map { log2(max($0, 1.0)) }
        let magCube: [Double?] = response.map { $0.map { pow(10.0, ($0 / 20.0) * 3.0) } }
        return bands.indices.map { i -> Double? in
            guard magCube[i] != nil else { return nil }
            let f = bands[i]
            let bwOct: Double
            if f <= 100.0 {
                bwOct = 1.0 / 3.0
            } else if f < 1000.0 {
                let t = log10(f / 100.0)
                bwOct = (1.0 / 3.0) + t * (1.0 / 6.0 - 1.0 / 3.0)
            } else {
                bwOct = 1.0 / 6.0
            }
            let sigma = max(bwOct / 2.35482, 1e-4)
            let cutoff = sigma * 3.0
            var wSum = 0.0, cSum = 0.0
            for j in bands.indices {
                guard let cj = magCube[j] else { continue }
                let d = abs(logF[j] - logF[i])
                if d > cutoff { continue }
                let w = exp(-0.5 * (d / sigma) * (d / sigma))
                wSum += w
                cSum += w * cj
            }
            guard wSum > 0, cSum > 0 else { return response[i] }
            return 20.0 / 3.0 * log10(cSum / wSum)
        }
    }

    /// Harman / Toole-Olive in-room target curve (dB, normalized to 0 dB across 300 Hz–3.2 kHz):
    /// gentle −0.8 dB/octave downward tilt above 200 Hz plus a smooth low-frequency bass shelf.
    static func harmanTarget(at freq: Double, bassShelfDB: Double = 2.5) -> Double {
        let f = max(freq, 20.0)
        let tilt = -0.8 * log2(max(f, 200.0) / 1000.0)
        let shelf = bassShelfDB / (1.0 + pow(f / 120.0, 2.5))
        return tilt + shelf
    }

    static func harmanTarget(bands: [Double] = analysisBands, bassShelfDB: Double = 2.5) -> [Double] {
        let raw = bands.map { harmanTarget(at: $0, bassShelfDB: bassShelfDB) }
        let mid = bands.indices.filter { bands[$0] >= 300 && bands[$0] <= 3200 }.map { raw[$0] }
        let ref = mid.isEmpty ? 0.0 : mid.reduce(0, +) / Double(mid.count)
        return raw.map { $0 - ref }
    }

    // MARK: Schroeder-Aware Parametric Room EQ

    /// Builds up to 9 Schroeder-aware parametric peaking filters per speaker:
    /// - Below 300 Hz (modal zone): up to 5 narrow/medium filters (Q 1.5–6.0), cut-biased down to −12 dB,
    ///   never boosting narrow non-minimum-phase room cancellation nulls or high-THD bands. From 150 Hz
    ///   up, cuts stay ≥ −6 dB at Q ≤ 3; boosts are never narrower than Q 3.
    /// - Above 300 Hz (transition/ray zone): up to 4 broad tonal filters (Q 0.5–1.0, −4…+2 dB) fitted to
    ///   the 1/3-octave-smoothed response, pulling broad spectral balance toward `target` without chasing
    ///   comb ripples.
    /// - `frontIndices`: their cuts from 2 kHz up stay ≤ 3 dB. `rearIndices`: from 2 kHz up they aim at
    ///   the front speakers' corrected response (bounded to `target` ± 3 dB) instead of the target.
    ///
    /// `fineResponses` (optional, `DetailedAnalysis.fineResponsesDB`): 1/12-octave FDW responses on
    /// `fineBands`. When given (with `bands == analysisBands`), every speaker is fitted on the fine
    /// grid — its fine response where measured, its 1/3-octave response interpolated elsewhere — so
    /// narrow room modes get the right centre frequency and Q.
    static func parametricCorrections(
        responses: [[Double?]?],
        fineResponses: [[Double?]?]? = nil,
        thdBassPct: [Double?]? = nil,
        thdByBand: [[Double?]?]? = nil,
        bassIndex: Int? = nil,
        crossoverHz: Double? = nil,
        target: TargetCurve = .harman,
        frontIndices: Set<Int> = [],
        rearIndices: Set<Int> = [],
        bands: [Double] = analysisBands,
        sampleRate: Double = 48000
    ) -> [[ParametricBand]?] {
        if let fine = fineResponses, bands == analysisBands, fine.contains(where: { $0 != nil }) {
            let merged = responses.indices.map { k in
                mergeOntoFine(coarse: responses[k], fine: k < fine.count ? fine[k] : nil)
            }
            let nearest = fineBands.map { f in analysisBands.indices.min { abs(log2(analysisBands[$0] / f)) < abs(log2(analysisBands[$1] / f)) }! }
            let thdFine: [[Double?]?]? = thdByBand.map { all in
                all.map { t in t.flatMap { t in t.count == analysisBands.count ? nearest.map { t[$0] } : nil } }
            }
            return parametricCorrections(responses: merged, fineResponses: nil, thdBassPct: thdBassPct, thdByBand: thdFine,
                                         bassIndex: bassIndex, crossoverHz: crossoverHz, target: target,
                                         frontIndices: frontIndices, rearIndices: rearIndices,
                                         bands: fineBands, sampleRate: sampleRate)
        }
        let norm = responses.map { $0.flatMap { normalized($0, bands: bands) } }
        let smooth = norm.map { $0.map { fitSmooth($0, bands: bands) } }
        let ranges = smooth.map { $0.map { usableRange($0, bands: bands) } }

        func plays(_ k: Int, _ b: Int) -> Bool {
            guard let s = smooth[k], let rg = ranges[k], rg.contains(b), s[b] != nil else { return false }
            if let x = crossoverHz, let bi = bassIndex, k != bi, bands[b] < x * 0.9 { return false }
            return true
        }

        // Build target curve across `bands`.
        let harman = harmanTarget(bands: bands)
        let targetVals: [Double] = bands.indices.map { b in
            switch target {
            case .harman:
                return harman[b]
            case .flat:
                return 0.0
            case .matchFront:
                if !smooth.isEmpty, let f0 = smooth[0]?[b], plays(0, b) {
                    // Gently bound extreme front defects so we don't clone a +10 dB room mode onto others.
                    return max(-4.0, min(4.0, f0))
                }
                let others = smooth.indices.filter { plays($0, b) }.compactMap { smooth[$0]?[b] }
                return others.isEmpty ? harman[b] : others.reduce(0, +) / Double(others.count)
            }
        }

        let logF = bands.map { log2(max($0, 1.0)) }

        // Fronts first: the rears' treble aims at the fronts' corrected response.
        func fitSpeaker(_ k: Int, frontPost: [Double?]?) -> [ParametricBand]? {
            guard let s = smooth[k] else { return nil }
            let isFront = frontIndices.contains(k)
            let bassTHD = (thdBassPct != nil && k < thdBassPct!.count) ? thdBassPct![k] : nil
            let bandTHD = (thdByBand != nil && k < thdByBand!.count) ? thdByBand![k] : nil

            // Detect narrow non-minimum-phase room cancellation nulls (< 300 Hz):
            // a band sitting > 3.5 dB below its flanking 0.35–1.0 octave neighborhood.
            var isNarrowNull = [Bool](repeating: false, count: bands.count)
            for b in bands.indices where bands[b] < schroederHz {
                guard let v = s[b] else { continue }
                var flanks: [Double] = []
                for j in bands.indices where j != b {
                    guard let vj = s[j] else { continue }
                    let d = abs(logF[j] - logF[b])
                    if d >= 0.30 && d <= 1.0 { flanks.append(vj) }
                }
                if flanks.count >= 2 {
                    flanks.sort()
                    // Upper-median of flanking neighborhood estimates the non-cancelled baseline.
                    let localRef = flanks[(flanks.count * 2) / 3]
                    if v < localRef - 3.5 {
                        isNarrowNull[b] = true
                    }
                }
            }

            // Build desired correction curve per band.
            var want = [Double?](repeating: nil, count: bands.count)
            for b in bands.indices where plays(k, b) {
                guard let v = s[b] else { continue }
                let f = bands[b]
                var t = targetVals[b]
                if f >= trebleMatchHz, let fp = frontPost, b < fp.count, let fv = fp[b] {
                    t = max(t - rearTrebleMatchRangeDB, min(t + rearTrebleMatchRangeDB, fv))
                }
                var c = t - v
                let highTHD = (bandTHD != nil && b < bandTHD!.count && (bandTHD![b] ?? 0) > 8.0)
                    || (f < 160.0 && (bassTHD ?? 0) > 10.0)

                if f < schroederHz {
                    if isNarrowNull[b] && c > 0 {
                        c = 0.0   // Never boost a narrow room cancellation null.
                    }
                    if highTHD && c > 0 {
                        c = 0.0   // Never boost where driver distortion is elevated.
                    }
                    if c > 0 && v < -4.0 {
                        c = 0.0   // Don't force deep bass out of a rolling-off small driver.
                    }
                    if let x = crossoverHz, let bi = bassIndex, k == bi, f < x * 0.9 {
                        c = max(modalMaxCut, min(0.0, c))   // Below crossover: tame room boom only.
                    } else {
                        c = max(modalMaxCut, min(modalMaxBoost, c))
                    }
                    if f >= upperModalHz { c = max(upperModalMaxCut, c) }
                } else {
                    if c > 0 && f > 8000.0 && v < -4.0 { c = 0.0 }
                    if highTHD && c > 0 { c = 0.0 }
                    c = max(highMaxCut, min(highMaxBoost, c))
                    if isFront && f >= trebleMatchHz { c = max(frontTrebleMaxCut, c) }
                }
                want[b] = c
            }

            return fitParametricFilters(want: want, isNarrowNull: isNarrowNull, bands: bands, sampleRate: sampleRate,
                                        frontTreble: isFront)
        }

        var out = [[ParametricBand]?](repeating: nil, count: smooth.count)
        for k in smooth.indices where !rearIndices.contains(k) { out[k] = fitSpeaker(k, frontPost: nil) }
        // The fronts' corrected treble (power average over the front speakers that play each band).
        let fronts = frontIndices.filter { $0 < smooth.count && smooth[$0] != nil && !rearIndices.contains($0) }
        let frontPost: [Double?]? = fronts.isEmpty ? nil : bands.indices.map { b -> Double? in
            guard bands[b] >= trebleMatchHz else { return nil }
            let p = fronts.compactMap { k -> Double? in
                guard plays(k, b), let v = smooth[k]?[b] else { return nil }
                return pow(10, (v + responseDB(filters: out[k] ?? [], at: bands[b], sampleRate: sampleRate)) / 10)
            }
            return p.isEmpty ? nil : 10 * log10(p.reduce(0, +) / Double(p.count))
        }
        for k in smooth.indices where rearIndices.contains(k) { out[k] = fitSpeaker(k, frontPost: frontPost) }
        return out
    }

    /// A response on `fineBands`: the fine (1/12-oct) values where measured, else the 1/3-octave
    /// response interpolated in log frequency (nil outside its measured range).
    static func mergeOntoFine(coarse: [Double?]?, fine: [Double?]?) -> [Double?]? {
        let c = coarse.flatMap { $0.count == analysisBands.count ? $0 : nil }
        let f = fine.flatMap { $0.count == fineBands.count ? $0 : nil }
        guard c != nil || f != nil else { return nil }
        func interp(_ freq: Double) -> Double? {
            guard let c else { return nil }
            let pts = analysisBands.indices.compactMap { i in c[i].map { (log2(analysisBands[i]), $0) } }
            let x = log2(freq)
            guard let first = pts.first, let last = pts.last, x >= first.0 - 1e-9, x <= last.0 + 1e-9 else { return nil }
            for i in 1..<max(pts.count, 1) where pts[i].0 >= x {
                let a = pts[i - 1], b = pts[i]
                // Don't bridge a gap wider than an octave.
                guard b.0 - a.0 <= 1.01 else { return nil }
                return a.1 + (b.1 - a.1) * (x - a.0) / max(b.0 - a.0, 1e-9)
            }
            return pts.count == 1 && abs(x - first.0) < 1e-9 ? first.1 : nil
        }
        return fineBands.indices.map { i in f?[i] ?? interp(fineBands[i]) }
    }

    /// Fits up to 9 parametric peaking filters (5 modal <300 Hz + 4 broad >=300 Hz) to `want`
    /// using greedy peak-seeded initialization followed by bounded coordinate descent.
    private static func fitParametricFilters(
        want: [Double?],
        isNarrowNull: [Bool],
        bands: [Double],
        sampleRate: Double,
        frontTreble: Bool = false
    ) -> [ParametricBand] {
        let logF = bands.map { log2(max($0, 1.0)) }
        let activeIdx = bands.indices.filter { want[$0] != nil }
        guard !activeIdx.isEmpty else { return [] }

        struct ZoneSpec {
            let maxCount: Int
            let fMin: Double, fMax: Double
            let qMin: Double, qMax: Double
            let gMin: Double, gMax: Double
            let minTriggerDB: Double
            let minOctaveSep: Double
        }
        let zones = [
            ZoneSpec(maxCount: 5, fMin: 40, fMax: schroederHz - 1, qMin: 1.5, qMax: 6.0,
                     gMin: modalMaxCut, gMax: modalMaxBoost, minTriggerDB: 1.2, minOctaveSep: 0.25),
            ZoneSpec(maxCount: 4, fMin: schroederHz, fMax: 16000, qMin: 0.5, qMax: highMaxQ,
                     gMin: highMaxCut, gMax: highMaxBoost, minTriggerDB: 1.0, minOctaveSep: 0.55),
        ]

        var filters: [(band: ParametricBand, zone: Int)] = []

        /// Per-filter limits, which depend on where the filter sits and whether it boosts or cuts.
        func clampBand(_ input: ParametricBand, zone zi: Int) -> ParametricBand {
            let z = zones[zi]
            var b = input
            b.freq = max(z.fMin, min(z.fMax, b.freq))
            var gMin = z.gMin
            if zi == 0 && b.freq >= upperModalHz { gMin = max(gMin, upperModalMaxCut) }
            if zi == 1 && frontTreble && b.freq >= trebleMatchHz { gMin = max(gMin, frontTrebleMaxCut) }
            b.gainDB = max(gMin, min(z.gMax, b.gainDB))
            var qMax = z.qMax
            if zi == 0 && (b.gainDB > 0 || b.freq >= upperModalHz) { qMax = min(qMax, b.gainDB > 0 ? modalBoostMaxQ : upperModalMaxQ) }
            b.q = max(z.qMin, min(qMax, b.q))
            return b
        }

        func currentResponse(_ idx: Int) -> Double {
            responseDB(filters: filters.map(\.band), at: bands[idx], sampleRate: sampleRate)
        }

        func respectsSpacing(_ freq: Double, zoneIndex zi: Int, in existing: [ParametricBand], zonesOfExisting: [Int], skipIndex: Int? = nil) -> Bool {
            let minSep = zones[zi].minOctaveSep
            let logFreq = log2(max(freq, 1.0))
            for (idx, b) in existing.enumerated() {
                if idx == skipIndex || zonesOfExisting[idx] != zi { continue }
                if abs(logFreq - log2(max(b.freq, 1.0))) < minSep { return false }
            }
            return true
        }

        func objective(_ candidate: [ParametricBand]) -> Double {
            var err = 0.0
            for b in activeIdx {
                let target = want[b]!
                let actual = responseDB(filters: candidate, at: bands[b], sampleRate: sampleRate)
                let diff = actual - target
                var w = 1.0
                // Strongly penalize boosting a protected narrow room null.
                if isNarrowNull[b] && actual > 0.3 {
                    err += 12.0 * (actual - 0.3) * (actual - 0.3)
                }
                // Strongly penalize the cascade leaving its hard limits (see `cascadeCaps`).
                let caps = cascadeCaps(at: bands[b], frontTreble: frontTreble)
                if actual > caps.boost {
                    let over = actual - caps.boost
                    err += 80.0 * over * over
                }
                if actual < caps.cut {
                    let over = caps.cut - actual
                    err += 80.0 * over * over
                }
                // Slightly emphasize modal peak cuts (<300 Hz) for cleaner bass.
                if bands[b] < schroederHz && target < -2.0 { w = 1.5 }
                err += w * diff * diff
            }
            return err
        }

        // 1. Greedy seeding per zone.
        for (zi, z) in zones.enumerated() {
            let zoneIdx = activeIdx.filter { bands[$0] >= z.fMin && bands[$0] <= z.fMax }
            guard !zoneIdx.isEmpty else { continue }
            // A band the zone's limits can't usefully correct (e.g. a very narrow upper-modal peak at
            // Q ≤ 3) is skipped instead of ending the zone, so the next mode still gets its filter.
            var skipped = Set<Int>()
            var added = 0
            for _ in 0..<(z.maxCount * 3) where added < z.maxCount {
                var bestB = -1
                var bestScore = 0.0
                var bestRes = 0.0
                let existingBands = filters.map(\.band)
                let existingZones = filters.map(\.zone)
                for b in zoneIdx {
                    if isNarrowNull[b] && (want[b] ?? 0) >= 0 { continue }
                    if skipped.contains(b) { continue }
                    if !respectsSpacing(bands[b], zoneIndex: zi, in: existingBands, zonesOfExisting: existingZones) { continue }
                    let r = want[b]! - currentResponse(b)
                    // Prioritize cutting modal peaks slightly over modest boosts.
                    let priority = (zi == 0 && r < 0) ? 1.25 : 1.0
                    let sc = abs(r) * priority
                    if sc > bestScore {
                        bestScore = sc
                        bestB = b
                        bestRes = r
                    }
                }
                guard bestB >= 0, abs(bestRes) >= z.minTriggerDB else { break }

                // Estimate Q from the half-height width of the residual lobe around `bestB`.
                let sign = bestRes >= 0 ? 1.0 : -1.0
                let halfH = abs(bestRes) * 0.5
                var lo = bestB, hi = bestB
                while lo > 0 {
                    let p = lo - 1
                    guard let wp = want[p] else { break }
                    let rp = wp - currentResponse(p)
                    if rp * sign >= halfH { lo = p } else { break }
                }
                while hi + 1 < bands.count {
                    let n = hi + 1
                    guard let wn = want[n] else { break }
                    let rn = wn - currentResponse(n)
                    if rn * sign >= halfH { hi = n } else { break }
                }
                let bwOct = max(0.18, (logF[hi] - logF[lo]) + 0.25)
                let qRaw = pow(2.0, bwOct * 0.5) / max(pow(2.0, bwOct) - 1.0, 0.05)
                let qEst = max(z.qMin, min(z.qMax, qRaw))
                let gEst = max(z.gMin, min(z.gMax, bestRes))
                let fEst = max(z.fMin, min(z.fMax, bands[bestB]))
                let seed = clampBand(ParametricBand(freq: fEst, q: qEst, gainDB: gEst), zone: zi)

                let baseErr = objective(filters.map(\.band))
                var cand = filters.map(\.band) + [seed]
                if objective(cand) < baseErr - 0.5 {
                    filters.append((seed, zi)); added += 1
                } else {
                    // Try tighter Q if broad seed spilled onto neighboring null/error.
                    cand[cand.count - 1] = clampBand(ParametricBand(freq: fEst, q: qEst * 1.6, gainDB: gEst * 0.7), zone: zi)
                    if objective(cand) < baseErr - 0.5 {
                        filters.append((cand.last!, zi)); added += 1
                    } else {
                        cand[cand.count - 1] = clampBand(ParametricBand(freq: fEst, q: qEst * 1.6, gainDB: gEst * 0.4), zone: zi)
                        if objective(cand) < baseErr - 0.5 {
                            filters.append((cand.last!, zi)); added += 1
                        } else {
                            for j in zoneIdx where abs(logF[j] - logF[bestB]) < 0.13 { skipped.insert(j) }
                        }
                    }
                }
            }
        }

        guard !filters.isEmpty else { return [] }

        // 2. Joint bounded coordinate-descent refinement (removes filter-overlap overshoot).
        let gainSteps = [2.0, 0.8, 0.25]
        let qFactors = [1.35, 1.15]
        let fFactors = [1.08, 1.03]
        var curBands = filters.map(\.band)
        var curErr = objective(curBands)

        let filterZones = filters.map(\.zone)
        for pass in 0..<4 {
            let gStep = gainSteps[min(pass, gainSteps.count - 1)]
            let qFac = qFactors[min(pass, qFactors.count - 1)]
            let fFac = fFactors[min(pass, fFactors.count - 1)]
            for i in filters.indices {
                let zi = filterZones[i]
                // Each trial is clamped to the per-filter limits (which depend on freq and sign).
                func tryBand(_ b: ParametricBand) {
                    let t = clampBand(b, zone: zi)
                    guard abs(t.gainDB - curBands[i].gainDB) > 1e-4 || abs(t.q - curBands[i].q) > 1e-4
                            || abs(t.freq - curBands[i].freq) > 1e-3 else { return }
                    if abs(t.freq - curBands[i].freq) > 1e-3,
                       !respectsSpacing(t.freq, zoneIndex: zi, in: curBands, zonesOfExisting: filterZones, skipIndex: i) { return }
                    let old = curBands[i]
                    curBands[i] = t
                    let e = objective(curBands)
                    if e < curErr { curErr = e } else { curBands[i] = old }
                }
                // Refine gain
                for dir in [-1.0, 1.0] {
                    var b = curBands[i]; b.gainDB += dir * gStep; tryBand(b)
                }
                // Refine Q
                for mult in [qFac, 1.0 / qFac] {
                    var b = curBands[i]; b.q *= mult; tryBand(b)
                }
                // Refine center frequency (enforcing minimum octave spacing within zone)
                for mult in [fFac, 1.0 / fFac] {
                    var b = curBands[i]; b.freq *= mult; tryBand(b)
                }
            }
        }

        // 3. Preserve headroom: Room EQ must never act like a broadband boost. If the K-weighted net
        // loudness shift over the full band (or the 500 Hz–2 kHz midrange guard) exceeds +1.5 dB,
        // smoothly scale down the positive-gain filters.
        let flatRef = [Double?](repeating: 0.0, count: bands.count)
        func netShift(_ fs: [ParametricBand]) -> Double {
            max(netLoudnessShiftDB(filters: fs, sampleRate: sampleRate),
                kWeightedLevelDB(response: flatRef, filters: fs, bands: bands, sampleRate: sampleRate,
                                 minFreq: 500.0, maxFreq: 2000.0) ?? 0)
        }
        if netShift(curBands) > 1.5 {
            var lo = 0.0, hi = 1.0
            for _ in 0..<12 {
                let mid = 0.5 * (lo + hi)
                if netShift(scaleGains(curBands, positive: mid, negative: 1)) > 1.5 { hi = mid } else { lo = mid }
            }
            curBands = scaleGains(curBands, positive: lo, negative: 1)
        }

        // 4. Hard limits on the whole cascade (the objective only penalizes at the band centres):
        // checked on a 1/24-octave grid, scaling boosts / cuts down until it fits.
        curBands = enforceCascadeCaps(curBands, sampleRate: sampleRate, frontTreble: frontTreble)

        // Prune negligible bands (and any narrow modal fill boost) and sort by frequency.
        return curBands
            .filter { abs($0.gainDB) >= 0.4 && !($0.gainDB > 0 && $0.freq < schroederHz && $0.q > modalBoostMaxQ + 1e-6) }
            .sorted { $0.freq < $1.freq }
            .map {
                ParametricBand(
                    freq: ($0.freq * 10).rounded() / 10,
                    q: ($0.q * 100).rounded() / 100,
                    gainDB: ($0.gainDB * 10).rounded() / 10
                )
            }
    }

    /// Cascade limits for Room EQ: boosts ≤ +2.5 dB (≥ Schroeder) / +3.4 dB (modal zone);
    /// cuts ≥ −6 dB (≥ Schroeder) / −6.5 dB (150 Hz…Schroeder) / −13 dB (below 150 Hz);
    /// on a front speaker, cuts ≥ −3 dB from 2 kHz up.
    static let cascadeMaxBoostHigh = 2.5, cascadeMaxBoostModal = 3.4
    static let cascadeMaxCutHigh = -6.0, cascadeMaxCutUpperModal = -6.5, cascadeMaxCutModal = -13.0
    static let cascadeMaxCutFrontTreble = -3.0

    static func cascadeCaps(at f: Double, frontTreble: Bool = false) -> (boost: Double, cut: Double) {
        if f < upperModalHz { return (cascadeMaxBoostModal, cascadeMaxCutModal) }
        if f < schroederHz { return (cascadeMaxBoostModal, cascadeMaxCutUpperModal) }
        if frontTreble && f >= trebleMatchHz { return (cascadeMaxBoostHigh, cascadeMaxCutFrontTreble) }
        return (cascadeMaxBoostHigh, cascadeMaxCutHigh)
    }

    /// 1/24-octave grid, 40 Hz–16 kHz.
    static let checkGrid: [Double] = (0...Int((log2(16000.0 / 40.0) * 24).rounded())).map { 40.0 * pow(2.0, Double($0) / 24.0) }

    static func scaleGains(_ fs: [ParametricBand], positive: Double, negative: Double) -> [ParametricBand] {
        fs.map { ParametricBand(freq: $0.freq, q: $0.q, gainDB: $0.gainDB * ($0.gainDB > 0 ? positive : negative)) }
    }

    /// Worst excess (dB) of the cascade over its boost (`boost: true`) or cut limit on `checkGrid`.
    static func cascadeExcess(_ fs: [ParametricBand], boost: Bool, sampleRate: Double, margin: Double = 0,
                              frontTreble: Bool = false) -> Double {
        worstExcess(fs, boost: boost, sampleRate: sampleRate, margin: margin, frontTreble: frontTreble).excess
    }

    private static func worstExcess(_ fs: [ParametricBand], boost: Bool, sampleRate: Double, margin: Double,
                                     frontTreble: Bool) -> (excess: Double, freq: Double) {
        var worst = -Double.infinity, at = 1000.0
        for f in checkGrid where f < sampleRate * 0.45 {
            let g = responseDB(filters: fs, at: f, sampleRate: sampleRate)
            let caps = cascadeCaps(at: f, frontTreble: frontTreble)
            let e = boost ? g - (caps.boost - margin) : (caps.cut + margin) - g
            if e > worst { worst = e; at = f }
        }
        return (worst, at)
    }

    /// Scales boosts / cuts down until the cascade respects the limits everywhere. Only the filters
    /// that cause the worst violation are scaled, so a capped low-mid region doesn't weaken an
    /// unrelated deep modal cut; a final global pass guarantees the limits.
    static func enforceCascadeCaps(_ input: [ParametricBand], sampleRate: Double, frontTreble: Bool = false) -> [ParametricBand] {
        var fs = input
        let margin = 0.08
        for _ in 0..<24 {
            var changed = false
            for boost in [true, false] {
                let w = worstExcess(fs, boost: boost, sampleRate: sampleRate, margin: margin, frontTreble: frontTreble)
                guard w.excess > 0 else { continue }
                let sel = Set(fs.indices.filter { i in
                    (fs[i].gainDB > 0) == boost &&
                        abs(responseDB(filters: [fs[i]], at: w.freq, sampleRate: sampleRate)) > 0.2
                })
                guard !sel.isEmpty else { continue }
                let cap = cascadeCaps(at: w.freq, frontTreble: frontTreble)
                func scaled(_ k: Double) -> [ParametricBand] {
                    fs.indices.map { i in sel.contains(i) ? ParametricBand(freq: fs[i].freq, q: fs[i].q, gainDB: fs[i].gainDB * k) : fs[i] }
                }
                func over(_ t: [ParametricBand]) -> Bool {
                    let g = responseDB(filters: t, at: w.freq, sampleRate: sampleRate)
                    return boost ? g > cap.boost - margin : g < cap.cut + margin
                }
                var lo = 0.0, hi = 1.0
                for _ in 0..<14 {
                    let mid = 0.5 * (lo + hi)
                    if over(scaled(mid)) { hi = mid } else { lo = mid }
                }
                fs = scaled(lo)
                changed = true
            }
            if !changed { break }
        }
        // Guarantee: global scaling for anything the local passes left over.
        for boost in [true, false] where cascadeExcess(fs, boost: boost, sampleRate: sampleRate, margin: margin, frontTreble: frontTreble) > 0 {
            var lo = 0.0, hi = 1.0
            for _ in 0..<14 {
                let mid = 0.5 * (lo + hi)
                let t = boost ? scaleGains(fs, positive: mid, negative: 1) : scaleGains(fs, positive: 1, negative: mid)
                if cascadeExcess(t, boost: boost, sampleRate: sampleRate, margin: margin, frontTreble: frontTreble) > 0 { hi = mid } else { lo = mid }
            }
            fs = boost ? scaleGains(fs, positive: lo, negative: 1) : scaleGains(fs, positive: 1, negative: lo)
        }
        return fs
    }

    /// K-weighted, pink-weighted (equal power per octave) net loudness change (dB) of a filter
    /// cascade over `fLo`…`fHi`, on the 1/24-octave grid.
    static func netLoudnessShiftDB(filters: [ParametricBand], sampleRate: Double, fLo: Double = 40, fHi: Double = 16000) -> Double {
        var p = 0.0, w = 0.0
        for f in checkGrid where f >= fLo && f <= fHi && f < sampleRate * 0.45 {
            let k = kWeightMagSq(at: f)
            p += k * pow(10, responseDB(filters: filters, at: f, sampleRate: sampleRate) / 10)
            w += k
        }
        return w > 0 && p > 0 ? 10 * log10(p / w) : 0
    }

    // MARK: Legacy Fixed-Octave Tone Matching (Preserved API)

    /// Per-speaker EQ gains (dB, one per `eqBands`) that pull every speaker towards the group's
    /// average sound. `bassIndex`/`crossoverHz`: with a bass speaker, the others don't play below the
    /// crossover, so nothing is corrected there; the bass speaker only gets room-boom cuts there.
    static func corrections(_ responses: [[Double?]?], bassIndex: Int?, crossoverHz: Double?) -> [[Double]?] {
        let norm = responses.map { $0.flatMap(normalized) }
        let ranges = norm.map { $0.map { usableRange($0) } }
        func plays(_ k: Int, _ b: Int) -> Bool {
            guard let n = norm[k], let rg = ranges[k], rg.contains(b), n[b] != nil else { return false }
            if let x = crossoverHz, let bi = bassIndex, k != bi, analysisBands[b] < x * 0.9 { return false }
            return true
        }
        // Target: average of the speakers that play each band.
        let target: [Double?] = analysisBands.indices.map { b in
            let v = norm.indices.filter { plays($0, b) }.compactMap { norm[$0]![b] }
            return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
        }
        return norm.indices.map { k in
            guard let n = norm[k] else { return nil }
            // Wanted change per analysis band, then averaged into each octave filter's band.
            let want: [Double?] = analysisBands.indices.map { b in
                guard plays(k, b), let t = target[b], let v = n[b] else { return nil }
                var c = t - v
                // At the frequency extremes, only boost where the speaker plays comfortably: near
                // its limits a boost just makes it strain (a small speaker's 80 Hz).
                if c > 0 && (analysisBands[b] < 200 || analysisBands[b] > 8000) && v < -4 { c = 0 }
                if let x = crossoverHz, let bi = bassIndex, k == bi, analysisBands[b] < x * 0.9 {
                    c = max(-6, min(0, c))   // below the crossover: only tame room boom
                }
                return c
            }
            let desired = eqBands.map { fc -> Double in
                let v = analysisBands.indices
                    .filter { abs(log2(analysisBands[$0] / fc)) < 0.6 }
                    .compactMap { want[$0] }
                guard !v.isEmpty else { return 0 }
                return max(maxCut, min(maxBoost, v.reduce(0, +) / Double(v.count)))
            }
            return fitFilters(desired)
        }
    }

    /// Neighbouring octave filters overlap, so setting each to the wanted value overshoots.
    /// Iterate so the cascade's response at the band centres matches what's wanted.
    static func fitFilters(_ desired: [Double], sampleRate: Double = 48000) -> [Double] {
        var g = desired
        for _ in 0..<12 {
            let actual = eqBands.map { f in responseDB(gains: g, at: f, sampleRate: sampleRate) }
            for i in g.indices {
                g[i] = max(maxCut - 3, min(maxBoost + 2, g[i] + 0.6 * (desired[i] - actual[i])))
            }
        }
        return g.map { ($0 * 10).rounded() / 10 }
    }

    /// Response (dB) at `f` of the fixed octave peaking filters with these gains.
    static func responseDB(gains: [Double], at f: Double, sampleRate: Double = 48000) -> Double {
        var total = 0.0
        for (i, fc) in eqBands.enumerated() where i < gains.count && abs(gains[i]) >= 0.05 {
            let c = peaking(freq: fc, gainDB: gains[i], sampleRate: sampleRate)
            total += biquadMagDB(c, at: f, sampleRate: sampleRate)
        }
        return total
    }

    /// Response (dB) at `f` of an arbitrary cascade of parametric peaking filters.
    static func responseDB(filters: [ParametricBand], at f: Double, sampleRate: Double = 48000) -> Double {
        var total = 0.0
        for band in filters where abs(band.gainDB) >= 0.05 {
            let c = peaking(freq: band.freq, gainDB: band.gainDB, sampleRate: sampleRate, q: band.q)
            total += biquadMagDB(c, at: f, sampleRate: sampleRate)
        }
        return total
    }

    /// Magnitude response (dB) of a single normalized biquad `[b0, b1, b2, a1, a2]` at frequency `f`.
    static func biquadMagDB(_ c: [Double], at f: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * f / sampleRate
        let nr = c[0] + c[1] * cos(w) + c[2] * cos(2 * w), ni = -(c[1] * sin(w) + c[2] * sin(2 * w))
        let dr = 1 + c[3] * cos(w) + c[4] * cos(2 * w), di = -(c[3] * sin(w) + c[4] * sin(2 * w))
        return 10 * log10(max((nr * nr + ni * ni) / max(dr * dr + di * di, 1e-30), 1e-30))
    }

    /// RBJ peaking biquad: [b0, b1, b2, a1, a2].
    static func peaking(freq: Double, gainDB: Double, sampleRate: Double, q: Double = eqQ) -> [Double] {
        let f = min(freq, sampleRate * 0.45)
        let A = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * f / sampleRate
        let alpha = sin(w0) / (2 * max(q, 0.1))
        let cs = cos(w0)
        let a0 = 1 + alpha / A
        return [(1 + alpha * A) / a0, -2 * cs / a0, (1 - alpha * A) / a0, -2 * cs / a0, (1 - alpha / A) / a0]
    }

    // MARK: ITU-R BS.1770-4 K-Weighted Loudness

    /// Exact ITU-R BS.1770-4 K-weighting squared magnitude response at physical frequency `f` (Hz).
    /// Evaluated from the standard 48 kHz pre-filter high-shelf + RLB high-pass biquads.
    static func kWeightMagSq(at f: Double) -> Double {
        let sr = 48000.0
        let fClamped = min(max(f, 10.0), 22000.0)
        // Stage 1: Acoustic head-diffraction high-shelf (+4 dB above ~1.6 kHz)
        let s1 = [1.53512485958697, -2.69169618940638, 1.19839281085285,
                  -1.69065929318241, 0.73248077421585]
        // Stage 2: RLB high-pass (~38 Hz)
        let s2 = [1.0, -2.0, 1.0, -1.99004745483398, 0.99007225036621]
        let db = biquadMagDB(s1, at: fClamped, sampleRate: sr) + biquadMagDB(s2, at: fClamped, sampleRate: sr)
        return pow(10.0, db / 10.0)
    }

    /// Post-EQ ITU-R BS.1770 K-weighted perceived loudness (dB) integrated in linear power over
    /// the broadband speech/music loudness band (`minFreq`–`maxFreq`, defaulting to `120 Hz–6 kHz`).
    /// Integrating linear power prevents a single narrow comb-filter null from dragging level down,
    /// and including `filters` ensures loudness matches *after* Room EQ is applied.
    static func kWeightedLevelDB(
        response: [Double?],
        filters: [ParametricBand]? = nil,
        bands: [Double] = analysisBands,
        sampleRate: Double = 48000,
        minFreq: Double = 120.0,
        maxFreq: Double = 6000.0
    ) -> Double? {
        guard response.count == bands.count else { return nil }
        let idx = bands.indices.filter { bands[$0] >= minFreq && bands[$0] <= maxFreq && response[$0] != nil }
        guard idx.count >= 3 else { return nil }
        var pSum = 0.0, wSum = 0.0
        for b in idx {
            let f = bands[b]
            // Approximate log-octave width of band `b` so non-uniform grids weight equal energy/octave (pink noise).
            let loF = b > 0 ? sqrt(bands[b - 1] * f) : f / pow(2.0, 1.0 / 6.0)
            let hiF = b + 1 < bands.count ? sqrt(f * bands[b + 1]) : f * pow(2.0, 1.0 / 6.0)
            let octW = max(log2(hiF / loF), 1e-4)
            let eqDB = filters.map { responseDB(filters: $0, at: f, sampleRate: sampleRate) } ?? 0.0
            let totalDB = response[b]! + eqDB
            let w = kWeightMagSq(at: f) * octW
            pSum += pow(10.0, totalDB / 10.0) * w
            wSum += w
        }
        guard wSum > 0, pSum > 0 else { return nil }
        return 10.0 * log10(pSum / wSum)
    }

    // MARK: Automatic Bass Management

    /// Default bass-speaker boost: its sub-crossover output sits this far above the system's mid level
    /// (a "house curve": powerful bass while the treble stays level-matched).
    static let defaultBassBoostDB = 4.0
    static let bassLevelRange: ClosedRange<Double> = -6...12

    /// Automatic bass management from the sweeps.
    ///
    /// Crossover: just above where the smallest other speaker runs out of bass (or exceeds 8 % harmonic
    /// distortion, ignoring single-band room nulls), within 60…100 Hz so the bass stays non-localizable.
    ///
    /// `levelDB`: gain (dB) for the bass-managed path to the bass speaker, which the renderer applies
    /// independently of level matching. Chosen so the bass speaker's measured output below the
    /// crossover = the system's mid level + `boostDB`, i.e. `boostDB − (its low-band level − system mid)`,
    /// clamped to −6…+12 dB. All from `responses` (same scale for all speakers, e.g. the absolute
    /// `SlotMeasurement.responseDB`): system mid = the K-weighted 120 Hz–6 kHz level every speaker is
    /// level-matched to (the quietest, within the −14 dB matching range) unless `systemMidDB` is given;
    /// the low band = power average 40 Hz…0.8 × crossover, after `bassFilters` (its Room EQ) if given.
    static func bassSetup(
        _ responses: [[Double?]?],
        bassIndex: Int,
        thdByBand: [[Double?]?]? = nil,
        bands: [Double] = analysisBands,
        boostDB: Double = defaultBassBoostDB,
        systemMidDB: Double? = nil,
        bassFilters: [ParametricBand]? = nil,
        sampleRate: Double = 48000,
        maxCrossoverHz: Double = 100.0
    ) -> (crossoverHz: Double, levelDB: Double)? {
        guard bassIndex < responses.count, let bassR = responses[bassIndex], bassR.count == bands.count,
              normalized(bassR, bands: bands) != nil else { return nil }
        let startIdx = bands.indices.min { abs(bands[$0] - 400) < abs(bands[$1] - 400) } ?? (bands.count / 3)
        var limit = 60.0
        for (k, r) in responses.enumerated() where k != bassIndex {
            guard let n = r.flatMap({ normalized($0, bands: bands) }) else { continue }
            let thd = (thdByBand != nil && k < thdByBand!.count) ? thdByBand![k] : nil
            var b = startIdx
            while b > 0 {
                guard let v = n[b - 1], v > -9 else { break }
                if let t = thd, b - 1 < t.count, let pct = t[b - 1], pct > 8.0 {
                    // Driver distorting strongly at this bass band: stop walking lower to protect it.
                    break
                }
                if v > -6 {
                    b -= 1
                } else if b >= 2, let v2 = n[b - 2], v2 > -6 {
                    // Single-band room dip/null: keep walking down if the next band recovers.
                    b -= 2
                } else {
                    break
                }
            }
            limit = max(limit, bands[b])
        }
        // Strictly capped at 60...maxCrossoverHz (<= 80 Hz for off-center speakers) so bass remains non-localizable.
        let xoCap = max(60.0, min(100.0, maxCrossoverHz))
        let crossover = max(60.0, min(xoCap, (limit * 1.15 / 10.0).rounded() * 10.0))

        // System mid level: what level matching brings every speaker to.
        let mids = responses.compactMap { $0.flatMap { kWeightedLevelDB(response: $0, filters: nil, bands: bands, sampleRate: sampleRate) } }
        guard let quietest = mids.min(), let loudest = mids.max() else { return (crossover, 0) }
        let systemMid = systemMidDB ?? max(quietest, loudest + maxLevelMatchCutDB)

        // The bass speaker's own low band (absolute), power-averaged, after its Room EQ.
        var lowIdx = bands.indices.filter { bands[$0] >= 40 && bands[$0] <= crossover * 0.8 && bassR[$0] != nil }
        if lowIdx.count < 2 {
            lowIdx = bands.indices.filter { bands[$0] >= 40 && bands[$0] <= crossover && bassR[$0] != nil }
        }
        guard lowIdx.count >= 2 else {
            return (crossover, max(bassLevelRange.lowerBound, min(bassLevelRange.upperBound, boostDB)))
        }
        let pw = lowIdx.map { b -> Double in
            let eq = bassFilters.map { responseDB(filters: $0, at: bands[b], sampleRate: sampleRate) } ?? 0
            return pow(10, (bassR[b]! + eq) / 10)
        }
        let low = 10 * log10(pw.reduce(0, +) / Double(pw.count))
        let level = boostDB - (low - systemMid)
        let clamped = max(bassLevelRange.lowerBound, min(bassLevelRange.upperBound, level))
        return (crossover, (clamped * 2).rounded() / 2)
    }

    /// Backwards-compatible overload matching the original 2-argument signature.
    static func bassSetup(_ responses: [[Double?]?], bassIndex: Int) -> (crossoverHz: Double, levelDB: Double)? {
        bassSetup(responses, bassIndex: bassIndex, thdByBand: nil, bands: analysisBands)
    }

    /// Optimize bass-lane polarity (`±1`) and sub-cycle phase delay (`delayMs`) across the crossover
    /// transition band `[0.65·fc, 1.5·fc]` using measured low-frequency complex transfer functions.
    /// Avoids deep phase-cancellation dips between the bass speaker and mains right at the crossover.
    static func optimizeBassPhase(
        complexResponses: [[ComplexBin?]?],
        bassIndex: Int,
        crossoverHz: Double,
        bands: [Double] = lowPhaseBands
    ) -> (invertPolarity: Bool, delayMs: Double)? {
        guard bassIndex >= 0, bassIndex < complexResponses.count,
              let bassC = complexResponses[bassIndex], bassC.count == bands.count else { return nil }
        let loF = crossoverHz * 0.65
        let hiF = crossoverHz * 1.50
        var points: [(freq: Double, mains: ComplexBin, bass: ComplexBin)] = []
        for (i, f) in bands.enumerated() where f >= loF && f <= hiF {
            guard let b = bassC[i], (b.re * b.re + b.im * b.im) > 1e-18 else { continue }
            var sumRe = 0.0, sumIm = 0.0, cnt = 0
            for (k, resp) in complexResponses.enumerated() where k != bassIndex {
                if let resp, resp.count == bands.count, let m = resp[i],
                   (m.re * m.re + m.im * m.im) > 1e-18 {
                    sumRe += m.re; sumIm += m.im; cnt += 1
                }
            }
            guard cnt > 0, (sumRe * sumRe + sumIm * sumIm) > 1e-18 else { continue }
            points.append((f, ComplexBin(re: sumRe, im: sumIm), b))
        }
        guard points.count >= 3 else { return nil }

        let rmsMains = sqrt(points.map { $0.mains.re * $0.mains.re + $0.mains.im * $0.mains.im }.reduce(0, +) / Double(points.count))
        let rmsBass = sqrt(points.map { $0.bass.re * $0.bass.re + $0.bass.im * $0.bass.im }.reduce(0, +) / Double(points.count))
        guard rmsMains > 1e-12, rmsBass > 1e-12 else { return nil }
        let bassScale = rmsMains / rmsBass

        let halfPeriodMs = min(6.25, 500.0 / max(crossoverHz, 40.0))
        let steps = Int((halfPeriodMs / 0.25).rounded())
        var bestScore = -Double.infinity
        var bestInvert = false
        var bestDelayMs = 0.0

        for invert in [false, true] {
            let pol = invert ? -1.0 : 1.0
            for st in (-steps)...steps {
                let delayMs = Double(st) * 0.25
                var minDB = Double.infinity
                var sumDB = 0.0
                var wSum = 0.0
                for pt in points {
                    let phi = -2.0 * Double.pi * pt.freq * (delayMs / 1000.0)
                    let c = cos(phi), s = sin(phi)
                    let bRe = (pt.bass.re * c - pt.bass.im * s) * bassScale * pol
                    let bIm = (pt.bass.re * s + pt.bass.im * c) * bassScale * pol
                    let re = pt.mains.re + bRe
                    let im = pt.mains.im + bIm
                    let mag = max(sqrt(re * re + im * im) / rmsMains, 1e-4)
                    let db = 20.0 * log10(mag)
                    // Emphasize proximity to crossover center frequency.
                    let distOct = abs(log2(pt.freq / max(crossoverHz, 40.0)))
                    let w = exp(-distOct * distOct * 4.0)
                    minDB = min(minDB, db)
                    sumDB += db * w
                    wSum += w
                }
                let meanDB = sumDB / max(wSum, 1e-9)
                // Prefer constructive magnitude and minimal dip; slight tie-break for non-inverted & 0 delay.
                let score = minDB + 0.35 * meanDB - (invert ? 0.08 : 0.0) - 0.015 * abs(delayMs)
                if score > bestScore {
                    bestScore = score
                    bestInvert = invert
                    bestDelayMs = delayMs
                }
            }
        }
        return (bestInvert, (bestDelayMs * 4.0).rounded() / 4.0)
    }

    // MARK: Level Matching

    /// Maximum attenuation `levelMatchGains` will apply to pull louder speakers down to the quietest.
    static let maxLevelMatchCutDB = -24.0
    /// Narrow stereo pairs (e.g. built-in laptop speakers ~30 cm apart) play the same mono sweep on
    /// both drivers during calibration, summing coherently (+3 dB) in low-mids at the mic; subtract
    /// 2.0 dB before level matching so external mono surround speakers aren't left ~2 dB too hot.
    static let stereoPairCoherenceBiasDB = 2.0

    /// Level-matching gains (dB per slot id, −24…0, 0.1 dB steps) for the usable (`ok`) speakers:
    /// everyone is matched to the quietest. Uses `levelDB` (one estimator, one scale for every
    /// speaker — see `CalibrationAnalyzer.analyzeFull`) plus, when `filters` (Room EQ per slot id) are
    /// given, the EQ's own K-weighted 120 Hz–6 kHz loudness change on that speaker's response, so
    /// levels match after EQ.
    static func levelMatchGains(_ ms: [SlotMeasurement], filters: [String: [ParametricBand]] = [:],
                                sampleRate: Double = 48000,
                                stereoPairIDs: Set<String> = []) -> [String: Double] {
        var post: [String: Double] = [:]
        for m in ms where m.ok && m.levelDB.isFinite && m.levelDB > -119 {
            var lvl = m.levelDB
            if let f = filters[m.id], !f.isEmpty {
                let resp = m.responseDB.flatMap { $0.count == analysisBands.count ? $0 : nil }
                    ?? [Double?](repeating: 0, count: analysisBands.count)
                if let a = kWeightedLevelDB(response: resp, filters: f, sampleRate: sampleRate),
                   let b = kWeightedLevelDB(response: resp, filters: nil, sampleRate: sampleRate) {
                    lvl += a - b
                }
            }
            if stereoPairIDs.contains(m.id) { lvl -= stereoPairCoherenceBiasDB }
            post[m.id] = lvl
        }
        guard let minLevel = post.values.min() else { return [:] }
        return post.mapValues { max(maxLevelMatchCutDB, min(0, ((minLevel - $0) * 10).rounded() / 10)) }
    }
}
