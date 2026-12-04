import Foundation
import Accelerate

enum Chirp {
    /// Linear sine sweep with raised-cosine fades. Same formula on Mac (playback) and iPhone (matched filter).
    /// `quadrature`: the same sweep 90° shifted (cosine), to get the matched filter's envelope.
    static func make(sampleRate: Double, duration: Double, f0: Double, f1: Double, amplitude: Float = 0.7,
                     quadrature: Bool = false) -> [Float] {
        let n = max(16, Int(duration * sampleRate))
        var out = [Float](repeating: 0, count: n)
        let k = (f1 - f0) / duration
        let fade = max(1, n / 10)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let phase = 2 * Double.pi * (f0 * t + 0.5 * k * t * t) + (quadrature ? Double.pi / 2 : 0)
            var w = 1.0
            if i < fade {
                w = 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fade))
            } else if i >= n - fade {
                w = 0.5 - 0.5 * cos(Double.pi * Double(n - 1 - i) / Double(fade))
            }
            out[i] = Float(sin(phase) * w) * amplitude
        }
        return out
    }
}

extension Chirp {
    /// Exponential (log) sine sweep with short raised-cosine fades: equal energy per octave, so the
    /// bass gets as much signal as the treble. Used for Farina ESS deconvolution and tone matching.
    static func makeLog(sampleRate: Double, duration: Double, f0: Double, f1: Double, amplitude: Float = 1) -> [Float] {
        let n = max(16, Int(duration * sampleRate))
        var out = [Float](repeating: 0, count: n)
        let r = log(f1 / f0)
        let fade = max(1, Int(0.02 * sampleRate))
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let phase = 2 * Double.pi * f0 * duration / r * (exp(t / duration * r) - 1)
            var w = 1.0
            if i < fade {
                w = 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fade))
            } else if i >= n - fade {
                w = 0.5 - 0.5 * cos(Double.pi * Double(n - 1 - i) / Double(fade))
            }
            out[i] = Float(sin(phase) * w) * amplitude
        }
        return out
    }

    /// Farina inverse filter for `makeLog`: time-reversed sweep with −6 dB/octave amplitude weighting
    /// so `makeLog * makeLogInverse` yields a flat-spectrum Dirac impulse and separates harmonics
    /// to exact negative time offsets `−T · ln(m) / ln(f1/f0)`.
    static func makeLogInverse(sampleRate: Double, duration: Double, f0: Double, f1: Double) -> [Float] {
        let x = makeLog(sampleRate: sampleRate, duration: duration, f0: f0, f1: f1, amplitude: 1)
        let n = x.count
        let r = log(f1 / f0)
        var inv = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let w = exp(-r * Double(i) / Double(n))
            inv[i] = x[n - 1 - i] * Float(w)
        }
        return inv
    }
}

/// Deconvolved Room Impulse Response (RIR) and harmonic distortion metrics for one speaker.
struct ImpulseAnalysis {
    /// Deconvolved linear RIR (full convolution buffer; direct arrival sits at `peakIndex`).
    let rir: [Float]
    /// Direct-sound sample index inside `rir`.
    let peakIndex: Int
    /// Sub-sample direct arrival index inside `rir` (parabolic refinement).
    let fractionalPeakIndex: Double
    /// Peak-to-RMS crest factor around the direct peak. Low values (< 6) indicate BT sawtooth wrap.
    let crestFactor: Double
    /// True when deconvolution produced a clean impulse; false triggers raw FFT fallback.
    let valid: Bool
    /// 2nd + 3rd harmonic distortion (%) per `ToneMatch.analysisBands` band (nil where SNR too low).
    let thdByBand: [Double?]
    /// Summary bass harmonic distortion (%) across 50–160 Hz (max of valid bass bands).
    let thdBassPct: Double?
}

/// Extended output from `CalibrationAnalyzer.analyzeFull`, preserving `CalibrationResult` compatibility
/// while exposing per-repetition offsets, RIRs, 1/12-oct FDW spectra, and THD metrics for Wave 2 UI/EQ.
struct DetailedAnalysis {
    let result: CalibrationResult
    let arrivals: [[(index: Int, snr: Double)]]
    /// Per-speaker per-repetition arrival offsets (ms relative to expected slot cadence, pre-normalization).
    let repOffsetsMs: [[Double]]
    /// Estimated global Mac-to-mic clock drift (ppm) from non-drifting speakers.
    let clockDriftPPM: Double
    /// Per-speaker deconvolved RIR analysis (nil when no sweep was played or speaker not heard).
    let impulses: [ImpulseAnalysis?]
    /// Per-speaker 1/12-oct FDW frequency responses (`ToneMatch.fineBands`).
    let fineResponsesDB: [[Double?]?]
    /// Per-speaker summary bass THD (%) across 50–160 Hz.
    let thdBassPct: [Double?]
    /// Per-speaker THD (%) per `ToneMatch.analysisBands` band.
    let thdByBand: [[Double?]?]
}

enum CalibrationError: LocalizedError {
    case tooShort
    case noSignal
    case speakersNotHeard([String])

    var errorDescription: String? {
        switch self {
        case .tooShort: "The recording was too short."
        case .noSignal: "Couldn't hear any calibration chirps. Turn the speakers up and keep the mic close to your seat."
        case .speakersNotHeard(let names): "Couldn't reliably hear: \(names.joined(separator: ", ")). Turn them up or move closer, then try again."
        }
    }
}

enum CalibrationAnalyzer {
    /// Finds the arrival time of every chirp in `recording` and returns per-speaker offsets.
    /// Offsets are relative (the earliest speaker is 0 ms), so no clock sync between devices is needed:
    /// all chirps are scheduled on the Mac's single output clock at exactly known spacings.
    static func analyze(recording: [Float], sampleRate sr: Double, plan: CalibrationPlan) throws -> CalibrationResult {
        try analyzeDetailed(recording: recording, sampleRate: sr, plan: plan).result
    }

    /// Also returns where each chirp was found: per speaker, per repetition, (sample index, SNR dB).
    static func analyzeDetailed(recording: [Float], sampleRate sr: Double, plan: CalibrationPlan) throws
        -> (result: CalibrationResult, arrivals: [[(index: Int, snr: Double)]]) {
        let full = try analyzeFull(recording: recording, sampleRate: sr, plan: plan)
        return (full.result, full.arrivals)
    }

