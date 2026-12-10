import AppKit
import SwiftUI
import VoiceAssistantCore
import VoiceAssistantMac

/// Where the checklist goes, without AppKit's screens: beside the front window's top right corner (outside it when
/// there's room on its display, else just inside, below the title bar), or, with no window, at the top right of the
/// notch's display. Frames are AppKit's (y up); the window comes in Accessibility's coordinates.
enum StepChecklistPlacement {
    static let gap: CGFloat = 10
    static let titleBar: CGFloat = 44

    /// - Parameters:
    ///   - size: The checklist's size.
    ///   - window: The front window, in Accessibility's coordinates; nil when unknown.
    ///   - screens: The displays' frames, the main display first; `visibleFrames` the same without the menu bar and the
    ///     Dock.
    ///   - notch: Where the pill hangs, to pick its display when there's no window.
    static func frame(
        _ size: CGSize, window: ScreenRect?, screens: [CGRect], visibleFrames: [CGRect], notch: CGPoint?
    ) -> CGRect? {
        guard let mainTop = screens.first?.maxY else { return nil }
        let visible: (Int) -> CGRect = { visibleFrames.indices.contains($0) ? visibleFrames[$0] : screens[$0] }
        if let window, !window.isEmpty {
            let rect = PointerGeometry.appKitRect(window, mainTop: mainTop)
            if let index = PointerGeometry.screenIndex(for: rect, in: screens) {
                let area = visible(index)
                let top = min(rect.maxY, area.maxY)
                let outside = CGRect(x: rect.maxX + gap, y: top - size.height, width: size.width, height: size.height)
                if area.contains(outside) {
                    return outside
                }

                let inside = CGRect(
                    x: min(rect.maxX, area.maxX) - gap - size.width, y: top - titleBar - size.height,
                    width: size.width, height: size.height)
                return clamp(inside, to: area)
            }
        }

        let index = notch.flatMap { point in screens.firstIndex { $0.insetBy(dx: -1, dy: -1).contains(point) } } ?? 0
        let area = visible(index)
        return clamp(
            CGRect(x: area.maxX - gap - size.width, y: area.maxY - gap - size.height, width: size.width,
                   height: size.height),
            to: area)
    }

    private static func clamp(_ rect: CGRect, to area: CGRect) -> CGRect {
        CGRect(x: min(max(rect.minX, area.minX), max(area.minX, area.maxX - rect.width)),
               y: min(max(rect.minY, area.minY), max(area.minY, area.maxY - rect.height)),
               width: rect.width, height: rect.height)
    }
}

/// The steps of a task with several, on a small glass card: each with a circle while it waits its turn, a spinner while
/// it runs, ✓ once done, ✕ when it failed, and a pause sign while Jarvis waits for an answer.
struct StepChecklistView: View {
    let checklist: StepChecklist
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// The most steps shown; a plan has at most 8, chained commands a few.
    static let maxSteps = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                BeaconShape().fill(PointerColours.beacon).frame(width: 10, height: 11)
                Text(title)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(checklist.steps.prefix(Self.maxSteps).enumerated()), id: \.offset) { _, step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    icon(step.state).frame(width: 14, height: 14).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                    Text(step.title)
                        .font(.system(size: 12.5, weight: step.state == .running ? .semibold : .regular))
                        .foregroundStyle(step.state == .pending ? Color.secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(step.title), \(Self.stateName(step.state))")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minWidth: 180, maxWidth: 300, alignment: .leading)
        .background { card }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PointerColours.glow.opacity(0.45), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .fixedSize()
    }

    private var title: String {
        let done = checklist.steps.filter { $0.state == .done }.count
        if checklist.finished {
            if checklist.steps.contains(where: { $0.state == .failed }) { return "Couldn't finish" }
            if checklist.steps.contains(where: { $0.state == .waiting }) { return "Waiting for you" }
            if done == checklist.steps.count { return "Done" }
        }

        return "Step \(min(checklist.steps.count, done + 1)) of \(checklist.steps.count)"
    }

    @ViewBuilder private func icon(_ state: TaskStep.State) -> some View {
        switch state {
        case .pending:
            Image(systemName: "circle").font(.system(size: 12)).foregroundStyle(.tertiary)
        case .running:
            if reduceMotion || !Motion.isEnabled {
                Image(systemName: "circle.dotted").font(.system(size: 12, weight: .bold))
                    .foregroundStyle(PointerColours.tether)
            } else {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            }
        case .done:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(.red)
        case .waiting:
            Image(systemName: "pause.circle.fill").font(.system(size: 12)).foregroundStyle(.orange)
        }
    }

    static func stateName(_ state: TaskStep.State) -> String {
        switch state {
        case .pending: return "to do"
        case .running: return "in progress"
        case .done: return "done"
        case .failed: return "failed"
        case .waiting: return "waiting for you"
        }
    }

    @ViewBuilder private var card: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        if reduceTransparency {
            shape.fill(.background)
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: shape)
            } else {
                shape.fill(.regularMaterial)
            }
            #else
            shape.fill(.regularMaterial)
            #endif
        }
    }
}

/// The checklist's panel: shown while a task runs, gone `lingerTime` after it ends (`ActionCueOverlay`).
@MainActor
final class StepChecklistPanel {
    static let lingerTime: TimeInterval = 2

    private let panel: FloatingPanel
    private let host: NSHostingView<AnyView>
    private let clickThrough: ClickThroughWindows
    private var hideTimer: Timer?
    private var window: ScreenRect?
    private var hiding = false

    init(clickThrough: ClickThroughWindows) {
        self.clickThrough = clickThrough
        host = NSHostingView(rootView: AnyView(EmptyView()))
        host.sizingOptions = []
        panel = FloatingPanel.make(view: host)
        panel.ignoresMouseEvents = true
        panel.appearance = nil
    }

    func show(_ checklist: StepChecklist) {
        hideTimer?.invalidate()
        hideTimer = nil
        let view = StepChecklistView(checklist: checklist)
        let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
        // The first window it was attached to stays its place while the task runs, though the task moves windows.
        let wasShowing = panel.isVisible && !hiding
        if !wasShowing { window = checklist.window }
        let screens = NSScreen.screens
        guard let frame = StepChecklistPlacement.frame(
            size, window: window, screens: screens.map(\.frame), visibleFrames: screens.map(\.visibleFrame),
            notch: WakeNotchLayout.current()?.anchor)
        else { return }

        host.rootView = AnyView(view)
        panel.setFrame(frame, display: true)
        if !wasShowing {
            hiding = false
            panel.orderFrontRegardless()
            panel.fadeIn(milliseconds: StatusPill.Model.fadeInMilliseconds)
            if panel.windowNumber > 0 {
                clickThrough.insert(panel.windowNumber)
            }
        }

        if checklist.finished {
            let timer = Timer(timeInterval: Self.lingerTime, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.hide() }
            }
            RunLoop.main.add(timer, forMode: .common)
            hideTimer = timer
        }
    }

    private func hide() {
        hideTimer = nil
        hiding = true
        panel.fadeOut(milliseconds: StatusPill.Model.fadeOutMilliseconds) { [weak self] in
            guard let self else { return }
            self.hiding = false
            self.clickThrough.remove(self.panel.windowNumber)
            self.panel.orderOut(nil)
            self.window = nil
        }
    }
}
