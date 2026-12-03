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
    var lastTimestamp: TimeInterval?

    func setTargets(level: Float, bands: [Float]) {
        let fallback = Double(min(max(level * 3.0, 0.0), 1.0))
        for i in 0..<Self.barCount {
            if i < bands.count {
                targetBands[i] = Double(min(max(bands[i], 0.0), 1.0))
            } else {
                targetBands[i] = fallback
            }
        }
    }

    func reset() {
        targetBands = Array(repeating: 0, count: Self.barCount)
        displayedBands = Array(repeating: 0, count: Self.barCount)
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

        let attackTau = 0.045
        let releaseTau = 0.15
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

    private func ensurePanel() -> (NonActivatingPillPanel, NSHostingView<FloatingPillView>) {
        if let panel, let hostingView {
            return (panel, hostingView)
        }

        let rootView = FloatingPillView(model: model)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.autoresizingMask = [.width, .height]

        let initialRect = NSRect(x: 0, y: 0, width: 220, height: 42)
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
            model.waveform.setTargets(level: lvl, bands: bands)
            if case .listening = model.content {
                // Already showing the listening pill — Canvas reads model.waveform at display VSync
                // without triggering SwiftUI layout passes on every audio packet.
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
        let fittingSize = hostingView.fittingSize
        let width = max(fittingSize.width, 160)
        let height = max(fittingSize.height, 40)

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

            case .loadingModel(let name):
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .colorScheme(.dark)
                    Text("Loading \(name)…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                }
                .modifier(PillContainerModifier())

            case .listening:
                HStack(spacing: 10) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)

                    Text("Listening")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)

                    AudioLevelMeterView(waveform: model.waveform)
                }
                .modifier(PillContainerModifier())

            case .transcribing:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .colorScheme(.dark)
                    Text("Transcribing…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                }
                .modifier(PillContainerModifier())

            case .polishing:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .colorScheme(.dark)
                    Text("Polishing…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                }
                .modifier(PillContainerModifier())

            case .error(let message):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .frame(maxWidth: 340, alignment: .leading)
                }
                .modifier(PillContainerModifier())
            }
        }
        .fixedSize()
    }
}

private struct PillContainerModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.black.opacity(0.84))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
    }
}

private struct AudioLevelMeterView: View {
    let waveform: WaveformBuffer

    // Symmetrical voice contour: outer bars track bass & sibilants, inner bars track vowel formants.
    private static let bandOrder: [Int] = [0, 2, 4, 3, 5, 1, 6]
    private static let contourScale: [Double] = [0.62, 0.82, 0.95, 1.0, 0.95, 0.82, 0.62]
    private static let barWidth: CGFloat = 3.0
    private static let barSpacing: CGFloat = 3.0
    private static let minBarHeight: CGFloat = 3.5
    private static let maxBarHeight: CGFloat = 20.0

    var body: some View {
        let totalWidth =
            CGFloat(Self.bandOrder.count) * Self.barWidth
            + CGFloat(Self.bandOrder.count - 1) * Self.barSpacing

        TimelineView(.animation) { timeline in
            Canvas { context, size in
                let now = timeline.date.timeIntervalSinceReferenceDate
                waveform.step(at: now)

                let midY = size.height / 2.0
                for (index, bandIndex) in Self.bandOrder.enumerated() {
                    let energy = waveform.displayedBands[bandIndex]
                    let height = CGFloat(
                        Double(Self.minBarHeight)
                            + Double(Self.maxBarHeight - Self.minBarHeight)
                                * energy
                                * Self.contourScale[index]
                    )
                    let x = CGFloat(index) * (Self.barWidth + Self.barSpacing)
                    let rect = CGRect(
                        x: x,
                        y: midY - height / 2.0,
                        width: Self.barWidth,
                        height: height
                    )
                    let path = Path(roundedRect: rect, cornerRadius: Self.barWidth / 2.0)
                    context.fill(path, with: .color(Color.white.opacity(0.55 + 0.45 * energy)))
                }
            }
            .frame(width: totalWidth, height: Self.maxBarHeight)
        }
    }
}
