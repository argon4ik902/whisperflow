import AppKit
import SwiftUI

public enum EqualizerStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case bars
    case wave
    case dots

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .bars: return "Полосы"
        case .wave: return "Волна"
        case .dots: return "Точки"
        }
    }

    public var systemImage: String {
        switch self {
        case .bars: return "waveform"
        case .wave: return "waveform.path.ecg"
        case .dots: return "ellipsis"
        }
    }
}

public enum DictationSound: String, CaseIterable, Codable, Identifiable, Sendable {
    case droplet
    case crystal
    case softTap
    case pulse
    case none

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .droplet: return "Капля"
        case .crystal: return "Кристалл"
        case .softTap: return "Щелчок"
        case .pulse: return "Импульс"
        case .none: return "Без звука"
        }
    }
}

public enum AudioDuckingMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case off
    case duck
    case mute

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Выкл"
        case .duck: return "Приглушать"
        case .mute: return "Полностью глушить"
        }
    }
}

public struct EqualizerSettings: Codable, Equatable, Sendable {
    public var style: EqualizerStyle
    public var scale: Double
    public var sensitivity: Double
    public var barColorHex: String
    public var backgroundColorHex: String
    public var backgroundOpacity: Double
    public var startSound: DictationSound
    public var audioDuckingMode: AudioDuckingMode
    public var duckingLevel: Double

    public static let `default` = EqualizerSettings(
        style: .bars,
        scale: 1.0,
        sensitivity: 1.3,
        barColorHex: "#FFFFFF",
        backgroundColorHex: "#000000",
        backgroundOpacity: 0.86,
        startSound: .droplet,
        audioDuckingMode: .duck,
        duckingLevel: 0.12
    )

    public init(
        style: EqualizerStyle = .bars,
        scale: Double = 1.0,
        sensitivity: Double = 1.3,
        barColorHex: String = "#FFFFFF",
        backgroundColorHex: String = "#000000",
        backgroundOpacity: Double = 0.86,
        startSound: DictationSound = .droplet,
        audioDuckingMode: AudioDuckingMode = .duck,
        duckingLevel: Double = 0.12
    ) {
        self.style = style
        self.scale = min(max(scale, 0.75), 1.6)
        self.sensitivity = min(max(sensitivity, 0.5), 2.5)
        self.barColorHex = barColorHex
        self.backgroundColorHex = backgroundColorHex
        self.backgroundOpacity = min(max(backgroundOpacity, 0.4), 1.0)
        self.startSound = startSound
        self.audioDuckingMode = audioDuckingMode
        self.duckingLevel = min(max(duckingLevel, 0.05), 0.40)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let style = try c.decodeIfPresent(EqualizerStyle.self, forKey: .style) ?? .bars
        let scale = try c.decodeIfPresent(Double.self, forKey: .scale) ?? 1.0
        let sensitivity = try c.decodeIfPresent(Double.self, forKey: .sensitivity) ?? 1.3
        let barColorHex = try c.decodeIfPresent(String.self, forKey: .barColorHex) ?? "#FFFFFF"
        let backgroundColorHex = try c.decodeIfPresent(String.self, forKey: .backgroundColorHex) ?? "#000000"
        let backgroundOpacity = try c.decodeIfPresent(Double.self, forKey: .backgroundOpacity) ?? 0.86
        let startSound = try c.decodeIfPresent(DictationSound.self, forKey: .startSound) ?? .droplet
        let audioDuckingMode = try c.decodeIfPresent(AudioDuckingMode.self, forKey: .audioDuckingMode) ?? .duck
        let duckingLevel = try c.decodeIfPresent(Double.self, forKey: .duckingLevel) ?? 0.12
        self.init(
            style: style,
            scale: scale,
            sensitivity: sensitivity,
            barColorHex: barColorHex,
            backgroundColorHex: backgroundColorHex,
            backgroundOpacity: backgroundOpacity,
            startSound: startSound,
            audioDuckingMode: audioDuckingMode,
            duckingLevel: duckingLevel
        )
    }

    public var barColor: Color {
        Color(hex: barColorHex) ?? .white
    }

    public var backgroundColor: Color {
        (Color(hex: backgroundColorHex) ?? .black).opacity(min(max(backgroundOpacity, 0.4), 1.0))
    }
}

public extension Color {
    init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }

    func toHexString() -> String? {
        guard let nsColor = NSColor(self).usingColorSpace(.sRGB) else {
            return nil
        }
        let r = Int(round(min(max(nsColor.redComponent, 0), 1) * 255.0))
        let g = Int(round(min(max(nsColor.greenComponent, 0), 1) * 255.0))
        let b = Int(round(min(max(nsColor.blueComponent, 0), 1) * 255.0))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}
