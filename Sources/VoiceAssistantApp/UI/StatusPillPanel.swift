import AppKit
import SwiftUI
import ThumbFreeMac
import VoiceAssistantCore

extension StatusPill {
    /// A nonactivating status panel attached to the camera cutout (the menu bar on displays without one).
    @MainActor
    public final class Panel: NSObject {
        public private(set) var model: Model

        /// The pill was minimized or brought back, by its button or through `minimized` (Windows' `MinimizedChanged`):
        /// the app keeps the state flag, and says what minimizing does (`StatusPill.minimizedNote`).
        public var onMinimizedChanged: ((Bool) -> Void)?

        /// Ends the live avatar session: the notch's stop button while one runs.
        public var endAvatar: (@MainActor () -> Void)?

        private let languageKeys: String
        let panel: FloatingPanel
        let glassEnabled: Bool
        private let wake: (@MainActor () -> Void)?
        private let pause: (@MainActor () -> Void)?
        private var layout: WakeNotchLayout?
        private let host: FirstClickHostingView<Content>
        private let measure: NSHostingController<Content>
        private var fade: Timer?
        private var dots: Timer?
        private var recordingClock: Timer?
        private var hiding = false

        /// - Parameters:
        ///   - commandModeIsIdle: There's no wake word (`wakeWordEnabled` is off), so listening for a command is the
        ///     resting state.
        ///   - keyName: The dictation key, as the texts name it ("Fn", "Right Option").
        ///   - languageKeys: The hotkey that switches the dictation language, as the badge's tooltip names it.
        ///   - minimized: Starts minimized (the pill's state flag), without showing first.
        public init(
            commandModeIsIdle: Bool = false, keyName: String = "Fn", languageKeys: String = "⌃⇧H",
            minimized: Bool = false, glassEnabled: Bool = false, wake: (@MainActor () -> Void)? = nil,
            pause: (@MainActor () -> Void)? = nil
        ) {
            let model = Model(commandModeIsIdle: commandModeIsIdle, keyName: keyName, minimized: minimized)
            let content = Content(model: model, surface: .hidden, neckWidth: 0, widthLimit: 560, languageHelp: "",
                                  wake: nil, minimize: {})
            let host = FirstClickHostingView(rootView: content)
            self.model = model
            self.languageKeys = languageKeys
            self.glassEnabled = glassEnabled
            self.wake = wake
            self.pause = pause
            self.host = host
            measure = NSHostingController(rootView: content)
            panel = FloatingPanel.make(host)
            if glassEnabled { panel.appearance = nil }
            super.init()
            NotificationCenter.default.addObserver(
                self, selector: #selector(screensChanged(_:)), name: NSApplication.didChangeScreenParametersNotification,
                object: nil)
            render()
        }

        /// Compact or expanded details for the active glass; auto-hide or always show for the plain panel.
        public var minimized: Bool {
            get { model.minimized }
            set {
                guard model.setMinimized(newValue) else { return }
                render()
                onMinimizedChanged?(newValue)
            }
        }

        /// The mode, or `activity` instead (Windows' `ShowMode`): see `Model.showMode`.
        public func showMode(_ mode: InteractionMode, activity: String? = nil) {
            if glassEnabled, activity == StatusPill.listening, !model.dictating { model.fadeStatus() }
            model.showMode(mode, activity: activity)
            syncDots()
            syncRecordingClock()
            render()
        }

        func woke() {
            guard glassEnabled else { return }
            model.woke()
            syncDots()
            render()
        }

        /// Moves the level meter while a dictation records (`level` from 0 to 1).
        public func showInputLevel(_ level: Float) {
            model.showInputLevel(level)
            render(resize: false)
        }

        /// Shows `update` for `Model.messageTime`, counted again from each new one.
        public func showStatus(_ update: AssistantStatus) {
            model.showStatus(update)
            syncDots()
            restartFade()
            render()
        }

        /// The message, what was heard, the place and the state go `Model.messageTime` from now.
        private func restartFade() {
            fade?.invalidate()
            fade = schedule(after: Model.messageTime, repeats: false) { pill in
                pill.fade = nil
                pill.model.fadeStatus()
                pill.render()
            }
        }

        /// What Jarvis is doing, from something other than a status line (the pointer, speaking): see
        /// `Model.showPhase`. It goes `Model.messageTime` later, or with the next status.
        public func showPhase(_ phase: AssistantPhase) {
            model.showPhase(phase)
            restartFade()
            render()
        }

        /// The words heard so far while a request is spoken (hold-to-talk): see `Model.showHeardSoFar`.
        public func showHeardSoFar(_ text: String?) {
            model.showHeardSoFar(text)
            render()
        }

