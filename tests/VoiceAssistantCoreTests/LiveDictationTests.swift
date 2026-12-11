import Foundation
import ThumbFreeCore
import VoiceAssistantBoard
import XCTest
@testable import VoiceAssistantCore

/// A desktop with one window and its focused box: what the box is (`dictationTarget`), whether it still has the focus,
/// what's selected, and what's typed ("lines(newLineKeys):text").
private final class LiveDesktop: JarvisDesktop {
    var actions: [String] = []
    var foreground: WindowInfo?
    var box: DictationTarget?
    var field = AssistantFieldCheck.safe
    var selection: String?
    var focused = true
    var refuses: Error?
    var probe: TypingProbe?

    /// A typing with more lines than this fails after that many went in, as the Mac's does (`TypingInterrupted`).
    var failsAfterLines: Int?
    var brainPlatform: BrainPlatform { .mac }

    func typingProbe() -> TypingProbe? { probe }

    func refusedForPassword(_ error: Error) -> Bool { error is SecureInputOn }

    /// The focused element: the same object while the focus stays in the box.
    let element = NSObject()

    func foregroundWindow() -> WindowInfo? { foreground }

    func openOrActivate(_ app: AppEntry, newWindow: Bool) async throws -> DesktopResult { .fail("nope") }

    func prepareTextTarget(_ window: WindowInfo, profile: AppEntry?) async throws -> TextTargetResult {
        TextTargetResult(success: true, message: "")
    }

    func focusSearchBox(_ window: WindowInfo) async throws -> TextTargetResult {
        TextTargetResult(success: true, message: "")
    }

    func checkFocusedField() -> AssistantFieldCheck { field }

    func focusedTextEndsWithNonWhitespace() -> Bool? { nil }

    func dictationTarget() -> DictationTarget? { box }

    func selectedText() -> String? { selection }

    func focusedBox() -> AnyObject? { element }

    func isStillFocused(_ box: AnyObject) -> Bool? { box === element && focused }

    func typeText(_ text: String) throws { actions.append("type:\(text)") }

    func typeText(_ text: String, newLineKeys: String) throws {
        if let refuses {
            throw refuses
        }

        let lines = text.components(separatedBy: "\n")
        if let failsAfterLines, lines.count > failsAfterLines {
            actions.append("lines(\(newLineKeys)):" + lines.prefix(failsAfterLines).joined(separator: "\n"))
            throw TypingInterrupted(typedLines: failsAfterLines, failure: KeysGone())
        }

        actions.append("lines(\(newLineKeys)):\(text)")
    }

    func pressKeys(_ chord: String) throws { actions.append("keys:\(chord)") }

    func backspace(_ count: Int) throws { actions.append("backspace:\(count)") }
}

private struct KeysGone: LocalizedError {
    var errorDescription: String? { "The keys couldn't be sent." }
}

private struct SecureInputOn: LocalizedError {
    var errorDescription: String? { "A password is being typed somewhere (Secure Input is on), so it wasn't typed." }
}

/// Dictation typed as it's spoken (ThumbFree's `LiveTyping`): each finished phrase is typed once the next one has
/// finished too, the rest at the end, into the box it started in only; some dictations are typed at the end, as any
/// dictation is.
final class LiveDictationTests: XCTestCase {
    private static let notes = windowRef(300, 3, "com.apple.Notes", "Notes")
    private static let slack = windowRef(400, 4, "com.tinyspeck.slackmacgap", "Slack")
    private static let apps = AppCatalog([
        AppEntry(name: "Notes", launch: "com.apple.Notes", processNames: ["com.apple.Notes"]),
        AppEntry(name: "Slack", launch: "com.tinyspeck.slackmacgap", processNames: ["com.tinyspeck.slackmacgap"]),
    ])

    private var statuses: [AssistantStatus] = []
    private var kept: [String] = []

