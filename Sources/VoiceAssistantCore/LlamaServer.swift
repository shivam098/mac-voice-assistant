import Foundation
import ThumbFreeCore

/// One HTTP exchange the brain's client asks for.
public struct BrainHTTPRequest: Hashable, Sendable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct BrainHTTPResponse: Hashable, Sendable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

/// The HTTP the brain's client needs: URLSession in the app (`URLSessionBrainHTTP`), fakes in tests. `send` throws
/// when no answer came (the server isn't listening yet, the connection broke) and `CancellationError` when its task is
/// cancelled, so a stopped request reads as stopped. Timeouts are the client's (`LlamaServerClient.requestTimeout`).
public protocol BrainHTTP: Sendable {
    func send(_ request: BrainHTTPRequest) async throws -> BrainHTTPResponse
}

/// `BrainHTTP` over URLSession (C#'s `HttpClient`). URLSession's `URLError.cancelled` becomes `CancellationError`.
/// By default the session is ephemeral (it keeps nothing on disk), and URLSession waits for data longer than the
/// client's time limits, which apply.
public struct URLSessionBrainHTTP: BrainHTTP {
    /// How long URLSession waits for data before it gives up: past the client's limits.
    public static let idleTimeout: TimeInterval = 600

    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = Self.idleTimeout
            self.session = URLSession(configuration: configuration)
        }
    }

    public func send(_ request: BrainHTTPRequest) async throws -> BrainHTTPResponse {
        var exchange = URLRequest(
            url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.idleTimeout)
        exchange.httpMethod = request.method
        exchange.httpBody = request.body
        for (name, value) in request.headers {
            exchange.setValue(value, forHTTPHeaderField: name)
        }

        do {
            let (body, response) = try await session.data(for: exchange)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return BrainHTTPResponse(status: http.statusCode, body: body)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
    }
}

/// What went wrong talking to llama-server.
public enum LlamaServerError: Error, Hashable, Sendable {
    /// It answered with this status, not 2xx (C#: "llama-server answered 500.").
    case answered(Int)

    /// No answer within the request's time.
    case timedOut

    /// The reply isn't what a chat completion returns.
    case unreadableReply

    /// It didn't answer its health check within the start time (C#: "llama-server didn't get ready in time.").
    case notReady

    /// Its process ended while it was starting.
    case exited
}

/// What llama-server reports about a completion: token counts and times, for the log (which never gets words).
public struct LlamaTimings: Hashable, Sendable {
    public var promptTokens: Double
    public var cachedTokens: Double
    public var promptMs: Double
    public var replyTokens: Double
    public var replyMs: Double

    public init(promptTokens: Double, cachedTokens: Double, promptMs: Double, replyTokens: Double, replyMs: Double) {
        self.promptTokens = promptTokens
        self.cachedTokens = cachedTokens
        self.promptMs = promptMs
        self.replyTokens = replyTokens
        self.replyMs = replyMs
    }

    /// The Windows app's log line: "brain: prompt 812 tokens (540 cached) in 900 ms, reply 40 tokens in 2000 ms".
    public var logLine: String {
        "brain: prompt \(f0(promptTokens)) tokens (\(f0(cachedTokens)) cached) in \(f0(promptMs)) ms, "
            + "reply \(f0(replyTokens)) tokens in \(f0(replyMs)) ms"
    }

    /// .NET's "F0" (as in English): the exact value rounded to a whole number, halves to even, so 2.5 is "2" and -0.5
    /// is "-0"; infinity (a reply's 1e999) is "∞".
    private func f0(_ value: Double) -> String {
        value.isInfinite ? (value < 0 ? "-∞" : "∞") : String(format: "%.0f", value)
    }
}

/// A completion: the model's text (the plan, in `BrainPrompt.grammar`'s shape) and the server's timings, if it gave
/// them.
public struct LlamaReply: Hashable, Sendable {
    public var content: String
    public var timings: LlamaTimings?

    /// Why the model stopped (`choices[0].finish_reason`): "stop", or "length" when the reply was cut off at its
    /// token limit or the context's end. Nil when the server didn't say.
    public var finishReason: String?

    public init(content: String, timings: LlamaTimings? = nil, finishReason: String? = nil) {
        self.content = content
        self.timings = timings
        self.finishReason = finishReason
    }
}

/// llama.cpp's llama-server, as the brain talks to it (windows-voice-assistant src/VoiceAssistant.App/Brain/
/// LlamaBrain.cs): a chat completion with the plan grammar, temperature 0 and the prompt cache, its reply, the health
/// check and the timeouts. The server runs on 127.0.0.1 with a random port and key; starting and stopping it, and its
/// download, are the app's.
public struct LlamaServerClient: Sendable {
    /// The most one request may take (C#'s `HttpClient.Timeout`).
    public static let requestTimeout: TimeInterval = 120

    /// The most the server may take to load the model and answer its health check.
    public static let startTimeout: TimeInterval = 180

    /// How often the health check is tried while the server starts.
    public static let healthCheckInterval: TimeInterval = 0.25

    /// The context the server gets: one slot of 4,096 tokens, so the shared instructions stay in its prompt cache.
    public static let contextSize = 4096

