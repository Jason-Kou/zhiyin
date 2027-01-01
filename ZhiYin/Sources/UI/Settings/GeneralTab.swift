import SwiftUI
import AVFoundation
import LaunchAtLogin

// MARK: - Audio Device Discovery

struct AudioInputDevice: Identifiable, Hashable {
    let id: String  // UID
    let name: String
}

func getAudioInputDevices() -> [AudioInputDevice] {
    var devices: [AudioInputDevice] = [
        AudioInputDevice(id: "default", name: "System Default")
    ]

    let discoverySession = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.microphone, .external],
        mediaType: .audio,
        position: .unspecified
    )

    for device in discoverySession.devices {
        devices.append(AudioInputDevice(id: device.uniqueID, name: device.localizedName))
    }

    return devices
}

// MARK: - General Tab

struct GeneralTab: View {
    @AppStorage("inputDeviceUID") private var inputDeviceUID = "default"
    @AppStorage("selectedHotkey") private var selectedHotkeyRaw = HotkeyOption.leftControlOption.rawValue
    @AppStorage("selectedAIHotkey") private var selectedAIHotkeyRaw = HotkeyOption.fnOption.rawValue
    @AppStorage("outputTraditionalChinese") private var outputTraditionalChinese = false
    @AppStorage("convertChineseNumerals") private var convertChineseNumerals = false
    @AppStorage("recognitionLanguage") private var recognitionLanguage = "auto"
    @ObservedObject private var engines = SpeechEngines.shared
    @State private var audioDevices: [AudioInputDevice] = []
    @StateObject private var modelManager = ModelManager.shared
    @State private var showDownloadAlert = false
    @State private var pendingEngine = ""
    private var selectedHotkey: Binding<HotkeyOption> {
        Binding(
            get: { HotkeyOption(rawValue: selectedHotkeyRaw) ?? .leftControlOption },
            set: { selectedHotkeyRaw = $0.rawValue }
        )
    }

