import Foundation
import XCTest
@testable import VoiceAssistantApp

final class AvatarLipSyncTests: XCTestCase {
    func testEnglishWordsBecomeVisemes() {
        XCTAssertEqual(LipsyncEnglish.visemes(forWord: "map").map(\.viseme), [.pp, .aa, .pp])
        XCTAssertEqual(LipsyncEnglish.visemes(forWord: "food").map(\.viseme), [.ff, .u, .dd])
        XCTAssertEqual(LipsyncEnglish.visemes(forWord: "see").map(\.viseme), [.ss, .i])
        XCTAssertEqual(LipsyncEnglish.visemes(forWord: "Jarvis").map(\.viseme), [.kk, .aa, .rr, .ff, .i, .ss])
        XCTAssertEqual(LipsyncEnglish.visemes(forWord: "the").map(\.viseme), [.th, .aa], "whole-word rules apply")

        let hello = LipsyncEnglish.track(for: "Hello, I’m Jarvis.")
        XCTAssertEqual(hello.visemes.filter { $0 == .sil }.count, 1, "the comma pauses; the final stop doesn't trail")
        XCTAssertEqual(Array(hello.visemes.drop { $0 != .sil }.dropFirst().prefix(2)), [.aa, .pp], "I'm: aa PP")
        for (a, b) in zip(hello.segments, hello.segments.dropFirst()) {
            XCTAssertEqual(a.end, b.start, accuracy: 1e-9, "the track has no gaps")
        }

        XCTAssertEqual(LipsyncEnglish.track(for: "1999").visemes, LipsyncEnglish.track(for: "nineteen ninety nine").visemes)
        XCTAssertEqual(LipsyncEnglish.track(for: "3.5%").visemes, LipsyncEnglish.track(for: "three point five percent").visemes)
        XCTAssertTrue(LipsyncEnglish.track(for: "नमस्ते").isEmpty, "no Latin letters: nothing to read")
    }

    func testATurnsTrackStartsWithItsAudioAndStretchesToItsLength() {
        // "map" over 1.2 s of speech after 0.25 s of leading silence.
        var sync = TextLipSync()
        sync.completeText("map")
        sync.appendAudio(Self.audio(start: 100, length: 1.45, voiced: [(0.25, 1.45)]))
        sync.finishGeneration()
        XCTAssertNil(sync.sample(at: 99.8), "nothing before its audio plays")
        XCTAssertGreaterThan(sync.sample(at: 100.1)!.weight(.sil), 0.95, "closed until the speech starts")
        XCTAssertEqual(Self.dominant(sync.sample(at: 100.3)), .pp)
        XCTAssertEqual(Self.dominant(sync.sample(at: 100.85)), .aa)
        XCTAssertEqual(Self.dominant(sync.sample(at: 101.4)), .pp)

        // The same word said twice as slowly is still mid-PP where the fast one was already on the vowel.
        var slow = TextLipSync()
        slow.completeText("map")
        slow.appendAudio(Self.audio(start: 100, length: 2.65, voiced: [(0.25, 2.65)]))
        slow.finishGeneration()
        XCTAssertEqual(Self.dominant(slow.sample(at: 100.6)), .pp)
        XCTAssertEqual(Self.dominant(slow.sample(at: 101.45)), .aa)

        // The next turn's track starts with the next turn's audio.
        sync.completeText("food")
        sync.appendAudio(Self.audio(start: 101.45, length: 0.6, voiced: [(0, 0.6)]))
        XCTAssertEqual(Self.dominant(sync.sample(at: 101.47)), .ff)
    }

    func testStreamedAudioReScalesTheTrackSmoothly() {
        // The voice is slower than the text estimate, and its length is known only once generation finishes.
        let text = "Remember to call mom about the trip tomorrow"
        var sync = TextLipSync()
        sync.completeText(text)
        let total = LipsyncEnglish.track(for: text).totalUnits
        let length = total * TextLipSync.defaultSecondsPerUnit * 1.4
        sync.appendAudio(Self.audio(start: 50, length: 0.8, voiced: [(0, 0.8)]))
        var previous = -1.0
        var time = 50.0
        while time < 50 + length - 0.05 {
            if abs(time - 50.6) < 0.5 / 60 {
                sync.appendAudio(Self.audio(start: 50.8, length: length - 0.8, voiced: [(0, length - 0.8)]))
                sync.finishGeneration()
            }
            XCTAssertNotNil(sync.sample(at: time))
            let playhead = sync.utterances[0].playhead
            XCTAssertGreaterThanOrEqual(playhead, previous, "never runs backwards")
            if previous >= 0 {
                XCTAssertLessThan(playhead - previous, 0.6, "no jumps when the estimate changes at \(time)")
            }
            previous = playhead
            time += 1.0 / 60
        }
        XCTAssertEqual(previous, total, accuracy: 0.8, "the track ends with the audio")
        XCTAssertEqual(Self.dominant(sync.sample(at: 50 + length - 0.02)), .o, "tomorrow ends on its O")
    }

