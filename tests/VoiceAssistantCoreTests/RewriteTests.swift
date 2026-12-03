import Foundation
import ThumbFreeCore
import XCTest
@testable import VoiceAssistantCore

/// A desktop with text selected in its focused box: typing replaces the selection, as in a Mac text box.
private final class SelectionDesktop: JarvisDesktop {
    var actions: [String] = []
    var foreground: WindowInfo?
    var field = AssistantFieldCheck.safe

    /// What's selected; typing replaces it and leaves nothing selected.
    var selection: String?

    /// The focused box as dictation reads it.
    var box: DictationTarget?

    /// Runs when the brain is asked, to change the screen meanwhile.
    var whileRewriting: (() -> Void)?
    var brainPlatform: BrainPlatform { .mac }

    func foregroundWindow() -> WindowInfo? { foreground }

    func openOrActivate(_ app: AppEntry, newWindow: Bool) async throws -> DesktopResult { .fail("nope") }

    func prepareTextTarget(_ window: WindowInfo, profile: AppEntry?) async throws -> TextTargetResult {
        TextTargetResult(success: true, message: "", focusIsEditable: true)
    }

    func focusSearchBox(_ window: WindowInfo) async throws -> TextTargetResult {
        TextTargetResult(success: true, message: "")
    }

    func checkFocusedField() -> AssistantFieldCheck { field }

    func focusedTextEndsWithNonWhitespace() -> Bool? { false }

    func selectedText() -> String? { selection }

    func dictationTarget() -> DictationTarget? { box }

    func typeText(_ text: String) throws {
        actions.append("type:\(text)")
        selection = nil
    }

    func typeText(_ text: String, newLineKeys: String) throws {
        actions.append("lines(\(newLineKeys)):\(text)")
        selection = nil
    }

    func pressKeys(_ chord: String) throws { actions.append("keys:\(chord)") }

    func backspace(_ count: Int) throws { actions.append("backspace:\(count)") }
}

/// The AI brain, answering rewrites with `reply`, or never (until cancelled).
private final class RewritingBrain: BrainModel, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [(String, String)] = []
    var availability = BrainAvailability.ready
    var reply = ""
    var hangs = false
    var failure: Error?
    var before: (() -> Void)?
    private(set) var planned = 0

    var rewrites: [(text: String, instruction: String)] {
        lock.withLock { asked.map { (text: $0.0, instruction: $0.1) } }
    }

    func complete(_ messages: [ChatTurn]) async throws -> String {
        lock.withLock { planned += 1 }
        return "{\"steps\":[],\"say\":\"\"}"
    }

    func rewrite(_ text: String, as instruction: String) async throws -> String {
        lock.withLock { asked.append((text, instruction)) }
        before?()
        if hangs {
            try await Task.sleep(nanoseconds: 3_600_000_000_000)
        }

        if let failure {
            throw failure
        }

        return reply
    }
}

/// Rewriting the selected text by voice: "Hey Jarvis, make this more formal", or the instruction said with the
/// dictation key while text is selected (`RewriteGrammar`, `InteractionController.rewrite`).
final class RewriteTests: XCTestCase {
    private static let textEdit = windowRef(300, 3, "com.apple.TextEdit", "Untitled")
    private static let terminal = windowRef(301, 4, "com.apple.Terminal", "zsh")
    private static let apps = AppCatalog([
        AppEntry(name: "TextEdit", launch: "com.apple.TextEdit", processNames: ["com.apple.TextEdit"]),
    ])

    private var desktop: SelectionDesktop!
    private var brain: RewritingBrain!
    private var statuses: StatusLog!
    private var controller: InteractionController!

    override func setUp() {
        desktop = SelectionDesktop()
        desktop.foreground = Self.textEdit
        desktop.selection = "the meeting got moved to monday, sorry"
        brain = RewritingBrain()
        brain.reply = "\u{201C}The meeting has been moved to Monday. Apologies for the change.\u{201D}"
        statuses = StatusLog()
        controller = InteractionController(
            desktop, Self.apps, CommandParser(keys: .mac),
            options: ControllerOptions(wakeWordEnabled: false, brainPlanLimit: 2))
        controller.brain = brain
        controller.onStatus = statuses.add
        controller.setListening(true)
    }

    // MARK: What asks for a rewrite

