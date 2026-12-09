// Offline test for CalibrationAnalyzer. Run with: ./Tests/run-analyzer-test.sh
import Foundation

@main
struct AnalyzerTest {
    static func main() {
        var failures = 0
        // (latency ms, gain) per speaker: built-in fast, two Bluetooth speakers slow
        let cases: [[(Double, Float)]] = [
            [(180, 0.5), (25, 0.8), (240, 0.3)],
            [(20, 0.9), (210, 0.15), (330, 0.4)],
            [(300, 0.05), (10, 0.6)],
            // Your setup: MacBook right next to the mic, JBL ~38 dB quieter, Spark in between.
            [(28, 0.8), (144, 0.01), (190, 0.03)],
            // A speaker whose own clock runs off (Spark Mini): its delay slides +2.2 ms per second.
            [(28, 0.8), (144, 0.01), (130, 0.05)],
        ]
        let driftCase = 4, driftSlot = 2, driftRate = 2.2   // ms per second
        for (ci, speakers) in cases.enumerated() {
            for sr in [44100.0, 48000.0] {
                var plan = CalibrationPlan(id: UUID(), slotIDs: speakers.indices.map { "s\($0)" }, slotNames: speakers.indices.map { "Speaker \($0)" })
                plan.reps = ci == driftCase ? 4 : 3
                let total = Int(plan.recordDuration * sr)
                var rec = [Float](repeating: 0, count: total)
                // noise
                var seed: UInt32 = 12345
                for i in 0..<total {
                    seed = seed &* 1664525 &+ 1013904223
                    rec[i] = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.02
                }
                let chirp = Chirp.forPlan(plan, sampleRate: sr)
                let netDelay = 0.037 // unknown phone->Mac message delay
                for r in 0..<plan.reps {
                    for (k, sp) in speakers.enumerated() {
                        // Case 0: the last speaker misses its first chirp (Bluetooth speaker waking up).
                        if ci == 0 && r == 0 && k == speakers.count - 1 { continue }
                        let slide = ci == driftCase && k == driftSlot ? driftRate * Double(r * speakers.count) * plan.spacing : 0
                        let t = plan.preroll + netDelay + Double(r * speakers.count + k) * plan.spacing + (sp.0 + slide) / 1000
                        let start = Int(t * sr)
                        for (i, v) in chirp.enumerated() where start + i < total {
                            rec[start + i] += v * sp.1
                            // reflection 7 ms later, louder (worst case for the "direct sound" logic)
                            let ri = start + i + Int(0.007 * sr)
                            if ri < total { rec[ri] += v * sp.1 * 1.2 }
                        }
                    }
                }
                do {
                    let res = try CalibrationAnalyzer.analyze(recording: rec, sampleRate: sr, plan: plan)
                    let minLat = speakers.map(\.0).min()!
                    for (k, m) in res.measurements.enumerated() {
                        let drifting = ci == driftCase && k == driftSlot
                        // A drifting speaker is set to its average delay over the repetitions.
                        let avgSlide = drifting ? driftRate * Double(speakers.count) * plan.spacing * Double(plan.reps - 1) / 2 : 0
                        let expected = speakers[k].0 + avgSlide - minLat
                        let err = abs(m.offsetMs - expected)
                        let driftOK = drifting ? abs((m.driftMsPerSec ?? 0) - driftRate) < 0.2 : m.driftMsPerSec == nil
                        let pass = m.ok && err < 1.0 && driftOK
                        if !pass { failures += 1 }
                        print(String(format: "case %d sr %.0f  %@: offset %.2f ms (expected %.1f)  level %.1f dB  snr %.1f  jitter %.2f%@  %@",
                                     ci, sr, m.name, m.offsetMs, expected, m.levelDB, m.snrDB, m.jitterMs,
                                     m.driftMsPerSec.map { String(format: "  drift %.2f ms/s", $0) } ?? "", pass ? "OK" : "FAIL"))
                    }
                } catch {
                    print("case \(ci) error: \(error)")
                    failures += 1
                }
            }
        }
        failures += chirpTest()
        failures += timingFitTest()
        failures += quickTest()
        failures += driftWrapTest()
        failures += toneTest()
        failures += passiveRadiatorTest()
        failures += levelMatchTest()
        failures += storedFilterTest()
        failures += turnAroundTest()
        failures += gyroTurnTest()
        failures += warmSweepTest()
        failures += preAttenuationTest()
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILURES")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Helpers

    static func noise(_ n: Int, _ amp: Float, seed: UInt32) -> [Float] {
        var s = seed
        return (0..<n).map { _ in
            s = s &* 1664525 &+ 1013904223
            return (Float(s >> 8) / Float(1 << 24) - 0.5) * amp
        }
    }

    /// Adds `sig` starting at a fractional time (Catmull-Rom interpolation).
    static func addFrac(_ x: inout [Float], _ sig: [Float], at t: Double, sr: Double, gain: Float) {
        let p = t * sr, i0 = Int(p.rounded(.down)), fr = p - Double(i0)
        // out[i0 + i] = sig(i − fr), Catmull-Rom between sig[i−1] and sig[i] (u = 1 − fr).
        let u = 1 - fr
        let w0 = Float(0.5 * (-u * u * u + 2 * u * u - u))
        let w1 = Float(0.5 * (3 * u * u * u - 5 * u * u + 2))
        let w2 = Float(0.5 * (-3 * u * u * u + 4 * u * u + u))
        let w3 = Float(0.5 * (u * u * u - u * u))
        func s(_ k: Int) -> Float { k >= 0 && k < sig.count ? sig[k] : 0 }
        for i in -1...(sig.count + 1) {
            let o = i0 + i
            guard o >= 0, o < x.count else { continue }
            let v = w0 * s(i - 2) + w1 * s(i - 1) + w2 * s(i) + w3 * s(i + 1)
            x[o] += gain * v
        }
    }

    // MARK: Warm chirp

    /// The new chirp is warmer (little time above 2 kHz) yet carries about the old chirp's energy.
    static func chirpTest() -> Int {
        var failures = 0
        for sr in [44100.0, 48000.0] {
            let plan = CalibrationPlan(id: UUID(), slotIDs: ["a"], slotNames: ["a"])
            let warm = Chirp.forPlan(plan, sampleRate: sr)
            let old = Chirp.make(sampleRate: sr, duration: plan.chirpDuration, f0: 700, f1: 7000, amplitude: 1)
            let e = { (x: [Float]) in x.reduce(0) { $0 + Double($1 * $1) } }
            let ratio = 10 * log10(e(warm) / e(old))
            let above2k = log(plan.f1 / 2000) / log(plan.f1 / plan.f0)
            let peak = warm.map { abs($0) }.max() ?? 0
            let ok = (plan.chirpShape ?? .log) == .log && abs(ratio) < 1.0 && above2k < 0.45 && peak <= 1.0001
                && warm.count == old.count && abs(warm.first!) < 1e-3 && abs(warm.last!) < 1e-3
            if !ok { failures += 1 }
            print(String(format: "chirp sr %.0f: log sweep %.0f–%.0f Hz, energy %+.2f dB vs old, %.0f%% of time above 2 kHz  %@",
                         sr, plan.f0, plan.f1, ratio, above2k * 100, ok ? "OK" : "FAIL"))
        }
        return failures
    }

    // MARK: Robust timing fit

    static func timingFitTest() -> Int {
        var failures = 0
        func check(_ ok: Bool, _ msg: String) { print((ok ? "OK    " : "FAIL  ") + msg); if !ok { failures += 1 } }
        let ts = [2.4, 6.0, 9.6, 13.2]
        // Reviewer's repro: one noise pick far off, one 13 ms off.
        if let f = CalibrationAnalyzer.timingFit(times: ts, offsetsMs: [143, 158, 388, 145]) {
            check(f.inlierCount == 2 && abs(f.offsetMs - 144) < 1 && f.jitterMs > 0.5 && f.jitterMs < 3 && f.driftMsPerSec == nil,
                  String(format: "fit: noisy reps → offset %.1f, jitter %.1f, %d inliers, no drift", f.offsetMs, f.jitterMs, f.inlierCount))
        } else { check(false, "fit: noisy reps → no fit") }
        // Sawtooth: 3 ms/s with one wrap back by 25 ms.
        let saw = ts.map { 160 + (3 * $0).truncatingRemainder(dividingBy: 25) }
        if let f = CalibrationAnalyzer.timingFit(times: ts, offsetsMs: saw) {
            let mean = saw.reduce(0, +) / 4
            check(abs((f.driftMsPerSec ?? 0) - 3) < 0.05 && f.stepT != nil && f.inlierCount == 4 && abs(f.offsetMs - mean) < 0.1,
                  String(format: "fit: sawtooth → drift %.2f ms/s, wrap %+.1f ms, offset %.1f (mean %.1f)", f.driftMsPerSec ?? 0, f.stepMs, f.offsetMs, mean))
        } else { check(false, "fit: sawtooth → no fit") }
        // Jitter only (±2 ms, no trend): no drift.
        if let f = CalibrationAnalyzer.timingFit(times: ts, offsetsMs: [100, 102, 99, 101.5]) {
            check(f.driftMsPerSec == nil && f.inlierCount == 4 && f.jitterMs > 1 && f.jitterMs < 3.5,
                  String(format: "fit: jitter only → jitter %.1f ms, no drift", f.jitterMs))
        } else { check(false, "fit: jitter → no fit") }
        // Drifting backwards (signed).
        if let f = CalibrationAnalyzer.timingFit(times: ts, offsetsMs: ts.map { 80 - 1.5 * $0 }) {
            check(abs((f.driftMsPerSec ?? 0) + 1.5) < 0.05, String(format: "fit: negative drift → %.2f ms/s", f.driftMsPerSec ?? 0))
        } else { check(false, "fit: negative drift → no fit") }
        return failures
    }

    // MARK: Quick re-sync

    /// 2 reps at 0.4 s spacing, latencies anywhere in 0…340 ms: no speaker may steal another's chirp.
    static func quickTest() -> Int {
        var failures = 0
        let cases: [(lat: [Double], gain: [Float], t0: Double)] = [
            ([230, 0, 10], [0.3, 0.6, 0.2], 0.0),       // reviewer's repro
            ([230, 0, 10], [0.05, 0.6, 0.4], 0.02),
            ([20, 210, 330], [0.6, 0.1, 0.2], 0.005),
            ([300, 10], [0.2, 0.6], -0.02),
            ([5, 5, 320], [0.5, 0.3, 0.1], 0.0),
            ([250, 60, 0, 120], [0.2, 0.3, 0.6, 0.1], 0.01),
        ]
        for (ci, c) in cases.enumerated() {
            for sr in [44100.0, 48000.0] {
                let ids = c.lat.indices.map { "q\($0)" }
                var plan = CalibrationPlan(id: UUID(), slotIDs: ids, slotNames: ids)
                plan.reps = 2; plan.spacing = 0.4; plan.chirpDuration = 0.08; plan.preroll = 0.25
                let total = Int((plan.preroll + Double(ids.count * plan.reps) * plan.spacing + 0.65) * sr)
                var rec = noise(total, 0.01, seed: 4242 + UInt32(ci))
                let chirp = Chirp.forPlan(plan, sampleRate: sr)
                for r in 0..<plan.reps {
                    for k in ids.indices {
                        let t = plan.preroll + c.t0 + Double(r * ids.count + k) * plan.spacing + c.lat[k] / 1000
                        addFrac(&rec, chirp, at: t, sr: sr, gain: c.gain[k])
                        addFrac(&rec, chirp, at: t + 0.007, sr: sr, gain: c.gain[k] * 0.8)
                    }
                }
                let minLat = c.lat.min()!
                for legacy in [false, true] {
                    do {
                        let off = legacy
                            ? try CalibrationAnalyzer.quickTimingOffsets(recording: rec, sampleRate: sr, slotIDs: ids, slotNames: ids,
                                                                         spacing: plan.spacing, reps: plan.reps, chirpDuration: plan.chirpDuration,
                                                                         f0: plan.f0, f1: plan.f1, preroll: plan.preroll)
                            : try CalibrationAnalyzer.quickTimingOffsets(recording: rec, sampleRate: sr, plan: plan)
                        let errs = ids.indices.map { abs((off[ids[$0]] ?? 9999) - (c.lat[$0] - minLat)) }
                        let pass = errs.allSatisfy { $0 < 1.0 }
                        if !pass { failures += 1 }
                        print(String(format: "quick case %d sr %.0f%@: %@ (true %@)  %@", ci, sr, legacy ? " legacy" : "",
                                     ids.map { String(format: "%.1f", off[$0] ?? -1) }.joined(separator: "/"),
                                     c.lat.map { String(format: "%.0f", $0 - minLat) }.joined(separator: "/"), pass ? "OK" : "FAIL"))
                    } catch {
                        print("quick case \(ci) error: \(error)  FAIL"); failures += 1
                    }
                }
            }
        }
        // CoreAudio Bluetooth aggregate baseline IO offsets (+200 ms and +260 ms): must never wrap by -400 ms!
        let aggCases: [(lat: [Double], gain: [Float], t0: Double, spacings: [Double])] = [
            ([28, 137, 231], [0.8, 0.2, 0.08], 0.200, [0.75, 0.40]),
            ([20, 150, 320], [0.8, 0.15, 0.08], 0.260, [0.75]),
        ]
        for (ai, c) in aggCases.enumerated() {
            for sp in c.spacings {
                for sr in [44100.0, 48000.0] {
                    let ids = c.lat.indices.map { "a\($0)" }
                    var plan = CalibrationPlan(id: UUID(), slotIDs: ids, slotNames: ids)
                    plan.reps = 2; plan.spacing = sp; plan.chirpDuration = 0.08; plan.preroll = 0.25
                    let total = Int((plan.preroll + Double(ids.count * plan.reps) * sp + 0.95) * sr)
                    var rec = noise(total, 0.01, seed: 5151 + UInt32(ai))
                    let chirp = Chirp.forPlan(plan, sampleRate: sr)
                    for r in 0..<plan.reps {
                        for k in ids.indices {
                            let t = plan.preroll + c.t0 + Double(r * ids.count + k) * sp + c.lat[k] / 1000
                            addFrac(&rec, chirp, at: t, sr: sr, gain: c.gain[k])
                            addFrac(&rec, chirp, at: t + 0.007, sr: sr, gain: c.gain[k] * 0.8)
                        }
                    }
                    let minLat = c.lat.min()!
                    do {
                        let off = try CalibrationAnalyzer.quickTimingOffsets(recording: rec, sampleRate: sr, plan: plan)
                        let errs = ids.indices.map { abs((off[ids[$0]] ?? 9999) - (c.lat[$0] - minLat)) }
                        let pass = errs.allSatisfy { $0 < 1.0 }
                        if !pass { failures += 1 }
                        print(String(format: "quick agg %d (t0=+%.0fms sp=%.2f) sr %.0f: %@ (true %@)  %@", ai, c.t0 * 1000, sp, sr,
                                     ids.map { String(format: "%.1f", off[$0] ?? -1) }.joined(separator: "/"),
                                     c.lat.map { String(format: "%.0f", $0 - minLat) }.joined(separator: "/"), pass ? "OK" : "FAIL"))
                    } catch {
                        print("quick agg \(ai) error: \(error)  FAIL"); failures += 1
                    }
                }
            }
        }
        // Missing-speaker guard: silent slot 2 must throw CalibrationError.speakersNotHeard instead of returning partial offsets.
        do {
            let sr = 48000.0
            let ids = ["m", "j", "s"]
            var plan = CalibrationPlan(id: UUID(), slotIDs: ids, slotNames: ["Mac", "JBL", "Spark"])
            plan.reps = 2; plan.spacing = 0.75; plan.chirpDuration = 0.08; plan.preroll = 0.25
            let total = Int((plan.preroll + Double(ids.count * plan.reps) * plan.spacing + 0.90) * sr)
            var rec = noise(total, 0.01, seed: 6161)
            let chirp = Chirp.forPlan(plan, sampleRate: sr)
            for r in 0..<plan.reps {
                for k in 0..<2 {
                    let t = plan.preroll + 0.20 + Double(r * ids.count + k) * plan.spacing + (k == 0 ? 0.028 : 0.137)
                    addFrac(&rec, chirp, at: t, sr: sr, gain: k == 0 ? 0.8 : 0.2)
                }
            }
            var threwMissing = false
            do {
                _ = try CalibrationAnalyzer.quickTimingOffsets(recording: rec, sampleRate: sr, plan: plan)
            } catch CalibrationError.speakersNotHeard(let names) {
                threwMissing = names == ["Spark"]
            } catch {}
            if !threwMissing { failures += 1 }
            print("quick missing-speaker guard: \(threwMissing ? "OK" : "FAIL")")
        }
        // Preroll-transient regression: loud single false chirp before MacBook's real first chirp must not hijack anchor.
        do {
            let sr = 44100.0
            let ids = ["m", "j", "s"]
            var plan = CalibrationPlan(id: UUID(), slotIDs: ids, slotNames: ["Mac", "JBL", "Spark"])
            plan.reps = 2; plan.spacing = 0.75; plan.chirpDuration = 0.08; plan.preroll = 0.65
            let latMs = [0.0, 142.0, 181.0]
            let t0 = 0.20
            let total = Int((plan.preroll + t0 + Double(ids.count * plan.reps) * plan.spacing + 0.90) * sr)
            var rec = noise(total, 0.008, seed: 7272)
            let chirp = Chirp.forPlan(plan, sampleRate: sr)
            addFrac(&rec, chirp, at: 0.55, sr: sr, gain: 0.95)
            for r in 0..<plan.reps {
                for k in 0..<ids.count {
                    let t = plan.preroll + t0 + Double(r * ids.count + k) * plan.spacing + latMs[k] / 1000.0
                    addFrac(&rec, chirp, at: t, sr: sr, gain: k == 0 ? 0.75 : 0.25)
                }
            }
            var pass = false
            do {
                let off = try CalibrationAnalyzer.quickTimingOffsets(recording: rec, sampleRate: sr, plan: plan)
                let errs = ids.indices.map { abs((off[ids[$0]] ?? 9999) - latMs[$0]) }
                pass = errs.allSatisfy { $0 < 1.0 }
                print(String(format: "quick preroll-transient: %@ (true 0.0/142.0/181.0)  %@",
                             ids.map { String(format: "%.1f", off[$0] ?? -1) }.joined(separator: "/"),
                             pass ? "OK" : "FAIL"))
            } catch {
                print("quick preroll-transient: THREW \(error)  FAIL")
            }
            if !pass { failures += 1 }
        }
        return failures
    }

    // MARK: Drifting / wrapping Bluetooth speaker with sweeps

    /// The reviewer's scenarios: Spark's clock slow by 3–3.5 ms/s (also stretching its audio), its
    /// delay wrapping back every 25/40/80 ms (or never), at a very low level. Drift must be signed and
    /// right, the Spark heard, its delay averaged, and every level on one scale.
    static func driftWrapTest() -> Int {
        var failures = 0
        for sr in [44100.0, 48000.0] {
            for (ci, (rate, wrap, g)) in [(3.0, 25.0, Float(0.0012)), (3.5, 40.0, Float(0.0012)), (3.5, 80.0, Float(0.01)),
                                          (3.0, 1000.0, Float(0.0012)), (2.2, 18.0, Float(0.02)),
                                          (3.0, 30.0, Float(0.01))].enumerated() {   // last: wraps mid-sweep
                var plan = CalibrationPlan(id: UUID(), slotIDs: ["m", "j", "s"], slotNames: ["Mac", "JBL", "Spark"])
                plan.sweepDuration = 1.5
                let ch = Chirp.forPlan(plan, sampleRate: sr)
                let chS = CalibrationAnalyzer.resampleCubic(ch, scale: 1 / (1 + rate / 1000))
                let sw = Chirp.makeLog(sampleRate: sr, duration: 1.5, f0: ToneMatch.sweepF0, f1: ToneMatch.sweepF1)
                let swS = CalibrationAnalyzer.resampleCubic(sw, scale: 1 / (1 + rate / 1000))
                var rec = noise(Int(plan.recordDuration * sr), 0.02, seed: 99 + UInt32(ci))
                let lat = [20.0, 140.0, 160.0], gs: [Float] = [0.5, 0.05, g]
                func sparkLat(_ t: Double) -> Double { 160 + (rate * t).truncatingRemainder(dividingBy: wrap) }
                var sparkTimes: [Double] = []
                for r in 0..<plan.reps {
                    for k in 0..<3 {
                        let t = Double(r * 3 + k) * plan.spacing
                        if k == 2 { sparkTimes.append(t) }
                        addFrac(&rec, k == 2 ? chS : ch, at: plan.preroll + t + (k == 2 ? sparkLat(t) : lat[k]) / 1000, sr: sr, gain: gs[k])
                    }
                }
                for k in 0..<3 {
                    let t = plan.sweepStart(k)
                    guard k == 2 else {
                        addFrac(&rec, sw, at: plan.preroll + t + lat[k] / 1000, sr: sr, gain: gs[k]); continue
                    }
                    // The Spark's buffer may wrap while its sweep plays: the rest of the sweep jumps earlier.
                    let start = plan.preroll + t + sparkLat(t) / 1000
                    var split = swS.count
                    for i in Swift.stride(from: 0, to: swS.count, by: 32) where sparkLat(t + Double(i) / sr) < sparkLat(t) - 1 { split = i; break }
                    addFrac(&rec, Array(swS[0..<split]), at: start, sr: sr, gain: gs[k])
                    if split < swS.count {
                        let ts = t + Double(split) / sr
                        addFrac(&rec, Array(swS[split...]), at: plan.preroll + ts + sparkLat(ts) / 1000, sr: sr, gain: gs[k])
                    }
                }
                guard let d = try? CalibrationAnalyzer.analyzeFull(recording: rec, sampleRate: sr, plan: plan) else {
                    print("drift case \(ci) sr \(Int(sr)): analysis failed  FAIL"); failures += 1; continue
                }
                let ms = d.result.measurements
                let expOff = sparkTimes.map(sparkLat).reduce(0, +) / Double(sparkTimes.count) - 20
                let s = ms[2]
                let lvlS = s.levelDB - 20 * log10(Double(g) / 0.5)
                let lvlJ = ms[1].levelDB - 20 * log10(0.05 / 0.5)
                // Every response is windowed: the flat Spark must read flat through the midrange even when its
                // sweep can't be deconvolved (the fallback used to be the raw, reverb-inflated spectrum).
                var shapeErr = 0.0
                if let r = s.responseDB, let nrm = ToneMatch.normalized(r) {
                    for (b, f) in ToneMatch.analysisBands.enumerated() where f >= 300 && f <= 3200 {
                        if let v = nrm[b] { shapeErr = max(shapeErr, abs(v)) }
                    }
                } else { shapeErr = 99 }
                let midWrap = wrap == 30.0
                let pass = ms.allSatisfy(\.ok) && abs((s.driftMsPerSec ?? 0) - rate) < 0.35 && abs(s.offsetMs - expOff) < 1.5
                    && abs(lvlS) < 1.5 && abs(lvlJ) < 1.0 && ms[0].driftMsPerSec == nil && ms[1].driftMsPerSec == nil
                    && (g < 0.005 || shapeErr < 2.0) && (!midWrap || d.impulses[2]?.valid == false)
                if !pass { failures += 1 }
                print(String(format: "drift %.1f ms/s wrap %.0f g %.4f sr %.0f: Spark ok %@ drift %+.2f, offset %.1f (exp %.1f), jitter %.1f, level err %+.1f dB (JBL %+.1f), mid shape ±%.1f dB, sweep IR %@  %@",
                             rate, wrap, g, sr, s.ok ? "yes" : "no", s.driftMsPerSec ?? 0, s.offsetMs, expOff, s.jitterMs, lvlS, lvlJ, shapeErr,
                             (d.impulses[2]?.valid ?? false) ? "valid" : "fallback", pass ? "OK" : "FAIL"))
            }
        }
        return failures
    }

    // MARK: Passive-radiator bass

    /// A speaker whose bass rings and peaks late (passive radiator tuned at 60 Hz) must still
    /// deconvolve as one coherent impulse (not be mistaken for a mid-sweep Bluetooth wrap).
    static func passiveRadiatorTest() -> Int {
        var failures = 0
        for sr in [44100.0, 48000.0] {
            let q1 = 0.5411961, q2 = 1.3065630
            let eqs: [[[Double]]] = [
                [highPass(120, sr)],
                [highPassQ(55, q1, sr), highPassQ(55, q2, sr), ToneMatch.peaking(freq: 62, gainDB: 9, sampleRate: sr, q: 4),
                 ToneMatch.peaking(freq: 110, gainDB: 4, sampleRate: sr, q: 2)],
            ]
            var plan = CalibrationPlan(id: UUID(), slotIDs: ["mac", "pr"], slotNames: ["MacBook", "PR speaker"])
            plan.sweepDuration = 1.5
            var rec = noise(Int(plan.recordDuration * sr), 0.002, seed: 31)
            let chirp = Chirp.forPlan(plan, sampleRate: sr)
            let sweep = Chirp.makeLog(sampleRate: sr, duration: 1.5, f0: ToneMatch.sweepF0, f1: ToneMatch.sweepF1)
            for k in 0..<2 {
                var events: [(Double, [Float])] = (0..<plan.reps).map { (Double($0 * 2 + k) * plan.spacing, chirp) }
                events.append((plan.sweepStart(k), sweep))
                for (t0, sig) in events {
                    let y = filter(sig + [Float](repeating: 0, count: Int(0.3 * sr)), eqs[k])
                    addFrac(&rec, y, at: plan.preroll + 0.03 + t0 + [0.03, 0.17][k], sr: sr, gain: [0.4, 0.2][k])
                }
            }
            guard let d = try? CalibrationAnalyzer.analyzeFull(recording: rec, sampleRate: sr, plan: plan) else {
                print("passive radiator: analysis failed  FAIL"); failures += 1; continue
            }
            let ok = d.impulses[1]?.valid == true && d.fineResponsesDB[1] != nil
            if !ok { failures += 1 }
            print(String(format: "passive radiator sr %.0f: impulse %@ (crest %.1f)  %@", sr,
                         d.impulses[1]?.valid == true ? "valid" : "invalid", d.impulses[1]?.crestFactor ?? 0, ok ? "OK" : "FAIL"))
        }
        return failures
    }

    static func highPassQ(_ f: Double, _ q: Double, _ sr: Double) -> [Double] {
        let w0 = 2 * Double.pi * f / sr, cs = cos(w0), alpha = sin(w0) / (2 * q)
        let a0 = 1 + alpha
        return [(1 + cs) / 2 / a0, -(1 + cs) / a0, (1 + cs) / 2 / a0, -2 * cs / a0, (1 - alpha) / a0]
    }

    // MARK: Level matching

    static func levelMatchTest() -> Int {
        var failures = 0
        func check(_ ok: Bool, _ msg: String) { print((ok ? "OK    " : "FAIL  ") + msg); if !ok { failures += 1 } }
        func m(_ id: String, _ lvl: Double, ok: Bool = true) -> SlotMeasurement {
            var s = SlotMeasurement(id: id, name: id, offsetMs: 0, levelDB: lvl, snrDB: 30, jitterMs: 0, ok: ok)
            s.responseDB = ToneMatch.analysisBands.map { _ in lvl }
            return s
        }
        let g = ToneMatch.levelMatchGains([m("a", 0), m("b", -6), m("c", -3), m("x", -40, ok: false)])
        check(g["a"] == -6 && g["b"] == 0 && g["c"] == -3 && g["x"] == nil,
              "levels: matched to the quietest usable speaker (a \(g["a"] ?? 99), b \(g["b"] ?? 99), c \(g["c"] ?? 99))")
        let wide16 = ToneMatch.levelMatchGains([m("a", 0), m("b", -16.8)])
        check(wide16["a"] == -16.8 && wide16["b"] == 0,
              "levels: −16.8 dB gap preserved without −14 dB clamp (a \(wide16["a"] ?? 99))")
        let far = ToneMatch.levelMatchGains([m("a", 0), m("b", -30)])
        check(far["a"] == -24 && far["b"] == 0, "levels: clamped to −24 dB (a \(far["a"] ?? 99))")
        // bassSetup respects the widened -24 dB system matching floor across a 16 dB speaker gap (not clamped to -14).
        let loudR = ToneMatch.analysisBands.map { _ in 0.0 as Double? }
        let quietR = ToneMatch.analysisBands.map { _ in -16.0 as Double? }
        let bassR = ToneMatch.analysisBands.map { _ in -14.0 as Double? }
        let bassGap = ToneMatch.bassSetup([quietR, loudR, bassR], bassIndex: 2)
        // True system mid = -16 dB (vs old -14 dB clamp -> +4.0 dB), so boost(4) - (-14 - (-16)) = +2.0 dB.
        check(abs((bassGap?.levelDB ?? 99) - 2.0) <= 0.5,
              String(format: "levels: bassSetup tracks −16 dB quietest speaker (levelDB %+.1f dB, want +2.0)", bassGap?.levelDB ?? 99))
        // A +3 dB broad EQ boost on b around 1 kHz makes it louder after EQ: less turn-down for a.
        let eq = ToneMatch.levelMatchGains([m("a", 0), m("b", -6)], filters: ["b": [ParametricBand(freq: 1000, q: 0.7, gainDB: 3)]])
        check((eq["a"] ?? 0) > -5.2 && (eq["a"] ?? 0) < -3.8, String(format: "levels: post-EQ (a %.1f dB)", eq["a"] ?? 99))
        // Regression: two speakers with identical 500 Hz–2 kHz midrange where b has +5 dB more energy
        // in 120–450 Hz and 2.5–6 kHz must still get pulled down by broadband 120 Hz–6 kHz matching.
        let wideA = m("a", 0)
        var wideB = m("b", 0)
        wideB.responseDB = ToneMatch.analysisBands.map { f in
            (f >= 120 && f <= 450) || (f >= 2500 && f <= 6000) ? 5.0 : 0.0
        }
        let broadA = ToneMatch.kWeightedLevelDB(response: wideA.responseDB!)!
        let broadB = ToneMatch.kWeightedLevelDB(response: wideB.responseDB!)!
        wideB.levelDB = broadB - broadA
        let wideGains = ToneMatch.levelMatchGains([wideA, wideB])
        check((wideGains["b"] ?? 0) <= -2.5, String(format: "levels: broadband 120 Hz–6 kHz balances tilt (b %.1f dB)", wideGains["b"] ?? 99))
        let pairGains = ToneMatch.levelMatchGains([m("mac", 0), m("spark", 0)], stereoPairIDs: ["mac"])
        check(pairGains["mac"] == 0 && abs((pairGains["spark"] ?? 99) + 2.0) < 0.05,
              String(format: "levels: narrow stereo-pair coherence bias trims mono rear (mac=%.1f, spark=%.1f dB)",
                     pairGains["mac"] ?? 99, pairGains["spark"] ?? 99))

        // Early-reflection SPL window regression: B has equal direct impulse + realistic early cabinet/wall
        // reflections (+4 ms 0.7x, +11 ms 0.55x, +22 ms 0.4x -> ~+4.2 dB extra early acoustic energy).
        // 50 ms early-integration loudness must hear B >= +2.5 dB louder than A while FDW responseDB stays clean.
        do {
            let sr = 48000.0
            var plan = CalibrationPlan(id: UUID(), slotIDs: ["dry", "early"], slotNames: ["Dry", "EarlyRefl"])
            plan.reps = 3
            plan.spacing = 0.85
            plan.sweepDuration = 1.0
            plan.warmSweep = true
            let total = Int(plan.recordDuration * sr)
            var rec = noise(total, 0.0005, seed: 505)
            let ch = Chirp.forPlan(plan, sampleRate: sr)
            let sw = Chirp.sweepForPlan(plan, sampleRate: sr, duration: plan.sweepDuration!)
            let refls: [(ms: Double, gain: Float)] = [(0, 1.0), (4, 0.7), (11, 0.55), (22, 0.4)]
            func addSig(_ sig: [Float], at t0: Double, scale: Float, refs: [(ms: Double, gain: Float)]) {
                for rf in refs {
                    let s0 = Int((t0 + rf.ms / 1000.0) * sr)
                    let g = scale * rf.gain
                    for (i, v) in sig.enumerated() where s0 + i >= 0 && s0 + i < total {
                        rec[s0 + i] += v * g
                    }
                }
            }
            for r in 0..<plan.reps {
                addSig(ch, at: plan.preroll + 0.03 + Double(r * 2 + 0) * plan.spacing, scale: 0.25, refs: [(0, 1.0)])
                addSig(ch, at: plan.preroll + 0.03 + Double(r * 2 + 1) * plan.spacing, scale: 0.25, refs: refls)
            }
            addSig(sw, at: plan.preroll + 0.03 + plan.sweepStart(0), scale: 0.25, refs: [(0, 1.0)])
            addSig(sw, at: plan.preroll + 0.03 + plan.sweepStart(1), scale: 0.25, refs: refls)
            if let full = try? CalibrationAnalyzer.analyzeFull(recording: rec, sampleRate: sr, plan: plan) {
                let dryM = full.result.measurements[0], earlyM = full.result.measurements[1]
                let diffDB = earlyM.levelDB - dryM.levelDB
                let absDiffDB = (earlyM.loudnessDB ?? -99) - (dryM.loudnessDB ?? -99)
                check(dryM.ok && earlyM.ok && diffDB >= 2.5 && abs(absDiffDB - diffDB) < 0.2,
                      String(format: "levels: 50 ms early-reflection SPL captures real room loudness (%+.1f dB, abs %+.1f dB)", diffDB, absDiffDB))
            } else {
                check(false, "levels: early-reflection analyzeFull failed")
            }
        }
        return failures
    }

    // MARK: Turn-around placement

    /// Synthetic "turn around once": phone 0.3 m in front of the chest, the user turning 360° at a
    /// varying rate over 20 s, heading noise ±5°, body shadow (3 dB at the side, 8 dB behind), room
    /// reflections, noise, and the last speaker's clock drifting 3 ms/s with one sawtooth wrap.
    static func turnAroundTest() -> Int {
        var failures = 0
        let layouts: [[(az: Double, dist: Double, gain: Float, lat: Double)]] = [
            [(0, 1.0, 0.5, 28), (-145, 2.4, 0.04, 144), (115, 2.2, 0.08, 190)],   // MacBook, JBL rear-left, Spark rear-right
            [(-30, 2.0, 0.3, 30), (30, 2.0, 0.05, 150), (180, 2.5, 0.08, 200)],
            [(-90, 1.8, 0.2, 20), (60, 2.2, 0.06, 140), (160, 2.6, 0.1, 210)],
            [(45, 2.0, 0.3, 25), (-120, 2.0, 0.06, 180)],
        ]
        for (li, layout) in layouts.enumerated() {
            for sr in [44100.0, 48000.0] {
                for turnTotal in (li == 0 && sr == 48000 ? [360.0, 180.0] : [360.0]) {
                    let ids = layout.indices.map { "t\($0)" }
                    let plan = CalibrationPlan.turnAround(slotIDs: ids, names: ids)
                    let (rec, heads) = synthTurn(plan: plan, layout: layout, sr: sr, turnTotal: turnTotal, seed: UInt32(li * 7 + 1))
                    do {
                        let fits = try CalibrationAnalyzer.turnAroundAnalysis(recording: rec, sampleRate: sr, plan: plan, headings: heads)
                        let cues = try CalibrationAnalyzer.turnAroundDirections(recording: rec, sampleRate: sr, plan: plan, headings: heads)
                        for (k, f) in fits.enumerated() {
                            let err = f.azimuthDeg.map { abs(Placement.normalize($0 - layout[k].az)) }
                            let pass = turnTotal < 270 ? (f.azimuthDeg == nil && cues[k].azimuthDeg == nil)
                                : (err ?? 999) < 20 && (f.confidence ?? 0) > 0.2 && cues[k].azimuthDeg == f.azimuthDeg
                            if !pass { failures += 1 }
                            print(String(format: "turn %.0f° layout %d sr %.0f speaker %d (true %+.0f°): %@ conf %.2f | timing %@ (%.2f ms, q %.2f) level %@ (%.1f dB, q %.2f) cover %.0f° chirps %d wraps %d  %@",
                                         turnTotal, li, sr, k, layout[k].az,
                                         f.azimuthDeg.map { String(format: "%+.1f°", $0) } ?? "nil", f.confidence ?? 0,
                                         f.timingAzimuthDeg.map { String(format: "%+.0f°", $0) } ?? "nil", f.timingSwingMs ?? 0, f.timingQuality,
                                         f.levelAzimuthDeg.map { String(format: "%+.0f°", $0) } ?? "nil", f.levelSwingDB ?? 0, f.levelQuality,
                                         f.coverageDeg, f.chirps, f.wraps, pass ? "OK" : "FAIL"))
                        }
                    } catch {
                        print("turn layout \(li) error: \(error)  FAIL"); failures += 1
                    }
                }
            }
        }
        return failures
    }

    /// Turn-around heading from the gyro (`Placement.turnStepDeg`): simulate a listener turning a full
    /// circle clockwise (with a partial turn back) while holding the phone flat, tilted, upright, or tilted
    /// past upright toward themselves, with pitch/roll wobble. The integrated turn must track the true turn.
    static func gyroTurnTest() -> Int {
        typealias M = [[Double]]
        func mul(_ a: M, _ b: M) -> M { (0..<3).map { i in (0..<3).map { j in (0..<3).reduce(0) { $0 + a[i][$1] * b[$1][j] } } } }
        func tr(_ a: M) -> M { (0..<3).map { i in (0..<3).map { j in a[j][i] } } }
        func mv(_ a: M, _ v: [Double]) -> [Double] { (0..<3).map { i in (0..<3).reduce(0) { $0 + a[i][$1] * v[$1] } } }
        func rx(_ t: Double) -> M { [[1, 0, 0], [0, cos(t), -sin(t)], [0, sin(t), cos(t)]] }
        func ry(_ t: Double) -> M { [[cos(t), 0, sin(t)], [0, 1, 0], [-sin(t), 0, cos(t)]] }
        func rz(_ t: Double) -> M { [[cos(t), -sin(t), 0], [sin(t), cos(t), 0], [0, 0, 1]] }
        let d2r = Double.pi / 180
        var failures = 0
        // World: x east, y north (the listener starts facing it), z up. Device->world attitude:
        // turn (clockwise = negative about up) x hold pitch alpha (0 flat screen-up, 90 upright facing the
        // listener, > 90 top edge tilted toward them) x roll.
        let dur = 20.0
        func trueTurnDeg(_ t: Double) -> Double { 360 * t / dur + 35 * sin(2 * .pi * t / 7) }   // includes turning back
        for alpha0 in [0.0, 45, 80, 90, 100, 120, 160] {
            func att(_ t: Double) -> M {
                let a = (alpha0 + 12 * sin(2 * .pi * 0.7 * t)) * d2r
                let g = 8 * sin(2 * .pi * 0.4 * t) * d2r
                return mul(rz(-trueTurnDeg(t) * d2r), mul(rx(a), ry(g)))
            }
            var turn = 0.0, worst = 0.0
            let dt = 1.0 / 30, h = 1e-5
            var t = 0.0
            while t < dur - 1e-9 {
                let r = att(t), d = mul(att(t + h), tr(att(t - h)))
                let wWorld = [(d[2][1] - d[1][2]) / (4 * h), (d[0][2] - d[2][0]) / (4 * h), (d[1][0] - d[0][1]) / (4 * h)]
                let wDev = mv(tr(r), wWorld)
                let gDev = mv(tr(r), [0, 0, -1])
                turn += Placement.turnStepDeg(rotationRate: (wDev[0], wDev[1], wDev[2]),
                                              gravity: (gDev[0], gDev[1], gDev[2]), dt: dt) ?? 0
                t += dt
                worst = max(worst, abs(turn - trueTurnDeg(t)))
            }
            // Roll while upright is a real yaw of the phone, so a few degrees of tracking error are physical.
            let want = trueTurnDeg(t)
            let ok = abs(turn - want) < 3 && worst < 12
            print(String(format: "%@ gyro turn, phone pitch %3.0f deg (+-12 wobble, 8 roll): total %+.1f deg (want %+.1f), worst tracking error %.1f deg",
                         ok ? "OK  " : "FAIL", alpha0, turn, want, worst))
            if !ok { failures += 1 }
        }
        return failures
    }

    static func synthTurn(plan: CalibrationPlan, layout: [(az: Double, dist: Double, gain: Float, lat: Double)],
                          sr: Double, turnTotal: Double, seed: UInt32) -> ([Float], [HeadingSample]) {
        let c = 343.0, radius = 0.3
        let total = Int(plan.recordDuration * sr)
        var rec = noise(total, 0.01, seed: seed)
        let chirp = Chirp.forPlan(plan, sampleRate: sr)
        let drifting = layout.count - 1, rate = 3.0, wrapAt = 11.0, wrapMs = 45.0
        let chirpD = CalibrationAnalyzer.resampleCubic(chirp, scale: 1 / (1 + rate / 1000))
        let tStart = 1.0, tEnd = 21.0
        func turn(_ t: Double) -> Double {
            if t <= tStart { return 0 }
            if t >= tEnd { return turnTotal }
            let u = (t - tStart) / (tEnd - tStart)
            return turnTotal * (u - 0.06 * sin(2 * Double.pi * u))   // speed varies 0.6×…1.4×
        }
        let t0 = plan.preroll + 0.04
        let n = layout.count
        for r in 0..<plan.reps {
            for (k, sp) in layout.enumerated() {
                let tEmit = t0 + Double(r * n + k) * plan.spacing
                var lat = sp.lat
                if k == drifting { lat += rate * (tEmit - t0) - (tEmit > wrapAt ? wrapMs : 0) }
                let tAt = tEmit + lat / 1000
                let phi = turn(tAt) * .pi / 180, th = sp.az * .pi / 180
                // x = right, y = front; azimuth clockwise from the front.
                let px = radius * sin(phi), py = radius * cos(phi)
                let sx = sp.dist * sin(th), sy = sp.dist * cos(th)
                let d = ((sx - px) * (sx - px) + (sy - py) * (sy - py)).squareRoot()
                let u = (1 - cos(th - phi)) / 2
                let shadowDB = 4 * u + 4 * u * u                  // 0 facing, 3 dB at the side, 8 dB behind
                let g = sp.gain * Float(sp.dist / d) * Float(pow(10, -shadowDB / 20))
                let arrive = tAt + d / c
                let sig = k == drifting ? chirpD : chirp
                addFrac(&rec, sig, at: arrive, sr: sr, gain: g)
                addFrac(&rec, sig, at: arrive + 0.0045, sr: sr, gain: sp.gain * 0.45)   // desk/wall reflections
                addFrac(&rec, sig, at: arrive + 0.0093, sr: sr, gain: sp.gain * 0.3)
            }
        }
        var heads: [HeadingSample] = []
        var s = seed &* 31 &+ 7
        var t = 0.0
        while t < plan.recordDuration {
            s = s &* 1664525 &+ 1013904223
            let jitter = (Double(s >> 8) / Double(1 << 24) - 0.5) * 10   // ±5°
            heads.append(HeadingSample(t: t, turnDeg: turn(t) + jitter))
            t += 1.0 / 30
        }
        return (rec, heads)
    }

    // MARK: Tone matching

    /// RBJ high-pass (Butterworth) biquad: [b0, b1, b2, a1, a2].
    static func highPass(_ f: Double, _ sr: Double) -> [Double] {
        let w0 = 2 * Double.pi * f / sr, cs = cos(w0), alpha = sin(w0) / (2 * 0.7071)
        let a0 = 1 + alpha
        return [(1 + cs) / 2 / a0, -(1 + cs) / a0, (1 + cs) / 2 / a0, -2 * cs / a0, (1 - alpha) / a0]
    }

    static func filter(_ x: [Float], _ cs: [[Double]]) -> [Float] {
        var y = x.map(Double.init)
        for c in cs {
            var z1 = 0.0, z2 = 0.0
            for i in y.indices {
                let v = y[i], o = c[0] * v + z1
                z1 = c[1] * v - c[3] * o + z2
                z2 = c[2] * v - c[4] * o
                y[i] = o
            }
        }
        return y.map(Float.init)
    }

    static func magDB(_ cs: [[Double]], _ f: Double, _ sr: Double) -> Double {
        let w = 2 * Double.pi * f / sr
        return cs.reduce(0) { t, c in
            let nr = c[0] + c[1] * cos(w) + c[2] * cos(2 * w), ni = -(c[1] * sin(w) + c[2] * sin(2 * w))
            let dr = 1 + c[3] * cos(w) + c[4] * cos(2 * w), di = -(c[3] * sin(w) + c[4] * sin(2 * w))
            return t + 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di))
        }
    }

    /// Three speakers with different sounds play chirps then sweeps; the analyzer must recover each
    /// one's response shape, the corrections must make them alike, and the bass setup must be sane.
    static func toneTest() -> Int {
        var failures = 0
        func check(_ ok: Bool, _ msg: String) { print((ok ? "OK    " : "FAIL  ") + msg); if !ok { failures += 1 } }
        let sr = 48000.0
        // MacBook: little bass (HP 120 Hz). JBL: HP 110 Hz + boomy 200 Hz bump + dull top.
        // Spark: full bass (HP 45 Hz) + a 3 kHz dip.
        let speakers: [(name: String, lat: Double, gain: Float, eq: [[Double]])] = [
            ("MacBook", 28, 0.5, [highPass(120, sr)]),
            ("JBL", 144, 0.08, [highPass(110, sr), ToneMatch.peaking(freq: 200, gainDB: 6, sampleRate: sr),
                                ToneMatch.peaking(freq: 8000, gainDB: -6, sampleRate: sr)]),
            ("Spark", 190, 0.15, [highPass(45, sr), ToneMatch.peaking(freq: 3000, gainDB: -6, sampleRate: sr)]),
        ]
        var plan = CalibrationPlan(id: UUID(), slotIDs: speakers.map(\.name), slotNames: speakers.map(\.name))
        plan.sweepDuration = 1.5
        let total = Int(plan.recordDuration * sr)
        var rec = [Float](repeating: 0, count: total)
        var seed: UInt32 = 999
        for i in 0..<total {
            seed = seed &* 1664525 &+ 1013904223
            rec[i] = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.002
        }
        let chirp = Chirp.forPlan(plan, sampleRate: sr)
        let sweep = Chirp.makeLog(sampleRate: sr, duration: plan.sweepDuration!, f0: ToneMatch.sweepF0, f1: ToneMatch.sweepF1)
        let net = 0.031
        for (k, sp) in speakers.enumerated() {
            var events: [(Double, [Float])] = []
            for r in 0..<plan.reps { events.append((Double(r * speakers.count + k) * plan.spacing, chirp)) }
            events.append((plan.sweepStart(k), sweep))
            for (t0, sig) in events {
                let y = filter(sig + [Float](repeating: 0, count: Int(0.05 * sr)), sp.eq)
                let start = Int((plan.preroll + net + t0 + sp.lat / 1000) * sr)
                for (i, v) in y.enumerated() where start + i < total { rec[start + i] += v * sp.gain }
            }
        }
        guard let full = try? CalibrationAnalyzer.analyzeFull(recording: rec, sampleRate: sr, plan: plan) else {
            check(false, "tone: analysis failed"); return failures
        }
        let res = full.result
        // Levels: one estimator, matching the true K-weighted 500 Hz–2 kHz level of gain × filter shape.
        let trueLvl = speakers.map { sp in
            ToneMatch.kWeightedLevelDB(response: ToneMatch.analysisBands.map { Optional(20 * log10(Double(sp.gain)) + magDB(sp.eq, $0, sr)) })!
        }
        for (k, m) in res.measurements.enumerated() {
            let e = m.levelDB - (trueLvl[k] - trueLvl.max()!)
            check(abs(e) < 1.0, String(format: "tone: %@ level %.1f dB (true %.1f)", m.name, m.levelDB, trueLvl[k] - trueLvl.max()!))
        }
        let bands = ToneMatch.analysisBands
        var measured: [[Double?]] = []
        for (k, m) in res.measurements.enumerated() {
            guard let r = m.responseDB, let n = ToneMatch.normalized(r) else {
                check(false, "tone: \(m.name) has no response"); measured.append([]); continue
            }
            measured.append(n)
            // Expected shape, normalised the same way.
            let exp = ToneMatch.normalized(bands.map { Optional(magDB(speakers[k].eq, $0, sr)) })!
            var worst = 0.0, have = 0, want = 0
            for b in bands.indices where bands[b] >= 63 && bands[b] <= 12500 {
                want += 1
                guard let v = n[b], let e = exp[b] else { continue }
                have += 1
                worst = max(worst, abs(v - e))
            }
            check(m.ok && worst < 1.5 && have * 10 >= want * 9,
                  String(format: "tone: %@ response measured within %.2f dB (%d/%d bands, 63 Hz–12.5 kHz)", m.name, worst, have, want))
        }
        // Corrections: after EQ, the speakers should be much more alike where they all play.
        let corr = ToneMatch.corrections(res.measurements.map(\.responseDB), bassIndex: nil, crossoverHz: nil)
        func spread(_ withEQ: Bool) -> Double {
            var tot = 0.0, cnt = 0
            for b in bands.indices where bands[b] >= 250 && bands[b] <= 8000 {
                let v = measured.indices.compactMap { k -> Double? in
                    guard let x = measured[k][b] else { return nil }
                    return x + (withEQ ? ToneMatch.responseDB(gains: corr[k] ?? [], at: bands[b], sampleRate: sr) : 0)
                }
                guard v.count == measured.count else { continue }
                let m = v.reduce(0, +) / Double(v.count)
                tot += v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(v.count)
                cnt += 1
            }
            return (tot / Double(max(cnt, 1))).squareRoot()
        }
        let before = spread(false), after = spread(true)
        check(after < before * 0.5, String(format: "tone: speakers' difference 250 Hz–8 kHz %.2f dB → %.2f dB after matching", before, after))
        let allGains = corr.compactMap { $0 }.flatMap { $0 }
        check(!allGains.isEmpty && allGains.allSatisfy { $0 >= ToneMatch.maxCut - 3 && $0 <= ToneMatch.maxBoost + 2 },
              "tone: corrections stay within limits")
        // The MacBook and JBL can't play 63 Hz: no boost there.
        for k in 0..<2 {
            check((corr[k]?[0] ?? 0) <= 0.5, String(format: "tone: no deep-bass boost on the %@ (%+.1f dB at 63 Hz)", speakers[k].name, corr[k]?[0] ?? 0))
        }
        // The JBL's 200 Hz boom gets cut.
        let jblBoom = min(corr[1]?[1] ?? 0, corr[1]?[2] ?? 0)
        check(jblBoom <= -2, String(format: "tone: the JBL's boom is cut (%+.1f dB at 125/250 Hz)", jblBoom))
        // With the Spark playing the bass below 110 Hz, the others get no correction down there.
        let withBass = ToneMatch.corrections(res.measurements.map(\.responseDB), bassIndex: 2, crossoverHz: 110)
        for k in 0..<2 {
            check(abs(withBass[k]?[0] ?? 1) < 0.6, String(format: "tone: %@ untouched below the crossover (%+.1f dB at 63 Hz)", speakers[k].name, withBass[k]?[0] ?? 0))
        }
        // Bass setup with the Spark as the bass speaker: its sub-crossover output = system mid level + 4 dB.
        if let b = ToneMatch.bassSetup(res.measurements.map(\.responseDB), bassIndex: 2) {
            let lowB = ToneMatch.analysisBands.filter { $0 >= 40 && $0 <= b.crossoverHz * 0.8 }
            let low = 10 * log10(lowB.map { pow(10, (20 * log10(Double(speakers[2].gain)) + magDB(speakers[2].eq, $0, sr)) / 10) }.reduce(0, +) / Double(lowB.count))
            let sysMid = max(trueLvl.min()!, trueLvl.max()! + ToneMatch.maxLevelMatchCutDB)
            let expected = max(-6, min(12, ToneMatch.defaultBassBoostDB - (low - sysMid)))
            check(b.crossoverHz >= 90 && b.crossoverHz <= 170 && abs(b.levelDB - expected) <= 1.0,
                  String(format: "tone: bass setup %.0f Hz crossover, %+.1f dB bass level (expected %+.1f)", b.crossoverHz, b.levelDB, expected))
            let more = ToneMatch.bassSetup(res.measurements.map(\.responseDB), bassIndex: 2, boostDB: 8)!
            check(abs(more.levelDB - b.levelDB - 4) <= 0.5 || more.levelDB == 12, "tone: bass boost parameter (+8 dB → \(more.levelDB) dB)")
            let capped = ToneMatch.bassSetup(res.measurements.map(\.responseDB), bassIndex: 2, maxCrossoverHz: 80.0)!
            check(capped.crossoverHz <= 80.0, String(format: "tone: off-center bass maxCrossoverHz cap (%.0f Hz <= 80)", capped.crossoverHz))
        } else {
            check(false, "tone: no bass setup")
        }
        // Room EQ on the 1/12-octave FDW responses; the whole cascade stays inside its limits.
        let peqFine = ToneMatch.parametricCorrections(responses: res.measurements.map(\.responseDB),
                                                      fineResponses: full.fineResponsesDB, thdBassPct: full.thdBassPct,
                                                      thdByBand: full.thdByBand, sampleRate: sr)
        var worstFine = -99.0
        for f in peqFine.compactMap({ $0 }) {
            worstFine = max(worstFine, ToneMatch.cascadeExcess(f, boost: true, sampleRate: sr),
                            ToneMatch.cascadeExcess(f, boost: false, sampleRate: sr))
        }
        let jblFine = peqFine[1] ?? []
        let boomCut = ToneMatch.checkGrid.filter { $0 >= 150 && $0 <= 260 }.map { ToneMatch.responseDB(filters: jblFine, at: $0, sampleRate: sr) }.min() ?? 0
        check(peqFine.allSatisfy { $0 != nil } && worstFine <= 0.05 && boomCut <= -2,
              String(format: "peq (fine): fitted on 1/12 oct, cascade within limits (worst %+.2f dB), JBL boom cut %+.1f dB", worstFine, boomCut))

        // Anti-honk spacing & cumulative boost cap: even on a broad -10 dB dip, broad filters (>= 300 Hz)
        // stay >= 0.55 octaves apart and combined cascade boost across 300-16000 Hz never exceeds +4.6 dB.
        let fine: [Double] = (0..<60).map { 40.0 * pow(16000.0 / 40.0, Double($0) / 59.0) }
        let deepDipResp: [Double?] = fine.map { f in
            guard f >= 80 && f <= 16000 else { return 0.0 }
            let d = log2(f / 1200.0)
            return -10.0 * exp(-d * d / (2.0 * 0.65 * 0.65))
        }
        let dipEq = (ToneMatch.parametricCorrections(
            responses: [deepDipResp], target: .flat, bands: fine, sampleRate: sr
        ).first ?? nil) ?? []
        let broadEq = dipEq.filter { $0.freq >= 300.0 }.sorted { $0.freq < $1.freq }
        var minOctSep = 99.0
        if broadEq.count >= 2 {
            for i in 1..<broadEq.count {
                minOctSep = min(minOctSep, log2(broadEq[i].freq / broadEq[i - 1].freq))
            }
        }
        let maxCascadeBoost = ToneMatch.checkGrid.filter { $0 >= 300.0 && $0 <= 16000.0 }
            .map { ToneMatch.responseDB(filters: dipEq, at: $0, sampleRate: sr) }
            .max() ?? 0.0
        check(minOctSep >= 0.549 && maxCascadeBoost <= 4.6,
              String(format: "peq: anti-honk minOctSep=%.2f (>=0.55), maxCascadeBoost=%+.2f dB (<=+4.6 dB)",
                     minOctSep > 50 ? 9.99 : minOctSep, maxCascadeBoost))

        // Hard limits enforced on the whole cascade (overlapping boosts / cuts get scaled down).
        let stacked = ToneMatch.enforceCascadeCaps([ParametricBand(freq: 700, q: 1, gainDB: 4), ParametricBand(freq: 1000, q: 1, gainDB: 4),
                                                    ParametricBand(freq: 1400, q: 1, gainDB: 4), ParametricBand(freq: 100, q: 2, gainDB: -12),
                                                    ParametricBand(freq: 125, q: 2, gainDB: -12)], sampleRate: sr)
        let stackedMax = ToneMatch.checkGrid.map { ToneMatch.responseDB(filters: stacked, at: $0, sampleRate: sr) }.max() ?? 0
        let stackedMin = ToneMatch.checkGrid.map { ToneMatch.responseDB(filters: stacked, at: $0, sampleRate: sr) }.min() ?? 0
        check(stackedMax <= ToneMatch.cascadeMaxBoostHigh + 0.01 && stackedMin >= ToneMatch.cascadeMaxCutModal - 0.01
                && stackedMax > ToneMatch.cascadeMaxBoostHigh - 1,
              String(format: "peq: stacked filters scaled into limits (max %+.2f dB, min %+.2f dB)", stackedMax, stackedMin))

        // Midrange headroom guard (M1): broad -6 dB dip confined to 600–1600 Hz must not boost > +1.5 dB K-weighted in 500–2k.
        let midDip: [Double?] = fine.map { f in (f >= 600 && f <= 1600) ? -6.0 : 0.0 }
        let midEq = (ToneMatch.parametricCorrections(
            responses: [midDip], target: .flat, bands: fine, sampleRate: sr
        ).first ?? nil) ?? []
        let flatCheck = [Double?](repeating: 0.0, count: ToneMatch.analysisBands.count)
        let midShift500_2k = ToneMatch.kWeightedLevelDB(
            response: flatCheck, filters: midEq, bands: ToneMatch.analysisBands, sampleRate: sr,
            minFreq: 500.0, maxFreq: 2000.0
        ) ?? 0
        check(midShift500_2k <= 1.55, String(format: "peq: 500–2k headroom guard capped mid boost (%+.2f dB <= +1.5)", midShift500_2k))

        // Crossover phase & polarity optimization (Idea #1): extract valid lowComplex bins and fix 180° inversion + delay.
        let validCxBins = full.lowComplexResponses.compactMap { $0 }.map { $0.compactMap { $0 }.count }.min() ?? 0
        let unitMains = ToneMatch.lowPhaseBands.map { _ in Optional(ComplexBin(re: 1.0, im: 0.0)) }
        let invertedBass = ToneMatch.lowPhaseBands.map { _ in Optional(ComplexBin(re: -1.0, im: 0.0)) }
        let invOpt = ToneMatch.optimizeBassPhase(complexResponses: [unitMains, invertedBass], bassIndex: 1, crossoverHz: 80.0)
        // Bass arriving 3.5 ms early relative to mains: exp(+j 2π f * 0.0035) needs positive delayMs (+3.5 ms) to realign.
        let earlyBass = ToneMatch.lowPhaseBands.map { f -> ComplexBin? in
            let ph = 2.0 * Double.pi * f * 0.0035
            return ComplexBin(re: cos(ph), im: sin(ph))
        }
        let delayOpt = ToneMatch.optimizeBassPhase(complexResponses: [unitMains, earlyBass], bassIndex: 1, crossoverHz: 80.0)
        check(validCxBins >= 10 && invOpt?.invertPolarity == true && abs(invOpt?.delayMs ?? 9) <= 0.5
                && delayOpt?.invertPolarity == false && abs((delayOpt?.delayMs ?? 0) - 3.5) <= 0.75,
              String(format: "bass phase opt: lowComplex=%d bins, inv=%@ (%+.2f ms), delay=%+.2f ms (want +3.5)",
                     validCxBins, invOpt?.invertPolarity == true ? "yes" : "no", invOpt?.delayMs ?? 99, delayOpt?.delayMs ?? 99))

        // Hard limits: a comb of deep narrow dips and peaks everywhere must still give a cascade inside
        // the limits on the 1/24-octave grid, and no broadband loudness boost.
        let combResp: [Double?] = fine.map { f in 9 * sin(log2(f / 40) * 2 * .pi / 0.7) }
        for target in [TargetCurve.flat, .harman] {
            let eq = (ToneMatch.parametricCorrections(responses: [combResp], target: target, bands: fine, sampleRate: sr).first ?? nil) ?? []
            let over = max(ToneMatch.cascadeExcess(eq, boost: true, sampleRate: sr), ToneMatch.cascadeExcess(eq, boost: false, sampleRate: sr))
            let net = ToneMatch.netLoudnessShiftDB(filters: eq, sampleRate: sr)
            check(over <= 0.05 && net <= 1.55,
                  String(format: "peq: hard cascade limits (%@): worst excess %+.2f dB, net loudness %+.2f dB, %d bands", target.rawValue, over, net, eq.count))
        }

        return failures
    }

    // MARK: Room EQ limits (critic review: nasal MacBook, thin rears)

    /// Synthetic responses shaped like the stored calibration the critics measured: the MacBook has a
    /// seat/desk comb notch near 1.1 kHz plus a broad 2–6 kHz rise (old EQ: +4 dB Q1.5 @1.1 kHz,
    /// −4 dB @2.2/5.3 kHz), the rear JBL has 125/250 Hz room peaks around a dip (old EQ: −11 dB Q6
    /// @250 Hz, Q5–6 "fill" boosts) and a dull top (old EQ: +4 dB @3.4 kHz).
    static func storedFilterTest() -> Int {
        var failures = 0
        func check(_ ok: Bool, _ msg: String) { print((ok ? "OK    " : "FAIL  ") + msg); if !ok { failures += 1 } }
        let sr = 48000.0
        let bands = ToneMatch.fineBands
        func g(_ f: Double, _ fc: Double, _ sigOct: Double, _ a: Double) -> Double { let d = log2(f / fc); return a * exp(-d * d / (2 * sigOct * sigOct)) }
        func hp(_ f: Double, _ fc: Double) -> Double { -10 * log10(1 + pow(fc / f, 4)) }
        let mac: [Double?] = bands.map { f in hp(f, 160) + g(f, 1100, 0.12, -6) + g(f, 3400, 0.75, 5.5) }
        let jbl: [Double?] = bands.map { f in hp(f, 95) + g(f, 125, 0.12, 13) + g(f, 250, 0.1, 12) + g(f, 180, 0.05, -4) + g(f, 3400, 0.6, -7) }
        let spark: [Double?] = bands.map { f in hp(f, 50) + g(f, 165, 0.1, 8) + g(f, 65, 0.08, 7) }
        let eq = ToneMatch.parametricCorrections(responses: [mac, jbl, spark], bassIndex: 2, crossoverHz: 100,
                                                 target: .harman, frontIndices: [0], rearIndices: [1, 2],
                                                 bands: bands, sampleRate: sr)
        let macEQ = eq[0] ?? [], jblEQ = eq[1] ?? []
        func r(_ fs: [ParametricBand], _ f: Double) -> Double { ToneMatch.responseDB(filters: fs, at: f, sampleRate: sr) }
        let grid = ToneMatch.checkGrid

        // 1. Above Schroeder: boosts ≤ +2 dB at Q ≤ 1; the cascade never boosts more than +2.5 dB.
        let hiBoosts = eq.compactMap { $0 }.flatMap { $0 }.filter { $0.freq >= ToneMatch.schroederHz && $0.gainDB > 0 }
        let hiCascade = grid.filter { $0 >= ToneMatch.schroederHz }.map { r(macEQ, $0) }.max() ?? 0
        check(!macEQ.isEmpty && hiBoosts.allSatisfy { $0.gainDB <= 2.0 + 1e-9 && $0.q <= 1.0 + 1e-9 } && hiCascade <= 2.55,
              String(format: "room EQ: MacBook 1.1 kHz boost %+.1f dB (was +4 dB Q1.5), boosts ≥300 Hz ≤ +2 dB at Q ≤ 1, cascade max %+.1f dB", r(macEQ, 1100), hiCascade))
        // 2. Front speaker: treble cuts ≤ 3 dB (the presence range of every vocal).
        let frontTreble = grid.filter { $0 >= 2000 }.map { r(macEQ, $0) }.min() ?? 0
        check(frontTreble >= -3.1, String(format: "room EQ: MacBook cut ≥2 kHz %+.1f dB (≥ −3, was −4.3)", frontTreble))
        // 3. 150–300 Hz: cuts ≥ −6 dB at Q ≤ 3, no narrow (Q > 3) modal boosts anywhere.
        let all = eq.compactMap { $0 }.flatMap { $0 }
        let upperCuts = all.filter { $0.freq >= 150 && $0.freq < ToneMatch.schroederHz && $0.gainDB < 0 }
        let narrowBoosts = all.filter { $0.freq < ToneMatch.schroederHz && $0.gainDB > 0 && $0.q > 3.0 + 1e-9 }
        let jblLowMid = grid.filter { $0 >= 160 && $0 < ToneMatch.schroederHz }.map { r(jblEQ, $0) }.min() ?? 0
        check(upperCuts.allSatisfy { $0.gainDB >= -6.0 - 1e-9 && $0.q <= 3.0 + 1e-9 } && narrowBoosts.isEmpty && jblLowMid >= -6.6,
              String(format: "room EQ: JBL 160–300 Hz cascade min %+.1f dB (≥ −6.5, was −10.6), %d upper-modal cuts all ≥ −6 dB Q ≤ 3, %d Q>3 fills",
                     jblLowMid, upperCuts.count, narrowBoosts.count))
        // 4. Every cascade inside its (role-dependent) hard limits on the 1/24-octave grid.
        var worst = -99.0
        for (k, fs) in eq.enumerated() {
            guard let fs else { continue }
            worst = max(worst, ToneMatch.cascadeExcess(fs, boost: true, sampleRate: sr, frontTreble: k == 0),
                        ToneMatch.cascadeExcess(fs, boost: false, sampleRate: sr, frontTreble: k == 0))
        }
        check(worst <= 0.05, String(format: "room EQ: cascades within limits (worst %+.2f dB)", worst))

        // 5. Rears aim at the front's corrected treble: a dull front (can only gain +2 dB) and a flat
        // rear. Aiming the rear at Harman would leave cymbals ~3 dB brighter behind you.
        let dullFront: [Double?] = bands.map { f in hp(f, 150) + g(f, 4500, 0.7, -7) }
        let flatRear: [Double?] = bands.map { f in hp(f, 100) }
        func trebleGap(_ fs: [[ParametricBand]?]) -> Double {
            let a = ToneMatch.fitSmooth(ToneMatch.normalized(dullFront, bands: bands)!, bands: bands)
            let b = ToneMatch.fitSmooth(ToneMatch.normalized(flatRear, bands: bands)!, bands: bands)
            var w = 0.0
            for (i, f) in bands.enumerated() where f >= 2500 && f <= 8000 {
                w = max(w, abs((a[i]! + r(fs[0] ?? [], f)) - (b[i]! + r(fs[1] ?? [], f))))
            }
            return w
        }
        let harmanOnly = ToneMatch.parametricCorrections(responses: [dullFront, flatRear], target: .harman, bands: bands, sampleRate: sr)
        let matched = ToneMatch.parametricCorrections(responses: [dullFront, flatRear], target: .harman,
                                                      frontIndices: [0], rearIndices: [1], bands: bands, sampleRate: sr)
        let gapM = trebleGap(matched), gapH = trebleGap(harmanOnly)
        check(gapM <= 1.5 && gapM <= gapH - 1,
              String(format: "room EQ: rear treble follows the front (2.5–8 kHz gap %.1f dB, aiming at Harman: %.1f dB)", gapM, gapH))
        return failures
    }

    // MARK: Warm treble-tapered Room EQ sweep + faster calibration timing

    static func warmSweepTest() -> Int {
        var failures = 0
        func check(_ ok: Bool, _ msg: String) {
            if !ok { failures += 1 }
            print("warmSweep: \(msg)  \(ok ? "OK" : "FAIL")")
        }
        let sr = 48000.0
        var plan = CalibrationPlan(id: UUID(), slotIDs: ["mac", "jbl", "spark"], slotNames: ["MacBook", "JBL", "Spark"])
        plan.spacing = 0.90
        plan.reps = 4
        plan.sweepDuration = 1.15
        plan.warmSweep = true

        // 1. Played sweep has substantially lower upper-treble (> 6 kHz) energy than flat log sweep.
        let warmSw = Chirp.sweepForPlan(plan, sampleRate: sr, duration: plan.sweepDuration!)
        let flatSw = Chirp.makeLog(sampleRate: sr, duration: plan.sweepDuration!, f0: ToneMatch.sweepF0, f1: ToneMatch.sweepF1)
        func hfEnergy(_ x: [Float]) -> Double {
            let startIdx = Int(Double(x.count) * log(6000.0 / ToneMatch.sweepF0) / log(ToneMatch.sweepF1 / ToneMatch.sweepF0))
            return x[startIdx...].reduce(0.0) { $0 + Double($1 * $1) }
        }
        let hfDiffDB = 10 * log10(hfEnergy(warmSw) / max(1e-20, hfEnergy(flatSw)))
        check(hfDiffDB < -6.0, String(format: "sweep treble (>6 kHz) %+.1f dB softer than flat sweep (want < -6)", hfDiffDB))

        // 2. Full calibration analysis recovers timing (< 0.5 ms) and flat transfer response (< 0.5 dB, 63 Hz–12 kHz).
        let delaysMs: [(Double, Float)] = [(28, 0.8), (144, 0.08), (190, 0.15)]
        let total = Int(plan.recordDuration * sr)
        var rec = noise(total, 0.001, seed: 404)
        let chirp = Chirp.forPlan(plan, sampleRate: sr)
        let net = 0.025
        for (k, sp) in delaysMs.enumerated() {
            for r in 0..<plan.reps {
                let t0 = plan.preroll + net + Double(r * delaysMs.count + k) * plan.spacing + sp.0 / 1000.0
                let s0 = Int(t0 * sr)
                for (i, v) in chirp.enumerated() where s0 + i < total { rec[s0 + i] += v * sp.1 }
            }
            let st0 = plan.preroll + net + plan.sweepStart(k) + sp.0 / 1000.0
            let s0 = Int(st0 * sr)
            for (i, v) in warmSw.enumerated() where s0 + i < total { rec[s0 + i] += v * sp.1 }
        }
        guard let full = try? CalibrationAnalyzer.analyzeFull(recording: rec, sampleRate: sr, plan: plan) else {
            check(false, "analyzeFull failed on warmSweep plan"); return failures
        }
        let minLat = delaysMs.map(\.0).min()!
        let bands = ToneMatch.analysisBands
        for (k, m) in full.result.measurements.enumerated() {
            let errMs = abs(m.offsetMs - (delaysMs[k].0 - minLat))
            check(m.ok && errMs < 0.5, String(format: "%@ timing err %.2f ms (< 0.5 ms)", m.name, errMs))
            guard let norm = m.responseDB.flatMap({ ToneMatch.normalized($0) }) else {
                check(false, "\(m.name) missing responseDB"); continue
            }
            var maxRipple = 0.0
            for b in bands.indices where bands[b] >= 63 && bands[b] <= 12000 {
                if let v = norm[b] { maxRipple = max(maxRipple, abs(v)) }
            }
            check(maxRipple < 0.5, String(format: "%@ deconvolved response ripple ±%.2f dB (< 0.5 dB)", m.name, maxRipple))
        }
        return failures
    }

    // MARK: Pre-attenuation calibration compensation

    static func preAttenuationTest() -> Int {
        var failures = 0
        func check(_ ok: Bool, _ msg: String) {
            print((ok ? "OK    " : "FAIL  ") + "preAtten: " + msg)
            if !ok { failures += 1 }
        }

        func makeMeas(id: String, name: String, rawLvl: Double) -> SlotMeasurement {
            var m = SlotMeasurement(id: id, name: name, offsetMs: 0, levelDB: rawLvl, snrDB: 40, jitterMs: 0.1, ok: true)
            m.loudnessDB = -20.0 + rawLvl
            m.responseDB = ToneMatch.analysisBands.indices.map { b in -20.0 + rawLvl + sin(Double(b) * 0.4) * 1.5 }
            m.fineResponseDB = (0..<60).map { b in -20.0 + rawLvl + cos(Double(b) * 0.25) * 1.2 }
            let lin = pow(10.0, (-20.0 + rawLvl) / 20.0)
            m.lowComplex = (0..<12).map { k in ComplexBin(re: lin * cos(Double(k) * 0.3), im: lin * sin(Double(k) * 0.3)) }
            return m
        }

        // Reference unattenuated measurements (Spark loudest = 0.0 dB, Mac = -8.8 dB, JBL = -12.4 dB).
        let ref = [
            makeMeas(id: "jbl", name: "JBL", rawLvl: -12.4),
            makeMeas(id: "mac", name: "MacBook", rawLvl: -8.8),
            makeMeas(id: "spark", name: "Spark", rawLvl: 0.0),
        ]
        // Simulated pre-attenuated calibration: Spark played at -12.0 dB, Mac at -3.6 dB, JBL at 0 dB.
        let preAtten: [String: Double] = ["jbl": 0.0, "mac": -3.6, "spark": -12.0]
        func atten(_ m: SlotMeasurement, by db: Double) -> SlotMeasurement {
            var s = m
            let scale = pow(10.0, db / 20.0)
            s.levelDB += db
            if let l = s.loudnessDB { s.loudnessDB = l + db }
            s.responseDB = s.responseDB?.map { $0.map { $0 + db } }
            s.fineResponseDB = s.fineResponseDB?.map { $0.map { $0 + db } }
            s.lowComplex = s.lowComplex?.map { $0.map { ComplexBin(re: $0.re * scale, im: $0.im * scale) } }
            return s
        }
        var simulated = zip(ref, [0.0, -3.6, -12.0]).map { atten($0.0, by: $0.1) }
        if let maxSim = simulated.map(\.levelDB).max() {
            for i in simulated.indices { simulated[i].levelDB -= maxSim }
        }

        let recovered = CalibrationAnalyzer.compensatePreAttenuation(simulated, preAttenDB: preAtten)
        var maxErr = 0.0
        for (a, b) in zip(ref, recovered) {
            maxErr = max(maxErr, abs(a.levelDB - b.levelDB))
            maxErr = max(maxErr, abs((a.loudnessDB ?? 0) - (b.loudnessDB ?? 99)))
            if let ra = a.responseDB, let rb = b.responseDB {
                for (va, vb) in zip(ra, rb) { maxErr = max(maxErr, abs((va ?? 0) - (vb ?? 99))) }
            }
            if let fa = a.fineResponseDB, let fb = b.fineResponseDB {
                for (va, vb) in zip(fa, fb) { maxErr = max(maxErr, abs((va ?? 0) - (vb ?? 99))) }
            }
            if let ca = a.lowComplex, let cb = b.lowComplex {
                for (va, vb) in zip(ca, cb) {
                    if let va, let vb {
                        maxErr = max(maxErr, hypot(va.re - vb.re, va.im - vb.im))
                    }
                }
            }
        }
        let gRef = ToneMatch.levelMatchGains(ref, sampleRate: 48000)
        let gRec = ToneMatch.levelMatchGains(recovered, sampleRate: 48000)
        let gainErr = max(abs((gRef["jbl"] ?? 0) - (gRec["jbl"] ?? 99)),
                          abs((gRef["mac"] ?? 0) - (gRec["mac"] ?? 99)),
                          abs((gRef["spark"] ?? 0) - (gRec["spark"] ?? 99)))
        check(maxErr < 1e-4 && gainErr < 1e-4,
              String(format: "round-trip maxErr=%.2e gainErr=%.2e (Spark %.2f, Mac %.2f, JBL %.2f)",
                     maxErr, gainErr, gRec["spark"] ?? 99, gRec["mac"] ?? 99, gRec["jbl"] ?? 99))
        return failures
    }
}
