import AppKit
import Observation
import QuartzCore
import SwiftUI

public enum OverlayState: Equatable, Sendable {
    case hidden
    case loadingModel
    case recording(locked: Bool)
    case transcribing
    case error(String)
}

@MainActor
public final class OverlayHUD {
    private enum Layout {
        static let panelWidth: CGFloat = 400
        static let pillHeight: CGFloat = 36
        static let topShadowPadding: CGFloat = 18
        static let bottomShadowPadding: CGFloat = 24
        static let bottomScreenMargin: CGFloat = 24
        static var panelHeight: CGFloat {
            pillHeight + topShadowPadding + bottomShadowPadding
        }
    }

    private let model = OverlayModel()
    private var panel: OverlayPanel?

    private var hideTask: Task<Void, Never>?
    private var errorAutoHideTask: Task<Void, Never>?
    private var levelLoopTask: Task<Void, Never>?

    public init() {
        // Panel & SwiftUI hosting view are created lazily on first presentation
        // to keep launch & idle memory minimal.
    }

    private func ensurePanel() -> OverlayPanel {
        if let existing = panel {
            return existing
        }

        let initialRect = NSRect(
            x: 0,
            y: 0,
            width: Layout.panelWidth,
            height: Layout.panelHeight
        )
        let newPanel = OverlayPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .statusBar
        newPanel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.ignoresMouseEvents = true
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.alphaValue = 0

        let hostingView = NSHostingView(
            rootView: OverlayPillView(
                model: model,
                pillHeight: Layout.pillHeight,
                topPadding: Layout.topShadowPadding,
                bottomPadding: Layout.bottomShadowPadding
            )
        )
        hostingView.frame = NSRect(origin: .zero, size: initialRect.size)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        newPanel.contentView = hostingView

        panel = newPanel
        return newPanel
    }

    public func update(state: OverlayState) {
        if state == model.state {
            if case .error = state {
                scheduleErrorAutoHide()
            }
            return
        }

        errorAutoHideTask?.cancel()
        errorAutoHideTask = nil

        let wasHidden = model.state == .hidden
        model.state = state

        switch state {
        case .hidden:
            stopLevelLoop()
            model.resetLevels()
            animateOut()

        case .recording:
            model.displayedState = state
            startLevelLoop()
            let activePanel = ensurePanel()
            if wasHidden || !activePanel.isVisible {
                positionPanel(activePanel)
                animateIn(activePanel)
            } else {
                hideTask?.cancel()
                hideTask = nil
                model.isVisible = true
            }

        case .loadingModel, .transcribing:
            stopLevelLoop()
            model.resetLevels()
            model.displayedState = state
            let activePanel = ensurePanel()
            if wasHidden || !activePanel.isVisible {
                positionPanel(activePanel)
                animateIn(activePanel)
            } else {
                hideTask?.cancel()
                hideTask = nil
                model.isVisible = true
            }

        case .error:
            stopLevelLoop()
            model.resetLevels()
            model.displayedState = state
            let activePanel = ensurePanel()
            if wasHidden || !activePanel.isVisible {
                positionPanel(activePanel)
                animateIn(activePanel)
            } else {
                hideTask?.cancel()
                hideTask = nil
                model.isVisible = true
            }
            scheduleErrorAutoHide()
        }
    }

    public func updateLevel(_ level: Float) {
        guard case .recording = model.state else { return }
        let sanitized: Float = level.isFinite ? min(max(level, 0), 1) : 0
        model.ingestLevel(sanitized)
    }

    // MARK: - Presentation

    private func positionPanel(_ panel: OverlayPanel) {
        guard let screen = targetScreen() else { return }
        let visibleFrame = screen.visibleFrame
        let width = min(Layout.panelWidth, visibleFrame.width)
        let height = Layout.panelHeight

        let originX = visibleFrame.midX - (width / 2)
        let originY = visibleFrame.minY + Layout.bottomScreenMargin - Layout.bottomShadowPadding

        let frame = NSRect(
            x: originX.rounded(.toNearestOrAwayFromZero),
            y: originY.rounded(.toNearestOrAwayFromZero),
            width: width,
            height: height
        )
        panel.setFrame(frame, display: false)
    }