    private func make(
        box: DictationTarget? = DictationTarget(multiLine: true, textBefore: ""), casual: Bool = false,
        board: BoardStore? = nil
    ) -> (LiveDesktop, InteractionController) {
        let desktop = LiveDesktop()
        desktop.foreground = Self.notes
        desktop.box = box
        let options = ControllerOptions(wakeWordEnabled: false, smartFormatting: true, casualChat: casual)
        let controller = InteractionController(desktop, Self.apps, CommandParser(keys: .mac), options: options)
        controller.board = board
        controller.setListening(true)
        controller.onStatus = { [unowned self] in statuses.append($0) }
        controller.onDictated = { [unowned self] text, _, _ in kept.append(text) }
        return (desktop, controller)
    }

    func testFinishedPhrasesAreTypedOneBehindAndTheRestAtTheEnd() throws {
        let (desktop, controller) = make()
        let live = try XCTUnwrap(try controller.startLiveDictation())

        XCTAssertEqual(try controller.updateLiveDictation(live, phrases: [], partial: "hello there"), "Hello there")
        XCTAssertEqual(
            try controller.updateLiveDictation(live, phrases: ["Hello there."], partial: "how are"),
            "Hello there. How are")
        XCTAssertEqual(desktop.actions, [], "the last finished phrase can still change")

        let pending = try controller.updateLiveDictation(
            live, phrases: ["Hello there.", "How are you doing today?"], partial: "see you")
        XCTAssertEqual(desktop.actions, ["lines(Shift+Enter):Hello there."])
        XCTAssertEqual(pending, "How are you doing today? See you")

        let phrases = ["Hello there.", "How are you doing today?", "See you soon."]
        XCTAssertTrue(try controller.finishLiveDictation(live, phrases: phrases))
        XCTAssertEqual(
            desktop.actions,
            ["lines(Shift+Enter):Hello there.", "lines(Shift+Enter): How are you doing today? See you soon."])
        XCTAssertEqual(kept, ["Hello there. How are you doing today? See you soon."])
        XCTAssertEqual(controller.lastTranscript, "Hello there. How are you doing today? See you soon.")
        XCTAssertEqual(statuses.last?.message, "Typed.")
    }

    /// A streaming model's phrases often end without a mark: the last one with words ends the dictation's sentence,
    /// even when it was already handed over while it was spoken (it's never typed before the end).
    func testAStreamingDictationsLastPhraseEndsASentence() throws {
        let (desktop, controller) = make()
        let live = try XCTUnwrap(try controller.startLiveDictation())
        let phrases = ["Hello there,", "how are you doing today", "see you soon", "um"]
        _ = try controller.updateLiveDictation(live, phrases: phrases, partial: "")
        XCTAssertEqual(desktop.actions, ["lines(Shift+Enter):Hello there, how are you doing today"])

        XCTAssertTrue(try controller.finishLiveDictation(live, phrases: phrases, endsSentence: true))
        XCTAssertEqual(desktop.actions.last, "lines(Shift+Enter): see you soon.")
        XCTAssertEqual(kept, ["Hello there, how are you doing today see you soon."])
    }

    func testTypingStopsWhenTheFocusMovesAndTheRestIsKeptToCopy() throws {
        let (desktop, controller) = make()
        let live = try XCTUnwrap(try controller.startLiveDictation())
        _ = try controller.updateLiveDictation(live, phrases: ["Hello there.", "How are you?"], partial: "")
        XCTAssertEqual(desktop.actions, ["lines(Shift+Enter):Hello there."])

        desktop.focused = false
        XCTAssertTrue(try controller.finishLiveDictation(live, phrases: ["Hello there.", "How are you?"]))
        XCTAssertEqual(desktop.actions, ["lines(Shift+Enter):Hello there."])
        XCTAssertEqual(controller.untypedText, "How are you?")
        XCTAssertEqual(statuses.last?.kind, .warning)
        XCTAssertEqual(
            statuses.last?.message,
            "You moved to another window or text box, so typing stopped there. The rest is in the menu bar to copy.")
        XCTAssertEqual(live.stopped, .movedAway)

        // Another window in front stops it too.
        let (other, again) = make()
        let second = try XCTUnwrap(try again.startLiveDictation())
        other.foreground = Self.slack
        _ = try again.updateLiveDictation(second, phrases: ["Hello there.", "How are you?"], partial: "")
        XCTAssertEqual(other.actions, [])
        XCTAssertFalse(try again.finishLiveDictation(second, phrases: ["Hello there.", "How are you?"]))
    }

