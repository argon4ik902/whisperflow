import AppKit
import ApplicationServices
import Combine
import Foundation
import SwiftUI
import WhisperFlow

@MainActor
final class AppCoordinator: ObservableObject {
    let appState: AppState
    let updateDriver: SparkleUpdateDriver
    private let workerBridge: WorkerBridge
    private let hotkeyMonitor: HotkeyMonitor
    private let pillController: FloatingPillController

    @Published var transientError: String?
    @Published private(set) var hotkeyTapActive = false

    private var cancellables: Set<AnyCancellable> = []
    private var errorDismissTask: Task<Void, Never>?
    private var accessibilityRecoveryTimer: Timer?
    private var hotkeyCaptureActive = false

    init(appState: AppState = AppState()) {
        self.appState = appState
        self.updateDriver = SparkleUpdateDriver()
        self.workerBridge = WorkerBridge(executableURL: Self.resolveWorkerExecutableURL())
        self.hotkeyMonitor = HotkeyMonitor(
            hold: appState.holdHotkey,
            toggle: appState.toggleHotkey
        )
        self.pillController = FloatingPillController()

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

    func selectModel(_ model: ASRModelID) {
        if appState.activeModel != model {
            appState.activeModel = model
        }
        loadModelIfReady(model)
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

    func downloadModel(_ model: ASRModelID, manifestURL: String) {
        let trimmed = manifestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showTransientError("Manifest URL is required to download \(model.displayName).")
            return
        }
        appState.lastError = nil
        appState.downloadProgressByModel[model] = 0.0
        workerBridge.send(.downloadModel(model: model, manifestURL: trimmed))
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
                self.applyUpdatedHotkeys(hold: newHold, toggle: self.appState.toggleHotkey)
            }
            .store(in: &cancellables)

        appState.$toggleHotkey
            .dropFirst()
            .sink { [weak self] newToggle in
                guard let self else { return }
                self.applyUpdatedHotkeys(hold: self.appState.holdHotkey, toggle: newToggle)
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

    private func applyUpdatedHotkeys(hold: KeyCombo, toggle: KeyCombo) {
        hotkeyMonitor.updateBindings(hold: hold, toggle: toggle)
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
            hotkeyMonitor.resetToIdle()
            appState.phase = .idle
            appState.processingState = nil
            appState.audioLevel = 0
            showTransientError(message)

        case .pong, .modelLoaded, .audioLevel, .stateChanged:
            break
        }

        syncPill()
    }

    private func handleUnexpectedWorkerExit(status: Int32) {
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
            clearTransientError()
            appState.phase = hotkeyMonitor.currentPhase
            appState.processingState = nil
            appState.audioLevel = 0
            appState.audioBands = Array(repeating: 0, count: 7)
            workerBridge.send(.startRecording)

        case .stopRecording:
            appState.phase = .processing
            appState.processingState = .transcribing
            appState.audioLevel = 0
            appState.audioBands = Array(repeating: 0, count: 7)
            let llmConfig = appState.makeLLMConfig(apiKey: KeychainStore.loadAPIKey())
            workerBridge.send(.stopRecording(llm: llmConfig))

        case .cancelRecording:
            appState.phase = .idle
            appState.processingState = nil
            appState.audioLevel = 0
            appState.audioBands = Array(repeating: 0, count: 7)
            workerBridge.send(.cancelRecording)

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
            loadingModelName: appState.isModelLoading ? appState.activeModel.displayName : nil,
            transientError: transientError
        )
    }

    var menuBarIconName: String {
        switch appState.phase {
        case .idle:
            return "waveform"
        case .recordingHold, .recordingToggle:
            return "mic.fill"
        case .processing:
            return "ellipsis.circle"
        }
    }

    var statusDescription: String {
        switch appState.phase {
        case .recordingHold, .recordingToggle:
            return "Listening…"
        case .processing:
            switch appState.processingState {
            case .polishing:
                return "Polishing…"
            case .transcribing, .none:
                return "Transcribing…"
            }
        case .idle:
            if !hotkeyTapActive && !hotkeyCaptureActive {
                return "Accessibility permission required"
            }
            if appState.isModelLoading {
                return "Loading \(appState.activeModel.displayName)…"
            }
            if let loaded = appState.loadedModel {
                return "Ready (\(loaded.displayName))"
            }
            if !appState.workerReady {
                return "Starting worker…"
            }
            return "Idle (No model loaded)"
        }
    }
}

@main
struct WhisperFlowApp: App {
    @StateObject private var coordinator = AppCoordinator()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            Text(coordinator.statusDescription)
                .font(.caption)

            if let available = coordinator.updateDriver.state.availableVersion {
                Divider()

                Button("Update to v\(available)…") {
                    coordinator.updateDriver.checkForUpdates()
                }
            }

            Divider()

            Menu("ASR Model: \(coordinator.appState.activeModel.displayName)") {
                ForEach(ASRModelID.allCases) { model in
                    Button {
                        coordinator.selectModel(model)
                    } label: {
                        HStack {
                            Text(model.displayName)
                            if coordinator.appState.activeModel == model {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Toggle("LLM Post-Processing", isOn: Binding(
                get: { coordinator.appState.llmEnabled },
                set: { coordinator.appState.llmEnabled = $0 }
            ))

            Divider()

            Button("Open Settings…") {
                openWindow(id: "settings")
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut(",", modifiers: .command)

            Button("Check for Updates…") {
                coordinator.updateDriver.checkForUpdates()
            }
            .disabled(!coordinator.updateDriver.state.canCheckForUpdates)

            Button("Quit WhisperFlow") {
                coordinator.shutdown()
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        } label: {
            Image(systemName: coordinator.menuBarIconName)
        }

        Window("WhisperFlow Settings", id: "settings") {
            SettingsView(
                appState: coordinator.appState,
                updateState: coordinator.updateDriver.state,
                onSelectModel: { model in
                    coordinator.selectModel(model)
                },
                onDownloadModel: { model, manifestURL in
                    coordinator.downloadModel(model, manifestURL: manifestURL)
                },
                onLoadModel: { model in
                    coordinator.loadModelIfReady(model)
                },
                onPermissionsRefreshed: {
                    coordinator.restartHotkeyMonitorIfNeeded()
                },
                onHotkeyCaptureActiveChanged: { active in
                    coordinator.setHotkeyCaptureActive(active)
                },
                onCheckForUpdates: {
                    coordinator.updateDriver.checkForUpdates()
                },
                onToggleAutomaticChecks: { enabled in
                    coordinator.updateDriver.setAutomaticallyChecksForUpdates(enabled)
                }
            )
        }
        .windowResizability(.contentSize)
    }
}
