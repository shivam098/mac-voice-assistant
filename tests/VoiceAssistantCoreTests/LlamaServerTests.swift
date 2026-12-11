import Foundation
import XCTest
@testable import VoiceAssistantCore

/// llama-server, faked: it answers with the next of its answers (the last one again once they run out) and keeps the
/// requests it got.
private final class FakeLlamaServer: BrainHTTP, @unchecked Sendable {
    enum Answer {
        case status(Int, String)
        case failure(Error)

        /// No answer until the request is cancelled.
        case hang
    }

    private let lock = NSLock()
    private var answers: [Answer]
    private var received: [BrainHTTPRequest] = []

    init(_ answers: [Answer]) {
        self.answers = answers
    }

    var requests: [BrainHTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    func send(_ request: BrainHTTPRequest) async throws -> BrainHTTPResponse {
        switch take(request) {
        case .status(let status, let body):
            return BrainHTTPResponse(status: status, body: Data(body.utf8))
        case .failure(let error):
            throw error
        case .hang:
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw URLError(.timedOut)
        }
    }

    private func take(_ request: BrainHTTPRequest) -> Answer {
        lock.lock()
        defer { lock.unlock() }
        received.append(request)
        return answers.count > 1 ? answers.removeFirst() : answers[0]
    }
}

/// The client side of the brain's llama-server (windows-voice-assistant src/VoiceAssistant.App/Brain/LlamaBrain.cs):
/// the requests, the timeouts and waiting for the server to start. BrainVectorsTests compares the request body and the
/// reading of replies with the Windows app's.
final class LlamaServerTests: XCTestCase {
    private let address = URL(string: "http://127.0.0.1:8123/")!
    private let messages = BrainPrompt.messages("Windows (front first):\n(no windows open)", "hello")

    private func client(_ answers: [FakeLlamaServer.Answer]) -> (LlamaServerClient, FakeLlamaServer) {
        let server = FakeLlamaServer(answers)
        return (LlamaServerClient(address: address, key: "0123ABCD", http: server), server)
    }

    func testTheServerStartsAsOnWindows() {
        XCTAssertEqual(
            [
                "-m", "/models/brain.gguf", "--host", "127.0.0.1", "--port", "8123", "-c", "4096", "-np", "1", "-ngl",
                "99", "--jinja", "--no-webui",
            ],
            LlamaServerClient.serverArguments(modelPath: "/models/brain.gguf", port: 8123))
    }