    /// Full analysis returning timing, per-rep offsets, resampled Farina ESS RIRs, FDW spectra, and THD.
    static func analyzeFull(recording: [Float], sampleRate sr: Double, plan: CalibrationPlan) throws -> DetailedAnalysis {
        let tmpl = Chirp.make(sampleRate: sr, duration: plan.chirpDuration, f0: plan.f0, f1: plan.f1, amplitude: 1)
        let m = tmpl.count
        guard recording.count > m * 8 else { throw CalibrationError.tooShort }

        // Matched filter (cross-correlation) via vDSP_conv with a positive filter stride.
        let outLen = recording.count - m + 1
        var corr = [Float](repeating: 0, count: outLen)
        recording.withUnsafeBufferPointer { s in
            tmpl.withUnsafeBufferPointer { f in
                corr.withUnsafeMutableBufferPointer { r in
                    vDSP_conv(s.baseAddress!, 1, f.baseAddress!, 1, r.baseAddress!, 1,
                              vDSP_Length(outLen), vDSP_Length(m))
                }
            }
        }
        var energy: Float = 0
        vDSP_svesq(tmpl, 1, &energy, vDSP_Length(m))
        var scale = 1 / max(energy, 1e-9)
        vDSP_vsmul(corr, 1, &scale, &corr, 1, vDSP_Length(outLen))
        vDSP_vabs(corr, 1, &corr, 1, vDSP_Length(outLen))

        // Noise floor = median of |corr|.
        let step = max(1, outLen / 40000)
        var sub = Swift.stride(from: 0, to: outLen, by: step).map { corr[$0] }
        sub.sort()
        let noise = max(sub[sub.count / 2], 1e-9)
        var gmax: Float = 0
        vDSP_maxv(corr, 1, &gmax, vDSP_Length(outLen))
        guard gmax > noise * 8 else { throw CalibrationError.noSignal }

        // Anchor: the first speaker's first chirp should land shortly after the preroll.
        let S = plan.spacing * sr
        let half = Int(S * 0.45)
        let searchLo = max(0, Int((plan.preroll - 0.2) * sr))
        let searchHi = min(outLen, Int((plan.preroll + 0.8) * sr))
        let thr = max(noise * 12, gmax * 0.03)
        var anchor = Int((plan.preroll + 0.2) * sr)
        if searchLo < searchHi {
            let pk = argmax(corr, searchLo..<searchHi)
            if pk.value > thr {
                var idx = pk.index
                let back = max(searchLo, pk.index - Int(0.010 * sr))
                if let f = (back..<pk.index).first(where: { corr[$0] >= 0.5 * pk.value }) {
                    idx = argmax(corr, f..<min(searchHi, f + Int(0.002 * sr) + 1)).index
                }
                anchor = idx
            }
        }

        // Quiet room-noise mean-square power before the first chirp (for phase-invariant RMS level matching).
        let bgHi = max(0, anchor - Int(0.05 * sr))
        let bgLo = max(0, anchor - Int(0.45 * sr))
        var bgPower = 0.0
        if bgHi - bgLo > Int(0.05 * sr) {
            var ssq: Float = 0
            recording.withUnsafeBufferPointer { rp in
                vDSP_svesq(rp.baseAddress! + bgLo, 1, &ssq, vDSP_Length(bgHi - bgLo))
            }
            bgPower = Double(ssq) / Double(bgHi - bgLo)
        }

        let n = plan.slotIDs.count
        var offsets = Array(repeating: [(rep: Int, ms: Double)](), count: n)
        var levels = Array(repeating: [Double](), count: n)
        var snrs = Array(repeating: [Double](), count: n)
        var arrivals = Array(repeating: [(index: Int, snr: Double)](), count: n)

        for r in 0..<plan.reps {
            for k in 0..<n {
                let j = r * n + k
                let center = anchor + Int((Double(j) * S).rounded())
                let lo = max(0, center - half)
                let hi = min(outLen, center + half)
                guard hi - lo > m else { continue }
                let peak = argmax(corr, lo..<hi)
                // Prefer the direct sound over a louder late reflection:
                // earliest point within 10 ms before the peak that reaches half its height.
                var idx = peak.index
                let back = max(lo, peak.index - Int(0.010 * sr))
                if let f = (back..<peak.index).first(where: { corr[$0] >= 0.5 * peak.value }) {
                    idx = argmax(corr, f..<min(hi, f + Int(0.002 * sr) + 1)).index
                }
                let v = corr[idx]
                // Phase-invariant RMS amplitude of the chirp window.
                let winEnd = min(recording.count, idx + m)
                var sigPow = Double(v * v)
                if winEnd > idx {
                    var ssq: Float = 0
                    recording.withUnsafeBufferPointer { rp in
                        vDSP_svesq(rp.baseAddress! + idx, 1, &ssq, vDSP_Length(winEnd - idx))
                    }
                    let netPow = Double(ssq) / Double(winEnd - idx) - bgPower
                    if netPow > bgPower * 0.5 { sigPow = netPow }
                }
                offsets[k].append((r, Double(idx - center) / sr * 1000))
                levels[k].append(sigPow.squareRoot())
                snrs[k].append(20 * log10(Double(v) / Double(noise)))
                arrivals[k].append((idx, 20 * log10(Double(v) / Double(noise))))
            }
        }

        var ms: [SlotMeasurement] = []
        var rawOffset = [Double](repeating: 0, count: n)
        var repOffsetsMs = Array(repeating: [Double](), count: n)
        var refClockSlopes: [Double] = []

        for k in 0..<n {
            let allO = offsets[k], allL = levels[k], allS = snrs[k]
            repOffsetsMs[k] = allO.map(\.ms)
            guard !allO.isEmpty else {
                ms.append(SlotMeasurement(id: plan.slotIDs[k], name: plan.slotNames[k], offsetMs: 0, levelDB: -120, snrDB: 0, jitterMs: 0, ok: false))
                continue
            }
            let maxSnr = allS.max() ?? 0
            let snrFloor = max(6.0, maxSnr - 22.0)
            let validIdx = allS.indices.filter { allS[$0] >= snrFloor }
            let oPairs = validIdx.map { allO[$0] }
            let o = oPairs.map(\.ms)
            let l = validIdx.map { allL[$0] }
            let s = validIdx.map { allS[$0] }
            guard !o.isEmpty else {
                ms.append(SlotMeasurement(id: plan.slotIDs[k], name: plan.slotNames[k], offsetMs: 0, levelDB: -120, snrDB: maxSnr, jitterMs: 0, ok: false))
                continue
            }

            let med = median(o)
            let inliers = o.filter { abs($0 - med) <= 3 }
            let jitter = (inliers.max() ?? 0) - (inliers.min() ?? 0)
            let snr = median(s)
            var ok = snr > 6 && inliers.count >= 2 && inliers.count * 2 > o.count
            var offset = median(inliers.isEmpty ? o : inliers)
            var drift: Double?
            if !ok && snr > 6, let fit = Self.lineFit(oPairs, secondsPerRep: Double(n) * plan.spacing),
               fit.maxResidual < 8.0, abs(fit.slope) > 0.3 {
                ok = true
                offset = fit.mean
                drift = fit.slope
            }
            let span = (o.max() ?? 0) - (o.min() ?? 0)
            if !ok && snr > 18 && o.count >= 2 && span <= 60 {
                ok = true
                offset = med
                if let fit = Self.lineFit(oPairs, secondsPerRep: Double(n) * plan.spacing), abs(fit.slope) > 0.2 {
                    drift = fit.slope
                } else {
                    drift = span / max(1, Double(n) * plan.spacing * Double(max(1, o.count - 1)))
                }
            }
            // Non-drifting, low-jitter speakers let us measure small global Mac↔mic crystal ppm.
            if ok && drift == nil && jitter < 1.5,
               let fit = Self.lineFit(oPairs, secondsPerRep: Double(n) * plan.spacing),
               fit.maxResidual < 0.8 && abs(fit.slope) < 0.5 {
                refClockSlopes.append(fit.slope)
            }
            let tMid = (Double(plan.reps - 1) / 2 * Double(n) + Double(k)) * plan.spacing
            let sweepDrift = (drift ?? 0) * (plan.sweepStart(k) - tMid)
            rawOffset[k] = offset + max(-60, min(60, sweepDrift))
            ms.append(SlotMeasurement(id: plan.slotIDs[k], name: plan.slotNames[k],
                                      offsetMs: offset, levelDB: 20 * log10(max(median(l), 1e-9)),
                                      snrDB: snr, jitterMs: drift == nil ? jitter : span, ok: ok,
                                      driftMsPerSec: drift))
        }

        // Global Mac↔mic crystal mismatch in ppm (median across non-drifting speakers; 1 ms/s = 1000 ppm).
        let clockDriftPPM = refClockSlopes.isEmpty ? 0.0 : median(refClockSlopes) * 1000.0

        var impulses = [ImpulseAnalysis?](repeating: nil, count: n)
        var fineResponses = [[Double?]?](repeating: nil, count: n)
        var thdBass = [Double?](repeating: nil, count: n)
        var thdBands = [[Double?]?](repeating: nil, count: n)

        if let sweepDur = plan.sweepDuration {
            let fallbackResp = sweepResponses(recording, sr: sr, plan: plan, sweepDuration: sweepDur, anchor: anchor,
                                              offsetsMs: rawOffset, ok: ms.map(\.ok))
            let pre = Int(0.08 * sr), post = Int(0.30 * sr)
            let sweepLen = max(16, Int(sweepDur * sr))
            let segLen = sweepLen + pre + post
            let refSweep = Chirp.makeLog(sampleRate: sr, duration: sweepDur, f0: ToneMatch.sweepF0, f1: ToneMatch.sweepF1)
            let invFilter = Chirp.makeLogInverse(sampleRate: sr, duration: sweepDur, f0: ToneMatch.sweepF0, f1: ToneMatch.sweepF1)
            let rawRefIR = fftConvolve(refSweep, invFilter)
            let refPeak = refSweep.count - 1
            let refScale = referencePassbandScale(rawRefIR, peakIndex: refPeak, sampleRate: sr)
            var refIR = rawRefIR
            var invScale = Float(1.0 / max(refScale, 1e-12))
            vDSP_vsmul(refIR, 1, &invScale, &refIR, 1, vDSP_Length(refIR.count))
            var normInv = invFilter
            vDSP_vsmul(normInv, 1, &invScale, &normInv, 1, vDSP_Length(normInv.count))

            let midBands = ToneMatch.analysisBands.indices.filter {
                ToneMatch.analysisBands[$0] >= 300 && ToneMatch.analysisBands[$0] <= 3200
            }

            for k in 0..<n where ms[k].ok {
                let start = anchor + Int((plan.sweepStart(k) * sr).rounded()) + Int((rawOffset[k] / 1000 * sr).rounded()) - pre
                var chosenResp = fallbackResp[k]
                if start >= 0, start + segLen <= recording.count {
                    let seg = Array(recording[start..<(start + segLen)])
                    let rateScale = 1.0 + (clockDriftPPM * 1e-6) + ((ms[k].driftMsPerSec ?? 0.0) / 1000.0)
                    let imp = deconvolveRIR(
                        segment: seg,
                        invFilter: normInv,
                        refIR: refIR,
                        refPeakIndex: refPeak,
                        sweepDuration: sweepDur,
                        expectedPreSamples: pre,
                        f0: ToneMatch.sweepF0,
                        f1: ToneMatch.sweepF1,
                        sampleRate: sr,
                        rateScale: rateScale
                    )
                    impulses[k] = imp
                    if imp.valid {
                        let fdwCoarse = fdwSpectrum(
                            rir: imp.rir, peakIndex: imp.peakIndex,
                            refIR: refIR, refPeakIndex: refPeak,
                            sampleRate: sr, bands: ToneMatch.analysisBands,
                            cycles: 8.0, averageCluster: true
                        )
                        let fdwFine = fdwSpectrum(
                            rir: imp.rir, peakIndex: imp.peakIndex,
                            refIR: refIR, refPeakIndex: refPeak,
                            sampleRate: sr, bands: ToneMatch.fineBands,
                            cycles: 8.0, averageCluster: false
                        )
                        // Accept FDW response if it resolved the midrange cleanly; otherwise keep raw FFT fallback.
                        let validMidCount = midBands.compactMap { fdwCoarse[$0] }.count
                        if validMidCount >= 5 {
                            chosenResp = fdwCoarse
                            fineResponses[k] = fdwFine
                            thdBands[k] = imp.thdByBand
                            thdBass[k] = imp.thdBassPct
                        }
                    }
                }
                ms[k].responseDB = chosenResp
                if let r = chosenResp {
                    if let kLvl = ToneMatch.kWeightedLevelDB(response: r, filters: nil, bands: ToneMatch.analysisBands, sampleRate: sr) {
                        ms[k].levelDB = kLvl
                    } else {
                        let mid = midBands.compactMap { r[$0] }
                        if mid.count >= 5 {
                            ms[k].levelDB = mid.reduce(0, +) / Double(mid.count)
                        }
                    }
                }
            }
        }

        // Normalize so the earliest (good) speaker is 0 ms and the loudest is 0 dB.
        let good = ms.filter(\.ok)
        if let minO = good.map(\.offsetMs).min(), let maxL = good.map(\.levelDB).max() {
            for i in ms.indices {
                ms[i].offsetMs -= minO
                ms[i].levelDB -= maxL
            }
        }
        return DetailedAnalysis(
            result: CalibrationResult(planID: plan.id, sampleRate: sr, measurements: ms),
            arrivals: arrivals,
            repOffsetsMs: repOffsetsMs,
            clockDriftPPM: clockDriftPPM,
            impulses: impulses,
            fineResponsesDB: fineResponses,
            thdBassPct: thdBass,
            thdByBand: thdBands
        )
    }

