import Foundation

/// Speaker placement around the listener. Azimuth in degrees: 0 = straight ahead,
/// negative = left, positive = right, ±180 = directly behind.
enum Placement {
    static let presets: [(name: String, azimuth: Double)] = [
        ("Front Left", -45), ("Center", 0), ("Front Right", 45),
        ("Side Left", -90), ("Side Right", 90),
        ("Rear Left", -135), ("Rear Right", 135), ("Behind", 180),
    ]

    static func normalize(_ az: Double) -> Double {
        var a = az.truncatingRemainder(dividingBy: 360)
        if a > 180 { a -= 360 }
        if a <= -180 { a += 360 }
        return a
    }

    static func name(for az: Double) -> String {
        let a = normalize(az)
        if let p = presets.first(where: { abs(normalize($0.azimuth - a)) < 8 }) { return p.name }
        let side = a < 0 ? "left" : "right"
        return "\(Int(abs(a).rounded()))° \(side)"
    }

    /// Point-to-place: the speaker's direction from the phone's heading when pointed at the front
    /// and when pointed at the speaker. CoreMotion yaw (radians) grows counter-clockwise seen from
    /// above, while our azimuth grows clockwise (to the right), hence the minus sign.
    static func azimuth(frontYaw: Double, yaw: Double) -> Double {
        normalize(-(yaw - frontYaw) * 180 / .pi)
    }

    /// Automatic placement from two stereo recordings (Sony D.C.A.C.-style): the phone, held
    /// sideways, hears each speaker `itdFront` ms earlier on its right mic than its left while facing
    /// the front, and `itdTurned` ms after turning `turnDeg` degrees clockwise. With ITD = K·sin(θ − turn)
    /// for some K > 0 (mic spacing / speed of sound), two turns pin θ down with no front/back ambiguity.
    static func azimuth(itdFront: Double, itdTurned: Double, turnDeg: Double) -> Double? {
        let a = turnDeg * .pi / 180
        guard abs(sin(a)) > 0.5 else { return nil }
        let kSin = itdFront
        let kCos = (itdFront * cos(a) - itdTurned) / sin(a)
        guard (kSin * kSin + kCos * kCos).squareRoot() > 0.02 else { return nil }
        return normalize(atan2(kSin, kCos) * 180 / .pi)
    }

    /// Clockwise turn about the vertical (degrees) during `dt`, from the gyro rate and gravity, both in
    /// device axes as CoreMotion reports them (rotationRate in rad/s, right-handed about the device axes;
    /// gravity pointing down). ω·ĝ is the clockwise-from-above rate whatever way the phone is held, so
    /// tilting it can't flip the heading. nil while gravity is unreliable (free fall, bad sample).
    static func turnStepDeg(rotationRate w: (x: Double, y: Double, z: Double),
                            gravity g: (x: Double, y: Double, z: Double), dt: Double) -> Double? {
        let gLen = (g.x * g.x + g.y * g.y + g.z * g.z).squareRoot()
        guard gLen > 0.5, dt > 0, dt < 0.25 else { return nil }
        return (w.x * g.x + w.y * g.y + w.z * g.z) / gLen * dt * 180 / .pi
    }

    static func shortName(for az: Double) -> String {
        let a = normalize(az)
        switch abs(a) {
        case ..<8: return "C"
        case ..<70: return a < 0 ? "FL" : "FR"
        case ..<110: return a < 0 ? "SL" : "SR"
        case ..<172: return a < 0 ? "RL" : "RR"
        default: return "RC"
        }
    }
}

enum UpmixMode: String, Codable, CaseIterable, Identifiable {
    case stereo     // clean: left-side speakers play L, right-side play R, center pair plays L/R
    case surround   // receiver-style: steer every sound to its direction, ambience around you
    var id: String { rawValue }
    var label: String {
        switch self {
        case .surround: "3D Surround"
        case .stereo: "Stereo (clean)"
        }
    }
}

struct UpmixSettings: Codable, Equatable {
    var mode: UpmixMode = .surround
    /// Where hard-left/right sounds land, in degrees. > 90 wraps the stage around you (like "Panorama").
    var stageWidth: Double = 55
    /// Ambience level for speakers at the sides / behind you (0...1.5).
    var surroundLevel: Double = 1.0
    /// How strongly out-of-phase (matrix-encoded / very wide) sounds are steered behind you (0...1).
    var rearSteering: Double = 0.8
    /// Send low bass (<~120 Hz) to every speaker, like a receiver's bass management.
    var bassToAll: Bool = true
    /// Extra delay for speakers behind you so the front stays the anchor (ms).
    var rearDelayMs: Double = 12
    /// Optional seat-calibrated flag (compatibility with RenderState/Tests). nil = false.
    var seatCalibrated: Bool? = nil
    /// Optional opt-in wider sides (compatibility with RenderState/Tests). nil = off.
    var widerSides: Bool? = nil
    /// Vocal / center clarity lift (dB, 0...6; nil = 0 dB). Boosts Center in Atmos and front Mid in 3D Surround.
    var vocalBoostDB: Double? = nil
}

