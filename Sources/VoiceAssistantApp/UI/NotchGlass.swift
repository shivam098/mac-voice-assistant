import AppKit
import SwiftUI

struct WakeNotchLayout {
    let anchor: CGPoint
    let neckWidth: CGFloat
    let widthLimit: CGFloat
    let wrapsCutout: Bool

    init(screen: CGRect, visibleTop: CGFloat, topInset: CGFloat, left: CGRect?, right: CGRect?) {
        if topInset > 0, let left, let right, !left.isEmpty, !right.isEmpty, right.minX > left.maxX {
            anchor = CGPoint(x: (left.maxX + right.minX) / 2, y: screen.maxY - topInset)
            neckWidth = right.minX - left.maxX
            wrapsCutout = true
        } else {
            anchor = CGPoint(x: screen.midX, y: visibleTop)
            neckWidth = 80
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

/// The camera is the dark cap. The system draws one material behind the controls, never glass on each button.
struct NotchGlass: ViewModifier {
    let neckWidth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let edge = StatusPill.IslandEdge(neckWidth: neckWidth)
        content
            .background { material(in: edge).allowsHitTesting(false).accessibilityHidden(true) }
            .overlay {
                if contrast == .increased {
                    edge.stroke(.primary.opacity(0.75), lineWidth: 2).clipShape(edge)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottom) {
                reflection.frame(height: 10).clipShape(Capsule())
                    .padding(.horizontal, 12).allowsHitTesting(false).accessibilityHidden(true)
            }
    }

    @ViewBuilder private func material(in edge: StatusPill.IslandEdge) -> some View {
        if reduceTransparency {
            edge.fill(.background)
        } else {
            // CI still supports Xcode 16.4, whose SwiftUI SDK predates Liquid Glass.
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: edge)
            } else {
                edge.fill(.regularMaterial)
            }
            #else
            edge.fill(.regularMaterial)
            #endif
        }
    }

    @ViewBuilder private var reflection: some View {
        if reduceMotion || !Motion.isEnabled {
            prism(shift: 0)
        } else {
            TimelineView(.animation(minimumInterval: 1 / 20.0)) { clock in
                let t = clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 5)
                prism(shift: 0.09 * sin(t * 2 * .pi / 5))
            }
        }
    }

    private func prism(shift: CGFloat) -> some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            var band = Path()
            band.move(to: CGPoint(x: 6, y: h - 10))
            band.addCurve(to: CGPoint(x: w - 6, y: h - 10),
                          control1: CGPoint(x: w * 0.18, y: h - 2), control2: CGPoint(x: w * 0.82, y: h - 2))
            let spectrum = Gradient(colors: [.clear, .cyan, .mint, .blue, .purple, .pink, .orange, .clear])
            let prism = GraphicsContext.Shading.linearGradient(spectrum,
                startPoint: CGPoint(x: w * shift, y: h), endPoint: CGPoint(x: w * (1 + shift), y: h))
            var bloom = context
            bloom.opacity = 0.35
            bloom.addFilter(.blur(radius: 3))
            bloom.stroke(band, with: prism, lineWidth: 4)
            context.stroke(band, with: prism, lineWidth: 1.5)
            let glint = Gradient(colors: [.white.opacity(0.85), .clear])
            context.stroke(band, with: .radialGradient(glint, center: CGPoint(x: w * (0.42 + shift), y: h - 4),
                                                       startRadius: 0, endRadius: w * 0.11), lineWidth: 0.8)
        }
    }
}
