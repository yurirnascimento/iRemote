import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var menuBar: MenuBarController?
    private var remote: RemoteDictationService?
    private var injector: TextInjector?
    private var hidManager: HIDManager?
    private var mediaKeyTap: MediaKeyTap?
    private let mediaPlayback = MediaPlaybackController()
    private let profileMonitor = ProfileMonitor()
    private var lastUtteranceText: String = "—"
    private var totalUtterances: Int = 0
    private var injectResults = true
    private var listenerRunning = false
    private var siriButtonHeld = false
    private var touchpadClicked = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menuBar = MenuBarController()
        self.menuBar = menuBar
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        menuBar.appendLog("iRemote v\(version) - Siri Remote mic")
        menuBar.appendLog("log: \(MenuBarController.logFilePath.path)")

        let remote = RemoteDictationService()
        self.remote = remote
        for line in remote.readinessLines {
            menuBar.appendLog(line)
        }
        if let problem = remote.readinessProblem {
            menuBar.appendLog("Needs setup: \(problem)")
            if !FileManager.default.isExecutableFile(atPath: remote.hexCLIPath) {
                menuBar.appendLog("Install Hex: \(remote.hexInstallHint)")
            }
            menuBar.setStatus(.problem)
        }

        let injector = TextInjector()
        self.injector = injector
        if injector.hasAccessibility() {
            menuBar.appendLog("Accessibility: ready")
        } else {
            menuBar.appendLog("Accessibility: needed for automatic paste")
            menuBar.appendLog("No Accessibility prompt is shown on launch")
        }

        menuBar.installActions(
            toggleListener: { [weak self] in
                self?.toggleRemoteListener()
            },
            diagnostics: { [weak self] in
                self?.showDiagnostics()
            },
            manageModels: { [weak self] in
                self?.openHexModels()
            },
            installProfile: { [weak self] in
                self?.installBluetoothProfile()
            },
            restartApp: { [weak self] in
                self?.restartApp()
            }
        )

        // Profile monitor: surfaces a coloured Bluetooth-access row
        // in the menu. Two signals feed it — the authoritative helper
        // `profile-status` command and the behavioural pklg-growth
        // event stream. The helper is the source of truth when
        // available; behavioural is the fallback for users who haven't
        // yet approved helper installation.
        profileMonitor.onStatusChange = { [weak self] status in
            self?.menuBar?.setProfileStatus(status)
        }
        profileMonitor.helperStatusProvider = { [weak remote] in
            await remote?.helperProfileStatus() ?? .unknown
        }
        profileMonitor.start()
        menuBar.setProfileStatus(profileMonitor.status)
        menuBar.setMode("Live")
        menuBar.setInjectionEnabled(injectResults)

        if remote.readinessProblem == nil {
            startRemoteListener()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopRemoteListener()
    }

    private func toggleRemoteListener() {
        if listenerRunning {
            stopRemoteListener()
        } else {
            startRemoteListener()
        }
    }

    private func startRemoteListener() {
        guard !listenerRunning else {
            menuBar?.appendLog("Remote mic listener already running")
            return
        }
        guard let remote else { return }

        menuBar?.setStatus(.starting)
        menuBar?.appendLog("Starting Remote mic packet capture")
        menuBar?.appendLog("Admin permission is only used if the helper is missing")
        profileMonitor.listenerIsActive = true
        startRemoteButtonDiagnostics()
        ensureMediaKeyTapStarted(logIfUnavailable: true)
        remote.startContinuousListening { [weak self] event in
            // We're already on the main thread because RemoteDictationService
            // dispatches every callback via RunLoop.main.perform with all
            // runloop modes. Hopping through Task { @MainActor in ... } here
            // would re-queue the event on the default-mode dispatch queue
            // and stall it while NSMenu is in modal tracking — that was the
            // MENU-doesn't-close bug. Call synchronously instead.
            MainActor.assumeIsolated {
                self?.handleRemoteEvent(event)
            }
        }
    }

    private func stopRemoteListener() {
        listenerRunning = false
        siriButtonHeld = false
        touchpadClicked = false
        _ = mediaPlayback.resumeIfPaused(mediaKeyTap: mediaKeyTap)
        stopMediaKeyTap()
        hidManager?.stop()
        hidManager = nil
        remote?.stopContinuousListening()
        menuBar?.setMode("Off")
        menuBar?.setStatus(.stopped)
        menuBar?.appendLog("Remote mic listener paused")
        profileMonitor.listenerIsActive = false
    }

    private func ensureMediaKeyTapStarted(logIfUnavailable: Bool = false) {
        if let mediaKeyTap, mediaKeyTap.isRunning { return }
        let tap = MediaKeyTap(
            suppressedKeys: [.volumeUp, .volumeDown, .playPause],
            onlySuppressWhenRemoteActive: true
        )
        if tap.start() {
            mediaKeyTap = tap
            menuBar?.appendLog("Media key block: on (Siri Remote only — Play/Pause, Volume +, Volume −)")
        } else if logIfUnavailable {
            menuBar?.appendLog("Media key block: waiting for Accessibility permission")
        }
    }

    private func stopMediaKeyTap() {
        mediaKeyTap?.stop()
        mediaKeyTap = nil
    }


    private func startRemoteButtonDiagnostics() {
        guard hidManager == nil else { return }
        do {
            let manager = HIDManager { [weak self] event in
                // Same reason as the BLE path: a Task would wait for the
                // default run-loop mode, so a MENU press could open the
                // menu but never close it.
                Self.performOnMainAllModes {
                    MainActor.assumeIsolated {
                        self?.handleHIDEvent(event)
                    }
                }
            }
            manager.onMediaKeyStateChange = { [weak self] key, isDown in
                self?.mediaKeyTap?.noteRemoteKey(key, isDown: isDown)
            }
            try manager.start()
            hidManager = manager
            menuBar?.appendLog("Remote button diagnostics: on")
        } catch {
            menuBar?.appendLog("Remote button diagnostics unavailable: \(error.localizedDescription)")
        }
    }

    private nonisolated static func performOnMainAllModes(_ block: @escaping @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.default, .common, .eventTracking, .modalPanel], block: block)
    }

    private func handleHIDEvent(_ event: HIDEvent) {
        switch event.kind {
        case .connected, .disconnected:
            menuBar?.appendLog("Remote HID: \(event.text)")
        case .button:
            handleRemoteButton(event.text)
        case .axis:
            // The Siri Remote 1st gen does not surface touchpad axes through
            // IOHIDManager — those arrive via BLE handle 0x0023 instead, see
            // handleTouchpadSample. Future remote variants might wire HID
            // axes, so we just ignore them here without crashing.
            break
        case .raw:
            break
        }
    }

    private enum RemoteButton: Hashable {
        case menu
        case tvHome
        case volumeUp
        case volumeDown
        case playPause
        case touchpadClick
        case other(String)

        var label: String {
            switch self {
            case .menu:          return "menu"
            case .tvHome:        return "tvHome"
            case .volumeUp:      return "volumeUp"
            case .volumeDown:    return "volumeDown"
            case .playPause:     return "playPause"
            case .touchpadClick: return "touchpadClick"
            case .other(let id): return id
            }
        }
    }

    private enum ButtonSource: String { case hid, ble }

    /// Deduplicates the same physical button press arriving from both HID and BLE
    /// within a short window so each click only fires one keyboard event.
    private var lastButtonTrigger: [RemoteButton: (source: ButtonSource, time: TimeInterval)] = [:]

    /// ANSI virtual key code for the 'A' key on macOS.
    private static let keyCodeA: CGKeyCode = 0x00

    private func handleRemoteButton(_ text: String) {
        menuBar?.appendLog("Remote button: \(text)")

        if text.hasPrefix("Search/Siri") {
            if text.contains("↓") {
                handleSiriButtonDown(trigger: "HID Siri")
            } else if text.contains("↑") {
                handleSiriButtonUp()
            }
            return
        }

        guard text.contains("↓") else { return }
        if let button = Self.parseHIDButton(text) {
            handleOtherButtonPress(button, source: .hid)
        }
    }

    private static func parseHIDButton(_ text: String) -> RemoteButton? {
        if text.hasPrefix("Menu ") { return .menu }
        if text.hasPrefix("TV/Home ") || text.hasPrefix("Home ") { return .tvHome }
        if text.hasPrefix("Touchpad Click ") { return .touchpadClick }
        if text.hasPrefix("Volume + ") { return .volumeUp }
        if text.hasPrefix("Volume − ") { return .volumeDown }
        if text.hasPrefix("Play/Pause ") || text.hasPrefix("Play ") || text.hasPrefix("Pause ") { return .playPause }
        let trimmed = text.replacingOccurrences(of: " ↓", with: "").trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : .other(trimmed)
    }

    /// Button bitmap decoded from BLE handle 0x0023 (2-byte reports).
    /// Byte 1 is a bitmap of currently held buttons on 1st-gen Siri Remotes:
    ///   0x01 = TV/Home
    ///   0x02 = Volume +
    ///   0x04 = Volume −
    ///   0x08 = Play/Pause
    ///   0x10 = Siri/Mic
    ///   0x20 = Menu
    private var lastBLEButtonPress: UInt8 = 0

    /// Siri/mic bit in the BLE button bitmap.
    private static let bleSiriBit: UInt8 = 0x10

    /// Tells the remote to start streaming its mic. The A1513 needs this
    /// on every Siri press; the A1962 ignores it (see SiriRemoteModel).
    private func requestRemoteVoiceStream(trigger: String) {
        guard listenerRunning, let hidManager else { return }
        hidManager.requestVoiceStream(trigger: trigger) { [weak self] line in
            self?.menuBar?.appendLog(line)
        }
    }

    private func handleSiriButtonDown(trigger: String) {
        requestRemoteVoiceStream(trigger: trigger)
        guard !siriButtonHeld else { return }
        siriButtonHeld = true
        if mediaPlayback.pauseIfPlaying(mediaKeyTap: mediaKeyTap) {
            menuBar?.appendLog("Audio playing → paused while holding Siri/mic")
        }
        let hasFrames = remote?.setRemoteMicButtonDown(true) ?? false
        if listenerRunning || hasFrames {
            menuBar?.setStatus(.recording)
        }
    }

    private func handleSiriButtonUp() {
        guard siriButtonHeld else { return }
        siriButtonHeld = false
        if mediaPlayback.resumeIfPaused(mediaKeyTap: mediaKeyTap) {
            menuBar?.appendLog("Audio resumed after releasing Siri/mic")
        }
        let hasFrames = remote?.setRemoteMicButtonDown(false) ?? false
        if listenerRunning && !hasFrames {
            menuBar?.setStatus(.listening)
        }
    }

    private func handleRemoteBLEButton(code: UInt8) {
        let previous = lastBLEButtonPress
        let newlyPressed = code & ~previous
        let newlyReleased = previous & ~code
        lastBLEButtonPress = code

        if newlyPressed & Self.bleSiriBit != 0 {
            // The HID Siri edge normally gets here first; this covers
            // remotes whose Siri key does not reach the HID stack.
            handleSiriButtonDown(trigger: "BLE Siri")
        }
        if newlyReleased & Self.bleSiriBit != 0 {
            handleSiriButtonUp()
        }

        // Mirror BLE media-key state into MediaKeyTap as a secondary signal
        // alongside HID so remote-only suppression stays tightly synchronized.
        let bleMediaMap: [(UInt8, MediaKeyTap.Key)] = [
            (0x02, .volumeUp),
            (0x04, .volumeDown),
            (0x08, .playPause),
        ]
        for (bit, key) in bleMediaMap {
            if newlyPressed & bit != 0 {
                mediaKeyTap?.noteRemoteKey(key, isDown: true)
            }
            if newlyReleased & bit != 0 {
                mediaKeyTap?.noteRemoteKey(key, isDown: false)
            }
        }

        if code != 0x00 {
            menuBar?.appendLog(String(format: "Remote BLE button pressed: 0x%02X", code))
        }

        let nonSiriPressed = newlyPressed & ~Self.bleSiriBit
        guard nonSiriPressed != 0 else { return }

        let bitMap: [(UInt8, RemoteButton)] = [
            (0x01, .tvHome),
            (0x02, .volumeUp),
            (0x04, .volumeDown),
            (0x08, .playPause),
            (0x20, .menu),
        ]
        var remaining = nonSiriPressed
        for (bit, button) in bitMap where (nonSiriPressed & bit) != 0 {
            remaining &= ~bit
            handleOtherButtonPress(button, source: .ble)
        }
        if remaining != 0 {
            handleOtherButtonPress(.other(String(format: "ble-0x%02X", remaining)), source: .ble)
        }
    }

    private func handleOtherButtonPress(_ button: RemoteButton, source: ButtonSource) {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastButtonTrigger[button], last.source != source, now - last.time < 0.25 {
            return
        }
        lastButtonTrigger[button] = (source, now)

        if injector?.hasAccessibility() == true {
            ensureMediaKeyTapStarted()
            if injector?.pressKey(virtualKey: Self.keyCodeA) == true {
                menuBar?.appendLog("Button [\(button.label)] (\(source.rawValue)) → pressed key A")
            } else {
                menuBar?.appendLog("Button [\(button.label)] (\(source.rawValue)) → failed to press key A")
            }
        } else {
            injector?.requestAccessibility()
            menuBar?.appendLog("Button [\(button.label)] (\(source.rawValue)) → Accessibility permission needed to press key A")
        }
    }

    private func handleTouchpadSample(_ sample: RemoteTouchpadSample) {
        // Touchpad cursor movement is disabled; only use the physical
        // clickpad edge as a customizable button.
        if sample.isClicked && !touchpadClicked {
            touchpadClicked = true
            handleOtherButtonPress(.touchpadClick, source: .ble)
        } else if !sample.isClicked && touchpadClicked {
            touchpadClicked = false
        }
    }

    /// Triggered from the menu's "Install Bluetooth Profile…" row
    /// when `ProfileMonitor` reports `captureStalled`. Opens Apple's
    /// official profile-distribution page in the default browser;
    /// the user signs in with their Apple ID, downloads the
    /// Bluetooth Logging Profile from there, and approves the
    /// install in System Settings → Privacy & Security → Profiles.
    ///
    /// iRemote intentionally does NOT bundle the profile itself:
    /// the file Apple ships is marked "Apple Confidential — do not
    /// distribute", so redistributing it would be a copyright
    /// violation. Pointing the user at Apple's own URL is the only
    /// way to make this affordance available in an open-source
    /// build.
    private static let bluetoothProfileURL = URL(string: "https://developer.apple.com/services-account/download?path=/OS_X/OS_X_Logs/Bluetooth_macOS.mobileconfig")!

    private func installBluetoothProfile() {
        NSWorkspace.shared.open(Self.bluetoothProfileURL)
        menuBar?.appendLog("Opening Apple's profile download in your browser. Sign in with your Apple ID, then approve the install in System Settings → Privacy & Security → Profiles.")
        // Tightly poll the helper for the next ~30 s so we notice
        // the install as soon as the user approves it, rather than
        // waiting for the regular 6 s background tick.
        scheduleAggressiveProfilePoll(rounds: 12, interval: 2.5)
    }

    /// Drives `ProfileMonitor.pokeHelperPoll()` on a tight schedule
    /// after the user is sent to System Settings to install the
    /// profile. The regular background poll (every 6 s) still runs;
    /// this just shortens the time-to-detect right when it matters
    /// most.
    private func scheduleAggressiveProfilePoll(rounds: Int, interval: TimeInterval) {
        guard rounds > 0 else { return }
        Task { @MainActor [weak self] in
            for _ in 0..<rounds {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                self?.profileMonitor.pokeHelperPoll()
            }
        }
    }

    /// Quits the current app instance and re-launches it from disk.
    /// Used to recover from the `.needsRestart` state — once the
    /// Bluetooth profile is installed mid-session, PacketLogger needs
    /// to be re-spawned with the new entitlement before it'll start
    /// receiving HCI bytes.
    private func restartApp() {
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
    }

    private func openHexModels() {
        guard let remote else { return }
        Task { @MainActor [weak self] in
            do {
                try await remote.openHexModels()
                self?.menuBar?.appendLog("Opened Hex model settings")
            } catch {
                self?.menuBar?.appendLog("Unable to open Hex models: \(error.localizedDescription)")
                self?.menuBar?.appendLog("Install Hex: \(remote.hexInstallHint)")
            }
        }
    }

    private func handleRemoteEvent(_ event: RemoteListenerEvent) {
        switch event {
        case .listening(let message):
            listenerRunning = true
            menuBar?.setMode("Live")
            menuBar?.setStatus(.listening)
            menuBar?.appendLog(message)
            menuBar?.appendLog("Hold Siri/mic anytime; speech frames trigger recording")

        case .captureActive(let byteCount):
            profileMonitor.noteCaptureActive(byteCount: byteCount)
            menuBar?.appendLog("Bluetooth capture active: \(byteCount / 1024) KB")

        case .recording:
            menuBar?.setStatus(.recording)
            menuBar?.appendLog("Remote mic started")

        case .transcribing:
            menuBar?.setStatus(.transcribing)
            menuBar?.appendLog("Remote mic stopped; transcribing")

        case .result(let result):
            handleRemoteResult(result)

        case .noSpeech(let message):
            menuBar?.appendLog("Remote mic: \(message)")
            menuBar?.setStatus(listenerRunning ? .listening : .standby)

        case .failed(let message):
            listenerRunning = false
            menuBar?.setStatus(.problem)
            menuBar?.appendLog("Remote listener failed: \(message)")

        case .stopped:
            listenerRunning = false
            menuBar?.setMode("Off")
            menuBar?.setStatus(.stopped)
            menuBar?.appendLog("Remote mic listener paused")

        case .remoteButton(let code):
            handleRemoteBLEButton(code: code)

        case .touchpadSample(let sample):
            handleTouchpadSample(sample)
        }
    }

    private func handleRemoteResult(_ result: RemoteDictationResult) {
        totalUtterances += 1
        lastUtteranceText = result.transcript
        menuBar?.appendLog("Remote → \"\(result.transcript)\"")
        if let wavPath = result.wavPath {
            menuBar?.appendLog("Raw WAV: \(wavPath)")
        }
        if let processedWavPath = result.processedWavPath {
            menuBar?.appendLog("Voice WAV: \(processedWavPath)")
        }
        if result.voiceFrameCount > 0 {
            let codec = result.voiceCodec?.rawValue ?? "voice"
            menuBar?.appendLog("Voice frames: \(result.voiceFrameCount) (\(codec))")
        }
        if injectResults {
            if injector?.hasAccessibility() == true {
                if injector?.inject(result.transcript + " ") == true {
                    menuBar?.appendLog("Pasted into focused app")
                } else {
                    menuBar?.appendLog("Paste failed; transcript is in the log")
                }
            } else {
                injector?.requestAccessibility()
                menuBar?.appendLog("Accessibility permission needed before automatic paste")
            }
        }
        menuBar?.setStatus(listenerRunning ? .listening : .standby)
    }

    private func toggleInjection() {
        if !injectResults, injector?.hasAccessibility() != true {
            injector?.requestAccessibility()
            menuBar?.appendLog("Accessibility permission is needed before typing can turn on")
            return
        }
        injectResults.toggle()
        menuBar?.setInjectionEnabled(injectResults)
        menuBar?.appendLog("Typing after recognition: \(injectResults ? "on" : "off")")
    }

    private func showDiagnostics() {
        menuBar?.appendLog("listener: \(listenerRunning ? "running" : "paused")")
        menuBar?.appendLog("utterances: \(totalUtterances)")
        menuBar?.appendLog("last: \(lastUtteranceText)")
        remote?.readinessLines.forEach { menuBar?.appendLog($0) }
        menuBar?.revealLogFile()
    }
}