    // MARK: Hybrid Resampled Farina ESS Deconvolution, FDW & Harmonic THD

    /// Convenience entry point for deconvolving a single recorded log-sweep segment into an RIR + THD.
    static func deconvolveRIR(
        segment: [Float],
        sweepDuration: Double,
        expectedPreSamples: Int = 0,
        f0: Double = ToneMatch.sweepF0,
        f1: Double = ToneMatch.sweepF1,
        sampleRate sr: Double,
        rateScale: Double = 1.0
    ) -> ImpulseAnalysis {
        let refSweep = Chirp.makeLog(sampleRate: sr, duration: sweepDuration, f0: f0, f1: f1)
        let invFilter = Chirp.makeLogInverse(sampleRate: sr, duration: sweepDuration, f0: f0, f1: f1)
        let rawRefIR = fftConvolve(refSweep, invFilter)
        let refPeak = refSweep.count - 1
        let refScale = referencePassbandScale(rawRefIR, peakIndex: refPeak, sampleRate: sr)
        var invScale = Float(1.0 / max(refScale, 1e-12))
        var refIR = rawRefIR
        vDSP_vsmul(refIR, 1, &invScale, &refIR, 1, vDSP_Length(refIR.count))
        var normInv = invFilter
        vDSP_vsmul(normInv, 1, &invScale, &normInv, 1, vDSP_Length(normInv.count))
        return deconvolveRIR(
            segment: segment,
            invFilter: normInv,
            refIR: refIR,
            refPeakIndex: refPeak,
            sweepDuration: sweepDuration,
            expectedPreSamples: expectedPreSamples,
            f0: f0,
            f1: f1,
            sampleRate: sr,
            rateScale: rateScale
        )
    }

