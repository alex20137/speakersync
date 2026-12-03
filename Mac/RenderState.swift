import Foundation
import AudioToolbox
import Accelerate
import os

/// Speaker placement passed from the UI to the renderer.
struct SlotLayout: Equatable {
    var azimuth: Double
    var stereoPair: Bool   // use both device channels as two speakers (e.g. MacBook L/R)
    var spread: Double     // ± degrees around `azimuth` for a stereo pair
    var channels: Int
}

/// Precomputed routing for the current speaker layout. Two copies are kept and swapped,
/// so the UI can rebuild one while the audio thread reads the other.
final class UpmixLayout {
    static let maxVirtual = 16
    /// Number of virtual speakers (a stereo-pair device contributes two).
    var count = 0
    /// Constant-power panning gains: pan[degree * maxVirtual + v], degree 0..<360 (0 = front, 90 = right).
    let pan = UnsafeMutablePointer<Float>.allocate(capacity: 360 * UpmixLayout.maxVirtual)
    let ambL = UnsafeMutablePointer<Float>.allocate(capacity: UpmixLayout.maxVirtual)
    let ambR = UnsafeMutablePointer<Float>.allocate(capacity: UpmixLayout.maxVirtual)
    let extraDelay = UnsafeMutablePointer<Int32>.allocate(capacity: UpmixLayout.maxVirtual)
    let azimuth = UnsafeMutablePointer<Float>.allocate(capacity: UpmixLayout.maxVirtual)
    /// Virtual speaker for (slot, channel 0/1): slotVirtual[slot * 2 + ch].
    let slotVirtual = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots * 2)
    var bassGain: Float = 0
    var bassOn = false
    /// Clean stereo mode: how much L and R each virtual speaker plays (full level, no FFT).
    let stereoL = UnsafeMutablePointer<Float>.allocate(capacity: UpmixLayout.maxVirtual)
    let stereoR = UnsafeMutablePointer<Float>.allocate(capacity: UpmixLayout.maxVirtual)

    init() {
        pan.initialize(repeating: 0, count: 360 * UpmixLayout.maxVirtual)
        for p in [ambL, ambR, azimuth, stereoL, stereoR] { p.initialize(repeating: 0, count: UpmixLayout.maxVirtual) }
        extraDelay.initialize(repeating: 0, count: UpmixLayout.maxVirtual)
        slotVirtual.initialize(repeating: 0, count: RenderState.maxSlots * 2)
    }

    /// Builds the routing tables (UI thread).
    func build(slots: [SlotLayout], settings: UpmixSettings, sampleRate: Double) {
        var az: [Double] = []
        for (s, sl) in slots.enumerated() where s < RenderState.maxSlots {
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

        // Group speakers that share a position, then pan pairwise around the circle.
        var groups: [(az: Double, members: [Int])] = []
        for v in 0..<n {
            if let gi = groups.firstIndex(where: { abs(Placement.normalize($0.az - az[v])) < 1 }) {
                groups[gi].members.append(v)
            } else {
                groups.append((az[v], [v]))
            }
        }
        groups.sort { $0.az < $1.az }
        for d in 0..<360 {
            let target = Placement.normalize(Double(d))
            var gains = [Double](repeating: 0, count: groups.count)
            if groups.count == 1 {
                gains[0] = 1
            } else if groups.count > 1 {
                // Find the adjacent pair (i, i+1 wrapping) that brackets the target direction.
                for i in 0..<groups.count {
                    let a = groups[i].az
                    var b = groups[(i + 1) % groups.count].az
                    if b <= a { b += 360 }
                    var t = target
                    if t < a { t += 360 }
                    if t >= a && t < b {
                        let x = (t - a) / (b - a)
                        gains[i] = cos(x * .pi / 2)
                        gains[(i + 1) % groups.count] = sin(x * .pi / 2)
                        break
                    }
                }
            }
            for (gi, g) in groups.enumerated() {
                let share = Float(g.members.count).squareRoot()
                for v in g.members { pan[d * mv + v] = Float(gains[gi]) / share }
            }
        }

        // Ambience: left residual to speakers on the left, right residual to the right.
        // Front and rear groups are normalized separately so adding speakers doesn't make it louder.
        let hasRear = az.contains { abs($0) >= 95 }
        let frontW = hasRear ? 0.7 : 1.0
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
        // A side with no speakers at all (e.g. everything on the right): send its ambience to the other side.
        for v in 0..<n {
            ambL[v] = Float(wl.allSatisfy({ $0 == 0 }) ? wr[v] : wl[v])
            ambR[v] = Float(wr.allSatisfy({ $0 == 0 }) ? wl[v] : wr[v])
            extraDelay[v] = abs(az[v]) >= 95 ? Int32(settings.rearDelayMs / 1000 * sampleRate) : 0
        }
        bassOn = settings.bassToAll && n > 1
        bassGain = n > 0 ? Float(0.7071 / Double(n).squareRoot()) : 0
        // Clean stereo: anything more than 15° off-center plays its side's channel at full level,
        // a centered speaker plays both (-3 dB each). Speakers behind you mirror the front.
        for v in 0..<n {
            var a = az[v]
            if abs(a) > 90 { a = (a < 0 ? -1 : 1) * (180 - abs(a)) }
            let p = max(-1, min(1, a / 15))
            let th = (p + 1) * .pi / 4
            stereoL[v] = Float(cos(th))
            stereoR[v] = Float(sin(th))
        }
        count = n
    }
}

