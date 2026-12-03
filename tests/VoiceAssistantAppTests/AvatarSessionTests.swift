import VoiceAssistantBoard
import VoiceAssistantCore
import XCTest

@testable import VoiceAssistantApp

/// What the live session answers, how polite requests reach Jarvis's own actions, and the status the notch and the
/// menu bar show.
final class AvatarSessionTests: XCTestCase {
    /// The speech model's sound labels and fillers aren't something said to Jarvis; real words, even short ones, are.
    func testSoundLabelsAndFillersAreNotAnswered() {
        XCTAssertNil(AvatarSpeech.meaningful("[BLANK_AUDIO]"))
        XCTAssertNil(AvatarSpeech.meaningful("Uh..."))
        XCTAssertNil(AvatarSpeech.meaningful(" Um. "))
        XCTAssertNil(AvatarSpeech.meaningful("(music) [Music]"))
        XCTAssertEqual(AvatarSpeech.meaningful("Yeah."), "Yeah.")
        XCTAssertEqual(AvatarSpeech.meaningful("[BLANK_AUDIO] Open Notes"), "Open Notes")
    }

    /// "Hey Jarvis" brings back conversation mode; what follows it is the request.
    func testTheWakePhraseIsTakenOffTheRequest() {
        XCTAssertEqual(AvatarSpeech.afterWakePhrase("Hey Jarvis, open Notes."), "open Notes")
        XCTAssertEqual(AvatarSpeech.afterWakePhrase("Hey Jarvis."), "")
        XCTAssertEqual(AvatarSpeech.afterWakePhrase("Jarvis what's the time?"), "what's the time")
        XCTAssertNil(AvatarSpeech.afterWakePhrase("Tell Jarvis I said hi"))
        XCTAssertNil(AvatarSpeech.afterWakePhrase("Jarvisland is a place"))
        XCTAssertEqual(AvatarSpeech.afterWakePhrase("Hey, Jarvis, open Notes."), "open Notes")
        XCTAssertEqual(AvatarSpeech.afterWakePhrase("Okay, Jarvis!"), "")
    }

    /// Politely phrased requests reach Jarvis's own quick actions instead of Copilot CLI.
    func testPoliteRequestsBecomeCommands() {
        XCTAssertEqual(AvatarToolBridge.command(from: "Can you open VS Code for me?"), "open VS Code")
        XCTAssertEqual(AvatarToolBridge.command(from: "Hey Jarvis, could you please launch Safari now."), "launch Safari")
        XCTAssertEqual(AvatarToolBridge.command(from: "I want you to remind me to call mom"), "remind me to call mom")
        XCTAssertEqual(AvatarToolBridge.command(from: "Hey, Jarvis, can you open Notes, please?"), "open Notes")
        XCTAssertEqual(AvatarToolBridge.command(from: "What's the weather?"), "What's the weather")
    }

    func testAPoliteOpenRequestOpensTheApp() async throws {
        let desktop = FakeDesktop()
        let code = AppEntry(name: "Visual Studio Code", aliases: ["vs code"], launch: "com.microsoft.VSCode")
        let bridge = AvatarToolBridge(desktop: desktop, apps: [code], board: nil, cliRunner: { _ in "CLI" })
        let reply = await bridge.tryHandleDirectLocalIntent("Can you open VS Code for me?", enableMac: true)
        XCTAssertNotNil(reply)
        XCTAssertEqual(desktop.opened, ["Visual Studio Code"])
    }

