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
    /// Soft treble roll-off (−3 dB at 4 kHz, −12 dB at 16 kHz) for Room EQ sweeps when `warmSweep == true`.
    static let warmSweepTaperHz = 4000.0

    /// Exponential (log) sine sweep with short raised-cosine fades: equal energy per octave, so the
    /// bass gets as much signal as the treble. When `taperHz` is set, rolls off upper treble comfortably.
    static func makeLog(sampleRate: Double, duration: Double, f0: Double, f1: Double,
                        amplitude: Float = 1, taperHz: Double? = nil) -> [Float] {
        let n = max(16, Int(duration * sampleRate))
        var out = [Float](repeating: 0, count: n)
        let r = log(f1 / f0)
        let fade = max(1, Int(0.02 * sampleRate))
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let e = exp(t / duration * r)
            let phase = 2 * Double.pi * f0 * duration / r * (e - 1)
            var w = 1.0
            if let thz = taperHz, thz > 0 {
                let f = f0 * e
                w /= (1 + (f / thz) * (f / thz)).squareRoot()
            }
            if i < fade {
                w *= 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fade))
            } else if i >= n - fade {
                w *= 0.5 - 0.5 * cos(Double.pi * Double(n - 1 - i) / Double(fade))
            }
            out[i] = Float(sin(phase) * w) * amplitude
        }
        return out
    }

    /// Farina inverse filter for `makeLog`: time-reversed sweep with −6 dB/octave amplitude weighting
    /// (plus exact compensation when `taperHz` was applied) so `makeLog * makeLogInverse` yields a
    /// flat-spectrum Dirac impulse and separates harmonics to negative time offsets `−T · ln(m) / ln(f1/f0)`.
    static func makeLogInverse(sampleRate: Double, duration: Double, f0: Double, f1: Double,
                               taperHz: Double? = nil) -> [Float] {
        let x = makeLog(sampleRate: sampleRate, duration: duration, f0: f0, f1: f1, amplitude: 1, taperHz: nil)
        let n = x.count
        let r = log(f1 / f0)
        var inv = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let src = n - 1 - i
            var w = exp(-r * Double(i) / Double(n))
            if let thz = taperHz, thz > 0 {
                let f = f0 * exp(r * Double(src) / Double(n))
                w *= (1 + (f / thz) * (f / thz)).squareRoot()
            }
            inv[i] = x[src] * Float(w)
        }
        return inv
    }

    /// Room EQ sweep for a plan (tapered when `plan.warmSweep == true`, flat otherwise).
    static func sweepForPlan(_ plan: CalibrationPlan, sampleRate sr: Double, duration: Double) -> [Float] {
        makeLog(sampleRate: sr, duration: duration, f0: ToneMatch.sweepF0, f1: ToneMatch.sweepF1,
                taperHz: plan.warmSweep == true ? warmSweepTaperHz : nil)
    }

    /// Farina deconvolution inverse filter matching `sweepForPlan`.
    static func sweepInverseForPlan(_ plan: CalibrationPlan, sampleRate sr: Double, duration: Double) -> [Float] {
        makeLogInverse(sampleRate: sr, duration: duration, f0: ToneMatch.sweepF0, f1: ToneMatch.sweepF1,
                       taperHz: plan.warmSweep == true ? warmSweepTaperHz : nil)
    }

    /// Treble taper of the warm chirp: −3 dB at this frequency (first-order roll-off).
    static let warmTaperHz = 8000.0

    /// The warm timing chirp: a short exponential (log) sweep with raised-cosine fades (10 % each end)
    /// and a gentle first-order treble taper. Equal time per octave, so it spends ~40 % of its
    /// time above 2 kHz (the old linear 700–7000 Hz chirp: ~80 %), the top tapered further (−3 dB at
    /// 8 kHz), and starts in the low mids: a soft "whoop" instead of a shrill zip, at the same duration and peak level (same matched-filter energy
    /// within ~0.5 dB). `quadrature`: the same sweep 90° shifted, for the matched filter's envelope.
    static func makeWarm(sampleRate sr: Double, duration: Double, f0: Double, f1: Double, amplitude: Float = 1,
                         quadrature: Bool = false) -> [Float] {
        let n = max(16, Int(duration * sr))
        let T = Double(n) / sr
        let r = log(max(f1, f0 * 1.01) / f0)
        let fade = max(1, n / 10)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            let e = exp(r * t / T)
            let phase = 2 * Double.pi * f0 * T / r * (e - 1) + (quadrature ? Double.pi / 2 : 0)
            let f = f0 * e
            var w = 1 / (1 + (f / warmTaperHz) * (f / warmTaperHz)).squareRoot()
            if i < fade {
                w *= 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fade))
            } else if i >= n - fade {
                w *= 0.5 - 0.5 * cos(Double.pi * Double(n - 1 - i) / Double(fade))
            }
            out[i] = Float(sin(phase) * w) * amplitude
        }
        return out
    }

    /// The exact timing chirp a plan plays (peak ≈ 1). The Mac renderer plays this and every analyzer
    /// (full calibration, verify, quick re-sync, turn-around placement) matched-filters with it.
    static func forPlan(_ plan: CalibrationPlan, sampleRate: Double) -> [Float] {
        forPlan(plan, sampleRate: sampleRate, quadrature: false)
    }

    static func forPlan(_ plan: CalibrationPlan, sampleRate: Double, quadrature: Bool) -> [Float] {
        switch plan.chirpShape ?? .linear {
        case .linear:
            return make(sampleRate: sampleRate, duration: plan.chirpDuration, f0: plan.f0, f1: plan.f1,
                        amplitude: 1, quadrature: quadrature)
        case .log:
            return makeWarm(sampleRate: sampleRate, duration: plan.chirpDuration, f0: plan.f0, f1: plan.f1,
                            amplitude: 1, quadrature: quadrature)
        }
    }

    /// Deconvolution filter for a plan's chirp (Farina-style for the log chirp: time-reversed with
    /// +6 dB/oct weighting and the treble taper undone; plain time reversal for the linear one).
    /// Only ever used as a ratio against the chirp's own deconvolution, so its scale is irrelevant.
    static func inverseForPlan(_ plan: CalibrationPlan, sampleRate sr: Double) -> [Float] {
        let x = forPlan(plan, sampleRate: sr)
        let n = x.count
        guard (plan.chirpShape ?? .linear) == .log else { return Array(x.reversed()) }
        let r = log(max(plan.f1, plan.f0 * 1.01) / plan.f0)
        return (0..<n).map { i in
            let src = n - 1 - i
            let f = plan.f0 * exp(r * Double(src) / Double(n))
            let w = exp(-r * Double(i) / Double(n)) * (1 + (f / warmTaperHz) * (f / warmTaperHz)).squareRoot()
            return x[src] * Float(w)
        }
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
    /// Per-speaker windowed response from the timing chirps (`ToneMatch.analysisBands`, absolute
    /// transfer dB — baseline before sweep upgrade). nil when not heard.
    var chirpResponsesDB: [[Double?]?] = []
    /// Per-speaker 1/12-octave complex transfer function (`ToneMatch.lowPhaseBands`, 40–255 Hz)
    /// for crossover phase/polarity alignment. nil entries where SNR is insufficient.
    var lowComplexResponses: [[ComplexBin?]?] = []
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
    /// Maximum per-speaker pre-attenuation applied during re-calibration to keep loud speakers comfortable.
    static let maxCalibrationPreAttenDB: Double = -14.0

    /// Restores raw unattenuated speaker transfer functions when louder speakers were played pre-attenuated
    /// during calibration (`preAttenDB[uid] <= 0`). Re-normalizes relative `levelDB` so the loudest speaker is 0 dB.
    static func compensatePreAttenuation(_ measurements: [SlotMeasurement], preAttenDB: [String: Double]) -> [SlotMeasurement] {
        var out = measurements
        var anyComp = false
        for i in out.indices where out[i].ok {
            let raw = preAttenDB[out[i].id] ?? 0
            let att = max(maxCalibrationPreAttenDB, min(0.0, raw.isFinite ? raw : 0.0))
            guard att < -1e-6 else { continue }
            anyComp = true
            let compDB = -att
            let compLin = pow(10.0, compDB / 20.0)
            if out[i].levelDB.isFinite && out[i].levelDB > -119 {
                out[i].levelDB += compDB
            }
            if let l = out[i].loudnessDB, l.isFinite, l > -119 {
                out[i].loudnessDB = l + compDB
            }
            if let resp = out[i].responseDB {
                out[i].responseDB = resp.map { $0.map { $0 + compDB } }
            }
            if let fine = out[i].fineResponseDB {
                out[i].fineResponseDB = fine.map { $0.map { $0 + compDB } }
            }
            if let cx = out[i].lowComplex {
                out[i].lowComplex = cx.map { $0.map { ComplexBin(re: $0.re * compLin, im: $0.im * compLin) } }
            }
        }
        if anyComp, let maxL = out.filter({ $0.ok && $0.levelDB.isFinite && $0.levelDB > -119 }).map(\.levelDB).max() {
            for i in out.indices where out[i].ok && out[i].levelDB.isFinite && out[i].levelDB > -119 {
                out[i].levelDB -= maxL
            }
        }
        return out
    }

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
        let det = try detectChirps(recording: recording, sampleRate: sr, plan: plan)
        let anchor = det.anchor
        let n = plan.slotIDs.count

        var ms: [SlotMeasurement] = []
        var rawOffset = [Double](repeating: 0, count: n)
        var repOffsetsMs = Array(repeating: [Double](), count: n)
        var refClockSlopes: [Double] = []
        var usedHits = Array(repeating: [ChirpHit](), count: n)

        for k in 0..<n {
            let hits = det.hits[k]
            repOffsetsMs[k] = hits.map(\.ms)
            func failed(_ snr: Double) {
                ms.append(SlotMeasurement(id: plan.slotIDs[k], name: plan.slotNames[k], offsetMs: 0, levelDB: -120,
                                          snrDB: snr, jitterMs: 0, ok: false))
            }
            guard let maxSnr = hits.map(\.snr).max() else { failed(0); continue }
            // Reps far below the best one are noise picks (a sleeping Bluetooth speaker's first chirp…).
            let valid = hits.filter { $0.snr >= max(Self.minChirpSNR, maxSnr - 20) }
            guard let fit = timingFit(times: valid.map(\.t), offsetsMs: valid.map(\.ms), snrs: valid.map(\.snr)) else { failed(maxSnr); continue }
            var inl = valid.indices.filter { fit.inliers[$0] }.map { valid[$0] }
            let snr = median(inl.map(\.snr))
            var ok = snr > 12 && inl.count >= 2 && inl.count * 2 >= valid.count && fit.jitterMs <= 6
            // Average delay over the whole chirp schedule (also the reps that were too quiet to use).
            let allT = hits.map(\.t)
            var offset = allT.map { fit.predict($0) }.reduce(0, +) / Double(max(1, allT.count))
            var jitter = fit.jitterMs
            var drift = fit.driftMsPerSec
            if !ok && median(valid.map(\.snr)) > 18 && valid.count >= 2 {
                // Loud but inconsistent (an erratic Bluetooth buffer): usable, set to its median delay.
                let o = valid.map(\.ms)
                let span = (o.max() ?? 0) - (o.min() ?? 0)
                if span <= 60 {
                    ok = true; offset = median(o); jitter = span; drift = nil; inl = valid
                }
            }
            // Non-drifting, low-jitter speakers measure the small global Mac↔mic crystal mismatch.
            if ok && drift == nil && fit.stepT == nil && jitter < 1.5, let s = fit.lineSlope, abs(s) < 0.5 {
                refClockSlopes.append(s)
            }
            // Where this speaker's sweep will be: a drifting speaker keeps sliding (from its latest
            // sawtooth segment); bounded, since the sweep search window is ±140 ms anyway.
            var sweepOffset = offset
            if ok, drift != nil, plan.sweepDuration != nil {
                sweepOffset = offset + max(-60, min(60, fit.predict(plan.sweepStart(k)) - offset))
            }
            rawOffset[k] = sweepOffset
            usedHits[k] = inl
            ms.append(SlotMeasurement(id: plan.slotIDs[k], name: plan.slotNames[k],
                                      offsetMs: offset, levelDB: -120,
                                      snrDB: snr, jitterMs: jitter, ok: ok, driftMsPerSec: drift))
        }

        // Global Mac↔mic crystal mismatch in ppm (median across non-drifting speakers; 1 ms/s = 1000 ppm).
        let clockDriftPPM = refClockSlopes.isEmpty ? 0.0 : median(refClockSlopes) * 1000.0

        // Levels: one estimator for every speaker. Each chirp is deconvolved and windowed over a 50 ms
        // early-integration window (direct sound + early reflections matching ear loudness integration),
        // power-averaged over the reps, then K-weighted across `120 Hz–6 kHz` (replaced by the full
        // deconvolved sweep's 50 ms loudness window when present). Too quiet for that -> matched-filter
        // amplitude, mapped onto the same scale by speakers that have both. Meanwhile `chirpResponses`
        // keeps the narrow 8-cycle FDW for `splicedFallback` Room EQ.
        var chirpResponses = [[Double?]?](repeating: nil, count: n)
        var chirpLoudnessResponses = [[Double?]?](repeating: nil, count: n)
        let chirpTmpl = Chirp.forPlan(plan, sampleRate: sr)
        let chirpInv = Chirp.inverseForPlan(plan, sampleRate: sr)
        let chirpRef = fftConvolve(chirpTmpl, chirpInv)
        var kLevel = [Double?](repeating: nil, count: n)
        var pkLevel = [Double?](repeating: nil, count: n)
        for k in 0..<n where ms[k].ok {
            let (fdwResp, loudResp) = chirpWindowedSpectra(recording, sampleRate: sr, plan: plan, template: chirpTmpl,
                                                           inverse: chirpInv, refIR: chirpRef,
                                                           arrivals: usedHits[k].map(\.index), anchor: anchor)
            chirpResponses[k] = fdwResp
            chirpLoudnessResponses[k] = loudResp
            kLevel[k] = (loudResp ?? fdwResp).flatMap {
                ToneMatch.kWeightedLevelDB(response: $0, filters: nil, bands: ToneMatch.analysisBands, sampleRate: sr)
            }
            let vals = usedHits[k].map { Double($0.value) }
            if !vals.isEmpty { pkLevel[k] = 20 * log10(max(median(vals), 1e-9)) }
        }
        let calib = median((0..<n).compactMap { k -> Double? in
            guard let a = kLevel[k], let b = pkLevel[k] else { return nil }
            return a - b
        })
        for k in 0..<n where ms[k].ok {
            let lvl = kLevel[k] ?? pkLevel[k].map { $0 + calib } ?? -120
            ms[k].levelDB = lvl
            if lvl > -119 { ms[k].loudnessDB = lvl }
        }

        var impulses = [ImpulseAnalysis?](repeating: nil, count: n)
        var fineResponses = [[Double?]?](repeating: nil, count: n)
        var thdBass = [Double?](repeating: nil, count: n)
        var thdBands = [[Double?]?](repeating: nil, count: n)
        var lowComplex = [[ComplexBin?]?](repeating: nil, count: n)

        if let sweepDur = plan.sweepDuration {
            let fallbackResp = sweepResponses(recording, sr: sr, plan: plan, sweepDuration: sweepDur, anchor: anchor,
                                              offsetsMs: rawOffset, ok: ms.map(\.ok))
            let pre = Int(0.08 * sr), post = Int(0.30 * sr)
            let sweepLen = max(16, Int(sweepDur * sr))
            let segLen = sweepLen + pre + post
            let refSweep = Chirp.sweepForPlan(plan, sampleRate: sr, duration: sweepDur)
            let invFilter = Chirp.sweepInverseForPlan(plan, sampleRate: sr, duration: sweepDur)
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
            var sweepLoudSpecs = [[Double?]?](repeating: nil, count: n)
            var sweepKLevel = [Double?](repeating: nil, count: n)

            for k in 0..<n where ms[k].ok {
                let start = anchor + Int((plan.sweepStart(k) * sr).rounded()) + Int((rawOffset[k] / 1000 * sr).rounded()) - pre
                // Fallback when the deconvolution fails: windowed chirp response, raw sweep only
                // outside the chirp's band (never the reverb-inflated raw level in the midrange).
                var chosenResp = splicedFallback(windowed: chirpResponses[k], raw: fallbackResp[k])
                if start >= 0, start + segLen <= recording.count {
                    let seg = Array(recording[start..<(start + segLen)])
                    // A measured drift already contains the Mac↔mic crystal mismatch: don't add it twice.
                    let slopeMsPerSec = ms[k].driftMsPerSec ?? (clockDriftPPM / 1000.0)
                    let rateScale = 1.0 + slopeMsPerSec / 1000.0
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
                        // Accept the FDW response if it resolved the midrange cleanly.
                        let validMidCount = midBands.compactMap { fdwCoarse[$0] }.count
                        if validMidCount >= 5 {
                            chosenResp = fdwCoarse
                            fineResponses[k] = fdwFine
                            thdBands[k] = imp.thdByBand
                            thdBass[k] = imp.thdBassPct
                            lowComplex[k] = fdwLowComplex(
                                rir: imp.rir, peakIndex: imp.peakIndex,
                                refIR: refIR, refPeakIndex: refPeak,
                                sampleRate: sr, bands: ToneMatch.lowPhaseBands
                            )
                            let loudSpec = loudnessSpectrum(
                                rir: imp.rir, peakIndex: imp.peakIndex,
                                refIR: refIR, refPeakIndex: refPeak,
                                sampleRate: sr, bands: ToneMatch.analysisBands
                            )
                            sweepLoudSpecs[k] = loudSpec
                            sweepKLevel[k] = ToneMatch.kWeightedLevelDB(
                                response: loudSpec,
                                filters: nil,
                                bands: ToneMatch.analysisBands,
                                sampleRate: sr
                            ) ?? ToneMatch.kWeightedLevelDB(
                                response: fdwCoarse,
                                filters: nil,
                                bands: ToneMatch.analysisBands,
                                sampleRate: sr
                            )
                        }
                    }
                }
                ms[k].responseDB = chosenResp
            }

            // Upgrade perceived loudness from the 40 ms timing chirp to the full-band (120 Hz–6 kHz)
            // 50 ms early-integration sweep response, mapping any non-FDW speakers onto the exact same scale
            // using the shared 200 Hz–6 kHz chirp passband so fallback offsets have zero low-band tilt bias.
            let diffs = (0..<n).compactMap { k -> Double? in
                guard ms[k].ok, sweepKLevel[k] != nil,
                      let fullR = sweepLoudSpecs[k] ?? ms[k].responseDB,
                      let chirpR = chirpLoudnessResponses[k] ?? chirpResponses[k],
                      let sShared = ToneMatch.kWeightedLevelDB(response: fullR, filters: nil, bands: ToneMatch.analysisBands, sampleRate: sr, minFreq: 200.0, maxFreq: 6000.0),
                      let cShared = ToneMatch.kWeightedLevelDB(response: chirpR, filters: nil, bands: ToneMatch.analysisBands, sampleRate: sr, minFreq: 200.0, maxFreq: 6000.0) else { return nil }
                return sShared - cShared
            }
            if !diffs.isEmpty {
                let sweepOffset = median(diffs)
                for k in 0..<n where ms[k].ok {
                    let absLvl = sweepKLevel[k] ?? (ms[k].levelDB + sweepOffset)
                    ms[k].levelDB = absLvl
                    if absLvl > -119 { ms[k].loudnessDB = absLvl }
                }
            } else if sweepKLevel.contains(where: { $0 != nil }) {
                for k in 0..<n where ms[k].ok {
                    if let sk = sweepKLevel[k] {
                        ms[k].levelDB = sk
                        if sk > -119 { ms[k].loudnessDB = sk }
                    }
                }
            }
        }

        // Normalize so the earliest (good) speaker is 0 ms and the loudest is 0 dB.
        // (`responseDB` stays absolute: transfer dB, the same scale the levels came from.)
        let good = ms.filter(\.ok)
        if let minO = good.map(\.offsetMs).min(), let maxL = good.map(\.levelDB).max() {
            for i in ms.indices {
                ms[i].offsetMs -= minO
                ms[i].levelDB -= maxL
            }
        }
        return DetailedAnalysis(
            result: CalibrationResult(planID: plan.id, sampleRate: sr, measurements: ms),
            arrivals: det.hits.map { $0.map { (index: $0.index, snr: $0.snr) } },
            repOffsetsMs: repOffsetsMs,
            clockDriftPPM: clockDriftPPM,
            impulses: impulses,
            fineResponsesDB: fineResponses,
            thdBassPct: thdBass,
            thdByBand: thdBands,
            chirpResponsesDB: chirpResponses,
            lowComplexResponses: lowComplex
        )
    }

    // MARK: Matched Filter, Chirp Detection & Robust Timing

    /// Lowest matched-filter SNR (dB vs the in-phase noise median) a chirp pick is kept at. Pure-noise
    /// maxima in a ~1 s search window reach ~15–17 dB, so lower picks only survive via the timing fit.
    static let minChirpSNR = 10.0

    /// Matched-filter output: `env` = |analytic cross-correlation| / template energy, i.e. the received
    /// amplitude of the direct sound of a chirp starting at that sample. `noise` is the median |in-phase
    /// correlation| of the background (from its lower quartile, so loud sweeps don't inflate it).
    struct MatchedFilter {
        let env: [Float]
        let noise: Float
        let gmax: Float
        let m: Int
    }

    static func matchedFilter(_ recording: [Float], plan: CalibrationPlan, sampleRate sr: Double) throws -> MatchedFilter {
        let tI = Chirp.forPlan(plan, sampleRate: sr, quadrature: false)
        let tQ = Chirp.forPlan(plan, sampleRate: sr, quadrature: true)
        let m = tI.count
        guard recording.count > m * 8 else { throw CalibrationError.tooShort }
        let outLen = recording.count - m + 1
        let convs = fftConvolveMany(recording, [Array(tI.reversed()), Array(tQ.reversed())])
        guard convs.count == 2, convs[0].count >= outLen + m - 1 else { throw CalibrationError.tooShort }
        var energy: Float = 0
        vDSP_svesq(tI, 1, &energy, vDSP_Length(m))
        let scale = 1 / max(energy, 1e-9)
        var env = [Float](repeating: 0, count: outLen)
        let step = max(1, outLen / 40000)
        var sub: [Float] = []
        sub.reserveCapacity(outLen / step + 1)
        convs[0].withUnsafeBufferPointer { ip in
            convs[1].withUnsafeBufferPointer { qp in
                for i in 0..<outLen {
                    let a = ip[i + m - 1] * scale, b = qp[i + m - 1] * scale
                    env[i] = (a * a + b * b).squareRoot()
                    if i % step == 0 { sub.append(abs(a)) }
                }
            }
        }
        sub.sort()
        // Gaussian |x|: median = 2.11 × lower quartile.
        let noise = max(sub[sub.count / 4] * 2.11, 1e-9)
        var gmax: Float = 0
        vDSP_maxv(env, 1, &gmax, vDSP_Length(outLen))
        return MatchedFilter(env: env, noise: noise, gmax: gmax, m: m)
    }

    /// The direct sound in `range`: the strongest peak, or the earliest point within 10 ms before it
    /// that reaches half its height (a louder late reflection must not win), refined to its local max.
    static func pickArrival(_ env: [Float], _ range: Range<Int>, sampleRate sr: Double) -> (index: Int, value: Float) {
        let pk = argmax(env, range)
        var idx = pk.index
        let back = max(range.lowerBound, pk.index - Int(0.010 * sr))
        if let f = (back..<pk.index).first(where: { env[$0] >= 0.5 * pk.value }) {
            idx = argmax(env, f..<min(range.upperBound, f + Int(0.002 * sr) + 1)).index
        }
        return (idx, env[idx])
    }

    /// Sub-sample peak position by parabolic interpolation.
    static func refinePeak(_ env: [Float], _ idx: Int) -> Double {
        guard idx > 0, idx < env.count - 1 else { return Double(idx) }
        let a = Double(env[idx - 1]), b = Double(env[idx]), c = Double(env[idx + 1])
        let den = a - 2 * b + c
        guard den < -1e-15 else { return Double(idx) }
        return Double(idx) + max(-0.5, min(0.5, 0.5 * (a - c) / den))
    }

    struct ChirpHit {
        let rep: Int
        /// Direct-sound arrival of the chirp's start (sample index in the recording).
        let index: Int
        let fracIndex: Double
        /// Matched-filter amplitude (≈ the direct sound's broadband transfer gain).
        let value: Float
        let snr: Double
        /// Arrival minus schedule (anchor + j·spacing), ms.
        let ms: Double
        /// Scheduled time, seconds after the first chirp (Mac clock).
        let t: Double
    }

    struct ChirpDetection {
        let mf: MatchedFilter
        let anchor: Int
        /// Per slot, per repetition that had a search window.
        let hits: [[ChirpHit]]
    }

    /// Finds every scheduled chirp: anchors on slot 0's first chirp, then searches ±45 % of the
    /// spacing around each scheduled time (so neighbours' windows never overlap).
    static func detectChirps(recording: [Float], sampleRate sr: Double, plan: CalibrationPlan) throws -> ChirpDetection {
        let mf = try matchedFilter(recording, plan: plan, sampleRate: sr)
        let env = mf.env, outLen = env.count
        guard mf.gmax > mf.noise * 8 else { throw CalibrationError.noSignal }
        let S = plan.spacing * sr
        let half = Int(S * 0.45)
        // Slot 1's first chirp is at least `spacing` later: keep it out of the anchor search.
        let searchLo = max(0, Int((plan.preroll - 0.2) * sr))
        let searchHi = min(outLen, Int((plan.preroll + min(0.8, 0.6 * plan.spacing)) * sr))
        let thr = max(mf.noise * 12, mf.gmax * 0.03)
        var anchor = Int((plan.preroll + 0.2) * sr)
        if searchLo < searchHi {
            let pk = pickArrival(env, searchLo..<searchHi, sampleRate: sr)
            if pk.value > thr { anchor = pk.index }
        }
        let n = plan.slotIDs.count
        var hits = Array(repeating: [ChirpHit](), count: n)
        for r in 0..<plan.reps {
            for k in 0..<n {
                let j = r * n + k
                let center = anchor + Int((Double(j) * S).rounded())
                let lo = max(0, center - half)
                let hi = min(outLen, center + half)
                guard hi - lo > mf.m / 2 else { continue }
                let pk = pickArrival(env, lo..<hi, sampleRate: sr)
                let frac = refinePeak(env, pk.index)
                hits[k].append(ChirpHit(rep: r, index: pk.index, fracIndex: frac, value: pk.value,
                                        snr: 20 * log10(max(Double(pk.value), 1e-12) / Double(mf.noise)),
                                        ms: (frac - Double(center)) / sr * 1000,
                                        t: Double(j) * plan.spacing))
            }
        }
        return ChirpDetection(mf: mf, anchor: anchor, hits: hits)
    }

    /// Robust per-speaker timing model over the repetitions: constant delay, a line (the speaker's
    /// own clock drifts) or a line with one sawtooth wrap (Bluetooth buffer jumping back).
    struct TimingFit {
        var intercept: Double
        var slope: Double
        /// Wrap time (s); predictions after it include `stepMs`.
        var stepT: Double?
        var stepMs: Double
        /// Parallel to the input: within `tolMs` of the model.
        var inliers: [Bool]
        /// Spread (max − min) of the inliers' residuals around the model.
        var jitterMs: Double
        /// Signed slide (ms per second), only when statistically significant.
        var driftMsPerSec: Double?
        /// Average predicted delay over the input times (where a drifting speaker is aligned).
        var offsetMs: Double
        /// Plain least-squares slope through the inliers (Mac↔mic crystal reference).
        var lineSlope: Double?
        var inlierCount: Int { inliers.filter { $0 }.count }
        func predict(_ t: Double) -> Double {
            intercept + slope * t + ((stepT.map { t > $0 } ?? false) ? stepMs : 0)
        }
    }

    /// `snrs` (optional, parallel): lets a single strong chirp after a wrap count as the new sawtooth
    /// segment; without it (or for a weak pick) a lone point after a "wrap" is treated as an outlier.
    static func timingFit(times: [Double], offsetsMs: [Double], snrs: [Double]? = nil, tolMs: Double = 3.0) -> TimingFit? {
        let n = min(times.count, offsetsMs.count)
        guard n > 0 else { return nil }
        let ts = Array(times.prefix(n)), ys = Array(offsetsMs.prefix(n))
        let order = (0..<n).sorted { ts[$0] < ts[$1] }
        var rank = [Int](repeating: 0, count: n)
        for (p, i) in order.enumerated() { rank[i] = p }

        struct Cand {
            var kind: Int, split: Int
            var beta: [Double], cov: [[Double]]
            var mask: [Bool], rss: Double, inliers: Int, maxRes: Double
        }
        func row(_ i: Int, _ kind: Int, _ split: Int) -> [Double] {
            switch kind {
            case 0: return [1]
            case 1: return [1, ts[i]]
            default: return [1, ts[i], rank[i] >= split ? 1 : 0]
            }
        }
        // Consensus fit (exhaustive RANSAC over minimal point sets — there are only a handful of reps):
        // the model with the most points within `tolMs`, refitted by least squares on them.
        func evaluate(_ kind: Int, _ split: Int, _ beta: [Double]) -> (mask: [Bool], count: Int, rss: Double) {
            var m = [Bool](repeating: false, count: n)
            var c = 0, rss = 0.0
            for i in 0..<n {
                let r = ys[i] - zip(row(i, kind, split), beta).reduce(0) { $0 + $1.0 * $1.1 }
                if abs(r) <= tolMs { m[i] = true; c += 1; rss += r * r }
            }
            return (m, c, rss)
        }
        func robust(_ kind: Int, _ split: Int = 0) -> Cand? {
            var seeds: [[Double]] = []
            let side = { (i: Int) in rank[i] >= split }
            switch kind {
            case 0:
                seeds = ys.map { [$0] }
            case 1:
                for i in 0..<n { for j in (i + 1)..<max(i + 1, n) where abs(ts[j] - ts[i]) > 1e-9 {
                    let b = (ys[j] - ys[i]) / (ts[j] - ts[i])
                    seeds.append([ys[i] - b * ts[i], b])
                } }
            default:
                for i in 0..<n { for j in (i + 1)..<max(i + 1, n) where side(i) == side(j) && abs(ts[j] - ts[i]) > 1e-9 {
                    let b = (ys[j] - ys[i]) / (ts[j] - ts[i])
                    let aSide = ys[i] - b * ts[i]
                    for k in 0..<n where side(k) != side(i) {
                        let aOther = ys[k] - b * ts[k]
                        // beta = [a, b, step]; the step applies to the later side.
                        seeds.append(side(i) ? [aOther, b, aSide - aOther] : [aSide, b, aOther - aSide])
                    }
                } }
            }
            var best: (mask: [Bool], count: Int, rss: Double)?
            for s in seeds {
                let e = evaluate(kind, split, s)
                if best == nil || e.count > best!.count || (e.count == best!.count && e.rss < best!.rss) { best = e }
            }
            guard var cur = best else { return nil }
            var sol: (beta: [Double], inverse: [[Double]])?
            for _ in 0..<3 {
                let idx = (0..<n).filter { cur.mask[$0] }
                if kind == 2 {
                    // Each side of a wrap needs 2 points: a lone point after a "wrap" is just an outlier.
                    let before = idx.filter { !side($0) }, after = idx.filter { side($0) }
                    func strongLone(_ g: [Int]) -> Bool {
                        guard g.count == 1, let sn = snrs, sn.count == n else { return false }
                        return sn[g[0]] >= max(20, median(sn) - 3)
                    }
                    if before.isEmpty || after.isEmpty { return nil }
                    if (before.count < 2 && !strongLone(before)) || (after.count < 2 && !strongLone(after)) { return nil }
                }
                guard idx.count >= kind + 1, let s = solveLeastSquares(idx.map { row($0, kind, split) }, idx.map { ys[$0] }) else { return nil }
                sol = s
                let e = evaluate(kind, split, s.beta)
                if e.mask == cur.mask { break }
                if e.count < cur.count { break }
                cur = e
            }
            guard let s = sol else { return nil }
            let fin = evaluate(kind, split, s.beta)
            return Cand(kind: kind, split: split, beta: s.beta, cov: s.inverse, mask: fin.mask, rss: fin.rss,
                        inliers: fin.count, maxRes: 0)
        }
        let tSpan = (ts.max() ?? 0) - (ts.min() ?? 0)
        func significant(_ c: Cand) -> Bool {
            guard c.kind >= 1, c.beta.count >= 2 else { return false }
            let b = c.beta[1]
            let dof = c.inliers - c.beta.count
            guard dof >= 1 else { return false }
            let sigma = max((c.rss / Double(dof)).squareRoot(), 0.1)
            let se = sigma * max(c.cov[1][1], 0).squareRoot()
            return abs(b) >= 0.3 && abs(b) * tSpan >= 2.5 && abs(b) >= 4 * se
        }
        guard var best = robust(0) else { return nil }
        if n >= 3, let line = robust(1), line.inliers >= 3,
           line.inliers > best.inliers || (line.inliers == best.inliers && significant(line)) {
            best = line
        }
        if n >= 4 {
            var bestStep: Cand?
            for s in 1..<n {
                guard let c = robust(2, s), c.inliers >= 4, c.inliers > best.inliers, c.beta[2] < -2,
                      significant(c) else { continue }
                if bestStep == nil || c.inliers > bestStep!.inliers
                    || (c.inliers == bestStep!.inliers && c.rss < bestStep!.rss) { bestStep = c }
            }
            if let s = bestStep { best = s }
        }
        var fit = TimingFit(intercept: best.beta[0], slope: best.kind >= 1 ? best.beta[1] : 0,
                            stepT: nil, stepMs: 0, inliers: best.mask, jitterMs: 0, driftMsPerSec: nil,
                            offsetMs: 0, lineSlope: nil)
        if best.kind == 2 {
            // The wrap happened between the last point before the split and the first after it.
            let before = order[best.split - 1], after = order[best.split]
            fit.stepT = 0.5 * (ts[before] + ts[after])
            fit.stepMs = best.beta[2]
        }
        if significant(best) { fit.driftMsPerSec = best.beta[1] }
        let inl = (0..<n).filter { best.mask[$0] }
        let res = inl.map { ys[$0] - fit.predict(ts[$0]) }
        fit.jitterMs = (res.max() ?? 0) - (res.min() ?? 0)
        fit.offsetMs = (0..<n).map { fit.predict(ts[$0]) }.reduce(0, +) / Double(n)
        if inl.count >= 3, let l = solveLeastSquares(inl.map { [1, ts[$0]] }, inl.map { ys[$0] }) {
            fit.lineSlope = l.beta[1]
        }
        return fit
    }

    /// Ordinary least squares via the normal equations (small problems). nil when singular.
    static func solveLeastSquares(_ X: [[Double]], _ y: [Double], weights: [Double]? = nil)
        -> (beta: [Double], inverse: [[Double]])? {
        guard let p = X.first?.count, p > 0, X.count >= p, X.count == y.count else { return nil }
        var A = [[Double]](repeating: [Double](repeating: 0, count: p), count: p)
        var b = [Double](repeating: 0, count: p)
        for (i, r) in X.enumerated() {
            let w = weights?[i] ?? 1
            for a in 0..<p {
                b[a] += w * r[a] * y[i]
                for c in 0..<p { A[a][c] += w * r[a] * r[c] }
            }
        }
        // Gauss-Jordan inverse with partial pivoting.
        var M = A
        var inv = (0..<p).map { i in (0..<p).map { $0 == i ? 1.0 : 0.0 } }
        let scale = (0..<p).map { A[$0][$0] }.max() ?? 1
        for col in 0..<p {
            guard let piv = (col..<p).max(by: { abs(M[$0][col]) < abs(M[$1][col]) }),
                  abs(M[piv][col]) > 1e-12 * max(scale, 1e-12) else { return nil }
            M.swapAt(col, piv); inv.swapAt(col, piv)
            let d = M[col][col]
            for c in 0..<p { M[col][c] /= d; inv[col][c] /= d }
            for r in 0..<p where r != col {
                let f = M[r][col]
                if f == 0 { continue }
                for c in 0..<p { M[r][c] -= f * M[col][c]; inv[r][c] -= f * inv[col][c] }
            }
        }
        let beta = (0..<p).map { a in (0..<p).reduce(0) { $0 + inv[a][$1] * b[$1] } }
        return (beta, inv)
    }

    // MARK: Windowed Chirp Response (levels, and the fallback when a sweep can't be deconvolved)

    /// Computes both the 8-cycle FDW spectrum (for EQ) and the 50 ms early-integration spectrum
    /// (for SPL level matching) from the speaker's timing chirps with a single convolution per hit.
    static func chirpWindowedSpectra(_ rec: [Float], sampleRate sr: Double, plan: CalibrationPlan,
                                     template: [Float], inverse: [Float], refIR: [Float],
                                     arrivals: [Int], anchor: Int) -> (fdw: [Double?]?, loudness: [Double?]?) {
        let m = template.count
        let pre = Int(0.02 * sr), post = Int(0.10 * sr)
        let segLen = pre + m + post
        let bands = ToneMatch.analysisBands
        let center = pre + m - 1
        var sigFDW = [Double](repeating: 0, count: bands.count)
        var sigLoud = [Double](repeating: 0, count: bands.count)
        var used = 0
        for a in arrivals {
            let start = a - pre
            guard start >= 0, start + segLen <= rec.count else { continue }
            let rir = fftConvolve(Array(rec[start..<(start + segLen)]), inverse)
            let pf = fdwBandPowers(rir, center: center, sampleRate: sr, bands: bands, cycles: 8, averageCluster: true)
            let pl = loudnessBandPowers(rir, center: center, sampleRate: sr, bands: bands)
            for b in bands.indices {
                sigFDW[b] += pf[b]
                sigLoud[b] += pl[b]
            }
            used += 1
        }
        guard used > 0 else { return (nil, nil) }
        let refFDW = fdwBandPowers(refIR, center: m - 1, sampleRate: sr, bands: bands, cycles: 8, averageCluster: true)
        let refLoud = loudnessBandPowers(refIR, center: m - 1, sampleRate: sr, bands: bands)
        var noiseFDW: [Double]?
        var noiseLoud: [Double]?
        let nzStart = anchor - Int(0.03 * sr) - segLen
        if nzStart >= 0, nzStart + segLen <= rec.count {
            let rir = fftConvolve(Array(rec[nzStart..<(nzStart + segLen)]), inverse)
            noiseFDW = fdwBandPowers(rir, center: center, sampleRate: sr, bands: bands, cycles: 8, averageCluster: true)
            noiseLoud = loudnessBandPowers(rir, center: center, sampleRate: sr, bands: bands, noiseWindow: true)
        }
        let fLo = plan.f0 * 1.3, fHi = plan.f1 / 1.3
        func build(_ sig: [Double], _ ref: [Double], _ noise: [Double]?) -> [Double?]? {
            let out: [Double?] = bands.indices.map { b in
                let f = bands[b]
                guard f >= fLo, f <= fHi, ref[b] > 1e-18 else { return nil }
                var s = sig[b] / Double(used)
                if let nz = noise?[b] {
                    guard s > nz * 8 else { return nil }
                    s -= nz
                }
                guard s > 1e-18 else { return nil }
                return 10 * log10(s / ref[b])
            }
            return out.contains { $0 != nil } ? out : nil
        }
        return (build(sigFDW, refFDW, noiseFDW), build(sigLoud, refLoud, noiseLoud))
    }

    static func chirpWindowedResponse(_ rec: [Float], sampleRate sr: Double, plan: CalibrationPlan,
                                      template: [Float], inverse: [Float], refIR: [Float],
                                      arrivals: [Int], anchor: Int) -> [Double?]? {
        chirpWindowedSpectra(rec, sampleRate: sr, plan: plan, template: template, inverse: inverse,
                             refIR: refIR, arrivals: arrivals, anchor: anchor).fdw
    }

    /// Fallback response for a speaker whose sweep couldn't be deconvolved: the windowed chirp
    /// response where it has data; the raw whole-sweep spectrum only outside the chirp's range,
    /// shifted to meet the windowed one at the nearest bands they share.
    static func splicedFallback(windowed: [Double?]?, raw: [Double?]?) -> [Double?]? {
        guard let w = windowed else { return raw }
        guard let r = raw, r.count == w.count else { return w }
        let have = w.indices.filter { w[$0] != nil }
        guard let lo = have.first, let hi = have.last else { return r }
        func shift(_ idx: [Int]) -> Double {
            let d = idx.compactMap { i -> Double? in
                guard let a = w[i], let b = r[i] else { return nil }
                return a - b
            }
            return d.isEmpty ? 0 : median(d)
        }
        let loShift = shift(Array(have.prefix(2))), hiShift = shift(Array(have.suffix(2)))
        return w.indices.map { i in
            if i < lo { return r[i].map { $0 + loShift } }
            if i > hi { return r[i].map { $0 + hiShift } }
            return w[i]
        }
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
        let sig = fdwBandPowers(rir, center: peakIndex, sampleRate: sr, bands: bands, cycles: cycles, averageCluster: averageCluster)
        let ref = fdwBandPowers(refIR, center: refPeakIndex, sampleRate: sr, bands: bands, cycles: cycles, averageCluster: averageCluster)
        let nz: [Double]? = hasNoiseRef
            ? fdwBandPowers(rir, center: nzCenter, sampleRate: sr, bands: bands, cycles: cycles,
                            averageCluster: averageCluster, noiseWindow: true)
            : nil
        return bands.indices.map { b -> Double? in
            guard ref[b] > 1e-18, sig[b] > 1e-18 else { return nil }
            if let nz, sig[b] < nz[b] * 10.0 { return nil }
            return 10.0 * log10(sig[b] / ref[b])
        }
    }

    private static func fdwWindowSeconds(freq: Double, cycles: Double) -> (left: Double, right: Double) {
        let left = min(0.004, max(0.0015, 0.5 * cycles / freq))
        let right = freq < ToneMatch.schroederHz
            ? min(0.25, max(0.08, 15.0 / freq))
            : min(0.10, max(0.0025, cycles / freq))
        return (left, right)
    }

    private static func fdwComplexDFT(_ buf: [Float], center: Int, sampleRate sr: Double,
                                      freq: Double, leftSec: Double, rightSec: Double,
                                      fadeFrac: Double = 0.65) -> ComplexBin {
        let nL = max(8, Int((leftSec * sr).rounded()))
        let nR = max(16, Int((rightSec * sr).rounded()))
        let start = max(0, center - nL)
        let end = min(buf.count, center + nR)
        guard end > start + 4 else { return ComplexBin(re: 0, im: 0) }
        let fadeStart = center + Int(Double(nR) * fadeFrac)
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
        return ComplexBin(re: re, im: im)
    }

    /// Frequency-independent early-integration spectrum (−4 ms…+50 ms around `peakIndex`)
    /// matching human ear loudness integration across direct sound and early cabinet/wall reflections
    /// (instead of the narrow 2.5 ms HF FDW window used for Room EQ), while rejecting late reverb
    /// and negative-time Farina harmonics.
    static func loudnessSpectrum(
        rir: [Float],
        peakIndex: Int,
        refIR: [Float],
        refPeakIndex: Int,
        sampleRate sr: Double,
        bands: [Double] = ToneMatch.analysisBands
    ) -> [Double?] {
        let nzCenter = peakIndex - Int(0.66 * sr)
        let hasNoiseRef = nzCenter - Int(0.05 * sr) >= 0 && nzCenter + Int(0.05 * sr) < rir.count
        let sig = loudnessBandPowers(rir, center: peakIndex, sampleRate: sr, bands: bands)
        let ref = loudnessBandPowers(refIR, center: refPeakIndex, sampleRate: sr, bands: bands)
        let nz: [Double]? = hasNoiseRef
            ? loudnessBandPowers(rir, center: nzCenter, sampleRate: sr, bands: bands, noiseWindow: true)
            : nil
        return bands.indices.map { b -> Double? in
            guard ref[b] > 1e-18, sig[b] > 1e-18 else { return nil }
            if let nz, sig[b] < nz[b] * 10.0 { return nil }
            return 10.0 * log10(sig[b] / ref[b])
        }
    }

    static func loudnessBandPowers(_ buf: [Float], center: Int, sampleRate sr: Double, bands: [Double],
                                   noiseWindow: Bool = false) -> [Double] {
        let offsets: [Double] = [pow(2.0, -1.0 / 12.0), 1.0, pow(2.0, 1.0 / 12.0)]
        let leftSec = 0.004
        let rightSec = 0.050
        return bands.map { fc -> Double in
            var p = 0.0
            for mult in offsets {
                let f = fc * mult
                if f < ToneMatch.sweepF0 * 0.9 || f > ToneMatch.sweepF1 * 1.05 { continue }
                let _ = noiseWindow
                let c = fdwComplexDFT(buf, center: center, sampleRate: sr, freq: f,
                                      leftSec: leftSec, rightSec: rightSec, fadeFrac: 0.70)
                p += c.re * c.re + c.im * c.im
            }
            return p
        }
    }

    /// Frequency-dependent windowed complex transfer function `S(f) / R(f)` across `bands` (40–255 Hz)
    /// for sub-to-mains crossover phase/polarity optimization.
    static func fdwLowComplex(
        rir: [Float],
        peakIndex: Int,
        refIR: [Float],
        refPeakIndex: Int,
        sampleRate sr: Double,
        bands: [Double] = ToneMatch.lowPhaseBands,
        cycles: Double = 8.0
    ) -> [ComplexBin?] {
        let nzCenter = peakIndex - Int(0.66 * sr)
        let hasNoiseRef = nzCenter - Int(0.05 * sr) >= 0 && nzCenter + Int(0.05 * sr) < rir.count
        return bands.map { fc -> ComplexBin? in
            if fc < ToneMatch.sweepF0 * 0.9 || fc > ToneMatch.sweepF1 * 1.05 { return nil }
            let win = fdwWindowSeconds(freq: fc, cycles: cycles)
            let s = fdwComplexDFT(rir, center: peakIndex, sampleRate: sr, freq: fc, leftSec: win.left, rightSec: win.right)
            let r = fdwComplexDFT(refIR, center: refPeakIndex, sampleRate: sr, freq: fc, leftSec: win.left, rightSec: win.right)
            let sSq = s.re * s.re + s.im * s.im
            let rSq = r.re * r.re + r.im * r.im
            guard sSq > 1e-18, rSq > 1e-18 else { return nil }
            if hasNoiseRef {
                let nzRight = min(win.right, 0.05), nzLeft = min(win.left, 0.004)
                let lenScale = (win.left + win.right) / max(nzLeft + nzRight, 1e-4)
                let nz = fdwComplexDFT(rir, center: nzCenter, sampleRate: sr, freq: fc, leftSec: nzLeft, rightSec: nzRight)
                let nzSq = (nz.re * nz.re + nz.im * nz.im) * lenScale
                if sSq < nzSq * 10.0 { return nil }
            }
            return ComplexBin(
                re: (s.re * r.re + s.im * r.im) / rSq,
                im: (s.im * r.re - s.re * r.im) / rSq
            )
        }
    }

    /// Windowed DFT band powers of `buf` around `center` with the FDW windows (left 1.5–4 ms; right
    /// `cycles` cycles above Schroeder, 15 cycles / 80–250 ms below). `noiseWindow`: the shorter
    /// noise-reference window, scaled to the signal window's length.
    static func fdwBandPowers(_ buf: [Float], center: Int, sampleRate sr: Double, bands: [Double],
                              cycles: Double = 8, averageCluster: Bool = true, noiseWindow: Bool = false) -> [Double] {
        let offsets: [Double] = averageCluster ? [pow(2.0, -1.0 / 12.0), 1.0, pow(2.0, 1.0 / 12.0)] : [1.0]
        return bands.map { fc -> Double in
            let win = fdwWindowSeconds(freq: fc, cycles: cycles)
            var p = 0.0
            for mult in offsets {
                let f = fc * mult
                if f < ToneMatch.sweepF0 * 0.9 || f > ToneMatch.sweepF1 * 1.05 { continue }
                if noiseWindow {
                    let nzRight = min(win.right, 0.05), nzLeft = min(win.left, 0.004)
                    let lenScale = (win.left + win.right) / max(nzLeft + nzRight, 1e-4)
                    let c = fdwComplexDFT(buf, center: center, sampleRate: sr, freq: f, leftSec: nzLeft, rightSec: nzRight)
                    p += (c.re * c.re + c.im * c.im) * lenScale
                } else {
                    let c = fdwComplexDFT(buf, center: center, sampleRate: sr, freq: f, leftSec: win.left, rightSec: win.right)
                    p += c.re * c.re + c.im * c.im
                }
            }
            return p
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
        guard pk.value > 0 else { return 0 }
        // Bass onset: the earliest point reaching 25 % of the low band's peak, searched from just
        // before the broadband arrival (not from the peak: passive radiators and bass reflex ports
        // ring and peak 10–30 ms late, yet their bass starts with the direct sound). Only if nothing
        // reaches it there (bass arriving early, e.g. a jump the other way) look before the arrival.
        let arrival = peakIndex - lo
        let from = max(0, arrival - Int(0.003 * sr))
        let level = 0.25 * pk.value
        var onset: Int
        if pk.index >= from, let f = (from...pk.index).first(where: { lp[$0] >= level }) {
            onset = f
        } else {
            let back = max(0, pk.index - Int(0.010 * sr))
            onset = (back...pk.index).first(where: { lp[$0] >= level }) ?? pk.index
        }
        onset = min(onset, n - 1)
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
    /// Legacy signature: renders the plan's warm log chirp from these parameters (prefer the
    /// `plan:` overload, which also honours `plan.chirpShape`).
    static func quickTimingOffsets(
        recording: [Float],
        sampleRate sr: Double,
        slotIDs: [String],
        slotNames: [String],
        spacing: Double = 0.4,
        reps: Int = 2,
        chirpDuration: Double = 0.08,
        f0: Double = 150,
        f1: Double = 12000,
        preroll: Double = 0.25,
        geometricOffsetsMs: [String: Double] = [:]
    ) throws -> [String: Double] {
        var plan = CalibrationPlan(id: UUID(), slotIDs: slotIDs, slotNames: slotNames)
        plan.spacing = spacing
        plan.reps = reps
        plan.chirpDuration = chirpDuration
        plan.f0 = f0
        plan.f1 = f1
        plan.preroll = preroll
        return try quickTimingOffsets(recording: recording, sampleRate: sr, plan: plan, geometricOffsetsMs: geometricOffsetsMs)
    }

    /// Quick re-sync: each speaker's latency may be anywhere in −50…+~350 ms of its scheduled slot
    /// (spacing 0.4 s), so neighbouring speakers' chirps can sit closer to a slot's schedule than its
    /// own. Time is therefore partitioned into one window per scheduled chirp (no chirp can be
    /// claimed twice), with the window boundaries placed in the quietest spot of the recording near
    /// the nominal schedule (from `preroll`, not from whichever chirp is loudest), and each speaker's
    /// latency is taken from the sum over its repetitions (comb) before refining each repetition.
    static func quickTimingOffsets(
        recording: [Float],
        sampleRate sr: Double,
        plan: CalibrationPlan,
        geometricOffsetsMs: [String: Double] = [:]
    ) throws -> [String: Double] {
        let mf = try matchedFilter(recording, plan: plan, sampleRate: sr)
        let env = mf.env, outLen = env.count
        guard mf.gmax > mf.noise * 8 else { throw CalibrationError.noSignal }
        let n = plan.slotIDs.count, reps = plan.reps
        let S = plan.spacing * sr
        let N0 = plan.preroll * sr
        let J = n * reps
        guard n > 0, reps > 0 else { throw CalibrationError.noSignal }

        var rawOffsets: [String: Double] = [:]
        var missing: [String] = []

        if plan.spacing >= 0.65 {
            // Wide-spacing anchored path: locate slot 0's first chirp using a multi-rep comb
            // across all repetitions (rejects single preroll transients), then search ±45% of spacing
            // around each scheduled rep.
            let searchLo = max(0, Int((plan.preroll - 0.15) * sr))
            let searchHi = min(outLen, Int((plan.preroll + min(0.65, 0.75 * plan.spacing)) * sr))
            let thr = max(mf.noise * 12, mf.gmax * 0.03)
            var anchor = Int((plan.preroll + 0.2) * sr)
            var usedComb = false
            if searchLo < searchHi {
                let repStride = Int((Double(n) * S).rounded())
                if reps >= 2, repStride > 0 {
                    let jit = max(1, Int(0.006 * sr))
                    let winMax = min(outLen, searchHi + (reps - 1) * repStride + jit)
                    var dq = [Int](repeating: 0, count: max(1, winMax))
                    var head = 0, tail = 0
                    var envWide = [Float](repeating: 0, count: winMax)
                    var rIdx = 0
                    for k in 0..<winMax {
                        let hiIdx = min(winMax - 1, k + jit)
                        while rIdx <= hiIdx {
                            while head < tail && env[dq[tail - 1]] <= env[rIdx] { tail -= 1 }
                            dq[tail] = rIdx
                            tail += 1
                            rIdx += 1
                        }
                        let loIdx = k - jit
                        while head < tail && dq[head] < loIdx { head += 1 }
                        if head < tail { envWide[k] = env[dq[head]] }
                    }
                    var comb = [Float](repeating: 0, count: searchHi - searchLo)
                    for idx in 0..<comb.count {
                        let i = searchLo + idx
                        var m = env[i]
                        for r in 1..<reps {
                            let rk = i + r * repStride
                            if rk < winMax {
                                m = min(m, envWide[rk])
                            } else {
                                m = 0
                                break
                            }
                        }
                        comb[idx] = m
                    }
                    let pk = pickArrival(comb, 0..<comb.count, sampleRate: sr)
                    if pk.value > thr {
                        anchor = searchLo + pk.index
                        usedComb = true
                    }
                }
                if !usedComb {
                    let pk = pickArrival(env, searchLo..<searchHi, sampleRate: sr)
                    if pk.value > thr { anchor = pk.index }
                }
            }
            let half = Int(S * 0.45)
            for k in 0..<n {
                var repMs: [Double] = []
                var repSnr: [Double] = []
                for r in 0..<reps {
                    let j = r * n + k
                    let center = anchor + Int((Double(j) * S).rounded())
                    let narrow = usedComb && k == 0 && r == 0
                    let w = narrow ? min(half, max(16, Int(0.030 * sr))) : half
                    let lo = max(0, center - w)
                    let hi = min(outLen, center + w)
                    guard hi - lo > (narrow ? 16 : mf.m / 2) else { continue }
                    let pk = pickArrival(env, lo..<hi, sampleRate: sr)
                    let snr = 20 * log10(max(Double(pk.value), 1e-12) / Double(mf.noise))
                    if snr >= 12.0 {
                        repMs.append((refinePeak(env, pk.index) - Double(center)) / sr * 1000.0)
                        repSnr.append(snr)
                    }
                }
                let maxSnr = repSnr.max() ?? 0
                let kept = repMs.indices.filter { repSnr[$0] >= max(12.0, maxSnr - 18.0) }.map { repMs[$0] }
                if kept.count >= 2 && abs(kept.max()! - kept.min()!) <= 15.0 {
                    rawOffsets[plan.slotIDs[k]] = median(kept) + (geometricOffsetsMs[plan.slotIDs[k]] ?? 0.0)
                } else if reps == 1 && kept.count == 1 && maxSnr >= 18.0 {
                    rawOffsets[plan.slotIDs[k]] = kept[0] + (geometricOffsetsMs[plan.slotIDs[k]] ?? 0.0)
                } else {
                    missing.append(k < plan.slotNames.count ? plan.slotNames[k] : plan.slotIDs[k])
                }
            }
        } else {
            // 1. Window boundaries: lags [b, b + spacing) after each scheduled time. Search −150…+280 ms
            //    with an outside-range penalty so positive aggregate offsets never wrap the last BT chirp.
            let g = Int(0.012 * sr)
            func boundaryEnergy(_ b: Int) -> Float {
                var e: Float = 0
                for j in 0...J {
                    let c = Int(N0 + Double(j) * S) + b
                    let lo = max(0, c - g), hi = min(outLen, c + g)
                    if hi > lo { e += argmax(env, lo..<hi).value }
                }
                let preHi = max(0, Int(N0) + b - g)
                let preMax = preHi > 0 ? argmax(env, 0..<preHi).value : 0
                let postLo = min(outLen, Int(N0 + Double(J) * S) + b + g)
                let postMax = postLo < outLen ? argmax(env, postLo..<outLen).value : 0
                let outPenalty: Float = (preMax > mf.noise * 12 ? preMax * 4 : 0) + (postMax > mf.noise * 12 ? postMax * 4 : 0)
                return e + outPenalty
            }
            let bDefault = -Int(0.05 * sr)
            let cands = Swift.stride(from: -Int(0.15 * sr), through: Int(0.28 * sr), by: max(1, Int(0.001 * sr))).map { $0 }
            let energies = cands.map(boundaryEnergy)
            let eMin = energies.min() ?? 0
            let quietEnough = eMin * 1.5 + mf.noise * 4 * Float(J + 1)
            let b = cands.indices.filter { energies[$0] <= quietEnough }
                .min { abs(cands[$0] - bDefault) < abs(cands[$1] - bDefault) }.map { cands[$0] } ?? bDefault
            let winLen = Int(S)

            for k in 0..<n {
                // 2. Comb over the repetitions: the lag where this speaker's chirps line up.
                var comb = [Float](repeating: 0, count: winLen)
                for r in 0..<reps {
                    let base = Int(N0 + Double(r * n + k) * S) + b
                    for l in 0..<winLen where base + l >= 0 && base + l < outLen { comb[l] += env[base + l] }
                }
                let lag = pickArrival(comb, 0..<winLen, sampleRate: sr).index
                // 3. Each repetition near that lag, inside its own window only.
                var repMs: [Double] = []
                var repSnr: [Double] = []
                for r in 0..<reps {
                    let sched = N0 + Double(r * n + k) * S
                    let wLo = Int(sched) + b, wHi = wLo + winLen
                    let lo = max(0, max(wLo, Int(sched) + b + lag - Int(0.015 * sr)))
                    let hi = min(outLen, min(wHi, Int(sched) + b + lag + Int(0.015 * sr)))
                    guard hi - lo > 2 else { continue }
                    let pk = pickArrival(env, lo..<hi, sampleRate: sr)
                    let snr = 20 * log10(max(Double(pk.value), 1e-12) / Double(mf.noise))
                    if snr >= 12.0 {
                        repMs.append((refinePeak(env, pk.index) - sched) / sr * 1000.0)
                        repSnr.append(snr)
                    }
                }
                let maxSnr = repSnr.max() ?? 0
                let kept = repMs.indices.filter { repSnr[$0] >= max(12.0, maxSnr - 18.0) }.map { repMs[$0] }
                if kept.count >= 2 && abs(kept.max()! - kept.min()!) <= 15.0 {
                    rawOffsets[plan.slotIDs[k]] = median(kept) + (geometricOffsetsMs[plan.slotIDs[k]] ?? 0.0)
                } else if kept.count == 1 && maxSnr >= 18.0 {
                    // Allow a single strong chirp if rep 0 woke up a sleeping BT speaker.
                    rawOffsets[plan.slotIDs[k]] = kept[0] + (geometricOffsetsMs[plan.slotIDs[k]] ?? 0.0)
                } else {
                    missing.append(k < plan.slotNames.count ? plan.slotNames[k] : plan.slotIDs[k])
                }
            }
        }
        guard missing.isEmpty, !rawOffsets.isEmpty else { throw CalibrationError.speakersNotHeard(missing) }
        let minO = rawOffsets.values.min() ?? 0.0
        return rawOffsets.mapValues { (($0 - minO) * 10).rounded() / 10 }
    }

    // MARK: Turn-Around Placement

    /// What the turn-around analysis found for one speaker (diagnostics; `turnAroundDirections`
    /// returns just the cues).
    struct TurnAroundFit {
        var slotID: String
        var azimuthDeg: Double?
        var confidence: Double?
        /// Direction the phone faced when the speaker's sound arrived earliest, and how much earlier (ms).
        var timingAzimuthDeg: Double?
        var timingSwingMs: Double?
        var timingQuality: Double
        /// Direction the phone faced when the direct sound (2–8 kHz) was loudest, and the swing (dB).
        var levelAzimuthDeg: Double?
        var levelSwingDB: Double?
        var levelQuality: Double
        /// Degrees of heading covered by this speaker's chirps (360 − biggest gap).
        var coverageDeg: Double
        var chirps: Int
        var wraps: Int
    }

    /// "Turn around once" placement: see `turnAroundAnalysis`.
    static func turnAroundDirections(recording: [Float], sampleRate: Double, plan: CalibrationPlan,
                                     headings: [HeadingSample]) throws -> [DirectionCue] {
        try turnAroundAnalysis(recording: recording, sampleRate: sampleRate, plan: plan, headings: headings).map {
            DirectionCue(slotID: $0.slotID, azimuthDeg: $0.azimuthDeg, confidence: $0.confidence)
        }
    }

    /// The user holds the phone (mono mic) in front of their chest and slowly turns 360° in their
    /// seat while every speaker chirps in turn. Facing a speaker, the phone is ~r closer to it (its
    /// chirp arrives up to r/c ≈ 0.7–1.2 ms earlier) and the body doesn't shadow it (louder,
    /// especially 2–8 kHz). Per speaker, with φ = the heading at each arrival:
    ///  - timing: τ(t) = a + b·t + c·cos φ + d·sin φ (+ a step per sawtooth wrap); b absorbs clock
    ///    drift. Earliest where c·cos φ + d·sin φ is smallest → θτ = atan2(−d, −c).
    ///  - level: L = A + B·cos φ + C·sin φ (direct sound, 2–8 kHz matched filter) → θL = atan2(C, B).
    /// Both are weighted by fit quality and combined; nil when < 270° was covered or both fits are poor.
    static func turnAroundAnalysis(recording: [Float], sampleRate sr: Double, plan: CalibrationPlan,
                                   headings: [HeadingSample]) throws -> [TurnAroundFit] {
        let det = try detectChirps(recording: recording, sampleRate: sr, plan: plan)
        let hs = headings.sorted { $0.t < $1.t }
        func heading(at t: Double) -> Double? {
            guard let first = hs.first, let last = hs.last else { return nil }
            if t <= first.t { return t >= first.t - 0.5 ? first.turnDeg : nil }
            if t >= last.t { return t <= last.t + 0.5 ? last.turnDeg : nil }
            var lo = 0, hi = hs.count - 1
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if hs[mid].t <= t { lo = mid } else { hi = mid }
            }
            let a = hs[lo], b = hs[hi]
            let u = b.t > a.t ? (t - a.t) / (b.t - a.t) : 0
            return a.turnDeg + u * (b.turnDeg - a.turnDeg)
        }

        // 2–8 kHz part of the chirp (a time slice of the log sweep) for the direct-sound level.
        let tI = Chirp.forPlan(plan, sampleRate: sr), tQ = Chirp.forPlan(plan, sampleRate: sr, quadrature: true)
        let m = tI.count
        var sliceLo = 0, sliceHi = m
        if (plan.chirpShape ?? .linear) == .log {
            let r = log(plan.f1 / plan.f0)
            func at(_ f: Double) -> Int { Int((Double(m) * log(max(f, plan.f0) / plan.f0) / r).rounded()) }
            sliceLo = max(0, min(m - 1, at(2000)))
            sliceHi = max(sliceLo + 16, min(m, at(8000)))
        } else {
            let fr = { (f: Double) in Int(Double(m) * max(0, min(1, (f - plan.f0) / (plan.f1 - plan.f0)))) }
            sliceLo = fr(2000); sliceHi = max(sliceLo + 16, fr(8000))
        }
        let sl = sliceHi - sliceLo
        var hiI = Array(tI[sliceLo..<sliceHi]), hiQ = Array(tQ[sliceLo..<sliceHi])
        for i in 0..<sl {   // Tukey taper so the slice's edges don't ring.
            let e = max(1, sl / 8)
            let w: Float = i < e ? Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(e)))
                : i >= sl - e ? Float(0.5 - 0.5 * cos(Double.pi * Double(sl - 1 - i) / Double(e))) : 1
            hiI[i] *= w; hiQ[i] *= w
        }
        var hiE: Float = 0
        vDSP_svesq(hiI, 1, &hiE, vDSP_Length(sl))
        func directHighLevel(_ arrival: Int) -> Double? {
            let span = Int(0.0015 * sr)
            let base = arrival + sliceLo
            guard base - span >= 0, base + span + sl <= recording.count, hiE > 0 else { return nil }
            var best: Float = 0
            recording.withUnsafeBufferPointer { rp in
                for lag in -span...span {
                    var a: Float = 0, b: Float = 0
                    vDSP_dotpr(rp.baseAddress! + base + lag, 1, hiI, 1, &a, vDSP_Length(sl))
                    vDSP_dotpr(rp.baseAddress! + base + lag, 1, hiQ, 1, &b, vDSP_Length(sl))
                    best = max(best, (a * a + b * b).squareRoot())
                }
            }
            return best > 0 ? 20 * log10(Double(best / hiE)) : nil
        }

        return plan.slotIDs.indices.map { k -> TurnAroundFit in
            var fit = TurnAroundFit(slotID: plan.slotIDs[k], timingQuality: 0, levelQuality: 0, coverageDeg: 0, chirps: 0, wraps: 0)
            let hits = det.hits[k]
            guard let maxSnr = hits.map(\.snr).max() else { return fit }
            var pts: [(t: Double, phi: Double, tau: Double, lvl: Double?)] = []
            for h in hits where h.snr >= max(minChirpSNR + 4, maxSnr - 25) {
                let tRec = h.fracIndex / sr
                guard let deg = heading(at: tRec) else { continue }
                pts.append((tRec, deg * .pi / 180, h.ms, directHighLevel(h.index)))
            }
            fit.chirps = pts.count
            // Coverage of headings (mod 360) actually sampled by this speaker's chirps.
            let angles = pts.map { (($0.phi * 180 / .pi).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) }.sorted()
            if angles.count >= 2 {
                var gap = 360 - (angles.last! - angles.first!)
                for i in 1..<angles.count { gap = max(gap, angles[i] - angles[i - 1]) }
                fit.coverageDeg = 360 - gap
            }
            guard pts.count >= 6, fit.coverageDeg >= 270 else { return fit }

            // Timing: wraps are jumps between consecutive chirps far off the typical slide rate.
            let dts = (1..<pts.count).map { pts[$0].t - pts[$0 - 1].t }
            let rates = (1..<pts.count).map { (pts[$0].tau - pts[$0 - 1].tau) / max(dts[$0 - 1], 1e-3) }
            let rate = median(rates)
            var steps: [Int] = []   // a step regressor switches on at pts[i]
            for i in 1..<pts.count where abs(pts[i].tau - pts[i - 1].tau - rate * dts[i - 1]) > 3.0 { steps.append(i) }
            fit.wraps = steps.count
            if steps.count <= 4 {
                let t0 = pts.map(\.t).reduce(0, +) / Double(pts.count)
                let rows = pts.indices.map { i -> [Double] in
                    [1, pts[i].t - t0, cos(pts[i].phi), sin(pts[i].phi)] + steps.map { i >= $0 ? 1.0 : 0.0 }
                }
                if let r = robustHarmonicFit(rows, pts.map(\.tau), cosIndex: 2, minResidual: 0.05) {
                    let c = r.beta[2], d = r.beta[3]
                    let amp = (c * c + d * d).squareRoot()
                    fit.timingSwingMs = amp
                    fit.timingAzimuthDeg = Placement.normalize(atan2(-d, -c) * 180 / .pi)
                    let z = amp / max(r.seAmplitude, 1e-6)
                    var q = max(0, min(1, (z - 3) / 7))
                    if amp < 0.25 || amp > 2.5 { q *= 0.3 }   // r ≈ 0.1–0.8 m is all a chest-held phone can do
                    fit.timingQuality = q * r.keptFraction
                }
            }
            // Level of the direct sound in 2–8 kHz.
            let lv = pts.indices.filter { pts[$0].lvl != nil }
            if lv.count >= 6 {
                let rows = lv.map { [1, cos(pts[$0].phi), sin(pts[$0].phi)] }
                if let r = robustHarmonicFit(rows, lv.map { pts[$0].lvl! }, cosIndex: 1, minResidual: 0.3) {
                    let B = r.beta[1], C = r.beta[2]
                    let amp = (B * B + C * C).squareRoot()
                    fit.levelSwingDB = 2 * amp
                    fit.levelAzimuthDeg = Placement.normalize(atan2(C, B) * 180 / .pi)
                    let z = amp / max(r.seAmplitude, 1e-6)
                    var q = max(0, min(1, (z - 3) / 7))
                    if amp < 0.5 { q *= amp / 0.5 }          // < 1 dB front/back swing: no body shadow seen
                    if amp > 10 { q *= 0.5 }
                    fit.levelQuality = q * r.keptFraction
                }
            }
            // Combine: weighted unit vectors; disagreement lowers confidence (and if they disagree a
            // lot, trust the better fit alone).
            var cues: [(deg: Double, q: Double)] = []
            if let a = fit.timingAzimuthDeg, fit.timingQuality > 0 { cues.append((a, fit.timingQuality)) }
            if let a = fit.levelAzimuthDeg, fit.levelQuality > 0 { cues.append((a, fit.levelQuality)) }
            guard !cues.isEmpty else { return fit }
            var az: Double, conf: Double
            if cues.count == 2 {
                let diff = abs(Placement.normalize(cues[0].deg - cues[1].deg))
                if diff > 60 {
                    let b = cues[0].q >= cues[1].q ? cues[0] : cues[1]
                    az = b.deg
                    conf = b.q * 0.4
                } else {
                    var x = 0.0, y = 0.0
                    for c in cues {
                        x += c.q * c.q * cos(c.deg * .pi / 180)
                        y += c.q * c.q * sin(c.deg * .pi / 180)
                    }
                    az = atan2(y, x) * 180 / .pi
                    let agree = (1 + cos(diff * .pi / 180)) / 2
                    conf = min(1, max(cues[0].q, cues[1].q) * (0.7 + 0.3 * min(cues[0].q, cues[1].q))) * agree
                }
            } else {
                az = cues[0].deg
                conf = cues[0].q * 0.6
            }
            guard conf >= 0.1 else { return fit }
            fit.azimuthDeg = (Placement.normalize(az) * 10).rounded() / 10
            fit.confidence = (conf * 100).rounded() / 100
            return fit
        }
    }

    /// Least squares with iterative outlier rejection (> 3.5 robust σ), returning the coefficients,
    /// the standard error of the cos/sin pair's amplitude, and the fraction of points kept.
    private static func robustHarmonicFit(_ rows: [[Double]], _ y: [Double], cosIndex ci: Int, minResidual: Double)
        -> (beta: [Double], seAmplitude: Double, keptFraction: Double)? {
        var keep = [Bool](repeating: true, count: y.count)
        let p = rows.first?.count ?? 0
        for _ in 0..<4 {
            let idx = y.indices.filter { keep[$0] }
            guard idx.count >= p + 2, let sol = solveLeastSquares(idx.map { rows[$0] }, idx.map { y[$0] }) else { return nil }
            let res = y.indices.map { i in y[i] - zip(rows[i], sol.beta).reduce(0) { $0 + $1.0 * $1.1 } }
            let mad = median(idx.map { abs(res[$0]) }) * 1.4826
            let thr = max(3.5 * mad, minResidual)
            let newKeep = y.indices.map { abs(res[$0]) <= thr }
            if newKeep == keep || newKeep.filter({ $0 }).count < p + 2 {
                let rss = idx.reduce(0) { $0 + res[$1] * res[$1] }
                let sigma2 = rss / Double(max(1, idx.count - p))
                let c = sol.beta[ci], s = sol.beta[ci + 1]
                let amp = max((c * c + s * s).squareRoot(), 1e-12)
                // Variance of the amplitude along the fitted direction (delta method).
                let v = sigma2 * (c * c * sol.inverse[ci][ci] + 2 * c * s * sol.inverse[ci][ci + 1]
                                  + s * s * sol.inverse[ci + 1][ci + 1]) / (amp * amp)
                return (sol.beta, max(v, 0).squareRoot(), Double(idx.count) / Double(y.count))
            }
            keep = newKeep
        }
        let idx = y.indices.filter { keep[$0] }
        guard idx.count >= p + 2, let sol = solveLeastSquares(idx.map { rows[$0] }, idx.map { y[$0] }) else { return nil }
        let res = idx.map { i in y[i] - zip(rows[i], sol.beta).reduce(0) { $0 + $1.0 * $1.1 } }
        let sigma2 = res.reduce(0) { $0 + $1 * $1 } / Double(max(1, idx.count - p))
        let c = sol.beta[ci], s = sol.beta[ci + 1]
        let amp = max((c * c + s * s).squareRoot(), 1e-12)
        let v = sigma2 * (c * c * sol.inverse[ci][ci] + 2 * c * s * sol.inverse[ci][ci + 1]
                          + s * s * sol.inverse[ci + 1][ci + 1]) / (amp * amp)
        return (sol.beta, max(v, 0).squareRoot(), Double(idx.count) / Double(y.count))
    }

    // MARK: Direction Cues (Stereo ITD/ILD)

    /// Direction pass: for every speaker, how much earlier (and louder) its chirps reach the right
    /// channel than the left of a stereo recording.
    static func directionCues(left: [Float], right: [Float], sampleRate sr: Double, plan: CalibrationPlan) throws -> [DirectionCue] {
        let len = min(left.count, right.count)
        let ti = Chirp.forPlan(plan, sampleRate: sr)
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
        let sweep = Chirp.sweepForPlan(plan, sampleRate: sr, duration: sweepDuration)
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
        fftConvolveMany(a, [b]).first ?? []
    }

    /// Convolves `a` with each of `bs` (one forward FFT of `a`). Output lengths `a.count + b.count - 1`.
    static func fftConvolveMany(_ a: [Float], _ bs: [[Float]]) -> [[Float]] {
        guard !a.isEmpty, !bs.isEmpty else { return bs.map { _ in [] } }
        let maxB = bs.map(\.count).max() ?? 0
        let outMax = a.count + maxB - 1
        guard outMax > 0, maxB > 0 else { return bs.map { _ in [] } }
        var fftN = 2
        while fftN < outMax { fftN <<= 1 }
        let half = fftN / 2
        let log2n = vDSP_Length(log2(Double(fftN)).rounded())
        guard let fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else { return bs.map { _ in [] } }

        func forward(_ x: [Float]) -> (re: [Float], im: [Float]) {
            var p = [Float](repeating: 0, count: fftN)
            for i in 0..<x.count { p[i] = x[i] }
            var re = [Float](repeating: 0, count: half), im = [Float](repeating: 0, count: half)
            re.withUnsafeMutableBufferPointer { rp in
                im.withUnsafeMutableBufferPointer { ip in
                    var sp = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    p.withUnsafeBytes { raw in
                        vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &sp, 1, vDSP_Length(half))
                    }
                    fft.forward(input: sp, output: &sp)
                }
            }
            return (re, im)
        }
        let A = forward(a)
        return bs.map { b -> [Float] in
            guard !b.isEmpty else { return [] }
            let outLen = a.count + b.count - 1
            let B = forward(b)
            var cRe = [Float](repeating: 0, count: half), cIm = [Float](repeating: 0, count: half)
            // Packed real-FFT multiply: DC (realp[0]) and Nyquist (imagp[0]) are purely real.
            cRe[0] = A.re[0] * B.re[0]
            cIm[0] = A.im[0] * B.im[0]
            for k in 1..<half {
                let ar = A.re[k], ai = A.im[k], br = B.re[k], bi = B.im[k]
                cRe[k] = ar * br - ai * bi
                cIm[k] = ar * bi + ai * br
            }
            var out = [Float](repeating: 0, count: fftN)
            cRe.withUnsafeMutableBufferPointer { rp in
                cIm.withUnsafeMutableBufferPointer { ip in
                    var sc = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    fft.inverse(input: sc, output: &sc)
                    out.withUnsafeMutableBytes { raw in
                        vDSP_ztoc(&sc, 1, raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(half))
                    }
                }
            }
            var scale = Float(1.0 / Double(2 * fftN))
            vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(outLen))
            return Array(out.prefix(outLen))
        }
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
