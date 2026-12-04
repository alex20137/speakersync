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
                let chirp = Chirp.make(sampleRate: sr, duration: plan.chirpDuration, f0: plan.f0, f1: plan.f1)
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
        failures += toneTest()
        failures += directionTest()
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILURES")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Automatic placement

    /// The angle solver alone, then the whole thing: synthetic stereo recordings of a phone with
    /// two mics 12 cm apart, facing the front and then turned clockwise, must give each speaker's
    /// direction (including one behind, which one recording alone can't tell from the front).
    static func directionTest() -> Int {
        var failures = 0
        func angleErr(_ a: Double, _ b: Double) -> Double { abs(Placement.normalize(a - b)) }
        let K = 0.35   // ms: 12 cm mic spacing
        var worst = 0.0
        for turn in [60.0, 75, 90, 110, 120] {
            for theta in stride(from: -180.0, to: 180, by: 15) {
                let i1 = K * sin(theta * .pi / 180), i2 = K * sin((theta - turn) * .pi / 180)
                guard let az = Placement.azimuth(itdFront: i1, itdTurned: i2, turnDeg: turn) else { failures += 1; continue }
                worst = max(worst, angleErr(az, theta))
            }
        }
        if worst > 0.01 { failures += 1 }
        print(String(format: "direction solver: worst error %.4f°  %@", worst, worst > 0.01 ? "FAIL" : "OK"))
        if Placement.azimuth(itdFront: 0.2, itdTurned: 0.1, turnDeg: 20) != nil { failures += 1; print("direction solver: accepted a 20° turn  FAIL") }

        // (azimuth clockwise from the front, gain, latency ms): MacBook in front, JBL rear left,
        // Spark rear right (and drifting), all at different loudness.
        let speakers: [(az: Double, gain: Float, lat: Double)] = [(0, 0.8, 28), (-130, 0.02, 144), (140, 0.05, 190)]
        let drifting = 2, driftRate = 2.2
        for sr in [44100.0, 48000.0] {
            let turn = 85.0
            var itd = [[Double?]](repeating: [], count: 2)
            for pass in 0..<2 {
                var plan = CalibrationPlan(id: UUID(), slotIDs: speakers.indices.map { "s\($0)" }, slotNames: speakers.indices.map { "Speaker \($0)" })
                plan.reps = 3
                plan.direction = true
                let total = Int(plan.recordDuration * sr)
                var L = [Float](repeating: 0, count: total), R = L
                var seed: UInt32 = 777 + UInt32(pass)
                for i in 0..<total {
                    seed = seed &* 1664525 &+ 1013904223
                    L[i] = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.01
                    seed = seed &* 1664525 &+ 1013904223
                    R[i] = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.01
                }
                let chirp = Chirp.make(sampleRate: sr, duration: plan.chirpDuration, f0: plan.f0, f1: plan.f1)
                // Adds the chirp starting at a fractional sample position (linear interpolation).
                func add(_ x: inout [Float], at t: Double, gain: Float) {
                    let p = t * sr, i0 = Int(p.rounded(.down)), fr = Float(p - Double(i0))
                    for i in 0..<chirp.count + 1 where i0 + i < total {
                        let a = i < chirp.count ? chirp[i] : 0, b = i > 0 ? chirp[i - 1] : 0
                        x[i0 + i] += gain * ((1 - fr) * a + fr * b)
                    }
                }
                for r in 0..<plan.reps {
                    for (k, sp) in speakers.enumerated() {
                        let slide = k == drifting ? driftRate * Double(r * speakers.count) * plan.spacing : 0
                        let t = plan.preroll + 0.04 + Double(r * speakers.count + k) * plan.spacing + (sp.lat + slide) / 1000
                        // Relative to where the phone faces; positive ITD = right mic hears it first.
                        let rel = (sp.az - (pass == 0 ? 0 : turn)) * .pi / 180
                        let d = K / 1000 * sin(rel)
                        add(&L, at: t + max(0, d), gain: sp.gain)
                        add(&R, at: t + max(0, -d), gain: sp.gain)
                        // Room reflection 6 ms later from another direction.
                        add(&L, at: t + 0.006, gain: sp.gain * 0.7)
                        add(&R, at: t + 0.006 + K / 1000 * 0.5, gain: sp.gain * 0.7)
                    }
                }
                do {
                    let cues = try CalibrationAnalyzer.directionCues(left: L, right: R, sampleRate: sr, plan: plan)
                    itd[pass] = cues.map(\.itdMs)
                } catch {
                    print("direction sr \(Int(sr)) pass \(pass) error: \(error)")
                    failures += 1
                }
            }
            for (k, sp) in speakers.enumerated() {
                guard k < itd[0].count, k < itd[1].count, let a = itd[0][k], let b = itd[1][k],
                      let az = Placement.azimuth(itdFront: a, itdTurned: b, turnDeg: turn) else {
                    print("direction sr \(Int(sr)) speaker \(k): no estimate  FAIL"); failures += 1; continue
                }
                let err = angleErr(az, sp.az), pass = err < 12
                if !pass { failures += 1 }
                print(String(format: "direction sr %.0f speaker %d: itd %.3f / %.3f ms -> %.0f° (true %.0f°)  %@",
                             sr, k, a, b, az, sp.az, pass ? "OK" : "FAIL"))
            }
        }
        return failures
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
        let chirp = Chirp.make(sampleRate: sr, duration: plan.chirpDuration, f0: plan.f0, f1: plan.f1)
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
        guard let res = try? CalibrationAnalyzer.analyze(recording: rec, sampleRate: sr, plan: plan) else {
            check(false, "tone: analysis failed"); return failures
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
        // Bass setup with the Spark as the bass speaker.
        if let b = ToneMatch.bassSetup(res.measurements.map(\.responseDB), bassIndex: 2) {
            check(b.crossoverHz >= 90 && b.crossoverHz <= 170 && abs(b.levelDB) <= 2,
                  String(format: "tone: bass setup %.0f Hz crossover, %+.1f dB level", b.crossoverHz, b.levelDB))
        } else {
            check(false, "tone: no bass setup")
        }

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
        let maxCascadeBoost = fine.filter { $0 >= 300.0 && $0 <= 16000.0 }
            .map { ToneMatch.responseDB(filters: dipEq, at: $0, sampleRate: sr) }
            .max() ?? 0.0
        check(minOctSep >= 0.549 && maxCascadeBoost <= 4.6,
              String(format: "peq: anti-honk minOctSep=%.2f (>=0.55), maxCascadeBoost=%+.2f dB (<=+4.6 dB)",
                     minOctSep > 50 ? 9.99 : minOctSep, maxCascadeBoost))

        return failures
    }
}
