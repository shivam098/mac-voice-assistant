import Foundation
import ThumbFreeCore
import XCTest
@testable import VoiceAssistantCore

/// A desktop whose focused box says what it is (`dictationTarget`), as the Mac's reads it, and types a typing's line
/// breaks itself ("lines(newLineKeys):text").
private final class BoxDesktop: JarvisDesktop {
    var actions: [String] = []
    var foreground: WindowInfo?
    var box: DictationTarget?
    var boxHasText = false
    var field = AssistantFieldCheck.safe

    /// The text before the cursor as typing leaves it, when the box can be read (`readTextBeforeCaret`); nil: it can't.
    var content: String?
    var brainPlatform: BrainPlatform { .mac }

    func foregroundWindow() -> WindowInfo? { foreground }

    func openOrActivate(_ app: AppEntry, newWindow: Bool) async throws -> DesktopResult { .fail("nope") }

    func prepareTextTarget(_ window: WindowInfo, profile: AppEntry?) async throws -> TextTargetResult {
        TextTargetResult(success: true, message: "", hasTrailingText: boxHasText, focusIsEditable: true)
    }

    func focusSearchBox(_ window: WindowInfo) async throws -> TextTargetResult {
        TextTargetResult(success: true, message: "")
    }

    func checkFocusedField() -> AssistantFieldCheck { field }

    func focusedTextEndsWithNonWhitespace() -> Bool? { boxHasText }

    func dictationTarget() -> DictationTarget? { box }

    func readTextBeforeCaret() -> CaretText? { content.map { CaretText(before: $0, caretKnown: true) } }

    func typeText(_ text: String) throws { actions.append("type:\(text)") }

    func typeText(_ text: String, newLineKeys: String) throws {
        actions.append("lines(\(newLineKeys)):\(text)")
        content = content.map { $0 + text }
    }

    func pressKeys(_ chord: String) throws { actions.append("keys:\(chord)") }

    func backspace(_ count: Int) throws {
        actions.append("backspace:\(count)")
        content = content.map { String($0.dropLast(count)) }
    }
}

/// Smart formatting, ThumbFree's text pipeline (thumbfree-mac `LiveTyping.shape`, PLAN.md 3.2–3.3) on the box the
/// desktop reads: the word list, the formatter continuing the sentence before the cursor, then emails, lists and
/// corrections where the box takes line breaks, and spaces for line breaks where it doesn't. The dictations and what
/// they become are ThumbFree's shared vectors (tests/vectors/layout.tsv).
final class SmartFormattingTests: XCTestCase {
    private static let textEdit = windowRef(300, 3, "com.apple.TextEdit", "Untitled")
    private static let textEditApp = AppEntry(
        name: "TextEdit", launch: "com.apple.TextEdit", processNames: ["com.apple.TextEdit"])
    private static let email =
        "Hey Tim, would love to connect. Are you available on Friday at 3 PM... actually 4 PM? Thanks, Ben."
    private static let list = "Things to do today: order groceries, go on a walk, and call mom."

    private func make(smart: Bool = true, vocabulary: [String] = [], casual: Bool = false, box: DictationTarget?)
        -> (BoxDesktop, InteractionController) {
        let desktop = BoxDesktop()
        desktop.foreground = Self.textEdit
        desktop.box = box
        let options = ControllerOptions(
            wakeWordEnabled: false, smartFormatting: smart, vocabulary: vocabulary, casualChat: casual)
        let controller = InteractionController(
            desktop, AppCatalog([Self.textEditApp]), CommandParser(keys: .mac), options: options)
        controller.setListening(true)
        return (desktop, controller)
    }

    private func typed(
        _ dictation: String, smart: Bool = true, vocabulary: [String] = [], casual: Bool = false,
        _ box: DictationTarget?
    ) throws -> [String] {
        let (desktop, controller) = make(smart: smart, vocabulary: vocabulary, casual: casual, box: box)
        try controller.insertDictation(dictation)
        return desktop.actions
    }

