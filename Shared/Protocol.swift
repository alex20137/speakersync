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
    var mode: UpmixMode = .stereo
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
    var totalDelayMs: Double { max(0, alignMs + trimMs) }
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
    var f0: Double = 700
    var f1: Double = 7000
    var preroll: Double = 0.5
    var useCurrentDelays: Bool = false // "verify" mode: chirps are delayed by each speaker's alignment
    /// Tone matching: after the timing chirps, each speaker plays one log sweep (40 Hz–16 kHz)
    /// this long, in the same order. nil = timing only (and what older versions send).
    var sweepDuration: Double? = nil

    /// Direction pass: the phone records in stereo, held sideways, to find where speakers are.
    var direction: Bool? = nil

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
}

struct SlotMeasurement: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var offsetMs: Double   // arrival time relative to expected, relative to the first speaker
    var levelDB: Double    // received chirp level (dB, relative)
    var snrDB: Double
    var jitterMs: Double   // spread across repetitions
    var ok: Bool
    /// Set when the speaker's delay slid steadily during calibration (its own clock runs off).
    /// `offsetMs` is then its average delay. Optional so older remotes still decode.
    var driftMsPerSec: Double? = nil
    /// Frequency response at the microphone, dB per `ToneMatch.analysisBands` band (nil = below the
    /// noise). Relative: only its shape matters. nil when no sweep was played.
    var responseDB: [Double?]? = nil

    var statusSymbol: String { !ok ? "xmark.octagon.fill" : driftMsPerSec != nil ? "exclamationmark.triangle.fill" : "checkmark.circle.fill" }
    var driftNote: String? {
        driftMsPerSec.map { String(format: "%@'s own clock runs off: its delay slid %.1f ms per second while measuring, then jumps back. It's set to its average, so it drifts a little around the others. Bluetooth gives the Mac no way to correct that.", name, abs($0)) }
    }
}

/// What a stereo direction pass heard from one speaker.
struct DirectionCue: Codable, Equatable {
    var slotID: String
    /// Left-mic arrival minus right-mic arrival (ms): positive = the speaker is to the right.
    var itdMs: Double?
    /// Left minus right level (dB).
    var ildDB: Double?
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
}

/// Mac -> iPhone
enum ServerMessage: Codable {
    case state(SessionState)
    case calibrationPlan(CalibrationPlan)
    case calibrationApplied([SlotMeasurement])
    case error(String)
}

enum ServiceInfo {
    static let bonjourType = "_speakersync._tcp"
}