    private var aiHotkey: HotkeyOption {
        HotkeyOption(rawValue: selectedAIHotkeyRaw) ?? .fnOption
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsSection("Hotkey") {
                SettingRow("Record Hotkey") {
                    HotkeyPicker(selection: selectedHotkey, reservedBy: aiHotkey)
                        .frame(width: 220)
                }
                Text("Press to start, press again to stop. Double-press ESC to cancel. The AI Agent Hotkey (\(aiHotkey.displayName)) is greyed out to prevent conflicts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            SettingsSection("Recognition") {
                SettingRow("STT Engine") {
                    HStack(spacing: 6) {
                        Picker("Speech engine", selection: Binding(
                            get: { engines.selected },
                            set: { engine in
                                if let model = modelManager.models.first(where: { $0.engine == engine.rawValue }),
                                   !model.cached {
                                    pendingEngine = engine.rawValue
                                    showDownloadAlert = true
                                } else {
                                    engines.select(engine)
                                }
                            }
                        )) {
                            ForEach(SpeechEngine.allCases, id: \.self) { engine in
                                if engine != .apple || SpeechEngine.supportsApple {
                                    Text(engine.name).tag(engine)
                                        .disabled(engine == .whisper && engine != engines.localEngine && !engines.serverReady)
                                }
                            }
                        }
                        .labelsHidden()
                        .frame(width: 180)
                        if engines.selected != .apple {
                            Button(action: {
                                let modelDir: String
                                switch engines.selected.rawValue {
                                case "whisper":
                                    modelDir = "models--mlx-community--whisper-large-v3-turbo-q4"
                                default:
                                    modelDir = "models--mlx-community--Fun-ASR-MLT-Nano-2512-8bit"
                                }
                                let path = NSString(string: "~/.cache/huggingface/hub/\(modelDir)").expandingTildeInPath
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                            }) {
                                Image(systemName: "folder")
                            }
                            .buttonStyle(.borderless)
                            .help("Open model folder in Finder")
                        }
                    }
                }

                if SpeechEngine.supportsApple {
                    Text("Apple Dictation is usually faster. FunASR is usually more accurate.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if engines.busy {
                    Text("Changes apply to the next recording.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if engines.selected == .apple {
                    appleLanguages
                } else {
                    // Model status rows
                    if !modelManager.models.isEmpty {
                        ForEach(modelManager.models) { model in
                            ModelStatusRow(
                                model: model,
                                isActive: model.engine == engines.selected.rawValue,
                                onDownload: {
                                    Task { await modelManager.downloadModel(model.engine) }
                                },
                                onDelete: {
                                    Task { await modelManager.deleteModel(model.engine) }
                                }
                            )
                        }
                    }

                    Divider()

                    SettingRow("Language") {
                        Picker("", selection: $recognitionLanguage) {
                            ForEach(LanguageSettings.languages(for: engines.selected.rawValue)) { lang in
                                Text("\(lang.flag) \(lang.label)").tag(lang.code)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 200)
                        .onChange(of: recognitionLanguage) {
                            LanguageSettings.shared.notifyServer()
                        }
                    }
                    Text("Select your primary language for better accuracy. Other languages are still recognized. Use Auto-detect if unsure.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                SettingRow("Traditional Chinese") {
                    Toggle("", isOn: $outputTraditionalChinese)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                        .onChange(of: outputTraditionalChinese) {
                            if engines.serverReady { LanguageSettings.shared.notifyServer() }
                        }
                }
                Text("Output traditional characters for Chinese transcription.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if engines.selected != .apple {
                    Divider()

                    SettingRow("Arabic numerals") {
                        Toggle("", isOn: $convertChineseNumerals)
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .labelsHidden()
                            .onChange(of: convertChineseNumerals) {
                                LanguageSettings.shared.notifyServer()
                            }
                    }
                    Text("Write spoken decimals as digits — \"三点五\" becomes \"3.5\". Numerals inside ordinary words are left alone.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Apple Dictation formats numbers automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            SettingsSection("Microphone") {
                SettingRow("Input Device") {
                    Picker("", selection: $inputDeviceUID) {
                        ForEach(audioDevices) { device in
                            Text(device.name).tag(device.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 200)
                    .onAppear { audioDevices = getAudioInputDevices() }
                }

                HStack {
                    Spacer()
                    Button {
                        audioDevices = getAudioInputDevices()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }

            SettingsSection("Startup") {
                LaunchAtLogin.Toggle("Launch at login")
            }
        }
        .onAppear {
            if engines.serverReady { Task { await modelManager.fetchModels() } }
            modelManager.onDownloadComplete = { [self] engine in
                if engine == pendingEngine {
                    pendingEngine = ""
                    if engines.selected != .apple, let downloaded = SpeechEngine(rawValue: engine) {
                        engines.select(downloaded)
                    }
                }
            }
        }
        .alert("Model Not Downloaded", isPresented: $showDownloadAlert) {
            Button("Download") {
                Task {
                    await modelManager.downloadModel(pendingEngine)
                }
            }
            Button("Cancel", role: .cancel) { pendingEngine = "" }
        } message: {
            let size = modelManager.models.first(where: { $0.engine == pendingEngine })?.sizeMB ?? 0
            Text("The model needs to be downloaded first (~\(size) MB). Download now?")
        }
    }
    @ViewBuilder private var appleLanguages: some View {
        Divider()
        SettingRow("Dictation Language") {
            Picker("Dictation language", selection: Binding(
                get: { engines.localeID }, set: { engines.selectLocale($0) }
            )) {
                if !engines.locales.contains(engines.localeID) {
                    Text(engines.languageName(engines.localeID)).tag(engines.localeID)
                }
                ForEach(engines.locales, id: \.self) { id in
                    Text(engines.languageName(id) + (engines.installed.contains(id) ? "" : " ↓")).tag(id)
                }
            }
            .labelsHidden()
            .frame(width: 220)
        }
        HStack {
            if engines.preparing {
                ProgressView().controlSize(.small)
            } else if !engines.appleReady && !engines.busy {
                if engines.locales.contains(engines.localeID) {
                    Button("Download Language") { engines.prepareApple(download: true) }
                } else {
                    Button("Check Again") { engines.prepareApple() }
                }
            }
            Text(engines.appleReady ? "On-device dictation · One language at a time" : engines.appleStatus)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Model Status Row

struct ModelStatusRow: View {
    let model: ModelManager.ModelInfo
    let isActive: Bool
    let onDownload: () -> Void
    let onDelete: () -> Void
    @State private var showDeleteConfirm = false

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.displayName)
                    .font(.system(size: 12, weight: .medium))
                Text("\(model.sizeMB) MB")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 160, alignment: .leading)

            Spacer()

            if model.downloading {
                VStack(alignment: .trailing, spacing: 2) {
                    ProgressView(value: Double(model.progress), total: 100)
                        .frame(width: 80)
                    Text("\(model.progress)%")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            } else if model.cached {
                if isActive {
                    Text("Active")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.green)
                } else {
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            } else {
                Button {
                    onDownload()
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
        .alert("Delete Model?", isPresented: $showDeleteConfirm) {
            Button("Delete", role: .destructive) {
                onDelete()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Delete \(model.displayName) (\(model.sizeMB) MB)? You can re-download it later.")
        }
    }
}
