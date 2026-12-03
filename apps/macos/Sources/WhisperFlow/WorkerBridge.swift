import Darwin
import Foundation

public enum ASRModelID: String, Codable, CaseIterable, Sendable, Identifiable {
    case gigaamV4 = "gigaam-v4"
    case gigaamMultilingualV2 = "gigaam-multilingual-v2"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .gigaamV4:
            return "GigaAM-v4"
        case .gigaamMultilingualV2:
            return "GigaAM-Multilingual-v2"
        }
    }
}

public enum WorkerProcessingState: String, Codable, Equatable, Sendable {
    case transcribing
    case polishing
}

public enum LLMProvider: String, Codable, CaseIterable, Equatable, Identifiable, Sendable {
    case local
    case cloud

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .local: return "Локально (Qwen3 1.7B)"
        case .cloud: return "Облако (API)"
        }
    }
}

public struct WorkerLLMConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var provider: LLMProvider
    public var baseURL: String
    public var model: String
    public var apiKey: String?
    public var localModelFilename: String?
    public var systemPrompt: String
    public var glossary: [String]

    public init(
        enabled: Bool,
        provider: LLMProvider = .cloud,
        baseURL: String,
        model: String,
        apiKey: String?,
        localModelFilename: String? = nil,
        systemPrompt: String,
        glossary: [String]
    ) {
        self.enabled = enabled
        self.provider = provider
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
        self.localModelFilename = localModelFilename
        self.systemPrompt = systemPrompt
        self.glossary = glossary
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case provider
        case baseURL = "base_url"
        case model
        case apiKey = "api_key"
        case localModelFilename = "local_model_filename"
        case systemPrompt = "system_prompt"
        case glossary
    }
}

public enum WorkerRequest: Codable, Equatable, Sendable {
    case ping
    case loadModel(model: ASRModelID)
    case downloadModel(model: ASRModelID, manifestURL: String)
    case downloadLocalLLM(url: String, filename: String)
    case deleteLocalLLM(filename: String)
    case unloadLocalLLM
    case startRecording
    case stopRecording(llm: WorkerLLMConfig)
    case cancelRecording

    private enum CodingKeys: String, CodingKey {
        case type
        case model
        case manifestURL = "manifest_url"
        case url
        case filename
        case llm
    }

    private enum Tag: String, Codable {
        case ping
        case loadModel = "load_model"
        case downloadModel = "download_model"
        case downloadLocalLLM = "download_local_llm"
        case deleteLocalLLM = "delete_local_llm"
        case unloadLocalLLM = "unload_local_llm"
        case startRecording = "start_recording"
        case stopRecording = "stop_recording"
        case cancelRecording = "cancel_recording"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(Tag.self, forKey: .type)
        switch tag {
        case .ping:
            self = .ping
        case .loadModel:
            let model = try container.decode(ASRModelID.self, forKey: .model)
            self = .loadModel(model: model)
        case .downloadModel:
            let model = try container.decode(ASRModelID.self, forKey: .model)
            let manifestURL = try container.decode(String.self, forKey: .manifestURL)
            self = .downloadModel(model: model, manifestURL: manifestURL)
        case .downloadLocalLLM:
            let url = try container.decode(String.self, forKey: .url)
            let filename = try container.decode(String.self, forKey: .filename)
            self = .downloadLocalLLM(url: url, filename: filename)
        case .deleteLocalLLM:
            let filename = try container.decode(String.self, forKey: .filename)
            self = .deleteLocalLLM(filename: filename)
        case .unloadLocalLLM:
            self = .unloadLocalLLM
        case .startRecording:
            self = .startRecording
        case .stopRecording:
            let llm = try container.decode(WorkerLLMConfig.self, forKey: .llm)
            self = .stopRecording(llm: llm)
        case .cancelRecording:
            self = .cancelRecording
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ping:
            try container.encode(Tag.ping, forKey: .type)
        case .loadModel(let model):
            try container.encode(Tag.loadModel, forKey: .type)
            try container.encode(model, forKey: .model)
        case .downloadModel(let model, let manifestURL):
            try container.encode(Tag.downloadModel, forKey: .type)
            try container.encode(model, forKey: .model)
            try container.encode(manifestURL, forKey: .manifestURL)
        case .downloadLocalLLM(let url, let filename):
            try container.encode(Tag.downloadLocalLLM, forKey: .type)
            try container.encode(url, forKey: .url)
            try container.encode(filename, forKey: .filename)
        case .deleteLocalLLM(let filename):
            try container.encode(Tag.deleteLocalLLM, forKey: .type)
            try container.encode(filename, forKey: .filename)
        case .unloadLocalLLM:
            try container.encode(Tag.unloadLocalLLM, forKey: .type)
        case .startRecording:
            try container.encode(Tag.startRecording, forKey: .type)
        case .stopRecording(let llm):
            try container.encode(Tag.stopRecording, forKey: .type)
            try container.encode(llm, forKey: .llm)
        case .cancelRecording:
            try container.encode(Tag.cancelRecording, forKey: .type)
        }
    }
}

