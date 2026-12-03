import AppKit
import SwiftUI

public enum FloatingPillContent: Equatable, Sendable {
    case hidden
    case loadingModel(name: String)
    case listening(audioLevel: Float, bands: [Float] = [])
    case transcribing
    case polishing
    case error(message: String)
}

@MainActor
final class WaveformBuffer {
    static let barCount = 7
    var targetBands: [Double] = Array(repeating: 0, count: barCount)
    var displayedBands: [Double] = Array(repeating: 0, count: barCount)
    var displayedLoudness: Double = 0
    var targetLoudness: Double = 0
    var lastTimestamp: TimeInterval?

    func setTargets(level: Float, bands: [Float], sensitivity: Double) {
        let sens = min(max(sensitivity, 0.5), 2.5)
        let rawRMS = max(0.0, Double(level))
        // Emphasize voice loudness smoothly so conversational speech drives 60-95% height.
        let loudness = rawRMS < 0.0025 ? 0.0 : min(1.0, pow(rawRMS * 15.0 * sens, 0.72))
        targetLoudness = loudness

        for i in 0..<Self.barCount {
            let bandVal: Double
            if i < bands.count {
                bandVal = min(1.0, max(0.0, Double(bands[i]) * sens))
            } else {
                bandVal = loudness
            }
            if loudness <= 0.001 && bandVal <= 0.001 {
                targetBands[i] = 0.0
            } else {
                targetBands[i] = min(1.0, loudness * 0.62 + bandVal * 0.38)
            }
        }
    }

    func reset() {
        targetBands = Array(repeating: 0, count: Self.barCount)
        displayedBands = Array(repeating: 0, count: Self.barCount)
        targetLoudness = 0
        displayedLoudness = 0
        lastTimestamp = nil
    }

    func step(at now: TimeInterval) {
        let dt: Double
        if let last = lastTimestamp {
            dt = min(max(now - last, 0.001), 0.05)
        } else {
            dt = 1.0 / 60.0
        }
        lastTimestamp = now

        // Calm, liquid smoothing: responsive to loudness without frantic jitter.
        let attackTau = 0.085
        let releaseTau = 0.24

        let loudTau = targetLoudness > displayedLoudness ? attackTau : releaseTau
        let loudAlpha = 1.0 - exp(-dt / loudTau)
        let nextLoud = displayedLoudness + loudAlpha * (targetLoudness - displayedLoudness)
        displayedLoudness = nextLoud < 0.003 ? 0.0 : nextLoud

        for i in 0..<Self.barCount {
            let target = targetBands[i]
            let current = displayedBands[i]
            let tau = target > current ? attackTau : releaseTau
            let alpha = 1.0 - exp(-dt / tau)
            let next = current + alpha * (target - current)
            displayedBands[i] = next < 0.003 ? 0.0 : next
        }
    }
}

@MainActor
final class FloatingPillModel: ObservableObject {
    @Published var content: FloatingPillContent = .hidden
    @Published var settings: EqualizerSettings = .default
    let waveform = WaveformBuffer()
}

@MainActor
final class NonActivatingPillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
    }
}

@MainActor
public final class FloatingPillController {
    private static let bottomMargin: CGFloat = 56

    private let model = FloatingPillModel()
    private var panel: NonActivatingPillPanel?
    private var hostingView: NSHostingView<FloatingPillView>?

    public init() {}

    public var isVisible: Bool {
        panel?.isVisible ?? false
    }

    public func applySettings(_ settings: EqualizerSettings) {
        if model.settings != settings {
            model.settings = settings
            if isVisible {
                showAndPosition()
            }
        }
    }

    private func ensurePanel() -> (NonActivatingPillPanel, NSHostingView<FloatingPillView>) {
        if let panel, let hostingView {
            return (panel, hostingView)
        }

        let rootView = FloatingPillView(model: model)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.autoresizingMask = [.width, .height]

        let initialRect = NSRect(x: 0, y: 0, width: 110, height: 38)
        let panel = NonActivatingPillPanel(contentRect: initialRect)
        panel.contentView = hostingView

        self.hostingView = hostingView
        self.panel = panel
        return (panel, hostingView)
    }