    /// The longest reply asked for, in tokens.
    public static let maxTokens = 300

    /// The longest rewrite asked for, in tokens: a few paragraphs (`InteractionController.rewriteLimit`), within the
    /// context with its prompt. A longer reply is cut off, and then never typed.
    public static let rewriteMaxTokens = 2048

    /// The environment variable that gives the server its key (it keeps the key off the command line).
    public static let keyVariable = "LLAMA_API_KEY"

    /// How the app starts the server, as on Windows: the model, 127.0.0.1 and the port, `contextSize` with one slot,
    /// every layer on the graphics chip, the model's own chat template, no web page. With `promptCacheFolder`, the
    /// slot's prompt cache can be saved there and restored (`slotRequest`), so the next start needn't read the
    /// instructions and examples again.
    public static func serverArguments(modelPath: String, port: Int, promptCacheFolder: String? = nil) -> [String] {
        var arguments = [
            "-m", modelPath, "--host", "127.0.0.1", "--port", String(port), "-c", String(contextSize), "-np", "1",
            "-ngl", "99", "--jinja", "--no-webui",
        ]
        if let promptCacheFolder {
            arguments += ["--slot-save-path", promptCacheFolder]
        }

        return arguments
    }

    /// What the app sends once the model has loaded, to fill the prompt cache with the instructions and examples: every
    /// plan's prompt starts with exactly these turns (`BrainPrompt.messages`: the system prompt and the examples; the
    /// screen and the request come last), so only the last turn is read again.
    public static let warmUpMessages = BrainPrompt.messages(
        "Windows (front first):\n1. \"Untitled - Notepad\" (Notepad), in front", "hello")

    /// The warm-up only fills the cache: its reply is one token.
    public static let warmUpMaxTokens = 1

    /// "http://127.0.0.1:<port>/".
    public let address: URL
    public let key: String
    private let http: any BrainHTTP

    public init(address: URL, key: String, http: any BrainHTTP) {
        self.address = address
        self.key = key
        self.http = http
    }

    /// The chat completion for these messages: `POST /v1/chat/completions` with the key, temperature 0, at most
    /// `maxTokens`, the prompt cache, the plan grammar, and the model's thinking off (Qwen3 and Gemma 4 templates think
    /// aloud before answering unless it is). A rewrite asks for free text: no grammar, and more tokens.
    public func chatRequest(
        _ messages: [ChatTurn], grammar: String? = BrainPrompt.grammar, maxTokens: Int = LlamaServerClient.maxTokens
    ) -> BrainHTTPRequest {
        let turns = messages.map {
            JSONText.Value.object([("role", .string($0.role)), ("content", .string($0.content))])
        }
        var fields: [(String, JSONText.Value)] = [
            ("messages", .array(turns)),
            ("temperature", .int(0)),
            ("max_tokens", .int(maxTokens)),
            ("cache_prompt", .bool(true)),
        ]
        if let grammar {
            fields.append(("grammar", .string(grammar)))
        }

        fields.append(("chat_template_kwargs", .object([("enable_thinking", .bool(false))])))
        let body = JSONText.write(.object(fields))
        return BrainHTTPRequest(
            method: "POST", url: url("v1/chat/completions"),
            headers: ["Authorization": "Bearer \(key)", "Content-Type": "application/json; charset=utf-8"],
            body: Data(body.utf8))
    }

    /// `POST /slots/0?action=save` or `restore` with the key: the slot's prompt cache to or from `filename` in the
    /// server's `--slot-save-path` folder.
    public func slotRequest(_ action: SlotAction, filename: String) -> BrainHTTPRequest {
        let body = JSONText.write(.object([("filename", .string(filename))]))
        return BrainHTTPRequest(
            method: "POST", url: url("slots/0?action=\(action.rawValue)"),
            headers: ["Authorization": "Bearer \(key)", "Content-Type": "application/json; charset=utf-8"],
            body: Data(body.utf8))
    }

    /// Saves or restores the slot's prompt cache (`slotRequest`). Throws `LlamaServerError.answered` when the server
    /// refused (no such file, or a cache another model made).
    public func slot(_ action: SlotAction, filename: String, timeout: TimeInterval = 30) async throws {
        let response = try await send(slotRequest(action, filename: filename), timeout)
        guard (200..<300).contains(response.status) else { throw LlamaServerError.answered(response.status) }
    }

    public enum SlotAction: String, Sendable {
        case save
        case restore
    }

    /// `GET /health`: 2xx once the model has loaded.
    public var healthRequest: BrainHTTPRequest { BrainHTTPRequest(method: "GET", url: url("health")) }

    /// The model's reply to the messages. Throws `LlamaServerError`, the transport's error, or `CancellationError`.
    public func complete(
        _ messages: [ChatTurn], grammar: String? = BrainPrompt.grammar, maxTokens: Int = LlamaServerClient.maxTokens,
        timeout: TimeInterval = LlamaServerClient.requestTimeout
    ) async throws -> LlamaReply {
        let response = try await send(chatRequest(messages, grammar: grammar, maxTokens: maxTokens), timeout)
        return try Self.readReply(status: response.status, body: response.body)
    }

