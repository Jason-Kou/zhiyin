import SwiftUI
import SwiftData
import AudioToolbox

// Strong reference to keep delegate alive (NSApplication.delegate is weak)
@MainActor private let appDelegate = AppDelegate()

@main
enum ZhiYinApp {
    static func main() {
        let app = NSApplication.shared
        app.delegate = appDelegate
        app.run()
    }
}

// MARK: - Recording State Machine

enum RecordingState: CustomStringConvertible {
    case idle
    case recording
    case stopping(reason: StopReason)
    case finalizing

    var description: String {
        switch self {
        case .idle: return "idle"
        case .recording: return "recording"
        case .stopping(let reason): return "stopping(\(reason))"
        case .finalizing: return "finalizing"
        }
    }
}

enum StopReason: CustomStringConvertible {
    case userRelease      // Normal hotkey release
    case timeLimit        // 5-minute max duration (SAFE-01, added in plan 02)
    case memoryPressure   // Mach API threshold (SAFE-02, added in plan 02)
    case userCancel       // ESC key

    var description: String {
        switch self {
        case .userRelease: return "userRelease"
        case .timeLimit: return "timeLimit"
        case .memoryPressure: return "memoryPressure"
        case .userCancel: return "userCancel"
        }
    }

    var overlayMessage: String {
        switch self {
        case .userRelease: return ""
        case .timeLimit: return "Recording stopped: time limit reached"
        case .memoryPressure: return "Recording stopped: low memory"
        case .userCancel: return ""
        }
    }

    var isForceStop: Bool {
        switch self {
        case .timeLimit, .memoryPressure: return true
        case .userRelease, .userCancel: return false
        }
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem?
    var hotkeyManager: HotkeyManager?
    var audioRecorder: AudioRecorder?
    var transcriber: SenseVoiceTranscriber?
    var textInjector: TextInjector?
    var mediaController: MediaController?
    // var updaterController: SPUStandardUpdaterController?
    var enhanceHotkeyMonitor: Any?

    private var recordingState: RecordingState = .idle {
        didSet {
            armFinalizeWatchdog()
            switch recordingState {
            case .recording:
                recordingID = UUID()
                preview = PreviewTiming(engine: engines.selected)
                engines.setBusy(true)
            case .idle:
                dictation = nil
                engines.setBusy(false)
            default: break
            }
        }
    }

    /// `.finalizing` has no guaranteed exit. The work runs in a detached Task, and
    /// a cancellation or a swallowed error strands the state machine there — after
    /// which every hotkey press is ignored and voice input is dead until relaunch,
    /// with a spinning overlay as the only clue. Seen in the wild with an AI reply
    /// whose request ended without either completion branch running.
    ///
    /// Arming from `didSet` rather than at each assignment means every path into
    /// and out of `.finalizing` is covered, including whichever one caused that.
    private var finalizeWatchdog: Task<Void, Never>?
    private var finalizingSince: Date?
    private static let finalizeTimeout: TimeInterval = 90

    /// How long `.finalizing` must have been running before a hotkey press counts
    /// as "get me out of here" rather than a stray event.
    ///
    /// This gate is the whole difference between working and broken. A normal
    /// transcription passes through `.finalizing` for a second or two, and the
    /// hotkey emits several more events while it does. Treating those as cancel
    /// aborts every ordinary recording — which is exactly what a first attempt at
    /// this did.
    private static let stuckThreshold: TimeInterval = 6

    private let engines = SpeechEngines.shared
    private var dictation: DictationSession?
    private var serverStarted = false
    private let accessItem = NSMenuItem(title: "Enable Accessibility for Hotkeys & Paste…",
                                        action: #selector(openAccessibility), keyEquivalent: "")
    private let engineItem = NSMenuItem(title: "Speech Engine", action: nil, keyEquivalent: "")
    private var recordingID = UUID()
    private var preview = PreviewTiming(engine: .funasr)
    private var recordingStartTime: Date?

    // MARK: - AI Reply State
    private var aiReplyScreenshot: CGImage?
    private var aiSelectedAgent: AIAgent?
    private var aiReplySetupTask: Task<Void, Never>?
    private var isAIReplyMode = false

    // MARK: - Safety Timers (SAFE-01, SAFE-02)
    private var safetyTimer: DispatchSourceTimer?
    private var memoryMonitor: DispatchSourceTimer?

    /// Maximum recording duration in seconds (per D-02: hardcoded 5 minutes, not configurable)
    private let maxRecordingDuration: TimeInterval = 300.0

    /// Memory footprint threshold for auto-stop (1.5 GB absolute -- conservative default with ~700 MB headroom above typical 800 MB baseline)
    private let memoryThresholdBytes: UInt64 = 1_500_000_000

    /// Backward-compatible computed property for code that checks recording status
    private var isRecording: Bool {
        if case .recording = recordingState { return true }
        return false
    }
    private var pythonProcess: Process?
    private var statusMenuItem: NSMenuItem?
    private var restartMenuItem: NSMenuItem?
    private var recordMenuItem: NSMenuItem?
    private var copyLastMenuItem: NSMenuItem?
    private var retryLastMenuItem: NSMenuItem?
    private var blinkTimer: Timer?
    private var blinkState = false
    private var statusMenu: NSMenu?
    private var hideDockIconItem: NSMenuItem?
    private var historyWindow: NSWindow?
    private var updateMenuItem: NSMenuItem?
    private var updateMenuSeparator: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        print("=== ZhiYin applicationDidFinishLaunching START ===")
        // Ensure language default is "auto" for new installs
        if UserDefaults.standard.string(forKey: "recognitionLanguage") == nil {
            UserDefaults.standard.set("auto", forKey: "recognitionLanguage")
        }
        // Migrate legacy "funasr-asr" engine to "funasr" (v0.8.0)
        if UserDefaults.standard.string(forKey: "sttEngine") == "funasr-asr" {
            UserDefaults.standard.set("funasr", forKey: "sttEngine")
        }
        // Final Touch is now always on; remove the orphan UserDefaults key
        // so it doesn't linger across upgrades.
        UserDefaults.standard.removeObject(forKey: "finalTouchEnabled")
        setupMenuBar()
        print("=== Menu bar done ===")

        audioRecorder = AudioRecorder()
        print("=== AudioRecorder done ===")
        transcriber = SenseVoiceTranscriber()
        print("=== Transcriber done ===")
        textInjector = TextInjector()
        mediaController = MediaController()

        // Request Accessibility permission early (needed for global hotkey).
        // Microphone permission is requested naturally on first recording attempt.
        if !TextInjector.hasAccessibilityPermission() {
            TextInjector.requestAccessibilityPermission()
        }

        engines.onChange = { [weak self] in self?.activateEngine() }
        engines.onApplePrepared = { [weak self] in self?.showEngineStatus() }
        activateEngine()

        // Setup global hotkey (default: Right Control, customizable in Settings)
        hotkeyManager = HotkeyManager(
            onStart: { [weak self] in self?.startRecording() },
            onStop: { [weak self] in self?.stopRecordingAndTranscribe() }
        )
        hotkeyManager?.onCancelRecording = { [weak self] in self?.cancelRecording() }
        hotkeyManager?.onStartAIReply = { [weak self] in self?.startAIReplyRecording() }
        hotkeyManager?.onStopAIReply = { [weak self] in self?.stopAIReplyAndGenerate() }

        // A permission prompt can stay open for minutes. Refresh once when
        // access arrives, without resetting a held shortcut on a fixed timer.
        if !TextInjector.hasAccessibilityPermission() {
            refreshAfterAccessibilityGrant()
        }

        // Watch for hotkey changes from Settings
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self, let manager = self.hotkeyManager else { return }
                let saved = UserDefaults.standard.string(forKey: "selectedHotkey") ?? HotkeyOption.rightControl.rawValue
                let newOption = HotkeyOption(rawValue: saved) ?? .rightControl
                if manager.selectedHotkey != newOption {
                    manager.selectedHotkey = newOption
                }
                let savedAI = UserDefaults.standard.string(forKey: "selectedAIHotkey") ?? HotkeyOption.none.rawValue
                let newAIOption = HotkeyOption(rawValue: savedAI) ?? .none
                if manager.selectedAIHotkey != newAIOption {
                    manager.selectedAIHotkey = newAIOption
                }
            }
        }

