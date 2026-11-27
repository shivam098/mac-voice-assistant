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
    var before: (() -> Void)?

    var rewrites: [(text: String, instruction: String)] {
        lock.withLock { asked.map { (text: $0.0, instruction: $0.1) } }
    }

    func complete(_ messages: [ChatTurn]) async throws -> String { "{\"steps\":[],\"say\":\"\"}" }

    func rewrite(_ text: String, as instruction: String) async throws -> String {
        lock.withLock { asked.append((text, instruction)) }
        before?()
        if hangs {
            try await Task.sleep(nanoseconds: 3_600_000_000_000)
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
            ("Put this in bullet points.", "put this in bullet points"),
        ]
        for (said, instruction) in instructions {
            XCTAssertEqual(RewriteGrammar.instruction(said), instruction, said)
        }

        for said in [
            "Make this happen by Friday.", "make it work", "Let's fix the bug in the parser tomorrow.",
            "I'll rewrite the whole thing next week and send it to you", "Say it again.", "Translate",
            "Thanks for the update on this.", "Make sure the meeting is moved to Monday.", "turn left at the bank",
            "make it over", "",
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

    func testTheRewriteIsTakenWithoutWhatModelsPutAroundIt() {
        XCTAssertEqual(RewritePrompt.rewritten("  \"Hello there.\"\n"), "Hello there.")
        XCTAssertEqual(RewritePrompt.rewritten("\u{201C}Hello.\u{201D}"), "Hello.")
        XCTAssertEqual(RewritePrompt.rewritten("Here is the rewritten text:\nDear Tim,\nThanks."), "Dear Tim,\nThanks.")
        XCTAssertEqual(RewritePrompt.rewritten("<think>\n\n</think>\n\nShorter."), "Shorter.")
        XCTAssertEqual(RewritePrompt.rewritten("\"Yes,\" she said, \"go.\""), "\"Yes,\" she said, \"go.\"")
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
        desktop.selection = nil
        try await controller.handleTranscript("Fix the grammar.", 0.9)
        XCTAssertEqual(statuses.last?.message, "Select the text to rewrite first, then ask again.")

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
        XCTAssertTrue(brain.rewrites.isEmpty)
        XCTAssertEqual(desktop.actions, [])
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
