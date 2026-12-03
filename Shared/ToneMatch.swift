import Foundation

/// Tone matching ("speaker difference calibration") and automatic bass setup, from the
/// frequency responses measured by the calibration sweeps.
///
/// Every speaker's response is normalised to its own midrange (level matching is separate).
/// The target is the average shape of all the speakers that play each band, so they end up
/// sounding alike rather than all being forced flat. Corrections are limited: cuts up to 9 dB,
/// boosts up to 4 dB, and never a boost where a speaker can't physically play (a small speaker's
/// deep bass, a tweeterless speaker's top end).
enum ToneMatch {
    static let sweepF0 = 40.0, sweepF1 = 16000.0
    /// 1/3-octave bands the response is measured in.
    static let analysisBands: [Double] = [40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800,
                                          1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000,
                                          10000, 12500, 16000]
    /// Octave peaking filters (Q 1.41) each speaker's correction is built from.
    static let eqBands: [Double] = [63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let eqQ = 1.41
    static let maxCut = -9.0, maxBoost = 4.0

    /// A speaker's response relative to its own 300 Hz–3 kHz average, or nil without enough data.
    static func normalized(_ r: [Double?]) -> [Double?]? {
        guard r.count == analysisBands.count else { return nil }
        let mid = analysisBands.indices.filter { analysisBands[$0] >= 300 && analysisBands[$0] <= 3200 }
            .compactMap { r[$0] }
        guard mid.count >= 5 else { return nil }
        let m = mid.reduce(0, +) / Double(mid.count)
        return r.map { $0.map { $0 - m } }
    }

    /// The range a speaker really plays: bands from its low limit to its high limit, where the
    /// response stays within `drop` dB of its midrange (walking outwards from 1 kHz).
    static func usableRange(_ n: [Double?], drop: Double = 10) -> ClosedRange<Int> {
        let k1 = analysisBands.firstIndex(of: 1000)!
        var lo = k1, hi = k1
        while lo > 0, let v = n[lo - 1], v > -drop { lo -= 1 }
        while hi < n.count - 1, let v = n[hi + 1], v > -drop { hi += 1 }
        return lo...hi
    }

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

    /// Response (dB) at `f` of the octave peaking filters with these gains.
    static func responseDB(gains: [Double], at f: Double, sampleRate: Double = 48000) -> Double {
        var total = 0.0
        for (i, fc) in eqBands.enumerated() where i < gains.count && abs(gains[i]) >= 0.05 {
            let c = peaking(freq: fc, gainDB: gains[i], sampleRate: sampleRate)
            let w = 2 * Double.pi * f / sampleRate
            // |H(e^jw)| for b0 + b1 z^-1 + b2 z^-2 over 1 + a1 z^-1 + a2 z^-2
            let nr = c[0] + c[1] * cos(w) + c[2] * cos(2 * w), ni = -(c[1] * sin(w) + c[2] * sin(2 * w))
            let dr = 1 + c[3] * cos(w) + c[4] * cos(2 * w), di = -(c[3] * sin(w) + c[4] * sin(2 * w))
            total += 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di))
        }
        return total
    }

    /// RBJ peaking biquad: [b0, b1, b2, a1, a2].
    static func peaking(freq: Double, gainDB: Double, sampleRate: Double, q: Double = eqQ) -> [Double] {
        let f = min(freq, sampleRate * 0.45)
        let A = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * f / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cs = cos(w0)
        let a0 = 1 + alpha / A
        return [(1 + alpha * A) / a0, -2 * cs / a0, (1 - alpha * A) / a0, -2 * cs / a0, (1 - alpha / A) / a0]
    }

    /// Automatic bass management from the sweeps: the crossover sits just above where the smallest
    /// other speaker runs out of bass, and the bass level makes the bass speaker's low end as loud
    /// as its midrange (so, after level matching, as loud as the rest).
    static func bassSetup(_ responses: [[Double?]?], bassIndex: Int) -> (crossoverHz: Double, levelDB: Double)? {
        guard bassIndex < responses.count, let bassN = responses[bassIndex].flatMap(normalized) else { return nil }
        var limit = 60.0
        for (k, r) in responses.enumerated() where k != bassIndex {
            guard let n = r.flatMap(normalized) else { continue }
            // Lowest band from which everything up to 400 Hz is within 6 dB of the midrange.
            var b = analysisBands.firstIndex(of: 400)!
            while b > 0, let v = n[b - 1], v > -6 { b -= 1 }
            limit = max(limit, analysisBands[b])
        }
        let crossover = max(60, min(200, (limit * 1.15 / 10).rounded() * 10))
        let low = analysisBands.indices
            .filter { analysisBands[$0] >= 45 && analysisBands[$0] <= crossover * 0.8 }
            .compactMap { bassN[$0] }
        guard low.count >= 2 else { return (crossover, 0) }
        let level = -(low.reduce(0, +) / Double(low.count))
        return (crossover, max(-6, min(9, (level * 2).rounded() / 2)))
    }
}
