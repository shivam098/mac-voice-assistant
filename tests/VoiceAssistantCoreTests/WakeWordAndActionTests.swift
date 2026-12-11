import Foundation
import ThumbFreeCore
import XCTest
@testable import VoiceAssistantCore

/// WakeWordAndActionTests.cs's desktop: it records what it was asked to do.
private final class ActionDesktop: JarvisDesktop {
    var actions: [String] = []
    var openResults: [String: WindowInfo] = [:]
    var foreground: WindowInfo?
    var field = AssistantFieldCheck.safe
    var searchBoxFound = true
    var trailingNonWhitespace: Bool?
    var newWindowRequests: [Bool] = []
    var focusIsEditable: Bool? = true

    /// Windows', as in the C#; the Mac's for the Mac's back and forward rule.
    var brainPlatform = BrainPlatform.windows

    func foregroundWindow() -> WindowInfo? { foreground }

    func openOrActivate(_ app: AppEntry, newWindow: Bool) async throws -> DesktopResult {
        actions.append("open:\(app.name)")
        newWindowRequests.append(newWindow)
        foreground = openResults[app.name]
        return .ok("ok", window: foreground)
    }

    func prepareTextTarget(_ window: WindowInfo, profile: AppEntry?) async throws -> TextTargetResult {
        actions.append("prepare:\(window.processName):\(profile?.textArea ?? "none")")
        return TextTargetResult(success: true, message: "", hasTrailingText: nil, focusIsEditable: focusIsEditable)
    }

    func focusSearchBox(_ window: WindowInfo) async throws -> TextTargetResult {
        actions.append("searchbox:\(window.processName)")
        return TextTargetResult(success: searchBoxFound, message: searchBoxFound ? "" : "no search box")
    }

    func checkFocusedField() -> AssistantFieldCheck { field }

    func focusedTextEndsWithNonWhitespace() -> Bool? { trailingNonWhitespace }

    func typeText(_ text: String) throws { actions.append("type:\(text)") }

    func pressKeys(_ chord: String) throws { actions.append("keys:\(chord)") }

    func backspace(_ count: Int) throws { actions.append("backspace:\(count)") }
}

/// windows-voice-assistant tests/VoiceAssistant.Core.Tests/WakeWordAndActionTests.cs: the wake word, standby's quick
/// pass, the command window, search boxes, shortcuts and push-to-talk.
final class WakeWordAndActionTests: XCTestCase {
    private static let chrome = windowRef(400, 4, "chrome", "New Tab - Google Chrome")
    private static let outlook = windowRef(500, 5, "olk", "Inbox - Outlook")
    private static let notepadWindow = windowRef(300, 3, "Notepad", "Untitled - Notepad")
    private static let chromeApp = AppEntry(
        name: "Google Chrome", aliases: ["chrome"], launch: "chrome.exe", processNames: ["chrome"],
        searchKeys: "Ctrl+L", addressBarKeys: "Ctrl+L")
    private static let notepadApp = AppEntry(
        name: "Notepad", launch: "notepad.exe", processNames: ["Notepad"], submitKeys: "", newLineKeys: "Enter",
        textArea: "Largest")

    private let clock = TestClock(utc(2026, 11, 4, 12))
    private var desktop: ActionDesktop!
    private var controller: InteractionController!
    private var statuses: StatusLog!

    override func setUp() {
        super.setUp()
        let made = makeController()
        desktop = made.desktop
        controller = made.controller
        statuses = made.statuses
    }

    /// The C# test class's constructor, also for each case of a theory and for the Mac's keys.
    private func makeController(_ parser: CommandParser = CommandParser())
        -> (desktop: ActionDesktop, controller: InteractionController, statuses: StatusLog) {
        let desktop = ActionDesktop()
        desktop.openResults["Google Chrome"] = Self.chrome
        desktop.openResults["Notepad"] = Self.notepadWindow
        let clock = self.clock
        let controller = InteractionController(
            desktop, AppCatalog([Self.chromeApp, Self.notepadApp]), parser,
            options: ControllerOptions(awakeTimeout: 8, clock: { clock.now }))
        let statuses = StatusLog()
        controller.onStatus = statuses.add
        controller.setListening(true)
        return (desktop, controller, statuses)
    }

    private func say(_ text: String) async throws {
        try await controller.handleTranscript(text, 0.9)
    }

    func testListeningStartsInStandby() {
        XCTAssertEqual(.standby, controller.mode)
        XCTAssertTrue(statuses.last?.message.contains("Hey Jarvis") == true)
    }

