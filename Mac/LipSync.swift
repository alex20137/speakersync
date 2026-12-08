import Foundation
import CoreAudio
import os

/// Keeps video in sync with the delayed speakers.
///
/// Video players hold the picture back by however much latency the *default output device* reports.
/// That's why a single Bluetooth speaker stays lip-synced: it reports ~150–250 ms and players wait.
/// With SpeakerSync in between, players see the MacBook speakers (~25 ms) and the picture runs ahead.
///
/// Two modes:
/// 1. **Native HAL driver (`SpeakerSync.driver`)**: Sets Output-scope latency directly via custom
///    property `'sslt'` (and optional channel layout via `'ssly'`). Works in BOTH Stereo AND
///    5.1/7.1/7.1.4 Dolby Atmos with zero aggregate creation and native keyboard volume keys.
/// 2. **Fallback public aggregate**: Wraps the built-in speakers (or an optional multichannel virtual
///    device like BlackHole 16ch) with `kAudioSubDeviceExtraOutputLatencyKey`.
final class LipSyncDevice {
    static let uid = "com.speakersync.lipsync"
    private static let log = Logger(subsystem: "com.speakersync.mac", category: "lipsync")

    private(set) var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var subUID = ""
    private var extraFrames = -1
    private var previousDefault: AudioObjectID?
    private(set) var appliedMs: Double = 0
    /// True when driving the installed `SpeakerSync.driver` HAL plugin directly instead of a public aggregate.
    private(set) var usingVirtualDriver = false
    private var appliedLayout: String?
    private var appliedSurroundFormat: SurroundFormat?

    var isActive: Bool { deviceID != AudioObjectID(kAudioObjectUnknown) }

    /// Public aggregates outlive the process, so remove one left over from a crash,
    /// and reset any stale extra latency left on `SpeakerSync.driver`.
    static func cleanUpStale() {
        if SpeakerSyncDriver.isInstalled && SpeakerSyncDriver.outputLatencyFrames() != 0 {
            SpeakerSyncDriver.setOutputLatency(frames: 0)
            log.notice("reset stale lip-sync latency on SpeakerSync.driver")
        }
        guard let d = CA.device(forUID: uid) else { return }
        if CA.defaultOutput() == d, let builtIn = CA.outputDevices().first(where: \.isBuiltIn) {
            CA.setDefaultOutput(builtIn.objectID)
        }
        AudioHardwareDestroyAggregateDevice(d)
        log.notice("removed stale lip-sync device")
    }

    /// Drives the installed `SpeakerSync.driver` HAL plugin directly (works for both Stereo and
    /// 5.1/7.1/7.1.4 Dolby Atmos with zero aggregate creation).
    @discardableResult
    func activate(extraMs: Double, sampleRate: Double, layout: String? = nil) -> Bool {
        guard let drvID = SpeakerSyncDriver.deviceID else { return false }
        if !usingVirtualDriver && isActive {
            destroy()
        }
        // Latency is in the driver's own frames: use its rate, not the speakers' aggregate rate
        // (44.1 kHz with Bluetooth vs the driver's 48 kHz made the video delay ~8% short).
        let driverRate = CA.nominalRate(drvID)
        let sampleRate = driverRate > 0 ? driverRate : sampleRate
        let frames = max(0, Int((extraMs / 1000 * sampleRate).rounded()))
        let needsUpdate = !usingVirtualDriver || abs(frames - extraFrames) > Int(sampleRate * 0.002)
        let needsLayout = layout != nil && layout != appliedLayout
        let current = CA.defaultOutput()
        let needsDefault = current != drvID
        if !needsUpdate && !needsLayout && !needsDefault {
            return true
        }
        if let layout, needsLayout {
            if SpeakerSyncDriver.setLayout(layout) {
                appliedLayout = layout
            } else {
                // AppModel's surround read-back warns the user if the device ends up in another layout.
                Self.log.error("driver rejected layout \(layout, privacy: .public)")
            }
        }
        if needsUpdate {
            if SpeakerSyncDriver.setOutputLatency(frames: frames) {
                extraFrames = frames
            } else {
                Self.log.error("failed to set SpeakerSync.driver latency (\(frames) frames)")
            }
        }
        usingVirtualDriver = true
        deviceID = drvID
        subUID = SpeakerSyncDriver.uid
        appliedMs = Double(max(0, extraFrames)) / max(sampleRate, 1) * 1000

        if needsDefault {
            if previousDefault == nil { previousDefault = current }
            CA.setDefaultOutput(drvID)
        }
        Self.log.notice("lip-sync active via SpeakerSync.driver: \(self.appliedMs, format: .fixed(precision: 1)) ms")
        return true
    }

