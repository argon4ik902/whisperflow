import AppKit
import ApplicationServices
import AVFoundation
import SwiftUI

enum HotkeySlot: Equatable, Sendable {
    case hold
    case toggle
}

@MainActor
final class SettingsViewModel: ObservableObject {
    private static func manifestURLDefaultsKey(for model: ASRModelID) -> String {
        "whisperflow.modelManifestURL.\(model.rawValue)"
    }

    @Published var microphoneStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var accessibilityGranted: Bool = AXIsProcessTrusted()
    @Published var manifestURL: String = ""
    @Published var apiKeyInput: String = ""
    @Published var hasStoredAPIKey: Bool = false
    @Published var apiKeyStatusMessage: String?
    @Published var glossaryText: String = ""
    @Published var copiedRecordID: UUID?
    @Published var activeRecorderSlot: HotkeySlot?

    private var isLoadingManifestURL = false
    private var hotkeyMonitorToken: Any?
    private var pendingModifierMask: UInt64 = 0
    private var activeCaptureCompletion: (@MainActor (KeyCombo) -> Void)?
    private var activeCaptureStateChanged: ((Bool) -> Void)?

    func loadManifestURL(for model: ASRModelID) {
        isLoadingManifestURL = true
        manifestURL = UserDefaults.standard.string(forKey: Self.manifestURLDefaultsKey(for: model)) ?? ""
        isLoadingManifestURL = false
    }

    func persistManifestURL(_ value: String, for model: ASRModelID) {
        guard !isLoadingManifestURL else { return }
        UserDefaults.standard.set(value, forKey: Self.manifestURLDefaultsKey(for: model))
    }

    func refreshPermissions(onRefreshed: () -> Void) {
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        accessibilityGranted = AXIsProcessTrusted()
        onRefreshed()
    }

    func loadKeychainState() {
        if let existing = KeychainStore.loadAPIKey(), !existing.isEmpty {
            hasStoredAPIKey = true
            apiKeyInput = existing
        } else {
            hasStoredAPIKey = false
            apiKeyInput = ""
        }
    }

    func saveAPIKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try KeychainStore.saveAPIKey(trimmed)
            hasStoredAPIKey = true
            apiKeyStatusMessage = "API key saved."
        } catch {
            apiKeyStatusMessage = "Failed to save API key: \(error)"
        }
    }

    func clearAPIKey() {
        KeychainStore.deleteAPIKey()
        apiKeyInput = ""
        hasStoredAPIKey = false
        apiKeyStatusMessage = "API key cleared."
    }

    func copyToPasteboard(_ text: String, recordID: UUID) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedRecordID = recordID
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if self?.copiedRecordID == recordID {
                self?.copiedRecordID = nil
            }
        }
    }

    func startHotkeyRecording(
        slot: HotkeySlot,
        onCaptureActiveChanged: @escaping (Bool) -> Void,
        onCapture: @escaping @MainActor (KeyCombo) -> Void
    ) {
        let wasRecording = activeRecorderSlot != nil
        removeHotkeyMonitor()

        activeRecorderSlot = slot
        pendingModifierMask = 0
        activeCaptureCompletion = onCapture
        activeCaptureStateChanged = onCaptureActiveChanged

        if !wasRecording {
            onCaptureActiveChanged(true)
        }

        hotkeyMonitorToken = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleRecorderEvent(event)
            }
            return nil
        }
    }

    func stopHotkeyRecording() {
        let wasRecording = activeRecorderSlot != nil
        removeHotkeyMonitor()
        activeRecorderSlot = nil
        pendingModifierMask = 0
        activeCaptureCompletion = nil

        let callback = activeCaptureStateChanged
        activeCaptureStateChanged = nil
        if wasRecording {
            callback?(false)
        }
    }

    private func removeHotkeyMonitor() {
        if let token = hotkeyMonitorToken {
            NSEvent.removeMonitor(token)
            hotkeyMonitorToken = nil
        }
    }

    private func handleRecorderEvent(_ event: NSEvent) {
        let mask = Self.relevantModifierMask(from: event.modifierFlags)

        switch event.type {
        case .keyDown:
            if event.keyCode == 53 && mask == 0 {
                stopHotkeyRecording()
                return
            }
            let completion = activeCaptureCompletion
            stopHotkeyRecording()
            completion?(KeyCombo(keyCode: event.keyCode, modifierFlagsRawValue: mask))

        case .flagsChanged:
            if mask != 0 {
                pendingModifierMask |= mask
            } else if pendingModifierMask != 0 {
                let capturedMask = pendingModifierMask
                let completion = activeCaptureCompletion
                stopHotkeyRecording()
                completion?(KeyCombo(keyCode: nil, modifierFlagsRawValue: capturedMask))
            }

        default:
            break
        }
    }

    private static func relevantModifierMask(from flags: NSEvent.ModifierFlags) -> UInt64 {
        var mask: UInt64 = 0
        if flags.contains(.function) { mask |= KeyCombo.fnModifierMask }
        if flags.contains(.control) { mask |= KeyCombo.controlModifierMask }
        if flags.contains(.shift) { mask |= KeyCombo.shiftModifierMask }
        if flags.contains(.option) { mask |= KeyCombo.optionModifierMask }
        if flags.contains(.command) { mask |= KeyCombo.commandModifierMask }
        return mask
    }
}