    /// The prompt cache can only skip what's the same as last time from the first token: every plan must start with
    /// exactly what the warm-up sent (the system prompt and the examples), the screen and the request coming last,
    /// as sent byte for byte, in Accurate and Fast alike (Fast's shorter screen and reply change only the end).
    func testEveryPlanStartsWithExactlyTheWarmUpsPrefix() throws {
        let accurate = BrainPrompt.messages(
            "Windows (front first):\n1. \"YouTube\" (Safari), maximized, in front\nItems in \"YouTube\": link \"Home\"",
            "open the MrBeast video")
        let fast = BrainPrompt.messages("Windows (front first):\n1. \"Mail\" (Mail), in front", "open github")
        XCTAssertEqual(Array(LlamaServerClient.warmUpMessages.dropLast()), Array(accurate.dropLast()))
        XCTAssertEqual(Array(accurate.dropLast()), Array(fast.dropLast()))
        XCTAssertEqual(accurate.count, BrainPrompt.examples.count * 2 + 2)

        let llama = LlamaServerClient(address: address, key: "k", http: FakeLlamaServer([]))
        let bodies = [
            llama.chatRequest(LlamaServerClient.warmUpMessages, maxTokens: LlamaServerClient.warmUpMaxTokens),
            llama.chatRequest(accurate),
            llama.chatRequest(fast, maxTokens: BrainPlan.fastMaxTokens),
        ].map { String(decoding: $0.body ?? Data(), as: UTF8.self) }
        let shared = bodies.dropFirst().reduce(bodies[0]) { String($0.commonPrefix(with: $1)) }

        // Up to the last example's plan, and on to the turn that holds the screen.
        let lastPlan = JSONText.write(.string(try XCTUnwrap(BrainPrompt.examples.last?.plan))).dropFirst().dropLast()
        let prefixEnd = try XCTUnwrap(shared.range(of: String(lastPlan))?.upperBound)
        XCTAssertTrue(
            shared[prefixEnd...].hasPrefix(#""},{"role":"user","content":"Screen:\nWindows (front first):\n1. \""#),
            String(shared[prefixEnd...]))
    }

    func testThePromptCacheIsSavedAndRestoredByFileName() async throws {
        XCTAssertEqual(
            Array(
                LlamaServerClient.serverArguments(
                    modelPath: "/models/brain.gguf", port: 8123, promptCacheFolder: "/brain/prompt-cache"
                ).suffix(2)),
            ["--slot-save-path", "/brain/prompt-cache"])
        let (llama, server) = client([.status(200, "{}"), .status(400, #"{"error":"no file"}"#)])
        try await llama.slot(.save, filename: "plan-1.bin")
        do {
            try await llama.slot(.restore, filename: "plan-1.bin")
            XCTFail("restored")
        } catch {
            XCTAssertEqual(error as? LlamaServerError, .answered(400))
        }

        XCTAssertEqual(
            server.requests.map(\.url.absoluteString),
            ["http://127.0.0.1:8123/slots/0?action=save", "http://127.0.0.1:8123/slots/0?action=restore"])
        XCTAssertEqual(server.requests.first?.headers["Authorization"], "Bearer 0123ABCD")
        XCTAssertEqual(server.requests.first?.body.map { String(decoding: $0, as: UTF8.self) }, #"{"filename":"plan-1.bin"}"#)
    }

    func testACompletionPostsTheMessagesWithTheKey() async throws {
        let answer = #"{"choices":[{"message":{"content":"{\"steps\":[],\"say\":\"Hi.\"}"}}],"#
            + #""timings":{"prompt_n":812,"cache_n":540,"prompt_ms":900.4,"predicted_n":40,"predicted_ms":2000.5}}"#
        let (llama, server) = client([.status(200, answer)])
        let reply = try await llama.complete(messages)
        XCTAssertEqual(#"{"steps":[],"say":"Hi."}"#, reply.content)
        XCTAssertEqual(
            "brain: prompt 812 tokens (540 cached) in 900 ms, reply 40 tokens in 2000 ms", reply.timings?.logLine)

        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(1, server.requests.count)
        XCTAssertEqual("POST", request.method)
        XCTAssertEqual("http://127.0.0.1:8123/v1/chat/completions", request.url.absoluteString)
        XCTAssertEqual("Bearer 0123ABCD", request.headers["Authorization"])
        XCTAssertEqual("application/json; charset=utf-8", request.headers["Content-Type"])
        let body = try XCTUnwrap(request.body)
        let sent = try XCTUnwrap(JSONValue.parse(String(decoding: body, as: UTF8.self)))
        guard case .array(let turns)? = sent["messages"] else { return XCTFail("no messages") }
        XCTAssertEqual(messages.count, turns.count)
        XCTAssertEqual(.string("user"), turns.last?["role"])
        XCTAssertEqual(.string(messages.last?.content), turns.last?["content"])
    }

    func testAServerErrorIsAnError() async {
        let (llama, _) = client([.status(503, #"{"error":"busy"}"#)])
        do {
            _ = try await llama.complete(messages)
            XCTFail("no error")
        } catch {
            XCTAssertEqual(.answered(503), error as? LlamaServerError)
        }
    }

    func testARequestThatTakesTooLongTimesOut() async {
        let (llama, _) = client([.hang])
        do {
            _ = try await llama.complete(messages, timeout: 0.05)
            XCTFail("no timeout")
        } catch {
            XCTAssertEqual(.timedOut, error as? LlamaServerError)
        }
    }

    func testCancellingARequestStopsIt() async throws {
        let (llama, server) = client([.hang])
        let messages = self.messages
        let task = Task { try await llama.complete(messages) }
        while server.requests.isEmpty {
            try await Task.sleep(nanoseconds: 1_000_000)
        }

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("not cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testTheHealthCheckIsFalseUntilTheServerAnswersWithSuccess() async throws {
        let (llama, server) = client([
            .failure(URLError(.cannotConnectToHost)), .status(503, "Loading model"), .status(200, "{}"),
        ])
        let first = try await llama.isHealthy()
        let second = try await llama.isHealthy()
        let third = try await llama.isHealthy()
        XCTAssertEqual([false, false, true], [first, second, third])
        let sent = Set(server.requests.map { $0.method + " " + $0.url.absoluteString })
        XCTAssertEqual(["GET http://127.0.0.1:8123/health"], sent)
    }

    func testAHealthCheckThatHangsOrIsCancelledThrows() async {
        let (hanging, _) = client([.hang])
        do {
            _ = try await hanging.isHealthy(timeout: 0.05)
            XCTFail("no timeout")
        } catch {
            XCTAssertEqual(.timedOut, error as? LlamaServerError)
        }

        let (cancelled, _) = client([.failure(CancellationError())])
        do {
            _ = try await cancelled.isHealthy()
            XCTFail("not cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testStartingWaitsUntilTheServerIsHealthy() async throws {
        let (llama, server) = client([
            .failure(URLError(.cannotConnectToHost)), .status(503, ""), .status(503, ""), .status(200, ""),
        ])
        try await llama.waitUntilReady(timeout: 30, interval: 0.001)
        XCTAssertEqual(4, server.requests.count)
    }

    func testAServerThatNeverGetsHealthyIsNotReady() async {
        let (llama, _) = client([.status(503, "")])
        do {
            try await llama.waitUntilReady(timeout: 0.05, interval: 0.005)
            XCTFail("ready")
        } catch {
            XCTAssertEqual(.notReady, error as? LlamaServerError)
        }
    }

    func testAServerWhoseProcessEndedIsNotWaitedFor() async {
        let (llama, server) = client([.status(503, "")])
        var checks = 0
        do {
            try await llama.waitUntilReady(timeout: 30, interval: 0.001) {
                checks += 1
                return checks < 3
            }
            XCTFail("ready")
        } catch {
            XCTAssertEqual(.exited, error as? LlamaServerError)
        }

        XCTAssertEqual(2, server.requests.count)
    }
}

/// llama-server behind URLSession: one that answers at once with what it was sent, one that never answers.
private final class EchoServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client,
              let response = HTTPURLResponse(url: url, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: nil)
        else { return }

        // URLSession hands the body over as a stream.
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            let size = 4096
            var buffer = [UInt8](repeating: 0, count: size)
            while true {
                let count = stream.read(&buffer, maxLength: size)
                if count <= 0 {
                    break
                }

                body.append(contentsOf: buffer[..<count])
            }

            stream.close()
        }

        let heard = "\(request.httpMethod ?? "") \(request.value(forHTTPHeaderField: "Authorization") ?? "") "
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: Data(heard.utf8) + body)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class SilentServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {}

    override func stopLoading() {}
}

/// The app's transport: requests go out as asked, and a stopped one throws `CancellationError`.
final class URLSessionBrainHTTPTests: XCTestCase {
    private func transport(_ server: URLProtocol.Type) -> URLSessionBrainHTTP {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [server]
        return URLSessionBrainHTTP(session: URLSession(configuration: configuration))
    }

    private let address = URL(string: "http://127.0.0.1:8123/v1/chat/completions")!

    func testARequestGoesOutAsAskedAndItsAnswerComesBack() async throws {
        let request = BrainHTTPRequest(
            method: "POST", url: address, headers: ["Authorization": "Bearer key"], body: Data("{}".utf8))
        let response = try await transport(EchoServer.self).send(request)
        XCTAssertEqual(201, response.status)
        XCTAssertEqual("POST Bearer key {}", String(decoding: response.body, as: UTF8.self))
    }

    func testAStoppedRequestThrowsCancellationError() async throws {
        let http = transport(SilentServer.self)
        let request = BrainHTTPRequest(method: "GET", url: address)
        let task = Task { try await http.send(request) }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("answered")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }
}