    public func update(
        phase: RecordingPhase,
        processingState: WorkerProcessingState?,
        audioLevel: Float,
        audioBands: [Float] = [],
        loadingModelName: String? = nil,
        transientError: String?
    ) {
        let nextContent = Self.resolveContent(
            phase: phase,
            processingState: processingState,
            audioLevel: audioLevel,
            audioBands: audioBands,
            loadingModelName: loadingModelName,
            transientError: transientError
        )

        if case .listening(let lvl, let bands) = nextContent {
            model.waveform.setTargets(
                level: lvl,
                bands: bands,
                sensitivity: model.settings.sensitivity
            )
            if case .listening = model.content {
                if !(panel?.isVisible ?? false) {
                    showAndPosition()
                }
                return
            }
        } else {
            model.waveform.reset()
        }

        if model.content != nextContent {
            model.content = nextContent
        }

        switch nextContent {
        case .hidden:
            hide()
        case .loadingModel, .listening, .transcribing, .polishing, .error:
            showAndPosition()
        }
    }

    public func hide() {
        if let panel, panel.isVisible {
            panel.orderOut(nil)
        }
    }

    public static func resolveContent(
        phase: RecordingPhase,
        processingState: WorkerProcessingState?,
        audioLevel: Float,
        audioBands: [Float] = [],
        loadingModelName: String? = nil,
        transientError: String?
    ) -> FloatingPillContent {
        if let transientError, !transientError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .error(message: transientError)
        }

        switch phase {
        case .recordingHold, .recordingToggle:
            return .listening(audioLevel: audioLevel, bands: audioBands)
        case .processing:
            switch processingState {
            case .polishing:
                return .polishing
            case .transcribing, .none:
                return .transcribing
            }
        case .idle:
            if let loadingModelName, !loadingModelName.isEmpty {
                return .loadingModel(name: loadingModelName)
            }
            return .hidden
        }
    }

    private func showAndPosition() {
        let (panel, hostingView) = ensurePanel()
        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize
        let scale = CGFloat(model.settings.scale)
        let width = max(fittingSize.width, 76 * scale)
        let height = max(fittingSize.height, 34 * scale)

        let screen = Self.screenContainingMouse() ?? NSScreen.main ?? NSScreen.screens.first
        if let screen {
            let visible = screen.visibleFrame
            let originX = visible.midX - (width / 2.0)
            let originY = visible.minY + Self.bottomMargin
            let targetFrame = NSRect(x: originX, y: originY, width: width, height: height)
            if !panel.isVisible || panel.frame != targetFrame {
                panel.setFrame(targetFrame, display: true)
            }
        } else {
            let targetSize = NSSize(width: width, height: height)
            if !panel.isVisible || panel.frame.size != targetSize {
                panel.setContentSize(targetSize)
            }
        }

        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private static func screenContainingMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
    }
}

struct FloatingPillView: View {
    @ObservedObject var model: FloatingPillModel

    var body: some View {
        Group {
            switch model.content {
            case .hidden:
                EmptyView()

            case .listening:
                EqualizerCanvasView(
                    waveform: model.waveform,
                    settings: model.settings,
                    isProcessing: false
                )
                .modifier(PillContainerModifier(settings: model.settings))

            case .loadingModel, .transcribing, .polishing:
                EqualizerCanvasView(
                    waveform: model.waveform,
                    settings: model.settings,
                    isProcessing: true
                )
                .modifier(PillContainerModifier(settings: model.settings))

            case .error(let message):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .frame(maxWidth: 320, alignment: .leading)
                }
                .modifier(PillContainerModifier(settings: model.settings))
            }
        }
        .fixedSize()
    }
}

public struct EqualizerPreviewPill: View {
    let settings: EqualizerSettings
    let isSimulatingVoice: Bool

