import Foundation
import VoiceAssistantCore

// MARK: - Routing

/// Which source answers a spoken turn: coding, terminal and file work goes to Copilot CLI; everyday conversation to the
/// local AI brain, which answers in about a second instead of several.
public enum AvatarReplyRouter {
    private static let taskWords: [String] = [
        "code", "coding", "repo", "repository", "git", "github", "commit", "branch", "pull request", "merge",
        "build", "compile", "test", "tests", "terminal", "command line", "shell", "script", "file", "files",
        "folder", "directory", "debug", "bug", "error", "stack trace", "deploy", "refactor", "function", "swift",
        "python", "javascript", "typescript", "npm", "copilot", "cli", "install", "package", "readme",
    ]

    /// True when `text` asks for work Copilot CLI does (whole words or phrases, case aside).
    public static func wantsCopilotCLI(_ text: String) -> Bool {
        let words = " " + text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ") + " "
        return taskWords.contains { words.contains(" \($0) ") }
    }
}

// MARK: - Reply service

/// Answers the local avatar's turns, with fallbacks: Copilot CLI through one session kept open (`CopilotACPSession`),
/// then a one-off `copilot -p`; everyday chat through the local AI brain. When the chosen source isn't available the
/// other is tried, and when neither is, a short reply says what does work.
public final class AvatarReplyService: @unchecked Sendable {
    public enum Source: String, Sendable {
        case localBrain = "local"
        case copilotSession = "copilot-session"
        case copilotOnce = "copilot-once"
        case none = "fallback"
    }

    /// The local AI brain's free-text reply to a conversation; nil when there's no brain.
    public typealias LocalChat = @Sendable ([ChatTurn]) async throws -> String
    /// One prompt to Copilot CLI.
    public typealias Ask = @Sendable (String) async throws -> String

    private let localChat: LocalChat?
    private let session: Ask?
    private let once: Ask?
    private let prewarmSession: (@Sendable () -> Void)?
    private let prewarmBrain: (@Sendable () -> Void)?
    private let closeSession: (@Sendable () -> Void)?

    public init(
        localChat: LocalChat?, session: Ask?, once: Ask?,
        prewarmSession: (@Sendable () -> Void)? = nil, prewarmBrain: (@Sendable () -> Void)? = nil,
        closeSession: (@Sendable () -> Void)? = nil
    ) {
        self.localChat = localChat
        self.session = session
        self.once = once
        self.prewarmSession = prewarmSession
        self.prewarmBrain = prewarmBrain
        self.closeSession = closeSession
    }

    /// The app's service: the brain's `converse`, a `CopilotACPSession` and the one-off runner.
    public static func standard(brain: BrainModel?, once: @escaping Ask) -> AvatarReplyService {
        // The owner chose to let Copilot CLI act (open apps, run commands, edit files) without asking.
        let acp = CopilotACPSession(approvesTools: true)
        return AvatarReplyService(
            localChat: brain.map { brain -> LocalChat in
                { @Sendable turns in try await brain.converse(turns, maxTokens: 200) }
            },
            session: { prompt in try await acp.prompt(prompt) },
            once: once,
            prewarmSession: { acp.prewarm() },
            prewarmBrain: brain.map { brain -> @Sendable () -> Void in { @Sendable in brain.prepare() } },
            closeSession: { acp.close() })
    }

    /// A live session started: the brain starts loading and, with Copilot CLI allowed, its session opens, both in the
    /// background, so the first reply waits less.
    public func prewarm(enableCLI: Bool) {
        prewarmBrain?()
        if enableCLI {
            prewarmSession?()
        }
    }

    public func close() {
        closeSession?()
    }

    /// Copilot CLI through the open session, else a one-off run (the avatar's `ask_copilot_cli` tool uses this too).
    public func askCopilot(_ prompt: String) async throws -> (String, Source) {
        var lastError: Error?
        if let session {
            do {
                return (try await session(prompt), .copilotSession)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                Log.warn("avatar: Copilot CLI session failed (\(Log.kind(of: error))); trying a one-off run")
            }
        }

        try Task.checkCancellation()
        if let once {
            return (try await once(prompt), .copilotOnce)
        }

        throw lastError ?? AvatarReplyUnavailable()
    }

