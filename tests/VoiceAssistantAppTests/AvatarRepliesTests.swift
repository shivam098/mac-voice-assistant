import Foundation
import VoiceAssistantCore
import XCTest

@testable import VoiceAssistantApp

final class AvatarRepliesTests: XCTestCase {
    private struct Down: Error {}

    private func service(
        brain: AvatarReplyService.LocalChat? = nil, session: AvatarReplyService.Ask? = nil,
        once: AvatarReplyService.Ask? = nil
    ) -> AvatarReplyService {
        AvatarReplyService(localChat: brain, session: session, once: once)
    }

    func testChatGoesToTheLocalBrainAndTasksToCopilotCLI() async {
        let replies = service(
            brain: { _ in "Brain says hi." }, session: { _ in "Session did it." }, once: { _ in "Once did it." })

        let chat = await replies.reply(to: "Tell me a fun fact about the Moon", history: [], settings: AvatarSettings())
        XCTAssertEqual(chat.source, .localBrain)
        XCTAssertEqual(chat.text, "Brain says hi.")

        let task = await replies.reply(
            to: "Commit my changes and open a pull request", history: [], settings: AvatarSettings())
        XCTAssertEqual(task.source, .copilotSession)
        XCTAssertEqual(task.text, "Session did it.")
    }

    /// Each source stands in for the other: chat falls back to Copilot CLI, a task to a one-off run and then to the
    /// brain, and with nothing available the reply says what still works.
    func testEachSourceFallsBackWhenTheOtherIsUnavailable() async {
        let noBrain = service(brain: { _ in throw Down() }, session: { _ in "Session reply." })
        let chat = await noBrain.reply(to: "How are you today?", history: [], settings: AvatarSettings())
        XCTAssertEqual(chat.source, .copilotSession)

        let noSession = service(brain: { _ in "Brain." }, session: { _ in throw Down() }, once: { _ in "Once." })
        let task = await noSession.reply(to: "Run the tests in my repo", history: [], settings: AvatarSettings())
        XCTAssertEqual(task.source, .copilotOnce)

        let noCLI = service(brain: { _ in "Brain answer." }, session: { _ in throw Down() }, once: { _ in throw Down() })
        let stood = await noCLI.reply(to: "Run the tests in my repo", history: [], settings: AvatarSettings())
        XCTAssertEqual(stood.source, .localBrain)
        XCTAssertTrue(stood.text.hasSuffix("Brain answer."))

        let nothing = service(brain: { _ in throw Down() }, session: { _ in throw Down() }, once: { _ in throw Down() })
        let none = await nothing.reply(to: "Hello", history: [], settings: AvatarSettings())
        XCTAssertEqual(none.source, .none)
    }

    /// With Copilot CLI turned off in the avatar's settings, a task never reaches it.
    func testCopilotCLIIsNotUsedWhenItIsTurnedOff() async {
        let used = Locked(false)
        let replies = service(brain: { _ in "Brain." }, session: { _ in
            used.value = true
            return "Session."
        })
        var settings = AvatarSettings()
        settings.enableCLIAgentTools = false
        let reply = await replies.reply(to: "Commit my changes", history: [], settings: settings)
        XCTAssertEqual(reply.source, .localBrain)
        XCTAssertFalse(used.value)
    }

    /// The brain is told what Jarvis can do and gets the recent turns; replies lose markdown before they're spoken.
    func testTheBrainGetsTheConversationAndRepliesAreSpeakable() {
        let turns = AvatarReplyService.chatTurns(
            "And tomorrow?", [(role: "user", text: "Remind me at 5"), (role: "assistant", text: "Done.")],
            AvatarSettings())
        XCTAssertEqual(turns.map(\.role), ["system", "user", "assistant", "user"])
        XCTAssertTrue(turns[0].content.contains("never say you opened"), "the chat brain never claims it acted")
        XCTAssertEqual(AvatarReplyService.spoken("**Sure!**\n- Open `Safari`\n- Then search"), "Sure! Open Safari Then search")
    }