        // Cmd+E hotkey for manual AI enhancement of clipboard
        enhanceHotkeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Cmd+E = keyCode 14
            if event.modifierFlags.contains(.command) && event.keyCode == 14 {
                self?.enhanceClipboard()
            }
        }

        // Bug #4: when a manual Settings check finds an update, refresh the status menu
        NotificationCenter.default.addObserver(
            forName: .zhiyinUpdateFound,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.addUpdateMenuItem()           // idempotent — safe to call repeatedly
                self?.showUpdateAlertIfNeeded()     // also show alert if not yet dismissed for this version
            }
        }

        // Check for updates (non-blocking). check() self-retries internally.
        Task {
            await UpdateChecker.shared.check()
            await MainActor.run {
                if UpdateChecker.shared.hasUpdate {
                    self.addUpdateMenuItem()
                    self.showUpdateAlertIfNeeded()
                }
            }
        }

        // Clean up old history recordings (>30 days)
        HistoryStore.shared.cleanupOldRecords()

        print("ZhiYin started")

        // Auto-open settings on first launch for easy access
        if !UserDefaults.standard.bool(forKey: "hideDockIcon") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.openSettings()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopBlinkTimer()
        stopPythonServer()
    }

    // MARK: - Menu Bar Icon (sized for status bar visibility)

    /// WeChat-style green for recording state
    private static let recordingColor = NSColor(red: 0.35, green: 0.78, blue: 0.48, alpha: 1.0)

    /// Creates a status-bar-sized SF Symbol so the icon is visible in the menu bar.
    private func statusBarImage(systemName: String, accessibilityDescription: String?) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        guard let img = NSImage(systemSymbolName: systemName, accessibilityDescription: accessibilityDescription),
              let sized = img.withSymbolConfiguration(config) else { return nil }
        sized.isTemplate = true
        return sized
    }

    /// Creates a tinted (non-template) SF Symbol for colored states like recording.
    private func tintedStatusBarImage(systemName: String, color: NSColor) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        guard let img = NSImage(systemSymbolName: systemName, accessibilityDescription: "ZhiYin"),
              let sized = img.withSymbolConfiguration(config) else { return nil }

        let tinted = NSImage(size: sized.size, flipped: false) { rect in
            color.set()
            sized.draw(in: rect)
            NSGraphicsContext.current?.cgContext.setBlendMode(.sourceIn)
            rect.fill()
            return true
        }
        tinted.isTemplate = false
        return tinted
    }

    private func startBlinkTimer() {
        // Show solid red mic icon during recording (no blinking)
        if let button = statusItem?.button,
           let img = tintedStatusBarImage(systemName: "mic.fill", color: Self.recordingColor) {
            button.image = img
        }
    }

    private func stopBlinkTimer() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        blinkState = false
        // Restore normal white template icon
        if let button = statusItem?.button,
           let img = statusBarImage(systemName: "mic.fill", accessibilityDescription: "ZhiYin") {
            button.image = img
        }
    }

    private func activateEngine() {
        engines.prepareApple()
        if engines.selected == .apple {
            restartMenuItem?.isHidden = true
            showEngineStatus()
        } else if !serverStarted {
            serverStarted = true
            startPythonServer()
            waitForServer()
        } else {
            restartMenuItem?.isHidden = engines.serverReady
            showEngineStatus()
        }
    }

    private func showEngineStatus() {
        guard case .idle = recordingState else { return }
        let needsLanguage = engines.selected == .apple && !engines.preparing && !engines.appleReady
        updateStatus(engines.status, icon: engines.ready ? "mic.fill" : (needsLanguage ? "arrow.down.circle" : "hourglass"))
    }

    private func canStartRecording() -> Bool {
        guard engines.ready && !engines.busy else {
            RecordingOverlayController.shared.showToast(
                message: engines.busy ? "Transcription in progress" : engines.status, isError: true)
            return false
        }
        return true
    }

    private func updateServerStatus(_ text: String, icon: String) {
        guard engines.selected != .apple, case .idle = recordingState else { return }
        updateStatus(text, icon: icon)
    }

    // MARK: - Server Health Polling

    private func waitForServer() {
        updateStatus("Loading model...", icon: "hourglass")

        Task {
            var attempts = 0
            let maxAttempts = 120  // 2 minutes max wait
            while attempts < maxAttempts {
                if let transcriber = transcriber, await transcriber.isServerReady() {
                    await MainActor.run {
                        self.engines.serverReady = true
                        self.updateServerStatus("Ready", icon: "mic.fill")
                        Task { await ModelManager.shared.fetchModels() }
                        self.restartMenuItem?.isHidden = true
                        print("STT server ready")
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                attempts += 1
            }
            await MainActor.run {
                guard self.engines.selected != .apple else { return }
                self.updateStatus("Server timeout", icon: "exclamationmark.triangle")
                self.restartMenuItem?.isHidden = false
                print("STT server failed to become ready after \(maxAttempts)s")
            }
        }
    }

    private func updateStatus(_ text: String, icon: String) {
        statusMenuItem?.title = "ZhiYin — \(text)"
        if let button = statusItem?.button, let img = statusBarImage(systemName: icon, accessibilityDescription: "ZhiYin") {
            button.image = img
        }
    }

    /// Show a brief status then revert to Ready after delay
    private func flashStatus(_ text: String, icon: String, duration: TimeInterval = 2.0) {
        updateStatus(text, icon: icon)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            self?.showEngineStatus()
        }
    }

    // MARK: - Python Server Management

    nonisolated private static let zhiyinHome = NSString(string: "~/.zhiyin").expandingTildeInPath
    nonisolated private static let venvPath = "\(zhiyinHome)/venv"
    // Keep in sync with scripts/install.sh. silero-vad and opencc are imported directly
    // by stt_server.py and are not pulled in transitively by anything else here.
    nonisolated private static let pipDeps = "fastapi uvicorn soundfile numpy mlx-audio==0.2.10 huggingface-hub opencc-python-reimplemented silero-vad torchvision mlx-whisper==0.4.3"

    /// Bundled Python runtime inside the .app bundle (for release builds)
    private static var bundledPython: String? {
        let path = Bundle.main.bundlePath + "/Contents/Resources/python-runtime/bin/python3"
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// Bundled site-packages inside the .app bundle
    private static var bundledPackages: String? {
        let path = Bundle.main.bundlePath + "/Contents/Resources/python-packages"
        return FileManager.default.isReadableFile(atPath: path) ? path : nil
    }

    /// Bundled FunASR model inside the .app bundle
    private static var bundledModel: String? {
        let path = Bundle.main.bundlePath + "/Contents/Resources/funasr-model"
        return FileManager.default.isReadableFile(atPath: path) ? path : nil
    }

    /// Whether this is a self-contained release build with bundled Python
    private static var isBundledBuild: Bool {
        bundledPython != nil && bundledPackages != nil
    }

    /// Resolve the Python interpreter to use
    private static var pythonPath: String {
        if let bundled = bundledPython { return bundled }
        return "\(venvPath)/bin/python"
    }

    private func startPythonServer() {
        guard let script = findServerScript() else {
            print("stt_server.py not found")
            updateStatus("Server script missing", icon: "exclamationmark.triangle")
            return
        }

        if Self.isBundledBuild {
            // Release build: bundled Python + packages, launch directly
            print("Using bundled Python runtime")
            launchServer(script: script)
        } else if !FileManager.default.fileExists(atPath: Self.pythonPath) {
            // Dev build: set up venv if needed
            updateStatus("Setting up Python env...", icon: "arrow.down.circle")
            setupVenv(script: script) { [weak self] success in
                if success {
                    DispatchQueue.main.async { self?.launchServer(script: script) }
                } else {
                    DispatchQueue.main.async {
                        self?.updateServerStatus("Setup failed", icon: "exclamationmark.triangle")
                    }
                }
            }
        } else {
            launchServer(script: script)
        }
    }

    private func setupVenv(script: String, completion: @escaping @Sendable (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            let home = Self.zhiyinHome

            // Create ~/.zhiyin/ if needed
            if !fm.fileExists(atPath: home) {
                try? fm.createDirectory(atPath: home, withIntermediateDirectories: true)
            }

            // A dangling symlink at venvPath makes `python3 -m venv` abort with EEXIST
            // while `ls` reports nothing there. Clear it first.
            if !fm.fileExists(atPath: Self.venvPath),
               (try? fm.destinationOfSymbolicLink(atPath: Self.venvPath)) != nil {
                print("Removing dangling venv symlink at \(Self.venvPath)")
                try? fm.removeItem(atPath: Self.venvPath)
            }

            // Create venv
            let createVenv = Process()
            createVenv.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            createVenv.arguments = ["-m", "venv", Self.venvPath]
            do {
                try createVenv.run()
                createVenv.waitUntilExit()
                guard createVenv.terminationStatus == 0 else {
                    print("Failed to create venv")
                    completion(false)
                    return
                }
            } catch {
                print("Failed to create venv: \(error)")
                completion(false)
                return
            }

            // Install dependencies
            DispatchQueue.main.async { [weak self] in
                self?.updateServerStatus("Installing dependencies...", icon: "arrow.down.circle")
            }

            let pip = Process()
            pip.executableURL = URL(fileURLWithPath: Self.venvPath + "/bin/pip")
            pip.arguments = ["install"] + Self.pipDeps.split(separator: " ").map(String.init)
            let pipPipe = Pipe()
            pip.standardOutput = pipPipe
            pip.standardError = pipPipe

            pipPipe.fileHandleForReading.readabilityHandler = { handle in
                if let line = String(data: handle.availableData, encoding: .utf8), !line.isEmpty {
                    print("[pip] \(line)", terminator: "")
                }
            }

            do {
                try pip.run()
                pip.waitUntilExit()
                guard pip.terminationStatus == 0 else {
                    print("pip install failed")
                    completion(false)
                    return
                }
                print("Python dependencies installed successfully")
                Self.patchFunasrModule(script: script)
                completion(true)
            } catch {
                print("Failed to install dependencies: \(error)")
                completion(false)
            }
        }
    }

    /// The mlx-audio 0.2.10 wheel ships without stt/models/funasr, so a freshly created
    /// venv cannot import the STT engine. Restore it from python/vendor/funasr/, the same
    /// copy scripts/install.sh and scripts/make-dmg.sh use.
    nonisolated private static func patchFunasrModule(script: String) {
        let fm = FileManager.default
        let vendor = (script as NSString).deletingLastPathComponent + "/vendor/funasr"
        guard fm.fileExists(atPath: vendor) else {
            print("funasr patch: vendored copy not found at \(vendor)")
            return
        }

        let locate = Process()
        locate.executableURL = URL(fileURLWithPath: "\(venvPath)/bin/python")
        locate.arguments = ["-c", "import os, mlx_audio; print(os.path.dirname(mlx_audio.__file__))"]
        let pipe = Pipe()
        locate.standardOutput = pipe
        guard (try? locate.run()) != nil else {
            print("funasr patch: could not run venv python")
            return
        }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        locate.waitUntilExit()
        guard locate.terminationStatus == 0, !out.isEmpty else {
            print("funasr patch: could not locate mlx_audio")
            return
        }

        let dst = "\(out)/stt/models/funasr"
        guard !fm.fileExists(atPath: "\(dst)/funasr.py") else { return }
        do {
            try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent,
                                   withIntermediateDirectories: true)
            try fm.copyItem(atPath: vendor, toPath: dst)
            print("funasr patch: restored into \(dst)")
        } catch {
            print("funasr patch failed: \(error)")
        }
    }

    private func launchServer(script: String) {
        DispatchQueue.main.async { [weak self] in
            self?.updateServerStatus("Starting server...", icon: "hourglass")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.pythonPath)
        process.arguments = [script]

        // Build environment: inherit system env, add bundled paths if available
        var env = ProcessInfo.processInfo.environment
        if let pkgs = Self.bundledPackages {
            // Keep the signed bundle immutable and use its tested dependencies.
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            env["PYTHONNOUSERSITE"] = "1"
            // Prepend bundled packages to PYTHONPATH so they take priority
            let existing = env["PYTHONPATH"] ?? ""
            env["PYTHONPATH"] = existing.isEmpty ? pkgs : "\(pkgs):\(existing)"
        }
        if let model = Self.bundledModel {
            // Tell stt_server.py where to find the pre-bundled model
            env["ZHIYIN_MODEL_PATH"] = model
        }
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            // Empty data = EOF, stop monitoring to avoid busy-loop
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let line = String(data: data, encoding: .utf8), !line.isEmpty else { return }
            print("[STT Server] \(line)", terminator: "")
            self?.parseServerOutput(line)
        }

        do {
            try process.run()
            pythonProcess = process
            print("Python STT server started (PID: \(process.processIdentifier))")
        } catch {
            print("Failed to start Python server: \(error)")
            DispatchQueue.main.async { [weak self] in
                self?.updateServerStatus("Server launch failed", icon: "exclamationmark.triangle")
            }
        }
    }

    nonisolated private func parseServerOutput(_ output: String) {
        // Parse huggingface-hub download progress: "Downloading model.safetensors:  45%|..."
        // or custom progress lines from stt_server.py
        if output.contains("Downloading") {
            // Extract percentage if present
            if let range = output.range(of: #"(\d+)%"#, options: .regularExpression) {
                let pct = output[range].dropLast() // remove %
                DispatchQueue.main.async { [weak self] in
                    self?.updateServerStatus("Downloading model... \(pct)%", icon: "arrow.down.circle")
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.updateServerStatus("Downloading model...", icon: "arrow.down.circle")
                }
            }
        } else if output.contains("Loading model") || output.contains("loading model") {
            DispatchQueue.main.async { [weak self] in
                self?.updateServerStatus("Loading model...", icon: "hourglass")
            }
        } else if output.contains("model ready") || output.contains("Model ready") {
            DispatchQueue.main.async { [weak self] in
                self?.engines.serverReady = true
                self?.updateServerStatus("Ready", icon: "mic.fill")
            }
        }
    }

    private func findServerScript() -> String? {
        let candidates = [
            // Release build: bundled inside .app/Contents/Resources/
            Bundle.main.bundlePath + "/Contents/Resources/python/stt_server.py",
            // Dev build: relative to .app bundle
            Bundle.main.bundlePath + "/../python/stt_server.py",
            // Fallback: hardcoded dev path
            NSString(string: "~/3_coding/zhiyin/python/stt_server.py").expandingTildeInPath,
        ]
        for path in candidates {
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }
        return nil
    }

    private func stopPythonServer() {
        guard let process = pythonProcess, process.isRunning else { return }
        process.terminate()
        process.waitUntilExit()
        pythonProcess = nil
        print("Python STT server stopped")
    }

    @objc private func restartServer() {
        stopPythonServer()
        engines.serverReady = false
        startPythonServer()
        waitForServer()
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button, let img = statusBarImage(systemName: "mic.fill", accessibilityDescription: "ZhiYin") {
            button.image = img
        }

        let menu = NSMenu()
        menu.autoenablesItems = false

        statusMenuItem = NSMenuItem(title: "ZhiYin — Starting...", action: nil, keyEquivalent: "")
        statusMenuItem?.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)
        menu.addItem(statusMenuItem!)
        accessItem.target = self
        accessItem.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        menu.addItem(accessItem)
        if SpeechEngine.supportsApple {
            engineItem.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
            menu.addItem(engineItem)
        }

        menu.addItem(NSMenuItem.separator())

        let restart = NSMenuItem(title: "Restart Server", action: #selector(restartServer), keyEquivalent: "r")
        restart.target = self
        restart.isHidden = true
        restartMenuItem = restart
        menu.addItem(restart)

        let record = NSMenuItem(title: "Start Recording", action: #selector(toggleRecording), keyEquivalent: "")
        record.target = self
        record.isEnabled = true
        record.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
        recordMenuItem = record
        menu.addItem(record)

        menu.addItem(NSMenuItem.separator())

        let retryLast = NSMenuItem(title: "Retry Last Transcription", action: #selector(retryLastTranscription), keyEquivalent: "")
        retryLast.target = self
        retryLast.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        retryLastMenuItem = retryLast
        menu.addItem(retryLast)

        let copyLast = NSMenuItem(title: "Copy Last Transcription", action: #selector(copyLastTranscription), keyEquivalent: "c")
        copyLast.target = self
        copyLast.keyEquivalentModifierMask = [.command, .shift]
        copyLast.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copyLastMenuItem = copyLast
        menu.addItem(copyLast)

        let historyItem = NSMenuItem(title: "History...", action: #selector(openHistory), keyEquivalent: "h")
        historyItem.target = self
        historyItem.isEnabled = true
        historyItem.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
        menu.addItem(historyItem)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        settingsItem.isEnabled = true
        settingsItem.image = NSImage(systemSymbolName: "gear", accessibilityDescription: nil)
        menu.addItem(settingsItem)

        let checkUpdatesItem = NSMenuItem(title: "Check for Updates...", action: #selector(checkForUpdatesManually), keyEquivalent: "")
        checkUpdatesItem.target = self
        checkUpdatesItem.isEnabled = true
        checkUpdatesItem.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
        menu.addItem(checkUpdatesItem)

        let permissionsItem = NSMenuItem(title: "Accessibility Permissions...", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        permissionsItem.target = self
        permissionsItem.isEnabled = true
        permissionsItem.image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: nil)
        menu.addItem(permissionsItem)

        let hideDock = NSMenuItem(title: "Hide Dock Icon", action: #selector(toggleHideDockIcon), keyEquivalent: "")
        hideDock.target = self
        hideDock.isEnabled = true
        hideDock.image = NSImage(systemSymbolName: "dock.arrow.down.rectangle", accessibilityDescription: nil)
        hideDock.state = UserDefaults.standard.bool(forKey: "hideDockIcon") ? .on : .off
        hideDockIconItem = hideDock
        menu.addItem(hideDock)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit ZhiYin", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        quitItem.isEnabled = true
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        menu.addItem(quitItem)

        statusMenu = menu
        menu.delegate = self
        statusItem?.menu = menu
    }

    // MARK: - NSMenuDelegate

    @objc private func chooseEngine(_ sender: NSMenuItem) {
        guard let engine = sender.representedObject as? SpeechEngine else { return }
        engines.select(engine)
    }

    private func refreshAfterAccessibilityGrant() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            if TextInjector.hasAccessibilityPermission(), !self.isRecording {
                self.hotkeyManager?.refreshEventTap()
            } else {
                self.refreshAfterAccessibilityGrant()
            }
        }
    }

    @objc private func openAccessibility() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        accessItem.isHidden = TextInjector.hasAccessibilityPermission()
        if SpeechEngine.supportsApple {
            let choices = NSMenu()
            for engine in [engines.localEngine, .apple] {
                let item = NSMenuItem(title: engine.name, action: #selector(chooseEngine), keyEquivalent: "")
                item.target = self
                item.representedObject = engine
                item.state = engine == engines.selected ? .on : .off
                choices.addItem(item)
            }
            if engines.busy {
                choices.addItem(.separator())
                choices.addItem(withTitle: "Applies to the next recording", action: nil, keyEquivalent: "")
            }
            engineItem.title = "Speech Engine · \(engines.selected.name)"
            engineItem.submenu = choices
        }
        recordMenuItem?.title = isRecording ? "Stop Recording" : "Start Recording"
        recordMenuItem?.isEnabled = (isRecording && !isAIReplyMode) || (engines.ready && !engines.busy)
        // Refresh enablement for "last transcription" actions each time the
        // menu opens — the underlying history is stored externally.
        copyLastMenuItem?.isEnabled = LastTranscriptionService.hasAny
        retryLastMenuItem?.isEnabled = LastTranscriptionService.canRetry && engines.ready && !engines.busy
    }

    // MARK: - Last Transcription Actions

    @MainActor
    @objc func copyLastTranscription() {
        if LastTranscriptionService.copyLast() {
            RecordingOverlayController.shared.showToast(message: "Copied last transcription", isError: false)
        } else {
            RecordingOverlayController.shared.showToast(message: "No transcription to copy", isError: true)
        }
    }

    @MainActor
    @objc func retryLastTranscription() {
        guard canStartRecording() else { return }
        RecordingOverlayController.shared.showToast(message: "Retrying...", isError: false, duration: 30)
        Task { @MainActor in
            if let newText = await LastTranscriptionService.retryLast() {
                let preview = newText.count > 40 ? String(newText.prefix(37)) + "..." : newText
                RecordingOverlayController.shared.showToast(message: "Retried: \(preview)", isError: false)
            } else {
                RecordingOverlayController.shared.showToast(message: "Retry failed", isError: true)
            }
        }
    }

    // MARK: - Recording

    @objc func toggleRecording() {
        if case .recording = recordingState {
            stopRecordingAndTranscribe()
            recordMenuItem?.title = "Start Recording"
            hotkeyManager?.notifyRecordingStopped()
        } else {
            startRecording()
            recordMenuItem?.title = "Stop Recording"
            // The start can be refused (engine not ready, still finalizing).
            if isRecording { hotkeyManager?.notifyRecordingStarted() }
        }
    }

    private func armFinalizeWatchdog() {
        finalizeWatchdog?.cancel()
        finalizeWatchdog = nil
        guard case .finalizing = recordingState else {
            finalizingSince = nil
            return
        }
        finalizingSince = Date()
        finalizeWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.finalizeTimeout * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard case .finalizing = self.recordingState else { return }
            print("RecordingState: finalizing exceeded \(Int(Self.finalizeTimeout))s — forcing idle")
            self.forceIdle(status: "\u{2717} Timed out", icon: "exclamationmark.triangle")
        }
    }

    /// Abandon a finalize that is never going to finish and make the app usable again.
    private func forceIdle(status: String, icon: String) {
        finalizeWatchdog?.cancel()
        finalizeWatchdog = nil
        finalizingSince = nil
        aiReplySetupTask?.cancel()
        aiReplySetupTask = nil

        isAIReplyMode = false
        aiReplyScreenshot = nil
        aiSelectedAgent = nil

        RecordingOverlayController.shared.dismiss()
        flashStatus(status, icon: icon)
        recordingID = UUID()
        cancelRecognition()
        recordingState = .idle
    }

    /// True when this press was consumed as an escape from a stuck finalize.
    /// Returns false during a normal finalize, so ordinary recordings are untouched.
    private func escapedStuckFinalize() -> Bool {
        guard case .finalizing = recordingState else { return false }
        let elapsed = finalizingSince.map { Date().timeIntervalSince($0) } ?? 0
        guard elapsed >= Self.stuckThreshold else { return false }
        print("RecordingState: hotkey after \(Int(elapsed))s of finalizing — cancelling")
        forceIdle(status: "\u{2717} Cancelled", icon: "xmark.circle")
        return true
    }

    private func startRecording() {
        guard case .idle = recordingState else {
            if escapedStuckFinalize() { return }
            print("RecordingState: ignoring start request, current state: \(recordingState)")
            return
        }

        guard canStartRecording() else { return }

        print("RecordingState: idle -> recording")
        recordingState = .recording
        recordingStartTime = Date()
        mediaController?.pauseIfPlaying()
        updateStatus("Recording...", icon: "mic.badge.plus")
        startBlinkTimer()
        RecordingOverlayController.shared.show(engine: preview.engine)
        audioRecorder?.startRecording()
        startStreamingTranscription()
        startSafetyTimer()
        startMemoryMonitor()
        if let footprint = Self.currentMemoryFootprint() {
            print("Recording started. Memory footprint: \(footprint / 1_000_000)MB")
        } else {
            print("Recording started")
        }
    }

    private func cancelRecording() {
        requestStop(reason: .userCancel)
    }

    private func stopRecordingAndTranscribe() {
        requestStop(reason: .userRelease)
    }

    // MARK: - AI Reply Flow

    private func startAIReplyRecording() {
        guard case .idle = recordingState else {
            if escapedStuckFinalize() { return }
            print("AI Reply: ignoring start, current state: \(recordingState)")
            return
        }
        guard canStartRecording() else { return }
        guard ContextualReplyManager.shared.isEnabled else {
            // Pressing the hotkey and getting nothing at all — no indicator, no
            // overlay, no sound — is indistinguishable from a broken hotkey, and
            // that is exactly how it gets reported. Say which it is.
            print("AI Reply is disabled")
            flashStatus("AI Reply is off", icon: "sparkles.slash")
            RecordingOverlayController.shared.showToast(
                message: "AI Reply is off — enable it in Settings \u{2192} AI Agent",
                isError: true,
                duration: 3.0
            )
            return
        }
        // Screen Recording permission gate. Only relevant when the selected
        // model supports vision — text-only models don't need a screenshot.
        // macOS's own "allow screen recording" prompt jumps to the generic
        // Privacy & Security pane; our alert deep-links to the Screen
        // Recording pane directly so the user doesn't have to hunt.
        if ContextualReplyManager.shared.currentModelSupportsVision,
           !CGPreflightScreenCaptureAccess() {
            showScreenRecordingPermissionAlert()
            return
        }

        print("AI Reply: starting")
        isAIReplyMode = true

        // Set recording state and show overlay SYNCHRONOUSLY so that stop signals
        // arriving from key release always find recordingState == .recording.
        // The screenshot capture happens in background — it just needs to finish
        // before stopAIReplyAndGenerate sends audio to the LLM.
        recordingState = .recording
        recordingStartTime = Date()
        mediaController?.pauseIfPlaying()
        updateStatus("AI Reply...", icon: "sparkles")
        startBlinkTimer()
        RecordingOverlayController.shared.showAIRecording(engine: preview.engine)
        audioRecorder?.startRecording()
        startStreamingTranscription()
        startSafetyTimer()
        startMemoryMonitor()

        // Capture screenshot (only if model supports vision) and select agent in background
        let needsVision = ContextualReplyManager.shared.currentModelSupportsVision
        aiReplySetupTask = Task { @MainActor in
            if needsVision {
                do {
                    self.aiReplyScreenshot = try await ScreenshotCapture.shared.captureFullScreen()
                    print("AI Reply: screenshot captured")
                } catch {
                    print("AI Reply: screenshot failed: \(error.localizedDescription)")
                    self.aiReplyScreenshot = nil
                }
            } else {
                print("AI Reply: skipping screenshot (model does not support vision)")
                self.aiReplyScreenshot = nil
            }
            // Select agent via 3-layer routing (bundleId → window title → LLM classification)
            let agent = await AgentRouter.shared.selectAgent(screenshot: self.aiReplyScreenshot)
            self.aiSelectedAgent = agent
            print("AI Reply: selected agent '\(agent.name)'")
        }
    }

    private func stopAIReplyAndGenerate() {
        guard case .recording = recordingState, isAIReplyMode else {
            if escapedStuckFinalize() { return }
            print("AI Reply: ignoring stop, state=\(recordingState) aiMode=\(isAIReplyMode)")
            return
        }
        print("AI Reply: stopping, will generate")
        recordingState = .stopping(reason: .userRelease)
        performAIReplyStop()
    }

    private func performAIReplyStop() {
        let trace = LatencyTrace(mode: "ai_reply", preview: preview)
        cancelSafetyTimer()
        cancelMemoryMonitor()
        stopBlinkTimer()
        stopStreamingTranscription()
        mediaController?.resumeIfWasPlaying()

        // Check too-short recording
        if audioRecorder?.wasRecordingTooShort == true {
            _ = audioRecorder?.stopRecording()
            audioRecorder?.cleanup()
            cancelRecognition()
            updateStatus("Ready", icon: "mic.fill")
            RecordingOverlayController.shared.dismiss()
            recordingState = .idle
            isAIReplyMode = false
            aiReplyScreenshot = nil
            aiSelectedAgent = nil
            aiReplySetupTask = nil
            trace.finish("too_short")
            return
        }

        recordingState = .finalizing
        updateStatus("AI: Transcribing...", icon: "ellipsis.circle")
        RecordingOverlayController.shared.showAIGenerating()

        let audioURL = audioRecorder?.stopRecording()
        trace.mark("capture_stop")

        let id = recordingID
        Task {
            guard id == recordingID else { return }
            let intentText = await recognize(audioURL, trace: trace)
            guard id == recordingID else { return }
            guard let intent = intentText, !intent.isEmpty else {
                print("AI Reply: no speech detected, dismissing silently")
                await MainActor.run {
                    RecordingOverlayController.shared.dismiss()
                    self.updateStatus("Ready", icon: "mic.fill")
                    self.recordingState = .idle
                    self.isAIReplyMode = false
                    self.aiReplyScreenshot = nil
                    self.aiSelectedAgent = nil
                }
                audioRecorder?.cleanup()
                trace.finish("empty_or_failed")
                return
            }

            // Wait for screenshot + agent selection to finish (may still be running if user was very fast)
            await self.aiReplySetupTask?.value
            guard id == recordingID else { return }
            trace.mark("agent_setup_wait")

            // Generate LLM reply
            await MainActor.run {
                RecordingOverlayController.shared.showAIGenerating()
                self.updateStatus("AI: Generating...", icon: "sparkles")
            }

            let screenshot = self.aiReplyScreenshot  // nil when model doesn't support vision
            let agent = self.aiSelectedAgent
            do {
                let reply = try await ContextualReplyManager.shared.generateReply(
                    screenshot: screenshot, intent: intent, agent: agent
                )
                print("AI Reply: generated reply (\(reply.count) chars) using agent '\(agent?.name ?? "legacy")'")

                guard id == recordingID else { return }
                trace.mark("ai_generation")

                // Save user's voice intent to history for debugging
                let duration = self.recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0
                await MainActor.run {
                    HistoryStore.shared.saveAIReply(
                        intent: intent,
                        agentName: agent?.name ?? "Assistant",
                        duration: duration, tempAudioURL: audioURL
                    )
                }

                trace.mark("history_save")
                await MainActor.run {
                    let injected = self.textInjector?.injectText(reply, onPastePosted: {
                        trace.mark("paste_event")
                        trace.finish("ok")
                    }) ?? false
                    if !injected { trace.finish("paste_unavailable") }
                    if injected {
                        self.flashStatus("AI: Done", icon: "checkmark.circle")
                    } else {
                        self.flashStatus("AI: No Permission", icon: "exclamationmark.triangle")
                    }
                    RecordingOverlayController.shared.dismiss()
                    self.recordingState = .idle
                    self.isAIReplyMode = false
                    self.aiReplyScreenshot = nil
                    self.aiSelectedAgent = nil
                }
            } catch {
                guard id == recordingID else { return }
                let errorMsg: String
                if let aiError = error as? AIReplyError {
                    errorMsg = aiError.localizedDescription
                } else {
                    errorMsg = error.localizedDescription
                }
                print("AI Reply: generation failed: \(errorMsg)")
                trace.finish("ai_failed")

                await MainActor.run {
                    RecordingOverlayController.shared.showAIError(message: errorMsg)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                        RecordingOverlayController.shared.dismiss()
                    }
                    self.flashStatus("AI: Failed", icon: "xmark.circle")
                    self.recordingState = .idle
                    self.isAIReplyMode = false
                    self.aiReplyScreenshot = nil
                    self.aiSelectedAgent = nil
                }
            }

            audioRecorder?.cleanup()
        }
    }

    /// Single entry point for all stop triggers. Only the first caller
    /// that sees .recording transitions to .stopping; subsequent callers no-op.
    /// Routes to AI Reply stop path when isAIReplyMode is active.
    private func requestStop(reason: StopReason) {
        guard case .recording = recordingState else {
            if case .userRelease = reason, escapedStuckFinalize() { return }
            print("RecordingState: ignoring stop request (\(reason)), current state: \(recordingState)")
            return
        }
        print("RecordingState: \(recordingState) -> stopping(\(reason))")
        recordingState = .stopping(reason: reason)
        // No hotkey press caused this stop, so HotkeyManager must be told.
        if reason.isForceStop { hotkeyManager?.notifyRecordingStopped() }
        // Cancel is the same for both modes — stop everything, don't generate
        if case .userCancel = reason {
            performStop(reason: reason)
            return
        }
        if isAIReplyMode {
            performAIReplyStop()
        } else {
            performStop(reason: reason)
        }
    }

    /// Executes the actual stop sequence after state has transitioned to .stopping.
    private func performStop(reason: StopReason) {
        let trace = LatencyTrace(mode: "stt", preview: preview)
        // Cancel safety timers immediately for ALL stop reasons
        cancelSafetyTimer()
        cancelMemoryMonitor()

        // Play appropriate sound for forced stops (per D-05)
        if reason.isForceStop {
            AudioServicesPlaySystemSound(1115)
        }

        stopBlinkTimer()
        stopStreamingTranscription()
        mediaController?.resumeIfWasPlaying()

        // Handle cancel case
        if case .userCancel = reason {
            _ = audioRecorder?.stopRecording()
            audioRecorder?.cleanup()
            cancelRecognition()
            updateStatus("Ready", icon: "mic.fill")
            RecordingOverlayController.shared.dismiss()
            recordingState = .idle
            isAIReplyMode = false
            aiReplyScreenshot = nil
            aiSelectedAgent = nil
            aiReplySetupTask?.cancel()
            aiReplySetupTask = nil
            print("RecordingState: stopping(userCancel) -> idle")
            print("Recording cancelled")
            trace.finish("cancelled")
            return
        }

        // Check if recording was too short (only for user release)
        if case .userRelease = reason, audioRecorder?.wasRecordingTooShort == true {
            _ = audioRecorder?.stopRecording()
            audioRecorder?.cleanup()
            cancelRecognition()
            updateStatus("Ready", icon: "mic.fill")
            RecordingOverlayController.shared.dismiss()
            recordingState = .idle
            isAIReplyMode = false
            aiReplyScreenshot = nil
            aiSelectedAgent = nil
            print("RecordingState: stopping(userRelease) -> idle (too short)")
            print("Recording too short, ignored")
            trace.finish("too_short")
            return
        }

        // Transition to finalizing
        print("RecordingState: stopping(\(reason)) -> finalizing")
        recordingState = .finalizing

        updateStatus("Transcribing...", icon: "ellipsis.circle")

        // Per D-06: show force-stop message in overlay, or show transcribing
        if reason.isForceStop {
            RecordingOverlayController.shared.showForceStopped(message: reason.overlayMessage)
        } else {
            RecordingOverlayController.shared.showTranscribing()
        }

        // Closing the WAV captures the complete tail, including unsent samples.
        let audioURL = audioRecorder?.stopRecording()
        trace.mark("capture_stop")
        let duration = self.recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0

        print("Recording stopped (\(reason)), finalizing transcription...")

        let id = recordingID
        Task {
            guard id == recordingID else { return }
            let text = await recognize(audioURL, trace: trace)
            guard id == recordingID else { return }
            if let text = text, !text.isEmpty {
                var processed = await self.processText(text)
                guard id == recordingID else { return }
                trace.mark("postprocess")

                // Save to history (before upgrade notices corrupt the text)
                await MainActor.run {
                    HistoryStore.shared.save(text: text, duration: duration, tempAudioURL: audioURL)
                }

                trace.mark("history_save")

                // Track usage and wrap text with upgrade notice if over limit.
                // Inert while UsageTracker.monetizationEnabled is false — ZhiYin is
                // free and unlimited, so nothing here runs.
                if UsageTracker.monetizationEnabled {
                    let isPro = UserDefaults.standard.bool(forKey: "isPro")
                    if !isPro {
                        let withinLimit = UsageTracker.shared.record()
                        if !withinLimit {
                            processed = Self.insertUpgradeNotices(processed)
                        }
                    }
                }

                let finalText = processed
                await MainActor.run {
                    // Paste FIRST while target app still has focus, then dismiss overlay
                    let injected = textInjector?.injectText(finalText, onPastePosted: {
                        trace.mark("paste_event")
                        trace.finish("ok")
                    }) ?? false
                    if !injected { trace.finish("paste_unavailable") }
                    if injected {
                        flashStatus("\u{2713} Done", icon: "checkmark.circle")
                    } else {
                        flashStatus("\u{2717} No Permission", icon: "exclamationmark.triangle")
                    }
                    RecordingOverlayController.shared.dismiss()
                    self.recordingState = .idle
                    self.isAIReplyMode = false
                    self.aiReplyScreenshot = nil
                    print("RecordingState: finalizing -> idle")
                }
            } else {
                // A muted input device is indistinguishable from a failed
                // transcription here — both end with empty text — so say which it
                // was. Otherwise the app looks broken and the microphone's mute
                // switch is the last thing anyone thinks to check.
                trace.finish("empty_or_failed")
                let wasSilent = self.audioRecorder?.capturedOnlySilence ?? false
                await MainActor.run {
                    if wasSilent {
                        print("AudioRecorder: captured pure silence — input device is muted or dead")
                        flashStatus("\u{2717} No sound from mic", icon: "mic.slash")
                        RecordingOverlayController.shared.showToast(
                            message: "No sound from the microphone — is it muted?",
                            isError: true,
                            duration: 3.0
                        )
                    } else {
                        flashStatus("\u{2717} Failed", icon: "xmark.circle")
                        RecordingOverlayController.shared.dismiss()
                    }
                    self.recordingState = .idle
                    self.isAIReplyMode = false
                    self.aiReplyScreenshot = nil
                    self.aiSelectedAgent = nil
                    print("RecordingState: finalizing -> idle")
                }
            }

            audioRecorder?.cleanup()
        }
    }

    // MARK: - Safety Timer & Memory Monitor (SAFE-01, SAFE-02)

    /// Start a one-shot timer that auto-stops recording after maxRecordingDuration.
    /// Uses DispatchSource (not NSTimer) because GCD timers are RunLoop-mode-independent.
    private func startSafetyTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + maxRecordingDuration)
        timer.setEventHandler { [weak self] in
            print("SafetyTimer: max recording duration reached (\(self?.maxRecordingDuration ?? 0)s)")
            self?.requestStop(reason: .timeLimit)
        }
        timer.resume()
        safetyTimer = timer
    }

    private func cancelSafetyTimer() {
        safetyTimer?.cancel()
        safetyTimer = nil
    }

    /// Start periodic memory monitoring. Fires every 5 seconds on a utility queue.
    /// If phys_footprint exceeds threshold, dispatches stop to main thread.
    private func startMemoryMonitor() {
        let threshold = memoryThresholdBytes
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 5.0, repeating: 5.0, leeway: .seconds(1))
        timer.setEventHandler { @Sendable [weak self] in
            guard let self = self else { return }
            guard let footprint = Self.currentMemoryFootprint() else { return }
            if footprint > threshold {
                let footprintMB = footprint / 1_000_000
                let thresholdMB = self.memoryThresholdBytes / 1_000_000
                print("MemoryMonitor: footprint \(footprintMB)MB exceeds threshold \(thresholdMB)MB")
                DispatchQueue.main.async {
                    self.requestStop(reason: .memoryPressure)
                }
            }
        }
        timer.resume()
        memoryMonitor = timer
    }

    private func cancelMemoryMonitor() {
        memoryMonitor?.cancel()
        memoryMonitor = nil
    }

    /// Read current process physical memory footprint via Mach API.
    /// Returns bytes. Matches Activity Monitor "Memory" column.
    nonisolated static func currentMemoryFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { machPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), machPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.phys_footprint)
    }

    // MARK: - Streaming with VAD (sentence-boundary triggered transcription)

    private var chunkTimer: Timer?
    private var lastChunkTask: Task<Void, Never>?
    private var streamingStartTask: Task<Void, Never>?
    private var streamingGeneration = UUID()

    private func cancelRecognition() {
        if let dictation {
            dictation.cancel()
        } else {
            Task { await transcriber?.cancelSession() }
        }
    }

    private func recognize(_ url: URL?, trace: LatencyTrace) async -> String? {
        guard let url else { cancelRecognition(); return nil }
        do {
            if let dictation {
                // AUHAL has stopped. Drain even the sub-200 ms tail exactly once.
                if let tail = audioRecorder?.drainNewSamples() { dictation.append(tail) }
                let result = try await dictation.finish()
                trace.mark("apple_dictation")
                return SpeechEngines.formatApple(result)
            }
            return try await transcriber?.transcribe(audioURL: url, replacingSession: true, trace: trace)
        } catch {
            print("Final transcription failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func publishPreview(_ text: String) {
        guard !text.isEmpty, isRecording else { return }
        preview.receivedText()
        RecordingOverlayController.shared.updateText(text)
    }

    private func startChunkTimer() {
        let timer = Timer(timeInterval: preview.engine.previewInterval, target: self,
                          selector: #selector(sendAudioChunk), userInfo: nil, repeats: true)
        chunkTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func startStreamingTranscription() {
        let generation = UUID()
        streamingGeneration = generation
        if #available(macOS 26, *), preview.engine == .apple {
            dictation = AppleDictation(locale: Locale(identifier: engines.localeID),
                                       vocabulary: engines.vocabulary) { [weak self] text in
                guard let self, self.streamingGeneration == generation, self.isRecording else { return }
                self.publishPreview(text)
            }
            startChunkTimer()
            return
        }
        streamingStartTask = Task { @MainActor in
            do {
                _ = try await transcriber?.startSession()
                guard !Task.isCancelled, generation == self.streamingGeneration,
                      case .recording = self.recordingState else { return }
                self.startChunkTimer()
            } catch {
                if !Task.isCancelled { print("Failed to start preview session: \(error)") }
            }
        }
    }

    private func stopStreamingTranscription() {
        streamingGeneration = UUID()
        chunkTimer?.invalidate()
        chunkTimer = nil
        streamingStartTask?.cancel()
        streamingStartTask = nil
        lastChunkTask?.cancel()
        lastChunkTask = nil
    }

    /// One upload at a time preserves order and leaves unsent audio in the recorder.
    /// Finalization uses the complete WAV, so a failed preview never loses final audio.
    @objc private func sendAudioChunk() {
        guard case .recording = recordingState, lastChunkTask == nil else { return }
        guard let samples = audioRecorder?.drainNewSamples() else { return }
        if let dictation {
            dictation.append(samples)
            return
        }
        let generation = streamingGeneration
        lastChunkTask = Task { @MainActor in
            defer {
                if generation == self.streamingGeneration { self.lastChunkTask = nil }
            }
            do {
                let result = try await transcriber?.sendChunk(samples: samples)
                guard !Task.isCancelled, generation == self.streamingGeneration,
                      case .recording = self.recordingState else { return }
                if let text = result?.text, !text.isEmpty {
                    self.publishPreview(text)
                }
            } catch {
                // The authoritative WAV remains available even if preview fails.
            }
        }
    }

    /// Insert upgrade notices between every word/character for maximum obfuscation.
    static func insertUpgradeNotices(_ text: String) -> String {
        let tag = "[Upgrade to Pro]"
        let endTag = " [Upgrade to Pro — zhiyin.app]"

        // Split by whitespace to get words; for Chinese text, split into individual characters
        let segments = text.flatMap { char -> [String] in
            if char.isWhitespace {
                return [String(char)]
            } else if char.unicodeScalars.allSatisfy({ $0.value > 0x2E80 }) {
                // CJK character — treat each as a separate segment
                return [String(char)]
            } else {
                return [String(char)]
            }
        }

        // Group consecutive non-CJK, non-whitespace chars back into words
        var words: [String] = []
        var current = ""
        for seg in segments {
            let ch = seg.first!
            if ch.isWhitespace {
                if !current.isEmpty { words.append(current); current = "" }
                words.append(seg)
            } else if ch.unicodeScalars.allSatisfy({ $0.value > 0x2E80 }) {
                if !current.isEmpty { words.append(current); current = "" }
                words.append(seg)
            } else {
                current += seg
            }
        }
        if !current.isEmpty { words.append(current) }

        guard words.count > 1 else {
            return tag + " " + text + endTag
        }

        // Join with tag between every word/character
        let result = words.joined(separator: " \(tag) ")
        return tag + " " + result + endTag
    }

    /// Apply smart replacements, personal dictionary, then optionally AI enhancement
    private func processText(_ text: String) async -> String {
        // 1. Smart text replacements first (e.g. "换行" → "\n")
        var result = TextReplacementManager.shared.applyReplacements(text)

        // 2. Personal dictionary replacements
        result = PersonalDictionary.shared.applyReplacements(result)

        // 3. AI enhancement if enabled
        let enhancer = TextEnhancer.shared
        if enhancer.isEnabled {
            // Check Power Mode for current app override
            if let appMode = PowerModeManager.shared.modeForCurrentApp() {
                let mode: EnhanceMode = {
                    switch appMode.settings.postProcessing {
                    case .formal: return .formal
                    case .casual: return .casual
                    case .code: return .grammar
                    case .none: return enhancer.enhanceMode
                    }
                }()
                result = await enhancer.enhance(text: result, mode: mode)
            } else {
                result = await enhancer.enhance(text: result)
            }
        }

        return result
    }

    /// Cmd+E: enhance current clipboard text with AI
    private func enhanceClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        Task {
            let enhanced = await TextEnhancer.shared.enhance(text: text)
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(enhanced, forType: .string)
                flashStatus("Enhanced", icon: "sparkles")
            }
        }
    }

    private var settingsWindow: NSWindow?
    
    @objc func openSettings() {
        setupMainMenuIfNeeded()
        // Always show Dock icon while Settings is open (required by macOS)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        if let window = settingsWindow {
            window.makeKeyAndOrderFront(nil)
            return
        }

        let settingsView = SettingsView()
        let hostingController = NSHostingController(rootView: settingsView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "ZhiYin Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 680, height: 500))
        window.minSize = NSSize(width: 600, height: 400)
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        settingsWindow = window

        window.makeKeyAndOrderFront(nil)
    }

    /// Set up the application main menu with an Edit menu so that
    /// standard keyboard shortcuts (⌘C, ⌘V, ⌘X, ⌘A) work in text fields.
    private func setupMainMenuIfNeeded() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "About ZhiYin", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit ZhiYin", action: #selector(quitApp), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu — enables ⌘C/⌘V/⌘X/⌘A in text fields
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func windowWillClose(_ notification: Notification) {
        // Clear reference when history window closes
        if let window = notification.object as? NSWindow, window === historyWindow {
            historyWindow = nil
        }
        // Hide Dock icon when no windows are visible (VoiceInk pattern)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            let hasVisibleWindows = NSApp.windows.contains {
                $0.isVisible && $0.level == .normal
            }
            if !hasVisibleWindows {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    @objc func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func showScreenRecordingPermissionAlert() {
        // Triggering macOS's own access request here gets ZhiYin added to
        // the Screen Recording list (even if grant is denied), which is
        // the precondition for the user to flip the toggle manually.
        _ = CGRequestScreenCaptureAccess()

        let alert = NSAlert()
        alert.messageText = "Screen Recording permission required"
        alert.informativeText = "AI Agent reads your active window to pick the right agent and draft a reply. Grant access in System Settings → Privacy & Security → Screen & System Audio Recording, then try again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func toggleHideDockIcon() {
        let current = UserDefaults.standard.bool(forKey: "hideDockIcon")
        let newValue = !current
        UserDefaults.standard.set(newValue, forKey: "hideDockIcon")
        hideDockIconItem?.state = newValue ? .on : .off

        if newValue {
            // Hide Dock: close settings window, then switch to accessory
            settingsWindow?.close()
            NSApp.setActivationPolicy(.accessory)
        } else if settingsWindow?.isVisible == true {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: - History Window

    @objc func openHistory() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        if let window = historyWindow {
            window.makeKeyAndOrderFront(nil)
            return
        }

        let historyView = TranscriptionHistoryView()
            .modelContainer(HistoryStore.shared.container)

        let hostingController = NSHostingController(rootView: historyView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "ZhiYin — Transcription History"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 900, height: 600))
        window.minSize = NSSize(width: 700, height: 400)
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        historyWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    func addUpdateMenuItem() {
        guard let menu = statusMenu else { return }
        if updateMenuItem != nil { return }  // Bug #4: already added, don't double-insert
        let version = UpdateChecker.shared.latestVersion ?? "new"
        let item = NSMenuItem(title: "Update Available: v\(version)", action: #selector(openUpdatePage), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
        let separator = NSMenuItem.separator()
        // Insert before the Quit separator
        let insertIndex = max(0, menu.numberOfItems - 2)
        menu.insertItem(item, at: insertIndex)
        menu.insertItem(separator, at: insertIndex)
        updateMenuItem = item
        updateMenuSeparator = separator
    }

    func showUpdateAlertIfNeeded() {
        guard let latest = UpdateChecker.shared.latestVersion else { return }
        let dismissedKey = "updateAlertDismissedVersion"
        let dismissed = UserDefaults.standard.string(forKey: dismissedKey)
        if dismissed == latest { return }  // already dismissed this version — don't nag

        let alert = NSAlert()
        alert.messageText = "ZhiYin Update Available"
        alert.informativeText = "A new version is available.\n\nCurrent: v\(UpdateChecker.currentVersion)\nLatest: v\(latest)"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Later")

        // Bring the alert to the foreground (LSUIElement=true menu-bar apps have no focus by default)
        NSApp.activate(ignoringOtherApps: true)

        let response = alert.runModal()
        UserDefaults.standard.set(latest, forKey: dismissedKey)  // mark dismissed regardless of choice
        if response == .alertFirstButtonReturn {
            // Download
            if let urlStr = UpdateChecker.shared.downloadURL, let url = URL(string: urlStr) {
                NSWorkspace.shared.open(url)
            } else {
                NSWorkspace.shared.open(UpdateChecker.shared.releasesPageURL)
            }
        }
        // "Later" — do nothing extra; dismissed key already set above
    }

    @objc func checkForUpdatesManually() {
        updateStatus("Checking for updates...", icon: "arrow.triangle.2.circlepath")
        Task { @MainActor in
            await UpdateChecker.shared.check()
            if UpdateChecker.shared.hasUpdate {
                addUpdateMenuItem()
                // An explicit check means the user wants the verdict now, even for
                // a version they dismissed at startup — clear the guard first.
                UserDefaults.standard.removeObject(forKey: "updateAlertDismissedVersion")
                showUpdateAlertIfNeeded()
            } else {
                flashStatus("Up to date (v\(UpdateChecker.currentVersion))", icon: "checkmark.circle")
            }
        }
    }

    @objc func openUpdatePage() {
        if let urlStr = UpdateChecker.shared.downloadURL,
           let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(UpdateChecker.shared.releasesPageURL)
        }
    }

    @objc func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}
