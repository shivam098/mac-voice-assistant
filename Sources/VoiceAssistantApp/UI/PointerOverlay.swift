import AppKit
import SwiftUI
import VoiceAssistantCore
import VoiceAssistantMac

/// Where the pointer's panel goes and what it draws there, without AppKit's screens, so it can be tested. The target
/// comes in Accessibility's coordinates (points from the main display's top left, y down); AppKit's start at the main
/// display's bottom left, y up. Both are points, so Retina displays need no scaling. The panel covers the flight, the
/// box and the caption on the target's display only; inside it everything is y down.
struct PointerGeometry: Equatable {
    /// Room around the box for its glow, and around the panel's content.
    static let glow: CGFloat = 18
    /// The box is this much bigger than the control on each side.
    static let boxOutset: CGFloat = 4
    static let captionGap: CGFloat = 10

    /// The panel's frame, in AppKit's coordinates.
    let panelFrame: CGRect
    /// The display the panel is on, in AppKit's coordinates.
    let screen: CGRect
    /// The glowing box, in the panel.
    let box: CGRect
    /// Where the pointer starts (the pill's lower edge) and lands (the box's lower right), in the panel.
    let start: CGPoint
    let end: CGPoint
    /// The tether's curve: a quadratic Bézier from `start` to `end` through this control point.
    let control: CGPoint
    /// The caption bubble, in the panel.
    let caption: CGRect

    /// - Parameters:
    ///   - target: The control, in Accessibility's coordinates.
    ///   - captionSize: The caption bubble's size.
    ///   - screens: The displays' frames in AppKit's coordinates, the main display (the menu bar's) first.
    ///   - visibleFrames: The same displays without the menu bar and the Dock; the caption stays inside them.
    ///   - origin: Where the pointer starts, in AppKit's coordinates: the bottom of the pill (or of the notch, when the
    ///     pill isn't showing). On another display it starts at the top of the target's display.
    init?(target: ScreenRect, captionSize: CGSize, screens: [CGRect], visibleFrames: [CGRect], origin: CGPoint?) {
        guard !target.isEmpty, let mainTop = screens.first?.maxY else { return nil }
        let control = Self.appKitRect(target, mainTop: mainTop)
        guard let index = Self.screenIndex(for: control, in: screens) else { return nil }
        let screen = screens[index]
        let visible = visibleFrames.indices.contains(index) ? visibleFrames[index] : screen
        self.screen = screen

        // Everything in AppKit's coordinates first.
        let box = control.insetBy(dx: -Self.boxOutset, dy: -Self.boxOutset)
        var origin = origin.flatMap { screen.insetBy(dx: -1, dy: -1).contains($0) ? $0 : nil }
            ?? CGPoint(x: screen.midX, y: visible.maxY - 8)
        let landing = Self.landing(on: box)
        if hypot(landing.x - origin.x, landing.y - origin.y) < 1 {
            origin.y += 1
        }

        let bubble = Self.placeCaption(captionSize, beside: box, within: visible)
        var area = box.insetBy(dx: -Self.glow, dy: -Self.glow).union(bubble.insetBy(dx: -Self.glow, dy: -Self.glow))
        area = area.union(CGRect(x: origin.x - Self.glow, y: origin.y - Self.glow, width: Self.glow * 2,
                                 height: Self.glow * 2))
        area = area.intersection(screen).integral
        panelFrame = area

        // Then in the panel, y down.
        func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - area.minX, y: area.maxY - p.y) }
        func local(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX - area.minX, y: area.maxY - r.maxY, width: r.width, height: r.height)
        }

        self.box = local(box)
        caption = local(bubble)
        start = local(origin)
        end = local(landing)
        self.control = Self.bow(from: start, to: end)
    }

    /// A rectangle in Accessibility's coordinates in AppKit's: `mainTop` is the main display's top (its height).
    static func appKitRect(_ rect: ScreenRect, mainTop: CGFloat) -> CGRect {
        CGRect(x: rect.x, y: Double(mainTop) - rect.bottom, width: rect.width, height: rect.height)
    }

    /// Whether two rectangles are the same control's: a click's bounds can differ a little from the listed ones (the
    /// row scrolled, the button grew as it was pressed).
    static func sameControl(_ a: ScreenRect, _ b: ScreenRect) -> Bool {
        let overlap = CGRect(x: a.x, y: a.y, width: a.width, height: a.height)
            .intersection(CGRect(x: b.x, y: b.y, width: b.width, height: b.height))
        guard !overlap.isNull else { return false }
        let shared = Double(overlap.width * overlap.height)
        return shared >= 0.6 * a.width * a.height && shared >= 0.6 * b.width * b.height
    }

    /// The display to draw on: the one holding the control's centre, else the one it overlaps most; nil when it's on
    /// none.
    static func screenIndex(for rect: CGRect, in screens: [CGRect]) -> Int? {
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        if let holding = screens.firstIndex(where: { $0.contains(centre) }) {
            return holding
        }

        let overlaps = screens.enumerated().map { ($0.offset, $0.element.intersection(rect)) }
            .filter { !$0.1.isNull && $0.1.width * $0.1.height > 0 }
        return overlaps.max { $0.1.width * $0.1.height < $1.1.width * $1.1.height }?.0
    }

    /// Where the pointer lands: the box's lower right corner, just inside it (AppKit's coordinates, y up).
    static func landing(on box: CGRect) -> CGPoint {
        CGPoint(x: box.maxX - min(10, box.width / 4), y: box.minY + min(8, box.height / 4))
    }

    /// The caption under the pointer, below the box (so it doesn't cover the controls beside it, a row of buttons or a
    /// toolbar); else above it, else to its right, else to its left; inside `area`. AppKit's coordinates, y up.
    static func placeCaption(_ size: CGSize, beside box: CGRect, within area: CGRect) -> CGRect {
        let under = landing(on: box).x - 18
        let midY = box.midY - size.height / 2
        let candidates = [
            CGRect(x: under, y: box.minY - captionGap - size.height, width: size.width, height: size.height),
            CGRect(x: under, y: box.maxY + captionGap, width: size.width, height: size.height),
            CGRect(x: box.maxX + captionGap, y: midY, width: size.width, height: size.height),
            CGRect(x: box.minX - captionGap - size.width, y: midY, width: size.width, height: size.height),
        ]
        let fits = candidates.first { area.contains($0) }
            ?? candidates.first { $0.minY >= area.minY && $0.maxY <= area.maxY } ?? candidates[0]
        let x = min(max(fits.minX, area.minX + 4), max(area.minX + 4, area.maxX - size.width - 4))
        let y = min(max(fits.minY, area.minY + 4), max(area.minY + 4, area.maxY - size.height - 4))
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// The tether's control point: bowed sideways by a fifth of the distance, away from the straight line, towards the
    /// side the target is on.
    static func bow(from start: CGPoint, to end: CGPoint) -> CGPoint {
        let dx = end.x - start.x, dy = end.y - start.y
        let length = max(1, hypot(dx, dy))
        let side: CGFloat = dx >= 0 ? 1 : -1
        let bend = length * 0.2 * side
        return CGPoint(x: (start.x + end.x) / 2 + dy / length * bend, y: (start.y + end.y) / 2 - dx / length * bend)
    }

    /// The point `t` (0 to 1) along the tether.
    func point(at t: Double) -> CGPoint {
        let t = CGFloat(min(max(t, 0), 1)), u = 1 - t
        return CGPoint(x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
                       y: u * u * start.y + 2 * u * t * control.y + t * t * end.y)
    }
}