    func testInstructionsAboutTheTextAreRewritesAndOtherSpeechIsNot() {
        let instructions = [
            ("Make this more formal.", "make this more formal"),
            ("Please make it shorter", "make it shorter"),
            ("make this sound friendlier", "make this sound friendlier"),
            ("Make it a bullet list.", "make it a bullet list"),
            ("Fix the grammar.", "fix the grammar"),
            ("fix the spelling in this", "fix the spelling in this"),
            ("Rewrite this as an email to my manager.", "rewrite this as an email to my manager"),
            ("rephrase it", "rephrase it"),
            ("Translate this into Hindi.", "translate this into hindi"),
            ("translate to French", "translate to french"),
            ("Summarize this paragraph.", "summarize this paragraph"),
            ("Turn this into a numbered list.", "turn this into a numbered list"),
            ("Clean this up.", "clean this up"),
            ("Tone it down a bit.", "tone it down a bit"),
            ("Can you say it more politely?", "say it more politely"),
            ("Write this more simply.", "write this more simply"),
            ("Fix the grammar and spelling.", "fix the grammar and spelling"),
            ("Fix the spelling mistakes.", "fix the spelling mistakes"),
            ("Correct the grammar errors.", "correct the grammar errors"),
            ("Fix the spelling and grammar in this.", "fix the spelling and grammar in this"),
            ("Fix the grammar, spelling and punctuation.", "fix the grammar spelling and punctuation"),
            ("Fix the grammar and make it more formal.", "fix the grammar and make it more formal"),
            ("Write this in a more formal tone.", "write this in a more formal tone"),
            ("Say it in simpler words.", "say it in simpler words"),
            ("Write it as a list.", "write it as a list"),
            ("Change this to a friendlier tone.", "change this to a friendlier tone"),
            ("Make this more formal so I can send it to my boss.", "make this more formal so i can send it to my boss"),
            ("Make it a bit shorter.", "make it a bit shorter"),
            ("Make this slightly more formal.", "make this slightly more formal"),
            ("Say it a little more politely.", "say it a little more politely"),
        ]
        for (said, instruction) in instructions {
            XCTAssertEqual(RewriteGrammar.instruction(said), instruction, said)
        }

        for said in [
            "Make this happen by Friday.", "make it work", "Let's fix the bug in the parser tomorrow.",
            "I'll rewrite the whole thing next week and send it to you", "Say it again.", "Translate",
            "Thanks for the update on this.", "Make sure the meeting is moved to Monday.", "turn left at the bank",
            "make it over", "", "Put it in the fridge.", "Make that two.", "Fix it.",
            "Check the spelling of the names in the list.", "Make it clear to the team that the deadline is Friday.",
            "Change this to that.",
        ] {
            XCTAssertNil(RewriteGrammar.instruction(said), said)
        }
    }

    /// After "Hey Jarvis" the instruction is a command; other phrases stay what they were.
    func testTheParserTakesAnInstructionAsARewriteCommand() {
        let parser = CommandParser(keys: .mac)
        let parsed = parser.parse("Hey Jarvis, make this more formal.", .standby)
        XCTAssertEqual(parsed.commands, [VoiceCommand(.rewrite, "make this more formal")])
        let typing = parser.parse("Hey Jarvis, fix the grammar.", .dictation)
        XCTAssertEqual(typing.commands, [VoiceCommand(.rewrite, "fix the grammar")])
        XCTAssertTrue(typing.leavesTyping)
        XCTAssertNotEqual(parser.parse("Hey Jarvis, make this happen.", .standby).commands.first?.kind, .rewrite)
    }

    // MARK: The brain's request and reply

    /// A rewrite asks for free text: no plan grammar, and room for a few paragraphs.
    func testARewriteAsksTheServerForFreeText() throws {
        let client = LlamaServerClient(
            address: try XCTUnwrap(URL(string: "http://127.0.0.1:8080/")), key: "k", http: NoHTTP())
        let rewrite = String(
            decoding: client.chatRequest(
                RewritePrompt.messages("hi", "make this more formal"), grammar: nil,
                maxTokens: LlamaServerClient.rewriteMaxTokens).body ?? Data(),
            as: UTF8.self)
        XCTAssertFalse(rewrite.contains("\"grammar\""))
        XCTAssertTrue(rewrite.contains("\"max_tokens\":\(LlamaServerClient.rewriteMaxTokens)"))
        XCTAssertTrue(rewrite.contains("Instruction: make this more formal\\n\\nText:\\nhi"))
        let plan = String(decoding: client.chatRequest(BrainPrompt.messages("s", "r")).body ?? Data(), as: UTF8.self)
        XCTAssertTrue(plan.contains("\"grammar\""))
        XCTAssertTrue(plan.contains("\"max_tokens\":\(LlamaServerClient.maxTokens)"))
    }

