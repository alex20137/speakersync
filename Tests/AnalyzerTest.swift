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
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILURES")
        exit(failures == 0 ? 0 : 1)
    }
}
