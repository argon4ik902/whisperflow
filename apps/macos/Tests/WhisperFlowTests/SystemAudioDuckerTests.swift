import CoreAudio
import Foundation
import Testing
@testable import WhisperFlow

private final class MockAudioBackend: SystemAudioBackend, @unchecked Sendable {
    private let lock = NSLock()
    var deviceID: AudioDeviceID? = 42
    var volume: Float32? = 0.8
    var muted: Bool? = false
    var volumeHistory: [Float32] = []

    func defaultOutputDeviceID() -> AudioDeviceID? {
        lock.lock()
        defer { lock.unlock() }
        return deviceID
    }

    func getVolume(deviceID: AudioDeviceID) -> Float32? {
        lock.lock()
        defer { lock.unlock() }
        return volume
    }

    func setVolume(deviceID: AudioDeviceID, volume: Float32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.volume = volume
        self.volumeHistory.append(volume)
        return true
    }

    func getMuted(deviceID: AudioDeviceID) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return muted
    }

    func setMuted(deviceID: AudioDeviceID, muted: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.muted = muted
        return true
    }
}

@Suite("SystemAudioDuckerTests")
struct SystemAudioDuckerTests {
    @Test("Duck mode lowers volume smoothly and restores exact original volume")
    func testDuckAndRestoreVolume() async throws {
        let backend = MockAudioBackend()
        let ducker = SystemAudioDucker(backend: backend, fadeSteps: 4, fadeStepDelayMs: 1)

        ducker.beginDucking(mode: .duck, duckingLevel: 0.12)
        try await Task.sleep(nanoseconds: 60_000_000)

        let duckedVol = backend.getVolume(deviceID: 42) ?? 1.0
        #expect(abs(duckedVol - 0.12) < 0.001)

        ducker.endDucking()
        try await Task.sleep(nanoseconds: 60_000_000)

        let restoredVol = backend.getVolume(deviceID: 42) ?? 0.0
        #expect(abs(restoredVol - 0.8) < 0.001)
    }

    @Test("Mute mode ramps to zero and restores on immediate shutdown")
    func testMuteAndImmediateRestore() async throws {
        let backend = MockAudioBackend()
        let ducker = SystemAudioDucker(backend: backend, fadeSteps: 3, fadeStepDelayMs: 1)

        ducker.beginDucking(mode: .mute, duckingLevel: 0.12)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(abs((backend.getVolume(deviceID: 42) ?? 1.0) - 0.0) < 0.001)

        ducker.restoreImmediately()
        #expect(abs((backend.getVolume(deviceID: 42) ?? 0.0) - 0.8) < 0.001)
    }

    @Test("Does not unmute if device was already muted before dictation")
    func testAlreadyMutedDeviceIsUntouched() async throws {
        let backend = MockAudioBackend()
        backend.muted = true
        let ducker = SystemAudioDucker(backend: backend, fadeSteps: 2, fadeStepDelayMs: 1)

        ducker.beginDucking(mode: .mute, duckingLevel: 0.12)
        try await Task.sleep(nanoseconds: 40_000_000)
        ducker.endDucking()
        try await Task.sleep(nanoseconds: 40_000_000)

        #expect(backend.getMuted(deviceID: 42) == true)
        #expect(backend.volumeHistory.isEmpty)
    }

    @Test("Backward-compatible EqualizerSettings decoding preserves old v0.3 settings")
    func testLegacyEqualizerSettingsDecoding() throws {
        let legacyJSON = """
        {
          "style": "wave",
          "scale": 1.2,
          "sensitivity": 1.5,
          "barColorHex": "#38BDF8",
          "backgroundColorHex": "#0F172A",
          "backgroundOpacity": 0.9,
          "startSound": "crystal"
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(EqualizerSettings.self, from: legacyJSON)
        #expect(decoded.style == .wave)
        #expect(decoded.barColorHex == "#38BDF8")
        #expect(decoded.startSound == .crystal)
        #expect(decoded.audioDuckingMode == .duck)
        #expect(decoded.duckingLevel == 0.12)
    }
}
