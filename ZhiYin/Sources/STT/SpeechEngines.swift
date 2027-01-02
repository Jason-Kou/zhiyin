import Foundation
import Speech

enum SpeechEngine: String, CaseIterable {
    case funasr, whisper, apple

    var name: String {
        switch self {
        case .funasr: return "FunASR"
        case .whisper: return "Whisper Q4"
        case .apple: return "Apple Dictation"
        }
    }

    // Apple consumes local PCM directly. MLX sends each batch over HTTP.
    var previewInterval: TimeInterval { self == .apple ? 0.05 : 0.2 }
    var overlayName: String { self == .apple ? "Apple" : name }

    static var supportsApple: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }
}

/// The Python service reads sttEngine directly. Keep its model and language
/// separate from Apple's locale, including when Python is kept warm.
@MainActor
final class SpeechEngines: ObservableObject {
    static let shared = SpeechEngines()

    private let defaults: UserDefaults
    @Published private(set) var selected: SpeechEngine
    @Published private(set) var localeID: String
    @Published private(set) var locales: [String] = []
    @Published private(set) var installed: Set<String> = []
    @Published private(set) var appleStatus = "Checking dictation languages…"
    @Published private(set) var appleReady = false
    @Published private(set) var preparing = false
    @Published var serverReady = false
    @Published private(set) var busy = false
    private var preparation: Task<Void, Never>?
    private var pendingChange = false
    var onChange: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selected = Self.savedEngine(defaults, supportsApple: SpeechEngine.supportsApple)
        localeID = defaults.string(forKey: "appleDictationLocale") ?? "zh_CN"
    }

    static func savedEngine(_ defaults: UserDefaults, supportsApple: Bool) -> SpeechEngine {
        if supportsApple && defaults.bool(forKey: "appleDictation") { return .apple }
        return defaults.string(forKey: "sttEngine") == "whisper" ? .whisper : .funasr
    }

    var localEngine: SpeechEngine { Self.savedEngine(defaults, supportsApple: false) }
    var ready: Bool { selected == .apple ? appleReady : serverReady }
    var status: String { selected == .apple ? appleStatus : (serverReady ? "Ready" : "Loading model…") }

    func select(_ engine: SpeechEngine) {
        guard engine != selected, engine != .apple || SpeechEngine.supportsApple else { return }
        selected = engine
        requestChange()
    }

    func selectLocale(_ id: String) {
        guard id != localeID, locales.contains(id) else { return }
        localeID = id
        defaults.set(id, forKey: "appleDictationLocale")
        requestChange()
    }

    func setBusy(_ value: Bool) {
        busy = value
        if !value && pendingChange { requestChange() }
    }

    private func requestChange() {
        pendingChange = busy
        guard !busy else { return }
        defaults.set(selected == .apple, forKey: "appleDictation")
        if selected != .apple && selected != localEngine {
            defaults.set(selected.rawValue, forKey: "sttEngine")
            let languages = LanguageSettings.languages(for: selected.rawValue)
            if !languages.contains(where: { $0.code == defaults.string(forKey: "recognitionLanguage") }) {
                defaults.set("auto", forKey: "recognitionLanguage")
            }
            if serverReady { LanguageSettings.shared.notifyServer() }
        }
        onChange?()
    }

    func prepareApple() {
        preparation?.cancel()
        appleReady = false
        preparing = false
        guard #available(macOS 26, *), selected == .apple else { return }
        preparing = true
        appleStatus = "Checking dictation languages…"
        preparation = Task { [localeID] in
            do {
                let all = await DictationTranscriber.supportedLocales.map(\.identifier)
                var installed = await DictationTranscriber.installedLocales.map(\.identifier)
                guard !Task.isCancelled else { return }
                self.installed = Set(installed)
                self.locales = all.sorted { self.languageName($0) < self.languageName($1) }
                if all.contains(localeID) && !installed.contains(localeID) {
                    appleStatus = "Downloading \(languageName(localeID))…"
                    onApplePrepared?()
                    let module = DictationTranscriber(locale: Locale(identifier: localeID), preset: .progressiveLongDictation)
                    if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                        try Task.checkCancellation()
                        try await request.downloadAndInstall()
                    }
                    installed = await DictationTranscriber.installedLocales.map(\.identifier)
                    guard !Task.isCancelled else { return }
                    self.installed = Set(installed)
                }
                // Shared system dictation assets can already work even when
                // AssetInventory reports .supported for this particular app.
                appleReady = installed.contains(localeID)
                if appleReady {
                    appleStatus = "Ready · \(languageName(localeID))"
                } else if !all.contains(localeID) {
                    appleStatus = "Unavailable. Choose another language in Settings."
                } else {
                    appleStatus = "Couldn't install \(languageName(localeID)). Try again in Settings → General."
                }
            } catch {
                guard !Task.isCancelled else { return }
                appleStatus = "Download failed. \(error.localizedDescription)"
            }
            preparing = false
            onApplePrepared?()
        }
    }

    var onApplePrepared: (() -> Void)?

    func languageName(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }

    var vocabulary: [String] {
        Array(PersonalDictionary.shared.entries.map(\.replacement).filter { !$0.isEmpty }.prefix(100))
    }

    func replay(_ url: URL) async throws -> String {
        guard ready, !busy else { throw SenseVoiceTranscriber.TranscriberError.noActiveSession }
        setBusy(true)
        defer { setBusy(false) }
        if #available(macOS 26, *), selected == .apple {
            let text = try await AppleDictation.replay(url, locale: Locale(identifier: localeID), vocabulary: vocabulary)
            return Self.formatApple(text)
        }
        return try await SenseVoiceTranscriber().transcribe(audioURL: url)
    }

    static func formatApple(_ text: String) -> String {
        guard UserDefaults.standard.bool(forKey: "outputTraditionalChinese") else { return text }
        return text.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? text
    }
}