    private func startTyping(
        smart: Bool = true, casual: Bool = false, _ box: DictationTarget?, boxHasText: Bool = false
    ) async throws -> (BoxDesktop, InteractionController) {
        let (desktop, controller) = make(smart: smart, casual: casual, box: box)
        desktop.boxHasText = boxHasText
        try await controller.handleTranscript("Start typing.", 0.9)
        XCTAssertEqual(.dictation, controller.mode)
        return (desktop, controller)
    }

    // MARK: The dictation key

    func testAnEmailIsLaidOutAtTheStartOfAnEmailAppsBox() throws {
        let laidOut = "Hey Tim,\n\nWould love to connect. Are you available on Friday at 4 PM?\n\nThanks,\nBen"
        XCTAssertEqual(
            ["lines(Shift+Enter):\(laidOut)"],
            try typed(Self.email, DictationTarget(multiLine: nil, textBefore: "", email: true)))
    }

    /// A list after text on the same line starts a line of its own, with no space before it.
    func testASpokenListBecomesAListOnALineOfItsOwn() throws {
        XCTAssertEqual(
            ["lines(Shift+Enter):Things to do today:\n- Order groceries.\n- Go on a walk.\n- Call mom."],
            try typed(Self.list, DictationTarget(multiLine: true, textBefore: "")))
        XCTAssertEqual(
            ["lines(Shift+Enter):\nMy shopping list:\n- Milk.\n- Eggs.\n- Bread and butter."],
            try typed(
                "My shopping list: milk, eggs, bread and butter.",
                DictationTarget(multiLine: true, textBefore: "Groceries for the weekend.")))
    }

    /// A box that takes no line breaks keeps the correction but not the layout, and gets a space for a spoken line
    /// break (Return would send or search there).
    func testAOneLineBoxGetsTheCorrectionAndSpacesForLineBreaks() throws {
        let oneLine = DictationTarget(multiLine: false, textBefore: "")
        XCTAssertEqual(["lines(Shift+Enter):Let's meet on Tuesday at 5."],
                       try typed("Let's meet on Monday, sorry, Tuesday at 5.", oneLine))
        XCTAssertEqual(["lines(Shift+Enter):\(Self.list)"], try typed(Self.list, oneLine))
        XCTAssertEqual(["lines(Shift+Enter):Milk Eggs"], try typed("milk new line eggs", oneLine))
    }

    /// As in ThumbFree, a search or address box gets no full stop and no smart formatting.
    func testASearchBoxGetsNoFullStopAndNoLayout() throws {
        XCTAssertEqual(
            ["lines(Shift+Enter):Things to do today: order groceries, go on a walk, and call mom"],
            try typed(Self.list, DictationTarget(multiLine: false, search: true, textBefore: "")))
    }

    /// Text that leaves a sentence open is continued after a space, a common first word in lowercase.
    func testTheDictationContinuesTheSentenceBeforeTheCursor() throws {
        XCTAssertEqual(
            ["lines(Shift+Enter): and bought some milk."],
            try typed("And bought some milk.", DictationTarget(multiLine: true, textBefore: "I went to the store")))
    }

    func testListedWordsTakeTheirSpellingWhenHeardNearlyRight() throws {
        XCTAssertEqual(
            ["lines(Shift+Enter):Deploy it on Kubernetes with GitHub Copilot"],
            try typed(
                "deploy it on kubernetes with git hub co-pilot", vocabulary: ["Kubernetes", "GitHub Copilot"], nil))
    }

    func testWithSmartFormattingOffTheFormattersTextIsTyped() throws {
        let formatted = DictationFormatter().format(Self.email)
        XCTAssertFalse(formatted.contains("\n"))
        XCTAssertEqual(
            ["lines(Shift+Enter):\(formatted)"],
            try typed(Self.email, smart: false, DictationTarget(multiLine: nil, textBefore: "", email: true)))
        XCTAssertEqual(
            ["lines(Shift+Enter):\(Self.list)"],
            try typed(Self.list, smart: false, DictationTarget(multiLine: true, textBefore: "")))
    }

