import Combine
import Foundation

public struct KeyCombo: Codable, Equatable, Sendable {
    public static let fnModifierMask: UInt64 = 0x0080_0000
    public static let controlModifierMask: UInt64 = 0x0004_0000
    public static let shiftModifierMask: UInt64 = 0x0002_0000
    public static let optionModifierMask: UInt64 = 0x0008_0000
    public static let commandModifierMask: UInt64 = 0x0010_0000

    public var keyCode: UInt16?
    public var modifierFlagsRawValue: UInt64

    public init(keyCode: UInt16?, modifierFlagsRawValue: UInt64) {
        self.keyCode = keyCode
        self.modifierFlagsRawValue = modifierFlagsRawValue
    }

    public var isModifierOnly: Bool {
        keyCode == nil
    }

    public static let defaultHold = KeyCombo(
        keyCode: nil,
        modifierFlagsRawValue: fnModifierMask
    )

    public static let defaultToggle = KeyCombo(
        keyCode: 49,
        modifierFlagsRawValue: controlModifierMask
    )

    public static let defaultPasteLast = KeyCombo(
        keyCode: 6,
        modifierFlagsRawValue: optionModifierMask | shiftModifierMask
    )

    public var displayString: String {
        var parts: [String] = []
        if modifierFlagsRawValue & Self.controlModifierMask != 0 { parts.append("⌃") }
        if modifierFlagsRawValue & Self.optionModifierMask != 0 { parts.append("⌥") }
        if modifierFlagsRawValue & Self.shiftModifierMask != 0 { parts.append("⇧") }
        if modifierFlagsRawValue & Self.commandModifierMask != 0 { parts.append("⌘") }
        if modifierFlagsRawValue & Self.fnModifierMask != 0 { parts.append("Fn") }

        if let keyCode {
            parts.append(Self.keyName(for: keyCode))
        }
        return parts.isEmpty ? "Не задано" : parts.joined(separator: " ")
    }

    private static func keyName(for keyCode: UInt16) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 25: return "9"
        case 26: return "7"
        case 28: return "8"
        case 29: return "0"
        case 31: return "O"
        case 32: return "U"
        case 34: return "I"
        case 35: return "P"
        case 36, 76: return "Enter"
        case 37: return "L"
        case 38: return "J"
        case 40: return "K"
        case 45: return "N"
        case 46: return "M"
        case 48: return "Tab"
        case 49: return "Space"
        case 53: return "Esc"
        default: return "Key(\(keyCode))"
        }
    }
}

public struct DictationRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let model: ASRModelID
    public let rawText: String
    public let finalText: String
    public let asrMs: UInt64
    public let llmMs: UInt64?
    public let llmFallbackReason: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        model: ASRModelID,
        rawText: String,
        finalText: String,
        asrMs: UInt64,
        llmMs: UInt64?,
        llmFallbackReason: String?
    ) {
        self.id = id
        self.timestamp = timestamp
        self.model = model
        self.rawText = rawText
        self.finalText = finalText
        self.asrMs = asrMs
        self.llmMs = llmMs
        self.llmFallbackReason = llmFallbackReason
    }
}

@MainActor
public final class AppState: ObservableObject {
    public static let maxHistoryCount = 20
    public static let defaultLLMBaseURL = "https://api.deepseek.com/v1"
    public static let defaultLLMModel = "deepseek-chat"
    public static let localLLMFilename = "Qwen3-1.7B-Q4_K_M.gguf"
    public static let localLLMDownloadURL = "https://huggingface.co/unsloth/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf"
    public static let localLLMDisplayName = "Qwen3 1.7B"
    public static let localLLMSizeLabel = "~1.1 ГБ"
    public static let defaultSystemPrompt = """
    You clean up voice dictation transcripts for a Data Engineer speaking Russian with English technical terms.
    Fix punctuation and capitalization, remove filler words and self-corrections, keep technical terms accurate, and return only the cleaned text.
    """

    private enum DefaultsKey {
        static let activeModel = "whisperflow.activeModel"
        static let llmEnabled = "whisperflow.llmEnabled"
        static let llmProvider = "whisperflow.llmProvider"
        static let llmBaseURL = "whisperflow.llmBaseURL"
        static let llmModel = "whisperflow.llmModel"
        static let systemPrompt = "whisperflow.systemPrompt"
        static let glossary = "whisperflow.glossary"
        static let holdHotkey = "whisperflow.holdHotkey"
        static let toggleHotkey = "whisperflow.toggleHotkey"
        static let pasteLastHotkey = "whisperflow.pasteLastHotkey"
        static let equalizerSettings = "whisperflow.equalizerSettings"
        static let history = "whisperflow.history"
    }

