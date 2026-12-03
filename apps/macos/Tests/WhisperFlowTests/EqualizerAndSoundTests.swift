import Foundation
import Testing
@testable import WhisperFlow

@Suite("EqualizerAndSoundTests")
@MainActor
struct EqualizerAndSoundTests {
    @Test("EqualizerSettings persists in UserDefaults and clamps bounds")
    func testEqualizerSettingsPersistenceAndClamping() {
        let suiteName = "com.whisperflow.eqtests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let clamped = EqualizerSettings(
            style: .wave,
            scale: 9.0,
            sensitivity: 0.1,
            barColorHex: "#38BDF8",
            backgroundColorHex: "#0F172A",
            backgroundOpacity: 0.1,
            startSound: .crystal
        )
        #expect(clamped.scale == 1.6)
        #expect(clamped.sensitivity == 0.5)
        #expect(clamped.backgroundOpacity == 0.4)

        let first = AppState(defaults: defaults)
        first.equalizerSettings = clamped

        let reloaded = AppState(defaults: defaults)
        #expect(reloaded.equalizerSettings == clamped)
    }

    @Test("SoundFeedbackPlayer synthesizes valid RIFF WAV for every non-none sound")
    func testSoundSynthesisProducesValidWAV() {
        #expect(SoundFeedbackPlayer.synthesizeWAV(for: .none) == nil)

        for sound in DictationSound.allCases where sound != .none {
            let wav = SoundFeedbackPlayer.synthesizeWAV(for: sound)
            #expect(wav != nil)
            if let wav {
                #expect(wav.count > 44)
                let riff = String(data: wav.prefix(4), encoding: .ascii)
                let wave = String(data: wav.subdata(in: 8..<12), encoding: .ascii)
                #expect(riff == "RIFF")
                #expect(wave == "WAVE")
            }
        }
    }
}