/// How the pointer moves, as a function of the time since it was sent, so every frame can be drawn and checked: it
/// flies for `flight` seconds (eased out, as `Motion`), the box and caption come in as it lands, stay `hold`, and
/// everything fades. With Reduce motion there's no flight: the box and caption fade in where they are.
struct PointerTimeline: Equatable {
    static let flightTime: TimeInterval = 0.3
    static let appearTime: TimeInterval = 0.18
    static let fadeTime: TimeInterval = 0.3

    let flight: TimeInterval
    let hold: TimeInterval
    let reduceMotion: Bool

    init(hold: TimeInterval, reduceMotion: Bool) {
        flight = reduceMotion ? 0 : Self.flightTime
        self.hold = hold
        self.reduceMotion = reduceMotion
    }

    /// When it's all gone.
    var duration: TimeInterval { flight + hold + Self.fadeTime }

    struct Frame: Equatable {
        /// How far along the tether the pointer is, eased: 0 to 1.
        var progress: Double
        /// The pointer and the tether.
        var pointerOpacity: Double
        /// The box and the caption.
        var boxOpacity: Double
        /// The box grows to its size as it comes in (1: its size).
        var boxScale: Double
    }

    func frame(at t: TimeInterval) -> Frame {
        let landed = max(0, t - flight)
        let fadeStart = flight + hold
        let fading = t > fadeStart ? max(0, 1 - (t - fadeStart) / Self.fadeTime) : 1
        let appear = min(1, landed / Self.appearTime)
        let progress = flight > 0 ? Self.ease(min(1, max(0, t / flight))) : 1
        return Frame(
            progress: progress,
            pointerOpacity: reduceMotion ? 0 : fading,
            boxOpacity: (t >= flight ? Self.ease(appear) : 0) * fading,
            boxScale: reduceMotion ? 1 : 1.12 - 0.12 * Self.ease(appear))
    }

