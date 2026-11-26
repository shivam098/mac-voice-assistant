import AppKit
import SwiftUI
import VoiceAssistantCore
import VoiceAssistantMac

struct WakeNotchLayout {
    let anchor: CGPoint
    let neckWidth: CGFloat
    let widthLimit: CGFloat
    let glow: CGRect
    let wrapsCutout: Bool

    init(screen: CGRect, visibleTop: CGFloat, topInset: CGFloat, left: CGRect?, right: CGRect?) {
        if topInset > 0, let left, let right, !left.isEmpty, !right.isEmpty, right.minX > left.maxX {
            let bottom = screen.maxY - topInset
            anchor = CGPoint(x: (left.maxX + right.minX) / 2, y: bottom)
            neckWidth = right.minX - left.maxX
            glow = CGRect(x: left.maxX - 23, y: bottom - 14, width: neckWidth + 46, height: topInset + 14)
            wrapsCutout = true
        } else {
            anchor = CGPoint(x: screen.midX, y: visibleTop)
            neckWidth = 80
            glow = CGRect(x: anchor.x - 54, y: visibleTop - 14, width: 108, height: 14)
            wrapsCutout = false
        }

        widthLimit = min(560, 2 * min(anchor.x - screen.minX, screen.maxX - anchor.x))
    }

    func statusFrame(_ size: CGSize) -> CGRect {
        let width = min(ceil(size.width), widthLimit)
        let height = ceil(size.height)
        return CGRect(x: anchor.x - width / 2, y: anchor.y - height, width: width, height: height)
    }

    @MainActor init(_ screen: NSScreen) {
        self.init(screen: screen.frame, visibleTop: screen.visibleFrame.maxY, topInset: screen.safeAreaInsets.top,
                  left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea)
    }

    @MainActor static func current() -> WakeNotchLayout? {
        let screens = NSScreen.screens
        if let cutout = screens.lazy.map({ WakeNotchLayout($0) }).first(where: \.wrapsCutout) { return cutout }
        return (NSScreen.main ?? screens.first).map { WakeNotchLayout($0) }
    }
}

/// Only the light around the physical cutout. The status panel below it owns the wake control and all the text.
@MainActor
final class WakeNotch: NSObject {
    enum Phase { case hidden, standby, listening }
    let panel: FloatingPanel
    private var registeredWindow: Int?
    private var commandSession = false
    private(set) var phase: Phase = .hidden
    private let light = NSHostingView(rootView: NotchBubbles(wrapsCutout: false, listening: false, visible: false))

    override init() {
        light.sizingOptions = []
        panel = FloatingPanel.make(view: light)
        super.init()
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged(_:)), name: NSApplication.didChangeScreenParametersNotification,
            object: nil)
    }

    func update(_ mode: InteractionMode, dictating: Bool) {
        if mode != .command { commandSession = false }
        let next: Phase = dictating ? .hidden : (commandSession ? .listening : (mode == .standby ? .standby : .hidden))
        guard next != phase else { return }
        phase = next
        place()
    }

    func woke() {
        commandSession = true
        phase = .listening
        place()
    }

    func close() {
        NotificationCenter.default.removeObserver(self)
        phase = .hidden
        place()
    }

    @objc private func screensChanged(_ notification: Notification) { place() }

    private func place() {
        if let number = registeredWindow {
            ClickThroughWindows.shared.remove(number)
            registeredWindow = nil
        }
        guard phase != .hidden, let layout = WakeNotchLayout.current() else {
            light.rootView = NotchBubbles(wrapsCutout: false, listening: false, visible: false)
            panel.orderOut(nil)
            return
        }

        light.rootView = NotchBubbles(wrapsCutout: layout.wrapsCutout, listening: phase == .listening)
        panel.setFrame(layout.glow, display: false)
        panel.orderFrontRegardless()
        if panel.windowNumber > 0 {
            registeredWindow = panel.windowNumber
            ClickThroughWindows.shared.insert(panel.windowNumber)
        }
    }
}