    public init(settings: EqualizerSettings, isSimulatingVoice: Bool) {
        self.settings = settings
        self.isSimulatingVoice = isSimulatingVoice
    }

    public var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let simulated = Self.makeSimulatedLevels(at: t, active: isSimulatingVoice, sensitivity: settings.sensitivity)
            EqualizerRenderSurface(
                levels: simulated.bands,
                loudness: simulated.loudness,
                phase: t,
                settings: settings,
                isProcessing: false
            )
            .modifier(PillContainerModifier(settings: settings))
        }
    }

    private static func makeSimulatedLevels(
        at t: TimeInterval,
        active: Bool,
        sensitivity: Double
    ) -> (bands: [Double], loudness: Double) {
        guard active else {
            return (Array(repeating: 0.0, count: 7), 0.0)
        }
        let envelope = 0.55 + 0.40 * sin(t * 2.6) * cos(t * 1.1)
        let sens = min(max(sensitivity, 0.5), 2.5)
        let loudness = min(1.0, max(0.08, envelope * (sens / 1.3)))
        let bands = (0..<7).map { i -> Double in
            let wave = 0.5 + 0.5 * sin(t * 3.8 + Double(i) * 0.85)
            return min(1.0, max(0.05, loudness * (0.55 + 0.45 * wave)))
        }
        return (bands, loudness)
    }
}

private struct PillContainerModifier: ViewModifier {
    let settings: EqualizerSettings

    func body(content: Content) -> some View {
        let s = CGFloat(settings.scale)
        content
            .padding(.horizontal, 18 * s)
            .padding(.vertical, 10 * s)
            .background(
                Capsule(style: .continuous)
                    .fill(settings.backgroundColor)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
    }
}

private struct EqualizerCanvasView: View {
    let waveform: WaveformBuffer
    let settings: EqualizerSettings
    let isProcessing: Bool

    var body: some View {
        TimelineView(.animation) { timeline in
            let now = timeline.date.timeIntervalSinceReferenceDate
            let _ = waveform.step(at: now)
            EqualizerRenderSurface(
                levels: waveform.displayedBands,
                loudness: waveform.displayedLoudness,
                phase: now,
                settings: settings,
                isProcessing: isProcessing
            )
        }
    }
}

private struct EqualizerRenderSurface: View {
    let levels: [Double]
    let loudness: Double
    let phase: TimeInterval
    let settings: EqualizerSettings
    let isProcessing: Bool

    private static let bandOrder: [Int] = [0, 2, 4, 3, 5, 1, 6]
    private static let contourScale: [Double] = [0.60, 0.82, 0.96, 1.0, 0.96, 0.82, 0.60]

    var body: some View {
        let s = CGFloat(settings.scale)
        let canvasWidth: CGFloat = (settings.style == .wave ? 68.0 : 54.0) * s
        let canvasHeight: CGFloat = 24.0 * s

        Canvas { context, size in
            if isProcessing {
                drawProcessingPulse(in: &context, size: size, scale: s)
                return
            }

            switch settings.style {
            case .bars:
                drawBars(in: &context, size: size, scale: s)
            case .wave:
                drawWave(in: &context, size: size, scale: s)
            case .dots:
                drawDots(in: &context, size: size, scale: s)
            }
        }
        .frame(width: canvasWidth, height: canvasHeight)
    }

    private func drawBars(in context: inout GraphicsContext, size: CGSize, scale s: CGFloat) {
        let barWidth: CGFloat = 3.6 * s
        let barSpacing: CGFloat = 4.2 * s
        let minBarHeight: CGFloat = 3.8 * s
        let maxBarHeight: CGFloat = size.height
        let count = Self.bandOrder.count
        let totalWidth = CGFloat(count) * barWidth + CGFloat(count - 1) * barSpacing
        let startX = (size.width - totalWidth) / 2.0
        let midY = size.height / 2.0

        for (index, bandIndex) in Self.bandOrder.enumerated() {
            let energy = bandIndex < levels.count ? levels[bandIndex] : 0.0
            let height = CGFloat(
                Double(minBarHeight)
                    + Double(maxBarHeight - minBarHeight) * energy * Self.contourScale[index]
            )
            let x = startX + CGFloat(index) * (barWidth + barSpacing)
            let rect = CGRect(x: x, y: midY - height / 2.0, width: barWidth, height: height)
            let path = Path(roundedRect: rect, cornerRadius: barWidth / 2.0)
            context.fill(path, with: .color(settings.barColor.opacity(0.48 + 0.52 * energy)))
        }
    }

