import AVFoundation
import Darwin
import Foundation
import ThumbFreeCore
import ThumbFreeSpeech
import VoiceAssistantCore
import VoiceAssistantMac

/// Events emitted by any of the three voice architectures (OpenAI Realtime, Gemini Live, Local VibeVoice-0.5B).
public enum AvatarProviderEvent: Equatable, Sendable {
    case stateChanged(AvatarTurnState)
    case statusBadge(String)
    case userTranscript(String)
    case userTranscriptDelta(String)
    case userTranscriptCompleted
    case assistantTranscriptDelta(String)
    case assistantTranscriptCompleted(String)
    case audioPCM16(Data, sampleRate: Double)
    case audioFloat32([Float], sampleRate: Double)
    case clearAudioPlayback
    case error(String)
    /// Conversation mode (local voice): true while anything said is answered, false once it waits for "Hey Jarvis".
    case conversation(active: Bool)
    /// Who answers the turn in progress ("Local brain", "Copilot CLI").
    case replySource(String)
}

/// Common interface for OpenAI Realtime, Gemini Live, and Local VibeVoice-Realtime-0.5B backends.
public protocol AvatarVoiceBackend: AnyObject, Sendable {
    var requiredMicSampleRate: Double { get }
    var onEvent: (@Sendable (AvatarProviderEvent) -> Void)? { get set }

    func connect() async throws
    func disconnect() async
    func updateSettings(_ settings: AvatarSettings) async
    func sendMicPCM16(_ pcm16: Data, floatSamples: [Float], sampleRate: Double)
    func sendUserText(_ text: String) async
    func interruptAssistant() async
    /// The reply's audio has finished playing on the speaker.
    func playbackFinished()
}

public extension AvatarVoiceBackend {
    func updateSettings(_ settings: AvatarSettings) async {}
    func playbackFinished() {}
}

// MARK: - OpenAI Realtime Protocol & Backend

public enum OpenAIRealtimeProtocol {
    public struct ToolCallRequest: Equatable, Sendable {
        public let callId: String
        public let name: String
        public let argumentsJSON: String
    }

    public enum ParsedEvent: Equatable, Sendable {
        case sessionReady
        case userSpeechStarted
        case userSpeechStopped
        case userTranscript(String)
        case audioDelta(Data)
        case transcriptDelta(String)
        case transcriptDone(String)
        case responseDone
        case toolCall(ToolCallRequest)
        case serverError(String)
        case ignored
    }

    public static func websocketURL(model: String) -> URL? {
        var components = URLComponents(string: "wss://api.openai.com/v1/realtime")
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        components?.queryItems = [URLQueryItem(name: "model", value: trimmed.isEmpty ? "gpt-realtime" : trimmed)]
        return components?.url
    }

    public static func usesPreviewSchema(model: String) -> Bool {
        model.lowercased().contains("preview")
    }

