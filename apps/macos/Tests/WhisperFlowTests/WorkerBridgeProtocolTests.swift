import Foundation
import Testing
@testable import WhisperFlow

@Suite("WorkerBridgeProtocolTests")
struct WorkerBridgeProtocolTests {
    @Test("Request encoding matches Rust protocol tags")
    func testRequestEncodingMatchesRustProtocolTags() throws {
        let encoder = JSONEncoder()

        let llm = WorkerLLMConfig(
            enabled: true,
            baseURL: "https://api.deepseek.com/v1",
            model: "deepseek-chat",
            apiKey: "sk-test",
            systemPrompt: "Clean up transcript.",
            glossary: ["ClickHouse", "Airflow"]
        )

        let requests: [(WorkerRequest, String)] = [
            (.ping, "ping"),
            (.loadModel(model: .gigaamV4), "load_model"),
            (.downloadModel(model: .gigaamMultilingualV2, manifestURL: "https://example.com/manifest.json"), "download_model"),
            (.startRecording, "start_recording"),
            (.stopRecording(llm: llm), "stop_recording"),
            (.cancelRecording, "cancel_recording"),
        ]

        for (request, expectedTag) in requests {
            let data = try encoder.encode(request)
            let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(obj["type"] as? String == expectedTag)

            let decoded = try JSONDecoder().decode(WorkerRequest.self, from: data)
            #expect(decoded == request)
        }

        let stopData = try encoder.encode(WorkerRequest.stopRecording(llm: llm))
        let stopObj = try #require(JSONSerialization.jsonObject(with: stopData) as? [String: Any])
        let llmObj = try #require(stopObj["llm"] as? [String: Any])
        #expect(llmObj["enabled"] as? Bool == true)
        #expect(llmObj["base_url"] as? String == "https://api.deepseek.com/v1")
        #expect(llmObj["model"] as? String == "deepseek-chat")
        #expect(llmObj["api_key"] as? String == "sk-test")
        #expect(llmObj["system_prompt"] as? String == "Clean up transcript.")
        #expect(llmObj["glossary"] as? [String] == ["ClickHouse", "Airflow"])

        let loadData = try encoder.encode(WorkerRequest.loadModel(model: .gigaamMultilingualV2))
        let loadObj = try #require(JSONSerialization.jsonObject(with: loadData) as? [String: Any])
        #expect(loadObj["model"] as? String == "gigaam-multilingual-v2")
    }

