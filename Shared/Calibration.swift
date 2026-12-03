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
    /// bass gets as much signal as the treble. Used for tone matching.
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
        if searchLo < searchHi, let first = (searchLo..<searchHi).first(where: { corr[$0] > thr }) {
            anchor = argmax(corr, first..<min(outLen, first + Int(0.015 * sr))).index
        }

        let n = plan.slotIDs.count
        var offsets = Array(repeating: [Double](), count: n)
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
                offsets[k].append(Double(idx - center) / sr * 1000)
                levels[k].append(Double(v))
                snrs[k].append(20 * log10(Double(v) / Double(noise)))
                arrivals[k].append((idx, 20 * log10(Double(v) / Double(noise))))
            }
        }

        var ms: [SlotMeasurement] = []
        var rawOffset = [Double](repeating: 0, count: n)
        for k in 0..<n {
            let o = offsets[k], l = levels[k], s = snrs[k]
            guard !o.isEmpty else {
                ms.append(SlotMeasurement(id: plan.slotIDs[k], name: plan.slotNames[k], offsetMs: 0, levelDB: -120, snrDB: 0, jitterMs: 0, ok: false))
                continue
            }
            // Robust to one bad repetition (a speaker waking up, an echo): a speaker counts as
            // measured if most repetitions agree with the median within 3 ms.
            let med = median(o)
            let inliers = o.filter { abs($0 - med) <= 3 }
            let jitter = (inliers.max() ?? 0) - (inliers.min() ?? 0)
            let snr = median(s)
            // Timing that repeats to within 3 ms across reps can't be random noise, so even a quiet
            // speaker counts once most repetitions agree (and it's clearly above the noise floor).
            var ok = snr > 6 && inliers.count * 2 > o.count
            var offset = median(inliers.isEmpty ? o : inliers)
            var drift: Double?
            // Some Bluetooth speakers run their own clock slightly off and let their buffer slide
            // (then jump back). The chirps then land on a straight line instead of one spot.
            // Use the speaker's average delay over the measurement and report the drift.
            if !ok && snr > 6, let fit = Self.lineFit(o, secondsPerRep: Double(n) * plan.spacing),
               fit.maxResidual < 1.5, abs(fit.slope) > 0.3 {
                ok = true
                offset = fit.mean
                drift = fit.slope
            }
            // Where this speaker's sweep lands: its delay when the sweep plays (drift included).
            let tMid = (Double(plan.reps - 1) / 2 * Double(n) + Double(k)) * plan.spacing
            rawOffset[k] = offset + (drift ?? 0) * (plan.sweepStart(k) - tMid)
            ms.append(SlotMeasurement(id: plan.slotIDs[k], name: plan.slotNames[k],
                                      offsetMs: offset, levelDB: 20 * log10(max(median(l), 1e-9)),
                                      snrDB: snr, jitterMs: drift == nil ? jitter : (o.max()! - o.min()!), ok: ok,
                                      driftMsPerSec: drift))
        }
        if let sweepDur = plan.sweepDuration {
            let resp = sweepResponses(recording, sr: sr, plan: plan, sweepDuration: sweepDur, anchor: anchor,
                                      offsetsMs: rawOffset, ok: ms.map(\.ok))
            for k in 0..<n { ms[k].responseDB = resp[k] }
        }
        // Normalize so the earliest (good) speaker is 0 ms and the loudest is 0 dB.
        let good = ms.filter(\.ok)
        if let minO = good.map(\.offsetMs).min(), let maxL = good.map(\.levelDB).max() {
            for i in ms.indices {
                ms[i].offsetMs -= minO
                ms[i].levelDB -= maxL
            }
        }
        return (CalibrationResult(planID: plan.id, sampleRate: sr, measurements: ms), arrivals)
    }

    /// Direction pass: for every speaker, how much earlier (and louder) its chirps reach the right
    /// channel than the left of a stereo recording. Uses the direct sound only: each channel's
    /// matched-filter envelope peak within 1 ms of where the chirp was found.
    static func directionCues(left: [Float], right: [Float], sampleRate sr: Double, plan: CalibrationPlan) throws -> [DirectionCue] {
        let len = min(left.count, right.count)
        let mono = (0..<len).map { (left[$0] + right[$0]) * 0.5 }
        let arrivals = try analyzeDetailed(recording: mono, sampleRate: sr, plan: plan).arrivals
        let ti = Chirp.make(sampleRate: sr, duration: plan.chirpDuration, f0: plan.f0, f1: plan.f1, amplitude: 1)
        let tq = Chirp.make(sampleRate: sr, duration: plan.chirpDuration, f0: plan.f0, f1: plan.f1, amplitude: 1, quadrature: true)
        let m = ti.count
        let w = Int(0.001 * sr)
        // Matched-filter envelope of `x` at lags idx-w...idx+w.
        func envelope(_ x: [Float], _ idx: Int) -> [Double]? {
            guard idx - w >= 0, idx + w + m <= len else { return nil }
            return (0...(2 * w)).map { j in
                var si: Float = 0, sq: Float = 0
                x.withUnsafeBufferPointer { xp in
                    let base = xp.baseAddress! + idx - w + j
                    vDSP_dotpr(base, 1, ti, 1, &si, vDSP_Length(m))
                    vDSP_dotpr(base, 1, tq, 1, &sq, vDSP_Length(m))
                }
                return Double(si * si + sq * sq).squareRoot()
            }
        }
        // Peak position (samples, sub-sample by parabola) and height.
        func peak(_ e: [Double]) -> (Double, Double) {
            let i = e.indices.max { e[$0] < e[$1] }!
            guard i > 0, i < e.count - 1 else { return (Double(i), e[i]) }
            let a = e[i - 1], b = e[i], c = e[i + 1]
            let den = a - 2 * b + c
            return (Double(i) + (den == 0 ? 0 : 0.5 * (a - c) / den), b)
        }
        return plan.slotIDs.indices.map { k in
            var itds: [Double] = [], ilds: [Double] = []
            for a in arrivals[k] where a.snr > 12 {
                guard let eL = envelope(left, a.index), let eR = envelope(right, a.index) else { continue }
                let (pL, hL) = peak(eL), (pR, hR) = peak(eR)
                guard hL > 0, hR > 0 else { continue }
                itds.append((pL - pR) / sr * 1000)
                ilds.append(20 * log10(hL / hR))
            }
            return DirectionCue(slotID: plan.slotIDs[k],
                                itdMs: itds.isEmpty ? nil : median(itds),
                                ildDB: ilds.isEmpty ? nil : median(ilds))
        }
    }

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
        // Room noise: the quiet stretch before the first chirp, scaled to the segment length.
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

    static func argmax(_ a: [Float], _ range: Range<Int>) -> (index: Int, value: Float) {
        var best = range.lowerBound
        var bv = -Float.infinity
        for i in range where a[i] > bv {
            bv = a[i]
            best = i
        }
        return (best, bv)
    }

    /// Least-squares line through per-repetition offsets (ms). Slope in ms per second.
    static func lineFit(_ o: [Double], secondsPerRep: Double) -> (slope: Double, mean: Double, maxResidual: Double)? {
        guard o.count >= 3, secondsPerRep > 0 else { return nil }
        let n = Double(o.count)
        let xs = o.indices.map(Double.init)
        let mx = xs.reduce(0, +) / n, my = o.reduce(0, +) / n
        let sxx = xs.reduce(0) { $0 + ($1 - mx) * ($1 - mx) }
        let sxy = zip(xs, o).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) }
        let perRep = sxy / sxx
        let maxRes = zip(xs, o).map { abs($0.1 - (my + perRep * ($0.0 - mx))) }.max() ?? 0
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
