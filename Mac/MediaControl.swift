import Foundation
import os

/// Pauses whatever is playing (Music, Spotify, browsers' media sessions…) — the same as pressing
/// pause in Control Center. Used when SpeakerSync stops, so audio doesn't carry on unheard into the
/// SpeakerSync driver or burst out of the MacBook speakers when the output switches back.
///
/// Uses the system's Now Playing command (MediaRemote). An explicit *pause*, never play/pause, so it
/// can't start playback when nothing is playing.
enum MediaControl {
    private static let log = Logger(subsystem: "com.speakersync.mac", category: "media")
    private typealias SendCommand = @convention(c) (UInt32, CFDictionary?) -> Bool
    private static let kMRPause: UInt32 = 1

    private static let send: SendCommand? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY),
              let sym = dlsym(h, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(sym, to: SendCommand.self)
    }()

    @discardableResult
    static func pause(reason: String) -> Bool {
        guard let send else {
            log.error("pause (\(reason, privacy: .public)): MediaRemote unavailable")
            return false
        }
        let ok = send(kMRPause, nil)
        log.notice("pause (\(reason, privacy: .public)): \(ok ? "sent" : "refused", privacy: .public)")
        return ok
    }
}