    // MARK: ACP session

    func testTheACPSessionIsStartedOnceAndRepliesFromStreamedChunks() async throws {
        let agents = Locked<[FakeACPAgent]>([])
        let session = CopilotACPSession(launch: {
            let agent = FakeACPAgent()
            agents.update { $0.append(agent) }
            return agent
        })

        let first = try await session.prompt("Hello")
        let second = try await session.prompt("Again")
        XCTAssertEqual(first, "Hi there.")
        XCTAssertEqual(second, "Hi there.")
        XCTAssertEqual(agents.value.count, 1)
        XCTAssertEqual(agents.value[0].methods, ["initialize", "session/new", "session/prompt", "session/prompt"])
        session.close()
    }

    /// A tool permission request is declined with the agent's reject option, or, when the session approves tools
    /// (the app's choice), approved with its "allow always" option.
    func testTheACPSessionDeclinesOrApprovesToolPermissions() async throws {
        let declining = FakeACPAgent()
        declining.asksPermission = true
        let strict = CopilotACPSession(launch: { declining })
        _ = try await strict.prompt("Delete my files")
        XCTAssertEqual(declining.permissionAnswer, "reject-once")
        strict.close()

        let approving = FakeACPAgent()
        approving.asksPermission = true
        let trusting = CopilotACPSession(launch: { approving }, approvesTools: true)
        _ = try await trusting.prompt("Open VS Code")
        XCTAssertEqual(approving.permissionAnswer, "allow-always")
        trusting.close()
    }

    /// When Copilot CLI exits, the next prompt starts it again.
    func testTheACPSessionStartsAgainAfterTheAgentExits() async throws {
        let agents = Locked<[FakeACPAgent]>([])
        let session = CopilotACPSession(launch: {
            let agent = FakeACPAgent()
            agents.update { $0.append(agent) }
            return agent
        })

        _ = try await session.prompt("One")
        agents.value[0].exit()
        let reply = try await session.prompt("Two")
        XCTAssertEqual(reply, "Hi there.")
        XCTAssertEqual(agents.value.count, 2)
        session.close()
    }

    /// An agent that stops answering times out instead of holding every later reply; the next prompt starts afresh.
    func testASilentAgentTimesOutAndTheNextPromptStartsAgain() async throws {
        let agents = Locked<[FakeACPAgent]>([])
        let session = CopilotACPSession(launch: {
            let agent = FakeACPAgent()
            agent.silent = agents.value.isEmpty
            agents.update { $0.append(agent) }
            return agent
        }, promptTimeout: 0.3)

        do {
            _ = try await session.prompt("Hello")
            XCTFail("expected a timeout")
        } catch is TimedOut {}

        let reply = try await session.prompt("Again")
        XCTAssertEqual(reply, "Hi there.")
        XCTAssertTrue(agents.value[0].isClosed)
        session.close()
    }

    /// A turn cancelled while Copilot CLI answers stops there: no one-off run for a reply nobody will hear.
    func testACancelledTurnDoesntFallBackToAOneOffRun() async {
        let agent = FakeACPAgent()
        agent.silent = true
        let acp = CopilotACPSession(launch: { agent })
        let ranOnce = Locked(false)
        let replies = AvatarReplyService(localChat: nil, session: { try await acp.prompt($0) }, once: { _ in
            ranOnce.value = true
            return "Once."
        })

        let turn = Task { try await replies.askCopilot("Run the tests") }
        try? await Task.sleep(nanoseconds: 200_000_000)
        turn.cancel()
        let result = await turn.result
        XCTAssertThrowsError(try result.get())
        XCTAssertFalse(ranOnce.value)
        acp.close()
    }

    /// A session Copilot CLI refuses to open (not signed in, say) leaves no process running.
    func testAFailedStartClosesTheAgent() async {
        let agent = FakeACPAgent()
        agent.refusesSession = true
        let session = CopilotACPSession(launch: { agent })
        do {
            _ = try await session.prompt("Hello")
            XCTFail("expected an error")
        } catch {}
        XCTAssertTrue(agent.isClosed)
    }