struct SlotInfo: Codable, Identifiable, Equatable {
    var id: String          // CoreAudio device UID
    var name: String
    var azimuth: Double
    var stereoPair: Bool
    var isBluetooth: Bool
    var alignMs: Double     // delay from calibration / latency estimate
    var trimMs: Double      // manual nudge
    var gainDB: Double
    var muted: Bool
    var reportedLatencyMs: Double
    /// Actual delay applied after shifting for any negative nudges (optional for older peers).
    var effectiveDelayMs: Double? = nil
    /// Whether this speaker is currently enabled in the Mac app (nil = true for older peers).
    var enabled: Bool? = true
    /// Per-speaker low-shelf bass EQ (dB).
    var bassDB: Double? = nil
    /// Legacy 9-band tone-matching EQ gains (dB).
    var toneDB: [Double]? = nil
    /// Schroeder-aware parametric Room EQ bands.
    var toneFilters: [ParametricBand]? = nil
    /// Last measured 1/3-octave frequency response (`ToneMatch.analysisBands`).
    var responseDB: [Double?]? = nil
    /// True when this Bluetooth speaker temporarily dropped and SpeakerSync is waiting to rejoin it.
    var detached: Bool? = false

    var isEnabled: Bool { enabled ?? true }
    var isDetached: Bool { detached ?? false }
    var totalDelayMs: Double { effectiveDelayMs ?? max(0, alignMs + trimMs) }
    var positionName: String { Placement.name(for: azimuth) }
}

struct SessionState: Codable, Equatable {
    var macName: String
    var running: Bool
    var sampleRate: Double
    var masterDB: Double
    var sourceName: String
    var calibrated: Bool
    var upmix: UpmixSettings
    var orbitTest: Bool
    var slots: [SlotInfo]

    // Extended AV-receiver state (all optional for backward compatibility with older peers).
    var masterMuted: Bool? = nil
    var bypassMode: BypassMode? = nil
    var eq: EQSettings? = nil
    var bass: BassSettings? = nil
    var tone: ToneSettings? = nil
    var upmixPreset: UpmixPreset? = nil
    var lipSyncOn: Bool? = nil
    var videoDelayMs: Double? = nil
    var videoAdjustMs: Double? = nil
    var sourceID: String? = nil
    var availableSources: [SourceOption]? = nil
    var surroundFormatRaw: String? = nil
    var profiles: [RoomProfileSummary]? = nil
    var activeProfileID: UUID? = nil
    var resyncPrompt: String? = nil
    var activeTest: TestMode? = nil
    var filePlaying: Bool? = nil
    var hfpMicWarning: String? = nil
    var autoLevel: AutoLevelSettings? = nil
    var testSoundBirds: Bool? = nil
    /// Number of listening positions currently averaged into Room EQ / timing (1 = single-seat).
    var seatCount: Int? = nil
}

/// Lightweight 12 Hz live telemetry pushed to subscribed iOS remotes while in foreground.
struct MeterSnapshot: Codable, Equatable {
    var input: Float
    var slots: [String: Float]
    var inChannels: [Float]? = nil
    var discrete: Bool = false
    var orbitAzimuth: Float? = nil
    var testChannelIndex: Int? = nil
    var testChannelAzimuth: Float? = nil
    /// 36 angular bins (10° each) quantized to 0...255 for compact JSON transport.
    var radarDirect: [UInt8]? = nil
    var radarAmbience: UInt8? = nil
    var radarSub: UInt8? = nil
    var autoLevelGainDB: Float? = nil
    var limiterGainReductionDB: Float? = nil
    var autoLevelLUFS: Float? = nil
}

