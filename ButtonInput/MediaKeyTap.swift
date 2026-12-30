import Cocoa
import CoreGraphics

/// Intercepts macOS system media-key events (Volume +, Volume −, Play/Pause)
/// posted by `bluetoothd` from the paired Siri Remote so their default system
/// actions (volume HUD, media playback) can be suppressed while iRemote is
/// listening.
final class MediaKeyTap {
    enum Key: Hashable { case volumeUp, volumeDown, playPause }
    enum Phase { case down, up }

    let onEvent: ((Key, Phase) -> Void)?
    let suppressedKeys: Set<Key>
    /// When `true`, only suppresses a media key while it is actively held or
    /// was just released on the Siri Remote, so Mac keyboard media keys keep
    /// working normally.
    let onlySuppressWhenRemoteActive: Bool

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let stateLock = NSLock()
    private var allowedPlayPauseCount = 0
    private var allowedPlayPauseDeadline: TimeInterval = 0
    private var remoteHeldKeys: Set<Key> = []
    private var remoteKeyGraceDeadline: [Key: TimeInterval] = [:]

    var isRunning: Bool { tap != nil }

    /// Temporarily lets the next `count` Play/Pause events pass through so
    /// iRemote's own synthetic pause/resume commands aren't swallowed.
    func allowNextPlayPauseEvents(count: Int, windowSeconds: TimeInterval = 0.5) {
        stateLock.lock()
        allowedPlayPauseCount += count
        allowedPlayPauseDeadline = ProcessInfo.processInfo.systemUptime + windowSeconds
        stateLock.unlock()
    }

    /// Updates whether `key` is currently being pressed on the Siri Remote.
    /// Keeps a short grace window after release so macOS's trailing key-up
    /// `NX_SYSDEFINED` event is also suppressed.
    func noteRemoteKey(_ key: Key, isDown: Bool, releaseGraceSeconds: TimeInterval = 0.35) {
        stateLock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        if isDown {
            remoteHeldKeys.insert(key)
            remoteKeyGraceDeadline[key] = now + 10.0
        } else {
            remoteHeldKeys.remove(key)
            remoteKeyGraceDeadline[key] = now + releaseGraceSeconds
        }
        stateLock.unlock()
    }

    init(
        suppressedKeys: Set<Key> = [.volumeUp, .volumeDown, .playPause],
        onlySuppressWhenRemoteActive: Bool = true,
        onEvent: ((Key, Phase) -> Void)? = nil
    ) {
        self.suppressedKeys = suppressedKeys
        self.onlySuppressWhenRemoteActive = onlySuppressWhenRemoteActive
        self.onEvent = onEvent
    }

    deinit {
        stop()
    }

    /// Returns false if Accessibility permission is missing.
    func start() -> Bool {
        if tap != nil { return true }
        // CGEventType doesn't have .systemDefined; raw value 14 = NX_SYSDEFINED
        let kSystemDefinedRaw: UInt32 = 14
        let mask: CGEventMask = (1 << kSystemDefinedRaw)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, ctx in
                guard let ctx else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<MediaKeyTap>.fromOpaque(ctx).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let activeTap = me.tap {
                        CGEvent.tapEnable(tap: activeTap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                return me.handle(event)
            },
            userInfo: selfPtr
        )
        guard let tap else { return false }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.runLoopSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        runLoopSource = nil
        tap = nil
    }

    private func handle(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard let nsEvent = NSEvent(cgEvent: event), nsEvent.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }
        // System-defined event subtype 8 = aux key (media keys).
        // bit pattern in data1: keyCode in upper 16 bits, state flags in lower
        let data1 = nsEvent.data1
        let keyCode = (data1 & 0xFFFF0000) >> 16
        let keyFlags = data1 & 0x0000FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        let isDown = keyState == 0xA  // 0xA = key down, 0xB = key up

        let key: Key?
        switch keyCode {
        case NX_KEYTYPE_SOUND_UP_INT:   key = .volumeUp
        case NX_KEYTYPE_SOUND_DOWN_INT: key = .volumeDown
        case NX_KEYTYPE_PLAY_INT:       key = .playPause
        default: key = nil
        }
        guard let key else { return Unmanaged.passUnretained(event) }

        if let onEvent, keyState == 0xA || keyState == 0xB {
            DispatchQueue.main.async {
                onEvent(key, isDown ? .down : .up)
            }
        }

        if suppressedKeys.contains(key) {
            if key == .playPause, consumeAllowedPlayPause(event: event) {
                return Unmanaged.passUnretained(event)
            }
            if !onlySuppressWhenRemoteActive || isRemoteKeyActive(key) {
                return nil   // swallow the event so macOS default media action doesn't run
            }
        }
        return Unmanaged.passUnretained(event)
    }

    private func isRemoteKeyActive(_ key: Key) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if remoteHeldKeys.contains(key) {
            return true
        }
        if let deadline = remoteKeyGraceDeadline[key],
           ProcessInfo.processInfo.systemUptime <= deadline {
            return true
        }
        remoteKeyGraceDeadline.removeValue(forKey: key)
        return false
    }

    private func consumeAllowedPlayPause(event: CGEvent) -> Bool {
        if event.getIntegerValueField(.eventSourceUserData) == MediaPlaybackController.syntheticEventTag {
            stateLock.lock()
            if allowedPlayPauseCount > 0 { allowedPlayPauseCount -= 1 }
            stateLock.unlock()
            return true
        }
        stateLock.lock()
        defer { stateLock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if allowedPlayPauseCount > 0 && now <= allowedPlayPauseDeadline {
            allowedPlayPauseCount -= 1
            return true
        }
        allowedPlayPauseCount = 0
        return false
    }
}

// NX_KEYTYPE_* are private in <IOKit/hidsystem/ev_keymap.h>; replicate here.
private let NX_KEYTYPE_SOUND_UP_INT: Int   = 0
private let NX_KEYTYPE_SOUND_DOWN_INT: Int = 1
private let NX_KEYTYPE_PLAY_INT: Int       = 16