    /// The real Copilot CLI over ACP (set COPILOT_ACP_LIVE=1 on a Mac where `copilot` is installed and signed in).
    func testTheRealCopilotCLIAnswersOverACP() async throws {
        guard ProcessInfo.processInfo.environment["COPILOT_ACP_LIVE"] == "1" else {
            throw XCTSkip("Set COPILOT_ACP_LIVE=1 to talk to the installed Copilot CLI.")
        }

        let session = CopilotACPSession()
        defer { session.close() }
        for question in ["Say hello in five words.", "Name one planet."] {
            let started = Date()
            let reply = try await session.prompt(question)
            print("ACP live: \(String(format: "%.1f", Date().timeIntervalSince(started)))s :: \(reply.prefix(80))")
            XCTAssertFalse(reply.isEmpty)
        }
    }
}

/// An ACP agent in memory: answers initialize and session/new, and streams "Hi there." for each prompt (asking for a
/// tool permission first when `asksPermission`).
final class FakeACPAgent: ACPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var lineHandler: (@Sendable (Data) -> Void)?
    private var exitHandler: (@Sendable () -> Void)?
    private var seen: [String] = []
    private var permission: String?
    private var pendingPrompt: Int?
    private var closed = false
    var asksPermission = false
    /// Never answers a prompt.
    var silent = false
    /// Answers session/new with an error.
    var refusesSession = false

    var isClosed: Bool { lock.withLock { closed } }

    var onLine: (@Sendable (Data) -> Void)? {
        get { lock.withLock { lineHandler } }
        set { lock.withLock { lineHandler = newValue } }
    }

    var onExit: (@Sendable () -> Void)? {
        get { lock.withLock { exitHandler } }
        set { lock.withLock { exitHandler = newValue } }
    }

    var methods: [String] { lock.withLock { seen } }
    var permissionAnswer: String? { lock.withLock { permission } }

    func send(_ line: Data) {
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if let method = message["method"] as? String {
            let id = message["id"] as? Int
            lock.withLock { seen.append(method) }
            DispatchQueue.global().async { [self] in handle(method, id) }
        } else if message["id"] as? Int == 900 {
            let outcome = (message["result"] as? [String: Any])?["outcome"] as? [String: Any]
            lock.withLock { permission = outcome?["optionId"] as? String }
            if let prompt = lock.withLock({ pendingPrompt }) {
                DispatchQueue.global().async { [self] in finishPrompt(prompt) }
            }
        }
    }

    func close() {
        lock.withLock { closed = true }
    }

    func exit() {
        onExit?()
    }

    private func handle(_ method: String, _ id: Int?) {
        guard let id else { return }
        switch method {
        case "initialize":
            emit(["jsonrpc": "2.0", "id": id, "result": ["protocolVersion": 1]])
        case "session/new":
            if refusesSession {
                emit(["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": "Authentication required"]])
            } else {
                emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": "s1"]])
            }
        case "session/prompt":
            if silent {
                return
            }

            if asksPermission {
                lock.withLock { pendingPrompt = id }
                emit([
                    "jsonrpc": "2.0", "id": 900, "method": "session/request_permission",
                    "params": ["options": [
                        ["optionId": "allow-once", "kind": "allow_once"],
                        ["optionId": "allow-always", "kind": "allow_always"],
                        ["optionId": "reject-once", "kind": "reject_once"],
                    ]],
                ])
            } else {
                finishPrompt(id)
            }
        default:
            break
        }
    }

    private func finishPrompt(_ id: Int) {
        for chunk in ["Hi ", "there."] {
            emit([
                "jsonrpc": "2.0", "method": "session/update",
                "params": ["sessionId": "s1", "update": [
                    "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": chunk],
                ]],
            ])
        }
        emit(["jsonrpc": "2.0", "id": id, "result": ["stopReason": "end_turn"]])
    }

    private func emit(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        onLine?(data)
    }
}