    private func drawWave(in context: inout GraphicsContext, size: CGSize, scale s: CGFloat) {
        let midY = size.height / 2.0
        let maxAmp = (size.height / 2.0) - 2.0 * s
        let amp = max(1.0 * s, maxAmp * CGFloat(loudness))
        let steps = 40

        var path = Path()
        for step in 0...steps {
            let t = Double(step) / Double(steps)
            let x = CGFloat(t) * size.width
            let window = sin(.pi * t)
            let wave1 = sin(t * .pi * 3.0 - phase * 6.5)
            let wave2 = 0.45 * sin(t * .pi * 5.0 + phase * 4.2)
            let y = midY + CGFloat((wave1 + wave2) * 0.68 * window) * amp
            if step == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }

        context.stroke(
            path,
            with: .color(settings.barColor.opacity(0.28)),
            style: StrokeStyle(lineWidth: 4.5 * s, lineCap: .round, lineJoin: .round)
        )
        context.stroke(
            path,
            with: .color(settings.barColor.opacity(0.60 + 0.40 * loudness)),
            style: StrokeStyle(lineWidth: 2.2 * s, lineCap: .round, lineJoin: .round)
        )
    }

    private func drawDots(in context: inout GraphicsContext, size: CGSize, scale s: CGFloat) {
        let dotBase: CGFloat = 4.2 * s
        let spacing: CGFloat = 4.0 * s
        let count = Self.bandOrder.count
        let totalWidth = CGFloat(count) * dotBase + CGFloat(count - 1) * spacing
        let startX = (size.width - totalWidth) / 2.0
        let midY = size.height / 2.0
        let maxOffset = (size.height - dotBase) / 2.0

        for (index, bandIndex) in Self.bandOrder.enumerated() {
            let energy = bandIndex < levels.count ? levels[bandIndex] : 0.0
            let radius = dotBase * (0.82 + 0.36 * CGFloat(energy))
            let lift = CGFloat(sin(phase * 5.0 + Double(index) * 0.7)) * maxOffset * CGFloat(energy) * CGFloat(Self.contourScale[index])
            let centerX = startX + CGFloat(index) * (dotBase + spacing) + dotBase / 2.0
            let rect = CGRect(
                x: centerX - radius / 2.0,
                y: midY + lift - radius / 2.0,
                width: radius,
                height: radius
            )
            context.fill(Path(ellipseIn: rect), with: .color(settings.barColor.opacity(0.45 + 0.55 * energy)))
        }
    }

    private func drawProcessingPulse(in context: inout GraphicsContext, size: CGSize, scale s: CGFloat) {
        let dotSize: CGFloat = 4.6 * s
        let spacing: CGFloat = 6.0 * s
        let count = 3
        let totalWidth = CGFloat(count) * dotSize + CGFloat(count - 1) * spacing
        let startX = (size.width - totalWidth) / 2.0
        let midY = size.height / 2.0

        for i in 0..<count {
            let wave = 0.5 + 0.5 * sin(phase * 4.5 - Double(i) * 0.9)
            let radius = dotSize * (0.75 + 0.35 * CGFloat(wave))
            let cx = startX + CGFloat(i) * (dotSize + spacing) + dotSize / 2.0
            let rect = CGRect(x: cx - radius / 2.0, y: midY - radius / 2.0, width: radius, height: radius)
            context.fill(Path(ellipseIn: rect), with: .color(settings.barColor.opacity(0.35 + 0.65 * wave)))
        }
    }
}