    private static func deconvolveRIR(
        segment: [Float],
        invFilter: [Float],
        refIR: [Float],
        refPeakIndex: Int,
        sweepDuration: Double,
        expectedPreSamples: Int,
        f0: Double,
        f1: Double,
        sampleRate sr: Double,
        rateScale: Double
    ) -> ImpulseAnalysis {
        let seg = abs(rateScale - 1.0) > 1e-6 ? resampleCubic(segment, scale: rateScale) : segment
        let rir = fftConvolve(seg, invFilter)
        let ns = invFilter.count
        let expectedPeak = expectedPreSamples + ns - 1
        let searchMargin = Int(0.14 * sr)
        let lo = max(0, expectedPeak - searchMargin)
        let hi = min(rir.count, expectedPeak + searchMargin)
        guard hi > lo else {
            return ImpulseAnalysis(rir: rir, peakIndex: 0, fractionalPeakIndex: 0, crestFactor: 0, valid: false,
                                   thdByBand: Array(repeating: nil, count: ToneMatch.analysisBands.count), thdBassPct: nil)
        }

        // Find strongest impulse peak in search range, then walk back up to 10 ms to direct-sound onset.
        var absBuf = [Float](repeating: 0, count: hi - lo)
        rir.withUnsafeBufferPointer { rp in
            absBuf.withUnsafeMutableBufferPointer { ap in
                vDSP_vabs(rp.baseAddress! + lo, 1, ap.baseAddress!, 1, vDSP_Length(hi - lo))
            }
        }
        let localPk = argmax(absBuf, 0..<absBuf.count)
        var peakIdx = lo + localPk.index
        let back = max(0, localPk.index - Int(0.010 * sr))
        if let f = (back..<localPk.index).first(where: { absBuf[$0] >= 0.5 * localPk.value }) {
            let onsetEnd = min(absBuf.count, f + Int(0.002 * sr) + 1)
            peakIdx = lo + argmax(absBuf, f..<onsetEnd).index
        }

        // Parabolic sub-sample peak interpolation.
        var fracPeak = Double(peakIdx)
        if peakIdx > 0 && peakIdx < rir.count - 1 {
            let a = Double(abs(rir[peakIdx - 1]))
            let b = Double(abs(rir[peakIdx]))
            let c = Double(abs(rir[peakIdx + 1]))
            let den = a - 2 * b + c
            if den < -1e-12 {
                fracPeak += max(-0.5, min(0.5, 0.5 * (a - c) / den))
            }
        }

        // Crest factor + split-band coherence check: detects both smeared sweeps and mid-sweep BT
        // sawtooth wraps (where the <600 Hz and >1 kHz halves deconvolve at different time offsets).
        let cfLo = max(0, peakIdx - Int(0.05 * sr))
        let cfHi = min(rir.count, peakIdx + Int(0.10 * sr))
        var ssq: Float = 0
        if cfHi > cfLo {
            rir.withUnsafeBufferPointer { rp in
                vDSP_svesq(rp.baseAddress! + cfLo, 1, &ssq, vDSP_Length(cfHi - cfLo))
            }
        }
        let rms = (Double(ssq) / Double(max(1, cfHi - cfLo))).squareRoot()
        let crest = Double(abs(rir[peakIdx])) / max(rms, 1e-12)
        let splitShiftMs = lowBandArrivalShiftMs(rir: rir, peakIndex: peakIdx, sampleRate: sr)
        let valid = crest >= 6.0 && abs(rir[peakIdx]) > 1e-6 && abs(splitShiftMs) <= 12.0

        let (thdBands, thdBass) = valid
            ? harmonicTHD(rir: rir, peakIndex: peakIdx, refIR: refIR, refPeakIndex: refPeakIndex,
                          sweepDuration: sweepDuration, f0: f0, f1: f1, sampleRate: sr)
            : (Array(repeating: nil, count: ToneMatch.analysisBands.count), nil)

        return ImpulseAnalysis(
            rir: rir,
            peakIndex: peakIdx,
            fractionalPeakIndex: fracPeak,
            crestFactor: crest,
            valid: valid,
            thdByBand: thdBands,
            thdBassPct: thdBass
        )
    }

    /// Frequency-Dependent Windowed (FDW) frequency response from a deconvolved RIR.
    /// Above 300 Hz uses a `cycles`-cycle right window (stripping wall/desk reflections);
    /// below 300 Hz widens up to 15 cycles / 250 ms to capture modal room behavior cleanly.
    static func fdwSpectrum(
        rir: [Float],
        peakIndex: Int,
        refIR: [Float],
        refPeakIndex: Int,
        sampleRate sr: Double,
        bands: [Double] = ToneMatch.analysisBands,
        cycles: Double = 8.0,
        averageCluster: Bool = true
    ) -> [Double?] {
        // Noise reference well before H1..H8 in the deconvolved RIR ([-0.72 s, -0.60 s] relative to peak).
        let nzCenter = peakIndex - Int(0.66 * sr)
        let hasNoiseRef = nzCenter - Int(0.05 * sr) >= 0 && nzCenter + Int(0.05 * sr) < rir.count

        func evalBandPower(_ buf: [Float], center: Int, freq: Double, leftSec: Double, rightSec: Double) -> Double {
            let nL = max(8, Int((leftSec * sr).rounded()))
            let nR = max(16, Int((rightSec * sr).rounded()))
            let start = max(0, center - nL)
            let end = min(buf.count, center + nR)
            guard end > start + 4 else { return 0 }
            let fadeStart = center + Int(Double(nR) * 0.65)
            let fadeLen = max(1, (center + nR) - fadeStart)
            let w = 2.0 * Double.pi * freq / sr
            var re = 0.0, im = 0.0
            for i in start..<end {
                let win: Double
                if i < center {
                    let t = Double(i - (center - nL)) / Double(nL)
                    win = 0.5 - 0.5 * cos(Double.pi * max(0, min(1, t)))
                } else if i >= fadeStart {
                    let t = Double(i - fadeStart) / Double(fadeLen)
                    win = 0.5 + 0.5 * cos(Double.pi * max(0, min(1, t)))
                } else {
                    win = 1.0
                }
                let v = Double(buf[i]) * win
                let ph = w * Double(i - center)
                re += v * cos(ph)
                im -= v * sin(ph)
            }
            return re * re + im * im
        }

        let offsets: [Double] = averageCluster ? [pow(2.0, -1.0 / 12.0), 1.0, pow(2.0, 1.0 / 12.0)] : [1.0]

        return bands.map { fc -> Double? in
            let leftSec = min(0.004, max(0.0015, 0.5 * cycles / fc))
            let rightSec: Double
            if fc < ToneMatch.schroederHz {
                rightSec = min(0.25, max(0.08, 15.0 / fc))
            } else {
                rightSec = min(0.10, max(0.0025, cycles / fc))
            }
            var sigP = 0.0, refP = 0.0, nzP = 0.0
            for mult in offsets {
                let f = fc * mult
                if f < ToneMatch.sweepF0 * 0.9 || f > ToneMatch.sweepF1 * 1.05 { continue }
                sigP += evalBandPower(rir, center: peakIndex, freq: f, leftSec: leftSec, rightSec: rightSec)
                refP += evalBandPower(refIR, center: refPeakIndex, freq: f, leftSec: leftSec, rightSec: rightSec)
                if hasNoiseRef {
                    let nzRight = min(rightSec, 0.05)
                    let nzLeft = min(leftSec, 0.004)
                    // Scale noise power by effective window length ratio.
                    let lenScale = (leftSec + rightSec) / max(nzLeft + nzRight, 1e-4)
                    nzP += evalBandPower(rir, center: nzCenter, freq: f, leftSec: nzLeft, rightSec: nzRight) * lenScale
                }
            }
            guard refP > 1e-18, sigP > 1e-18 else { return nil }
            if hasNoiseRef && sigP < nzP * 10.0 { return nil }
            return 10.0 * log10(sigP / refP)
        }
    }

