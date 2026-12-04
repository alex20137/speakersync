import Foundation
import SwiftUI

/// A saved AV-receiver snapshot: speaker roster, positions, delays, tone EQ, upmix, bass, and lip-sync.
struct RoomProfile: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var icon: String = "hifispeaker.2.fill"
    /// Hardware speaker UIDs identifying this physical setup (used for Bluetooth auto-switching).
    var speakerUIDs: Set<String> = []
    /// Automatically activate this profile when all of its `speakerUIDs` are connected.
    var autoSwitch: Bool = false
    var configs: [String: SpeakerConfig] = [:]
    var upmix: UpmixSettings = UpmixSettings()
    var eq: EQSettings = EQSettings()
    var bass: BassSettings = BassSettings()
    var tone: ToneSettings = ToneSettings()
    var lipSyncOn: Bool = true
    var videoAdjustMs: Double = 0
    var surroundFormat: SurroundFormat = .s714
    var lastUsed: Date?
    /// True once a seat calibration (iPhone calibration / verify, or the turn-around direction pass)
    /// finished while this profile was active: its delays, levels and positions were measured at this
    /// seat. Drives `UpmixSettings.seatCalibrated` (seat-dependent rendering) when the profile is
    /// applied. Profiles saved by older versions decode as false.
    var calibratedHere: Bool = false

    var summary: RoomProfileSummary {
        RoomProfileSummary(
            id: id,
            name: name,
            icon: icon,
            autoSwitch: autoSwitch,
            speakerCount: speakerUIDs.count
        )
    }

    init(
        id: UUID = UUID(),
        name: String,
        icon: String = "hifispeaker.2.fill",
        speakerUIDs: Set<String> = [],
        autoSwitch: Bool = false,
        configs: [String: SpeakerConfig] = [:],
        upmix: UpmixSettings = UpmixSettings(),
        eq: EQSettings = EQSettings(),
        bass: BassSettings = BassSettings(),
        tone: ToneSettings = ToneSettings(),
        lipSyncOn: Bool = true,
        videoAdjustMs: Double = 0,
        surroundFormat: SurroundFormat = .s714,
        lastUsed: Date? = nil,
        calibratedHere: Bool = false
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.speakerUIDs = speakerUIDs
        self.autoSwitch = autoSwitch
        self.configs = configs
        self.upmix = upmix
        self.eq = eq
        self.bass = bass
        self.tone = tone
        self.lipSyncOn = lipSyncOn
        self.videoAdjustMs = videoAdjustMs
        self.surroundFormat = surroundFormat
        self.lastUsed = lastUsed
        self.calibratedHere = calibratedHere
    }

    // Tolerant decoding so profiles saved by older versions continue to load cleanly.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Untitled Profile"
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? "hifispeaker.2.fill"
        speakerUIDs = try c.decodeIfPresent(Set<String>.self, forKey: .speakerUIDs) ?? []
        autoSwitch = try c.decodeIfPresent(Bool.self, forKey: .autoSwitch) ?? false
        configs = try c.decodeIfPresent([String: SpeakerConfig].self, forKey: .configs) ?? [:]
        upmix = try c.decodeIfPresent(UpmixSettings.self, forKey: .upmix) ?? UpmixSettings()
        eq = try c.decodeIfPresent(EQSettings.self, forKey: .eq) ?? EQSettings()
        bass = try c.decodeIfPresent(BassSettings.self, forKey: .bass) ?? BassSettings()
        tone = try c.decodeIfPresent(ToneSettings.self, forKey: .tone) ?? ToneSettings()
        lipSyncOn = try c.decodeIfPresent(Bool.self, forKey: .lipSyncOn) ?? true
        videoAdjustMs = try c.decodeIfPresent(Double.self, forKey: .videoAdjustMs) ?? 0
        surroundFormat = try c.decodeIfPresent(SurroundFormat.self, forKey: .surroundFormat) ?? .s714
        lastUsed = try c.decodeIfPresent(Date.self, forKey: .lastUsed)
        calibratedHere = try c.decodeIfPresent(Bool.self, forKey: .calibratedHere) ?? false
    }
}

/// Manages persistence, Bluetooth hardware-set matching, and factory presets for `RoomProfile`.
final class RoomProfileStore: ObservableObject {
    static let profilesKey = "roomProfiles.v1"
    static let activeIDKey = "activeProfileID.v1"

    /// Suggested seat names for the seat picker ("profile = seat").
    static let seatSuggestions: [(name: String, symbol: String)] = [
        ("Sofa", "sofa.fill"),
        ("At the Mac", "laptopcomputer"),
        ("Desk", "desktopcomputer"),
        ("Bed", "bed.double.fill"),
    ]

    static let availableIcons: [(name: String, symbol: String)] = [
        ("Speakers", "hifispeaker.2.fill"),
        ("Desk", "desktopcomputer"),
        ("Living Room", "sofa.fill"),
        ("Cinema", "film.fill"),
        ("Music", "music.note"),
        ("Late Night", "moon.stars.fill"),
        ("Laptop", "laptopcomputer"),
        ("Bed", "bed.double.fill"),
        ("Chair", "chair.lounge.fill"),
    ]

