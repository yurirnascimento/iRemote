import AppKit
import CoreAudio
import CoreGraphics

/// Detects active macOS audio output via CoreAudio and pauses/resumes media
/// playback using synthetic `NX_KEYTYPE_PLAY` system-defined events.
///
/// Works on macOS 15.4+ / 26+ where `MediaRemote.framework` is restricted for
/// third-party apps. Coordinates with `MediaKeyTap` so our own synthetic
/// Play/Pause events pass through even while physical media keys are blocked.
@MainActor
final class MediaPlaybackController {
    private static let playKeyCode: Int32 = 16 // NX_KEYTYPE_PLAY

    /// Tag attached to synthetic media key CGEvents so `MediaKeyTap` lets them pass.
    nonisolated static let syntheticEventTag: Int64 = 0x4952_4D54 // "IRMT"

    private var didPausePlayback = false
    private var nextAvailableSendTime: TimeInterval = 0

    /// Pauses system media if any audio output device is currently active.
    /// Returns `true` if a pause command was sent.
    @discardableResult
    func pauseIfPlaying(mediaKeyTap: MediaKeyTap?) -> Bool {
        guard !didPausePlayback else { return false }
        guard Self.isAnyAudioOutputRunning() else { return false }
        didPausePlayback = true
        enqueuePlayPause(mediaKeyTap: mediaKeyTap)
        return true
    }

    /// Resumes system media if we previously paused it.
    /// Returns `true` if a resume command was sent.
    @discardableResult
    func resumeIfPaused(mediaKeyTap: MediaKeyTap?) -> Bool {
        guard didPausePlayback else { return false }
        didPausePlayback = false
        enqueuePlayPause(mediaKeyTap: mediaKeyTap)
        return true
    }

    /// Returns `true` when the default output device (or any output audio device)
    /// is actively running audio.
    static func isAnyAudioOutputRunning() -> Bool {
        if let defaultID = defaultOutputDeviceID(), isDeviceRunning(defaultID) {
            return true
        }
        for deviceID in allAudioDeviceIDs() where hasOutputStreams(deviceID) {
            if isDeviceRunning(deviceID) {
                return true
            }
        }
        return false
    }

    // MARK: - Synthetic Play/Pause

    private func enqueuePlayPause(mediaKeyTap: MediaKeyTap?) {
        let now = ProcessInfo.processInfo.systemUptime
        let startDelay = max(0, nextAvailableSendTime - now)
        let keyHoldDuration: TimeInterval = 0.05
        let gapAfterKeyUp: TimeInterval = 0.04
        nextAvailableSendTime = max(now, nextAvailableSendTime) + keyHoldDuration + gapAfterKeyUp

        let performSend: @MainActor @Sendable () -> Void = { [weak self, weak mediaKeyTap] in
            guard let self else { return }
            mediaKeyTap?.allowNextPlayPauseEvents(count: 2)
            self.postPlayPause(down: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + keyHoldDuration) { [weak self] in
                self?.postPlayPause(down: false)
            }
        }

        if startDelay <= 0.001 {
            performSend()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + startDelay, execute: performSend)
        }
    }

    private func postPlayPause(down: Bool) {
        let modifierFlags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
        let keyState: Int32 = down ? 0xA : 0xB
        let data1 = Int((Self.playKeyCode << 16) | (keyState << 8))

        guard let nsEvent = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: data1,
            data2: -1
        ), let cgEvent = nsEvent.cgEvent else {
            return
        }
        cgEvent.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        cgEvent.post(tap: .cghidEventTap)
    }

    // MARK: - CoreAudio queries

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func allAudioDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = Array(repeating: AudioDeviceID(0), count: count)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &ids
        )
        return status == noErr ? ids : []
    }

    private static func hasOutputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size)
        return status == noErr && size > 0
    }

    private static func isDeviceRunning(_ deviceID: AudioDeviceID) -> Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }
}