    // MARK: Voice typing

    /// Each phrase is shaped on its own, where typing has left the cursor: a list at the start of a line needs no line
    /// break first, one after text on the same line gets one.
    func testVoiceTypingLaysOutEachPhraseWhereTheCursorIs() async throws {
        let (desktop, controller) = try await startTyping(DictationTarget(multiLine: true, textBefore: ""))
        for phrase in [
            Self.list, "Let's meet on Monday, sorry, Tuesday at 5.", "My shopping list: milk, eggs, bread and butter.",
            "New paragraph.", "My plan: first, book the flights, second, find a hotel, and third, pack the bags.",
        ] {
            try await controller.handleTranscript(phrase, 0.9)
        }

        XCTAssertEqual(
            [
                "lines(Shift+Enter):Things to do today:\n- Order groceries.\n- Go on a walk.\n- Call mom.",
                "lines(Shift+Enter): Let's meet on Tuesday at 5.",
                "lines(Shift+Enter):\nMy shopping list:\n- Milk.\n- Eggs.\n- Bread and butter.",
                "lines(Shift+Enter):\n\n",
                "lines(Shift+Enter):My plan:\n1. Book the flights.\n2. Find a hotel.\n3. Pack the bags.",
            ],
            desktop.actions)
    }

    func testVoiceTypingLaysOutAnEmailAtTheStartOfAnEmailAppsBox() async throws {
        let (desktop, controller) = try await startTyping(DictationTarget(multiLine: nil, textBefore: "", email: true))
        try await controller.handleTranscript("Hi Sam, the report is attached. Thanks!", 0.9)
        XCTAssertEqual(["lines(Shift+Enter):Hi Sam,\n\nThe report is attached.\n\nThanks!"], desktop.actions)
    }

    /// The box is read when typing starts: one that takes no line breaks gets spaces for them, a search box found by
    /// its role or label gets no full stop, and text before the cursor that leaves a sentence open is continued.
    func testVoiceTypingFollowsTheBoxItStartedIn() async throws {
        var (desktop, controller) = try await startTyping(DictationTarget(multiLine: false, textBefore: ""))
        try await controller.handleTranscript("Milk new line eggs.", 0.9)
        XCTAssertEqual(["lines(Shift+Enter):Milk Eggs."], desktop.actions)

        (desktop, controller) = try await startTyping(DictationTarget(multiLine: false, search: true, textBefore: ""))
        try await controller.handleTranscript("Cheap flights to Paris.", 0.9)
        XCTAssertEqual(["lines(Shift+Enter):Cheap flights to Paris"], desktop.actions)

        (desktop, controller) = try await startTyping(
            DictationTarget(multiLine: true, textBefore: "We met on Monday"), boxHasText: true)
        try await controller.handleTranscript("And talked about the launch.", 0.9)
        XCTAssertEqual(["lines(Shift+Enter): and talked about the launch."], desktop.actions)
    }

    /// "Scratch that" puts the cursor back where the phrase started: a list said again after a new paragraph starts no
    /// extra line.
    func testScratchThatPutsTheCursorBackWhereThePhraseStarted() async throws {
        let (desktop, controller) = try await startTyping(DictationTarget(multiLine: true, textBefore: ""))
        let list = "My shopping list: milk, eggs, bread and butter."
        for phrase in ["Hello there.", "New paragraph.", list, "Scratch that.", list] {
            try await controller.handleTranscript(phrase, 0.9)
        }

        let laidOut = "lines(Shift+Enter):My shopping list:\n- Milk.\n- Eggs.\n- Bread and butter."
        XCTAssertEqual(laidOut, desktop.actions[2])
        XCTAssertEqual(laidOut, desktop.actions.last)
    }