    private let defaults: UserDefaults
    private var isRestoring = false

    @Published public var activeModel: ASRModelID {
        didSet { persist(activeModel.rawValue, forKey: DefaultsKey.activeModel) }
    }

    @Published public var llmEnabled: Bool {
        didSet { persist(llmEnabled, forKey: DefaultsKey.llmEnabled) }
    }

    @Published public var llmProvider: LLMProvider {
        didSet { persist(llmProvider.rawValue, forKey: DefaultsKey.llmProvider) }
    }

    @Published public var llmBaseURL: String {
        didSet { persist(llmBaseURL, forKey: DefaultsKey.llmBaseURL) }
    }

    @Published public var llmModel: String {
        didSet { persist(llmModel, forKey: DefaultsKey.llmModel) }
    }

    @Published public var systemPrompt: String {
        didSet { persist(systemPrompt, forKey: DefaultsKey.systemPrompt) }
    }

    @Published public var glossary: [String] {
        didSet { persist(glossary, forKey: DefaultsKey.glossary) }
    }

    @Published public var holdHotkey: KeyCombo {
        didSet { persistCodable(holdHotkey, forKey: DefaultsKey.holdHotkey) }
    }

    @Published public var toggleHotkey: KeyCombo {
        didSet { persistCodable(toggleHotkey, forKey: DefaultsKey.toggleHotkey) }
    }

    @Published public var pasteLastHotkey: KeyCombo {
        didSet { persistCodable(pasteLastHotkey, forKey: DefaultsKey.pasteLastHotkey) }
    }

    @Published public var equalizerSettings: EqualizerSettings {
        didSet { persistCodable(equalizerSettings, forKey: DefaultsKey.equalizerSettings) }
    }

    @Published public var history: [DictationRecord] {
        didSet { persistCodable(history, forKey: DefaultsKey.history) }
    }

    @Published public var phase: RecordingPhase = .idle
    @Published public var processingState: WorkerProcessingState?
    @Published public var audioLevel: Float = 0
    @Published public var audioBands: [Float] = Array(repeating: 0, count: 7)
    @Published public var workerReady = false
    @Published public var loadedModel: ASRModelID?
    @Published public var isModelLoading = false
    @Published public var downloadProgressByModel: [ASRModelID: Double] = [:]
    @Published public var localLLMDownloadProgress: Double?
    @Published public var isLocalLLMInstalled = false
    @Published public var lastError: String?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isRestoring = true

        self.activeModel = .gigaamV4

        self.llmEnabled = defaults.bool(forKey: DefaultsKey.llmEnabled)
        if let rawProvider = defaults.string(forKey: DefaultsKey.llmProvider),
           let decodedProvider = LLMProvider(rawValue: rawProvider)
        {
            self.llmProvider = decodedProvider
        } else {
            self.llmProvider = .cloud
        }
        self.llmBaseURL = defaults.string(forKey: DefaultsKey.llmBaseURL) ?? Self.defaultLLMBaseURL
        self.llmModel = defaults.string(forKey: DefaultsKey.llmModel) ?? Self.defaultLLMModel
        self.systemPrompt = defaults.string(forKey: DefaultsKey.systemPrompt) ?? Self.defaultSystemPrompt
        self.glossary = defaults.stringArray(forKey: DefaultsKey.glossary) ?? []
        self.holdHotkey = Self.decodeCodable(KeyCombo.self, from: defaults, key: DefaultsKey.holdHotkey) ?? .defaultHold
        self.toggleHotkey = Self.decodeCodable(KeyCombo.self, from: defaults, key: DefaultsKey.toggleHotkey) ?? .defaultToggle
        self.pasteLastHotkey = Self.decodeCodable(KeyCombo.self, from: defaults, key: DefaultsKey.pasteLastHotkey) ?? .defaultPasteLast
        self.equalizerSettings = Self.decodeCodable(EqualizerSettings.self, from: defaults, key: DefaultsKey.equalizerSettings) ?? .default

        let restoredHistory = Self.decodeCodable([DictationRecord].self, from: defaults, key: DefaultsKey.history) ?? []
        self.history = Array(restoredHistory.prefix(Self.maxHistoryCount))
        self.isLocalLLMInstalled = Self.checkLocalLLMInstalled()

