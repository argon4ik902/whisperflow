import AppKit
import ApplicationServices
import AVFoundation
import SwiftUI

enum HotkeySlot: Equatable, Sendable {
    case hold
    case toggle
    case pasteLast
}

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var microphoneStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var accessibilityGranted: Bool = AXIsProcessTrusted()
    @Published var activeRecorderSlot: HotkeySlot?
    @Published var previewVoiceActive: Bool = true

    private var hotkeyMonitorToken: Any?
    private var pendingModifierMask: UInt64 = 0
    private var activeCaptureCompletion: (@MainActor (KeyCombo) -> Void)?
    private var activeCaptureStateChanged: ((Bool) -> Void)?

    func refreshPermissions(onRefreshed: () -> Void) {
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        accessibilityGranted = AXIsProcessTrusted()
        onRefreshed()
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
    @Binding private var selectedTab: SettingsTab
    @StateObject private var viewModel = SettingsViewModel()

    private let onPermissionsRefreshed: () -> Void
    private let onHotkeyCaptureActiveChanged: (Bool) -> Void
    private let onDownloadLocalLLM: () -> Void
    private let onDeleteLocalLLM: () -> Void
    private let onCheckForUpdates: () -> Void
    private let onToggleAutomaticChecks: (Bool) -> Void

    public init(
        appState: AppState,
        updateState: UpdateState = UpdateState(),
        selectedTab: Binding<SettingsTab> = .constant(.indicator),
        onPermissionsRefreshed: @escaping () -> Void = {},
        onHotkeyCaptureActiveChanged: @escaping (Bool) -> Void = { _ in },
        onDownloadLocalLLM: @escaping () -> Void = {},
        onDeleteLocalLLM: @escaping () -> Void = {},
        onCheckForUpdates: @escaping () -> Void = {},
        onToggleAutomaticChecks: @escaping (Bool) -> Void = { _ in }
    ) {
        self.appState = appState
        self.updateState = updateState
        self._selectedTab = selectedTab
        self.onPermissionsRefreshed = onPermissionsRefreshed
        self.onHotkeyCaptureActiveChanged = onHotkeyCaptureActiveChanged
        self.onDownloadLocalLLM = onDownloadLocalLLM
        self.onDeleteLocalLLM = onDeleteLocalLLM
        self.onCheckForUpdates = onCheckForUpdates
        self.onToggleAutomaticChecks = onToggleAutomaticChecks
    }

    public var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Настройки")
                    .font(.title2.bold())

                Picker("Раздел настроек", selection: $selectedTab) {
                    ForEach(SettingsTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            Divider()

            Group {
                switch selectedTab {
                case .indicator:
                    indicatorTab
                case .hotkeys:
                    hotkeysTab
                case .permissions:
                    permissionsTab
                case .ai:
                    aiTab
                case .updates:
                    updatesTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            viewModel.refreshPermissions(onRefreshed: onPermissionsRefreshed)
        }
        .onChange(of: selectedTab) { _, _ in
            viewModel.stopHotkeyRecording()
        }
        .onDisappear {
            viewModel.stopHotkeyRecording()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            viewModel.refreshPermissions(onRefreshed: onPermissionsRefreshed)
        }
    }

    // MARK: - 0. Indicator & Sound

    private static let barColorPresets: [(String, String)] = [
        ("Белый", "#FFFFFF"),
        ("Голубой", "#38BDF8"),
        ("Мята", "#4ADE80"),
        ("Розовый", "#F472B6"),
        ("Янтарь", "#FBBF24"),
    ]

    private static let bgColorPresets: [(String, String)] = [
        ("Чёрный", "#000000"),
        ("Графит", "#1C1C1E"),
        ("Ночь", "#0F172A"),
        ("Индиго", "#1E1B4B"),
    ]

    private var indicatorTab: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.secondary.opacity(0.14),
                                        Color.secondary.opacity(0.06),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(height: 92)

                        EqualizerPreviewPill(
                            settings: appState.equalizerSettings,
                            isSimulatingVoice: viewModel.previewVoiceActive
                        )
                    }

                    HStack {
                        Toggle("Демо-анимация голоса", isOn: $viewModel.previewVoiceActive)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        Spacer()
                        Button("Сбросить") {
                            appState.equalizerSettings = .default
                        }
                        .controlSize(.small)
                        .disabled(appState.equalizerSettings == .default)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Предпросмотр")
            }

            Section("Эквалайзер") {
                Picker("Стиль", selection: $appState.equalizerSettings.style) {
                    ForEach(EqualizerStyle.allCases) { style in
                        Label(style.displayName, systemImage: style.systemImage).tag(style)
                    }
                }

                HStack {
                    Text("Размер")
                    Slider(value: $appState.equalizerSettings.scale, in: 0.75...1.6, step: 0.05)
                    Text("\(Int((appState.equalizerSettings.scale * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .trailing)
                }

                HStack {
                    Text("Чувствительность к голосу")
                    Slider(value: $appState.equalizerSettings.sensitivity, in: 0.5...2.5, step: 0.1)
                    Text(String(format: "%.1f×", appState.equalizerSettings.sensitivity))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .trailing)
                }
            }

            Section("Цвета и фон") {
                HStack(spacing: 8) {
                    Text("Цвет волн")
                    Spacer()
                    ForEach(Self.barColorPresets, id: \.1) { name, hex in
                        colorSwatch(hex: hex, isSelected: appState.equalizerSettings.barColorHex.caseInsensitiveCompare(hex) == .orderedSame, help: name) {
                            appState.equalizerSettings.barColorHex = hex
                        }
                    }
                    ColorPicker(
                        "",
                        selection: Binding(
                            get: { appState.equalizerSettings.barColor },
                            set: { newColor in
                                if let hex = newColor.toHexString() {
                                    appState.equalizerSettings.barColorHex = hex
                                }
                            }
                        ),
                        supportsOpacity: false
                    )
                    .labelsHidden()
                }

                HStack(spacing: 8) {
                    Text("Цвет фона")
                    Spacer()
                    ForEach(Self.bgColorPresets, id: \.1) { name, hex in
                        colorSwatch(hex: hex, isSelected: appState.equalizerSettings.backgroundColorHex.caseInsensitiveCompare(hex) == .orderedSame, help: name) {
                            appState.equalizerSettings.backgroundColorHex = hex
                        }
                    }
                    ColorPicker(
                        "",
                        selection: Binding(
                            get: { Color(hex: appState.equalizerSettings.backgroundColorHex) ?? .black },
                            set: { newColor in
                                if let hex = newColor.toHexString() {
                                    appState.equalizerSettings.backgroundColorHex = hex
                                }
                            }
                        ),
                        supportsOpacity: false
                    )
                    .labelsHidden()
                }

                HStack {
                    Text("Плотность фона")
                    Slider(value: $appState.equalizerSettings.backgroundOpacity, in: 0.4...1.0, step: 0.05)
                    Text("\(Int((appState.equalizerSettings.backgroundOpacity * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .trailing)
                }
            }

            Section("Звук") {
                HStack {
                    Picker("Звук старта диктовки", selection: Binding(
                        get: { appState.equalizerSettings.startSound },
                        set: { newSound in
                            appState.equalizerSettings.startSound = newSound
                            SoundFeedbackPlayer.shared.play(newSound)
                        }
                    )) {
                        ForEach(DictationSound.allCases) { sound in
                            Text(sound.displayName).tag(sound)
                        }
                    }

                    Button("Прослушать") {
                        SoundFeedbackPlayer.shared.play(appState.equalizerSettings.startSound)
                    }
                    .controlSize(.small)
                    .disabled(appState.equalizerSettings.startSound == .none)
                }

                Picker("Фоновый звук при диктовке", selection: $appState.equalizerSettings.audioDuckingMode) {
                    ForEach(AudioDuckingMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                if appState.equalizerSettings.audioDuckingMode == .duck {
                    HStack {
                        Text("Громкость фона")
                        Slider(value: $appState.equalizerSettings.duckingLevel, in: 0.05...0.40, step: 0.01)
                        Text("\(Int((appState.equalizerSettings.duckingLevel * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func colorSwatch(hex: String, isSelected: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle()
                .fill(Color(hex: hex) ?? .white)
                .frame(width: 18, height: 18)
                .overlay(
                    Circle()
                        .stroke(Color.primary.opacity(0.25), lineWidth: 1)
                )
                .overlay(
                    Circle()
                        .stroke(Color.accentColor, lineWidth: isSelected ? 2 : 0)
                        .padding(-2)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - 1. Hotkeys

    private var hotkeysTab: some View {
        Form {
            Section {
                HotkeyRecorderRow(
                    title: "Удерживать для диктовки",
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
                    title: "Переключатель диктовки",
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

                HotkeyRecorderRow(
                    title: "Вставить последний перевод",
                    combo: $appState.pasteLastHotkey,
                    defaultCombo: .defaultPasteLast,
                    isRecording: viewModel.activeRecorderSlot == .pasteLast,
                    onStartRecording: {
                        viewModel.startHotkeyRecording(
                            slot: .pasteLast,
                            onCaptureActiveChanged: onHotkeyCaptureActiveChanged
                        ) { captured in
                            appState.pasteLastHotkey = captured
                        }
                    },
                    onStopRecording: {
                        viewModel.stopHotkeyRecording()
                    }
                )
            } header: {
                Text("Глобальные сочетания клавиш")
            } footer: {
                Text("Для клавиши Fn: Системные настройки → Клавиатура → Нажатие 🌐: «Ничего не делать».")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 2. Permissions

    private var permissionsTab: some View {
        let micGranted = viewModel.microphoneStatus == .authorized

        return Form {
            Section {
                HStack {
                    permissionBadge(title: "Микрофон", granted: micGranted)
                    Spacer()
                    if viewModel.microphoneStatus == .notDetermined {
                        Button("Запросить доступ") {
                            AVCaptureDevice.requestAccess(for: .audio) { _ in
                                Task { @MainActor in
                                    viewModel.refreshPermissions(onRefreshed: onPermissionsRefreshed)
                                }
                            }
                        }
                        .controlSize(.small)
                    }
                    if !micGranted {
                        Button("Открыть настройки") {
                            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                        }
                        .controlSize(.small)
                    }
                }

                HStack {
                    permissionBadge(title: "Универсальный доступ (Accessibility)", granted: viewModel.accessibilityGranted)
                    Spacer()
                    if !viewModel.accessibilityGranted {
                        Button("Открыть настройки") {
                            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                        }
                        .controlSize(.small)
                    }
                }

                HStack {
                    Spacer()
                    Button("Обновить статус") {
                        viewModel.refreshPermissions(onRefreshed: onPermissionsRefreshed)
                    }
                    .controlSize(.small)
                }
            } header: {
                Text("Доступ к системе")
            } footer: {
                Text("Микрофон нужен для записи голоса, а Универсальный доступ — для глобальных хоткеев и автоматической вставки текста.")
            }
        }
        .formStyle(.grouped)
    }

    private func permissionBadge(title: String, granted: Bool) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(granted ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(title)
            Text(granted ? "Выдано" : "Не выдано")
                .font(.caption)
                .foregroundStyle(granted ? .green : .orange)
        }
    }

    // MARK: - 3. AI Settings

    private var aiTab: some View {
        Form {
            Section("Источник обработки") {
                Picker("Режим", selection: $appState.llmProvider) {
                    ForEach(LLMProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("Локальная модель (\(AppState.localLLMDisplayName))") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AppState.localLLMFilename)
                            .font(.subheadline)
                        Text(
                            appState.isLocalLLMInstalled
                                ? "Установлена • Оффлайн (Metal GPU, без thinking)"
                                : "Не установлена (\(AppState.localLLMSizeLabel))"
                        )
                        .font(.caption)
                        .foregroundStyle(appState.isLocalLLMInstalled ? .green : .secondary)
                    }

                    Spacer()

                    if appState.isLocalLLMInstalled {
                        Button("Удалить", role: .destructive) {
                            onDeleteLocalLLM()
                        }
                        .controlSize(.small)
                    } else if appState.localLLMDownloadProgress == nil {
                        Button("Установить") {
                            onDownloadLocalLLM()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!appState.workerReady)
                    }
                }

                if let progress = appState.localLLMDownloadProgress {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: progress, total: 1.0)
                        Text("Загрузка: \(Int((progress * 100).rounded()))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Облачный API (DeepSeek / OpenAI)") {
                TextField("Base URL", text: $appState.llmBaseURL, prompt: Text(AppState.defaultLLMBaseURL))
                TextField("Модель", text: $appState.llmModel, prompt: Text(AppState.defaultLLMModel))
            }

            Section {
                TextEditor(text: $appState.systemPrompt)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 110)

                HStack {
                    Text("Общий промпт для локальной модели и облачного API. Режим thinking у Qwen3 отключён автоматически.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Сбросить по умолчанию") {
                        appState.systemPrompt = AppState.defaultSystemPrompt
                    }
                    .controlSize(.small)
                }
            } header: {
                Text("Системный промпт")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 4. Updates

    private var updatesTab: some View {
        Form {
            Section("Версия приложения") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("WhisperFlow \(updateState.currentVersion)")
                            .font(.headline)
                        Text(updateState.statusLabel)
                            .font(.caption)
                            .foregroundStyle(updateState.hasAvailableUpdate ? Color.accentColor : .secondary)
                    }

                    Spacer()

                    if let available = updateState.availableVersion {
                        Button("Обновить до v\(available)…") {
                            onCheckForUpdates()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!updateState.canCheckForUpdates)
                    } else {
                        Button("Проверить обновления…") {
                            onCheckForUpdates()
                        }
                        .disabled(!updateState.canCheckForUpdates)
                    }
                }

                Toggle(
                    "Автоматически проверять обновления",
                    isOn: Binding(
                        get: { updateState.automaticallyChecksForUpdates },
                        set: { newValue in
                            updateState.automaticallyChecksForUpdates = newValue
                            onToggleAutomaticChecks(newValue)
                        }
                    )
                )
                .disabled(!updateState.canCheckForUpdates)
            }
        }
        .formStyle(.grouped)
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

            Spacer()

            Text(isRecording ? "Нажмите клавиши… (Esc — отмена)" : combo.displayString)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isRecording ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))

            Button(isRecording ? "Отмена" : "Записать") {
                if isRecording {
                    onStopRecording()
                } else {
                    onStartRecording()
                }
            }
            .controlSize(.small)

            Button("Сброс") {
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
