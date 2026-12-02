import Foundation
import CoreAudio
import os

/// Keeps video in sync with the delayed speakers.
///
/// Video players hold the picture back by however much latency the *default output device* reports.
/// That's why a single Bluetooth speaker stays lip-synced: it reports ~150–250 ms and players wait.
/// With SpeakerSync in between, players see the MacBook speakers (~25 ms) and the picture runs ahead.
///
/// Fix: a public aggregate device "SpeakerSync" that wraps the built-in speakers with
/// `kAudioSubDeviceExtraOutputLatencyKey` set to SpeakerSync's real delay. It's made the default output
/// while SpeakerSync runs, so Safari, Chrome, QuickTime, TV, IINA… compensate. The audio players
/// send to it is muted by the process tap and replayed in sync by the engine, so nothing plays twice.
final class LipSyncDevice {
    static let uid = "com.speakersync.lipsync"
    private static let log = Logger(subsystem: "com.speakersync.mac", category: "lipsync")

    private(set) var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var subUID = ""
    private var extraFrames = -1
    private var previousDefault: AudioObjectID?
    private(set) var appliedMs: Double = 0

    var isActive: Bool { deviceID != AudioObjectID(kAudioObjectUnknown) }

    /// Public aggregates outlive the process, so remove one left over from a crash.
    static func cleanUpStale() {
        guard let d = CA.device(forUID: uid) else { return }
        if CA.defaultOutput() == d, let builtIn = CA.outputDevices().first(where: \.isBuiltIn) {
            CA.setDefaultOutput(builtIn.objectID)
        }
        AudioHardwareDestroyAggregateDevice(d)
        log.notice("removed stale lip-sync device")
    }

    /// Creates or updates the device so players compensate `extraMs` on top of `subUID`'s own latency,
    /// and makes it the default output.
    func activate(subUID: String, extraMs: Double, sampleRate: Double) {
        let frames = max(0, Int((extraMs / 1000 * sampleRate).rounded()))
        if isActive && subUID == self.subUID {
            if abs(frames - extraFrames) > Int(sampleRate * 0.002) {
                let comp = description(frames) as CFDictionary
                let err = CA.set(deviceID, CA.addr(kAudioAggregateDevicePropertyComposition), comp)
                if err == noErr { extraFrames = frames } else { Self.log.error("composition update failed \(err)") }
            }
        } else {
            destroy()
            Self.cleanUpStale()
            self.subUID = subUID
            var dev = AudioObjectID(kAudioObjectUnknown)
            let err = AudioHardwareCreateAggregateDevice(description(frames) as CFDictionary, &dev)
            guard err == noErr, dev != AudioObjectID(kAudioObjectUnknown) else {
                Self.log.error("couldn't create lip-sync device: \(err)")
                return
            }
            deviceID = dev
            extraFrames = frames
            // The new device needs a moment before it can become the default output.
            for _ in 0..<20 where CA.nominalRate(dev) <= 0 { Thread.sleep(forTimeInterval: 0.025) }
        }
        appliedMs = Double(extraFrames) / sampleRate * 1000
        let current = CA.defaultOutput()
        if current != deviceID {
            if previousDefault == nil { previousDefault = current }
            CA.setDefaultOutput(deviceID)
        }
        Self.log.notice("lip-sync active: \(self.appliedMs, format: .fixed(precision: 1)) ms extra on \(subUID, privacy: .public)")
    }

    /// Puts the previous default output back and removes the device.
    func deactivate() {
        guard isActive else { return }
        let dev = deviceID
        if CA.defaultOutput() == dev {
            if let prev = previousDefault, prev != dev,
               CA.ids(CA.system, CA.addr(kAudioHardwarePropertyDevices)).contains(prev) {
                CA.setDefaultOutput(prev)
            } else if let builtIn = CA.outputDevices().first(where: \.isBuiltIn) {
                CA.setDefaultOutput(builtIn.objectID)
            }
        }
        previousDefault = nil
        destroy()
        Self.log.notice("lip-sync off")
    }

    private func destroy() {
        if isActive { AudioHardwareDestroyAggregateDevice(deviceID) }
        deviceID = AudioObjectID(kAudioObjectUnknown)
        extraFrames = -1
        appliedMs = 0
    }

    private func description(_ frames: Int) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: "SpeakerSync",
            kAudioAggregateDeviceUIDKey: Self.uid,
            kAudioAggregateDeviceMainSubDeviceKey: subUID,
            kAudioAggregateDeviceIsPrivateKey: 0,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceSubDeviceListKey: [[
                kAudioSubDeviceUIDKey: subUID,
                kAudioSubDeviceExtraOutputLatencyKey: frames,
            ]],
        ]
    }
}
