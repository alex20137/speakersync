import Foundation
import CoreGraphics
import AppKit
import ApplicationServices

/// Intercepts macOS hardware volume keys (F10 Mute, F11 Volume Down, F12 Volume Up)
/// while SpeakerSync is actively routing audio — solving the CoreAudio aggregate-device
/// limitation where macOS shows a prohibited (⊘) HUD and prevents built-in hardware
/// volume changes from silently unbalancing calibrated speaker levels.
///
/// Supports Option+Shift quarter-step fine volume adjustments (`±0.25` step vs `±1.0`),
/// automatically recovers from `tapDisabledByTimeout`, and passes all keys through
/// untouched whenever `isActive()` returns `false` (e.g. stopped, or when the native
/// `SpeakerSync.driver` HAL volume control is handling system volume directly).
final class VolumeKeyTap {
    private static let systemDefinedRawType: UInt32 = 14 // NX_SYSDEFINED
    private static let auxControlSubtype: Int16 = 8      // NX_SUBTYPE_AUX_CONTROL_BUTTONS

    private enum MediaKeyCode: Int {
        case soundUp = 0   // NX_KEYTYPE_SOUND_UP
        case soundDown = 1 // NX_KEYTYPE_SOUND_DOWN
        case mute = 7      // NX_KEYTYPE_MUTE
    }

    /// Return `true` only when SpeakerSync should intercept and swallow hardware volume keys.
    var isActive: () -> Bool = { false }

    /// Called on the main run loop when Volume Up (`+1.0` or `+0.25`) or Volume Down (`-1.0` or `-0.25`) is pressed.
    var onVolumeStep: ((Float) -> Void)?

    /// Called on the main run loop when the hardware Mute key is pressed.
    var onMuteToggle: (() -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private(set) var isRunning = false

    /// Whether macOS Accessibility permission is currently granted for global event tapping.
    static var hasPermission: Bool {
        AXIsProcessTrusted()
    }

    /// Queries Accessibility trust and optionally prompts macOS to show the Privacy permission dialog.
    @discardableResult
    static func requestPermissionPrompt() -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    deinit {
        stop()
    }

    /// Starts the global session event tap on the main run loop. Returns `false` if Accessibility permission is missing.
    @discardableResult
    func start() -> Bool {
        if isRunning, let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }
        guard Self.hasPermission else { return false }

        let mask = CGEventMask(1 << Self.systemDefinedRawType)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.tapCallback,
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source
        isRunning = true
        return true
    }

    /// Stops and tears down the event tap cleanly.
    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil
        isRunning = false
    }

    /// Maps a keyboard notch delta (`±1.0` standard, `±0.25` fine) to a stepped dB value across 16 macOS notches.
    static func steppedDB(
        from currentDB: Double,
        stepDelta: Float,
        minDB: Double = -40,
        maxDB: Double = 0,
        notches: Double = 16
    ) -> Double {
        let notchDB = (maxDB - minDB) / max(1, notches)
        let deltaDB = Double(stepDelta) * notchDB
        // If the user previously dragged the slider above maxDB (e.g. +3 dB boost), allow stepping back down cleanly.
        let ceiling = max(maxDB, currentDB)
        let raw = currentDB + deltaDB
        // Snap full steps onto clean 0.5 dB / quarter-step increments to avoid floating-point drift.
        let rounded = (raw * 8).rounded() / 8
        return max(minDB, min(stepDelta > 0 ? maxDB : ceiling, rounded))
    }

    private static let tapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let me = Unmanaged<VolumeKeyTap>.fromOpaque(userInfo).takeUnretainedValue()
        return me.handleEvent(type: type, event: event)
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type.rawValue == Self.systemDefinedRawType else {
            return Unmanaged.passUnretained(event)
        }

        guard let nsEvent = NSEvent(cgEvent: event),
              nsEvent.subtype.rawValue == Self.auxControlSubtype else {
            return Unmanaged.passUnretained(event)
        }

        let data1 = nsEvent.data1
        let keyCodeRaw = (data1 & 0xFFFF_0000) >> 16
        guard let key = MediaKeyCode(rawValue: keyCodeRaw) else {
            return Unmanaged.passUnretained(event)
        }

        guard isActive() else {
            return Unmanaged.passUnretained(event)
        }

        let keyFlags = (data1 & 0x0000_FF00) >> 8
        let keyDown = (keyFlags & 0xFF) == 0x0A
        let isRepeat = (data1 & 0x1) != 0

        if keyDown {
            let fine = nsEvent.modifierFlags.contains([.option, .shift])
            let step: Float = fine ? 0.25 : 1.0
            switch key {
            case .soundUp:
                onVolumeStep?(step)
            case .soundDown:
                onVolumeStep?(-step)
            case .mute:
                if !isRepeat {
                    onMuteToggle?()
                }
            }
        }

        // Swallow both keyDown and keyUp so macOS never flashes the prohibited (⊘) aggregate HUD.
        return nil
    }
}