    /// Extracts 2nd and 3rd harmonic distortion (%) per `ToneMatch.analysisBands` from Farina's
    /// negative-time harmonic impulses (`Δt_m = T · ln(m) / ln(f1/f0)` before `peakIndex`).
    /// When `refIR` is provided, subtracts exact sweep-fade sidelobe leakage from the reference impulse.
    static func harmonicTHD(
        rir: [Float],
        peakIndex: Int,
        refIR: [Float]? = nil,
        refPeakIndex: Int? = nil,
        sweepDuration: Double,
        f0: Double = ToneMatch.sweepF0,
        f1: Double = ToneMatch.sweepF1,
        sampleRate sr: Double
    ) -> (byBand: [Double?], bassPct: Double?) {
        let r = log(f1 / f0)
        let dt2 = Int((sweepDuration * log(2.0) / r * sr).rounded())
        let dt3 = Int((sweepDuration * log(3.0) / r * sr).rounded())
        let h2Center = peakIndex - dt2
        let h3Center = peakIndex - dt3
        let nzCenter = peakIndex - Int(0.66 * sr)
        let pre = Int(0.015 * sr)
        let post = Int(0.050 * sr)

        func sliceDFT(_ buf: [Float], _ center: Int, freq: Double) -> Double {
            let lo = center - pre, hi = center + post
            guard lo >= 0, hi <= buf.count, hi > lo + 4 else { return 0 }
            let n = hi - lo
            let w = 2.0 * Double.pi * freq / sr
            var re = 0.0, im = 0.0
            for i in 0..<n {
                // Hann window across the 65 ms harmonic slice for tight side-lobe rejection.
                let win = 0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(n - 1))
                let v = Double(buf[lo + i]) * win
                let ph = w * Double(i)
                re += v * cos(ph)
                im -= v * sin(ph)
            }
            return re * re + im * im
        }

        let hasNoise = nzCenter - pre >= 0 && nzCenter + post <= rir.count
        var byBand = [Double?](repeating: nil, count: ToneMatch.analysisBands.count)
        var bassVals: [Double] = []