public enum WorkerEvent: Codable, Equatable, Sendable {
    case ready
    case pong
    case modelLoaded(model: ASRModelID, loadMs: UInt64)
    case downloadProgress(model: ASRModelID, downloadedBytes: UInt64, totalBytes: UInt64?)
    case localLLMDownloadProgress(downloadedBytes: UInt64, totalBytes: UInt64?)
    case localLLMReady(filename: String)
    case localLLMDeleted
    case audioLevel(rms: Float, bands: [Float] = [])
    case stateChanged(state: WorkerProcessingState)
    case result(
        rawText: String,
        finalText: String,
        model: ASRModelID,
        asrMs: UInt64,
        llmMs: UInt64?,
        llmFallbackReason: String?
    )
    case error(message: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case model
        case loadMs = "load_ms"
        case downloadedBytes = "downloaded_bytes"
        case totalBytes = "total_bytes"
        case filename
        case rms
        case bands
        case state
        case rawText = "raw_text"
        case finalText = "final_text"
        case asrMs = "asr_ms"
        case llmMs = "llm_ms"
        case llmFallbackReason = "llm_fallback_reason"
        case message
    }

    private enum Tag: String, Codable {
        case ready
        case pong
        case modelLoaded = "model_loaded"
        case downloadProgress = "download_progress"
        case localLLMDownloadProgress = "local_llm_download_progress"
        case localLLMReady = "local_llm_ready"
        case localLLMDeleted = "local_llm_deleted"
        case audioLevel = "audio_level"
        case stateChanged = "state_changed"
        case result
        case error
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(Tag.self, forKey: .type)
        switch tag {
        case .ready:
            self = .ready
        case .pong:
            self = .pong
        case .modelLoaded:
            let model = try container.decode(ASRModelID.self, forKey: .model)
            let loadMs = try container.decode(UInt64.self, forKey: .loadMs)
            self = .modelLoaded(model: model, loadMs: loadMs)
        case .downloadProgress:
            let model = try container.decode(ASRModelID.self, forKey: .model)
            let downloadedBytes = try container.decode(UInt64.self, forKey: .downloadedBytes)
            let totalBytes = try container.decodeIfPresent(UInt64.self, forKey: .totalBytes)
            self = .downloadProgress(model: model, downloadedBytes: downloadedBytes, totalBytes: totalBytes)
        case .localLLMDownloadProgress:
            let downloadedBytes = try container.decode(UInt64.self, forKey: .downloadedBytes)
            let totalBytes = try container.decodeIfPresent(UInt64.self, forKey: .totalBytes)
            self = .localLLMDownloadProgress(downloadedBytes: downloadedBytes, totalBytes: totalBytes)
        case .localLLMReady:
            let filename = try container.decode(String.self, forKey: .filename)
            self = .localLLMReady(filename: filename)
        case .localLLMDeleted:
            self = .localLLMDeleted
        case .audioLevel:
            let rms = try container.decode(Float.self, forKey: .rms)
            let bands = try container.decodeIfPresent([Float].self, forKey: .bands) ?? []
            self = .audioLevel(rms: rms, bands: bands)
        case .stateChanged:
            let state = try container.decode(WorkerProcessingState.self, forKey: .state)
            self = .stateChanged(state: state)
        case .result:
            let rawText = try container.decode(String.self, forKey: .rawText)
            let finalText = try container.decode(String.self, forKey: .finalText)
            let model = try container.decode(ASRModelID.self, forKey: .model)
            let asrMs = try container.decode(UInt64.self, forKey: .asrMs)
            let llmMs = try container.decodeIfPresent(UInt64.self, forKey: .llmMs)
            let llmFallbackReason = try container.decodeIfPresent(String.self, forKey: .llmFallbackReason)
            self = .result(
                rawText: rawText,
                finalText: finalText,
                model: model,
                asrMs: asrMs,
                llmMs: llmMs,
                llmFallbackReason: llmFallbackReason
            )
        case .error:
            let message = try container.decode(String.self, forKey: .message)
            self = .error(message: message)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ready:
            try container.encode(Tag.ready, forKey: .type)
        case .pong:
            try container.encode(Tag.pong, forKey: .type)
        case .modelLoaded(let model, let loadMs):
            try container.encode(Tag.modelLoaded, forKey: .type)
            try container.encode(model, forKey: .model)
            try container.encode(loadMs, forKey: .loadMs)
        case .downloadProgress(let model, let downloadedBytes, let totalBytes):
            try container.encode(Tag.downloadProgress, forKey: .type)
            try container.encode(model, forKey: .model)
            try container.encode(downloadedBytes, forKey: .downloadedBytes)
            try container.encodeIfPresent(totalBytes, forKey: .totalBytes)
        case .localLLMDownloadProgress(let downloadedBytes, let totalBytes):
            try container.encode(Tag.localLLMDownloadProgress, forKey: .type)
            try container.encode(downloadedBytes, forKey: .downloadedBytes)
            try container.encodeIfPresent(totalBytes, forKey: .totalBytes)
        case .localLLMReady(let filename):
            try container.encode(Tag.localLLMReady, forKey: .type)
            try container.encode(filename, forKey: .filename)
        case .localLLMDeleted:
            try container.encode(Tag.localLLMDeleted, forKey: .type)
        case .audioLevel(let rms, let bands):
            try container.encode(Tag.audioLevel, forKey: .type)
            try container.encode(rms, forKey: .rms)
            if !bands.isEmpty {
                try container.encode(bands, forKey: .bands)
            }
        case .stateChanged(let state):
            try container.encode(Tag.stateChanged, forKey: .type)
            try container.encode(state, forKey: .state)
        case .result(let rawText, let finalText, let model, let asrMs, let llmMs, let llmFallbackReason):
            try container.encode(Tag.result, forKey: .type)
            try container.encode(rawText, forKey: .rawText)
            try container.encode(finalText, forKey: .finalText)
            try container.encode(model, forKey: .model)
            try container.encode(asrMs, forKey: .asrMs)
            try container.encodeIfPresent(llmMs, forKey: .llmMs)
            try container.encodeIfPresent(llmFallbackReason, forKey: .llmFallbackReason)
        case .error(let message):
            try container.encode(Tag.error, forKey: .type)
            try container.encode(message, forKey: .message)
        }
    }
}