    /// The reply to `userText`, and where it came from.
    public func reply(
        to userText: String, history: [(role: String, text: String)], settings: AvatarSettings
    ) async -> (text: String, source: Source) {
        let wantsCLI = AvatarReplyRouter.wantsCopilotCLI(userText)
        let cliAllowed = settings.enableCLIAgentTools
        let turns = Self.chatTurns(userText, history, settings)

        func viaBrain() async -> String? {
            guard let localChat else { return nil }
            do {
                let text = Self.spoken(try await localChat(turns))
                return text.isEmpty ? nil : text
            } catch {
                Log.warn("avatar: local brain reply failed (\(Log.kind(of: error)))")
                return nil
            }
        }

        func viaCopilot() async -> (String, Source)? {
            guard cliAllowed else { return nil }
            do {
                let (text, source) = try await askCopilot(Self.cliPrompt(userText, history, settings))
                let spoken = Self.spoken(text)
                return spoken.isEmpty ? nil : (spoken, source)
            } catch {
                Log.warn("avatar: Copilot CLI reply failed (\(Log.kind(of: error)))")
                return nil
            }
        }

        if wantsCLI && cliAllowed {
            if let answer = await viaCopilot() {
                return answer
            }

            if !Task.isCancelled, let text = await viaBrain() {
                return ("Copilot CLI isn't available right now, so here's what I can say. " + text, .localBrain)
            }
        } else {
            if let text = await viaBrain() {
                return (text, .localBrain)
            }

            if !Task.isCancelled, let answer = await viaCopilot() {
                return answer
            }
        }

        let hint = cliAllowed
            ? "Neither the AI brain nor Copilot CLI is available right now."
            : "The AI brain isn't available right now."
        return (
            "I heard you say “\(userText)”. \(hint) I can still open apps, set reminders and add ideas to your board.",
            .none)
    }

    /// The conversation for the local brain: what Jarvis is and can do (so it doesn't promise anything else), the
    /// recent turns, then this one.
    static func chatTurns(
        _ userText: String, _ history: [(role: String, text: String)], _ settings: AvatarSettings
    ) -> [ChatTurn] {
        let system = """
            \(settings.personaInstructions)
            You are speaking out loud through a voice avatar on the user's Mac. Reply in plain spoken English: one to \
            three short, warm sentences, no lists, no markdown, no emoji. You only talk: Jarvis has already done \
            anything on the Mac it could before you're asked, so never say you opened, closed, moved or did \
            something; if the user wants something done, say you couldn't do it. You can't check the weather or \
            search the web live; say so when asked.
            """
        var turns = [ChatTurn(role: "system", content: system)]
        for turn in history.suffix(6) {
            turns.append(ChatTurn(role: turn.role == "assistant" ? "assistant" : "user", content: turn.text))
        }

        turns.append(ChatTurn(role: "user", content: userText))
        return turns
    }

    /// The prompt for Copilot CLI: the persona, the recent turns, then this one.
    static func cliPrompt(
        _ userText: String, _ history: [(role: String, text: String)], _ settings: AvatarSettings
    ) -> String {
        let recent = history.suffix(6).map { "\($0.role.capitalized): \($0.text)" }.joined(separator: "\n")
        return """
            \(settings.personaInstructions)
            Reply in plain spoken English (no markdown bullets or code fences, 1-3 warm natural sentences).
            \(recent.isEmpty ? "" : "Recent conversation:\n\(recent)\n")
            User: \(userText)
            """
    }

