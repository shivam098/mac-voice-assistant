import XCTest
@testable import VoiceAssistantApp

/// "What you can say" (windows-voice-assistant HelpPage.cs and HelpText.cs): every section until a search, then what
/// matches; the Mac's keys and apps in the lines.
final class HelpPageTests: XCTestCase {
    @MainActor
    func testEverySectionShowsUntilASearch() {
        let help = HelpModel(keys: KeyNames())
        XCTAssertEqual(
            help.sections.map(\.title),
            [
                "Dictate anywhere", "Idea board", "Voice commands (start with “Hey Jarvis”)",
                "While typing (red pill): pause briefly before each command", "Navigate (after “Hey Jarvis”)",
                "Ask for anything: the AI brain (Settings › AI brain › Download, runs on this Mac)",
            ])
        XCTAssertEqual(
            help.sections.map(\.lines.count), [8, 14, 10, 4, 6, 8],
            "as many lines as Windows, and the Mac's rewriting of selected text, headphones' press and hold-to-talk key")
        let noHold = HelpModel(keys: KeyNames(holdToTalk: ""))
        XCTAssertEqual(noHold.sections[2].lines.count, 9, "no hold-to-talk key: no line about it")
    }

    @MainActor
    func testASearchShowsTheLinesThatMatchCaseAsideOrAWholeSectionByItsTitle() {
        let help = HelpModel(keys: KeyNames())
        help.filter = "remind"
        XCTAssertEqual(help.sections.map(\.title), ["Idea board"])
        XCTAssertEqual(
            help.sections.first?.lines,
            [
                "Fn dictation with no text box in focus (desktop, a list, a page), or that doesn't go in → saved to "
                    + "your Inbox: a task with a time → Reminders, “I have to …” / “buy milk” → To-do, else Ideas",
                "⌃⇧N (or Quick capture… in the menu bar) → type a note, a time like “tomorrow 5 pm” and Task / Idea / "
                    + "Brainstorm; ⏎ saves to your Inbox (or sets the reminder), ⌘⏎ to Today, Esc closes",
                "“Hey Jarvis, remind me to call mom tomorrow at 5 pm” → “Reminder set for Thu 4 Dec, 5:00 PM”, and a "
                    + "reminder pops up then (Done · Snooze 10 min / 1 hour / tomorrow 9 AM · Open board)",
                "Within 20 seconds: “Hey Jarvis, no, 6 pm” · “make it Friday” · “change it to tomorrow at 9” → the "
                    + "reminder moves",
                "“Hey Jarvis, show my ideas / reminders / to-do list / board”",
            ])

        help.filter = "what's on today"
        XCTAssertEqual(
            help.sections.first?.lines,
            [
                "“Hey Jarvis, what's on today” / “what's my day look like” → your daily brief, read aloud (also on "
                    + "Today, with Regenerate)",
            ])
        help.filter = "weekly review"
        XCTAssertEqual(help.sections.map(\.title), ["Idea board"])
        XCTAssertEqual(help.sections.first?.lines.count, 1)

        help.filter = "TAB"
        XCTAssertEqual(
            help.sections.map(\.title),
            [
                "Voice commands (start with “Hey Jarvis”)", "Navigate (after “Hey Jarvis”)",
                "Ask for anything: the AI brain (Settings › AI brain › Download, runs on this Mac)",
            ])
        XCTAssertEqual(help.sections.map(\.lines.count), [3, 1, 1])

        help.filter = "  delete "
        XCTAssertEqual(
            help.sections.map(\.lines),
            [
                [
                    "“Delete the last 3 words / sentence / line / paragraph”",
                    "“Delete the word very” · “Replace the word Monday with Tuesday”",
                ],
                ["Delete / merge / sign out / pay → say “yes” to confirm"],
            ])

        help.filter = "idea board"
        XCTAssertEqual(help.sections.map(\.title), ["Idea board"])
        XCTAssertEqual(help.sections.first?.lines.count, 14, "a title that matches shows all its lines")

        help.filter = "show me"
        XCTAssertEqual(help.sections.map(\.title), ["Navigate (after “Hey Jarvis”)"])

        help.filter = "zzz"
        XCTAssertEqual(help.sections, [], "“Nothing matches.”")
        help.filter = " "
        XCTAssertEqual(help.sections.count, 6)
    }

    @MainActor
    func testTheLinesNameTheMacsKeysAndApps() {
        func text(_ keys: KeyNames) -> String {
            var lines: [String] = []
            for section in HelpText.sections(keys) {
                lines.append(section.title)
                lines.append(contentsOf: section.lines)
            }

            return lines.joined(separator: "\n")
        }

        let fn = text(KeyNames())
        for windows in ["Ctrl", "Win", "Alt+", "Notepad", "File Explorer", "PC"] {
            XCTAssertFalse(fn.contains(windows), windows)
        }

        for mac in [
            "Tap Fn (press and let go) → recording starts; no need to hold the key",
            "Right Option can be the key instead (Settings › Dictation key)",
            "Esc → cancel  ·  ⌃⇧Z → paste the last dictation again",
            "⌃⇧H → Hindi + English (typed in Roman letters); press again for English",
            "“Open TextEdit” · “Open Chrome” · “Open GitHub Copilot” · “Switch to Chrome”",
            "“Go up” (Finder)", "runs on this Mac",
            "Hold Right Command, say a command and let go → it runs at once, without “Hey Jarvis” or a pause "
                + "(Settings › Speed, where Fast makes the AI brain quicker too)",
        ] {
            XCTAssertTrue(fn.contains(mac), mac)
        }

        let option = HelpText.sections(
            KeyNames(dictation: "Right Option", hotkeys: MenuHotkeys(pasteLast: "", language: "", quickCapture: "")))
        XCTAssertEqual(
            option.first?.lines,
            [
                "Tap Right Option (press and let go) → recording starts; no need to hold the key",
                "Speak: the pill shows your voice level and your words as you say them",
                "Tap Right Option again → “Transcribing…”, then the text is typed where your cursor is",
                "Fn can be the key instead (Settings › Dictation key)", "Esc → cancel",
                "Say “comma”, “question mark”, “new line”; “um/uh” are removed",
                "“…scratch that…” drops the phrase before it · emails and spoken lists are laid out, and “3 pm… "
                    + "actually 4 pm” types 4 pm (Settings › Smart formatting)",
            ],
            "hotkeys that aren't set aren't named")
        XCTAssertEqual(
            option[1].lines[2].components(separatedBy: " → ").first, "Quick capture… in the menu bar",
            "without a quick-capture hotkey, the menu's item")
    }
}
