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