    func testTypingThatFailsStopsAndSaysWhy() throws {
        let (desktop, controller) = make()
        let live = try XCTUnwrap(try controller.startLiveDictation())
        _ = try controller.updateLiveDictation(live, phrases: ["Hello there.", "How are you?"], partial: "")
        desktop.refuses = SecureInputOn()
        XCTAssertTrue(try controller.finishLiveDictation(live, phrases: ["Hello there.", "How are you?"]))
        XCTAssertEqual(
            statuses.last?.message,
            "A password is being typed somewhere (Secure Input is on), so it wasn't typed. The rest is in the menu "
                + "bar to copy.")
        XCTAssertEqual(controller.untypedText, "How are you?")
    }

    /// Typed at the end, as any dictation: over selected text, in code editors, password boxes, boxes that can't be
    /// read, and a dictation that may be a request to the idea board.
    func testSomeDictationsAreTypedAtTheEnd() throws {
        let (desktop, controller) = make()
        desktop.selection = "Milk"
        XCTAssertNil(try controller.startLiveDictation())
        desktop.selection = nil
        desktop.box = DictationTarget(multiLine: true, textBefore: "", code: true)
        XCTAssertNil(try controller.startLiveDictation())
        desktop.box = nil
        XCTAssertNil(try controller.startLiveDictation())
        desktop.box = DictationTarget(multiLine: true, textBefore: "")
        desktop.field = .password
        XCTAssertNil(try controller.startLiveDictation())
        desktop.field = .safe

        let live = try XCTUnwrap(try controller.startLiveDictation())
        let phrases = ["Um, add renew passport,", "and buy stamps", "to my to-do list."]
        XCTAssertEqual(
            try controller.updateLiveDictation(live, phrases: phrases, partial: ""),
            "Add renew passport, and buy stamps to my to-do list.")
        XCTAssertEqual(desktop.actions, [])
        XCTAssertFalse(try controller.finishLiveDictation(live, phrases: phrases), "typed as any dictation is")
    }

    func testAChatMessageEndsWithoutItsFullStopWhichTheNextTypesFirst() throws {
        let chat = DictationTarget(multiLine: true, textBefore: "", chat: true)
        let (desktop, controller) = make(box: chat, casual: true)
        desktop.foreground = Self.slack
        let first = try XCTUnwrap(try controller.startLiveDictation())
        let said = ["Sounds good.", "See you at five."]
        _ = try controller.updateLiveDictation(first, phrases: said, partial: "")
        XCTAssertTrue(try controller.finishLiveDictation(first, phrases: said))
        XCTAssertEqual(
            desktop.actions, ["lines(Shift+Enter):Sounds good.", "lines(Shift+Enter): See you at five"])
        XCTAssertEqual(kept, ["Sounds good. See you at five"])

        desktop.actions = []
        desktop.box = DictationTarget(multiLine: true, textBefore: "Sounds good. See you at five", chat: true)
        let next = try XCTUnwrap(try controller.startLiveDictation())
        let more = ["Bring snacks.", "And drinks."]
        _ = try controller.updateLiveDictation(next, phrases: more, partial: "")
        XCTAssertEqual(desktop.actions, ["lines(Shift+Enter):. Bring snacks."])
    }

    func testCancellingSaysWhetherAnyWasTyped() throws {
        let (_, controller) = make()
        let live = try XCTUnwrap(try controller.startLiveDictation())
        _ = try controller.updateLiveDictation(live, phrases: ["Hello there."], partial: "")
        XCTAssertFalse(controller.cancelLiveDictation(live))

        let typed = try XCTUnwrap(try controller.startLiveDictation())
        _ = try controller.updateLiveDictation(typed, phrases: ["Hello there.", "How are you?"], partial: "")
        XCTAssertTrue(controller.cancelLiveDictation(typed))
        let after = try controller.updateLiveDictation(
            typed, phrases: ["Hello there.", "How are you?", "Bye."], partial: "")
        XCTAssertEqual(after, "Hello there. How are you? Bye.", "nothing more is typed; the pill shows it all")
    }

