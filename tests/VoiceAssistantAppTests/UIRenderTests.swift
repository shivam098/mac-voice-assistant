import AppKit
import SwiftUI
import ThumbFreeCore
import VoiceAssistantBoard
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// Draws the pill in each of its states, the menu and the menu bar icon, the reminder cards stacked, the balloon, the
/// theme and the logo (see `Renderer`), to compare with the Windows app's XAML and C#.
final class UIRenderTests: XCTestCase {
    @MainActor
    func testThePillInEachState() {
        var pill = StatusPill.Model()
        var states: [(String, StatusPill.Model)] = [("pill-01-starting", pill)]
        pill.showMode(.standby)
        states.append(("pill-02-waiting-for-hey-jarvis", pill))
        var bilingual = pill
        bilingual.keyName = "Right Option"
        bilingual.setDictationLanguage(hinglish: true, accurate: true)
        states.append(("pill-02b-standby-hi-en-accurate", bilingual))
        pill.showMode(.standby, activity: "Hearing you…")
        states.append(("pill-03-hearing-you", pill))
        pill.showMode(.command)
        states.append(("pill-04-listening-for-a-command", pill))
        pill.showStatus(
            AssistantStatus(
                mode: .command, kind: .success, message: "Opened YouTube in a new tab.", place: "Google Chrome › YouTube"))
        states.append(("pill-05-success-with-place", pill))
        pill.showStatus(
            AssistantStatus(mode: .command, kind: .warning, message: "Sorry, I didn't catch that.", heard: "open crom"))
        states.append(("pill-06-warning-with-heard", pill))
        pill.showStatus(
            AssistantStatus(
                mode: .standby, kind: .error,
                message: "The microphone isn't working. Check System Settings › Privacy & Security › Microphone, "
                    + "then try again."))
        states.append(("pill-07-error-cut-short", pill))
        pill.fadeStatus()
        pill.showMode(.dictation)
        states.append(("pill-08-typing", pill))

        pill.setDictationLanguage(hinglish: true, accurate: false)
        pill.showMode(.standby, activity: StatusPill.listening)
        pill.showInputLevel(0.7) { 0.5 }
        pill.showPreview("Kal ki meeting cancel ho gayi hai, please sabko bata dena")
        states.append(("pill-09-dictating-meter-words-and-hi-en", pill))
        pill.showInputLevel(0.2) { 0.9 }
        pill.showPreview(
            "Notes from the design review: the guide needs a shorter welcome, the settings page should save as you go, "
                + "and the board should open from the menu bar. We agreed to keep everything on this Mac, no uploads "
                + "and no accounts, and to look at every page before the release.")
        states.append(("pill-10-dictating-long-words", pill))

        pill.setDictationLanguage(hinglish: true, accurate: true)
        pill.showMode(.standby, activity: StatusPill.transcribing)
        pill.advanceDots()
        pill.advanceDots()
        states.append(("pill-11-transcribing-dimmed-hi-en-accurate", pill))

        pill.showMode(.paused)
        pill.setDictationLanguage(hinglish: false, accurate: false)
        pill.showStatus(AssistantStatus(mode: .paused, kind: .info, message: "Listening paused. ⌃⇧Space resumes."))
        states.append(("pill-12-paused-with-message", pill))

        var minimized = StatusPill.Model(keyName: "Right Option", minimized: true)
        minimized.showMode(.standby, activity: StatusPill.listening)
        minimized.showInputLevel(0.4) { 0.3 }
        states.append(("pill-13-minimized-shows-while-dictating-right-option", minimized))

        for (name, model) in states {
            Renderer.render(Self.pillScene(model), name)
        }
    }