/// Everything the real-time IOProc touches. All storage is preallocated; the audio thread
/// never allocates or locks (except a try-lock around the file buffer).
///
/// Signal flow:
///   source (tap / file / noise) -> master gain -> STFT upmixer -> one ring buffer per virtual speaker
///   -> each speaker reads its ring `delay` frames in the past -> gain -> device.
///
/// The upmixer works like a modern AV receiver: for every frequency band it estimates
/// where the sound sits in the stereo image (and whether it's out of phase = "behind you"),
/// splits it into a direct part and an ambient part, pans the direct part to that direction
/// across the real speakers, and spreads the ambience to the sides/rear.
/// Because all speakers run on ONE aggregate clock, delaying the fast ones by
/// (slowest latency − their latency) lines everything up with the slowest Bluetooth speaker.
final class RenderState {
    static let maxSlots = 8
    static let maxBuffers = 32
    static let ringSize = 1 << 17            // ~2.7 s at 48 kHz
    static let maxFrames = 8192
    static let fftN = 1024                   // ~21 ms window at 48 kHz
    static let hop = 256
    /// Extra frames of latency added by the upmixer.
    static let processingLatency = fftN
    static var maxDelayFrames: Int { ringSize - 2 * maxFrames - fftN }

    enum Source: Int32 { case tap = 0, file = 1, noise = 2, silence = 3, orbit = 4, multichannel = 5 }
    static let maxInputChannels = 16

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
    // Per-slot audio-thread state
    private let curGain = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)
    private let curDelay = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxSlots)
    let slotPeak = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots)
    // Per-speaker bass (low-shelf) EQ: 5 biquad coefficients per slot, state per slot channel.
    private let eqCoef = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots * 5)
    private let eqOn = UnsafeMutablePointer<Bool>.allocate(capacity: RenderState.maxSlots)
    private let eqState = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxSlots * 8 * 2)

    // Global parameters
    var masterTarget: Float = 1

    // Master graphic EQ (10 peaking bands, Double precision for clean low bands).
    // The UI thread writes `meqPending*` and raises `meqDirty`; the audio thread adopts it at the next block.
    static let eqBandCount = 10
    private let meqCoef = UnsafeMutablePointer<Double>.allocate(capacity: 10 * 5)
    private let meqPending = UnsafeMutablePointer<Double>.allocate(capacity: 10 * 5)
    private let meqBandOn = UnsafeMutablePointer<Bool>.allocate(capacity: 10)
    private let meqPendingBandOn = UnsafeMutablePointer<Bool>.allocate(capacity: 10)
    private let meqState = UnsafeMutablePointer<Double>.allocate(capacity: (RenderState.maxInputChannels + 2) * 10 * 2)
    private var meqPendingGain: Float = 1
    private var meqPendingOn = false
    private var meqDirty = false
    private var meqOn = false
    private var meqGain: Float = 1
    private var meqGainCur: Float = 1

    // Bass management: a Linkwitz-Riley 4th-order crossover takes the deep bass out of every channel
    // and sends it (summed to mono) to one capable speaker, like a receiver with a subwoofer.
    // Coefficients: [LP b0 b1 b2 a1 a2, HP b0 b1 b2 a1 a2]; each LR4 filter is two identical Butterworth biquads.
    private let bmCoef = UnsafeMutablePointer<Double>.allocate(capacity: 10)
    private let bmPending = UnsafeMutablePointer<Double>.allocate(capacity: 10)
    /// High-pass state per input channel (2 sections x 2 values), plus the low-pass state of the mono sum.
    private let bmHPState = UnsafeMutablePointer<Double>.allocate(capacity: (RenderState.maxInputChannels + 2) * 4)
    private let bmLPState = UnsafeMutablePointer<Double>.allocate(capacity: 4)
    /// The mono bass lane, on the same time base as the virtual speaker rings.
    private let lowRing = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.ringSize)
    private var bmPendingOn = false, bmPendingSlot: Int32 = -1, bmPendingLevel: Float = 1
    private var bmDirty = false
    private var bmOn = false
    /// Slot that plays the bass lane (-1 = none).
    private(set) var bassSlot: Int32 = -1
    private var bmLevel: Float = 1
    private var masterCur: Float = 1
    var source: Source = .silence
    var stereoMode = false
    var stageWidth: Float = 55
    var rearSteering: Float = 0.8
    private(set) var sampleRate: Double = 48000
    var inputPeak: Float = 0
    /// Direction of the orbit test sound (degrees), readable by the UI.
    private(set) var orbitAzimuth: Float = 0

    // Layout double buffer
    private let layoutA = UpmixLayout()
    private let layoutB = UpmixLayout()
    private var useB = false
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
    // Per-bin smoothed statistics and per-frame products
    private let pLL, pRR, cR, cI: UnsafeMutablePointer<Float>
    private let dRe, dIm, aLRe, aLIm, aRRe, aRIm, bassW: UnsafeMutablePointer<Float>
    private let azIdx: UnsafeMutablePointer<Int32>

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
    // Tone-matching sweeps: one per speaker after the chirps.
    private var sweep = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private var sweepLen = 0
    private var sweepBase = 0      // frames from calibStart to the first sweep
    private var sweepStride = 0    // frames between sweeps

    // Per-speaker tone EQ (tone matching): `toneBands` octave peaking filters per speaker.
    // Same handoff as the master EQ: the UI writes pending + dirty, the audio thread adopts it.
    static let toneBands = 9
    private let toneCoef = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots * 9 * 5)
    private let tonePending = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots * 9 * 5)
    private let toneOn = UnsafeMutablePointer<Bool>.allocate(capacity: RenderState.maxSlots)
    private let tonePendingOn = UnsafeMutablePointer<Bool>.allocate(capacity: RenderState.maxSlots)
    private let toneDirty = UnsafeMutablePointer<Bool>.allocate(capacity: RenderState.maxSlots)
    private let toneState = UnsafeMutablePointer<Double>.allocate(capacity: RenderState.maxSlots * 8 * 9 * 2)
    private let slotTmp = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    private let noiseBuf = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxFrames)
    /// Chirp level: follows the volume slider (40% of it), between -34 and -6 dBFS.
    /// The analyzer has ~50 dB of headroom, so quiet chirps still time to well under 0.1 ms,
    /// and they don't overload a microphone sitting next to a speaker.
    var calibGain: Float { min(0.5, max(0.02, masterTarget * 0.4)) }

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
    /// Index of the first input buffer belonging to the surround device (-1 = none).
    var surroundInputBuffer = -1
    private let mcIn = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels * RenderState.maxFrames)
    let chAzimuth = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels)
    let chKind = UnsafeMutablePointer<Int32>.allocate(capacity: RenderState.maxInputChannels)
    let chGain = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels)
    var chCount = 0
    /// Per input channel level (UI reads) — shows whether an app is really sending surround.
    let inChPeak = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels)
    private let mix = UnsafeMutablePointer<Float>.allocate(capacity: RenderState.maxInputChannels * UpmixLayout.maxVirtual)
    private var silentSurroundFrames = 0
    /// True while non-front channels carry signal: render them discretely instead of upmixing L/R.
    private(set) var discreteActive = false
    private var wasDiscrete = false

    init() {
        func alloc(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        let h = RenderState.fftN / 2
        pLL = alloc(h); pRR = alloc(h); cR = alloc(h); cI = alloc(h)
        dRe = alloc(h); dIm = alloc(h); aLRe = alloc(h); aLIm = alloc(h); aRRe = alloc(h); aRIm = alloc(h)
        bassW = alloc(h)
        azIdx = UnsafeMutablePointer<Int32>.allocate(capacity: h)
        azIdx.initialize(repeating: 0, count: h)
        sL = DSPSplitComplex(realp: alloc(h), imagp: alloc(h))
        sR = DSPSplitComplex(realp: alloc(h), imagp: alloc(h))
        sY = DSPSplitComplex(realp: alloc(h), imagp: alloc(h))
        fftSetup = vDSP_create_fftsetup(vDSP_Length(log2(Double(RenderState.fftN))), FFTRadix(kFFTRadix2))!

        vring.initialize(repeating: 0, count: UpmixLayout.maxVirtual * RenderState.ringSize)
        ola.initialize(repeating: 0, count: UpmixLayout.maxVirtual * RenderState.fftN)
        for p in [scratchL, scratchR] { p.initialize(repeating: 0, count: RenderState.maxFrames) }
        for p in [inHistL, inHistR, frame] { p.initialize(repeating: 0, count: RenderState.fftN) }
        // sqrt of a periodic Hann window for analysis and synthesis (Hann at 75% overlap sums to 2).
        for i in 0..<RenderState.fftN {
            window[i] = Float((0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(RenderState.fftN))).squareRoot())
        }
        bufferSlot.initialize(repeating: -1, count: RenderState.maxBuffers)
        bufferChanOffset.initialize(repeating: 0, count: RenderState.maxBuffers)
        for p in [targetGain, curGain, slotPeak] { p.initialize(repeating: 0, count: RenderState.maxSlots) }
        for p in [targetDelay, curDelay, calibOrder] { p.initialize(repeating: 0, count: RenderState.maxSlots) }
        slotChannels.initialize(repeating: 2, count: RenderState.maxSlots)
        eqCoef.initialize(repeating: 0, count: RenderState.maxSlots * 5)
        meqCoef.initialize(repeating: 0, count: 10 * 5)
        meqPending.initialize(repeating: 0, count: 10 * 5)
        meqBandOn.initialize(repeating: false, count: 10)
        meqPendingBandOn.initialize(repeating: false, count: 10)
        meqState.initialize(repeating: 0, count: (RenderState.maxInputChannels + 2) * 10 * 2)
        bmCoef.initialize(repeating: 0, count: 10)
        bmPending.initialize(repeating: 0, count: 10)
        bmHPState.initialize(repeating: 0, count: (RenderState.maxInputChannels + 2) * 4)
        bmLPState.initialize(repeating: 0, count: 4)
        lowRing.initialize(repeating: 0, count: RenderState.ringSize)
        eqOn.initialize(repeating: false, count: RenderState.maxSlots)
        eqState.initialize(repeating: 0, count: RenderState.maxSlots * 8 * 2)
        chirp.initialize(to: 0)
        sweep.initialize(to: 0)
        toneCoef.initialize(repeating: 0, count: RenderState.maxSlots * 9 * 5)
        tonePending.initialize(repeating: 0, count: RenderState.maxSlots * 9 * 5)
        for p in [toneOn, tonePendingOn, toneDirty] { p.initialize(repeating: false, count: RenderState.maxSlots) }
        toneState.initialize(repeating: 0, count: RenderState.maxSlots * 8 * 9 * 2)
        slotTmp.initialize(repeating: 0, count: RenderState.maxFrames)
        noiseBuf.initialize(repeating: 0, count: RenderState.maxFrames)
        mcIn.initialize(repeating: 0, count: RenderState.maxInputChannels * RenderState.maxFrames)
        for p in [chAzimuth, chGain, inChPeak] { p.initialize(repeating: 0, count: RenderState.maxInputChannels) }
        chKind.initialize(repeating: 0, count: RenderState.maxInputChannels)
        mix.initialize(repeating: 0, count: RenderState.maxInputChannels * UpmixLayout.maxVirtual)
        configureBass()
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

    private func configureBass() {
        // Full bass management below 100 Hz, crossfading back to directional by 180 Hz.
        for k in 0..<half {
            let f = Double(k) * sampleRate / Double(N)
            bassW[k] = Float(max(0, min(1, (180 - f) / 80)))
        }
    }

    /// Called (engine stopped) before each start.
    func configure(sampleRate: Double) {
        self.sampleRate = sampleRate
        configureBass()
        frameCounter = 0
        inCount = 0
        hopCounter = 0
        calibActive = false
        identifySlot = -1
        vring.update(repeating: 0, count: mv * RenderState.ringSize)
        ola.update(repeating: 0, count: mv * N)
        inHistL.update(repeating: 0, count: N)
        inHistR.update(repeating: 0, count: N)
        for p in [pLL, pRR, cR, cI] { p.update(repeating: 0, count: half) }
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

    /// Low-shelf EQ below ~150 Hz for one speaker (RBJ cookbook), in dB. 0 = off.
    /// RBJ peaking filter, one octave wide (Q 1.41), as in a classic graphic EQ.
    static func peakingCoefs(freq: Double, gainDB: Double, sampleRate: Double, q: Double = 1.41) -> [Double] {
        let f = min(freq, sampleRate * 0.45)
        let A = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * f / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cs = cos(w0)
        let a0 = 1 + alpha / A
        return [(1 + alpha * A) / a0, -2 * cs / a0, (1 - alpha * A) / a0, -2 * cs / a0, (1 - alpha / A) / a0]
    }

    func setMasterEQ(_ eq: EQSettings, sampleRate rate: Double? = nil) {
        let sampleRate = rate ?? self.sampleRate
        for b in 0..<RenderState.eqBandCount {
            let g = b < eq.gainsDB.count ? eq.gainsDB[b] : 0
            let c = RenderState.peakingCoefs(freq: EQSettings.bands[b], gainDB: g, sampleRate: sampleRate)
            for k in 0..<5 { meqPending[b * 5 + k] = c[k] }
            meqPendingBandOn[b] = abs(g) >= 0.05
        }
        meqPendingGain = Float(pow(10, eq.preampDB / 20))
        meqPendingOn = eq.on
        meqDirty = true
    }

    /// Runs the master EQ in place on one channel. `stateIndex` picks that channel's filter memory.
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
        if meqDirty {
            meqDirty = false
            meqCoef.update(from: meqPending, count: 10 * 5)
            meqBandOn.update(from: meqPendingBandOn, count: 10)
            if meqPendingOn && !meqOn {
                meqState.update(repeating: 0, count: (RenderState.maxInputChannels + 2) * 10 * 2)
                meqGainCur = meqPendingGain
            }
            meqOn = meqPendingOn
            meqGain = meqPendingGain
        }
        guard meqOn else { return }
        let g0 = meqGainCur, g1 = meqGain
        switch source {
        case .tap, .file:
            applyMasterEQ(scratchL, n, 0, g0, g1)
            applyMasterEQ(scratchR, n, 1, g0, g1)
        case .multichannel:
            let maxF = RenderState.maxFrames
            for j in 0..<min(chCount, RenderState.maxInputChannels) {
                applyMasterEQ(mcIn + j * maxF, n, 2 + j, g0, g1)
            }
            scratchL.update(from: mcIn, count: n)
            scratchR.update(from: mcIn + maxF, count: n)
        case .noise, .orbit, .silence:
            break   // test sounds stay neutral
        }
        meqGainCur = g1
    }

    /// Butterworth (Q 0.7071) low- or high-pass biquad: [b0, b1, b2, a1, a2].
    static func butterworth(lowPass: Bool, freq: Double, sampleRate: Double) -> [Double] {
        let w0 = 2 * Double.pi * min(freq, sampleRate * 0.45) / sampleRate
        let cs = cos(w0)
        let alpha = sin(w0) / (2 * 0.7071067811865476)
        let a0 = 1 + alpha
        let b0 = (lowPass ? (1 - cs) : (1 + cs)) / 2
        let b1 = lowPass ? (1 - cs) : -(1 + cs)
        return [b0 / a0, b1 / a0, b0 / a0, -2 * cs / a0, (1 - alpha) / a0]
    }

    /// Route deep bass to `slot` only (crossover at `crossoverHz`), or turn bass management off.
    func setBassManagement(on: Bool, slot: Int, crossoverHz: Double, levelDB: Double, sampleRate rate: Double? = nil) {
        let sr = rate ?? sampleRate
        let lp = RenderState.butterworth(lowPass: true, freq: crossoverHz, sampleRate: sr)
        let hp = RenderState.butterworth(lowPass: false, freq: crossoverHz, sampleRate: sr)
        for k in 0..<5 { bmPending[k] = lp[k]; bmPending[5 + k] = hp[k] }
        bmPendingOn = on && slot >= 0 && slot < RenderState.maxSlots
        bmPendingSlot = Int32(bmPendingOn ? slot : -1)
        bmPendingLevel = Float(pow(10, levelDB / 20))
        bmDirty = true
    }

    /// Two cascaded biquads (= one LR4 half) over one sample. `z` holds 4 state values.
    @inline(__always)
    private func lr4(_ x: Double, _ c: UnsafeMutablePointer<Double>, _ z: UnsafeMutablePointer<Double>) -> Double {
        let b0 = c[0], b1 = c[1], b2 = c[2], a1 = c[3], a2 = c[4]
        let y1 = b0 * x + z[0]
        z[0] = b1 * x - a1 * y1 + z[1]
        z[1] = b2 * x - a2 * y1
        let y2 = b0 * y1 + z[2]
        z[2] = b1 * y1 - a1 * y2 + z[3]
        z[3] = b2 * y1 - a2 * y2
        return y2
    }

    /// Splits the source: high-passes every channel in place and writes the mono low band to `lowRing`.
    /// `zeroLatency`: the render path that follows adds no delay (clean stereo, discrete), so the bass
    /// lane is written `fftN` back, exactly like those paths write the speaker rings.
    private func runBassManagement(_ n: Int, discrete: Bool, zeroLatency: Bool, _ m0: Float, _ mt: Float) {
        if bmDirty {
            bmDirty = false
            bmCoef.update(from: bmPending, count: 10)
            if bmPendingOn && !bmOn {
                bmHPState.update(repeating: 0, count: (RenderState.maxInputChannels + 2) * 4)
                bmLPState.update(repeating: 0, count: 4)
            }
            bmOn = bmPendingOn
            bassSlot = bmPendingSlot
            bmLevel = bmPendingLevel
        }
        let base = inCount - (zeroLatency ? Int64(N) : 0)
        let active = bmOn && (source == .tap || source == .file || source == .multichannel)
        guard active else {
            for i in 0..<n { lowRing[Int(base + Int64(i)) & mask] = 0 }
            return
        }
        let lpC = bmCoef, hpC = bmCoef + 5
        let invN = 1 / Float(n)
        let lvl = bmLevel
        let maxF = RenderState.maxFrames
        if discrete {
            let lfe = ChannelKind.lfe.rawValue, unused = ChannelKind.unused.rawValue
            for i in 0..<n {
                var sum = 0.0
                for j in 0..<min(chCount, RenderState.maxInputChannels) where chKind[j] != unused {
                    let p = mcIn + j * maxF + i
                    if chKind[j] == lfe {
                        sum += Double(p.pointee * chGain[j]) * 1.4     // LFE only feeds the bass speaker
                        p.pointee = 0
                    } else {
                        sum += Double(p.pointee * chGain[j]) * 0.5
                        p.pointee = Float(lr4(Double(p.pointee), hpC, bmHPState + (2 + j) * 4))
                    }
                }
                let g = m0 + (mt - m0) * Float(i) * invN
                lowRing[Int(base + Int64(i)) & mask] = Float(lr4(sum, lpC, bmLPState)) * lvl * g
            }
            scratchL.update(from: mcIn, count: n)
            scratchR.update(from: mcIn + maxF, count: n)
        } else {
            for i in 0..<n {
                let l = Double(scratchL[i]), r = Double(scratchR[i])
                // L+R at -3 dB: centred (mono) bass keeps its level, hard-panned bass loses 3 dB.
                let low = lr4((l + r) * 0.7071, lpC, bmLPState)
                scratchL[i] = Float(lr4(l, hpC, bmHPState))
                scratchR[i] = Float(lr4(r, hpC, bmHPState + 4))
                let g = m0 + (mt - m0) * Float(i) * invN
                lowRing[Int(base + Int64(i)) & mask] = Float(low) * lvl * g
            }
        }
    }

    /// Tone-matching EQ for one speaker: gains (dB) for `ToneMatch.eqBands`, or nil to turn it off.
    func setTone(slot s: Int, gainsDB: [Double]?, sampleRate rate: Double? = nil) {
        guard s < RenderState.maxSlots else { return }
        let sr = rate ?? sampleRate
        let g = gainsDB ?? []
        for b in 0..<RenderState.toneBands {
            let c = ToneMatch.peaking(freq: ToneMatch.eqBands[b], gainDB: b < g.count ? g[b] : 0, sampleRate: sr)
            for k in 0..<5 { tonePending[(s * 9 + b) * 5 + k] = c[k] }
        }
        tonePendingOn[s] = g.contains { abs($0) >= 0.05 }
        toneDirty[s] = true
    }

    func setBass(slot s: Int, db: Double) {
        guard s < RenderState.maxSlots else { return }
        if abs(db) < 0.05 { eqOn[s] = false; return }
        let A = pow(10, db / 40)
        // 250 Hz corner: reaches the 150-350 Hz "boom/boxiness" of small speakers, not just deep bass.
        let w0 = 2 * Double.pi * 250 / sampleRate
        let cs = cos(w0), sn = sin(w0)
        let alpha = sn / 2 * 2.0.squareRoot()          // shelf slope S = 1
        let sq = 2 * A.squareRoot() * alpha
        let a0 = (A + 1) + (A - 1) * cs + sq
        let c = eqCoef + s * 5
        c[0] = Float(A * ((A + 1) - (A - 1) * cs + sq) / a0)
        c[1] = Float(2 * A * ((A - 1) - (A + 1) * cs) / a0)
        c[2] = Float(A * ((A + 1) - (A - 1) * cs - sq) / a0)
        c[3] = Float(-2 * ((A - 1) + (A + 1) * cs) / a0)
        c[4] = Float(((A + 1) + (A - 1) * cs - sq) / a0)
        eqOn[s] = true
    }

    func setLayout(_ slots: [SlotLayout], settings: UpmixSettings) {
        let next = useB ? layoutA : layoutB
        next.build(slots: slots, settings: settings, sampleRate: sampleRate)
        useB.toggle()
        stereoMode = settings.mode == .stereo
        stageWidth = Float(settings.stageWidth)
        rearSteering = Float(settings.rearSteering)
    }

    var currentLayout: UpmixLayout { useB ? layoutB : layoutA }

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
        let oldSweep = sweep
        if let d = plan.sweepDuration, !plan.useCurrentDelays {
            let sw = Chirp.makeLog(sampleRate: sampleRate, duration: d, f0: ToneMatch.sweepF0, f1: ToneMatch.sweepF1)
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
        let lay = useB ? layoutB : layoutA

        fillSource(inData, n)
        runMasterEQ(n)

        // Master gain, then feed the STFT upmixer one hop at a time.
        let mt = masterTarget, m0 = masterCur
        var ip: Float = 0
        let invN = 1 / Float(n)
        let hop = RenderState.hop
        let discrete = source == .multichannel && discreteActive
        let direct = !discrete && stereoMode && source != .orbit
        runBassManagement(n, discrete: discrete, zeroLatency: discrete || direct, m0, mt)
        if discrete {
            renderDiscrete(lay, n, m0, mt)
        } else if direct {
            renderDirectStereo(lay, n, m0, mt, &ip)
        } else if wasDiscrete {
            // Back to upmixing: drop stale overlap-add state.
            ola.update(repeating: 0, count: mv * N)
        }
        wasDiscrete = discrete || direct
        for i in 0..<n where !discrete && !direct {
            let g = m0 + (mt - m0) * Float(i) * invN
            let sl = scratchL[i], sr = scratchR[i]
            ip = max(ip, abs(sl), abs(sr))
            let w = Int(inCount & Int64(N - 1))
            inHistL[w] = sl * g
            inHistR[w] = sr * g
            inCount += 1
            hopCounter += 1
            if hopCounter == hop {
                hopCounter = 0
                processFrame(lay)
            }
        }
        masterCur = mt
        if discrete { for j in 0..<chCount { ip = max(ip, inChPeak[j]) } }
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
            renderSlot(slot, raw.assumingMemoryBound(to: Float.self), ch, Int(bufferChanOffset[b]), n, now, lay)
        }
        for s in 0..<RenderState.maxSlots {
            curGain[s] = targetGain[s]
            curDelay[s] = targetDelay[s]
        }
        frameCounter = now + Int64(n)
        if calibActive && frameCounter > calibEnd { calibActive = false }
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

    private func processFrame(_ lay: UpmixLayout) {
        let V = lay.count
        // Clear overlap buffers of speakers that were just added.
        if V > lastCount { for v in lastCount..<min(V, mv) { (ola + v * N).update(repeating: 0, count: N) } }
        lastCount = V
        guard V > 0 else { return }

        forwardFFT(inHistL, into: &sL)
        forwardFFT(inHistR, into: &sR)

        let orbit = source == .orbit
        if orbit {
            orbitAzimuth += Float(360.0 * Double(RenderState.hop) / (sampleRate * 5))   // one lap per 5 s
            if orbitAzimuth >= 360 { orbitAzimuth -= 360 }
        }
        let W = stageWidth
        let steer = rearSteering
        let alpha: Float = 0.92, beta: Float = 0.08
        let analyze = !stereoMode || orbit

        if analyze {
            let orbitIdx = azIndex(orbitAzimuth)
            for k in 1..<half {
                let lr = sL.realp[k], li = sL.imagp[k], rr = sR.realp[k], ri = sR.imagp[k]
                if orbit {
                    dRe[k] = lr; dIm[k] = li
                    aLRe[k] = 0; aLIm[k] = 0; aRRe[k] = 0; aRIm[k] = 0
                    azIdx[k] = orbitIdx
                    continue
                }
                // Smoothed auto/cross spectra
                pLL[k] = alpha * pLL[k] + beta * (lr * lr + li * li)
                pRR[k] = alpha * pRR[k] + beta * (rr * rr + ri * ri)
                cR[k] = alpha * cR[k] + beta * (lr * rr + li * ri)
                cI[k] = alpha * cI[k] + beta * (li * rr - lr * ri)
                // Primary/ambient split via PCA of the 2x2 covariance [[p, c], [c*, q]].
                // Principal direction = where the dominant (panned) sound sits; the smaller
                // eigenvalue = energy of the uncorrelated ambience in each channel.
                let p = pLL[k], q = pRR[k], cr = cR[k], ci = cI[k]
                let h = 0.5 * (p - q)
                let disc = (h * h + cr * cr + ci * ci).squareRoot()
                let l1 = 0.5 * (p + q) + disc
                let l2 = max(0, 0.5 * (p + q) - disc)
                var e0r: Float, e0i: Float, e1r: Float, e1i: Float
                if p >= q { e0r = l1 - q; e0i = 0; e1r = cr; e1i = -ci }
                else { e0r = cr; e0i = ci; e1r = l1 - p; e1i = 0 }
                let en = (e0r * e0r + e0i * e0i + e1r * e1r + e1i * e1i).squareRoot()
                if en < 1e-20 {
                    dRe[k] = 0; dIm[k] = 0
                    aLRe[k] = lr; aLIm[k] = li; aRRe[k] = rr; aRIm[k] = ri
                    azIdx[k] = 0
                    continue
                }
                e0r /= en; e0i /= en; e1r /= en; e1i /= en
                let gD = l1 > 1e-20 ? (l1 - l2) / l1 : 0
                // Direct signal = projection onto the principal direction.
                let sr = gD * (e0r * lr + e0i * li + e1r * rr + e1i * ri)
                let si = gD * (e0r * li - e0i * lr + e1r * ri - e1i * rr)
                dRe[k] = sr; dIm[k] = si
                // Ambience = whatever the direct part doesn't explain.
                aLRe[k] = lr - (e0r * sr - e0i * si); aLIm[k] = li - (e0r * si + e0i * sr)
                aRRe[k] = rr - (e1r * sr - e1i * si); aRIm[k] = ri - (e1r * si + e1i * sr)
                // Direction: stereo position -> front arc; out-of-phase -> swing toward the back.
                let a = (e0r * e0r + e0i * e0i).squareRoot()
                let b = (e1r * e1r + e1i * e1i).squareRoot()
                let panPos = atan2f(b, a) / (Float.pi / 4) - 1          // -1 left ... +1 right
                let cosPhase = (e0r * e1r + e0i * e1i) / (a * b + 1e-20)
                // Phase only means something when both channels carry the sound (2ab = 1 at center).
                let back = max(0, -cosPhase) * steer * min(1, 2 * a * b)
                let frontAz = panPos * W * (Float.pi / 180)
                let rearAz = (panPos >= 0 ? 1 : -1) * (180 - 70 * abs(panPos)) * (Float.pi / 180)
                // Interpolate as vectors so a centered sound goes straight back instead of via a side.
                let vx = (1 - back) * sinf(frontAz) + back * sinf(rearAz)
                let vy = (1 - back) * cosf(frontAz) + back * cosf(rearAz)
                azIdx[k] = azIndex(atan2f(vx, vy) * 180 / Float.pi)
            }
        }

        let bassOn = lay.bassOn && !orbit
        let bg = lay.bassGain
        let tLi = Int(azIndex(-W)), tRi = Int(azIndex(W))
        let scale = 1 / Float(4 * N)   // zrip round trip = 2N, Hann OLA at 75% overlap = 2
        let ring = RenderState.ringSize
        let base = inCount - Int64(N)  // absolute index of ola[0]

        for v in 0..<V {
            let aL = orbit ? 0 : lay.ambL[v], aR = orbit ? 0 : lay.ambR[v]
            let gl = lay.pan[tLi * mv + v], gr = lay.pan[tRi * mv + v]
            for k in 1..<half {
                var yr: Float, yi: Float
                if analyze {
                    let g = lay.pan[Int(azIdx[k]) * mv + v]
                    yr = g * dRe[k] + aL * aLRe[k] + aR * aRRe[k]
                    yi = g * dIm[k] + aL * aLIm[k] + aR * aRIm[k]
                } else {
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
            sY.realp[0] = 0   // drop DC
            sY.imagp[0] = 0   // and Nyquist
            vDSP_fft_zrip(fftSetup, &sY, 1, log2n, FFTDirection(FFT_INVERSE))
            frame.withMemoryRebound(to: DSPComplex.self, capacity: half) { c in
                vDSP_ztoc(&sY, 1, c, 2, vDSP_Length(half))
            }
            let o = ola + v * N
            for i in 0..<N { o[i] += frame[i] * window[i] * scale }
            // First `hop` samples are now final: publish them to this speaker's ring.
            let r = vring + v * ring
            for j in 0..<RenderState.hop { r[Int(base + Int64(j)) & mask] = o[j] }
            (o).update(from: o + RenderState.hop, count: N - RenderState.hop)
            (o + N - RenderState.hop).update(repeating: 0, count: RenderState.hop)
        }
    }

    // MARK: Clean stereo

    /// Each speaker plays plain L, R or both at full level: no frequency-domain processing at all.
    private func renderDirectStereo(_ lay: UpmixLayout, _ n: Int, _ m0: Float, _ mt: Float, _ ip: inout Float) {
        let V = lay.count
        let invN = 1 / Float(n)
        for i in 0..<n {
            let g = m0 + (mt - m0) * Float(i) * invN
            let l = scratchL[i], r = scratchR[i]
            ip = max(ip, abs(l), abs(r))
            // Readers look `fftN` frames back (the upmixer's latency). Direct paths don't need it,
            // so write that far back and the sample is heard with zero added delay.
            let idx = Int(inCount - Int64(N)) & mask
            for v in 0..<V {
                vring[v * RenderState.ringSize + idx] = (lay.stereoL[v] * l + lay.stereoR[v] * r) * g
            }
            let w = Int(inCount & Int64(N - 1))
            inHistL[w] = l * g
            inHistR[w] = r * g
            inCount += 1
        }
        hopCounter = 0
    }

    // MARK: Discrete surround

    /// Real 5.1 / 7.1 / 7.1.4 input: every channel already has a direction, so just pan each one
    /// to its standard angle across the real speakers (no guessing, no FFT).
    private func renderDiscrete(_ lay: UpmixLayout, _ n: Int, _ m0: Float, _ mt: Float) {
        let V = lay.count
        guard V > 0 else { inCount += Int64(n); return }
        let spread = 1 / Float(V).squareRoot()
        for j in 0..<chCount {
            let kind = chKind[j]
            for v in 0..<V {
                var g: Float = 0
                if kind == ChannelKind.speaker.rawValue {
                    g = lay.pan[Int(azIndex(chAzimuth[j])) * mv + v] * chGain[j]
                } else if kind == ChannelKind.lfe.rawValue {
                    g = 1.4 * spread * chGain[j]          // LFE to every speaker (bass management)
                } else if kind == ChannelKind.overhead.rawValue {
                    g = spread * chGain[j]
                }
                mix[j * mv + v] = g
            }
        }
        let invN = 1 / Float(n)
        let maxF = RenderState.maxFrames
        for i in 0..<n {
            let g = m0 + (mt - m0) * Float(i) * invN
            let idx = Int(inCount - Int64(N)) & mask   // zero added latency (see renderDirectStereo)
            for v in 0..<V {
                var acc: Float = 0
                for j in 0..<chCount { acc += mix[j * mv + v] * mcIn[j * maxF + i] }
                vring[v * RenderState.ringSize + idx] = acc * g
            }
            // Keep the upmixer's history fresh so switching back is seamless.
            let w = Int(inCount & Int64(N - 1))
            inHistL[w] = mcIn[i] * g
            inHistR[w] = mcIn[maxF + i] * g
            inCount += 1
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
            let inp = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            let bi = surroundInputBuffer
            let maxF = RenderState.maxFrames
            guard bi >= 0, inp.count > bi, let d = inp[bi].mData else {
                scratchL.update(repeating: 0, count: n)
                scratchR.update(repeating: 0, count: n)
                mcIn.update(repeating: 0, count: RenderState.maxInputChannels * maxF)
                return
            }
            let ch = Int(inp[bi].mNumberChannels)
            let p = d.assumingMemoryBound(to: Float.self)
            let m = min(n, Int(inp[bi].mDataByteSize) / MemoryLayout<Float>.size / max(ch, 1))
            var surroundEnergy: Float = 0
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
                // Anything beyond front L/R (center, surrounds, heights) means real surround content.
                if j >= 2 && j < chCount && chKind[j] != ChannelKind.unused.rawValue { surroundEnergy = max(surroundEnergy, pk) }
            }
            scratchL.update(from: mcIn, count: n)
            scratchR.update(from: mcIn + maxF, count: n)
            if surroundEnergy > 3e-4 {          // about -70 dBFS
                silentSurroundFrames = 0
                discreteActive = true
            } else {
                silentSurroundFrames += n
                if silentSurroundFrames > Int(1.5 * sampleRate) { discreteActive = false }
            }
        case .noise, .orbit:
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

    // MARK: Per-speaker output

    private func renderSlot(_ s: Int, _ data: UnsafeMutablePointer<Float>, _ ch: Int, _ chOff: Int,
                            _ n: Int, _ now: Int64, _ lay: UpmixLayout) {
        data.update(repeating: 0, count: n * ch)
        var pk: Float = 0
        if toneDirty[s] {
            toneDirty[s] = false
            toneCoef.advanced(by: s * 9 * 5).update(from: tonePending.advanced(by: s * 9 * 5), count: 9 * 5)
            if tonePendingOn[s] && !toneOn[s] { toneState.advanced(by: s * 8 * 9 * 2).update(repeating: 0, count: 8 * 9 * 2) }
            toneOn[s] = tonePendingOn[s]
        }

        if calibActive {
            let pos = Int(calibOrder[s])
            if pos >= 0 {
                let cg = calibGain
                let extra: Int64 = calibUseDelays ? Int64(targetDelay[s]) : 0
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

        // Test noise (identify, point-to-place, surround check) on one speaker, silence on the rest.
        // It goes through that speaker's level, bass and tone EQ and follows the volume slider,
        // so what you hear in the surround check is what music gets.
        let noise = identifySlot >= 0 && now < identifyEnd
        if noise {
            if Int(identifySlot) != s {
                slotPeak[s] = slotPeak[s] * 0.8
                return
            }
            let lvl = 0.6 * max(0.05, min(1, masterTarget))
            for i in 0..<n { noiseBuf[i] = nextPink() * lvl }
        }

        let gNoise = targetGain[s] > 0 ? targetGain[s] : 1   // a muted speaker still identifies itself
        let g0 = noise ? gNoise : curGain[s], g1 = noise ? gNoise : targetGain[s]
        let eq = eqOn[s]
        let tone = toneOn[s]
        let cf = eqCoef + s * 5
        let b0 = cf[0], b1 = cf[1], b2 = cf[2], a1 = cf[3], a2 = cf[4]
        let d0 = Int(curDelay[s]), d1 = Int(targetDelay[s])
        let invN = 1 / Float(n)
        let lat = Int64(RenderState.processingLatency)
        let isBass = bmOn && Int32(s) == bassSlot && !noise
        // A speaker used as an L/R pair gets the mono bass on both drivers at -3 dB each.
        let lowShare: Float = lay.slotVirtual[s * 2] != lay.slotVirtual[s * 2 + 1] ? 0.7071 : 1
        let lStart1 = now - lat - Int64(d1), lStart0 = now - lat - Int64(d0)
        for c in 0..<ch {
            let gc = min(chOff + c, 1)
            let cs = s * 8 + min(chOff + c, 7)
            let z = eqState + cs * 2
            var z1 = z[0], z2 = z[1]
            let v = Int(lay.slotVirtual[s * 2 + gc])
            if v >= lay.count && !noise { continue }
            if noise {
                slotTmp.update(from: noiseBuf, count: n)
            } else {
                let r = vring + v * RenderState.ringSize
                // The circling test checks placement, so it skips the rear "precedence" delay.
                let extra = source == .orbit ? 0 : Int(lay.extraDelay[v])
                let start1 = now - lat - Int64(d1 + extra)
                let start0 = now - lat - Int64(d0 + extra)
                for i in 0..<n {
                    var x = r[Int(start1 + Int64(i)) & mask]
                    if d0 != d1 {
                        // Crossfade when the delay changes so nudging doesn't click.
                        let t = Float(i) * invN
                        let x0 = r[Int(start0 + Int64(i)) & mask]
                        x = x0 + (x - x0) * t
                    }
                    if isBass {
                        var lo = lowRing[Int(lStart1 + Int64(i)) & mask]
                        if d0 != d1 {
                            let t = Float(i) * invN
                            let l0 = lowRing[Int(lStart0 + Int64(i)) & mask]
                            lo = l0 + (lo - l0) * t
                        }
                        x += lo * lowShare
                    }
                    slotTmp[i] = x
                }
            }
            if eq {
                // Bass shelf, transposed direct form II
                for i in 0..<n {
                    let x = slotTmp[i]
                    let y = b0 * x + z1
                    z1 = b1 * x - a1 * y + z2
                    z2 = b2 * x - a2 * y
                    slotTmp[i] = y
                }
            }
            z[0] = eq ? z1 : 0
            z[1] = eq ? z2 : 0
            if tone {
                for b in 0..<RenderState.toneBands {
                    let tc = toneCoef + (s * 9 + b) * 5
                    let c0 = tc[0], c1 = tc[1], c2 = tc[2], c3 = tc[3], c4 = tc[4]
                    let st = toneState + (cs * 9 + b) * 2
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
            for i in 0..<n {
                var x = slotTmp[i] * (g0 + (g1 - g0) * Float(i) * invN)
                x = max(-1, min(1, x))
                data[i * ch + c] = x
                pk = max(pk, abs(x))
            }
        }
        slotPeak[s] = max(pk, slotPeak[s] * 0.8)
    }
}

/// 10-band graphic EQ (same bands as the Music app's), applied to everything SpeakerSync plays
/// except calibration chirps and test sounds.
struct EQSettings: Codable, Equatable {
    static let bands: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let bandNames = ["32", "64", "125", "250", "500", "1K", "2K", "4K", "8K", "16K"]

    var on = true
    var preset = "Warm & open"
    var preampDB: Double = -5
    var gainsDB: [Double] = [0, 2, 4, 1, -1, 0, -1, 0, 2, 3]

    struct Preset: Identifiable {
        let name: String
        let preampDB: Double
        let gainsDB: [Double]
        let help: String
        var id: String { name }
    }

    static let presets: [Preset] = [
        Preset(name: "Flat", preampDB: 0, gainsDB: Array(repeating: 0, count: 10),
               help: "No EQ."),
        Preset(name: "Warm & open", preampDB: -5, gainsDB: [0, 2, 4, 1, -1, 0, -1, 0, 2, 3],
               help: "Hi-fi style: bass where small speakers can play it, less boxiness, smooth vocals, airy top."),
        Preset(name: "Bass boost", preampDB: -8, gainsDB: [0, 4, 6, 3, 0, 0, 0, 0, 1, 1],
               help: "More low end without pushing frequencies small speakers can't play."),
        Preset(name: "Vocal clarity", preampDB: -4, gainsDB: [0, 0, -1, -2, -1, 1, 3, 2, 1, 0],
               help: "Dialogue and vocals forward: good for films and podcasts."),
        Preset(name: "Late night", preampDB: -3, gainsDB: [0, -3, -2, 0, 0, 1, 2, 1, 0, 0],
               help: "Less boom through walls, voices stay clear."),
    ]

    mutating func apply(_ p: Preset) {
        preset = p.name
        preampDB = p.preampDB
        gainsDB = p.gainsDB
    }
}

/// Where the deep bass goes. Below ~80-120 Hz your ears can't tell direction, so a receiver sends it
/// to the one speaker that can play it (the subwoofer) and filters it out of the small ones.
/// What a full calibration sets besides timing (and loudness, which has its own toggle).
struct ToneSettings: Codable, Equatable {
    /// Apply the per-speaker tone-matching EQ (and measure it when calibrating).
    var on = true
    /// Set the bass speaker's crossover and level from the measurement.
    var autoBass = true
}

struct BassSettings: Codable, Equatable {
    var on = true
    /// nil = automatic choice
    var speakerUID: String?
    var crossoverHz: Double = 120
    var levelDB: Double = 0
}