extension MeterSnapshot {
    /// Older Macs don't send `discrete`; without this, meter ticks from them fail to decode.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        input = try c.decode(Float.self, forKey: .input)
        slots = try c.decode([String: Float].self, forKey: .slots)
        inChannels = try c.decodeIfPresent([Float].self, forKey: .inChannels)
        discrete = try c.decodeIfPresent(Bool.self, forKey: .discrete) ?? false
        orbitAzimuth = try c.decodeIfPresent(Float.self, forKey: .orbitAzimuth)
        testChannelIndex = try c.decodeIfPresent(Int.self, forKey: .testChannelIndex)
        testChannelAzimuth = try c.decodeIfPresent(Float.self, forKey: .testChannelAzimuth)
        radarDirect = try c.decodeIfPresent([UInt8].self, forKey: .radarDirect)
        radarAmbience = try c.decodeIfPresent(UInt8.self, forKey: .radarAmbience)
        radarSub = try c.decodeIfPresent(UInt8.self, forKey: .radarSub)
        autoLevelGainDB = try c.decodeIfPresent(Float.self, forKey: .autoLevelGainDB)
        limiterGainReductionDB = try c.decodeIfPresent(Float.self, forKey: .limiterGainReductionDB)
        autoLevelLUFS = try c.decodeIfPresent(Float.self, forKey: .autoLevelLUFS)
    }
}

/// Shape of the short timing chirp.
enum ChirpShape: String, Codable {
    /// Original linear sweep (700 Hz–7 kHz by default). Shrill: most of its time is above 2 kHz.
    case linear
    /// Exponential (log) sweep, equal time per octave, gentle treble taper: a warm "whoop".
    case log
}

/// The chirp sequence the Mac will play. The phone (or Mac mic) records it and
/// works out each speaker's arrival time relative to the first one.
struct CalibrationPlan: Codable, Equatable {
    var id: UUID
    var slotIDs: [String]
    var slotNames: [String]
    var spacing: Double = 1.2         // seconds between chirps
    var reps: Int = 4
    var chirpDuration: Double = 0.12   // longer chirp = more energy = quiet/far speakers still detected
    var f0: Double = 150
    var f1: Double = 12000
    var preroll: Double = 0.5
    var useCurrentDelays: Bool = false // "verify" mode: chirps are delayed by each speaker's alignment
    /// Tone matching: after the timing chirps, each speaker plays one log sweep (40 Hz–16 kHz)
    /// this long, in the same order. nil = timing only (and what older versions send).
    var sweepDuration: Double? = nil

    /// Direction pass: the phone records to find where speakers are.
    var direction: Bool? = nil

    /// Chirp shape (nil = `.linear` for older peers; new plans say `.log` explicitly).
    var chirpShape: ChirpShape? = .log
    /// Gentle high-frequency treble taper on Room EQ sweeps (undone in Farina deconvolution).
    var warmSweep: Bool? = nil
    /// Multi-seat calibration: append this seat's sweeps to accumulate multi-position Room EQ & timing.
    var addSeat: Bool? = nil

    /// Silence after each sweep, for the speaker's delay and the room's decay.
    static let sweepGap = 0.7

    /// When slot `k`'s sweep starts, in seconds after the first chirp.
    func sweepStart(_ k: Int) -> Double {
        Double(slotIDs.count * reps) * spacing + Double(k) * ((sweepDuration ?? 0) + Self.sweepGap)
    }

    /// How long the recorder should run, starting when it reports it is recording.
    var recordDuration: Double {
        let sweeps = sweepDuration.map { Double(slotIDs.count) * ($0 + Self.sweepGap) } ?? 0
        return preroll + Double(slotIDs.count * reps) * spacing + sweeps + 1.2
    }

    /// Plan for turn-around calibration compatibility (tests & analyzer).
    static func turnAround(slotIDs: [String], names: [String]) -> CalibrationPlan {
        let n = max(1, slotIDs.count)
        var p = CalibrationPlan(id: UUID(), slotIDs: slotIDs, slotNames: names)
        p.direction = true
        p.useCurrentDelays = true
        p.spacing = max(0.5, min(0.75, 22.0 / Double(n * 12)))
        p.reps = max(10, Int((22.0 / (Double(n) * p.spacing)).rounded()))
        p.preroll = 0.5
        p.sweepDuration = nil
        return p
    }
}

/// One CoreMotion heading sample recorded during a turn-around direction pass.
struct HeadingSample: Codable, Equatable {
    var t: Double
    var turnDeg: Double
}

struct ComplexBin: Codable, Equatable {
    var re: Double
    var im: Double
}