    /// Keys pressed while typing leave the cursor somewhere typing can't tell, and "scratch that" afterwards doesn't
    /// bring back the box's start: a greeting said next, below the text, isn't laid out as an email. The space before
    /// it is decided as Windows does (none, with no phrases left and no text in the box when typing started).
    func testAfterPressedKeysScratchThatDoesntBringBackTheBoxsStart() async throws {
        let (desktop, controller) = try await startTyping(DictationTarget(multiLine: nil, textBefore: "", email: true))
        let greeting = "Hi Sam, the report is attached."
        for phrase in ["The build is green.", "Press enter.", "More news later.", "Scratch that.", greeting] {
            try await controller.handleTranscript(phrase, 0.9)
        }

        XCTAssertEqual("lines(Shift+Enter):\(greeting)", desktop.actions.last)
    }

    /// A search box the desktop can't read types a spoken line break as before, with the app's new-line keys.
    func testASearchBoxThatCantBeReadTypesLineBreaksAsBefore() async throws {
        let (desktop, controller) = make(box: nil)
        try await controller.handleTranscript("Go to the search box.", 0.9)
        XCTAssertEqual(.dictation, controller.mode)
        let phrase = "Cheap flights new line to Paris."
        try await controller.handleTranscript(phrase, 0.9)

        let formatted = DictationFormatter().format(phrase, searchField: true)
        XCTAssertTrue(formatted.contains("\n"), formatted)
        XCTAssertEqual(["lines(Shift+Enter):\(formatted)"], desktop.actions)
    }

    // MARK: Casual style in chat apps, and developer dictation

    /// In a chat app a dictated message ends without its full stop; a question keeps its mark, and an abbreviation,
    /// an ellipsis or a list keeps its dots. Nowhere else, and not with the setting off.
    func testAChatMessageEndsWithoutItsFullStop() throws {
        let chat = DictationTarget(multiLine: true, textBefore: "", chat: true)
        XCTAssertEqual(
            ["lines(Shift+Enter):Sounds good, see you at 5"],
            try typed("Sounds good, see you at 5.", casual: true, chat))
        XCTAssertEqual(["lines(Shift+Enter):Are you coming?"], try typed("Are you coming?", casual: true, chat))
        XCTAssertEqual(["lines(Shift+Enter):Sounds good."], try typed("Sounds good.", casual: false, chat))
        XCTAssertEqual(
            ["lines(Shift+Enter):Sounds good."],
            try typed("Sounds good.", casual: true, DictationTarget(multiLine: true, textBefore: "")))
        for kept in ["See you at 5 p.m.", "Well...", "Shopping:\n- Milk.", "."] {
            XCTAssertNil(ChatStyle.withoutFinalFullStop(kept), kept)
        }
    }

    /// Voice typing into a chat app types a phrase's full stop only when another phrase follows it, so the message
    /// sent ends without one; "scratch that" brings the held one back with the place.
    func testVoiceTypingInAChatHoldsEachFullStopUntilAnotherPhraseFollows() async throws {
        let (desktop, controller) = try await startTyping(
            casual: true, DictationTarget(multiLine: true, textBefore: "", chat: true))
        desktop.content = ""
        for phrase in ["Sounds good.", "See you at 5.", "Scratch that.", "Tomorrow works.", "Send."] {
            try await controller.handleTranscript(phrase, 0.9)
        }

        XCTAssertEqual(
            [
                "lines(Shift+Enter):Sounds good", "lines(Shift+Enter):. See you at 5", "backspace:14",
                "lines(Shift+Enter):. Tomorrow works", "keys:Enter",
            ],
            desktop.actions)
    }

    /// A message sent with Return (the box is empty again) loses the held full stop: the next one starts afresh.
    func testVoiceTypingInAChatDropsTheHeldFullStopWhenTheMessageWasSentByHand() async throws {
        let (desktop, controller) = try await startTyping(
            casual: true, DictationTarget(multiLine: true, textBefore: "", chat: true))
        desktop.content = ""
        try await controller.handleTranscript("Sounds good.", 0.9)
        desktop.content = ""
        try await controller.handleTranscript("See you at 5.", 0.9)
        XCTAssertEqual(["lines(Shift+Enter):Sounds good", "lines(Shift+Enter):See you at 5"], desktop.actions)

        // A line break typed by hand after the phrase: the full stop doesn't go at the start of the new line.
        desktop.content = "Sounds good\n"
        try await controller.handleTranscript("Bring snacks.", 0.9)
        XCTAssertEqual("lines(Shift+Enter):Bring snacks", desktop.actions.last)
    }