    /// Text fit to be spoken: markdown marks dropped, whitespace closed up, and at most 900 characters.
    static func spoken(_ text: String) -> String {
        var cleaned = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        cleaned = cleaned.split(separator: "\n").map { line in
            var line = line.trimmingCharacters(in: .whitespaces)
            while let first = line.first, first == "#" || first == "-" || first == "*" || first == "•" {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            return line
        }.filter { !$0.isEmpty }.joined(separator: " ")
        return cleaned.count > 900 ? String(cleaned.prefix(900)) + "…" : cleaned
    }
}

public struct AvatarReplyUnavailable: Error {}

// MARK: - Copilot CLI over the Agent Client Protocol

/// The line-based pipe to an ACP agent: JSON-RPC messages, one per line. `ProcessACPTransport` runs `copilot --acp`.
public protocol ACPTransport: AnyObject, Sendable {
    /// Called with each line the agent writes, on a background queue.
    var onLine: (@Sendable (Data) -> Void)? { get set }
    /// Called once when the agent exits.
    var onExit: (@Sendable () -> Void)? { get set }
    func send(_ line: Data)
    func close()
}

/// One Copilot CLI session kept open over ACP (`copilot --acp`): a prompt reuses the started process and session, so
/// a reply takes a couple of seconds instead of a new process's start-up. Prompts run one at a time. Copilot CLI's
/// requests to run tools are approved with `approvesTools` (as `copilot -p --allow-all`), else declined. A dead or
/// failed session is started again on the next prompt.
public final class CopilotACPSession: @unchecked Sendable {
    public typealias Launch = @Sendable () throws -> ACPTransport

    struct ACPError: Error, CustomStringConvertible {
        let description: String
    }

    private let launch: Launch
    private let promptTimeout: TimeInterval
    private let approvesTools: Bool
    private let lock = NSLock()
    private var transport: ACPTransport?
    private var sessionId: String?
    private var starting: Task<String, Error>?
    private var nextId = 0
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    /// Requests cancelled before their continuation was stored.
    private var cancelledIds: Set<Int> = []
    private var replyChunks: [String] = []
    private let gate = AsyncGate()

    public init(launch: Launch? = nil, promptTimeout: TimeInterval = 60, approvesTools: Bool = false) {
        self.launch = launch ?? { try ProcessACPTransport.copilot() }
        self.promptTimeout = promptTimeout
        self.approvesTools = approvesTools
    }

    deinit {
        lock.withLock { transport }?.close()
    }

    /// Starts the process and session in the background.
    public func prewarm() {
        Task.detached(priority: .utility) { [self] in
            _ = try? await ensureSession()
        }
    }

    /// Copilot CLI's reply to `text`. A prompt that times out or is cancelled ends the session (so nothing it still
    /// streams can leak into the next reply); the next prompt starts a new one.
    public func prompt(_ text: String) async throws -> String {
        try await gate.run { [self] in
            try Task.checkCancellation()
            let session = try await ensureSession()
            try Task.checkCancellation()
            lock.withLock { replyChunks = [] }
            let params = Self.json(["sessionId": session, "prompt": [["type": "text", "text": text]]])
            let result: Data
            do {
                result = try await withTimeout(promptTimeout) { [self] in
                    try await request("session/prompt", params)
                }
            } catch {
                notify("session/cancel", Self.json(["sessionId": session]))
                close()
                if error is TimedOut {
                    Log.warn("avatar: Copilot CLI prompt timed out; the session starts again next time")
                    prewarm()
                }

                throw error
            }

            let stop = (try? JSONSerialization.jsonObject(with: result) as? [String: Any])?["stopReason"] as? String
            if Task.isCancelled || stop == "cancelled" {
                close()
                throw CancellationError()
            }

            let reply = lock.withLock { replyChunks.joined() }.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reply.isEmpty else { throw ACPError(description: "Copilot CLI gave no reply.") }
            return reply
        }
    }

    /// Ends the process.
    public func close() {
        let (old, waiting) = lock.withLock { () -> (ACPTransport?, [CheckedContinuation<Data, Error>]) in
            let old = transport
            transport = nil
            sessionId = nil
            starting?.cancel()
            starting = nil
            let waiting = Array(pending.values)
            pending = [:]
            cancelledIds = []
            return (old, waiting)
        }
        waiting.forEach { $0.resume(throwing: ACPError(description: "Copilot CLI session closed.")) }
        old?.close()
    }

    private func ensureSession() async throws -> String {
        let task: Task<String, Error> = lock.withLock {
            if let sessionId, transport != nil {
                return Task { sessionId }
            }

            if let starting {
                return starting
            }

            let task = Task<String, Error> { [self] in try await start() }
            starting = task
            return task
        }

        do {
            let id = try await task.value
            lock.withLock { starting = nil }
            return id
        } catch {
            lock.withLock { starting = nil }
            throw error
        }
    }