    /// `Motion`'s easing: 1 − (1 − t)³.
    static func ease(_ t: Double) -> Double {
        let u = 1 - min(max(t, 0), 1)
        return 1 - u * u * u
    }
}

/// The colours of Jarvis's pointer: the logo's gold beacon on a teal tether and box.
enum PointerColours {
    static let beacon = Color(red: 1, green: 0.82, blue: 0.49)
    static let glow = Color(red: 0.4, green: 0.92, blue: 0.84)
    static let tether = Color(red: 0.31, green: 0.82, blue: 0.86)
}

/// The beacon of Jarvis's logo (`JarvisArtwork`): a four-pointed star.
struct BeaconShape: Shape {
    func path(in rect: CGRect) -> Path {
        // The logo's beacon spans x 77–180, y 72–185 of its 256 units.
        let sx = rect.width / 103, sy = rect.height / 113
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + (x - 77) * sx, y: rect.minY + (y - 72) * sy) }
        var path = Path()
        path.move(to: p(135, 72))
        path.addQuadCurve(to: p(180, 126), control: p(136, 115))
        path.addQuadCurve(to: p(121, 185), control: p(139, 136))
        path.addQuadCurve(to: p(77, 132), control: p(119, 143))
        path.addQuadCurve(to: p(135, 72), control: p(117, 122))
        path.closeSubpath()
        return path
    }
}

/// The small beacon that flies: gold, with a teal glow.
struct PointerGlyph: View {
    var size: CGFloat = 20

    var body: some View {
        ZStack {
            Circle().fill(PointerColours.glow.opacity(0.35)).frame(width: size * 1.7, height: size * 1.7).blur(radius: 6)
            BeaconShape().fill(PointerColours.beacon)
                .overlay(BeaconShape().stroke(.white.opacity(0.85), lineWidth: 1))
                .frame(width: size, height: size * 1.1)
                .shadow(color: PointerColours.glow.opacity(0.9), radius: 4)
        }
        .accessibilityHidden(true)
    }
}

/// The caption next to the box: a small glass bubble with the beacon and what Jarvis does there.
struct PointerCaption: View {
    let text: String
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: 6) {
            BeaconShape().fill(PointerColours.beacon).frame(width: 10, height: 11)
            Text(text)
                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: 320)
        .background { bubble }
        .overlay { Capsule().strokeBorder(PointerColours.glow.opacity(0.7), lineWidth: 1) }
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .fixedSize()
    }

    @ViewBuilder private var bubble: some View {
        if reduceTransparency {
            Capsule().fill(.background)
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: Capsule())
            } else {
                Capsule().fill(.regularMaterial)
            }
            #else
            Capsule().fill(.regularMaterial)
            #endif
        }
    }
}

/// One frame of the pointer: the tether up to the pointer, the pointer, the glowing box and the caption.
struct PointerScene: View {
    let geometry: PointerGeometry
    let caption: String
    let frame: PointerTimeline.Frame

