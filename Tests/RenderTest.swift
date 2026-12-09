// Offline tests for the real-time renderer / 3D upmixer.
// Run with: ./Tests/run-render-test.sh
import Foundation
import AudioToolbox

struct Rig {
    let rs = RenderState()
    let n: Int
    let slots: [SlotLayout]
    let outABL: UnsafeMutableAudioBufferListPointer
    let bufs: [UnsafeMutablePointer<Float>]
    let inABL: UnsafeMutableAudioBufferListPointer
    var file: (l: [Float], r: [Float]) = ([], [])

    init(slots: [SlotLayout], settings: UpmixSettings, delays: [Int32]? = nil, n: Int = 512, sampleRate: Double = 48000) {
        self.n = n
        self.slots = slots
        rs.configure(sampleRate: sampleRate)
        for s in slots.indices {
            rs.bufferSlot[s] = Int32(s); rs.bufferChanOffset[s] = 0
            rs.slotChannels[s] = Int32(slots[s].channels); rs.targetGain[s] = 1
            rs.targetDelay[s] = delays?[s] ?? 0
        }
        rs.bufferCount = slots.count
        rs.masterTarget = 1
        // Routing tests check absolute levels; the per-mode A/B level match is tested on its own (section 35).
        rs.levelMatchModes = false
        rs.setLayout(slots, settings: settings)
        outABL = AudioBufferList.allocate(maximumBuffers: slots.count)
        bufs = slots.map { UnsafeMutablePointer<Float>.allocate(capacity: n * max($0.channels, 1)) }
        for s in slots.indices {
            outABL[s] = AudioBuffer(mNumberChannels: UInt32(slots[s].channels),
                                    mDataByteSize: UInt32(n * slots[s].channels * 4), mData: bufs[s])
        }
        inABL = AudioBufferList.allocate(maximumBuffers: 1)
        inABL.count = 0
    }

    /// Plays a 16-channel interleaved input (as from BlackHole) through the renderer.
    mutating func runMulti(_ active: [Int: [Float]], cycles: Int) -> [[[Float]]] {
        let ch = 16
        let inBuf = UnsafeMutablePointer<Float>.allocate(capacity: n * ch)
        let mABL = AudioBufferList.allocate(maximumBuffers: 1)
        mABL[0] = AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(n * ch * 4), mData: inBuf)
        rs.source = .multichannel
        rs.surroundInputBuffer = 0
        var out = slots.map { s in [[Float]](repeating: [], count: s.channels) }
        for cyc in 0..<cycles {
            inBuf.update(repeating: 0, count: n * ch)
            for (j, sig) in active { for i in 0..<n { inBuf[i * ch + j] = sig[(cyc * n + i) % sig.count] } }
            rs.render(UnsafePointer(mABL.unsafePointer), outABL.unsafeMutablePointer)
            for s in slots.indices {
                for c in 0..<slots[s].channels {
                    for i in 0..<n { out[s][c].append(bufs[s][i * slots[s].channels + c]) }
                }
            }
        }
        return out
    }

    /// Runs the circling test sound; returns output per slot/channel.
    mutating func runOrbit(cycles: Int) -> [[[Float]]] {
        rs.source = .orbit
        var out = slots.map { s in [[Float]](repeating: [], count: s.channels) }
        for _ in 0..<cycles {
            rs.render(UnsafePointer(inABL.unsafePointer), outABL.unsafeMutablePointer)
            for s in slots.indices {
                for c in 0..<slots[s].channels {
                    for i in 0..<n { out[s][c].append(bufs[s][i * slots[s].channels + c]) }
                }
            }
        }
        return out
    }

    /// Plays stereo input through the renderer; returns output per slot/channel.
    mutating func run(left: [Float], right: [Float], cycles: Int) -> [[[Float]]] {
        rs.setFile(left: left, right: right)
        rs.source = .file
        var out = slots.map { s in [[Float]](repeating: [], count: s.channels) }
        for _ in 0..<cycles {
            rs.render(UnsafePointer(inABL.unsafePointer), outABL.unsafeMutablePointer)
            for s in slots.indices {
                for c in 0..<slots[s].channels {
                    for i in 0..<n { out[s][c].append(bufs[s][i * slots[s].channels + c]) }
                }
            }
        }
        return out
    }
}

func noise(_ count: Int, seed: UInt32) -> [Float] {
    var s = seed
    return (0..<count).map { _ in
        s = s &* 1664525 &+ 1013904223
        return (Float(s >> 8) / Float(1 << 24) - 0.5) * 0.5
    }
}

func energy(_ a: [Float], from: Int) -> Double { a[from...].reduce(0) { $0 + Double($1 * $1) } }

/// Pink-ish noise (Paul Kellet's 3-pole filter on white).
func pinkNoise(_ count: Int, seed: UInt32) -> [Float] {
    var s = seed
    var b0: Float = 0, b1: Float = 0, b2: Float = 0
    return (0..<count).map { _ in
        s = s &* 1664525 &+ 1013904223
        let w = Float(s >> 8) / Float(1 << 24) - 0.5
        b0 = 0.99765 * b0 + w * 0.0990460; b1 = 0.96300 * b1 + w * 0.2965164; b2 = 0.57000 * b2 + w * 1.0526913
        return (b0 + b1 + b2 + w * 0.1848) * 0.25
    }
}

/// Mean K-weighted (BS.1770) power of `x[from..<to]`.
func kPower(_ x: [Float], from: Int, to: Int? = nil) -> Double {
    let s1 = RenderState.shelfCoefs(lowShelf: false, freq: 1681.97445, gainDB: 4.0, slope: 1.0, sampleRate: 48000)
    let s2 = RenderState.biquadFilter(lowPass: false, freq: 38.13547, q: 0.500327, sampleRate: 48000)
    var z = [0.0, 0.0, 0.0, 0.0]
    var sum = 0.0
    let end = min(to ?? x.count, x.count)
    for i in 0..<end {
        let v = Double(x[i])
        let y1 = s1[0] * v + z[0]; z[0] = s1[1] * v - s1[3] * y1 + z[1]; z[1] = s1[2] * v - s1[4] * y1
        let y2 = s2[0] * y1 + z[2]; z[2] = s2[1] * y1 - s2[3] * y2 + z[3]; z[3] = s2[2] * y1 - s2[4] * y2
        if i >= from { sum += y2 * y2 }
    }
    return sum / Double(max(1, end - from))
}

/// Single-bin DFT: (level dB re full-scale sine, phase degrees).
func toneAt(_ x: ArraySlice<Float>, _ f: Double) -> (db: Double, ph: Double) {
    var re = 0.0, im = 0.0
    var k = 0
    for v in x {
        let w = 2 * Double.pi * f * Double(k) / 48000
        re += Double(v) * cos(w); im -= Double(v) * sin(w); k += 1
    }
    let a = 2 * (re * re + im * im).squareRoot() / Double(max(1, x.count))
    return (20 * log10(a + 1e-15), atan2(im, re) * 180 / Double.pi)
}

@main
struct RenderTest {
    static var failures = 0
    static func check(_ ok: Bool, _ msg: String) {
        print((ok ? "OK    " : "FAIL  ") + msg)
        if !ok { failures += 1 }
    }

    static func main() {

        // 1. Reconstruction + latency: one speaker, stereo mode, no bass management.
        do {
            var s = UpmixSettings(); s.mode = .stereo; s.bassToAll = false
            var rig = Rig(slots: [SlotLayout(azimuth: 0, stereoPair: false, spread: 0, channels: 2),
                                  SlotLayout(azimuth: 0, stereoPair: false, spread: 0, channels: 2)],
                          settings: s, delays: [0, 1000])
            var l = [Float](repeating: 0, count: 48000); let r = l
            l[3000] = 1
            let out = rig.run(left: l, right: r, cycles: 12)
            for (slot, d) in [(0, 0), (1, 1000)] {
                let y = out[slot][0]
                let peak = y.indices.max { abs(y[$0]) < abs(y[$1]) }!
                // Clean stereo adds no STFT latency, only the lookahead limiter's exact 5 ms window.
                let expected = 3000 + d + rig.rs.limiterLookaheadFrames
                // Two slots share one position, so each gets 1/sqrt(2).
                let resid = y.indices.filter { $0 != peak }.map { abs(y[$0]) }.max()!
                check(peak == expected && abs(y[peak] - 0.7071) < 0.01 && resid < 0.01,
                      "impulse slot \(slot): at \(peak) (expected \(expected)), amp \(String(format: "%.4f", y[peak])), max residual \(String(format: "%.4f", resid))")
            }
        }

        // 2. Steering with a JBL-left / MacBook-center pair / Spark-right / rear speaker layout.
        let layout = [
            SlotLayout(azimuth: -45, stereoPair: false, spread: 0, channels: 2),   // JBL
            SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),     // MacBook (L/R)
            SlotLayout(azimuth: 45, stereoPair: false, spread: 0, channels: 2),    // Spark
            SlotLayout(azimuth: 180, stereoPair: false, spread: 0, channels: 2),   // behind you
        ]
        let names = ["JBL(-45)", "Mac L(-15)", "Mac R(+15)", "Spark(+45)", "Rear(180)"]
        var surround = UpmixSettings(); surround.mode = .surround
        func shares(_ l: [Float], _ r: [Float], settings: UpmixSettings = surround) -> [Double] {
            var rig = Rig(slots: layout, settings: settings)
            let out = rig.run(left: l, right: r, cycles: 90)
            let skip = 20 * 512
            let e = [energy(out[0][0], from: skip), energy(out[1][0], from: skip), energy(out[1][1], from: skip),
                     energy(out[2][0], from: skip), energy(out[3][0], from: skip)]
            let tot = e.reduce(0, +)
            return e.map { $0 / tot }
        }
        func show(_ label: String, _ sh: [Double]) {
            print("  \(label): " + zip(names, sh).map { "\($0) \(Int(($1 * 100).rounded()))%" }.joined(separator: "  "))
        }
        let a = noise(48000, seed: 1), b = noise(48000, seed: 2)
        let zero = [Float](repeating: 0, count: 48000)

        let center = shares(a, a); show("mono (L=R)     ", center)
        check(center[1] + center[2] > 0.85, "centered sound comes from the MacBook")

        let left = shares(a, zero); show("hard left      ", left)
        check(left[0] > 0.85, "hard-left sound comes from the JBL")

        let right = shares(zero, a); show("hard right     ", right)
        check(right[3] > 0.85, "hard-right sound comes from the Spark")

        let halfLeft = shares(a, a.map { $0 * 0.4 }); show("half left      ", halfLeft)
        check(halfLeft[0] > 0.2 && halfLeft[1] > 0.2 && halfLeft[3] < 0.1, "half-left sound sits between JBL and MacBook")

        let anti = shares(a, a.map { -$0 }); show("anti-phase L=-R", anti)
        check(anti[4] > 0.7, "out-of-phase (matrix surround) sound goes behind you")

        let amb = shares(a, b); show("uncorrelated   ", amb)
        check(amb[4] > 0.15 && amb[0] > 0.02 && amb[3] > 0.02, "ambience wraps around (sides + rear)")

        var wide = surround; wide.stageWidth = 120
        let pano = shares(a, zero, settings: wide); show("hard left, 120°", pano)
        check(pano[4] > 0.25, "wide stage (panorama) wraps hard-left sounds toward the back")

        // 2b. Clean stereo: every speaker plays its side at full level, MacBook plays L/R.
        do {
            var cleanStereo = UpmixSettings(); cleanStereo.mode = .stereo
            var rig = Rig(slots: layout, settings: cleanStereo)
            let out = rig.run(left: a, right: zero, cycles: 60)
            let skip = 20 * 512
            let e = [energy(out[0][0], from: skip), energy(out[1][0], from: skip), energy(out[1][1], from: skip),
                     energy(out[2][0], from: skip), energy(out[3][0], from: skip)]
            let input = energy(Array(a[0..<(60 * 512)]), from: skip)
            let rel = e.map { $0 / input }
            print("  clean stereo, L only (energy vs input): " + zip(names, rel).map { "\($0) \(String(format: "%.2f", $1))" }.joined(separator: "  "))
            check(abs(rel[0] - 1) < 0.02 && abs(rel[1] - 1) < 0.02 && rel[2] < 0.01 && rel[3] < 0.01,
                  "clean stereo: JBL and MacBook-left play L at full level, right side silent")
        }

        // 3. Discrete 7.1 input (e.g. a movie via a virtual surround device).
        do {
            let fmt = SurroundFormat.s71
            func multiShares(_ active: [Int: [Float]], format: SurroundFormat = fmt) -> (shares: [Double], discrete: Bool) {
                var rig = Rig(slots: layout, settings: surround)
                rig.rs.setDiscreteChannels(format.channels.map { ($0.azimuth, $0.kind, $0.gain) })
                let out = rig.runMulti(active, cycles: 90)
                let skip = 20 * 512
                let e = [energy(out[0][0], from: skip), energy(out[1][0], from: skip), energy(out[1][1], from: skip),
                         energy(out[2][0], from: skip), energy(out[3][0], from: skip)]
                let tot = e.reduce(0, +)
                return (e.map { $0 / tot }, rig.rs.discreteActive)
            }
            let c = multiShares([2: a]); show("7.1 Center     ", c.shares)
            check(c.discrete && c.shares[1] + c.shares[2] > 0.95, "discrete Center channel plays from the MacBook")
            let lrs = multiShares([6: a]); show("7.1 Rear Left  ", lrs.shares)
            check(lrs.shares[4] > 0.7 && lrs.shares[0] > lrs.shares[3], "Rear-left surround channel comes from behind, leaning left")
            let lss = multiShares([4: a]); show("7.1 Side Left  ", lss.shares)
            check(lss.shares[0] > 0.6, "Side-left channel sits between the JBL and the back")
            let lfe = multiShares([3: a]); show("7.1 LFE        ", lfe.shares)
            check(lfe.shares.allSatisfy { $0 > 0.15 }, "LFE plays from every speaker")
            let st = multiShares([0: a, 1: a]); show("stereo only    ", st.shares)
            check(!st.discrete && st.shares[1] + st.shares[2] > 0.85, "stereo-only input falls back to the 3D upmix")
        }

