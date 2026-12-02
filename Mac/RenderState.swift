import Foundation
import AudioToolbox
import os

/// Everything the real-time IOProc touches. All storage is preallocated; the audio thread
/// never allocates or locks (except a try-lock around the file buffer).
///
/// Signal flow per IO cycle:
///   source (tap / file / noise) -> master gain -> ring buffer (L, R, filtered Side)
///   -> for each speaker: read the ring `delay` frames in the past, apply its role mix + gain.
/// Because every speaker sits on ONE aggregate device clock, delaying the fast speakers
/// by (slowest latency - their latency) lines everything up with the slowest Bluetooth speaker.
final class RenderState {
    static let maxSlots = 8
    static let maxBuffers = 32
    static let ringSize = 1 << 17            // ~2.7 s at 48 kHz
    static let maxFrames = 8192
    static var maxDelayFrames: Int { ringSize - 2 * maxFrames }

    enum Source: Int32 { case tap = 0, file = 1, noise = 2, silence = 3 }

    private let mask = RenderState.ringSize - 1

    // Ring buffer
    private let ringL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    private let ringR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    private let ringS = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    private var writePos = 0
    private let scratchL = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    private let scratchR = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)

    /// Output frames rendered since start (audio thread writes, UI reads).
    private(set) var frameCounter: Int64 = 0

    // Buffer -> slot map (set before the IOProc starts)
    let bufferSlot = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxBuffers)
    let bufferChanOffset = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxBuffers)
    var bufferCount = 0
    /// Index of the first input buffer that belongs to the process tap.
    var tapInputBuffer = 0

    // Per-slot parameters (UI thread writes)
    let roleCode = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    let targetGain = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)
    let targetDelay = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    let slotChannels = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    // Per-slot audio-thread state
    private let curGain = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)
    private let curDelay = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    let slotPeak = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)

    // Global parameters
    var masterTarget: Float = 1
    private var masterCur: Float = 1
    var width: Float = 1
    var source: Source = .silence
    private(set) var sampleRate: Double = 48000
    private var surroundDelay = 720
    private var lpCoef: Float = 0.5
    private var lpState: Float = 0
    var inputPeak: Float = 0

    // Identify (pink noise on one speaker, others muted)
    var identifySlot: Int32 = -1
    var identifyEnd: Int64 = 0
    private var pink = (b0: Float(0), b1: Float(0), b2: Float(0), seed: UInt32(22222))

    // Calibration chirps
    private(set) var calibActive = false
    private var calibStart: Int64 = 0
    private var calibEnd: Int64 = 0
    private var calibSpacing = 0
    private var calibReps = 0
    private var calibCount = 0
    private var calibUseDelays = false
    private let calibOrder = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    private var chirp = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private var chirpLen = 0
    private let calibGain: Float = 0.6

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

    init() {
        ringL.initialize(repeating: 0, count: RenderState.ringSize)
        ringR.initialize(repeating: 0, count: RenderState.ringSize)
        ringS.initialize(repeating: 0, count: RenderState.ringSize)
        scratchL.initialize(repeating: 0, count: RenderState.maxFrames)
        scratchR.initialize(repeating: 0, count: RenderState.maxFrames)
        bufferSlot.initialize(repeating: -1, count: RenderState.maxBuffers)
        bufferChanOffset.initialize(repeating: 0, count: RenderState.maxBuffers)
        for p in [targetGain, curGain, slotPeak] { p.initialize(repeating: 0, count: RenderState.maxSlots) }
        for p in [roleCode, targetDelay, curDelay, calibOrder] { p.initialize(repeating: 0, count: RenderState.maxSlots) }
        slotChannels.initialize(repeating: 2, count: RenderState.maxSlots)
        chirp.initialize(to: 0)
    }

    /// Called (engine stopped) before each start.
    func configure(sampleRate: Double) {
        self.sampleRate = sampleRate
        surroundDelay = Int(0.015 * sampleRate)         // 15 ms Haas delay for surround channels
        lpCoef = Float(1 - exp(-2 * Double.pi * 7000 / sampleRate))
        lpState = 0
        writePos = 0
        frameCounter = 0
        calibActive = false
        identifySlot = -1
        ringL.update(repeating: 0, count: RenderState.ringSize)
        ringR.update(repeating: 0, count: RenderState.ringSize)
        ringS.update(repeating: 0, count: RenderState.ringSize)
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

    func startCalibration(slotOrder: [Int], plan: CalibrationPlan, leadFrames: Int) {
        let c = Chirp.make(sampleRate: sampleRate, duration: plan.chirpDuration, f0: plan.f0, f1: plan.f1, amplitude: 1)
        let p = UnsafeMutablePointer<Float>.allocate(capacity: c.count)
        c.withUnsafeBufferPointer { p.initialize(from: $0.baseAddress!, count: c.count) }
        calibActive = false
        let old = chirp
        chirp = p
        chirpLen = c.count
        // The old chirp is tiny; free it later rather than racing the audio thread.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { old.deallocate() }
        calibOrder.update(repeating: -1, count: RenderState.maxSlots)
        for (pos, slot) in slotOrder.enumerated() where slot < RenderState.maxSlots { calibOrder[slot] = Int32(pos) }
        calibCount = slotOrder.count
        calibReps = plan.reps
        calibSpacing = Int(plan.spacing * sampleRate)
        calibUseDelays = plan.useCurrentDelays
        calibStart = frameCounter + Int64(leadFrames)
        let maxDelay = plan.useCurrentDelays ? Int64(RenderState.maxDelayFrames) : 0
        calibEnd = calibStart + Int64(calibCount * calibReps * calibSpacing) + Int64(chirpLen) + maxDelay
        calibActive = true
    }

    func cancelCalibration() { calibActive = false }

    // MARK: Real-time render

    func render(_ inData: UnsafePointer<AudioBufferList>, _ outData: UnsafeMutablePointer<AudioBufferList>) {
        let out = UnsafeMutableAudioBufferListPointer(outData)
        guard out.count > 0 else { return }
        let b0 = out[0]
        let n = Int(b0.mDataByteSize) / (MemoryLayout<Float>.size * max(1, Int(b0.mNumberChannels)))
        guard n > 0, n <= RenderState.maxFrames else {
            for b in out { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            return
        }

        fillSource(inData, n)

        // Master gain + write into ring buffer
        let mt = masterTarget, m0 = masterCur
        let a = lpCoef
        var lp = lpState
        var ip: Float = 0
        let invN = 1 / Float(n)
        for i in 0..<n {
            let g = m0 + (mt - m0) * Float(i) * invN
            let sl = scratchL[i], sr = scratchR[i]
            ip = max(ip, abs(sl), abs(sr))
            let l = sl * g, r = sr * g
            let idx = (writePos + i) & mask
            ringL[idx] = l
            ringR[idx] = r
            lp += a * (0.5 * (l - r) - lp)
            ringS[idx] = lp
        }
        lpState = lp
        masterCur = mt
        inputPeak = max(ip, inputPeak * 0.8)

        let now = frameCounter
        for b in 0..<out.count {
            let buf = out[b]
            guard let raw = buf.mData else { continue }
            let ch = Int(buf.mNumberChannels)
            let slot = b < bufferCount ? Int(bufferSlot[b]) : -1
            let capacity = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            if slot < 0 || ch == 0 || capacity < n * ch {
                memset(raw, 0, Int(buf.mDataByteSize))
                continue
            }
            renderSlot(slot, raw.assumingMemoryBound(to: Float.self), ch, Int(bufferChanOffset[b]), n, now)
        }
        // Commit ramps
        for s in 0..<RenderState.maxSlots {
            curGain[s] = targetGain[s]
            curDelay[s] = targetDelay[s]
        }
        writePos = (writePos + n) & mask
        frameCounter = now + Int64(n)
        if calibActive && frameCounter > calibEnd { calibActive = false }
    }

    @inline(__always)
    private func nextPink() -> Float {
        pink.seed = pink.seed &* 1664525 &+ 1013904223
        let white = Float(pink.seed >> 8) / Float(1 << 23) - 1
        pink.b0 = 0.99765 * pink.b0 + white * 0.0990460
        pink.b1 = 0.96300 * pink.b1 + white * 0.2965164
        pink.b2 = 0.57000 * pink.b2 + white * 1.0526913
        return (pink.b0 + pink.b1 + pink.b2 + white * 0.1848) * 0.11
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
        case .noise:
            for i in 0..<n {
                let v = nextPink() * 0.5
                scratchL[i] = v
                scratchR[i] = v
            }
        case .silence:
            scratchL.update(repeating: 0, count: n)
            scratchR.update(repeating: 0, count: n)
        }
    }

    @inline(__always)
    private func sample(_ role: Int32, _ gc: Int, _ devCh: Int, _ w: Float, _ off: Int) -> Float {
        let idx = (writePos + off) & mask
        let l = ringL[idx], r = ringR[idx]
        switch role {
        case 0: return 0.5 * (l + r) + 0.5 * (l - r) * w              // Left (width-adjustable)
        case 1:                                                         // Center, full stereo
            if devCh >= 2 { return gc == 0 ? l : (gc == 1 ? r : 0.5 * (l + r)) }
            return 0.5 * (l + r)
        case 2: return 0.5 * (l + r)                                    // Center mono
        case 3: return 0.5 * (l + r) - 0.5 * (l - r) * w              // Right
        case 4: return ringS[(writePos + off - surroundDelay) & mask]   // Surround L
        case 5: return -ringS[(writePos + off - surroundDelay) & mask]  // Surround R
        default: return 0.5 * (l + r)                                   // Mono
        }
    }

    private func renderSlot(_ s: Int, _ data: UnsafeMutablePointer<Float>, _ ch: Int, _ chOff: Int, _ n: Int, _ now: Int64) {
        data.update(repeating: 0, count: n * ch)
        var pk: Float = 0

        if calibActive {
            let pos = Int(calibOrder[s])
            if pos >= 0 {
                let extra: Int64 = calibUseDelays ? Int64(targetDelay[s]) : 0
                for r in 0..<calibReps {
                    let e = calibStart + Int64((r * calibCount + pos) * calibSpacing) + extra
                    let lo = max(Int64(0), e - now)
                    let hi = min(Int64(n), e + Int64(chirpLen) - now)
                    if lo >= hi { continue }
                    for i in Int(lo)..<Int(hi) {
                        let v = chirp[Int(now + Int64(i) - e)] * calibGain
                        for c in 0..<ch { data[i * ch + c] = v }
                        pk = max(pk, abs(v))
                    }
                }
            }
            slotPeak[s] = max(pk, slotPeak[s] * 0.8)
            return
        }

        if identifySlot >= 0 && now < identifyEnd {
            if Int(identifySlot) == s {
                for i in 0..<n {
                    let v = nextPink() * 0.6
                    for c in 0..<ch { data[i * ch + c] = v }
                    pk = max(pk, abs(v))
                }
            }
            slotPeak[s] = max(pk, slotPeak[s] * 0.8)
            return
        }

        let role = roleCode[s]
        let devCh = Int(slotChannels[s])
        let g0 = curGain[s], g1 = targetGain[s]
        let d0 = Int(curDelay[s]), d1 = Int(targetDelay[s])
        let w = width
        let invN = 1 / Float(n)
        for c in 0..<ch {
            let gc = chOff + c
            for i in 0..<n {
                let t = Float(i) * invN
                var v = sample(role, gc, devCh, w, i - d1)
                if d0 != d1 {
                    // Crossfade when the delay changes so nudging doesn't click.
                    let v0 = sample(role, gc, devCh, w, i - d0)
                    v = v0 + (v - v0) * t
                }
                v *= g0 + (g1 - g0) * t
                v = max(-1, min(1, v))
                data[i * ch + c] = v
                pk = max(pk, abs(v))
            }
        }
        slotPeak[s] = max(pk, slotPeak[s] * 0.8)
    }
}