    var body: some View {
        let size = geometry.panelFrame.size
        let box = geometry.box
        let radius = min(10, box.height / 3)
        ZStack(alignment: .topLeading) {
            if frame.pointerOpacity > 0 {
                tether.opacity(frame.pointerOpacity)
            }

            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(PointerColours.glow.opacity(0.10))
                .overlay {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .stroke(PointerColours.glow, lineWidth: 2)
                }
                .shadow(color: PointerColours.glow.opacity(0.85), radius: 8)
                .shadow(color: PointerColours.tether.opacity(0.5), radius: 16)
                .frame(width: box.width, height: box.height)
                .scaleEffect(frame.boxScale)
                .offset(x: box.minX, y: box.minY)
                .opacity(frame.boxOpacity)

            PointerCaption(text: caption)
                .offset(x: geometry.caption.minX, y: geometry.caption.minY)
                .opacity(frame.boxOpacity)

            if frame.pointerOpacity > 0 {
                let at = geometry.point(at: frame.progress)
                PointerGlyph()
                    .position(x: at.x, y: at.y)
                    .opacity(frame.pointerOpacity)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(caption)
    }

    /// The thin curved line from the notch to the pointer, with a soft glow.
    private var tether: some View {
        let path = Path { path in
            path.move(to: geometry.start)
            path.addQuadCurve(to: geometry.end, control: geometry.control)
        }
        let line = path.trimmedPath(from: 0, to: frame.progress)
        let shading = LinearGradient(colors: [PointerColours.tether.opacity(0.15), PointerColours.tether],
                                     startPoint: UnitPoint(x: geometry.start.x / max(1, geometry.panelFrame.width),
                                                           y: geometry.start.y / max(1, geometry.panelFrame.height)),
                                     endPoint: UnitPoint(x: geometry.end.x / max(1, geometry.panelFrame.width),
                                                         y: geometry.end.y / max(1, geometry.panelFrame.height)))
        return ZStack {
            line.stroke(PointerColours.glow.opacity(0.35), style: StrokeStyle(lineWidth: 5, lineCap: .round)).blur(radius: 3)
            line.stroke(shading, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        }
    }
}

/// The pointer as it plays: `PointerScene` at the time since `started`.
private struct LivePointer: View {
    let geometry: PointerGeometry
    let caption: String
    let timeline: PointerTimeline
    let started: Date

    var body: some View {
        TimelineView(.animation) { context in
            PointerScene(geometry: geometry, caption: caption,
                         frame: timeline.frame(at: context.date.timeIntervalSince(started)))
        }
    }
}

/// What the app shows of what Jarvis does: the pointer, and the steps of a task with several. VoiceAssistantApp's
/// `ActionCueOverlay` in the app, a recorder in tests.
@MainActor
protocol ActionCues: AnyObject {
    /// Flies the pointer to `cue`'s control, with its box and caption, from `origin` (AppKit's coordinates: the
    /// pill's lower edge) or, when nil, from under the notch.
    func point(_ cue: PointerCue, from origin: CGPoint?)

    /// Shows the task's steps; it goes about 2 s after it's finished.
    func showSteps(_ checklist: StepChecklist)

    /// Whether the pointer's box is on `rect` now: the old outline isn't drawn there too.
    func isPointing(at rect: ScreenRect) -> Bool
}

/// The pointer's panel (`PointerScene`) and the checklist's (`StepChecklistPanel`): borderless, non-activating, above
/// other apps' windows, on every Space; clicks go through them (their window numbers are in `ClickThroughWindows`
/// while they show, so the desktop's own clicks land past them) and they never take the focus. Main thread only.
@MainActor
final class ActionCueOverlay: ActionCues {
    private let panel: FloatingPanel
    private let host: NSHostingView<AnyView>
    private let clickThrough: ClickThroughWindows
    private var hideTimer: Timer?
    private var current: PointerCue?
    private let checklist: StepChecklistPanel

    init(clickThrough: ClickThroughWindows = .shared) {
        self.clickThrough = clickThrough
        _ = NSApplication.shared
        host = NSHostingView(rootView: AnyView(EmptyView()))
        host.sizingOptions = []
        panel = FloatingPanel.make(view: host)
        panel.ignoresMouseEvents = true
        panel.appearance = nil
        checklist = StepChecklistPanel(clickThrough: clickThrough)
    }

    func point(_ cue: PointerCue, from origin: CGPoint?) {
        let screens = NSScreen.screens
        let captionSize = NSHostingController(rootView: PointerCaption(text: cue.caption))
            .sizeThatFits(in: CGSize(width: 10_000, height: 10_000))
        guard let geometry = PointerGeometry(
            target: cue.rect, captionSize: captionSize, screens: screens.map(\.frame),
            visibleFrames: screens.map(\.visibleFrame),
            origin: origin ?? WakeNotchLayout.current().map { CGPoint(x: $0.anchor.x, y: $0.anchor.y - 4) })
        else { return }

        let timeline = PointerTimeline(hold: cue.hold, reduceMotion: !Motion.isEnabled)
        current = cue
        host.rootView = AnyView(LivePointer(geometry: geometry, caption: cue.caption, timeline: timeline, started: Date()))
        panel.setFrame(geometry.panelFrame, display: true)
        panel.alphaValue = 1
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }

        if panel.windowNumber > 0 {
            clickThrough.insert(panel.windowNumber)
        }

        hideTimer?.invalidate()
        let timer = Timer(timeInterval: timeline.duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hidePointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        hideTimer = timer
    }

    func showSteps(_ checklist: StepChecklist) {
        self.checklist.show(checklist)
    }

    func isPointing(at rect: ScreenRect) -> Bool {
        guard panel.isVisible, let shown = current?.rect else { return false }
        return PointerGeometry.sameControl(shown, rect)
    }

    private func hidePointer() {
        hideTimer = nil
        current = nil
        host.rootView = AnyView(EmptyView())
        clickThrough.remove(panel.windowNumber)
        panel.orderOut(nil)
    }
}