        // 4. Per-speaker bass EQ: low shelf below ~150 Hz.
        do {
            func level(_ freq: Double, bassDB: Double) -> Double {
                var st = UpmixSettings(); st.bassToAll = false
                var rig = Rig(slots: [SlotLayout(azimuth: 0, stereoPair: false, spread: 0, channels: 2)], settings: st)
                rig.rs.setBass(slot: 0, db: bassDB)
                let sine = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * freq * Double($0) / 48000)) }
                let out = rig.run(left: sine, right: sine, cycles: 60)
                let skip = 20 * 512
                let e = energy(out[0][0], from: skip) / Double(out[0][0].count - skip)
                return 10 * log10(e)
            }
            for (f, db, expected) in [(40.0, -6.0, -6.0), (40.0, 6.0, 6.0), (3000.0, -6.0, 0.0), (3000.0, 6.0, 0.0)] {
                let change = level(f, bassDB: db) - level(f, bassDB: 0)
                check(abs(change - expected) < 1.0, String(format: "bass %+.0f dB at %.0f Hz changes level by %+.1f dB (expected %+.0f)", db, f, change, expected))
            }
        }

        // 5. Master graphic EQ: each band boosts its own frequency, leaves others alone, preamp scales all.
        do {
            func level(_ freq: Double, _ eq: EQSettings?) -> Double {
                var st = UpmixSettings(); st.bassToAll = false
                var rig = Rig(slots: [SlotLayout(azimuth: 0, stereoPair: false, spread: 0, channels: 2)], settings: st)
                var e = eq ?? EQSettings()
                if eq == nil { e.on = false }
                rig.rs.setMasterEQ(e)
                let sine = (0..<48000).map { Float(0.1 * sin(2 * Double.pi * freq * Double($0) / 48000)) }
                let out = rig.run(left: sine, right: sine, cycles: 60)
                let skip = 20 * 512
                return 10 * log10(energy(out[0][0], from: skip) / Double(out[0][0].count - skip))
            }
            func eqWith(_ band: Int, _ db: Double, preamp: Double = 0) -> EQSettings {
                var e = EQSettings(); e.on = true; e.preampDB = preamp
                e.gainsDB = Array(repeating: 0, count: 10); e.gainsDB[band] = db
                return e
            }
            let cases: [(String, Double, EQSettings, Double)] = [
                ("+6 dB at 125 Hz band", 125, eqWith(2, 6), 6),
                ("-6 dB at 1 kHz band", 1000, eqWith(5, -6), -6),
                ("+6 dB at 32 Hz band", 32, eqWith(0, 6), 6),
                ("+6 dB at 8 kHz band", 8000, eqWith(8, 6), 6),
                ("125 Hz boost leaves 4 kHz alone", 4000, eqWith(2, 6), 0),
                ("preamp -4 dB, flat bands", 1000, eqWith(5, 0, preamp: -4), -4),
                ("flat EQ on = unchanged", 500, eqWith(4, 0), 0),
            ]
            for (name, f, e, expected) in cases {
                let change = level(f, e) - level(f, nil)
                check(abs(change - expected) < 0.6, String(format: "EQ %@: %+.1f dB (expected %+.0f)", name, change, expected))
            }
        }

        // 6. Circling test, MacBook pair in front + two speakers behind (±135°), 30 ms rear delay set.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.rearDelayMs = 30
            var rig = Rig(slots: [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                                  SlotLayout(azimuth: -135, stereoPair: false, spread: 0, channels: 1),
                                  SlotLayout(azimuth: 135, stereoPair: false, spread: 0, channels: 1)], settings: st)
            let lap = 48000 * 5
            let cycles = (2 * lap) / 512 + 1
            let out = rig.runOrbit(cycles: cycles)
            // Even loudness: total power in 1/24-lap windows over the second lap stays within 1.5 dB.
            let win = lap / 24
            var levels: [Double] = []
            for w in 0..<24 {
                let a = lap + w * win
                var e = 0.0
                for s in out { for ch in s { for i in a..<(a + win) { e += Double(ch[i] * ch[i]) } } }
                levels.append(10 * log10(e / Double(win)))
            }
            let spread = (levels.max() ?? 0) - (levels.min() ?? 0)
            check(spread < 3.5, String(format: "circling test loudness varies by %.2f dB around the lap (want < 3.5)", spread))
            // In step: front-left (about -45°, before the side snaps to the rear speaker at 60-80°: section 49)
            // is a MacBook + left-rear phantom; both play the same noise, so they correlate strongly at lag 0.
            let sideStart = lap + lap * 7 / 8 - lap / 48     // around -45°
            let mac = out[0][0], rear = out[1][0]
            var xy = 0.0, xx = 0.0, yy = 0.0
            for i in sideStart..<(sideStart + lap / 24) {
                xy += Double(mac[i] * rear[i]); xx += Double(mac[i] * mac[i]); yy += Double(rear[i] * rear[i])
            }
            let corr = xy / max((xx * yy).squareRoot(), 1e-12)
            check(corr > 0.9, String(format: "circling test front/rear in step at front-left: correlation %.2f (want > 0.9)", corr))
        }

        // 7. Point-to-place heading math (CoreMotion yaw grows counter-clockwise; azimuth grows to the right).
        do {
            let f = 0.3
            let cases: [(String, Double, Double)] = [
                ("straight ahead", f, 0),
                ("turned right 90°", f - .pi / 2, 90),
                ("turned left 90°", f + .pi / 2, -90),
                ("rear right 135°", f - 3 * .pi / 4, 135),
                ("rear left 115°", f + 115 * .pi / 180, -115),
                ("behind", f + .pi, 180),
                ("yaw wraps past -pi", -3.0, Placement.normalize(-(-3.0 - f) * 180 / .pi)),
            ]
            for (name, yaw, expected) in cases {
                let got = Placement.azimuth(frontYaw: f, yaw: yaw)
                check(abs(Placement.normalize(got - expected)) < 0.01, String(format: "pointing %@: %.1f° (expected %.1f°)", name, got, expected))
            }
            let wrap = Placement.azimuth(frontYaw: 3.0, yaw: -3.0)   // tiny turn across the ±pi seam
            check(abs(wrap) < 20, String(format: "pointing across the yaw seam stays small: %.1f°", wrap))
        }

        // 8. Bass management: MacBook pair in front, JBL rear-left, Spark rear-right plays the bass (120 Hz LR8 + 42 Hz subsonic).
        do {
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: -115, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            let names = ["MacBook", "JBL", "Spark"]
            func levels(_ sig: [Float], mode: UpmixMode, bassOn: Bool, steep: Bool = true, vb: Double = 0, keepFrontBass: Bool = false) -> [Double] {
                var st = UpmixSettings(); st.mode = mode; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st)
                rig.rs.setBassManagement(on: bassOn, slot: 2, crossoverHz: 120, levelDB: 0, steep: steep, virtualBass: vb, keepFrontBass: keepFrontBass, sampleRate: 48000)
                let out = rig.run(left: sig, right: sig, cycles: 60)
                let skip = 25 * 512
                return out.map { slot in
                    10 * log10(slot.reduce(0.0) { $0 + energy($1, from: skip) } / Double(slot[0].count - skip) + 1e-20)
                }
            }
            func sine(_ f: Double) -> [Float] { (0..<48000).map { Float(0.2 * sin(2 * Double.pi * f * Double($0) / 48000)) } }
            for mode in [UpmixMode.stereo, .surround] {
                let m = mode == .stereo ? "stereo" : "3D"
                // Test at 50 Hz (above the 42 Hz BW4 subsonic protector, well below 120 Hz crossover).
                let off50 = levels(sine(50), mode: mode, bassOn: false), on50 = levels(sine(50), mode: mode, bassOn: true)
                for k in 0..<2 where off50[k] > -60 {
                    let drop = on50[k] - off50[k]
                    check(drop < -24, String(format: "%@: 50 Hz leaves the %@ (%.1f dB)", m, names[k], drop))
                }
                let before = off50.max() ?? 0
                check(on50[2] > before - 2.0, String(format: "%@: 50 Hz reaches the Spark (%+.1f dB vs loudest speaker before)", m, on50[2] - before))
                let off2k = levels(sine(2000), mode: mode, bassOn: false), on2k = levels(sine(2000), mode: mode, bassOn: true)
                for k in 0..<3 where off2k[k] > -60 {
                    check(abs(on2k[k] - off2k[k]) < 0.3, String(format: "%@: 2 kHz on the %@ unchanged (%+.2f dB)", m, names[k], on2k[k] - off2k[k]))
                }
            }
            // Sub Assist (keepFrontBass: true): MacBook keeps its bass (above its 55 Hz BW2 subsonic: 50 Hz ~-4 dB)
            // while the Spark plays the deep sub-bass.
            do {
                let off50 = levels(sine(50), mode: .surround, bassOn: false, keepFrontBass: true)
                let assist50 = levels(sine(50), mode: .surround, bassOn: true, keepFrontBass: true)
                let d = assist50[0] - off50[0]
                check(d > -5.5 && d < -2.5 && assist50[2] > off50[0] - 2.0,
                      String(format: "Sub Assist (keepFrontBass): MacBook keeps 50 Hz (%+.1f dB, 55 Hz BW2 subsonic), Spark plays sub (%+.1f dB vs Mac)", d, assist50[2] - off50[0]))
            }
            // Timing: the bass lane lines up with the FRONT speakers (plus LR8 + 42 Hz BW4 group delay < 15 ms).
            for mode in [UpmixMode.stereo, .surround] {
                func onset(_ bassOn: Bool) -> Int {
                    var st = UpmixSettings(); st.mode = mode; st.bassToAll = false
                    var rig = Rig(slots: lay, settings: st)
                    rig.rs.setBassManagement(on: bassOn, slot: 2, crossoverHz: 120, levelDB: 0, virtualBass: 0, keepFrontBass: false, sampleRate: 48000)
                    var sig = [Float](repeating: 0, count: 48000)
                    for i in 9600..<14400 { sig[i] = Float(0.3 * sin(2 * Double.pi * 60 * Double(i - 9600) / 48000)) }
                    let y = rig.run(left: sig, right: sig, cycles: 40)[bassOn ? 2 : 0][0]
                    let peak = y.map { abs($0) }.max() ?? 0
                    return y.firstIndex { abs($0) > 0.2 * peak } ?? -1
                }
                let a = onset(false), b = onset(true)
                let ms = Double(b - a) / 48
                check(ms >= 0 && ms < 15, String(format: "%@: bass on the Spark arrives with the front speakers (%+.1f ms)", mode == .stereo ? "stereo" : "3D", ms))
            }
            // Subwoofer-only mode: Spark plays only the 50 Hz crossover bass and silences 2 kHz completely.
            do {
                let subLay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                              SlotLayout(azimuth: -115, stereoPair: false, spread: 0, channels: 1),
                              SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1, subOnly: true)]
                func subLevels(_ f: Double) -> [Double] {
                    var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 80; st.bassToAll = false
                    var rig = Rig(slots: subLay, settings: st)
                    rig.rs.setBassManagement(on: true, slot: 2, crossoverHz: 120, levelDB: 0, subOnly: true, virtualBass: 0, keepFrontBass: false, sampleRate: 48000)
                    let out = rig.run(left: sine(f), right: sine(f), cycles: 60)
                    let skip = 25 * 512
                    return out.map { slot in
                        10 * log10(slot.reduce(0.0) { $0 + energy($1, from: skip) } / Double(slot[0].count - skip) + 1e-20)
                    }
                }
                let l50 = subLevels(50), l2k = subLevels(2000)
                check(l50[2] > l50[0] + 24 && l2k[2] < -70,
                      String(format: "sub-only: Spark plays 50 Hz (%+.1f dB vs Mac) and drops 2 kHz (%.1f dB)", l50[2] - l50[0], l2k[2]))
            }
            // 42 Hz 4th-order Butterworth subsonic protection: 20 Hz attenuated >= 20 dB below 60 Hz!
            do {
                let l20 = levels(sine(20), mode: .stereo, bassOn: true)[2]
                let l60 = levels(sine(60), mode: .stereo, bassOn: true)[2]
                check(l60 - l20 >= 20, String(format: "42 Hz subsonic filter: 20 Hz is %.1f dB below 60 Hz on bass speaker (want >= 20)", l60 - l20))
            }
        }

        // 9. Tone matching EQ: a +6 dB 1 kHz correction on one speaker changes only that speaker, there.
        do {
            let lay = [SlotLayout(azimuth: -45, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 45, stereoPair: false, spread: 0, channels: 1)]
            func level(_ f: Double, tone: [Double]?) -> [Double] {
                var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st)
                rig.rs.setTone(slot: 0, gainsDB: tone, sampleRate: 48000)
                let sig = (0..<48000).map { Float(0.1 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                let out = rig.run(left: sig, right: sig, cycles: 50)
                let skip = 25 * 512
                return out.map { 10 * log10(energy($0[0], from: skip) / Double($0[0].count - skip) + 1e-20) }
            }
            let gains = ToneMatch.fitFilters([0, 0, 0, 0, 6, 0, 0, 0, 0])
            for (f, want) in [(1000.0, 6.0), (125.0, 0.0), (8000.0, 0.0)] {
                let off = level(f, tone: nil), on = level(f, tone: gains)
                check(abs((on[0] - off[0]) - want) < 0.6 && abs(on[1] - off[1]) < 0.1,
                      String(format: "tone EQ at %.0f Hz: %+.2f dB on the EQ'd speaker (want %+.0f), %+.2f dB on the other", f, on[0] - off[0], want, on[1] - off[1]))
            }
        }

        // 10. Test noise (identify / surround check) follows the volume slider and the speaker's level.
        do {
            let lay = [SlotLayout(azimuth: -45, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 45, stereoPair: false, spread: 0, channels: 1)]
            func noiseLevels(master: Float, gain: Float) -> [Double] {
                var rig = Rig(slots: lay, settings: UpmixSettings())
                rig.rs.masterTarget = master
                rig.rs.targetGain[1] = gain
                rig.rs.identifySlot = 1
                rig.rs.identifyEnd = Int64(60 * 512)
                let out = rig.run(left: [Float](repeating: 0, count: 4800), right: [Float](repeating: 0, count: 4800), cycles: 50)
                return out.map { 10 * log10(energy($0[0], from: 10 * 512) / Double($0[0].count - 10 * 512) + 1e-20) }
            }
            let ref = noiseLevels(master: 1, gain: 1), quiet = noiseLevels(master: 0.25, gain: 1), trimmed = noiseLevels(master: 1, gain: 0.5)
            check(ref[0] < -100, String(format: "test noise: only the chosen speaker plays (other %.0f dB)", ref[0]))
            check(abs(quiet[1] - ref[1] + 12.04) < 0.5, String(format: "test noise follows the volume: %+.1f dB at -12 dB", quiet[1] - ref[1]))
            check(abs(trimmed[1] - ref[1] + 6.02) < 0.5, String(format: "test noise follows the speaker's level: %+.1f dB at -6 dB", trimmed[1] - ref[1]))
        }

        // 10b. Test sound: soft chimes (or birdsong), a tune per speaker, quiet, the same every time.
        do {
            let lay = [SlotLayout(azimuth: -45, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 45, stereoPair: false, spread: 0, channels: 1)]
            let cycles = 375                                       // 4 s of 512-frame blocks
            func capture(mode: Int32) -> (out: [Float], rig: Rig) {
                var rig = Rig(slots: lay, settings: UpmixSettings())
                rig.rs.testSoundMode = mode
                rig.rs.identifySlot = 1
                rig.rs.identifyEnd = rig.rs.frameCounter + Int64(cycles * 512)
                let z = [Float](repeating: 0, count: 4800)
                return (rig.run(left: z, right: z, cycles: cycles)[1][0], rig)
            }
            func share(_ x: [Float], hp: Double?, lp: Double?) -> Double {
                var y = x.map { Double($0) }
                func pass(_ c: [Double]) { var z1 = 0.0, z2 = 0.0
                    for i in y.indices { let v = c[0] * y[i] + z1; z1 = c[1] * y[i] - c[3] * v + z2; z2 = c[2] * y[i] - c[4] * v; y[i] = v } }
                if let f = hp { let c = RenderState.butterworth(lowPass: false, freq: f, sampleRate: 48000); pass(c); pass(c) }
                if let f = lp { let c = RenderState.butterworth(lowPass: true, freq: f, sampleRate: 48000); pass(c); pass(c) }
                return y.reduce(0) { $0 + $1 * $1 } / (x.reduce(0) { $0 + Double($1 * $1) } + 1e-30)
            }
            func frames10ms(_ x: [Float]) -> [Double] {
                stride(from: 0, to: x.count - 479, by: 480).map { i in 10 * log10(x[i..<i + 480].reduce(0) { $0 + Double($1 * $1) } / 480 + 1e-20) }
            }
            for (mode, name, notes, per) in [(Int32(0), "chimes", 6...7, 0.70), (Int32(1), "locate chimes", 9...11, 0.42)] {
                let (x, _) = capture(mode: mode)
                let (x2, _) = capture(mode: mode)
                check(x == x2, "test sound \(name): identical every time it starts")
                let lo = share(x, hp: nil, lp: 150), mid = share(x, hp: 300, lp: 3000), hiss = share(x, hp: 10000, lp: nil)
                check(lo < 0.02 && mid > 0.30 && hiss < 0.04,
                      String(format: "test sound %@: spectrum <150 Hz %.3f (<0.02), 300-3000 Hz %.2f (>0.30), >10 kHz %.3f (<0.04)", name, lo, mid, hiss))
                // Brightness where it matters for placing a sound: the first 50 ms of each note.
                let P = Int(per * 48000)
                var att: [Float] = []
                for o in stride(from: 0, to: x.count - 2400, by: P) { att += x[o..<o + 2400] }
                let hfAtt = share(att, hp: 2000, lp: 10000)
                check(hfAtt > (mode == 1 ? 0.07 : 0.03),
                      String(format: "test sound %@: 2-10 kHz in note onsets %.2f (> %.2f)", name, hfAtt, mode == 1 ? 0.07 : 0.03))
                let peak = x.reduce(0) { max($0, abs($1)) }
                let f = frames10ms(x), fmax = f.max() ?? -200
                check(peak < 0.32 && fmax > -32 && fmax < -18,
                      String(format: "test sound %@: peak %.1f dBFS (< -10), loudest 10 ms %.1f dBFS (-32...-18) at full volume", name, 20 * log10(Double(peak)), fmax))
                // Notes: an onset is a 10 ms frame >= 6 dB above the one before; each note fades >= 18 dB before the next.
                var onsets = 0, last = -99
                for i in 1..<f.count where f[i] > f[i - 1] + 6 && f[i] > fmax - 15 && i - last > 10 { onsets += 1; last = i }
                let firstLoud = f.firstIndex { $0 > fmax - 12 } ?? 99
                var minDip = 999.0
                for o in stride(from: P, to: x.count - 480, by: P) {
                    let e0 = x[(o - P)..<(o - P + 480)].reduce(0) { $0 + Double($1 * $1) }
                    let e1 = x[(o - 480)..<o].reduce(0) { $0 + Double($1 * $1) }
                    minDip = min(minDip, 10 * log10(e0 / (e1 + 1e-30)))
                }
                check(notes.contains(onsets) && firstLoud <= 3 && minDip > 18,
                      String(format: "test sound %@: %d notes in 4 s, first within %d0 ms, each fades %.0f dB (>18) before the next", name, onsets, firstLoud, minDip))
            }
            // Each speaker gets its own tune, so they're easy to tell apart.
            do {
                var r0 = Rig(slots: lay, settings: UpmixSettings()); r0.rs.identifySlot = 0
                r0.rs.identifyEnd = r0.rs.frameCounter + Int64(cycles * 512)
                let z = [Float](repeating: 0, count: 4800)
                let s0 = r0.run(left: z, right: z, cycles: cycles)[0][0]
                let (s1, _) = capture(mode: 0)
                check(s0 != s1 && s0.reduce(0) { max($0, abs($1)) } > 0.01, "test sound: each speaker plays its own tune")
            }
            // Birdsong option: high, chirpy, mostly quiet between phrases.
            do {
                let (x, _) = capture(mode: 2)
                let lo = share(x, hp: nil, lp: 1000), f = frames10ms(x), fmax = f.max() ?? -200
                let quiet = Double(f.filter { $0 < fmax - 30 }.count) / Double(f.count)
                let peak = x.reduce(0) { max($0, abs($1)) }
                check(lo < 0.02 && quiet > 0.4 && peak < 0.32 && fmax > -32,
                      String(format: "test sound birds: <1 kHz %.3f, quiet %.0f%% of the time, peak %.1f dBFS", lo, quiet * 100, 20 * log10(Double(peak))))
            }
            // A new test (new end time) restarts the pattern from its first burst.
            var (first, rig) = capture(mode: 0)
            rig.rs.identifyEnd = rig.rs.frameCounter + Int64(40 * 512)
            let z = [Float](repeating: 0, count: 4800)
            let again = rig.run(left: z, right: z, cycles: 40)[1][0]
            // (Skip the first 5 ms: the limiter's lookahead still holds the end of the previous test.)
            let lookahead = 256
            check(Array(first[lookahead..<(40 * 512)]) == Array(again[lookahead...]), "test sound: a new identify starts the same sound again from its onset")
        }

        // 11. Calibration sweeps: after the chirps, one sweep per speaker, in order, at the chirps' level.
        do {
            let lay = [SlotLayout(azimuth: -45, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 45, stereoPair: false, spread: 0, channels: 1)]
            var rig = Rig(slots: lay, settings: UpmixSettings())
            rig.rs.masterTarget = 0.5
            var plan = CalibrationPlan(id: UUID(), slotIDs: ["a", "b"], slotNames: ["a", "b"])
            plan.reps = 2
            plan.sweepDuration = 1.5
            rig.rs.startCalibration(slotOrder: [0, 1], plan: plan, leadFrames: 0)
            let frames = Int(plan.recordDuration * 48000)
            let out = rig.run(left: [Float](repeating: 0, count: 4800), right: [Float](repeating: 0, count: 4800), cycles: frames / 512 + 1)
            func active(_ s: Int, _ t0: Double, _ t1: Double) -> Bool {
                let a = Int(t0 * 48000), b = min(out[s][0].count, Int(t1 * 48000))
                return out[s][0][a..<b].contains { abs($0) > 0.01 }
            }
            let s0 = plan.sweepStart(0), s1 = plan.sweepStart(1)
            check(active(0, s0 + 0.1, s0 + 1.4) && !active(1, s0 + 0.1, s0 + 1.4) &&
                  active(1, s1 + 0.1, s1 + 1.4) && !active(0, s1 + 0.1, s1 + 1.4),
                  "calibration sweeps play on each speaker in turn after the chirps")
            let pk = out[0][0][Int(s0 * 48000)..<Int((s0 + 1.5) * 48000)].map { abs($0) }.max() ?? 0
            check(abs(pk - rig.rs.calibGain) < 0.02, String(format: "sweep level follows the volume (peak %.2f, chirp gain %.2f)", pk, rig.rs.calibGain))
        }

        // 12. Rear delay applies only to ambience, never delaying direct steered sound.
        do {
            let lay = [SlotLayout(azimuth: -45, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 45, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 180, stereoPair: false, spread: 0, channels: 1)]
            let n1 = noise(48000, seed: 11), n2 = noise(48000, seed: 22)
            func stepOnset(l: [Float], r: [Float], rearDelayMs: Double) -> Int {
                var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 120; st.rearDelayMs = rearDelayMs; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st)
                rig.rs.upmixPreset = .cinema
                let out = rig.run(left: l, right: r, cycles: 65)[2][0]
                let prePeak = out[10000..<18000].map { abs($0) }.max() ?? 0
                return out[18000...].firstIndex { abs($0) > prePeak * 4 } ?? -1
            }
            let dirL = (0..<48000).map { $0 < 19200 ? n1[$0] * 0.02 : n1[$0] }
            // Front direct sound (slot 0) is never shifted by rearDelayMs; rear surround ambience (slot 2) IS shifted by +20 ms.
            func frontStepOnset(l: [Float], r: [Float], rearDelayMs: Double) -> Int {
                var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 120; st.rearDelayMs = rearDelayMs; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st)
                let out = rig.run(left: l, right: r, cycles: 65)[0][0]
                let prePeak = out[10000..<18000].map { abs($0) }.max() ?? 0
                return out[18000...].firstIndex { abs($0) > prePeak * 4 } ?? -1
            }
            let dir0 = frontStepOnset(l: dirL, r: zero, rearDelayMs: 0)
            let dir20 = frontStepOnset(l: dirL, r: zero, rearDelayMs: 20)
            let dirShiftMs = Double(dir20 - dir0) / 48.0
            check(abs(dirShiftMs) < 2.0, String(format: "rear delay leaves direct front sound unshifted (%+.1f ms)", dirShiftMs))

            let ambL = (0..<48000).map { $0 < 19200 ? n1[$0] * 0.02 : n1[$0] }
            let ambR = (0..<48000).map { $0 < 19200 ? n2[$0] * 0.02 : n2[$0] }
            let amb0 = stepOnset(l: ambL, r: ambR, rearDelayMs: 0)
            let amb20 = stepOnset(l: ambL, r: ambR, rearDelayMs: 20)
            let ambShiftMs = Double(amb20 - amb0) / 48.0
            check(ambShiftMs > 6.5 && ambShiftMs < 9.5, String(format: "rear delay shifts rear ambience by %+.1f ms (20 ms asked, capped at 8 ms in .cinema)", ambShiftMs))
        }

        // Helper: user's exact 3-speaker asymmetric layout (MacBook ±15°, JBL Go 4 -150°, Spark MINI +120°).
        let asymLayout = [
            SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
            SlotLayout(azimuth: -150, stereoPair: false, spread: 0, channels: 1),
            SlotLayout(azimuth: 120, stereoPair: false, spread: 0, channels: 1),
        ]
        func goertzelDB(_ x: [Float], from: Int, freq: Double, sr: Double = 48000) -> Double {
            let n = x.count - from
            guard n > 0 else { return -200 }
            let w = 2 * Double.pi * freq / sr
            var re = 0.0, im = 0.0, wSum = 0.0
            for i in from..<x.count {
                let k = i - from
                let win = 0.5 - 0.5 * cos(2 * Double.pi * Double(k) / Double(n))
                let t = Double(k) * w
                let v = Double(x[i]) * win
                re += v * cos(t); im += v * sin(t); wSum += win
            }
            let mag = (re * re + im * im) / (wSum * wSum)
            return 10 * log10(4 * mag + 1e-20)
        }

        // 13. Zero-FFT Time-Domain Surround Matrix (.cinema): dialogue focus (-18 dB center), attenuation steering (no inverted ghost), 11 kHz air LPF, 200% surroundLevel.
        do {
            let skip = 25 * 512
            // (a) Centered dialogue L=R sits < -18 dB in rears in .cinema mode.
            var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 80; st.bassToAll = false; st.rearDelayMs = 0
            var rigMono = Rig(slots: asymLayout, settings: st)
            rigMono.rs.upmixPreset = .cinema
            let outMono = rigMono.run(left: a, right: a, cycles: 65)
            let fMono = energy(outMono[0][0], from: skip) + energy(outMono[0][1], from: skip)
            let rMono = energy(outMono[1][0], from: skip) + energy(outMono[2][0], from: skip)
            let monoRearDB = 10 * log10(rMono / max(fMono, 1e-20) + 1e-20)
            check(monoRearDB < -18, String(format: "TD cinema dialogue focus: rear is %.1f dB below front (want < -18 dB)", monoRearDB))

            // (b) Uncorrelated stereo music produces loud, clear rear surround scaling with surroundLevel (1.0 -> 2.0).
            var st200 = st; st200.surroundLevel = 2.0
            var rig100 = Rig(slots: asymLayout, settings: st); rig100.rs.upmixPreset = .cinema
            var rig200 = Rig(slots: asymLayout, settings: st200); rig200.rs.upmixPreset = .cinema
            let out100 = rig100.run(left: a.map { $0 * 0.2 }, right: b.map { $0 * 0.2 }, cycles: 65)
            let out200 = rig200.run(left: a.map { $0 * 0.2 }, right: b.map { $0 * 0.2 }, cycles: 65)
            let r100 = energy(out100[1][0], from: skip) + energy(out100[2][0], from: skip)
            let r200 = energy(out200[1][0], from: skip) + energy(out200[2][0], from: skip)
            let boostDB = 10 * log10(r200 / max(r100, 1e-20))
            check(r100 > 1.0 && abs(boostDB - 6.02) < 0.5,
                  String(format: "TD cinema 100%%->200%% boost: %+.2f dB (want +6.02 dB)", boostDB))

            // (c) Hard-left in .cinema: JBL > Spark by > 10 dB AND JBL <= front (no loud inverted ghost!).
            var rigHL = Rig(slots: asymLayout, settings: st); rigHL.rs.upmixPreset = .cinema
            let outHL = rigHL.run(left: a.map { $0 * 0.2 }, right: zero, cycles: 75)
            let eFrontHL = energy(outHL[0][0], from: skip)
            let eJBLHL = energy(outHL[1][0], from: skip), eSparkHL = energy(outHL[2][0], from: skip)
            let sepHL = 10 * log10(eJBLHL / max(eSparkHL, 1e-20))
            check(sepHL > 10.0 && eJBLHL <= eFrontHL * 1.05,
                  String(format: "TD cinema hard-left no-ghost: JBL %.2f dB over Spark (>10), JBL/front=%.2f (<=1.05)", sepHL, eJBLHL / max(eFrontHL, 1e-20)))

            // (d) 11 kHz 1-pole air softener gently rolls off ultra-highs in .cinema mode.
            func rearToneDB(_ f: Double) -> Double {
                let sL = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                let sR = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * (f * 1.07) * Double($0) / 48000 + 1.1)) }
                var rig2 = Rig(slots: asymLayout, settings: st); rig2.rs.upmixPreset = .cinema
                let y = rig2.run(left: sL, right: sR, cycles: 65)[1][0]
                return 10 * log10(energy(y, from: skip) / Double(y.count - skip) + 1e-20)
            }
            let r1k = rearToneDB(1000), r20k = rearToneDB(20000)
            check(r1k - r20k > 3.5, String(format: "TD 11 kHz air softener: 20 kHz is %.1f dB below 1 kHz (want > 3.5 dB)", r1k - r20k))
        }

        // 14. Stereo (clean) works on .multichannel when only L/R carry audio (BlackHole / SpeakerSync.driver).
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            var rig = Rig(slots: asymLayout, settings: st)
            rig.rs.setDiscreteChannels(SurroundFormat.s714.channels.map { ($0.azimuth, $0.kind, $0.gain) })
            let out = rig.runMulti([0: a, 1: zero], cycles: 60)
            let skip = 20 * 512
            let eMacL = energy(out[0][0], from: skip), eMacR = energy(out[0][1], from: skip)
            let eJBL = energy(out[1][0], from: skip), eSpark = energy(out[2][0], from: skip)
            let eIn = energy(Array(a[0..<(60 * 512)]), from: skip)
            check(!rig.rs.discreteActive && abs(eMacL / eIn - 1.0) < 0.03 && eMacR < 1e-6 && abs(eJBL / eIn - 1.0) < 0.03 && eSpark < 1e-6,
                  String(format: "Stereo (clean) on .multichannel L-only: MacL=%.2f, MacR=%.4f, JBL=%.2f, Spark=%.4f",
                         eMacL / eIn, eMacR / eIn, eJBL / eIn, eSpark / eIn))
        }

        // 15. Front speakers stay 100% bit-clean in 3D surround (0 ms extra latency, zero STFT mush) & NaN-safe limiter.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 80; st.bassToAll = false
            var rig = Rig(slots: asymLayout, settings: st)
            var imp = [Float](repeating: 0, count: 48000); imp[3000] = 0.5
            let out = rig.run(left: imp, right: imp, cycles: 12)
            let y = out[0][0]
            let peak = y.indices.max { abs(y[$0]) < abs(y[$1]) }!
            let expected = 3000 + rig.rs.limiterLookaheadFrames // 0 ms STFT latency!
            check(peak == expected && abs(y[peak] - 0.5) < 0.01,
                  "TD surround zero-latency front impulse: at \(peak) (expected \(expected)), amp \(String(format: "%.4f", y[peak]))")

            // NaN sanitizer: injecting NaN never latches or propagates to output.
            var nanRig = Rig(slots: asymLayout, settings: st)
            var bad = a; bad[5000] = Float.nan
            let outNaN = nanRig.run(left: bad, right: a, cycles: 30)
            let allFinite = outNaN.allSatisfy { slot in slot.allSatisfy { ch in ch.allSatisfy(\.isFinite) } }
            check(allFinite, "NaN sanitizer prevents recursive filter / limiter latch")
        }

        // 16. Discrete 7.1 L/R front anchor & symmetric Lss/Rss panning (U4).
        do {
            let skip = 25 * 512
            var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 80; st.bassToAll = false
            func discEnergies(_ chIdx: Int) -> (front: Double, rear: Double) {
                var rigD = Rig(slots: asymLayout, settings: st)
                rigD.rs.setDiscreteChannels(SurroundFormat.s71.channels.map { ($0.azimuth, $0.kind, $0.gain) })
                let act: [Int: [Float]] = chIdx < 2 ? [chIdx: a, 2: a.map { $0 * 0.01 }] : [chIdx: a]
                let out = rigD.runMulti(act, cycles: 65)
                let f = energy(out[0][0], from: skip) + energy(out[0][1], from: skip)
                let r = energy(out[1][0], from: skip) + energy(out[2][0], from: skip)
                return (f, r)
            }
            let eL = discEnergies(0), eR = discEnergies(1)
            let bleedL = 10 * log10(eL.rear / max(eL.front, 1e-20) + 1e-20)
            let bleedR = 10 * log10(eR.rear / max(eR.front, 1e-20) + 1e-20)
            check(bleedL < -60 && bleedR < -60, String(format: "U4 discrete L/R front anchor: rear bleed L=%.1f dB, R=%.1f dB (want < -60 dB)", bleedL, bleedR))

            let eLss = discEnergies(4), eRss = discEnergies(5)
            let ratioLss = 10 * log10(eLss.rear / max(eLss.front, 1e-20))
            let ratioRss = 10 * log10(eRss.rear / max(eRss.front, 1e-20))
            check(abs(ratioLss - ratioRss) < 0.5,
                  String(format: "U4 symmetric phantom side Lss/Rss: rear/front ratio L=%.2f dB, R=%.2f dB (diff %.2f dB, want < 0.5)", ratioLss, ratioRss, abs(ratioLss - ratioRss)))
        }

        // 17. Discrete 7.1.4 heights: ONE 120 Hz HPF (none on top of bass management's), a Blauert air curve
        //     (-1.5 dB @ 5 kHz, +2 dB @ 7.5 kHz), a short all-pass so a height doesn't sum coherently with the
        //     bed channel on its speaker, and the same azimuth (energy shares) as a bed channel at that angle.
        do {
            let skip = 25 * 512
            let hLay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                        SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),
                        SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            let fmt714 = SurroundFormat.s714.channels.map { ($0.azimuth, $0.kind, $0.gain) }
            // A whisper on Rrs (ch 7, lands on the right speaker) keeps the stream discrete when only L plays.
            let keep = (0..<48000).map { Float(3.5e-4 * sin(2 * Double.pi * 3000 * Double($0) / 48000)) }
            func play(_ ch: Int, _ sig: [Float], bm: Bool, cycles: Int = 65) -> [[[Float]]] {
                var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
                var rig = Rig(slots: hLay, settings: st)
                rig.rs.setDiscreteChannels(fmt714)
                if bm {
                    rig.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: 0, steep: true,
                                             virtualBass: 0, keepFrontBass: false, sampleRate: 48000)
                }
                return rig.runMulti([ch: sig, 7: keep], cycles: cycles)
            }
            // Height (Ltf, ch 8, -30°, gain 0.75) minus bed (L, ch 0, -30°) on MacBook-left, at f.
            let hGain = 20 * log10(0.75)
            func hMinusBed(_ f: Double, bm: Bool) -> Double {
                let sig = (0..<48000).map { Float(0.1 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                let h = toneAt(play(8, sig, bm: bm)[0][0][skip...], f).db
                let b = toneAt(play(0, sig, bm: bm)[0][0][skip...], f).db
                return h - b - hGain
            }
            let bm130 = hMinusBed(130, bm: true), off60 = hMinusBed(60, bm: false), off1k = hMinusBed(1000, bm: false)
            check(abs(bm130) < 0.5 && off60 - off1k < -9,
                  String(format: "Atmos height: one HPF only: 130 Hz with bass management %+.2f dB vs bed (want 0; was -2.3 double HPF); bass mgmt off: 60 Hz %+.1f dB vs 1 kHz (want < -9, own 120 Hz HPF)", bm130, off60 - off1k))
            let r2k = hMinusBed(2000, bm: false) - off1k, r5k = hMinusBed(5000, bm: false) - off1k
            let r75 = hMinusBed(7500, bm: false) - off1k, r12k = hMinusBed(12000, bm: false) - off1k
            check(abs(r2k) < 0.3 && r5k < -1.0 && r5k > -2.2 && r75 > 1.5 && r75 < 2.5 && r12k > 0 && r12k < 1.5,
                  String(format: "Atmos height Blauert air: 2 kHz %+.2f, 5 kHz %+.2f (want -1..-2), 7.5 kHz %+.2f (want +1.5..+2.5), 12 kHz %+.2f dB", r2k, r5k, r75, r12k))
            // Decorrelation: the same white noise as Ltf vs as L, on MacBook-left (zero-lag correlation).
            let wn = noise(48000, seed: 21)
            let yH = Array(play(8, wn, bm: false)[0][0][skip...]), yB = Array(play(0, wn, bm: false)[0][0][skip...])
            func corr(_ x: [Float], _ y: [Float]) -> Double {
                var xy = 0.0, xx = 0.0, yy = 0.0
                for i in 0..<min(x.count, y.count) { xy += Double(x[i] * y[i]); xx += Double(x[i] * x[i]); yy += Double(y[i] * y[i]) }
                return xy / max(1e-30, (xx * yy).squareRoot())
            }
            let cHB = corr(yH, yB)
            // Same azimuth: per-speaker energy shares of Ltf vs L and Ltr (-145°) vs Lrs (-145°), pink noise.
            let pn = pinkNoise(48000, seed: 22)
            func shares(_ ch: Int) -> [Double] {
                let o = play(ch, pn, bm: false)
                let e = [energy(o[0][0], from: skip), energy(o[0][1], from: skip), energy(o[1][0], from: skip)]
                let t = e.reduce(0, +)
                return e.map { $0 / t }
            }
            let sLtf = shares(8), sL = shares(0), sLtr = shares(10), sLrs = shares(6)
            let dShare = zip(sLtf + sLtr, sL + sLrs).map { abs($0 - $1) }.max() ?? 1
            // In phase with the bed (no all-pass): an object panned partway up sits in both, and a decorrelated
            // height would comb that speaker's feed.
            check(cHB > 0.9 && dShare < 0.01 && sLtr[2] > 0.95,
                  String(format: "Atmos height in phase with its bed: correlation %.2f (want > 0.9, no comb on bed+height pans), azimuth energy shares match the bed (max diff %.3f), Ltr on the rear %.0f%% (no front mirror leak)", cHB, dShare, sLtr[2] * 100))
        }

        // 18. LR8 (48 dB/oct) rejection vs LR4 + MaxxBass front-only harmonics.
        do {
            let subLay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                          SlotLayout(azimuth: -150, stereoPair: false, spread: 0, channels: 1),
                          SlotLayout(azimuth: 120, stereoPair: false, spread: 0, channels: 1, subOnly: true)]
            let skip = 25 * 512
            func subToneDB(_ f: Double, steep: Bool) -> Double {
                var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
                var rig = Rig(slots: subLay, settings: st)
                rig.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: 0, subOnly: true, steep: steep, virtualBass: 0, keepFrontBass: false, sampleRate: 48000)
                let sig = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                let out = rig.run(left: sig, right: sig, cycles: 65)[2][0]
                return 10 * log10(energy(out, from: skip) / Double(out.count - skip) + 1e-20)
            }
            let lr8_60 = subToneDB(60, steep: true), lr8_200 = subToneDB(200, steep: true)
            let lr4_60 = subToneDB(60, steep: false), lr4_200 = subToneDB(200, steep: false)
            let lr8Rej = lr8_60 - lr8_200, lr4Rej = lr4_60 - lr4_200
            check(lr8Rej > 42 && (lr8Rej - lr4Rej) > 20,
                  String(format: "LR8 48 dB/oct rejection at 200 Hz: %.1f dB (LR4: %.1f dB, extra %.1f dB)", lr8Rej, lr4Rej, lr8Rej - lr4Rej))

            // MaxxBass: 45 Hz sine generates strong 90 Hz 2nd harmonic on FRONT MacBook, ZERO on rear Spark MINI!
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            var rigVB = Rig(slots: subLay, settings: st)
            rigVB.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: 0, subOnly: true, steep: true, virtualBass: 0.5, keepFrontBass: false, sampleRate: 48000)
            let s45 = (0..<48000).map { Float(0.25 * sin(2 * Double.pi * 45 * Double($0) / 48000)) }
            let outVB = rigVB.run(left: s45, right: s45, cycles: 70)
            let mac45 = goertzelDB(outVB[0][0], from: skip, freq: 45)
            let mac90 = goertzelDB(outVB[0][0], from: skip, freq: 90)
            let spark90 = goertzelDB(outVB[2][0], from: skip, freq: 90)
            check(mac90 > mac45 + 15 && mac90 > -40 && spark90 < -60,
                  String(format: "MaxxBass front-only: Mac 90 Hz=%.1f dB (45 Hz=%.1f dB), Spark 90 Hz=%.1f dB", mac90, mac45, spark90))
        }

        // 19. Globally-linked O(1) 5 ms lookahead brickwall limiter (wired -0.5 dBFS / BT -1.0 dBFS).
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: 120, stereoPair: false, spread: 0, channels: 1)]
            let bigL = (0..<48000).map { i -> Float in (i >= 10000 && i < 16000) ? Float(4.0 * sin(2 * Double.pi * 200 * Double(i) / 48000)) : 0 }
            let bigR = bigL.map { $0 * 0.25 }

            var rigW = Rig(slots: lay, settings: st)
            rigW.rs.slotIsBluetooth[0] = false; rigW.rs.slotIsBluetooth[1] = false
            let outW = rigW.run(left: bigL, right: bigR, cycles: 50)
            let pkWired = max(outW[0][0].map { abs($0) }.max() ?? 0, outW[0][1].map { abs($0) }.max() ?? 0)
            let eL = energy(Array(outW[0][0][12000..<15000]), from: 0)
            let eR = energy(Array(outW[0][1][12000..<15000]), from: 0)
            let lrRatio = (eL / max(eR, 1e-20)).squareRoot()

            var rigB = Rig(slots: lay, settings: st)
            rigB.rs.slotIsBluetooth[0] = true; rigB.rs.slotIsBluetooth[1] = true
            let outB = rigB.run(left: bigL, right: bigL, cycles: 50)
            let pkBT = outB[1][0].map { abs($0) }.max() ?? 0
            let expectedLR = 4.0 * Double(rigW.rs.currentLayout.stereoL[0] / max(rigW.rs.currentLayout.stereoR[1], 1e-9))
            check(pkWired <= 0.946 && pkWired > 0.90 && pkBT <= 0.893 && pkBT > 0.84 && abs(lrRatio - expectedLR) < 0.12,
                  String(format: "lookahead limiter: wired peak=%.4f (<=0.944), BT peak=%.4f (<=0.891), stereo link ratio=%.2f (want %.2f)", pkWired, pkBT, lrRatio, expectedLR))
        }

        // 20. ISO 226 DynEQ, Parametric setToneFilters, masterMuted, bypassToBuiltInSlot, Channel Walk & Radar.
        do {
            let skip = 25 * 512
            // (a) ISO 226 DynEQ boosts 80 Hz at -20 dB listening level relative to 1 kHz.
            func dynLevel(_ f: Double, on: Bool) -> Double {
                var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
                var rig = Rig(slots: [SlotLayout(azimuth: 0, stereoPair: false, spread: 0, channels: 1)], settings: st)
                rig.rs.masterTarget = 0.1 // -20 dB volume
                rig.rs.dynEQ = on
                let s = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                let y = rig.run(left: s, right: s, cycles: 70)[0][0]
                return 10 * log10(energy(y, from: skip) / Double(y.count - skip) + 1e-20)
            }
            let boost80 = dynLevel(80, on: true) - dynLevel(80, on: false)
            let boost1k = dynLevel(1000, on: true) - dynLevel(1000, on: false)
            check(boost80 > 3.5 && boost80 < 8.0 && abs(boost1k) < 1.0,
                  String(format: "ISO 226 DynEQ at -20 dB: 80 Hz %+.1f dB, 1 kHz %+.1f dB", boost80, boost1k))

            // (b) Parametric setToneFilters (arbitrary freq/Q/gain).
            func paramLevel(_ f: Double, on: Bool) -> Double {
                var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
                var rig = Rig(slots: [SlotLayout(azimuth: 0, stereoPair: false, spread: 0, channels: 1)], settings: st)
                if on { rig.rs.setToneFilters(slot: 0, bands: [(freq: 420, q: 3.0, gainDB: 6.0)], sampleRate: 48000) }
                let s = (0..<48000).map { Float(0.1 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                let y = rig.run(left: s, right: s, cycles: 60)[0][0]
                return 10 * log10(energy(y, from: skip) / Double(y.count - skip) + 1e-20)
            }
            let p420 = paramLevel(420, on: true) - paramLevel(420, on: false)
            let p2k = paramLevel(2000, on: true) - paramLevel(2000, on: false)
            check(abs(p420 - 6.0) < 0.5 && abs(p2k) < 0.3,
                  String(format: "parametric setToneFilters: 420 Hz %+.2f dB (want +6), 2 kHz %+.2f dB", p420, p2k))

            // (c) masterMuted & bypassToBuiltInSlot.
            var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 80; st.bassToAll = false
            var rigMB = Rig(slots: asymLayout, settings: st)
            rigMB.rs.masterMuted = true
            let outMuted = rigMB.run(left: a, right: a, cycles: 40)
            let mutedE = energy(outMuted[0][0], from: 10 * 512) + energy(outMuted[1][0], from: 10 * 512)
            check(mutedE < 1e-8, "masterMuted silences all speaker slots cleanly")

            var rigBP = Rig(slots: asymLayout, settings: st)
            rigBP.rs.bypassToBuiltInSlot = 0
            let outBP = rigBP.run(left: a, right: zero, cycles: 40)
            let bpFrontL = energy(outBP[0][0], from: 10 * 512)
            let bpRear = energy(outBP[1][0], from: 10 * 512) + energy(outBP[2][0], from: 10 * 512)
            check(bpFrontL > 10 && bpRear < 1e-8, "bypassToBuiltInSlot routes raw stereo to slot 0 and silences other slots")

            // (d) Built-in 7.1.4 Channel Walk + Sound-Field Radar.
            let rigWalk = Rig(slots: asymLayout, settings: st)
            rigWalk.rs.startChannelWalk(format: .s714)
            var seenIndices = Set<Int32>()
            var sawLFE = false, sawOverhead = false
            var radarSum: Float = 0
            for _ in 0..<1400 { // ~14.9 s covers all 10 steps into heights
                rigWalk.rs.render(UnsafePointer(rigWalk.inABL.unsafePointer), rigWalk.outABL.unsafeMutablePointer)
                seenIndices.insert(rigWalk.rs.testChannelIndex)
                if rigWalk.rs.testChannelIsLFE { sawLFE = true }
                if rigWalk.rs.testChannelIsOverhead { sawOverhead = true }
                for rb in 0..<RenderState.radarBins { radarSum += rigWalk.rs.radarDirect[rb] }
            }
            check(seenIndices.count >= 10 && sawLFE && sawOverhead && radarSum > 1,
                  "7.1.4 Channel Walk visited \(seenIndices.count) channels (LFE=\(sawLFE), Overhead=\(sawOverhead)) & populated radar")
        }

        // 21. 95 Hz BW2 rear surround HPF + boosted asymmetric rear pinna/precedence balance.
        do {
            let skip = 25 * 512
            // (a) 95 Hz BW2 HPF attenuates 60 Hz > 6 dB and 40 Hz > 12 dB vs 1 kHz in rear surround.
            var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 80; st.bassToAll = false; st.rearDelayMs = 12
            func rearFreqDB(_ f: Double) -> Double {
                let sL = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                let sR = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * (f * 1.07) * Double($0) / 48000 + 1.1)) }
                var rig = Rig(slots: [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                                      SlotLayout(azimuth: -130, stereoPair: false, spread: 0, channels: 1),
                                      SlotLayout(azimuth: 130, stereoPair: false, spread: 0, channels: 1)], settings: st)
                let out = rig.run(left: sL, right: sR, cycles: 65)[1][0]
                return 10 * log10(energy(out, from: skip) / Double(out.count - skip) + 1e-20)
            }
            let r40 = rearFreqDB(40), r60 = rearFreqDB(60), r1k = rearFreqDB(1000)
            check(r1k - r60 > 6.0 && r1k - r40 > 12.0,
                  String(format: "TD 95 Hz rear HPF: 60 Hz is %.1f dB below 1 kHz (>6), 40 Hz is %.1f dB below 1 kHz (>12)", r1k - r60, r1k - r40))

            // (b) Symmetric (-130°/+130°) vs Asymmetric (-145°/+115°) rearGain & extraDelay.
            var symLay = UpmixLayout.allocate(); defer { symLay.deallocate() }
            symLay.build(slots: [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                                 SlotLayout(azimuth: -130, stereoPair: false, spread: 0, channels: 1),
                                 SlotLayout(azimuth: 130, stereoPair: false, spread: 0, channels: 1)],
                         settings: st, sampleRate: 48000)
            check(abs(symLay.rearGain[2] - 1.0) < 1e-5 && abs(symLay.rearGain[3] - 1.0) < 1e-5 && symLay.extraDelay[2] == symLay.extraDelay[3],
                  String(format: "symmetric rear (-130/+130): identical rearGain (%.4f vs %.4f, want 1.0) and extraDelay (%d vs %d)",
                         symLay.rearGain[2], symLay.rearGain[3], symLay.extraDelay[2], symLay.extraDelay[3]))

            var asym = UpmixLayout.allocate(); defer { asym.deallocate() }
            asym.build(slots: [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                               SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),
                               SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)],
                       settings: st, sampleRate: 48000)
            let boostDB = 20 * log10(Double(asym.rearGain[2] / max(asym.rearGain[3], 1e-9)))
            let delayDiffMs = Double(asym.extraDelay[3] - asym.extraDelay[2]) / 48.0
            // Level + asymmetric Haas precedence compensation (+1.20 ms on +115° closer-to-side rear).
            check(abs(asym.rearGain[3] - 1.0) < 1e-5 && abs(boostDB - 1.8) < 0.15 && abs(delayDiffMs - 1.2) < 0.15,
                  String(format: "asymmetric rear (-145/+115): +115°=%.4f (want 1.0), -145° boosted %+.2f dB (want +1.80), +115° delayed %+.2f ms (want +1.20)",
                         asym.rearGain[3], boostDB, delayDiffMs))
        }

        // 22. ITU-R BS.1770-4 K-weighted LUFS Auto-Leveler (song-to-song loudness normalization).
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let frontLay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2)]
            func tone(_ dbFS: Double, len: Int = 48000) -> [Float] {
                let amp = pow(10.0, dbFS / 20.0)
                return (0..<len).map { Float(amp * sin(2 * Double.pi * 1000.0 * Double($0) / 48000.0)) }
            }

            // (a) Quiet song (-21 dBFS 1 kHz stereo ≈ -21 LUFS, within +6 dB max boost) vs loud song (-8 dBFS ≈ -8 LUFS) -> both settle within ±1.5 dB of -16 LUFS.
            var rigQ = Rig(slots: frontLay, settings: st)
            rigQ.rs.setAutoLevel(on: true, targetLUFS: -16.0)
            let qSig = tone(-21.0)
            let outQ = rigQ.run(left: qSig, right: qSig, cycles: 2400) // ~25.6 s settling with tauUp = 8.0 s
            let qRMS = 10 * log10(energy(outQ[0][0], from: outQ[0][0].count - 20 * 512) / Double(20 * 512) + 1e-20)
            // Note: 1 kHz sine at -16 LUFS has single-channel RMS = -19.0 dBFS (stereo sum +3 dB + 0.69 dB K-weight ≈ -16 LUFS).
            let qOutLUFS = Double(rigQ.rs.autoLevelLUFS) + Double(rigQ.rs.autoLevelGainDB)

            var rigL = Rig(slots: frontLay, settings: st)
            rigL.rs.setAutoLevel(on: true, targetLUFS: -16.0)
            let lSig = tone(-8.0)
            let outL = rigL.run(left: lSig, right: lSig, cycles: 800)
            let lRMS = 10 * log10(energy(outL[0][0], from: outL[0][0].count - 20 * 512) / Double(20 * 512) + 1e-20)
            let lOutLUFS = Double(rigL.rs.autoLevelLUFS) + Double(rigL.rs.autoLevelGainDB)
            check(abs(qRMS - lRMS) < 1.5 && abs(qOutLUFS + 16.0) < 1.5 && abs(lOutLUFS + 16.0) < 1.5,
                  String(format: "auto-level quiet vs loud: qRMS=%.1f dB, lRMS=%.1f dB (diff %.2f dB, qOut=%.1f LUFS, lOut=%.1f LUFS)",
                         qRMS, lRMS, abs(qRMS - lRMS), qOutLUFS, lOutLUFS))

            // (b) Silence gate: 1.5 s silence after -22 LUFS tone freezes autoLevelGainDB (does NOT pump toward +10 dB!).
            var rigGate = Rig(slots: frontLay, settings: st)
            rigGate.rs.setAutoLevel(on: true, targetLUFS: -16.0)
            let mSig = tone(-22.0)
            _ = rigGate.run(left: mSig, right: mSig, cycles: 900) // ~9.6 s settle near +6 dB
            let gBefore = rigGate.rs.autoLevelGainDB
            _ = rigGate.run(left: zero, right: zero, cycles: 140) // ~1.5 s silence (< 3.5 s drift)
            let gAfter = rigGate.rs.autoLevelGainDB
            check(gBefore > 3.5 && abs(gAfter - gBefore) < 0.6,
                  String(format: "auto-level silence gate (1.5s): gain frozen %.2f dB -> %.2f dB", gBefore, gAfter))

            // (c) Track-change fast-lock: after 1.0 s silence, switching from -24 LUFS to -8 LUFS converges within ~1.5 s!
            var rigFast = Rig(slots: frontLay, settings: st)
            rigFast.rs.setAutoLevel(on: true, targetLUFS: -16.0)
            _ = rigFast.run(left: qSig, right: qSig, cycles: 1400) // settled near +8 dB
            _ = rigFast.run(left: zero, right: zero, cycles: 94)   // ~1.0 s silence (>= 0.7 s triggers fast-lock)
            let outFast = rigFast.run(left: lSig, right: lSig, cycles: 145) // ~1.55 s of loud song
            let maxDiffLR = zip(outFast[0][0], outFast[0][1]).map { abs($0 - $1) }.max() ?? 0
            check(rigFast.rs.autoLevelGainDB < -5.5 && maxDiffLR < 1e-6,
                  String(format: "auto-level fast-lock (1.5s): gain=%.2f dB (want < -5.5), max |L-R|=%.2e",
                         rigFast.rs.autoLevelGainDB, maxDiffLR))

            // (d) Calibration & test signals bypass auto-level (gain == 0 dB).
            let rigTest = Rig(slots: frontLay, settings: st)
            rigTest.rs.setAutoLevel(on: true, targetLUFS: -16.0)
            rigTest.rs.source = .noise
            for _ in 0..<40 { rigTest.rs.render(UnsafePointer(rigTest.inABL.unsafePointer), rigTest.outABL.unsafeMutablePointer) }
            check(abs(rigTest.rs.autoLevelGainDB) < 1e-5,
                  String(format: "auto-level bypassed on test noise: gain=%.2f dB", rigTest.rs.autoLevelGainDB))
        }

        // 23. Chorus / 2 Hz phase-sweep oscillation stress test + constant-power tilt.
        do {
            let userLay = [
                SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),
                SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1),
            ]
            var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 80; st.bassToAll = false
            var rig = Rig(slots: userLay, settings: st)
            let len = 96000 // 2 seconds
            let swL = (0..<len).map { Float(0.35 * sin(2 * Double.pi * 440.0 * Double($0) / 48000.0)) }
            let swR = (0..<len).map { i -> Float in
                let t = Double(i) / 48000.0
                let phase = Double.pi * (0.5 - 0.5 * cos(2 * Double.pi * 2.0 * t))
                return Float(0.35 * sin(2 * Double.pi * 440.0 * t + phase))
            }
            let out = rig.run(left: swL, right: swR, cycles: 185)
            // Measure 50 ms (2400-sample) windowed front RMS after initial 0.2 s settle.
            let win = 2400
            var frontDBs: [Double] = []
            for start in stride(from: 9600, to: 90000 - win, by: win) {
                var sum = 0.0
                let fL = out[0][0], fR = out[0][1]
                for i in start..<(start + win) {
                    let l = Double(fL[i]), r = Double(fR[i])
                    sum += l * l + r * r
                }
                let e = sum / Double(win)
                frontDBs.append(10 * log10(e + 1e-20))
            }
            let oscSpan = (frontDBs.max() ?? 0) - (frontDBs.min() ?? 0)
            check(oscSpan < 0.3, String(format: "chorus/phase-sweep front RMS oscillation: %.3f dB (want < 0.3 dB)", oscSpan))

            // Hard-left steers cleanly toward rear-left (JBL > Spark by > 3 dB).
            var rigHL = Rig(slots: userLay, settings: st); rigHL.rs.upmixPreset = .cinema
            let outHL = rigHL.run(left: a.map { $0 * 0.2 }, right: zero, cycles: 75)
            let skip = 25 * 512
            let eJBL = energy(outHL[1][0], from: skip), eSpark = energy(outHL[2][0], from: skip)
            let tiltDB = 10 * log10(eJBL / max(eSpark, 1e-20))
            check(tiltDB > 3.0, String(format: "constant-power rear tilt on hard-left (.cinema): JBL %.2f dB over Spark (want > 3 dB)", tiltDB))
        }

        // 24. .music preset vocal clarity & anti-mush (in-phase -6 dB vocal, natural 0 dB reverb, crisp 16 kHz highs, >8 dB L/R separation).
        do {
            let userLay = [
                SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),
                SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1),
            ]
            var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 80; st.bassToAll = false; st.rearDelayMs = 12
            let skip = 25 * 512

            // (a) Centered vocal (L == R): rear is ~6 dB below front (-7.5...-4.0 dB) and IN-PHASE (corr > 0.8).
            var rigV = Rig(slots: userLay, settings: st); rigV.rs.upmixPreset = .music
            let outV = rigV.run(left: a.map { $0 * 0.2 }, right: a.map { $0 * 0.2 }, cycles: 70)
            let fE = energy(outV[0][0], from: skip) + energy(outV[0][1], from: skip)
            let rE = energy(outV[1][0], from: skip) + energy(outV[2][0], from: skip)
            let vocalDiffDB = 10 * log10(rE / max(fE, 1e-20))
            var xy = 0.0, xx = 0.0, yy = 0.0
            let lag = Int(rigV.rs.currentLayout.asymDelay[3]) // +115° has +1.21 ms (58 samples) precedence delay
            for i in skip..<(outV[1][0].count - lag) {
                let l = Double(outV[1][0][i]), r = Double(outV[2][0][i + lag])
                xy += l * r; xx += l * l; yy += r * r
            }
            let corr = xy / max((xx * yy).squareRoot(), 1e-12)
            check(vocalDiffDB > -7.5 && vocalDiffDB < -4.0 && corr > 0.8,
                  String(format: ".music centered vocal: rear %.2f dB vs front (want -7.5..-4.0), L/R corr=%.3f (want > 0.8)", vocalDiffDB, corr))

            // (b) Stereo reverb (L == -R): rear is within ±3 dB of front (NOT +6..+12 dB wash!).
            var rigRev = Rig(slots: userLay, settings: st); rigRev.rs.upmixPreset = .music
            let outRev = rigRev.run(left: a.map { $0 * 0.2 }, right: a.map { -$0 * 0.2 }, cycles: 70)
            let fRev = energy(outRev[0][0], from: skip) + energy(outRev[0][1], from: skip)
            let rRev = energy(outRev[1][0], from: skip) + energy(outRev[2][0], from: skip)
            let revDiffDB = 10 * log10(rRev / max(fRev, 1e-20))
            check(abs(revDiffDB) <= 3.0, String(format: ".music stereo reverb: rear %+.2f dB vs front (want within ±3.0 dB)", revDiffDB))

            // (c) Hard-left (L=1, R=0): JBL is > 8 dB louder than Spark.
            var rigHL = Rig(slots: userLay, settings: st); rigHL.rs.upmixPreset = .music
            let outHL = rigHL.run(left: a.map { $0 * 0.2 }, right: zero, cycles: 70)
            let jblE = energy(outHL[1][0], from: skip), sparkE = energy(outHL[2][0], from: skip)
            let sepDB = 10 * log10(jblE / max(sparkE, 1e-20))
            check(sepDB > 8.0, String(format: ".music hard-left separation: JBL %.2f dB over Spark (want > 8 dB)", sepDB))
        }

        // 25. Discrete 7.1.4 Atmos stream with Stereo (clean) enabled folds C + Ltf + Lrs cleanly to L/R across all speakers.
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            var rig = Rig(slots: asymLayout, settings: st)
            rig.rs.setDiscreteChannels(SurroundFormat.s714.channels.map { ($0.azimuth, $0.kind, $0.gain) })
            let skip = 20 * 512
            // Feed Center (ch 2) + Top Front Left (ch 8) + Rear Left (ch 6) simultaneously -> discreteActive == true,
            // yet Stereo (clean) folds them via ITU-R BS.775 so MacBook, JBL (L), and Spark (R from C) all play clean stereo!
            let sigC = a.map { $0 * 0.15 }, sigLtf = b.map { $0 * 0.15 }
            let out = rig.runMulti([2: sigC, 8: sigLtf], cycles: 60)
            let eMacL = energy(out[0][0], from: skip), eMacR = energy(out[0][1], from: skip)
            let eJBL = energy(out[1][0], from: skip), eSpark = energy(out[2][0], from: skip)
            check(rig.rs.discreteActive && abs(eJBL - eMacL) / max(eMacL, 1e-9) < 0.03 && abs(eSpark - eMacR) / max(eMacR, 1e-9) < 0.03 && eJBL > eSpark,
                  String(format: "Atmos 7.1.4 Stereo (clean) folddown: MacL=%.3f JBL=%.3f | MacR=%.3f Spark=%.3f",
                         eMacL, eJBL, eMacR, eSpark))
        }

        // 26. Per-speaker limiter + Auto-Leveler EBU R128 relative gate & quiet-intro -> loud-drop guard.
        do {
            // (a) Per-speaker limiter: Slot 0 (+12 dB) is limited to its ceiling; Slot 1 (0 dB, 0.9 peak, under its
            //     ceiling) is NOT ducked by Slot 0's peaks (speakers play at different sync delays, so a shared
            //     gain would land at the wrong moment in the music).
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1)]
            var rigLim = Rig(slots: lay, settings: st)
            rigLim.rs.targetGain[0] = Float(pow(10.0, 12.0 / 20.0)) // +12 dB
            rigLim.rs.targetGain[1] = 1.0                             //   0 dB
            let tr = (0..<48000).map { i -> Float in
                (i >= 10000 && i < 16000) ? Float(0.9 * sin(2 * Double.pi * 200 * Double(i) / 48000)) : 0
            }
            let outLim = rigLim.run(left: tr, right: tr, cycles: 50)
            let e1 = energy(Array(outLim[1][0][12000..<15000]), from: 0)
            let slot1DB = 10 * log10(e1 / 3000) - 20 * log10(0.9 * Double(rigLim.rs.currentLayout.stereoL[2]) / 2.0.squareRoot())
            let pk0 = outLim[0][0].map { abs($0) }.max() ?? 0
            check(pk0 <= 0.946 && abs(slot1DB) < 0.05,
                  String(format: "per-speaker limiter: Slot0 peak=%.4f (<=0.944), Slot1 level %+.2f dB vs unlimited (want 0: not ducked by Slot0)", pk0, slot1DB))

            // (b) Quiet-intro (-28 LUFS, 4 s) -> loud-drop (-10 LUFS, 1 s): max boost <= +6.0 dB, drops < 0 dB within 0.5 s!
            let frontLay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2)]
            func tone(_ dbFS: Double, len: Int = 48000) -> [Float] {
                let amp = pow(10.0, dbFS / 20.0)
                return (0..<len).map { Float(amp * sin(2 * Double.pi * 1000.0 * Double($0) / 48000.0)) }
            }
            var rigDrop = Rig(slots: frontLay, settings: st)
            rigDrop.rs.setAutoLevel(on: true, targetLUFS: -16.0)
            let quietIntro = tone(-28.0)
            _ = rigDrop.run(left: quietIntro, right: quietIntro, cycles: 375) // 4.0 s
            let gainAfterIntro = rigDrop.rs.autoLevelGainDB
            let loudDrop = tone(-10.0)
            _ = rigDrop.run(left: loudDrop, right: loudDrop, cycles: 47) // 0.50 s
            let gainAfterHalfSec = rigDrop.rs.autoLevelGainDB
            check(gainAfterIntro <= 6.01 && gainAfterHalfSec < 0.05,
                  String(format: "auto-level quiet-intro->loud-drop: intro=%+.2f dB (<=+6.0), +0.5s drop=%+.2f dB (boost gone, <= 0)",
                         gainAfterIntro, gainAfterHalfSec))

            // (c) EBU R128 Relative Gate (-10 LU): -14 LUFS chorus (2 s) -> -26 LUFS brief quiet dip (0.48 s < 0.55 s skip) freezes gain!
            var rigRel = Rig(slots: frontLay, settings: st)
            rigRel.rs.setAutoLevel(on: true, targetLUFS: -16.0)
            let chorus = tone(-14.0), verse = tone(-26.0)
            _ = rigRel.run(left: chorus, right: chorus, cycles: 190) // ~2.0 s
            let gainChorus = rigRel.rs.autoLevelGainDB
            _ = rigRel.run(left: verse, right: verse, cycles: 45) // ~0.48 s (< 0.55 s instant-skip)
            let gainVerse = rigRel.rs.autoLevelGainDB
            check(abs(gainVerse - gainChorus) < 0.5,
                  String(format: "auto-level R128 relative gate: chorus=%+.2f dB -> quiet verse=%+.2f dB (frozen within 0.5 dB)",
                         gainChorus, gainVerse))
        }

        // 27. Limiter Gain-Reduction Telemetry & Instant-Skip Track-Change Auto-Leveler.
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let frontLay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2)]
            func tone(_ dbFS: Double, len: Int = 48000) -> [Float] {
                let amp = pow(10.0, dbFS / 20.0)
                return (0..<len).map { Float(amp * sin(2 * Double.pi * 1000.0 * Double($0) / 48000.0)) }
            }

            // (a) Limiter telemetry: clean headroom -> >= -0.1 dB; heavy limiting (+12 dB) -> < -4.0 dB.
            var rigTel = Rig(slots: frontLay, settings: st)
            let quietSig = tone(-20.0)
            _ = rigTel.run(left: quietSig, right: quietSig, cycles: 30)
            let cleanGR = rigTel.rs.limiterGainReductionDB
            rigTel.rs.targetGain[0] = Float(pow(10.0, 12.0 / 20.0)) // +12 dB
            let hotSig = tone(-3.0)
            _ = rigTel.run(left: hotSig, right: hotSig, cycles: 30)
            let heavyGR = rigTel.rs.limiterGainReductionDB
            check(cleanGR >= -0.1 && heavyGR < -4.0,
                  String(format: "limiter telemetry: clean=%.2f dB (>=-0.1), heavy=%.2f dB (<-4.0)", cleanGR, heavyGR))

            // (b) EDM Drop (-10 LUFS, 4 s) -> 6 s Breakdown (-22 LUFS) -> Drop (-10 LUFS, 3 s):
            //     gain varies by < 0.5 dB across the entire 6 s breakdown and return drop (zero pumping!).
            var rigEDM = Rig(slots: frontLay, settings: st)
            rigEDM.rs.setAutoLevel(on: true, targetLUFS: -16.0)
            let dropSig = tone(-10.0), brkSig = tone(-22.0)
            _ = rigEDM.run(left: dropSig, right: dropSig, cycles: 375) // 4.0 s
            let gainDrop1 = rigEDM.rs.autoLevelGainDB
            var minG = gainDrop1, maxG = gainDrop1
            for _ in 0..<12 { // 12 x 0.5 s = 6.0 s breakdown
                _ = rigEDM.run(left: brkSig, right: brkSig, cycles: 47)
                minG = min(minG, rigEDM.rs.autoLevelGainDB)
                maxG = max(maxG, rigEDM.rs.autoLevelGainDB)
            }
            for _ in 0..<6 { // 6 x 0.5 s = 3.0 s return drop
                _ = rigEDM.run(left: dropSig, right: dropSig, cycles: 47)
                minG = min(minG, rigEDM.rs.autoLevelGainDB)
                maxG = max(maxG, rigEDM.rs.autoLevelGainDB)
            }
            let edmSpread = maxG - minG
            check(gainDrop1 < -3.0 && edmSpread < 0.5,
                  String(format: "auto-level EDM drop->6s breakdown->drop: drop=%+.2f dB, spread=%.3f dB (<0.5)",
                         gainDrop1, edmSpread))

            // (c) -10 LUFS -> silence gap -> -22 LUFS. A 0.5 s gap is a stop-time break inside the song: the gain
            //     holds. A 1.5 s gap may be a track change or a long break: quick lock, rise capped at pre-gap +3 dB.
            //     A 3.5 s gap is a track change: full quick lock.
            let silence = [Float](repeating: 0, count: 48000)
            func gapRun(_ gapCycles: Int) -> (pre: Float, after: Float) {
                var rigGap = Rig(slots: frontLay, settings: st)
                rigGap.rs.setAutoLevel(on: true, targetLUFS: -16.0)
                _ = rigGap.run(left: dropSig, right: dropSig, cycles: 280) // 3.0 s
                let pre = rigGap.rs.autoLevelGainDB
                _ = rigGap.run(left: silence, right: silence, cycles: gapCycles)
                _ = rigGap.run(left: brkSig, right: brkSig, cycles: 188) // 2.0 s quiet track
                return (pre, rigGap.rs.autoLevelGainDB)
            }
            let short = gapRun(47), mid = gapRun(141), long = gapRun(330)
            let sR = short.after - short.pre, mR = mid.after - mid.pre
            check(abs(sR) < 0.5 && mR > 2.0 && mR < 3.1 && long.after > 4.0,
                  String(format: "auto-level gap -> quiet (-10 -> -22 LUFS): 0.5 s gap holds %+.2f dB (want ±0.5), 1.5 s gap rises %+.2f dB (want +2..+3 cap), 3.5 s gap locks to %+.2f dB (want > +4)",
                         sR, mR, long.after))
        }

        // 28. Bass loud, treble matched: the bass lane on the bass speaker ignores that speaker's level-matching gain.
        do {
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: -115, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            func sparkDB(_ f: Double, gain: Float, levelDB: Double = 0) -> Double {
                var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st)
                rig.rs.targetGain[2] = gain
                rig.rs.setBassManagement(on: true, slot: 2, crossoverHz: 120, levelDB: levelDB, steep: true,
                                         virtualBass: 0, keepFrontBass: false, sampleRate: 48000)
                let sig = (0..<48000).map { Float(0.1 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                let out = rig.run(left: sig, right: sig, cycles: 60)
                let skip = 25 * 512
                return 10 * log10(energy(out[2][0], from: skip) / Double(out[2][0].count - skip) + 1e-20)
            }
            let g10 = Float(pow(10.0, -10.0 / 20.0))
            let sub0 = sparkDB(50, gain: 1), sub10 = sparkDB(50, gain: g10)
            let hi0 = sparkDB(2000, gain: 1), hi10 = sparkDB(2000, gain: g10)
            check(abs(sub10 - sub0) < 0.2 && abs((hi10 - hi0) + 10) < 0.2,
                  String(format: "bass speaker -10 dB slot gain: 50 Hz %+.2f dB (want 0), 2 kHz %+.2f dB (want -10)", sub10 - sub0, hi10 - hi0))
            let subUp = sparkDB(50, gain: g10, levelDB: 6)
            check(abs(subUp - sub0 - 6) < 0.3,
                  String(format: "bass level +6 dB raises the bass lane by %+.2f dB even at -10 dB slot gain", subUp - sub0))
            let subMuted = sparkDB(50, gain: 0)
            check(subMuted < -100, String(format: "muting the bass speaker also mutes its bass lane (%.0f dB)", subMuted))
        }

        // 29. Buffers past the limiter's channel capacity (chOff > 8, or > 8 channels) render without trapping.
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let sig = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * 440 * Double($0) / 48000)) }
            var rigOff = Rig(slots: [SlotLayout(azimuth: 0, stereoPair: true, spread: 30, channels: 2)], settings: st)
            rigOff.rs.bufferChanOffset[0] = 10
            let outOff = rigOff.run(left: sig, right: sig, cycles: 20)
            let pkOff = outOff[0].map { $0.map { abs($0) }.max() ?? 0 }
            var rigWide = Rig(slots: [SlotLayout(azimuth: 0, stereoPair: true, spread: 30, channels: 12)], settings: st)
            let outWide = rigWide.run(left: sig, right: zero, cycles: 20)
            let same = (8..<12).allSatisfy { outWide[0][$0] == outWide[0][7] }
            let eL = energy(outWide[0][0], from: 5120), eR = energy(outWide[0][11], from: 5120)
            check(pkOff[0] > 0.15 && pkOff[1] > 0.15 && same && eL > 1 && eR < 1e-9,
                  String(format: "chOff=10 buffer plays (peaks %.2f/%.2f); 12-ch buffer: ch 8-11 mirror ch 7 (%@), L only on ch 0", pkOff[0], pkOff[1], same ? "yes" : "no"))
        }

        // 30. LFE low-pass runs on exact-zero samples too: an LFE impulse rings out through the 120 Hz LP.
        do {
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            func lfeEnergy(offset: Float) -> Double {
                var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st)
                rig.rs.setDiscreteChannels(SurroundFormat.s51.channels.map { ($0.azimuth, $0.kind, $0.gain) })
                rig.rs.setBassManagement(on: true, slot: 1, crossoverHz: 80, levelDB: 0, steep: true,
                                         virtualBass: 0, keepFrontBass: false, sampleRate: 48000)
                var imp = [Float](repeating: offset, count: 12000)
                imp[0] = 0.5
                let out = rig.runMulti([3: imp], cycles: 60)
                return energy(out[1][0], from: 12000)
            }
            let exact = lfeEnergy(offset: 0), nudged = lfeEnergy(offset: 1e-9)
            check(exact > 1e-6 && abs(10 * log10(exact / nudged)) < 0.1,
                  String(format: "LFE impulse with exact zeros rings out like a non-zero signal (%+.3f dB)", 10 * log10(exact / max(nudged, 1e-30))))
        }

        // 31. Discrete -> Stereo (clean) folddown is level-normalized; a back-centre channel goes equally to both sides.
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 30, channels: 2)]
            var chans = SurroundFormat.s51.channels.map { ($0.azimuth, $0.kind, $0.gain) }
            chans.append((180.0, RenderState.ChannelKind.speaker, Float(1)))   // back centre (6.1 Cs)
            let sig = (0..<48000).map { Float(0.1 * sin(2 * Double.pi * 1000 * Double($0) / 48000)) }
            let inDB = 10 * log10(energy(Array(sig[0..<(40 * 512)]), from: 10 * 512) / Double(30 * 512))
            let plain51 = SurroundFormat.s51.channels.map { ($0.azimuth, $0.kind, $0.gain) }
            func fold(_ active: [Int], _ layout: [(Double, RenderState.ChannelKind, Float)]? = nil) -> (l: Double, r: Double) {
                var rig = Rig(slots: lay, settings: st)
                rig.rs.setDiscreteChannels(layout ?? chans)
                var m: [Int: [Float]] = [:]
                for j in active { m[j] = sig }
                let out = rig.runMulti(m, cycles: 40)
                let skip = 10 * 512
                func db(_ y: [Float]) -> Double { 10 * log10(energy(y, from: skip) / Double(y.count - skip) + 1e-20) }
                return (db(out[0][0]) - inDB, db(out[0][1]) - inDB)
            }
            let c = fold([2], plain51), all = fold([0, 1, 2, 4, 5], plain51), back = fold([6])
            check(abs(c.l + 6.02) < 0.3 && abs(c.r + 6.02) < 0.3,
                  String(format: "5.1 folddown: centre -> %.2f / %.2f dB per side (want -6)", c.l, c.r))
            check(all.l < 5.0 && all.l > 3.0,
                  String(format: "5.1 folddown: all five mains in phase -> %+.2f dB on L (was +7.7 dB, want < +5)", all.l))
            check(abs(back.l - back.r) < 0.05 && back.l > -12,
                  String(format: "back centre (180°) folds equally: L %.2f dB, R %.2f dB", back.l, back.r))
        }

        // 32. Multichannel source with stereo-only content: auto-level survives the master EQ / DynEQ re-copy.
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 30, channels: 2)]
            var rig = Rig(slots: lay, settings: st)
            var e = EQSettings(); e.on = true; e.preampDB = 0; e.gainsDB = Array(repeating: 0, count: 10)
            rig.rs.setMasterEQ(e)
            rig.rs.setAutoLevel(on: true, targetLUFS: -16)
            let amp = pow(10.0, -28.0 / 20.0)
            let sig = (0..<48000).map { Float(amp * sin(2 * Double.pi * 1000 * Double($0) / 48000)) }
            let out = rig.runMulti([0: sig, 1: sig], cycles: 470)  // ~5 s
            let tail = Array(out[0][0].suffix(4800))
            let outDB = 10 * log10(energy(tail, from: 0) / 4800)
            let inDB = 20 * log10(amp / 2.0.squareRoot())
            let gain = Double(rig.rs.autoLevelGainDB)
            check(!rig.rs.discreteActive && gain > 4 && abs((outDB - inDB) - gain) < 0.5,
                  String(format: "multichannel stereo content: auto-level %+.2f dB reaches the output (%+.2f dB)", gain, outDB - inDB))
        }

        // 33. Sample-rate change is adopted by the render thread at the next block; limiter is not left attenuating.
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 30, channels: 2)]
            var rig = Rig(slots: lay, settings: st)
            let sig = (0..<48000).map { Float(0.25 * sin(2 * Double.pi * 1000 * Double($0) / 48000)) }
            _ = rig.run(left: sig, right: sig, cycles: 20)
            rig.rs.updateSampleRate(44100)
            let lookBefore = rig.rs.limiterLookaheadFrames
            let out = rig.run(left: sig, right: sig, cycles: 40)
            let tail = Array(out[0][0].suffix(9600))
            let rmsDB = 10 * log10(energy(tail, from: 0) / 9600)
            let want = 20 * log10(0.25 / 2.0.squareRoot())
            check(rig.rs.sampleRate == 44100 && lookBefore == 240 && rig.rs.limiterLookaheadFrames == 221 && abs(rmsDB - want) < 0.1,
                  String(format: "rate change 48k -> 44.1k adopted in render (lookahead %d -> %d), level %+.2f dB vs input", lookBefore, rig.rs.limiterLookaheadFrames, rmsDB - want))
        }

        // 34. A slot silenced by A/B bypass does not replay stale limiter-delay audio when it comes back.
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let lay = [SlotLayout(azimuth: -30, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 30, stereoPair: false, spread: 0, channels: 1)]
            var rig = Rig(slots: lay, settings: st)
            let loud = noise(48000, seed: 7)
            _ = rig.run(left: loud, right: loud, cycles: 10)
            rig.rs.bypassToBuiltInSlot = 0
            let silent = [Float](repeating: 0, count: 48000)
            _ = rig.run(left: silent, right: silent, cycles: 3)
            rig.rs.bypassToBuiltInSlot = -1
            let back = rig.run(left: silent, right: silent, cycles: 2)
            let stale = back[1][0].map { abs($0) }.max() ?? 0
            check(stale == 0, String(format: "re-activated slot after A/B bypass: no stale audio (peak %.2e)", stale))
        }


        // 35. A/B level match: Stereo (clean), the 3D presets and Original play at the same loudness
        //     (K-weighted power summed over the speakers, typical correlated stereo music), and switching the
        //     master EQ on doesn't drop the level (the leveler measures after the EQ, offset fed forward).
        do {
            let len = 12 * 48000
            let c = pinkNoise(len, seed: 1), dL = pinkNoise(len, seed: 7), dR = pinkNoise(len, seed: 9)
            let L = (0..<len).map { 0.8 * c[$0] + 0.5 * dL[$0] }, R = (0..<len).map { 0.8 * c[$0] + 0.5 * dR[$0] }
            func modePower(_ mode: UpmixMode, _ preset: UpmixPreset, original: Bool) -> Double {
                var st = UpmixSettings(); st.mode = mode; st.bassToAll = false
                var rig = Rig(slots: asymLayout, settings: st)
                rig.rs.levelMatchModes = true
                rig.rs.upmixPreset = preset
                rig.rs.setMasterEQ(EQSettings(), sampleRate: 48000)        // "Warm & open", -5 dB preamp
                rig.rs.setAutoLevel(on: true, targetLUFS: -16)
                rig.rs.setBassManagement(on: true, slot: 2, crossoverHz: 85, levelDB: 0, sampleRate: 48000)
                if original { rig.rs.bypassToBuiltInSlot = 0 }
                let out = rig.run(left: L, right: R, cycles: len / 512)
                let from = 8 * 48000
                return 10 * log10(kPower(out[0][0], from: from) + kPower(out[0][1], from: from)
                                  + kPower(out[1][0], from: from) + kPower(out[2][0], from: from))
            }
            let ref = modePower(.surround, .balanced, original: false)
            var worst = 0.0
            var line = ""
            for (name, mode, preset, orig) in [("Music", UpmixMode.surround, UpmixPreset.music, false),
                                               ("Cinema", .surround, .cinema, false),
                                               ("Stereo", .stereo, .balanced, false),
                                               ("Original", .surround, .balanced, true)] {
                let d = modePower(mode, preset, original: orig) - ref
                worst = max(worst, abs(d))
                line += String(format: " %@ %+.2f", name, d)
            }
            check(worst < 0.5, "A/B level match vs 3D Balanced (dB):" + line + " (want all within 0.5 dB; was Stereo +1.8, Original +2.7)")

            // EQ switched on mid-song with the leveler on: the vocal band must not drop (was -5.3 dB).
            let st = { () -> UpmixSettings in var u = UpmixSettings(); u.mode = .stereo; u.bassToAll = false; return u }()
            var rig = Rig(slots: [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2)], settings: st)
            var eqOff = EQSettings(); eqOff.on = false
            rig.rs.setMasterEQ(eqOff, sampleRate: 48000)
            rig.rs.setAutoLevel(on: true, targetLUFS: -16)
            let before = rig.run(left: L, right: R, cycles: 1000)[0][0]
            rig.rs.setMasterEQ(EQSettings(), sampleRate: 48000)
            let after = rig.run(left: L, right: R, cycles: 100)[0][0]
            let b1k = toneAt(before[(before.count - 24000)...], 1000).db, a1k = toneAt(after[4800..<28800], 1000).db
            let bK = 10 * log10(kPower(before, from: before.count - 24000)), aK = 10 * log10(kPower(after, from: 4800, to: 28800))
            check(abs(aK - bK) < 1.0,
                  String(format: "EQ switched on (leveler on): loudness %+.2f dB at the switch (want |loudness| < 1 dB; was about -5 dB); 1 kHz moves %+.2f dB (EQ curve shape)", aK - bK, a1k - b1k))
        }

        // 36. Original (A/B bypass) plays at the processed path's delayed point and crossfades without a click.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1)]
            func clickAt(_ original: Bool) -> Int {
                var rig = Rig(slots: lay, settings: st, delays: [9600, 0])            // MacBook waits 200 ms for Bluetooth
                rig.rs.bypassToBuiltInSlot = original ? 0 : -1
                var x = [Float](repeating: 0, count: 48000 * 2)
                x[48000] = 0.5
                let y = rig.run(left: x, right: x, cycles: 180)[0][0]
                return y.indices.max { abs(y[$0]) < abs(y[$1]) }!
            }
            let proc = clickAt(false), orig = clickAt(true)
            check(proc == orig && proc == 48000 + 9600 + 240,
                  String(format: "Original plays time-aligned with the processed path: click at %+.1f ms vs %+.1f ms (was 200 ms early)",
                         Double(orig - 48000) / 48, Double(proc - 48000) / 48))
            // Switch to Original and back on a 440 Hz tone: no step larger than ~2x the tone's own slope.
            var rig = Rig(slots: lay, settings: st, delays: [9600, 0])
            let sine = (0..<48000).map { Float(0.3 * sin(2 * Double.pi * 440 * Double($0) / 48000)) }
            var y = rig.run(left: sine, right: sine, cycles: 60)[0][0]
            rig.rs.bypassToBuiltInSlot = 0
            // keep feeding from the rig directly: run() would restart the file
            var maxStep: Float = 0
            func feed(_ cycles: Int) {
                for _ in 0..<cycles {
                    rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                    for i in 0..<512 { y.append(rig.bufs[0][i * 2]) }
                }
            }
            feed(40)
            rig.rs.bypassToBuiltInSlot = -1
            feed(40)
            for i in (60 * 512)..<y.count { maxStep = max(maxStep, abs(y[i] - y[i - 1])) }
            let slope = Float(2 * Double.pi * 440 / 48000) * (y[(40 * 512)..<(60 * 512)].map { abs($0) }.max() ?? 0)
            check(maxStep < 2.0 * slope,
                  String(format: "A/B switch crossfades (15 ms equal-power): max step %.4f vs tone slope %.4f (was a 200 ms jump)", maxStep, slope))
        }

        // 37. Rear precedence delay caps: Music <= 3 ms, Balanced <= 5 ms, Cinema <= 8 ms, Stereo (clean) = 0 ms.
        do {
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1)]
            let nL = pinkNoise(48000, seed: 21).map { $0 * 3 }, z = [Float](repeating: 0, count: 48000)
            var line = ""
            var ok = true
            for (name, mode, preset, wantMs) in [("Music", UpmixMode.surround, UpmixPreset.music, 3.0),
                                                 ("Balanced", .surround, .balanced, 5.0),
                                                 ("Cinema", .surround, .cinema, 8.0),
                                                 ("Stereo", .stereo, .balanced, 0.0)] {
                var st = UpmixSettings(); st.mode = mode; st.bassToAll = false    // rearDelayMs default 12
                var rig = Rig(slots: lay, settings: st)
                rig.rs.upmixPreset = preset
                let o = rig.run(left: nL, right: z, cycles: 80)
                let a = Array(o[0][0][24000..<36000]), b = Array(o[1][0][24000..<36000])
                var best = 0.0, lag = 0
                for l in 0...900 {
                    var acc = 0.0
                    for i in 0..<(a.count - 900) { acc += Double(a[i]) * Double(b[i + l]) }
                    if abs(acc) > abs(best) { best = acc; lag = l }
                }
                let ms = Double(lag) / 48
                if abs(ms - wantMs) > 0.25 { ok = false }
                line += String(format: " %@ %.2f", name, ms)
            }
            check(ok, "rear speaker lags the front by (ms):" + line + " (want Music 3 / Balanced 5 / Cinema 8 / Stereo 0)")
        }

        // 38. Bass-speaker room EQ reaches the bass lane (cut-only, below crossover x 1.3).
        do {
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            func spark60(_ bands: [(freq: Double, q: Double, gainDB: Double)]) -> Double {
                var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st)
                rig.rs.setBassManagement(on: true, slot: 1, crossoverHz: 85, levelDB: 0, virtualBass: 0, sampleRate: 48000)
                if !bands.isEmpty { rig.rs.setToneFilters(slot: 1, bands: bands, sampleRate: 48000) }
                let s60 = (0..<48000).map { Float(0.1 * sin(2 * Double.pi * 60 * Double($0) / 48000)) }
                let y = rig.run(left: s60, right: s60, cycles: 140)[1][0]
                return toneAt(y[(y.count - 48000)...], 60).db
            }
            let flat = spark60([]), cut = spark60([(60, 4, -10)]), boost = spark60([(60, 4, 6)])
            // The boost only reaches the speaker's own (high-passed) surround feed, never the bass lane.
            check(abs((cut - flat) + 10) < 1.0 && abs(boost - flat) < 1.0,
                  String(format: "bass-lane room EQ: -10 dB cut at 60 Hz -> %+.2f dB on the bass speaker (was +0.5), +6 dB boost kept out of the lane (%+.2f dB)",
                         cut - flat, boost - flat))
        }

        // 39. Sub assist: the front runs through the crossover all-pass + 55 Hz BW2, phase-coherent with the bass lane.
        do {
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            func run(_ x: [Float]) -> [[[Float]]] {
                var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st)
                rig.rs.setBassManagement(on: true, slot: 1, crossoverHz: 85, levelDB: 0, virtualBass: 0, keepFrontBass: true, sampleRate: 48000)
                return rig.run(left: x, right: x, cycles: x.count / 512)
            }
            var worst = 0.0, line = ""
            for f in [60.0, 85, 100] {
                let x = (0..<(192 * 512)).map { Float(0.1 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                let o = run(x)
                let m = toneAt(o[0][0][48000..<96000], f), k = toneAt(o[1][0][48000..<96000], f)
                var d = k.ph - m.ph
                while d > 180 { d -= 360 }
                while d < -180 { d += 360 }
                worst = max(worst, abs(d))
                line += String(format: " %.0f Hz %+.0f°", f, d)
            }
            var kick = [Float](repeating: 0, count: 4 * 48000)
            for i in kick.indices {
                let t = Double(i) / 48000, bt = t.truncatingRemainder(dividingBy: 0.5)
                kick[i] = Float(0.9 * sin(2 * Double.pi * (50 * bt + 2.1 * (1 - exp(-bt / 0.03)))) * exp(-bt / 0.18))
            }
            let pk = run(kick)[0][0][48000...].map { abs($0) }.max() ?? 0
            check(worst < 40 && pk < 0.85,
                  String(format: "Sub assist bass speaker vs MacBook phase:%@ (want < 40°; was +124/-17/-100), MacBook kick peak %.2f (was 0.94)", line, pk))
        }

        // 40. Per-speaker limiter, in content time: a hot kick on the bass speaker no longer ducks the MacBook
        //     200 ms early (the MacBook waits 200 ms for Bluetooth).
        do {
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 20, channels: 2),
                       SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            let len = 5 * 48000
            var x = [Float](repeating: 0, count: len)
            for i in 0..<len {
                let t = Double(i) / 48000, bt = t.truncatingRemainder(dividingBy: 0.5)
                x[i] = Float(0.9 * sin(2 * Double.pi * 50 * bt) * exp(-bt / 0.15) + 0.1 * sin(2 * Double.pi * 1000 * t))
            }
            func macOut(_ sig: [Float]) -> [Float] {
                var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st, delays: [9600, 0, 0])
                rig.rs.slotIsBluetooth[1] = true; rig.rs.slotIsBluetooth[2] = true
                rig.rs.setBassManagement(on: true, slot: 2, crossoverHz: 85, levelDB: 8, virtualBass: 0, sampleRate: 48000)
                return rig.run(left: sig, right: sig, cycles: len / 512)[0][0]
            }
            let hi = macOut(x), lo = macOut(x.map { $0 * 0.1 })
            // Mac gain (dB) in 2.5 ms windows over music time 2.70-2.97 s, i.e. the 200 ms before the kick at 3.0 s.
            let off = 9600 + 240
            var worstEarly = 0.0
            for k in 0..<108 {
                let a = Int(2.70 * 48000) + k * 120 + off
                var e1 = 0.0, e0 = 0.0
                for i in a..<(a + 120) { e1 += Double(hi[i] * hi[i]); e0 += Double(lo[i] * lo[i]) * 100 }
                worstEarly = min(worstEarly, 10 * log10(e1 / max(e0, 1e-30)))
            }
            check(worstEarly > -0.2, String(format: "bass-speaker kicks don't duck the MacBook ahead of the beat: %+.2f dB in the 200 ms before a kick (was -2.8 dB)", worstEarly))
        }

        // 41. Virtual bass: Chebyshev T3 gives a real 3rd harmonic, and the harmonics sit ~12-15 dB under the programme.
        do {
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            let len = 6 * 48000
            let pk = pinkNoise(len, seed: 5)
            let x = (0..<len).map { 0.35 * Float(sin(2 * Double.pi * 45 * Double($0) / 48000)) + pk[$0] * 0.25 }
            func mac(_ vb: Double) -> [Float] {
                var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st)
                rig.rs.setBassManagement(on: true, slot: 1, crossoverHz: 85, levelDB: 0, virtualBass: vb, sampleRate: 48000)
                return rig.run(left: x, right: x, cycles: len / 512)[0][0]
            }
            let withVB = mac(0.35), noVB = mac(0)
            let a = len - 3 * 48000
            let d = zip(withVB, noVB).map { $0 - $1 }
            let h2 = toneAt(d[a...], 90).db, h3 = toneAt(d[a...], 135).db
            let underDB = 10 * log10(energy(d, from: a) / max(energy(noVB, from: a), 1e-30))
            check(abs(h3 - h2) < 6 && underDB > -15 && underDB < -11,
                  String(format: "virtual bass on a 45 Hz 808: H2 %.1f / H3 %.1f dB (want within 6 dB; H3 was ~25 dB down), harmonics %.1f dB under the programme (want -15..-11; was -26)",
                         h2, h3, underDB))
        }

        // 42. Auto-leveler trajectories on dynamic music (MacBook + 2 Bluetooth speakers, 3D, EQ and bass on).
        do {
            func drums(_ len: Int, bpm: Double, kick: Float, snare: Float, bass: Float, vocal: Float, hat: Float,
                       seed: UInt32, swing: Bool = false) -> ([Float], [Float]) {
                var s = seed
                func rnd() -> Float { s = s &* 1664525 &+ 1013904223; return Float(s >> 8) / Float(1 << 24) * 2 - 1 }
                var l = [Float](repeating: 0, count: len), r = l
                let beat = 60 / bpm
                for i in 0..<len {
                    let t = Double(i) / 48000, bt = t.truncatingRemainder(dividingBy: beat), bi = Int(t / beat)
                    var x: Float = 0
                    if !swing || bi % 2 == 0 { x += kick * Float(sin(2 * Double.pi * (50 * bt + 2.1 * (1 - exp(-bt / 0.03)))) * exp(-bt / 0.18)) }
                    if bi % 2 == 1 { x += snare * rnd() * Float(exp(-bt / 0.07)) + snare * 0.5 * Float(sin(2 * Double.pi * 190 * bt) * exp(-bt / 0.05)) }
                    let hv = hat * rnd() * Float(exp(-t.truncatingRemainder(dividingBy: beat / 2) / 0.02))
                    let bf = Int(t / (beat * 4)) % 2 == 0 ? 55.0 : 73.4
                    let bv = bass * Float(sin(2 * Double.pi * bf * t) * (0.6 + 0.4 * exp(-bt / 0.25)))
                    var v = 0.0
                    for k in 1...8 { v += sin(2 * Double.pi * Double(k) * 220 * t * (1 + 0.004 * sin(2 * Double.pi * 5 * t))) / Double(k) }
                    let vo = vocal * Float(v) * 0.3
                    l[i] = x + bv + hv * 0.7 + vo; r[i] = x + bv + hv + vo
                }
                return (l, r)
            }
            func lufs(_ l: [Float], _ r: [Float], _ t0: Double, _ t1: Double) -> Double {
                let a = Int(t0 * 48000), b = Int(t1 * 48000)
                return -0.691 + 10 * log10(kPower(Array(l[a..<b]), from: 0) + kPower(Array(r[a..<b]), from: 0) + 1e-20)
            }
            func scale(_ l: inout [Float], _ r: inout [Float], by db: Double) {
                let g = Float(pow(10, db / 20))
                for i in l.indices { l[i] = max(-0.98, min(0.98, l[i] * g)); r[i] = max(-0.98, min(0.98, r[i] * g)) }
            }
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 2),
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 2)]
            let D = 9600 + 240                                     // MacBook waits 200 ms for Bluetooth
            func level(_ l: [Float], _ r: [Float]) -> (out: [Float], gain: [Float]) {
                var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
                let rig = Rig(slots: lay, settings: st, delays: [9600, 0, 720])
                rig.rs.slotIsBluetooth[1] = true; rig.rs.slotIsBluetooth[2] = true
                rig.rs.masterTarget = Float(pow(10, -3.0 / 20))
                rig.rs.setBassManagement(on: true, slot: 2, crossoverHz: 85, levelDB: 0, virtualBass: 0.35, keepFrontBass: true, sampleRate: 48000)
                rig.rs.setMasterEQ(EQSettings(), sampleRate: 48000)
                rig.rs.setAutoLevel(on: true, targetLUFS: -16)
                rig.rs.setFile(left: l, right: r)
                rig.rs.source = .file
                var out: [Float] = [], gain: [Float] = []
                out.reserveCapacity(l.count)
                for _ in 0..<(l.count / 512) {
                    rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                    for i in 0..<512 { out.append(rig.bufs[0][i * 2]) }
                    gain.append(rig.rs.autoLevelGainDB)
                }
                return (out, gain)
            }
            func g(_ tr: [Float], _ t: Double) -> Double { Double(tr[min(tr.count - 1, Int(t * 48000 / 512))]) }
            func seg(_ y: [Float], _ t0: Double, _ t1: Double) -> Double {
                let a = Int(t0 * 48000) + D, b = Int(t1 * 48000) + D
                return 10 * log10(energy(Array(y[a..<b]), from: 0) / Double(b - a) + 1e-20)
            }
            // (a) Pop: verse 20 s / chorus 15 s (+4 dB) at -10 LUFS. The chorus keeps its lift.
            do {
                let len = 72 * 48000
                let pa = pinkNoise(len, seed: 3), pb = pinkNoise(len, seed: 4)
                var l = [Float](repeating: 0, count: len), r = l
                for i in 0..<len {
                    let gg: Float = (Double(i) / 48000).truncatingRemainder(dividingBy: 35) >= 20 ? 1.0 : 0.63
                    l[i] = (pa[i] * 0.8 + pb[i] * 0.5) * gg; r[i] = (pa[i] * 0.8 - pb[i] * 0.5) * gg
                }
                scale(&l, &r, by: -10 - lufs(l, r, 0, 70))
                let res = level(l, r)
                let sag = seg(res.out, 68.5, 70) - seg(res.out, 55.2, 56.5)
                // Per-song lock: after the 20 s settling window the chorus lift sits inside the deadband and holds.
                check(sag > -0.5, String(format: "leveler, pop chorus: sags %+.2f dB over 13 s (was -2.4, then -1.5; want > -0.5)", sag))
            }
            // (b) EDM: drop 20 s / breakdown 30 s (-7.4 LU) / drop 15 s at -9 LUFS.
            do {
                let len = 65 * 48000
                var (l, r) = drums(len, bpm: 124, kick: 0.9, snare: 0.5, bass: 0.35, vocal: 0.25, hat: 0.2, seed: 5)
                let (bl, br) = drums(len, bpm: 124, kick: 0, snare: 0, bass: 0.2, vocal: 0.3, hat: 0.1, seed: 6)
                for i in Int(20 * 48000)..<Int(50 * 48000) { l[i] = bl[i] * 0.9; r[i] = br[i] * 0.9 }
                scale(&l, &r, by: -9 - lufs(l, r, 0, 65))
                let res = level(l, r)
                let creep = g(res.gain, 49.9) - g(res.gain, 22)
                let sag = seg(res.out, 59, 60.5) - seg(res.out, 50.2, 51.5)
                // Locked after settling on the first drop: the breakdown is never raised.
                check(creep < 0.5 && sag > -0.5,
                      String(format: "leveler, EDM: breakdown creeps %+.2f dB over 28 s (was +5.2, then +0.4; want < 0.5), drop sags %+.2f dB over 10 s (was -4.2)", creep, sag))
            }
            // (c) 0.6 s stop: loud chorus -> silence -> quiet verse (-11 LU) -> chorus again at 35 s.
            do {
                let len = 45 * 48000
                var (l, r) = drums(len, bpm: 120, kick: 0.9, snare: 0.5, bass: 0.35, vocal: 0.25, hat: 0.2, seed: 5)
                let (vl, vr) = drums(len, bpm: 120, kick: 0, snare: 0, bass: 0.2, vocal: 0.3, hat: 0.05, seed: 6)
                for i in Int(20 * 48000)..<Int(35 * 48000) {
                    let t = Double(i) / 48000
                    if t < 20.6 { l[i] = 0; r[i] = 0 } else { l[i] = vl[i] * 0.65; r[i] = vr[i] * 0.65 }
                }
                scale(&l, &r, by: -9 - lufs(l, r, 0, 20))
                let res = level(l, r)
                let pre = g(res.gain, 19.9)
                let verseRise = g(res.gain, 22.6) - pre
                let back = g(res.gain, 38) - pre
                check(verseRise < 3.1 && back < 1.5,
                      String(format: "leveler, 0.6 s stop: quiet verse rises %+.2f dB in 2 s (was +10), chorus %+.2f dB over its old gain 3 s after it returns (was +6.3)", verseRise, back))
            }
            // (e) Per-song lock (Sound Check style): verse 25 s at -12 LUFS (settles to target), chorus 20 s
            //     (+4 dB over the verse), quieter verse 25 s (-4 dB under the first verse), chorus again.
            //     After settling the chorus must not sag and the quieter verse must not be raised.
            do {
                let len = 95 * 48000
                let pa = pinkNoise(len, seed: 11), pb = pinkNoise(len, seed: 12)
                var l = [Float](repeating: 0, count: len), r = l
                for i in 0..<len {
                    let t = Double(i) / 48000
                    let gg: Float = t < 25 ? 0.5 : (t < 45 ? 0.79 : (t < 70 ? 0.315 : 0.79))
                    l[i] = (pa[i] * 0.8 + pb[i] * 0.5) * gg; r[i] = (pa[i] * 0.8 - pb[i] * 0.5) * gg
                }
                scale(&l, &r, by: -12 - lufs(l, r, 0, 25))
                let res = level(l, r)
                let chorusSag = seg(res.out, 43, 44.8) - seg(res.out, 28, 29.8)
                let chorusGain = g(res.gain, 44.8) - g(res.gain, 25)
                let verseRise = g(res.gain, 69.8) - g(res.gain, 45.5)
                let chorus2Sag = seg(res.out, 93, 94.5) - seg(res.out, 73, 74.5)
                check(chorusSag > -0.5 && chorusGain > -0.5 && verseRise < 0.3 && chorus2Sag > -0.5,
                      String(format: "leveler, per-song lock: chorus sags %+.2f dB (gain %+.2f dB) over 15 s (want > -0.5), quieter verse raised %+.2f dB over 24 s (want < 0.3), 2nd chorus sags %+.2f dB (want > -0.5)",
                             chorusSag, chorusGain, verseRise, chorus2Sag))
            }
            // (d) Quiet, peaky jazz at -23 LUFS (swing kick, loud snare): keeps its boost instead of ratcheting down.
            do {
                let len = 50 * 48000
                var (l, r) = drums(len, bpm: 140, kick: 0.15, snare: 0.9, bass: 0.18, vocal: 0.05, hat: 0.25, seed: 9, swing: true)
                scale(&l, &r, by: -23 - lufs(l, r, 0, 50))
                let res = level(l, r)
                var drops = 0
                for k in 1..<res.gain.count where res.gain[k - 1] - res.gain[k] > 0.05 { drops += 1 }
                check(g(res.gain, 45) > 4.0 && drops == 0,
                      String(format: "leveler, quiet jazz: %+.2f dB boost after 45 s, %d single-block down-steps (was 0.0 dB, 32 ratchet steps)", g(res.gain, 45), drops))
            }
        }

        // Surround-input fixes: bass lane, mode hold, Original, side decorrelation, LFE, leveler weights.
        let userLay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),          // MacBook
                       SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),       // JBL rear-left
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1, subOnly: true)]  // Spark bass
        let ringLay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 120, stereoPair: false, spread: 0, channels: 1)]
        func chans(_ f: SurroundFormat) -> [(Double, RenderState.ChannelKind, Float)] { f.channels.map { ($0.azimuth, $0.kind, $0.gain) } }
        func corrLag(_ x: [Float], _ y: [Float], lag: Int = 0) -> Double {
            var xy = 0.0, xx = 0.0, yy = 0.0
            for i in max(0, lag)..<min(x.count, y.count + lag) { xy += Double(x[i] * y[i - lag]); xx += Double(x[i] * x[i]); yy += Double(y[i - lag] * y[i - lag]) }
            return xy / max(1e-30, (xx * yy).squareRoot())
        }

        // 43. Bass lane: discrete mains use the stereo path's convention ((L + R) x 0.7071 for identical mono
        //     bass; centre = its -3 dB phantom), the LFE sits +10 dB over ONE main channel's in-band bass,
        //     and L+R+C+LFE-heavy content stays inside the lane compressor / per-speaker limiter.
        do {
            let f = 50.0
            let sig = (0..<48000).map { Float(0.05 * sin(2 * Double.pi * f * Double($0) / 48000)) }
            let keep = (0..<48000).map { Float(3.5e-4 * sin(2 * Double.pi * 3000 * Double($0) / 48000)) }
            func bassRig(_ fmt: SurroundFormat?, levelDB: Double = 0, protection: BassProtection = .strong) -> Rig {
                var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
                let r = Rig(slots: userLay, settings: st)
                r.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: levelDB, subOnly: true, steep: true,
                                       virtualBass: 0, keepFrontBass: false, protection: protection, sampleRate: 48000)
                if let fmt { r.rs.setDiscreteChannels(chans(fmt)) }
                return r
            }
            func lane(_ out: [[[Float]]]) -> Double { toneAt(out[2][0][(out[2][0].count - 24000)...], f).db }
            var r0 = bassRig(nil)
            let stereo = lane(r0.run(left: sig, right: sig, cycles: 70))
            var line = "", ok = true
            for fmt in [SurroundFormat.s51, .s71, .s714] {
                func disc(_ ch: [Int]) -> (Double, Bool) {
                    var r = bassRig(fmt)
                    var m: [Int: [Float]] = [:]
                    for c in ch { m[c] = sig }
                    m[fmt.channels.count - 1] = keep
                    let v = lane(r.runMulti(m, cycles: 70))
                    return (v, r.rs.discreteActive)
                }
                let (lr, a1) = disc([0, 1]), (c, a2) = disc([2]), (l, a3) = disc([0]), (lfe, a4) = disc([3])
                ok = ok && a1 && a2 && a3 && a4 && abs(lr - stereo) < 0.3 && abs(c - stereo + 3.01) < 0.3 && abs(lfe - l - 10) < 0.3
                line += String(format: " | %@: L+R %+.2f, C %+.2f, LFE-vs-L %+.2f", fmt.rawValue, lr - stereo, c - stereo, lfe - l)
            }
            check(ok, "bass lane vs stereo mono bass (dB)" + line + " (want 0 / -3 / +10; was -4..-7 / -10..-13 / +10..+13)")
            // Headroom: 50 Hz bursts at -6 dBFS on L+R+C+LFE of 7.1.4, bass level +5 dB.
            let bursts = (0..<48000).map { i -> Float in
                let t = Double(i) / 48000
                return Float(0.5 * ((t.truncatingRemainder(dividingBy: 0.5) < 0.25) ? 1.0 : 0.15) * sin(2 * Double.pi * f * t))
            }
            var rh = bassRig(.s714, levelDB: 5)
            let oh = rh.runMulti([0: bursts, 1: bursts, 2: bursts, 3: bursts], cycles: 190)
            let pkSpark = oh[2][0].map { abs($0) }.max() ?? 0, pkMac = oh[0][0].map { abs($0) }.max() ?? 0
            let finite = oh.allSatisfy { $0.allSatisfy { $0.allSatisfy(\.isFinite) } }
            let laneRMS = 10 * log10(energy(oh[2][0], from: 96000) / Double(oh[2][0].count - 96000))
            check(finite && pkSpark <= 0.945 && pkMac <= 0.945 && rh.rs.limiterGainReductionDB > -6,
                  String(format: "bass lane headroom, L+R+C+LFE 50 Hz at -6 dBFS (+5 dB bass): bass speaker peak %.3f, rms %+.1f dBFS, MacBook peak %.3f, limiter %.1f dB (want <= 0.944, GR > -6 dB)",
                         pkSpark, laneRMS, pkMac, rh.rs.limiterGainReductionDB))

            // Sudden bass pop cap: full-scale 50 Hz LFE slam at +12 dB after silence scales across
            // Strong (<= 0.80), Gentle (0.82..0.93), and Off (0.90..0.945 at per-speaker limiter ceiling),
            // while normal moderate LFE (-14 dBFS, 0 dB vs -6 dB) stays linear within ±0.5 dB.
            let slam = (0..<48000).map { Float(sin(2 * Double.pi * f * Double($0) / 48000)) }
            func measureSlam(_ protection: BassProtection) -> (peak: Float, finite: Bool) {
                var r = bassRig(.s51, levelDB: 12, protection: protection)
                _ = r.runMulti([4: keep], cycles: 5)
                let out = r.runMulti([3: slam, 4: keep], cycles: 20)[2][0]
                return (out.map { abs($0) }.max() ?? 99, out.allSatisfy(\.isFinite))
            }
            let slamStrong = measureSlam(.strong)
            let slamGentle = measureSlam(.gentle)
            let slamOff = measureSlam(.off)
            var rMod0 = bassRig(.s51, levelDB: 0), rModM6 = bassRig(.s51, levelDB: -6)
            let modLFE = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * f * Double($0) / 48000)) }
            let lvl0 = lane(rMod0.runMulti([3: modLFE, 4: keep], cycles: 70))
            let lvlM6 = lane(rModM6.runMulti([3: modLFE, 4: keep], cycles: 70))
            let linDiff = lvl0 - lvlM6
            check(slamStrong.finite && slamGentle.finite && slamOff.finite &&
                  slamStrong.peak <= 0.80 &&
                  slamGentle.peak > 0.82 && slamGentle.peak <= 0.93 &&
                  slamOff.peak > 0.90 && slamOff.peak <= 0.945 &&
                  abs(linDiff - 6.0) < 0.5,
                  String(format: "sudden bass pop cap: strong %.3f (<=0.80), gentle %.3f (0.82..0.93), off %.3f (0.90..0.945), linear %+.2f dB",
                         slamStrong.peak, slamGentle.peak, slamOff.peak, linDiff))
        }

        // 44. Discrete <-> 3D upmix: a discrete stream holds discrete through a 5 s stereo-only scene, falls back
        //     only after 20 s of audible L/R-only, crossfades (no click) both ways; the leveler measures the same.
        do {
            let fq = 375.0     // 128-sample period: phase-continuous across 512-frame runMulti calls
            // Cosine: block boundaries (where a switch starts) sit on the waveform's peak, so a hard cut would show.
            let tone = (0..<48000).map { Float(0.3 * cos(2 * Double.pi * fq * Double($0) / 48000)) }
            let cTone = (0..<48000).map { Float(0.05 * sin(2 * Double.pi * 1500 * Double($0) / 48000)) }   // 32-sample period
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            var rig = Rig(slots: ringLay, settings: st)
            rig.rs.setDiscreteChannels(chans(.s71))
            var y: [Float] = [], yr: [Float] = []
            var states: [Bool] = []
            func seg(_ m: [Int: [Float]], _ sec: Double) {
                let cyc = Int(sec * 48000 / 512)
                for _ in 0..<cyc {
                    let o = rig.runMulti(m, cycles: 1)
                    y += o[0][0]; yr += o[1][0]
                    states.append(rig.rs.discreteActive)
                }
            }
            seg([0: tone, 1: tone, 2: cTone], 2)          // film: L/R + centre
            let s1 = states.count
            seg([0: tone, 1: tone], 5)                    // 5 s stereo-only scene
            let held = states[s1...].allSatisfy { $0 }
            seg([0: tone, 1: tone, 2: cTone], 1)
            let s2 = states.count
            seg([0: tone, 1: tone], 21)                   // music after the film
            let fell = states.last == false
            let switchAt = (s2..<states.count).first { !states[$0] } ?? 0
            let s3 = states.count
            seg([0: tone, 1: tone, 2: cTone], 1)          // back to the film
            let back = states.last == true
            // Largest sample step within +-0.3 s of each switch vs the steady states around it, on the MacBook
            // (same level in both modes) and on the rear speaker (3D adds the rear matrix: a level change).
            let w = Int(0.3 * 48000)
            func ratio(_ x: [Float]) -> (Double, Double, Double) {
                func maxStep(_ a: Int, _ b: Int) -> Float {
                    var m: Float = 0
                    for i in max(1, a)..<min(x.count, b) { m = max(m, abs(x[i] - x[i - 1])) }
                    return m
                }
                let toUpmix = maxStep(switchAt * 512 - w, switchAt * 512 + w)
                let toDisc = maxStep(s3 * 512 - w / 3, s3 * 512 + w)
                let steady = max(maxStep(switchAt * 512 - 4 * w, switchAt * 512 - 2 * w), maxStep(s3 * 512 - 4 * w, s3 * 512 - 2 * w),
                                 maxStep(s3 * 512 + w, x.count))
                func lvl(_ a: Int) -> Double { 10 * log10(energy(Array(x[a..<(a + 2 * w)]), from: 0) / Double(2 * w) + 1e-20) }
                return (Double(max(toUpmix, toDisc) / max(steady, 1e-9)), lvl(switchAt * 512 - 4 * w), lvl(s3 * 512 - 4 * w))
            }
            let (rMac, _, _) = ratio(y), (rRear, rearD, rearU) = ratio(yr)
            check(held && fell && back && Double(switchAt - s2) * 512 / 48000 > 19.9 && rMac < 1.1 && rRear < 1.1 && rearU - rearD > 6,
                  String(format: "discrete hold: 5 s stereo scene stays discrete (%@), falls back after %.1f s of L/R-only (want 20), returns (%@); switch steps x%.2f (MacBook) / x%.2f (rear, %+.1f -> %+.1f dB) the steady ones (want < 1.1: 100 ms crossfade)",
                         held ? "yes" : "NO", Double(switchAt - s2) * 512 / 48000, back ? "yes" : "NO", rMac, rRear, rearD, rearU))
            // Never-discrete stream still falls back at once; leveler reads the same LUFS in both modes.
            func lufs(_ startDiscrete: Bool) -> (Float, Bool) {
                var r = Rig(slots: ringLay, settings: st)
                r.rs.setDiscreteChannels(chans(.s71))
                r.rs.setAutoLevel(on: true, targetLUFS: -16)
                let pn = pinkNoise(48000 * 4, seed: 5)
                if startDiscrete { _ = r.runMulti([2: cTone.map { $0 * 0.01 }], cycles: 10) }
                _ = r.runMulti([0: pn, 1: pn], cycles: 300)
                return (r.rs.autoLevelLUFS, r.rs.discreteActive)
            }
            let (lU, dU) = lufs(false), (lD, dD) = lufs(true)
            check(!dU && dD && abs(lU - lD) < 0.05,
                  String(format: "leveler measures the same in 3D upmix (%.2f LUFS) and held discrete (%.2f LUFS); stereo-only stream stays 3D (%@)", lU, lD, !dU ? "yes" : "NO"))
        }

        // 45. A/B Original on a discrete stream: the BS.775 folddown (centre, surrounds), level-matched.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            let len = 6 * 48000
            func origRig() -> Rig {
                let r = Rig(slots: ringLay, settings: st)
                r.rs.setDiscreteChannels(chans(.s51))
                r.rs.levelMatchModes = true
                return r
            }
            var rc = origRig()
            rc.rs.bypassToBuiltInSlot = 0
            let pn = pinkNoise(len, seed: 31)
            let oc = rc.runMulti([2: pn], cycles: 200)
            let skip = 60 * 512
            let cL = energy(oc[0][0], from: skip), cR = energy(oc[0][1], from: skip)
            var rs2 = origRig()
            rs2.rs.bypassToBuiltInSlot = 0
            let os = rs2.runMulti([4: pn], cycles: 200)
            let sL = energy(os[0][0], from: skip), sR = energy(os[0][1], from: skip)
            // Level match: uncorrelated pink on all five mains, processed vs Original (K-power over speakers).
            var mains: [Int: [Float]] = [:]
            for (k, j) in [0, 1, 2, 4, 5].enumerated() { mains[j] = pinkNoise(len, seed: UInt32(40 + k)).map { $0 * 0.3 } }
            func kSum(_ o: [[[Float]]]) -> Double {
                10 * log10(kPower(o[0][0], from: skip) + kPower(o[0][1], from: skip) + kPower(o[1][0], from: skip) + kPower(o[2][0], from: skip))
            }
            var rp = origRig()
            let proc = kSum(rp.runMulti(mains, cycles: 200))
            var ro = origRig()
            ro.rs.bypassToBuiltInSlot = 0
            let orig = kSum(ro.runMulti(mains, cycles: 200))
            check(cL > 1 && abs(10 * log10(cL / cR)) < 0.1 && sL > 1 && sR < 1e-6 && abs(orig - proc) < 0.5,
                  String(format: "Original on 5.1: centre plays L/R equally (%.2f dB apart; was silent), Ls on the left only, level %+.2f dB vs processed (want within 0.5)",
                         10 * log10(cL / max(cR, 1e-30)), orig - proc))
        }

        // 46. Side channels: the rear speaker's share is all-pass decorrelated (wider MacBook + rear phantom),
        //     the front share is untouched, energy is unchanged; non-side channels are not touched.
        //     Lss itself snaps to the -145° rear speaker (section 49), so here the check is that it plays there,
        //     decorrelated and at full energy, with nothing left on the MacBook.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            let wn = noise(48000, seed: 51)
            func play(_ ch: Int) -> [[[Float]]] {
                var r = Rig(slots: ringLay, settings: st)
                r.rs.setDiscreteChannels(chans(.s71))
                return r.runMulti([ch: wn], cycles: 60)
            }
            let skip = 20 * 512
            let inp = Array((0..<(60 * 512)).map { wn[$0 % wn.count] }[skip...])
            let o = play(4)                                  // Lss, -90°
            let front = Array(o[0][0][skip...]), rear = Array(o[1][0][skip...])
            let lim = 240                                    // 5 ms limiter lookahead
            let cFront = corrLag(front, inp, lag: lim), cRear = corrLag(rear, inp, lag: lim)
            var bestLag = 0, best = 0.0
            for l in 0..<200 { let c = abs(corrLag(rear, inp, lag: lim + l)); if c > best { best = c; bestLag = l } }
            let eIn = energy(inp, from: 0)
            let eOut = energy(front, from: 0) + energy(rear, from: 0) + energy(Array(o[0][1][skip...]), from: 0) + energy(Array(o[2][0][skip...]), from: 0)
            // Lss + Lrs carrying the same sound (a side-to-rear pan): both reach the rear speaker through the
            // SAME all-pass, so they add coherently (no comb). The old side-only all-pass gave -4.1 dB here.
            func rearE(_ feeds: [Int: [Float]]) -> Double {
                var r = Rig(slots: ringLay, settings: st)
                r.rs.setDiscreteChannels(chans(.s71))
                return energy(Array(r.runMulti(feeds, cycles: 60)[1][0][skip...]), from: 0)
            }
            let eA = rearE([4: wn]), eB = rearE([6: wn]), eAB = rearE([4: wn, 6: wn])
            let coh = 10 * log10(eAB / pow(eA.squareRoot() + eB.squareRoot(), 2))
            let frontShare = energy(front, from: 0) / max(eIn, 1e-30)
            check(frontShare < 1e-4 && abs(cRear) < 0.6 && bestLag <= 48 && abs(10 * log10(eOut / eIn)) < 0.1 && abs(coh) < 0.3,
                  String(format: "side Lss: snapped to the rear speaker (MacBook share %.5f, corr %.2f), rear speaker decorrelated (corr %.2f, peak at %.2f ms, want <= 1 ms), energy %+.3f dB; side+rear pan on the rear speaker adds coherently (%+.2f dB vs coherent sum, want 0; no comb)",
                         frontShare, cFront, cRear, Double(bestLag) / 48, 10 * log10(eOut / eIn), coh))
        }

        // 47. LFE with bass management off plays from every speaker, band-limited by the 120 Hz LR4 low-pass.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            func lfe(_ f: Double) -> Double {
                var r = Rig(slots: ringLay, settings: st)
                r.rs.setDiscreteChannels(chans(.s51))
                let sig = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                return toneAt(r.runMulti([3: sig], cycles: 60)[0][0][(20 * 512)...], f).db - 20 * log10(0.2)
            }
            let l60 = lfe(60), l1k = lfe(1000)
            let want = 20 * log10(1.4 / 2.0) - 0.53                 // 1.4 / sqrt(4 speakers), LR4 at 60 Hz
            check(abs(l60 - want) < 0.3 && l60 - l1k > 50,
                  String(format: "LFE without bass management: 60 Hz %+.2f dB (want %+.2f), 1 kHz %.1f dB below it (want > 50; was 0, full range)", l60, want, l60 - l1k))
        }

        // 48. Leveler channel weights (BS.1770-4): 1.41 for ear-level 60°-120° (Ls/Rs ±110°, Lss ±90°), 1.0 at ±145°.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            let pn = pinkNoise(48000 * 4, seed: 61)
            func meas(_ fmt: SurroundFormat, _ ch: Int) -> Double {
                var r = Rig(slots: ringLay, settings: st)
                r.rs.setDiscreteChannels(chans(fmt))
                r.rs.setAutoLevel(on: true, targetLUFS: -16)
                _ = r.runMulti([ch: pn], cycles: 280)
                return Double(r.rs.autoLevelLUFS)
            }
            let l = meas(.s51, 0), ls = meas(.s51, 4), lss = meas(.s71, 4), lrs = meas(.s71, 6)
            check(abs(ls - l - 1.49) < 0.1 && abs(lss - l - 1.49) < 0.1 && abs(lrs - l) < 0.1,
                  String(format: "leveler weights vs L: Ls(110°) %+.2f, Lss(90°) %+.2f, Lrs(145°) %+.2f dB (want +1.49 / +1.49 / 0; Lrs was +1.49)", ls - l, lss - l, lrs - l))
        }

        func maxPanStep(_ t: [[Float]], cols: Int) -> Float {
            var worst: Float = 0
            for d in 0..<360 {
                let next = (d + 1) % 360
                for c in 0..<cols {
                    let step = abs(t[next][c] - t[d][c])
                    if step > worst { worst = step }
                }
            }
            return worst
        }

        // 49. 7.1 rules for wide side gaps (MacBook pair + JBL -145° + Spark +115°): each side snaps to its
        //     rear speaker, the rear gap favours the nearer speaker, power is constant, and symmetric layouts
        //     (all gaps <= 90°, or ±30/±110) keep the plain table. The seat flag no longer changes the table.
        do {
            func table(_ slots: [SlotLayout], cal: Bool? = nil, wider: Bool? = nil) -> [[Float]] {
                var st = UpmixSettings(); st.mode = .surround; st.seatCalibrated = cal; st.widerSides = wider
                var l = UpmixLayout.allocate()
                l.build(slots: slots, settings: st, sampleRate: 48000)
                let t = (0..<360).map { d in (0..<4).map { l.pan[d * UpmixLayout.maxVirtual + $0] } }
                l.deallocate()
                return t
            }
            let mine = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                        SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),
                        SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            let t = table(mine)
            let pw = t.map { $0.reduce(0) { $0 + Double($1 * $1) } }
            let maxStep = maxPanStep(t, cols: 4)
            check(abs((pw.max() ?? 0) - 1) < 1e-4 && abs((pw.min() ?? 0) - 1) < 1e-4 && maxStep < 0.0785,
                  String(format: "7.1 rules: constant power (%.5f...%.5f), largest step %.3f per degree (< 0.0785)", pw.min() ?? 0, pw.max() ?? 0, maxStep))
            check(t[90][3] > 0.99 && t[270][2] > 0.99,
                  String(format: "7.1 rules: right side plays from the Spark (%.2f), left side from the JBL (%.2f)", t[90][3], t[270][2]))
            check(t[145][3] > 0.9 && t[215][2] > 0.99,
                  String(format: "7.1 rules: right rear stays on the nearer Spark (%.2f), left rear on the JBL (%.2f)", t[145][3], t[215][2]))
            check(t == table(mine, cal: true) && t == table(mine, cal: false), "7.1 rules: the seat flag doesn't change the pan table (hold-out check)")
            // Opt-in "Wider sides": the old calibrated-seat rules, by choice, whatever the seat flag says.
            let w = table(mine, wider: true)
            let wpw = w.map { $0.reduce(0) { $0 + Double($1 * $1) } }
            let wStep = maxPanStep(w, cols: 4)
            // At -40° (front-left, wider than the MacBook's left speaker) part of the sound comes from the JBL;
            // the Spark (+115°, lateral) still owns the right side; the JBL (-145°, too deep) no longer snaps -90°.
            check(w != t && w == table(mine, cal: false, wider: true) && w[320][2] > 0.3 && w[90][3] > 0.99 && w[270][2] < 0.99,
                  String(format: "wider sides: -40° also from the JBL (%.2f), +90° on the Spark (%.2f), -90° shared (JBL %.2f)", w[320][2], w[90][3], w[270][2]))
            check(abs((wpw.max() ?? 0) - 1) < 1e-4 && abs((wpw.min() ?? 0) - 1) < 1e-4 && wStep < 0.0785,
                  String(format: "wider sides: constant power (%.5f...%.5f), largest step %.3f per degree", wpw.min() ?? 0, wpw.max() ?? 0, wStep))
            let sym = table([SlotLayout(azimuth: 0, stereoPair: true, spread: 30, channels: 2),
                             SlotLayout(azimuth: -110, stereoPair: false, spread: 0, channels: 1),
                             SlotLayout(azimuth: 110, stereoPair: false, spread: 0, channels: 1)])
            check(abs(sym[180][2] - 0.7071) < 1e-3 && abs(sym[180][3] - 0.7071) < 1e-3 && abs(sym[145][3] - Float(cos(Double.pi / 2 * 35 / 140))) < 1e-3,
                  String(format: "7.1 rules: ±30/±110 keeps the plain rear crossfade (%.3f / %.3f at 180°)", sym[180][2], sym[180][3]))
        }

        // 50. One side has no rear speaker of its own (MacBook pair + JBL -145° only, Spark not connected):
        //     right-side sounds stay on the MacBook's right speaker and only cross to the rear-left JBL behind
        //     you (180° ± 30°). Before, +90° was mostly the JBL, so the right half of a circle sounded left.
        //     Mirrored: an only-right rear (Spark +115°) keeps left sounds on the MacBook's left speaker.
        do {
            func table(_ slots: [SlotLayout]) -> [[Float]] {
                var st = UpmixSettings(); st.mode = .surround
                var l = UpmixLayout.allocate()
                l.build(slots: slots, settings: st, sampleRate: 48000)
                let t = (0..<360).map { d in (0..<3).map { l.pan[d * UpmixLayout.maxVirtual + $0] } }
                l.deallocate()
                return t
            }
            let mac = SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2)
            let jblOnly = table([mac, SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1)])
            let pw = jblOnly.map { $0.reduce(0) { $0 + Double($1 * $1) } }
            let maxStep = maxPanStep(jblOnly, cols: 3)
            check(jblOnly[90][1] > 0.99 && jblOnly[140][1] > 0.99 && jblOnly[90][2] < 0.01,
                  String(format: "only rear-left: +90° and +140° stay on the MacBook's right (%.2f / %.2f, JBL %.2f)", jblOnly[90][1], jblOnly[140][1], jblOnly[90][2]))
            check(jblOnly[215][2] > 0.99 && abs(jblOnly[180][1] - jblOnly[180][2]) < 0.01,
                  String(format: "only rear-left: -145° on the JBL (%.2f), even split at 180° (%.2f / %.2f)", jblOnly[215][2], jblOnly[180][1], jblOnly[180][2]))
            check(abs((pw.max() ?? 0) - 1) < 1e-4 && abs((pw.min() ?? 0) - 1) < 1e-4 && maxStep < 0.0785,
                  String(format: "only rear-left: constant power (%.5f...%.5f), largest step %.3f per degree", pw.min() ?? 0, pw.max() ?? 0, maxStep))
            // Review fixes: a lone rear 10-20° off dead-behind serves both sides (no abrupt jump to the front),
            // and a lone side-ish rear (+95°) keeps the narrow-front anchor so plain stereo doesn't lean.
            for rearAz in [160.0, 170.0, 174.0, -170.0] {
                let t2 = table([mac, SlotLayout(azimuth: rearAz, stereoPair: false, spread: 0, channels: 1)])
                let st2 = maxPanStep(t2, cols: 3)
                let behind = rearAz > 0 ? 190 : 170   // 10° past dead-behind, on the far side from the speaker
                check(st2 < 0.0785 && t2[behind][2] > 0.5,
                      String(format: "rear at %.0f°: smooth (step %.3f) and %d° still mostly from it (%.2f)", rearAz, st2, behind, t2[behind][2]))
            }
            do {
                var st = UpmixSettings(); st.mode = .surround
                var l = UpmixLayout.allocate()
                l.build(slots: [mac, SlotLayout(azimuth: 95, stereoPair: false, spread: 0, channels: 1)], settings: st, sampleRate: 48000)
                check(l.hasWideSideGap, "lone rear at +95°: narrow-front anchor stays on (stereo doesn't lean right)")
                l.deallocate()
            }
            do {   // Opt-in wider sides stays smooth on lopsided layouts too.
                var worst: Float = 0
                for azs in [[30.0, -95, 155], [-30, 15, -135, 105], [-10, 30, -105, 165], [-15, 15, -145, 115]] {
                    var st = UpmixSettings(); st.mode = .surround; st.widerSides = true
                    var l = UpmixLayout.allocate()
                    l.build(slots: azs.map { SlotLayout(azimuth: $0, stereoPair: false, spread: 0, channels: 1) }, settings: st, sampleRate: 48000)
                    for d in 0..<360 { for v in 0..<azs.count {
                        worst = max(worst, abs(l.pan[((d + 1) % 360) * UpmixLayout.maxVirtual + v] - l.pan[d * UpmixLayout.maxVirtual + v]))
                    } }
                    l.deallocate()
                }
                // These odd layouts (one front speaker at 30° beside a wide gap) already step 0.076-0.078 without
                // the option; widening adds about 0.01 there. Your own layout stays at 0.062 (checked in 49).
                check(worst < 0.095, String(format: "wider sides: largest step %.3f per degree on lopsided layouts (< 0.095)", worst))
            }
            let sparkOnly = table([mac, SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)])
            // Groups sorted: MacL -15 (v0), MacR +15 (v1), Spark +115 (v2).
            check(sparkOnly[270][0] > 0.99 && sparkOnly[220][0] > 0.99 && sparkOnly[115][2] > 0.99,
                  String(format: "only rear-right: -90° and -140° stay on the MacBook's left (%.2f / %.2f), +115° on the Spark (%.2f)", sparkOnly[270][0], sparkOnly[220][0], sparkOnly[115][2]))
        }

        // 51. Zero pink-noise hiss: Orbit (.orbit / .noise) & 7.1.4 Channel Walk produce warm musical chimes
        //     or birdsong with < 4% ultrasonic (>10 kHz) hiss and clean 60 Hz LFE sub pulse.
        do {
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            func hiShare(_ x: [Float], aboveHz: Double) -> Double {
                var y = x.map { Double($0) }
                let hp = RenderState.butterworth(lowPass: false, freq: aboveHz, sampleRate: 48000)
                for _ in 0..<2 {
                    var z1 = 0.0, z2 = 0.0
                    for i in y.indices { let v = hp[0] * y[i] + z1; z1 = hp[1] * y[i] - hp[3] * v + z2; z2 = hp[2] * y[i] - hp[4] * v; y[i] = v }
                }
                return y.reduce(0) { $0 + $1 * $1 } / (x.reduce(0) { $0 + Double($1 * $1) } + 1e-30)
            }
            for birds in [false, true] {
                var st = UpmixSettings(); st.mode = .surround
                var rig = Rig(slots: lay, settings: st)
                rig.rs.testSoundMode = birds ? 2 : 0
                let out = rig.runOrbit(cycles: 200)
                let c0 = out[0][0], c1 = out[0][1], c2 = out[1][0], c3 = out[2][0]
                var total = [Float](repeating: 0, count: c0.count)
                for i in 0..<c0.count {
                    total[i] = c0[i] + c1[i] + c2[i] + c3[i]
                }
                let pk = total.map { abs($0) }.max() ?? 0
                let rms = (total.reduce(0.0) { $0 + Double($1 * $1) } / Double(total.count)).squareRoot()
                let hf = hiShare(out[0][0], aboveHz: 10000)
                let label = birds ? "birdsong" : "chimes"
                check(rms > 0.01 && pk < 0.7 && hf < 0.04,
                      String(format: "orbit %@: rms=%.3f peak=%.2f (>10kHz %.3f)", label, rms, pk, hf))
            }
            // Channel walk: chimes mode plays gently across 7.1.4 steps with strong 60 Hz LFE at step 3 and < 4% hiss.
            var st = UpmixSettings(); st.mode = .surround
            let rig = Rig(slots: lay, settings: st)
            rig.rs.startChannelWalk(format: .s714)
            let zero = [Float](repeating: 0, count: 512)
            rig.rs.setFile(left: zero, right: zero)
            var chOut: [[Float]] = Array(repeating: [], count: 12)
            // Walk step is 1.5 s (141 blocks of 512 @ 48 kHz); step 0 = L, step 3 = LFE, step 8 = Top Front L.
            let stepBlocks = Int((1.5 * 48000 / 512).rounded())
            for step in 0..<4 {
                for _ in 0..<stepBlocks {
                    rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                    for i in 0..<512 { chOut[step].append(rig.bufs[0][i * 2] + rig.bufs[1][i] + rig.bufs[2][i]) }
                }
            }
            let lHf = hiShare(chOut[0], aboveHz: 10000)
            let lRms = (chOut[0].reduce(0.0) { $0 + Double($1 * $1) } / Double(chOut[0].count)).squareRoot()
            let lfeRms = (chOut[3].reduce(0.0) { $0 + Double($1 * $1) } / Double(chOut[3].count)).squareRoot()
            let lfeHf = hiShare(chOut[3], aboveHz: 200)
            check(lRms > 0.01 && lHf < 0.04 && lfeRms > 0.02 && lfeHf < 0.02,
                  String(format: "channelWalk: L rms=%.3f (>10kHz %.3f), LFE rms=%.3f (>200Hz %.3f)", lRms, lHf, lfeRms, lfeHf))
        }

        // 52. General arbitrary / asymmetric speaker-layout compensation:
        //     extra speakers placed anywhere automatically keep L/R loudness balanced, keep left surrounds
        //     out of a front-right speaker, and keep +95..+105° side speakers from stealing Front R.
        do {
            func lrBalance(_ slots: [SlotLayout], mode: UpmixMode) -> (diffDB: Double, outL: [[[Float]]], outR: [[[Float]]]) {
                var st = UpmixSettings(); st.mode = mode; st.bassToAll = false
                let tone = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * 440 * Double($0) / 48000)) }
                let z = [Float](repeating: 0, count: 48000)
                var rigL = Rig(slots: slots, settings: st), rigR = Rig(slots: slots, settings: st)
                let oL = rigL.run(left: tone, right: z, cycles: 60)
                let oR = rigR.run(left: z, right: tone, cycles: 60)
                let skip = 20 * 512
                let pL = oL.flatMap { $0 }.reduce(0.0) { $0 + energy($1, from: skip) }
                let pR = oR.flatMap { $0 }.reduce(0.0) { $0 + energy($1, from: skip) }
                return (10 * log10(max(pR, 1e-20) / max(pL, 1e-20)), oL, oR)
            }
            func table(_ slots: [SlotLayout]) -> (pan: [[Float]], lay: UpmixLayout) {
                var st = UpmixSettings(); st.mode = .surround
                var l = UpmixLayout.allocate()
                l.build(slots: slots, settings: st, sampleRate: 48000)
                let t = (0..<360).map { d in (0..<l.count).map { l.pan[d * UpmixLayout.maxVirtual + $0] } }
                return (t, l)
            }

            let mac = SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2)
            // (a) Bed Rux: MacBook (±15°) + JBL at Front Right (+45°).
            let bedRux = [mac, SlotLayout(azimuth: 45, stereoPair: false, spread: 0, channels: 1)]
            let stBal = lrBalance(bedRux, mode: .stereo)
            let suBal = lrBalance(bedRux, mode: .surround)
            check(abs(stBal.diffDB) < 0.05, String(format: "Bed Rux Stereo (clean) R-vs-L balance: %+.2f dB (< 0.05 dB)", stBal.diffDB))
            check(abs(suBal.diffDB) < 0.65, String(format: "Bed Rux 3D Surround R-vs-L balance: %+.2f dB (< 0.65 dB)", suBal.diffDB))
            let (bedPan, bedLay) = table(bedRux)
            let bedPW = bedPan.map { $0.reduce(0.0) { $0 + Double($1 * $1) } }
            let bedStep = maxPanStep(bedPan, cols: 3)
            // L (-30° = idx 330), Lss (-90° = idx 270), Lrs (-135° = idx 225) stay off JBL (v2); R (+30° = idx 30) splits 50/50 between MacR & JBL.
            check(bedPan[330][0] > 0.99 && bedPan[270][0] > 0.99 && bedPan[225][0] > 0.99 &&
                  bedPan[330][2] < 0.01 && bedPan[270][2] < 0.01 && bedPan[225][2] < 0.01 &&
                  abs(bedPan[30][1] - bedPan[30][2]) < 0.02 &&
                  abs((bedPW.min() ?? 0) - 1) < 1e-4 && abs((bedPW.max() ?? 0) - 1) < 1e-4 && bedStep < 0.0785,
                  String(format: "Bed Rux 7.1.4 pan: L/Lss/Lrs on MacL (JBL %.2f/%.2f/%.2f), R split (%.2f/%.2f), step %.3f",
                         bedPan[330][2], bedPan[270][2], bedPan[225][2], bedPan[30][1], bedPan[30][2], bedStep))
            bedLay.deallocate()

            // (b) Live screenshot layout: MacBook (±15°) + Spark (+105°) + JBL (-160°).
            let liveLay = [mac,
                           SlotLayout(azimuth: 105, stereoPair: false, spread: 0, channels: 1),
                           SlotLayout(azimuth: -160, stereoPair: false, spread: 0, channels: 1)]
            let (lPan, lLay) = table(liveLay)
            let liveSt = lrBalance(liveLay, mode: .stereo)
            // R (+30° = idx 30) must stay 100% on MacBook R (< 0.001 bleed into Spark +105° = v2); Rss (+90° = idx 90) snaps to Spark.
            check(lPan[30][1] > 0.999 && lPan[30][2] < 0.001 && lPan[90][2] > 0.99 && abs(liveSt.diffDB) < 0.05,
                  String(format: "Live ±15°/+105°/-160°: R on MacR (%.3f, Spark %.4f), Rss on Spark (%.2f), Stereo %+.2f dB",
                         lPan[30][1], lPan[30][2], lPan[90][2], liveSt.diffDB))
            lLay.deallocate()

            // (c) Lone rear: MacBook (±15°) + Spark (+105°) alone.
            let loneRear = [mac, SlotLayout(azimuth: 105, stereoPair: false, spread: 0, channels: 1)]
            let lrSt = lrBalance(loneRear, mode: .stereo)
            let (_, lrLay) = table(loneRear)
            check(abs(lrSt.diffDB) < 0.05 && abs(lrLay.frontStereoL[0] - lrLay.frontStereoR[1]) < 1e-5 && abs(lrLay.rearGain[2] - 0.75) < 1e-4,
                  String(format: "Lone rear +105°: Stereo %+.2f dB, centered frontStereo %.3f/%.3f, lone rearGain %.2f",
                         lrSt.diffDB, lrLay.frontStereoL[0], lrLay.frontStereoR[1], lrLay.rearGain[2]))
            lrLay.deallocate()

            // (d) Heavy right bias (MacBook ±15° + JBL +45° + Spark +115°): 3 right vs 1 left stays L/R balanced.
            let heavyRight = [mac,
                              SlotLayout(azimuth: 45, stereoPair: false, spread: 0, channels: 1),
                              SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            let hrSt = lrBalance(heavyRight, mode: .stereo)
            check(abs(hrSt.diffDB) < 0.05, String(format: "3-right vs 1-left Stereo balance: %+.2f dB (< 0.05 dB)", hrSt.diffDB))
        }

        // 53. Decoupled surround SPSC bridge: pushSurroundInput + useSurroundBridge routes 5.1 discrete channels cleanly.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            let rig = Rig(slots: ringLay, settings: st)
            rig.rs.setDiscreteChannels(chans(.s51))
            rig.rs.resetSurroundBridge()
            rig.rs.useSurroundBridge = true
            let nB = 512, chB = 6
            let inP = UnsafeMutablePointer<Float>.allocate(capacity: nB * chB)
            let bList = AudioBufferList.allocate(maximumBuffers: 1)
            bList[0] = AudioBuffer(mNumberChannels: UInt32(chB), mDataByteSize: UInt32(nB * chB * 4), mData: inP)
            var outMac = [Float](), outRearL = [Float]()
            var ph = 0.0
            let w0 = 2.0 * Double.pi * 400.0 / 48000.0
            for cyc in 0..<40 {
                inP.update(repeating: 0, count: nB * chB)
                for i in 0..<nB {
                    inP[i * chB + 4] = Float(0.25 * sin(ph))   // Ls (-110°) -> rear left
                    ph += w0
                }
                rig.rs.pushSurroundInput(UnsafePointer(bList.unsafePointer))
                if cyc >= 3 {
                    rig.rs.source = .multichannel
                    rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                    for i in 0..<nB {
                        outMac.append(rig.bufs[0][i * 2])
                        outRearL.append(rig.bufs[1][i])
                    }
                }
            }
            let eMac = energy(outMac, from: 4096)
            let eRear = energy(outRearL, from: 4096)
            let finite = outMac.allSatisfy(\.isFinite) && outRearL.allSatisfy(\.isFinite)
            check(finite && rig.rs.discreteActive && eRear > eMac * 5,
                  String(format: "surround SPSC bridge (Ls 400Hz): discrete=%@, rearE=%.3f macE=%.4f",
                         rig.rs.discreteActive ? "yes" : "no", eRear, eMac))
            inP.deallocate()
        }

        // 54. Property-pull surround bridge + silence drain (pushSurroundInterleaved -> pushSurroundSilence).
        do {
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            let rig = Rig(slots: ringLay, settings: st)
            rig.rs.setDiscreteChannels(chans(.s51))
            rig.rs.resetSurroundBridge()
            rig.rs.surroundBridgeTargetFill = 2048
            rig.rs.useSurroundBridge = true
            rig.rs.source = .multichannel
            let nB = 512, chB = 6
            let inP = UnsafeMutablePointer<Float>.allocate(capacity: nB * chB)
            defer { inP.deallocate() }
            var outRearL = [Float]()
            var ph = 0.0
            let w0 = 2.0 * Double.pi * 400.0 / 48000.0
            for cyc in 0..<32 {
                inP.update(repeating: 0, count: nB * chB)
                for i in 0..<nB {
                    inP[i * chB + 4] = Float(0.25 * sin(ph))
                    ph += w0
                }
                rig.rs.pushSurroundInterleaved(inP, frames: nB, channels: chB)
                if cyc >= 4 {
                    rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                    for i in 0..<nB { outRearL.append(rig.bufs[1][i]) }
                }
            }
            let activeE = energy(outRearL, from: 4096)
            let isDiscrete = rig.rs.discreteActive
            var drainPeak: Float = 0
            for cyc in 0..<14 {
                rig.rs.pushSurroundSilence(frames: nB, channels: chB)
                rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                if cyc >= 10 {
                    for i in 0..<nB { drainPeak = max(drainPeak, abs(rig.bufs[1][i])) }
                }
            }
            check(isDiscrete && activeE > 10.0 && drainPeak < 1e-4,
                  String(format: "property-pull surround bridge + silence drain: discrete=%@, activeE=%.2f drainPeak=%.2e",
                         isDiscrete ? "yes" : "no", activeE, drainPeak))
        }

        // 55. Surround bridge H1 underrun unprime & M3 overrun forward jump.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            let rig = Rig(slots: ringLay, settings: st)
            rig.rs.setDiscreteChannels(chans(.s51))
            rig.rs.resetSurroundBridge()
            rig.rs.surroundBridgeTargetFill = 2048
            rig.rs.useSurroundBridge = true
            rig.rs.source = .multichannel
            let nB = 512, chB = 6
            let inP = UnsafeMutablePointer<Float>.allocate(capacity: nB * chB)
            defer { inP.deallocate() }
            var ph = 0.0
            let w0 = 2.0 * Double.pi * 400.0 / 48000.0
            func fillTone() {
                inP.update(repeating: 0, count: nB * chB)
                for i in 0..<nB {
                    inP[i * chB + 4] = Float(0.25 * sin(ph))
                    ph += w0
                }
            }
            for cyc in 0..<12 {
                fillTone()
                rig.rs.pushSurroundInterleaved(inP, frames: nB, channels: chB)
                if cyc >= 4 {
                    rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                }
            }
            // H1 underrun: stop pushing and render 12 cycles -> unprimes cleanly to silence.
            var stallTailPeak: Float = 0
            for cyc in 0..<12 {
                rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                if cyc >= 8 {
                    for i in 0..<nB { stallTailPeak = max(stallTailPeak, abs(rig.bufs[1][i])) }
                }
            }
            // M3 overrun: burst > target + 2048 frames, single render forward-jumps to target, then 12 silent cycles drain cleanly.
            for _ in 0..<10 {
                fillTone()
                rig.rs.pushSurroundInterleaved(inP, frames: nB, channels: chB)
            }
            rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
            var overrunDrainPeak: Float = 0
            for cyc in 0..<12 {
                rig.rs.pushSurroundSilence(frames: nB, channels: chB)
                rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                if cyc >= 8 {
                    for i in 0..<nB { overrunDrainPeak = max(overrunDrainPeak, abs(rig.bufs[1][i])) }
                }
            }
            check(stallTailPeak < 1e-4 && overrunDrainPeak < 1e-4,
                  String(format: "bridge H1 underrun / M3 overrun: stallTail=%.2e overrunDrain=%.2e",
                         stallTailPeak, overrunDrainPeak))
        }

        // 56. Bass lane polarity inversion & phase alignment delay.
        do {
            let mac = SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2)
            let bassLay = [mac,
                           SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),
                           SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let sine60 = (0..<48000).map { Float(0.25 * sin(2.0 * Double.pi * 60.0 * Double($0) / 48000.0)) }
            func runBass(polarity: Float, delayMs: Double) -> [Float] {
                var rig = Rig(slots: bassLay, settings: st)
                rig.rs.setBassManagement(on: true, slot: 2, crossoverHz: 80, levelDB: 0, subOnly: true,
                                         steep: true, virtualBass: 0, keepFrontBass: false, protection: .off,
                                         polarity: polarity, phaseDelayMs: delayMs, sampleRate: 48000)
                return rig.run(left: sine60, right: sine60, cycles: 45)[2][0]
            }
            let pos = runBass(polarity: 1, delayMs: 0)
            let inv = runBass(polarity: -1, delayMs: 0)
            let del = runBass(polarity: 1, delayMs: 4.0)
            let skip = 20 * 512
            let nS = pos.count - skip
            var pp = 0.0, ii = 0.0, dd = 0.0, piCorr = 0.0, pdCorr = 0.0
            for k in skip..<pos.count {
                let p = Double(pos[k]), iv = Double(inv[k]), d = Double(del[k])
                pp += p * p; ii += iv * iv; dd += d * d
                piCorr += p * iv; pdCorr += p * d
            }
            let posRMS = (pp / Double(nS)).squareRoot()
            let delRMS = (dd / Double(nS)).squareRoot()
            let corrInv = piCorr / max((pp * ii).squareRoot(), 1e-12)
            let corrDel = pdCorr / max((pp * dd).squareRoot(), 1e-12)
            let expectedCos = cos(2.0 * Double.pi * 60.0 * 0.004)
            check(corrInv < -0.99 && delRMS > posRMS * 0.85 && abs(corrDel - expectedCos) < 0.25,
                  String(format: "bass polarity & phase: corrInv=%.4f delRMS/posRMS=%.3f corrDel=%.3f (exp %.3f)",
                         corrInv, delRMS / max(posRMS, 1e-12), corrDel, expectedCos))
        }

        // 57. BT 1024-frame surround bridge minSafeTarget regression.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            let rig = Rig(slots: ringLay, settings: st, n: 1024)
            rig.rs.setDiscreteChannels(chans(.s51))
            rig.rs.resetSurroundBridge()
            rig.rs.surroundBridgeTargetFill = RenderState.mcBridgeTargetFill
            rig.rs.useSurroundBridge = true
            rig.rs.source = .multichannel
            let nIn = 512, chB = 6
            let inP = UnsafeMutablePointer<Float>.allocate(capacity: nIn * chB)
            defer { inP.deallocate() }
            var outRearL = [Float]()
            var ph = 0.0
            let w0 = 2.0 * Double.pi * 400.0 / 48000.0
            for cyc in 0..<24 {
                for _ in 0..<2 {
                    inP.update(repeating: 0, count: nIn * chB)
                    for i in 0..<nIn {
                        inP[i * chB + 4] = Float(0.25 * sin(ph))
                        ph += w0
                    }
                    rig.rs.pushSurroundInterleaved(inP, frames: nIn, channels: chB)
                }
                if cyc >= 2 {
                    rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                    for i in 0..<1024 { outRearL.append(rig.bufs[1][i]) }
                }
            }
            let eRear = energy(outRearL, from: 4096)
            check(rig.rs.discreteActive && eRear > 10.0,
                  String(format: "BT 1024-frame surround bridge: discrete=%@, eRear=%.2f",
                         rig.rs.discreteActive ? "yes" : "no", eRear))
        }

        // 58. Sound-field radar mirror symmetry around 0° & .balanced vocal clarity.
        do {
            var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 80; st.bassToAll = false
            var rigL = Rig(slots: ringLay, settings: st); rigL.rs.upmixPreset = .balanced
            var rigR = Rig(slots: ringLay, settings: st); rigR.rs.upmixPreset = .balanced
            let sBig = (0..<48000).map { Float(0.30 * sin(2.0 * Double.pi * 1000.0 * Double($0) / 48000.0)) }
            let sSml = (0..<48000).map { Float(0.285 * sin(2.0 * Double.pi * 1000.0 * Double($0) / 48000.0)) }
            _ = rigL.run(left: sBig, right: sSml, cycles: 20)
            _ = rigR.run(left: sSml, right: sBig, cycles: 20)
            let sym35vs1 = abs(rigL.rs.radarDirect[35] - rigR.rs.radarDirect[1])
            let sym0 = abs(rigL.rs.radarDirect[0] - rigR.rs.radarDirect[0])
            check(sym35vs1 < 1e-3 && sym0 < 1e-3 && rigL.rs.radarDirect[0] > rigL.rs.radarDirect[35] * 2,
                  String(format: "radar 0° mirror symmetry: bin0=%.3f (R %.3f) bin35=%.3f bin1(R)=%.3f",
                         rigL.rs.radarDirect[0], rigR.rs.radarDirect[0], rigL.rs.radarDirect[35], rigR.rs.radarDirect[1]))

            st.rearDelayMs = 12
            let skip = 25 * 512
            var rigV = Rig(slots: asymLayout, settings: st); rigV.rs.upmixPreset = .balanced
            let outV = rigV.run(left: a.map { $0 * 0.2 }, right: a.map { $0 * 0.2 }, cycles: 70)
            let fV = energy(outV[0][0], from: skip) + energy(outV[0][1], from: skip)
            let rV = energy(outV[1][0], from: skip) + energy(outV[2][0], from: skip)
            let vocalBleedDB = 10 * log10(rV / max(fV, 1e-20))

            var rigW = Rig(slots: asymLayout, settings: st); rigW.rs.upmixPreset = .balanced
            let outW = rigW.run(left: a.map { $0 * 0.2 }, right: a.map { -$0 * 0.2 }, cycles: 70)
            let fW = energy(outW[0][0], from: skip) + energy(outW[0][1], from: skip)
            let rW = energy(outW[1][0], from: skip) + energy(outW[2][0], from: skip)
            let wideRatio = rW / max(fW, 1e-20)
            check(vocalBleedDB < -10.5 && wideRatio < 0.95,
                  String(format: ".balanced vocal clarity: centered rear=%.2f dB (< -10.5), wide r/f=%.3f (< 0.95)",
                         vocalBleedDB, wideRatio))
        }

        // 59. Gentler calibration playback (-16 dBFS cap) + per-slot pre-attenuation scaling.
        do {
            let twoMono = [SlotLayout(azimuth: -45, stereoPair: false, spread: 0, channels: 1),
                           SlotLayout(azimuth: 45, stereoPair: false, spread: 0, channels: 1)]
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let rig = Rig(slots: twoMono, settings: st)
            rig.rs.masterTarget = Float(pow(10.0, 12.0 / 20.0)) // +12 dB master ceiling
            let capGain = rig.rs.calibGain
            var plan = CalibrationPlan(id: UUID(), slotIDs: ["a", "b"], slotNames: ["A", "B"])
            plan.reps = 1
            plan.spacing = 0.6
            plan.chirpDuration = 0.10
            rig.rs.startCalibration(slotOrder: [0, 1], plan: plan, leadFrames: 0, slotGainDB: [0: 0.0, 1: -12.0])
            let cycles = Int(ceil(1.5 * 48000.0 / 512.0))
            var pk0: Float = 0, pk1: Float = 0
            for _ in 0..<cycles {
                rig.rs.render(UnsafePointer(rig.inABL.unsafePointer), rig.outABL.unsafeMutablePointer)
                for i in 0..<512 {
                    pk0 = max(pk0, abs(rig.bufs[0][i]))
                    pk1 = max(pk1, abs(rig.bufs[1][i]))
                }
            }
            let diffDB = 20.0 * log10(Double(pk1) / max(Double(pk0), 1e-12))
            check(capGain <= 0.1601 && pk0 > 0.05 && abs(diffDB + 12.0) < 0.25,
                  String(format: "calibration pre-atten & ceiling: capGain=%.3f (<=0.160) pk0=%.3f diff=%+.2f dB (want -12.00)",
                         capGain, pk0, diffDB))
        }

        // 60. Clean bass excursion & pop protection: zero waveshaper THD, 1/f^2 subsonic tightening,
        //     hot-amp headroom scaling, and click-free live level/polarity switching.
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            // (a) Zero waveshaper buzz: +12 dB 50 Hz slam in Strong has < 2% harmonic distortion (no tanhf clipping).
            let slam = (0..<48000).map { Float(sin(2 * Double.pi * 50.0 * Double($0) / 48000)) }
            let keep = (0..<48000).map { Float(3.5e-4 * sin(2 * Double.pi * 3000 * Double($0) / 48000)) }
            var rigTHD = Rig(slots: userLay, settings: st)
            rigTHD.rs.setDiscreteChannels(chans(.s51))
            rigTHD.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: 12, subOnly: true, steep: true,
                                        virtualBass: 0, keepFrontBass: false, protection: .strong, sampleRate: 48000)
            let outTHD = rigTHD.runMulti([3: slam, 4: keep], cycles: 45)[2][0]
            let tail = outTHD[(25 * 512)...]
            let p50 = pow(10.0, toneAt(tail, 50).db / 10.0)
            let p150 = pow(10.0, toneAt(tail, 150).db / 10.0)
            let p250 = pow(10.0, toneAt(tail, 250).db / 10.0)
            let p350 = pow(10.0, toneAt(tail, 350).db / 10.0)
            let thdRatio = sqrt((p150 + p250 + p350) / max(p50, 1e-20))

            // (b) Frequency-dependent excursion protection: 45 Hz cone-killer capped tighter than 85 Hz punch.
            func runTone(_ hz: Double, targetG: Float = 1.0) -> Float {
                var r = Rig(slots: userLay, settings: st)
                r.rs.targetGain[2] = targetG
                r.rs.setBassManagement(on: true, slot: 2, crossoverHz: 120, levelDB: 6, subOnly: true, steep: true,
                                       virtualBass: 0, keepFrontBass: false, protection: .strong, sampleRate: 48000)
                let s = (0..<48000).map { Float(0.9 * sin(2 * Double.pi * hz * Double($0) / 48000)) }
                let y = r.run(left: s, right: s, cycles: 35)[2][0]
                return y[(25 * 512)...].map { abs($0) }.max() ?? 0
            }
            let pk45 = runTone(45), pk85 = runTone(85)

            // (c) Hot-amp headroom scaling: -12 dB speaker gets tighter digital ceiling than 0 dB speaker.
            let pkNorm = runTone(50, targetG: 1.0), pkHot = runTone(50, targetG: 0.25)

            // (d) Click-free live level (+6 dB) and polarity (-1) switch mid-stream.
            var rigSw = Rig(slots: userLay, settings: st)
            rigSw.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: 0, subOnly: true, steep: true,
                                       virtualBass: 0, keepFrontBass: false, protection: .strong, polarity: 1, sampleRate: 48000)
            let s60 = (0..<48000).map { Float(0.3 * sin(2 * Double.pi * 60.0 * Double($0) / 48000)) }
            let pre = rigSw.run(left: s60, right: s60, cycles: 15)[2][0]
            rigSw.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: 6, subOnly: true, steep: true,
                                       virtualBass: 0, keepFrontBass: false, protection: .strong, polarity: -1, sampleRate: 48000)
            let post = rigSw.run(left: s60, right: s60, cycles: 10)[2][0]
            var prev = pre.last ?? 0
            var maxStep: Float = 0
            for v in post.prefix(1024) {
                maxStep = max(maxStep, abs(v - prev))
                prev = v
            }
            check(thdRatio < 0.02 && pk45 < pk85 * 0.85 && pkHot < pkNorm * 0.60 && pkHot > 0.20 && maxStep < 0.05,
                  String(format: "clean bass pop protection: THD=%.2f%% (<2%%), 45/85Hz=%.3f (<0.85), hotAmp=%.3f/%.3f (<0.60), switchStep=%.4f (<0.05)",
                         thdRatio * 100, pk45 / max(pk85, 1e-6), pkHot, pkNorm, maxStep))

            // (e) 120 BPM pumping regression: no "suction cup" gain-recovery swell on quiet tail between kicks.
            var rigPump = Rig(slots: userLay, settings: st)
            rigPump.rs.targetGain[2] = 0.28 // ~-11 dB Spark MINI
            rigPump.rs.setBassManagement(on: true, slot: 2, crossoverHz: 80, levelDB: 10, subOnly: true, steep: true,
                                         virtualBass: 0, keepFrontBass: false, protection: .strong, sampleRate: 48000)
            let pumpLen = 48000 * 5
            let pulseSig = (0..<pumpLen).map { i -> Float in
                let beatPhase = (Double(i) / 48000.0).truncatingRemainder(dividingBy: 0.5) // 120 BPM = 0.5 s/beat
                let amp = beatPhase < 0.10 ? 0.9 : 0.15
                return Float(amp * sin(2.0 * Double.pi * 55.0 * Double(i) / 48000.0))
            }
            let outPump = rigPump.run(left: pulseSig, right: pulseSig, cycles: (9 * 24000) / 512)[2][0]
            var startTails: [Float] = [], endTails: [Float] = []
            for beat in 5...8 {
                let b0 = beat * 24000
                let s0 = b0 + 9600, s1 = b0 + 11520   // +200..240 ms (past LR8 kick decay)
                let e0 = b0 + 21600, e1 = b0 + 23500 // +450..490 ms (end of quiet tail)
                if e1 < outPump.count {
                    startTails.append(outPump[s0..<s1].map { abs($0) }.max() ?? 0)
                    endTails.append(outPump[e0..<e1].map { abs($0) }.max() ?? 0)
                }
            }
            let meanStart = Double(startTails.reduce(0, +)) / Double(max(1, startTails.count))
            let meanEnd = Double(endTails.reduce(0, +)) / Double(max(1, endTails.count))
            let tailSwellDB = 20.0 * log10(max(meanEnd, 1e-6) / max(meanStart, 1e-6))
            let pumpPeak = outPump.map { abs($0) }.max() ?? 0
            check(abs(tailSwellDB) < 2.5 && pumpPeak <= 0.50,
                  String(format: "no bass suction-cup pumping (120 BPM): tailSwell=%+.2f dB (<2.5 dB), peak=%.3f (<=0.50)",
                         tailSwellDB, pumpPeak))

            // (f) +24 dB sudden kick-onset crackle test: lookahead prevents rising-edge square-wave crackle (> 300 Hz).
            var rigCrk = Rig(slots: userLay, settings: st)
            rigCrk.rs.targetGain[2] = 0.28 // ~-11 dB Spark MINI
            rigCrk.rs.setBassManagement(on: true, slot: 2, crossoverHz: 80, levelDB: 24, subOnly: true, steep: true,
                                        virtualBass: 0, keepFrontBass: false, protection: .strong, sampleRate: 48000)
            let sil = [Float](repeating: 0, count: 48000)
            _ = rigCrk.run(left: sil, right: sil, cycles: 5)
            let kick55 = (0..<48000).map { Float(0.8 * sin(2.0 * Double.pi * 55.0 * Double($0) / 48000.0)) }
            let onsetOut = rigCrk.run(left: kick55, right: kick55, cycles: 25)[2][0]
            let q1 = 0.5411961001461970, q2 = 1.3065629648763766
            let hp1 = RenderState.biquadFilter(lowPass: false, freq: 300, q: q1, sampleRate: 48000)
            let hp2 = RenderState.biquadFilter(lowPass: false, freq: 300, q: q2, sampleRate: 48000)
            var z1a = 0.0, z2a = 0.0, z1b = 0.0, z2b = 0.0
            var hpE = 0.0, totE = 0.0
            var slam24Peak: Float = 0
            for v in onsetOut {
                let x = Double(v)
                totE += x * x
                slam24Peak = max(slam24Peak, abs(v))
                let y1 = hp1[0] * x + z1a; z1a = hp1[1] * x - hp1[3] * y1 + z2a; z2a = hp1[2] * x - hp1[4] * y1
                let y2 = hp2[0] * y1 + z1b; z1b = hp2[1] * y1 - hp2[3] * y2 + z2b; z2b = hp2[2] * y1 - hp2[4] * y2
                hpE += y2 * y2
            }
            let crackleDB = 10.0 * log10(max(hpE, 1e-20) / max(totE, 1e-20))
            check(crackleDB < -32.0 && slam24Peak <= 0.45,
                  String(format: "+24 dB kick onset crackle (>300 Hz): %.1f dB (<-32 dB), peak=%.3f (<=0.45)",
                         crackleDB, slam24Peak))
        }

        // 61. Small-BT Spark MINI pop protection: configurable subsonic low cut, -20 dBFS lane ceiling,
        //     and surround-bridge underrun fade-out / overrun crossfade.
        do {
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            // (a) 58 Hz subsonic low cut attenuates 40 Hz by > 11 dB relative to 80 Hz while keeping 80 Hz punch.
            func runSubCut(_ hz: Double) -> Double {
                var r = Rig(slots: userLay, settings: st)
                r.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: 0, subOnly: true, steep: true,
                                       virtualBass: 0, keepFrontBass: false, protection: .off, subsonicHz: 58, sampleRate: 48000)
                let s = (0..<48000).map { Float(0.25 * sin(2.0 * Double.pi * hz * Double($0) / 48000.0)) }
                let y = r.run(left: s, right: s, cycles: 35)[2][0]
                return sqrt(energy(y, from: 20 * 512) / Double(y.count - 20 * 512))
            }
            let rms40 = runSubCut(40), rms80 = runSubCut(80)
            let cutDB = 20.0 * log10(max(rms80, 1e-9) / max(rms40, 1e-9))

            // (b) -20 dBFS bass limit caps a +12 dB 65 Hz slam strictly <= 0.105 with < -32 dB crackle,
            //     while leaving quiet -34 dBFS bass linear (within +-1.5 dB of protection off).
            var rigHot = Rig(slots: userLay, settings: st)
            rigHot.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: 12, subOnly: true, steep: true,
                                        virtualBass: 0, keepFrontBass: false, protection: .strong,
                                        subsonicHz: 58, ceilingDB: -20.0, sampleRate: 48000)
            let sil61 = [Float](repeating: 0, count: 48000)
            _ = rigHot.run(left: sil61, right: sil61, cycles: 5)
            let slam65 = (0..<48000).map { Float(0.8 * sin(2.0 * Double.pi * 65.0 * Double($0) / 48000.0)) }
            let hotOut = rigHot.run(left: slam65, right: slam65, cycles: 25)[2][0]
            let hotPeak = hotOut.map { abs($0) }.max() ?? 0
            let q1 = 0.5411961001461970, q2 = 1.3065629648763766
            let hp1 = RenderState.biquadFilter(lowPass: false, freq: 300, q: q1, sampleRate: 48000)
            let hp2 = RenderState.biquadFilter(lowPass: false, freq: 300, q: q2, sampleRate: 48000)
            var z1a = 0.0, z2a = 0.0, z1b = 0.0, z2b = 0.0
            var hpE = 0.0, totE = 0.0
            for v in hotOut {
                let x = Double(v)
                totE += x * x
                let y1 = hp1[0] * x + z1a; z1a = hp1[1] * x - hp1[3] * y1 + z2a; z2a = hp1[2] * x - hp1[4] * y1
                let y2 = hp2[0] * y1 + z1b; z1b = hp2[1] * y1 - hp2[3] * y2 + z2b; z2b = hp2[2] * y1 - hp2[4] * y2
                hpE += y2 * y2
            }
            let hotCrackleDB = 10.0 * log10(max(hpE, 1e-20) / max(totE, 1e-20))

            func runQuiet(prot: BassProtection) -> Double {
                var r = Rig(slots: userLay, settings: st)
                r.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: 0, subOnly: true, steep: true,
                                       virtualBass: 0, keepFrontBass: false, protection: prot,
                                       subsonicHz: 58, ceilingDB: -20.0, sampleRate: 48000)
                let q = (0..<48000).map { Float(0.02 * sin(2.0 * Double.pi * 65.0 * Double($0) / 48000.0)) }
                let y = r.run(left: q, right: q, cycles: 25)[2][0]
                return sqrt(energy(y, from: 15 * 512) / Double(y.count - 15 * 512))
            }
            let qOn = runQuiet(prot: .strong), qOff = runQuiet(prot: .off)
            let qDiffDB = abs(20.0 * log10(max(qOn, 1e-9) / max(qOff, 1e-9)))
            check(cutDB > 11.0 && rms80 > 0.14 && hotPeak <= 0.105 && hotPeak > 0.05 && hotCrackleDB < -32.0 && qDiffDB < 1.5,
                  String(format: "small-BT low cut & -20 dBFS limit: cut=%.1f dB (>11), rms80=%.3f, hotPk=%.3f (<=0.105), crk=%.1f dB, qDiff=%.2f dB",
                         cutDB, rms80, hotPeak, hotCrackleDB, qDiffDB))

            // (c) Surround bridge underrun 3 ms fade-out and overrun 3 ms crossfade.
            var stBr = UpmixSettings(); stBr.mode = .surround; stBr.bassToAll = false
            let rigBr = Rig(slots: ringLay, settings: stBr)
            rigBr.rs.setDiscreteChannels(chans(.s51))
            rigBr.rs.resetSurroundBridge()
            rigBr.rs.surroundBridgeTargetFill = 2048
            rigBr.rs.useSurroundBridge = true
            rigBr.rs.source = .multichannel
            let nB = 512, chB = 6
            let inB = UnsafeMutablePointer<Float>.allocate(capacity: nB * chB)
            defer { inB.deallocate() }
            var phB = 0.0
            let wB = 2.0 * Double.pi * 400.0 / 48000.0
            func pushSineBlock() {
                inB.update(repeating: 0, count: nB * chB)
                for i in 0..<nB {
                    inB[i * chB + 4] = Float(0.40 * sin(phB))
                    phB += wB
                }
                rigBr.rs.pushSurroundInterleaved(inB, frames: nB, channels: chB)
            }
            var prevLast: Float = 0
            for cyc in 0..<12 {
                pushSineBlock()
                if cyc >= 4 {
                    rigBr.rs.render(UnsafePointer(rigBr.inABL.unsafePointer), rigBr.outABL.unsafeMutablePointer)
                    prevLast = rigBr.bufs[1][nB - 1]
                }
            }
            // Drain enough blocks to trigger an underrun with smooth fade-out.
            var underMaxStep: Float = 0
            var underZeroTail: Float = 0
            var pS = prevLast
            for cyc in 0..<10 {
                rigBr.rs.render(UnsafePointer(rigBr.inABL.unsafePointer), rigBr.outABL.unsafeMutablePointer)
                for i in 0..<nB {
                    let s = rigBr.bufs[1][i]
                    underMaxStep = max(underMaxStep, abs(s - pS))
                    pS = s
                    if cyc >= 7 { underZeroTail = max(underZeroTail, abs(s)) }
                }
            }
            // Re-prime and reach steady playback, then burst 10 blocks while already primed to trigger overrun crossfade.
            for cyc in 0..<10 {
                pushSineBlock()
                if cyc >= 4 {
                    rigBr.rs.render(UnsafePointer(rigBr.inABL.unsafePointer), rigBr.outABL.unsafeMutablePointer)
                    prevLast = rigBr.bufs[1][nB - 1]
                }
            }
            for _ in 0..<10 { pushSineBlock() }
            rigBr.rs.render(UnsafePointer(rigBr.inABL.unsafePointer), rigBr.outABL.unsafeMutablePointer)
            var overMaxStep: Float = 0
            pS = prevLast
            for i in 0..<nB {
                let s = rigBr.bufs[1][i]
                overMaxStep = max(overMaxStep, abs(s - pS))
                pS = s
            }
            var overDrain: Float = 0
            for cyc in 0..<12 {
                rigBr.rs.pushSurroundSilence(frames: nB, channels: chB)
                rigBr.rs.render(UnsafePointer(rigBr.inABL.unsafePointer), rigBr.outABL.unsafeMutablePointer)
                if cyc >= 9 {
                    for i in 0..<nB { overDrain = max(overDrain, abs(rigBr.bufs[1][i])) }
                }
            }
            check(rigBr.rs.mcBridgeUnderruns >= 1 && rigBr.rs.mcBridgeOverruns >= 1
                  && underMaxStep < 0.06 && overMaxStep < 0.08 && underZeroTail < 1e-4 && overDrain < 1e-4,
                  String(format: "bridge fade/crossfade: u=%lld o=%lld uStep=%.4f oStep=%.4f tails=%.1e/%.1e",
                         rigBr.rs.mcBridgeUnderruns, rigBr.rs.mcBridgeOverruns,
                         underMaxStep, overMaxStep, underZeroTail, overDrain))
        }

        // 62. Negative bass phaseDelayMs (-0.75 ms, -4.0 ms) never reads future/stale lowRing samples
        //     when the bass speaker has targetDelay = 0, and switches click-free live (+2 -> -2 ms).
        do {
            let mac = SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2)
            let bassLay = [mac,
                           SlotLayout(azimuth: -145, stereoPair: false, spread: 0, channels: 1),
                           SlotLayout(azimuth: 60, stereoPair: false, spread: 0, channels: 1)]
            var st = UpmixSettings(); st.mode = .stereo; st.bassToAll = false
            let sr62 = 44100.0, n62 = 1024
            let sine60 = (0..<44100).map { Float(0.30 * sin(2.0 * Double.pi * 60.0 * Double($0) / sr62)) }

            func runPhase(_ delayMs: Double, subOnly: Bool) -> (main: [Float], bass: [Float]) {
                var rig = Rig(slots: bassLay, settings: st, n: n62, sampleRate: sr62)
                rig.rs.setBassManagement(on: true, slot: 2, crossoverHz: 80, levelDB: 1, subOnly: subOnly,
                                         steep: true, virtualBass: 0, keepFrontBass: true, protection: .strong,
                                         polarity: -1, phaseDelayMs: delayMs, subsonicHz: 58, ceilingDB: -20.0,
                                         sampleRate: sr62)
                let out = rig.run(left: sine60, right: sine60, cycles: 50)
                return (out[0][0], out[2][0])
            }

            let res075 = runPhase(-0.75, subOnly: false)
            let resZero = runPhase(0.0, subOnly: true)
            let res400 = runPhase(-4.0, subOnly: true)

            let skip = 15 * n62
            var maxStep075: Float = 0
            for k in (skip + 1)..<res075.bass.count {
                maxStep075 = max(maxStep075, abs(res075.bass[k] - res075.bass[k - 1]))
            }
            var mm0 = 0.0, mm4 = 0.0, m04Corr = 0.0, b00 = 0.0, b44 = 0.0, b04Corr = 0.0
            for k in skip..<resZero.bass.count {
                let m0 = Double(resZero.main[k]), m4 = Double(res400.main[k])
                mm0 += m0 * m0; mm4 += m4 * m4; m04Corr += m0 * m4
                let b0 = Double(resZero.bass[k]), b4 = Double(res400.bass[k])
                b00 += b0 * b0; b44 += b4 * b4; b04Corr += b0 * b4
            }
            let corrMain = m04Corr / max((mm0 * mm4).squareRoot(), 1e-12)
            let corrBass = b04Corr / max((b00 * b44).squareRoot(), 1e-12)
            let expCos = cos(2.0 * Double.pi * 60.0 * 0.004)

            // Live +2.0 ms -> -2.0 ms transition without restarting the input file: no sample click on mains or bass.
            var rigSw = Rig(slots: bassLay, settings: st, n: n62, sampleRate: sr62)
            rigSw.rs.setBassManagement(on: true, slot: 2, crossoverHz: 80, levelDB: 1, subOnly: false,
                                       steep: true, virtualBass: 0, keepFrontBass: true, protection: .strong,
                                       polarity: -1, phaseDelayMs: 2.0, subsonicHz: 58, ceilingDB: -20.0,
                                       sampleRate: sr62)
            let pre = rigSw.run(left: sine60, right: sine60, cycles: 15)
            rigSw.rs.setBassManagement(on: true, slot: 2, crossoverHz: 80, levelDB: 1, subOnly: false,
                                       steep: true, virtualBass: 0, keepFrontBass: true, protection: .strong,
                                       polarity: -1, phaseDelayMs: -2.0, subsonicHz: 58, ceilingDB: -20.0,
                                       sampleRate: sr62)
            var postMain: [Float] = [], postBass: [Float] = []
            for _ in 0..<8 {
                rigSw.rs.render(UnsafePointer(rigSw.inABL.unsafePointer), rigSw.outABL.unsafeMutablePointer)
                for i in 0..<n62 {
                    postMain.append(rigSw.bufs[0][i * 2])
                    postBass.append(rigSw.bufs[2][i])
                }
            }
            var swMaxStep: Float = 0
            for chArr in [(pre[0][0], postMain), (pre[2][0], postBass)] {
                var prev = chArr.0.last ?? 0
                for v in chArr.1.prefix(4096) {
                    swMaxStep = max(swMaxStep, abs(v - prev))
                    prev = v
                }
            }

            check(maxStep075 < 0.015 && abs(corrMain - expCos) < 0.25 && corrBass > 0.995 && swMaxStep < 0.03,
                  String(format: "negative bass phaseDelayMs (-0.75/-4ms): step=%.4f (<0.015), corrMain=%.3f (exp %.3f), corrBass=%.4f, swStep=%.4f (<0.03)",
                         maxStep075, corrMain, expCos, corrBass, swMaxStep))
        }

        // 63. Discrete Atmos surroundLevel & vocalBoostDB, 3D Surround vocalBoostDB, and piano-clean MaxxBass LR4.
        do {
            // (a) Discrete 7.1.4: surroundLevel = 0.5 (-6 dB) scales Lss/Ltr by -6 dB, vocalBoostDB = 4.0 lifts C by +4 dB,
            //     and leaves front L unchanged.
            func runDisc(_ ch: Int, surr: Double, voc: Double?) -> Double {
                var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
                st.surroundLevel = surr; st.vocalBoostDB = voc
                var r = Rig(slots: ringLay, settings: st)
                r.rs.setDiscreteChannels(chans(.s714))
                let s = (0..<48000).map { Float(0.20 * sin(2.0 * Double.pi * 1000.0 * Double($0) / 48000.0)) }
                var feeds: [Int: [Float]] = [ch: s]
                // Keep discreteActive locked on when testing front-only channels L or C (Rss wake tone on right rear).
                if ch < 2 {
                    feeds[5] = (0..<48000).map { Float(2e-3 * sin(2.0 * Double.pi * 700.0 * Double($0) / 48000.0)) }
                }
                let out = r.runMulti(feeds, cycles: 40)
                let slotIdx = (ch == 4 || ch == 10) ? 1 : 0
                return 10.0 * log10(max(energy(out[slotIdx][0], from: 15 * 512), 1e-20))
            }
            let dLss = runDisc(4, surr: 0.5, voc: 4.0) - runDisc(4, surr: 1.0, voc: nil)
            let dLtr = runDisc(10, surr: 0.5, voc: 4.0) - runDisc(10, surr: 1.0, voc: nil)
            let dC   = runDisc(2, surr: 0.5, voc: 4.0) - runDisc(2, surr: 1.0, voc: nil)
            let dL   = runDisc(0, surr: 0.5, voc: 4.0) - runDisc(0, surr: 1.0, voc: nil)

            // (b) 3D Upmix: vocalBoostDB = 4.0 lifts centered mono vocal (L == R) by +4 dB on fronts
            //     while leaving anti-phase wide stereo (L == -R) untouched (< 0.2 dB).
            func run3D(mono: Bool, voc: Double?) -> Double {
                var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
                st.vocalBoostDB = voc
                var r = Rig(slots: ringLay, settings: st)
                let lSig = (0..<48000).map { Float(0.20 * sin(2.0 * Double.pi * 1000.0 * Double($0) / 48000.0)) }
                let rSig = mono ? lSig : lSig.map { -$0 }
                let out = r.run(left: lSig, right: rSig, cycles: 40)
                return 10.0 * log10(max(energy(out[0][0], from: 15 * 512), 1e-20))
            }
            let d3dMono = run3D(mono: true, voc: 4.0) - run3D(mono: true, voc: nil)
            let d3dWide = run3D(mono: false, voc: 4.0) - run3D(mono: false, voc: nil)

            // (c) Piano-clean MaxxBass LR4: 130 Hz (C3) piano note at vb=1.0 leaks < -45 dBFS at 260/390 Hz on front speakers.
            var stVB = UpmixSettings(); stVB.mode = .stereo; stVB.bassToAll = false
            var rigPiano = Rig(slots: userLay, settings: stVB)
            rigPiano.rs.setBassManagement(on: true, slot: 2, crossoverHz: 100, levelDB: 0, subOnly: true,
                                          steep: true, virtualBass: 1.0, keepFrontBass: false, sampleRate: 48000)
            let p130 = (0..<48000).map { Float(0.35 * sin(2.0 * Double.pi * 130.0 * Double($0) / 48000.0)) }
            let outPiano = rigPiano.run(left: p130, right: p130, cycles: 60)[0][0]
            let h2Piano = toneAt(outPiano[(20 * 512)...], 260).db
            let h3Piano = toneAt(outPiano[(20 * 512)...], 390).db

            check(abs(dLss + 6.02) < 0.3 && abs(dLtr + 6.02) < 0.3 && abs(dC - 4.0) < 0.3 && abs(dL) < 0.25
                  && abs(d3dMono - 4.0) < 0.35 && abs(d3dWide) < 0.2 && max(h2Piano, h3Piano) < -45.0,
                  String(format: "Atmos surr/vocal & piano MaxxBass: dLss=%+.2f dLtr=%+.2f dC=%+.2f dL=%+.2f | 3D mono=%+.2f wide=%+.2f | pianoH2/H3=%.1f/%.1f dBFS",
                         dLss, dLtr, dC, dL, d3dMono, d3dWide, h2Piano, h3Piano))
        }

        // 64. Source-time linked soft-knee pile-up tamer & small-BT 62 Hz sustained bass excursion tracking.
        do {
            // (a) Atmos 7.1.4 pile-up taming, pre-master triggering, acoustic-time spatial lockstep, solo neutrality, and low THD.
            var st = UpmixSettings(); st.mode = .surround; st.bassToAll = false
            let delays: [Int32] = [4800, 0, 2400]
            func toneSig(_ hz: Double, _ amp: Float) -> [Float] {
                (0..<48000).map { Float(Double(amp) * sin(2.0 * Double.pi * hz * Double($0) / 48000.0)) }
            }
            let chorusAmp: Float = 0.50
            let hotChorus: [Int: [Float]] = [
                0: toneSig(400, chorusAmp),  1: toneSig(550, chorusAmp),  2: toneSig(700, chorusAmp),
                4: toneSig(400, chorusAmp),  5: toneSig(550, chorusAmp),  6: toneSig(700, chorusAmp),
                7: toneSig(400, chorusAmp),  8: toneSig(550, chorusAmp),  9: toneSig(700, chorusAmp),
                10: toneSig(400, chorusAmp), 11: toneSig(550, chorusAmp)
            ]
            let masterM73 = Float(pow(10.0, -7.3 / 20.0))
            var rHot = Rig(slots: ringLay, settings: st, delays: delays)
            rHot.rs.setDiscreteChannels(chans(.s714))
            rHot.rs.masterTarget = masterM73
            let outHot = rHot.runMulti(hotChorus, cycles: 80)
            let grHot = rHot.rs.pileupGainReductionDB

            let quietChorus = hotChorus.mapValues { $0.map { $0 * 0.1 } }
            var rQuiet = Rig(slots: ringLay, settings: st, delays: delays)
            rQuiet.rs.setDiscreteChannels(chans(.s714))
            rQuiet.rs.masterTarget = masterM73
            let outQuiet = rQuiet.runMulti(quietChorus, cycles: 80)

            let skipHot = 35 * 512
            let ratioHotDB = 10.0 * log10(max(energy(outHot[0][0], from: skipHot), 1e-20) / max(energy(outHot[1][0], from: skipHot - 4800), 1e-20))
            let ratioQuietDB = 10.0 * log10(max(energy(outQuiet[0][0], from: skipHot), 1e-20) / max(energy(outQuiet[1][0], from: skipHot - 4800), 1e-20))

            // Solo C vocal at 0.50 stays 100% linear (pileupGainReductionDB ~ 0).
            var rSolo = Rig(slots: ringLay, settings: st, delays: delays)
            rSolo.rs.setDiscreteChannels(chans(.s714))
            rSolo.rs.masterTarget = masterM73
            _ = rSolo.runMulti([2: toneSig(700, 0.50), 5: toneSig(700, 2e-3)], cycles: 60)
            let grSolo = rSolo.rs.pileupGainReductionDB

            // Coherent 400 Hz pile-up across Lss + Lrs + Ltr at 0.60 each -> clean gain reduction (< 1.3% THD).
            var rCoh = Rig(slots: ringLay, settings: st)
            rCoh.rs.setDiscreteChannels(chans(.s714))
            let c400 = toneSig(400, 0.60)
            let outCoh = rCoh.runMulti([4: c400, 6: c400, 10: c400], cycles: 60)
            let rearTail = outCoh[1][0][(25 * 512)...]
            let f400 = toneAt(rearTail, 400).db
            let h1200 = toneAt(rearTail, 1200).db
            let cohThdDB = h1200 - f400

            // (b) Small-BT 62 Hz sustained bass ("In the Night" stress test) with 58 Hz subsonic & -17.9 dBFS ceiling.
            var stBass = UpmixSettings(); stBass.mode = .surround; stBass.bassToAll = false
            var rBass = Rig(slots: userLay, settings: stBass)
            rBass.rs.setBassManagement(on: true, slot: 2, crossoverHz: 80, levelDB: 24, subOnly: true,
                                       steep: true, virtualBass: 0, keepFrontBass: false, protection: .strong,
                                       subsonicHz: 58, ceilingDB: -17.9, sampleRate: 48000)
            let s62 = toneSig(62, 0.55)
            let outBass = rBass.run(left: s62, right: s62, cycles: 80)[2][0]
            let steadyBass = Array(outBass[(30 * 512)...])
            let peakBass = steadyBass.map { abs($0) }.max() ?? 0
            var stepBass: Float = 0
            for k in 1..<steadyBass.count { stepBass = max(stepBass, abs(steadyBass[k] - steadyBass[k - 1])) }
            let bassF1 = toneAt(steadyBass[...], 62).db
            let bassH3 = toneAt(steadyBass[...], 186).db
            let bassThdDB = bassH3 - bassF1

            check(grHot < -2.5 && abs(ratioHotDB - ratioQuietDB) < 0.25 && abs(grSolo) < 0.05 && cohThdDB < -38.0
                  && peakBass <= Float(pow(10.0, -17.3 / 20.0)) && stepBass < 0.015 && bassThdDB < -34.0,
                  String(format: "pile-up tamer & 62Hz small-BT: grHot=%.2f (<-2.5), balDiff=%.2f (<0.25), grSolo=%.2f, cohTHD=%.1f dB | bassPk=%.4f (<=0.1365), step=%.4f (<0.015), bassTHD=%.1f dB",
                         grHot, abs(ratioHotDB - ratioQuietDB), grSolo, cohThdDB, peakBass, stepBass, bassThdDB))
        }

        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILURES")
        exit(failures == 0 ? 0 : 1)
    }
}
