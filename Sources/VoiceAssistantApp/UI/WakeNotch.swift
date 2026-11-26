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
            glow = CGRect(x: left.maxX - 10, y: bottom - 8,
                          width: neckWidth + 20, height: topInset + 8)
            wrapsCutout = true
        } else {
            anchor = CGPoint(x: screen.midX, y: visibleTop)
            neckWidth = 80
            glow = CGRect(x: anchor.x - 40, y: visibleTop - 7, width: 80, height: 7)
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
    let panel: FloatingPanel
    private var registeredWindow: Int?
    private var commandSession = false
    private var showing = false

    override init() {
        panel = FloatingPanel.make(view: NSView())
        super.init()
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged(_:)), name: NSApplication.didChangeScreenParametersNotification,
            object: nil)
    }

    func update(_ mode: InteractionMode, dictating: Bool) {
        if mode != .command { commandSession = false }
        let next = commandSession && !dictating
        guard next != showing else { return }
        showing = next
        place()
    }

    func woke() {
        commandSession = true
        showing = true
        place(sweep: true)
    }

    func close() {
        NotificationCenter.default.removeObserver(self)
        showing = false
        place()
    }

    @objc private func screensChanged(_ notification: Notification) { place() }

    private func place(sweep: Bool = false) {
        if let number = registeredWindow {
            ClickThroughWindows.shared.remove(number)
            registeredWindow = nil
        }
        guard showing, let layout = WakeNotchLayout.current() else {
            panel.orderOut(nil)
            return
        }

        let outline = Sweep(wrapsCutout: layout.wrapsCutout, animate: sweep).accessibilityHidden(true)
        let light = NSHostingView(rootView: outline)
        light.sizingOptions = []
        panel.contentView = light
        panel.setFrame(layout.glow, display: false)
        panel.orderFrontRegardless()
        if panel.windowNumber > 0 {
            registeredWindow = panel.windowNumber
            ClickThroughWindows.shared.insert(panel.windowNumber)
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
