import Foundation
import AudioToolbox
import Accelerate
import os
import libkern

/// Speaker placement passed from the UI to the renderer.
struct SlotLayout: Equatable {
    var azimuth: Double
    var stereoPair: Bool   // use both device channels as two speakers (e.g. MacBook L/R)
    var spread: Double     // ± degrees around `azimuth` for a stereo pair
    var channels: Int
    /// True for a dedicated subwoofer-only speaker: excluded from directional panning.
    var subOnly: Bool = false
}

/// Precomputed routing for the current speaker layout.
/// Value type containing only raw buffers + scalars so the audio thread swaps triple-buffered
/// layouts via atomic index with zero ARC retain/release and zero locks.
struct UpmixLayout {
    static let maxVirtual = 16
    /// Number of virtual speakers (a stereo-pair device contributes two).
    var count = 0
    /// Constant-power panning gains: pan[degree * maxVirtual + v], degree 0..<360 (0 = front, 90 = right).
    let pan: UnsafeMutablePointer<Float>
    let ambL: UnsafeMutablePointer<Float>
    let ambR: UnsafeMutablePointer<Float>
    let isRear: UnsafeMutablePointer<Bool>
    let rearGain: UnsafeMutablePointer<Float>
    let extraDelay: UnsafeMutablePointer<Int32>
    let asymDelay: UnsafeMutablePointer<Int32>
    let azimuth: UnsafeMutablePointer<Float>
    /// Normalized weights for front-only speakers (abs(az) < 65°) receiving MaxxBass harmonics.
    let frontBassW: UnsafeMutablePointer<Float>
    /// Virtual speaker for (slot, channel 0/1): slotVirtual[slot * 2 + ch].
    let slotVirtual: UnsafeMutablePointer<Int32>
    var bassGain: Float = 0
    var bassOn = false
    /// Number of front-hemisphere virtual speakers (abs(az) < 65°).
    var frontCount: Int = 0
    var frontAsymmetric: Bool = false
    /// Widest front-hemisphere speaker angle (degrees) and wide-gap geometry flags.
    var frontMaxAz: Float = 45
    var hasWideSideGap = false
    var sideGapWide = false
    /// Clean stereo mode: how much L and R each virtual speaker plays (side-balanced, no FFT).
    let stereoL: UnsafeMutablePointer<Float>
    let stereoR: UnsafeMutablePointer<Float>
    /// 3D Surround front-bed stereo gains (side-balanced across front speakers only).
    let frontStereoL: UnsafeMutablePointer<Float>
    let frontStereoR: UnsafeMutablePointer<Float>
    /// Static A/B level match: expected output power (sum over speakers) of typical stereo music
    /// (pink, L/R correlation 0.7) in 3D Balanced, and the makeup gains that bring Stereo (clean),
    /// 3D Music and 3D Cinema to that same level. Original's makeup is derived from `powBalanced`.
    var powBalanced: Float = 1
    var makeupStereo: Float = 1
    var makeupMusic: Float = 1
    var makeupCinema: Float = 1
    /// Surround channel scaling in discrete surround (5.1/7.1/7.1.4), tracking `settings.surroundLevel`.
    var discreteSurroundLevel: Float = 1
    /// Linear Center / front-Mid clarity lift, tracking `settings.vocalBoostDB`.
    var vocalBoostLin: Float = 1

    static func allocate() -> UpmixLayout {
        let mv = UpmixLayout.maxVirtual
        let pan = UnsafeMutablePointer<Float>.allocate(capacity: 360 * mv)
        let ambL = UnsafeMutablePointer<Float>.allocate(capacity: mv)
        let ambR = UnsafeMutablePointer<Float>.allocate(capacity: mv)
        let isRear = UnsafeMutablePointer<Bool>.allocate(capacity: mv)
        let rearGain = UnsafeMutablePointer<Float>.allocate(capacity: mv)
        let extraDelay = UnsafeMutablePointer<Int32>.allocate(capacity: mv)
        let asymDelay = UnsafeMutablePointer<Int32>.allocate(capacity: mv)
        let azimuth = UnsafeMutablePointer<Float>.allocate(capacity: mv)
        let frontBassW = UnsafeMutablePointer<Float>.allocate(capacity: mv)
        let slotVirtual = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots * 2)
        let stereoL = UnsafeMutablePointer<Float>.allocate(capacity: mv)
        let stereoR = UnsafeMutablePointer<Float>.allocate(capacity: mv)
        let frontStereoL = UnsafeMutablePointer<Float>.allocate(capacity: mv)
        let frontStereoR = UnsafeMutablePointer<Float>.allocate(capacity: mv)
        pan.initialize(repeating: 0, count: 360 * mv)
        for p in [ambL, ambR, rearGain, azimuth, frontBassW, stereoL, stereoR, frontStereoL, frontStereoR] { p.initialize(repeating: 0, count: mv) }
        isRear.initialize(repeating: false, count: mv)
        extraDelay.initialize(repeating: 0, count: mv)
        asymDelay.initialize(repeating: 0, count: mv)
        slotVirtual.initialize(repeating: 0, count: RenderState.maxSlots * 2)
        return UpmixLayout(pan: pan, ambL: ambL, ambR: ambR, isRear: isRear, rearGain: rearGain,
                           extraDelay: extraDelay, asymDelay: asymDelay, azimuth: azimuth,
                           frontBassW: frontBassW, slotVirtual: slotVirtual, stereoL: stereoL, stereoR: stereoR,
                           frontStereoL: frontStereoL, frontStereoR: frontStereoR)
    }

    func deallocate() {
        pan.deallocate()
        for p in [ambL, ambR, rearGain, azimuth, frontBassW, stereoL, stereoR, frontStereoL, frontStereoR] { p.deallocate() }
        isRear.deallocate()
        extraDelay.deallocate()
        asymDelay.deallocate()
        slotVirtual.deallocate()
    }

    /// Rear speakers within 20° of dead behind (|az| >= 160) serve both sides.
    static let backZone = 160.0

    /// Builds the routing tables (UI thread).
    mutating func build(slots: [SlotLayout], settings: UpmixSettings, sampleRate: Double) {
        var az: [Double] = []
        for (s, sl) in slots.enumerated() where s < RenderState.maxSlots {
            if sl.subOnly {
                slotVirtual[s * 2] = Int32(UpmixLayout.maxVirtual)
                slotVirtual[s * 2 + 1] = Int32(UpmixLayout.maxVirtual)
                continue
            }
            if sl.stereoPair && sl.channels >= 2 && az.count + 2 <= UpmixLayout.maxVirtual {
                slotVirtual[s * 2] = Int32(az.count); az.append(Placement.normalize(sl.azimuth - sl.spread))
                slotVirtual[s * 2 + 1] = Int32(az.count); az.append(Placement.normalize(sl.azimuth + sl.spread))
            } else if az.count < UpmixLayout.maxVirtual {
                slotVirtual[s * 2] = Int32(az.count)
                slotVirtual[s * 2 + 1] = Int32(az.count)
                az.append(Placement.normalize(sl.azimuth))
            }
        }
        let n = az.count
        let mv = UpmixLayout.maxVirtual
        pan.update(repeating: 0, count: 360 * mv)
        for v in 0..<n { azimuth[v] = Float(az[v]) }

        // Group speakers that share a position, then sort around (-180, 180].
        var groups: [(az: Double, members: [Int])] = []
        for v in 0..<n {
            if let gi = groups.firstIndex(where: { abs(Placement.normalize($0.az - az[v])) < 1 }) {
                groups[gi].members.append(v)
            } else {
                groups.append((az[v], [v]))
            }
        }
        groups.sort { $0.az < $1.az }

        // Analyze front-stage width and left/right side gaps for asymmetric-layout compensation (U4).
        let frontGroupAz = groups.map(\.az).filter { abs($0) < 70 }
        let maxFront = frontGroupAz.map { abs($0) }.max() ?? 45
        frontMaxAz = Float(maxFront)

        // Identify left and right front-to-rear side gaps (if any) so asymmetric rear placement
        // (e.g. -150° left vs +120° right) gets symmetric ±90° phantom side energy splits.
        var leftSideGap: (front: Double, rear: Double, span: Double)? = nil
        /// Widest front-to-rear gap including one that ends at a rear speaker on the other side (drives
        /// hasWideSideGap's narrow-front anchor exactly as before that exclusion existed).
        var anySideSpan = 0.0
        var rightSideGap: (front: Double, rear: Double, span: Double)? = nil
        // Side snap / seat-calibrated widening targets (group index of each side's rear speaker, its signed angle).
        var leftRear: (gi: Int, az: Double)? = nil
        var rightRear: (gi: Int, az: Double)? = nil
        if groups.count > 1 {
            for i in 0..<groups.count {
                let a = groups[i].az
                var b = groups[(i + 1) % groups.count].az
                if b <= a { b += 360 }
                let span = b - a
                // Check whether -90° (or +270°) lies inside [a, b)
                let lm90 = (-90.0 < a) ? (-90.0 + 360.0) : -90.0
                if lm90 > a && lm90 < b && span >= 80 {
                    let aNorm = Placement.normalize(a), bNorm = Placement.normalize(b)
                    if abs(bNorm) < 70 && abs(aNorm) >= 95 { anySideSpan = max(anySideSpan, span) }
                    // A rear speaker clearly on the other side (e.g. only a right rear) isn't this side's rear.
                    if abs(bNorm) < 70 && abs(aNorm) >= 95 && !(aNorm > 0 && aNorm < UpmixLayout.backZone) {
                        leftSideGap = (front: abs(bNorm), rear: abs(aNorm), span: span)
                        leftRear = (gi: i, az: aNorm)
                    }
                }
                let p90 = (90.0 < a) ? (90.0 + 360.0) : 90.0
                if p90 > a && p90 < b && span >= 80 {
                    let aNorm = Placement.normalize(a), bNorm = Placement.normalize(b)
                    if abs(aNorm) < 70 && abs(bNorm) >= 95 { anySideSpan = max(anySideSpan, span) }
                    if abs(aNorm) < 70 && abs(bNorm) >= 95 && !(bNorm < 0 && bNorm > -UpmixLayout.backZone) {
                        rightSideGap = (front: abs(aNorm), rear: abs(bNorm), span: span)
                        rightRear = (gi: (i + 1) % groups.count, az: bNorm)
                    }
                }
            }
        }
        let maxSideSpan = anySideSpan
        hasWideSideGap = maxFront < 30 && maxSideSpan >= 80
        sideGapWide = maxSideSpan >= 90

        // Target symmetric x90 fraction when BOTH sides have wide front-to-rear gaps.
        let frontAnchorDeg: Double = hasWideSideGap ? 30.0 : 0.0
        var targetX90: Double? = nil
        if let lg = leftSideGap, let rg = rightSideGap, lg.span >= 90 || rg.span >= 90 {
            let fMean = max(frontAnchorDeg, 0.5 * (lg.front + rg.front))
            let rMean = 0.5 * (lg.rear + rg.rear)
            if rMean > 90 && fMean < 90 {
                targetX90 = (90.0 - fMean) / (rMean - fMean)
            }
        }

        // RULES2 (wide side gaps only; layouts whose gaps are all <= 90° are untouched).
        // Side snap: a side's rear speaker that is lateral enough (<= 125° from front, e.g. a speaker at
        // +115°) owns its side: targets 60-80° crossfade into it, from 80° to its own angle it plays alone.
        // Without a calibration at the current seat, the deeper rear (e.g. -145°) snaps too: it can't make
        // a true side, but it stops the image falling back onto the front pair or flipping sides off-centre.
        // Front widening (seat-calibrated only): targets wider than the front speaker (L/R/Ltf/Rtf at ±30°)
        // also play from that side's rear speaker at -5.5 dB of their power. Off-seat this flips L behind
        // you, so it is gated on `seatCalibrated`.
        //
        // Both seat-dependent parts are OFF by default (Dec 2026 hold-out check: 120 unseen seats and rooms, speaker angles
        // ±20°, distances ±30%, Bluetooth timing ±3 ms). Front widening and the lateral-only snap at a calibrated
        // seat were no better than plain rules there (33 better / 23 worse vs 57 / 12 without them) and clearly
        // worse when you move without switching seat (37 / 66 vs 95 / 4); the gain on the tuning room was overfit.
        // `settings.seatCalibrated` is kept in the protocol and the seat UI, but the pan table doesn't use it.
        // `settings.widerSides` turns both back on by choice (Advanced > Wider sides), to judge by ear.
        let wider = settings.widerSides == true
        let widenPow = wider ? 0.28 : 0.0                    // -5.5 dB of the wide sound's power from the rear
        let snapMaxAz = wider ? 125.0 : 170.0                // only a lateral rear speaker owns its side
        struct SideRule { var gi: Int; var sign: Double; var front: Double; var rear: Double; var snap: Bool }
        var sideRules: [SideRule] = []
        if let g = leftSideGap, let r = leftRear, g.span >= 90 || (hasWideSideGap && g.span >= 80), r.az <= -95, r.az > -170 {
            sideRules.append(SideRule(gi: r.gi, sign: -1, front: g.front, rear: -r.az, snap: -r.az <= snapMaxAz))
        }
        if let g = rightSideGap, let r = rightRear, g.span >= 90 || (hasWideSideGap && g.span >= 80), r.az >= 95, r.az < 170 {
            sideRules.append(SideRule(gi: r.gi, sign: 1, front: g.front, rear: r.az, snap: r.az <= snapMaxAz))
        }
        sideRules.removeAll { !$0.snap && widenPow == 0 }
        /// Smooth 0...1 power ramp (sin²): zero slope at both ends, so gains have no corners.
        func ramp(_ x: Double) -> Double { let c = max(0, min(1, x)); let s = sin(c * .pi / 2); return s * s }
        /// Rear-gap crossfade curve favouring the nearer rear speaker (continuous S-curve, slope 2.1x at the
        /// midpoint). At 30% of the gap it matches the prototype's x^1.6 (Rrs: 0.97 / 0.22 instead of 0.89 / 0.45).
        let rearGamma = 2.1

        let degToRad = Double.pi / 180.0
        for d in 0..<360 {
            let target = Placement.normalize(Double(d))
            var gains = [Double](repeating: 0, count: groups.count)
            if groups.count == 1 {
                gains[0] = 1
            } else if groups.count > 1 {
                for i in 0..<groups.count {
                    let a = groups[i].az
                    var b = groups[(i + 1) % groups.count].az
                    if b <= a { b += 360 }
                    var t = target
                    if t < a { t += 360 }
                    if t >= a && t < b {
                        let span = b - a
                        let aNorm0 = Placement.normalize(a), bNorm0 = Placement.normalize(b)
                        let frontToRear = (abs(aNorm0) < 70 && abs(bNorm0) >= 95) || (abs(bNorm0) < 70 && abs(aNorm0) >= 95)
                        if span < 90.0 && !(hasWideSideGap && frontToRear && span >= 80.0) {
                            // True 2D VBAP (tangent law) normalized to exact constant power.
                            let sA = sin((b - t) * degToRad)
                            let sB = sin((t - a) * degToRad)
                            let norm = hypot(sA, sB)
                            if norm > 1e-9 {
                                gains[i] = sA / norm
                                gains[(i + 1) % groups.count] = sB / norm
                            } else {
                                gains[i] = 1
                            }
                        } else {
                            // Wide gap (>=90°, or >=80° with narrow front): constant-power cosine with
                            // narrow-front anchor (prevents discrete L/R ±30° bleeding into rear speakers)
                            // and symmetric ±90° side warping across asymmetric rear pairs.
                            let aNorm = aNorm0, bNorm = bNorm0
                            let isLeftSide = abs(bNorm) < 70 && abs(aNorm) >= 95
                            let isRightSide = abs(aNorm) < 70 && abs(bNorm) >= 95
                            var x: Double
                            // One side has no speaker of its own behind the front one (or a speaker added only on one side,
                            // e.g. Front Right +45° with no rear speakers): keep each side's surround channels on its own side
                            // and cross over smoothly behind you (180° ± 30°).
                            let crossesBack = aNorm > 0 && aNorm < UpmixLayout.backZone
                                && bNorm < 0 && bNorm > -UpmixLayout.backZone
                                && (abs(aNorm) < 95 || abs(bNorm) < 95)
                            if crossesBack {
                                let backRel = 180.0 - aNorm                  // where 180° sits, measured from a
                                let w = max(1.0, min(30.0, backRel, span - backRel))
                                x = ramp((t - a - (backRel - w)) / (2 * w))
                            } else if isRightSide {
                                // Group i is front-right (a), group i+1 is rear-right (b).
                                // Work in unsigned distance from front speaker `a` toward rear speaker `b` (wrap-safe).
                                let distFromFront = t - a
                                let anchorOffset = max(0.0, frontAnchorDeg - abs(aNorm))
                                if distFromFront <= anchorOffset {
                                    x = 0
                                } else {
                                    let raw = min(1.0, max(0.0, (distFromFront - anchorOffset) / max(1.0, span - anchorOffset)))
                                    let dist90 = 90.0 - abs(aNorm)
                                    if let tx90 = targetX90, dist90 > anchorOffset + 1, dist90 < span - 1 {
                                        let raw90 = (dist90 - anchorOffset) / (span - anchorOffset)
                                        if raw90 > 0.05 && raw90 < 0.95 && tx90 > 0.05 && tx90 < 0.95 {
                                            let gamma = log(tx90) / log(raw90)
                                            x = pow(raw, gamma)
                                        } else {
                                            x = raw
                                        }
                                    } else {
                                        x = raw
                                    }
                                }
                            } else if isLeftSide {
                                // Group i is rear-left (a, e.g. -150° or +180°), group i+1 is front-left (b, e.g. -15° or +315°).
                                // Work in unsigned distance from front speaker `b` toward rear speaker `a` (wrap-safe!).
                                let distFromFront = b - t
                                let anchorOffset = max(0.0, frontAnchorDeg - abs(bNorm))
                                if distFromFront <= anchorOffset {
                                    x = 1.0 // 100% front speaker (group i+1)
                                } else {
                                    let rawFromFront = min(1.0, max(0.0, (distFromFront - anchorOffset) / max(1.0, span - anchorOffset)))
                                    var u = rawFromFront
                                    let dist90 = 90.0 - abs(bNorm)
                                    if let tx90 = targetX90, dist90 > anchorOffset + 1, dist90 < span - 1 {
                                        let raw90 = (dist90 - anchorOffset) / (span - anchorOffset)
                                        if raw90 > 0.05 && raw90 < 0.95 && tx90 > 0.05 && tx90 < 0.95 {
                                            let gamma = log(tx90) / log(raw90)
                                            u = pow(rawFromFront, gamma)
                                        }
                                    }
                                    x = 1.0 - u // x = 0 at rear (group i), x = 1 at front (group i+1)
                                }
                            } else {
                                x = (t - a) / span
                                if abs(aNorm) >= 95 && abs(bNorm) >= 95 && (!sideRules.isEmpty || abs(abs(aNorm) - abs(bNorm)) > 15) {
                                    // Rear gap between the two rear speakers: favour the nearer one. Only for the
                                    // layouts it was made for (a side rule is active, or the rear pair is lopsided,
                                    // e.g. -135 / +115); symmetric layouts like ±30/±110 keep the plain crossfade.
                                    let pa = pow(x, rearGamma), pb = pow(1 - x, rearGamma)
                                    x = pa / (pa + pb)
                                }
                            }
                            gains[i] = cos(x * .pi / 2)
                            gains[(i + 1) % groups.count] = sin(x * .pi / 2)
                        }
                        break
                    }
                }
            }
            for r in sideRules {
                let u = target * r.sign            // degrees from front toward this side
                guard u >= r.front, u <= r.rear else { continue }
                let wStart = max(15.0, r.front)
                let fWide = widenPow * ramp((u - wStart) / 20) * (1 - ramp((u - 60) / 20))
                let fSnap = r.snap ? ramp((u - max(60.0, r.front)) / 20) : 0
                let f = fSnap + (1 - fSnap) * fWide
                if f <= 0 { continue }
                // Power blend toward the rear speaker: sum of squares stays exactly what it was.
                for k in 0..<gains.count { gains[k] = (gains[k] * gains[k] * (1 - f)).squareRoot() }
                gains[r.gi] = (gains[r.gi] * gains[r.gi] + f).squareRoot()
            }
            for (gi, g) in groups.enumerated() {
                let share = Float(g.members.count).squareRoot()
                for v in g.members { pan[d * mv + v] = Float(gains[gi]) / share }
            }
        }

        // Ambience: left residual to speakers on the left, right residual to the right.
        // Front and rear groups are normalized separately so adding speakers doesn't make it louder.
        let hasRear = az.contains { abs($0) >= 95 }
        let frontW = hasRear ? 0.55 : 1.0
        let rearW = settings.surroundLevel
        func sideWeights(_ left: Bool) -> [Double] {
            var w = [Double](repeating: 0, count: n)
            for v in 0..<n {
                let a = az[v]
                let onSide: Double
                if abs(a) < 5 || abs(a) > 175 { onSide = 1 }      // dead center front/back: serves both sides
                else { onSide = (a < 0) == left ? 1 : 0 }
                w[v] = onSide
            }
            for rear in [false, true] {
                let idx = (0..<n).filter { (abs(az[$0]) >= 95) == rear && w[$0] > 0 }
                let e = idx.reduce(0.0) { $0 + w[$1] * w[$1] }.squareRoot()
                for v in idx { w[v] = e > 0 ? w[v] / e * (rear ? rearW : frontW) : 0 }
            }
            // A center speaker takes half of each side's ambience (equal power overall).
            for v in 0..<n where abs(az[v]) < 5 || abs(az[v]) > 175 { w[v] *= 0.7071 }
            return w
        }
        let wl = sideWeights(true), wr = sideWeights(false)
        // Rear/side surround gains normalized to unity (100% = 1.0, 200% = 2.0) with additive
        // asymmetric pinna boost (+1.80 dB on -145° over +115°). No extra delay between the rears:
        // arrival-time sync already aligns them, and a 1.2 ms lead pulled the rear phantom to the back-left.
        let rearPresence = Float(settings.surroundLevel)
        let rearLeftIdx = (0..<n).filter { az[$0] <= -65 && az[$0] > -165 }
        let rearRightIdx = (0..<n).filter { az[$0] >= 65 && az[$0] < 165 }
        let rearBackIdx = (0..<n).filter { abs(az[$0]) >= 165 }
        let loneRearScale: Float = (rearLeftIdx.isEmpty != rearRightIdx.isEmpty && rearBackIdx.isEmpty) ? 0.75 : 1.0
        let normRL = rearLeftIdx.isEmpty ? Float(0) : rearPresence * loneRearScale / Float(rearLeftIdx.count).squareRoot()
        let normRR = rearRightIdx.isEmpty ? Float(0) : rearPresence * loneRearScale / Float(rearRightIdx.count).squareRoot()
        let normRB = rearBackIdx.isEmpty ? Float(0) : rearPresence / Float(rearBackIdx.count).squareRoot()

        // Asymmetric rear angle pinna & precedence compensation:
        // closer-to-side rear (+115°) stays at 0 dB (1.0x) with +1.2 ms Haas precedence delay;
        // deeper rear (-145°) gets boosted (+1.80 dB) so both rears sound equally loud and centered.
        var minRearAz: Double = 0
        var meanRearAz: Double = 0
        let hasAsymPair = !rearLeftIdx.isEmpty && !rearRightIdx.isEmpty
        if hasAsymPair {
            let meanL = rearLeftIdx.reduce(0.0) { $0 + abs(az[$1]) } / Double(rearLeftIdx.count)
            let meanR = rearRightIdx.reduce(0.0) { $0 + abs(az[$1]) } / Double(rearRightIdx.count)
            minRearAz = min(meanL, meanR)
            meanRearAz = 0.5 * (meanL + meanR)
        }

        for v in 0..<n {
            ambL[v] = Float(wl.allSatisfy({ $0 == 0 }) ? wr[v] : wl[v])
            ambR[v] = Float(wr.allSatisfy({ $0 == 0 }) ? wl[v] : wr[v])
            isRear[v] = abs(az[v]) >= 65
            let baseRearDelayMs = abs(az[v]) >= 95 ? settings.rearDelayMs : 0
            var asymDelayMs = 0.0
            var asymGain: Float = 1.0
            if hasAsymPair && abs(az[v]) >= 65 && abs(az[v]) < 165 {
                let db = max(0.0, min(3.0, (abs(az[v]) - minRearAz) * 0.06))
                asymGain = Float(pow(10.0, db / 20.0))
                asymDelayMs = max(0.0, min(3.0, (meanRearAz - abs(az[v])) * 0.08))
            }
            asymDelay[v] = Int32((asymDelayMs / 1000.0 * sampleRate).rounded())
            extraDelay[v] = Int32(((baseRearDelayMs + asymDelayMs) / 1000.0 * sampleRate).rounded())
            if abs(az[v]) >= 165 {
                rearGain[v] = normRB
            } else if az[v] <= -65 {
                rearGain[v] = normRL * asymGain
            } else if az[v] >= 65 {
                rearGain[v] = normRR * asymGain
            } else {
                rearGain[v] = 0
            }
        }

        // Front-only virtual bass harmonic routing (MaxxBass): strictly abs(az) < 65° so
        // 65–160 Hz missing-fundamental harmonics anchor deep bass dead-front, NEVER on rear bass speakers.
        // Side-balanced so adding an off-center front speaker doesn't pull harmonics L/R.
        let frontIdx = (0..<n).filter { abs(az[$0]) < 65 }
        frontCount = frontIdx.count
        let maxFL = frontIdx.filter { az[$0] < -5 }.map { abs(az[$0]) }.max() ?? 0
        let maxFR = frontIdx.filter { az[$0] > 5 }.map { abs(az[$0]) }.max() ?? 0
        frontAsymmetric = abs(maxFL - maxFR) > 15
        var sumFL = 0.0, sumFR = 0.0
        for v in frontIdx {
            if abs(az[v]) <= 5 { sumFL += 0.5; sumFR += 0.5 }
            else if az[v] < 0 { sumFL += 1.0 }
            else { sumFR += 1.0 }
        }
        let uniformFrontShare = frontIdx.isEmpty ? 0.0 : 1.0 / Double(frontIdx.count).squareRoot()
        for v in 0..<n {
            guard abs(az[v]) < 65 else { frontBassW[v] = 0; continue }
            if sumFL > 0 && sumFR > 0 {
                let fl = abs(az[v]) <= 5 ? 0.5 : (az[v] < 0 ? 1.0 : 0.0)
                let fr = abs(az[v]) <= 5 ? 0.5 : (az[v] > 0 ? 1.0 : 0.0)
                frontBassW[v] = Float((0.5 * fl / sumFL + 0.5 * fr / sumFR).squareRoot())
            } else {
                frontBassW[v] = Float(uniformFrontShare)
            }
        }

        bassOn = settings.bassToAll && n > 1
        bassGain = n > 0 ? Float(0.7071 / Double(n).squareRoot()) : 0
        // Clean stereo & 3D front-bed stereo: mirrored-front panning per speaker, side-power normalized
        // so placing extra speakers on one side never shifts L/R balance.
        var rawSL = [Double](repeating: 0, count: n), rawSR = [Double](repeating: 0, count: n)
        var powAllL = 0.0, powAllR = 0.0, powFrontL = 0.0, powFrontR = 0.0
        for v in 0..<n {
            var a = az[v]
            if abs(a) > 90 { a = (a < 0 ? -1 : 1) * (180 - abs(a)) }
            let p = max(-1, min(1, a / 15))
            let th = (p + 1) * .pi / 4
            let lVal = cos(th), rVal = sin(th)
            rawSL[v] = lVal; rawSR[v] = rVal
            powAllL += lVal * lVal; powAllR += rVal * rVal
            if !isRear[v] { powFrontL += lVal * lVal; powFrontR += rVal * rVal }
        }
        let scaleAllL: Double, scaleAllR: Double
        if powAllL > 1e-6 && powAllR > 1e-6 {
            let t = min(powAllL, powAllR)
            scaleAllL = (t / powAllL).squareRoot(); scaleAllR = (t / powAllR).squareRoot()
        } else { scaleAllL = 1; scaleAllR = 1 }
        let scaleFrontL: Double, scaleFrontR: Double
        if powFrontL > 1e-6 && powFrontR > 1e-6 {
            let t = min(powFrontL, powFrontR)
            scaleFrontL = (t / powFrontL).squareRoot(); scaleFrontR = (t / powFrontR).squareRoot()
        } else { scaleFrontL = 1; scaleFrontR = 1 }
        for v in 0..<n {
            stereoL[v] = Float(rawSL[v] * scaleAllL)
            stereoR[v] = Float(rawSR[v] * scaleAllR)
            frontStereoL[v] = isRear[v] ? 0 : Float(rawSL[v] * scaleFrontL)
            frontStereoR[v] = isRear[v] ? 0 : Float(rawSR[v] * scaleFrontR)
        }

        // Static per-mode loudness: power of each speaker's feed for pink-spectrum stereo music with
        // L/R correlation 0.7 (sigma^2 = 1 per channel). Fronts play frontStereoL/R in 3D, all play
        // stereoL/R in Stereo (clean); in 3D rears play the preset matrix through the 90 Hz HPF.
        let rho = 0.7
        func lr(_ a: Double, _ b: Double) -> Double { a * a + b * b + 2 * rho * a * b }    // power of a·L + b·R
        var hpFrac = 0.0, lpFrac = 0.0
        do {
            var c = [Double](repeating: 0, count: 5)
            c.withUnsafeMutableBufferPointer { RenderState.butterworth(lowPass: false, freq: 90, sampleRate: sampleRate, into: $0.baseAddress!) }
            let aLP = 1.0 - exp(-2.0 * Double.pi * 11000.0 / sampleRate)
            let pts = 120
            var cnt = 0.0
            for k in 0..<pts {
                let f = 20 * pow(1000, Double(k) / Double(pts - 1))
                if f >= sampleRate * 0.45 { break }
                let h = RenderState.biquadPowerGain(c, freq: f, sampleRate: sampleRate)
                let w = 2 * Double.pi * f / sampleRate
                let lp = aLP * aLP / (1 - 2 * (1 - aLP) * cos(w) + (1 - aLP) * (1 - aLP))
                hpFrac += h
                lpFrac += h * lp
                cnt += 1
            }
            hpFrac /= max(1, cnt); lpFrac /= max(1, cnt)
        }
        let panoMix = max(0.0, min(1.0, (settings.stageWidth - 60) / 60))
        let wide = (1 - rho) / 2
        let backGate = max(panoMix * 0.55, max(0, min(1, (wide - 0.35) / 0.35)))
        var pStereo = 0.0, pFront = 0.0, pBack = 0.0
        var pBal = 0.0, pMus = 0.0, pCin = 0.0
        for v in 0..<n {
            pStereo += lr(Double(stereoL[v]), Double(stereoR[v]))
            if !isRear[v] { pFront += lr(Double(frontStereoL[v]), Double(frontStereoR[v])); continue }
            let rg2 = Double(rearGain[v]) * Double(rearGain[v])
            if abs(az[v]) >= 165 {
                pBack += rg2 * (1 - rho) * (backGate * 1.8) * (backGate * 1.8) * lpFrac
            } else {
                pBal += rg2 * 0.85 * 0.85 * lr(0.61, -0.39) * hpFrac
                pMus += rg2 * lr(0.75, -0.25) * hpFrac
                pCin += rg2 * 1.2 * 1.2 * lr(0.54, -0.46) * lpFrac
            }
        }
        let refP = pFront + pBack + pBal
        func makeup(_ p: Double) -> Float {
            guard p > 1e-9, refP > 1e-9 else { return 1 }
            return Float(max(0.5011872, min(1.4125375, (refP / p).squareRoot())))   // -6 ... +3 dB
        }
        powBalanced = Float(max(refP, 1e-9))
        makeupStereo = makeup(pStereo)
        makeupMusic = makeup(pFront + pBack + pMus)
        makeupCinema = makeup(pFront + pBack + pCin)
        discreteSurroundLevel = Float(max(0.0, min(2.0, settings.surroundLevel)))
        vocalBoostLin = Float(pow(10.0, max(0.0, min(6.0, settings.vocalBoostDB ?? 0.0)) / 20.0))
        count = n
    }
}

/// Everything the real-time IOProc touches. All storage is preallocated; the audio thread
/// never allocates, locks, or performs ARC retain/release (except try-lock around offline file buffer).
final class RenderState {
    static let maxSlots = 8
    static let maxBuffers = 32
    static let maxLimChannels = 8
    static let ringSize = 1 << 17            // ~2.7 s at 48 kHz
    static let maxFrames = 8192
    static let fftN = 1024                   // ~21 ms window at 48 kHz
    static let hop = 256
    /// Extra frames of latency added by the STFT upmixer.
    static let processingLatency = fftN
    /// Lookahead delay added equally to all speaker slots by the brickwall limiter (ms).
    static let limiterLookaheadMs: Double = 5.0
    static var maxDelayFrames: Int { ringSize - 2 * maxFrames - fftN }

    enum Source: Int32 {
        case tap = 0, file = 1, noise = 2, silence = 3, orbit = 4, multichannel = 5, channelWalk = 6
    }
    static let maxInputChannels = 16
    static let mcBridgeCap = 16384
    static let mcBridgeMask = mcBridgeCap - 1
    static let mcBridgeTargetFill = 1024

    /// What a discrete surround input channel is.
    enum ChannelKind: Int32 { case unused = 0, speaker = 1, lfe = 2, overhead = 3 }

    private let mask = RenderState.ringSize - 1
    private let mv = UpmixLayout.maxVirtual
    private let N = RenderState.fftN
    private let half = RenderState.fftN / 2

    // Virtual speaker rings: vring[v * ringSize + i]
    private let vring = UnsafeMutablePointer<Float>.allocate(capacity: UpmixLayout.maxVirtual * RenderState.ringSize)
    private let scratchL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    private let scratchR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    /// Pre-EQ / pre-upmix raw stereo copy for instant A/B Original bypass (`bypassToBuiltInSlot`).
    private let rawL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    private let rawR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    /// The Original (bypass) stereo on the same time base as `vring`, so it is read at the same delayed
    /// point as the processed path (now - latency - slot delay) and switching never skips or repeats audio.
    private let rawRingL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    private let rawRingR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    /// Master-EQ loudness applied to the Original copy (so EQ on/off doesn't change the A/B level).
    private var rawEqGainCur: Float = 1
    /// A/B crossfade: 0 = processed, 1 = Original; the slot the Original plays on while fading.
    private var bypassMixCur: Float = 0
    private var bypassActiveSlot: Int32 = -1
    private var bpX0: Float = 0, bpX1: Float = 0
    /// Per-mode level-match makeup (processed path / Original), smoothed over ~20 ms; per-block ramps.
    private var procMakeupCur: Float = 1, origMakeupCur: Float = 1
    private var omk0: Float = 1, omk1: Float = 1
    /// Render thread: true while Stereo (clean) renders this block.
    private var rtDirect = false

