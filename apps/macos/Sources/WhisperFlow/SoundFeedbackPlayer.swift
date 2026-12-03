import AVFoundation
import Foundation

public final class SoundFeedbackPlayer: @unchecked Sendable {
    public static let shared = SoundFeedbackPlayer()

    private let playQueue = DispatchQueue(label: "com.whisperflow.sound-feedback", qos: .userInteractive)
    private var cachedWAVs: [DictationSound: Data] = [:]
    private var activePlayer: AVAudioPlayer?

    public init() {}

    public func play(_ sound: DictationSound) {
        guard sound != .none else { return }
        playQueue.async { [weak self] in
            guard let self else { return }
            let wavData: Data
            if let cached = self.cachedWAVs[sound] {
                wavData = cached
            } else if let generated = Self.synthesizeWAV(for: sound) {
                self.cachedWAVs[sound] = generated
                wavData = generated
            } else {
                return
            }

            do {
                let player = try AVAudioPlayer(data: wavData)
                player.volume = 0.65
                player.prepareToPlay()
                player.play()
                self.activePlayer = player
            } catch {
                self.activePlayer = nil
            }
        }
    }

    public static func synthesizeWAV(for sound: DictationSound) -> Data? {
        guard sound != .none else { return nil }

        let sampleRate = 44_100
        let duration: Double
        switch sound {
        case .droplet: duration = 0.095
        case .crystal: duration = 0.14
        case .softTap: duration = 0.04
        case .pulse: duration = 0.11
        case .none: return nil
        }

        let frameCount = max(1, Int(Double(sampleRate) * duration))
        var pcm = Data(capacity: frameCount * 2)
        var phase = 0.0
        var phase2 = 0.0

        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            let progress = Double(i) / Double(frameCount)
            let sample: Double

            switch sound {
            case .droplet:
                // Silky water-drop pitch glide upward
                let freq = 290.0 + 480.0 * pow(progress, 0.72)
                phase += (2.0 * .pi * freq) / Double(sampleRate)
                let env = sin(.pi * min(1.0, progress * 1.15)) * exp(-progress * 3.2)
                sample = sin(phase) * env * 0.62

            case .crystal:
                // Airy glass fifth chime
                phase += (2.0 * .pi * 920.0) / Double(sampleRate)
                phase2 += (2.0 * .pi * 1380.0) / Double(sampleRate)
                let attack = min(1.0, t / 0.006)
                let decay = exp(-progress * 5.0)
                sample = (sin(phase) * 0.65 + sin(phase2) * 0.35) * attack * decay * 0.50

            case .softTap:
                // Crisp muted tactile click
                let freq = 460.0 - 210.0 * progress
                phase += (2.0 * .pi * freq) / Double(sampleRate)
                let attack = min(1.0, t / 0.002)
                let decay = exp(-progress * 8.5)
                sample = sin(phase) * attack * decay * 0.70

            case .pulse:
                // Warm synth upward blip
                let freq = 340.0 + 190.0 * progress
                phase += (2.0 * .pi * freq) / Double(sampleRate)
                phase2 += (2.0 * .pi * freq * 2.0) / Double(sampleRate)
                let attack = min(1.0, t / 0.008)
                let decay = exp(-progress * 3.8)
                sample = (sin(phase) * 0.8 + sin(phase2) * 0.2) * attack * decay * 0.55

            case .none:
                sample = 0.0
            }

            let clamped = max(-1.0, min(1.0, sample))
            var int16Sample = Int16(clamped * 32_767.0).littleEndian
            withUnsafeBytes(of: &int16Sample) { pcm.append(contentsOf: $0) }
        }

        return wrapPCMAsWAV(pcmData: pcm, sampleRate: UInt32(sampleRate), channels: 1, bitsPerSample: 16)
    }

    private static func wrapPCMAsWAV(
        pcmData: Data,
        sampleRate: UInt32,
        channels: UInt16,
        bitsPerSample: UInt16
    ) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcmData.count)
        let chunkSize = 36 + dataSize

        var wav = Data(capacity: 44 + pcmData.count)
        wav.append("RIFF".data(using: .ascii)!)
        appendLE(chunkSize, to: &wav)
        wav.append("WAVE".data(using: .ascii)!)
        wav.append("fmt ".data(using: .ascii)!)
        appendLE(UInt32(16), to: &wav)
        appendLE(UInt16(1), to: &wav)
        appendLE(channels, to: &wav)
        appendLE(sampleRate, to: &wav)
        appendLE(byteRate, to: &wav)
        appendLE(blockAlign, to: &wav)
        appendLE(bitsPerSample, to: &wav)
        wav.append("data".data(using: .ascii)!)
        appendLE(dataSize, to: &wav)
        wav.append(pcmData)
        return wav
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