        for (b, f) in ToneMatch.analysisBands.enumerated() {
            guard f * 2.0 <= f1 * 0.98 else { continue }
            let p1 = sliceDFT(rir, peakIndex, freq: f)
            let pN1 = hasNoise ? sliceDFT(rir, nzCenter, freq: f) : 0.0
            guard p1 > max(1e-16, pN1 * 10.0) else { continue }
            let refP1 = (refIR != nil && refPeakIndex != nil) ? sliceDFT(refIR!, refPeakIndex!, freq: f) : 0.0

            var harmPower = 0.0
            if h2Center - pre >= 0 && h2Center + post <= rir.count {
                let p2 = sliceDFT(rir, h2Center, freq: f * 2.0)
                let pN2 = hasNoise ? sliceDFT(rir, nzCenter, freq: f * 2.0) : 0.0
                var leak2 = 0.0
                if let ref = refIR, let rp = refPeakIndex, refP1 > 1e-16 {
                    leak2 = sliceDFT(ref, rp - dt2, freq: f * 2.0) * (p1 / refP1) * 1.5
                }
                harmPower += max(0.0, p2 - pN2 * 2.0 - leak2)
            }
            if f * 3.0 <= f1 * 0.98 && h3Center - pre >= 0 && h3Center + post <= rir.count {
                let p3 = sliceDFT(rir, h3Center, freq: f * 3.0)
                let pN3 = hasNoise ? sliceDFT(rir, nzCenter, freq: f * 3.0) : 0.0
                var leak3 = 0.0
                if let ref = refIR, let rp = refPeakIndex, refP1 > 1e-16 {
                    leak3 = sliceDFT(ref, rp - dt3, freq: f * 3.0) * (p1 / refP1) * 1.5
                }
                harmPower += max(0.0, p3 - pN3 * 2.0 - leak3)
            }
            let pct = min(100.0, 100.0 * (harmPower / p1).squareRoot())
            byBand[b] = (pct * 10).rounded() / 10
            if f >= 50.0 && f <= 160.0 {
                bassVals.append(pct)
            }
        }
        let bassSummary = bassVals.isEmpty ? nil : ((bassVals.max() ?? 0) * 10).rounded() / 10
        return (byBand, bassSummary)
    }

    /// Detects mid-sweep Bluetooth sawtooth buffer jumps by comparing the arrival time of the
    /// low-frequency RIR (<600 Hz) against the broadband direct peak. In a causal physical speaker
    /// both halves arrive together (within a few ms); a mid-sweep jump shifts the bass half by the jump size.
    private static func lowBandArrivalShiftMs(rir: [Float], peakIndex: Int, sampleRate sr: Double) -> Double {
        let half = Int(0.06 * sr)
        let lo = max(0, peakIndex - half)
        let hi = min(rir.count, peakIndex + half)
        let n = hi - lo
        guard n > 64 else { return 0 }
        // 2nd-order Butterworth LPF at 600 Hz.
        let w0 = 2.0 * Double.pi * 600.0 / sr
        let cs = cos(w0), alpha = sin(w0) / (2.0 * 0.70710678)
        let a0 = 1.0 + alpha
        let b0 = (1.0 - cs) * 0.5 / a0, b1 = (1.0 - cs) / a0, b2 = b0
        let a1 = -2.0 * cs / a0, a2 = (1.0 - alpha) / a0
        var lp = [Float](repeating: 0, count: n)
        var z1 = 0.0, z2 = 0.0
        for i in 0..<n {
            let x = Double(rir[lo + i])
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            lp[i] = Float(abs(y))
        }
        let pk = argmax(lp, 0..<n)
        // Walk back up to 10 ms to direct onset in the low-pass band.
        var onset = pk.index
        let back = max(0, pk.index - Int(0.010 * sr))
        if let f = (back..<pk.index).first(where: { lp[$0] >= 0.5 * pk.value }) {
            onset = argmax(lp, f..<min(n, f + Int(0.004 * sr) + 1)).index
        }
        return Double((lo + onset) - peakIndex) / sr * 1000.0
    }

    /// Downsampled Energy-Time Curve (ETC) in dB (0 dB at direct peak, floored at −60 dB) over
    /// `[−2 ms, +durationMs]` for Wave 2 UI impulse/reflection visualization.
    static func analyzeImpulseEnvelope(
        _ rir: [Float],
        peakIndex: Int,
        sampleRate sr: Double,
        durationMs: Double = 80.0,
        points: Int = 160
    ) -> [Double] {
        guard !rir.isEmpty, peakIndex >= 0, peakIndex < rir.count, points > 0 else { return [] }
        let start = max(0, peakIndex - Int(0.002 * sr))
        let end = min(rir.count, peakIndex + Int(durationMs / 1000.0 * sr))
        guard end > start else { return [] }
        let peakVal = max(Double(abs(rir[peakIndex])), 1e-9)
        let span = Double(end - start)
        return (0..<points).map { p in
            let lo = start + Int((Double(p) / Double(points) * span).rounded(.down))
            let hi = max(lo + 1, min(end, start + Int((Double(p + 1) / Double(points) * span).rounded(.up))))
            var mx: Float = 0
            for i in lo..<hi { mx = max(mx, abs(rir[i])) }
            let db = 20.0 * log10(max(Double(mx) / peakVal, 1e-3))
            return max(-60.0, min(0.0, db))
        }
    }

    // MARK: Fast 2.5s Mac-Mic Quick Re-Sync

    /// Fast 2-rep, 0.4 s-spacing timing re-sync designed to catch Bluetooth reconnect latency jumps
    /// using the Mac's built-in microphone alone plus stored seat-to-Mac `geometricOffsetsMs`.
    /// Uses an asymmetric search window (`[−50 ms, +(spacing − 40 ms)]`) so Bluetooth speakers up to
    /// +350 ms late are captured cleanly even with tight 0.4 s chirp spacing.
    static func quickTimingOffsets(
        recording: [Float],
        sampleRate sr: Double,
        slotIDs: [String],
        slotNames: [String],
        spacing: Double = 0.4,
        reps: Int = 2,
        chirpDuration: Double = 0.08,
        f0: Double = 700,
        f1: Double = 7000,
        preroll: Double = 0.25,
        geometricOffsetsMs: [String: Double] = [:]
    ) throws -> [String: Double] {
        let tmpl = Chirp.make(sampleRate: sr, duration: chirpDuration, f0: f0, f1: f1, amplitude: 1)
        let m = tmpl.count
        guard recording.count > m * 4 else { throw CalibrationError.tooShort }

        let outLen = recording.count - m + 1
        var corr = [Float](repeating: 0, count: outLen)
        recording.withUnsafeBufferPointer { s in
            tmpl.withUnsafeBufferPointer { f in
                corr.withUnsafeMutableBufferPointer { r in
                    vDSP_conv(s.baseAddress!, 1, f.baseAddress!, 1, r.baseAddress!, 1,
                              vDSP_Length(outLen), vDSP_Length(m))
                }
            }
        }
        var energy: Float = 0
        vDSP_svesq(tmpl, 1, &energy, vDSP_Length(m))
        var scale = 1 / max(energy, 1e-9)
        vDSP_vsmul(corr, 1, &scale, &corr, 1, vDSP_Length(outLen))
        vDSP_vabs(corr, 1, &corr, 1, vDSP_Length(outLen))

        let step = max(1, outLen / 20000)
        var sub = Swift.stride(from: 0, to: outLen, by: step).map { corr[$0] }
        sub.sort()
        let noise = max(sub[sub.count / 2], 1e-9)
        var gmax: Float = 0
        vDSP_maxv(corr, 1, &gmax, vDSP_Length(outLen))
        guard gmax > noise * 8 else { throw CalibrationError.noSignal }

        // Anchor on slot 0's first chirp (typically wired built-in speaker).
        let searchLo = max(0, Int((preroll - 0.15) * sr))
        let searchHi = min(outLen, Int((preroll + 0.45) * sr))
        guard searchHi > searchLo else { throw CalibrationError.tooShort }
        let pk0 = argmax(corr, searchLo..<searchHi)
        guard pk0.value > max(noise * 10, gmax * 0.03) else { throw CalibrationError.noSignal }
        var anchor = pk0.index
        let back0 = max(searchLo, pk0.index - Int(0.010 * sr))
        if let f = (back0..<pk0.index).first(where: { corr[$0] >= 0.5 * pk0.value }) {
            anchor = argmax(corr, f..<min(searchHi, f + Int(0.002 * sr) + 1)).index
        }

        let n = slotIDs.count
        let S = spacing * sr
        // Asymmetric window: allows up to +(spacing - 40 ms) late BT latency while guarding −50 ms early.
        let winPre = Int(0.05 * sr)
        let winPost = Int(max(0.18, spacing - 0.04) * sr)
        var rawOffsets: [String: Double] = [:]
        var missing: [String] = []

        for k in 0..<n {
            var repMs: [Double] = []
            var repSnr: [Double] = []
            for r in 0..<reps {
                let j = r * n + k
                let center = anchor + Int((Double(j) * S).rounded())
                let lo = max(0, center - winPre)
                let hi = min(outLen, center + winPost)
                guard hi - lo > m else { continue }
                let pk = argmax(corr, lo..<hi)
                var idx = pk.index
                let back = max(lo, pk.index - Int(0.010 * sr))
                if let f = (back..<pk.index).first(where: { corr[$0] >= 0.5 * pk.value }) {
                    idx = argmax(corr, f..<min(hi, f + Int(0.002 * sr) + 1)).index
                }
                let snr = 20 * log10(Double(corr[idx]) / Double(noise))
                if snr >= 8.0 {
                    repMs.append(Double(idx - center) / sr * 1000.0)
                    repSnr.append(snr)
                }
            }
            let maxSnr = repSnr.max() ?? 0
            let kept = repMs.indices.filter { repSnr[$0] >= max(8.0, maxSnr - 18.0) }.map { repMs[$0] }
            if kept.count >= 2 && abs(kept.max()! - kept.min()!) <= 15.0 {
                let avg = median(kept)
                rawOffsets[slotIDs[k]] = avg + (geometricOffsetsMs[slotIDs[k]] ?? 0.0)
            } else if kept.count == 1 && maxSnr >= 16.0 {
                // Allow single strong chirp if rep 0 woke up a sleeping BT speaker.
                rawOffsets[slotIDs[k]] = kept[0] + (geometricOffsetsMs[slotIDs[k]] ?? 0.0)
            } else {
                missing.append(k < slotNames.count ? slotNames[k] : slotIDs[k])
            }
        }
        guard !rawOffsets.isEmpty else { throw CalibrationError.speakersNotHeard(missing) }
        let minO = rawOffsets.values.min() ?? 0.0
        return rawOffsets.mapValues { (($0 - minO) * 10).rounded() / 10 }
    }

    // MARK: Direction Cues

    /// Direction pass: for every speaker, how much earlier (and louder) its chirps reach the right
    /// channel than the left of a stereo recording. Uses the direct sound only: cross-correlates
    /// the left and right matched-filter pulses right at arrival (before room reflections land).
    static func directionCues(left: [Float], right: [Float], sampleRate sr: Double, plan: CalibrationPlan) throws -> [DirectionCue] {
        let len = min(left.count, right.count)
        let ti = Chirp.make(sampleRate: sr, duration: plan.chirpDuration, f0: plan.f0, f1: plan.f1, amplitude: 1)
        let m = ti.count
        guard len > m * 8 else { throw CalibrationError.tooShort }

        let outLen = len - m + 1
        func correlate(_ x: [Float]) -> [Float] {
            var c = [Float](repeating: 0, count: outLen)
            x.withUnsafeBufferPointer { s in
                ti.withUnsafeBufferPointer { f in
                    c.withUnsafeMutableBufferPointer { r in
                        vDSP_conv(s.baseAddress!, 1, f.baseAddress!, 1, r.baseAddress!, 1,
                                  vDSP_Length(outLen), vDSP_Length(m))
                    }
                }
            }
            return c
        }
        let cL = correlate(left), cR = correlate(right)
        var comb = [Float](repeating: 0, count: outLen)
        for i in 0..<outLen { comb[i] = max(abs(cL[i]), abs(cR[i])) }
        let step = max(1, outLen / 40000)
        var sub = Swift.stride(from: 0, to: outLen, by: step).map { comb[$0] }
        sub.sort()
        let noise = max(sub[sub.count / 2], 1e-9)
        var gmax: Float = 0
        vDSP_maxv(comb, 1, &gmax, vDSP_Length(outLen))
        guard gmax > noise * 8 else { throw CalibrationError.noSignal }

        let S = plan.spacing * sr
        let half = Int(S * 0.45)
        let searchLo = max(0, Int((plan.preroll - 0.2) * sr))
        let searchHi = min(outLen, Int((plan.preroll + 0.8) * sr))
        let thr = max(noise * 12, gmax * 0.03)
        var anchor = Int((plan.preroll + 0.2) * sr)
        if searchLo < searchHi {
            let pk = argmax(comb, searchLo..<searchHi)
            if pk.value > thr {
                var idx = pk.index
                let back = max(searchLo, pk.index - Int(0.010 * sr))
                if let f = (back..<pk.index).first(where: { comb[$0] >= 0.5 * pk.value }) {
                    idx = argmax(comb, f..<min(searchHi, f + Int(0.002 * sr) + 1)).index
                }
                anchor = idx
            }
        }

        let maxLag = Int(0.0007 * sr)
        let winHalf = Int(0.0015 * sr)
        let n = plan.slotIDs.count

        return (0..<n).map { k in
            var itds: [Double] = [], ilds: [Double] = []
            for r in 0..<plan.reps {
                let j = r * n + k
                let center = anchor + Int((Double(j) * S).rounded())
                let lo = max(0, center - half)
                let hi = min(outLen, center + half)
                guard hi - lo > m else { continue }
                let pk = argmax(comb, lo..<hi)
                var idx = pk.index
                let back = max(lo, pk.index - Int(0.010 * sr))
                if let f = (back..<pk.index).first(where: { comb[$0] >= 0.5 * pk.value }) {
                    idx = argmax(comb, f..<min(hi, f + Int(0.002 * sr) + 1)).index
                }
                let snr = 20 * log10(Double(comb[idx]) / Double(noise))
                guard snr > 12 else { continue }
                let wLo = idx - winHalf, wHi = idx + winHalf
                guard wLo - maxLag >= 0, wHi + maxLag < outLen else { continue }

                var cc = [Double](repeating: 0, count: 2 * maxLag + 1)
                var eL = 0.0, eR = 0.0
                for u in wLo..<wHi {
                    let l = Double(cL[u]), rv = Double(cR[u])
                    eL += l * l; eR += rv * rv
                }
                guard eL > 0, eR > 0 else { continue }
                for li in 0..<(2 * maxLag + 1) {
                    let lag = li - maxLag
                    var s = 0.0
                    for u in wLo..<wHi { s += Double(cL[u + lag]) * Double(cR[u]) }
                    cc[li] = s
                }
                let bestI = cc.indices.max { cc[$0] < cc[$1] }!
                var frac = Double(bestI - maxLag)
                if bestI > 0 && bestI < cc.count - 1 {
                    let a = cc[bestI - 1], b = cc[bestI], c = cc[bestI + 1]
                    let den = a - 2 * b + c
                    if den < 0 { frac += 0.5 * (a - c) / den }
                }
                itds.append(frac / sr * 1000)
                ilds.append(10 * log10(eL / eR))
            }
            return DirectionCue(slotID: plan.slotIDs[k],
                                itdMs: itds.isEmpty ? nil : median(itds),
                                ildDB: ilds.isEmpty ? nil : median(ilds))
        }
    }

    // MARK: Raw Sweep Spectrum (Fallback for Sawtooth-Wrapping BT Speakers)

    /// Each speaker's frequency response from its sweep: recorded energy / played energy per
    /// 1/3-octave band. Bands that don't clear the room noise by 10 dB are left out (nil).
    static func sweepResponses(_ rec: [Float], sr: Double, plan: CalibrationPlan, sweepDuration: Double,
                               anchor: Int, offsetsMs: [Double], ok: [Bool]) -> [[Double?]?] {
        let n = plan.slotIDs.count
        let sweep = Chirp.makeLog(sampleRate: sr, duration: sweepDuration, f0: ToneMatch.sweepF0, f1: ToneMatch.sweepF1)
        let pre = Int(0.08 * sr), post = Int(0.3 * sr)
        let segLen = sweep.count + pre + post
        var fftN = 1
        while fftN < segLen { fftN <<= 1 }
        let spec = PowerSpectrum(size: fftN)
        let bandsX = spec.bands(sweep, sampleRate: sr)
        let nzHi = anchor - Int(0.05 * sr), nzLo = max(0, anchor - Int(0.45 * sr))
        var bandsN: [Double]?
        if nzHi - nzLo > Int(0.1 * sr) {
            let scale = Double(segLen) / Double(nzHi - nzLo)
            bandsN = spec.bands(Array(rec[nzLo..<nzHi]), sampleRate: sr).map { $0 * scale }
        }
        var out = [[Double?]?](repeating: nil, count: n)
        for k in 0..<n where ok[k] {
            let start = anchor + Int((plan.sweepStart(k) * sr).rounded()) + Int((offsetsMs[k] / 1000 * sr).rounded()) - pre
            guard start >= 0, start + segLen <= rec.count else { continue }
            let bandsY = spec.bands(Array(rec[start..<(start + segLen)]), sampleRate: sr)
            out[k] = ToneMatch.analysisBands.indices.map { b in
                guard bandsX[b] > 0, bandsY[b] > 0 else { return nil }
                if let nz = bandsN, bandsY[b] < nz[b] * 10 { return nil }
                return 10 * log10(bandsY[b] / bandsX[b])
            }
        }
        return out
    }

    // MARK: DSP Helpers

    /// Linear convolution via radix-2 real FFT (`vDSP.FFT`). Output length is `a.count + b.count - 1`.
    static func fftConvolve(_ a: [Float], _ b: [Float]) -> [Float] {
        let outLen = a.count + b.count - 1
        guard outLen > 0 else { return [] }
        var fftN = 1
        while fftN < outLen { fftN <<= 1 }
        let half = fftN / 2
        let log2n = vDSP_Length(log2(Double(fftN)).rounded())
        guard let fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else { return [] }

        var pa = [Float](repeating: 0, count: fftN)
        var pb = [Float](repeating: 0, count: fftN)
        for i in 0..<a.count { pa[i] = a[i] }
        for i in 0..<b.count { pb[i] = b[i] }

        var aRe = [Float](repeating: 0, count: half), aIm = [Float](repeating: 0, count: half)
        var bRe = [Float](repeating: 0, count: half), bIm = [Float](repeating: 0, count: half)
        var cRe = [Float](repeating: 0, count: half), cIm = [Float](repeating: 0, count: half)
        var out = [Float](repeating: 0, count: fftN)

        aRe.withUnsafeMutableBufferPointer { arp in
            aIm.withUnsafeMutableBufferPointer { aip in
                bRe.withUnsafeMutableBufferPointer { brp in
                    bIm.withUnsafeMutableBufferPointer { bip in
                        cRe.withUnsafeMutableBufferPointer { crp in
                            cIm.withUnsafeMutableBufferPointer { cip in
                                var sA = DSPSplitComplex(realp: arp.baseAddress!, imagp: aip.baseAddress!)
                                var sB = DSPSplitComplex(realp: brp.baseAddress!, imagp: bip.baseAddress!)
                                var sC = DSPSplitComplex(realp: crp.baseAddress!, imagp: cip.baseAddress!)
                                pa.withUnsafeBytes { raw in
                                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &sA, 1, vDSP_Length(half))
                                }
                                pb.withUnsafeBytes { raw in
                                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &sB, 1, vDSP_Length(half))
                                }
                                fft.forward(input: sA, output: &sA)
                                fft.forward(input: sB, output: &sB)
                                // Packed real-FFT multiply: DC (realp[0]) and Nyquist (imagp[0]) are purely real.
                                crp[0] = arp[0] * brp[0]
                                cip[0] = aip[0] * bip[0]
                                for k in 1..<half {
                                    let ar = arp[k], ai = aip[k], br = brp[k], bi = bip[k]
                                    crp[k] = ar * br - ai * bi
                                    cip[k] = ar * bi + ai * br
                                }
                                fft.inverse(input: sC, output: &sC)
                                out.withUnsafeMutableBytes { raw in
                                    vDSP_ztoc(&sC, 1, raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(half))
                                }
                            }
                        }
                    }
                }
            }
        }
        var scale = Float(1.0 / Double(2 * fftN))
        vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(outLen))
        return Array(out.prefix(outLen))
    }

    /// 4-point Catmull-Rom cubic resampling: `out[i] = x(i * scale)`.
    /// Used to undo Mac↔mic crystal ppm and linear Bluetooth speaker clock drift prior to ESS deconvolution.
    static func resampleCubic(_ x: [Float], scale: Double) -> [Float] {
        guard x.count >= 4, scale > 0 else { return x }
        let outCount = max(4, Int((Double(x.count) / scale).rounded(.down)))
        var out = [Float](repeating: 0, count: outCount)
        let last = x.count - 1
        for i in 0..<outCount {
            let pos = Double(i) * scale
            let idx = Int(pos.rounded(.down))
            let t = pos - Double(idx)
            let p0 = Double(x[max(0, min(last, idx - 1))])
            let p1 = Double(x[max(0, min(last, idx))])
            let p2 = Double(x[max(0, min(last, idx + 1))])
            let p3 = Double(x[max(0, min(last, idx + 2))])
            let t2 = t * t, t3 = t2 * t
            let v = 0.5 * ((2.0 * p1)
                + (-p0 + p2) * t
                + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2
                + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3)
            out[i] = Float(v)
        }
        return out
    }

    /// Passband magnitude scale of the reference deconvolution `sweep * invFilter` around 500 Hz–2 kHz.
    private static func referencePassbandScale(_ refIR: [Float], peakIndex: Int, sampleRate sr: Double) -> Double {
        let half = min(Int(0.02 * sr), min(peakIndex, refIR.count - 1 - peakIndex))
        guard half >= 8 else { return max(Double(abs(refIR[peakIndex])), 1e-9) }
        var mags: [Double] = []
        for f in [500.0, 1000.0, 2000.0] {
            let w = 2.0 * Double.pi * f / sr
            var re = 0.0, im = 0.0
            for d in -half...half {
                let win = 0.5 + 0.5 * cos(Double.pi * Double(d) / Double(half))
                let v = Double(refIR[peakIndex + d]) * win
                let ph = w * Double(d)
                re += v * cos(ph)
                im -= v * sin(ph)
            }
            mags.append((re * re + im * im).squareRoot())
        }
        return max(mags.reduce(0, +) / Double(mags.count), 1e-9)
    }

    static func argmax(_ a: [Float], _ range: Range<Int>) -> (index: Int, value: Float) {
        var best = range.lowerBound
        var bv = -Float.infinity
        for i in range where a[i] > bv {
            bv = a[i]
            best = i
        }
        return (best, bv)
    }

    /// Least-squares line through per-repetition `(rep, offsetMs)` pairs. Slope in ms per second.
    static func lineFit(_ pairs: [(rep: Int, ms: Double)], secondsPerRep: Double) -> (slope: Double, mean: Double, maxResidual: Double)? {
        guard pairs.count >= 3, secondsPerRep > 0 else { return nil }
        let n = Double(pairs.count)
        let xs = pairs.map { Double($0.rep) }
        let ys = pairs.map(\.ms)
        let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
        let sxx = xs.reduce(0) { $0 + ($1 - mx) * ($1 - mx) }
        guard sxx > 0 else { return nil }
        let sxy = zip(xs, ys).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) }
        let perRep = sxy / sxx
        let maxRes = zip(xs, ys).map { abs($0.1 - (my + perRep * ($0.0 - mx))) }.max() ?? 0
        return (perRep / secondsPerRep, my, maxRes)
    }

    static func median(_ a: [Double]) -> Double {
        let s = a.sorted()
        if s.isEmpty { return 0 }
        return s.count % 2 == 1 ? s[s.count / 2] : 0.5 * (s[s.count / 2 - 1] + s[s.count / 2])
    }
}