public final class WorkerBridge: @unchecked Sendable {
    private static let ignoreSigpipeOnce: Void = {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
    }()

    public static let defaultInitialBackoff: TimeInterval = 0.5
    public static let defaultMaxBackoff: TimeInterval = 5.0

    private let explicitExecutableURL: URL?
    private let environment: [String: String]?
    private let initialBackoff: TimeInterval
    private let maxBackoff: TimeInterval

    private let stateQueue = DispatchQueue(label: "com.whisperflow.worker-bridge.state")
    private let stateQueueKey = DispatchSpecificKey<UInt8>()
    private let callbackQueue = DispatchQueue(label: "com.whisperflow.worker-bridge.callbacks")
    private let callbackLock = NSLock()

    private var _onEvent: (@Sendable (WorkerEvent) -> Void)?
    private var _onUnexpectedExit: (@Sendable (Int32) -> Void)?

    private var shouldRun = false
    private var generation: UInt64 = 0
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var readBuffer = Data()
    private var lastBackoffDelay: TimeInterval?
    private var restartWorkItem: DispatchWorkItem?

    public var onEvent: (@Sendable (WorkerEvent) -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return _onEvent
        }
        set {
            callbackLock.lock()
            _onEvent = newValue
            callbackLock.unlock()
        }
    }

    public var onUnexpectedExit: (@Sendable (Int32) -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return _onUnexpectedExit
        }
        set {
            callbackLock.lock()
            _onUnexpectedExit = newValue
            callbackLock.unlock()
        }
    }

    public init(
        executableURL: URL? = nil,
        environment: [String: String]? = nil,
        initialBackoff: TimeInterval = WorkerBridge.defaultInitialBackoff,
        maxBackoff: TimeInterval = WorkerBridge.defaultMaxBackoff
    ) {
        _ = Self.ignoreSigpipeOnce
        self.explicitExecutableURL = executableURL
        self.environment = environment
        self.initialBackoff = initialBackoff
        self.maxBackoff = maxBackoff
        self.stateQueue.setSpecific(key: stateQueueKey, value: 1)
    }

    deinit {
        stop()
    }

    public static func nextBackoffDelay(
        after previous: TimeInterval?,
        initial: TimeInterval = WorkerBridge.defaultInitialBackoff,
        max: TimeInterval = WorkerBridge.defaultMaxBackoff
    ) -> TimeInterval {
        guard let previous else {
            return initial
        }
        return Swift.min(previous * 2.0, max)
    }

    public static func resolveDefaultExecutableURL() -> URL? {
        let fm = FileManager.default

        if let envPath = ProcessInfo.processInfo.environment["WHISPER_WORKER_PATH"],
           !envPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           fm.isExecutableFile(atPath: envPath)
        {
            return URL(fileURLWithPath: envPath)
        }

        let bundleHelper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/whisper-worker")
        if fm.isExecutableFile(atPath: bundleHelper.path) {
            return bundleHelper
        }

        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let relativeHelper = execDir.appendingPathComponent("../Helpers/whisper-worker").standardized
            if fm.isExecutableFile(atPath: relativeHelper.path) {
                return relativeHelper
            }
        }

        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        for candidate in ["target/release/whisper-worker", "target/debug/whisper-worker"] {
            let url = cwd.appendingPathComponent(candidate)
            if fm.isExecutableFile(atPath: url.path) {
                return url
            }
        }

        return nil
    }

    public func start() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.shouldRun = true
            self.restartWorkItem?.cancel()
            self.restartWorkItem = nil
            guard self.process == nil else { return }
            self.launchLocked()
        }
    }

    public func stop() {
        if DispatchQueue.getSpecific(key: stateQueueKey) != nil {
            stopLocked()
        } else {
            stateQueue.sync {
                stopLocked()
            }
        }
    }

    private func stopLocked() {
        shouldRun = false
        generation &+= 1
        lastBackoffDelay = nil
        restartWorkItem?.cancel()
        restartWorkItem = nil
        cleanupProcessLocked(terminateRunningProcess: true)
    }

    public func send(_ request: WorkerRequest) {
        let payload: Data
        do {
            var encoded = try JSONEncoder().encode(request)
            encoded.append(0x0A)
            payload = encoded
        } catch {
            emitEvent(.error(message: "Failed to encode worker request: \(error.localizedDescription)"))
            return
        }

        stateQueue.async { [weak self] in
            guard let self, let handle = self.stdinHandle else { return }
            do {
                try handle.write(contentsOf: payload)
            } catch {
                self.emitEvent(.error(message: "Failed to write to worker stdin: \(error.localizedDescription)"))
            }
        }
    }

    private func launchLocked() {
        guard shouldRun else { return }
        guard let binaryURL = explicitExecutableURL ?? Self.resolveDefaultExecutableURL() else {
            emitEvent(.error(message: "whisper-worker binary not found"))
            scheduleRestartLocked()
            return
        }

        generation &+= 1
        let expectedGeneration = generation
        readBuffer.removeAll(keepingCapacity: true)

        let proc = Process()
        proc.executableURL = binaryURL
        if let environment {
            var merged = ProcessInfo.processInfo.environment
            for (key, value) in environment {
                merged[key] = value
            }
            proc.environment = merged
        }

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let stdoutRead = stdoutPipe.fileHandleForReading
        let stderrRead = stderrPipe.fileHandleForReading

        proc.terminationHandler = { [weak self] finished in
            self?.stateQueue.async { [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                self.cleanupProcessLocked(terminateRunningProcess: false)
                guard self.shouldRun else { return }
                let status = finished.terminationStatus
                self.emitUnexpectedExit(status)
                self.scheduleRestartLocked()
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.stdinHandle = stdinPipe.fileHandleForWriting
            self.stdoutHandle = stdoutRead
            self.stderrHandle = stderrRead

            Self.setNonBlocking(fd: stdoutRead.fileDescriptor)
            Self.setNonBlocking(fd: stderrRead.fileDescriptor)

            let outSource = DispatchSource.makeReadSource(
                fileDescriptor: stdoutRead.fileDescriptor,
                queue: stateQueue
            )
            outSource.setEventHandler { [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                let reachedEOF = Self.drainNonBlocking(fd: stdoutRead.fileDescriptor) { chunk in
                    self.consumeStdoutDataLocked(chunk)
                }
                if reachedEOF {
                    self.flushRemainingBufferLocked()
                    self.stdoutSource?.cancel()
                    self.stdoutSource = nil
                    self.stdoutHandle = nil
                }
            }
            outSource.setCancelHandler {
                try? stdoutRead.close()
            }
            self.stdoutSource = outSource
            outSource.resume()

            let errSource = DispatchSource.makeReadSource(
                fileDescriptor: stderrRead.fileDescriptor,
                queue: stateQueue
            )
            errSource.setEventHandler { [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                if Self.drainNonBlocking(fd: stderrRead.fileDescriptor, onChunk: { _ in }) {
                    self.stderrSource?.cancel()
                    self.stderrSource = nil
                    self.stderrHandle = nil
                }
            }
            errSource.setCancelHandler {
                try? stderrRead.close()
            }
            self.stderrSource = errSource
            errSource.resume()
        } catch {
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutRead.close()
            try? stderrRead.close()
            emitEvent(.error(message: "Failed to launch whisper-worker: \(error.localizedDescription)"))
            scheduleRestartLocked()
        }
    }

    private func cleanupProcessLocked(terminateRunningProcess: Bool) {
        generation &+= 1

        if !terminateRunningProcess, let stdoutHandle {
            _ = Self.drainNonBlocking(fd: stdoutHandle.fileDescriptor) { chunk in
                self.consumeStdoutDataLocked(chunk)
            }
            flushRemainingBufferLocked()
        }

        if let stdoutSource {
            stdoutSource.cancel()
            self.stdoutSource = nil
            self.stdoutHandle = nil
        } else if let stdoutHandle {
            try? stdoutHandle.close()
            self.stdoutHandle = nil
        }

        if let stderrSource {
            stderrSource.cancel()
            self.stderrSource = nil
            self.stderrHandle = nil
        } else if let stderrHandle {
            try? stderrHandle.close()
            self.stderrHandle = nil
        }

        try? stdinHandle?.close()
        stdinHandle = nil

        if terminateRunningProcess, let proc = process, proc.isRunning {
            proc.terminate()
        }

        process = nil
        readBuffer.removeAll(keepingCapacity: false)
    }

    private static func setNonBlocking(fd: Int32) {
        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func drainNonBlocking(fd: Int32, onChunk: (Data) -> Void) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                onChunk(Data(buffer[0..<count]))
            } else if count == 0 {
                return true
            } else {
                let err = Darwin.errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    return false
                }
                return true
            }
        }
    }

    private func scheduleRestartLocked() {
        guard shouldRun else { return }
        let delay = Self.nextBackoffDelay(
            after: lastBackoffDelay,
            initial: initialBackoff,
            max: maxBackoff
        )
        lastBackoffDelay = delay
        let expectedGeneration = generation

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.shouldRun, self.generation == expectedGeneration, self.process == nil else {
                return
            }
            self.launchLocked()
        }
        restartWorkItem?.cancel()
        restartWorkItem = item
        stateQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func consumeStdoutDataLocked(_ chunk: Data) {
        readBuffer.append(chunk)
        while let newlineIndex = readBuffer.firstIndex(of: 0x0A) {
            let lineData = readBuffer.subdata(in: readBuffer.startIndex..<newlineIndex)
            readBuffer.removeSubrange(readBuffer.startIndex...newlineIndex)
            decodeAndEmitLineLocked(lineData)
        }
    }

    private func flushRemainingBufferLocked() {
        guard !readBuffer.isEmpty else { return }
        let remaining = readBuffer
        readBuffer.removeAll(keepingCapacity: false)
        decodeAndEmitLineLocked(remaining)
    }

    private func decodeAndEmitLineLocked(_ lineData: Data) {
        guard let rawLine = String(data: lineData, encoding: .utf8) else { return }
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let jsonData = trimmed.data(using: .utf8) else { return }

        do {
            let event = try JSONDecoder().decode(WorkerEvent.self, from: jsonData)
            if case .ready = event {
                lastBackoffDelay = nil
            }
            emitEvent(event)
        } catch {
            emitEvent(.error(message: "Failed to decode worker event: \(error.localizedDescription)"))
        }
    }

    private func emitEvent(_ event: WorkerEvent) {
        callbackQueue.async { [weak self] in
            self?.onEvent?(event)
        }
    }

    private func emitUnexpectedExit(_ status: Int32) {
        callbackQueue.async { [weak self] in
            self?.onUnexpectedExit?(status)
        }
    }
}