    private func targetScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func animateIn(_ panel: OverlayPanel) {
        hideTask?.cancel()
        hideTask = nil

        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }

        model.isVisible = true

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    private func animateOut() {
        hideTask?.cancel()
        model.isVisible = false

        guard let activePanel = panel else { return }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            activePanel.animator().alphaValue = 0
        }

        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self else { return }
            guard self.model.state == .hidden else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func scheduleErrorAutoHide() {
        errorAutoHideTask?.cancel()
        errorAutoHideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self else { return }
            if case .error = self.model.state {
                self.update(state: .hidden)
            }
        }
    }

    // MARK: - Audio Level Smoothing Loop (30 fps)

    private func startLevelLoop() {
        guard levelLoopTask == nil else { return }
        levelLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let self else { break }
                self.model.stepAnimation(dt: 0.033)
            }
        }
    }

    private func stopLevelLoop() {
        levelLoopTask?.cancel()
        levelLoopTask = nil
    }
}

// MARK: - Non-Activating Panel

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Observable State

@Observable
@MainActor
private final class OverlayModel {
    var state: OverlayState = .hidden
    var displayedState: OverlayState = .loadingModel
    var isVisible: Bool = false

    var barLevels: [CGFloat] = [0, 0, 0, 0, 0]
    var pulsePhase: Double = 0

    @ObservationIgnored private var targetLevel: Float = 0
    @ObservationIgnored private var smoothedLevel: Float = 0
    @ObservationIgnored private var waveformPhase: Double = 0
    @ObservationIgnored private var timeSinceLastLevel: Double = 0

    private static let barWeights: [Double] = [0.56, 0.86, 1.0, 0.86, 0.56]
    private static let barFrequencies: [Double] = [7.4, 9.8, 8.6, 10.4, 6.9]
    private static let barOffsets: [Double] = [0.0, 1.3, 2.5, 3.8, 5.1]

    func ingestLevel(_ level: Float) {
        targetLevel = level
        timeSinceLastLevel = 0

        // Immediate fast-attack response so speech onsets feel instantaneous.
        if level > smoothedLevel {
            smoothedLevel += (level - smoothedLevel) * 0.45
            recomputeBars()
        }
    }

    func stepAnimation(dt: Double) {
        waveformPhase += dt
        pulsePhase += dt
        timeSinceLastLevel += dt

        // Gently decay target if audio buffers pause briefly (tuned for 30 fps).
        if timeSinceLastLevel > 0.12 {
            targetLevel *= 0.74
        }

        // Fast attack, smooth decay (30 fps equivalent of 60 fps 0.42 / 0.14).
        let alpha: Float = targetLevel > smoothedLevel ? 0.66 : 0.26
        smoothedLevel += (targetLevel - smoothedLevel) * alpha
        if smoothedLevel < 0.002 {
            smoothedLevel = 0
        }

        recomputeBars()
    }

    func resetLevels() {
        targetLevel = 0
        smoothedLevel = 0
        timeSinceLastLevel = 0
        barLevels = [0, 0, 0, 0, 0]
    }

    private func recomputeBars() {
        // Perceptual lift so conversational speech feels lively across 0...1.
        let shaped = pow(Double(smoothedLevel), 0.72)
        var next = barLevels
        for i in 0..<5 {
            let weight = Self.barWeights[i]
            let wave = sin(waveformPhase * Self.barFrequencies[i] + Self.barOffsets[i])
            let modulation = 0.82 + 0.18 * wave
            let idleBreath = 0.04 + 0.03 * (0.5 + 0.5 * wave)
            let value = min(max(shaped * weight * modulation + idleBreath * (1 - shaped), 0), 1)
            next[i] = CGFloat(value)
        }
        barLevels = next
    }
}

// MARK: - SwiftUI Pill View