/// Power spectrum summed into `ToneMatch.analysisBands` (1/3-octave) bands.
struct PowerSpectrum {
    let size: Int
    private let fft: vDSP.FFT<DSPSplitComplex>

    init(size: Int) {
        self.size = size
        fft = vDSP.FFT(log2n: vDSP_Length(log2(Double(size)).rounded()), radix: .radix2, ofType: DSPSplitComplex.self)!
    }

    /// Energy per band of `x` (zero-padded or cut to `size`).
    func bands(_ x: [Float], sampleRate: Double) -> [Double] {
        var padded = [Float](repeating: 0, count: size)
        for i in 0..<min(size, x.count) { padded[i] = x[i] }
        let half = size / 2
        var re = [Float](repeating: 0, count: half), im = [Float](repeating: 0, count: half)
        var mags = [Float](repeating: 0, count: half)
        re.withUnsafeMutableBufferPointer { rp in
            im.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                padded.withUnsafeBytes { raw in
                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                }
                fft.forward(input: split, output: &split)
                mags.withUnsafeMutableBufferPointer { mp in
                    vDSP_zvmags(&split, 1, mp.baseAddress!, 1, vDSP_Length(half))
                }
            }
        }
        let binHz = sampleRate / Double(size)
        return ToneMatch.analysisBands.map { fc in
            let lo = max(1, Int((fc * pow(2, -1.0 / 6) / binHz).rounded(.up)))
            let hi = min(half - 1, Int((fc * pow(2, 1.0 / 6) / binHz).rounded(.down)))
            guard hi >= lo else { return 0 }
            var s = 0.0
            for i in lo...hi { s += Double(mags[i]) }
            return s
        }
    }
}