    /// Why the model stopped: "length" when it was cut off, which a rewrite never types. A reason that isn't a
    /// string is no reason, never an unreadable reply.
    func testTheReplySaysWhyTheModelStopped() throws {
        func reason(_ choice: String) throws -> String? {
            try LlamaServerClient.readReply(status: 200, body: Data("{\"choices\":[\(choice)]}".utf8)).finishReason
        }

        XCTAssertEqual(try reason(#"{"message":{"content":"x"},"finish_reason":"length"}"#), "length")
        XCTAssertEqual(try reason(#"{"message":{"content":"x"},"finish_reason":"stop"}"#), "stop")
        XCTAssertNil(try reason(#"{"message":{"content":"x"}}"#))
        XCTAssertNil(try reason(#"{"message":{"content":"x"},"finish_reason":7}"#))
    }

    func testTheRewriteIsTakenWithoutWhatModelsPutAroundIt() {
        func rewritten(_ reply: String, _ original: String = "hello") -> String {
            RewritePrompt.rewritten(reply, original: original)
        }

        XCTAssertEqual(rewritten("  \"Hello there.\"\n"), "Hello there.")
        XCTAssertEqual(rewritten("\u{201C}Hello.\u{201D}"), "Hello.")
        XCTAssertEqual(rewritten("Here is the rewritten text:\nDear Tim,\nThanks."), "Dear Tim,\nThanks.")
        XCTAssertEqual(rewritten("<think>\n\n</think>\n\nShorter."), "Shorter.")
        XCTAssertEqual(rewritten("\"Yes,\" she said, \"go.\""), "\"Yes,\" she said, \"go.\"")
        XCTAssertEqual(rewritten("- Book the venue  \n- Send the invites  "), "- Book the venue\n- Send the invites")

        // What the selection has itself stays.
        XCTAssertEqual(rewritten("\"Ship it on Friday.\"", "\"ship it friday\""), "\"Ship it on Friday.\"")
        XCTAssertEqual(
            rewritten("Here's the plan for Monday:\n- Ship it.", "Here's the plan for monday:\n- ship it"),
            "Here's the plan for Monday:\n- Ship it.")
    }

    // MARK: Rewriting

    /// "Make this more formal": the brain gets the selection and the instruction, and its rewrite is typed over the
    /// selection, without the quotes it added.
    func testTheSelectionIsRewrittenAndTypedOverIt() async throws {
        try await controller.handleTranscript("Make this more formal.", 0.9)
        XCTAssertEqual(brain.rewrites.map(\.text), ["the meeting got moved to monday, sorry"])
        XCTAssertEqual(brain.rewrites.map(\.instruction), ["make this more formal"])
        XCTAssertEqual(
            desktop.actions.last, "lines(Shift+Enter):The meeting has been moved to Monday. Apologies for the change.")
        XCTAssertEqual(statuses.last?.message, "Rewritten. ⌘Z undoes it.")
        XCTAssertFalse(controller.isBrainRunning)
    }

    /// Nothing selected, the brain off, a password box, a terminal, or too much text: nothing is asked or typed, and
    /// it says why.
    func testItSaysWhyItCantRewrite() async throws {
        desktop.selection = "teh text"
        brain.availability = .off
        try await controller.handleTranscript("Fix the grammar.", 0.9)
        XCTAssertEqual(
            statuses.last?.message, "Rewriting needs the AI brain: switch it on in Settings (a one-time download).")

        brain.availability = .ready
        desktop.field = .password
        try await controller.handleTranscript("Fix the grammar.", 0.9)
        XCTAssertEqual(statuses.last?.message, "That's a password field — I won't type there.")

        desktop.field = .safe
        desktop.foreground = Self.terminal
        try await controller.handleTranscript("Fix the grammar.", 0.9)
        XCTAssertEqual(statuses.last?.message, "I don't rewrite text in a terminal or command window.")

        desktop.foreground = Self.textEdit
        desktop.selection = String(repeating: "word ", count: 1000)
        try await controller.handleTranscript("Fix the grammar.", 0.9)
        XCTAssertEqual(statuses.last?.message, "That's too much to rewrite at once. Select a paragraph or two.")

        desktop.selection = "A photo \u{FFFC} of the venue"
        try await controller.handleTranscript("Fix the grammar.", 0.9)
        XCTAssertEqual(
            statuses.last?.message, "That selection has a picture or an attachment in it, which a rewrite would lose.")
        XCTAssertTrue(brain.rewrites.isEmpty)

        desktop.selection = "teh text"
        brain.failure = BrainRewriteTooLong()
        try await controller.handleTranscript("Fix the grammar.", 0.9)
        XCTAssertEqual(statuses.last?.message, "That's too long to rewrite at once. Select less text.")
        XCTAssertEqual(desktop.actions, [])
    }

    /// The white space at the selection's ends (a triple-clicked paragraph's line break) stays where it was, and only
    /// the text between is rewritten. In a box that takes no line breaks, the rewrite's become spaces.
    func testTheSelectionKeepsItsEndsAndOneLineBoxesGetNoLineBreaks() async throws {
        desktop.selection = "  hey whats up\n"
        brain.reply = "Hello, how are you?"
        try await controller.handleTranscript("Make this more formal.", 0.9)
        XCTAssertEqual(brain.rewrites.last?.text, "hey whats up")
        XCTAssertEqual(desktop.actions.last, "lines(Shift+Enter):  Hello, how are you?\n")

        desktop.box = DictationTarget(multiLine: false)
        desktop.selection = "book venue, send invites"
        brain.reply = "- Book the venue\n- Send the invites"
        try await controller.handleTranscript("Turn this into a bullet list.", 0.9)
        XCTAssertEqual(desktop.actions.last, "lines(Shift+Enter):- Book the venue - Send the invites")
    }

    /// Only speech addressed to Jarvis rewrites, as only it is planned; with nothing selected, an addressed request
    /// goes to the AI brain as any other ("make it bigger").
    func testOnlyAddressedSpeechRewritesAndNothingSelectedGoesToTheBrain() async throws {
        let awake = InteractionController(
            desktop, Self.apps, CommandParser(keys: .mac),
            options: ControllerOptions(wakeWordEnabled: true, brainPlanLimit: 2))
        awake.brain = brain
        awake.onStatus = statuses.add
        awake.setListening(true)
        try await awake.handleTranscript("Hey Jarvis, make this more formal.", 0.9)
        XCTAssertEqual(brain.rewrites.count, 1)

        desktop.selection = "the meeting got moved to monday, sorry"
        try await awake.handleTranscript("Make it shorter.", 0.9)
        XCTAssertEqual(brain.rewrites.count, 1, "said to someone else, after a command")
        XCTAssertEqual(statuses.last?.message, "Say “Hey Jarvis” first, then what to do with the selected text.")

        desktop.selection = nil
        try await awake.handleTranscript("Hey Jarvis, make it bigger.", 0.9)
        XCTAssertEqual(brain.planned, 1)
        XCTAssertEqual(brain.rewrites.count, 1)
    }

    /// The selection changed while the brain worked, or the brain didn't answer in time: nothing is replaced.
    func testNothingIsReplacedWhenTheSelectionChangedOrTheBrainTookTooLong() async throws {
        brain.before = { [desktop] in desktop?.selection = "something else" }
        try await controller.handleTranscript("Make it shorter.", 0.9)
        XCTAssertEqual(statuses.last?.message, "The selection changed, so I didn't replace it.")

        brain.before = nil
        desktop.selection = "the meeting got moved to monday, sorry"
        brain.hangs = true
        try await controller.handleTranscript("Make it shorter.", 0.9)
        XCTAssertEqual(statuses.last?.message, "The AI brain took too long. Try again, or select less text.")
        XCTAssertEqual(desktop.actions, [])
    }

    /// The dictation key: an instruction with text selected is rewritten (and never typed); without a selection, or
    /// when it isn't an instruction, it's a dictation like any other.
    func testTheDictationKeyRewritesTheSelectionOnlyForAnInstruction() async throws {
        XCTAssertTrue(controller.mayRewrite("Make this more formal."))
        XCTAssertFalse(controller.mayRewrite("Thanks for the update."))
        let rewrote = try await controller.rewriteDictation("Make this more formal.")
        XCTAssertEqual(rewrote, true)
        XCTAssertEqual(
            desktop.actions, ["lines(Shift+Enter):The meeting has been moved to Monday. Apologies for the change."])

        desktop.selection = nil
        let unselected = try await controller.rewriteDictation("Make this more formal.")
        XCTAssertNil(unselected)
        desktop.selection = "hello"
        let dictation = try await controller.rewriteDictation("Thanks for the update.")
        XCTAssertNil(dictation)
        brain.availability = .notInstalled
        XCTAssertFalse(controller.mayRewrite("Make this more formal."))
        XCTAssertEqual(brain.rewrites.count, 1)
    }
}

/// A transport that's never used.
private struct NoHTTP: BrainHTTP {
    func send(_ request: BrainHTTPRequest) async throws -> BrainHTTPResponse {
        throw URLError(.cancelled)
    }
}
