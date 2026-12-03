import AppKit
import ApplicationServices
import Combine
import Foundation
import SwiftUI
import WhisperFlow

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var onReopenMainWindow: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            onReopenMainWindow?()
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }
}

@MainActor
final class AppCoordinator: ObservableObject {
    let appState: AppState
    let updateDriver: SparkleUpdateDriver
    private let workerBridge: WorkerBridge
    private let hotkeyMonitor: HotkeyMonitor
    private let pillController: FloatingPillController
    private let audioDucker = SystemAudioDucker()

    @Published var transientError: String?
    @Published private(set) var hotkeyTapActive = false
    @Published var selectedSection: SidebarSection = .home
    @Published var selectedSettingsTab: SettingsTab = .indicator

    private var cancellables: Set<AnyCancellable> = []
    private var errorDismissTask: Task<Void, Never>?
    private var accessibilityRecoveryTimer: Timer?
    private var hotkeyCaptureActive = false
    private var pendingDuckingForCurrentRecording = false

    init(appState: AppState = AppState()) {
        self.appState = appState
        self.updateDriver = SparkleUpdateDriver()
        self.workerBridge = WorkerBridge(executableURL: Self.resolveWorkerExecutableURL())
        self.hotkeyMonitor = HotkeyMonitor(
            hold: appState.holdHotkey,
            toggle: appState.toggleHotkey,
            pasteLast: appState.pasteLastHotkey
        )
        self.pillController = FloatingPillController()
        self.pillController.applySettings(appState.equalizerSettings)

        wireCallbacks()
        observeSettings()
        observeTermination()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.workerBridge.start()
            self.hotkeyTapActive = self.hotkeyMonitor.start()
            self.updateAccessibilityRecoveryTimer()
            self.syncPill()
        }
    }

    static func resolveWorkerExecutableURL() -> URL? {
        let fm = FileManager.default

        let bundleHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/whisper-worker")
        if fm.isExecutableFile(atPath: bundleHelper.path) {
            return bundleHelper
        }

        for envKey in ["WHISPERFLOW_WORKER_PATH", "WHISPER_WORKER_PATH"] {
            if let envPath = ProcessInfo.processInfo.environment[envKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !envPath.isEmpty,
               fm.isExecutableFile(atPath: envPath)
            {
                return URL(fileURLWithPath: envPath)
            }
        }

        let searchBases: [URL] = [
            URL(fileURLWithPath: fm.currentDirectoryPath),
            Bundle.main.executableURL?.deletingLastPathComponent(),
        ].compactMap { $0 }

        for base in searchBases {
            var dir = base.standardizedFileURL
            for _ in 0..<6 {
                for relative in ["target/release/whisper-worker", "target/debug/whisper-worker"] {
                    let candidate = dir.appendingPathComponent(relative)
                    if fm.isExecutableFile(atPath: candidate.path) {
                        return candidate
                    }
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path {
                    break
                }
                dir = parent
            }
        }

        return nil
    }

    func loadModelIfReady(_ model: ASRModelID) {
        guard appState.workerReady else { return }
        guard AppState.isModelDownloaded(model) else { return }
        guard appState.loadedModel != model else { return }

        appState.loadedModel = nil
        appState.isModelLoading = true
        syncPill()
        workerBridge.send(.loadModel(model: model))
    }

    func downloadLocalLLM() {
        guard appState.workerReady else { return }
        guard appState.localLLMDownloadProgress == nil else { return }
        appState.lastError = nil
        appState.localLLMDownloadProgress = 0.0
        workerBridge.send(.downloadLocalLLM(
            url: AppState.localLLMDownloadURL,
            filename: AppState.localLLMFilename
        ))
    }

    func deleteLocalLLM() {
        workerBridge.send(.deleteLocalLLM(filename: AppState.localLLMFilename))
    }

    func pasteLastTranscription(fromAppUI: Bool = false) {
        guard let latest = appState.history.first?.finalText,
              !latest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            showTransientError("История переводов пуста")
            return
        }
        pasteText(latest, fromAppUI: fromAppUI)
    }

    func pasteText(_ text: String, fromAppUI: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if fromAppUI && NSApp.isActive {
            NSApp.hide(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                PasteInjector.inject(text: text)
            }
        } else {
            PasteInjector.inject(text: text)
        }
    }

    func restartHotkeyMonitorIfNeeded() {
        guard !hotkeyCaptureActive else { return }
        if !hotkeyTapActive {
            hotkeyTapActive = hotkeyMonitor.start()
        }
        updateAccessibilityRecoveryTimer()
    }

    func setHotkeyCaptureActive(_ active: Bool) {
        hotkeyCaptureActive = active
        if active {
            if hotkeyTapActive {
                hotkeyMonitor.stop()
                hotkeyTapActive = false
            }
            if hotkeyMonitor.currentPhase != .idle || appState.phase.isRecording {
                hotkeyMonitor.resetToIdle()
                if appState.phase.isRecording {
                    pendingDuckingForCurrentRecording = false
                    audioDucker.endDucking()
                    workerBridge.send(.cancelRecording)
                }
                appState.phase = .idle
                appState.processingState = nil
                appState.audioLevel = 0
                syncPill()
            }
        } else {
            if !hotkeyTapActive {
                hotkeyTapActive = hotkeyMonitor.start()
            }
        }
        updateAccessibilityRecoveryTimer()
    }

    func shutdown() {
        audioDucker.restoreImmediately()
        stopAccessibilityRecoveryTimer()
        errorDismissTask?.cancel()
        pillController.hide()
        hotkeyMonitor.stop()
        workerBridge.stop()
    }

    private func updateAccessibilityRecoveryTimer() {
        if !hotkeyTapActive && !hotkeyCaptureActive {
            guard accessibilityRecoveryTimer == nil else { return }
            accessibilityRecoveryTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard !self.hotkeyTapActive, !self.hotkeyCaptureActive else {
                        self.stopAccessibilityRecoveryTimer()
                        return
                    }
                    if AXIsProcessTrusted() {
                        self.restartHotkeyMonitorIfNeeded()
                    }
                }
            }
        } else {
            stopAccessibilityRecoveryTimer()
        }
    }

    private func stopAccessibilityRecoveryTimer() {
        accessibilityRecoveryTimer?.invalidate()
        accessibilityRecoveryTimer = nil
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        workerBridge.onEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleWorkerEvent(event)
            }
        }

        workerBridge.onUnexpectedExit = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.handleUnexpectedWorkerExit(status: status)
            }
        }

        hotkeyMonitor.onAction = { [weak self] action in
            Task { @MainActor [weak self] in
                self?.handleHotkeyAction(action)
            }
        }
    }

    private func observeSettings() {
        appState.$holdHotkey
            .dropFirst()
            .sink { [weak self] newHold in
                guard let self else { return }
                self.applyUpdatedHotkeys(
                    hold: newHold,
                    toggle: self.appState.toggleHotkey,
                    pasteLast: self.appState.pasteLastHotkey
                )
            }
            .store(in: &cancellables)

        appState.$toggleHotkey
            .dropFirst()
            .sink { [weak self] newToggle in
                guard let self else { return }
                self.applyUpdatedHotkeys(
                    hold: self.appState.holdHotkey,
                    toggle: newToggle,
                    pasteLast: self.appState.pasteLastHotkey
                )
            }
            .store(in: &cancellables)

        appState.$pasteLastHotkey
            .dropFirst()
            .sink { [weak self] newPasteLast in
                guard let self else { return }
                self.applyUpdatedHotkeys(
                    hold: self.appState.holdHotkey,
                    toggle: self.appState.toggleHotkey,
                    pasteLast: newPasteLast
                )
            }
            .store(in: &cancellables)

        appState.$equalizerSettings
            .dropFirst()
            .sink { [weak self] newSettings in
                self?.pillController.applySettings(newSettings)
            }
            .store(in: &cancellables)

        appState.$llmProvider
            .dropFirst()
            .sink { [weak self] provider in
                if provider == .cloud {
                    self?.workerBridge.send(.unloadLocalLLM)
                }
            }
            .store(in: &cancellables)

        appState.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        updateDriver.state.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    private func observeTermination() {
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.shutdown()
            }
            .store(in: &cancellables)
    }

    private func applyUpdatedHotkeys(hold: KeyCombo, toggle: KeyCombo, pasteLast: KeyCombo) {
        hotkeyMonitor.updateBindings(hold: hold, toggle: toggle, pasteLast: pasteLast)
        if hotkeyMonitor.currentPhase != .idle {
            hotkeyMonitor.resetToIdle()
            if appState.phase.isRecording {
                workerBridge.send(.cancelRecording)
            }
            appState.phase = .idle
            appState.processingState = nil
            appState.audioLevel = 0
            syncPill()
        }
    }

    private func handleWorkerEvent(_ event: WorkerEvent) {
        appState.handleWorkerEvent(event)

        switch event {
        case .ready:
            clearTransientError()
            loadModelIfReady(appState.activeModel)

        case .downloadProgress(let model, let downloadedBytes, let totalBytes):
            if let totalBytes, totalBytes > 0, downloadedBytes >= totalBytes,
               model == appState.activeModel, appState.loadedModel == nil
            {
                loadModelIfReady(model)
            }

        case .result(_, let finalText, _, _, _, _):
            hotkeyMonitor.notifyProcessingFinished()
            if !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                PasteInjector.inject(text: finalText)
            }

        case .error(let message):
            pendingDuckingForCurrentRecording = false
            audioDucker.endDucking()
            hotkeyMonitor.resetToIdle()
            appState.phase = .idle
            appState.processingState = nil
            appState.audioLevel = 0
            showTransientError(message)

        case .audioLevel:
            triggerPendingDuckingIfNeeded()

        case .pong, .modelLoaded, .stateChanged, .localLLMDownloadProgress, .localLLMReady, .localLLMDeleted:
            break
        }

        syncPill()
    }

    private func triggerPendingDuckingIfNeeded() {
        guard pendingDuckingForCurrentRecording, appState.phase.isRecording else { return }
        pendingDuckingForCurrentRecording = false
        let eq = appState.equalizerSettings
        audioDucker.beginDucking(
            mode: eq.audioDuckingMode,
            duckingLevel: eq.duckingLevel,
            delayMs: 0
        )
    }

    private func handleUnexpectedWorkerExit(status: Int32) {
        pendingDuckingForCurrentRecording = false
        audioDucker.endDucking()
        hotkeyMonitor.resetToIdle()
        appState.handleUnexpectedWorkerExit(status: status)
        if let message = appState.lastError {
            showTransientError(message)
        }
        syncPill()
    }

    private func handleHotkeyAction(_ action: HotkeyAction) {
        switch action {
        case .startRecording:
            if appState.isModelLoading {
                hotkeyMonitor.resetToIdle()
                syncPill()
                return
            }
            workerBridge.send(.startRecording)
            clearTransientError()
            let eq = appState.equalizerSettings
            SoundFeedbackPlayer.shared.play(eq.startSound)
            if eq.audioDuckingMode == .mute && eq.startSound != .none {
                pendingDuckingForCurrentRecording = false
                audioDucker.beginDucking(
                    mode: eq.audioDuckingMode,
                    duckingLevel: eq.duckingLevel,
                    delayMs: 75
                )
            } else if eq.audioDuckingMode != .off {
                pendingDuckingForCurrentRecording = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.triggerPendingDuckingIfNeeded()
                }
            }
            appState.phase = hotkeyMonitor.currentPhase
            appState.processingState = nil
            appState.audioLevel = 0
            appState.audioBands = Array(repeating: 0, count: 7)

        case .stopRecording:
            pendingDuckingForCurrentRecording = false
            audioDucker.endDucking()
            appState.phase = .processing
            appState.processingState = .transcribing
            appState.audioLevel = 0
            appState.audioBands = Array(repeating: 0, count: 7)
            let llmConfig = appState.makeLLMConfig(apiKey: KeychainStore.loadAPIKey())
            workerBridge.send(.stopRecording(llm: llmConfig))

        case .cancelRecording:
            pendingDuckingForCurrentRecording = false
            audioDucker.endDucking()
            appState.phase = .idle
            appState.processingState = nil
            appState.audioLevel = 0
            appState.audioBands = Array(repeating: 0, count: 7)
            workerBridge.send(.cancelRecording)

        case .pasteLast:
            pasteLastTranscription(fromAppUI: false)
            return

        case .none:
            return
        }

        syncPill()
    }

    private func showTransientError(_ message: String, durationSeconds: UInt64 = 4) {
        transientError = message
        errorDismissTask?.cancel()
        errorDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: durationSeconds * 1_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.transientError = nil
            self.syncPill()
        }
    }

    private func clearTransientError() {
        errorDismissTask?.cancel()
        errorDismissTask = nil
        transientError = nil
    }

    private func syncPill() {
        pillController.update(
            phase: appState.phase,
            processingState: appState.processingState,
            audioLevel: appState.audioLevel,
            audioBands: appState.audioBands,
            loadingModelName: appState.isModelLoading ? "WhisperFlow" : nil,
            transientError: transientError
        )
    }

    var statusDescription: String {
        switch appState.phase {
        case .recordingHold, .recordingToggle:
            return "Слушаю…"
        case .processing:
            switch appState.processingState {
            case .polishing:
                return "Обрабатываю…"
            case .transcribing, .none:
                return "Распознаю…"
            }
        case .idle:
            if !hotkeyTapActive && !hotkeyCaptureActive {
                return "Требуется Accessibility"
            }
            if appState.isModelLoading {
                return "Загрузка…"
            }
            if appState.loadedModel != nil {
                return "Готов к диктовке"
            }
            if !appState.workerReady {
                return "Запуск…"
            }
            return "Не готов"
        }
    }
}