    /// Whether the server answers its health check with 2xx: false while it isn't listening yet. A health check that
    /// hangs past the request time fails (throws), as in C#.
    public func isHealthy(timeout: TimeInterval = LlamaServerClient.requestTimeout) async throws -> Bool {
        do {
            let response = try await send(healthRequest, timeout)
            return (200..<300).contains(response.status)
        } catch let error as LlamaServerError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
    }

    /// Waits for the server to answer its health check, trying every `interval` seconds: `exited` if `isRunning` says
    /// its process ended, `notReady` after `timeout`.
    public func waitUntilReady(
        timeout: TimeInterval = LlamaServerClient.startTimeout,
        interval: TimeInterval = LlamaServerClient.healthCheckInterval,
        isRunning: () -> Bool = { true }
    ) async throws {
        let clock = ContinuousClock()
        let start = clock.now
        while true {
            try Task.checkCancellation()
            guard isRunning() else { throw LlamaServerError.exited }
            if try await isHealthy() {
                return
            }

            if clock.now - start > .seconds(timeout) {
                throw LlamaServerError.notReady
            }

            try await Task.sleep(nanoseconds: UInt64(max(0, interval) * 1_000_000_000))
        }
    }

    /// The completion in a reply, read as C# reads it with `JsonNode`: `choices[0].message.content` ("" if missing) and
    /// `timings`. Where C# throws (another status, JSON it can't read, a field of the wrong kind, a name given twice in
    /// an object it reads), this throws.
    public static func readReply(status: Int, body: Data) throws -> LlamaReply {
        guard (200..<300).contains(status) else { throw LlamaServerError.answered(status) }
        let bytes = body.starts(with: [0xEF, 0xBB, 0xBF]) ? body.dropFirst(3) : body[...]
        guard let json = JSONValue.parse(String(decoding: bytes, as: UTF8.self)) else {
            throw LlamaServerError.unreadableReply
        }

        var timings: LlamaTimings?
        if let t = try property(json, "timings") {
            timings = LlamaTimings(
                promptTokens: try value(property(t, "prompt_n")), cachedTokens: try value(property(t, "cache_n")),
                promptMs: try value(property(t, "prompt_ms")), replyTokens: try value(property(t, "predicted_n")),
                replyMs: try value(property(t, "predicted_ms")))
        }

        let choice = try item(property(json, "choices"), 0)
        // The finish reason, which the C# doesn't read, never makes a reply unreadable.
        var finishReason: String?
        if case .string(let reason?)? = try? property(choice, "finish_reason") {
            finishReason = reason
        }

        let content = try property(property(choice, "message"), "content")
        guard let found = content else {
            return LlamaReply(content: "", timings: timings, finishReason: finishReason)
        }

        guard case .string(let text?) = found else { throw LlamaServerError.unreadableReply }
        return LlamaReply(content: text, timings: timings, finishReason: finishReason)
    }

    /// `node?[name]` on a JsonNode: nil for a missing node or JSON null; throws unless it's an object without a name
    /// given twice (`JsonObject` throws `ArgumentException` when it reads one).
    private static func property(_ node: JSONValue?, _ name: String) throws -> JSONValue? {
        guard let node, node != .null else { return nil }
        guard case .object(let properties) = node, isUnique(properties) else { throw LlamaServerError.unreadableReply }
        let found = properties.first { DotNet.ordinalEquals($0.0, name) }?.1
        return found == .null ? nil : found
    }

    /// `node?[index]`: an array's item, or the value of an object's property in that place; throws unless there is one.
    private static func item(_ node: JSONValue?, _ index: Int) throws -> JSONValue? {
        guard let node, node != .null else { return nil }
        let items: [JSONValue]
        switch node {
        case .array(let values):
            items = values
        case .object(let properties) where isUnique(properties):
            items = properties.map { $0.1 }
        default:
            throw LlamaServerError.unreadableReply
        }

        guard index < items.count else { throw LlamaServerError.unreadableReply }
        return items[index] == .null ? nil : items[index]
    }

    private static func isUnique(_ properties: [(String, JSONValue)]) -> Bool {
        var names = Set<[Unicode.Scalar]>()
        return properties.allSatisfy { names.insert(DotNet.ordinal($0.0)).inserted }
    }

    /// A number for the log; 0 for anything else.
    private static func value(_ node: JSONValue?) -> Double { node?.doubleValue ?? 0 }

    private func url(_ path: String) -> URL { URL(string: path, relativeTo: address)?.absoluteURL ?? address }

    /// The exchange, or `timedOut` once `timeout` seconds have passed.
    private func send(_ request: BrainHTTPRequest, _ timeout: TimeInterval) async throws -> BrainHTTPResponse {
        let http = self.http
        return try await withThrowingTaskGroup(of: BrainHTTPResponse?.self) { group in
            group.addTask { try await http.send(request) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                return nil
            }

            defer { group.cancelAll() }
            guard let first = try await group.next(), let response = first else { throw LlamaServerError.timedOut }
            return response
        }
    }
}