    /// "Open the Edge browser" and "open the App Store" open the app, as Jarvis's own commands take app names; an app
    /// that isn't there is reported as a failed action, not handed to the chat brain to pretend.
    func testAppNamesWithArticlesAndAppWordsOpenAndMissingAppsFail() async {
        let desktop = FakeDesktop()
        let edge = AppEntry(name: "Microsoft Edge", aliases: ["edge"], launch: "com.microsoft.edgemac")
        let store = AppEntry(name: "App Store", aliases: [], launch: "com.apple.AppStore")
        let bridge = AvatarToolBridge(desktop: desktop, apps: [edge, store], board: nil, cliRunner: { _ in "CLI" })

        let browser = await bridge.handleDirectLocalIntent("Open the Edge browser.", enableMac: true)
        let appStore = await bridge.handleDirectLocalIntent("Can you open the App Store?", enableMac: true)
        XCTAssertEqual(desktop.opened, ["Microsoft Edge", "App Store"])
        guard case .handled = browser, case .handled = appStore else {
            return XCTFail("both should open: \(String(describing: browser)), \(String(describing: appStore))")
        }

        let missing = await bridge.handleDirectLocalIntent("Open Zzyzx Studio", enableMac: true)
        guard case .failed = missing else { return XCTFail("a missing app is a failed action: \(String(describing: missing))") }
        let chat = await bridge.handleDirectLocalIntent("Tell me a joke", enableMac: true)
        XCTAssertNil(chat)
        let language = await bridge.handleDirectLocalIntent("Switch to Spanish", enableMac: true)
        XCTAssertNil(language, "“switch to …” that isn't an app is conversation, not a failed action")
    }

    /// Right after a reminder, "no, 6 pm" moves it and "undo that" takes it back: the board calls voice commands make.
    func testAReminderJustSetCanBeCorrectedOrUndone() async throws {
        let board = try BoardStore(path: nil)
        let bridge = AvatarToolBridge(desktop: FakeDesktop(), apps: [], board: board, cliRunner: { _ in "CLI" })
        let set = await bridge.handleDirectLocalIntent("Remind me to call mom tomorrow at 5 pm", enableMac: true)
        guard case .handled(let reply) = set else { return XCTFail("\(String(describing: set))") }
        XCTAssertTrue(reply.hasPrefix("Reminder set for "), reply)

        let moved = await bridge.handleDirectLocalIntent("No, 6 pm.", enableMac: true)
        guard case .handled(let movedReply) = moved else { return XCTFail("\(String(describing: moved))") }
        XCTAssertTrue(movedReply.hasPrefix("Reminder moved to "), movedReply)
        let due = try XCTUnwrap(board.items.first?.due)
        XCTAssertEqual(Calendar.current.component(.hour, from: due), 18)

        let undone = await bridge.handleDirectLocalIntent("Undo that", enableMac: true)
        XCTAssertEqual(undone, .handled("Removed “Call mom” from your board."))
        XCTAssertEqual(board.items, [])
        let again = await bridge.handleDirectLocalIntent("Undo that", enableMac: true)
        XCTAssertNil(again, "nothing left to undo: not a quick action")
    }

    /// At 8 pm, "make it this evening" (6 pm) has passed: Today with no time; "today at 9 am" is refused.
    func testTheAvatarsCorrectionToATimeThatHasPassed() async throws {
        let evening = try XCTUnwrap(Calendar.current.date(bySettingHour: 20, minute: 0, second: 0, of: Date()))
        let board = try BoardStore(path: nil, clock: { evening })
        let bridge = AvatarToolBridge(
            desktop: FakeDesktop(), apps: [], board: board, clock: { evening }, cliRunner: { _ in "CLI" })
        _ = await bridge.handleDirectLocalIntent("Remind me to call mom tomorrow at 5 pm", enableMac: true)
        let moved = await bridge.handleDirectLocalIntent("No, make it this evening", enableMac: true)
        XCTAssertEqual(moved, .handled("Moved to Today with no time (6:00 PM has passed): “Call mom”."))
        XCTAssertNil(board.items.first?.due)
        XCTAssertEqual(board.entries.first?.extras.stage, .today)

        _ = await bridge.handleDirectLocalIntent("Remind me to pay rent tomorrow at 5 pm", enableMac: true)
        let refused = await bridge.handleDirectLocalIntent("Change it to today at 9 am", enableMac: true)
        guard case .handled(let reply) = refused else { return XCTFail("\(String(describing: refused))") }
        XCTAssertTrue(reply.contains("That time has passed"), reply)
        let rent = try XCTUnwrap(board.items.first { $0.text == "Pay rent" }?.due)
        XCTAssertEqual(Calendar.current.component(.hour, from: rent), 17)
        XCTAssertGreaterThan(rent, evening)
    }