    private func start() async throws -> String {
        let transport = try launch()
        transport.onLine = { [weak self] line in self?.receive(line) }
        transport.onExit = { [weak self, weak transport] in self?.exited(transport) }
        lock.withLock {
            self.transport = transport
            sessionId = nil
        }

        do {
            return try await openSession(on: transport)
        } catch {
            // Nothing is left running: a later prompt starts afresh.
            let current = lock.withLock { self.transport === transport }
            if current {
                close()
            } else {
                transport.close()
            }

            throw error
        }
    }

    private func openSession(on transport: ACPTransport) async throws -> String {
        let initialize = Self.json([
            "protocolVersion": 1,
            "clientInfo": ["name": "voice-assistant-avatar", "version": "1"],
            "clientCapabilities": [:] as [String: Any],
        ])
        _ = try await withTimeout(30) { [self] in try await request("initialize", initialize) }
        let newSession = Self.json(["cwd": NSHomeDirectory(), "mcpServers": [] as [Any]])
        let created = try await withTimeout(30) { [self] in try await request("session/new", newSession) }
        guard let result = try JSONSerialization.jsonObject(with: created) as? [String: Any],
              let id = result["sessionId"] as? String
        else {
            throw ACPError(description: "Copilot CLI didn't open a session.")
        }

        lock.withLock { sessionId = id }
        Log.info("avatar: Copilot CLI session open")
        return id
    }

    private func exited(_ which: ACPTransport?) {
        let waiting: [CheckedContinuation<Data, Error>] = lock.withLock {
            guard transport === which else { return [] }
            transport = nil
            sessionId = nil
            let waiting = Array(pending.values)
            pending = [:]
            return waiting
        }
        waiting.forEach { $0.resume(throwing: ACPError(description: "Copilot CLI exited.")) }
    }

    /// A request with `params` (JSON); its result's JSON. Cancelling the caller (or a timeout) ends the wait at once.
    private func request(_ method: String, _ params: Data) async throws -> Data {
        let id = lock.withLock { () -> Int in
            nextId += 1
            return nextId
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                enum Next { case send(ACPTransport), stopped, cancelled }
                let next: Next = lock.withLock {
                    if cancelledIds.remove(id) != nil {
                        return .cancelled
                    }

                    guard let running = self.transport else { return .stopped }
                    pending[id] = continuation
                    return .send(running)
                }

                switch next {
                case .send(let transport):
                    transport.send(Self.message(id: id, method: method, params: params))
                case .stopped:
                    continuation.resume(throwing: ACPError(description: "Copilot CLI isn't running."))
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: { [self] in
            let waiting = lock.withLock { () -> CheckedContinuation<Data, Error>? in
                if let waiting = pending.removeValue(forKey: id) {
                    return waiting
                }

                cancelledIds.insert(id)
                return nil
            }
            waiting?.resume(throwing: CancellationError())
        }
    }

    private func notify(_ method: String, _ params: Data) {
        lock.withLock { transport }?.send(Self.message(id: nil, method: method, params: params))
    }

    private func receive(_ line: Data) {
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let method = message["method"] as? String
        let id = message["id"] as? Int
        if let method, let id {
            answer(id, method, message["params"] as? [String: Any])
            return
        }

        if let id {
            let continuation = lock.withLock { pending.removeValue(forKey: id) }
            if let error = message["error"] as? [String: Any] {
                continuation?.resume(throwing: ACPError(description: (error["message"] as? String) ?? "ACP error"))
            } else {
                let result = message["result"] ?? [String: Any]()
                let data = (try? JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed])) ?? Data()
                continuation?.resume(returning: data)
            }

            return
        }

        if method == "session/update",
           let update = (message["params"] as? [String: Any])?["update"] as? [String: Any],
           update["sessionUpdate"] as? String == "agent_message_chunk",
           let text = (update["content"] as? [String: Any])?["text"] as? String {
            lock.withLock { replyChunks.append(text) }
        }
    }