    public static func buildSessionUpdateJSON(
        settings: AvatarSettings,
        tools: [[String: Any]]
    ) throws -> String {
        let preview = usesPreviewSchema(model: settings.openAIModel)
        let session: [String: Any]
        if preview {
            session = [
                "modalities": ["audio", "text"],
                "instructions": settings.personaInstructions,
                "voice": settings.openAIVoice,
                "input_audio_format": "pcm16",
                "output_audio_format": "pcm16",
                "input_audio_transcription": ["model": "gpt-4o-mini-transcribe"],
                "turn_detection": [
                    "type": "server_vad",
                    "threshold": 0.5,
                    "prefix_padding_ms": 300,
                    "silence_duration_ms": 550,
                    "create_response": true,
                    "interrupt_response": true,
                ],
                "tools": tools,
                "tool_choice": "auto",
            ]
        } else {
            session = [
                "type": "realtime",
                "output_modalities": ["audio"],
                "instructions": settings.personaInstructions,
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": 24_000],
                        "transcription": ["model": "gpt-4o-mini-transcribe"],
                        "turn_detection": [
                            "type": "server_vad",
                            "threshold": 0.5,
                            "prefix_padding_ms": 300,
                            "silence_duration_ms": 550,
                            "create_response": true,
                            "interrupt_response": true,
                        ],
                    ],
                    "output": [
                        "format": ["type": "audio/pcm", "rate": 24_000],
                        "voice": settings.openAIVoice,
                    ],
                ],
                "tools": tools,
                "tool_choice": "auto",
            ]
        }

        let payload: [String: Any] = ["type": "session.update", "session": session]
        return try encodeJSONObject(payload)
    }

    public static func buildAudioAppendJSON(_ pcm16: Data) -> String {
        "{\"type\":\"input_audio_buffer.append\",\"audio\":\"\(pcm16.base64EncodedString())\"}"
    }

    public static func buildTextTurnJSON(_ text: String) throws -> (item: String, response: String) {
        let item: [String: Any] = [
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [
                    ["type": "input_text", "text": text],
                ],
            ],
        ]
        let response: [String: Any] = ["type": "response.create"]
        return (try encodeJSONObject(item), try encodeJSONObject(response))
    }

    public static func buildToolOutputJSON(callId: String, output: String) throws -> (item: String, response: String) {
        let item: [String: Any] = [
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": callId,
                "output": output,
            ],
        ]
        let response: [String: Any] = ["type": "response.create"]
        return (try encodeJSONObject(item), try encodeJSONObject(response))
    }

    public static func parseServerEvent(_ jsonText: String) -> ParsedEvent {
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = root["type"] as? String
        else {
            return .ignored
        }

        switch type {
        case "session.created", "session.updated":
            return .sessionReady
        case "input_audio_buffer.speech_started":
            return .userSpeechStarted
        case "input_audio_buffer.speech_stopped":
            return .userSpeechStopped
        case "conversation.item.input_audio_transcription.completed":
            let transcript = (root["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return transcript.isEmpty ? .ignored : .userTranscript(transcript)
        case "response.output_audio.delta", "response.audio.delta":
            guard let b64 = root["delta"] as? String, let decoded = Data(base64Encoded: b64), !decoded.isEmpty else {
                return .ignored
            }
            return .audioDelta(decoded)
        case "response.output_audio_transcript.delta", "response.audio_transcript.delta":
            guard let delta = root["delta"] as? String, !delta.isEmpty else { return .ignored }
            return .transcriptDelta(delta)
        case "response.output_audio_transcript.done", "response.audio_transcript.done":
            let full = (root["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return full.isEmpty ? .ignored : .transcriptDone(full)
        case "response.function_call_arguments.done":
            guard let callId = root["call_id"] as? String,
                  let name = root["name"] as? String
            else {
                return .ignored
            }
            let arguments = root["arguments"] as? String ?? "{}"
            return .toolCall(ToolCallRequest(callId: callId, name: name, argumentsJSON: arguments))
        case "response.output_item.done":
            guard let item = root["item"] as? [String: Any],
                  item["type"] as? String == "function_call",
                  let callId = item["call_id"] as? String,
                  let name = item["name"] as? String
            else {
                return .ignored
            }
            let arguments = item["arguments"] as? String ?? "{}"
            return .toolCall(ToolCallRequest(callId: callId, name: name, argumentsJSON: arguments))
        case "response.done":
            return .responseDone
        case "error":
            if let err = root["error"] as? [String: Any], let msg = err["message"] as? String {
                return .serverError(msg)
            }
            return .serverError("OpenAI Realtime returned an unknown error.")
        default:
            return .ignored
        }
    }

    static func encodeJSONObject(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
}

public final class OpenAIRealtimeBackend: AvatarVoiceBackend, @unchecked Sendable {
    public let requiredMicSampleRate: Double = 24_000
    public var onEvent: (@Sendable (AvatarProviderEvent) -> Void)?

    private var settings: AvatarSettings
    private let apiKey: String
    private let toolBridge: AvatarToolBridge
    private let lock = NSLock()
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var toolExecutionTask: Task<Void, Never>?
    private var connected = false
    private var handledCallIds: Set<String> = []
    private var pendingToolCalls: [OpenAIRealtimeProtocol.ToolCallRequest] = []

    public init(settings: AvatarSettings, apiKey: String, toolBridge: AvatarToolBridge) {
        self.settings = settings
        self.apiKey = apiKey
        self.toolBridge = toolBridge
    }

    public func updateSettings(_ next: AvatarSettings) async {
        let ws: URLSessionWebSocketTask? = lock.withLock {
            settings = next
            return connected ? socket : nil
        }
        guard let ws else { return }
        let tools = AvatarToolBridge.openAIToolDefinitions(
            enableMac: next.enableMacTools, enableCLI: next.enableCLIAgentTools)
        if let setupJSON = try? OpenAIRealtimeProtocol.buildSessionUpdateJSON(settings: next, tools: tools) {
            try? await ws.send(.string(setupJSON))
        }
    }

    public func connect() async throws {
        let currentSettings = lock.withLock { settings }
        guard !apiKey.isEmpty else {
            throw NSError(
                domain: "OpenAIRealtime", code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Enter your OpenAI API key in the Voice panel (or set OPENAI_API_KEY)."])
        }
        guard let url = OpenAIRealtimeProtocol.websocketURL(model: currentSettings.openAIModel) else {
            throw NSError(
                domain: "OpenAIRealtime", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Invalid OpenAI Realtime model URL."])
        }

        onEvent?(.stateChanged(.connecting))
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if OpenAIRealtimeProtocol.usesPreviewSchema(model: currentSettings.openAIModel) {
            request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        }

        let urlSession = URLSession(configuration: .ephemeral)
        let ws = urlSession.webSocketTask(with: request)
        lock.withLock {
            self.session = urlSession
            self.socket = ws
            self.connected = true
            self.handledCallIds.removeAll()
            self.pendingToolCalls.removeAll()
        }
        ws.resume()

        let tools = AvatarToolBridge.openAIToolDefinitions(
            enableMac: currentSettings.enableMacTools, enableCLI: currentSettings.enableCLIAgentTools)
        let setupJSON = try OpenAIRealtimeProtocol.buildSessionUpdateJSON(settings: currentSettings, tools: tools)
        try await ws.send(.string(setupJSON))
        onEvent?(.statusBadge("OpenAI Realtime · \(currentSettings.openAIVoice)"))
        onEvent?(.stateChanged(.idle))

        let rx = Task<Void, Never>.detached(priority: .userInitiated) { [weak self] in
            await self?.receiveLoop(ws)
        }
        lock.withLock { receiveTask = rx }
    }

    public func disconnect() async {
        let (ws, urlSession, rx, toolsTask): (URLSessionWebSocketTask?, URLSession?, Task<Void, Never>?, Task<Void, Never>?) = lock.withLock {
            connected = false
            pendingToolCalls.removeAll()
            let parts = (socket, session, receiveTask, toolExecutionTask)
            socket = nil
            session = nil
            receiveTask = nil
            toolExecutionTask = nil
            return parts
        }
        toolsTask?.cancel()
        rx?.cancel()
        ws?.cancel(with: .normalClosure, reason: nil)
        urlSession?.invalidateAndCancel()
    }

    public func sendMicPCM16(_ pcm16: Data, floatSamples: [Float], sampleRate: Double) {
        guard let ws = lock.withLock({ connected ? socket : nil }), !pcm16.isEmpty else { return }
        let json = OpenAIRealtimeProtocol.buildAudioAppendJSON(pcm16)
        ws.send(.string(json)) { _ in }
    }

    public func sendUserText(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let ws = lock.withLock({ connected ? socket : nil }) else { return }
        onEvent?(.userTranscript(trimmed))
        onEvent?(.stateChanged(.thinking))
        if let packets = try? OpenAIRealtimeProtocol.buildTextTurnJSON(trimmed) {
            try? await ws.send(.string(packets.item))
            try? await ws.send(.string(packets.response))
        }
    }

    public func interruptAssistant() async {
        guard let ws = lock.withLock({ connected ? socket : nil }) else { return }
        onEvent?(.clearAudioPlayback)
        try? await ws.send(.string("{\"type\":\"response.cancel\"}"))
    }

    private func receiveLoop(_ ws: URLSessionWebSocketTask) async {
        while !Task.isCancelled && lock.withLock({ connected }) {
            do {
                let message = try await ws.receive()
                let text: String
                switch message {
                case .string(let s):
                    text = s
                case .data(let d):
                    text = String(decoding: d, as: UTF8.self)
                @unknown default:
                    continue
                }
                await handleEvent(OpenAIRealtimeProtocol.parseServerEvent(text), ws: ws)
            } catch {
                if lock.withLock({ connected }) {
                    onEvent?(.error("OpenAI Realtime disconnected: \(error.localizedDescription)"))
                    onEvent?(.stateChanged(.error))
                }
                return
            }
        }
    }

    private func handleEvent(_ event: OpenAIRealtimeProtocol.ParsedEvent, ws: URLSessionWebSocketTask) async {
        switch event {
        case .sessionReady:
            onEvent?(.stateChanged(.idle))
        case .userSpeechStarted:
            let prevTools = lock.withLock { () -> Task<Void, Never>? in
                pendingToolCalls.removeAll()
                let t = toolExecutionTask
                toolExecutionTask = nil
                return t
            }
            prevTools?.cancel()
            onEvent?(.clearAudioPlayback)
            onEvent?(.stateChanged(.listening))
        case .userSpeechStopped:
            onEvent?(.stateChanged(.thinking))
        case .userTranscript(let text):
            onEvent?(.userTranscript(text))
        case .audioDelta(let pcm):
            onEvent?(.stateChanged(.speaking))
            onEvent?(.audioPCM16(pcm, sampleRate: 24_000))
        case .transcriptDelta(let delta):
            onEvent?(.assistantTranscriptDelta(delta))
        case .transcriptDone(let full):
            onEvent?(.assistantTranscriptCompleted(full))
        case .responseDone:
            let callsToRun = lock.withLock { () -> [OpenAIRealtimeProtocol.ToolCallRequest] in
                let batch = pendingToolCalls
                pendingToolCalls.removeAll()
                return batch
            }
            if callsToRun.isEmpty {
                onEvent?(.stateChanged(.idle))
            } else {
                onEvent?(.stateChanged(.acting))
                let prev = lock.withLock { () -> Task<Void, Never>? in
                    let old = toolExecutionTask
                    toolExecutionTask = Task.detached(priority: .userInitiated) { [weak self] in
                        await self?.executeToolBatch(callsToRun, ws: ws)
                    }
                    return old
                }
                prev?.cancel()
            }
        case .toolCall(let call):
            lock.withLock {
                if handledCallIds.insert(call.callId).inserted {
                    pendingToolCalls.append(call)
                }
            }
        case .serverError(let msg):
            onEvent?(.error(msg))
        case .ignored:
            break
        }
    }

    private func executeToolBatch(_ calls: [OpenAIRealtimeProtocol.ToolCallRequest], ws: URLSessionWebSocketTask) async {
        var outputPackets: [String] = []
        var responsePacket: String?
        for call in calls {
            guard !Task.isCancelled, lock.withLock({ connected }) else { return }
            let currentSettings = lock.withLock { settings }
            let result = await toolBridge.execute(
                name: call.name,
                argumentsJSON: call.argumentsJSON,
                enableMac: currentSettings.enableMacTools,
                enableCLI: currentSettings.enableCLIAgentTools)
            if let packets = try? OpenAIRealtimeProtocol.buildToolOutputJSON(callId: call.callId, output: result) {
                outputPackets.append(packets.item)
                responsePacket = packets.response
            }
        }
        guard !Task.isCancelled, lock.withLock({ connected }) else { return }
        for itemJSON in outputPackets {
            try? await ws.send(.string(itemJSON))
        }
        if let responsePacket {
            try? await ws.send(.string(responsePacket))
        }
    }
}

// MARK: - Gemini Live Protocol & Backend

public enum GeminiLiveProtocol {
    public struct FunctionCallItem: Equatable, Sendable {
        public let id: String
        public let name: String
        public let argsJSON: String
    }

    public struct ParsedBundle: Equatable, Sendable {
        public var setupComplete = false
        public var interrupted = false
        public var turnComplete = false
        public var userTranscript: String?
        public var assistantTranscriptDelta: String?
        public var audioChunks: [Data] = []
        public var functionCalls: [FunctionCallItem] = []
        public var errorMessage: String?
    }

    public static func websocketURL(apiKey: String) -> URL? {
        var components = URLComponents(
            string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        components?.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        return components?.url
    }

    public static func normalizedModelName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "models/gemini-2.5-flash-native-audio-preview-12-2025"
        }
        return trimmed.hasPrefix("models/") ? trimmed : "models/\(trimmed)"
    }

    public static func buildSetupJSON(
        settings: AvatarSettings,
        functionDeclarations: [[String: Any]]
    ) throws -> String {
        var setup: [String: Any] = [
            "model": normalizedModelName(settings.geminiModel),
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": [
                    "voiceConfig": [
                        "prebuiltVoiceConfig": [
                            "voiceName": settings.geminiVoice,
                        ],
                    ],
                ],
            ],
            "systemInstruction": [
                "parts": [
                    ["text": settings.personaInstructions],
                ],
            ],
            "inputAudioTranscription": [String: Any](),
            "outputAudioTranscription": [String: Any](),
        ]
        if !functionDeclarations.isEmpty {
            setup["tools"] = [
                ["functionDeclarations": functionDeclarations],
            ]
        }
        return try OpenAIRealtimeProtocol.encodeJSONObject(["setup": setup])
    }

    public static func buildAudioChunkJSON(_ pcm16At16k: Data) -> String {
        let encoded = pcm16At16k.base64EncodedString()
        return "{\"realtimeInput\":{\"audio\":{\"mimeType\":\"audio/pcm;rate=16000\",\"data\":\"\(encoded)\"}}}"
    }

    public static func buildTextTurnJSON(_ text: String) throws -> String {
        let payload: [String: Any] = [
            "clientContent": [
                "turns": [
                    [
                        "role": "user",
                        "parts": [["text": text]],
                    ],
                ],
                "turnComplete": true,
            ],
        ]
        return try OpenAIRealtimeProtocol.encodeJSONObject(payload)
    }

    public static func buildToolResponseJSON(responses: [(id: String, name: String, result: String)]) throws -> String {
        let items: [[String: Any]] = responses.map { entry in
            var dict: [String: Any] = [
                "name": entry.name,
                "response": ["result": entry.result],
            ]
            if !entry.id.isEmpty {
                dict["id"] = entry.id
            }
            return dict
        }
        return try OpenAIRealtimeProtocol.encodeJSONObject([
            "toolResponse": [
                "functionResponses": items,
            ],
        ])
    }

    public static func parseServerMessage(_ jsonText: String) -> ParsedBundle {
        var bundle = ParsedBundle()
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return bundle
        }

        if root["setupComplete"] != nil {
            bundle.setupComplete = true
        }
        if let err = root["error"] as? [String: Any], let msg = err["message"] as? String {
            bundle.errorMessage = msg
        }

        if let serverContent = root["serverContent"] as? [String: Any] {
            if serverContent["interrupted"] as? Bool == true {
                bundle.interrupted = true
            }
            if serverContent["turnComplete"] as? Bool == true {
                bundle.turnComplete = true
            }
            if let inputTrans = serverContent["inputTranscription"] as? [String: Any],
               let text = inputTrans["text"] as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                bundle.userTranscript = text
            }
            if let outputTrans = serverContent["outputTranscription"] as? [String: Any],
               let text = outputTrans["text"] as? String,
               !text.isEmpty
            {
                bundle.assistantTranscriptDelta = text
            }
            if let modelTurn = serverContent["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]]
            {
                for part in parts {
                    if let inline = part["inlineData"] as? [String: Any],
                       let b64 = inline["data"] as? String,
                       let pcm = Data(base64Encoded: b64),
                       !pcm.isEmpty
                    {
                        bundle.audioChunks.append(pcm)
                    }
                }
            }
        }

        if let toolCall = root["toolCall"] as? [String: Any],
           let calls = toolCall["functionCalls"] as? [[String: Any]]
        {
            for call in calls {
                guard let name = call["name"] as? String else { continue }
                let id = call["id"] as? String ?? ""
                let argsObj = call["args"] as? [String: Any] ?? [:]
                let argsJSON = (try? OpenAIRealtimeProtocol.encodeJSONObject(argsObj)) ?? "{}"
                bundle.functionCalls.append(FunctionCallItem(id: id, name: name, argsJSON: argsJSON))
            }
        }

        return bundle
    }
}

public final class GeminiLiveBackend: AvatarVoiceBackend, @unchecked Sendable {
    public let requiredMicSampleRate: Double = 16_000
    public var onEvent: (@Sendable (AvatarProviderEvent) -> Void)?

    private var settings: AvatarSettings
    private let apiKey: String
    private let toolBridge: AvatarToolBridge
    private let lock = NSLock()
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var connected = false
    private var setupReady = false
    private var pendingTextTurns: [String] = []
    /// Tool calls run here, off the receive loop, so a long Copilot CLI task doesn't hold up interruptions.
    private var toolTasks: [Task<Void, Never>] = []

    public init(settings: AvatarSettings, apiKey: String, toolBridge: AvatarToolBridge) {
        self.settings = settings
        self.apiKey = apiKey
        self.toolBridge = toolBridge
    }

    public func updateSettings(_ next: AvatarSettings) async {
        lock.withLock { settings = next }
    }

    public func connect() async throws {
        let currentSettings = lock.withLock { settings }
        guard !apiKey.isEmpty else {
            throw NSError(
                domain: "GeminiLive", code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Enter your Gemini API key in the Voice panel (or set GEMINI_API_KEY)."])
        }
        guard let url = GeminiLiveProtocol.websocketURL(apiKey: apiKey) else {
            throw NSError(
                domain: "GeminiLive", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini Live WebSocket URL."])
        }

        onEvent?(.stateChanged(.connecting))
        let urlSession = URLSession(configuration: .ephemeral)
        let ws = urlSession.webSocketTask(with: url)
        lock.withLock {
            self.session = urlSession
            self.socket = ws
            self.connected = true
            self.setupReady = false
            self.pendingTextTurns.removeAll()
        }
        ws.resume()

        let declarations = AvatarToolBridge.geminiFunctionDeclarations(
            enableMac: currentSettings.enableMacTools, enableCLI: currentSettings.enableCLIAgentTools)
        let setupJSON = try GeminiLiveProtocol.buildSetupJSON(
            settings: currentSettings, functionDeclarations: declarations)
        try await ws.send(.string(setupJSON))
        onEvent?(.statusBadge("Gemini Live · \(currentSettings.geminiVoice)"))

        let rx = Task<Void, Never>.detached(priority: .userInitiated) { [weak self] in
            await self?.receiveLoop(ws)
        }
        lock.withLock { receiveTask = rx }
    }

    public func disconnect() async {
        let (ws, urlSession, rx, tools): (URLSessionWebSocketTask?, URLSession?, Task<Void, Never>?, [Task<Void, Never>]) =
            lock.withLock {
                connected = false
                setupReady = false
                pendingTextTurns.removeAll()
                let parts = (socket, session, receiveTask, toolTasks)
                socket = nil
                session = nil
                receiveTask = nil
                toolTasks = []
                return parts
            }
        rx?.cancel()
        tools.forEach { $0.cancel() }
        ws?.cancel(with: .normalClosure, reason: nil)
        urlSession?.invalidateAndCancel()
    }

    public func sendMicPCM16(_ pcm16: Data, floatSamples: [Float], sampleRate: Double) {
        guard let ws = lock.withLock({ (connected && setupReady) ? socket : nil }), !pcm16.isEmpty else { return }
        ws.send(.string(GeminiLiveProtocol.buildAudioChunkJSON(pcm16))) { _ in }
    }

    public func sendUserText(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let state: (ws: URLSessionWebSocketTask?, queued: Bool) = lock.withLock {
            guard connected else { return (nil, false) }
            if setupReady {
                return (socket, false)
            } else {
                pendingTextTurns.append(trimmed)
                return (nil, true)
            }
        }
        guard state.ws != nil || state.queued else { return }
        onEvent?(.userTranscript(trimmed))
        onEvent?(.stateChanged(.thinking))
        if let ws = state.ws, let json = try? GeminiLiveProtocol.buildTextTurnJSON(trimmed) {
            try? await ws.send(.string(json))
        }
    }

    public func interruptAssistant() async {
        onEvent?(.clearAudioPlayback)
    }

    private func receiveLoop(_ ws: URLSessionWebSocketTask) async {
        var accumulatedAssistant = ""
        while !Task.isCancelled && lock.withLock({ connected }) {
            do {
                let message = try await ws.receive()
                let text: String
                switch message {
                case .string(let s):
                    text = s
                case .data(let d):
                    text = String(decoding: d, as: UTF8.self)
                @unknown default:
                    continue
                }

                let parsed = GeminiLiveProtocol.parseServerMessage(text)
                if parsed.setupComplete {
                    let queuedTurns = lock.withLock { () -> [String] in
                        setupReady = true
                        let queued = pendingTextTurns
                        pendingTextTurns.removeAll()
                        return queued
                    }
                    if queuedTurns.isEmpty {
                        onEvent?(.stateChanged(.idle))
                    } else {
                        for turn in queuedTurns {
                            if let json = try? GeminiLiveProtocol.buildTextTurnJSON(turn) {
                                try? await ws.send(.string(json))
                            }
                        }
                    }
                }
                if let errorMsg = parsed.errorMessage {
                    onEvent?(.error(errorMsg))
                }
                if parsed.interrupted {
                    accumulatedAssistant = ""
                    onEvent?(.userTranscriptCompleted)
                    onEvent?(.clearAudioPlayback)
                    onEvent?(.stateChanged(.listening))
                }
                if let userText = parsed.userTranscript {
                    onEvent?(.userTranscriptDelta(userText))
                }
                if let delta = parsed.assistantTranscriptDelta {
                    onEvent?(.userTranscriptCompleted)
                    accumulatedAssistant += delta
                    onEvent?(.assistantTranscriptDelta(delta))
                }
                for chunk in parsed.audioChunks {
                    onEvent?(.userTranscriptCompleted)
                    onEvent?(.stateChanged(.speaking))
                    onEvent?(.audioPCM16(chunk, sampleRate: 24_000))
                }
                if !parsed.functionCalls.isEmpty {
                    onEvent?(.userTranscriptCompleted)
                    onEvent?(.stateChanged(.acting))
                    let calls = parsed.functionCalls
                    let task = Task<Void, Never>.detached(priority: .userInitiated) { [weak self] in
                        await self?.runTools(calls, ws)
                    }
                    let keep = lock.withLock { () -> Bool in
                        guard connected else { return false }
                        toolTasks.append(task)
                        return true
                    }
                    if !keep {
                        task.cancel()
                    }
                }
                if parsed.turnComplete {
                    onEvent?(.userTranscriptCompleted)
                    if !accumulatedAssistant.isEmpty {
                        onEvent?(.assistantTranscriptCompleted(accumulatedAssistant.trimmingCharacters(in: .whitespacesAndNewlines)))
                        accumulatedAssistant = ""
                    }
                    onEvent?(.stateChanged(.idle))
                }
            } catch {
                if lock.withLock({ connected }) {
                    onEvent?(.error("Gemini Live disconnected: \(error.localizedDescription)"))
                    onEvent?(.stateChanged(.error))
                }
                return
            }
        }
    }

    /// Runs one `toolCall` message's calls with the current tool permissions and answers them together, unless the
    /// session ended (or was cancelled) meanwhile.
    private func runTools(_ calls: [GeminiLiveProtocol.FunctionCallItem], _ ws: URLSessionWebSocketTask) async {
        var responses: [(id: String, name: String, result: String)] = []
        for call in calls {
            guard !Task.isCancelled else { return }
            let currentSettings = lock.withLock { settings }
            let res = await toolBridge.execute(
                name: call.name,
                argumentsJSON: call.argsJSON,
                enableMac: currentSettings.enableMacTools,
                enableCLI: currentSettings.enableCLIAgentTools)
            responses.append((id: call.id, name: call.name, result: res))
        }

        guard !Task.isCancelled, lock.withLock({ connected && socket === ws }),
              let reply = try? GeminiLiveProtocol.buildToolResponseJSON(responses: responses)
        else { return }
        try? await ws.send(.string(reply))
    }
}

// MARK: - Supervised Local VibeVoice-Realtime-0.5B Sidecar + Local Voice Backend

public final class VibeVoiceSidecarSupervisor: @unchecked Sendable {
    public enum Status: Equatable, Sendable {
        case stopped
        case installing(String)
        case starting
        case ready(port: Int, device: String)
        case fallbackSystemVoice(String)
    }

    /// Lifeline pipe supervisor (matching `LlamaBrain`'s `ServerSupervisor`) so `vibevoice_sidecar.py` never outlives
    /// `Voice Assistant`, even on SIGKILL or crash.
    private static let watchdogScript = """
        exec 3<&0 </dev/null
        "$@" 3<&- >/dev/null 2>&1 &
        server=$!
        { while read -r _ <&3; do :; done; kill -s KILL "$server" 2>/dev/null; } >/dev/null &
        watcher=$!
        exec 3<&-
        echo "$server"
        exec >/dev/null
        wait "$server"
        status=$?
        kill -s KILL "$watcher" 2>/dev/null
        exit "$status"
        """

    private let paths: AppPaths
    private let lock = NSLock()
    private var shellProcess: Process?
    private var lifelineWrite: FileHandle?
    private var startupTask: Task<Status, Never>?
    private var generation: UInt64 = 0
    private var hasCachedRuntime = false
    private var cachedRuntime: (python: String, voicesDir: String?)?
    private var port: Int = 0
    private var authToken: String = ""
    private var currentStatus: Status = .stopped

    public var onStatusChanged: (@Sendable (Status) -> Void)?

    public init(paths: AppPaths) {
        self.paths = paths
    }

    deinit {
        stop()
    }

    public var status: Status {
        lock.withLock { currentStatus }
    }

    public func invalidateRuntimeCache() {
        lock.withLock {
            hasCachedRuntime = false
            cachedRuntime = nil
        }
    }

    /// Discovers a Python interpreter that already has `vibevoice` installed (managed folder first, then read-only
    /// user environments). Cached after first lookup so UI status checks never repeat slow Python imports.
    public func discoverPythonWithVibeVoice() -> (python: String, voicesDir: String?)? {
        if let cached = lock.withLock({ hasCachedRuntime ? Optional(cachedRuntime) : nil }) {
            return cached
        }

        let managedPython = (paths.avatarFolder as NSString).appendingPathComponent("vibevoice-venv/bin/python")
        let managedPython3 = (paths.avatarFolder as NSString).appendingPathComponent("vibevoice-venv/bin/python3")
        let managedVoices = (paths.avatarFolder as NSString)
            .appendingPathComponent("VibeVoice/demo/voices/streaming_model")

        let home = NSHomeDirectory()
        let existingPython = (home as NSString).appendingPathComponent(".copilot-cli-avatar/vibevoice-venv/bin/python")
        let existingPython3 = (home as NSString).appendingPathComponent(".copilot-cli-avatar/vibevoice-venv/bin/python3")
        let existingVoices = (home as NSString)
            .appendingPathComponent(".copilot-cli-avatar/VibeVoice/demo/voices/streaming_model")

        let managedVoiceDir = FileManager.default.fileExists(atPath: managedVoices) ? managedVoices : nil
        let existingVoiceDir = FileManager.default.fileExists(atPath: existingVoices) ? existingVoices : nil
        let candidates: [(String, String?)] = [
            (managedPython, managedVoiceDir),
            (managedPython3, managedVoiceDir),
            (existingPython, existingVoiceDir),
            (existingPython3, existingVoiceDir),
            ("/opt/homebrew/bin/python3", nil),
            ("/usr/local/bin/python3", nil),
        ]

        var resolved: (python: String, voicesDir: String?)?
        for (python, voices) in candidates where FileManager.default.isExecutableFile(atPath: python) {
            if Self.canImportVibeVoice(python: python) {
                resolved = (python, voices)
                break
            }
        }
        lock.withLock {
            hasCachedRuntime = true
            cachedRuntime = resolved
        }
        return resolved
    }

    public func ensureStarted() async -> Status {
        enum StartupDecision {
            case alreadyReady(Status)
            case join(Task<Status, Never>)
            case launch(Task<Status, Never>)
        }

        let decision: StartupDecision = lock.withLock {
            if case .ready = currentStatus {
                return .alreadyReady(currentStatus)
            }
            if let existingTask = startupTask {
                return .join(existingTask)
            }
            let expectedGen = generation
            let task = Task.detached(priority: .userInitiated) { [weak self] () -> Status in
                guard let self else {
                    return .stopped
                }
                return await self.performStartup(expectedGeneration: expectedGen)
            }
            startupTask = task
            return .launch(task)
        }

        switch decision {
        case .alreadyReady(let status):
            return status
        case .join(let task), .launch(let task):
            return await task.value
        }
    }

    private func performStartup(expectedGeneration: UInt64) async -> Status {
        defer {
            lock.withLock {
                if generation == expectedGeneration {
                    startupTask = nil
                }
            }
        }

        guard let runtime = discoverPythonWithVibeVoice() else {
            let fallback = Status.fallbackSystemVoice("VibeVoice-0.5B runtime not installed yet — using macOS Neural Voice")
            _ = updateStatusIfCurrent(fallback, expectedGeneration: expectedGeneration)
            return fallback
        }

        guard let scriptPath = Self.locateSidecarScript() else {
            let fallback = Status.fallbackSystemVoice("vibevoice_sidecar.py missing — using macOS Neural Voice")
            _ = updateStatusIfCurrent(fallback, expectedGeneration: expectedGeneration)
            return fallback
        }

        guard let chosenPort = Self.allocateFreeLocalPort() else {
            let fallback = Status.fallbackSystemVoice("Couldn't allocate localhost port — using macOS Neural Voice")
            _ = updateStatusIfCurrent(fallback, expectedGeneration: expectedGeneration)
            return fallback
        }

        guard updateStatusIfCurrent(.starting, expectedGeneration: expectedGeneration) else {
            return .stopped
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")

        let lifeline = Pipe()
        for handle in [lifeline.fileHandleForReading, lifeline.fileHandleForWriting] {
            _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC)
        }

        var args = ["-c", Self.watchdogScript, "vibevoice-supervisor", runtime.python, scriptPath,
                    "--host", "127.0.0.1", "--port", "\(chosenPort)", "--api-key", token]
        if let voicesDir = runtime.voicesDir {
            args.append(contentsOf: ["--voices-dir", voicesDir])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = args
        proc.standardInput = lifeline
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            try? lifeline.fileHandleForReading.close()
        } catch {
            try? lifeline.fileHandleForReading.close()
            try? lifeline.fileHandleForWriting.close()
            let fallback = Status.fallbackSystemVoice("Couldn't launch VibeVoice sidecar — using macOS Neural Voice")
            _ = updateStatusIfCurrent(fallback, expectedGeneration: expectedGeneration)
            return fallback
        }

        let installed = lock.withLock { () -> Bool in
            guard generation == expectedGeneration else { return false }
            self.shellProcess = proc
            self.lifelineWrite = lifeline.fileHandleForWriting
            self.port = chosenPort
            self.authToken = token
            return true
        }
        if !installed {
            try? lifeline.fileHandleForWriting.close()
            if proc.isRunning { proc.terminate() }
            return .stopped
        }

        // Poll /health for up to 45 seconds while MPS compiles & loads VibeVoice-Realtime-0.5B
        let url = URL(string: "http://127.0.0.1:\(chosenPort)/health")!
        for _ in 0..<90 {
            if Task.isCancelled || !proc.isRunning {
                break
            }
            let stillCurrent = lock.withLock { generation == expectedGeneration }
            if !stillCurrent {
                break
            }
            var req = URLRequest(url: url, timeoutInterval: 1.5)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let (data, response) = try? await URLSession.shared.data(for: req),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["status"] as? String == "ok"
            {
                let device = (json["device"] as? String ?? "mps").uppercased()
                let ready = Status.ready(port: chosenPort, device: device)
                if updateStatusIfCurrent(ready, expectedGeneration: expectedGeneration) {
                    return ready
                }
                return .stopped
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        let shouldCleanUp = lock.withLock { generation == expectedGeneration }
        if shouldCleanUp {
            try? lifeline.fileHandleForWriting.close()
            if proc.isRunning { proc.terminate() }
            lock.withLock {
                if generation == expectedGeneration {
                    shellProcess = nil
                    lifelineWrite = nil
                    port = 0
                    authToken = ""
                }
            }
            let fallback = Status.fallbackSystemVoice("VibeVoice-0.5B timed out starting — using macOS Neural Voice")
            _ = updateStatusIfCurrent(fallback, expectedGeneration: expectedGeneration)
            return fallback
        }
        return .stopped
    }

    /// Streams 24 kHz mono PCM16 chunks from the running VibeVoice-Realtime-0.5B sidecar.
    public func streamSpeech(
        text: String,
        voice: String,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> Bool {
        let info: (Int, String)? = lock.withLock {
            guard case .ready(let p, _) = currentStatus else { return nil }
            return (p, authToken)
        }
        guard let (activePort, token) = info,
              let url = URL(string: "http://127.0.0.1:\(activePort)/speak")
        else {
            return false
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = ["text": text, "voice": voice, "cfg_scale": 1.5, "steps": 5]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            return false
        }

        var buffer = Data()
        buffer.reserveCapacity(4800)
        var emittedAny = false
        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            // Flush every ~100 ms (4,800 bytes = 2,400 Int16 samples at 24 kHz)
            if buffer.count >= 4800 {
                emittedAny = true
                onChunk(buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            if buffer.count % 2 == 1 {
                buffer.removeLast()
            }
            if !buffer.isEmpty {
                emittedAny = true
                onChunk(buffer)
            }
        }
        return emittedAny
    }

    /// Installs an isolated VibeVoice-Realtime-0.5B Python environment inside `AppPaths.avatarFolder` for Macs that
    /// don't already have VibeVoice installed.
    public func installManagedRuntime() async throws {
        updateStatus(.installing("Setting up VibeVoice-Realtime-0.5B Python runtime…"))
        try FileManager.default.createDirectory(atPath: paths.avatarFolder, withIntermediateDirectories: true)
        let repoDir = (paths.avatarFolder as NSString).appendingPathComponent("VibeVoice")
        let venvDir = (paths.avatarFolder as NSString).appendingPathComponent("vibevoice-venv")

        let setupCmd = """
            set -e
            if [ ! -d "\(repoDir)" ]; then
              git clone --depth 1 https://github.com/microsoft/VibeVoice.git "\(repoDir)"
            fi
            if [ ! -x "\(venvDir)/bin/python" ]; then
              python3 -m venv "\(venvDir)"
            fi
            "\(venvDir)/bin/pip" install --quiet --upgrade pip
            "\(venvDir)/bin/pip" install --quiet -e "\(repoDir)"
            "\(venvDir)/bin/python" -c "from huggingface_hub import snapshot_download; snapshot_download('microsoft/VibeVoice-Realtime-0.5B')"
            """
        try await Self.runShellSetup(setupCmd)
        invalidateRuntimeCache()
        _ = await ensureStarted()
    }

    public func stop() {
        let (proc, pipe, inflight): (Process?, FileHandle?, Task<Status, Never>?) = lock.withLock {
            generation &+= 1
            let current = (shellProcess, lifelineWrite, startupTask)
            shellProcess = nil
            lifelineWrite = nil
            startupTask = nil
            port = 0
            authToken = ""
            currentStatus = .stopped
            return current
        }
        inflight?.cancel()
        try? pipe?.close()
        if let proc, proc.isRunning {
            proc.terminate()
        }
        onStatusChanged?(.stopped)
    }

    private func updateStatus(_ next: Status) {
        lock.withLock { currentStatus = next }
        onStatusChanged?(next)
    }

    @discardableResult
    private func updateStatusIfCurrent(_ next: Status, expectedGeneration: UInt64) -> Bool {
        let applied = lock.withLock { () -> Bool in
            guard generation == expectedGeneration else { return false }
            currentStatus = next
            return true
        }
        if applied {
            onStatusChanged?(next)
        }
        return applied
    }

    private static func locateSidecarScript() -> String? {
        if let bundled = Bundle.main.path(forResource: "vibevoice_sidecar", ofType: "py"),
           FileManager.default.fileExists(atPath: bundled)
        {
            return bundled
        }
        let cwdCandidate = (FileManager.default.currentDirectoryPath as NSString)
            .appendingPathComponent("scripts/vibevoice_sidecar.py")
        if FileManager.default.fileExists(atPath: cwdCandidate) {
            return cwdCandidate
        }
        let sourceRelative = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/vibevoice_sidecar.py").path
        if FileManager.default.fileExists(atPath: sourceRelative) {
            return sourceRelative
        }
        return nil
    }

    private static func canImportVibeVoice(python: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: python)
        proc.arguments = ["-c", "import vibevoice, torch"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func allocateFreeLocalPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else { return nil }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private static func runShellSetup(_ command: String) async throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", command]
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe

        let errBuffer = Locked(Data())
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                errBuffer.update { data in
                    if data.count < 65_536 { data.append(chunk) }
                }
            }
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumed = Locked(false)
                let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                    guard !resumed.exchange(true) else { return }
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(with: result)
                }

                proc.terminationHandler = { finished in
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    let tail = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = errBuffer.update { data -> Data in
                        if !tail.isEmpty && data.count < 65_536 { data.append(tail) }
                        return data
                    }
                    let errText = String(data: errData, encoding: .utf8) ?? ""
                    if finished.terminationStatus == 0 {
                        finish(.success(()))
                    } else {
                        finish(.failure(
                            NSError(
                                domain: "VibeVoiceSetup", code: Int(finished.terminationStatus),
                                userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? "VibeVoice setup failed." : errText])))
                    }
                }
                do {
                    try proc.run()
                } catch {
                    finish(.failure(error))
                }
            }
        } onCancel: {
            if proc.isRunning {
                proc.terminate()
            }
        }
    }
}

/// Local Option-C backend: local Whisper + UtteranceSegmenter hearing -> local Mac/Board/CLI/Brain response ->
/// local `microsoft/VibeVoice-Realtime-0.5B` (24 kHz MPS) with automatic macOS neural voice fallback.
public final class LocalVibeVoiceBackend: AvatarVoiceBackend, @unchecked Sendable {
    public let requiredMicSampleRate: Double = 16_000
    public var onEvent: (@Sendable (AvatarProviderEvent) -> Void)?
    /// Returns true while speaker output (or acoustic room tail) is active so mic bleed isn't self-transcribed.
    public var isSpeakerActive: (@Sendable () -> Bool)?

    private var settings: AvatarSettings
    private let paths: AppPaths
    private let toolBridge: AvatarToolBridge
    private let sidecar: VibeVoiceSidecarSupervisor
    private let replies: AvatarReplyService?
    /// Runs a request as a Jarvis command (`AssistantHost.runAvatarRequest`); nil without one.
    private let runCommand: (@Sendable (String, Bool) async -> AvatarRequestOutcome?)?
    /// Jarvis waits for an answer ("yes", "the second one") to what it asked during a request.
    private let jarvisAwaitsAnswer: (@Sendable () -> Bool)?
    /// Settings › Speed is Fast: an action that couldn't be done is said so at once, never handed to Copilot CLI
    /// (9 to 13 s).
    private let fastMode: Bool
    private let segmenter: UtteranceSegmenter
    private static let segmenterOptions = SegmenterOptions(endSilenceMs: 650)
    private let segmenterLock = NSLock()
    private let stateLock = NSLock()

    private var whisperModel: SpeechModel?
    private var speechDetector: SpeechDetecting?
    private var modelLoadTask: Task<Void, Never>?
    private var activeTurnTask: Task<Void, Never>?
    private var fallbackSynthesizer: AVSpeechSynthesizer?
    private var fallbackSynthStopped: Locked<Bool>?
    private var fallbackSynthFinish: (@Sendable () -> Void)?
    private var history: [(role: String, text: String)] = []
    private var isConnected = false
    /// The last exchange (the session started, something was answered, or a reply finished), as system uptime.
    private var lastExchangeAt: TimeInterval = 0
    private var conversationActive = false
    private var conversationTimer: DispatchWorkItem?
    private var turnSerial = 0
    /// When the utterance being heard now started (system uptime); nil between utterances.
    private var speechStartedAt: TimeInterval?

    public init(
        settings: AvatarSettings,
        paths: AppPaths,
        toolBridge: AvatarToolBridge,
        sidecar: VibeVoiceSidecarSupervisor,
        replies: AvatarReplyService? = nil,
        runCommand: (@Sendable (String, Bool) async -> AvatarRequestOutcome?)? = nil,
        jarvisAwaitsAnswer: (@Sendable () -> Bool)? = nil,
        fastMode: Bool = false
    ) {
        self.settings = settings
        self.paths = paths
        self.toolBridge = toolBridge
        self.sidecar = sidecar
        self.replies = replies
        self.runCommand = runCommand
        self.jarvisAwaitsAnswer = jarvisAwaitsAnswer
        self.fastMode = fastMode
        self.segmenter = UtteranceSegmenter(Self.segmenterOptions)
        wireSegmenter()
    }

    public func updateSettings(_ next: AvatarSettings) async {
        stateLock.withLock { settings = next }
    }

    public func connect() async throws {
        onEvent?(.stateChanged(.connecting))
        stateLock.withLock { isConnected = true }

        // Load local Whisper + Silero VAD off @MainActor so session startup never freezes the UI
        let loadTask = Task<Void, Never>.detached(priority: .userInitiated) { [weak self] in
            self?.loadLocalSpeechModelsIfPresent()
        }
        stateLock.withLock { modelLoadTask = loadTask }
        replies?.prewarm(enableCLI: stateLock.withLock { settings.enableCLIAgentTools })
        noteExchange()

        // Start VibeVoice-Realtime-0.5B in the background so UI becomes interactive right away
        onEvent?(.statusBadge("Local · Warming VibeVoice-0.5B…"))
        onEvent?(.stateChanged(.idle))

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let st = await self.sidecar.ensureStarted()
            guard self.stateLock.withLock({ self.isConnected }) else { return }
            switch st {
            case .ready(_, let device):
                self.onEvent?(.statusBadge("Local · VibeVoice-0.5B (\(device))"))
            case .fallbackSystemVoice:
                self.onEvent?(.statusBadge("Local · macOS Neural Voice"))
            default:
                break
            }
        }
    }

    public func disconnect() async {
        let (turn, loadTask, modelsToClose): (Task<Void, Never>?, Task<Void, Never>?, (SpeechModel?, SpeechDetecting?)) = stateLock.withLock {
            isConnected = false
            conversationTimer?.cancel()
            conversationTimer = nil
            conversationActive = false
            speechStartedAt = nil
            let existingTurn = activeTurnTask
            let existingLoad = modelLoadTask
            let models = (whisperModel, speechDetector)
            activeTurnTask = nil
            modelLoadTask = nil
            whisperModel = nil
            speechDetector = nil
            return (existingTurn, existingLoad, models)
        }
        loadTask?.cancel()
        turn?.cancel()
        await stopFallbackSynth()
        segmenterLock.withLock { segmenter.reset() }
        Task.detached(priority: .utility) {
            modelsToClose.0?.close()
            modelsToClose.1?.close()
        }
    }

    public func sendMicPCM16(_ pcm16: Data, floatSamples: [Float], sampleRate: Double) {
        guard stateLock.withLock({ isConnected }), !floatSamples.isEmpty else { return }
        if isSpeakerActive?() == true {
            // Suppress speaker echo / room tail from entering UtteranceSegmenter; genuine user barge-in is handled by
            // AvatarAudioPipeline's energy detector, which interrupts playback and clears isSpeakerActive immediately.
            return
        }
        let samples16k = abs(sampleRate - 16_000) < 1.0
            ? floatSamples
            : AvatarPCM.resample(floatSamples, from: sampleRate, to: 16_000)
        segmenterLock.withLock {
            segmenter.push(samples16k)
        }
    }

    public func sendUserText(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        startTurn(for: trimmed)
    }

    public func interruptAssistant() async {
        let running = stateLock.withLock { () -> Task<Void, Never>? in
            let current = activeTurnTask
            activeTurnTask = nil
            return current
        }
        running?.cancel()
        await stopFallbackSynth()
        onEvent?(.clearAudioPlayback)
        onEvent?(.stateChanged(.listening))
    }

    private func wireSegmenter() {
        segmenter.onSpeechStarted = { [weak self] in
            guard let self, self.stateLock.withLock({ self.isConnected }) else { return }
            // Speech that starts within the window counts, however long it goes on; noise that turns out not to be
            // speech doesn't extend the window (only an answered utterance does).
            self.stateLock.withLock {
                self.speechStartedAt = ProcessInfo.processInfo.systemUptime
            }
            self.onEvent?(.stateChanged(.listening))
        }
        segmenter.onUtteranceReady = { [weak self] utterance in
            guard let self else { return }
            let samples = utterance.samples
            let startedAt = self.stateLock.withLock { () -> TimeInterval? in
                let started = self.speechStartedAt
                self.speechStartedAt = nil
                return started
            }
            Task.detached(priority: .userInitiated) {
                await self.transcribeAndRespond(samples, startedAt: startedAt)
            }
        }
    }

    private func loadLocalSpeechModelsIfPresent() {
        guard stateLock.withLock({ isConnected }) else { return }
        let modelStoreFolders = [paths.models] + paths.sharedModels
        let whisperFile = "ggml-small.en-q8_0.bin"
        let vadFile = "ggml-silero-v6.2.0.bin"
        let speech = WhisperSpeech()
        let options = WhisperOptions(threads: 4, audioContextSize: 512, prompt: nil, maxTokens: 0)

        if let whisperPath = modelStoreFolders
            .map({ ($0 as NSString).appendingPathComponent(whisperFile) })
            .first(where: { FileManager.default.fileExists(atPath: $0) }),
           let loaded = try? speech.loadModel(at: whisperPath, options: options)
        {
            let keep = stateLock.withLock { () -> Bool in
                guard isConnected else { return false }
                whisperModel = loaded
                return true
            }
            if !keep {
                loaded.close()
                return
            }
        }

        if let vadPath = modelStoreFolders
            .map({ ($0 as NSString).appendingPathComponent(vadFile) })
            .first(where: { FileManager.default.fileExists(atPath: $0) }),
           let vad = try? speech.loadDetector(at: vadPath)
        {
            stateLock.withLock {
                if isConnected {
                    speechDetector = vad
                }
            }
        }
    }

    private func transcribeAndRespond(_ samples16k: [Float], startedAt: TimeInterval? = nil) async {
        guard stateLock.withLock({ isConnected }) else { return }
        if let loadTask = stateLock.withLock({ modelLoadTask }) {
            await loadTask.value
        }
        guard stateLock.withLock({ isConnected }) else { return }
        if let detector = stateLock.withLock({ speechDetector }),
           let regions = try? detector.detect(samples16k),
           regions.isEmpty
        {
            onEvent?(.stateChanged(.idle))
            return
        }
        guard let model = stateLock.withLock({ whisperModel }) else {
            onEvent?(.error("Whisper speech model is still downloading in Home/Settings — type below or wait a moment."))
            onEvent?(.stateChanged(.idle))
            return
        }

        let heardAt = ProcessInfo.processInfo.systemUptime
        guard let result = try? model.transcribe(samples16k) else {
            onEvent?(.stateChanged(.idle))
            return
        }

        Log.info("avatar heard: audio=\(samples16k.count / 16)ms asr=\(Self.ms(since: heardAt))ms")
        // Sound labels ("[BLANK_AUDIO]") and fillers ("Uh…") aren't something said to Jarvis.
        guard let heard = AvatarSpeech.meaningful(result.text), !AssistantHost.isHallucination(heard) else {
            onEvent?(.stateChanged(.idle))
            return
        }

        // Conversation mode: anything is answered within `conversationWindow` of the last exchange; after that only
        // "Hey Jarvis …". What isn't answered doesn't interrupt a reply in progress.
        let afterWake = AvatarSpeech.afterWakePhrase(heard)
        guard afterWake != nil || isInConversation(startedAt: startedAt) else {
            Log.info("avatar: not addressed (say “Hey Jarvis” to talk)")
            let busy = stateLock.withLock { activeTurnTask != nil }
            if !busy {
                onEvent?(.stateChanged(.idle))
            }
            return
        }

        noteExchange()
        if let afterWake, afterWake.isEmpty {
            // "Hey Jarvis" alone: conversation mode is on again; nothing else to answer.
            onEvent?(.userTranscript(heard))
            onEvent?(.stateChanged(.listening))
            return
        }

        startTurn(for: afterWake ?? heard)
    }

    /// The reply finished playing: the conversation window starts again from now.
    public func playbackFinished() {
        noteExchange()
    }

    /// Anything said is answered when it started within the window, while a turn runs, or while the reply still plays.
    private func isInConversation(startedAt: TimeInterval?) -> Bool {
        let (open, busy) = stateLock.withLock { () -> (Bool, Bool) in
            let window = AvatarSpeech.conversationWindow
            // An utterance that started in time counts even if the window lapsed while it was transcribed.
            let open = startedAt.map { $0 - lastExchangeAt <= window }
                ?? (conversationActive && ProcessInfo.processInfo.systemUptime - lastExchangeAt <= window)
            return (open, activeTurnTask != nil)
        }
        return open || busy || (isSpeakerActive?() ?? false)
    }

    /// An exchange happened: conversation mode is on for `AvatarSpeech.conversationWindow` from now.
    private func noteExchange() {
        let state: (Bool, DispatchWorkItem)? = stateLock.withLock {
            guard isConnected else { return nil }
            lastExchangeAt = ProcessInfo.processInfo.systemUptime
            conversationTimer?.cancel()
            let timer = DispatchWorkItem { [weak self] in self?.conversationLapsed() }
            conversationTimer = timer
            let was = conversationActive
            conversationActive = true
            return (was, timer)
        }
        guard let (wasActive, timer) = state else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + AvatarSpeech.conversationWindow + 0.2, execute: timer)
        if !wasActive {
            onEvent?(.conversation(active: true))
        }
    }

    private func conversationLapsed() {
        if isSpeakerActive?() ?? false {
            // Still speaking: the window starts once the reply has played (`playbackFinished`).
            noteExchange()
            return
        }

        // A too-short sound is dropped by the segmenter without an utterance: a start older than the longest
        // utterance is stale.
        let longest = TimeInterval(Self.segmenterOptions.maxUtteranceMs) / 1000 + 2
        let talking = stateLock.withLock {
            // Only speech that started inside the window can still be answered, so only it holds the window open.
            isConnected && speechStartedAt.map {
                ProcessInfo.processInfo.systemUptime - $0 < longest
                    && $0 - lastExchangeAt <= AvatarSpeech.conversationWindow
            } ?? false
        }
        if talking {
            // Someone is talking: wait for the utterance (it's answered if it started in time) before lapsing.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.conversationLapsed()
            }
            return
        }

        let lapsed: Bool = stateLock.withLock {
            guard isConnected, conversationActive, activeTurnTask == nil,
                  ProcessInfo.processInfo.systemUptime - lastExchangeAt >= AvatarSpeech.conversationWindow
            else { return false }
            conversationActive = false
            return true
        }
        if lapsed {
            onEvent?(.conversation(active: false))
        }
    }

    private func startTurn(for userText: String) {
        let previous = stateLock.withLock { () -> Task<Void, Never>? in
            let old = activeTurnTask
            turnSerial += 1
            let serial = turnSerial
            let task = Task<Void, Never>.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.runTurn(userText: userText)
                // The turn is over: a quiet spell can now end conversation mode.
                self.stateLock.withLock {
                    if self.turnSerial == serial {
                        self.activeTurnTask = nil
                    }
                }
                self.noteExchange()
            }
            activeTurnTask = task
            return old
        }
        previous?.cancel()
    }

    private func runTurn(userText: String) async {
        onEvent?(.clearAudioPlayback)
        onEvent?(.userTranscript(userText))
        onEvent?(.stateChanged(.thinking))

        let currentSettings = stateLock.withLock { settings }
        let replyStarted = ProcessInfo.processInfo.systemUptime
        let reply: String
        let source: String
        let command = AvatarToolBridge.command(from: userText)
        let canAct = currentSettings.enableMacTools && runCommand != nil
        var jarvis: AvatarRequestOutcome?
        var direct: AvatarToolBridge.DirectIntentResult?
        var failure: String?
        if canAct, let runCommand, jarvisAwaitsAnswer?() ?? false {
            // Jarvis asked something: this answers it ("yes", "the second one"), or, being anything else, drops the
            // question, as "Hey Jarvis" does.
            jarvis = await runCommand(command, AvatarSpeech.looksLikeAction(command))
            guard !Task.isCancelled, stateLock.withLock({ isConnected }) else { return }
        }

        if jarvis == nil || jarvis == .notACommand {
            direct = await toolBridge.handleDirectLocalIntent(userText, enableMac: currentSettings.enableMacTools)
            if case .failed(let why) = direct {
                failure = why
            }

            let handled = direct.map { if case .handled = $0 { true } else { false } } ?? false
            // Jarvis's own commands and AI planner for what sounds like an action (plain chat never waits on them):
            // what's reported done is real.
            if !handled, jarvis == nil, canAct, let runCommand,
               failure != nil || AvatarSpeech.looksLikeAction(command) {
                onEvent?(.replySource("Jarvis"))
                jarvis = await runCommand(command, true)
                guard !Task.isCancelled, stateLock.withLock({ isConnected }) else { return }
            }
        }

        if case .failed(let why) = jarvis {
            failure = why
        }

        if case .handled(let directToolReply) = direct {
            reply = directToolReply
            source = "action"
        } else if case .done(let what) = jarvis {
            reply = what
            source = "jarvis"
        } else if case .asking(let question) = jarvis {
            // Jarvis waits for "yes", "no" or a choice before going on: the avatar asks.
            reply = question
            source = "jarvis-asking"
        } else if let why = failure {
            // An action that couldn't be done isn't handed to the chat brain to pretend.
            let retried = await replyToFailedAction(userText, why, currentSettings)
            reply = retried.0
            source = retried.1
        } else if let replies {
            let past = stateLock.withLock { history }
            let toCLI = currentSettings.enableCLIAgentTools && AvatarReplyRouter.wantsCopilotCLI(userText)
            onEvent?(.replySource(toCLI ? "Copilot CLI" : "Local brain"))
            let answer = await replies.reply(to: userText, history: past, settings: currentSettings)
            reply = answer.text
            source = answer.source.rawValue
        } else {
            reply = await generateConversationalReply(for: userText)
            source = "copilot-once"
        }

        Log.info("avatar reply: source=\(source) ms=\(Self.ms(since: replyStarted))")
        let speechStarted = ProcessInfo.processInfo.systemUptime
        let firstAudio = Locked(false)

        guard !Task.isCancelled, stateLock.withLock({ isConnected }) else { return }

        stateLock.withLock {
            history.append((role: "user", text: userText))
            history.append((role: "assistant", text: reply))
            if history.count > 12 {
                history.removeFirst(history.count - 12)
            }
        }

        onEvent?(.assistantTranscriptDelta(reply))
        onEvent?(.assistantTranscriptCompleted(reply))
        onEvent?(.stateChanged(.speaking))

        // Try streaming via local VibeVoice-Realtime-0.5B on MPS first; fall back to macOS neural voice if unavailable
        let voicePreset = stateLock.withLock { settings.vibeVoicePreset }
        var spokeViaVibeVoice = false
        if Self.isWarmingUp(sidecar.status) {
            // VibeVoice is still loading (about 10–45 s after the session starts): wait for it rather than speak in
            // the robotic macOS voice; only a VibeVoice that can't start falls back to it.
            onEvent?(.replySource("warming up the voice"))
            onEvent?(.stateChanged(.thinking))
            let ready = await sidecar.ensureStarted()
            Log.info("avatar speech: waited for vibevoice (\(Self.isWarmingUp(ready) ? "still loading" : "done"))")
            guard !Task.isCancelled, stateLock.withLock({ isConnected }) else { return }
            onEvent?(.stateChanged(.speaking))
        }

        if case .ready = sidecar.status {
            do {
                spokeViaVibeVoice = try await sidecar.streamSpeech(
                    text: reply,
                    voice: voicePreset
                ) { [weak self] pcmChunk in
                    guard let self, !Task.isCancelled, self.stateLock.withLock({ self.isConnected }) else { return }
                    if !firstAudio.exchange(true) {
                        Log.info("avatar speech: engine=vibevoice first-audio=\(Self.ms(since: speechStarted))ms")
                    }
                    self.onEvent?(.audioPCM16(pcmChunk, sampleRate: 24_000))
                }
            } catch {
                if Task.isCancelled { return }
                spokeViaVibeVoice = false
            }
        }

        if !spokeViaVibeVoice && !Task.isCancelled && stateLock.withLock({ isConnected }) {
            Log.info("avatar speech: engine=system")
            await speakWithMacNeuralFallback(reply)
        }

        if !Task.isCancelled && stateLock.withLock({ isConnected }) {
            onEvent?(.stateChanged(.idle))
        }
    }

    /// Copilot CLI does what a quick action couldn't ("open the Edge browser"), with the conversation so far; without
    /// it, or when it fails, the chat brain answers knowing the action wasn't done (so it doesn't claim it was), and
    /// without a brain the reply says why.
    private func retryWithCopilot(
        _ userText: String, _ why: String, _ settings: AvatarSettings
    ) async -> (String, String) {
        let honest = "Sorry, I couldn't do that. \(why)"
        guard let replies else { return (honest, "action-failed") }
        let past = stateLock.withLock { history }
        if settings.enableCLIAgentTools {
            onEvent?(.replySource("Copilot CLI"))
            let prompt = AvatarReplyService.cliPrompt(userText, past, settings) + """

                Jarvis couldn't do this itself (\(why)). If it's something to do on this Mac, such as opening an app or                 a website, do it now and say what you did; otherwise just answer.
                """
            if let (text, source) = try? await replies.askCopilot(prompt) {
                let spoken = AvatarReplyService.spoken(text)
                if !spoken.isEmpty {
                    return (spoken, source.rawValue)
                }
            }
        }

        guard !Task.isCancelled else { return (honest, "action-failed") }
        var chatOnly = settings
        chatOnly.enableCLIAgentTools = false
        onEvent?(.replySource("Local brain"))
        let note = " (Jarvis couldn't do this: \(why) Say so honestly; don't claim it was done.)"
        let answer = await replies.reply(to: userText + note, history: past, settings: chatOnly)
        return answer.source == .none ? (honest, "action-failed") : (answer.text, answer.source.rawValue)
    }

    /// The reply, and its source, when an action couldn't be done: Copilot CLI tries it (`retryWithCopilot`); Fast
    /// mode says so at once instead (`fastFailure`).
    func replyToFailedAction(_ userText: String, _ why: String, _ settings: AvatarSettings) async -> (String, String) {
        if fastMode {
            return (Self.fastFailure(why), "action-failed")
        }

        return await retryWithCopilot(userText, why, settings)
    }

    /// What Fast mode says when an action couldn't be done: briefly, with the hint to switch to Accurate.
    static func fastFailure(_ why: String) -> String {
        let reason = why.hasSuffix(AssistantSpeed.fastModeHint)
            ? why : why + " " + AssistantSpeed.fastModeHint
        return "Sorry, I couldn't do that. \(reason)"
    }

    /// VibeVoice isn't ready yet but may become so (not installed, or failed: it won't).
    static func isWarmingUp(_ status: VibeVoiceSidecarSupervisor.Status) -> Bool {
        switch status {
        case .stopped, .starting: return true
        // An install takes minutes and runs its own start when it's done.
        case .installing, .ready, .fallbackSystemVoice: return false
        }
    }

    static func ms(since start: TimeInterval) -> Int {
        Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
    }

    private func generateConversationalReply(for userText: String) async -> String {
        let currentSettings = stateLock.withLock { settings }
        if currentSettings.enableCLIAgentTools {
            let recentContext = stateLock.withLock {
                history.suffix(6).map { "\($0.role.capitalized): \($0.text)" }.joined(separator: "\n")
            }
            let prompt = """
                \(currentSettings.personaInstructions)
                Reply in plain spoken English (no markdown bullets or code fences, 1-3 warm natural sentences).
                \(recentContext.isEmpty ? "" : "Recent conversation:\n\(recentContext)\n")
                User: \(userText)
                """
            let cliReply = await toolBridge.execute(
                name: "ask_copilot_cli",
                arguments: ["prompt": prompt],
                enableMac: currentSettings.enableMacTools,
                enableCLI: currentSettings.enableCLIAgentTools)
            if !cliReply.hasPrefix("Tool error:") {
                return cliReply
            }
        }
        return "I heard you say “\(userText)”. Try asking me to open an app, set a reminder, add an idea, or enable Copilot CLI or Cloud Realtime for open-ended conversation."
    }

    private func speakWithMacNeuralFallback(_ text: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = Locked(false)
            let stopped = Locked(false)
            let finishOnce: @Sendable () -> Void = {
                if !resumed.exchange(true) {
                    continuation.resume()
                }
            }
            Task { @MainActor [weak self] in
                guard let self, self.stateLock.withLock({ self.isConnected }) else {
                    stopped.value = true
                    finishOnce()
                    return
                }
                let synth = AVSpeechSynthesizer()
                self.stateLock.withLock {
                    self.fallbackSynthesizer = synth
                    self.fallbackSynthStopped = stopped
                    self.fallbackSynthFinish = finishOnce
                }
                let utterance = AVSpeechUtterance(string: text)
                utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
                utterance.rate = 0.50
                synth.write(utterance) { [weak self] buffer in
                    if stopped.value {
                        finishOnce()
                        return
                    }
                    guard let self,
                          self.stateLock.withLock({ self.isConnected }),
                          let pcm = buffer as? AVAudioPCMBuffer
                    else {
                        stopped.value = true
                        finishOnce()
                        return
                    }
                    if pcm.frameLength == 0 {
                        finishOnce()
                        return
                    }
                    let count = Int(pcm.frameLength)
                    let sampleRate = pcm.format.sampleRate
                    if let floatPtr = pcm.floatChannelData?[0] {
                        let samples = Array(UnsafeBufferPointer(start: floatPtr, count: count))
                        if !stopped.value {
                            self.onEvent?(.audioFloat32(samples, sampleRate: sampleRate))
                        }
                    } else if let int16Ptr = pcm.int16ChannelData?[0] {
                        var floats = [Float](repeating: 0, count: count)
                        for idx in 0..<count {
                            floats[idx] = Float(int16Ptr[idx]) / 32768.0
                        }
                        if !stopped.value {
                            self.onEvent?(.audioFloat32(floats, sampleRate: sampleRate))
                        }
                    }
                }
            }
        }
    }

    private func stopFallbackSynth() async {
        let (stoppedFlag, finishOnce): (Locked<Bool>?, (@Sendable () -> Void)?) = stateLock.withLock {
            let pair = (fallbackSynthStopped, fallbackSynthFinish)
            fallbackSynthStopped = nil
            fallbackSynthFinish = nil
            return pair
        }
        stoppedFlag?.value = true
        finishOnce?()
        await MainActor.run {
            let synth = stateLock.withLock { () -> AVSpeechSynthesizer? in
                let s = fallbackSynthesizer
                fallbackSynthesizer = nil
                return s
            }
            synth?.stopSpeaking(at: .immediate)
        }
    }
}