public struct SettingsView: View {
    @ObservedObject private var appState: AppState
    @ObservedObject private var updateState: UpdateState
    @StateObject private var viewModel = SettingsViewModel()

    private let onSelectModel: (ASRModelID) -> Void
    private let onDownloadModel: (ASRModelID, String) -> Void
    private let onLoadModel: (ASRModelID) -> Void
    private let onPermissionsRefreshed: () -> Void
    private let onHotkeyCaptureActiveChanged: (Bool) -> Void
    private let onCheckForUpdates: () -> Void
    private let onToggleAutomaticChecks: (Bool) -> Void

    public init(
        appState: AppState,
        updateState: UpdateState = UpdateState(),
        onSelectModel: @escaping (ASRModelID) -> Void,
        onDownloadModel: @escaping (ASRModelID, String) -> Void,
        onLoadModel: @escaping (ASRModelID) -> Void,
        onPermissionsRefreshed: @escaping () -> Void = {},
        onHotkeyCaptureActiveChanged: @escaping (Bool) -> Void = { _ in },
        onCheckForUpdates: @escaping () -> Void = {},
        onToggleAutomaticChecks: @escaping (Bool) -> Void = { _ in }
    ) {
        self.appState = appState
        self.updateState = updateState
        self.onSelectModel = onSelectModel
        self.onDownloadModel = onDownloadModel
        self.onLoadModel = onLoadModel
        self.onPermissionsRefreshed = onPermissionsRefreshed
        self.onHotkeyCaptureActiveChanged = onHotkeyCaptureActiveChanged
        self.onCheckForUpdates = onCheckForUpdates
        self.onToggleAutomaticChecks = onToggleAutomaticChecks
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                permissionsSection
                asrModelSection
                llmSection
                hotkeysSection
                historySection
                updatesSection
            }
            .padding(20)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 620, idealHeight: 740)
        .onAppear {
            viewModel.refreshPermissions(onRefreshed: onPermissionsRefreshed)
            viewModel.loadKeychainState()
            viewModel.loadManifestURL(for: appState.activeModel)
            viewModel.glossaryText = appState.glossary.joined(separator: "\n")
        }
        .onChange(of: appState.activeModel) { _, newModel in
            viewModel.loadManifestURL(for: newModel)
        }
        .onDisappear {
            viewModel.stopHotkeyRecording()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            viewModel.refreshPermissions(onRefreshed: onPermissionsRefreshed)
        }
    }

    // MARK: - 1. Permissions

    @ViewBuilder
    private var permissionsSection: some View {
        let micGranted = viewModel.microphoneStatus == .authorized
        let allGranted = micGranted && viewModel.accessibilityGranted

        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Permissions", systemImage: allGranted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                        .font(.headline)
                        .foregroundStyle(allGranted ? .green : .orange)
                    Spacer()
                    Button("Refresh") {
                        viewModel.refreshPermissions(onRefreshed: onPermissionsRefreshed)
                    }
                    .controlSize(.small)
                }

                if !allGranted {
                    Text("WhisperFlow requires Microphone access for dictation and Accessibility access for global hotkeys and pasting text.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    permissionBadge(title: "Microphone", granted: micGranted)
                    Spacer()
                    if viewModel.microphoneStatus == .notDetermined {
                        Button("Request Access") {
                            AVCaptureDevice.requestAccess(for: .audio) { _ in
                                Task { @MainActor in
                                    viewModel.refreshPermissions(onRefreshed: onPermissionsRefreshed)
                                }
                            }
                        }
                        .controlSize(.small)
                    }
                    if !micGranted {
                        Button("Open Microphone Settings") {
                            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                        }
                        .controlSize(.small)
                    }
                }

                HStack {
                    permissionBadge(title: "Accessibility", granted: viewModel.accessibilityGranted)
                    Spacer()
                    if !viewModel.accessibilityGranted {
                        Button("Open Accessibility Settings") {
                            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(4)
        }
    }

    private func permissionBadge(title: String, granted: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(granted ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.subheadline)
            Text(granted ? "Granted" : "Not Granted")
                .font(.caption)
                .foregroundStyle(granted ? .green : .orange)
        }
    }

    // MARK: - 2. ASR Model

    private var asrModelSection: some View {
        let selected = appState.activeModel
        let isDownloaded = AppState.isModelDownloaded(selected)
        let isLoaded = appState.loadedModel == selected
        let downloadProgress = appState.downloadProgressByModel[selected]

        return GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("ASR Model", systemImage: "waveform")
                        .font(.headline)
                    Spacer()
                    modelStatusBadge(
                        isDownloaded: isDownloaded,
                        isLoaded: isLoaded,
                        isLoading: appState.isModelLoading,
                        isDownloading: downloadProgress != nil
                    )
                }

                Picker("Active Model", selection: Binding(
                    get: { appState.activeModel },
                    set: { newModel in
                        appState.activeModel = newModel
                        onSelectModel(newModel)
                    }
                )) {
                    ForEach(ASRModelID.allCases) { model in
                        Text(model.displayName).tag(model)
                    }
                }
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Model Manifest URL")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        TextField("https://.../manifest.json", text: $viewModel.manifestURL)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: viewModel.manifestURL) { _, newValue in
                                viewModel.persistManifestURL(newValue, for: appState.activeModel)
                            }

                        Button(isDownloaded ? "Re-download" : "Download Model") {
                            let trimmed = viewModel.manifestURL.trimmingCharacters(in: .whitespacesAndNewlines)
                            onDownloadModel(selected, trimmed)
                        }
                        .disabled(
                            downloadProgress != nil
                            || viewModel.manifestURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !appState.workerReady
                        )

                        if isDownloaded && !isLoaded && !appState.isModelLoading {
                            Button("Load") {
                                onLoadModel(selected)
                            }
                            .disabled(!appState.workerReady)
                        }
                    }
                }

                if let progress = downloadProgress {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: progress, total: 1.0)
                        Text("Downloading \(selected.displayName): \(Int((progress * 100).rounded()))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if !appState.workerReady {
                    Text("Worker is starting or unavailable.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if let error = appState.lastError, !error.isEmpty {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(4)
        }
    }

    private func modelStatusBadge(
        isDownloaded: Bool,
        isLoaded: Bool,
        isLoading: Bool,
        isDownloading: Bool
    ) -> some View {
        let (label, color): (String, Color) = {
            if isDownloading { return ("Downloading…", .blue) }
            if isLoading { return ("Loading…", .blue) }
            if isLoaded { return ("Ready", .green) }
            if isDownloaded { return ("Downloaded", .teal) }
            return ("Not Downloaded", .orange)
        }()

        return Text(label)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    // MARK: - 3. LLM Post-Processing

    private var llmSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("LLM Post-Processing (Optional)", systemImage: "sparkles")
                        .font(.headline)
                    Spacer()
                    Toggle("Enable", isOn: $appState.llmEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("API Key")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(viewModel.hasStoredAPIKey ? "Saved in Keychain" : "Not set")
                            .font(.caption)
                            .foregroundStyle(viewModel.hasStoredAPIKey ? .green : .secondary)
                    }

                    HStack(spacing: 8) {
                        SecureField("sk-...", text: $viewModel.apiKeyInput)
                            .textFieldStyle(.roundedBorder)

                        Button("Save") {
                            viewModel.saveAPIKey()
                        }
                        .disabled(viewModel.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("Clear") {
                            viewModel.clearAPIKey()
                        }
                        .disabled(!viewModel.hasStoredAPIKey && viewModel.apiKeyInput.isEmpty)
                    }

                    if let status = viewModel.apiKeyStatusMessage {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Base URL")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(AppState.defaultLLMBaseURL, text: $appState.llmBaseURL)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Model")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(AppState.defaultLLMModel, text: $appState.llmModel)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 170)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("System Prompt")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset Default") {
                            appState.systemPrompt = AppState.defaultSystemPrompt
                        }
                        .controlSize(.mini)
                    }
                    TextEditor(text: $appState.systemPrompt)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 74, maxHeight: 110)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                        )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Glossary (one term per line or comma-separated)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $viewModel.glossaryText)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 54, maxHeight: 84)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                        )
                        .onChange(of: viewModel.glossaryText) { _, newValue in
                            let terms = newValue
                                .split { $0 == "\n" || $0 == "," }
                                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                .filter { !$0.isEmpty }
                            if terms != appState.glossary {
                                appState.glossary = terms
                            }
                        }
                }
            }
            .padding(4)
        }
    }

    // MARK: - 4. Hotkeys

    private var hotkeysSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Label("Hotkeys", systemImage: "keyboard")
                    .font(.headline)

                HotkeyRecorderRow(
                    title: "Hold to Dictate",
                    combo: $appState.holdHotkey,
                    defaultCombo: .defaultHold,
                    isRecording: viewModel.activeRecorderSlot == .hold,
                    onStartRecording: {
                        viewModel.startHotkeyRecording(
                            slot: .hold,
                            onCaptureActiveChanged: onHotkeyCaptureActiveChanged
                        ) { captured in
                            appState.holdHotkey = captured
                        }
                    },
                    onStopRecording: {
                        viewModel.stopHotkeyRecording()
                    }
                )

                HotkeyRecorderRow(
                    title: "Toggle Dictation",
                    combo: $appState.toggleHotkey,
                    defaultCombo: .defaultToggle,
                    isRecording: viewModel.activeRecorderSlot == .toggle,
                    onStartRecording: {
                        viewModel.startHotkeyRecording(
                            slot: .toggle,
                            onCaptureActiveChanged: onHotkeyCaptureActiveChanged
                        ) { captured in
                            appState.toggleHotkey = captured
                        }
                    },
                    onStopRecording: {
                        viewModel.stopHotkeyRecording()
                    }
                )

                Text("Note for Fn key: System Settings → Keyboard → Press 🌐 key to: Do Nothing")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(4)
        }
    }

    // MARK: - 5. Recent History

    private var historySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Recent History (\(appState.history.count))", systemImage: "clock.arrow.circlepath")
                        .font(.headline)
                    Spacer()
                    if !appState.history.isEmpty {
                        Button("Clear") {
                            appState.clearHistory()
                        }
                        .controlSize(.small)
                    }
                }

                if appState.history.isEmpty {
                    Text("No dictations yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(appState.history) { record in
                            historyRow(record)
                            if record.id != appState.history.last?.id {
                                Divider()
                            }
                        }
                    }
                }
            }
            .padding(4)
        }
    }

    private func historyRow(_ record: DictationRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(record.model.displayName)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15))
                    .clipShape(Capsule())

                Text("ASR: \(record.asrMs) ms")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let llmMs = record.llmMs {
                    Text("LLM: \(llmMs) ms")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let reason = record.llmFallbackReason, !reason.isEmpty {
                    Text("Fallback: \(reason)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }

                Spacer()

                Text(record.timestamp, style: .time)
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Button(viewModel.copiedRecordID == record.id ? "Copied" : "Copy") {
                    viewModel.copyToPasteboard(record.finalText, recordID: record.id)
                }
                .controlSize(.mini)
            }

            Text(record.finalText)
                .font(.body)
                .textSelection(.enabled)

            if record.rawText != record.finalText {
                Text("Raw: \(record.rawText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: - 6. Updates

    private var updatesSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Updates", systemImage: "arrow.triangle.2.circlepath")
                        .font(.headline)
                    Spacer()
                    let color: Color = updateState.hasAvailableUpdate ? .blue : .green
                    Text(updateState.statusLabel)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(color.opacity(0.15))
                        .foregroundStyle(color)
                        .clipShape(Capsule())
                }

                HStack {
                    Text("Version \(updateState.currentVersion)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let available = updateState.availableVersion {
                        Button("Update to v\(available)…") {
                            onCheckForUpdates()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!updateState.canCheckForUpdates)
                    } else {
                        Button("Check for Updates…") {
                            onCheckForUpdates()
                        }
                        .controlSize(.small)
                        .disabled(!updateState.canCheckForUpdates)
                    }
                }

                Toggle(
                    "Automatically check for updates",
                    isOn: Binding(
                        get: { updateState.automaticallyChecksForUpdates },
                        set: { newValue in
                            updateState.automaticallyChecksForUpdates = newValue
                            onToggleAutomaticChecks(newValue)
                        }
                    )
                )
                .font(.subheadline)
                .disabled(!updateState.canCheckForUpdates)
            }
            .padding(4)
        }
    }

    private func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Hotkey Recorder

private struct HotkeyRecorderRow: View {
    let title: String
    @Binding var combo: KeyCombo
    let defaultCombo: KeyCombo
    let isRecording: Bool
    let onStartRecording: () -> Void
    let onStopRecording: () -> Void

    var body: some View {
        HStack {
            Text(title)
                .font(.subheadline)

            Spacer()

            Text(isRecording ? "Press keys… (Esc to cancel)" : combo.displayString)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isRecording ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))

            Button(isRecording ? "Cancel" : "Record") {
                if isRecording {
                    onStopRecording()
                } else {
                    onStartRecording()
                }
            }
            .controlSize(.small)

            Button("Reset") {
                if isRecording {
                    onStopRecording()
                }
                combo = defaultCombo
            }
            .controlSize(.small)
            .disabled(combo == defaultCombo)
        }
    }
}