    /// A chat box whose text can't be read keeps its full stops: whether the message is still there can't be told.
    func testAChatBoxThatCantBeReadKeepsItsFullStops() async throws {
        let unread = DictationTarget(multiLine: true, textBefore: nil, chat: true)
        XCTAssertEqual(["lines(Shift+Enter):Sounds good."], try typed("Sounds good.", casual: true, unread))

        let (desktop, controller) = try await startTyping(casual: true, unread)
        try await controller.handleTranscript("Sounds good.", 0.9)
        try await controller.handleTranscript("See you at 5.", 0.9)
        XCTAssertEqual(["lines(Shift+Enter):Sounds good.", "lines(Shift+Enter): See you at 5."], desktop.actions)
    }

    /// The dictation key's next chat dictation, after its last one in the same box, types the full stop the last
    /// one held back; a box changed since, or another window, doesn't.
    func testTheDictationKeysNextChatDictationGivesTheLastOneItsFullStop() throws {
        let chat = DictationTarget(multiLine: true, textBefore: "", chat: true)
        let (desktop, controller) = make(casual: true, box: chat)
        try controller.insertDictation("Sounds good.")
        desktop.box = DictationTarget(multiLine: true, textBefore: "Sounds good", chat: true)
        try controller.insertDictation("The meeting is at noon.")
        desktop.box = DictationTarget(multiLine: true, textBefore: "Sounds good. The meeting is at noon", chat: true)
        try controller.insertDictation("Bring snacks.")
        XCTAssertEqual(
            [
                "lines(Shift+Enter):Sounds good", "lines(Shift+Enter):. The meeting is at noon",
                "lines(Shift+Enter):. Bring snacks",
            ],
            desktop.actions)
        XCTAssertEqual(controller.lastTranscript, "Bring snacks", "paste last types the dictation alone")

        // A line break typed by hand after the message: the next dictation starts the new line as it is.
        desktop.box = DictationTarget(
            multiLine: true, textBefore: "Sounds good. The meeting is at noon. Bring snacks\n", chat: true)
        try controller.insertDictation("See you soon.")
        XCTAssertEqual("lines(Shift+Enter):See you soon", desktop.actions.last)

        desktop.box = DictationTarget(multiLine: true, textBefore: "Something else", chat: true)
        try controller.insertDictation("Bring snacks.")
        XCTAssertEqual("lines(Shift+Enter): Bring snacks", desktop.actions.last)
    }

    /// In a developer app, "camel case", "snake case", "pascal case" and "kebab case" make a name of the words that
    /// follow, to the next punctuation mark; a dictation that's only a name loses the recognizer's full stop.
    func testDeveloperDictationCasesNamesInDeveloperApps() async throws {
        let code = DictationTarget(multiLine: true, textBefore: "", code: true)
        XCTAssertEqual(
            ["lines(Shift+Enter):Rename it to userName, then commit."],
            try typed("Rename it to camel case user name, then commit.", code))
        XCTAssertEqual(["lines(Shift+Enter):max_retry_count"], try typed("Snake case max retry count.", code))
        XCTAssertEqual(["lines(Shift+Enter):HttpClient"], try typed("Pascal case HTTP client.", code))
        XCTAssertEqual(["lines(Shift+Enter):main-nav-bar"], try typed("kebab case main nav bar", code))
        XCTAssertEqual(
            ["lines(Shift+Enter):Rename it to camel case user name."],
            try typed("Rename it to camel case user name.", DictationTarget(multiLine: true, textBefore: "")))

        let (desktop, controller) = try await startTyping(code)
        try await controller.handleTranscript("Camel case get user name.", 0.9)
        XCTAssertEqual(["lines(Shift+Enter):getUserName"], desktop.actions)
    }

