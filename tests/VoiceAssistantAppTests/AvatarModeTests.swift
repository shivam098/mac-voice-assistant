import AppKit
import Foundation
import VoiceAssistantBoard
import VoiceAssistantCore
import VoiceAssistantMac
import XCTest
@testable import VoiceAssistantApp

final class AvatarModeTests: XCTestCase {
    func testAvatarSettingsPersistAndFallbackCleanly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("avatar.json").path
        XCTAssertEqual(AvatarSettings.load(from: file), AvatarSettings(), "missing file returns defaults")

        var edited = AvatarSettings()
        edited.engineStyle = .photorealisticFace
        edited.voiceProvider = .geminiLive
        edited.geminiVoice = "Fenrir"
        edited.enableCLIAgentTools = false
        edited.save(to: file)
        XCTAssertEqual(AvatarSettings.load(from: file), edited)

        try Data("not-valid-json".utf8).write(to: URL(fileURLWithPath: file))
        XCTAssertEqual(AvatarSettings.load(from: file), AvatarSettings(), "corrupt file falls back safely")

        let secrets = MemoryAvatarSecretStore()
        secrets.write("  sk-test-123  ", for: .openAIAPIKey)
        XCTAssertEqual(secrets.read(.openAIAPIKey), "sk-test-123")
        secrets.write("", for: .openAIAPIKey)
        XCTAssertNil(secrets.read(.openAIAPIKey))
    }

    func testVisemeAnalyzerAndHumanMotionSynthesizerDriveNaturalBlendshapesAndGestures() {
        var analyzer = VisemeProsodyAnalyzer()
        let rate = 24_000.0
        let count = 960 // 40 ms

        // 1. Silence decays toward rest
        let silent = analyzer.analyze(samples: [Float](repeating: 0, count: count)[...], sampleRate: rate)
        XCTAssertLessThan(silent.jawOpen, 0.02)

        // 2. Open resonant vowel (~220 Hz + ~950 Hz harmonics) opens jaw
        var vowel = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / rate
            vowel[i] = Float(0.35 * sin(2 * .pi * 220 * t) + 0.25 * sin(2 * .pi * 950 * t))
        }
        var openReading = silent
        for _ in 0..<6 {
            openReading = analyzer.analyze(samples: vowel[...], sampleRate: rate)
        }
        XCTAssertGreaterThan(openReading.jawOpen, 0.25, "resonant speech opens the jaw")
        XCTAssertGreaterThan(openReading.energy, 0.20)

        // 3. High-frequency sibilant (/s/) widens mouth more than funnel
        var sibilant = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / rate
            sibilant[i] = Float(0.22 * sin(2 * .pi * 4_800 * t))
        }
        var sibilantReading = openReading
        for _ in 0..<6 {
            sibilantReading = analyzer.analyze(samples: sibilant[...], sampleRate: rate)
        }
        XCTAssertGreaterThan(sibilantReading.mouthWide, sibilantReading.mouthFunnel)

        // 4. Motion synthesizer transitions between speaking hand gestures and thinking pose
        var synth = HumanMotionSynthesizer()
        var speakingFrame = AvatarExpressionFrame()
        for step in 0..<30 {
            speakingFrame = synth.step(
                time: Double(step) * (1.0 / 60.0),
                turnState: .speaking,
                viseme: openReading,
                micEnergy: 0)
        }
        XCTAssertGreaterThan(speakingFrame.jawOpen, 0.18)
        XCTAssertGreaterThan(speakingFrame.gestureOpenPalm, 0.35, "speaking raises conversational open-palm hands")
        XCTAssertLessThan(speakingFrame.gestureThinkHand, 0.10)

        var thinkingFrame = speakingFrame
        for step in 30..<90 {
            thinkingFrame = synth.step(
                time: Double(step) * (1.0 / 60.0),
                turnState: .thinking,
                viseme: silent,
                micEnergy: 0)
        }
        XCTAssertGreaterThan(thinkingFrame.gestureThinkHand, 0.65, "thinking raises right hand toward chin")
        XCTAssertGreaterThan(thinkingFrame.gazeY, 0.08, "thinking shifts gaze contemplatively upward")
    }

    func testPlaybackVisemeTimelineAlignsWithSpeakerClockAndClearsOnBargeIn() {
        let timeline = PlaybackVisemeTimeline()
        let tone = (0..<4_800).map { Float(sin(Double($0) * 0.2) * 0.5) }
        timeline.enqueue(samples: tone, now: 10.0)

        XCTAssertTrue(timeline.slice(at: 9.8).isEmpty, "before scheduled start")
        let active = timeline.slice(at: 10.05, windowSamples: 480)
        XCTAssertEqual(active.count, 480)
        XCTAssertTrue(timeline.isPlaying(at: 10.10))
        XCTAssertFalse(timeline.isPlaying(at: 10.30))

        timeline.enqueue(samples: tone, now: 12.0)
        timeline.clear()
        XCTAssertFalse(timeline.isPlaying(at: 12.05))
    }

    func testOpenAIRealtimeProtocolSupportsBothGAAndBetaEventsAndBargeIn() throws {
        let settings = AvatarSettings()
        let sessionUpdate = try OpenAIRealtimeProtocol.buildSessionUpdateJSON(
            settings: settings,
            tools: AvatarToolBridge.openAIToolDefinitions(enableMac: true, enableCLI: true))
        let parsedUpdate = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sessionUpdate.utf8)) as? [String: Any])
        XCTAssertEqual(parsedUpdate["type"] as? String, "session.update")

        let pcmBytes = Data([0x10, 0x00, 0x20, 0x00])
        let gaAudio = #"{"type":"response.output_audio.delta","delta":"\#(pcmBytes.base64EncodedString())"}"#
        let betaAudio = #"{"type":"response.audio.delta","delta":"\#(pcmBytes.base64EncodedString())"}"#
        XCTAssertEqual(OpenAIRealtimeProtocol.parseServerEvent(gaAudio), .audioDelta(pcmBytes))
        XCTAssertEqual(OpenAIRealtimeProtocol.parseServerEvent(betaAudio), .audioDelta(pcmBytes))

        let speechStart = #"{"type":"input_audio_buffer.speech_started"}"#
        XCTAssertEqual(OpenAIRealtimeProtocol.parseServerEvent(speechStart), .userSpeechStarted)

        let toolEvent = #"""
        {
          "type": "response.output_item.done",
          "item": {
            "type": "function_call",
            "call_id": "call_42",
            "name": "open_mac_app",
            "arguments": "{\"app_name\":\"Safari\"}"
          }
        }
        """#
        XCTAssertEqual(
            OpenAIRealtimeProtocol.parseServerEvent(toolEvent),
            .toolCall(OpenAIRealtimeProtocol.ToolCallRequest(
                callId: "call_42", name: "open_mac_app", argumentsJSON: #"{"app_name":"Safari"}"#)))
    }

    func testGeminiLiveProtocolParsesSetupAudioInterruptionAndToolCalls() throws {
        let settings = AvatarSettings()
        let setup = try GeminiLiveProtocol.buildSetupJSON(
            settings: settings,
            functionDeclarations: AvatarToolBridge.geminiFunctionDeclarations(enableMac: true, enableCLI: false))
        XCTAssertTrue(setup.contains("models/gemini-2.5-flash-native-audio-preview-12-2025"))

        let setupBundle = GeminiLiveProtocol.parseServerMessage(#"{"setupComplete":{}}"#)
        XCTAssertTrue(setupBundle.setupComplete)

        let pcm = Data([0x01, 0x02, 0x03, 0x04])
        let audioFrame = #"""
        {
          "serverContent": {
            "outputTranscription": { "text": "Hello " },
            "modelTurn": {
              "parts": [
                { "inlineData": { "mimeType": "audio/pcm;rate=24000", "data": "\#(pcm.base64EncodedString())" } }
              ]
            }
          }
        }
        """#
        let audioBundle = GeminiLiveProtocol.parseServerMessage(audioFrame)
        XCTAssertEqual(audioBundle.assistantTranscriptDelta, "Hello ")
        XCTAssertEqual(audioBundle.audioChunks, [pcm])

        let toolMsg = #"""
        {
          "toolCall": {
            "functionCalls": [
              { "id": "fn_1", "name": "manage_idea_board", "args": { "action": "list", "list": "todo" } }
            ]
          }
        }
        """#
        let parsedTool = GeminiLiveProtocol.parseServerMessage(toolMsg)
        XCTAssertEqual(parsedTool.functionCalls.count, 1)
        XCTAssertEqual(parsedTool.functionCalls[0].id, "fn_1")
        XCTAssertEqual(parsedTool.functionCalls[0].name, "manage_idea_board")
        XCTAssertTrue(parsedTool.functionCalls[0].argsJSON.contains("todo"))
    }

    func testAvatarToolBridgeExecutesBoardMacAndCLISafely() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let board = try BoardStore(path: dir.appendingPathComponent("board.json").path)
        let desktop = FakeDesktop()
        let safari = AppEntry(name: "Safari", aliases: ["browser"], launch: "com.apple.Safari")
        let bridge = AvatarToolBridge(
            desktop: desktop,
            apps: [safari],
            board: board,
            clock: { Date(timeIntervalSince1970: 1_700_000_000) },
            cliRunner: { prompt in "CLI summary for: \(prompt)" })

        let opened = await bridge.execute(name: "open_mac_app", argumentsJSON: #"{"app_name":"Safari"}"#)
        XCTAssertEqual(desktop.opened, ["Safari"])
        XCTAssertTrue(opened.contains("Safari"))

        let added = await bridge.execute(
            name: "manage_idea_board",
            argumentsJSON: #"{"action":"add","list":"todo","text":"Review avatar PR"}"#)
        XCTAssertTrue(added.contains("Added"))
        XCTAssertEqual(board.items.filter { $0.list == .todo }.map(\.text), ["Review avatar PR"])
        XCTAssertEqual(board.entries.first?.extras.stage, .anytime)

        // With no list named, a note waits in the Inbox.
        let noted = await bridge.execute(
            name: "manage_idea_board", argumentsJSON: #"{"action":"add","text":"Try the new pricing page"}"#)
        XCTAssertTrue(noted.contains("Inbox"), noted)
        XCTAssertEqual(board.entries.last?.extras.stage, .inbox)
        XCTAssertEqual(board.entries.last?.extras.source, .voice)

        // Password fields must never be typed into
        desktop.field = .password
        let blocked = await bridge.execute(
            name: "type_into_active_app",
            argumentsJSON: #"{"text":"secret","submit":false}"#)
        XCTAssertTrue(blocked.lowercased().contains("password"))
        XCTAssertTrue(desktop.typed.isEmpty)

        desktop.field = .safe
        let typed = await bridge.execute(
            name: "type_into_active_app",
            argumentsJSON: #"{"text":"Hello team","submit":false}"#)
        XCTAssertTrue(typed.contains("Typed"))
        XCTAssertEqual(desktop.typed, ["Hello team"])

        let cliOut = await bridge.execute(
            name: "ask_copilot_cli",
            argumentsJSON: #"{"prompt":"check build"}"#)
        XCTAssertEqual(cliOut, "CLI summary for: check build")

        // Path traversal / arbitrary bundle execution outside /Applications must be rejected
        let traversalAttempt = await bridge.execute(
            name: "open_mac_app",
            argumentsJSON: #"{"app_name":"../../tmp/Evil"}"#)
        XCTAssertTrue(traversalAttempt.contains("Invalid application name"), "Got: \(traversalAttempt)")
        XCTAssertEqual(desktop.opened, ["Safari"])

        // Direct local intent honors enableMac = false while still allowing Idea Board actions
        let macDisabled = await bridge.tryHandleDirectLocalIntent(
            "open Safari",
            enableMac: false)
        XCTAssertNil(macDisabled, "Mac app launch must not bypass enableMac = false")
        XCTAssertEqual(desktop.opened, ["Safari"])
    }

    func testOpenAIResponseDoneEventAndGeminiInputTranscriptionCoalescing() async throws {
        XCTAssertEqual(
            OpenAIRealtimeProtocol.parseServerEvent(#"{"type":"response.done"}"#),
            .responseDone)

        let geminiInputChunk1 = #"""
        {
          "serverContent": {
            "inputTranscription": { "text": "Open " }
          }
        }
        """#
        let geminiInputChunk2 = #"""
        {
          "serverContent": {
            "inputTranscription": { "text": "my board" },
            "turnComplete": true
          }
        }
        """#
        let parsed1 = GeminiLiveProtocol.parseServerMessage(geminiInputChunk1)
        let parsed2 = GeminiLiveProtocol.parseServerMessage(geminiInputChunk2)
        XCTAssertEqual(parsed1.userTranscript, "Open ")
        XCTAssertFalse(parsed1.turnComplete)
        XCTAssertEqual(parsed2.userTranscript, "my board")
        XCTAssertTrue(parsed2.turnComplete)
    }

    func testEmmaMapsMouthShapesOntoHerVisemeTiles() {
        let silent = EmmaVisemeMapper.state(for: AvatarExpressionFrame(), turnState: .idle)
        XCTAssertEqual(silent.neutralWeight, 1, "silence shows the untouched portrait")
        XCTAssertEqual(silent.dominantTile, .neutral)
        XCTAssertEqual(silent.blink, 0)

        var open = AvatarExpressionFrame()
        open.jawOpen = 0.75
        let vowel = EmmaVisemeMapper.state(for: open, turnState: .speaking)
        XCTAssertTrue([.aaMid, .aaFull].contains(vowel.dominantTile), "an open jaw shows an open vowel")
        XCTAssertTrue(vowel.tiles.contains(.aaFull), "a wide-open jaw reaches the full AA tile")
        XCTAssertLessThan(vowel.neutralWeight, 0.1)
        XCTAssertGreaterThan(vowel.jawOpen, 0.5)

        var halfOpen = open
        halfOpen.jawOpen = 0.3
        let halfWeights = EmmaVisemeMapper.speechTileWeights(for: halfOpen)
        XCTAssertGreaterThan(halfWeights[EmmaTile.aaMid.rawValue], 0.3)
        XCTAssertEqual(halfWeights[EmmaTile.aaFull.rawValue], 0, "a half-open jaw stays on AA mid")

        var rounded = AvatarExpressionFrame()
        rounded.jawOpen = 0.35
        rounded.mouthFunnel = 0.8
        let roundedWeights = EmmaVisemeMapper.speechTileWeights(for: rounded)
        XCTAssertGreaterThan(roundedWeights[EmmaTile.o.rawValue], 0.1, "funnelled lips round into O")

        var sibilant = AvatarExpressionFrame()
        sibilant.jawOpen = 0.05
        sibilant.mouthWide = 0.8
        XCTAssertEqual(EmmaVisemeMapper.state(for: sibilant, turnState: .speaking).dominantTile, .ss)

        var pressed = AvatarExpressionFrame()
        pressed.jawOpen = 0.3
        pressed.lipPress = 0.7
        let closed = EmmaVisemeMapper.state(for: pressed, turnState: .speaking)
        XCTAssertEqual(closed.dominantTile, .pp, "pressed lips close the mouth")
        XCTAssertEqual(EmmaVisemeMapper.speechTileWeights(for: pressed)[EmmaTile.aaMid.rawValue], 0, accuracy: 0.05)

        var everything = open
        everything.mouthFunnel = 0.5
        everything.mouthPucker = 0.4
        everything.mouthWide = 0.5
        everything.lipPress = 0.1
        let busy = EmmaVisemeMapper.state(for: everything, turnState: .speaking)
        XCTAssertLessThanOrEqual(busy.weights.reduce(0, +), 1.0001, "the blend never exceeds the portrait")
        XCTAssertEqual(Set(busy.tiles.filter { $0 != .neutral }).count, busy.weights.filter { $0 > 0 }.count)

        var blinking = AvatarExpressionFrame()
        blinking.eyeBlinkLeft = 1
        blinking.eyeBlinkRight = 1
        let shut = EmmaVisemeMapper.state(for: blinking, turnState: .idle)
        XCTAssertEqual(shut.blink, 1, accuracy: 0.001, "a blink closes Emma's eyes (tile 14)")
        XCTAssertEqual(shut.neutralWeight, 1, "blinking leaves the mouth alone")

        XCTAssertLessThan(EmmaVisemeMapper.state(for: AvatarExpressionFrame(), turnState: .thinking).browLift, 0)
    }

    func testEmmaAssetsAreFoundAndDecodeAtTheirAtlasSizes() throws {
        let portrait = try XCTUnwrap(EmmaFaceAssets.image(named: EmmaFaceAssets.portraitName))
        XCTAssertEqual(portrait.width * 3, portrait.height * 2, "portrait is 2:3")
        for name in [EmmaFaceAssets.visemeAtlasName, EmmaFaceAssets.flowAtlasName] {
            let atlas = try XCTUnwrap(EmmaFaceAssets.image(named: name), name)
            XCTAssertEqual(atlas.width, atlas.height, name)
            XCTAssertEqual(atlas.width % 4, 0, "\(name) is a 4x4 grid")
        }
    }

    @MainActor
    func testHuman3DMeshBuildsEightValidMorphTargets() {
        let head = HumanSculptedMesh.buildHeadWithMorphTargets()
        XCTAssertEqual(head.morpher.targets.count, 8)
        XCTAssertEqual(head.morpher.calculationMode, .normalized)

        for side in [-1.0 as Float, 0.0 as Float, 1.0 as Float] {
            let v = HumanSculptedMesh.sculptedVertex(theta: side * 0.45, phi: -0.25)
            XCTAssertFalse(v.x.isNaN || v.y.isNaN || v.z.isNaN, "No NaN vertices on either hemisphere")
        }
    }
}