    // ---- the safety net (gap 5): with the idea board, nothing is typed into nowhere and nothing is lost ----

    /// No text box when it starts: nothing is typed while it's spoken, and the end files it on the board as one note.
    func testWithNoTextBoxNothingIsTypedLiveAndTheEndFilesIt() throws {
        let board = try BoardStore(path: nil)
        let (desktop, controller) = make(board: board)
        desktop.field = .notText
        XCTAssertNil(try controller.startLiveDictation())
        try controller.insertDictation("Hello there. How are you?")
        XCTAssertEqual(desktop.actions, [])
        XCTAssertEqual(board.items.count, 1)
        XCTAssertEqual(board.entries.first?.extras.stage, .inbox)
        XCTAssertEqual(statuses.last?.message.hasPrefix("No text box, so I saved it to your Inbox: “"), true)
    }

    /// A focus that isn't positively a text box but whose text can be read is typed at the end, where whether the
    /// text went in is checked; one that can't be read, or with no board, types as it's spoken as before.
    func testAnUnconfirmedReadableFocusIsTypedAtTheEnd() throws {
        let board = try BoardStore(path: nil)
        let (desktop, controller) = make(board: board)
        desktop.probe = TypingProbe(element: nil, confirmed: false, fingerprint: "3 3,0 7")
        XCTAssertNil(try controller.startLiveDictation())

        desktop.probe = TypingProbe(element: nil, confirmed: false, fingerprint: nil)
        XCTAssertNotNil(try controller.startLiveDictation())
        desktop.probe = TypingProbe(element: nil, confirmed: true, fingerprint: nil)
        XCTAssertNotNil(try controller.startLiveDictation())

        let (other, withoutBoard) = make()
        other.probe = TypingProbe(element: nil, confirmed: false, fingerprint: "3 3,0 7")
        XCTAssertNotNil(try withoutBoard.startLiveDictation())
    }

    /// The words that couldn't be typed once the focus moved go on the board as one note, in the Inbox.
    func testWhatCouldntBeTypedGoesToTheInboxAsOneNote() throws {
        let board = try BoardStore(path: nil)
        let (desktop, controller) = make(board: board)
        let live = try XCTUnwrap(try controller.startLiveDictation())
        let phrases = ["Hello there.", "The demo needs subtitles.", "And a shorter intro."]
        _ = try controller.updateLiveDictation(live, phrases: Array(phrases.prefix(2)), partial: "")
        XCTAssertEqual(desktop.actions, ["lines(Shift+Enter):Hello there."])

        desktop.focused = false
        XCTAssertTrue(try controller.finishLiveDictation(live, phrases: phrases))
        XCTAssertEqual(desktop.actions, ["lines(Shift+Enter):Hello there."])
        XCTAssertEqual(board.items.count, 1, "one note")
        let entry = try XCTUnwrap(board.entries.first)
        XCTAssertEqual(entry.item.text, "The demo needs subtitles. And a shorter intro")
        XCTAssertEqual(entry.extras.stage, .inbox)
        XCTAssertEqual(entry.extras.source, .dictation)
        XCTAssertNil(controller.untypedText)
        XCTAssertEqual(
            statuses.last?.message,
            "You moved to another window or text box, so typing stopped there. I saved the rest to your Inbox: "
                + "“The demo needs subtitles. And a shorter intro”.")
        XCTAssertEqual(controller.lastTranscript, "Hello there. The demo needs subtitles. And a shorter intro.")
    }

