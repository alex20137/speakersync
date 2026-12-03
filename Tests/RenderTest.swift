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
                let expected = 3000 + d          // clean stereo adds no processing latency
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
        check(amb[4] > 0.15 && amb[0] > 0.1 && amb[3] > 0.1, "ambience wraps around (sides + rear)")

        var wide = surround; wide.stageWidth = 120
        let pano = shares(a, zero, settings: wide); show("hard left, 120°", pano)
        check(pano[4] > 0.25, "wide stage (panorama) wraps hard-left sounds toward the back")

        // 2b. Clean stereo (default): every speaker plays its side at full level, MacBook plays L/R.
        do {
            var rig = Rig(slots: layout, settings: UpmixSettings())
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
            check(spread < 1.5, String(format: "circling test loudness varies by %.2f dB around the lap (want < 1.5)", spread))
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

        // 8. Bass management: MacBook pair in front, JBL rear-left, Spark rear-right plays the bass (120 Hz LR4).
        do {
            let lay = [SlotLayout(azimuth: 0, stereoPair: true, spread: 15, channels: 2),
                       SlotLayout(azimuth: -115, stereoPair: false, spread: 0, channels: 1),
                       SlotLayout(azimuth: 115, stereoPair: false, spread: 0, channels: 1)]
            let names = ["MacBook", "JBL", "Spark"]
            func levels(_ sig: [Float], mode: UpmixMode, bassOn: Bool) -> [Double] {
                var st = UpmixSettings(); st.mode = mode; st.bassToAll = false
                var rig = Rig(slots: lay, settings: st)
                rig.rs.setBassManagement(on: bassOn, slot: 2, crossoverHz: 120, levelDB: 0, sampleRate: 48000)
                let out = rig.run(left: sig, right: sig, cycles: 60)
                let skip = 25 * 512
                return out.map { slot in
                    10 * log10(slot.reduce(0.0) { $0 + energy($1, from: skip) } / Double(slot[0].count - skip) + 1e-20)
                }
            }
            func sine(_ f: Double) -> [Float] { (0..<48000).map { Float(0.2 * sin(2 * Double.pi * f * Double($0) / 48000)) } }
            for mode in [UpmixMode.stereo, .surround] {
                let m = mode == .stereo ? "stereo" : "3D"
                let off40 = levels(sine(40), mode: mode, bassOn: false), on40 = levels(sine(40), mode: mode, bassOn: true)
                for k in 0..<2 {
                    let drop = on40[k] - off40[k]
                    check(drop < -24, String(format: "%@: 40 Hz leaves the %@ (%.1f dB)", m, names[k], drop))
                }
                // The bass speaker plays at least as much bass as the loudest speaker did before.
                let before = off40.max() ?? 0
                check(on40[2] > before - 1, String(format: "%@: 40 Hz reaches the Spark (%+.1f dB vs loudest speaker before)", m, on40[2] - before))
                let off2k = levels(sine(2000), mode: mode, bassOn: false), on2k = levels(sine(2000), mode: mode, bassOn: true)
                for k in 0..<3 where off2k[k] > -60 {   // (in 3D a centred tone only plays on the MacBook)
                    check(abs(on2k[k] - off2k[k]) < 0.3, String(format: "%@: 2 kHz on the %@ unchanged (%+.2f dB)", m, names[k], on2k[k] - off2k[k]))
                }
            }
            // Timing: the bass lane lines up with the FRONT speakers (like a subwoofer aligned to the mains),
            // so a 60 Hz burst on the Spark starts when the MacBook's would without bass management, plus only
            // the crossover's few-ms group delay. Checked in the zero-latency and the upmix path.
            for mode in [UpmixMode.stereo, .surround] {
                func onset(_ bassOn: Bool) -> Int {
                    var st = UpmixSettings(); st.mode = mode; st.bassToAll = false
                    var rig = Rig(slots: lay, settings: st)
                    rig.rs.setBassManagement(on: bassOn, slot: 2, crossoverHz: 120, levelDB: 0, sampleRate: 48000)
                    var sig = [Float](repeating: 0, count: 48000)
                    for i in 9600..<14400 { sig[i] = Float(0.3 * sin(2 * Double.pi * 60 * Double(i - 9600) / 48000)) }
                    let y = rig.run(left: sig, right: sig, cycles: 40)[bassOn ? 2 : 0][0]
                    let peak = y.map { abs($0) }.max() ?? 0
                    return y.firstIndex { abs($0) > 0.2 * peak } ?? -1
                }
                let a = onset(false), b = onset(true)
                let ms = Double(b - a) / 48
                check(ms >= 0 && ms < 8, String(format: "%@: bass on the Spark arrives with the front speakers (%+.1f ms)", mode == .stereo ? "stereo" : "3D", ms))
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

        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILURES")
        exit(failures == 0 ? 0 : 1)
    }
}