        /// The "HI + EN" badge while dictation is in Hindi + English.
        public func setDictationLanguage(hinglish: Bool, accurate: Bool) {
            model.setDictationLanguage(hinglish: hinglish, accurate: accurate)
            render()
        }

        /// The live avatar session's status, or nil once it ends (see `Model.showAvatarSession`).
        public func showAvatarSession(_ status: AvatarSessionStatus?) {
            let before = model.avatar
            model.showAvatarSession(status)
            let reshaped = before?.phase != status?.phase || before?.detail != status?.detail
                || before?.source != status?.source || (before == nil) != (status == nil)
            render(resize: reshaped)
        }

        /// The words heard so far while a dictation records; nil hides them (see `Model.showPreview`).
        public func showPreview(_ text: String?) {
            model.showPreview(text)
            render()
        }

        /// Takes the pill off the screen for good: the app is quitting.
        public func close() {
            NotificationCenter.default.removeObserver(self)
            fade?.invalidate()
            fade = nil
            dots?.invalidate()
            dots = nil
            recordingClock?.invalidate()
            recordingClock = nil
            panel.orderOut(nil)
        }

        /// Where the pointer starts: the middle of the pill's lower edge, in AppKit's coordinates; nil while it's off
        /// the screen.
        var pointerOrigin: CGPoint? {
            guard isOnScreen else { return nil }
            return CGPoint(x: panel.frame.midX, y: panel.frame.minY + 6)
        }

        /// The pill is on the screen, and not fading out (tests).
        var isOnScreen: Bool { panel.isVisible && !hiding && (surface == .glass || surface == .plain) }

        var surface: Surface { model.surface(glassEnabled: glassEnabled, canWake: wake != nil) }

        /// Compacts the glass, or hides the plain panel at once.
        func minimizeClicked() {
            let changed = glassEnabled ? model.setMinimized(true) : model.minimizeNow()
            render()
            if changed {
                onMinimizedChanged?(true)
            }
        }

        /// The dots after "Transcribing" move while it shows.
        private func syncDots() {
            guard model.isTranscribing && (!glassEnabled || surface == .glass) else {
                dots?.invalidate()
                dots = nil
                return
            }

            if dots == nil {
                dots = schedule(after: Model.dotsInterval, repeats: true) { pill in
                    pill.model.advanceDots()
                    pill.render(resize: false)
                }
            }
        }

        /// The recording's time counts up every second while a dictation records.
        private func syncRecordingClock() {
            guard model.activity == StatusPill.listening else {
                recordingClock?.invalidate()
                recordingClock = nil
                return
            }

            if recordingClock == nil {
                recordingClock = schedule(after: 1, repeats: true) { pill in
                    pill.model.advanceListeningTime()
                    pill.render(resize: false)
                }
            }
        }

        /// A timer on the main run loop that also fires while a menu is open (as ThumbFree's pill's).
        private func schedule(
            after interval: TimeInterval, repeats: Bool, _ action: @escaping @MainActor @Sendable (Panel) -> Void
        ) -> Timer {
            let timer = Timer(timeInterval: interval, repeats: repeats) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self {
                        action(self)
                    }
                }
            }