    func testPhrasesReSyncAtPausesAndTheMouthClosesInSilence() {
        // The voice pauses at the comma, later than the text's average pace predicts.
        var sync = TextLipSync()
        sync.completeText("map, food")
        sync.appendAudio(Self.audio(start: 10, length: 1.1, voiced: [(0, 0.4), (0.7, 1.1)]))
        sync.finishGeneration()
        XCTAssertEqual(Self.dominant(sync.sample(at: 10.2)), .aa)
        XCTAssertGreaterThan(sync.sample(at: 10.55)!.weight(.sil), 0.95, "the pause closes the mouth")
        XCTAssertEqual(Self.dominant(sync.sample(at: 10.73)), .ff, "food starts when the voice resumes")

        // A pause the text doesn't have still closes the mouth.
        var unpunctuated = TextLipSync()
        unpunctuated.completeText("map map")
        unpunctuated.appendAudio(Self.audio(start: 0, length: 0.9, voiced: [(0, 0.3), (0.6, 0.9)]))
        unpunctuated.finishGeneration()
        XCTAssertGreaterThan(unpunctuated.sample(at: 0.45)!.weight(.sil), 0.9)

        // A stop consonant's brief silent closure doesn't.
        var stop = TextLipSync()
        stop.completeText("map")
        stop.appendAudio(Self.audio(start: 0, length: 0.6, voiced: [(0, 0.45), (0.52, 0.6)]))
        stop.finishGeneration()
        XCTAssertLessThan(stop.sample(at: 0.48)!.weight(.sil), 0.5)

        sync.clear()
        XCTAssertNil(sync.sample(at: 10.8), "an interruption forgets the turn")
    }

    func testWithoutTheWordsTheAudioDrivesTheMouth() {
        var noText = TextLipSync()
        noText.appendAudio(Self.audio(start: 0, length: 1, voiced: [(0, 1)]))
        XCTAssertNil(noText.sample(at: 0.5))

        // A transcript still streaming in, overtaken by its voice, hands over to the audio.
        var streaming = TextLipSync()
        streaming.appendText("Hi ")
        streaming.appendAudio(Self.audio(start: 0, length: 2, voiced: [(0, 2)]))
        XCTAssertNotNil(streaming.sample(at: 0.05))
        var last: TextVisemeSample? = TextVisemeSample(weights: [], confidence: 1, loudness: 0)
        for frame in 4...90 {
            last = streaming.sample(at: Double(frame) / 60)
        }
        XCTAssertNil(last)
    }

    func testVisemesShapeTheMouthBlendshapes() {
        let audio = VisemeProsodyAnalyzer.VisemeSample(
            jawOpen: 0.5, mouthWide: 0.5, mouthFunnel: 0.5, mouthPucker: 0.5, lipPress: 0, browLift: 0.2,
            beatImpulse: 0.3, energy: 0.4)
        func shape(_ viseme: OculusViseme, confidence: Float = 1) -> VisemeProsodyAnalyzer.VisemeSample {
            var weights = [Float](repeating: 0, count: OculusViseme.allCases.count)
            weights[viseme.rawValue] = 1
            return VisemeArticulation.blend(
                TextVisemeSample(weights: weights, confidence: confidence, loudness: 0.8), with: audio)
        }
        XCTAssertGreaterThan(shape(.pp).lipPress, 0.9, "bilabials close the lips")
        XCTAssertLessThan(shape(.pp).jawOpen, 0.05)
        XCTAssertGreaterThan(shape(.aa).jawOpen, shape(.e).jawOpen)
        XCTAssertGreaterThan(shape(.e).jawOpen, shape(.ss).jawOpen)
        XCTAssertGreaterThan(shape(.o).mouthFunnel, shape(.o).mouthWide, "O rounds")
        XCTAssertGreaterThan(shape(.u).mouthPucker, shape(.u).mouthWide, "U protrudes")
        XCTAssertGreaterThan(shape(.i).mouthWide, shape(.i).mouthFunnel, "I spreads")
        XCTAssertEqual(shape(.sil).jawOpen, 0)
        XCTAssertEqual(shape(.sil, confidence: 0), audio, "no confidence: the audio's mouth")
        XCTAssertEqual(shape(.aa).browLift, audio.browLift, "brows and beats stay the audio's")
    }