    @MainActor
    func testGlassIsAbsentInStandbyAndAttachedWhileActive() async throws {
        let reduceMotion = Motion.reduceMotion
        Motion.reduceMotion = { true }
        defer { Motion.reduceMotion = reduceMotion }
        for (name, cutout, awake, recording, scheme) in [
            ("glass-standby", true, false, false, ColorScheme.light), ("glass-listening", true, true, false, .light),
            ("glass-listening-dark", true, true, false, .dark), ("glass-dictation", true, false, true, .dark),
            ("glass-no-cutout", false, true, false, .light),
        ] {
            var model = StatusPill.Model(keyName: "Right Option", minimized: true)
            model.showMode(.standby)
            if awake { model.woke() }
            if recording {
                model.showMode(.standby, activity: StatusPill.listening)
                model.showInputLevel(0.7) { 0.5 }
                model.showPreview("A few words from the microphone.")
            }
            let layout = WakeNotchLayout(screen: CGRect(x: 0, y: 0, width: 400, height: 200), visibleTop: 168,
                                         topInset: cutout ? 32 : 0,
                                         left: CGRect(x: 0, y: 168, width: 107.5, height: 32),
                                         right: CGRect(x: 292.5, y: 168, width: 107.5, height: 32))
            let sample = VStack(spacing: 0) {
                if cutout {
                    RoundedRectangle(cornerRadius: 8).fill(.black).frame(width: layout.neckWidth, height: 40)
                        .frame(height: 32, alignment: .bottom).clipped()
                } else {
                    Rectangle().fill(.white.opacity(0.20)).frame(height: 22)
                }
                StatusPill.Content(model: model, surface: model.surface(glassEnabled: true, canWake: true),
                                   neckWidth: layout.neckWidth, widthLimit: layout.widthLimit,
                                   languageHelp: "", wake: {}, minimize: {}, pause: {})
            }
            .environment(\.colorScheme, scheme)
            .frame(width: 400, height: 150, alignment: .top)
            .background(LinearGradient(colors: [Color(red: 0.18, green: 0.28, blue: 0.48),
                                                Color(red: 0.69, green: 0.53, blue: 0.57)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            if #available(macOS 26, *) {
                try await Renderer.renderGlassFixture(sample, name, scheme: scheme)
            } else {
                Renderer.render(sample, name)
            }
        }
    }

    /// The notch during a live avatar session: listening with the meter, thinking with the words heard and who's
    /// answering, speaking with the reply's start, and waiting for "Hey Jarvis"; each with the stop button.
    @MainActor
    func testTheNotchDuringALiveAvatarSession() async throws {
        let reduceMotion = Motion.reduceMotion
        Motion.reduceMotion = { true }
        defer { Motion.reduceMotion = reduceMotion }
        let statuses: [(String, AvatarSessionStatus)] = [
            ("glass-live-1-listening", AvatarSessionStatus(phase: .listening, level: 0.6)),
            ("glass-live-2-thinking", AvatarSessionStatus(
                phase: .thinking, detail: "Can you open VS Code for me?", source: "Local brain")),
            ("glass-live-3-speaking", AvatarSessionStatus(
                phase: .speaking, detail: "Sure, opening Visual Studio Code now.", level: 0.7)),
            ("glass-live-4-waiting-for-hey-jarvis", AvatarSessionStatus(phase: .waitingForWake)),
        ]
        for (name, status) in statuses {
            var model = StatusPill.Model(keyName: "Right Option", minimized: true)
            model.showMode(.paused)
            model.showAvatarSession(status) { 0.5 }
            let layout = WakeNotchLayout(screen: CGRect(x: 0, y: 0, width: 440, height: 200), visibleTop: 168,
                                         topInset: 32,
                                         left: CGRect(x: 0, y: 168, width: 127.5, height: 32),
                                         right: CGRect(x: 312.5, y: 168, width: 127.5, height: 32))
            let sample = VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 8).fill(.black).frame(width: layout.neckWidth, height: 40)
                    .frame(height: 32, alignment: .bottom).clipped()
                StatusPill.Content(model: model, surface: model.surface(glassEnabled: true, canWake: true),
                                   neckWidth: layout.neckWidth, widthLimit: layout.widthLimit,
                                   languageHelp: "", wake: {}, minimize: {}, pause: {}, endAvatar: {})
            }
            .environment(\.colorScheme, .dark)
            .frame(width: 440, height: 150, alignment: .top)
            .background(LinearGradient(colors: [Color(red: 0.18, green: 0.28, blue: 0.48),
                                                Color(red: 0.69, green: 0.53, blue: 0.57)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            if #available(macOS 26, *) {
                try await Renderer.renderGlassFixture(sample, name, scheme: .dark)
            } else {
                Renderer.render(sample, name)
            }
        }
    }

    @MainActor
    func testTheMenuAndTheMenuBarIcon() {
        let recorder = MenuRecorder()
        recorder.state = MenuState(
            hinglish: true, accurate: false, pillAlwaysShown: true, startsAtLogin: true, hasUntypedText: true,
            lastCapture: "Book Goa flights")
        let menu = StatusMenu(hotkeys: MenuHotkeys(), actions: recorder.actions)
        menu.showMode(.standby)
        menu.prepare()
        Renderer.render(MenuPicture(menu.menu), "menu-1-waiting-for-hey-jarvis-with-untyped-text")
        if let languages = menu.language.submenu {
            Renderer.render(MenuPicture(languages), "menu-2-dictation-language")
        }

        recorder.state.hasUntypedText = false
        menu.showMode(.paused)
        menu.prepare()
        Renderer.render(MenuPicture(menu.menu), "menu-3-paused")

        let icons = Self.iconStrip()
        Renderer.render(icons, size: icons.fittingSize, "menu-bar-icons")
    }

    @MainActor
    func testTheReminderCardsStacked() {
        Renderer.render(Self.cornerScene(["Call mom"]), "reminders-1-card")
        Renderer.render(
            Self.cornerScene([
                "Call mom",
                "Book the dentist for Thursday morning and ask about moving the cleaning to next month",
                "Stretch",
            ]),
            "reminders-3-cards")
    }

    /// Quick Entry over a desktop: empty, filled in with a time it read ("Fri 4 Dec, 5:00 PM"), with words that
    /// aren't a time, and in Dark appearance. On macOS 26 and later its Liquid Glass is captured as the screen shows it.
    @MainActor
    func testQuickEntry() async throws {
        let india = TimeZone(secondsFromGMT: 19_800)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = india
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 10)))
        let drafts: [(String, QuickEntryDraft, ColorScheme)] = [
            ("quick-entry-1-empty", QuickEntryDraft(), .light),
            ("quick-entry-2-reminder",
             QuickEntryDraft(
                 title: "Book Goa flights", notes: "Window seats, back on Sunday evening", when: "tomorrow 5 pm",
                 kind: .task), .light),
            ("quick-entry-3-not-a-time", QuickEntryDraft(title: "Pricing ideas", when: "whenever", kind: .brainstorm),
             .light),
            ("quick-entry-4-dark", QuickEntryDraft(title: "A voice game for kids", kind: .idea), .dark),
        ]
        for (name, draft, scheme) in drafts {
            let model = QuickEntryModel(clock: { now }, timeZone: india)
            model.draft = draft
            let scene = QuickEntryView(model: model)
                .padding(40)
                .background(LinearGradient(
                    colors: [Color(red: 0.18, green: 0.28, blue: 0.48), Color(red: 0.69, green: 0.53, blue: 0.57)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                .environment(\.colorScheme, scheme)
            if #available(macOS 26, *) {
                try await Renderer.renderGlassFixture(scene, name, scheme: scheme)
            } else {
                Renderer.render(scene, name)
            }
        }
    }

    /// Learning from corrections: the card asking to add a word fixed by hand, on a light backdrop.
    @MainActor
    func testTheCardAskingToAddAWordFixedByHand() {
        let suggestion = WordSuggestion(heard: "kubernetis", word: "Kubernetes")
        Renderer.render(
            Self.backdrop(WordSuggestionCard(suggestion: suggestion, answer: { _ in })), "word-suggestion-card")
    }

    @MainActor
    func testTheBalloonTheThemeAndTheLogo() {
        Renderer.render(
            Self.backdrop(
                BalloonView(message: "⌃⇧Space (pause/resume) is used by another app.", warning: true, dismiss: {})),
            "balloon-warning")
        Renderer.render(
            Self.backdrop(BalloonView(message: StatusPill.minimizedNote, warning: false, dismiss: {})), "balloon-info")
        Renderer.render(Self.themeScene, "theme")
        Renderer.render(
            HStack(spacing: 24) {
                ForEach([22, 28, 64, 128, 256] as [CGFloat], id: \.self) { size in
                    AppLogo.Mark(size: size)
                }
            }
            .padding(24)
            .background(Color.white),
            "logo")
    }

    /// The real panel directly beneath a 185-point camera cutout, on a contrasting desktop.
    @MainActor
    private static func pillScene(_ model: StatusPill.Model) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(.black).frame(width: 185, height: 30)
            StatusPill.Content(model: model, surface: .plain, neckWidth: 185, widthLimit: 560,
                               languageHelp: "", wake: nil, minimize: {})
        }
        .frame(width: 600, height: 160, alignment: .top)
        .background(LinearGradient(colors: [Color(white: 0.82), Color(white: 0.52)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    @MainActor
    private static func backdrop<Content: View>(_ content: Content) -> some View {
        content.padding(20).background(Color(white: 0.75))
    }

    /// The bottom-right corner of a 1440 × 900 screen with the Dock along its bottom 70 points, and a card for each of
    /// `texts`, stacked as the app stacks them.
    @MainActor
    private static func cornerScene(_ texts: [String]) -> some View {
        let area = CGRect(x: 0, y: 70, width: 1440, height: 805)
        let cards = texts.map { ReminderCard(text: $0, answer: { _ in }) }
        let frames = ReminderCards.stack(cards.map { FloatingPanel.size(of: $0) }, in: area)
        let region = CGRect(x: 740, y: 0, width: 700, height: max(320, (frames.last?.maxY ?? 0) + 60))
        return ZStack(alignment: .topLeading) {
            LinearGradient(
                colors: [Color(red: 0.36, green: 0.53, blue: 0.78), Color(red: 0.62, green: 0.48, blue: 0.75)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            Rectangle()
                .fill(Color.white.opacity(0.35))
                .frame(width: region.width, height: 70)
                .offset(y: region.height - 70)
            ForEach(frames.indices, id: \.self) { index in
                cards[index].offset(x: frames[index].minX - region.minX, y: region.maxY - frames[index].maxY)
            }
        }
        .frame(width: region.width, height: region.height, alignment: .topLeading)
        .clipped()
    }

    /// The theme's pieces: a heading, a card with text and the buttons, the lists' colours, and the danger colour.
    @MainActor
    private static var themeScene: some View {
        VStack(alignment: .leading, spacing: 0) {
            Theme.heading("Voice Assistant")
            VStack(alignment: .leading, spacing: 8) {
                Theme.label("A card holds one part of a page.", size: 15)
                Theme.label(
                    "Muted text says more about it, and wraps when it's long enough to need a second line, as this "
                        + "one is.", size: 12, colour: Theme.muted)
                HStack(spacing: 8) {
                    Button("Start listening") {}.buttonStyle(ThemeButtonStyle.primary)
                    Button("Open board") {}.buttonStyle(ThemeButtonStyle.standard)
                    Button("Disabled") {}.buttonStyle(ThemeButtonStyle.standard).disabled(true)
                }
            }
            .themeCard()
            HStack(spacing: 12) {
                ForEach(BoardList.allCases, id: \.self) { list in
                    Theme.label(Theme.listName(list))
                        .frame(width: 120, height: 72)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(Theme.listColour(list))))
                }
            }
            .themeCard(Theme.accentSoft)
            Theme.label("Something went wrong: the danger colour.", colour: Theme.danger)
        }
        .padding(24)
        .frame(width: 640)
        .background(Color(Theme.background))
    }

    /// The menu bar icon in each mode (starting, paused, waiting for "Hey Jarvis", listening for a command, typing), on
    /// a light and a dark menu bar, at its size and four times it.
    @MainActor
    private static func iconStrip() -> NSView {
        let modes: [InteractionMode?] = [nil, .paused, .standby, .command, .dictation]
        let strip = NSStackView()
        strip.orientation = .vertical
        strip.alignment = .leading
        strip.spacing = 0
        for (dark, scale) in [(false, 1.0), (true, 1.0), (false, 4.0), (true, 4.0)] as [(Bool, CGFloat)] {
            let bar = NSStackView()
            bar.orientation = .horizontal
            bar.spacing = 14 * scale
            bar.edgeInsets = NSEdgeInsets(top: 3 * scale, left: 14, bottom: 3 * scale, right: 14)
            bar.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            bar.wantsLayer = true
            bar.layer?.backgroundColor = (dark ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.94, alpha: 1)).cgColor
            for mode in modes {
                let icon = NSImageView(image: AppLogo.menuBarImage(dot: MenuBar.dot(mode)))
                // The menu bar draws a template image in its text colour.
                icon.contentTintColor = .labelColor
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.translatesAutoresizingMaskIntoConstraints = false
                icon.widthAnchor.constraint(equalToConstant: 20 * scale).isActive = true
                icon.heightAnchor.constraint(equalToConstant: 18 * scale).isActive = true
                bar.addArrangedSubview(icon)
            }

            strip.addArrangedSubview(bar)
        }

        strip.layoutSubtreeIfNeeded()
        return strip
    }
}