    // Standby's quick pass: only phrases that may hold the wake word, or a command said without it, get a full
    // transcription.
    func testStandbyQuickPassKeepsOnlyWakeWordsAndCommands() {
        check([
            ("Hey Jarvis, open", true), ("Hey Jervis", true), ("hey jar vis open", true), ("Jarvi, open Note", true),
            ("Open Notepad", true), ("Go to the second tab", true), ("So the quarterly numbers look", false),
            ("Thanks everyone for joining", false), ("Yes", false), ("Two", false), ("", false),
        ]) { controller.worthTranscribingInStandby($0) }
    }

    func testCustomWakeWordsAreCheckedToo() {
        let parser = CommandParser(wakeWords: ["hey friday"])
        XCTAssertTrue(parser.mayContainWakeWord("Hey Fryday, open"))
        XCTAssertFalse(parser.mayContainWakeWord("Hey Jarvis, open"))
    }

    func testAWakeWordWithoutANameSkipsTheQuickPass() {
        XCTAssertTrue(CommandParser(wakeWords: ["hey pc"]).mayContainWakeWord("Hey PC"))
    }

    func testALongPhraseCutShortThatStartsLikeACommandGetsTheFullPass() {
        check([("Open the downloads folder in", true), ("So the quarterly numbers look", false)]) {
            controller.worthTranscribingInStandby($0, cutShort: true)
        }
    }

