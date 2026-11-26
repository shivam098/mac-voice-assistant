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

/// One lens beneath the real camera: a dark neck, a translucent face and a thin band of refracted light.
struct NotchGlass: View {
    let neckWidth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Group {
            if reduceMotion || !Motion.isEnabled {
                lens(shift: 0)
            } else {
                TimelineView(.animation(minimumInterval: 1 / 20.0)) { clock in
                    let t = clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 5)
                    lens(shift: 0.09 * sin(t * 2 * .pi / 5))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func lens(shift: CGFloat) -> some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let edge = StatusPill.IslandEdge(neckWidth: neckWidth).path(in: CGRect(origin: .zero, size: size))
            context.clip(to: edge)
            let slate = Color(red: 0.16, green: 0.18, blue: 0.24)
            let body = Gradient(stops: [
                .init(color: .black, location: 0),
                .init(color: .black.opacity(reduceTransparency ? 1 : 0.83), location: 0.34),
                .init(color: slate.opacity(reduceTransparency ? 1 : 0.62), location: 0.83),
                .init(color: .black.opacity(reduceTransparency ? 1 : 0.78), location: 1),
            ])
            context.fill(edge, with: .linearGradient(body, startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
            let rim = Gradient(colors: [.clear, .white.opacity(0.10), .white.opacity(0.58), .white.opacity(0.17)])
            context.stroke(edge, with: .linearGradient(rim, startPoint: .zero, endPoint: CGPoint(x: 0, y: h)),
                           lineWidth: 1.8)

            var band = Path()
            band.move(to: CGPoint(x: 6, y: h - 10))
            band.addCurve(to: CGPoint(x: w - 6, y: h - 10),
                          control1: CGPoint(x: w * 0.18, y: h - 2), control2: CGPoint(x: w * 0.82, y: h - 2))
            let spectrum = Gradient(colors: [.clear, .cyan, .mint, .blue, .purple, .pink, .orange, .clear])
            let prism = GraphicsContext.Shading.linearGradient(spectrum,
                startPoint: CGPoint(x: w * shift, y: h), endPoint: CGPoint(x: w * (1 + shift), y: h))
            var bloom = context
            bloom.opacity = 0.65
            bloom.addFilter(.blur(radius: 3))
            bloom.stroke(band, with: prism, lineWidth: 4)
            context.stroke(band, with: prism, lineWidth: 1.5)
            let glint = Gradient(colors: [.white.opacity(0.85), .clear])
            context.stroke(band, with: .radialGradient(glint, center: CGPoint(x: w * (0.42 + shift), y: h - 4),
                                                       startRadius: 0, endRadius: w * 0.11), lineWidth: 0.8)
        }
    }
}
