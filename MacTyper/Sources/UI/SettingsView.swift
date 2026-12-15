import SwiftUI
import AppKit

/// Settings window: OpenAI API key (Keychain-backed), engine options,
/// triggers, HUD, and clipboard behavior.
struct SettingsView: View {
    @ObservedObject var settings = AppSettings.shared
    @State private var apiKeyDraft: String = AppSettings.shared.apiKey
    @State private var apiKeySaved = false
    @State private var validating = false
    @State private var validation: (ok: Bool, message: String)?
    @State private var inputDevices: [AudioInputDevice] = []
    @State private var devicesListenerInstalled = false

    var onMouseTriggerChanged: () -> Void = {}
    var onAllPermissionsGranted: () -> Void = {}
    var onMicrophoneChanged: () -> Void = {}

    /// Connected input devices plus the saved selection (so the picker never
    /// shows an empty selection when the chosen mic is unplugged).
    private var allInputDevices: [AudioInputDevice] {
        var devices = inputDevices
        let saved = settings.microphoneUID
        if !saved.isEmpty, !devices.contains(where: { $0.uid == saved }) {
            devices.append(AudioInputDevice(uid: saved, name: "Disconnected microphone"))
        }
        return devices
    }

    /// Known models plus the currently selected one (so the picker never
    /// shows an empty selection if a custom value was stored).
    private var allModelOptions: [String] {
        var options = OpenAITranscriptionSession.models
        if !options.contains(settings.transcriptionModel) {
            options.append(settings.transcriptionModel)
        }
        return options
    }

    var body: some View {
        Form {
            PermissionsSection(onAllGranted: onAllPermissionsGranted)

            Section {
                VocabularyEditor(vocabulary: Binding(
                    get: { settings.vocabulary },
                    set: { settings.vocabulary = $0 }))
            } header: {
                Text("Custom Vocabulary")
            } footer: {
                Text("Terms the transcriber should spell exactly as written.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("OpenAI API") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("API key")
                    TextField("", text: $apiKeyDraft, prompt: Text("sk-…"))
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .font(.system(.callout, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Link("Get a key at platform.openai.com",
                         destination: URL(string: "https://platform.openai.com/api-keys")!)
                        .font(.caption)
                }
                HStack {
                    Button("Save & Test Key") {
                        let key = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        settings.apiKey = key
                        apiKeySaved = true
                        validating = true
                        validation = nil
                        Task {
                            let result = await APIKeyValidator.validate(key, model: settings.transcriptionModel)
                            await MainActor.run {
                                validation = result
                                validating = false
                            }
                        }
                    }
                    .disabled(apiKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty || validating)
                    if validating {
                        ProgressView().controlSize(.small)
                        Text("Checking key…").foregroundStyle(.secondary)
                    } else if let validation {
                        Label(validation.message,
                              systemImage: validation.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(validation.ok ? .green : .red)
                            .help(validation.message)
                    } else if settings.apiKeyPresent {
                        Label("Key stored in Keychain", systemImage: "key.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        Label("No key set — dictation is disabled", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Model")
                    Picker("", selection: Binding(
                        get: { settings.transcriptionModel },
                        set: { settings.transcriptionModel = $0 })) {
                        ForEach(allModelOptions, id: \.self) { model in
                            Text(model).tag(model)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text("gpt-transcribe is the most accurate; the live preview still comes from gpt-live-transcribe. gpt-live-transcribe alone is slightly faster.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Languages")
                    LanguagePicker(selection: Binding(
                        get: { settings.languageHints },
                        set: { settings.languageHints = $0 }))
                    Text("Hinting the languages you actually speak improves recognition; none selected = auto-detect.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("General") {
                Picker("Microphone", selection: Binding(
                    get: { settings.microphoneUID },
                    set: { settings.microphoneUID = $0; onMicrophoneChanged() })) {
                    Text("System Default").tag("")
                    ForEach(allInputDevices) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
                .task {
                    inputDevices = AudioDevices.inputDevices()
                    if !devicesListenerInstalled {
                        devicesListenerInstalled = true
                        AudioDevices.addDevicesChangedListener {
                            inputDevices = AudioDevices.inputDevices()
                        }
                    }
                }
                Toggle("Pause music while dictating", isOn: Binding(
                    get: { settings.pauseMediaWhileDictating },
                    set: { settings.pauseMediaWhileDictating = $0 }))
                Toggle("Launch at login", isOn: Binding(
                    get: { settings.launchAtLogin },
                    set: { settings.launchAtLogin = $0 }))
            }

            Section("Triggers") {
                LabeledContent("Hold to talk", value: "Right ⌘ or F18")
                LabeledContent("Toggle on/off", value: "F19 (while holding F18: latch)")
                LabeledContent("Cancel", value: "Esc")
                Toggle("Left-click long-press starts dictation", isOn: Binding(
                    get: { settings.mouseTriggerEnabled },
                    set: { settings.mouseTriggerEnabled = $0; onMouseTriggerChanged() }))
                if settings.mouseTriggerEnabled {
                    HStack {
                        Text("Hold duration")
                        Slider(value: Binding(
                            get: { Double(settings.mouseHoldMs) },
                            set: { settings.mouseHoldMs = Int($0) }), in: 300...1500, step: 50)
                        Text("\(settings.mouseHoldMs) ms").monospacedDigit().frame(width: 64)
                    }
                }
            }

            Section("Overlay") {
                Toggle("Show floating transcript overlay", isOn: Binding(
                    get: { settings.overlayEnabled },
                    set: { settings.overlayEnabled = $0 }))
                Picker("Placement", selection: Binding(
                    get: { settings.overlayPlacement },
                    set: { settings.overlayPlacement = $0 })) {
                    Text("Near text caret").tag("caret")
                    Text("Near mouse cursor").tag("cursor")
                    Text("Bottom of screen").tag("bottom")
                }
            }

            Section("Clipboard") {
                Toggle("Restore clipboard after pasting", isOn: Binding(
                    get: { settings.restoreClipboard },
                    set: { settings.restoreClipboard = $0 }))
            }

            Section("Diagnostics") {
                Toggle("Keep recordings of recent dictations for debugging", isOn: Binding(
                    get: { settings.keepDiagnostics },
                    set: { settings.keepDiagnostics = $0 }))
                Button("Show in Finder") {
                    let dir = SessionRecorder.directory
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(dir)
                }
            }

        }
        .formStyle(.grouped)
        .frame(width: 560, height: 780)
    }
}