private struct OverlayPillView: View {
    let model: OverlayModel
    let pillHeight: CGFloat
    let topPadding: CGFloat
    let bottomPadding: CGFloat

    var body: some View {
        ZStack {
            pillBody
                .scaleEffect(model.isVisible ? 1.0 : 0.96)
                .offset(y: model.isVisible ? 0 : 4)
                .animation(.spring(response: 0.24, dampingFraction: 0.86), value: model.displayedState)
                .animation(.easeOut(duration: 0.18), value: model.isVisible)
        }
        .padding(.horizontal, 24)
        .padding(.top, topPadding)
        .padding(.bottom, bottomPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var pillBody: some View {
        if #available(macOS 26.0, *) {
            pillContent
                .frame(height: pillHeight)
                .padding(.horizontal, 14)
                .glassEffect(.regular.tint(.black.opacity(0.35)), in: .capsule)
                .shadow(color: .black.opacity(0.32), radius: 12, x: 0, y: 5)
        } else {
            pillContent
                .frame(height: pillHeight)
                .padding(.horizontal, 14)
                .background {
                    ZStack {
                        VisualEffectCapsule()
                        Capsule()
                            .fill(Color.black.opacity(0.28))
                    }
                    .clipShape(Capsule())
                }
                .overlay {
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.40), radius: 14, x: 0, y: 6)
                .shadow(color: .black.opacity(0.18), radius: 3, x: 0, y: 1)
        }
    }

    @ViewBuilder
    private var pillContent: some View {
        switch model.displayedState {
        case .hidden:
            EmptyView()

        case .recording(let locked):
            HStack(spacing: 9) {
                if locked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color(red: 0.98, green: 0.78, blue: 0.36))
                        .frame(width: 12, height: 12)
                } else {
                    PulsingDot(phase: model.pulsePhase)
                }

                WaveformBars(levels: model.barLevels)

                Text(locked ? "Locked · tap ⌥" : "Listening")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.88))
                    .lineLimit(1)
                    .fixedSize()
            }

        case .transcribing:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.78)
                    .frame(width: 14, height: 14)

                Text("Transcribing")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.88))
                    .lineLimit(1)
                    .fixedSize()
            }

        case .loadingModel:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.78)
                    .frame(width: 14, height: 14)

                Text("Loading Nano…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.88))
                    .lineLimit(1)
                    .fixedSize()
            }

        case .error(let message):
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(red: 0.98, green: 0.62, blue: 0.30))

                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.90))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }
}

private struct PulsingDot: View {
    let phase: Double

    private var pulse: Double {
        0.5 + 0.5 * sin(phase * 3.6)
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(Color(red: 0.96, green: 0.29, blue: 0.29).opacity(0.16 + 0.26 * pulse))
                .frame(width: 12, height: 12)
                .scaleEffect(0.82 + 0.34 * pulse)

            Circle()
                .fill(Color(red: 0.96, green: 0.29, blue: 0.29))
                .frame(width: 6.5, height: 6.5)
        }
        .frame(width: 12, height: 12)
    }
}

private struct WaveformBars: View {
    let levels: [CGFloat]

    private let minBarHeight: CGFloat = 4
    private let maxBarHeight: CGFloat = 18

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<levels.count, id: \.self) { index in
                let level = levels[index]
                let barHeight = minBarHeight + (maxBarHeight - minBarHeight) * level
                Capsule()
                    .fill(Color.white.opacity(0.45 + 0.50 * Double(level)))
                    .frame(width: 2.5, height: barHeight)
            }
        }
        .frame(height: maxBarHeight, alignment: .center)
    }
}

// MARK: - Frosted Glass Capsule

private struct VisualEffectCapsule: NSViewRepresentable {
    func makeNSView(context: Context) -> CapsuleVisualEffectView {
        let view = CapsuleVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = true
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: CapsuleVisualEffectView, context: Context) {
        nsView.appearance = NSAppearance(named: .darkAqua)
    }
}

private final class CapsuleVisualEffectView: NSVisualEffectView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }
}