    @Published private(set) var profiles: [RoomProfile] = []
    @Published var activeProfileID: UUID? {
        didSet { persistActiveID() }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    var activeProfile: RoomProfile? {
        guard let activeProfileID else { return nil }
        return profiles.first { $0.id == activeProfileID }
    }

    var summaries: [RoomProfileSummary] {
        profiles.map(\.summary)
    }

    func profile(for id: UUID) -> RoomProfile? {
        profiles.first { $0.id == id }
    }

    @discardableResult
    func save(_ profile: RoomProfile) -> RoomProfile {
        var copy = profile
        copy.name = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.name.isEmpty { copy.name = "Room Profile" }
        if let idx = profiles.firstIndex(where: { $0.id == copy.id }) {
            profiles[idx] = copy
        } else {
            profiles.append(copy)
        }
        persistProfiles()
        return copy
    }

    func delete(_ id: UUID) {
        profiles.removeAll { $0.id == id }
        if activeProfileID == id {
            activeProfileID = nil
        }
        persistProfiles()
    }

    func rename(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[idx].name = trimmed
        persistProfiles()
    }

    /// Stores a finished seat calibration into profile `id`: the per-speaker configs measured there
    /// (delays, levels, positions, Room EQ, seat-to-Mac offsets) and, when given, the
    /// "calibrated at this seat" flag. Other settings (upmix, EQ, bass, lip-sync) are left alone.
    func storeSeatCalibration(_ id: UUID, configs: [String: SpeakerConfig], calibratedHere: Bool?) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        var p = profiles[idx]
        for (uid, cfg) in configs { p.configs[uid] = cfg }
        if let calibratedHere { p.calibratedHere = calibratedHere }
        guard p != profiles[idx] else { return }
        profiles[idx] = p
        persistProfiles()
    }

    func setAutoSwitch(_ id: UUID, enabled: Bool) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[idx].autoSwitch = enabled
        persistProfiles()
    }

    func markUsed(_ id: UUID) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[idx].lastUsed = Date()
        activeProfileID = id
        persistProfiles()
    }

    /// Finds the highest-specificity `autoSwitch` profile whose saved `speakerUIDs` are all currently connected.
    ///Prefers profiles with more matching speakers, then exact hardware matches, then most recently used.
    func bestAutoMatch(forConnectedUIDs connected: Set<String>) -> RoomProfile? {
        let candidates = profiles.filter {
            $0.autoSwitch && !$0.speakerUIDs.isEmpty && $0.speakerUIDs.isSubset(of: connected)
        }
        return candidates.max { a, b in
            if a.speakerUIDs.count != b.speakerUIDs.count {
                return a.speakerUIDs.count < b.speakerUIDs.count
            }
            let aExact = a.speakerUIDs == connected
            let bExact = b.speakerUIDs == connected
            if aExact != bExact {
                return !aExact && bExact
            }
            return (a.lastUsed ?? .distantPast) < (b.lastUsed ?? .distantPast)
        }
    }

    /// Generates ready-to-save scenario presets cloned from the user's current speaker calibration & placement.
    static func starterPresets(
        configs: [String: SpeakerConfig],
        speakerUIDs: Set<String>,
        baseBass: BassSettings = BassSettings(),
        baseTone: ToneSettings = ToneSettings()
    ) -> [RoomProfile] {
        var moviesUpmix = UpmixSettings()
        moviesUpmix.mode = .surround
        moviesUpmix.stageWidth = 65
        moviesUpmix.surroundLevel = 1.0
        moviesUpmix.rearSteering = 0.9
        moviesUpmix.rearDelayMs = 12
        var moviesEQ = EQSettings()
        if let flat = EQSettings.presets.first(where: { $0.name == "Flat" }) {
            moviesEQ.apply(flat)
        }
        moviesEQ.on = false

        var musicUpmix = UpmixSettings()
        musicUpmix.mode = .stereo
        musicUpmix.stageWidth = 50
        musicUpmix.surroundLevel = 0.65
        musicUpmix.rearSteering = 0.5
        var musicEQ = EQSettings()
        musicEQ.on = false

        var nightUpmix = UpmixSettings()
        nightUpmix.mode = .surround
        nightUpmix.stageWidth = 50
        nightUpmix.surroundLevel = 0.6
        nightUpmix.rearSteering = 0.5
        nightUpmix.rearDelayMs = 10
        var nightEQ = EQSettings()
        nightEQ.on = true
        if let lateNight = EQSettings.presets.first(where: { $0.name == "Late night" }) {
            nightEQ.apply(lateNight)
        }
        var nightBass = baseBass
        nightBass.levelDB = max(-12, min(baseBass.levelDB - 4, -2))

        return [
            RoomProfile(
                name: "Movies & Atmos",
                icon: "film.fill",
                speakerUIDs: speakerUIDs,
                autoSwitch: false,
                configs: configs,
                upmix: moviesUpmix,
                eq: moviesEQ,
                bass: baseBass,
                tone: baseTone,
                lipSyncOn: true,
                surroundFormat: .s714
            ),
            RoomProfile(
                name: "Music Stereo",
                icon: "music.note",
                speakerUIDs: speakerUIDs,
                autoSwitch: false,
                configs: configs,
                upmix: musicUpmix,
                eq: musicEQ,
                bass: baseBass,
                tone: baseTone,
                lipSyncOn: false,
                surroundFormat: .s714
            ),
            RoomProfile(
                name: "Late Night",
                icon: "moon.stars.fill",
                speakerUIDs: speakerUIDs,
                autoSwitch: false,
                configs: configs,
                upmix: nightUpmix,
                eq: nightEQ,
                bass: nightBass,
                tone: baseTone,
                lipSyncOn: true,
                surroundFormat: .s714
            ),
        ]
    }

    private func load() {
        if let data = defaults.data(forKey: Self.profilesKey),
           let decoded = try? JSONDecoder().decode([RoomProfile].self, from: data) {
            profiles = decoded
        }
        if let raw = defaults.string(forKey: Self.activeIDKey),
           let id = UUID(uuidString: raw),
           profiles.contains(where: { $0.id == id }) {
            activeProfileID = id
        }
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: Self.profilesKey)
        }
    }

    private func persistActiveID() {
        defaults.set(activeProfileID?.uuidString, forKey: Self.activeIDKey)
    }
}