        self.isRestoring = false
    }

    public static func defaultLocalLLMURL() -> URL {
        defaultModelsDirectory()
            .appendingPathComponent("llm", isDirectory: true)
            .appendingPathComponent(localLLMFilename, isDirectory: false)
    }

    public static func checkLocalLLMInstalled() -> Bool {
        let path = defaultLocalLLMURL().path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? NSNumber
        else {
            return false
        }
        return size.int64Value > 10_000_000
    }

    public func refreshLocalLLMInstalledStatus() {
        isLocalLLMInstalled = Self.checkLocalLLMInstalled()
    }

    @discardableResult
    public func addGlossaryTerm(_ rawTerm: String) -> Bool {
        let trimmed = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let exists = glossary.contains { $0.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        guard !exists else { return false }
        glossary.append(trimmed)
        return true
    }

    public func removeGlossaryTerm(_ term: String) {
        glossary.removeAll { $0 == term }
    }

    public func appendHistory(_ record: DictationRecord) {
        var updated = history
        updated.insert(record, at: 0)
        if updated.count > Self.maxHistoryCount {
            updated.removeLast(updated.count - Self.maxHistoryCount)
        }
        history = updated
    }

    public func clearHistory() {
        history = []
    }

    public func makeLLMConfig(apiKey: String?) -> WorkerLLMConfig {
        WorkerLLMConfig(
            enabled: llmEnabled,
            provider: llmProvider,
            baseURL: llmBaseURL,
            model: llmModel,
            apiKey: apiKey,
            localModelFilename: Self.localLLMFilename,
            systemPrompt: systemPrompt,
            glossary: glossary
        )
    }

    public func handleWorkerEvent(_ event: WorkerEvent) {
        switch event {
        case .ready:
            workerReady = true
            lastError = nil

        case .pong:
            break

        case .modelLoaded(let model, _):
            loadedModel = model
            isModelLoading = false
            downloadProgressByModel.removeValue(forKey: model)
            lastError = nil

        case .downloadProgress(let model, let downloadedBytes, let totalBytes):
            if let totalBytes, totalBytes > 0 {
                let progress = min(max(Double(downloadedBytes) / Double(totalBytes), 0.0), 1.0)
                downloadProgressByModel[model] = progress
                if downloadedBytes >= totalBytes {
                    downloadProgressByModel.removeValue(forKey: model)
                }
            } else {
                downloadProgressByModel[model] = 0.0
            }

        case .localLLMDownloadProgress(let downloadedBytes, let totalBytes):
            if let totalBytes, totalBytes > 0 {
                let progress = min(max(Double(downloadedBytes) / Double(totalBytes), 0.0), 1.0)
                localLLMDownloadProgress = progress
            } else {
                localLLMDownloadProgress = 0.0
            }

        case .localLLMReady:
            localLLMDownloadProgress = nil
            isLocalLLMInstalled = true
            lastError = nil

        case .localLLMDeleted:
            localLLMDownloadProgress = nil
            isLocalLLMInstalled = false

        case .audioLevel(let rms, let bands):
            audioLevel = rms
            if bands.count == 7 {
                audioBands = bands
            }

        case .stateChanged(let state):
            processingState = state
            phase = .processing

        case .result(let rawText, let finalText, let model, let asrMs, let llmMs, let llmFallbackReason):
            if !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let record = DictationRecord(
                    model: model,
                    rawText: rawText,
                    finalText: finalText,
                    asrMs: asrMs,
                    llmMs: llmMs,
                    llmFallbackReason: llmFallbackReason
                )
                appendHistory(record)
            }
            phase = .idle
            processingState = nil
            audioLevel = 0
            audioBands = Array(repeating: 0, count: 7)

        case .error(let message):
            lastError = message
            if isModelLoading {
                loadedModel = nil
            }
            isModelLoading = false
            downloadProgressByModel.removeAll()
            localLLMDownloadProgress = nil
            if phase == .processing {
                phase = .idle
            }
            processingState = nil
            audioLevel = 0
        }
    }

    public func handleUnexpectedWorkerExit(status: Int32) {
        phase = .idle
        processingState = nil
        audioLevel = 0
        workerReady = false
        loadedModel = nil
        isModelLoading = false
        downloadProgressByModel.removeAll()
        lastError = "Worker exited unexpectedly (code \(status)); restarting…"
    }

    public static func defaultModelsDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("WhisperFlow", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
    }

    public static func isModelDownloaded(
        _ model: ASRModelID,
        in directory: URL = defaultModelsDirectory()
    ) -> Bool {
        let manifestURL = directory
            .appendingPathComponent(model.rawValue, isDirectory: true)
            .appendingPathComponent("manifest.json")
        return FileManager.default.fileExists(atPath: manifestURL.path)
    }

    private func persist(_ value: Any?, forKey key: String) {
        guard !isRestoring else { return }
        defaults.set(value, forKey: key)
    }

    private func persistCodable<T: Encodable>(_ value: T, forKey key: String) {
        guard !isRestoring else { return }
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }

    private static func decodeCodable<T: Decodable>(
        _ type: T.Type,
        from defaults: UserDefaults,
        key: String
    ) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