    /// Only the bridge's own capture from the request just before can be undone or corrected: not after something else
    /// was asked, and never a note from Quick Entry or dictation.
    func testOnlyItsOwnLastCaptureCanBeUndone() async throws {
        let board = try BoardStore(path: nil)
        let bridge = AvatarToolBridge(desktop: FakeDesktop(), apps: [], board: board, cliRunner: { _ in "CLI" })
        _ = await bridge.handleDirectLocalIntent("Remind me to call mom tomorrow at 5 pm", enableMac: true)
        _ = await bridge.handleDirectLocalIntent("Open Spotify", enableMac: true)
        let cancel = await bridge.handleDirectLocalIntent("Cancel that", enableMac: true)
        XCTAssertNil(cancel)
        let moved = await bridge.handleDirectLocalIntent("No, 6 pm", enableMac: true)
        XCTAssertNil(moved)
        XCTAssertEqual(board.items.map(\.text), ["Call mom"])
        XCTAssertEqual(Calendar.current.component(.hour, from: try XCTUnwrap(board.items.first?.due)), 17)

        try board.capture(.ideas, "From Quick Entry", due: nil, as: BoardCapture(source: .quickEntry))
        let undo = await bridge.handleDirectLocalIntent("Undo that", enableMac: true)
        XCTAssertNil(undo)
        let tool = await bridge.execute(name: "manage_idea_board", arguments: ["action": "undo_last"])
        XCTAssertTrue(tool.hasPrefix("Tool error:"), tool)
        XCTAssertEqual(board.items.count, 2)
    }

    /// A turn waits for VibeVoice only while it's starting; an install (minutes) or a failed start uses the macOS
    /// voice.
    func testOnlyAStartingVoiceIsWaitedFor() {
        XCTAssertTrue(LocalVibeVoiceBackend.isWarmingUp(.starting))
        XCTAssertTrue(LocalVibeVoiceBackend.isWarmingUp(.stopped))
        XCTAssertFalse(LocalVibeVoiceBackend.isWarmingUp(.installing("Setting up")))
        XCTAssertFalse(LocalVibeVoiceBackend.isWarmingUp(.fallbackSystemVoice("not installed")))
        XCTAssertFalse(LocalVibeVoiceBackend.isWarmingUp(.ready(port: 1, device: "MPS")))
    }

    /// What sounds like something to do is planned as an action; questions and chat aren't.
    func testActionsAreToldFromConversation() {
        XCTAssertTrue(AvatarSpeech.looksLikeAction("minimize the App Store"))
        XCTAssertTrue(AvatarSpeech.looksLikeAction("Go to Downloads"))
        XCTAssertFalse(AvatarSpeech.looksLikeAction("What's a good name for a cat?"))
        XCTAssertFalse(AvatarSpeech.looksLikeAction("I'm feeling tired today"))
    }

    /// The status follows the session: speaking while audio plays, thinking with who answers, the running action,
    /// and listening or waiting for "Hey Jarvis" by conversation mode.
    @MainActor
    func testTheSessionStatusFollowsWhatTheSessionDoes() {
        let turns = [
            AvatarTranscriptTurn(role: .user, text: "Open VS Code"),
            AvatarTranscriptTurn(role: .assistant, text: "Opening VS Code now."),
        ]
        func status(
            _ state: AvatarTurnState, playing: Bool = false, conversation: Bool = true, starting: Bool = false
        ) -> AvatarSessionStatus {
            AvatarModel.sessionStatus(
                starting: starting, turnState: state, playing: playing, conversationActive: conversation, turns: turns,
                runningAction: "Opening Visual Studio Code", source: "Local brain", error: nil, micLevel: 0.4,
                voiceLevel: 0.7)
        }

        XCTAssertEqual(status(.idle, starting: true).phase, .starting)
        XCTAssertEqual(status(.thinking).phase, .thinking)
        XCTAssertEqual(status(.thinking).source, "Local brain")
        XCTAssertEqual(status(.thinking).detail, "Open VS Code", "an assistant reply after it isn't the request")
        XCTAssertEqual(status(.acting).detail, "Opening Visual Studio Code")
        XCTAssertEqual(status(.idle, playing: true).phase, .speaking)
        XCTAssertEqual(status(.idle, playing: true).detail, "Opening VS Code now.")
        XCTAssertEqual(status(.idle, playing: true).level, 0.7)
        XCTAssertEqual(status(.listening).phase, .listening)
        XCTAssertEqual(status(.listening).level, 0.4)
        XCTAssertEqual(status(.idle, conversation: false).phase, .waitingForWake)
    }
}