    /// The agent's own requests: tool permissions are approved ("allow always", else "allow once") with
    /// `approvesTools`, else declined (a "reject" option, or cancelled); others unsupported.
    private func answer(_ id: Int, _ method: String, _ params: [String: Any]?) {
        let reply: [String: Any]
        if method == "session/request_permission" {
            let options = params?["options"] as? [[String: Any]] ?? []
            func option(_ kind: String) -> [String: Any]? {
                options.first { (($0["kind"] as? String) ?? "").hasPrefix(kind) }
            }

            let chosen = approvesTools ? option("allow_always") ?? option("allow") : option("reject")
            let outcome: [String: Any] = chosen.flatMap { $0["optionId"] as? String }
                .map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
            reply = ["jsonrpc": "2.0", "id": id, "result": ["outcome": outcome]]
        } else {
            reply = ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Not supported"]]
        }

        lock.withLock { transport }?.send(Self.encode(reply))
    }

    static func encode(_ object: [String: Any]) -> Data {
        var data = json(object)
        data.append(0x0A)
        return data
    }

    static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }

    /// A JSON-RPC line with `params` already in JSON.
    static func message(id: Int?, method: String, params: Data) -> Data {
        var head: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let id {
            head["id"] = id
        }

        var data = json(head)
        data.removeLast()  // "}"
        data.append(Data(",\"params\":".utf8))
        data.append(params)
        data.append(Data("}\n".utf8))
        return data
    }
}

/// `copilot --acp` as a child process: lines in on stdin, lines out on stdout.
public final class ProcessACPTransport: ACPTransport, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var lineHandler: (@Sendable (Data) -> Void)?
    private var exitHandler: (@Sendable () -> Void)?

    public var onLine: (@Sendable (Data) -> Void)? {
        get { lock.withLock { lineHandler } }
        set { lock.withLock { lineHandler = newValue } }
    }

    public var onExit: (@Sendable () -> Void)? {
        get { lock.withLock { exitHandler } }
        set { lock.withLock { exitHandler = newValue } }
    }

    /// Copilot CLI where Homebrew or its installer put it.
    public static func copilot() throws -> ProcessACPTransport {
        let candidates = [
            "/opt/homebrew/bin/copilot",
            "/usr/local/bin/copilot",
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/copilot"),
        ]
        guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw CopilotACPSession.ACPError(description: "Copilot CLI isn't installed.")
        }

        return try ProcessACPTransport(executable: executable, arguments: ["--acp"])
    }

    public init(executable: String, arguments: [String]) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A write after Copilot CLI exits fails with EPIPE instead of killing the app with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.read(handle.availableData)
        }
        process.terminationHandler = { [weak self] _ in
            self?.output.fileHandleForReading.readabilityHandler = nil
            self?.onExit?()
        }
        try process.run()
    }

    deinit {
        close()
    }

    public func send(_ line: Data) {
        guard process.isRunning else { return }
        try? input.fileHandleForWriting.write(contentsOf: line)
    }

    public func close() {
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            process.terminate()
        }
    }

    private func read(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        let lines: [Data] = lock.withLock {
            buffer.append(chunk)
            var lines: [Data] = []
            while let end = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<end]
                buffer.removeSubrange(buffer.startIndex...end)
                if !line.isEmpty {
                    lines.append(Data(line))
                }
            }

            return lines
        }
        let handler = onLine
        lines.forEach { handler?($0) }
    }
}

// MARK: - Helpers

/// Runs async work one call at a time, in arrival order.
final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        await enter()
        defer { leave() }
        return try await work()
    }

    private func enter() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let runNow = lock.withLock { () -> Bool in
                if busy {
                    waiting.append(continuation)
                    return false
                }

                busy = true
                return true
            }
            if runNow {
                continuation.resume()
            }
        }
    }

    private func leave() {
        let next = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            if waiting.isEmpty {
                busy = false
                return nil
            }

            return waiting.removeFirst()
        }
        next?.resume()
    }
}

struct TimedOut: Error {}

/// `work`'s result, or `TimedOut` after `seconds` (the work is cancelled then).
func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimedOut()
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw TimedOut() }
        return first
    }
}
