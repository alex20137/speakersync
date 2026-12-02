import Foundation
import Accelerate

enum Chirp {
    /// Linear sine sweep with raised-cosine fades. Same formula on Mac (playback) and iPhone (matched filter).
    static func make(sampleRate: Double, duration: Double, f0: Double, f1: Double, amplitude: Float = 0.7) -> [Float] {
        let n = max(16, Int(duration * sampleRate))
        var out = [Float](repeating: 0, count: n)
        let k = (f1 - f0) / duration
        let fade = max(1, n / 10)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let phase = 2 * Double.pi * (f0 * t + 0.5 * k * t * t)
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
            }
        }

        var ms: [SlotMeasurement] = []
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
            let ok = snr > 6 && inliers.count * 2 > o.count
            ms.append(SlotMeasurement(id: plan.slotIDs[k], name: plan.slotNames[k],
                                      offsetMs: median(inliers.isEmpty ? o : inliers), levelDB: 20 * log10(max(median(l), 1e-9)),
                                      snrDB: snr, jitterMs: jitter, ok: ok))
        }
        // Normalize so the earliest (good) speaker is 0 ms and the loudest is 0 dB.
        let good = ms.filter(\.ok)
        if let minO = good.map(\.offsetMs).min(), let maxL = good.map(\.levelDB).max() {
            for i in ms.indices {
                ms[i].offsetMs -= minO
                ms[i].levelDB -= maxL
            }
        }
        return CalibrationResult(planID: plan.id, sampleRate: sr, measurements: ms)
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

    static func median(_ a: [Double]) -> Double {
        let s = a.sorted()
        if s.isEmpty { return 0 }
        return s.count % 2 == 1 ? s[s.count / 2] : 0.5 * (s[s.count / 2 - 1] + s[s.count / 2])
    }
}