    @Test("Event decoding matches Rust protocol tags")
    func testEventDecodingMatchesRustProtocolTags() throws {
        let decoder = JSONDecoder()

        let samples: [(String, WorkerEvent)] = [
            (#"{"type":"ready"}"#, .ready),
            (#"{"type":"pong"}"#, .pong),
            (#"{"type":"model_loaded","model":"gigaam-v4","load_ms":420}"#, .modelLoaded(model: .gigaamV4, loadMs: 420)),
            (
                #"{"type":"download_progress","model":"gigaam-multilingual-v2","downloaded_bytes":512,"total_bytes":1024}"#,
                .downloadProgress(model: .gigaamMultilingualV2, downloadedBytes: 512, totalBytes: 1024)
            ),
            (#"{"type":"audio_level","rms":0.25}"#, .audioLevel(rms: 0.25)),
            (#"{"type":"state_changed","state":"transcribing"}"#, .stateChanged(state: .transcribing)),
            (#"{"type":"state_changed","state":"polishing"}"#, .stateChanged(state: .polishing)),
            (
                #"{"type":"result","raw_text":"тест","final_text":"Тест.","model":"gigaam-v4","asr_ms":120,"llm_ms":null,"llm_fallback_reason":"missing_api_key"}"#,
                .result(
                    rawText: "тест",
                    finalText: "Тест.",
                    model: .gigaamV4,
                    asrMs: 120,
                    llmMs: nil,
                    llmFallbackReason: "missing_api_key"
                )
            ),
            (
                #"{"type":"result","raw_text":"привет","final_text":"Привет!","model":"gigaam-multilingual-v2","asr_ms":95,"llm_ms":210}"#,
                .result(
                    rawText: "привет",
                    finalText: "Привет!",
                    model: .gigaamMultilingualV2,
                    asrMs: 95,
                    llmMs: 210,
                    llmFallbackReason: nil
                )
            ),
            (#"{"type":"error","message":"boom"}"#, .error(message: "boom")),
        ]

        for (json, expected) in samples {
            let data = Data(json.utf8)
            let decoded = try decoder.decode(WorkerEvent.self, from: data)
            #expect(decoded == expected)
        }
    }

    @Test("Exponential backoff sequence caps at 5 seconds")
    func testExponentialBackoffSequenceCapsAtFiveSeconds() {
        #expect(abs(WorkerBridge.nextBackoffDelay(after: nil) - 0.5) < 0.0001)
        #expect(abs(WorkerBridge.nextBackoffDelay(after: 0.5) - 1.0) < 0.0001)
        #expect(abs(WorkerBridge.nextBackoffDelay(after: 1.0) - 2.0) < 0.0001)
        #expect(abs(WorkerBridge.nextBackoffDelay(after: 2.0) - 4.0) < 0.0001)
        #expect(abs(WorkerBridge.nextBackoffDelay(after: 4.0) - 5.0) < 0.0001)
        #expect(abs(WorkerBridge.nextBackoffDelay(after: 5.0) - 5.0) < 0.0001)
    }

    @Test("WorkerBridge reads NDJSON from process and stops cleanly")
    func testWorkerBridgeReadsNDJSONFromProcessAndStopsCleanly() async throws {
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock-worker-\(UUID().uuidString).sh")
        let script = """
        #!/bin/sh
        echo '{"type":"ready"}'
        while IFS= read -r line; do
          case "$line" in
            *'"type":"ping"'*)
              echo '{"type":"pong"}'
              ;;
          esac
        done
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        let bridge = WorkerBridge(executableURL: scriptURL)
        let (stream, continuation) = AsyncStream<WorkerEvent>.makeStream()
        let unexpectedExitTracker = FlagBox()

        bridge.onEvent = { event in
            continuation.yield(event)
        }
        bridge.onUnexpectedExit = { _ in
            unexpectedExitTracker.set(true)
        }

        bridge.start()

        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first == .ready)

        bridge.send(.ping)
        let second = await iterator.next()
        #expect(second == .pong)

        bridge.stop()
        try await Task.sleep(for: .milliseconds(150))
        #expect(!unexpectedExitTracker.get())
    }

    @Test("WorkerBridge restarts on unexpected exit")
    func testWorkerBridgeRestartsOnUnexpectedExit() async throws {
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("crash-worker-\(UUID().uuidString).sh")
        let script = """
        #!/bin/sh
        echo '{"type":"ready"}'
        exit 42
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        let bridge = WorkerBridge(
            executableURL: scriptURL,
            initialBackoff: 0.05,
            maxBackoff: 0.2
        )

        let (events, eventCont) = AsyncStream<WorkerEvent>.makeStream()
        let (exits, exitCont) = AsyncStream<Int32>.makeStream()

        bridge.onEvent = { event in
            eventCont.yield(event)
        }
        bridge.onUnexpectedExit = { status in
            exitCont.yield(status)
        }

        bridge.start()

        var eventIter = events.makeAsyncIterator()
        var exitIter = exits.makeAsyncIterator()

        let firstReady = await eventIter.next()
        let firstExit = await exitIter.next()
        let secondReady = await eventIter.next()

        bridge.stop()

        #expect(firstReady == .ready)
        #expect(firstExit == 42)
        #expect(secondReady == .ready)
    }

    @Test("WorkerBridge drains trailing stdout before exit and deinit stops safely")
    func testWorkerBridgeDrainsTrailingStdoutBeforeExitAndDeinitStopsSafely() async throws {
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("trailing-worker-\(UUID().uuidString).sh")
        let script = """
        #!/bin/sh
        printf '{"type":"ready"}\n{"type":"pong"}'
        exit 7
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        let (stream, continuation) = AsyncStream<String>.makeStream()

        do {
            let bridge = WorkerBridge(
                executableURL: scriptURL,
                initialBackoff: 5.0,
                maxBackoff: 5.0
            )
            bridge.onEvent = { event in
                switch event {
                case .ready:
                    continuation.yield("ready")
                case .pong:
                    continuation.yield("pong")
                default:
                    break
                }
            }
            bridge.onUnexpectedExit = { status in
                continuation.yield("exit:\(status)")
            }

            bridge.start()

            var iter = stream.makeAsyncIterator()
            let first = await iter.next()
            let second = await iter.next()
            let third = await iter.next()
            #expect(first == "ready")
            #expect(second == "pong")
            #expect(third == "exit:7")
            // Let bridge deinit implicitly at end of scope without explicit stop().
            _ = bridge
        }
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