    /// Creates or updates the lip-sync device so players compensate `extraMs` on top of `subUID`'s own latency,
    /// and makes it the default output.
    ///
    /// - If `subUID == SpeakerSyncDriver.uid` (and the driver is installed), delegates directly to the
    ///   HAL driver (`'sslt'`) without creating an aggregate.
    /// - Otherwise wraps `subUID` (built-in speakers, or optionally BlackHole 16ch when `surroundSubUID` /
    ///   `surroundFormat` is supplied) in a public aggregate with `kAudioSubDeviceExtraOutputLatencyKey`.
    func activate(subUID: String, extraMs: Double, sampleRate: Double, surroundFormat: SurroundFormat? = nil) {
        if subUID == SpeakerSyncDriver.uid && SpeakerSyncDriver.isInstalled {
            activate(extraMs: extraMs, sampleRate: sampleRate, layout: surroundFormat?.rawValue)
            return
        }
        if usingVirtualDriver {
            SpeakerSyncDriver.setOutputLatency(frames: 0)
            usingVirtualDriver = false
            appliedLayout = nil
            deviceID = AudioObjectID(kAudioObjectUnknown)
            extraFrames = -1
        }
        let frames = max(0, Int((extraMs / 1000 * sampleRate).rounded()))
        if isActive && subUID == self.subUID {
            let needsUpdate = abs(frames - extraFrames) > Int(sampleRate * 0.002)
            let needsDefault = CA.defaultOutput() != deviceID
            let needsLayout = surroundFormat != nil && surroundFormat != appliedSurroundFormat
            guard needsUpdate || needsDefault || needsLayout else { return }
            if needsUpdate {
                let comp = description(frames) as CFDictionary
                let err = CA.set(deviceID, CA.addr(kAudioAggregateDevicePropertyComposition), comp)
                if err == noErr { extraFrames = frames } else { Self.log.error("composition update failed \(err)") }
            }
            if let surroundFormat, needsUpdate || needsLayout {
                let chans = CA.channelCount(deviceID, scope: kAudioObjectPropertyScopeOutput)
                if CA.setPreferredLayout(deviceID, format: surroundFormat, totalChannels: chans) == noErr {
                    appliedSurroundFormat = surroundFormat
                }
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
            if let surroundFormat {
                let chans = CA.channelCount(dev, scope: kAudioObjectPropertyScopeOutput)
                if CA.setPreferredLayout(dev, format: surroundFormat, totalChannels: chans) == noErr {
                    appliedSurroundFormat = surroundFormat
                }
            }
        }
        appliedMs = Double(extraFrames) / sampleRate * 1000
        let current = CA.defaultOutput()
        if current != deviceID {
            if previousDefault == nil { previousDefault = current }
            CA.setDefaultOutput(deviceID)
        }
        Self.log.notice("lip-sync active: \(self.appliedMs, format: .fixed(precision: 1)) ms extra on \(subUID, privacy: .public)")
    }

    /// Convenience wrapper for Surround (BlackHole 16ch or `SpeakerSync.driver`) lip-sync.
    func activateSurround(surroundSubUID: String, format: SurroundFormat, extraMs: Double, sampleRate: Double) {
        activate(subUID: surroundSubUID, extraMs: extraMs, sampleRate: sampleRate, surroundFormat: format)
    }

    /// Puts the previous default output back and removes/resets the lip-sync device.
    /// Pass `restoreDefault: false` when only disabling lip-sync latency compensation while keeping `SpeakerSync.driver` active.
    func deactivate(restoreDefault: Bool = true) {
        guard isActive else { return }
        let dev = deviceID
        if usingVirtualDriver {
            SpeakerSyncDriver.setOutputLatency(frames: 0)
        }
        if restoreDefault {
            if CA.defaultOutput() == dev {
                if let prev = previousDefault, prev != dev,
                   CA.ids(CA.system, CA.addr(kAudioHardwarePropertyDevices)).contains(prev) {
                    CA.setDefaultOutput(prev)
                } else if let builtIn = CA.outputDevices().first(where: \.isBuiltIn) {
                    CA.setDefaultOutput(builtIn.objectID)
                }
            }
            previousDefault = nil
        }
        destroy()
        Self.log.notice("lip-sync off")
    }

    private func destroy() {
        if isActive && !usingVirtualDriver {
            AudioHardwareDestroyAggregateDevice(deviceID)
        }
        usingVirtualDriver = false
        appliedLayout = nil
        appliedSurroundFormat = nil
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