    /// Output frames rendered since start (audio thread writes, UI reads).
    private(set) var frameCounter: Int64 = 0

    // Buffer -> slot map (set before the IOProc starts)
    let bufferSlot = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxBuffers)
    let bufferChanOffset = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxBuffers)
    var bufferCount = 0
    /// Index of the first input buffer that belongs to the process tap.
    var tapInputBuffer = 0

    // Per-slot parameters (UI thread writes)
    let targetGain = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)
    let targetDelay = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    let slotChannels = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    /// True for Bluetooth slots: sets brickwall limiter ceiling to -1.0 dBFS (vs -0.5 dBFS wired)
    /// so macOS AAC/SBC encoder never clips inter-sample peaks.
    let slotIsBluetooth = UnsafeMutablePointer<Bool>.allocate(capacity: RenderState.maxSlots)
    // Per-slot audio-thread state
    private let curGain = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)
    private let curDelay = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    let slotPeak = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)
    // Per-speaker bass (low-shelf) EQ: 5 biquad coefficients per slot, handed off via eqPending + seqlock.
    private let eqCoef = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots * 5)
    private let eqPending = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots * 5)
    private let eqOn = UnsafeMutablePointer<Bool>.allocate(capacity: RenderState.maxSlots)
    private let eqPendingOn = UnsafeMutablePointer<Bool>.allocate(capacity: RenderState.maxSlots)
    private let eqState = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots * 8 * 2)
    /// Per-block snapshot of targetGain/targetDelay: read once at block start, used by every slot,
    /// then copied into curGain/curDelay so the next block ramps from exactly what was played.
    private let snapGain = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)
    private let snapDelay = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    /// Bitmask of limiter channels already rendered for each slot in the current block.
    private let slotDoneMask = UnsafeMutablePointer<UInt32>.allocate(capacity: RenderState.maxSlots)
    /// Limiter channel count each slot fed last block (to clear delay lines of channels that went quiet).
    private let limPrevCh = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    private var limStale = false
    private var blockCalib = false

    // Seqlock handoffs (main thread writes pending data, render thread adopts at block start).
    // Writer: seq odd while writing, even when done. Reader: adopts when seq is even and != last seen,
    // copies into staging, re-checks seq, and only then commits (else retries next block).
    private static let hkMeq = 0, hkBm = 1, hkAl = 2, hkRate = 3, hkTone = 4
    private static let hkEq = 4 + RenderState.maxSlots
    private static let hkCount = 4 + 2 * RenderState.maxSlots
    private let hSeq = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.hkCount)
    private let hSeen = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.hkCount)
    private let stageD = UnsafeMutablePointer<Double>.allocate(capacity: 80)
    private let stageB = UnsafeMutablePointer<Bool>.allocate(capacity: 16)

    // Global parameters
    var masterTarget: Float = 1
    var masterMuted = false
    /// Seamless A/B Original bypass: -1 = normal SpeakerSync processing; >= 0 = route raw stereo directly to that slot only.
    /// The switch is a 15 ms equal-power crossfade, time-aligned with the processed path.
    var bypassToBuiltInSlot: Int32 = -1
    /// Static A/B level match: Stereo (clean), the 3D presets and Original play at the 3D Balanced loudness
    /// (expected for typical stereo music on the current layout; makeup limited to -6...+3 dB).
    /// Original also gets the leveler gain, the master EQ's loudness change and the speaker's level trim.
    var levelMatchModes = true
    /// Upmix voicing preset (.balanced / .music / .cinema).
    var upmixPreset: UpmixPreset = .balanced

    // Master graphic EQ (10 peaking bands, Double precision for clean low bands).
    static let eqBandCount = 10
    private let meqCoef = UnsafeMutablePointer<Double>.allocate(capacity: 10 * 5)
    private let meqPending = UnsafeMutablePointer<Double>.allocate(capacity: 10 * 5)
    private let meqBandOn = UnsafeMutablePointer<Bool>.allocate(capacity: 10)
    private let meqPendingBandOn = UnsafeMutablePointer<Bool>.allocate(capacity: 10)
    private let meqState = UnsafeMutablePointer<Double>.allocate(capacity: (RenderState.maxInputChannels + 2) * 10 * 2)
    private var meqPendingGain: Float = 1
    private var meqPendingOn = false
    private var meqOn = false
    private var meqGain: Float = 1
    private var meqGainCur: Float = 1
    /// K-weighted pink-noise loudness change of the master EQ incl. preamp (dB): pending / adopted.
    private var meqPendingLoudDB: Double = 0
    private var meqLoudDB: Double = 0

    // ISO 226 Dynamic Loudness Compensation (DynEQ): low-shelf @ 100 Hz + high-shelf @ 6 kHz driven by masterTarget.
    var dynEQ = false
    private let dynCoef = UnsafeMutablePointer<Double>.allocate(capacity: 10) // [low 0..<5, high 5..<10]
    private let dynState = UnsafeMutablePointer<Double>.allocate(capacity: (RenderState.maxInputChannels + 2) * 4)
    private var dynCurAttDB: Double = 0
    private var dynWasOn = false

    // Bass management: Linkwitz-Riley 8th-order (48 dB/oct, default) or LR4 (24 dB/oct) crossover +
    // matched 42 Hz 4th-order Butterworth subsonic protection on BOTH lowRing and mains (0° crossover phase) +
    // independent 120 Hz LR4 LPF for discrete LFE + dynamic bass compressor on lowRing +
    // front-only psychoacoustic virtual bass (MaxxBass 30–65 Hz -> 65–160 Hz missing-fundamental).
    // bmCoef layout (35 Doubles):
    //   0..<5: LP sec A (Q1 or 0.7071)   5..<10: LP sec B (Q2)
    //  10..<15: HP sec A (Q1 or 0.7071) 15..<20: HP sec B (Q2)
    //  20..<25: 42 Hz BW4 subsonic A    25..<30: 42 Hz BW4 subsonic B
    //  30..<35: 120 Hz LR4 LFE LP
    //  35..<40: 55 Hz BW2 subsonic for the FRONT path in Sub assist (keepFrontBass)
    static let bmCoefCount = 40
    private let bmCoef = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.bmCoefCount)
    private let bmPending = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.bmCoefCount)
    /// Sub assist: the front path runs through the crossover's all-pass (LP + HP of the same LR filter) so it
    /// stays in phase with the bass lane around the crossover; this holds the LP half's state (8 Doubles/ch).
    private let bmAPLPState = UnsafeMutablePointer<Double>.allocate(capacity: (RenderState.maxInputChannels + 2) * 8)
    /// Bass-speaker room EQ on the bass lane: cut-only tone bands of `bassSlot` below crossover x 1.3.
    private let bmLaneState = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxToneBands * 2)
    private let bmLaneFreq = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxToneBands)
    private let bmLaneIdx = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxToneBands)
    private var bmPendingXo: Double = 85
    private var bmXo: Double = 85
    private var bmPendingSubHz: Double = 42
    private var bmSubsonicHz: Double = 42
    /// Mains HPF state (4 biquads x 2 = 8 Doubles/ch) + matched 42 Hz subsonic HPF state (2 biquads x 2 = 4 Doubles/ch).
    private let bmHPState = UnsafeMutablePointer<Double>.allocate(capacity: (RenderState.maxInputChannels + 2) * 8)
    private let bmMainSubState = UnsafeMutablePointer<Double>.allocate(capacity: (RenderState.maxInputChannels + 2) * 4)
    /// Mono low-band LP state (4 biquads x 2 = 8 Doubles), 42 Hz subsonic state (4 Doubles), LFE 120 Hz LP state (4 Doubles).
    private let bmLPState = UnsafeMutablePointer<Double>.allocate(capacity: 8)
    private let bmSubState = UnsafeMutablePointer<Double>.allocate(capacity: 4)
    private let bmLFELPState = UnsafeMutablePointer<Double>.allocate(capacity: 4)
    private var bmCompEnv: Float = 0
    private var bmSlowEnv: Float = 0
    private var bmHoldRem: Int32 = 0
    private var bmExcLP: Float = 0
    private var bmLevelCur: Float = 1
    private var bmPolarityCur: Float = 1
    // True 5 ms (L = limiterLookaheadFrames) O(1) lookahead bass excursion limiter buffers (RT-safe, zero-alloc).
    private let bmSlotBuf = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    private let bmPredBuf = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    private let bmOutBuf = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    private let bmDelay = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.limCap)
    private let bmDequeIdx = UnsafeMutablePointer<Int64>.allocate(capacity: RenderState.limCap)
    private let bmDequeVal = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.limCap)
    private let bmBoxRing = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.limCap)
    private var bmDequeHead: Int32 = 0
    private var bmDequeTail: Int32 = 0
    private var bmBoxPos: Int32 = 0
    private var bmBoxSum: Double = 240
    private var bmSlotReady = false
    private var bmSlotIdx: Int32 = -1
    /// The mono deep-bass lane, on the same time base as the virtual speaker rings.
    private let lowRing = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    /// Front-only psychoacoustic virtual bass (MaxxBass 65–160 Hz harmonics), same time base as vring.
    private let vbRing = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    // MaxxBass biquads (20 Doubles): [30 Hz HP 0..<5, 65 Hz LP 5..<10, 65 Hz HP 10..<15, 160 Hz LP 15..<20]
    private let vbCoef = UnsafeMutablePointer<Double>.allocate(capacity: 20)
    // State: 30 Hz HP (2), 65 Hz LR4 LP (4), 65 Hz LR4 HP (4), 160 Hz LR4 LP (4) = 14 Doubles
    private let vbState = UnsafeMutablePointer<Double>.allocate(capacity: 14)
    private var vbEnv: Double = 0
    /// Virtual-bass output scale: at the default amount (0.35) the harmonics sit ~12-15 dB under the programme.
    static let vbOutputGain: Float = 1.2

    /// Ambience rings:
    /// - `ambRingL/R`: extracted stereo ambience for front speakers (zero extra delay).
    /// - `ambRearRingL/R`: 130 Hz–7 kHz shaped + Optimized Velvet-Noise (OVN) decorrelated ambience for rear speakers.
    private let ambRingL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    private let ambRingR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    private let ambRearRingL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    private let ambRearRingR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    private let ambOlaL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.fftN)
    private let ambOlaR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.fftN)
    private let ambRearOlaL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.fftN)
    private let ambRearOlaR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.fftN)
    private var hasAmbience = false

    // Rear ambience bandwidth shaping (130 Hz HPF + 6.5/7.0/7.5 kHz LPF) & OVN 28-tap decorrelators.
    static let ovnTaps = 28
    static let ovnBufSize = 2048
    private let ovnMask = RenderState.ovnBufSize - 1
    private let ovnBufL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ovnBufSize)
    private let ovnBufR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ovnBufSize)
    private let ovnDelayL = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.ovnTaps)
    private let ovnDelayR = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.ovnTaps)
    private let ovnGainL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ovnTaps)
    private let ovnGainR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ovnTaps)
    private var ovnPos = 0
    // [HPF 130 Hz (0..<5), LPF 7.0k balanced (5..<10), LPF 6.5k music (10..<15), LPF 7.5k cinema (15..<20)]
    private let ambFiltCoef = UnsafeMutablePointer<Double>.allocate(capacity: 20)
    // State per L/R channel: [HP z1, z2, LP z1, z2] x 2 = 8 Doubles
    private let ambFiltState = UnsafeMutablePointer<Double>.allocate(capacity: 8)

    private var bmPendingOn = false, bmPendingSlot: Int32 = -1, bmPendingLevel: Float = 1
    private var bmPendingSubOnly = false, bmPendingSteep = true, bmPendingKeepFront = true
    private var bmPendingVB: Float = 0.35
    private var bmPendingProtection: Int32 = 2
    private var bmPendingPolarity: Float = 1
    private var bmPendingPhaseDelayFrames: Int32 = 0
    private var bmPendingCeilingLin: Float = 0
    private var bmOn = false
    private var bmSteep = true
    private var bmKeepFront = true
    private var bmVirtualBass: Float = 0.35
    private var bmProtection: Int32 = 2
    private var bmPolarity: Float = 1
    private var bmPhaseDelayFrames: Int32 = 0
    private var bmPhaseDelayCur: Int32 = 0
    private var bmCeilingLin: Float = 0
    /// Slot that plays the bass lane (-1 = none).
    private(set) var bassSlot: Int32 = -1
    private var bmLevel: Float = 1
    private var bmSubOnly = false
    private var masterCur: Float = 1
    var source: Source = .silence
    var stereoMode = false
    var stageWidth: Float = 55
    var rearSteering: Float = 0.8
    /// Control-side sample rate (main thread): what coefficient setters design for. Updated
    /// immediately by `updateSampleRate`; the render thread adopts it at its next block start.
    private(set) var sampleRate: Double = 48000
    /// Render-thread sample rate: only the IOProc (or `configure` with IO stopped) writes it.
    private var rtRate: Double = 48000
    private var pendingRate: Double = 48000
    var inputPeak: Float = 0
    /// Direction of the orbit test sound (degrees), readable by the UI.
    private(set) var orbitAzimuth: Float = 0

    // Time-domain active surround matrix state (zero-FFT, zero-latency).
    private var tdEL: Float = 0, tdER: Float = 0, tdEM: Float = 0, tdES: Float = 0
    private var tdAirL: Float = 0, tdAirR: Float = 0, tdAirB: Float = 0
    private var tdAtk: Float = 0.0014, tdRel: Float = 0.00026, tdAirAlpha: Float = 0.76
    // 140 Hz 2nd-order Butterworth HPF on rear surround so bass scales evenly across asymmetric rears.
    private let tdHpCoef = UnsafeMutablePointer<Double>.allocate(capacity: 5)
    private let tdHpState = UnsafeMutablePointer<Double>.allocate(capacity: 6) // L(2), R(2), B(2)

    // ITU-R BS.1770-4 K-weighted LUFS Auto-Leveler (song-to-song loudness normalization).
    private var alPendingOn = false
    private var alPendingTargetLUFS: Double = -16.0
    private var alOn = false
    private var alTargetLUFS: Double = -16.0
    private let alS1Coef = UnsafeMutablePointer<Double>.allocate(capacity: 5) // +4 dB high-shelf @ 1681.97 Hz
    private let alS2Coef = UnsafeMutablePointer<Double>.allocate(capacity: 5) // RLB HPF @ 38.135 Hz
    private let alS1State = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxInputChannels * 2)
    private let alS2State = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxInputChannels * 2)
    private var alPower: Double = 0
    private var alLoudLUFS: Double = -70.0
    private var alGainDB: Double = 0
    private var alGainCur: Float = 1
    private var alSilenceSec: Double = 0
    private var alFastLockSec: Double = 0
    private var alJumpSec: Double = 0
    private var alUpGatedSec: Double = 0
    /// 400 ms momentary loudness power (K-weighted), shared by the guards and detectors.
    private var alMomPower: Double = 0
    /// Gain when the last silence began, and the cap on the quick-lock rise after a short gap.
    private var alPreGapGainDB: Double = 0
    private var alRiseCapDB: Double = 99
    /// Loudness change (dB) of a master-EQ switch, applied to the leveler state at its next block.
    private var alEqShiftDB: Double = 0
    private var alLoudDropOn = false
    /// Per-song lock (Sound Check style: one gain per song). After a song starts (first audio, a track gap,
    /// the jump detector, or a louder/quieter-song detection) the leveler settles on the song's gated
    /// integrated loudness so far; then the gain is held for the rest of the song.
    private var alSettling = true
    private var alSettleT: Double = 0
    private var alSettlePow: Double = 0
    private var alSettleN: Double = 0
    private var alSettleAnchor: Double = -70
    private var alLockedGainDB: Double = 0
    /// Loud anchor when the song locked: a much louder section after that (a band entering after a long
    /// quiet intro) re-measures the song.
    private var alLockAnchor: Double = -70
    /// How long the locked output has run hot (louder-song detector).
    private var alHotSec: Double = 0
    private static let alLockDeadbandLU = 2.5
    var autoLevelGainDB: Float = 0
    var autoLevelLUFS: Float = -70

    // Lock-free, zero-ARC triple-buffered layout pool (indices 0, 1, 2).
    // layoutReadyState packs (dirtyBit << 2) | readyIdx via OSAtomicCompareAndSwap32Barrier.
    private let layoutPool = UnsafeMutablePointer<UpmixLayout>.allocate(capacity: 3)
    private var layoutActiveIdx: Int32 = 0
    private var layoutStagingIdx: Int32 = 2
    private let layoutReadyState = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    private var lastCount = 0

    // STFT state
    private let inHistL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.fftN)
    private let inHistR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.fftN)
    private var inCount: Int64 = 0
    private var hopCounter = 0
    private let window = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.fftN)
    private let frame = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.fftN)
    private let ola = UnsafeMutablePointer<Float>.allocate(capacity: UpmixLayout.maxVirtual * RenderState.fftN)
    private let fftSetup: FFTSetup
    private let log2n = vDSP_Length(log2(Double(RenderState.fftN)))
    private var sL: DSPSplitComplex
    private var sR: DSPSplitComplex
    private var sY: DSPSplitComplex

    // 19 ERB psychoacoustic bands: full complex coherence (cR, cI), Goodwin-Jot/Faller diffuseness (psi),
    // fast/slow transient detectors (eFast, eSlow), codec gate, and smoothed real-valued matrices.
    static let bandEdges: [Int] = [1, 2, 3, 4, 6, 8, 11, 15, 20, 27, 36, 48, 64, 86, 115, 154, 206, 276, 370, 512]
    static let bandCount = bandEdges.count - 1
    private let pLL, pRR, cR, cI: UnsafeMutablePointer<Float>
    private let eFast, eSlow: UnsafeMutablePointer<Float>
    private let bandCenterHz, warmW: UnsafeMutablePointer<Float>
    private let bandGL, bandGR: UnsafeMutablePointer<Float>
    private let bandResLL, bandResLR, bandResRR: UnsafeMutablePointer<Float>
    private let bandRearLL, bandRearLR, bandRearRL, bandRearRR: UnsafeMutablePointer<Float>
    private let bandAmbGain: UnsafeMutablePointer<Float>
    private let binB0, binB1: UnsafeMutablePointer<Int32>
    private let binFrac, bassW: UnsafeMutablePointer<Float>
    /// Copy of `bandEdges` in raw memory so the render thread never touches a Swift array.
    private let bandEdgeP = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.bandEdges.count)

    // Lock-free Sound-Field Radar telemetry for UI (`StageView`): 36 x 10° bins (0° = front, clockwise).
    static let radarBins = 36
    let radarDirect = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.radarBins)
    private(set) var radarAmbience: Float = 0
    private(set) var radarSub: Float = 0

    // Identify (pink noise on one speaker, others muted)
    var identifySlot: Int32 = -1
    var identifyEnd: Int64 = 0
    private var pink = (b0: Float(0), b1: Float(0), b2: Float(0), seed: UInt32(22222))
    /// Test sound shape: 0 = gentle (identify, surround check, point-to-place), 1 = locate (by-ear calibration).
    /// Set it before `identifyEnd` / `identifySlot`.
    var testSoundMode: Int32 = 0           // 0 chimes (default), 1 brighter/faster chimes for by-ear placing, 2 birdsong
    private var testSound = TestSound()
    private var testSoundKey: Int64 = -1      // identifyEnd/slot of the test the pattern was started for
    private var testSoundBlock: Int64 = -1    // frame of the block `noiseBuf` was last filled for

    // Built-in 5.1 / 7.1 / 7.1.4 Channel Walk & Circling Orbit musical test generators (zero-alloc on RT thread).
    private let walkAz = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels)
    private let walkKind = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxInputChannels)
    private let walkGain = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels)
    private var walkCount: Int32 = 0
    private var walkPos: Int64 = 0
    private var walkPhase: Double = 0
    private var walkLastStep: Int = -1
    private var walkSound = TestSound()
    private var orbitSound = OrbitTestSound()
    private(set) var testChannelIndex: Int32 = 0
    private(set) var testChannelAzimuth: Float = 0
    private(set) var testChannelIsLFE = false
    private(set) var testChannelIsOverhead = false

    // Calibration chirps & sweeps
    private(set) var calibActive = false
    private var calibStart: Int64 = 0
    private var calibEnd: Int64 = 0
    private var calibSpacing = 0
    private var calibReps = 0
    private var calibCount = 0
    private var calibUseDelays = false
    private let calibOrder = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    private let calibSlotGain = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)
    private var chirp = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private var chirpLen = 0
    private var sweep = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private var sweepLen = 0
    private var sweepBase = 0
    private var sweepStride = 0

    // Per-speaker tone EQ: supports both legacy 9-band graphic (`setTone`) and up to 10 parametric biquads (`setToneFilters`).
    static let toneBands = 9
    static let maxToneBands = 10
    private let toneCoef = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots * RenderState.maxToneBands * 5)
    private let tonePending = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots * RenderState.maxToneBands * 5)
    private let toneCount = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    private let tonePendingCount = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    private let toneOn = UnsafeMutablePointer<Bool>.allocate(capacity: RenderState.maxSlots)
    private let tonePendingOn = UnsafeMutablePointer<Bool>.allocate(capacity: RenderState.maxSlots)
    /// Center frequency of each tone band (pending / active) so a band's filter state is cleared
    /// when it is reassigned to a different frequency.
    private let tonePendingFreq = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots * RenderState.maxToneBands)
    private let toneFreq = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots * RenderState.maxToneBands)
    /// Gain (dB) of each tone band (pending / active): the bass lane only takes the bass speaker's cuts.
    private let tonePendingGain = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots * RenderState.maxToneBands)
    private let toneGain = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots * RenderState.maxToneBands)
    private let toneState = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots * 8 * RenderState.maxToneBands * 2)
    private let slotTmp = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    private let slotBlocks = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots * RenderState.maxLimChannels * RenderState.maxFrames)
    private let slotActiveCh = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    private let noiseBuf = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)

    // O(1) 5 ms lookahead brickwall limiter, one per speaker (its channels linked). Speakers are NOT linked
    // to each other: their sync delays differ by up to ~200 ms, so a shared gain would duck one speaker at
    // the wrong moment in the music (e.g. the MacBook's vocals ~200 ms before a kick on the bass speaker).
    static let limCap = 512
    private let limMask = RenderState.limCap - 1
    private(set) var limiterLookaheadFrames: Int = 240
    private var limHoldSamples: Int = 480
    private var limReleaseCoef: Float = 0.99974
    private let limDelay = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots * RenderState.maxLimChannels * RenderState.limCap)
    private var limWritePos: Int32 = 0
    private var limSampleIdx: Int64 = 0
    // Per-speaker state: deque / boxcar ring at [slot * limCap], scalars at [slot].
    private let limDequeIdx = UnsafeMutablePointer<Int64>.allocate(capacity: RenderState.maxSlots * RenderState.limCap)
    private let limDequeVal = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots * RenderState.limCap)
    private let limDequeHead = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    private let limDequeTail = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    private let limEnv = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)
    private let limHoldRem = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    private let limBoxRing = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots * RenderState.limCap)
    private let limBoxPos = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    private let limBoxSum = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots)
    /// Deepest gain reduction across speakers (dB, UI telemetry).
    var limiterGainReductionDB: Float = 0

    // Source-time linked soft-knee pile-up tamer (synchronized pre-delay content time).
    private let pileTmp = UnsafeMutablePointer<Float>.allocate(capacity: UpmixLayout.maxVirtual)
    private var pileEnv: Float = 0
    private var pileSlowEnv: Float = 0
    private var pileHoldRem: Int32 = 0
    private var pileGainSmooth: Float = 1
    private var pileAtk: Float = 0.0069
    private var pileRel: Float = 0.00012
    private var pileSlowAtk: Float = 0.00032
    private var pileSlowRel: Float = 0.000028
    private var pileGainAlpha: Float = 0.0083
    private var pileHoldSamples: Int32 = 720
    var pileupGainReductionDB: Float = 0

    /// Chirp & sweep level: comfortable conversational volume (~6 dB gentler, capped at -16 dBFS).
    var calibGain: Float { min(0.16, max(0.025, masterTarget * 0.14)) }

    // File source
    private let fileLock: UnsafeMutablePointer<os_unfair_lock> = {
        let p = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        p.initialize(to: os_unfair_lock())
        return p
    }()
    private var fileL: UnsafeMutablePointer<Float>?
    private var fileR: UnsafeMutablePointer<Float>?
    private var fileLen = 0
    private var filePos = 0
    var filePlaying = true

    // Discrete multichannel input (5.1 / 7.1 / 7.1.4 from a virtual surround device)
    var surroundInputBuffer = -1
    var useSurroundBridge = false
    var surroundBridgeTargetFill: Int = RenderState.mcBridgeTargetFill
    private let mcBridgeRing = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.mcBridgeCap * RenderState.maxInputChannels)
    private let mcBridgeLastSample = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels)
    private var mcBridgeWritePos: Int64 = 0
    private var mcBridgeReadPos: Double = 0
    private var mcBridgePrimed = false
    private var mcBridgeErrLP: Double = 0
    private var mcBridgeChannels: Int32 = 0
    private var mcBridgeFadeInRem: Int32 = 0
    private(set) var mcBridgeUnderruns: Int64 = 0
    private(set) var mcBridgeOverruns: Int64 = 0
    private let mcIn = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels * RenderState.maxFrames)
    let chAzimuth = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels)
    let chKind = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxInputChannels)
    let chGain = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels)
    var chCount = 0
    let inChPeak = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels)
    private let mix = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels * UpmixLayout.maxVirtual)
    /// Frames of audible L/R-only input since the non-L/R channels last carried audio.
    private var silentSurroundFrames = 0
    private(set) var discreteActive = false
    /// The multichannel stream has carried audio on a non-L/R channel since it started: hold discrete mode
    /// through stereo-only passages (`discreteHoldSec`) instead of flipping to the 3D upmix after a moment.
    private var mcSeenDiscrete = false
    /// Once a stream has been discrete, this much continuous audible L/R-only input switches to the 3D upmix.
    static let discreteHoldSec = 20.0
    /// A stream that has been L/R-only since it started may become discrete after this much silence on the others.
    static let discreteReleaseSec = 1.5
    /// Discrete <-> 3D upmix crossfade: position (1 = discrete) and length.
    private var mcModeMix: Float = 0
    static let modeXfadeSec = 0.1
    /// The 3D time-domain upmix ran in the previous block (its envelopes are fresh).
    private var ranUpmixLast = false
    /// Frames the ambience rings stay readable after the 3D upmix stopped (they are zero-filled meanwhile).
    private var ambTailFrames = 0
    /// The outgoing renderer's block during a mode crossfade (per virtual speaker).
    private let xfBuf = UnsafeMutablePointer<Float>.allocate(capacity: UpmixLayout.maxVirtual * RenderState.maxFrames)
    /// BS.775 folddown scratch (Original on discrete input, Stereo (clean) mode crossfade).
    private let foldL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    private let foldR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)

    // Discrete 7.1.4 heights: 120 Hz HPF (only when bass management has not already high-passed them),
    // and a gentle Blauert directional-band "air" EQ (-1.5 dB around 5 kHz, +2 dB around 7.5-8 kHz).
    // Heights sum IN PHASE with the bed channel sharing their speaker: an object panned partway up sits in
    // both, and decorrelating one of them combs that speaker's feed (11-19 dB notches, at every seat).
    // The hgtAPF buffers below are kept allocated but unused.
    private let hgtCoef = UnsafeMutablePointer<Double>.allocate(capacity: 15) // 3 biquads x 5: HPF, dip, air
    private let hgtEqState = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxInputChannels * 6)
    static let hgtAPFCap = 512
    static let hgtAPFGain: Float = 0.45
    private let hgtAPFMask = RenderState.hgtAPFCap - 1
    private let hgtAPFBuf = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels * 2 * RenderState.hgtAPFCap)
    private let hgtAPFPos = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxInputChannels * 2)
    private let hgtAPFDelay = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxInputChannels * 2)

    // Rear speakers (discrete input): each rear speaker's WHOLE discrete feed runs through a 1-stage
    // Schroeder all-pass (0.4 ms, g 0.5; group delay 0.13-1.2 ms), so a side channel's MacBook + rear
    // phantom is wider and steadier, while everything sharing that rear speaker (side, rear, height pans)
    // stays in phase with itself: no comb on any single speaker. Front speakers are untouched.
    static let sideAPFCap = 64
    static let sideAPFGain: Float = 0.5
    private let sideAPFMask = RenderState.sideAPFCap - 1
    private let sideAPFBuf = UnsafeMutablePointer<Float>.allocate(capacity: UpmixLayout.maxVirtual * RenderState.sideAPFCap)
    private let sideAPFPos = UnsafeMutablePointer<Int32>.allocate(capacity: UpmixLayout.maxVirtual)
    private var sideAPFDelay: Int32 = 19
    /// Unused (kept allocated): the rear all-pass now runs on whole rear feeds.
    private let sideMix = UnsafeMutablePointer<Float>.allocate(capacity: 2 * UpmixLayout.maxVirtual)

    /// 120 Hz LR4 low-pass for the LFE when bass management is off (it then plays from every speaker).
    private let lfeOffCoef = UnsafeMutablePointer<Double>.allocate(capacity: 5)
    private let lfeOffState = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxInputChannels * 4)
    /// Bass management high-passed every discrete main this block (heights then skip their own HPF).
    private var bmHighPassedBlock = false
    /// The bass management ran its discrete branch last block (filter states are handed over on a switch).
    private var bmPrevDiscrete = false

    init() {
        func alloc(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        let h = RenderState.fftN / 2
        let B = RenderState.bandCount
        pLL = alloc(B); pRR = alloc(B); cR = alloc(B); cI = alloc(B)
        eFast = alloc(B); eSlow = alloc(B)
        bandCenterHz = alloc(B); warmW = alloc(B)
        bandGL = alloc(B * UpmixLayout.maxVirtual)
        bandGR = alloc(B * UpmixLayout.maxVirtual)
        bandResLL = alloc(B); bandResLR = alloc(B); bandResRR = alloc(B)
        bandRearLL = alloc(B); bandRearLR = alloc(B); bandRearRL = alloc(B); bandRearRR = alloc(B)
        bandAmbGain = alloc(B)
        binB0 = UnsafeMutablePointer<Int32>.allocate(capacity: h)
        binB1 = UnsafeMutablePointer<Int32>.allocate(capacity: h)
        binB0.initialize(repeating: 0, count: h)
        binB1.initialize(repeating: 0, count: h)
        binFrac = alloc(h)
        bassW = alloc(h)
        // Precompute linear interpolation weights across ERB band centers for every FFT bin.
        let centers = (0..<B).map { 0.5 * Float(RenderState.bandEdges[$0] + RenderState.bandEdges[$0 + 1] - 1) }
        for k in 0..<h {
            let fk = Float(k)
            if fk <= centers[0] {
                binB0[k] = 0; binB1[k] = 0; binFrac[k] = 0
            } else if fk >= centers[B - 1] {
                binB0[k] = Int32(B - 1); binB1[k] = Int32(B - 1); binFrac[k] = 0
            } else {
                var b = 0
                while b + 1 < B && centers[b + 1] < fk { b += 1 }
                binB0[k] = Int32(b)
                binB1[k] = Int32(b + 1)
                binFrac[k] = (fk - centers[b]) / max(1e-6, centers[b + 1] - centers[b])
            }
        }
        sL = DSPSplitComplex(realp: alloc(h), imagp: alloc(h))
        sR = DSPSplitComplex(realp: alloc(h), imagp: alloc(h))
        sY = DSPSplitComplex(realp: alloc(h), imagp: alloc(h))
        fftSetup = vDSP_create_fftsetup(vDSP_Length(log2(Double(RenderState.fftN))), FFTRadix(kFFTRadix2))!

        for i in 0..<3 { layoutPool.advanced(by: i).initialize(to: UpmixLayout.allocate()) }
        layoutReadyState.initialize(to: 1) // readyIdx = 1, dirty = 0

        vring.initialize(repeating: 0, count: UpmixLayout.maxVirtual * RenderState.ringSize)
        ola.initialize(repeating: 0, count: UpmixLayout.maxVirtual * RenderState.fftN)
        for p in [scratchL, scratchR, rawL, rawR, slotTmp, noiseBuf] { p.initialize(repeating: 0, count: RenderState.maxFrames) }
        slotBlocks.initialize(repeating: 0, count: RenderState.maxSlots * RenderState.maxLimChannels * RenderState.maxFrames)
        slotActiveCh.initialize(repeating: 0, count: RenderState.maxSlots)
        for p in [inHistL, inHistR, frame, ambOlaL, ambOlaR, ambRearOlaL, ambRearOlaR] {
            p.initialize(repeating: 0, count: RenderState.fftN)
        }
        // sqrt of a periodic Hann window for analysis and synthesis (Hann at 75% overlap sums to 2).
        for i in 0..<RenderState.fftN {
            window[i] = Float((0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(RenderState.fftN))).squareRoot())
        }
        bufferSlot.initialize(repeating: -1, count: RenderState.maxBuffers)
        bufferChanOffset.initialize(repeating: 0, count: RenderState.maxBuffers)
        for p in [targetGain, curGain, slotPeak] { p.initialize(repeating: 0, count: RenderState.maxSlots) }
        calibSlotGain.initialize(repeating: 1, count: RenderState.maxSlots)
        for p in [targetDelay, curDelay, calibOrder, toneCount, tonePendingCount] {
            p.initialize(repeating: 0, count: RenderState.maxSlots)
        }
        slotChannels.initialize(repeating: 2, count: RenderState.maxSlots)
        slotIsBluetooth.initialize(repeating: false, count: RenderState.maxSlots)
        eqCoef.initialize(repeating: 0, count: RenderState.maxSlots * 5)
        eqPending.initialize(repeating: 0, count: RenderState.maxSlots * 5)
        meqCoef.initialize(repeating: 0, count: 10 * 5)
        meqPending.initialize(repeating: 0, count: 10 * 5)
        meqBandOn.initialize(repeating: false, count: 10)
        meqPendingBandOn.initialize(repeating: false, count: 10)
        meqState.initialize(repeating: 0, count: (RenderState.maxInputChannels + 2) * 10 * 2)
        dynCoef.initialize(repeating: 0, count: 10)
        dynState.initialize(repeating: 0, count: (RenderState.maxInputChannels + 2) * 4)
        bmCoef.initialize(repeating: 0, count: RenderState.bmCoefCount)
        bmPending.initialize(repeating: 0, count: RenderState.bmCoefCount)
        bmAPLPState.initialize(repeating: 0, count: (RenderState.maxInputChannels + 2) * 8)
        bmLaneState.initialize(repeating: 0, count: RenderState.maxToneBands * 2)
        bmLaneFreq.initialize(repeating: 0, count: RenderState.maxToneBands)
        bmLaneIdx.initialize(repeating: 0, count: RenderState.maxToneBands)
        bmHPState.initialize(repeating: 0, count: (RenderState.maxInputChannels + 2) * 8)
        bmMainSubState.initialize(repeating: 0, count: (RenderState.maxInputChannels + 2) * 4)
        bmLPState.initialize(repeating: 0, count: 8)
        bmSubState.initialize(repeating: 0, count: 4)
        bmLFELPState.initialize(repeating: 0, count: 4)
        for p in [lowRing, vbRing, ambRingL, ambRingR, ambRearRingL, ambRearRingR, rawRingL, rawRingR] {
            p.initialize(repeating: 0, count: RenderState.ringSize)
        }
        vbCoef.initialize(repeating: 0, count: 20)
        vbState.initialize(repeating: 0, count: 14)
        ovnBufL.initialize(repeating: 0, count: RenderState.ovnBufSize)
        ovnBufR.initialize(repeating: 0, count: RenderState.ovnBufSize)
        ovnDelayL.initialize(repeating: 0, count: RenderState.ovnTaps)
        ovnDelayR.initialize(repeating: 0, count: RenderState.ovnTaps)
        ovnGainL.initialize(repeating: 0, count: RenderState.ovnTaps)
        ovnGainR.initialize(repeating: 0, count: RenderState.ovnTaps)
        ambFiltCoef.initialize(repeating: 0, count: 20)
        ambFiltState.initialize(repeating: 0, count: 8)
        tdHpCoef.initialize(repeating: 0, count: 5)
        tdHpState.initialize(repeating: 0, count: 6)
        alS1Coef.initialize(repeating: 0, count: 5)
        alS2Coef.initialize(repeating: 0, count: 5)
        alS1State.initialize(repeating: 0, count: RenderState.maxInputChannels * 2)
        alS2State.initialize(repeating: 0, count: RenderState.maxInputChannels * 2)
        for p in [eqOn, eqPendingOn, toneOn, tonePendingOn] {
            p.initialize(repeating: false, count: RenderState.maxSlots)
        }
        eqState.initialize(repeating: 0, count: RenderState.maxSlots * 8 * 2)
        chirp.initialize(to: 0)
        sweep.initialize(to: 0)
        toneCoef.initialize(repeating: 0, count: RenderState.maxSlots * RenderState.maxToneBands * 5)
        tonePending.initialize(repeating: 0, count: RenderState.maxSlots * RenderState.maxToneBands * 5)
        toneState.initialize(repeating: 0, count: RenderState.maxSlots * 8 * RenderState.maxToneBands * 2)
        radarDirect.initialize(repeating: 0, count: RenderState.radarBins)
        walkAz.initialize(repeating: 0, count: RenderState.maxInputChannels)
        walkKind.initialize(repeating: 0, count: RenderState.maxInputChannels)
        walkGain.initialize(repeating: 0, count: RenderState.maxInputChannels)
        mcIn.initialize(repeating: 0, count: RenderState.maxInputChannels * RenderState.maxFrames)
        mcBridgeRing.initialize(repeating: 0, count: RenderState.mcBridgeCap * RenderState.maxInputChannels)
        mcBridgeLastSample.initialize(repeating: 0, count: RenderState.maxInputChannels)
        for p in [chAzimuth, chGain, inChPeak] { p.initialize(repeating: 0, count: RenderState.maxInputChannels) }
        chKind.initialize(repeating: 0, count: RenderState.maxInputChannels)
        mix.initialize(repeating: 0, count: RenderState.maxInputChannels * UpmixLayout.maxVirtual)
        hgtCoef.initialize(repeating: 0, count: 15)
        hgtEqState.initialize(repeating: 0, count: RenderState.maxInputChannels * 6)
        hgtAPFBuf.initialize(repeating: 0, count: RenderState.maxInputChannels * 2 * RenderState.hgtAPFCap)
        hgtAPFPos.initialize(repeating: 0, count: RenderState.maxInputChannels * 2)
        hgtAPFDelay.initialize(repeating: 0, count: RenderState.maxInputChannels * 2)
        sideAPFBuf.initialize(repeating: 0, count: UpmixLayout.maxVirtual * RenderState.sideAPFCap)
        sideAPFPos.initialize(repeating: 0, count: UpmixLayout.maxVirtual)
        sideMix.initialize(repeating: 0, count: 2 * UpmixLayout.maxVirtual)
        xfBuf.initialize(repeating: 0, count: UpmixLayout.maxVirtual * RenderState.maxFrames)
        foldL.initialize(repeating: 0, count: RenderState.maxFrames)
        foldR.initialize(repeating: 0, count: RenderState.maxFrames)
        lfeOffCoef.initialize(repeating: 0, count: 5)
        lfeOffState.initialize(repeating: 0, count: RenderState.maxInputChannels * 4)
        limDelay.initialize(repeating: 0, count: RenderState.maxSlots * RenderState.maxLimChannels * RenderState.limCap)
        limDequeIdx.initialize(repeating: 0, count: RenderState.maxSlots * RenderState.limCap)
        limDequeVal.initialize(repeating: 0, count: RenderState.maxSlots * RenderState.limCap)
        limBoxRing.initialize(repeating: 1, count: RenderState.maxSlots * RenderState.limCap)
        limDequeHead.initialize(repeating: 0, count: RenderState.maxSlots)
        limDequeTail.initialize(repeating: 0, count: RenderState.maxSlots)
        limEnv.initialize(repeating: 0, count: RenderState.maxSlots)
        limHoldRem.initialize(repeating: 0, count: RenderState.maxSlots)
        limBoxPos.initialize(repeating: 0, count: RenderState.maxSlots)
        limBoxSum.initialize(repeating: 0, count: RenderState.maxSlots)
        bmSlotBuf.initialize(repeating: 0, count: RenderState.maxFrames)
        bmPredBuf.initialize(repeating: 0, count: RenderState.maxFrames)
        bmOutBuf.initialize(repeating: 0, count: RenderState.maxFrames)
        bmDelay.initialize(repeating: 0, count: RenderState.limCap)
        bmDequeIdx.initialize(repeating: 0, count: RenderState.limCap)
        bmDequeVal.initialize(repeating: 0, count: RenderState.limCap)
        bmBoxRing.initialize(repeating: 1, count: RenderState.limCap)
        snapGain.initialize(repeating: 0, count: RenderState.maxSlots)
        for (k, e) in RenderState.bandEdges.enumerated() { bandEdgeP[k] = Int32(e) }
        snapDelay.initialize(repeating: 0, count: RenderState.maxSlots)
        slotDoneMask.initialize(repeating: 0, count: RenderState.maxSlots)
        limPrevCh.initialize(repeating: 0, count: RenderState.maxSlots)
        hSeq.initialize(repeating: 0, count: RenderState.hkCount)
        hSeen.initialize(repeating: 0, count: RenderState.hkCount)
        stageD.initialize(repeating: 0, count: 80)
        stageB.initialize(repeating: false, count: 16)
        tonePendingFreq.initialize(repeating: 0, count: RenderState.maxSlots * RenderState.maxToneBands)
        toneFreq.initialize(repeating: 0, count: RenderState.maxSlots * RenderState.maxToneBands)
        tonePendingGain.initialize(repeating: 0, count: RenderState.maxSlots * RenderState.maxToneBands)
        toneGain.initialize(repeating: 0, count: RenderState.maxSlots * RenderState.maxToneBands)
        pileTmp.initialize(repeating: 0, count: UpmixLayout.maxVirtual)

        configureRateDependentDSP()
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
        for i in 0..<3 { layoutPool[i].deallocate() }
        layoutPool.deallocate()
        layoutReadyState.deallocate()
        for p in [pLL, pRR, cR, cI, eFast, eSlow, bandCenterHz, warmW,
                  bandGL, bandGR, bandResLL, bandResLR, bandResRR,
                  bandRearLL, bandRearLR, bandRearRL, bandRearRR, bandAmbGain, binFrac, bassW,
                  sL.realp, sL.imagp, sR.realp, sR.imagp, sY.realp, sY.imagp,
                  vring, lowRing, vbRing, ambRingL, ambRingR, ambRearRingL, ambRearRingR, rawRingL, rawRingR,
                  ambOlaL, ambOlaR, ambRearOlaL, ambRearOlaR,
                  ovnBufL, ovnBufR, ovnGainL, ovnGainR,
                  scratchL, scratchR, rawL, rawR, targetGain, curGain, slotPeak,
                  eqCoef, eqPending, eqState, inHistL, inHistR, window, frame, ola,
                  chirp, sweep, slotTmp, slotBlocks, noiseBuf, mcIn, mcBridgeRing, mcBridgeLastSample, chAzimuth, chGain, inChPeak, mix,
                  radarDirect, walkAz, walkGain, hgtAPFBuf, sideAPFBuf, sideMix, xfBuf, foldL, foldR,
                  limDelay, limDequeVal, limBoxRing, snapGain, limEnv, calibSlotGain, pileTmp,
                  bmSlotBuf, bmPredBuf, bmOutBuf, bmDelay, bmDequeVal, bmBoxRing] {
            p.deallocate()
        }
        for p in [binB0, binB1, bufferSlot, bufferChanOffset, targetDelay, curDelay, slotChannels, slotActiveCh,
                  calibOrder, chKind, toneCount, tonePendingCount, ovnDelayL, ovnDelayR, walkKind,
                  hgtAPFPos, hgtAPFDelay, sideAPFPos, snapDelay, limPrevCh, hSeq, hSeen, bandEdgeP, bmLaneIdx] {
            p.deallocate()
        }
        limDequeIdx.deallocate()
        bmDequeIdx.deallocate()
        limBoxSum.deallocate()
        for p in [limDequeHead, limDequeTail, limHoldRem, limBoxPos] { p.deallocate() }
        slotDoneMask.deallocate()
        for p in [meqCoef, meqPending, meqState, dynCoef, dynState,
                  bmCoef, bmPending, bmHPState, bmMainSubState, bmLPState, bmSubState, bmLFELPState,
                  bmAPLPState, bmLaneState, bmLaneFreq,
                  vbCoef, vbState, ambFiltCoef, ambFiltState, tdHpCoef, tdHpState,
                  alS1Coef, alS2Coef, alS1State, alS2State,
                  toneCoef, tonePending, toneState,
                  hgtCoef, hgtEqState, lfeOffCoef, lfeOffState, stageD, tonePendingFreq, toneFreq, tonePendingGain, toneGain] {
            p.deallocate()
        }
        testSound.deallocate()
        walkSound.deallocate()
        for p in [eqOn, eqPendingOn, meqBandOn, meqPendingBandOn,
                  toneOn, tonePendingOn, slotIsBluetooth, stageB] {
            p.deallocate()
        }
        fileL?.deallocate()
        fileR?.deallocate()
        fileLock.deallocate()
    }

    /// Updates the sample rate if the clock device's rate changes while running (any thread but the IOProc).
    /// Only publishes the new rate: the render thread adopts it at its next block start, recomputes the
    /// rate-dependent coefficients there (allocation-free) and resets the limiter and filter state.
    func updateSampleRate(_ rate: Double) {
        guard rate > 0 else { return }
        sampleRate = rate
        beginWrite(RenderState.hkRate)
        pendingRate = rate
        endWrite(RenderState.hkRate)
    }

    // MARK: Seqlock helpers

    @inline(__always) private func beginWrite(_ k: Int) {
        OSAtomicIncrement32Barrier(hSeq + k)      // odd: write in progress
    }
    @inline(__always) private func endWrite(_ k: Int) {
        OSAtomicIncrement32Barrier(hSeq + k)      // even: published
    }
    /// Render thread: returns the sequence to adopt, or nil when nothing new / a write is in progress.
    @inline(__always) private func readBegin(_ k: Int) -> Int32? {
        let s = hSeq[k]
        OSMemoryBarrier()
        if (s & 1) != 0 || s == hSeen[k] { return nil }
        return s
    }
    /// Render thread: true when the copy made since `readBegin` is untorn (and marks it adopted).
    @inline(__always) private func readValidate(_ k: Int, _ s: Int32) -> Bool {
        OSMemoryBarrier()
        if hSeq[k] != s { return false }
        hSeen[k] = s
        return true
    }

    /// Render thread, block start: adopt a pending sample-rate change.
    private func adoptPendingRate() {
        guard let s = readBegin(RenderState.hkRate) else { return }
        let r = pendingRate
        guard readValidate(RenderState.hkRate, s), r > 0, r != rtRate else { return }
        rtRate = r
        configureRateDependentDSP()
        resetRateDependentState()
    }

    /// Clears the state of filters whose coefficients `configureRateDependentDSP` just replaced.
    private func resetRateDependentState() {
        ambFiltState.update(repeating: 0, count: 8)
        vbState.update(repeating: 0, count: 14)
        vbEnv = 0
        hgtEqState.update(repeating: 0, count: RenderState.maxInputChannels * 6)
        hgtAPFBuf.update(repeating: 0, count: RenderState.maxInputChannels * 2 * RenderState.hgtAPFCap)
        hgtAPFPos.update(repeating: 0, count: RenderState.maxInputChannels * 2)
        sideAPFBuf.update(repeating: 0, count: UpmixLayout.maxVirtual * RenderState.sideAPFCap)
        sideAPFPos.update(repeating: 0, count: UpmixLayout.maxVirtual)
        lfeOffState.update(repeating: 0, count: RenderState.maxInputChannels * 4)
        tdHpState.update(repeating: 0, count: 6)
        alS1State.update(repeating: 0, count: RenderState.maxInputChannels * 2)
        alS2State.update(repeating: 0, count: RenderState.maxInputChannels * 2)
        dynState.update(repeating: 0, count: (RenderState.maxInputChannels + 2) * 4)
        limPrevCh.update(repeating: 0, count: RenderState.maxSlots)
        pileEnv = 0; pileSlowEnv = 0; pileHoldRem = 0; pileGainSmooth = 1; pileupGainReductionDB = 0
    }

    /// Positions of the discrete input channels (UI thread).
    func setDiscreteChannels(_ chans: [(azimuth: Double, kind: ChannelKind, gain: Float)]) {
        let n = min(chans.count, RenderState.maxInputChannels)
        for j in 0..<RenderState.maxInputChannels {
            if j < n {
                chAzimuth[j] = Float(chans[j].azimuth); chKind[j] = chans[j].kind.rawValue; chGain[j] = chans[j].gain
            } else {
                chKind[j] = ChannelKind.unused.rawValue
            }
        }
        chCount = n
    }

    /// Starts the built-in 5.1 / 7.1 / 7.1.4 Dolby-style channel walk test (UI thread).
    func startChannelWalk(format: SurroundFormat) {
        let chans = format.channels
        let n = min(chans.count, RenderState.maxInputChannels)
        for j in 0..<RenderState.maxInputChannels {
            if j < n {
                walkAz[j] = Float(chans[j].azimuth)
                walkKind[j] = chans[j].kind.rawValue
                walkGain[j] = chans[j].gain
                chAzimuth[j] = Float(chans[j].azimuth)
                chKind[j] = chans[j].kind.rawValue
                chGain[j] = chans[j].gain
            } else {
                walkKind[j] = ChannelKind.unused.rawValue
                chKind[j] = ChannelKind.unused.rawValue
            }
        }
        walkCount = Int32(n)
        chCount = n
        walkPos = 0
        walkPhase = 0
        walkLastStep = -1
        testChannelIndex = 0
        if n > 0 {
            testChannelAzimuth = walkAz[0]
            testChannelIsLFE = walkKind[0] == ChannelKind.lfe.rawValue
            testChannelIsOverhead = walkKind[0] == ChannelKind.overhead.rawValue
        }
        OSMemoryBarrier()
        source = .channelWalk
    }

    /// Recomputes every coefficient that depends on `rtRate`. Allocation-free, so it may run on the
    /// render thread (rate change) as well as from `init`/`configure` (IO stopped).
    private func configureRateDependentDSP() {
        let sr = rtRate
        // 1. ERB band center frequencies, low-mid warmth mask (180–450 Hz), and bassToAll transition.
        for k in 0..<half {
            let f = Double(k) * sr / Double(N)
            bassW[k] = Float(max(0, min(1, (180 - f) / 80)))
        }
        for b in 0..<RenderState.bandCount {
            let fc = 0.5 * Double(bandEdgeP[b] + bandEdgeP[b + 1] - 1) * sr / Double(N)
            bandCenterHz[b] = Float(fc)
            // Smooth warmth envelope peaking in 180–450 Hz (fills hollow L-R low-mid gap on rear speakers).
            if fc <= 120 || fc >= 650 {
                warmW[b] = 0
            } else if fc < 180 {
                let u = (fc - 120) / 60
                warmW[b] = Float(0.5 - 0.5 * cos(Double.pi * u))
            } else if fc <= 450 {
                warmW[b] = 1
            } else {
                let u = (650 - fc) / 200
                warmW[b] = Float(0.5 - 0.5 * cos(Double.pi * u))
            }
        }

        // 2. Rear ambience bandwidth shaping filters (130 Hz HPF + 7.0k / 6.5k / 7.5k LPF).
        RenderState.butterworth(lowPass: false, freq: 130, sampleRate: sr, into: ambFiltCoef)
        RenderState.butterworth(lowPass: true, freq: 7000, sampleRate: sr, into: ambFiltCoef + 5)
        RenderState.butterworth(lowPass: true, freq: 6500, sampleRate: sr, into: ambFiltCoef + 10)
        RenderState.butterworth(lowPass: true, freq: 7500, sampleRate: sr, into: ambFiltCoef + 15)

        // 3. Optimized Velvet-Noise (OVN) 28-tap sparse decorrelators (~22 ms, distinct L/R seeds, unity energy).
        let ovnLen = min(RenderState.ovnBufSize - 32, max(256, Int((0.022 * sr).rounded())))
        buildOVN(seed: 0x517cc1b7, delays: ovnDelayL, gains: ovnGainL, oddPhase: false, ovnLen: ovnLen)
        buildOVN(seed: 0x9e3779b9, delays: ovnDelayR, gains: ovnGainR, oddPhase: true, ovnLen: ovnLen)

        // 4. MaxxBass psychoacoustic virtual bass filters (30–65 Hz sub extract -> 65–160 Hz harmonic shape).
        RenderState.butterworth(lowPass: false, freq: 30, sampleRate: sr, into: vbCoef)
        RenderState.butterworth(lowPass: true, freq: 65, sampleRate: sr, into: vbCoef + 5)
        RenderState.butterworth(lowPass: false, freq: 65, sampleRate: sr, into: vbCoef + 10)
        RenderState.butterworth(lowPass: true, freq: 160, sampleRate: sr, into: vbCoef + 15)

        // 5. 7.1.4 heights: 120 Hz BW2 HPF (skipped when bass management already high-passed them) and a
        //    gentle Blauert directional-band "air" curve: -3 dB/Q 2.4 at 5.3 kHz + +2.6 dB/Q 1.2 at 7.6 kHz,
        //    which nets about -1.5 dB at 5 kHz, +2 dB at 7.5-8 kHz, +1.3 dB at 10 kHz and 0 dB below 3 kHz.
        RenderState.butterworth(lowPass: false, freq: 120, sampleRate: sr, into: hgtCoef)
        RenderState.peakingCoefs(freq: 5300, gainDB: -3.0, sampleRate: sr, q: 2.4, into: hgtCoef + 5)
        RenderState.peakingCoefs(freq: 7600, gainDB: 2.6, sampleRate: sr, q: 1.2, into: hgtCoef + 10)
        // LFE low-pass used when bass management is off (one BW2 section, run twice = LR4 at 120 Hz).
        RenderState.butterworth(lowPass: true, freq: 120, sampleRate: sr, into: lfeOffCoef)
        let scaleSR = sr / 48000.0
        for j in 0..<RenderState.maxInputChannels {
            let p0: Int, p1: Int
            switch j % 4 {
            case 0: p0 = 73; p1 = 179
            case 1: p0 = 89; p1 = 211
            case 2: p0 = 101; p1 = 233
            default: p0 = 109; p1 = 257
            }
            hgtAPFDelay[j * 2] = Int32(max(16, min(RenderState.hgtAPFCap - 4, Int((Double(p0) * scaleSR).rounded()))))
            hgtAPFDelay[j * 2 + 1] = Int32(max(32, min(RenderState.hgtAPFCap - 4, Int((Double(p1) * scaleSR).rounded()))))
        }
        sideAPFDelay = Int32(max(8, min(RenderState.sideAPFCap - 4, Int((19.0 * scaleSR).rounded()))))

        // 6. Test sounds (identify / surround check / orbit / channel walk).
        testSound.configure(sampleRate: sr)
        walkSound.configure(sampleRate: sr)
        orbitSound.configure(sampleRate: sr)

        // 7. Lookahead brickwall limiter timing (5 ms lookahead, 10 ms hold, 80 ms release).
        limiterLookaheadFrames = min(RenderState.limCap - 16, max(16, Int((RenderState.limiterLookaheadMs / 1000.0 * sr).rounded())))
        limHoldSamples = max(1, Int((0.010 * sr).rounded()))
        limReleaseCoef = Float(exp(-1.0 / (0.080 * sr)))
        pileAtk = Float(1.0 - exp(-1.0 / (0.0030 * sr)))
        pileRel = Float(1.0 - exp(-1.0 / (0.180 * sr)))
        pileSlowAtk = Float(1.0 - exp(-1.0 / (0.065 * sr)))
        pileSlowRel = Float(1.0 - exp(-1.0 / (0.750 * sr)))
        pileGainAlpha = Float(1.0 - exp(-1.0 / (0.0025 * sr)))
        pileHoldSamples = Int32((0.015 * sr).rounded())
        // 8. Time-domain active surround servo (symmetrical 200 ms smoother), 90 Hz BW2 HPF & 11 kHz air softener.
        tdAtk = Float(1.0 - exp(-1.0 / (0.200 * sr)))
        tdRel = tdAtk
        tdAirAlpha = Float(1.0 - exp(-2.0 * Double.pi * 11000.0 / sr))
        RenderState.butterworth(lowPass: false, freq: 90, sampleRate: sr, into: tdHpCoef)
        // 9. ITU-R BS.1770-4 K-weighting filters (+4.0 dB high-shelf @ 1681.97 Hz + RLB HPF @ 38.135 Hz).
        RenderState.shelfCoefs(lowShelf: false, freq: 1681.97445, gainDB: 4.0, slope: 1.0, sampleRate: sr, into: alS1Coef)
        RenderState.biquadFilter(lowPass: false, freq: 38.13547, q: 0.500327, sampleRate: sr, into: alS2Coef)
        resetLimiters()
    }

    private func buildOVN(seed: UInt32, delays: UnsafeMutablePointer<Int32>, gains: UnsafeMutablePointer<Float>,
                          oddPhase: Bool, ovnLen: Int) {
        var s = seed
        let R = RenderState.ovnTaps
        let grid = Double(ovnLen - 24) / Double(R)
        var energy = 0.0
        for r in 0..<R {
            s = s &* 1664525 &+ 1013904223
            let frac = Double(s >> 8) / Double(1 << 24)
            var d = 12 + Int((Double(r) * grid + frac * max(1.0, grid - 2.0)).rounded())
            // Keep L and R taps strictly non-overlapping (even vs odd offsets) for minimal ICC.
            if oddPhase { d |= 1 } else { d &= ~1 }
            d = max(8, min(RenderState.ovnBufSize - 2, d))
            delays[r] = Int32(d)
            // Balanced alternating + pseudorandom sign sequence with zero DC bias.
            s = s &* 1664525 &+ 1013904223
            let flip = ((r & 1) == 0) ? 1.0 : -1.0
            let env = exp(-2.4 * Double(d) / Double(ovnLen))
            let w = flip * env
            gains[r] = Float(w)
            energy += w * w
        }
        let invNorm = Float(1.0 / max(energy.squareRoot(), 1e-9))
        for r in 0..<R { gains[r] *= invNorm }
    }

    private func resetLimiters() {
        limDelay.update(repeating: 0, count: RenderState.maxSlots * RenderState.maxLimChannels * RenderState.limCap)
        limWritePos = 0
        limSampleIdx = 0
        for s in 0..<RenderState.maxSlots { resetSlotLimiter(s) }
        resetBassLimiter()
        limiterGainReductionDB = 0
    }

    /// Clears the 5 ms lookahead bass excursion limiter and its anti-pumping detector states.
    private func resetBassLimiter() {
        bmDelay.update(repeating: 0, count: RenderState.limCap)
        bmDequeIdx.update(repeating: 0, count: RenderState.limCap)
        bmDequeVal.update(repeating: 0, count: RenderState.limCap)
        bmDequeHead = 0
        bmDequeTail = 0
        bmBoxRing.update(repeating: 1, count: RenderState.limCap)
        bmBoxPos = 0
        bmBoxSum = Double(limiterLookaheadFrames)
        bmCompEnv = 0
        bmSlowEnv = 0
        bmHoldRem = 0
        bmExcLP = 0
    }

    /// Clears one speaker's limiter detector/gain state (its delay lines are handled by the caller).
    private func resetSlotLimiter(_ s: Int) {
        (limDequeIdx + s * RenderState.limCap).update(repeating: 0, count: RenderState.limCap)
        (limDequeVal + s * RenderState.limCap).update(repeating: 0, count: RenderState.limCap)
        limDequeHead[s] = 0
        limDequeTail[s] = 0
        limEnv[s] = 0
        limHoldRem[s] = 0
        (limBoxRing + s * RenderState.limCap).update(repeating: 1, count: RenderState.limCap)
        limBoxPos[s] = 0
        limBoxSum[s] = Double(limiterLookaheadFrames)
    }

    /// Called (engine stopped) before each start.
    func configure(sampleRate: Double) {
        self.sampleRate = sampleRate
        rtRate = sampleRate
        pendingRate = sampleRate
        hSeen[RenderState.hkRate] = hSeq[RenderState.hkRate] & ~1
        configureRateDependentDSP()
        resetRateDependentState()
        limStale = false
        slotDoneMask.update(repeating: 0, count: RenderState.maxSlots)
        frameCounter = 0
        inCount = 0
        hopCounter = 0
        calibActive = false
        identifySlot = -1
        vring.update(repeating: 0, count: mv * RenderState.ringSize)
        for p in [lowRing, vbRing, ambRingL, ambRingR, ambRearRingL, ambRearRingR, rawRingL, rawRingR] {
            p.update(repeating: 0, count: RenderState.ringSize)
        }
        rawEqGainCur = 1
        bypassMixCur = 0
        bypassActiveSlot = -1
        procMakeupCur = 1
        origMakeupCur = 1
        ola.update(repeating: 0, count: mv * N)
        for p in [ambOlaL, ambOlaR, ambRearOlaL, ambRearOlaR, inHistL, inHistR] {
            p.update(repeating: 0, count: N)
        }
        ovnBufL.update(repeating: 0, count: RenderState.ovnBufSize)
        ovnBufR.update(repeating: 0, count: RenderState.ovnBufSize)
        ovnPos = 0
        ambFiltState.update(repeating: 0, count: 8)
        vbState.update(repeating: 0, count: 14)
        vbEnv = 0
        resetBassLimiter()
        bmLevelCur = bmLevel; bmPolarityCur = bmPolarity; bmPhaseDelayCur = bmPhaseDelayFrames
        dynState.update(repeating: 0, count: (RenderState.maxInputChannels + 2) * 4)
        dynCurAttDB = 0
        dynWasOn = false
        pileEnv = 0; pileSlowEnv = 0; pileHoldRem = 0; pileGainSmooth = 1; pileupGainReductionDB = 0
        hgtEqState.update(repeating: 0, count: RenderState.maxInputChannels * 6)
        hgtAPFBuf.update(repeating: 0, count: RenderState.maxInputChannels * 2 * RenderState.hgtAPFCap)
        hgtAPFPos.update(repeating: 0, count: RenderState.maxInputChannels * 2)
        sideAPFBuf.update(repeating: 0, count: UpmixLayout.maxVirtual * RenderState.sideAPFCap)
        sideAPFPos.update(repeating: 0, count: UpmixLayout.maxVirtual)
        lfeOffState.update(repeating: 0, count: RenderState.maxInputChannels * 4)
        tdEL = 0; tdER = 0; tdEM = 0; tdES = 0
        tdAirL = 0; tdAirR = 0; tdAirB = 0
        tdHpState.update(repeating: 0, count: 6)
        alS1State.update(repeating: 0, count: RenderState.maxInputChannels * 2)
        alS2State.update(repeating: 0, count: RenderState.maxInputChannels * 2)
        alPower = 0
        alLoudLUFS = -70.0
        alGainDB = 0
        alGainCur = 1
        alSilenceSec = 0
        alFastLockSec = 0
        alJumpSec = 0
        alUpGatedSec = 0
        alMomPower = 0
        alPreGapGainDB = 0
        alRiseCapDB = 99
        alEqShiftDB = 0
        alLoudDropOn = false
        alStartSettle()
        alLockedGainDB = 0
        alHotSec = 0
        autoLevelGainDB = 0
        autoLevelLUFS = -70
        hasAmbience = false
        mcSeenDiscrete = false
        discreteActive = false
        silentSurroundFrames = 0
        mcModeMix = 0
        ranUpmixLast = false
        ambTailFrames = 0
        resetSurroundBridge()
        bmPrevDiscrete = false
        bmHighPassedBlock = false
        for p in [pLL, pRR, cR, cI, eFast, eSlow, bandResLL, bandResLR, bandResRR,
                  bandRearLL, bandRearLR, bandRearRL, bandRearRR, bandAmbGain] {
            p.update(repeating: 0, count: RenderState.bandCount)
        }
        bandGL.update(repeating: 0, count: RenderState.bandCount * mv)
        bandGR.update(repeating: 0, count: RenderState.bandCount * mv)
        radarDirect.update(repeating: 0, count: RenderState.radarBins)
        radarAmbience = 0
        radarSub = 0
        for s in 0..<RenderState.maxSlots {
            curGain[s] = 0  // fade in
            curDelay[s] = targetDelay[s]
            slotPeak[s] = 0
        }
        masterCur = 0
        bufferCount = 0
        bufferSlot.update(repeating: -1, count: RenderState.maxBuffers)
    }

    // MARK: Control (UI thread)

    /// Enables or disables real-time ITU-R BS.1770-4 K-weighted LUFS song-to-song loudness normalization.
    func setAutoLevel(on: Bool, targetLUFS: Double = -16.0) {
        beginWrite(RenderState.hkAl)
        alPendingOn = on
        alPendingTargetLUFS = max(-24.0, min(-10.0, targetLUFS))
        endWrite(RenderState.hkAl)
    }

    /// RBJ peaking filter, one octave wide (Q 1.41), as in a classic graphic EQ.
    static func peakingCoefs(freq: Double, gainDB: Double, sampleRate: Double, q: Double = 1.41) -> [Double] {
        var c = [Double](repeating: 0, count: 5)
        c.withUnsafeMutableBufferPointer { peakingCoefs(freq: freq, gainDB: gainDB, sampleRate: sampleRate, q: q, into: $0.baseAddress!) }
        return c
    }

    /// Non-allocating RBJ peaking filter: writes [b0, b1, b2, a1, a2] into `c`.
    static func peakingCoefs(freq: Double, gainDB: Double, sampleRate: Double, q: Double = 1.41, into c: UnsafeMutablePointer<Double>) {
        let f = min(freq, sampleRate * 0.45)
        let A = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * f / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cs = cos(w0)
        let a0 = 1 + alpha / A
        c[0] = (1 + alpha * A) / a0
        c[1] = -2 * cs / a0
        c[2] = (1 - alpha * A) / a0
        c[3] = -2 * cs / a0
        c[4] = (1 - alpha / A) / a0
    }

    /// RBJ low- or high-shelf filter (Double precision): [b0, b1, b2, a1, a2].
    static func shelfCoefs(lowShelf: Bool, freq: Double, gainDB: Double, slope: Double = 0.7, sampleRate: Double) -> [Double] {
        var c = [Double](repeating: 0, count: 5)
        c.withUnsafeMutableBufferPointer {
            shelfCoefs(lowShelf: lowShelf, freq: freq, gainDB: gainDB, slope: slope, sampleRate: sampleRate, into: $0.baseAddress!)
        }
        return c
    }

    /// Non-allocating RBJ shelf (safe on the render thread): writes [b0, b1, b2, a1, a2] into `c`.
    static func shelfCoefs(lowShelf: Bool, freq: Double, gainDB: Double, slope: Double = 0.7, sampleRate: Double,
                           into c: UnsafeMutablePointer<Double>) {
        let f = min(freq, sampleRate * 0.45)
        let A = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * f / sampleRate
        let cs = cos(w0), sn = sin(w0)
        let alpha = sn / 2 * max(0.01, (A + 1 / A) * (1 / slope - 1) + 2).squareRoot()
        let sq = 2 * A.squareRoot() * alpha
        if lowShelf {
            let a0 = (A + 1) + (A - 1) * cs + sq
            c[0] = A * ((A + 1) - (A - 1) * cs + sq) / a0
            c[1] = 2 * A * ((A - 1) - (A + 1) * cs) / a0
            c[2] = A * ((A + 1) - (A - 1) * cs - sq) / a0
            c[3] = -2 * ((A - 1) + (A + 1) * cs) / a0
            c[4] = ((A + 1) + (A - 1) * cs - sq) / a0
        } else {
            let a0 = (A + 1) - (A - 1) * cs + sq
            c[0] = A * ((A + 1) + (A - 1) * cs + sq) / a0
            c[1] = -2 * A * ((A - 1) + (A + 1) * cs) / a0
            c[2] = A * ((A + 1) + (A - 1) * cs - sq) / a0
            c[3] = 2 * ((A - 1) - (A + 1) * cs) / a0
            c[4] = ((A + 1) - (A - 1) * cs - sq) / a0
        }
    }

    /// 2nd-order low- or high-pass biquad with arbitrary Q: [b0, b1, b2, a1, a2].
    static func biquadFilter(lowPass: Bool, freq: Double, q: Double, sampleRate: Double) -> [Double] {
        var c = [Double](repeating: 0, count: 5)
        c.withUnsafeMutableBufferPointer { biquadFilter(lowPass: lowPass, freq: freq, q: q, sampleRate: sampleRate, into: $0.baseAddress!) }
        return c
    }

    /// Non-allocating 2nd-order low/high-pass: writes [b0, b1, b2, a1, a2] into `c`.
    static func biquadFilter(lowPass: Bool, freq: Double, q: Double, sampleRate: Double, into c: UnsafeMutablePointer<Double>) {
        let w0 = 2 * Double.pi * min(freq, sampleRate * 0.45) / sampleRate
        let cs = cos(w0)
        let alpha = sin(w0) / (2 * q)
        let a0 = 1 + alpha
        let b0 = (lowPass ? (1 - cs) : (1 + cs)) / 2
        let b1 = lowPass ? (1 - cs) : -(1 + cs)
        c[0] = b0 / a0
        c[1] = b1 / a0
        c[2] = b0 / a0
        c[3] = -2 * cs / a0
        c[4] = (1 - alpha) / a0
    }

    /// Butterworth (Q 0.7071) low- or high-pass biquad: [b0, b1, b2, a1, a2].
    static func butterworth(lowPass: Bool, freq: Double, sampleRate: Double) -> [Double] {
        biquadFilter(lowPass: lowPass, freq: freq, q: 0.7071067811865476, sampleRate: sampleRate)
    }

    /// Non-allocating Butterworth (Q 0.7071) low/high-pass into `c`.
    static func butterworth(lowPass: Bool, freq: Double, sampleRate: Double, into c: UnsafeMutablePointer<Double>) {
        biquadFilter(lowPass: lowPass, freq: freq, q: 0.7071067811865476, sampleRate: sampleRate, into: c)
    }

    func setMasterEQ(_ eq: EQSettings, sampleRate rate: Double? = nil) {
        let sampleRate = rate ?? self.sampleRate
        beginWrite(RenderState.hkMeq)
        for b in 0..<RenderState.eqBandCount {
            let g = b < eq.gainsDB.count ? eq.gainsDB[b] : 0
            RenderState.peakingCoefs(freq: EQSettings.bands[b], gainDB: g, sampleRate: sampleRate, into: meqPending + b * 5)
            meqPendingBandOn[b] = abs(g) >= 0.05
        }
        meqPendingGain = Float(pow(10, eq.preampDB / 20))
        meqPendingOn = eq.on
        meqPendingLoudDB = eq.on ? RenderState.eqLoudnessDB(eq, sampleRate: sampleRate) : 0
        endWrite(RenderState.hkMeq)
    }

    /// |H(e^jw)|^2 of one biquad [b0, b1, b2, a1, a2] at `freq`.
    static func biquadPowerGain(_ c: UnsafePointer<Double>, freq: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * freq / sampleRate
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = c[0] + c[1] * c1 + c[2] * c2, ni = -(c[1] * s1 + c[2] * s2)
        let dr = 1 + c[3] * c1 + c[4] * c2, di = -(c[3] * s1 + c[4] * s2)
        return (nr * nr + ni * ni) / max(1e-30, dr * dr + di * di)
    }

    /// Loudness change (dB, K-weighted, pink spectrum 20 Hz-20 kHz) of a master-EQ setting incl. its preamp.
    /// Main thread only (allocates). Used to keep EQ on/off and preset switches level-matched.
    static func eqLoudnessDB(_ eq: EQSettings, sampleRate sr: Double) -> Double {
        var kS = [Double](repeating: 0, count: 5), kH = kS
        kS.withUnsafeMutableBufferPointer { shelfCoefs(lowShelf: false, freq: 1681.97445, gainDB: 4.0, slope: 1.0, sampleRate: sr, into: $0.baseAddress!) }
        kH.withUnsafeMutableBufferPointer { biquadFilter(lowPass: false, freq: 38.13547, q: 0.500327, sampleRate: sr, into: $0.baseAddress!) }
        var bands: [[Double]] = []
        for b in 0..<eqBandCount {
            let g = b < eq.gainsDB.count ? eq.gainsDB[b] : 0
            if abs(g) >= 0.05 { bands.append(peakingCoefs(freq: EQSettings.bands[b], gainDB: g, sampleRate: sr)) }
        }
        let pre = pow(10, eq.preampDB / 10)
        var num = 0.0, den = 0.0
        // 1/12-octave grid; equal weight per point = pink (equal power per octave).
        let points = 120
        for k in 0..<points {
            let f = 20 * pow(1000, Double(k) / Double(points - 1))
            if f >= sr * 0.45 { break }
            let kw = biquadPowerGain(kS, freq: f, sampleRate: sr) * biquadPowerGain(kH, freq: f, sampleRate: sr)
            var g = pre
            for c in bands { g *= biquadPowerGain(c, freq: f, sampleRate: sr) }
            num += kw * g
            den += kw
        }
        return 10 * log10(max(1e-12, num / max(1e-12, den)))
    }

    private func applyMasterEQ(_ x: UnsafeMutablePointer<Float>, _ n: Int, _ stateIndex: Int, _ g0: Float, _ g1: Float) {
        let invN = 1 / Float(n)
        for b in 0..<RenderState.eqBandCount where meqBandOn[b] {
            let c = meqCoef + b * 5
            let b0 = c[0], b1 = c[1], b2 = c[2], a1 = c[3], a2 = c[4]
            let z = meqState + (stateIndex * 10 + b) * 2
            var z1 = z[0], z2 = z[1]
            for i in 0..<n {
                let v = Double(x[i])
                let y = b0 * v + z1
                z1 = b1 * v - a1 * y + z2
                z2 = b2 * v - a2 * y
                x[i] = Float(y)
            }
            z[0] = z1; z[1] = z2
        }
        for i in 0..<n { x[i] *= g0 + (g1 - g0) * Float(i) * invN }
    }

    private func runMasterEQ(_ n: Int) {
        if let seq = readBegin(RenderState.hkMeq) {
            stageD.update(from: meqPending, count: 10 * 5)
            stageB.update(from: meqPendingBandOn, count: 10)
            let pOn = meqPendingOn, pGain = meqPendingGain, pLoud = meqPendingLoudDB
            if readValidate(RenderState.hkMeq, seq) {
                meqCoef.update(from: stageD, count: 10 * 5)
                meqBandOn.update(from: stageB, count: 10)
                if pOn && !meqOn {
                    meqState.update(repeating: 0, count: (RenderState.maxInputChannels + 2) * 10 * 2)
                    meqGainCur = pGain
                }
                meqOn = pOn
                meqGain = pGain
                // Hand the EQ's loudness change to the leveler as an exact offset (no-op when it is off).
                let eff = pOn ? pLoud : 0
                alEqShiftDB += eff - meqLoudDB
                meqLoudDB = eff
            }
        }
        if meqOn {
            let g0 = meqGainCur, g1 = meqGain
            switch source {
            case .tap, .file:
                applyMasterEQ(scratchL, n, 0, g0, g1)
                applyMasterEQ(scratchR, n, 1, g0, g1)
            case .multichannel:
                let maxF = RenderState.maxFrames
                for j in 0..<max(2, min(chCount, RenderState.maxInputChannels)) {
                    applyMasterEQ(mcIn + j * maxF, n, 2 + j, g0, g1)
                }
                scratchL.update(from: mcIn, count: n)
                scratchR.update(from: mcIn + maxF, count: n)
            case .noise, .orbit, .silence, .channelWalk:
                break   // test sounds stay neutral
            }
            meqGainCur = g1
        }
    }

    /// ISO 226 dynamic loudness compensation (low-shelf 100 Hz + high-shelf 6 kHz scaled by volume attenuation).
    private func runDynEQ(_ n: Int) {
        let eligible = dynEQ && (source == .tap || source == .file || source == .multichannel)
        if !eligible {
            dynWasOn = false
            return
        }
        if !dynWasOn {
            dynState.update(repeating: 0, count: (RenderState.maxInputChannels + 2) * 4)
            dynCurAttDB = 0
            dynWasOn = true
        }
        let targetAtt = min(30.0, max(0.0, -20.0 * log10(Double(max(masterTarget, 1e-4)))))
        dynCurAttDB += 0.18 * (targetAtt - dynCurAttDB)
        guard dynCurAttDB > 0.4 else { return }

        let lowDB = min(9.0, 0.30 * dynCurAttDB)
        let highDB = min(3.5, 0.12 * dynCurAttDB)
        // Non-allocating coefficient design straight into the preallocated buffer (render thread).
        RenderState.shelfCoefs(lowShelf: true, freq: 100, gainDB: lowDB, slope: 0.7, sampleRate: rtRate, into: dynCoef)
        RenderState.shelfCoefs(lowShelf: false, freq: 6000, gainDB: highDB, slope: 0.7, sampleRate: rtRate, into: dynCoef + 5)

        func filterChannel(_ x: UnsafeMutablePointer<Float>, _ idx: Int) {
            let z = dynState + idx * 4
            let cL = dynCoef, cH = dynCoef + 5
            var z1 = z[0], z2 = z[1], z3 = z[2], z4 = z[3]
            let b0 = cL[0], b1 = cL[1], b2 = cL[2], a1 = cL[3], a2 = cL[4]
            let d0 = cH[0], d1 = cH[1], d2 = cH[2], e1 = cH[3], e2 = cH[4]
            for i in 0..<n {
                let v = Double(x[i])
                let y1 = b0 * v + z1
                z1 = b1 * v - a1 * y1 + z2
                z2 = b2 * v - a2 * y1
                let y2 = d0 * y1 + z3
                z3 = d1 * y1 - e1 * y2 + z4
                z4 = d2 * y1 - e2 * y2
                x[i] = Float(y2)
            }
            z[0] = z1; z[1] = z2; z[2] = z3; z[3] = z4
        }

        if source == .multichannel {
            let maxF = RenderState.maxFrames
            for j in 0..<max(2, min(chCount, RenderState.maxInputChannels)) {
                filterChannel(mcIn + j * maxF, 2 + j)
            }
            scratchL.update(from: mcIn, count: n)
            scratchR.update(from: mcIn + maxF, count: n)
        } else {
            filterChannel(scratchL, 0)
            filterChannel(scratchR, 1)
        }
    }

    /// Route deep bass to `slot` only (crossover at `crossoverHz`), or turn bass management off.
    /// `steep`: true = Linkwitz-Riley 8th-order (48 dB/oct), false = LR4 (24 dB/oct).
    /// `virtualBass`: MaxxBass missing-fundamental harmonic blend routed strictly to FRONT speakers (0...1).
    /// `keepFrontBass`: Sub Assist (LFE+Main) — keep full-range front bass (with 42 Hz subsonic protection) while boosting deep sub-bass on `slot`.
    func setBassManagement(on: Bool, slot: Int, crossoverHz: Double, levelDB: Double, subOnly: Bool = false,
                           steep: Bool = true, virtualBass: Double = 0.35, keepFrontBass: Bool = true,
                           protection: BassProtection = .strong, polarity: Float = 1, phaseDelayMs: Double = 0,
                           subsonicHz: Double = 42, ceilingDB: Double? = nil,
                           sampleRate rate: Double? = nil) {
        let sr = rate ?? sampleRate
        let q1 = 0.5411961001461970  // 1 / (2 * cos(pi/8))  -- 4th-order Butterworth section 1
        let q2 = 1.3065629648763766  // 1 / (2 * cos(3pi/8)) -- 4th-order Butterworth section 2
        let useSteep = steep && crossoverHz >= 65
        let lpA = RenderState.biquadFilter(lowPass: true, freq: crossoverHz, q: useSteep ? q1 : 0.7071067811865476, sampleRate: sr)
        let lpB = RenderState.biquadFilter(lowPass: true, freq: crossoverHz, q: q2, sampleRate: sr)
        let hpA = RenderState.biquadFilter(lowPass: false, freq: crossoverHz, q: useSteep ? q1 : 0.7071067811865476, sampleRate: sr)
        let hpB = RenderState.biquadFilter(lowPass: false, freq: crossoverHz, q: q2, sampleRate: sr)
        // 4th-order Butterworth (24 dB/oct) subsonic protection (matched on both lowRing & mains).
        let subHz = max(30.0, min(85.0, subsonicHz.isFinite ? subsonicHz : 42.0))
        let subA = RenderState.biquadFilter(lowPass: false, freq: subHz, q: q1, sampleRate: sr)
        let subB = RenderState.biquadFilter(lowPass: false, freq: subHz, q: q2, sampleRate: sr)
        // Independent 120 Hz LR4 LPF for discrete LFE so LFE keeps full 42–120 Hz cinema punch even at 80 Hz main xover.
        let lfeLP = RenderState.butterworth(lowPass: true, freq: 120, sampleRate: sr)
        // Sub assist front subsonic: 55 Hz BW2 keeps the small front speakers from spending headroom on
        // 30-50 Hz they can't play (the bass speaker still gets the full lane down to its subsonic protection).
        let frontSub = RenderState.butterworth(lowPass: false, freq: 55, sampleRate: sr)
        beginWrite(RenderState.hkBm)
        for k in 0..<5 {
            bmPending[k] = lpA[k]
            bmPending[5 + k] = lpB[k]
            bmPending[10 + k] = hpA[k]
            bmPending[15 + k] = hpB[k]
            bmPending[20 + k] = subA[k]
            bmPending[25 + k] = subB[k]
            bmPending[30 + k] = lfeLP[k]
            bmPending[35 + k] = frontSub[k]
        }
        bmPendingXo = crossoverHz
        bmPendingSubHz = subHz
        bmPendingOn = on && slot >= 0 && slot < RenderState.maxSlots
        bmPendingSlot = Int32(bmPendingOn ? slot : -1)
        bmPendingLevel = Float(pow(10, levelDB / 20))
        bmPendingSubOnly = bmPendingOn && subOnly
        bmPendingSteep = useSteep
        bmPendingKeepFront = keepFrontBass
        bmPendingVB = Float(max(0, min(1, virtualBass)))
        bmPendingProtection = switch protection {
        case .off: 0
        case .gentle: 1
        case .strong: 2
        }
        bmPendingPolarity = polarity < 0 ? -1 : 1
        let clampedPhaseMs = max(-8.0, min(8.0, phaseDelayMs))
        let maxSafePhase = Int32(max(0, RenderState.processingLatency - 128))
        let rawPhaseFrames = Int32((clampedPhaseMs / 1000.0 * sr).rounded())
        bmPendingPhaseDelayFrames = max(-maxSafePhase, min(maxSafePhase, rawPhaseFrames))
        if let db = ceilingDB, db.isFinite {
            bmPendingCeilingLin = Float(pow(10.0, max(-36.0, min(-0.5, db)) / 20.0))
        } else {
            bmPendingCeilingLin = 0
        }
        endWrite(RenderState.hkBm)
    }

    @inline(__always)
    private func biquad(_ x: Double, _ c: UnsafeMutablePointer<Double>, _ z: UnsafeMutablePointer<Double>) -> Double {
        let y = c[0] * x + z[0]
        z[0] = c[1] * x - c[3] * y + z[1]
        z[1] = c[2] * x - c[4] * y
        return y
    }

    /// Two cascaded identical biquads (= one LR4 half). `z` holds 4 state values.
    @inline(__always)
    private func lr4(_ x: Double, _ c: UnsafeMutablePointer<Double>, _ z: UnsafeMutablePointer<Double>) -> Double {
        let y1 = biquad(x, c, z)
        return biquad(y1, c, z + 2)
    }

    /// Two cascaded distinct biquads (= one 4th-order Butterworth filter, Q1 then Q2). `z` holds 4 state values.
    @inline(__always)
    private func bw4(_ x: Double, _ cA: UnsafeMutablePointer<Double>, _ cB: UnsafeMutablePointer<Double>,
                     _ z: UnsafeMutablePointer<Double>) -> Double {
        let y1 = biquad(x, cA, z)
        return biquad(y1, cB, z + 2)
    }

    /// Four cascaded biquads (= one LR8 half: BW4 -> BW4, 48 dB/oct). `z` holds 8 state values.
    @inline(__always)
    private func lr8(_ x: Double, _ cA: UnsafeMutablePointer<Double>, _ cB: UnsafeMutablePointer<Double>,
                     _ z: UnsafeMutablePointer<Double>) -> Double {
        let y1 = bw4(x, cA, cB, z)
        return bw4(y1, cA, cB, z + 4)
    }

    /// Splits the source: high-passes every channel in place (with matched 42 Hz subsonic phase),
    /// writes compressed deep mono bass to `lowRing`, and writes MaxxBass harmonics to front-only `vbRing`.
    private func runBassManagement(_ n: Int, discrete: Bool, zeroLatency: Bool, _ m0: Float, _ mt: Float) {
        if let seq = readBegin(RenderState.hkBm) {
            stageD.update(from: bmPending, count: RenderState.bmCoefCount)
            let pOn = bmPendingOn, pSlot = bmPendingSlot, pLevel = bmPendingLevel, pSub = bmPendingSubOnly
            let pSteep = bmPendingSteep, pKeep = bmPendingKeepFront, pVB = bmPendingVB, pXo = bmPendingXo
            let pProt = bmPendingProtection, pPol = bmPendingPolarity, pPhase = bmPendingPhaseDelayFrames
            let pCeil = bmPendingCeilingLin, pSubHz = bmPendingSubHz
            if readValidate(RenderState.hkBm, seq) {
                adoptBassManagement(pOn, pSlot, pLevel, pSub, pSteep, pKeep, pVB, pProt, pPol, pPhase, pCeil)
                bmXo = pXo
                bmSubsonicHz = pSubHz
            }
        }
        runBassManagementBody(n, discrete: discrete, zeroLatency: zeroLatency, m0, mt)
    }

    /// Render thread: commits a validated bass-management handoff from `stageD` + scalars.
    private func adoptBassManagement(_ pOn: Bool, _ pSlot: Int32, _ pLevel: Float, _ pSub: Bool,
                                     _ pSteep: Bool, _ pKeep: Bool, _ pVB: Float, _ pProt: Int32,
                                     _ pPol: Float, _ pPhase: Int32, _ pCeil: Float) {
        do {
            bmCoef.update(from: stageD, count: RenderState.bmCoefCount)
            if (pOn && !bmOn) || (pSteep != bmSteep) || (pKeep != bmKeepFront) {
                bmHPState.update(repeating: 0, count: (RenderState.maxInputChannels + 2) * 8)
                bmAPLPState.update(repeating: 0, count: (RenderState.maxInputChannels + 2) * 8)
                bmLaneState.update(repeating: 0, count: RenderState.maxToneBands * 2)
                bmMainSubState.update(repeating: 0, count: (RenderState.maxInputChannels + 2) * 4)
                bmLPState.update(repeating: 0, count: 8)
                bmSubState.update(repeating: 0, count: 4)
                bmLFELPState.update(repeating: 0, count: 4)
                vbState.update(repeating: 0, count: 14)
                vbEnv = 0
                bmCompEnv = 0; bmSlowEnv = 0; bmHoldRem = 0; bmExcLP = 0
                if pOn && !bmOn {
                    bmLevelCur = pLevel
                    bmPolarityCur = pPol
                    bmPhaseDelayCur = pPhase
                }
            }
            bmOn = pOn
            bassSlot = pSlot
            bmLevel = pLevel
            bmSubOnly = pSub
            bmSteep = pSteep
            bmKeepFront = pKeep
            bmVirtualBass = pVB
            bmProtection = pProt
            bmPolarity = pPol
            bmPhaseDelayFrames = pPhase
            bmCeilingLin = pCeil
        }
    }

    /// Moves the per-channel bass-management filter states (`w` values per slot) between the stereo slots
    /// (0/1) and discrete channels 0/1 (slots 2/3); other discrete channels start from zero.
    private func handOverBMState(_ st: UnsafeMutablePointer<Double>, _ w: Int, toDiscrete: Bool) {
        let slots = RenderState.maxInputChannels + 2
        if toDiscrete {
            (st + 2 * w).update(from: st, count: 2 * w)
            (st + 4 * w).update(repeating: 0, count: (slots - 4) * w)
        } else {
            st.update(from: st + 2 * w, count: 2 * w)
        }
    }

    private func runBassManagementBody(_ n: Int, discrete: Bool, zeroLatency: Bool, _ m0: Float, _ mt: Float) {
        let base = inCount - (zeroLatency ? Int64(N) : 0)
        let active = bmOn && (source == .tap || source == .file || source == .multichannel || source == .channelWalk)
        bmHighPassedBlock = active && discrete && !bmKeepFront
        if active && discrete != bmPrevDiscrete {
            // Discrete <-> stereo branch switch (mode crossfade): hand the L/R filter states over
            // (stereo uses slots 0/1, discrete channel j uses slot 2 + j) so the crossover doesn't click,
            // and start the other discrete channels clean.
            handOverBMState(bmHPState, 8, toDiscrete: discrete)
            handOverBMState(bmAPLPState, 8, toDiscrete: discrete)
            handOverBMState(bmMainSubState, 4, toDiscrete: discrete)
        }
        bmPrevDiscrete = discrete
        guard active else {
            for i in 0..<n {
                let idx = Int(base + Int64(i)) & mask
                lowRing[idx] = 0
                vbRing[idx] = 0
            }
            radarSub *= 0.85
            return
        }
        let lpA = bmCoef, lpB = bmCoef + 5
        let hpA = bmCoef + 10, hpB = bmCoef + 15
        let subA = bmCoef + 20, subB = bmCoef + 25
        let lfeLPC = bmCoef + 30
        let frontSubC = bmCoef + 35
        let steep = bmSteep
        let keepFront = bmKeepFront
        let invN = 1 / Float(n)
        let lvl = bmLevel
        let vbGain = bmVirtualBass
        let doVB = vbGain > 0.001 && source != .channelWalk
        let maxF = RenderState.maxFrames

        let paramSmooth = Float(1.0 - exp(-1.0 / (0.010 * rtRate)))
        // MaxxBass envelope constants (5 ms atk / 80 ms rel).
        let vbAtk = 1.0 - exp(-1.0 / (0.005 * rtRate))
        let vbRel = 1.0 - exp(-1.0 / (0.080 * rtRate))

        // Bass-speaker room EQ on the lane: that speaker's CUT bands below crossover x 1.3 (never boosts).
        // Uses the tone filters the slot adopted last block; a band's lane state is cleared on reassignment.
        var nLane = 0
        let bs = Int(bassSlot)
        if bs >= 0 && bs < RenderState.maxSlots && toneOn[bs] {
            let tb = RenderState.maxToneBands
            let fMax = bmXo * 1.3
            for b in 0..<min(tb, Int(toneCount[bs])) {
                let f = toneFreq[bs * tb + b]
                if f > 0 && f < fMax && toneGain[bs * tb + b] <= -0.05 {
                    if bmLaneFreq[b] != f {
                        bmLaneState[b * 2] = 0; bmLaneState[b * 2 + 1] = 0
                        bmLaneFreq[b] = f
                    }
                    bmLaneIdx[nLane] = Int32(b)
                    nLane += 1
                }
            }
        }
        for b in 0..<RenderState.maxToneBands {
            var used = false
            for k in 0..<nLane where Int(bmLaneIdx[k]) == b { used = true }
            if !used && bmLaneFreq[b] != 0 {
                bmLaneFreq[b] = 0
                bmLaneState[b * 2] = 0; bmLaneState[b * 2 + 1] = 0
            }
        }
        let laneCoef = toneCoef + max(0, bs) * RenderState.maxToneBands * 5

        @inline(__always)
        func stepLowAndVB(_ mainSum: Double, _ lfeRaw: Double, _ g: Float, _ idx: Int) {
            let mainLow = steep ? lr8(mainSum, lpA, lpB, bmLPState) : lr4(mainSum, lpA, bmLPState)
            // Always run the LFE low-pass (even on exact zeros) so its state keeps ringing out correctly.
            let lfeLow = lr4(lfeRaw, lfeLPC, bmLFELPState)
            var subProt = bw4(mainLow + lfeLow, subA, subB, bmSubState)
            // Room-mode cuts for the bass speaker, before the excursion compressor so it sees the corrected level.
            for k in 0..<nLane {
                let b = Int(bmLaneIdx[k])
                subProt = biquad(subProt, laneCoef + b * 5, bmLaneState + b * 2)
            }
            bmLevelCur += paramSmooth * (lvl - bmLevelCur)
            bmPolarityCur += paramSmooth * (bmPolarity - bmPolarityCur)
            let lowOut = Float(subProt) * bmLevelCur * g
            lowRing[idx] = lowOut * bmPolarityCur

            // MaxxBass missing-fundamental generator (30–65 Hz -> 2nd + 3rd harmonics -> 65–160 Hz).
            // Chebyshev polynomials on the envelope-normalised signal give exact harmonics of a sine:
            // T2 = 2u^2 - 1 (2f), T3 = 4u^3 - 3u (3f). The 3rd matters most: small speakers play 3f far better.
            if doVB {
                let vbIn = mainSum + lfeRaw * 0.5
                let sub30 = biquad(vbIn, vbCoef, vbState)
                let subBP = lr4(sub30, vbCoef + 5, vbState + 2)
                let aSub = abs(subBP)
                vbEnv += (aSub > vbEnv ? vbAtk : vbRel) * (aSub - vbEnv)
                let norm = max(vbEnv, 1e-4)
                let u = max(-1.0, min(1.0, subBP / norm))
                let harm2 = (2 * u * u - 1) * norm
                let harm3 = (4 * u * u - 3) * u * norm
                let rawH = 0.5 * harm2 + 0.5 * harm3
                let shapedHP = lr4(rawH, vbCoef + 10, vbState + 6)
                let shapedBP = lr4(shapedHP, vbCoef + 15, vbState + 10)
                let vbRaw = Float(shapedBP) * RenderState.vbOutputGain * vbGain * g
                vbRing[idx] = vbRaw / (1.0 + 2.5 * abs(vbRaw))
            } else {
                vbRing[idx] = 0
            }
        }

        if discrete {
            let lfeKind = ChannelKind.lfe.rawValue, unusedKind = ChannelKind.unused.rawValue
            let countC = min(chCount, RenderState.maxInputChannels)
            // Bass-lane weights, matched to the stereo path ((L + R) x 0.7071): every main channel at 0.7071,
            // so identical mono bass in L and R gives exactly the stereo lane level, and a front centre at 1.0
            // (= its -3 dB phantom in L and R: 2 x 0.7071 x 0.7071). Reference for the LFE: ONE main channel's
            // in-band bass reaches the lane at 0.7071, and the LFE plays +10 dB over that (Dolby / SMPTE
            // in-band gain): 0.7071 x 3.1623 = 2.236.
            let mainW = 0.7071067811865476
            let lfeW = 0.7071067811865476 * 3.1622776601683795
            let ovhKind = ChannelKind.overhead.rawValue
            for i in 0..<n {
                var mainSum = 0.0
                var lfeRaw = 0.0
                for j in 0..<countC where chKind[j] != unusedKind {
                    let p = mcIn + j * maxF + i
                    if chKind[j] == lfeKind {
                        lfeRaw += Double(p.pointee * chGain[j]) * lfeW
                        p.pointee = 0
                    } else {
                        let w = (chKind[j] != ovhKind && abs(chAzimuth[j]) < 5) ? 1.0 : mainW
                        mainSum += Double(p.pointee * chGain[j]) * w
                        if keepFront {
                            // Sub Assist: full-range mains through the crossover all-pass (phase-coherent with the
                            // bass lane) and a 55 Hz BW2 subsonic.
                            let x = Double(p.pointee)
                            let ap = steep
                                ? lr8(x, lpA, lpB, bmAPLPState + (2 + j) * 8) + lr8(x, hpA, hpB, bmHPState + (2 + j) * 8)
                                : lr4(x, lpA, bmAPLPState + (2 + j) * 8) + lr4(x, hpA, bmHPState + (2 + j) * 8)
                            p.pointee = Float(biquad(ap, frontSubC, bmMainSubState + (2 + j) * 4))
                        } else {
                            let xHP = steep
                                ? lr8(Double(p.pointee), hpA, hpB, bmHPState + (2 + j) * 8)
                                : lr4(Double(p.pointee), hpA, bmHPState + (2 + j) * 8)
                            // Matched 42 Hz BW4 on mains guarantees 0° crossover phase alignment with lowRing.
                            p.pointee = Float(bw4(xHP, subA, subB, bmMainSubState + (2 + j) * 4))
                        }
                    }
                }
                let g = m0 + (mt - m0) * Float(i) * invN
                stepLowAndVB(mainSum, lfeRaw, g, Int(base + Int64(i)) & mask)
            }
            scratchL.update(from: mcIn, count: n)
            scratchR.update(from: mcIn + maxF, count: n)
        } else {
            for i in 0..<n {
                let l = Double(scratchL[i]), r = Double(scratchR[i])
                let mainSum = (l + r) * 0.7071067811865476
                if keepFront {
                    // Sub Assist: crossover all-pass (LP + HP of the same LR filter) keeps the front in phase with
                    // the bass lane around the crossover; 55 Hz BW2 subsonic instead of the lane's 42 Hz BW4.
                    let lAP = steep ? lr8(l, lpA, lpB, bmAPLPState) + lr8(l, hpA, hpB, bmHPState)
                                    : lr4(l, lpA, bmAPLPState) + lr4(l, hpA, bmHPState)
                    let rAP = steep ? lr8(r, lpA, lpB, bmAPLPState + 8) + lr8(r, hpA, hpB, bmHPState + 8)
                                    : lr4(r, lpA, bmAPLPState + 8) + lr4(r, hpA, bmHPState + 8)
                    scratchL[i] = Float(biquad(lAP, frontSubC, bmMainSubState))
                    scratchR[i] = Float(biquad(rAP, frontSubC, bmMainSubState + 4))
                } else {
                    let lHP = steep ? lr8(l, hpA, hpB, bmHPState) : lr4(l, hpA, bmHPState)
                    let rHP = steep ? lr8(r, hpA, hpB, bmHPState + 8) : lr4(r, hpA, bmHPState + 8)
                    scratchL[i] = Float(bw4(lHP, subA, subB, bmMainSubState))
                    scratchR[i] = Float(bw4(rHP, subA, subB, bmMainSubState + 4))
                }
                let g = m0 + (mt - m0) * Float(i) * invN
                stepLowAndVB(mainSum, 0, g, Int(base + Int64(i)) & mask)
            }
        }
    }

    /// Tone-matching EQ for one speaker: gains (dB) for `ToneMatch.eqBands` (9 bands), or nil to turn it off.
    func setTone(slot s: Int, gainsDB: [Double]?, sampleRate rate: Double? = nil) {
        guard s < RenderState.maxSlots else { return }
        let sr = rate ?? sampleRate
        let g = gainsDB ?? []
        var coefs: [[Double]] = []
        for b in 0..<RenderState.toneBands {
            coefs.append(ToneMatch.peaking(freq: ToneMatch.eqBands[b], gainDB: b < g.count ? g[b] : 0, sampleRate: sr))
        }
        beginWrite(RenderState.hkTone + s)
        for b in 0..<RenderState.maxToneBands {
            let i = s * RenderState.maxToneBands + b
            if b < coefs.count {
                for k in 0..<5 { tonePending[i * 5 + k] = coefs[b][k] }
                tonePendingFreq[i] = ToneMatch.eqBands[b]
                tonePendingGain[i] = b < g.count ? g[b] : 0
            } else {
                tonePendingFreq[i] = 0
                tonePendingGain[i] = 0
            }
        }
        tonePendingCount[s] = Int32(RenderState.toneBands)
        tonePendingOn[s] = g.contains { abs($0) >= 0.05 }
        endWrite(RenderState.hkTone + s)
    }

    /// Parametric Tone EQ for one speaker: up to 10 arbitrary (freq, q, gainDB) peaking biquads.
    func setToneFilters(slot s: Int, bands: [(freq: Double, q: Double, gainDB: Double)], sampleRate rate: Double? = nil) {
        guard s < RenderState.maxSlots else { return }
        let sr = rate ?? sampleRate
        let active = Array(bands.filter { abs($0.gainDB) >= 0.05 }.prefix(RenderState.maxToneBands))
        beginWrite(RenderState.hkTone + s)
        for b in 0..<RenderState.maxToneBands {
            let i = s * RenderState.maxToneBands + b
            if b < active.count {
                let band = active[b]
                RenderState.peakingCoefs(freq: band.freq, gainDB: band.gainDB, sampleRate: sr,
                                         q: max(0.3, min(12.0, band.q)), into: tonePending + i * 5)
                tonePendingFreq[i] = band.freq
                tonePendingGain[i] = band.gainDB
            } else {
                tonePendingFreq[i] = 0
                tonePendingGain[i] = 0
            }
        }
        tonePendingCount[s] = Int32(active.count)
        tonePendingOn[s] = !active.isEmpty
        endWrite(RenderState.hkTone + s)
    }

    func setBass(slot s: Int, db: Double) {
        guard s < RenderState.maxSlots else { return }
        if abs(db) < 0.05 {
            beginWrite(RenderState.hkEq + s)
            eqPendingOn[s] = false
            endWrite(RenderState.hkEq + s)
            return
        }
        let A = pow(10, db / 40)
        // 250 Hz corner: reaches the 150-350 Hz "boom/boxiness" of small speakers, not just deep bass.
        let w0 = 2 * Double.pi * 250 / sampleRate
        beginWrite(RenderState.hkEq + s)
        let cs = cos(w0), sn = sin(w0)
        let alpha = sn / 2 * 2.0.squareRoot()          // shelf slope S = 1
        let sq = 2 * A.squareRoot() * alpha
        let a0 = (A + 1) + (A - 1) * cs + sq
        let c = eqPending + s * 5
        c[0] = Float(A * ((A + 1) - (A - 1) * cs + sq) / a0)
        c[1] = Float(2 * A * ((A - 1) - (A + 1) * cs) / a0)
        c[2] = Float(A * ((A + 1) - (A - 1) * cs - sq) / a0)
        c[3] = Float(-2 * ((A - 1) + (A + 1) * cs) / a0)
        c[4] = Float(((A + 1) + (A - 1) * cs - sq) / a0)
        eqPendingOn[s] = true
        endWrite(RenderState.hkEq + s)
    }

    /// Lock-free triple-buffer layout publication (UI thread).
    func setLayout(_ slots: [SlotLayout], settings: UpmixSettings) {
        let idx = Int(layoutStagingIdx)
        layoutPool[idx].build(slots: slots, settings: settings, sampleRate: sampleRate)
        let newState = Int32(4) | layoutStagingIdx
        while true {
            let old = layoutReadyState.pointee
            if OSAtomicCompareAndSwap32Barrier(old, newState, layoutReadyState) {
                layoutStagingIdx = old & 3
                break
            }
        }
        stereoMode = settings.mode == .stereo
        stageWidth = Float(settings.stageWidth)
        rearSteering = Float(settings.rearSteering)
    }

    var currentLayout: UpmixLayout { layoutPool[Int(layoutActiveIdx)] }

    func setFile(left: [Float], right: [Float]) {
        let n = min(left.count, right.count)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: max(n, 1))
        let r = UnsafeMutablePointer<Float>.allocate(capacity: max(n, 1))
        left.withUnsafeBufferPointer { l.initialize(from: $0.baseAddress!, count: n) }
        right.withUnsafeBufferPointer { r.initialize(from: $0.baseAddress!, count: n) }
        os_unfair_lock_lock(fileLock)
        let oldL = fileL, oldR = fileR
        fileL = l; fileR = r; fileLen = n; filePos = 0
        os_unfair_lock_unlock(fileLock)
        oldL?.deallocate(); oldR?.deallocate()
    }

    var fileProgress: Double { fileLen > 0 ? Double(filePos) / Double(fileLen) : 0 }

    func startCalibration(slotOrder: [Int], plan: CalibrationPlan, leadFrames: Int, slotGainDB: [Int: Double] = [:]) {
        let c = Chirp.forPlan(plan, sampleRate: sampleRate)
        let p = UnsafeMutablePointer<Float>.allocate(capacity: c.count)
        c.withUnsafeBufferPointer { p.initialize(from: $0.baseAddress!, count: c.count) }
        calibActive = false
        let old = chirp
        chirp = p
        chirpLen = c.count
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { old.deallocate() }
        calibOrder.update(repeating: -1, count: RenderState.maxSlots)
        for (pos, slot) in slotOrder.enumerated() where slot < RenderState.maxSlots { calibOrder[slot] = Int32(pos) }
        calibSlotGain.update(repeating: 1, count: RenderState.maxSlots)
        for (slot, db) in slotGainDB where slot >= 0 && slot < RenderState.maxSlots {
            let clamped = max(CalibrationAnalyzer.maxCalibrationPreAttenDB, min(0.0, db.isFinite ? db : 0.0))
            calibSlotGain[slot] = Float(pow(10.0, clamped / 20.0))
        }
        calibCount = slotOrder.count
        calibReps = plan.reps
        calibSpacing = Int(plan.spacing * sampleRate)
        calibUseDelays = plan.useCurrentDelays
        calibStart = frameCounter + Int64(leadFrames)
        let maxDelay: Int64 = plan.useCurrentDelays
            ? (slotOrder.filter { $0 < RenderState.maxSlots }.map { Int64(targetDelay[$0]) }.max() ?? 0)
            : 0
        calibEnd = calibStart + Int64(calibCount * calibReps * calibSpacing) + Int64(chirpLen) + maxDelay
        let oldSweep = sweep
        if let d = plan.sweepDuration, !plan.useCurrentDelays {
            let sw = Chirp.sweepForPlan(plan, sampleRate: sampleRate, duration: d)
            let q = UnsafeMutablePointer<Float>.allocate(capacity: sw.count)
            sw.withUnsafeBufferPointer { q.initialize(from: $0.baseAddress!, count: sw.count) }
            sweep = q
            sweepLen = sw.count
            sweepBase = calibCount * calibReps * calibSpacing
            sweepStride = Int(((d + CalibrationPlan.sweepGap) * sampleRate).rounded())
            calibEnd = max(calibEnd, calibStart + Int64(sweepBase + calibCount * sweepStride))
        } else {
            sweepLen = 0
        }
        if oldSweep != sweep { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { oldSweep.deallocate() } }
        OSMemoryBarrier()
        calibActive = true
    }

    func cancelCalibration() { calibActive = false }

    // MARK: ITU-R BS.1770-4 Auto-Leveler

    /// Real-time K-weighted LUFS song-to-song loudness normalization.
    /// Runs strictly on music/movie content (never calibration sweeps or test signals) and applies
    /// the exact same scalar gain to every active channel so stereo/surround balance is 100% preserved.
    /// `multichannel`: measure loudness over the discrete channels (true) or over scratchL/R (false).
    /// Whenever the source lives in `mcIn` (multichannel / channel walk) the gain is applied to `mcIn` too,
    /// because the master EQ / DynEQ / bass management re-derive scratchL/R from `mcIn` afterwards.
    private func applyAutoLevel(n: Int, multichannel: Bool) {
        if let seq = readBegin(RenderState.hkAl) {
            let pOn = alPendingOn, pTarget = alPendingTargetLUFS
            if readValidate(RenderState.hkAl, seq) { adoptAutoLevel(pOn, pTarget) }
        }
        let levelMC = source == .multichannel || source == .channelWalk
        applyAutoLevelBody(n: n, multichannel: multichannel, levelMC: levelMC)
    }

    @inline(__always) private func alStartSettle() {
        alSettling = true
        alSettleT = 0
        alSettlePow = 0
        alSettleN = 0
        alSettleAnchor = -70
    }

    private func adoptAutoLevel(_ pOn: Bool, _ pTarget: Double) {
        do {
            if pOn && !alOn {
                alS1State.update(repeating: 0, count: RenderState.maxInputChannels * 2)
                alS2State.update(repeating: 0, count: RenderState.maxInputChannels * 2)
                alPower = 0
                alLoudLUFS = -70.0
                alGainDB = 0
                alSilenceSec = 0
                alFastLockSec = 0
                alJumpSec = 0
                alUpGatedSec = 0
                        alMomPower = 0
                alPreGapGainDB = 0
                alRiseCapDB = 99
                alEqShiftDB = 0
                alLoudDropOn = false
                alStartSettle()
                alLockedGainDB = 0
                alHotSec = 0
            }
            alOn = pOn
            alTargetLUFS = pTarget
        }
    }

    private func applyAutoLevelBody(n: Int, multichannel: Bool, levelMC: Bool) {
        let eligible = alOn && !calibActive && identifySlot < 0
            && source != .noise && source != .orbit && source != .channelWalk && source != .silence

        guard eligible else {
            if !alOn {
                autoLevelGainDB = 0
                alGainDB = 0
                alEqShiftDB = 0
                if abs(alGainCur - 1.0) > 1e-5 {
                    let g0 = alGainCur, g1: Float = 1.0
                    let invN = 1 / Float(n)
                    for i in 0..<n {
                        let g = g0 + (g1 - g0) * Float(i) * invN
                        scratchL[i] *= g
                        scratchR[i] *= g
                        rawL[i] *= g
                        rawR[i] *= g
                    }
                    if levelMC {
                        let maxF = RenderState.maxFrames
                        let cnt = max(2, min(chCount, RenderState.maxInputChannels))
                        for j in 0..<cnt {
                            let p = mcIn + j * maxF
                            for i in 0..<n { p[i] *= g0 + (g1 - g0) * Float(i) * invN }
                        }
                    }
                    alGainCur = 1.0
                }
            }
            return
        }

        let s1 = alS1Coef, s2 = alS2Coef
        var blockSumSq: Double = 0
        if multichannel {
            let maxF = RenderState.maxFrames
            let cnt = min(chCount, RenderState.maxInputChannels)
            let lfeKind = ChannelKind.lfe.rawValue, unusedKind = ChannelKind.unused.rawValue
            for j in 0..<cnt where chKind[j] != unusedKind && chKind[j] != lfeKind {
                let p = mcIn + j * maxF
                let z1 = alS1State + j * 2
                let z2 = alS2State + j * 2
                let az = abs(chAzimuth[j])
                // ITU-R BS.1770-4 channel weights: 1.41 for ear-level channels at 60°-120° (5.1 Ls/Rs at ±110°,
                // 7.1 Lss/Rss at ±90°), 1.0 for the rest (fronts, back surrounds at ±135°-150°, heights).
                let weight: Double = (chKind[j] == ChannelKind.speaker.rawValue && az >= 60 && az <= 120) ? 1.41 : 1.0
                var chSum = 0.0
                for i in 0..<n {
                    let x = Double(p[i].isFinite ? p[i] : 0)
                    let y = biquad(biquad(x, s1, z1), s2, z2)
                    chSum += y * y
                }
                blockSumSq += weight * chSum
            }
        } else {
            let z1L = alS1State, z2L = alS2State
            let z1R = alS1State + 2, z2R = alS2State + 2
            for i in 0..<n {
                let xL = Double(scratchL[i].isFinite ? scratchL[i] : 0)
                let xR = Double(scratchR[i].isFinite ? scratchR[i] : 0)
                let kL = biquad(biquad(xL, s1, z1L), s2, z2L)
                let kR = biquad(biquad(xR, s1, z1R), s2, z2R)
                blockSumSq += kL * kL + kR * kR
            }
        }

        let instPower = blockSumSq / Double(n)
        let instLUFS = -0.691 + 10.0 * log10(instPower + 1e-12)
        let dt = Double(n) / rtRate

        // One ITU-R BS.1770 momentary meter (400 ms) feeds every decision that used to react to a single
        // ~10 ms block: the loud-drop guard, the upward-jump detector, the anchor and the gates. A rimshot or
        // a kick no longer ratchets the gain down, and a returning chorus is detected reliably.
        alMomPower += (1.0 - exp(-dt / 0.4)) * (instPower - alMomPower)

        // A deterministic EQ loudness change (EQ toggled / preset changed) arrives as an exact offset, so the
        // level stays put at the switch instead of waiting for the slow leveler. Not a detector reaction.
        if alEqShiftDB != 0 {
            let sh = alEqShiftDB
            alEqShiftDB = 0
            let k = pow(10.0, sh / 10.0)
            alPower *= k
            alMomPower *= k
            if alLoudLUFS > -65.0 { alLoudLUFS += sh }
            alGainDB = max(-12.0, min(6.0, alGainDB - sh))
            alPreGapGainDB = max(-12.0, min(6.0, alPreGapGainDB - sh))
        }

        if instLUFS < -45.0 {
            // Instantaneous silence: decay power normally, but FREEZE gain immediately so a fading
            // integrator tail never pumps gain up at the end of a track!
            alPower += (1.0 - exp(-dt / 1.2)) * (instPower - alPower)
            let lufs = -0.691 + 10.0 * log10(alPower + 1e-12)
            autoLevelLUFS = Float(max(-70.0, min(0.0, lufs)))
            if alSilenceSec == 0 { alPreGapGainDB = alGainDB }
            alSilenceSec += dt
            alJumpSec = 0
            alHotSec = 0
            // A real track gap: whatever plays next is a new song and gets a fresh settling window.
            if alSilenceSec >= 1.5 { alLoudLUFS = -70.0; alStartSettle() }
            if alSilenceSec >= 3.5 {
                alGainDB += (1.0 - exp(-dt / 6.0)) * (0.0 - alGainDB)
            }
        } else {
            let gapSec = alSilenceSec
            // A stop shorter than 0.8 s is part of the song (a stop-time break): keep the gain and the song's
            // measurement. Longer gaps (track gaps are usually 1-2 s) start a new song.
            let midSongStop = gapSec < 0.8 && alLoudLUFS >= -65.0
            if (alLoudLUFS < -65.0 || gapSec >= 0.4) && instLUFS > -38.0 && !midSongStop {
                alFastLockSec = 2.0
                alLoudLUFS = instLUFS
                alMomPower = instPower
                // A stop-time break inside a song (gap < 3 s) is indistinguishable from a short track gap.
                // Let the quick lock pull down freely, but cap its rise at the pre-gap gain + 3 dB so a quiet
                // verse after a hard stop doesn't swell ~10 dB. Longer gaps keep the full quick lock.
                alRiseCapDB = (gapSec >= 0.4 && gapSec < 3.0) ? alPreGapGainDB + 3.0 : 99.0
                alStartSettle()
            }
            alSilenceSec = 0
            let momLUFS = -0.691 + 10.0 * log10(alMomPower + 1e-12)
            // Upward-only instant-skip detector: if a much louder song starts without silence
            // (> +8 LU above anchor for >= 0.4 s of momentary loudness), pull down cleanly; NEVER fast-lock
            // on downward drops so EDM breakdowns never pump.
            if alLoudLUFS > -40.0 && momLUFS > alLoudLUFS + 8.0 {
                alJumpSec += dt
                if alJumpSec >= 0.4 {
                    alFastLockSec = 1.2
                    alLoudLUFS = momLUFS
                    alJumpSec = 0
                    alRiseCapDB = 99.0
                    alStartSettle()
                }
            } else {
                alJumpSec = 0
            }
            let fast = alFastLockSec > 0
            if fast {
                alFastLockSec = max(0, alFastLockSec - dt)
            } else {
                alRiseCapDB = 99.0
            }

            // Slow loud-passage anchor (1.5 s rise, 45 s decay) on the momentary loudness, for the gates.
            // While a jump is being confirmed the anchor holds, so the detector compares against the level
            // from before the jump instead of chasing it.
            if alLoudLUFS < -65.0 {
                alLoudLUFS = momLUFS
            } else if alJumpSec == 0 {
                let lTau = momLUFS > alLoudLUFS ? 1.5 : 45.0
                alLoudLUFS += (1.0 - exp(-dt / lTau)) * (momLUFS - alLoudLUFS)
            }

            // True EBU R128 3.0 s short-term window in cruise mode; snappy 0.35 s lock after real track gaps.
            let pTau = fast ? 0.35 : 3.0
            alPower += (1.0 - exp(-dt / pTau)) * (instPower - alPower)

            let lufs = -0.691 + 10.0 * log10(alPower + 1e-12)
            autoLevelLUFS = Float(max(-70.0, min(0.0, lufs)))

            // Loud-drop guard ONLY to prevent clipping when boosted: if the boosted momentary output runs
            // well over target, pull back in 0.20 s until the boost is gone or the output is back near target.
            // (400 ms meter after the EQ, so single drum hits don't trip it.) Inside a locked song it trips
            // later (+6 LU) and the cut is temporary: the song's gain comes back once the loud moment passes.
            let outMom = momLUFS + alGainDB
            let trip = alSettling ? 5.0 : 6.0, release = alSettling ? 1.0 : 2.0
            if alGainDB <= 0.0 || outMom < alTargetLUFS + release {
                alLoudDropOn = false
            } else if outMom > alTargetLUFS + trip {
                alLoudDropOn = true
            }
            let loudDrop = alLoudDropOn

            // Per-song lock (Sound Check style). Settling measures the song's gated integrated loudness so far
            // (blocks within 10 LU of the loud anchor, so breakdowns and fades barely count) and converges on
            // it; after >= 20 s and once converged (at most 45 s) the gain is locked: choruses keep their lift,
            // quiet verses and breakdowns aren't raised. Only a louder or a quieter next song unlocks it.
            let over = lufs + alGainDB - alTargetLUFS
            if alSettling {
                if !fast { alSettleT += dt }
                if alLoudLUFS > -65.0 && instLUFS > alLoudLUFS - 10.0 {
                    // The band entering after a quiet intro: measure from there.
                    if alSettleN == 0 || alLoudLUFS > alSettleAnchor + 4.0 {
                        alSettlePow = 0; alSettleN = 0; alSettleAnchor = alLoudLUFS
                        alSettleT = min(alSettleT, 5.0)
                    }
                    alSettlePow += instPower
                    alSettleN += 1
                }
            }
            if !alSettling && !fast {
                // Louder song: short-term output more than +2.5 LU over target for 30 s net (longer than a
                // chorus; leaky), counted 8x as fast above +4.5 LU (~4 s); or a section 6+ LU louder than
                // anything when the song locked that is also hot (the band entering after a long quiet intro).
                if over > RenderState.alLockDeadbandLU {
                    alHotSec += over > 4.5 ? 8.0 * dt : dt
                } else {
                    alHotSec = max(0, alHotSec - dt)
                }
                let newSection = alLoudLUFS > alLockAnchor + 6.0 && over > RenderState.alLockDeadbandLU
                if alHotSec >= 30.0 || newSection { alHotSec = 0; alStartSettle() }
                // Quieter song: output more than 2.5 LU under target for 40 s net. Leaky, so a quieter song
                // with loud moments still counts, while a 30 s breakdown followed by its drop does not.
                if over < -RenderState.alLockDeadbandLU {
                    alUpGatedSec += dt
                } else {
                    alUpGatedSec = max(0, alUpGatedSec - dt)
                }
                if alUpGatedSec >= 40.0 { alUpGatedSec = 0; alLoudLUFS = momLUFS; alStartSettle() }
            } else {
                alHotSec = 0
                alUpGatedSec = 0
            }

            if loudDrop {
                let targetDB = max(-12.0, min(6.0, alTargetLUFS - max(lufs, momLUFS)))
                if targetDB < alGainDB { alGainDB += (1.0 - exp(-dt / 0.20)) * (targetDB - alGainDB) }
            } else if fast {
                // Quick lock after a real gap: pulls down freely, rise capped (alRiseCapDB) after short gaps.
                let targetDB = min(max(-12.0, min(6.0, alTargetLUFS - lufs)), alRiseCapDB)
                let tau = targetDB < alGainDB ? 0.35 : 0.55
                alGainDB += (1.0 - exp(-dt / tau)) * (targetDB - alGainDB)
            } else if alSettling {
                if alSettleN > 0 {
                    let intLUFS = -0.691 + 10.0 * log10(alSettlePow / alSettleN + 1e-12)
                    let targetDB = max(-12.0, min(6.0, alTargetLUFS - intLUFS))
                    alGainDB += (1.0 - exp(-dt / 3.0)) * (targetDB - alGainDB)
                    if (alSettleT >= 20.0 && abs(targetDB - alGainDB) < 0.75) || alSettleT >= 45.0 {
                        alSettling = false
                        alLockedGainDB = alGainDB
                        alLockAnchor = alLoudLUFS
                    }
                } else if alSettleT >= 45.0 {
                    alSettling = false
                    alLockedGainDB = alGainDB
                    alLockAnchor = alLoudLUFS
                }
            } else if alGainDB < alLockedGainDB - 0.05 && outMom < alTargetLUFS + 3.0 {
                // After a loud-drop cut, return to the song's own gain (3 s).
                alGainDB += (1.0 - exp(-dt / 3.0)) * (alLockedGainDB - alGainDB)
            }
        }

        let g0 = alGainCur
        let g1 = Float(pow(10.0, alGainDB / 20.0))
        let invN = 1 / Float(n)
        for i in 0..<n {
            let g = g0 + (g1 - g0) * Float(i) * invN
            scratchL[i] *= g
            scratchR[i] *= g
            rawL[i] *= g
            rawR[i] *= g
        }
        if levelMC {
            let maxF = RenderState.maxFrames
            let cnt = max(2, min(chCount, RenderState.maxInputChannels))
            for j in 0..<cnt {
                let p = mcIn + j * maxF
                for i in 0..<n { p[i] *= g0 + (g1 - g0) * Float(i) * invN }
            }
        }
        alGainCur = g1
        autoLevelGainDB = Float(alGainDB)
    }

    // MARK: Real-time render

    func render(_ inData: UnsafePointer<AudioBufferList>, _ outData: UnsafeMutablePointer<AudioBufferList>) {
        let out = UnsafeMutableAudioBufferListPointer(outData)
        guard out.count > 0 else { return }
        let b0 = out[0]
        let n = Int(b0.mDataByteSize) / (MemoryLayout<Float>.size * max(1, Int(b0.mNumberChannels)))
        guard n > 0, n <= RenderState.maxFrames else {
            for b in 0..<out.count { if let d = out[b].mData { memset(d, 0, Int(out[b].mDataByteSize)) } }
            return
        }

        // Block start: adopt a pending sample-rate change (recomputes coefficients, resets limiter/filters).
        adoptPendingRate()

        // Lock-free, zero-ARC triple-buffer layout acquire.
        if (layoutReadyState.pointee & 4) != 0 {
            while true {
                let old = layoutReadyState.pointee
                if (old & 4) == 0 { break }
                let newState = layoutActiveIdx
                if OSAtomicCompareAndSwap32Barrier(old, newState, layoutReadyState) {
                    layoutActiveIdx = old & 3
                    break
                }
            }
        }
        let lay = layoutPool + Int(layoutActiveIdx)

        // Snapshot per-slot targets and the calibration flag once, so every slot (and the end-of-block
        // cur* update) sees the same values even if the main thread writes mid-block.
        snapGain.update(from: targetGain, count: RenderState.maxSlots)
        snapDelay.update(from: targetDelay, count: RenderState.maxSlots)
        OSMemoryBarrier()
        blockCalib = calibActive

        fillSource(inData, n)
        // Discrete <-> 3D upmix: the target follows `discreteActive` (with its hold); the switch is a 100 ms
        // crossfade (`mcModeMix`, 1 = discrete). Other sources switch at once.
        let mcSrc = source == .multichannel
        if !mcSrc {
            mcSeenDiscrete = false
            discreteActive = false
            silentSurroundFrames = 0
        }
        let xf0 = mcSrc ? mcModeMix : (source == .channelWalk ? 1 : 0)
        let xfT: Float = (mcSrc && discreteActive) || source == .channelWalk ? 1 : 0
        let xfStep = Float(Double(n) / (RenderState.modeXfadeSec * rtRate))
        let xf1 = mcSrc ? (xfT > xf0 ? min(xfT, xf0 + xfStep) : max(xfT, xf0 - xfStep)) : xf0
        mcModeMix = mcSrc ? xf1 : 0     // a new multichannel stream starts on the 3D upmix
        // Discrete processing runs this block (alone, or as one side of the crossfade).
        let rawDiscrete = (mcSrc && (xf0 > 0 || xf1 > 0)) || source == .channelWalk
        let discreteTarget = xfT > 0
        // Snapshot raw pre-EQ stereo for the A/B Original bypass (the leveler gain is applied to it too).
        // A discrete stream is folded down (ITU-R BS.775), so Original carries the centre, surrounds and heights.
        if rawDiscrete && mcSrc {
            foldDownDiscrete(n, into: foldL, foldR, includeLFE: true)
            blendFold(n, base: scratchL, scratchR, into: rawL, rawR, xf0, xf1)
        } else {
            rawL.update(from: scratchL, count: n)
            rawR.update(from: scratchR, count: n)
        }

        runMasterEQ(n)
        // The leveler measures AFTER the master EQ (and before the volume-dependent DynEQ), so switching
        // the EQ or its preset doesn't move the level; it also scales the raw copy. A multichannel stream is
        // always measured over its discrete channels, so the discrete <-> 3D switch can't move the level.
        applyAutoLevel(n: n, multichannel: (mcSrc && chCount >= 2) || source == .channelWalk)
        writeRawRing(n)
        runDynEQ(n)

        let mt: Float = masterMuted ? 0 : masterTarget
        let m0 = masterCur
        var ip: Float = 0
        let direct = stereoMode && source != .orbit && source != .channelWalk
        let discrete = rawDiscrete && !direct
        let orbit = !discrete && !direct && source == .orbit
        // The 3D upmix runs alone, or under a crossfade with the discrete renderer.
        let upmix = !direct && !orbit && source != .channelWalk && !(discrete && xf0 >= 1 && xf1 >= 1)
        if upmix {
            ambTailFrames = Int(0.1 * rtRate)
        } else {
            ambTailFrames = max(0, ambTailFrames - n)
        }
        hasAmbience = upmix || (discrete && ambTailFrames > 0)
        rtDirect = direct

        // Static per-mode level match + A/B crossfade state for this block.
        let musicSrc = source == .tap || source == .file || source == .multichannel
        let smoothA = Float(1.0 - exp(-Double(n) / (0.020 * rtRate)))
        let discreteMode = discreteTarget && !direct
        var pmkT: Float = 1
        if levelMatchModes && musicSrc && !discreteMode {
            if direct {
                pmkT = lay.pointee.makeupStereo
            } else {
                switch upmixPreset {
                case .balanced: pmkT = 1
                case .music: pmkT = lay.pointee.makeupMusic
                case .cinema: pmkT = lay.pointee.makeupCinema
                }
            }
        }
        let pmk0 = procMakeupCur
        let pmk1 = pmk0 + (pmkT - pmk0) * smoothA
        procMakeupCur = pmk1
        let bpReq = bypassToBuiltInSlot
        if bpReq >= 0 && bpReq < Int32(RenderState.maxSlots) { bypassActiveSlot = bpReq }
        var omkT: Float = 1
        if levelMatchModes && musicSrc && bypassActiveSlot >= 0 {
            let pOrig = Float(max(1, min(RenderState.maxLimChannels, Int(slotChannels[Int(bypassActiveSlot)]))))
            if discreteTarget && mcSrc {
                // Original = BS.775 folddown; processed = the discrete render (or its Stereo (clean) folddown).
                omkT = discreteOriginalMakeup(lay, origChannels: Int(pOrig), stereoClean: direct)
            } else if !discreteMode {
                omkT = max(0.5011872, min(1.4125375, (lay.pointee.powBalanced / pOrig).squareRoot()))
            }
        }
        omk0 = origMakeupCur
        omk1 = omk0 + (omkT - omk0) * smoothA
        origMakeupCur = omk1
        let bpTarget: Float = (bpReq >= 0 && bypassActiveSlot >= 0) ? 1 : 0
        let bpStep = Float(Double(n) / (0.015 * rtRate))
        bpX0 = bypassMixCur
        bpX1 = bpTarget > bpX0 ? min(bpTarget, bpX0 + bpStep) : max(bpTarget, bpX0 - bpStep)
        bypassMixCur = bpX1
        if bpX0 == 0 && bpX1 == 0 { bypassActiveSlot = -1 }
        let pm0 = m0 * pmk0, pmt = mt * pmk1

        // All paths write at `inCount - N` (0 ms extra latency).
        runBassManagement(n, discrete: rawDiscrete, zeroLatency: true, pm0, pmt)
        if rawDiscrete && direct {
            if mcSrc && (xf0 < 1 || xf1 < 1) {
                foldDownDiscrete(n, into: foldL, foldR, includeLFE: !bmOn)
                blendFold(n, base: scratchL, scratchR, into: scratchL, scratchR, xf0, xf1)
            } else {
                foldDownDiscrete(n, into: scratchL, scratchR, includeLFE: !bmOn)
            }
        }
        if discrete && upmix {
            // Crossfade: the 3D upmix renders first (into xfBuf), then the discrete renderer over the same
            // write positions; the two are mixed with a smoothstep that sums to one (they share the L/R content).
            let start = inCount
            if !ranUpmixLast { resetUpmixEnvelopes() }
            renderSurroundTimeDomain(lay, n, pm0, pmt, &ip)
            let V = lay.pointee.count
            let ring = RenderState.ringSize
            let base = start - Int64(N)
            let invN = 1 / Float(n)
            for v in 0..<V {
                let src = vring + v * ring, dst = xfBuf + v * RenderState.maxFrames
                for i in 0..<n { dst[i] = src[Int(base + Int64(i)) & mask] }
            }
            for i in 0..<n {
                let x = xf0 + (xf1 - xf0) * Float(i) * invN
                let w = 1 - x * x * (3 - 2 * x)          // the upmix's share
                let idx = Int(base + Int64(i)) & mask
                ambRingL[idx] *= w; ambRingR[idx] *= w
                ambRearRingL[idx] *= w; ambRearRingR[idx] *= w
            }
            inCount = start
            renderDiscrete(lay, n, pm0, pmt)
            for i in 0..<n {
                let x = xf0 + (xf1 - xf0) * Float(i) * invN
                let wd = x * x * (3 - 2 * x)
                let idx = Int(base + Int64(i)) & mask
                for v in 0..<V {
                    let p = vring + v * ring + idx
                    p.pointee = wd * p.pointee + (1 - wd) * xfBuf[v * RenderState.maxFrames + i]
                }
            }
            ranUpmixLast = true
        } else if discrete {
            // Keep the ambience rings silent while discrete plays, so a later crossfade into the 3D upmix
            // (which reads them through the rear precedence delay) never replays stale ambience.
            let base = inCount - Int64(N)
            renderDiscrete(lay, n, pm0, pmt)
            for i in 0..<n {
                let idx = Int(base + Int64(i)) & mask
                ambRingL[idx] = 0; ambRingR[idx] = 0; ambRearRingL[idx] = 0; ambRearRingR[idx] = 0
            }
            ranUpmixLast = false
        } else if direct {
            renderDirectStereo(lay, n, pm0, pmt, &ip)
            decayPileupTamer(n: n)
            ranUpmixLast = false
        } else if orbit {
            renderOrbitTimeDomain(lay, n, pm0, pmt, &ip)
            decayPileupTamer(n: n)
            ranUpmixLast = true    // (as before: the envelopes are only reset coming from discrete / direct)
        } else {
            if !ranUpmixLast { resetUpmixEnvelopes() }
            renderSurroundTimeDomain(lay, n, pm0, pmt, &ip)
            ranUpmixLast = true
        }
        masterCur = mt
        if discrete { for j in 0..<chCount { ip = max(ip, inChPeak[j]) } }
        inputPeak = max(ip, inputPeak * 0.8)

        let now = frameCounter
        let bypassSlot = bypassActiveSlot
        let maxLim = RenderState.maxLimChannels
        slotActiveCh.update(repeating: 0, count: RenderState.maxSlots)
        slotDoneMask.update(repeating: 0, count: RenderState.maxSlots)
        bmSlotReady = false
        bmSlotIdx = -1
        for b in 0..<out.count {
            let buf = out[b]
            guard let raw = buf.mData else { continue }
            let ch = Int(buf.mNumberChannels)
            let slot = b < bufferCount ? Int(bufferSlot[b]) : -1
            let capacity = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            if slot < 0 || slot >= RenderState.maxSlots || ch == 0 || capacity < n * ch {
                memset(raw, 0, Int(buf.mDataByteSize))
                continue
            }
            prepareSlot(slot, raw.assumingMemoryBound(to: Float.self), ch, max(0, Int(bufferChanOffset[b])),
                        n, now, lay, bypassSlot: bypassSlot, m0: m0, mt: mt)
        }
        if blockCalib {
            // Chirps bypass the limiter; its delay lines go stale, so start it clean afterwards.
            limStale = true
        } else {
            if limStale {
                resetLimiters()
                limPrevCh.update(repeating: 0, count: RenderState.maxSlots)
                limStale = false
            }
            let maxF = RenderState.maxFrames
            // Limiter channels below a slot's active count that no buffer rendered this block feed silence.
            for s in 0..<RenderState.maxSlots {
                let cnt = Int(slotActiveCh[s])
                if cnt <= 0 { continue }
                let done = slotDoneMask[s]
                for c in 0..<cnt where (done & (UInt32(1) << UInt32(c))) == 0 {
                    (slotBlocks + (s * maxLim + c) * maxF).update(repeating: 0, count: n)
                }
            }
            applyGlobalLookaheadLimiter(n: n)
            for b in 0..<out.count {
                let buf = out[b]
                guard let raw = buf.mData else { continue }
                let ch = Int(buf.mNumberChannels)
                let slot = b < bufferCount ? Int(bufferSlot[b]) : -1
                let capacity = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                guard slot >= 0, slot < RenderState.maxSlots, ch > 0, capacity >= n * ch, slotActiveCh[slot] > 0 else { continue }
                let data = raw.assumingMemoryBound(to: Float.self)
                let chOff = max(0, Int(bufferChanOffset[b]))
                let srcBase = slotBlocks + slot * maxLim * maxF
                let active = Int(slotActiveCh[slot])
                var pk: Float = 0
                for c in 0..<ch {
                    // Device channels beyond the limiter's capacity carry the same feed as its last
                    // channel (every channel >= 1 plays the slot's second virtual speaker).
                    let lc = min(chOff + c, maxLim - 1)
                    if lc >= active {
                        for i in 0..<n { data[i * ch + c] = 0 }
                        continue
                    }
                    let src = srcBase + lc * maxF
                    for i in 0..<n {
                        let y = src[i]
                        data[i * ch + c] = y
                        let ay = abs(y)
                        if ay > pk { pk = ay }
                    }
                }
                slotPeak[slot] = max(pk, slotPeak[slot] * 0.8)
            }
        }
        curGain.update(from: snapGain, count: RenderState.maxSlots)
        curDelay.update(from: snapDelay, count: RenderState.maxSlots)
        bmPhaseDelayCur = bmPhaseDelayFrames
        frameCounter = now + Int64(n)
        if calibActive && frameCounter > calibEnd { calibActive = false }
    }

    /// Writes the Original (bypass) stereo into `rawRingL/R` at the processed path's write position,
    /// with the master EQ's loudness change so EQ on/off keeps the A/B level-matched.
    private func writeRawRing(_ n: Int) {
        let eqApplies = meqOn && (source == .tap || source == .file || source == .multichannel)
        let gT: Float = eqApplies ? Float(pow(10.0, meqLoudDB / 20.0)) : 1
        let g0 = rawEqGainCur
        let invN = 1 / Float(n)
        let base = inCount - Int64(N)
        for i in 0..<n {
            let g = g0 + (gT - g0) * Float(i) * invN
            let idx = Int(base + Int64(i)) & mask
            let l = rawL[i], r = rawR[i]
            rawRingL[idx] = l.isFinite ? l * g : 0
            rawRingR[idx] = r.isFinite ? r * g : 0
        }
        rawEqGainCur = gT
    }

    // MARK: Upmixer

    private func forwardFFT(_ hist: UnsafeMutablePointer<Float>, into split: inout DSPSplitComplex) {
        let start = Int(inCount & Int64(N - 1))   // oldest sample in the history
        for i in 0..<N { frame[i] = hist[(start + i) & (N - 1)] * window[i] }
        frame.withMemoryRebound(to: DSPComplex.self, capacity: half) { c in
            vDSP_ctoz(c, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
    }

    @inline(__always)
    private func azIndex(_ az: Float) -> Int32 {
        var d = Int32(az.rounded()) % 360
        if d < 0 { d += 360 }
        return d
    }

    /// Smoothly splats a radar azimuth (degrees, 0 = front, clockwise) across its two nearest 10° bins
    /// so angles near 0° are strictly mirror-symmetric (eliminates integer-floor left bias).
    @inline(__always)
    private func splatRadar(_ azDeg: Float, amount: Float, additive: Bool = false) {
        guard amount > 0 else { return }
        var d = azDeg.truncatingRemainder(dividingBy: 360)
        if d < 0 { d += 360 }
        let pos = d * (Float(RenderState.radarBins) / 360.0)
        let b0 = Int(pos) % RenderState.radarBins
        let b1 = (b0 + 1) % RenderState.radarBins
        let frac = pos - Float(Int(pos))
        let v0 = amount * (1 - frac), v1 = amount * frac
        if additive {
            radarDirect[b0] = min(1, radarDirect[b0] + v0)
            radarDirect[b1] = min(1, radarDirect[b1] + v1)
        } else {
            if v0 > radarDirect[b0] { radarDirect[b0] = v0 }
            if v1 > radarDirect[b1] { radarDirect[b1] = v1 }
        }
    }

    private func processFrame(_ lay: UnsafeMutablePointer<UpmixLayout>) {
        let V = lay.pointee.count
        if V > lastCount { for v in lastCount..<min(V, mv) { (ola + v * N).update(repeating: 0, count: N) } }
        lastCount = V
        guard V > 0 else { return }

        forwardFFT(inHistL, into: &sL)
        forwardFFT(inHistR, into: &sR)

        let orbit = source == .orbit
        let orbitIdx: Int
        if orbit {
            orbitAzimuth += Float(360.0 * Double(RenderState.hop) / (rtRate * 5))   // one lap per 5 s
            if orbitAzimuth >= 360 { orbitAzimuth -= 360 }
            orbitIdx = Int(azIndex(orbitAzimuth))
        } else {
            orbitIdx = 0
        }

        // Preset voicing adjustments (U7) + narrow-front soft anchor (U4).
        let preset = upmixPreset
        let presetSteerScale: Float = preset == .music ? 0.45 : 1.0
        var effW = stageWidth
        if lay.pointee.hasWideSideGap && effW <= 60 {
            // Keep normal stereo dry L/R anchored on narrow front pair instead of dumping -5 dB into rears;
            // turning stageWidth > 60° (Panorama) smoothly opens into the side/rear arc.
            effW = lay.pointee.frontMaxAz + max(0, effW - lay.pointee.frontMaxAz) * 0.25
        }
        if preset == .music && effW <= 60 {
            effW = min(effW, max(lay.pointee.frontMaxAz, 35))
        }
        let steer = rearSteering * presetSteerScale
        let B = RenderState.bandCount
        let edges = RenderState.bandEdges
        let gainAlpha: Float = 0.72, gainBeta: Float = 0.28

        // Decay radar bins gently each hop (~5.3 ms) before accumulating this frame.
        for rb in 0..<RenderState.radarBins { radarDirect[rb] *= 0.86 }
        var hopAmbEnergy: Float = 0
        var hopTotEnergy: Float = 1e-12

        if !orbit {
            for b in 0..<B {
                var eL: Float = 0, eR: Float = 0, cr: Float = 0, ci: Float = 0
                let lo = edges[b], hi = edges[b + 1]
                for k in lo..<hi {
                    let lr = sL.realp[k], li = sL.imagp[k], rr = sR.realp[k], ri = sR.imagp[k]
                    eL += lr * lr + li * li
                    eR += rr * rr + ri * ri
                    cr += lr * rr + li * ri
                    ci += li * rr - lr * ri
                }
                let eTot = eL + eR
                hopTotEnergy += eTot

                // Asymmetric covariance smoothing (U3): fast attack locks steering immediately on transients;
                // slow release prevents spatial chatter and pumping during reverb tails.
                let rising = eTot > (pLL[b] + pRR[b])
                let sAlpha: Float = rising ? 0.55 : 0.90
                let sBeta: Float = 1 - sAlpha
                pLL[b] = sAlpha * pLL[b] + sBeta * eL
                pRR[b] = sAlpha * pRR[b] + sBeta * eR
                cR[b]  = sAlpha * cR[b]  + sBeta * cr
                cI[b]  = sAlpha * cI[b]  + sBeta * ci

                // Fast vs slow band-energy transient detector (U3).
                eFast[b] = 0.35 * eFast[b] + 0.65 * eTot
                eSlow[b] = 0.90 * eSlow[b] + 0.10 * eTot
                let flux = max(0, (eFast[b] - eSlow[b]) / (eSlow[b] + 1e-12))
                let transient = min(1, flux / (flux + 1.5))

                // Complex coherence |gamma| & Goodwin-Jot/Faller 2x2 covariance eigenvalues -> DirAC diffuseness psi (U2).
                let p = pLL[b], q = pRR[b], crS = cR[b], ciS = cI[b]
                let cMagSq = crS * crS + ciS * ciS
                let cMag = cMagSq.squareRoot()
                let denom = (p * q).squareRoot() + 1e-20
                let gamma = min(1, cMag / denom)
                let sumPQ = p + q + 1e-20
                let delta = ((p - q) * (p - q) + 4 * cMagSq).squareRoot()
                let lambda2 = max(0, 0.5 * (sumPQ - delta))
                let psi = max(0, min(1, 2 * lambda2 / sumPQ))

                let ampL = p.squareRoot(), ampR = q.squareRoot()
                let pan = atan2f(ampR, ampL) / (Float.pi / 4) - 1              // -1 left ... +1 right
                let directness = (1 - psi).squareRoot()

                // Strict anti-phase rear steering (U2): requires genuine ~180° inversion (-cR > |cI|),
                // preventing 90° ITD / Haas-delayed stereo instruments from tearing into rear speakers.
                let antiPhase = max(0, min(1, (-crS - abs(ciS)) / denom))
                var back = antiPhase * steer * (1 - abs(pan))

                // Voice-band (300–3500 Hz) dialogue center lock (U7): anchors dialogue firmly in front.
                let fc = bandCenterHz[b]
                var voiceLock: Float = 1.0
                if fc >= 300 && fc <= 3500 && abs(pan) < 0.25 && gamma > 0.75 && crS > 0 {
                    back = 0
                    voiceLock = preset == .cinema ? 0.35 : 0.50
                }

                let wFront = directness * (1 - back)
                let wRear = directness * back

                let phi = (pan + 1) * (Float.pi / 4)
                let cp = cosf(phi), sp = sinf(phi)
                let frontAz = pan * effW
                let frontIdx = Int(azIndex(frontAz))
                let rearAz: Float = (pan >= 0 ? 1 : -1) * (180 - 70 * abs(pan))
                let rearIdx = Int(azIndex(rearAz))

                // AAC/Opus joint-stereo HF codec artifact soft-gate (>2.5 kHz) + transient ducking (U2, U3).
                let codecGate: Float
                if fc > 2500 {
                    let u = max(0, min(1, (psi - 0.06) / (0.25 - 0.06)))
                    codecGate = u * u * (3 - 2 * u)
                } else {
                    codecGate = 1.0
                }
                let ambTarget = psi.squareRoot() * codecGate * voiceLock * (1 - 0.85 * transient)
                let aAlpha: Float = ambTarget < bandAmbGain[b] ? 0.30 : 0.85
                let gAmb = aAlpha * bandAmbGain[b] + (1 - aAlpha) * ambTarget
                bandAmbGain[b] = gAmb

                // Front stereo residual matrix (keeps front stereo ambience natural).
                let resLL = (1 - wFront * cp * cp - 0.5 * wRear) * codecGate
                let resLR = (-wFront * cp * sp + 0.5 * wRear) * codecGate
                let resRR = (1 - wFront * sp * sp - 0.5 * wRear) * codecGate
                bandResLL[b] = gainAlpha * bandResLL[b] + gainBeta * resLL
                bandResLR[b] = gainAlpha * bandResLR[b] + gainBeta * resLR
                bandResRR[b] = gainAlpha * bandResRR[b] + gainBeta * resRR

                // Rear direct-free ambience matrix (U1 + U2):
                // - When vocal/direct dominates (low-to-mid psi), extract orthogonal direct-free stream
                //   E = sp*L - cp*R (0% dry vocal!) and send into independent L/R OVN decorrelators.
                // - When genuinely diffuse stereo (high psi), smoothly blend in stereo residual (resL, resR)
                //   so left/right room reflections retain stereo identity.
                // - Below 500 Hz, add subtle warmW * 0.18 * (L+R) warmth so rears never sound thin up close.
                let sU = max(0, min(1, (psi - 0.30) / 0.40))
                let stereoMix = sU * sU * (3 - 2 * sU)
                let orthScale = gAmb * (1 - stereoMix)
                let stScale = gAmb * stereoMix
                let warmAdd = 0.18 * gAmb * warmW[b] * 0.70710678
                // Note: both rear channels receive +E (not +E / -E!), because the downstream OVN
                // decorrelators give them ICC ≈ 0 instead of anti-phase ICC = -1!
                let rLL = orthScale * sp + stScale * resLL + warmAdd
                let rLR = -orthScale * cp + stScale * resLR + warmAdd
                let rRL = orthScale * sp + stScale * resLR + warmAdd
                let rRR = -orthScale * cp + stScale * resRR + warmAdd
                bandRearLL[b] = gainAlpha * bandRearLL[b] + gainBeta * rLL
                bandRearLR[b] = gainAlpha * bandRearLR[b] + gainBeta * rLR
                bandRearRL[b] = gainAlpha * bandRearRL[b] + gainBeta * rRL
                bandRearRR[b] = gainAlpha * bandRearRR[b] + gainBeta * rRR

                // Direct-only speaker gains (`vring`): zero extra rear delay, phase-aligned.
                let row = b * mv
                for v in 0..<V {
                    let gF = lay.pointee.pan[frontIdx * mv + v]
                    let gR = lay.pointee.pan[rearIdx * mv + v]
                    let tL = gF * wFront * cp + gR * wRear * 0.70710678
                    let tR = gF * wFront * sp - gR * wRear * 0.70710678
                    bandGL[row + v] = gainAlpha * bandGL[row + v] + gainBeta * tL
                    bandGR[row + v] = gainAlpha * bandGR[row + v] + gainBeta * tR
                }

                // Accumulate radar telemetry.
                let bAmp = (eTot / Float(max(1, hi - lo))).squareRoot() * 0.015
                splatRadar(Float(frontIdx), amount: bAmp * wFront, additive: true)
                splatRadar(Float(rearIdx), amount: bAmp * wRear, additive: true)
                hopAmbEnergy += eTot * gAmb * gAmb
            }
        } else {
            splatRadar(Float(orbitIdx), amount: 1.0)
        }
        let ambRatio = min(1, (hopAmbEnergy / hopTotEnergy).squareRoot())
        radarAmbience = 0.85 * radarAmbience + 0.15 * ambRatio

        let bassOn = lay.pointee.bassOn && !orbit
        let bg = lay.pointee.bassGain
        let scale = 1 / Float(4 * N)   // zrip round trip = 2N, Hann OLA at 75% overlap = 2
        let ring = RenderState.ringSize
        let base = inCount - Int64(N)  // absolute index of ola[0]

        for v in 0..<V {
            let gOrbit = orbit ? lay.pointee.pan[orbitIdx * mv + v] : 0
            for k in 1..<half {
                var yr: Float, yi: Float
                if orbit {
                    yr = gOrbit * sL.realp[k]
                    yi = gOrbit * sL.imagp[k]
                } else {
                    let b0 = Int(binB0[k]), b1 = Int(binB1[k]), t = binFrac[k]
                    let gl0 = bandGL[b0 * mv + v], gr0 = bandGR[b0 * mv + v]
                    let gl = gl0 + t * (bandGL[b1 * mv + v] - gl0)
                    let gr = gr0 + t * (bandGR[b1 * mv + v] - gr0)
                    yr = gl * sL.realp[k] + gr * sR.realp[k]
                    yi = gl * sL.imagp[k] + gr * sR.imagp[k]
                }
                if bassOn {
                    let w = bassW[k]
                    if w > 0 {
                        yr += w * (bg * (sL.realp[k] + sR.realp[k]) - yr)
                        yi += w * (bg * (sL.imagp[k] + sR.imagp[k]) - yi)
                    }
                }
                sY.realp[k] = yr
                sY.imagp[k] = yi
            }
            if orbit {
                sY.realp[0] = 0
                sY.imagp[0] = gOrbit * sL.imagp[0]
            } else {
                sY.realp[0] = 0
                let glTop = bandGL[(B - 1) * mv + v], grTop = bandGR[(B - 1) * mv + v]
                sY.imagp[0] = glTop * sL.imagp[0] + grTop * sR.imagp[0]
            }
            vDSP_fft_zrip(fftSetup, &sY, 1, log2n, FFTDirection(FFT_INVERSE))
            frame.withMemoryRebound(to: DSPComplex.self, capacity: half) { c in
                vDSP_ztoc(&sY, 1, c, 2, vDSP_Length(half))
            }
            let o = ola + v * N
            for i in 0..<N { o[i] += frame[i] * window[i] * scale }
            let r = vring + v * ring
            for j in 0..<RenderState.hop { r[Int(base + Int64(j)) & mask] = o[j] }
            o.update(from: o + RenderState.hop, count: N - RenderState.hop)
            (o + N - RenderState.hop).update(repeating: 0, count: RenderState.hop)
        }

        if !orbit {
            synthesizeAmbience(bandResLL, bandResLR, ola: ambOlaL, ring: ambRingL, bassOn: bassOn, scale: scale, base: base)
            synthesizeAmbience(bandResLR, bandResRR, ola: ambOlaR, ring: ambRingR, bassOn: bassOn, scale: scale, base: base)
            synthesizeRearAmbience(bassOn: bassOn, scale: scale, base: base)
        }
    }

    private func synthesizeAmbience(_ gL: UnsafeMutablePointer<Float>, _ gR: UnsafeMutablePointer<Float>,
                                    ola o: UnsafeMutablePointer<Float>, ring r: UnsafeMutablePointer<Float>,
                                    bassOn: Bool, scale: Float, base: Int64) {
        let B = RenderState.bandCount
        for k in 1..<half {
            let b0 = Int(binB0[k]), b1 = Int(binB1[k]), t = binFrac[k]
            let gl = gL[b0] + t * (gL[b1] - gL[b0])
            let gr = gR[b0] + t * (gR[b1] - gR[b0])
            var yr = gl * sL.realp[k] + gr * sR.realp[k]
            var yi = gl * sL.imagp[k] + gr * sR.imagp[k]
            if bassOn {
                let w = bassW[k]
                if w > 0 {
                    let keep = 1 - w
                    yr *= keep; yi *= keep
                }
            }
            sY.realp[k] = yr
            sY.imagp[k] = yi
        }
        sY.realp[0] = 0
        sY.imagp[0] = gL[B - 1] * sL.imagp[0] + gR[B - 1] * sR.imagp[0]
        vDSP_fft_zrip(fftSetup, &sY, 1, log2n, FFTDirection(FFT_INVERSE))
        frame.withMemoryRebound(to: DSPComplex.self, capacity: half) { c in
            vDSP_ztoc(&sY, 1, c, 2, vDSP_Length(half))
        }
        for i in 0..<N { o[i] += frame[i] * window[i] * scale }
        for j in 0..<RenderState.hop { r[Int(base + Int64(j)) & mask] = o[j] }
        o.update(from: o + RenderState.hop, count: N - RenderState.hop)
        (o + N - RenderState.hop).update(repeating: 0, count: RenderState.hop)
    }

    /// Synthesizes the direct-free rear ambience streams, shapes bandwidth (130 Hz HPF + 6.5–7.5 kHz LPF),
    /// and decorrelates Rear-L & Rear-R independently via 28-tap Optimized Velvet-Noise (OVN) FIRs.
    private func synthesizeRearAmbience(bassOn: Bool, scale: Float, base: Int64) {
        let B = RenderState.bandCount
        func istftInto(_ gL: UnsafeMutablePointer<Float>, _ gR: UnsafeMutablePointer<Float>, _ o: UnsafeMutablePointer<Float>) {
            for k in 1..<half {
                let b0 = Int(binB0[k]), b1 = Int(binB1[k]), t = binFrac[k]
                let gl = gL[b0] + t * (gL[b1] - gL[b0])
                let gr = gR[b0] + t * (gR[b1] - gR[b0])
                var yr = gl * sL.realp[k] + gr * sR.realp[k]
                var yi = gl * sL.imagp[k] + gr * sR.imagp[k]
                if bassOn {
                    let w = bassW[k]
                    if w > 0 {
                        let keep = 1 - w
                        yr *= keep; yi *= keep
                    }
                }
                sY.realp[k] = yr
                sY.imagp[k] = yi
            }
            sY.realp[0] = 0
            sY.imagp[0] = gL[B - 1] * sL.imagp[0] + gR[B - 1] * sR.imagp[0]
            vDSP_fft_zrip(fftSetup, &sY, 1, log2n, FFTDirection(FFT_INVERSE))
            frame.withMemoryRebound(to: DSPComplex.self, capacity: half) { c in
                vDSP_ztoc(&sY, 1, c, 2, vDSP_Length(half))
            }
            for i in 0..<N { o[i] += frame[i] * window[i] * scale }
        }
        istftInto(bandRearLL, bandRearLR, ambRearOlaL)
        istftInto(bandRearRL, bandRearRR, ambRearOlaR)

        let hpC = ambFiltCoef
        let lpOff: Int = upmixPreset == .music ? 10 : (upmixPreset == .cinema ? 15 : 5)
        let lpC = ambFiltCoef + lpOff
        let R = RenderState.ovnTaps
        let om = ovnMask
        for j in 0..<RenderState.hop {
            // Bandwidth shape Rear-L & Rear-R (130 Hz HPF + 6.5–7.5 kHz Butterworth LPF).
            let xL = biquad(biquad(Double(ambRearOlaL[j]), hpC, ambFiltState), lpC, ambFiltState + 2)
            let xR = biquad(biquad(Double(ambRearOlaR[j]), hpC, ambFiltState + 4), lpC, ambFiltState + 6)
            ovnBufL[ovnPos] = Float(xL)
            ovnBufR[ovnPos] = Float(xR)
            // Sparse 28-tap OVN convolution (distinct non-overlapping L/R tap grids, unity energy).
            var yL: Float = 0, yR: Float = 0
            for r in 0..<R {
                yL += ovnGainL[r] * ovnBufL[(ovnPos - Int(ovnDelayL[r])) & om]
                yR += ovnGainR[r] * ovnBufR[(ovnPos - Int(ovnDelayR[r])) & om]
            }
            ovnPos = (ovnPos + 1) & om
            let idx = Int(base + Int64(j)) & mask
            ambRearRingL[idx] = yL
            ambRearRingR[idx] = yR
        }
        ambRearOlaL.update(from: ambRearOlaL + RenderState.hop, count: N - RenderState.hop)
        (ambRearOlaL + N - RenderState.hop).update(repeating: 0, count: RenderState.hop)
        ambRearOlaR.update(from: ambRearOlaR + RenderState.hop, count: N - RenderState.hop)
        (ambRearOlaR + N - RenderState.hop).update(repeating: 0, count: RenderState.hop)
    }

    // MARK: Time-Domain Active Surround & Orbit (zero FFT, zero latency)

    /// Source-time linked soft-knee bus tamer shared across discrete surround and multi-speaker 3D upmix.
    @inline(__always)
    private func stepPileupTamer(det: Float, thresh: Float, ceil: Float) -> Float {
        if det >= pileEnv {
            pileEnv += pileAtk * (det - pileEnv)
            pileHoldRem = pileHoldSamples
        } else if pileHoldRem > 0 {
            pileHoldRem -= 1
        } else {
            pileEnv += pileRel * (det - pileEnv)
        }
        pileSlowEnv += (pileEnv > pileSlowEnv ? pileSlowAtk : pileSlowRel) * (pileEnv - pileSlowEnv)
        let effEnv = max(pileEnv, pileSlowEnv * 0.85)
        let gTarget: Float
        if effEnv > thresh {
            let excess = effEnv - thresh
            let head = max(1e-4, ceil - thresh)
            let targetOut = thresh + head * (excess / (excess + head))
            gTarget = targetOut / max(effEnv, 1e-9)
        } else {
            gTarget = 1.0
        }
        pileGainSmooth += pileGainAlpha * (gTarget - pileGainSmooth)
        return pileGainSmooth
    }

    @inline(__always)
    private func updatePileupTelemetry(minGain: Float, n: Int) {
        let blockGRDB: Float = minGain < 0.999 ? 20.0 * log10f(max(minGain, 1e-4)) : 0
        if blockGRDB < pileupGainReductionDB {
            pileupGainReductionDB = blockGRDB
        } else {
            let relCoef = Float(exp(-Double(n) / (0.300 * rtRate)))
            pileupGainReductionDB = blockGRDB + relCoef * (pileupGainReductionDB - blockGRDB)
            if pileupGainReductionDB > -0.02 && blockGRDB == 0 { pileupGainReductionDB = 0 }
        }
    }

    @inline(__always)
    private func decayPileupTamer(n: Int) {
        let k = Float(exp(-Double(n) / (0.180 * rtRate)))
        pileEnv *= k
        pileSlowEnv *= k
        pileHoldRem = 0
        let gk = Float(exp(-Double(n) / (0.050 * rtRate)))
        pileGainSmooth = 1.0 + gk * (pileGainSmooth - 1.0)
        updatePileupTelemetry(minGain: 1.0, n: n)
    }

    /// Crystal-clear time-domain Pro Logic II / Mid-Side servo upmixer:
    /// - Front speakers play untouched time-domain stereo (only ducking on strong anti-phase).
    /// - Rear/side speakers receive a center-nulled directional surround feed (`L - c·M`, `R - c·M`, or `S`)
    ///   with a gentle 11 kHz 1-pole air softener and zero STFT/velvet-noise blur.
    private func renderSurroundTimeDomain(_ lay: UnsafeMutablePointer<UpmixLayout>, _ n: Int,
                                          _ m0: Float, _ mt: Float, _ ip: inout Float) {
        let V = lay.pointee.count
        guard V > 0 else { inCount += Int64(n); decayPileupTamer(n: n); return }
        let invN = 1 / Float(n)
        let atk = tdAtk, rel = tdRel, airA = tdAirAlpha
        let ring = RenderState.ringSize
        let directFrontStereo = lay.pointee.frontCount <= 2 || lay.pointee.frontAsymmetric
        let hasWideGap = lay.pointee.hasWideSideGap
        var effW = stageWidth
        if hasWideGap && effW <= 60 {
            effW = lay.pointee.frontMaxAz + max(0, effW - lay.pointee.frontMaxAz) * 0.25
        }
        if upmixPreset == .music && effW <= 60 {
            effW = min(effW, max(lay.pointee.frontMaxAz, 35))
        }
        let panoMix = max(Float(0), min(Float(1), (stageWidth - 60) / 60))

        for rb in 0..<RenderState.radarBins { radarDirect[rb] *= 0.85 }
        let vBoost = lay.pointee.vocalBoostLin
        let activePile = V > 2 && source != .orbit && source != .noise && source != .silence
        var minPileG: Float = 1.0
        var blockPanSum: Float = 0, blockWideSum: Float = 0, blockPeak: Float = 0

        for i in 0..<n {
            let g = m0 + (mt - m0) * Float(i) * invN
            let rawL = scratchL[i], rawR = scratchR[i]
            let l = rawL.isFinite ? rawL : 0
            let r = rawR.isFinite ? rawR : 0
            ip = max(ip, abs(l), abs(r))
            let lg = l * g, rg = r * g
            blockPeak = max(blockPeak, abs(l), abs(r))

            let m = (lg + rg) * 0.70710678
            let s = (lg - rg) * 0.70710678
            let l2 = lg * lg, r2 = rg * rg, m2 = m * m, s2 = s * s
            tdEL += (l2 > tdEL ? atk : rel) * (l2 - tdEL)
            tdER += (r2 > tdER ? atk : rel) * (r2 - tdER)
            tdEM += (m2 > tdEM ? atk : rel) * (m2 - tdEM)
            tdES += (s2 > tdES ? atk : rel) * (s2 - tdES)

            let wideness = max(Float(0), min(Float(1), tdES / (tdEM + tdES + 1e-12)))
            let ampL = tdEL.squareRoot(), ampR = tdER.squareRoot()
            let pan = atan2f(ampR, ampL) / (Float.pi / 4) - 1   // -1 left ... +1 right

            let phi = (pan + 1) * (Float.pi / 4)
            let cp = cosf(phi), sp = sinf(phi)
            let frontIdx = Int(azIndex(pan * effW))
            let fL: Float
            let fR: Float
            if vBoost > 1.001 {
                let midF = 0.5 * (lg + rg)
                let sideF = 0.5 * (lg - rg)
                fL = midF * vBoost + sideF
                fR = midF * vBoost - sideF
            } else {
                fL = lg; fR = rg
            }
            let dirSig = cp * fL + sp * fR

            // Preset-aware LTI / attenuation-only time-domain surround matrix (zero front ducking, zero pumping):
            // - .music:    front-anchored crisp stereo wrap (0.75*L - 0.25*R, centered vocal -6 dB IN-PHASE, full 90 Hz-20 kHz highs)
            // - .balanced: in-phase front focus ((L - 0.78*mid)*0.85, centered vocal -14.6 dB IN-PHASE, crisp highs & front vocal clarity)
            // - .cinema:   in-phase deep dialogue focus (-20 dB center) + attenuation-only L/R steering (zero inverted ghost!)
            let mid = (lg + rg) * 0.5
            let rawS = (lg - rg) * 0.70710678
            let panLeftAtt = 1.0 - 0.75 * max(Float(0), pan)
            let panRightAtt = 1.0 - 0.75 * max(Float(0), -pan)
            let backGate = max(panoMix * 0.55, max(Float(0), min(Float(1), (wideness - 0.35) / 0.35)) * (1 - abs(pan)))
            let preset = upmixPreset
            let rawSL: Float
            let rawSR: Float
            let rawSB = rawS * backGate * 1.8
            switch preset {
            case .music:
                rawSL = lg - 0.50 * mid
                rawSR = rg - 0.50 * mid
            case .balanced:
                rawSL = (lg - 0.78 * mid) * 0.85
                rawSR = (rg - 0.78 * mid) * 0.85
            case .cinema:
                rawSL = (lg - 0.92 * mid) * 1.20 * panLeftAtt
                rawSR = (rg - 0.92 * mid) * 1.20 * panRightAtt
            }
            let hpSL = Float(biquad(Double(rawSL), tdHpCoef, tdHpState))
            let hpSR = Float(biquad(Double(rawSR), tdHpCoef, tdHpState + 2))
            let hpSB = Float(biquad(Double(rawSB), tdHpCoef, tdHpState + 4))
            tdAirB += airA * (hpSB - tdAirB)

            let idx = Int(inCount - Int64(N)) & mask
            let ambRL: Float
            let ambRR: Float
            if preset == .cinema {
                tdAirL += airA * (hpSL - tdAirL)
                tdAirR += airA * (hpSR - tdAirR)
                ambRL = tdAirL
                ambRR = tdAirR
            } else {
                // Keep 90 Hz–20 kHz highs as crisp as Stereo (clean) for Music & Balanced.
                ambRL = hpSL
                ambRR = hpSR
            }
            let ambB = tdAirB

            for v in 0..<V {
                let rearSpk = lay.pointee.isRear[v]
                var y: Float = 0
                if !rearSpk {
                    // Front speakers play rock-steady stereo on pairs or asymmetric fronts; symmetric
                    // multi-front arrays keep full center/side pan steering.
                    if directFrontStereo {
                        y = lay.pointee.frontStereoL[v] * fL + lay.pointee.frontStereoR[v] * fR
                    } else {
                        let directness = 1 - 0.5 * wideness
                        let ste = lay.pointee.frontStereoL[v] * fL + lay.pointee.frontStereoR[v] * fR
                        let panSig = lay.pointee.pan[frontIdx * mv + v] * dirSig
                        y = directness * panSig + (1 - directness) * ste
                    }
                }
                pileTmp[v] = y
            }

            let gPile: Float
            if activePile {
                let detVal: Float
                if g > 1e-4 {
                    let invG = 1.0 / g
                    var sumSq: Float = 0
                    for v in 0..<V {
                        if lay.pointee.isRear[v] {
                            let azV = lay.pointee.azimuth[v]
                            let aSig = abs(azV) >= 165 ? ambB : (azV < 0 ? ambRL : ambRR)
                            let s = lay.pointee.rearGain[v] * aSig * invG
                            sumSq += s * s
                        } else {
                            let s = pileTmp[v] * invG
                            sumSq += s * s
                        }
                    }
                    detVal = (sumSq * 0.5).squareRoot()
                } else {
                    detVal = 0
                }
                gPile = stepPileupTamer(det: detVal, thresh: 0.72, ceil: 0.94)
                if gPile < minPileG { minPileG = gPile }
            } else {
                gPile = 1.0
            }

            ambRearRingL[idx] = ambRL * gPile
            ambRearRingR[idx] = ambRR * gPile
            ambRingL[idx] = ambB * gPile
            ambRingR[idx] = ambB * gPile
            for v in 0..<V {
                vring[v * ring + idx] = pileTmp[v] * gPile
            }

            let w = Int(inCount & Int64(N - 1))
            inHistL[w] = lg
            inHistR[w] = rg
            inCount += 1
            blockPanSum += pan
            blockWideSum += wideness
        }

        if activePile {
            updatePileupTelemetry(minGain: minPileG, n: n)
        } else {
            decayPileupTamer(n: n)
        }

        let avgPan = blockPanSum * invN
        let avgWide = blockWideSum * invN
        splatRadar(avgPan * effW, amount: min(1, blockPeak * (1 - 0.5 * avgWide)))
        if avgWide > 0.65 {
            radarDirect[18] = max(radarDirect[18], min(1, blockPeak * avgWide))
        }
        radarAmbience = 0.85 * radarAmbience + 0.15 * min(1, avgWide * 1.2)
        hopCounter = 0
    }

    /// Time-domain 360° circling test signal (zero FFT, zero latency).
    private func renderOrbitTimeDomain(_ lay: UnsafeMutablePointer<UpmixLayout>, _ n: Int,
                                       _ m0: Float, _ mt: Float, _ ip: inout Float) {
        let V = lay.pointee.count
        guard V > 0 else { inCount += Int64(n); return }
        let invN = 1 / Float(n)
        let ring = RenderState.ringSize
        let degPerSample = Float(360.0 / (rtRate * 5.0))
        for rb in 0..<RenderState.radarBins { radarDirect[rb] *= 0.85 }
        for i in 0..<n {
            let g = m0 + (mt - m0) * Float(i) * invN
            let l = scratchL[i]
            ip = max(ip, abs(l))
            orbitAzimuth += degPerSample
            if orbitAzimuth >= 360 { orbitAzimuth -= 360 }
            let oi = Int(azIndex(orbitAzimuth))
            let idx = Int(inCount - Int64(N)) & mask
            let lg = l * g
            for v in 0..<V {
                vring[v * ring + idx] = lay.pointee.pan[oi * mv + v] * lg
            }
            inCount += 1
        }
        splatRadar(orbitAzimuth, amount: 1.0)
        radarAmbience *= 0.85
        hopCounter = 0
    }

    // MARK: Clean stereo & Discrete ITU-R BS.775 Folddown

    /// Phase-pure ITU-R BS.775 stereo folddown of the discrete channels in `mcIn` into `dstL/dstR`: used for
    /// `Stereo (clean)` on a discrete 5.1/7.1/7.1.4 stream and for the A/B Original of a discrete stream.
    /// Coefficients: front L/R 1.0, centre 0.707 to both, surrounds / rears / heights 0.707 to their side,
    /// a back-centre (±180°) or overhead-centre channel 0.5 to both, LFE 0.5 to both (when `includeLFE`).
    /// The whole fold is then normalized by the power sum of the weights feeding the busier side (5.1: -3 dB,
    /// 7.1.4: -5.4 dB), so the full downmix stays near the level of a stereo mix and dialogue sits at -6 dB per
    /// side instead of piling up to +13 dB. `dstL/dstR` may be `scratchL/R` (mcIn is the source).
    private func foldDownDiscrete(_ n: Int, into dstL: UnsafeMutablePointer<Float>, _ dstR: UnsafeMutablePointer<Float>,
                                  includeLFE: Bool) {
        dstL.update(repeating: 0, count: n)
        dstR.update(repeating: 0, count: n)
        let maxF = RenderState.maxFrames
        let countC = min(chCount, RenderState.maxInputChannels)
        let unusedKind = ChannelKind.unused.rawValue
        let lfeKind = ChannelKind.lfe.rawValue
        let norm = foldNorm()

        for j in 0..<countC {
            let kind = chKind[j]
            if kind == unusedKind { continue }
            let src = mcIn + j * maxF
            if kind == lfeKind {
                if includeLFE {
                    let w = Float(0.5) * chGain[j] * norm
                    for i in 0..<n { let v = src[i] * w; dstL[i] += v; dstR[i] += v }
                }
                continue
            }
            let (wl0, wr0) = foldWeights(j)
            let wl = wl0 * chGain[j] * norm, wr = wr0 * chGain[j] * norm
            if wl != 0 && wr != 0 {
                for i in 0..<n { let x = src[i]; dstL[i] += x * wl; dstR[i] += x * wr }
            } else if wl != 0 {
                for i in 0..<n { dstL[i] += src[i] * wl }
            } else if wr != 0 {
                for i in 0..<n { dstR[i] += src[i] * wr }
            }
        }
    }

    /// The folddown's normalization: 1 / sqrt(power sum of the weights feeding the busier side).
    private func foldNorm() -> Float {
        var sumL: Float = 0, sumR: Float = 0
        for j in 0..<min(chCount, RenderState.maxInputChannels) {
            let kind = chKind[j]
            if kind == ChannelKind.unused.rawValue || kind == ChannelKind.lfe.rawValue { continue }
            let (wl, wr) = foldWeights(j)
            sumL += wl * wl
            sumR += wr * wr
        }
        return 1 / max(1, max(sumL, sumR)).squareRoot()
    }

    /// dst = smoothstep(x) * fold + (1 - smoothstep(x)) * base, x ramping xf0 -> xf1 (1 = all folddown).
    /// `dst` may alias `base`.
    private func blendFold(_ n: Int, base bL: UnsafeMutablePointer<Float>, _ bR: UnsafeMutablePointer<Float>,
                           into dL: UnsafeMutablePointer<Float>, _ dR: UnsafeMutablePointer<Float>, _ xf0: Float, _ xf1: Float) {
        if xf0 >= 1 && xf1 >= 1 {
            dL.update(from: foldL, count: n)
            dR.update(from: foldR, count: n)
            return
        }
        let invN = 1 / Float(n)
        for i in 0..<n {
            let x = xf0 + (xf1 - xf0) * Float(i) * invN
            let w = x * x * (3 - 2 * x)
            dL[i] = w * foldL[i] + (1 - w) * bL[i]
            dR[i] = w * foldR[i] + (1 - w) * bR[i]
        }
    }

    /// Static A/B makeup for Original on a discrete stream: processed power over Original's power for
    /// uncorrelated unit-power channels (as `powBalanced` does for stereo music). Processed = each main
    /// channel's power over the virtual speakers (or the folddown in Stereo (clean)); Original = the BS.775
    /// folddown on the built-in speaker's `origChannels` (1: left only). Clamped to -6 ... +8 dB: the folddown
    /// is normalized down (5.1 -3 dB, 7.1.4 -5.4 dB) and a whole movie mix lands on one speaker, so it needs
    /// +4 dB (5.1) to +7 dB (7.1.4) to match; the per-speaker limiter still guards the peaks.
    private func discreteOriginalMakeup(_ lay: UnsafeMutablePointer<UpmixLayout>, origChannels: Int, stereoClean: Bool) -> Float {
        let V = lay.pointee.count
        let countC = min(chCount, RenderState.maxInputChannels)
        let norm = foldNorm()
        var procP: Float = 0, origP: Float = 0
        for j in 0..<countC {
            let kind = chKind[j]
            if kind == ChannelKind.unused.rawValue || kind == ChannelKind.lfe.rawValue { continue }
            let (wl, wr) = foldWeights(j)
            let g2 = chGain[j] * chGain[j]
            let foldP = (wl * wl + (origChannels >= 2 ? wr * wr : 0)) * g2 * norm * norm
            origP += foldP
            if stereoClean {
                var p: Float = 0
                for v in 0..<V {
                    let a = lay.pointee.stereoL[v] * wl + lay.pointee.stereoR[v] * wr
                    p += a * a
                }
                procP += p * g2 * norm * norm
            } else {
                for v in 0..<V { let g = discreteGain(lay, j, v); procP += g * g }
            }
        }
        if stereoClean && levelMatchModes { procP *= lay.pointee.makeupStereo * lay.pointee.makeupStereo }
        guard procP > 1e-9, origP > 1e-9 else { return 1 }
        return max(0.5011872, min(2.5118864, (procP / origP).squareRoot()))
    }

    /// Clears the 3D upmix's envelopes and filters before it starts after discrete / Stereo (clean).
    private func resetUpmixEnvelopes() {
        tdEL = 0; tdER = 0; tdEM = 0; tdES = 0
        tdAirL = 0; tdAirR = 0; tdAirB = 0
        tdHpState.update(repeating: 0, count: 6)
    }

    /// BS.775 folddown weights (to L, to R) for discrete channel `j` (gain excluded).
    @inline(__always)
    private func foldWeights(_ j: Int) -> (Float, Float) {
        let az = chAzimuth[j]
        let a = abs(az)
        let isRearOrOH = chKind[j] == ChannelKind.overhead.rawValue || a >= 65
        if a < 5 {
            // Front centre (or top-centre): -3 dB to both sides (-6 dB for an overhead centre).
            let w: Float = isRearOrOH ? 0.5 : 0.70710678
            return (w, w)
        }
        if a > 175 {
            // Back centre (±180°): rear weight, split equally to both sides.
            return (0.5, 0.5)
        }
        let w: Float = isRearOrOH ? 0.70710678 : 1.0
        return az < 0 ? (w, 0) : (0, w)
    }

    /// Each speaker plays plain L, R or both at full level: no frequency-domain processing at all.
    private func renderDirectStereo(_ lay: UnsafeMutablePointer<UpmixLayout>, _ n: Int, _ m0: Float, _ mt: Float, _ ip: inout Float) {
        let V = lay.pointee.count
        let invN = 1 / Float(n)
        var pkL: Float = 0, pkR: Float = 0
        for i in 0..<n {
            let g = m0 + (mt - m0) * Float(i) * invN
            let l = scratchL[i], r = scratchR[i]
            ip = max(ip, abs(l), abs(r))
            pkL = max(pkL, abs(l)); pkR = max(pkR, abs(r))
            let idx = Int(inCount - Int64(N)) & mask
            for v in 0..<V {
                vring[v * RenderState.ringSize + idx] = (lay.pointee.stereoL[v] * l + lay.pointee.stereoR[v] * r) * g
            }
            let w = Int(inCount & Int64(N - 1))
            inHistL[w] = l * g
            inHistR[w] = r * g
            inCount += 1
        }
        for rb in 0..<RenderState.radarBins { radarDirect[rb] *= 0.85 }
        radarDirect[33] = max(radarDirect[33], min(1, pkL)) // -30°
        radarDirect[3] = max(radarDirect[3], min(1, pkR))   // +30°
        radarAmbience *= 0.85
        hopCounter = 0
    }

    // MARK: Discrete surround

    /// Gain of discrete channel `j` on virtual speaker `v` (before the side / height processing).
    @inline(__always)
    private func discreteGain(_ lay: UnsafeMutablePointer<UpmixLayout>, _ j: Int, _ v: Int) -> Float {
        let kind = chKind[j]
        let az = chAzimuth[j]
        if kind == ChannelKind.speaker.rawValue {
            var g = lay.pointee.pan[Int(azIndex(az)) * mv + v] * chGain[j]
            if abs(az) < 5 { g *= lay.pointee.vocalBoostLin }
            else if abs(az) >= 65 { g *= lay.pointee.discreteSurroundLevel }
            return g
        } else if kind == ChannelKind.lfe.rawValue {
            // LFE to every speaker when bass management is off (120 Hz LR4 low-passed first).
            return 1.4 / Float(max(1, lay.pointee.count)).squareRoot() * chGain[j]
        } else if kind == ChannelKind.overhead.rawValue {
            // Heights play at their own azimuth (a top-centre channel from every speaker). No front/rear
            // mirror leak: it was lopsided on asymmetric layouts.
            if abs(az) < 1 { return chGain[j] / Float(max(1, lay.pointee.count)).squareRoot() }
            var g = lay.pointee.pan[Int(azIndex(az)) * mv + v] * chGain[j]
            if abs(az) >= 65 { g *= lay.pointee.discreteSurroundLevel }
            return g
        }
        return 0
    }

    /// Side channel (ear-level, 60°-120°) for the rear-share decorrelator: 0 = left, 1 = right, -1 = none.
    @inline(__always)
    private func sideIndex(_ j: Int) -> Int {
        guard chKind[j] == ChannelKind.speaker.rawValue else { return -1 }
        let a = abs(chAzimuth[j])
        guard a >= 60 && a <= 120 else { return -1 }
        return chAzimuth[j] < 0 ? 0 : 1
    }

    /// Real 5.1 / 7.1 / 7.1.4 input (and built-in Channel Walk):
    /// - Ear-level channels pan directly via layout-aware `pan` (no smear on any front speaker).
    /// - Side channels (60°-120°): the rear speakers' share runs through a 0.4 ms all-pass (wider, steadier
    ///   MacBook + rear phantom side); the front share is untouched.
    /// - `.overhead` heights (`Ltf/Rtf/Ltr/Rtr`): 120 Hz HPF unless bass management already high-passed them,
    ///   a Blauert directional-band air curve (-1.5 dB @ 5 kHz, +2 dB @ 7.5-8 kHz), then a 2-stage short
    ///   all-pass so they don't sum coherently with the bed channel on the same speaker; panned at their azimuth.
    /// - LFE (bass management off): 120 Hz LR4 low-pass, then every speaker.
    private func renderDiscrete(_ lay: UnsafeMutablePointer<UpmixLayout>, _ n: Int, _ m0: Float, _ mt: Float) {
        let V = lay.pointee.count
        guard V > 0 else { inCount += Int64(n); return }
        let maxF = RenderState.maxFrames
        let countC = min(chCount, RenderState.maxInputChannels)

        // Heights, in place: (HPF) -> 5.3 kHz dip -> 7.6 kHz air. No decorrelation (see hgtCoef).
        let hHP = hgtCoef, hDip = hgtCoef + 5, hAir = hgtCoef + 10
        let hpfHeights = !bmHighPassedBlock
        for j in 0..<countC where chKind[j] == ChannelKind.overhead.rawValue {
            let sig = mcIn + j * maxF
            let eqS = hgtEqState + j * 6
            if !hpfHeights { eqS[0] = 0; eqS[1] = 0 }
            for i in 0..<n {
                let x0 = sig[i]
                var x = Double(x0.isFinite ? x0 : 0)
                if hpfHeights { x = biquad(x, hHP, eqS) }
                sig[i] = Float(biquad(biquad(x, hDip, eqS + 2), hAir, eqS + 4))
            }
        }

        // LFE: with bass management off it plays from every speaker, so band-limit it to 120 Hz (LR4).
        // (Bass management zeroes it after taking it to the bass lane; the filter then just rings out.)
        for j in 0..<countC where chKind[j] == ChannelKind.lfe.rawValue {
            let sig = mcIn + j * maxF
            let z = lfeOffState + j * 4
            for i in 0..<n {
                let x0 = sig[i]
                sig[i] = Float(lr4(Double(x0.isFinite ? x0 : 0), lfeOffCoef, z))
            }
        }

        // Channel -> virtual-speaker mix matrix.
        for j in 0..<countC {
            for v in 0..<V { mix[j * mv + v] = discreteGain(lay, j, v) }
        }

        // Update radar telemetry for discrete channels.
        for rb in 0..<RenderState.radarBins { radarDirect[rb] *= 0.85 }
        for j in 0..<countC where chKind[j] == ChannelKind.speaker.rawValue || chKind[j] == ChannelKind.overhead.rawValue {
            splatRadar(chAzimuth[j], amount: min(1, inChPeak[j] * 1.4))
        }
        radarAmbience *= 0.85

        let gs = RenderState.sideAPFGain
        let sm = sideAPFMask
        let sd = Int(sideAPFDelay)
        let invN = 1 / Float(n)
        let isWalk = source == .channelWalk
        var minPileG: Float = 1.0
        for i in 0..<n {
            let g = m0 + (mt - m0) * Float(i) * invN
            let idx = Int(inCount - Int64(N)) & mask   // zero added STFT latency
            var busPeak: Float = 0
            var sumSq: Float = 0
            for v in 0..<V {
                var acc: Float = 0
                for j in 0..<countC {
                    let mg = mix[j * mv + v]
                    if mg != 0 { acc += mg * mcIn[j * maxF + i] }
                }
                let rawA = abs(acc)
                if rawA > busPeak { busPeak = rawA }
                sumSq += acc * acc
                if lay.pointee.isRear[v] {
                    // Rear speaker: the whole feed through one all-pass (see sideAPFBuf).
                    let b = sideAPFBuf + v * RenderState.sideAPFCap
                    var p = Int(sideAPFPos[v])
                    let wd = b[(p - sd) & sm]
                    let w = acc + gs * wd
                    b[p] = w
                    p = (p + 1) & sm
                    sideAPFPos[v] = Int32(p)
                    acc = wd - gs * w
                }
                pileTmp[v] = acc
            }
            let gp: Float
            if isWalk {
                gp = 1.0
            } else {
                let roomNorm = (sumSq * 0.5).squareRoot()
                let det = max(busPeak, roomNorm * 0.85)
                let gPile = stepPileupTamer(det: det, thresh: 0.65, ceil: 0.92)
                if gPile < minPileG { minPileG = gPile }
                gp = gPile
            }
            for v in 0..<V {
                vring[v * RenderState.ringSize + idx] = pileTmp[v] * gp * g
            }
            // Keep the upmixer's history fresh so switching back is seamless.
            let w = Int(inCount & Int64(N - 1))
            inHistL[w] = mcIn[i] * g
            inHistR[w] = mcIn[maxF + i] * g
            inCount += 1
        }
        if isWalk {
            decayPileupTamer(n: n)
        } else {
            updatePileupTelemetry(minGain: minPileG, n: n)
        }
        hopCounter = 0
    }

    // MARK: Sources

    @inline(__always)
    private func nextPink() -> Float {
        pink.seed = pink.seed &* 1664525 &+ 1013904223
        let white = Float(pink.seed >> 8) / Float(1 << 23) - 1
        pink.b0 = 0.99765 * pink.b0 + white * 0.0990460
        pink.b1 = 0.96300 * pink.b1 + white * 0.2965164
        pink.b2 = 0.57000 * pink.b2 + white * 1.0526913
        return (pink.b0 + pink.b1 + pink.b2 + white * 0.1848) * 0.11
    }

    func resetSurroundBridge() {
        mcBridgeWritePos = 0
        mcBridgeReadPos = 0
        mcBridgePrimed = false
        mcBridgeErrLP = 0
        mcBridgeChannels = 0
        mcBridgeFadeInRem = 0
        mcBridgeUnderruns = 0
        mcBridgeOverruns = 0
        mcBridgeRing.update(repeating: 0, count: RenderState.mcBridgeCap * RenderState.maxInputChannels)
        mcBridgeLastSample.update(repeating: 0, count: RenderState.maxInputChannels)
        OSMemoryBarrier()
    }

    /// Real-time producer callback from a dedicated surround virtual input device IOProc (e.g. SpeakerSync.driver).
    /// Zero allocations, zero locks, zero ARC.
    func pushSurroundInput(_ inData: UnsafePointer<AudioBufferList>) {
        let inp = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        guard inp.count > 0 else { return }
        if inp.count == 1 || Int(inp[0].mNumberChannels) > 1 {
            guard let raw = inp[0].mData else { return }
            let bufCh = max(1, Int(inp[0].mNumberChannels))
            let frames = Int(inp[0].mDataByteSize) / (MemoryLayout<Float>.size * bufCh)
            pushSurroundInterleaved(raw.assumingMemoryBound(to: Float.self), frames: frames, channels: bufCh)
            return
        }
        let bMask = RenderState.mcBridgeMask
        let bCap = RenderState.mcBridgeCap
        let wPos = mcBridgeWritePos
        let ch = min(inp.count, RenderState.maxInputChannels)
        guard inp[0].mData != nil else { return }
        let m = min(bCap / 2, Int(inp[0].mDataByteSize) / MemoryLayout<Float>.size)
        guard m > 0 else { return }
        for j in 0..<RenderState.maxInputChannels {
            let ring = mcBridgeRing + j * bCap
            if j < ch, let raw = inp[j].mData {
                let p = raw.assumingMemoryBound(to: Float.self)
                let cnt = min(m, Int(inp[j].mDataByteSize) / MemoryLayout<Float>.size)
                for i in 0..<cnt {
                    let v = p[i]
                    ring[Int(wPos + Int64(i)) & bMask] = v.isFinite ? v : 0
                }
                for i in cnt..<m {
                    ring[Int(wPos + Int64(i)) & bMask] = 0
                }
            } else {
                for i in 0..<m {
                    ring[Int(wPos + Int64(i)) & bMask] = 0
                }
            }
        }
        OSMemoryBarrier()
        mcBridgeChannels = Int32(ch)
        mcBridgeWritePos = wPos + Int64(m)
    }

    /// Lock-free single-producer push of packed interleaved Float32 surround frames into `mcBridgeRing`.
    func pushSurroundInterleaved(_ samples: UnsafePointer<Float>, frames: Int, channels: Int) {
        let bCap = RenderState.mcBridgeCap
        let bMask = RenderState.mcBridgeMask
        let m = min(bCap / 2, frames)
        let bufCh = max(1, channels)
        guard m > 0 else { return }
        let ch = min(bufCh, RenderState.maxInputChannels)
        let wPos = mcBridgeWritePos
        for j in 0..<RenderState.maxInputChannels {
            let ring = mcBridgeRing + j * bCap
            if j < ch {
                for i in 0..<m {
                    let v = samples[i * bufCh + j]
                    ring[Int(wPos + Int64(i)) & bMask] = v.isFinite ? v : 0
                }
            } else {
                for i in 0..<m {
                    ring[Int(wPos + Int64(i)) & bMask] = 0
                }
            }
        }
        OSMemoryBarrier()
        mcBridgeChannels = Int32(ch)
        mcBridgeWritePos = wPos + Int64(m)
    }

    /// Lock-free single-producer push of silence into `mcBridgeRing` so paused playback drains cleanly
    /// instead of re-looping stale samples.
    func pushSurroundSilence(frames: Int, channels: Int = RenderState.maxInputChannels) {
        let bCap = RenderState.mcBridgeCap
        let bMask = RenderState.mcBridgeMask
        let m = min(bCap / 2, frames)
        guard m > 0 else { return }
        let ch = min(max(1, channels), RenderState.maxInputChannels)
        let wPos = mcBridgeWritePos
        for j in 0..<RenderState.maxInputChannels {
            let ring = mcBridgeRing + j * bCap
            for i in 0..<m {
                ring[Int(wPos + Int64(i)) & bMask] = 0
            }
        }
        OSMemoryBarrier()
        mcBridgeChannels = Int32(ch)
        mcBridgeWritePos = wPos + Int64(m)
    }

    private func fillSource(_ inData: UnsafePointer<AudioBufferList>, _ n: Int) {
        switch source {
        case .tap:
            let inp = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            let first = tapInputBuffer
            if inp.count > first, let d0 = inp[first].mData {
                let ch = Int(inp[first].mNumberChannels)
                let p0 = d0.assumingMemoryBound(to: Float.self)
                let avail = Int(inp[first].mDataByteSize) / MemoryLayout<Float>.size / max(ch, 1)
                let m = min(n, avail)
                if ch >= 2 {
                    for i in 0..<m { scratchL[i] = p0[i * ch]; scratchR[i] = p0[i * ch + 1] }
                } else if inp.count > first + 1, let d1 = inp[first + 1].mData {
                    let p1 = d1.assumingMemoryBound(to: Float.self)
                    for i in 0..<m { scratchL[i] = p0[i]; scratchR[i] = p1[i] }
                } else {
                    for i in 0..<m { scratchL[i] = p0[i]; scratchR[i] = p0[i] }
                }
                if m < n { for i in m..<n { scratchL[i] = 0; scratchR[i] = 0 } }
            } else {
                scratchL.update(repeating: 0, count: n)
                scratchR.update(repeating: 0, count: n)
            }
        case .file:
            scratchL.update(repeating: 0, count: n)
            scratchR.update(repeating: 0, count: n)
            guard filePlaying, os_unfair_lock_trylock(fileLock) else { return }
            if let l = fileL, let r = fileR, fileLen > 0 {
                for i in 0..<n {
                    scratchL[i] = l[filePos]
                    scratchR[i] = r[filePos]
                    filePos += 1
                    if filePos >= fileLen { filePos = 0 }
                }
            }
            os_unfair_lock_unlock(fileLock)
        case .multichannel:
            let maxF = RenderState.maxFrames
            var surroundEnergy: Float = 0, frontEnergy: Float = 0
            if useSurroundBridge {
                OSMemoryBarrier()
                let wPos = mcBridgeWritePos
                let ch = min(Int(mcBridgeChannels), RenderState.maxInputChannels)
                let minSafeTarget = n + max(1024, n)
                let target = Double(max(minSafeTarget, min(RenderState.mcBridgeCap / 2, surroundBridgeTargetFill)))
                let fill = Double(wPos) - mcBridgeReadPos
                let fadeLen = max(16, min(n, Int((0.003 * rtRate).rounded())))
                if !mcBridgePrimed {
                    if fill >= target + 64 {
                        mcBridgeReadPos = Double(wPos) - target
                        mcBridgePrimed = true
                        mcBridgeErrLP = 0
                        mcBridgeFadeInRem = Int32(fadeLen)
                    } else {
                        scratchL.update(repeating: 0, count: n)
                        scratchR.update(repeating: 0, count: n)
                        mcIn.update(repeating: 0, count: RenderState.maxInputChannels * maxF)
                        mcBridgeLastSample.update(repeating: 0, count: RenderState.maxInputChannels)
                        for j in 0..<RenderState.maxInputChannels { inChPeak[j] *= 0.85 }
                        return
                    }
                }
                let avail = Double(wPos) - mcBridgeReadPos
                if avail < Double(n) * 1.002 + 2 {
                    // Underrun: fade out over ~3 ms from the last output sample, reset to writer head, and unprime cleanly.
                    mcBridgeUnderruns += 1
                    let invF = 1.0 / Float(fadeLen)
                    for j in 0..<RenderState.maxInputChannels {
                        let dst = mcIn + j * maxF
                        let last = mcBridgeLastSample[j]
                        if abs(last) > 1e-7 {
                            for i in 0..<fadeLen { dst[i] = last * Float(fadeLen - 1 - i) * invF }
                            if fadeLen < n { (dst + fadeLen).update(repeating: 0, count: n - fadeLen) }
                        } else {
                            dst.update(repeating: 0, count: n)
                        }
                        mcBridgeLastSample[j] = 0
                        inChPeak[j] *= 0.85
                    }
                    scratchL.update(from: mcIn, count: n)
                    scratchR.update(from: mcIn + maxF, count: n)
                    mcBridgeReadPos = Double(wPos)
                    mcBridgePrimed = false
                    mcBridgeErrLP = 0
                    mcBridgeFadeInRem = 0
                    return
                }
                var hadOverrun = false
                var oldPos = mcBridgeReadPos
                var canReadOld = false
                if avail > target + 2048 || avail > Double(RenderState.mcBridgeCap - 512) {
                    // Overrun / stall backlog: skip ahead to target fill with a ~3 ms crossfade.
                    mcBridgeOverruns += 1
                    oldPos = mcBridgeReadPos
                    canReadOld = (Double(wPos) - oldPos) < Double(RenderState.mcBridgeCap - fadeLen - 4)
                    mcBridgeReadPos = Double(wPos) - target
                    mcBridgeErrLP = 0
                    hadOverrun = true
                }
                let err = (Double(wPos) - mcBridgeReadPos) - target
                let alpha = min(1.0, Double(n) / max(rtRate * 0.5, 1.0))
                mcBridgeErrLP += alpha * (err - mcBridgeErrLP)
                let step = max(0.9985, min(1.0015, 1.0 + mcBridgeErrLP * 1.5e-5))
                let bMask = RenderState.mcBridgeMask
                let bCap = RenderState.mcBridgeCap
                let fadeInStart = Int(mcBridgeFadeInRem)
                for j in 0..<RenderState.maxInputChannels {
                    let dst = mcIn + j * maxF
                    var pk: Float = 0
                    if j < ch {
                        let ring = mcBridgeRing + j * bCap
                        for i in 0..<n {
                            let pos = mcBridgeReadPos + Double(i) * step
                            let idx0 = Int(pos)
                            let frac = Float(pos - Double(idx0))
                            let a = ring[idx0 & bMask]
                            let b = ring[(idx0 + 1) & bMask]
                            var x = a + (b - a) * frac
                            if hadOverrun && i < fadeLen {
                                let oldVal: Float
                                if canReadOld {
                                    let oPos = oldPos + Double(i) * step
                                    let oIdx0 = Int(oPos)
                                    let oFrac = Float(oPos - Double(oIdx0))
                                    let oa = ring[oIdx0 & bMask]
                                    let ob = ring[(oIdx0 + 1) & bMask]
                                    oldVal = oa + (ob - oa) * oFrac
                                } else {
                                    oldVal = mcBridgeLastSample[j]
                                }
                                let w = Float(i + 1) / Float(fadeLen)
                                x = oldVal * (1.0 - w) + x * w
                            }
                            if fadeInStart > 0 && i < fadeInStart {
                                let rem = fadeInStart - i
                                let ramp = Float(max(0, fadeLen - rem)) / Float(fadeLen)
                                x *= ramp
                            }
                            dst[i] = x
                            pk = max(pk, abs(x))
                        }
                        mcBridgeLastSample[j] = n > 0 ? dst[n - 1] : 0
                    } else {
                        dst.update(repeating: 0, count: n)
                        mcBridgeLastSample[j] = 0
                    }
                    inChPeak[j] = max(pk, inChPeak[j] * 0.85)
                    if j >= 2 && j < chCount && chKind[j] != ChannelKind.unused.rawValue { surroundEnergy = max(surroundEnergy, pk) }
                    if j < 2 { frontEnergy = max(frontEnergy, pk) }
                }
                mcBridgeFadeInRem = Int32(max(0, fadeInStart - n))
                mcBridgeReadPos += Double(n) * step
            } else {
                let inp = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
                let bi = surroundInputBuffer
                guard bi >= 0, inp.count > bi, let d = inp[bi].mData else {
                    scratchL.update(repeating: 0, count: n)
                    scratchR.update(repeating: 0, count: n)
                    mcIn.update(repeating: 0, count: RenderState.maxInputChannels * maxF)
                    return
                }
                let ch = Int(inp[bi].mNumberChannels)
                let p = d.assumingMemoryBound(to: Float.self)
                let m = min(n, Int(inp[bi].mDataByteSize) / MemoryLayout<Float>.size / max(ch, 1))
                for j in 0..<RenderState.maxInputChannels {
                    let dst = mcIn + j * maxF
                    var pk: Float = 0
                    if j < ch {
                        for i in 0..<m { let x = p[i * ch + j]; dst[i] = x; pk = max(pk, abs(x)) }
                        if m < n { (dst + m).update(repeating: 0, count: n - m) }
                    } else {
                        dst.update(repeating: 0, count: n)
                    }
                    inChPeak[j] = max(pk, inChPeak[j] * 0.85)
                    if j >= 2 && j < chCount && chKind[j] != ChannelKind.unused.rawValue { surroundEnergy = max(surroundEnergy, pk) }
                    if j < 2 { frontEnergy = max(frontEnergy, pk) }
                }
            }
            scratchL.update(from: mcIn, count: n)
            scratchR.update(from: mcIn + maxF, count: n)
            if surroundEnergy > 3e-4 {          // about -70 dBFS
                silentSurroundFrames = 0
                discreteActive = true
                mcSeenDiscrete = true
            } else if !mcSeenDiscrete {
                // L/R-only since the stream started: stay on (or return to) the 3D upmix.
                silentSurroundFrames += n
                if silentSurroundFrames > Int(RenderState.discreteReleaseSec * rtRate) { discreteActive = false }
            } else if frontEnergy > 3e-4 {
                // A movie's stereo-only scene (or music after a film): only a long, audible L/R-only stretch
                // switches to the 3D upmix. Pauses (all channels silent) neither count nor reset the hold.
                silentSurroundFrames += n
                if silentSurroundFrames > Int(RenderState.discreteHoldSec * rtRate) {
                    discreteActive = false
                    mcSeenDiscrete = false
                }
            }
        case .channelWalk:
            let maxF = RenderState.maxFrames
            let cnt = max(1, Int(walkCount))
            for j in 0..<RenderState.maxInputChannels {
                (mcIn + j * maxF).update(repeating: 0, count: n)
                inChPeak[j] *= 0.85
            }
            let stepFrames = max(Int64(1), Int64((1.5 * rtRate).rounded()))
            let activeFrames = Int64((1.30 * rtRate).rounded())
            let fadeFrames = max(Int64(1), Int64((0.05 * rtRate).rounded()))
            let twoPiOverSR = 2 * Double.pi / rtRate
            let birds = testSoundMode == 2
            for i in 0..<n {
                let idx = Int((walkPos / stepFrames) % Int64(cnt))
                let rem = walkPos % stepFrames
                var sample: Float = 0
                if rem < activeFrames {
                    let env: Float
                    if rem < fadeFrames { env = Float(rem) / Float(fadeFrames) }
                    else if rem > activeFrames - fadeFrames { env = Float(activeFrames - rem) / Float(fadeFrames) }
                    else { env = 1 }
                    let kind = walkKind[idx]
                    if kind == ChannelKind.lfe.rawValue {
                        // 60 Hz sub-bass pulse (2 beats per step) so you feel LFE cleanly.
                        let tSec = Double(rem) / rtRate
                        let pulse = Float(0.55 + 0.45 * sin(2 * Double.pi * 2.5 * tSec))
                        sample = Float(sin(walkPhase)) * 0.35 * env * pulse
                        walkPhase += 60.0 * twoPiOverSR
                        if walkPhase > 2 * Double.pi { walkPhase -= 2 * Double.pi }
                    } else {
                        if rem == 0 || idx != walkLastStep {
                            walkLastStep = idx
                            let m: TestSound.Mode = birds ? .birds : (kind == ChannelKind.overhead.rawValue ? .locate : .gentle)
                            walkSound.start(mode: m, slot: idx)
                        }
                        sample = walkSound.next() * 0.85 * env
                    }
                } else if rem == activeFrames {
                    walkPhase = 0
                }
                mcIn[idx * maxF + i] = sample
                inChPeak[idx] = max(inChPeak[idx], abs(sample))
                testChannelIndex = Int32(idx)
                testChannelAzimuth = walkAz[idx]
                testChannelIsLFE = walkKind[idx] == ChannelKind.lfe.rawValue
                testChannelIsOverhead = walkKind[idx] == ChannelKind.overhead.rawValue
                walkPos += 1
            }
            scratchL.update(from: mcIn, count: n)
            scratchR.update(from: mcIn + maxF, count: n)
        case .noise, .orbit:
            let birds = testSoundMode == 2
            for i in 0..<n {
                let v = orbitSound.next(birds: birds)
                scratchL[i] = v
                scratchR[i] = v
            }
        case .silence:
            scratchL.update(repeating: 0, count: n)
            scratchR.update(repeating: 0, count: n)
        }
    }

    // MARK: Per-speaker output & per-speaker O(1) Lookahead Brickwall Limiter

    /// O(1) 5 ms lookahead brickwall limiter, one per speaker. A speaker's channels share one gain
    /// (L/R image of a stereo pair stays put); speakers are independent, because each plays the music at
    /// its own sync delay and a cross-speaker link applied in wall-clock time would duck the others at the
    /// wrong moment. Ceilings: wired -0.5 dBFS, Bluetooth -1.0 dBFS.
    private func applyGlobalLookaheadLimiter(n: Int) {
        let L = limiterLookaheadFrames
        let lMask = limMask
        let holdLen = Int32(limHoldSamples)
        let rel = limReleaseCoef
        let invL = 1.0 / Double(L)
        let maxF = RenderState.maxFrames
        let cap = RenderState.limCap
        let wStart = Int(limWritePos)
        let sStart = limSampleIdx
        var minG: Float = 1.0

        // Channels that stopped feeding the limiter (slot silenced by A/B bypass, identify noise,
        // muting, layout change) get their delay lines cleared now, so they never replay stale audio
        // when they come back; a speaker that comes back starts with a clean detector.
        for s in 0..<RenderState.maxSlots {
            let nowCh = Int(slotActiveCh[s]), prev = Int(limPrevCh[s])
            if nowCh < prev {
                let dBase = limDelay + s * RenderState.maxLimChannels * cap
                for c in nowCh..<prev { (dBase + c * cap).update(repeating: 0, count: cap) }
            }
            if prev == 0 && nowCh > 0 { resetSlotLimiter(s) }
            limPrevCh[s] = Int32(nowCh)
        }

        // True 5.0 ms (L = limiterLookaheadFrames) O(1) lookahead bass excursion limiter running in lockstep
        // with the per-speaker brickwall limiter: eliminates rising-edge waveshaping crackle even at +24 dB.
        do {
            let prot = bmProtection
            let thresh: Float
            let ceiling: Float
            if bmCeilingLin > 1e-5 {
                ceiling = bmCeilingLin
                thresh = ceiling * (prot == 1 ? 0.72 : 0.65)
            } else {
                let bs = Int(bmSlotReady ? bmSlotIdx : bassSlot)
                let rawSlotG: Float = (bs >= 0 && bs < RenderState.maxSlots) ? snapGain[bs] : 1
                let slotHeadroom: Float = rawSlotG > 1e-4 ? max(0.45, min(1.0, powf(rawSlotG, 0.40))) : 1.0
                thresh = (prot == 1 ? 0.62 : 0.56) * slotHeadroom
                ceiling = (prot == 1 ? 0.90 : 0.72) * slotHeadroom
            }
            let head: Float = max(1e-4, ceiling - thresh)
            let excScale: Float = prot == 1 ? 1.35 : 1.85
            let excHz = max(45.0, min(72.0, bmSubsonicHz * 1.10))
            let excA = Float(1.0 - exp(-2.0 * Double.pi * excHz / rtRate))
            let bmHoldLen = Int32((0.024 * rtRate).rounded())
            let bmCRel = Float(1.0 - exp(-1.0 / ((prot == 1 ? 0.180 : 0.220) * rtRate)))
            let slowAtk = Float(1.0 - exp(-1.0 / (0.060 * rtRate)))
            let slowRel = Float(1.0 - exp(-1.0 / (0.850 * rtRate)))

            var bmW = wStart
            var bmS = sStart
            var dqH = Int(bmDequeHead), dqT = Int(bmDequeTail)
            var bPos = Int(bmBoxPos)
            var bSum = bmBoxSum
            var cEnv = bmCompEnv, sEnv = bmSlowEnv, hRem = bmHoldRem, eLP = bmExcLP
            var subPk: Float = 0

            for i in 0..<n {
                var x: Float = bmSlotReady ? bmSlotBuf[i] : 0
                if !x.isFinite { x = 0 }
                bmDelay[bmW] = x

                let det: Float
                if prot > 0 && bmSlotReady {
                    eLP += excA * (x - eLP)
                    det = max(abs(x), excScale * abs(eLP))
                } else {
                    eLP = 0
                    det = 0
                }

                while dqH != dqT {
                    let back = (dqT - 1) & lMask
                    if bmDequeVal[back] <= det { dqT = back } else { break }
                }
                bmDequeIdx[dqT] = bmS
                bmDequeVal[dqT] = det
                dqT = (dqT + 1) & lMask
                let minValid = bmS - Int64(L)
                while dqH != dqT && bmDequeIdx[dqH] < minValid { dqH = (dqH + 1) & lMask }
                let winMax = bmDequeVal[dqH]

                let gRaw: Float
                if prot > 0 && bmSlotReady {
                    if winMax >= cEnv {
                        cEnv = winMax
                        hRem = bmHoldLen
                    } else if hRem > 0 {
                        hRem -= 1
                    } else {
                        cEnv += bmCRel * (winMax - cEnv)
                    }
                    sEnv += (cEnv > sEnv ? slowAtk : slowRel) * (cEnv - sEnv)
                    let effEnv = max(cEnv, sEnv * 0.88)
                    if effEnv > thresh {
                        let excess = effEnv - thresh
                        let targetOut = thresh + head * (excess / (excess + head))
                        gRaw = targetOut / max(effEnv, 1e-9)
                    } else {
                        gRaw = 1.0
                    }
                } else {
                    cEnv *= 0.99
                    sEnv *= 0.99
                    hRem = 0
                    gRaw = 1.0
                }

                let oldG = bmBoxRing[bPos]
                bmBoxRing[bPos] = gRaw
                bSum += Double(gRaw) - Double(oldG)
                bPos += 1
                if bPos >= L { bPos = 0 }
                let bmGSmooth = Float(min(1.0, max(0.0, bSum * invL)))

                bmPredBuf[i] = x * gRaw
                let yOut = bmDelay[(bmW - L) & lMask] * bmGSmooth
                bmOutBuf[i] = yOut
                let ay = abs(yOut)
                if ay > subPk { subPk = ay }
                bmW = (bmW + 1) & lMask
                bmS += 1
            }
            if (bmS & 4095) < Int64(n) {
                var exact = 0.0
                for k in 0..<L { exact += Double(bmBoxRing[k]) }
                bSum = exact
            }
            bmDequeHead = Int32(dqH)
            bmDequeTail = Int32(dqT)
            bmBoxPos = Int32(bPos)
            bmBoxSum = bSum
            bmCompEnv = cEnv; bmSlowEnv = sEnv; bmHoldRem = hRem; bmExcLP = eLP
            if bmSlotReady { radarSub = max(subPk, radarSub * 0.85) }
        }

        for s in 0..<RenderState.maxSlots {
            let chCnt = Int(slotActiveCh[s])
            if chCnt <= 0 { continue }
            let hasBass = bmSlotReady && Int32(s) == bmSlotIdx
            let ceilInv: Float = slotIsBluetooth[s] ? (1.0 / 0.89125094) : (1.0 / 0.94406088)
            let blk = slotBlocks + s * RenderState.maxLimChannels * maxF
            let dBase = limDelay + s * RenderState.maxLimChannels * cap
            let dqIdx = limDequeIdx + s * cap, dqVal = limDequeVal + s * cap
            let box = limBoxRing + s * cap
            var wPos = wStart
            var sIdx = sStart
            var dqH = Int(limDequeHead[s]), dqT = Int(limDequeTail[s])
            var pEnv = limEnv[s]
            var hRem = limHoldRem[s]
            var bPos = Int(limBoxPos[s])
            var bSum = limBoxSum[s]

            for i in 0..<n {
                // 1. Ceiling-normalized peak across this speaker's channels + NaN sanitizer + delay push.
                let bassPred: Float = hasBass ? bmPredBuf[i] : 0
                var inNormPeak: Float = 0
                for c in 0..<chCnt {
                    var x = blk[c * maxF + i]
                    if !x.isFinite { x = 0 }
                    dBase[c * cap + wPos] = x
                    let norm = abs(x + bassPred) * ceilInv
                    if norm > inNormPeak { inNormPeak = norm }
                }

                // 2. O(1) monotonic deque sliding maximum over window [sIdx - L, sIdx].
                while dqH != dqT {
                    let back = (dqT - 1) & lMask
                    if dqVal[back] <= inNormPeak { dqT = back } else { break }
                }
                dqIdx[dqT] = sIdx
                dqVal[dqT] = inNormPeak
                dqT = (dqT + 1) & lMask
                let minValid = sIdx - Int64(L)
                while dqH != dqT && dqIdx[dqH] < minValid { dqH = (dqH + 1) & lMask }
                let winMax = dqVal[dqH]

                // 3. Peak hold + exponential release envelope.
                if winMax >= pEnv {
                    pEnv = winMax
                    hRem = holdLen
                } else if hRem > 0 {
                    hRem -= 1
                } else {
                    pEnv = max(winMax, pEnv * rel)
                }

                // 4. O(1) boxcar moving average of target gain over L lookahead samples.
                let gRaw: Float = pEnv > 1.0 ? (1.0 / pEnv) : 1.0
                let oldG = box[bPos]
                box[bPos] = gRaw
                bSum += Double(gRaw) - Double(oldG)
                bPos += 1
                if bPos >= L { bPos = 0 }
                let gSmooth = Float(min(1.0, max(0.0, bSum * invL)))
                if gSmooth < minG { minG = gSmooth }

                // 5. Same gain on every channel of this speaker's delayed sample.
                let bassOut: Float = hasBass ? bmOutBuf[i] : 0
                let rPos = (wPos - L) & lMask
                for c in 0..<chCnt {
                    blk[c * maxF + i] = (dBase[c * cap + rPos] + bassOut) * gSmooth
                }
                wPos = (wPos + 1) & lMask
                sIdx += 1
            }
            if (sIdx & 4095) < Int64(n) {
                var exact = 0.0
                for k in 0..<L { exact += Double(box[k]) }
                bSum = exact
            }
            limDequeHead[s] = Int32(dqH)
            limDequeTail[s] = Int32(dqT)
            limEnv[s] = pEnv
            limHoldRem[s] = hRem
            limBoxPos[s] = Int32(bPos)
            limBoxSum[s] = bSum
        }

        limWritePos = Int32((wStart + n) & lMask)
        limSampleIdx = sStart + Int64(n)

        let blockGRDB: Float = minG < 0.999 ? 20.0 * log10f(max(minG, 1e-4)) : 0
        if blockGRDB < limiterGainReductionDB {
            limiterGainReductionDB = blockGRDB
        } else {
            let relCoef = Float(exp(-Double(n) / (0.300 * rtRate)))
            limiterGainReductionDB = blockGRDB + relCoef * (limiterGainReductionDB - blockGRDB)
            if limiterGainReductionDB > -0.02 && blockGRDB == 0 { limiterGainReductionDB = 0 }
        }
    }

    /// Render thread: adopt a validated tone-EQ / bass-shelf handoff for slot `s`.
    private func adoptSlotFilters(_ s: Int) {
        let tb = RenderState.maxToneBands
        if let seq = readBegin(RenderState.hkTone + s) {
            stageD.update(from: tonePending + s * tb * 5, count: tb * 5)
            for b in 0..<tb { stageD[50 + b] = tonePendingFreq[s * tb + b]; stageD[60 + b] = tonePendingGain[s * tb + b] }
            let pCount = tonePendingCount[s], pOn = tonePendingOn[s]
            if readValidate(RenderState.hkTone + s, seq) {
                (toneCoef + s * tb * 5).update(from: stageD, count: tb * 5)
                toneCount[s] = pCount
                if pOn && !toneOn[s] {
                    (toneState + s * 8 * tb * 2).update(repeating: 0, count: 8 * tb * 2)
                } else {
                    // A band reassigned to another frequency must not inherit the old band's state.
                    for b in 0..<tb where toneFreq[s * tb + b] != stageD[50 + b] {
                        for c in 0..<8 {
                            let st = toneState + ((s * 8 + c) * tb + b) * 2
                            st[0] = 0; st[1] = 0
                        }
                    }
                }
                for b in 0..<tb { toneFreq[s * tb + b] = stageD[50 + b]; toneGain[s * tb + b] = stageD[60 + b] }
                toneOn[s] = pOn
            }
        }
        if let seq = readBegin(RenderState.hkEq + s) {
            let c0 = eqPending[s * 5], c1 = eqPending[s * 5 + 1], c2 = eqPending[s * 5 + 2]
            let c3 = eqPending[s * 5 + 3], c4 = eqPending[s * 5 + 4]
            let pOn = eqPendingOn[s]
            if readValidate(RenderState.hkEq + s, seq) {
                let c = eqCoef + s * 5
                c[0] = c0; c[1] = c1; c[2] = c2; c[3] = c3; c[4] = c4
                if pOn && !eqOn[s] { (eqState + s * 8 * 2).update(repeating: 0, count: 8 * 2) }
                eqOn[s] = pOn
            }
        }
    }

    private func prepareSlot(_ s: Int, _ data: UnsafeMutablePointer<Float>, _ ch: Int, _ chOff: Int,
                             _ n: Int, _ now: Int64, _ lay: UnsafeMutablePointer<UpmixLayout>,
                             bypassSlot: Int32, m0: Float, mt: Float) {
        data.update(repeating: 0, count: n * ch)
        var pk: Float = 0
        adoptSlotFilters(s)

        if blockCalib {
            OSMemoryBarrier()
            let pos = Int(calibOrder[s])
            if pos >= 0 {
                // Tiny inaudible dither (-74 dBFS) keeps Bluetooth speakers' amps/streams awake.
                for i in 0..<n {
                    let d = nextPink() * 2e-4
                    for c in 0..<ch { data[i * ch + c] = d }
                }
                let isPair = lay.pointee.slotVirtual[s * 2] != lay.pointee.slotVirtual[s * 2 + 1]
                let cg = calibGain * calibSlotGain[s] * (isPair ? 0.70710678 : 1.0)
                let extra: Int64 = calibUseDelays ? Int64(snapDelay[s]) : 0
                for r in 0..<calibReps {
                    let e = calibStart + Int64((r * calibCount + pos) * calibSpacing) + extra
                    let lo = max(Int64(0), e - now)
                    let hi = min(Int64(n), e + Int64(chirpLen) - now)
                    if lo >= hi { continue }
                    for i in Int(lo)..<Int(hi) {
                        let v = chirp[Int(now + Int64(i) - e)] * cg
                        for c in 0..<ch { data[i * ch + c] = v }
                        pk = max(pk, abs(v))
                    }
                }
                if sweepLen > 0 {
                    let e = calibStart + Int64(sweepBase + pos * sweepStride)
                    let lo = max(Int64(0), e - now)
                    let hi = min(Int64(n), e + Int64(sweepLen) - now)
                    if lo < hi {
                        for i in Int(lo)..<Int(hi) {
                            let v = sweep[Int(now + Int64(i) - e)] * cg
                            for c in 0..<ch { data[i * ch + c] = v }
                            pk = max(pk, abs(v))
                        }
                    }
                }
            }
            slotPeak[s] = max(pk, slotPeak[s] * 0.8)
            return
        }

        // Limiter channels this buffer feeds: [limLo, limHi). Device channels at or beyond the limiter's
        // capacity share its last channel (all channels >= 1 carry the slot's second virtual speaker),
        // so a buffer starting past the capacity still renders through limiter channel maxLim - 1.
        let maxLim = RenderState.maxLimChannels
        let limLo = min(chOff, maxLim - 1)
        let limHi = max(limLo + 1, min(chOff + ch, maxLim))

        // A/B Original bypass: raw stereo on `bypassSlot` only, read at the same delayed point as the
        // processed path (no time jump), crossfaded equal-power over 15 ms.
        let maxF = RenderState.maxFrames
        let slotBase = slotBlocks + s * maxLim * maxF
        let x0 = bpX0, x1 = bpX1
        let isBypassSlot = bypassSlot >= 0 && Int32(s) == bypassSlot
        if bypassSlot >= 0 && x0 >= 1 && x1 >= 1 {
            if isBypassSlot {
                for lc in limLo..<limHi where (slotDoneMask[s] & (UInt32(1) << UInt32(lc))) == 0 {
                    addOriginal(s, slotBase + lc * maxF, lc, n, now, m0: m0, mt: mt, w0: 1, w1: 1, replace: true)
                    slotDoneMask[s] |= UInt32(1) << UInt32(lc)
                }
                slotActiveCh[s] = max(slotActiveCh[s], Int32(limHi))
            }
            return
        }
        let fading = bypassSlot >= 0 && (x0 > 0 || x1 > 0)

        // Test noise (identify, point-to-place, surround check) on one speaker, silence on the rest.
        let noise = identifySlot >= 0 && now < identifyEnd
        if noise {
            if Int(identifySlot) != s {
                slotPeak[s] = slotPeak[s] * 0.8
                return
            }
            // A slot can span several buffers (prepareSlot runs once per buffer): generate once per block,
            // or the pattern would run faster and differ between the slot's channels.
            if testSoundBlock != now {
                testSoundBlock = now
                let mode: TestSound.Mode = testSoundMode == 2 ? .birds : testSoundMode == 1 ? .locate : .gentle
                // Each new test (new end time or speaker) restarts the pattern: it opens with an onset and sounds
                // the same every time.
                let key = identifyEnd &* 64 &+ Int64(identifySlot)
                if key != testSoundKey || mode != testSound.mode {
                    testSoundKey = key
                    testSound.start(mode: mode, slot: Int(identifySlot))
                }
                // Default level: bursts ~6 dB below the old 0.6 x master pink noise (100 ms loudness, >150 Hz),
                // peaks <= -10 dBFS at full volume.
                let lvl = (mode == .locate ? 0.36 : 0.36) * max(0.05, min(1, masterTarget))
                for i in 0..<n { noiseBuf[i] = testSound.next() * lvl }
            }
        }

        let tg = snapGain[s]
        let gNoise = tg > 0 ? tg : 1
        let g0 = noise ? gNoise : curGain[s], g1 = noise ? gNoise : tg
        // The bass-managed lane is NOT scaled by the slot's level-matching gain: its level comes from the
        // bass settings (`bmLevel`, applied in runBassManagement). Muting the speaker still mutes it.
        let bg0: Float = curGain[s] > 0 ? 1 : 0, bg1: Float = tg > 0 ? 1 : 0
        let eq = eqOn[s]
        let tone = toneOn[s]
        let nTone = min(RenderState.maxToneBands, Int(toneCount[s]))
        let cf = eqCoef + s * 5
        let b0 = cf[0], b1 = cf[1], b2 = cf[2], a1 = cf[3], a2 = cf[4]
        let p0: Int32 = bmOn ? bmPhaseDelayCur : 0
        let p1: Int32 = bmOn ? bmPhaseDelayFrames : 0
        let neg0 = Int(max(0, -p0)), neg1 = Int(max(0, -p1))
        let pos0 = Int(max(0, p0)), pos1 = Int(max(0, p1))
        let d0 = Int(curDelay[s]) + neg0, d1 = Int(snapDelay[s]) + neg1
        let ld0 = Int(curDelay[s]) + pos0, ld1 = Int(snapDelay[s]) + pos1
        let invN = 1 / Float(n)
        let lat = Int64(RenderState.processingLatency)
        let isBass = bmOn && Int32(s) == bassSlot && !noise
        let subOnly = isBass && bmSubOnly
        let lowShare: Float = lay.pointee.slotVirtual[s * 2] != lay.pointee.slotVirtual[s * 2 + 1] ? 0.70710678 : 1
        let lStart1 = now - lat - Int64(ld1)
        let lStart0 = now - lat - Int64(ld0)

        for lc in limLo..<limHi {
            let bit = UInt32(1) << UInt32(lc)
            if (slotDoneMask[s] & bit) != 0 { continue }   // already rendered by another buffer this block
            slotDoneMask[s] |= bit
            let gc = min(lc, 1)
            let cs = s * 8 + lc
            let z = eqState + cs * 2
            var z1 = z[0], z2 = z[1]
            let v = Int(lay.pointee.slotVirtual[s * 2 + gc])
            let dst = slotBase + lc * maxF
            if v >= lay.pointee.count && !noise && !subOnly {
                dst.update(repeating: 0, count: n)
                continue
            }
            if noise {
                slotTmp.update(from: noiseBuf, count: n)
            } else if subOnly {
                slotTmp.update(repeating: 0, count: n)
            } else {
                let r = vring + v * RenderState.ringSize
                let amb = hasAmbience
                let rearSpk = lay.pointee.isRear[v]
                let extra: Int
                if amb && !rtDirect {
                    let capMs: Double = upmixPreset == .music ? 3.0 : (upmixPreset == .balanced ? 5.0 : 8.0)
                    let capFrames = Int((capMs / 1000.0 * rtRate).rounded()) + Int(lay.pointee.asymDelay[v])
                    extra = min(Int(lay.pointee.extraDelay[v]), capFrames)
                } else {
                    extra = 0
                }
                let dStart1 = now - lat - Int64(d1)
                let dStart0 = now - lat - Int64(d0)
                let aStart1 = now - lat - Int64(d1 + extra)
                let aStart0 = now - lat - Int64(d0 + extra)
                let rGain = lay.pointee.rearGain[v]
                let azV = lay.pointee.azimuth[v]
                let aRing = abs(azV) >= 165 ? ambRingL : (azV < 0 ? ambRearRingL : ambRearRingR)
                // MaxxBass virtual harmonics strictly on front speakers (never on rear / bassSlot!).
                let vbW: Float = (bmOn && !isBass) ? lay.pointee.frontBassW[v] : 0
                for i in 0..<n {
                    var x = r[Int(dStart1 + Int64(i)) & mask]
                    if d0 != d1 {
                        let t = Float(i) * invN
                        let xo = r[Int(dStart0 + Int64(i)) & mask]
                        x = xo + (x - xo) * t
                    }
                    if amb && rearSpk && rGain > 0 {
                        var aSig = aRing[Int(aStart1 + Int64(i)) & mask]
                        if d0 != d1 {
                            let t = Float(i) * invN
                            let a0 = aRing[Int(aStart0 + Int64(i)) & mask]
                            aSig = a0 + (aSig - a0) * t
                        }
                        x += rGain * aSig
                    }
                    if vbW > 0 {
                        var vb = vbRing[Int(dStart1 + Int64(i)) & mask]
                        if d0 != d1 {
                            let t = Float(i) * invN
                            let vb0 = vbRing[Int(dStart0 + Int64(i)) & mask]
                            vb = vb0 + (vb - vb0) * t
                        }
                        x += vbW * vb
                    }
                    slotTmp[i] = x
                }
            }
            // Per-speaker shelf EQ & tone-matching EQ run on the full-range feed only, BEFORE adding
            // `lowRing`, so crossover phase stays pristine and the bass lane's level is independent.
            if eq && !subOnly {
                for i in 0..<n {
                    let x = slotTmp[i]
                    let y = b0 * x + z1
                    z1 = b1 * x - a1 * y + z2
                    z2 = b2 * x - a2 * y
                    slotTmp[i] = y
                }
            }
            z[0] = (eq && !subOnly) ? z1 : 0
            z[1] = (eq && !subOnly) ? z2 : 0
            if tone && !subOnly && nTone > 0 {
                for b in 0..<nTone {
                    let tc = toneCoef + (s * RenderState.maxToneBands + b) * 5
                    let c0 = tc[0], c1 = tc[1], c2 = tc[2], c3 = tc[3], c4 = tc[4]
                    let st = toneState + (cs * RenderState.maxToneBands + b) * 2
                    var w1 = st[0], w2 = st[1]
                    for i in 0..<n {
                        let x = Double(slotTmp[i])
                        let y = c0 * x + w1
                        w1 = c1 * x - c3 * y + w2
                        w2 = c2 * x - c4 * y
                        slotTmp[i] = Float(y)
                    }
                    st[0] = w1
                    st[1] = w2
                }
            }
            // Full range x slot gain (level matching) ...
            for i in 0..<n {
                dst[i] = slotTmp[i] * (g0 + (g1 - g0) * Float(i) * invN)
            }
            // A/B crossfade in progress: processed x cos, Original (bypass slot only) x sin.
            if fading && !noise {
                for i in 0..<n {
                    let x = x0 + (x1 - x0) * Float(i) * invN
                    dst[i] *= cosf(x * (Float.pi / 2))
                }
                if isBypassSlot {
                    addOriginal(s, dst, lc, n, now, m0: m0, mt: mt, w0: x0, w1: x1, replace: false)
                }
            }
            // Capture the bass lane once per block so the 5 ms lookahead bass excursion limiter in
            // applyGlobalLookaheadLimiter shapes and blends it in exact sample lockstep with zero added latency.
            if isBass && !bmSlotReady {
                let btKeepAlive = subOnly && slotIsBluetooth[s] && (bg0 > 0 || bg1 > 0) && !masterMuted && inputPeak > 1e-5
                for i in 0..<n {
                    var lo = lowRing[Int(lStart1 + Int64(i)) & mask]
                    if ld0 != ld1 {
                        let t = Float(i) * invN
                        let l0 = lowRing[Int(lStart0 + Int64(i)) & mask]
                        lo = l0 + (lo - l0) * t
                    }
                    var outLo = lo * lowShare * (bg0 + (bg1 - bg0) * Float(i) * invN)
                    if btKeepAlive { outLo += nextPink() * 2e-4 }   // -74 dBFS keeps BT Class-D amps awake between bass hits
                    if fading && !noise {
                        let x = x0 + (x1 - x0) * Float(i) * invN
                        outLo *= cosf(x * (Float.pi / 2))
                    }
                    bmSlotBuf[i] = outLo
                }
                bmSlotIdx = Int32(s)
                bmSlotReady = true
            }
        }
        slotActiveCh[s] = max(slotActiveCh[s], Int32(limHi))
    }

    /// Adds (or writes) the time-aligned Original stereo for slot `s`, limiter channel `lc`, weighted by
    /// sin(x * pi/2) with x ramping w0 -> w1: master volume, Original's level-match makeup and the slot's trim.
    @inline(__always)
    private func addOriginal(_ s: Int, _ dst: UnsafeMutablePointer<Float>, _ lc: Int, _ n: Int, _ now: Int64,
                             m0: Float, mt: Float, w0: Float, w1: Float, replace: Bool) {
        let ring = lc == 0 ? rawRingL : rawRingR
        let lat = Int64(RenderState.processingLatency)
        let neg0 = Int64(bmOn ? max(0, -bmPhaseDelayCur) : 0)
        let neg1 = Int64(bmOn ? max(0, -bmPhaseDelayFrames) : 0)
        let d0 = Int64(curDelay[s]) + neg0, d1 = Int64(snapDelay[s]) + neg1
        let st1 = now - lat - d1, st0 = now - lat - d0
        let sg0 = curGain[s], sg1 = snapGain[s]
        let o0 = omk0, o1 = omk1
        let invN = 1 / Float(n)
        let full = w0 >= 1 && w1 >= 1
        for i in 0..<n {
            let t = Float(i) * invN
            var x = ring[Int(st1 + Int64(i)) & mask]
            if d0 != d1 {
                let xo = ring[Int(st0 + Int64(i)) & mask]
                x = xo + (x - xo) * t
            }
            let g = (m0 + (mt - m0) * t) * (o0 + (o1 - o0) * t) * (sg0 + (sg1 - sg0) * t)
            let w: Float = full ? 1 : sinf((w0 + (w1 - w0) * t) * (Float.pi / 2))
            if replace { dst[i] = x * g * w } else { dst[i] += x * g * w }
        }
    }
}

// MARK: - Test sound

/// SpeakerSync test sound: "soft surf" bursts of band-shaped pink noise.
/// Allocation-free, lock-free, deterministic (seeded); safe to run on the render thread.
/// Usage: `configure(sampleRate:)` (any thread before use, or render thread in configureRateDependentDSP),
/// `start(mode:)` when a test begins (first sample is an onset), then `next()` per sample (output ~[-1, 1] before level).
/// Peaceful test sound: soft mallet chimes (pentatonic, a different little tune per speaker) or
/// birdsong. Real-time safe: no allocation, fixed voice pool, phasor oscillators (no trig per sample).
struct TestSound {
    enum Mode: Int { case gentle = 0, locate = 1, birds = 2 }

    private struct Partial { var c = 0.0, s = 0.0, wr = 1.0, wi = 0.0, r = 1.0 }
    private static let P = 5, V = 4
    // Partial ratio / amplitude / T60 (s) - a soft kalimba / glass-bar timbre. The bright partials die fast,
    // so the onset is crisp (easy to place) and the tail is a pure, warm tone.
    @inline(__always) private static func partial(_ k: Int) -> (ratio: Double, amp: Double, t60: Double) {
        switch k {
        case 0: return (1.0, 1.00, 1.4)
        case 1: return (2.0, 0.22, 0.9)
        case 2: return (3.0, 0.10, 0.5)
        case 3: return (5.40, 0.30, 0.30)
        default: return (8.93, 0.20, 0.15)
        }
    }
    // A-major pentatonic from A4, any number of octaves up (5 steps = 1 octave).
    @inline(__always) private static func note(_ i: Int) -> Double {
        let j = max(0, i), oct = Double(1 << (j / 5))
        switch j % 5 {
        case 0: return 440.00 * oct; case 1: return 493.88 * oct; case 2: return 554.37 * oct
        case 3: return 659.26 * oct; default: return 739.99 * oct
        }
    }
    // Four 4-note tunes; speaker slot picks one, so each speaker sounds a little different.
    // Four 4-note tunes (scale steps); the speaker slot picks one, so each speaker sounds a little different.
    @inline(__always) private static func tune(_ t: Int, _ i: Int) -> Int {
        let j = i & 3
        return (t & 3) + (j == 0 ? 0 : j == 1 ? 2 : j == 2 ? 4 : 3)
    }

    // Fixed pools allocated once at init (never on the audio thread; the struct lives as long as RenderState).
    private let pv = UnsafeMutablePointer<Partial>.allocate(capacity: P * V)
    private let att = UnsafeMutablePointer<Int>.allocate(capacity: V)   // samples left in each voice's soft attack
    private var attLen = 1
    private var nextVoice = 0
    private var fs = 48000.0
    private var t = 0, period = 1, step = 0, slot = 0
    private var seed: UInt32 = 0x5EED_0001
    // mallet tick: short band-limited noise
    private var tick = 0, tickLen = 1, tz1: Float = 0, tz2: Float = 0
    private var tickAmp: Float = 0
    // birds
    private var bPhase = 0.0, bChirp = 0, bChirpLen = 1, bInPhrase = 0, bF0 = 3000.0, bSweep = 0.0, bGap = 0, bTrill = 0.0
    private(set) var mode = Mode.gentle

    init(sampleRate: Double = 48000) {
        pv.initialize(repeating: Partial(), count: TestSound.P * TestSound.V)
        att.initialize(repeating: 0, count: TestSound.V)
        fs = sampleRate; start(mode: .gentle)
    }
    func deallocate() { pv.deallocate(); att.deallocate() }
    mutating func configure(sampleRate: Double) { fs = sampleRate; start(mode: mode, slot: slot) }

    @inline(__always) private mutating func rand() -> Double {
        seed = seed &* 1664525 &+ 1013904223
        return Double(seed >> 8) / 8388608 - 1
    }

    mutating func start(mode m: Mode, slot s: Int = 0) {
        mode = m; slot = max(0, s); seed = 0x5EED_0001 &+ UInt32(slot) &* 7919
        for i in 0..<(TestSound.P * TestSound.V) { pv[i] = Partial() }
        for v in 0..<TestSound.V { att[v] = 0 }
        attLen = max(1, Int((m == .locate ? 0.003 : 0.006) * fs))
        tickLen = max(1, Int(0.004 * fs)); tick = tickLen
        period = Int((m == .locate ? 0.42 : 0.70) * fs)
        t = 0; step = 0; nextVoice = 0
        bChirp = 0; bInPhrase = 0; bGap = 0; bPhase = 0; tz1 = 0; tz2 = 0
        strike()
    }

    private mutating func strike() {
        if mode == .birds { return }
        // Locate (by-ear placing) plays an octave up, music-box register: far more 2-10 kHz in each onset,
        // which is what the ear uses to place a sound.
        let f0 = TestSound.note(TestSound.tune(slot, step) + (mode == .locate ? 5 : 0))
        let vel = step % 4 == 0 ? 1.0 : 0.82 + 0.06 * rand()
        let v = nextVoice; nextVoice = (nextVoice + 1) % TestSound.V
        for k in 0..<TestSound.P {
            let p = TestSound.partial(k)
            let f = f0 * p.ratio
            var q = Partial()
            if f < min(fs * 0.45, 16000) {
                let w = 2 * Double.pi * f / fs
                q.r = pow(0.001, 1 / (p.t60 * (mode == .locate ? 0.7 : 1) * fs))
                q.wr = cos(w) * q.r; q.wi = sin(w) * q.r
                q.c = 0; q.s = p.amp * vel          // start at sine phase 0 -> no click
            }
            pv[v * TestSound.P + k] = q
        }
        att[v] = attLen
        tick = 0; tickAmp = Float(mode == .locate ? 0.16 : 0.10) * Float(vel)
        step += 1
    }

    @inline(__always) private mutating func birdSample() -> Double {
        // Phrase: 3-6 descending/upward chirps 60-110 ms with 35-70 ms gaps, then ~0.8-1.3 s rest.
        if bChirp <= 0 {
            if bGap > 0 { bGap -= 1; return 0 }
            if bInPhrase <= 0 {
                bInPhrase = 3 + Int((rand() + 1) * 1.6)
                bF0 = 2600 + 900 * (rand() + 1) + 250 * Double(slot % 4)
            }
            bInPhrase -= 1
            bChirpLen = Int((0.06 + 0.025 * (rand() + 1)) * fs); bChirp = bChirpLen
            bSweep = (rand() > -0.3 ? -1.0 : 0.6) * (700 + 500 * (rand() + 1))
            bTrill = 28 + 10 * rand()
            bGap = bInPhrase > 0 ? Int((0.035 + 0.018 * (rand() + 1)) * fs)
                                 : Int((0.8 + 0.25 * (rand() + 1)) * fs)
        }
        let u = 1 - Double(bChirp) / Double(bChirpLen)       // 0..1 through the chirp
        let f = bF0 + bSweep * u + 120 * sin(2 * Double.pi * bTrill * u * Double(bChirpLen) / fs)
        bPhase += 2 * Double.pi * f / fs
        if bPhase > 2 * Double.pi { bPhase -= 2 * Double.pi }
        let e = sin(Double.pi * u); bChirp -= 1
        return e * e * (sin(bPhase) + 0.18 * sin(2 * bPhase)) * 0.55
    }

    /// Next sample, peak around 0.5 before the caller's level.
    @inline(__always) mutating func next() -> Float {
        if mode == .birds { return Float(birdSample()) }
        var y = 0.0
        for v in 0..<TestSound.V {
            var g = 1.0
            if att[v] > 0 { let a = 1 - Double(att[v]) / Double(attLen); g = a * a * (3 - 2 * a); att[v] -= 1 }
            let base = v * TestSound.P
            for k in 0..<TestSound.P {
                var q = pv[base + k]
                if q.s == 0 && q.c == 0 { continue }
                y += q.s * g
                let c = q.c * q.wr - q.s * q.wi, s = q.c * q.wi + q.s * q.wr
                q.c = c; q.s = s
                if abs(c) + abs(s) < 1e-6 { q.c = 0; q.s = 0 }
                pv[base + k] = q
            }
        }
        var tk: Float = 0
        if tick < tickLen {
            let x = Float(rand())
            // crude band-pass ~3-7 kHz: difference of two one-poles
            tz1 += 0.55 * (x - tz1); tz2 += 0.2 * (x - tz2)
            let w = sinf(Float.pi * Float(tick) / Float(tickLen))
            tk = (tz1 - tz2) * w * w * tickAmp; tick += 1
        }
        t += 1
        if t >= period { t = 0; strike() }
        return Float(y * 0.34) + tk
    }
}

/// Zero-allocation, lock-free continuous musical test sound for 360° orbit and stereo tests.
/// Plays a soft pentatonic shimmer chord + periodic bell plucks (or woodland birdsong),
/// with even short-term energy and zero pink-noise hiss.
struct OrbitTestSound {
    private struct Tone {
        var c = 1.0, s = 0.0, wr = 1.0, wi = 0.0, amp = 0.0
        var lc = 1.0, ls = 0.0, lwr = 1.0, lwi = 0.0
        static func make(_ freq: Double, amp: Double, lfoHz: Double, lfoPhase: Double, sr: Double) -> Tone {
            let w = 2 * Double.pi * freq / sr
            let lw = 2 * Double.pi * lfoHz / sr
            return Tone(c: 1, s: 0, wr: cos(w), wi: sin(w), amp: amp,
                        lc: cos(lfoPhase), ls: sin(lfoPhase), lwr: cos(lw), lwi: sin(lw))
        }
        @inline(__always) mutating func step(renorm: Bool) -> Double {
            let nc = c * wr - s * wi, ns = c * wi + s * wr
            c = nc; s = ns
            let nlc = lc * lwr - ls * lwi, nls = lc * lwi + ls * lwr
            lc = nlc; ls = nls
            if renorm {
                let r1 = 1.5 - 0.5 * (c * c + s * s); c *= r1; s *= r1
                let r2 = 1.5 - 0.5 * (lc * lc + ls * ls); lc *= r2; ls *= r2
            }
            return s * amp * (0.82 + 0.18 * lc)
        }
    }

    private var t0 = Tone(), t1 = Tone(), t2 = Tone(), t3 = Tone(), t4 = Tone(), t5 = Tone(), t6 = Tone()
    private var pc = 0.0, ps = 0.0, pwr = 1.0, pwi = 0.0
    private var patt = 0, pattLen = 1, pTimer = 0, pPeriod = 1, pNote = 0
    private var fs = 48000.0
    private var sampleCount: UInt32 = 0

    // Birdsong state (continuous woodland chirps with brief pauses for 360° orbit tracking)
    private var seed: UInt32 = 0xB14D_0007
    private var bPhase = 0.0, bChirp = 0, bChirpLen = 1, bInPhrase = 0, bF0 = 2800.0, bSweep = 0.0, bGap = 0, bTrill = 0.0

    init(sampleRate: Double = 48000) { configure(sampleRate: sampleRate) }

    mutating func configure(sampleRate: Double) {
        fs = max(8000, sampleRate)
        t0 = Tone.make(220.00, amp: 0.16, lfoHz: 0.31, lfoPhase: 0.0, sr: fs)
        t1 = Tone.make(329.63, amp: 0.20, lfoHz: 0.43, lfoPhase: 0.9, sr: fs)
        t2 = Tone.make(440.00, amp: 0.24, lfoHz: 0.57, lfoPhase: 1.8, sr: fs)
        t3 = Tone.make(554.37, amp: 0.20, lfoHz: 0.71, lfoPhase: 2.7, sr: fs)
        t4 = Tone.make(659.26, amp: 0.16, lfoHz: 0.89, lfoPhase: 3.6, sr: fs)
        t5 = Tone.make(987.77, amp: 0.09, lfoHz: 1.07, lfoPhase: 4.5, sr: fs)
        t6 = Tone.make(1318.51, amp: 0.05, lfoHz: 1.27, lfoPhase: 5.4, sr: fs)
        pattLen = max(1, Int(0.006 * fs))
        pPeriod = max(1, Int(0.45 * fs))
        pTimer = 0; pNote = 0
        sampleCount = 0
        bChirp = 0; bInPhrase = 0; bGap = 0; bPhase = 0
        strikePluck()
    }

    private mutating func strikePluck() {
        let freqs = (440.00, 554.37, 659.26, 739.99, 880.00)
        let f: Double
        switch pNote % 5 {
        case 0: f = freqs.0; case 1: f = freqs.1; case 2: f = freqs.2
        case 3: f = freqs.3; default: f = freqs.4
        }
        pNote += 1
        let w = 2 * Double.pi * f / fs
        let r = pow(0.001, 1.0 / (0.55 * fs))
        pwr = cos(w) * r; pwi = sin(w) * r
        pc = 0; ps = 0.10
        patt = pattLen
    }

    @inline(__always) private mutating func rand() -> Double {
        seed = seed &* 1664525 &+ 1013904223
        return Double(seed >> 8) / 8388608 - 1
    }

    @inline(__always) private mutating func birdSample() -> Float {
        if bChirp <= 0 {
            if bGap > 0 { bGap -= 1; return 0 }
            if bInPhrase <= 0 {
                bInPhrase = 3 + Int((rand() + 1) * 1.4)
                bF0 = 2400 + 800 * (rand() + 1)
            }
            bInPhrase -= 1
            bChirpLen = max(1, Int((0.065 + 0.025 * (rand() + 1)) * fs)); bChirp = bChirpLen
            bSweep = (rand() > -0.3 ? -1.0 : 0.6) * (650 + 450 * (rand() + 1))
            bTrill = 26 + 9 * rand()
            bGap = bInPhrase > 0 ? Int((0.035 + 0.015 * (rand() + 1)) * fs)
                                 : Int((0.18 + 0.08 * (rand() + 1)) * fs)
        }
        let u = 1 - Double(bChirp) / Double(bChirpLen)
        let f = bF0 + bSweep * u + 110 * sin(2 * Double.pi * bTrill * u * Double(bChirpLen) / fs)
        bPhase += 2 * Double.pi * f / fs
        if bPhase > 2 * Double.pi { bPhase -= 2 * Double.pi }
        let e = sin(Double.pi * u); bChirp -= 1
        return Float(e * e * (sin(bPhase) + 0.18 * sin(2 * bPhase)) * 0.45)
    }

    @inline(__always) mutating func next(birds: Bool) -> Float {
        if birds { return birdSample() }
        sampleCount &+= 1
        let rn = (sampleCount & 1023) == 0
        var y = t0.step(renorm: rn) + t1.step(renorm: rn) + t2.step(renorm: rn)
              + t3.step(renorm: rn) + t4.step(renorm: rn) + t5.step(renorm: rn) + t6.step(renorm: rn)
        if abs(pc) + abs(ps) > 1e-6 {
            var g = 1.0
            if patt > 0 { let a = 1 - Double(patt) / Double(pattLen); g = a * a * (3 - 2 * a); patt -= 1 }
            y += ps * g
            let nc = pc * pwr - ps * pwi, ns = pc * pwi + ps * pwr
            pc = nc; ps = ns
        }
        pTimer += 1
        if pTimer >= pPeriod { pTimer = 0; strikePluck() }
        return Float(y * 0.38)
    }
}