struct SlotMeasurement: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var offsetMs: Double   // arrival time relative to expected, relative to the first speaker
    var levelDB: Double    // received sweep/chirp level (dB, relative)
    var snrDB: Double
    var jitterMs: Double   // spread across repetitions
    var ok: Bool
    /// Set when the speaker's delay slid steadily during calibration (its own clock runs off).
    /// `offsetMs` is then its average delay. Optional so older remotes still decode.
    var driftMsPerSec: Double? = nil
    /// Frequency response at the microphone, dB per `ToneMatch.analysisBands` band (nil = below the
    /// noise). Relative: only its shape matters. nil when no sweep was played.
    var responseDB: [Double?]? = nil
    /// Downsampled Energy-Time Curve (ETC) in dB (0 to −60 dB) around the direct RIR peak.
    var impulseEnvelope: [Double]? = nil
    /// Per-repetition chirp arrival offsets (ms) relative to expected cadence, revealing BT clock drift.
    var repOffsetsMs: [Double]? = nil
    /// Summary bass harmonic distortion (%) across 50–160 Hz from Farina ESS deconvolution.
    var thdBassPct: Double? = nil
    /// 1/12-octave windowed response (finer than `responseDB`), for narrow room-mode EQ. Optional.
    var fineResponseDB: [Double?]? = nil
    /// 1/12-octave low-frequency complex transfer function (`ToneMatch.lowPhaseBands`, 40–250 Hz) for crossover phase optimization.
    var lowComplex: [ComplexBin?]? = nil
    /// Absolute K-weighted 50 ms early-integration transfer level (dB, same scale as `responseDB`).
    var loudnessDB: Double? = nil

    var statusSymbol: String { !ok ? "xmark.octagon.fill" : driftMsPerSec != nil ? "exclamationmark.triangle.fill" : "checkmark.circle.fill" }
    var driftNote: String? {
        driftMsPerSec.map { String(format: "%@'s own clock runs off: its delay slid %.1f ms per second while measuring, then jumps back. It's set to its average, so it drifts a little around the others. Tip: connect via USB-C or AUX for 0 ms drift, or use it as Sub-Only.", name, abs($0)) }
    }
}

/// Direction cue measured for one speaker (stereo ITD/ILD or turn-around azimuth).
struct DirectionCue: Codable, Equatable {
    var slotID: String
    /// Left-mic arrival minus right-mic arrival (ms): positive = the speaker is to the right.
    var itdMs: Double? = nil
    /// Left minus right level (dB).
    var ildDB: Double? = nil
    /// Clockwise from the front (−180…180). nil = undetermined.
    var azimuthDeg: Double? = nil
    /// 0…1 confidence when solved via turn-around pass.
    var confidence: Double? = nil
}

struct CalibrationResult: Codable, Equatable {
    var planID: UUID
    var sampleRate: Double
    var measurements: [SlotMeasurement]
}

/// iPhone -> Mac
enum ClientMessage: Codable {
    case hello(deviceName: String)
    case startCalibration(verify: Bool)
    case recordingStarted(planID: UUID)
    case calibrationResult(CalibrationResult)
    case calibrationFailed(planID: UUID, reason: String)
    case setTrim(slotID: String, trimMs: Double)
    case setGain(slotID: String, gainDB: Double)
    case setMuted(slotID: String, muted: Bool)
    case identify(slotID: String)
    case setMaster(db: Double)
    case setRunning(Bool)
    case setUpmix(UpmixSettings)
    case orbitTest(Bool)
    /// Point-to-place result: where the speaker sits around the listener (degrees, + = right).
    case setAzimuth(slotID: String, azimuth: Double)
    /// Automatic placement: play a short chirp pass the phone records in stereo.
    case startDirectionPass
    /// The phone finished a direction pass (cues are logged on the Mac).
    case directionPassDone(planID: UUID, headingDeg: Double, cues: [DirectionCue])
    // Extended AV-receiver controls
    case setMasterMuted(Bool)
    case setBypass(BypassMode)
    case setSlotEnabled(slotID: String, enabled: Bool)
    case setSlotBass(slotID: String, bassDB: Double)
    case setEQ(EQSettings)
    case setBass(BassSettings)
    case setTone(ToneSettings)
    case resetTone
    case setUpmixPreset(UpmixPreset)
    case setLipSync(on: Bool, adjustMs: Double)
    case setSource(id: String)
    case setSurroundFormat(String)
    case setFilePlaying(Bool)
    case selectProfile(UUID)
    case setTestMode(TestMode)
    case quickResync
    case setMeterSubscription(Bool)
    case setAutoLevel(AutoLevelSettings)
    case setTestSoundBirds(Bool)
    case startAddSeatCalibration
}

/// Mac -> iPhone
enum ServerMessage: Codable {
    case state(SessionState)
    case meters(MeterSnapshot)
    case calibrationPlan(CalibrationPlan)
    case calibrationApplied([SlotMeasurement])
    case error(String)
}

enum ServiceInfo {
    static let bonjourType = "_speakersync._tcp"
}