/// Floats on the two visible sides and just below the camera; none of it takes clicks or keyboard focus.
struct NotchBubbles: View {
    let wrapsCutout: Bool
    let listening: Bool
    var visible = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let colours: [Color] = [.cyan, .mint, .blue, .purple, .pink, .indigo]

    var body: some View {
        Group {
            if !visible {
                Color.clear
            } else if reduceMotion || !Motion.isEnabled {
                frame(at: 0)
            } else {
                TimelineView(.animation(minimumInterval: listening ? 1 / 28.0 : 1 / 12.0)) { clock in
                    frame(at: clock.date.timeIntervalSinceReferenceDate)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func frame(at time: TimeInterval) -> some View {
        Canvas { context, size in
            let baseline = wrapsCutout ? size.height - 14 : 1
            let left: CGFloat = wrapsCutout ? 23 : 8
            let right = size.width - left
            let period = listening ? 3.2 : 8.0
            let phase = time.truncatingRemainder(dividingBy: period) * 2 * .pi / period
            let colours = Self.colours
            let spectrum = Gradient(colors: [.mint, .cyan, .blue, .purple, .pink])
            var rim = Path()
            let corner = min(9, baseline)
            rim.move(to: CGPoint(x: left, y: wrapsCutout ? 0 : baseline))
            rim.addLine(to: CGPoint(x: left, y: baseline - corner))
            rim.addQuadCurve(to: CGPoint(x: left + corner, y: baseline + 1), control: CGPoint(x: left, y: baseline + 1))
            rim.addLine(to: CGPoint(x: right - corner, y: baseline + 1))
            rim.addQuadCurve(to: CGPoint(x: right, y: baseline - corner), control: CGPoint(x: right, y: baseline + 1))
            rim.addLine(to: CGPoint(x: right, y: wrapsCutout ? 0 : baseline))
            let ink = GraphicsContext.Shading.linearGradient(spectrum, startPoint: CGPoint(x: left, y: 0),
                                                             endPoint: CGPoint(x: right, y: 0))
            var haze = context
            haze.opacity = listening ? 0.9 : 0.55
            haze.addFilter(.blur(radius: 3))
            haze.stroke(rim, with: ink, lineWidth: listening ? 6 : 3)
            context.stroke(rim, with: ink, lineWidth: listening ? 2 : 1.2)

            for i in 0..<(wrapsCutout ? 10 : 6) {
                let angle = phase + Double(i) * 1.73
                let x: CGFloat, y: CGFloat
                if wrapsCutout && i < 4 {
                    let inset = 5 + 2.5 * cos(angle)
                    x = i < 2 ? left - inset : right + inset
                    y = max(6, baseline * (i.isMultiple(of: 2) ? 0.35 : 0.78)) + 2 * sin(angle)
                } else {
                    let index = wrapsCutout ? i - 4 : i
                    x = left + (CGFloat(index) + 0.5) * (right - left) / 6 + 3 * cos(angle)
                    y = baseline + 3.4 + 1.4 * sin(angle)
                }
                let r = (listening ? 4.7 : 3.1) + 1.2 * sin(angle)
                let centre = CGPoint(x: x, y: y)
                let colour = colours[i % colours.count]
                let disc = CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
                let glow = Gradient(colors: [colour.opacity(0.58), colour.opacity(0.16), .clear])
                context.fill(Path(ellipseIn: disc.insetBy(dx: -r, dy: -r)),
                             with: .radialGradient(glow, center: centre, startRadius: 0, endRadius: 2 * r))
                let pearl = Gradient(colors: [.white.opacity(0.95), colour, colour.opacity(0.48)])
                context.fill(Path(ellipseIn: disc), with: .radialGradient(pearl,
                    center: CGPoint(x: x - r * 0.3, y: y - r * 0.36), startRadius: 0, endRadius: 1.4 * r))
            }
        }
    }
}
