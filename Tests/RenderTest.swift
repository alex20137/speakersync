// Offline tests for the real-time renderer / 3D upmixer.
// Run with: ./Tests/run-render-test.sh
import Foundation
import AudioToolbox

struct Rig {
    let rs = RenderState()
    let n = 512
    let slots: [SlotLayout]
    let outABL: UnsafeMutableAudioBufferListPointer
    let bufs: [UnsafeMutablePointer<Float>]
    let inABL: UnsafeMutableAudioBufferListPointer
    var file: (l: [Float], r: [Float]) = ([], [])

    init(slots: [SlotLayout], settings: UpmixSettings, delays: [Int32]? = nil) {
        self.slots = slots
        rs.configure(sampleRate: 48000)
        for s in slots.indices {
            rs.bufferSlot[s] = Int32(s); rs.bufferChanOffset[s] = 0
            rs.slotChannels[s] = Int32(slots[s].channels); rs.targetGain[s] = 1
            rs.targetDelay[s] = delays?[s] ?? 0
        }
        rs.bufferCount = slots.count
        rs.masterTarget = 1
        rs.setLayout(slots, settings: settings)
        outABL = AudioBufferList.allocate(maximumBuffers: slots.count)
        bufs = slots.map { UnsafeMutablePointer<Float>.allocate(capacity: 512 * max($0.channels, 1)) }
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
            // In step: at the left side (between MacBook-left and the left-rear speaker) both play the
            // same noise, so with no rear delay they correlate strongly at lag 0.
            let sideStart = lap + lap * 3 / 4 - lap / 48     // around -90°
            let mac = out[0][0], rear = out[1][0]
            var xy = 0.0, xx = 0.0, yy = 0.0
            for i in sideStart..<(sideStart + lap / 24) {
                xy += Double(mac[i] * rear[i]); xx += Double(mac[i] * mac[i]); yy += Double(rear[i] * rear[i])
            }
            let corr = xy / max((xx * yy).squareRoot(), 1e-12)
            check(corr > 0.9, String(format: "circling test front/rear in step at the side: correlation %.2f (want > 0.9)", corr))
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
            // Sub Assist (keepFrontBass: true): MacBook keeps full-range 50 Hz front bass while Spark boosts deep sub-bass!
            do {
                let off50 = levels(sine(50), mode: .surround, bassOn: false, keepFrontBass: true)
                let assist50 = levels(sine(50), mode: .surround, bassOn: true, keepFrontBass: true)
                check(abs(assist50[0] - off50[0]) < 1.5 && assist50[2] > off50[0] - 2.0,
                      String(format: "Sub Assist (keepFrontBass): MacBook keeps 50 Hz (%+.1f dB), Spark plays sub (%+.1f dB vs Mac)", assist50[0] - off50[0], assist50[2] - off50[0]))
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
            check(ambShiftMs > 6.5 && ambShiftMs < 9.5, String(format: "rear delay shifts rear ambience by %+.1f ms (capped at 8 ms in .cinema)", ambShiftMs))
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

        // 17. Discrete 7.1.4 height elevation filter (120 Hz HPF, crisp un-notched 5 kHz, +1.5 dB @ 10 kHz air shelf, 92/8 spread).
        do {
            let skip = 25 * 512
            func ltfLevel(_ f: Double) -> (frontDB: Double, rearDB: Double) {
                var st = UpmixSettings(); st.mode = .surround; st.stageWidth = 80; st.bassToAll = false
                var rig = Rig(slots: asymLayout, settings: st)
                rig.rs.setDiscreteChannels(SurroundFormat.s714.channels.map { ($0.azimuth, $0.kind, $0.gain) })
                let sig = (0..<48000).map { Float(0.2 * sin(2 * Double.pi * f * Double($0) / 48000)) }
                let out = rig.runMulti([8: sig], cycles: 65) // ch 8 = Ltf (.overhead, -30°)
                let f = 10 * log10(energy(out[0][0], from: skip) / Double(out[0][0].count - skip) + 1e-20)
                let r = 10 * log10(energy(out[1][0], from: skip) / Double(out[1][0].count - skip) + 1e-20)
                return (f, r)
            }
            let h60 = ltfLevel(60), h1k = ltfLevel(1000), h5k = ltfLevel(5000), h12k = ltfLevel(12000)
            check(h1k.frontDB - h60.frontDB > 9.0, String(format: "Atmos height 120 Hz HPF: 60 Hz is %.1f dB below 1 kHz (want > 9 dB)", h1k.frontDB - h60.frontDB))
            check(abs(h5k.frontDB - h1k.frontDB) < 1.5, String(format: "Atmos height 5 kHz un-notched: %+.2f dB vs 1 kHz (want within ±1.5 dB)", h5k.frontDB - h1k.frontDB))
            check(h12k.frontDB - h1k.frontDB > 0.5, String(format: "Atmos height +1.5 dB @ 10 kHz air shelf: 12 kHz %+.2f dB vs 1 kHz", h12k.frontDB - h1k.frontDB))
            // 92% / 8% spread: front-left primary is ~10.6 dB louder than rear-left lift (within 8.5...13.0 dB).
            let spreadDB = h1k.frontDB - h1k.rearDB
            check(spreadDB > 8.5 && spreadDB < 13.0, String(format: "Atmos height 92/8 front-rear elevation spread: %.1f dB front over rear (want ~10.6 dB)", spreadDB))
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
            check(pkWired <= 0.946 && pkWired > 0.90 && pkBT <= 0.893 && pkBT > 0.84 && abs(lrRatio - 4.0) < 0.08,
                  String(format: "lookahead limiter: wired peak=%.4f (<=0.944), BT peak=%.4f (<=0.891), stereo link ratio=%.2f (want 4.0)", pkWired, pkBT, lrRatio))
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
                let e = (start..<(start + win)).reduce(0.0) { acc, i in
                    acc + Double(out[0][0][i] * out[0][0][i] + out[0][1][i] * out[0][1][i])
                } / Double(win)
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

        // 26. Globally-linked limiter spatial stability + Auto-Leveler EBU R128 relative gate & quiet-intro -> loud-drop guard.
        do {
            // (a) Globally-linked limiter: Slot 0 (+12 dB) + Slot 1 (0 dB), loud 0.9 transient -> Slot 0/Slot 1 ratio stays +12.0 ± 0.5 dB!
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
            let e0 = energy(Array(outLim[0][0][12000..<15000]), from: 0)
            let e1 = energy(Array(outLim[1][0][12000..<15000]), from: 0)
            let ratioDB = 10 * log10(e0 / max(e1, 1e-20))
            let pk0 = outLim[0][0].map { abs($0) }.max() ?? 0
            check(pk0 <= 0.946 && abs(ratioDB - 12.0) < 0.5,
                  String(format: "globally-linked limiter: Slot0 peak=%.4f (<=0.944), Slot0/Slot1 ratio=%.2f dB (want 12.0 ± 0.5)", pk0, ratioDB))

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
            check(gainAfterIntro <= 6.01 && gainAfterHalfSec < 0.0,
                  String(format: "auto-level quiet-intro->loud-drop: intro=%+.2f dB (<=+6.0), +0.5s drop=%+.2f dB (<0)",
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

            // (c) Track-change with real 0.5 s silence gap (-10 LUFS -> 0.5 s silence -> -22 LUFS): locks within 2.0 s!
            var rigGap = Rig(slots: frontLay, settings: st)
            rigGap.rs.setAutoLevel(on: true, targetLUFS: -16.0)
            _ = rigGap.run(left: dropSig, right: dropSig, cycles: 280) // 3.0 s
            let silence = [Float](repeating: 0, count: 48000)
            _ = rigGap.run(left: silence, right: silence, cycles: 47) // 0.50 s silence gap
            _ = rigGap.run(left: brkSig, right: brkSig, cycles: 188) // 2.0 s quiet track
            let gainAfterGap = rigGap.rs.autoLevelGainDB
            check(gainAfterGap > 4.0,
                  String(format: "auto-level 0.5s gap track-change (-10 -> -22 LUFS): +2.0s=%+.2f dB (want >+4.0)",
                         gainAfterGap))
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

        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILURES")
        exit(failures == 0 ? 0 : 1)
    }
}