            RunLoop.main.add(timer, forMode: .common)
            return timer
        }

        /// Draws the display, and shows or hides the pill as the model says (Windows' `UpdateVisibility`); when its size
        /// may have changed, sizes and places it.
        private func render(resize: Bool = true) {
            if resize || layout == nil { layout = WakeNotchLayout.current() }
            guard let layout else {
                panel.orderOut(nil)
                return
            }
            let previous = host.rootView.surface, surface = self.surface
            if surface == .hidden && !glassEnabled {
                hideSmoothly()
                return
            }
            let content = Content(
                model: model, surface: surface, neckWidth: layout.neckWidth, widthLimit: layout.widthLimit,
                languageHelp: "Dictation is in Hindi + English (\(languageKeys) switches back to English)",
                wake: wake, minimize: { [weak self] in self?.minimizeClicked() }, pause: pause, endAvatar: endAvatar)
            host.rootView = content
            guard surface != .hidden else {
                measure.rootView = content
                panel.orderOut(nil)
                return
            }

            if resize || previous != surface || !panel.isVisible || hiding {
                measure.rootView = content
                let size = measure.sizeThatFits(in: CGSize(width: layout.widthLimit, height: 10_000))
                let frame = layout.statusFrame(size)
                if frame != panel.frame { panel.setFrame(frame, display: true) }
            }

            if !panel.isVisible || hiding || (previous == .wakeTarget && surface == .glass) {
                hiding = false
                if !panel.isVisible {
                    panel.orderFrontRegardless()
                }

                if surface != .wakeTarget { panel.fadeIn(milliseconds: Model.fadeInMilliseconds) }
            }
        }

        @objc private func screensChanged(_ notification: Notification) { render() }

        private func hideSmoothly() {
            guard panel.isVisible, !hiding else { return }
            hiding = true
            panel.fadeOut(milliseconds: Model.fadeOutMilliseconds) { [weak self] in
                guard let self, self.hiding else { return }
                self.hiding = false
                self.panel.orderOut(nil)
            }
        }
    }

    struct Content: View {
        let model: Model
        let surface: Surface
        let neckWidth: CGFloat
        let widthLimit: CGFloat
        let languageHelp: String
        let wake: (@MainActor () -> Void)?
        let minimize: @MainActor () -> Void
        var pause: (@MainActor () -> Void)? = nil
        var endAvatar: (@MainActor () -> Void)? = nil
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var display: Display { model.display }
        private var accent: Color {
            if model.dictating { return .mint }
            if model.avatar != nil { return .purple }
            return model.mode == .paused ? .gray : .cyan
        }

        private var live: Bool { model.avatar != nil && !model.dictating }

        /// The "you said" line: in the glass notch, compact or not, unless a dictation's words show; the plain panel
        /// keeps its "Heard: …" line.
        private var youSaid: String? {
            surface == .glass && display.preview == nil ? display.youSaid : nil
        }
        private var wakeHelp: String {
            ["Click to wake Jarvis", display.mode, display.badge == nil ? nil : languageHelp]
                .compactMap { $0 }.joined(separator: ". ")
        }

        @ViewBuilder var body: some View {
            switch surface {
            case .hidden:
                Color.clear.frame(width: 0, height: 0)
            case .wakeTarget:
                if let wake {
                    NotchButton(label: "Wake Jarvis", help: wakeHelp, action: wake)
                        .frame(width: min(48, widthLimit), height: 20)
                        // WindowServer passes clicks through zero-alpha pixels. One alpha step keeps only this
                        // small button hittable without a visible handle, rim, or hover effect.
                        .background(Color.black.opacity(1.0 / 255))
                }
            case .glass:
                status.modifier(NotchGlass(neckWidth: neckWidth))
            case .plain:
                plainStatus
            }
        }

        private var status: some View {
            Limited(width: widthLimit) {
                VStack(alignment: .leading, spacing: 5) {
                    header
                    if display.preview != nil || display.hint != nil || display.message != nil || youSaid != nil
                        || (expanded && (display.place != nil || display.heard != nil)) {
                        details
                            .padding(.leading, 9)
                            .overlay(alignment: .leading) {
                                Capsule().fill(accent.opacity(0.5)).frame(width: 2)
                            }
                    }
                }
                .padding(EdgeInsets(top: 8, leading: 14, bottom: surface == .glass ? 12 : 7, trailing: 12))
                .frame(minWidth: min(neckWidth, widthLimit))
            }
            .fixedSize()
        }

        private var expanded: Bool { surface != .glass || !model.minimized }

        private var plainStatus: some View {
            let edge = IslandEdge(neckWidth: neckWidth)
            return status
                .background {
                    edge.fill(LinearGradient(colors: [.black, Color(red: 0.045, green: 0.05, blue: 0.09)],
                                             startPoint: .top, endPoint: .bottom))
                }
                .overlay {
                    edge.stroke(LinearGradient(colors: [accent.opacity(0.55), .white.opacity(0.12), .purple.opacity(0.6)],
                                               startPoint: .bottomLeading, endPoint: .topTrailing), lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }

        private var header: some View {
            HStack(spacing: 7) {
                HStack(spacing: 6) {
                    indicator.accessibilityHidden(true)
                    HStack(spacing: 0) {
                        Text(display.mode)
                        if let dots = display.dots { Text(dots).frame(width: 13, alignment: .leading) }
                    }
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(surface == .glass ? Color.primary : .white)
                    .lineLimit(1)
                    if let badge = display.badge {
                        Text(badge)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(surface == .glass ? Color.primary : Color(Colour.badgeText))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background { Capsule().fill(surface == .glass ? Color.primary.opacity(0.10) : Color(Colour.badge)) }
                            .help(languageHelp)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(display.mode)
                if let state = display.state, state.label != display.mode {
                    StateChip(phase: state, glass: surface == .glass)
                }
                if live, let endAvatar {
                    NotchButton(label: "End live session", help: "End the live avatar session.",
                                action: endAvatar, symbol: "stop.fill")
                        .frame(width: 28, height: 28)
                } else if surface == .glass, let pause {
                    NotchButton(label: "Pause listening",
                                help: model.dictating && !model.isTranscribing
                                    ? "Discard this recording and turn off the microphone." : "Turn off the microphone.",
                                action: pause, symbol: "pause.fill")
                        .frame(width: 28, height: 28)
                }
                if expanded {
                    MinimizeButton(action: minimize, compactGlass: surface == .glass)
                }
            }
        }

        @ViewBuilder private var indicator: some View {
            if let bars = display.bars {
                HStack(spacing: 2) {
                    ForEach(bars.indices, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(LinearGradient(colors: [.white, accent], startPoint: .top, endPoint: .bottom))
                            .frame(width: 3, height: bars[index])
                    }
                }
                .frame(height: 18)
            } else if surface == .glass && !display.dotPulses {
                Image(systemName: "waveform").font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
            } else if let dot = display.dot, display.dotPulses, !reduceMotion && Motion.isEnabled {
                PulsingDot(colour: dot)
            } else if let dot = display.dot {
                Circle().fill(Color(dot)).frame(width: 10, height: 10)
            }
        }

        private var details: some View {
            VStack(alignment: .leading, spacing: 2) {
                if expanded, let place = display.place {
                    line(place, size: 11, colour: Colours.place)
                }

                if let youSaid {
                    YouSaidLine(text: youSaid, partial: display.youSaidIsPartial, glass: surface == .glass)
                }

                if let preview = display.preview {
                    Limited(width: 440) {
                        Text(preview).font(.system(size: 13))
                            .foregroundStyle(surface == .glass ? Color.primary : Color(Colour.text)).lineLimit(3)
                    }
                    .opacity(display.previewOpacity)
                }

                if let hint = display.hint {
                    Text(hint).font(.system(size: 11)).foregroundStyle(surface == .glass ? Color.secondary : Color(Colour.muted))
                }

                if let message = display.message {
                    line(message, size: 12, colour: display.messageColour)
                }

                if expanded, youSaid == nil, let heard = display.heard {
                    line(heard, size: 11, colour: Colour.muted, italic: true)
                }
            }
        }

        /// One line, cut short with "…" past 500 points.
        private func line(_ text: String, size: CGFloat, colour: Colour, italic: Bool = false) -> some View {
            Limited(width: 500) {
                Text(text)
                    .font(italic ? Font.system(size: size).italic() : Font.system(size: size))
                    .foregroundStyle(surface == .glass ? (italic ? Color.secondary : .primary) : Color(colour))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    /// Open at the top: the black fill meets the physical notch without drawing a seam across it.
    struct IslandEdge: Shape {
        let neckWidth: CGFloat

        func path(in r: CGRect) -> Path {
            let wing = max(0, (r.width - neckWidth) / 2)
            let shoulder = min(10, wing / 2, r.height / 3)
            let radius = min(14, r.width / 2, (r.height - shoulder) / 2)
            var p = Path()
            p.move(to: CGPoint(x: r.minX + wing, y: r.minY))
            p.addCurve(to: CGPoint(x: r.minX, y: r.minY + shoulder),
                       control1: CGPoint(x: r.minX + wing, y: r.minY + shoulder),
                       control2: CGPoint(x: r.minX, y: r.minY))
            p.addLine(to: CGPoint(x: r.minX, y: r.maxY - radius))
            p.addQuadCurve(to: CGPoint(x: r.minX + radius, y: r.maxY), control: CGPoint(x: r.minX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.maxX - radius, y: r.maxY))
            p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.maxY - radius), control: CGPoint(x: r.maxX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.minY + shoulder))
            p.addCurve(to: CGPoint(x: r.maxX - wing, y: r.minY),
                       control1: CGPoint(x: r.maxX, y: r.minY),
                       control2: CGPoint(x: r.maxX - wing, y: r.minY + shoulder))
            return p
        }
    }

    /// Both buttons respond on the first click without taking focus. Only the active control has a visible label.
    private struct NotchButton: NSViewRepresentable {
        let label: String
        let help: String
        let action: @MainActor () -> Void
        var symbol: String? = nil

        func makeNSView(context: Context) -> Button {
            let button = Button()
            button.refusesFirstResponder = true
            button.bezelStyle = .toolbar
            button.imagePosition = .imageOnly
            button.target = button
            button.action = #selector(Button.press)
            return button
        }

        func updateNSView(_ button: Button, context: Context) {
            button.pressAction = action
            button.isTransparent = symbol == nil
            button.isBordered = symbol != nil
            button.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            button.setAccessibilityLabel(label)
            button.setAccessibilityHelp(help)
            button.toolTip = symbol == nil ? nil : "\(label): \(help)"
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: Button, context: Context) -> CGSize? {
            proposal.replacingUnspecifiedDimensions(by: CGSize(width: 28, height: 28))
        }

        final class Button: NSButton {
            var pressAction: (@MainActor () -> Void)?
            @objc func press() { pressAction?() }
            override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
            override func accessibilityPerformPress() -> Bool {
                guard isEnabled, let action else { return false }
                return sendAction(action, to: target)
            }
        }
    }

    /// The "–" at the pill's top right (Windows' MinimizeButton): a 20-point circle that lights up under the mouse.
    struct MinimizeButton: View {
        static let help =
            "Hide until needed (it reappears when you dictate or say “Hey Jarvis”). "
            + "Show it again from the menu bar icon."

        let action: @MainActor () -> Void
        var compactGlass = false
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                Text(verbatim: "–")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Color(Colour.muted))
                    .offset(y: -1)
                    .frame(width: 20, height: 20)
                    .background { Circle().fill(hovering ? Color(Colour.border) : Color.clear) }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .background(HoverTracker { hovering = $0 })
            .accessibilityLabel(compactGlass ? "Use compact notch details" : "Minimize status panel")
            .help(compactGlass ? "Show fewer details while active" : Self.help)
        }
    }

    /// What Jarvis is doing, in a word, at the header's end: a small tinted capsule with a symbol.
    struct StateChip: View {
        let phase: AssistantPhase
        let glass: Bool

        static func symbol(_ phase: AssistantPhase) -> String {
            switch phase {
            case .listening, .listeningUntilRelease: return "mic.fill"
            case .thinking: return "sparkles"
            case .pointing: return "hand.point.up.left.fill"
            case .acting: return "cursorarrow.click.2"
            case .speaking: return "speaker.wave.2.fill"
            case .confirming: return "questionmark"
            case .done: return "checkmark"
            case .failed: return "exclamationmark"
            }
        }

        static func tint(_ phase: AssistantPhase) -> Color {
            switch phase {
            case .listening, .listeningUntilRelease: return .cyan
            case .thinking, .speaking: return .purple
            case .pointing: return .orange
            case .acting: return .teal
            case .confirming: return .gray
            case .done: return .green
            case .failed: return .red
            }
        }

        var body: some View {
            let tint = Self.tint(phase)
            HStack(spacing: 4) {
                Image(systemName: Self.symbol(phase)).font(.system(size: 9, weight: .bold)).foregroundStyle(tint)
                Text(phase.label)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(glass ? Color.primary : .white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background { Capsule().fill(tint.opacity(glass ? 0.16 : 0.28)) }
            .overlay { Capsule().strokeBorder(tint.opacity(0.45), lineWidth: 0.5) }
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(phase.label)
        }
    }

    /// "You said “open Mail”": dimmed while it's still being heard.
    struct YouSaidLine: View {
        let text: String
        let partial: Bool
        let glass: Bool

        var body: some View {
            Limited(width: 440) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "quote.bubble.fill").font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(text)
                        .font(.system(size: 12).italic())
                        .foregroundStyle(glass ? Color.primary : Color(Colour.text))
                        .lineLimit(2)
                        .truncationMode(.head)
                }
                .opacity(partial ? 0.6 : 1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("You said \(text)")
        }
    }

    /// The dot while transcribing: fades to 30% and back, `Model.pulseTime` each way, from when it appears (as
    /// ThumbFreeMac `Pill.PulsingDot`, which isn't public; Windows' animation is linear).
    struct PulsingDot: View {
        let colour: Colour
        @State private var faded = false

        var body: some View {
            Circle()
                .fill(Color(colour))
                .frame(width: 10, height: 10)
                .opacity(faded ? 0.3 : 1)
                .onAppear {
                    withAnimation(.linear(duration: Model.pulseTime).repeatForever(autoreverses: true)) {
                        faded = true
                    }
                }
        }
    }

    /// Lays its view out at its own width up to `width`, wrapping or cutting text beyond it, as a TextBlock with a
    /// MaxWidth does on Windows (ThumbFreeMac `Pill.Limited`, which isn't public: a frame's maxWidth gives text nothing
    /// to wrap at when the pill sizes itself).
    struct Limited: Layout {
        var width: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let view = subviews.first else { return .zero }
            let limit = min(width, proposal.width ?? width)
            let natural = view.sizeThatFits(.unspecified)
            return natural.width <= limit ? natural : view.sizeThatFits(ProposedViewSize(width: limit, height: nil))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        }
    }
}