@main
struct WhisperFlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var coordinator = AppCoordinator()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("WhisperFlow", id: "main") {
            MainWindowView(
                appState: coordinator.appState,
                updateState: coordinator.updateDriver.state,
                selectedSection: $coordinator.selectedSection,
                selectedSettingsTab: $coordinator.selectedSettingsTab,
                statusDescription: coordinator.statusDescription,
                hotkeyTapActive: coordinator.hotkeyTapActive,
                onPermissionsRefreshed: {
                    coordinator.restartHotkeyMonitorIfNeeded()
                },
                onHotkeyCaptureActiveChanged: { active in
                    coordinator.setHotkeyCaptureActive(active)
                },
                onPasteLast: {
                    coordinator.pasteLastTranscription(fromAppUI: true)
                },
                onPasteText: { text in
                    coordinator.pasteText(text, fromAppUI: true)
                },
                onDownloadLocalLLM: {
                    coordinator.downloadLocalLLM()
                },
                onDeleteLocalLLM: {
                    coordinator.deleteLocalLLM()
                },
                onCheckForUpdates: {
                    coordinator.updateDriver.checkForUpdates()
                },
                onToggleAutomaticChecks: { enabled in
                    coordinator.updateDriver.setAutomaticallyChecksForUpdates(enabled)
                }
            )
            .onAppear {
                appDelegate.onReopenMainWindow = {
                    openWindow(id: "main")
                }
            }
        }
        .defaultSize(width: 880, height: 620)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Проверить обновления…") {
                    coordinator.updateDriver.checkForUpdates()
                }
                .disabled(!coordinator.updateDriver.state.canCheckForUpdates)
            }

            CommandGroup(replacing: .appSettings) {
                Button("Настройки…") {
                    coordinator.selectedSection = .settings
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Вставить последний перевод") {
                    coordinator.pasteLastTranscription(fromAppUI: true)
                }
                .keyboardShortcut("z", modifiers: [.option, .shift])
                .disabled(coordinator.appState.history.isEmpty)
            }

            CommandGroup(after: .sidebar) {
                Button("Главная") {
                    coordinator.selectedSection = .home
                    openWindow(id: "main")
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("История") {
                    coordinator.selectedSection = .history
                    openWindow(id: "main")
                }
                .keyboardShortcut("2", modifiers: .command)

                Button("Словарь") {
                    coordinator.selectedSection = .dictionary
                    openWindow(id: "main")
                }
                .keyboardShortcut("3", modifiers: .command)
            }
        }
    }
}