    // MARK: Learning from corrections

    /// A word of the last dictation fixed by hand in the same window is found, once; a learned word is spelled that
    /// way from then on.
    func testAWordFixedByHandIsFoundOnceAndALearnedWordIsSpelledThatWay() throws {
        let (desktop, controller) = make(box: DictationTarget(multiLine: true, textBefore: "Notes.\n"))
        try controller.insertDictation("deploy it on kubernetis today")
        XCTAssertEqual(["lines(Shift+Enter):Deploy it on kubernetis today"], desktop.actions)

        desktop.box = DictationTarget(multiLine: true, textBefore: "Notes.\nDeploy it on Kubernetes today")
        desktop.foreground = windowRef(301, 4, "com.apple.Notes", "Notes")
        XCTAssertNil(controller.correctedWord(), "another window in front")
        desktop.foreground = Self.textEdit
        let corrected = controller.correctedWord()
        XCTAssertEqual(corrected?.from, "kubernetis")
        XCTAssertEqual(corrected?.to, "Kubernetes")
        XCTAssertNil(controller.correctedWord(), "once")

        controller.learnWord("Kubernetes")
        controller.learnWord("kubernetes")
        XCTAssertEqual(controller.learnedWords, ["Kubernetes"])
        try controller.insertDictation("kubernetis is up")
        XCTAssertEqual("lines(Shift+Enter): Kubernetes is up", desktop.actions.last)
    }

    // MARK: The first-run guide's practice boxes

    /// A practice dictation is laid out for its box, after the text before its cursor, and nothing is typed, kept or
    /// remembered.
    func testAPracticeDictationIsLaidOutForItsBoxWithoutTypingAnything() throws {
        let (desktop, controller) = make(box: DictationTarget(multiLine: true, textBefore: ""))
        var kept: [String] = []
        controller.onDictated = { text, _, _ in kept.append(text) }
        let list = try controller.practiceDictation(
            "things to do today: order groceries, go on a walk, and call mom.",
            into: DictationTarget(multiLine: true, textBefore: "My notes."))
        XCTAssertEqual(list, "\nThings to do today:\n- Order groceries.\n- Go on a walk.\n- Call mom.")
        let sentence = try controller.practiceDictation(
            "see you soon", into: DictationTarget(multiLine: true, textBefore: "Hello."))
        XCTAssertEqual(sentence, " See you soon")
        XCTAssertEqual(desktop.content, nil)
        XCTAssertEqual(desktop.actions, [])
        XCTAssertEqual(kept, [])
        try controller.repeatLastTranscript()
        XCTAssertEqual(desktop.actions, [], "nothing to paste again")
    }

    // MARK: History

    /// History keeps what the dictation key typed, with its app, and what found no window to go in; never what a
    /// password box refused, nor "paste last" typing one again.
    func testTheDictationKeysDictationsGoToHistory() throws {
        let (desktop, controller) = make(box: DictationTarget(multiLine: true, textBefore: ""))
        var kept: [String] = []
        var windows: [String?] = []
        controller.onDictated = { text, app, window in
            kept.append("\(app): \(text)")
            windows.append(window?.title)
        }

        try controller.insertDictation("hello there")
        try controller.repeatLastTranscript()
        desktop.field = .password
        try controller.insertDictation("my secret")
        desktop.field = .safe
        desktop.foreground = nil
        try controller.insertDictation("nowhere to go")
        XCTAssertEqual(kept, ["TextEdit: Hello there", ": Nowhere to go"])
        XCTAssertEqual(windows, ["Untitled", nil])
    }

    func testVoiceTypingWithSmartFormattingOffTypesTheFormattersText() async throws {
        let (desktop, controller) = try await startTyping(
            smart: false, DictationTarget(multiLine: true, textBefore: ""))
        try await controller.handleTranscript(Self.list, 0.9)
        XCTAssertEqual(["lines(Shift+Enter):\(Self.list)"], desktop.actions)
    }
}
