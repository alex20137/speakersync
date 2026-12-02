import Foundation

/// Where a speaker sits in the virtual layout, and therefore what part of the stereo signal it plays.
enum SpeakerRole: String, Codable, CaseIterable, Identifiable {
    case left
    case center        // plays the full L/R stereo image (e.g. MacBook speakers)
    case centerMono    // plays (L+R)/2
    case right
    case surroundLeft
    case surroundRight
    case mono          // full mix on every channel

    var id: String { rawValue }

    var label: String {
        switch self {
        case .left: "Left"
        case .center: "Center (L/R stereo)"
        case .centerMono: "Center (mono)"
        case .right: "Right"
        case .surroundLeft: "Surround Left"
        case .surroundRight: "Surround Right"
        case .mono: "Mono (full mix)"
        }
    }

    var short: String {
        switch self {
        case .left: "L"
        case .center: "C · L/R"
        case .centerMono: "C"
        case .right: "R"
        case .surroundLeft: "SL"
        case .surroundRight: "SR"
        case .mono: "Mono"
        }
    }

    /// Code used by the real-time renderer (keep in sync with RenderState.sample).
    var renderCode: Int32 {
        switch self {
        case .left: 0
        case .center: 1
        case .centerMono: 2
        case .right: 3
        case .surroundLeft: 4
        case .surroundRight: 5
        case .mono: 6
        }
    }
}

struct SlotInfo: Codable, Identifiable, Equatable {
    var id: String          // CoreAudio device UID
    var name: String
    var role: SpeakerRole
    var isBluetooth: Bool
    var alignMs: Double     // delay from calibration / latency estimate
    var trimMs: Double      // manual nudge
    var gainDB: Double
    var muted: Bool
    var reportedLatencyMs: Double
    var totalDelayMs: Double { max(0, alignMs + trimMs) }
}

struct SessionState: Codable, Equatable {
    var macName: String
    var running: Bool
    var sampleRate: Double
    var masterDB: Double
    var sourceName: String
    var calibrated: Bool
    var slots: [SlotInfo]
}

/// The chirp sequence the Mac will play. The phone (or Mac mic) records it and
/// works out each speaker's arrival time relative to the first one.
struct CalibrationPlan: Codable, Equatable {
    var id: UUID
    var slotIDs: [String]
    var slotNames: [String]
    var spacing: Double = 1.2         // seconds between chirps
    var reps: Int = 3
    var chirpDuration: Double = 0.06
    var f0: Double = 700
    var f1: Double = 7000
    var preroll: Double = 0.5
    var useCurrentDelays: Bool = false // "verify" mode: chirps are delayed by each speaker's alignment

    /// How long the recorder should run, starting when it reports it is recording.
    var recordDuration: Double {
        preroll + Double(slotIDs.count * reps) * spacing + 1.2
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