    func testStandbyIgnoresSpeechWithoutTheWakeWordSilently() async throws {
        let before = statuses.all.count
        try await say("What's for lunch?")
        try await say("I opened the report yesterday.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual(before, statuses.all.count)
        XCTAssertEqual(.standby, controller.mode)
    }

    func testWakeWordWithCommandRunsIt() async throws {
        for heard in ["Hey Jarvis, open Notepad.", "Hey, Jarvis! Open Notepad", "Jarvis open notepad",
                      "Hi Jarvis, open notepad."] {
            let (desktop, controller, _) = makeController()
            try await controller.handleTranscript(heard, 0.9)
            XCTAssertEqual(["open:Notepad"], desktop.actions, heard)
            XCTAssertEqual(.command, controller.mode, heard)
        }
    }

    func testWakeWordAloneThenCommandWithoutIt() async throws {
        try await say("Hey Jarvis.")
        XCTAssertEqual(.command, controller.mode)
        clock.advance(5)
        try await say("Open Chrome.")
        XCTAssertEqual(["open:Google Chrome"], desktop.actions)
    }

    func testGlowRequiresAnAcceptedWakeNotChatterOrAnUnprefixedFollowup() async throws {
        var wakes = 0
        controller.onWake = { wakes += 1 }
        try await say("What's for lunch?")
        try await controller.handleTranscript("Hey Jarvis", 0.1)
        try await controller.handleTranscript("Hey Jarvis, tell me a joke", 0.1)
        XCTAssertEqual(wakes, 0)
        try await say("Hey Jarvis.")
        try await say("Open Chrome.")
        XCTAssertEqual(wakes, 1)
        try await say("Hey Jarvis, open Notepad.")
        XCTAssertEqual(wakes, 2)
    }

    func testButtonAddressesTheNextRequestWithoutPretendingItHeardSpeech() async throws {
        controller.wakeFromStandby()
        XCTAssertEqual(controller.mode, .command)
        XCTAssertNil(statuses.last?.heard)
        XCTAssertTrue(controller.brainAddressed)
        try await say("Open Chrome.")
        XCTAssertEqual(desktop.actions, ["open:Google Chrome"])
        XCTAssertFalse(controller.brainAddressed)
        controller.setListening(false)
        controller.wakeFromStandby()
        XCTAssertEqual(controller.mode, .paused)
    }

    func testCommandWindowExpiresBackToStandby() async throws {
        try await say("Hey Jarvis.")
        clock.advance(9)
        try await say("Open Chrome.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual(.standby, controller.mode)
    }

    func testEachCommandExtendsTheWindow() async throws {
        try await say("Hey Jarvis, open Notepad.")
        clock.advance(6)
        try await say("Start typing.")
        XCTAssertEqual(.dictation, controller.mode)
    }

    func testTickReportsReturnToStandby() async throws {
        try await say("Hey Jarvis.")
        clock.advance(9)
        controller.tick()
        XCTAssertEqual(.standby, statuses.last?.mode)
    }

    func testDictationNeedsNoWakeWordAndStaysUntilStopTyping() async throws {
        try await say("Hey Jarvis, open Notepad and start typing.")
        clock.advance(5 * 60)
        try await say("Dear team.")
        try await say("Stop typing.")
        XCTAssertEqual(["open:Notepad", "prepare:Notepad:Largest", "type:Dear team."], desktop.actions)
        XCTAssertEqual(.command, controller.mode)
    }

    func testWakeWordInsideDictationForcesACommand() async throws {
        try await say("Hey Jarvis, open Notepad and start typing.")
        try await say("Hey Jarvis, stop typing.")
        XCTAssertEqual(.command, controller.mode)
        XCTAssertFalse(desktop.actions.contains { $0.hasPrefix("type:") })
    }

    func testChromeSearchBoxFlowTypesQueryAndSearches() async throws {
        try await say("Hey Jarvis, open Chrome.")
        try await say("Go to the search box.")
        XCTAssertEqual(.dictation, controller.mode)
        try await say("Weather in Bangalore.")
        try await say("Search.")

        XCTAssertEqual(
            ["open:Google Chrome", "keys:Ctrl+L", "type:Weather in Bangalore", "keys:Enter"], desktop.actions)
        XCTAssertEqual(.command, controller.mode)
    }

    func testSearchForDoesEverythingInOneCommand() async throws {
        desktop.foreground = Self.chrome
        try await say("Hey Jarvis, search for best pizza near me.")
        XCTAssertEqual(["keys:Ctrl+L", "type:Best pizza near me", "keys:Enter"], desktop.actions)
    }

    func testSearchBoxInOtherAppsUsesAccessibilityLookup() async throws {
        desktop.foreground = Self.outlook
        try await say("Hey Jarvis, go to the search box.")
        XCTAssertEqual(["searchbox:olk"], desktop.actions)
        XCTAssertEqual(.dictation, controller.mode)
    }

    func testMissingSearchBoxStaysInCommandMode() async throws {
        desktop.foreground = Self.outlook
        desktop.searchBoxFound = false
        try await say("Hey Jarvis, go to the search box.")
        XCTAssertEqual(.command, controller.mode)
    }

    func testAddressBarNeedsABrowser() async throws {
        desktop.foreground = Self.notepadWindow
        try await say("Hey Jarvis, go to the address bar.")
        XCTAssertEqual([], desktop.actions)
        XCTAssertTrue(statuses.last?.message.contains("address bar") == true)
    }

    func testShortcutsPressKeys() async throws {
        let cases = [
            ("New tab.", "Ctrl+T"), ("Go back.", "Alt+Left"), ("Go to the previous page.", "Alt+Left"),
            ("Previous page.", "Alt+Left"), ("Go back one page.", "Alt+Left"), ("Go to the next page.", "Alt+Right"),
            ("Next page.", "Alt+Right"), ("Go forward.", "Alt+Right"), ("Go up one level.", "Alt+Up"),
            ("Go to the parent folder.", "Alt+Up"), ("Can you go back please?", "Alt+Left"), ("Press enter.", "Enter"),
            ("Press the tab key.", "Tab"), ("Copy that.", "Ctrl+C"), ("Scroll down.", "PageDown"),
        ]
        for (heard, chord) in cases {
            let (desktop, controller, _) = makeController()
            desktop.foreground = Self.chrome
            try await controller.handleTranscript("Hey Jarvis, " + heard, 0.9)
            XCTAssertEqual(["keys:\(chord)"], desktop.actions, heard)
        }
    }

    func testPressKeyWhileTypingTargetsTheBoundWindow() async throws {
        try await say("Hey Jarvis, open Notepad and start typing.")
        try await say("Press tab.")
        XCTAssertEqual("keys:Tab", desktop.actions.last)
        XCTAssertEqual(.dictation, controller.mode)
    }

    func testKeysAreRefusedForAdministratorWindows() async throws {
        desktop.foreground = Self.chrome
        desktop.field = .elevated
        try await say("Hey Jarvis, new tab.")
        XCTAssertEqual([], desktop.actions)
    }

    func testNotepadNewLineUsesEnterAndDictationIsFormatted() async throws {
        try await say("Hey Jarvis, open Notepad and start typing.")
        try await say("Um, shopping list colon milk new line eggs")
        XCTAssertEqual(["type:Shopping list: milk", "keys:Enter", "type:Eggs"], desktop.actions.lastItems(3))
    }

    func testPushToTalkTypesIntoWhateverIsFocused() throws {
        desktop.foreground = Self.outlook
        desktop.field = .unknown
        desktop.trailingNonWhitespace = true
        try controller.insertDictation("uh thanks for the update new line talk soon")
        XCTAssertEqual(["type: Thanks for the update", "keys:Shift+Enter", "type:Talk soon"], desktop.actions)
        XCTAssertEqual("Thanks for the update\nTalk soon", controller.lastTranscript)
    }

    func testPushToTalkRefusesPasswordFields() throws {
        desktop.foreground = Self.outlook
        desktop.field = .password
        try controller.insertDictation("hunter2")
        XCTAssertEqual([], desktop.actions)
    }

    func testPasteLastTranscriptRetypesIt() throws {
        desktop.foreground = Self.outlook
        try controller.insertDictation("Hello there.")
        desktop.actions.removeAll()
        try controller.repeatLastTranscript()
        XCTAssertEqual(["type:Hello there."], desktop.actions)
    }

    // MARK: Beyond the C# tests

    func testTheDefaultWakeWordsSurviveRecognitionSlips() {
        // The controller's standby pass (C#'s WorthTranscribingInStandby) asks the parser these.
        let parser = CommandParser()
        let cases = [
            ("Hey Jarvis, open", true), ("Hey Jervis", true), ("hey jar vis open", true), ("Jarvi, open Note", true),
            ("So the quarterly numbers look", false), ("Thanks everyone for joining", false), ("Yes", false),
            ("", false),
        ]
        check(cases) { parser.mayContainWakeWord($0) }
        check([("Open the downloads folder in", true), ("So the quarterly numbers look", false)]) {
            CommandParser.mayStartCommand($0)
        }
    }

    // The Mac's back and forward (ShortcutKeys.backForwardInBrowsersOnly): ⌘[ and ⌘] change the indentation or list
    // level in other apps.
    private static let notes = windowRef(600, 6, "com.apple.Notes", "Notes")
    private static let safari = windowRef(700, 7, "com.apple.Safari", "Apple")
    private static let finder = windowRef(800, 8, "com.apple.finder", "Downloads")

    func testOnTheMacBackAndForwardArePressedOnlyInBrowsersAndFinder() async throws {
        // Chrome is a browser by its app profile here; Safari by the Mac's list.
        for (window, pressed) in [(Self.safari, true), (Self.finder, true), (Self.chrome, true), (Self.notes, false)] {
            for (heard, chord, word) in [("Go back.", "Cmd+[", "Back"), ("Go forward.", "Cmd+]", "Forward")] {
                let (desktop, controller, statuses) = makeController(CommandParser(keys: .mac))
                desktop.brainPlatform = .mac
                desktop.foreground = window
                try await controller.handleTranscript("Hey Jarvis, " + heard, 0.9)
                let label = "\(window.processName): \(heard)"
                XCTAssertEqual(pressed ? ["keys:\(chord)"] : [], desktop.actions, label)
                if !pressed {
                    XCTAssertEqual(.warning, statuses.last?.kind, label)
                    XCTAssertEqual("\(word) works in browsers and Finder.", statuses.last?.message, label)
                }
            }
        }
    }

    func testOnWindowsBackAndForwardArePressedAnywhereAsInTheCSharp() async throws {
        desktop.foreground = Self.notepadWindow
        try await say("Hey Jarvis, go back.")
        XCTAssertEqual(["keys:Alt+Left"], desktop.actions)
    }

    func testABackTheMacRefusesLeavesTheTypingTargetBound() async throws {
        let (desktop, controller, _) = makeController(CommandParser(keys: .mac))
        desktop.brainPlatform = .mac
        desktop.foreground = Self.notes
        try await controller.handleTranscript("Hey Jarvis, start typing.", 0.9)
        XCTAssertEqual(Self.notes, controller.target)
        try await controller.handleTranscript("Hey Jarvis, go back.", 0.9)
        XCTAssertFalse(desktop.actions.contains { $0.hasPrefix("keys:") })
        XCTAssertEqual(Self.notes, controller.target)
    }

    /// A window that won't take this app's input (`.elevated`) is refused in the platform's words: Windows' are the
    /// C#'s, and a Mac's never name Windows.
    func testAWindowThatWontTakeInputIsRefusedInThePlatformsWords() async throws {
        let cases: [(BrainPlatform, ShortcutKeys, String)] = [
            (.windows, .windows, "That window runs as administrator; Windows won't let me type into it."),
            (.mac, .mac, "That window won't let me type into it."),
        ]
        for (platform, keys, message) in cases {
            let (desktop, controller, statuses) = makeController(CommandParser(keys: keys))
            desktop.brainPlatform = platform
            desktop.foreground = Self.chrome
            desktop.field = .elevated
            try await controller.handleTranscript("Hey Jarvis, new tab.", 0.9)
            XCTAssertEqual([], desktop.actions, message)
            XCTAssertEqual(.warning, statuses.last?.kind, message)
            XCTAssertEqual(message, statuses.last?.message)
        }
    }

    /// Dictation into a field that can't be checked isn't typed but kept, and the refusal says where it's waiting in
    /// the platform's words: Windows' tray menu, as in the C#, and the Mac's menu bar.
    func testTextThatWasntTypedIsSaidToWaitInThePlatformsMenu() async throws {
        let refused = "I couldn't check the focused field, so nothing was typed."
        let cases: [(BrainPlatform, ShortcutKeys, String)] = [
            (.windows, .windows, refused + " The text is in the tray menu."),
            (.mac, .mac, refused + " The text is in the menu bar."),
        ]
        for (platform, keys, message) in cases {
            let (desktop, controller, statuses) = makeController(CommandParser(keys: keys))
            desktop.brainPlatform = platform
            try await controller.handleTranscript("Hey Jarvis, open Notepad and start typing.", 0.9)
            desktop.field = .unknown
            try await controller.handleTranscript("Hello there.", 0.9)
            XCTAssertFalse(desktop.actions.contains { $0.hasPrefix("type:") }, message)
            XCTAssertEqual("Hello there.", controller.untypedText, message)
            XCTAssertEqual(.warning, statuses.last?.kind, message)
            XCTAssertEqual(message, statuses.last?.message)
        }
    }

    // MARK: Hold-to-talk

    /// What's said while the hold-to-talk key is held runs without the wake word, even with an unsure transcript or
    /// none of Whisper's confidence (Parakeet); then it's back to standby: one hold, one command, so nothing overheard
    /// afterwards runs without the wake word.
    func testAHeldCommandRunsWithoutTheWakeWord() async throws {
        let woke = Recorder<Bool>()
        controller.onWake = { woke.add(true) }
        let before = try XCTUnwrap(controller.beginHeldCommand())
        XCTAssertEqual(.standby, before)
        XCTAssertEqual(.command, controller.mode, "listening for the command, so the pill shows it")
        XCTAssertEqual(1, woke.all.count)

        try await controller.handleHeldCommand("Open Notepad.", 0.1, unscored: true, before: before)
        XCTAssertEqual(["open:Notepad"], desktop.actions)
        XCTAssertEqual(CommandTiming(outcome: .command), controller.lastTiming)
        XCTAssertEqual(.standby, controller.mode)
        try await say("Open Chrome.")
        XCTAssertEqual(["open:Notepad"], desktop.actions, "standby again: overheard speech runs nothing")

        // Unsure Whisper is still ignored, as for any command.
        desktop.actions.removeAll()
        let again = try XCTUnwrap(controller.beginHeldCommand())
        try await controller.handleHeldCommand("Open Notepad.", 0.1, before: again)
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual(CommandTiming(outcome: .nothing), controller.lastTiming)
    }

    /// With listening paused, the key still works, and listening is paused again after; a tap (cancelled) changes
    /// nothing.
    func testAHeldCommandWhilePausedLeavesListeningPaused() async throws {
        controller.setListening(false)
        let tap = try XCTUnwrap(controller.beginHeldCommand())
        XCTAssertTrue(controller.cancelHeldCommand(tap))
        XCTAssertEqual(.paused, controller.mode)

        let before = try XCTUnwrap(controller.beginHeldCommand())
        XCTAssertEqual(.paused, before)
        try await controller.handleHeldCommand("open chrome", 0.9, before: before)
        XCTAssertEqual(["open:Google Chrome"], desktop.actions)
        XCTAssertEqual(.paused, controller.mode)

        // Even after a command that starts typing: the microphone is off.
        let typing = try XCTUnwrap(controller.beginHeldCommand())
        try await controller.handleHeldCommand("start typing", 0.9, before: typing)
        XCTAssertEqual(.paused, controller.mode)
    }

    /// A hold cancelled (a slow shortcut with the key, Esc) after the pill showed it goes back to standby, so nothing
    /// overheard runs without the wake word.
    func testACancelledHoldGoesBackToStandby() throws {
        let before = try XCTUnwrap(controller.beginHeldCommand())
        XCTAssertEqual(.command, controller.mode)
        XCTAssertTrue(controller.cancelHeldCommand(before))
        XCTAssertEqual(.standby, controller.mode)
    }

    /// While typing, a held command is a command, as if said after "Hey Jarvis": typing stops for a command that
    /// leaves, and nothing is typed.
    func testAHeldCommandWhileTypingIsACommandNotText() async throws {
        try await say("Hey Jarvis, open Notepad")
        try await say("start typing")
        XCTAssertEqual(.dictation, controller.mode)
        desktop.actions.removeAll()
        let before = try XCTUnwrap(controller.beginHeldCommand())
        try await controller.handleHeldCommand("open chrome", 0.9, before: before)
        XCTAssertEqual(["open:Google Chrome"], desktop.actions)
        XCTAssertFalse(desktop.actions.contains { $0.hasPrefix("type:") })
    }

    /// Parakeet's transcripts have no confidence: they aren't held to the gate, but a request reaches the AI brain only
    /// when plainly addressed to Jarvis, never from the follow-up window.
    func testUnscoredSpeechReachesTheBrainOnlyWhenAddressed() async throws {
        let parser = CommandParser()
        let desktop = ActionDesktop()
        desktop.openResults["Notepad"] = Self.notepadWindow
        let clock = self.clock
        let controller = InteractionController(
            desktop, AppCatalog([Self.notepadApp]), parser,
            options: ControllerOptions(brainFollowUpTimeout: 10, clock: { clock.now }))
        let brain = CountingBrain()
        controller.brain = brain
        controller.setListening(true)
        try await controller.handleTranscript("Hey Jarvis, open Notepad", 0.9)
        try await controller.handleTranscript("what's the weather like", 1, unscored: true)
        XCTAssertEqual(0, brain.requests, "the follow-up window doesn't take unscored speech")
        try await controller.handleTranscript("Hey Jarvis, what's the weather like", 1, unscored: true)
        XCTAssertEqual(1, brain.requests)
    }
}

extension WakeWordAndActionTests {
    /// Parakeet's commands have no confidence: one that can't be taken back (here Enter, which sends) runs only when
    /// Whisper, hearing the same audio again, is sure of the same command; others run at once, and a held one needs no
    /// recheck.
    func testAnUnscoredIrreversibleCommandRunsOnlyWhenWhisperAgrees() async throws {
        try await controller.handleTranscript("Hey Jarvis, open Notepad", 0.9)
        let asked = Counter()
        func recheck(_ text: String, _ confidence: Float) -> () async throws -> (text: String, confidence: Float) {
            { asked.value += 1; return (text, confidence) }
        }

        desktop.actions.removeAll()
        try await controller.handleTranscript("press enter", 1, unscored: true)
        try await controller.handleTranscript("press enter", 1, unscored: true, recheck: recheck("press enter", 0.1))
        try await controller.handleTranscript("press enter", 1, unscored: true, recheck: recheck("press escape", 0.9))
        XCTAssertEqual([], desktop.actions)
        XCTAssertEqual("Not sure I heard that right — ignored.", statuses.last?.message)

        try await controller.handleTranscript("press enter", 1, unscored: true, recheck: recheck("Press Enter.", 0.9))
        XCTAssertEqual(["keys:Enter"], desktop.actions)
        XCTAssertEqual(3, asked.value)

        desktop.actions.removeAll()
        try await controller.handleTranscript("open chrome", 1, unscored: true, recheck: recheck("x", 0))
        XCTAssertEqual(["open:Google Chrome"], desktop.actions, "opening an app isn't rechecked")
        XCTAssertEqual(3, asked.value)

        desktop.actions.removeAll()
        let before = try XCTUnwrap(controller.beginHeldCommand())
        try await controller.handleHeldCommand("press enter", 1, unscored: true, before: before)
        XCTAssertEqual(["keys:Enter"], desktop.actions, "the held key is the consent")
    }
}

private final class Counter {
    var value = 0
}

/// A brain that counts requests and answers with no steps.
private final class CountingBrain: BrainModel, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var availability: BrainAvailability { .ready }
    var requests: Int { lock.withLock { count } }

    func complete(_ messages: [ChatTurn]) async throws -> String {
        lock.withLock { count += 1 }
        return #"{"steps":[],"say":"Sunny."}"#
    }
}
