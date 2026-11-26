import AppKit
import SwiftUI
import VoiceAssistantCore
import VoiceAssistantMac

struct WakeNotchLayout {
    let button: CGRect
    let glow: CGRect
    let wrapsCutout: Bool

    init(screen: CGRect, visibleTop: CGFloat, topInset: CGFloat, left: CGRect?, right: CGRect?) {
        let center: CGFloat
        let buttonTop: CGFloat
        if topInset > 0, let left, let right, !left.isEmpty, !right.isEmpty, right.minX > left.maxX {
            center = (left.maxX + right.minX) / 2
            let bottom = screen.maxY - topInset
            buttonTop = min(visibleTop, bottom)
            glow = CGRect(x: left.maxX - 10, y: bottom - 8,
                          width: right.minX - left.maxX + 20, height: topInset + 8)
            wrapsCutout = true
        } else {
            center = screen.midX
            buttonTop = visibleTop
            glow = CGRect(x: center - 40, y: buttonTop - 14, width: 80, height: 14)
            wrapsCutout = false
        }

        button = CGRect(x: center - 22, y: buttonTop - 15, width: 44, height: 14)
    }

    @MainActor init(_ screen: NSScreen) {
        self.init(screen: screen.frame, visibleTop: screen.visibleFrame.maxY, topInset: screen.safeAreaInsets.top,
                  left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea)
    }
}

/// One small, nonactivating button in standby. While awake the same panel draws only light and passes clicks through.
@MainActor
final class WakeNotch: NSObject {
    enum Phase { case hidden, standby, listening }

    private(set) var state = Phase.hidden
    private let button = WakeButton(frame: .zero)
    let panel: FloatingPanel
    private let wake: @MainActor () -> Void
    private var registeredWindow: Int?
    private var commandSession = false

    init(wake: @escaping @MainActor () -> Void) {
        self.wake = wake
        panel = FloatingPanel.make(view: button)
        super.init()
        button.title = ""
        button.isBordered = false
        button.refusesFirstResponder = true
        button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        button.imagePosition = .imageOnly
        button.contentTintColor = .systemCyan
        button.wantsLayer = true
        button.layer?.cornerRadius = 7
        button.layer?.borderWidth = 1
        button.layer?.borderColor = NSColor.systemCyan.cgColor
        button.layer?.backgroundColor = NSColor(white: 0.09, alpha: 1).cgColor
        button.toolTip = "Wake Jarvis for a command"
        button.setAccessibilityLabel("Wake Jarvis")
        button.target = self
        button.action = #selector(pressed)
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged(_:)), name: NSApplication.didChangeScreenParametersNotification,
            object: nil)
    }

    func update(_ mode: InteractionMode, dictating: Bool) {
        if mode != .command { commandSession = false }
        let next: Phase
        switch mode {
        case .standby where !dictating: next = .standby
        case .command where !dictating && commandSession: next = .listening
        default: next = .hidden
        }
        guard next != state else { return }
        state = next
        place()
    }

    func woke() {
        commandSession = true
        state = .listening
        place(sweep: true)
    }

    @objc private func pressed() {
        if state == .standby { wake() }
    }

    func close() {
        NotificationCenter.default.removeObserver(self)
        state = .hidden
        place()
    }

    @objc private func screensChanged(_ notification: Notification) { place() }

    private func place(sweep: Bool = false) {
        if let number = registeredWindow {
            ClickThroughWindows.shared.remove(number)
            registeredWindow = nil
        }
        guard state != .hidden, let layout = Self.currentLayout() else {
            panel.orderOut(nil)
            return
        }

        panel.ignoresMouseEvents = state == .listening
        if state == .standby {
            panel.contentView = button
        } else {
            let outline = Sweep(wrapsCutout: layout.wrapsCutout, animate: sweep).accessibilityHidden(true)
            let light = NSHostingView(rootView: outline)
            light.sizingOptions = []
            panel.contentView = light
        }
        panel.setFrame(state == .standby ? layout.button : layout.glow, display: false)
        panel.orderFrontRegardless()
        if panel.ignoresMouseEvents, panel.windowNumber > 0 {
            registeredWindow = panel.windowNumber
            ClickThroughWindows.shared.insert(panel.windowNumber)
        }
    }

    private static func currentLayout() -> WakeNotchLayout? {
        let screens = NSScreen.screens
        if let cutout = screens.lazy.map({ WakeNotchLayout($0) }).first(where: \.wrapsCutout) { return cutout }
        return (NSScreen.main ?? screens.first).map { WakeNotchLayout($0) }
    }

    private final class WakeButton: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, let action else { return false }
            return sendAction(action, to: target)
        }
    }

    private struct Sweep: View {
        let wrapsCutout: Bool
        let animate: Bool
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var progress: CGFloat = 0

        var body: some View {
            ZStack {
                ForEach([false, true], id: \.self) { right in
                    Wing(right: right, wrapsCutout: wrapsCutout)
                        .trim(from: 0, to: !animate || reduceMotion ? 1 : progress)
                        .stroke(
                            LinearGradient(colors: [.cyan, .purple], startPoint: right ? .trailing : .leading,
                                           endPoint: .center),
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .shadow(color: .cyan.opacity(0.8), radius: 3)
                }
            }
            .onAppear {
                withAnimation(animate && !reduceMotion ? Motion.animation(460) : nil) { progress = 1 }
            }
        }
    }

    private struct Wing: Shape {
        let right: Bool
        let wrapsCutout: Bool

        func path(in rect: CGRect) -> Path {
            let edge = right ? rect.maxX - 8 : rect.minX + 8
            let bottom = rect.maxY - 5
            var path = Path()
            if wrapsCutout {
                path.move(to: CGPoint(x: edge, y: 0))
                path.addLine(to: CGPoint(x: edge, y: bottom - 8))
                path.addQuadCurve(to: CGPoint(x: right ? edge - 8 : edge + 8, y: bottom),
                                  control: CGPoint(x: edge, y: bottom))
            } else {
                path.move(to: CGPoint(x: edge, y: bottom))
            }
            path.addLine(to: CGPoint(x: rect.midX, y: bottom))
            return path
        }
    }
}
