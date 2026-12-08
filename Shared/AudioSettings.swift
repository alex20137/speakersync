import Foundation

extension TargetCurve {
    var label: String { rawValue }
}

/// Curated 3D upmix voicing profiles (receiver-style Music vs Cinema tuning).
enum UpmixPreset: Int32, Codable, CaseIterable, Identifiable {
    case balanced = 0
    case music = 1
    case cinema = 2
    var id: Int32 { rawValue }
    var label: String {
        switch self {
        case .balanced: "Balanced"
        case .music: "Music"
        case .cinema: "Cinema"
        }
    }
}

/// Instant A/B comparison mode (normal processed surround vs raw stereo on built-in speakers only).
enum BypassMode: String, Codable, CaseIterable, Identifiable {
    case normal
    case originalBuiltIn
    var id: String { rawValue }
    var label: String {
        switch self {
        case .normal: "Normal"
        case .originalBuiltIn: "Original"
        }
    }
}

/// Active built-in receiver test generator mode.
enum TestMode: Codable, Equatable, Hashable {
    case none
    case orbit
    case channelWalk(formatRaw: String)
}

/// Lightweight summary of a saved `RoomProfile` shared with menus and the iPhone remote.
struct RoomProfileSummary: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var icon: String
    var autoSwitch: Bool
    var speakerCount: Int
}

/// Selectable audio source exposed to the iPhone remote.
struct SourceOption: Codable, Identifiable, Equatable, Hashable {
    enum Kind: String, Codable {
        case system, app, surround, file, noise, orbit, channelWalk
    }
    var id: String
    var label: String
    var kind: Kind
    var isPlaying: Bool = false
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

/// What a full calibration sets besides timing (and loudness, which has its own toggle).
struct ToneSettings: Codable, Equatable {
    /// Apply the per-speaker tone-matching / room EQ (and measure it when calibrating).
    var on = true
    /// Set the bass speaker's crossover and level from the measurement.
    var autoBass = true
    /// Target response curve for Schroeder-aware parametric Room EQ.
    var targetCurve: TargetCurve = .harman

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? true
        autoBass = try c.decodeIfPresent(Bool.self, forKey: .autoBass) ?? true
        targetCurve = try c.decodeIfPresent(TargetCurve.self, forKey: .targetCurve) ?? .harman
    }
}

/// Peak/excursion protection on the dedicated bass lane.
/// `strong` protects small portable/BT speakers from popping on sudden drops;
/// `gentle` keeps more punch for medium speakers; `off` leaves full dynamics to the per-speaker limiter.
enum BassProtection: String, Codable, CaseIterable, Identifiable {
    case off, gentle, strong
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off"
        case .gentle: "Gentle"
        case .strong: "Strong"
        }
    }
}

/// Where the deep bass goes. Below ~80–95 Hz your ears can't tell direction, so a receiver sends it
/// steeply (LR8 48 dB/oct) to the bass speaker while routing MaxxBass harmonics to the front speakers.
struct BassSettings: Codable, Equatable {
    var on = true
    /// nil = automatic choice
    var speakerUID: String?
    var crossoverHz: Double = 85
    var levelDB: Double = 0
    /// Dedicated subwoofer mode: the bass speaker plays only the crossover low end (no mids/highs).
    var subOnly = false
    /// Keep full-range bass on front speakers while boosting deep non-localizable sub-bass (<crossoverHz) on the bass speaker.
    var keepFrontBass = true
    /// Steep Linkwitz-Riley 8th-order (48 dB/oct) crossover to eliminate localizable upper bass on rear sub.
    var steepCrossover = true
    /// Front-anchored psychoacoustic virtual bass harmonics (0...1, default 0.35).
    var virtualBass: Double = 0.35
    /// ISO 226 dynamic loudness compensation (boosts lows/highs smoothly at quiet listening volumes).
    var dynEQ = false
    /// Sudden-bass peak/excursion cap for the bass speaker.
    var protection: BassProtection = .strong
    /// Invert bass lane polarity (180°) to prevent crossover cancellation with mains.
    var polarityInverted: Bool = false
    /// Fine bass-lane phase alignment delay (ms, -6.25...+6.25 ms).
    var phaseDelayMs: Double = 0
    /// Subsonic 4th-order HPF cutoff on the bass lane (Hz, nil = Auto: 58 Hz for small BT, 42 Hz otherwise).
    var subsonicHz: Double? = nil
    /// Max digital peak ceiling for the bass lane (dBFS, nil = Auto, or -30...-1 dBFS).
    var ceilingDB: Double? = nil

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? true
        speakerUID = try c.decodeIfPresent(String.self, forKey: .speakerUID)
        crossoverHz = try c.decodeIfPresent(Double.self, forKey: .crossoverHz) ?? 85
        levelDB = try c.decodeIfPresent(Double.self, forKey: .levelDB) ?? 0
        subOnly = try c.decodeIfPresent(Bool.self, forKey: .subOnly) ?? false
        keepFrontBass = try c.decodeIfPresent(Bool.self, forKey: .keepFrontBass) ?? true
        steepCrossover = try c.decodeIfPresent(Bool.self, forKey: .steepCrossover) ?? true
        virtualBass = try c.decodeIfPresent(Double.self, forKey: .virtualBass) ?? 0.35
        dynEQ = try c.decodeIfPresent(Bool.self, forKey: .dynEQ) ?? false
        protection = try c.decodeIfPresent(BassProtection.self, forKey: .protection) ?? .strong
        polarityInverted = try c.decodeIfPresent(Bool.self, forKey: .polarityInverted) ?? false
        phaseDelayMs = try c.decodeIfPresent(Double.self, forKey: .phaseDelayMs) ?? 0
        subsonicHz = try c.decodeIfPresent(Double.self, forKey: .subsonicHz)
        ceilingDB = try c.decodeIfPresent(Double.self, forKey: .ceilingDB)
    }
}

/// Real-time song-to-song loudness normalization (LUFS-based, silence-gated, zero-pumping).
struct AutoLevelSettings: Codable, Equatable {
    var on: Bool = true
    /// Target integrated loudness in LUFS: -18 (Dynamic), -16 (Balanced), -14 (Loud).
    var targetLUFS: Double = -16

    init(on: Bool = true, targetLUFS: Double = -16) {
        self.on = on
        self.targetLUFS = targetLUFS
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? true
        targetLUFS = try c.decodeIfPresent(Double.self, forKey: .targetLUFS) ?? -16
    }
}