    func testEmmaShowsEachSpokenVisemesOwnTile() {
        let expected: [(OculusViseme, EmmaTile)] = [
            (.pp, .pp), (.ff, .ff), (.th, .th), (.dd, .dd), (.nn, .dd), (.kk, .kk), (.ss, .ss), (.ch, .chRR),
            (.rr, .chRR), (.i, .i), (.e, .e), (.aa, .aaMid), (.o, .o), (.u, .u),
        ]
        for (viseme, tile) in expected {
            var frame = AvatarExpressionFrame()
            frame.jawOpen = 0.3
            frame.voiceEnergy = 0.5
            frame.visemes = [VisemeWeight(viseme: viseme, weight: 1)]
            frame.visemeConfidence = 1
            XCTAssertEqual(EmmaVisemeMapper.state(for: frame, turnState: .speaking).dominantTile, tile, viseme.code)
        }

        var wide = AvatarExpressionFrame()
        wide.jawOpen = 0.9
        wide.voiceEnergy = 0.6
        wide.visemes = [VisemeWeight(viseme: .aa, weight: 1)]
        wide.visemeConfidence = 1
        XCTAssertTrue(EmmaVisemeMapper.state(for: wide, turnState: .speaking).tiles.contains(.aaFull), "a loud aa opens fully")

        var quiet = wide
        quiet.voiceEnergy = 0
        XCTAssertGreaterThan(
            EmmaVisemeMapper.state(for: quiet, turnState: .speaking).neutralWeight,
            EmmaVisemeMapper.state(for: wide, turnState: .speaking).neutralWeight, "a quiet vowel opens less")

        // Mid-crossfade between two visemes, with half the confidence left to the audio-only mouth.
        var blend = AvatarExpressionFrame()
        blend.jawOpen = 0.1
        blend.mouthWide = 0.8
        blend.visemes = [VisemeWeight(viseme: .o, weight: 0.6), VisemeWeight(viseme: .pp, weight: 0.4)]
        blend.visemeConfidence = 0.5
        let weights = EmmaVisemeMapper.speechTileWeights(for: blend)
        XCTAssertGreaterThan(weights[EmmaTile.o.rawValue], 0.1)
        XCTAssertGreaterThan(weights[EmmaTile.pp.rawValue], 0.15)
        XCTAssertGreaterThan(weights[EmmaTile.ss.rawValue], 0, "the audio's spread lips still count for half")
        XCTAssertLessThanOrEqual(EmmaVisemeMapper.state(for: blend, turnState: .speaking).weights.reduce(0, +), 1.0001)
    }

    @MainActor
    func testTheAvatarLipSyncsItsRepliesAndStopsWhenInterrupted() {
        let rig = PageRig()
        defer { rig.folder.remove() }
        let avatar = AvatarModel(
            paths: rig.paths, assistant: rig.assistant, secrets: MemoryAvatarSecretStore(), autoAnimate: false)
        defer { avatar.interruptSpeaking() }
        avatar.handleProviderEvent(.assistantTranscriptCompleted("Hello, I'm Jarvis."))
        avatar.handleProviderEvent(.stateChanged(.speaking))
        let voice = (0..<36_000).map { Float(sin(Double($0) * 0.06) * 0.3) }
        avatar.handleProviderEvent(.audioFloat32(voice, sampleRate: 24_000))
        avatar.handleProviderEvent(.stateChanged(.idle))
        avatar.stepAnimation(at: AvatarAudioPipeline.now() + 0.1)
        XCTAssertFalse(avatar.expression.visemes.isEmpty, "the words drive the mouth")
        XCTAssertGreaterThan(avatar.expression.visemeConfidence, 0.9)

        avatar.handleProviderEvent(.clearAudioPlayback)
        XCTAssertTrue(avatar.lipSync.isEmpty)
        avatar.stepAnimation(at: AvatarAudioPipeline.now() + 0.25)
        XCTAssertTrue(avatar.expression.visemes.isEmpty)
    }

    /// Audio scheduled at `start` for `length` seconds, voiced (RMS 0.2) in the given (from, to) stretches.
    static func audio(start: Double, length: Double, voiced: [(Double, Double)]) -> ScheduledSpeechAudio {
        let frames = Int((length / ScheduledSpeechAudio.frameSeconds).rounded())
        let envelope = (0..<frames).map { index -> Float in
            let t = (Double(index) + 0.5) * ScheduledSpeechAudio.frameSeconds
            return voiced.contains { t >= $0.0 && t < $0.1 } ? 0.2 : 0
        }
        return ScheduledSpeechAudio(start: start, end: start + length, envelope: envelope)
    }

    static func dominant(_ sample: TextVisemeSample?) -> OculusViseme? {
        sample?.top(1).first?.viseme
    }
}