    /// The final phrases don't begin with those typed (the first one rewritten, against `LiveTyping`'s contract, which
    /// the controller keeps by spelling each phrase once: so it's rewritten in place here): only the phrase after the
    /// typed ones is filed, never the typed ones again. With none after them, nothing is filed and the text is kept to
    /// copy.
    func testChangedPhrasesFileOnlyThePhrasesNotTyped() throws {
        let board = try BoardStore(path: nil)
        let (desktop, controller) = make(board: board)
        let live = try XCTUnwrap(try controller.startLiveDictation())
        let said = ["Hello there.", "The demo needs subtitles.", "And a shorter intro."]
        _ = try controller.updateLiveDictation(live, phrases: said, partial: "")
        XCTAssertEqual(desktop.actions, ["lines(Shift+Enter):Hello there. The demo needs subtitles."])

        live.spelled[0] = "Hi there."
        XCTAssertTrue(try controller.finishLiveDictation(live, phrases: said))
        XCTAssertTrue(live.typing.phrasesChanged)
        XCTAssertEqual(desktop.actions.count, 1, "nothing more is typed")
        XCTAssertEqual(board.items.map(\.text), ["And a shorter intro"])
        XCTAssertEqual(
            statuses.last?.message,
            "The words changed after some were typed. I saved the rest to your Inbox: “And a shorter intro”.")

        let (other, again) = make(board: board)
        let second = try XCTUnwrap(try again.startLiveDictation())
        _ = try again.updateLiveDictation(second, phrases: Array(said.prefix(3)), partial: "")
        XCTAssertEqual(other.actions.count, 1)
        second.spelled[0] = "Hi there."
        second.spelled.removeLast()
        XCTAssertTrue(try again.finishLiveDictation(second, phrases: Array(said.prefix(2))))
        XCTAssertEqual(board.items.count, 1, "nothing after the typed phrases: nothing filed")
        XCTAssertEqual(again.untypedText, "Hi there. The demo needs subtitles.")
    }

    /// A piece whose first lines went in before typing failed: only the lines after them are filed, and the dictation
    /// counts as typed (it isn't typed again from the whole recording).
    func testAPieceThatFailsPartWayFilesOnlyItsLinesNotTyped() throws {
        let board = try BoardStore(path: nil)
        let (desktop, controller) = make(board: board)
        let live = try XCTUnwrap(try controller.startLiveDictation())
        desktop.failsAfterLines = 1
        let said = ["Hello there.", "New line.", "See you soon.", "Bye."]
        _ = try controller.updateLiveDictation(live, phrases: said, partial: "")
        XCTAssertTrue(live.typedAny, String(describing: desktop.actions))
        XCTAssertTrue(try controller.finishLiveDictation(live, phrases: said))
        XCTAssertEqual(board.items.count, 1)
        let filed = try XCTUnwrap(board.items.first?.text)
        XCTAssertFalse(filed.contains("Hello"), filed)
        XCTAssertTrue(filed.contains("See you soon"), filed)
        XCTAssertEqual(
            statuses.last?.message.hasPrefix("The keys couldn't be sent. I saved the rest to your Inbox"), true)
    }

    /// Typing refused because a password is being typed: nothing is filed (kept to copy, as before); Esc files
    /// nothing either.
    func testAPasswordOrEscFilesNothing() throws {
        let board = try BoardStore(path: nil)
        let (desktop, controller) = make(board: board)
        let live = try XCTUnwrap(try controller.startLiveDictation())
        _ = try controller.updateLiveDictation(live, phrases: ["Hello there.", "How are you?"], partial: "")
        desktop.refuses = SecureInputOn()
        XCTAssertTrue(try controller.finishLiveDictation(live, phrases: ["Hello there.", "How are you?"]))
        XCTAssertEqual(board.items.count, 0)
        XCTAssertEqual(controller.untypedText, "How are you?")

        desktop.refuses = nil
        let cancelled = try XCTUnwrap(try controller.startLiveDictation())
        _ = try controller.updateLiveDictation(cancelled, phrases: ["Hello there.", "How are you?"], partial: "")
        XCTAssertTrue(controller.cancelLiveDictation(cancelled))
        XCTAssertTrue(try controller.finishLiveDictation(cancelled, phrases: ["Hello there.", "How are you?", "Bye."]))
        XCTAssertEqual(board.items.count, 0)
    }

    func testOnlyABoardRequestsStartIsHeld() {
        for start in ["Add milk", "Please put this on", "okay, jot down", "Save that to", "Um, write", "Put"] {
            XCTAssertTrue(BoardGrammar.mayFileDictation(start), start)
        }

        for start in ["Address the letter", "Adding to that", "I'll add milk", "Notebook", "Hello"] {
            XCTAssertFalse(BoardGrammar.mayFileDictation(start), start)
        }
    }
}
