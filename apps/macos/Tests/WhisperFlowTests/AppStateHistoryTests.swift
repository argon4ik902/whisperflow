import Foundation
import Testing
@testable import WhisperFlow

@Suite("AppStateHistoryTests")
@MainActor
struct AppStateHistoryTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "com.whisperflow.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test("History caps at 20 items newest first")
    func testHistoryCapsAtTwentyNewestFirst() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(defaults: defaults)
        for i in 1...25 {
            state.appendHistory(
                DictationRecord(
                    id: UUID(),
                    timestamp: Date(timeIntervalSince1970: TimeInterval(i)),
                    model: i.isMultiple(of: 2) ? .gigaamMultilingualV2 : .gigaamV4,
                    rawText: "raw \(i)",
                    finalText: "final \(i)",
                    asrMs: UInt64(i * 10),
                    llmMs: nil,
                    llmFallbackReason: nil
                )
            )
        }

        #expect(state.history.count == 20)
        #expect(state.history.first?.rawText == "raw 25")
        #expect(state.history.last?.rawText == "raw 6")
    }

    @Test("Settings persist via UserDefaults")
    func testSettingsPersistViaUserDefaults() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = AppState(defaults: defaults)
        #expect(first.llmBaseURL == "https://api.deepseek.com/v1")
        #expect(first.llmModel == "deepseek-chat")
        #expect(first.activeModel == .gigaamV4)
        #expect(first.holdHotkey == .defaultHold)
        #expect(first.toggleHotkey == .defaultToggle)

        first.activeModel = .gigaamMultilingualV2
        first.llmEnabled = true
        first.llmBaseURL = "https://openrouter.ai/api/v1"
        first.llmModel = "deepseek/deepseek-chat"
        first.systemPrompt = "Custom prompt"
        first.glossary = ["ClickHouse", "Airflow", "DAG"]
        first.holdHotkey = KeyCombo(keyCode: nil, modifierFlagsRawValue: KeyCombo.optionModifierMask)
        first.toggleHotkey = KeyCombo(keyCode: 49, modifierFlagsRawValue: KeyCombo.commandModifierMask)

        let reloaded = AppState(defaults: defaults)
        #expect(reloaded.activeModel == .gigaamV4)
        #expect(reloaded.llmEnabled)
        #expect(reloaded.llmBaseURL == "https://openrouter.ai/api/v1")
        #expect(reloaded.llmModel == "deepseek/deepseek-chat")
        #expect(reloaded.systemPrompt == "Custom prompt")
        #expect(reloaded.glossary == ["ClickHouse", "Airflow", "DAG"])
        #expect(reloaded.holdHotkey == KeyCombo(keyCode: nil, modifierFlagsRawValue: KeyCombo.optionModifierMask))
        #expect(reloaded.toggleHotkey == KeyCombo(keyCode: 49, modifierFlagsRawValue: KeyCombo.commandModifierMask))
    }

    @Test("Unexpected exit resets phase and surfaces error")
    func testUnexpectedExitResetsPhaseAndSurfacesError() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(defaults: defaults)
        state.phase = .processing
        state.processingState = .transcribing
        state.audioLevel = 0.7
        state.workerReady = true

        state.handleUnexpectedWorkerExit(status: 1)

        #expect(state.phase == .idle)
        #expect(state.processingState == nil)
        #expect(state.audioLevel == 0)
        #expect(!state.workerReady)
        #expect(state.lastError != nil)
    }

    @Test("Worker events update processing state and append result to history")
    func testWorkerEventsUpdateStateAndAppendResult() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(defaults: defaults)
        state.handleWorkerEvent(.ready)
        #expect(state.workerReady)

        state.handleWorkerEvent(.modelLoaded(model: .gigaamV4, loadMs: 320))
        #expect(state.loadedModel == .gigaamV4)

        state.handleWorkerEvent(.audioLevel(rms: 0.42))
        #expect(state.audioLevel == 0.42)

        state.handleWorkerEvent(.stateChanged(state: .transcribing))
        #expect(state.phase == .processing)
        #expect(state.processingState == .transcribing)

        state.handleWorkerEvent(.stateChanged(state: .polishing))
        #expect(state.processingState == .polishing)

        state.handleWorkerEvent(.result(
            rawText: "сырой текст",
            finalText: "Готовый текст.",
            model: .gigaamV4,
            asrMs: 140,
            llmMs: 280,
            llmFallbackReason: nil
        ))

        #expect(state.phase == .idle)
        #expect(state.processingState == nil)
        #expect(state.audioLevel == 0)
        #expect(state.history.count == 1)
        #expect(state.history.first?.finalText == "Готовый текст.")
    }

    @Test("Worker error and unexpected exit clear in-flight download progress")
    @MainActor
    func errorAndUnexpectedExitClearDownloadProgress() {
        let suiteName = "com.whisperflow.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(defaults: defaults)
        state.handleWorkerEvent(.downloadProgress(model: .gigaamV4, downloadedBytes: 50, totalBytes: 100))
        #expect(state.downloadProgressByModel[.gigaamV4] == 0.5)

        state.handleWorkerEvent(.error(message: "network timeout"))
        #expect(state.downloadProgressByModel.isEmpty)

        state.handleWorkerEvent(.downloadProgress(model: .gigaamMultilingualV2, downloadedBytes: 25, totalBytes: 100))
        #expect(state.downloadProgressByModel[.gigaamMultilingualV2] == 0.25)

        state.handleUnexpectedWorkerExit(status: 9)
        #expect(state.downloadProgressByModel.isEmpty)
    }

    @Test("Worker error while model is loading clears loadedModel and isModelLoading")
    @MainActor
    func errorWhileModelLoadingClearsLoadedModel() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(defaults: defaults)
        state.handleWorkerEvent(.modelLoaded(model: .gigaamV4, loadMs: 250))
        #expect(state.loadedModel == .gigaamV4)

        // Non-loading error preserves currently loaded model.
        state.handleWorkerEvent(.error(message: "transient mic error"))
        #expect(state.loadedModel == .gigaamV4)
        #expect(!state.isModelLoading)

        // Error while a model load is in flight clears both loadedModel and isModelLoading.
        state.isModelLoading = true
        state.handleWorkerEvent(.error(message: "failed to load model: manifest mismatch"))
        #expect(state.loadedModel == nil)
        #expect(!state.isModelLoading)
    }

    @Test("Dictionary add deduplicates case-insensitively and remove deletes term")
    func testGlossaryWordManagement() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(defaults: defaults)
        #expect(state.addGlossaryTerm("  ClickHouse  "))
        #expect(!state.addGlossaryTerm("clickhouse"))
        #expect(!state.addGlossaryTerm("   "))
        #expect(state.addGlossaryTerm("Kubernetes"))
        #expect(state.glossary == ["ClickHouse", "Kubernetes"])

        state.removeGlossaryTerm("ClickHouse")
        #expect(state.glossary == ["Kubernetes"])
    }
}
