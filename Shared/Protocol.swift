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
    /// True when the active room profile was calibrated at the seat the listener is in now (set by the
    /// Mac from the seat picker). Enables seat-dependent rendering such as front widening. nil = false.
    var seatCalibrated: Bool? = nil
    /// Opt-in "wider sides": wide front sounds also play softly (-5.5 dB) from that side's rear speaker,
    /// and only a rear speaker close to your side (<= 125°) takes over that side. Wider and more separated
    /// at the seat you calibrated at; off-seat it can pull left/right sounds behind you. nil = off.
    var widerSides: Bool? = nil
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
    /// Seat picker: IDs of the room profiles ("seats") calibrated at their seat (nil from older Macs).
    var seatCalibratedProfileIDs: [UUID]? = nil
    /// Optional, dismissible placement tip after the turn-around pass, e.g. "A small speaker at your
    /// left (about 90°) would give you a real left side." nil = no tip.
    var speakerHint: String? = nil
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
    /// Older Macs don't send `discrete`; without this every meter tick from one failed to decode.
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

    /// Direction pass ("turn around once"): the phone records in mono while the user slowly turns
    /// 360° in their seat holding it in front of their chest; CoreMotion headings come along.
    var direction: Bool? = nil

    /// Chirp shape (nil = `.log`, the warm exponential sweep). Use `Chirp.forPlan` to render it.
    /// nil = a plan from an older version, which always meant the linear chirp. New plans say `.log`.
    var chirpShape: ChirpShape? = .log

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

    /// Plan for the "turn around once" direction pass: every speaker chirps in turn, over and over,
    /// for ~22 s (at least 10 chirps per speaker) while the user turns 360° holding the phone.
    static func turnAround(slotIDs: [String], names: [String]) -> CalibrationPlan {
        let n = max(1, slotIDs.count)
        var p = CalibrationPlan(id: UUID(), slotIDs: slotIDs, slotNames: names)
        p.direction = true
        // By now each speaker's delay is calibrated: chirp them aligned, so every arrival lands near
        // its scheduled time (raw Bluetooth latency could exceed the ±0.45·spacing search window).
        p.useCurrentDelays = true
        p.spacing = max(0.5, min(0.75, 22.0 / Double(n * 12)))
        p.reps = max(10, Int((22.0 / (Double(n) * p.spacing)).rounded()))
        p.preroll = 0.5
        p.sweepDuration = nil
        return p
    }
}

/// One CoreMotion heading sample recorded during the turn-around direction pass.
struct HeadingSample: Codable, Equatable {
    /// Seconds since the recording's first sample.
    var t: Double
    /// Unwrapped clockwise turn (degrees) since the start; the user faces the front at t = 0.
    var turnDeg: Double
}

struct SlotMeasurement: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var offsetMs: Double   // arrival time relative to expected, relative to the first speaker
    /// Received level, dB relative to the loudest speaker: K-weighted 500 Hz–2 kHz transfer level of the
    /// direct sound (+ early reflections), same estimator for every speaker. See `ToneMatch.levelMatchGains`.
    var levelDB: Double
    var snrDB: Double
    var jitterMs: Double   // spread of the repetitions around the fitted timing (ms)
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

    var statusSymbol: String { !ok ? "xmark.octagon.fill" : driftMsPerSec != nil ? "exclamationmark.triangle.fill" : "checkmark.circle.fill" }
    var driftNote: String? {
        driftMsPerSec.map { String(format: "%@'s own clock runs off: its delay slid %.1f ms per second while measuring, then jumps back. It's set to its average, so it drifts a little around the others. Tip: connect via USB-C or AUX for 0 ms drift, or use it as Sub-Only.", name, abs($0)) }
    }
}

/// Where the turn-around direction pass placed one speaker.
struct DirectionCue: Codable, Equatable {
    var slotID: String
    /// Clockwise from the front (−180…180). nil = couldn't tell (turned < 270°, too quiet, poor fit).
    var azimuthDeg: Double?
    /// 0…1: how well the timing and level cues fit and agree.
    var confidence: Double?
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
    /// Like `identify`, with the brighter test sound made for placing a speaker by ear (point-to-place).
    /// Only sent to Macs that report `seatCalibratedProfileIDs` (same release); older Macs ignore it.
    case identifyToLocate(slotID: String)
    case setMaster(db: Double)
    case setRunning(Bool)
    case setUpmix(UpmixSettings)
    case orbitTest(Bool)
    /// Point-to-place result: where the speaker sits around the listener (degrees, + = right).
    case setAzimuth(slotID: String, azimuth: Double)
    /// Automatic placement: play the turn-around chirp pass (`CalibrationPlan.turnAround`).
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
    /// Seat picker: save the current speaker setup as a new named seat (room profile) and make it active.
    case saveSeat(name: String, icon: String)
    /// Seat picker: rename a seat (room profile).
    case renameProfile(id: UUID, name: String)
    /// Hide the current `SessionState.speakerHint`.
    case dismissSpeakerHint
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
