import Foundation
import ThumbFreeCore
import ThumbFreeSpeech
import VoiceAssistantCore
import VoiceAssistantMac
import XCTest
@testable import VoiceAssistantApp

/// The assistant host (windows-voice-assistant `AssistantHost`) on fakes: the microphone, the speech models and the
/// desktop are the test's, the controller, the segmenter and the work queue are the real ones.
final class AssistantHostTests: XCTestCase {
    func testItLoadsTheModelsThenListensForTheWakeWord() async throws {
        let rig = HostRig()
        let listening = await rig.startListening()

        XCTAssertTrue(listening)
        XCTAssertTrue(rig.microphone.isRunning)
        XCTAssertEqual(rig.host.mode, .standby)
        XCTAssertEqual(rig.speech.warmUps, 1)
        XCTAssertEqual(rig.speech.loaded, [FakeModels.small])
        XCTAssertEqual(rig.speech.options[FakeModels.small], WhisperOptions(threads: 4, audioContextSize: 768))
        XCTAssertEqual(
            rig.speech.wakeOptions,
            WhisperOptions(threads: 2, audioContextSize: 256, maxTokens: 8, temperatureFallback: false))
        await rig.close()
    }

    /// ThumbFreeSpeech runs the standby check with exactly Windows' options, on the loaded small.en rather than a
    /// second copy of it (Whisper.net's `WithOptions`).
    func testTheStandbyCheckSharesTheLoadedModelWithWindowsOptions() throws {
        let loaded = Locked<[FakeRecognizer]>([])
        let speech = WhisperSpeech { _, options in
            let recognizer = FakeRecognizer(options)
            loaded.update { $0.append(recognizer) }
            return recognizer
        }

        let model = try speech.loadModel(
            at: "/models/ggml-small.en-q8_0.bin", options: WhisperOptions(threads: 4, audioContextSize: 768))
        _ = try speech.variant(of: model, options: AssistantHost.wakeCheckOptions)

        XCTAssertEqual(loaded.value.count, 1)
        let english = try XCTUnwrap(loaded.value.first)
        XCTAssertEqual(english.options, RecognizerOptions(threads: 4, audioContextSize: 768))
        let standby = RecognizerOptions(
            threads: 2, audioContextSize: 256, prompt: nil, maxTokens: 8, temperatureFallback: false)
        XCTAssertEqual(english.shared.map(\.options), [standby])
    }

    func testTheFirstRunDownloadsTheModelsWithTheProgressInThePill() async throws {
        let rig = HostRig(present: [])
        let listening = await rig.startListening()

        XCTAssertTrue(listening)
        XCTAssertEqual(rig.models.downloads, [FakeModels.small, FakeModels.vad])
        let firstRun = "First run: downloading the speech model (one time, stays on this Mac)…"
        XCTAssertEqual(rig.log.messages.filter { $0 == firstRun }.count, 2)
        XCTAssertTrue(rig.log.labels.contains("Downloading speech model… 50%"))
        XCTAssertTrue(rig.log.labels.contains("Loading speech model…"))
        await rig.close()
    }

    func testAModelItCantDownloadSaysWhereItLooked() async throws {
        var settings = HostRig.settings()
        settings.modelFile = "ggml-custom.bin"
        let rig = HostRig(settings: settings, present: [FakeModels.vad])
        rig.host.start()

        let said = await eventually {
            rig.log.messages.contains("Speech model ggml-custom.bin not found in \(rig.paths.models).")
        }
        XCTAssertTrue(said)
        XCTAssertFalse(rig.microphone.isRunning)
        XCTAssertEqual(rig.host.mode, .paused)
        XCTAssertEqual(rig.host.speechProblem, "Speech model ggml-custom.bin not found in \(rig.paths.models).")
        await rig.close()
    }

    func testHeyJarvisAndACommandPassTheStandbyCheckAndRun() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        rig.speech.wake.hears("Hey Jarvis, open TextEdit.")
        rig.speech.english.hears("Hey Jarvis, open TextEdit.")
        rig.microphone.feed(TestAudio.phrase())

        let opened = await eventually { rig.desktop.opened == ["TextEdit"] }
        XCTAssertTrue(opened)
        XCTAssertEqual(rig.speech.wake.calls.count, 1)
        XCTAssertEqual(rig.speech.english.calls.count, 1)
        XCTAssertTrue(rig.cues.contains(.wake))
        await rig.close()
    }

    func testSpeechWithoutTheWakeWordIsOnlyCheckedInStandby() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        rig.speech.wake.hears("and then we went to the cinema")
        rig.microphone.feed(TestAudio.phrase())

        let checked = await eventually { rig.speech.wake.calls.count == 1 }
        try await rig.settle()
        XCTAssertTrue(checked)
        XCTAssertEqual(rig.speech.english.calls, [])
        await rig.close()
    }

    func testButtonDropsSpeechFromBeforeTheWakeAndAddressesTheNextRequestToTheBrain() async throws {
        let brain = FakeBrain()
        let rig = HostRig(brain: brain)
        _ = await rig.startListening()
        rig.speech.english.always = "Tell me a joke."
        rig.microphone.feed(TestAudio.silence(0.5) + TestAudio.tone(1))
        rig.host.wakeFromNotch()
        try await rig.settle()
        rig.microphone.feed(TestAudio.silence(1))
        try await rig.settle()
        XCTAssertEqual(rig.speech.english.calls.count, 0)
        XCTAssertEqual(brain.requests, 0)
        rig.microphone.feed(TestAudio.phrase())
        let requested = await eventually { brain.requests == 1 }
        XCTAssertTrue(requested)
        rig.host.cancelBrainAction()
        await rig.close()
    }

    /// Whisper's usual words for noise ("you", "thanks for watching") aren't typed from a short phrase, as on Windows;
    /// from a phrase long enough to have been said, they are.
    func testWhispersWordsForNoiseArentTypedFromAShortPhrase() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        let host = rig.host
        try await host.runOnQueue { try await host.controller.handleTranscript("Hey Jarvis, start typing.", 0.9) }
        XCTAssertEqual(rig.host.mode, .dictation)
        rig.speech.english.always = "Thanks for watching!"

        rig.microphone.feed(TestAudio.typedPhrase(0.4))
        try await rig.settle()
        XCTAssertEqual(rig.speech.english.calls.count, 1)
        XCTAssertEqual(rig.desktop.typed, [])

        rig.microphone.feed(TestAudio.typedPhrase(2.5))
        let typed = await eventually { rig.desktop.typed.count == 1 }
        XCTAssertTrue(typed)
        await rig.close()
    }

    /// While the queue is busy, speech waits in it six utterances deep at most; more is dropped, as on Windows.
    func testSpeechWaitsSixUtterancesDeepAtMost() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        let busy = Locked(true)
        rig.host.enqueue {
            while busy.value {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }

        for _ in 0..<8 {
            rig.microphone.feed(TestAudio.phrase())
        }

        busy.value = false
        let checked = await eventually { rig.speech.wake.calls.count == 6 }
        try await rig.settle()
        XCTAssertTrue(checked)
        XCTAssertEqual(rig.speech.wake.calls.count, 6)
        await rig.close()
    }

    /// Where Silero finds no speech (music, noise), a phrase isn't transcribed, and a dictation says it heard none.
    func testSoundWithoutSpeechIsntTranscribed() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        _ = await rig.startListening()
        rig.speech.detector.findsSpeech = false

        rig.microphone.feed(TestAudio.phrase())
        try await rig.settle()
        XCTAssertEqual(rig.speech.wake.calls, [])

        rig.host.beginDictationCapture(1)
        let recording = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        XCTAssertTrue(recording)
        rig.microphone.feed(TestAudio.tone(1))
        rig.host.endDictationCapture(cancel: false)

        let said = await eventually { rig.log.messages.contains("I didn't hear any speech.") }
        XCTAssertTrue(said)
        XCTAssertEqual(rig.speech.english.calls, [])
        XCTAssertEqual(rig.desktop.typed, [])
        await rig.close()
    }

    func testPausingTurnsTheMicrophoneOffAndResumingOn() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        rig.host.toggleListening()

        let paused = await eventually { rig.log.messages.contains("Paused. Microphone is off.") }
        XCTAssertTrue(paused)
        XCTAssertFalse(rig.microphone.isRunning)
        XCTAssertEqual(rig.host.mode, .paused)

        rig.host.toggleListening()
        let resumed = await eventually { rig.log.messages.filter { $0 == HostRig.listening }.count == 2 }
        XCTAssertTrue(resumed)
        XCTAssertTrue(rig.microphone.isRunning)
        await rig.close()
    }

    /// "Pause listening" turns the microphone off once the command's work is over, as the hotkey does.
    func testPausingByVoiceTurnsTheMicrophoneOff() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        rig.speech.wake.hears("Hey Jarvis, pause listening.")
        rig.speech.english.hears("Hey Jarvis, pause listening.")
        rig.microphone.feed(TestAudio.phrase())

        let paused = await eventually { rig.log.messages.contains("Paused. Microphone is off.") }
        try await rig.settle()
        XCTAssertTrue(paused)
        XCTAssertFalse(rig.microphone.isRunning)
        XCTAssertEqual(rig.host.mode, .paused)

        rig.host.toggleListening()
        let resumed = await eventually { rig.microphone.isRunning }
        XCTAssertTrue(resumed)
        await rig.close()
    }

    /// ⌃⇧Space during a dictation pauses listening, but the dictation keeps the microphone until it ends; then its
    /// text is typed and the microphone goes off.
    func testPausingDuringADictationLeavesItTheMicrophoneUntilItEnds() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        _ = await rig.startListening()
        rig.host.beginDictationCapture(1)
        let recording = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        XCTAssertTrue(recording)

        rig.host.toggleListening()
        let paused = await eventually { rig.log.messages.contains("Paused. Microphone is off.") }
        XCTAssertTrue(paused)
        XCTAssertTrue(rig.microphone.isRunning)

        rig.microphone.feed(TestAudio.tone(1))
        rig.speech.english.hears("hello world")
        rig.host.endDictationCapture(cancel: false)
        let typed = await eventually { rig.desktop.typed.count == 1 }
        try await rig.settle()
        XCTAssertTrue(typed)
        XCTAssertFalse(rig.microphone.isRunning)
        XCTAssertEqual(rig.host.mode, .paused)
        await rig.close()
    }

    func testADictationTypesWhatWasSaidAndClosesTheMicrophoneItOpened() async throws {
        var settings = HostRig.settings()
        settings.listenOnStartup = false
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        rig.host.start()
        let ready = await eventually { rig.log.messages.contains("Ready. Press ⌃⇧Space to start listening.") }
        XCTAssertTrue(ready)

        rig.host.beginDictationCapture(1)
        let recording = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        XCTAssertTrue(recording)
        rig.microphone.feed(TestAudio.tone(1))
        rig.speech.english.hears("hello world")
        rig.host.endDictationCapture(cancel: false)

        let typed = await eventually { rig.desktop.typed.count == 1 }
        try await rig.settle()
        XCTAssertTrue(typed)
        XCTAssertEqual(rig.desktop.typed, [DictationFormatter(settings.dictationOptions).format("hello world")])
        XCTAssertFalse(rig.microphone.isRunning)
        XCTAssertEqual(rig.cues, [.startTyping, .stopTyping])
        XCTAssertEqual(Array(rig.log.labels.suffix(3)), [DictationLabels.listening, DictationLabels.transcribing, nil])
        XCTAssertEqual(rig.log.stopped, [])

        // Paste last types it again.
        rig.host.pasteLastTranscript()
        let again = await eventually { rig.desktop.typed.count == 2 }
        XCTAssertTrue(again)
        XCTAssertEqual(rig.desktop.typed[1], rig.desktop.typed[0])
        await rig.close()
    }

    /// A microphone that sends only zeros (a call or another app took it) is said once, while listening and while a
    /// dictation records, each counted from its own start, as ThumbFree's `SilenceWatch` counts.
    func testAMicrophoneSendingOnlyZerosIsSaidOnce() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        _ = await rig.startListening()
        rig.microphone.feed([Float](repeating: 0, count: 8_000))
        try await rig.settle()
        XCTAssertFalse(rig.log.messages.contains(AssistantHost.microphoneSilent), "half a second isn't enough")

        rig.microphone.feed([Float](repeating: 0, count: 9_000))
        let saidWhileListening = await eventually { rig.log.messages.contains(AssistantHost.microphoneSilent) }
        XCTAssertTrue(saidWhileListening)
        rig.microphone.feed([Float](repeating: 0, count: 16_000))
        try await rig.settle()
        XCTAssertEqual(rig.log.messages.filter { $0 == AssistantHost.microphoneSilent }.count, 1)

        rig.host.beginDictationCapture(1)
        let recording = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        XCTAssertTrue(recording)
        rig.microphone.feed(TestAudio.tone(1))
        try await rig.settle()
        XCTAssertEqual(rig.log.messages.filter { $0 == AssistantHost.microphoneSilent }.count, 1, "sound: nothing")

        rig.microphone.feed([Float](repeating: 0, count: 49_000))
        let saidWhileDictating = await eventually {
            rig.log.messages.filter { $0 == AssistantHost.microphoneSilent }.count == 2
        }
        XCTAssertTrue(saidWhileDictating, "3 s of zeros after sound")
        rig.host.endDictationCapture(cancel: true)
        await rig.close()
    }

    /// A word of the last dictation fixed by hand is asked about when the next dictation starts; Add spells it that
    /// way from then on and puts it in "Words I use often" in settings.json.
    func testAWordFixedByHandIsAskedAboutAndAddSavesIt() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        _ = await rig.startListening()
        let asked = Locked<[WordSuggestion]>([])
        let subscription = rig.host.wordSuggested.subscribe { suggestion in asked.update { $0.append(suggestion) } }
        rig.desktop.box = DictationTarget(multiLine: true, textBefore: "")
        rig.host.beginDictationCapture(1)
        let recording = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        XCTAssertTrue(recording)
        rig.microphone.feed(TestAudio.tone(1))
        rig.speech.english.hears("deploy it on kubernetis today")
        rig.host.endDictationCapture(cancel: false)
        let typed = await eventually { rig.desktop.typed == ["Deploy it on kubernetis today"] }
        XCTAssertTrue(typed, "\(rig.desktop.typed)")

        rig.desktop.box = DictationTarget(multiLine: true, textBefore: "Deploy it on Kubernetes today")
        rig.host.beginDictationCapture(2)
        let offered = await eventually { asked.value == [WordSuggestion(heard: "kubernetis", word: "Kubernetes")] }
        XCTAssertTrue(offered)
        rig.host.endDictationCapture(cancel: true)

        let announced = Locked<[String]>([])
        let added = rig.host.wordAdded.subscribe { word in announced.update { $0.append(word) } }
        rig.host.addLearnedWord("Kubernetes")
        let saved = await eventually { rig.log.messages.contains("Added “Kubernetes” to Words I use often.") }
        XCTAssertTrue(saved)
        XCTAssertEqual(announced.value, ["Kubernetes"])
        _ = added
        XCTAssertEqual(AppSettings.loadOrCreate(from: rig.paths.settingsFile).dictationVocabulary.last, "Kubernetes")
        XCTAssertEqual(rig.host.controller.learnedWords, ["Kubernetes"])
        _ = subscription
        await rig.close()
    }

    /// Every word of "Words I use often" spells dictation, not just the first 40 (the Whisper hint's limit).
    func testTheWholeWordListSpellsDictation() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        settings.listenOnStartup = false
        settings.dictationVocabulary = (1...44).map { "Term\($0)" } + ["Kubernetes"]
        let rig = HostRig(settings: settings)
        rig.host.start()
        rig.host.beginDictationCapture(1)
        let recording = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        XCTAssertTrue(recording)
        rig.microphone.feed(TestAudio.tone(1))
        rig.speech.english.hears("deploy it on kubernetis")
        rig.host.endDictationCapture(cancel: false)
        let typed = await eventually { rig.desktop.typed == ["Deploy it on Kubernetes"] }
        XCTAssertTrue(typed, "\(rig.desktop.typed)")
        await rig.close()
    }

    /// A dictation typed with the dictation key goes into History with its app; one into a browser window that may be
    /// private (Chrome's Incognito) doesn't.
    func testADictationGoesIntoHistoryUnlessItsWindowMayBePrivate() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let history = HistoryStore(path: nil, keeps: true)
        let rig = HostRig(settings: settings, history: history)
        _ = await rig.startListening()
        func dictate(_ id: Int, _ words: String) async {
            rig.host.beginDictationCapture(id)
            let recording = await eventually { rig.log.labels.filter { $0 == DictationLabels.listening }.count == id }
            XCTAssertTrue(recording)
            rig.microphone.feed(TestAudio.tone(1))
            rig.speech.english.hears(words)
            rig.host.endDictationCapture(cancel: false)
        }

        func chrome(_ title: String) -> WindowInfo {
            WindowInfo(handle: 9, processId: 90, processName: "com.google.Chrome", title: title)
        }

        rig.desktop.front = chrome("New Tab - Google Chrome (Incognito)")
        await dictate(1, "a private search")
        let typed = await eventually { rig.desktop.typed.joined().contains("A private search") }
        XCTAssertTrue(typed, "\(rig.desktop.typed)")
        rig.desktop.front = chrome("Inbox - Gmail - Google Chrome")
        await dictate(2, "hello world")
        let kept = await eventually { history.entries().map(\.text) == ["Hello world"] }
        XCTAssertTrue(kept, "\(history.entries())")
        XCTAssertEqual(history.entries().first?.app, "Google Chrome")
        await rig.close()
    }

    /// With text selected, the dictation key's "make this more formal" rewrites the selection instead of typing the
    /// words; the same words with nothing selected are typed.
    func testTheDictationKeyRewritesTheSelectionWhenAskedTo() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let brain = FakeBrain()
        brain.rewrites = { text, _ in "Dear team, " + text }
        let history = HistoryStore(path: nil, keeps: true)
        let rig = HostRig(settings: settings, brain: brain, history: history)
        _ = await rig.startListening()
        rig.desktop.selection = "the demo moved to friday"
        await dictate(rig, 1, "make this more formal")
        let rewritten = await eventually { rig.desktop.typed == ["Dear team, the demo moved to friday"] }
        XCTAssertTrue(rewritten, "\(rig.desktop.typed)")
        XCTAssertEqual(brain.calls, ["rewrite: make this more formal"])
        let said = await eventually { rig.log.messages.contains("Rewritten. ⌘Z undoes it.") }
        XCTAssertTrue(said)
        XCTAssertEqual(history.entries(), [], "a rewrite isn't a dictation")

        await dictate(rig, 2, "make this more formal")
        let typed = await eventually { rig.desktop.typed.count == 2 }
        XCTAssertTrue(typed)
        XCTAssertEqual(rig.desktop.typed.last, "Make this more formal")
        await rig.close()
    }

    func testACancelledDictationTypesNothing() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        rig.host.beginDictationCapture(1)
        let recording = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        XCTAssertTrue(recording)
        rig.microphone.feed(TestAudio.tone(1))
        rig.host.endDictationCapture(cancel: true)

        let cancelled = await eventually { rig.log.messages.contains("Dictation cancelled.") }
        XCTAssertTrue(cancelled)
        XCTAssertEqual(rig.desktop.typed, [])
        XCTAssertEqual(rig.cues.last, .standby)

        // Voice listening opened the microphone, so it stays on.
        XCTAssertTrue(rig.microphone.isRunning)
        await rig.close()
    }

    func testNotchPauseNeverResumesEvenWhenOnlyTheDictationKeyOpenedTheMic() async throws {
        var settings = HostRig.settings()
        settings.listenOnStartup = false
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        rig.host.start()
        try await rig.settle()
        rig.host.beginDictationCapture(8)
        try await rig.settle()
        XCTAssertEqual(rig.host.mode, .paused)
        XCTAssertTrue(rig.microphone.isRunning)
        rig.microphone.feed(TestAudio.tone(1))

        rig.host.pauseFromNotch()
        rig.host.pauseFromNotch()
        try await rig.settle()
        XCTAssertFalse(rig.microphone.isRunning)
        XCTAssertEqual(rig.log.stopped, [8])
        XCTAssertTrue(rig.desktop.typed.isEmpty)
        XCTAssertTrue(rig.speech.english.calls.isEmpty)

        rig.host.toggleListening()
        try await rig.settle()
        XCTAssertEqual(rig.host.mode, .standby)
        XCTAssertTrue(rig.microphone.isRunning)
        await rig.close()
    }

    func testADictationBeforeTheModelHasLoadedSaysSoAndStopsTheKeys() async throws {
        let rig = HostRig()
        await rig.host.startForSelfTest()
        rig.host.beginDictationCapture(4)

        let stopped = await eventually { rig.log.stopped == [4] }
        XCTAssertTrue(stopped)
        XCTAssertTrue(rig.log.messages.contains("Still loading the speech model…"))
        await rig.close()
    }

    func testARecordingStopsByItselfAtTheTimeLimit() async throws {
        var settings = HostRig.settings()
        settings.listenOnStartup = false
        settings.livePreview = false
        settings.maxDictationSeconds = 1
        let rig = HostRig(settings: settings)
        rig.host.start()
        _ = await eventually { rig.log.messages.contains("Ready. Press ⌃⇧Space to start listening.") }
        rig.host.beginDictationCapture(9)
        let recording = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        XCTAssertTrue(recording)
        rig.speech.english.always = "a long note"
        rig.microphone.feed(TestAudio.tone(1.2))

        let said = await eventually {
            rig.log.messages.contains("Dictation stops by itself after 1 seconds. Tap Fn to keep going.")
        }
        XCTAssertTrue(said)
        XCTAssertEqual(rig.log.stopped, [9])
        XCTAssertEqual(rig.desktop.typed, [DictationFormatter(settings.dictationOptions).format("a long note")])
        await rig.close()
    }

    func testTheLivePreviewShowsTheWordsAsTheyAreSaid() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        rig.speech.english.always = "hello there"
        rig.host.beginDictationCapture(1)
        _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        rig.microphone.feed(TestAudio.tone(1))

        let expected = DictationFormatter(HostRig.settings().dictationOptions).format("hello there")
        let shown = await eventually { rig.log.previews.contains(expected) }
        XCTAssertTrue(shown)

        rig.host.endDictationCapture(cancel: false)
        let typed = await eventually { rig.desktop.typed == [expected] }
        try await rig.settle()
        XCTAssertTrue(typed)
        XCTAssertTrue(rig.log.previewCleared)
        await rig.close()
    }

    /// Safety net, gap 3: the final pass hears nothing (or finds no speech), but the preview showed words: they're
    /// typed, as any dictation is, rather than dropped.
    func testThePreviewsWordsAreTypedWhenTheFinalPassHearsNothing() async throws {
        for noSpeech in [false, true] {
            let rig = HostRig()
            _ = await rig.startListening()
            rig.speech.english.always = "hello there"
            rig.host.beginDictationCapture(1)
            _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
            rig.microphone.feed(TestAudio.tone(1))

            let expected = DictationFormatter(HostRig.settings().dictationOptions).format("hello there")
            let shown = await eventually { rig.log.previews.contains(expected) }
            XCTAssertTrue(shown)

            rig.speech.english.always = ""
            rig.speech.detector.findsSpeech = !noSpeech
            rig.host.endDictationCapture(cancel: false)
            let typed = await eventually { rig.desktop.typed == [expected] }
            try await rig.settle()
            XCTAssertTrue(typed, "no speech: \(noSpeech)")
            XCTAssertFalse(rig.log.messages.contains("I didn't hear any speech."))
            await rig.close()
        }
    }

    func testHindiAndEnglishLoadsItsModelAndTypesWithIt() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let rig = HostRig(settings: settings, present: [FakeModels.small, FakeModels.vad, FakeModels.hinglish])
        _ = await rig.startListening()
        rig.host.setDictationLanguage(hinglish: true)

        let ready = await eventually {
            rig.log.messages.contains("Hindi + English dictation is ready (Hindi is typed in Roman letters).")
        }
        XCTAssertTrue(ready)
        XCTAssertTrue(rig.host.hinglishDictation)
        XCTAssertFalse(rig.host.hinglishAccurate)
        XCTAssertEqual(rig.log.languages, [DictationLanguage(hinglish: true, accurate: false)])
        XCTAssertTrue(StateFlags.isSet(rig.paths.hinglishDictationFlag))
        XCTAssertNil(rig.speech.options[FakeModels.hinglish]?.prompt)

        rig.host.beginDictationCapture(1)
        _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        rig.microphone.feed(TestAudio.tone(1))
        rig.speech.hinglish.hears("kal meeting hai")
        rig.host.endDictationCapture(cancel: false)

        let typed = await eventually { rig.desktop.typed.count == 1 }
        XCTAssertTrue(typed)
        XCTAssertEqual(rig.desktop.typed, [DictationFormatter(settings.dictationOptions).format("kal meeting hai")])
        XCTAssertEqual(rig.speech.english.calls, [])
        await rig.close()
    }

    func testTheAccurateModelsRepeatOfTheVocabularyIsntTypedAndLeavingItFreesTheModel() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let rig = HostRig(
            settings: settings,
            present: [FakeModels.small, FakeModels.vad, FakeModels.hinglish, FakeModels.accurate])
        _ = await rig.startListening()
        rig.host.setDictationLanguage(hinglish: true, accurate: true)

        let ready = await eventually {
            rig.log.messages.contains(
                "Accurate Hindi + English dictation is ready (a few seconds per phrase; Hindi is typed in Roman "
                    + "letters).")
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(
            rig.speech.options[FakeModels.accurate]?.prompt,
            "GitHub Copilot, vibe coding, iterate, pull request, commit")

        rig.host.beginDictationCapture(1)
        _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        rig.microphone.feed(TestAudio.tone(1))
        rig.speech.accurate.hears("GitHub Copilot, vibe coding")
        rig.host.endDictationCapture(cancel: false)

        let dropped = await eventually { rig.log.messages.contains("I didn't catch anything to type.") }
        XCTAssertTrue(dropped)
        XCTAssertEqual(rig.desktop.typed, [])

        rig.host.setDictationLanguage(hinglish: true, accurate: false)
        let freed = await eventually { rig.speech.accurate.closed }
        XCTAssertTrue(freed)
        XCTAssertFalse(StateFlags.isSet(rig.paths.hinglishAccurateFlag))
        await rig.close()
    }

    func testEnglishDictationDownloadsItsModelThenTypesWithItAndQuittingFreesIt() async throws {
        var settings = HostRig.settings()
        settings.englishDictationModel = .standard
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        _ = await rig.startListening()

        let ready = await eventually { rig.log.messages.contains("English dictation now uses Parakeet 110M.") }
        XCTAssertTrue(ready)
        XCTAssertEqual(rig.models.downloads, ["en-parakeet-110m"])
        XCTAssertEqual(
            rig.log.messages.filter { $0.hasPrefix("Downloading the English") },
            [
                "Downloading the English dictation model (Parakeet 110M, about 136 MB, one time)… Dictation uses "
                    + "Whisper small.en meanwhile.",
                "Downloading the English dictation model… 50%",
            ])
        XCTAssertEqual(
            rig.speech.dictationLoaded, ["en-parakeet-110m from \(rig.paths.models)/en-parakeet-110m with 4 threads"])

        rig.host.beginDictationCapture(1)
        _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        rig.microphone.feed(TestAudio.tone(1))
        rig.speech.dictation.hears("hello from parakeet")
        rig.host.endDictationCapture(cancel: false)

        let typed = await eventually { rig.desktop.typed.count == 1 }
        XCTAssertTrue(typed)
        XCTAssertEqual(rig.desktop.typed, [DictationFormatter(settings.dictationOptions).format("hello from parakeet")])
        XCTAssertEqual(rig.speech.english.calls, [])
        await rig.close()
        XCTAssertTrue(rig.speech.dictation.closed)
    }

    func testAnEnglishDictationModelOnThisMacLoadsWithoutADownloadAndHears30SecondsAtATime() async throws {
        var settings = HostRig.settings()
        settings.englishDictationModel = .accurate
        settings.livePreview = false
        let rig = HostRig(settings: settings, present: [FakeModels.small, FakeModels.vad, "en-parakeet-0.6b"])
        _ = await rig.startListening()
        let loaded = await eventually { rig.host.dictationModel.value != nil }
        XCTAssertTrue(loaded)
        XCTAssertEqual(rig.models.downloads, [])
        XCTAssertFalse(rig.log.messages.contains { $0.contains("English dictation") }, "nothing to say")

        // Whisper would hear 20 s in two pieces.
        rig.host.beginDictationCapture(1)
        _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        rig.microphone.feed(TestAudio.tone(20))
        rig.speech.dictation.always = "a long thought"
        rig.host.endDictationCapture(cancel: false)

        let typed = await eventually { rig.desktop.typed.count == 1 }
        XCTAssertTrue(typed)
        XCTAssertEqual(rig.speech.dictation.calls, [20 * 16_000])
        XCTAssertEqual(rig.speech.english.calls, [])
        await rig.close()
    }

    func testWhenEnglishDictationsModelCantBeHadWhisperTypes() async throws {
        var settings = HostRig.settings()
        settings.englishDictationModel = .standard
        settings.livePreview = false
        let offline = HostRig(settings: settings)
        offline.models.failsDownloads = true
        _ = await offline.startListening()
        let failed = await eventually {
            offline.log.messages.contains(
                "Couldn't download the English dictation model, so dictation uses Whisper small.en. Check the "
                    + "internet connection and restart Voice Assistant.")
        }
        XCTAssertTrue(failed)
        XCTAssertEqual(offline.speech.dictationLoaded, [])

        offline.host.beginDictationCapture(1)
        _ = await eventually { offline.log.labels.contains(DictationLabels.listening) }
        offline.microphone.feed(TestAudio.tone(1))
        offline.speech.english.hears("hello from whisper")
        offline.host.endDictationCapture(cancel: false)
        let typed = await eventually { offline.desktop.typed.count == 1 }
        XCTAssertTrue(typed)
        XCTAssertEqual(
            offline.desktop.typed, [DictationFormatter(settings.dictationOptions).format("hello from whisper")])
        XCTAssertEqual(offline.speech.dictation.calls, [])
        await offline.close()

        let damaged = HostRig(settings: settings, present: [FakeModels.small, FakeModels.vad, "en-parakeet-110m"])
        damaged.speech.dictationFails = true
        _ = await damaged.startListening()
        let couldntLoad = await eventually {
            damaged.log.messages.contains(
                "Couldn't load the English dictation model, so dictation uses Whisper small.en.")
        }
        XCTAssertTrue(couldntLoad)
        XCTAssertNil(damaged.host.dictationModel.value)
        await damaged.close()
    }

    /// Three phrases, told apart by how loud they are, with pauses after the first two.
    private static let threePhrases: [(level: Float, text: String)] = [
        (0.2, "Hello there."), (0.4, "How are you doing today?"), (0.6, "See you soon."),
    ]

    private static func spoken(_ phrases: [(level: Float, text: String)]) -> [Float] {
        phrases.enumerated().flatMap { i, phrase in
            TestAudio.tone(1, level: phrase.level) + (i < phrases.count - 1 ? TestAudio.silence(1) : [])
        }
    }

    private func liveRig() async -> HostRig {
        var settings = HostRig.settings()
        settings.liveTyping = true
        let rig = HostRig(settings: settings)
        rig.desktop.box = DictationTarget(multiLine: true, textBefore: "")
        rig.speech.english.phrases = Self.threePhrases
        rig.speech.detector.bySound = true
        _ = await rig.startListening()
        return rig
    }

    func testADictationIsTypedAsItsSpokenAndTheRestWhenItEnds() async throws {
        let rig = await liveRig()
        rig.host.beginDictationCapture(1)
        _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        rig.microphone.feed(Self.spoken(Self.threePhrases))

        // The first phrase once the second has finished too; the pill shows the rest.
        let first = await eventually { rig.desktop.typed == ["Hello there."] }
        XCTAssertTrue(first)
        let shown = await eventually { rig.log.previews.contains("How are you doing today? See you soon.") }
        XCTAssertTrue(shown)

        rig.host.endDictationCapture(cancel: false)
        let all = await eventually { rig.desktop.typed.count == 2 }
        try await rig.settle()
        XCTAssertTrue(all)
        XCTAssertEqual(rig.desktop.typed, ["Hello there.", " How are you doing today? See you soon."])
        XCTAssertTrue(rig.log.messages.contains("Typed."))
        await rig.close()
    }

    func testEscStopsADictationTypedAsItsSpokenAndWhatsTypedStays() async throws {
        let rig = await liveRig()
        rig.host.beginDictationCapture(1)
        _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        rig.microphone.feed(Self.spoken(Self.threePhrases))
        let first = await eventually { rig.desktop.typed == ["Hello there."] }
        XCTAssertTrue(first)

        rig.host.endDictationCapture(cancel: true)
        let said = await eventually {
            rig.log.messages.contains("Dictation cancelled. The words already typed stay.")
        }
        try await rig.settle()
        XCTAssertTrue(said)
        XCTAssertEqual(rig.desktop.typed, ["Hello there."])
        await rig.close()
    }

    /// Live (Kroko) hears the words as they're said: its session's finished phrases are typed, and its end flushes
    /// the last words; the recording isn't heard again.
    func testLiveTypesWhatItsSessionHearsAsItsSaid() async throws {
        var settings = HostRig.settings()
        settings.liveTyping = true
        settings.englishDictationModel = .live
        let rig = HostRig(settings: settings, present: [FakeModels.small, FakeModels.vad, "en-kroko-live"])
        rig.desktop.box = DictationTarget(multiLine: true, textBefore: "")
        rig.speech.live.phrases = Self.threePhrases
        _ = await rig.startListening()
        let loaded = await eventually { rig.host.dictationModel.value != nil }
        XCTAssertTrue(loaded)

        rig.host.beginDictationCapture(1)
        _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        rig.microphone.feed(Self.spoken(Self.threePhrases))
        let first = await eventually { rig.desktop.typed == ["Hello there."] }
        XCTAssertTrue(first)

        rig.host.endDictationCapture(cancel: false)
        let all = await eventually { rig.desktop.typed.count == 2 }
        try await rig.settle()
        XCTAssertTrue(all)
        XCTAssertEqual(rig.desktop.typed, ["Hello there.", " How are you doing today? See you soon."])
        let session = try XCTUnwrap(rig.speech.live.sessions.first)
        XCTAssertEqual(session.finishCalls, 1)
        XCTAssertTrue(session.closed)
        XCTAssertEqual(rig.speech.live.transcriptions, 0)
        await rig.close()
    }

    /// The live preview of a dictation can hand over its last update as the dictation ends: if the next one has
    /// started by then, that update is dropped rather than typed into it.
    func testALateUpdateFromOneDictationNeverTypesIntoTheNext() async throws {
        let rig = await liveRig()
        let host = rig.host
        let serial = Locked(0)
        let typingLive = Locked(false)
        host.beginDictationCapture(1)
        host.endDictationCapture(cancel: true)
        host.beginDictationCapture(2)
        try await host.runOnQueue {
            serial.value = host.liveSerial
            typingLive.value = host.liveDictation != nil
        }
        XCTAssertTrue(typingLive.value)

        let phrases = ["Hello there.", "How are you?"]
        let late = serial.value - 1
        try await host.runOnQueue { try host.typeLive(late, phrases, "") }
        XCTAssertEqual(rig.desktop.typed, [])
        let now = serial.value
        try await host.runOnQueue { try host.typeLive(now, phrases, "") }
        XCTAssertEqual(rig.desktop.typed, ["Hello there."])

        host.endDictationCapture(cancel: true)
        await rig.close()
    }

    /// Kroko's phrases often end without a mark: after a pause before the second tap, the last one has been handed
    /// over already, and still ends the dictation's sentence.
    func testLiveEndsTheLastSentenceAfterAPauseBeforeTheTap() async throws {
        var settings = HostRig.settings()
        settings.liveTyping = true
        settings.englishDictationModel = .live
        let rig = HostRig(settings: settings, present: [FakeModels.small, FakeModels.vad, "en-kroko-live"])
        rig.desktop.box = DictationTarget(multiLine: true, textBefore: "")
        let phrases: [(level: Float, text: String)] = [
            (0.2, "Hello there."), (0.4, "How are you doing today?"), (0.6, "see you soon"),
        ]
        rig.speech.live.phrases = phrases
        _ = await rig.startListening()
        _ = await eventually { rig.host.dictationModel.value != nil }

        rig.host.beginDictationCapture(1)
        _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        rig.microphone.feed(Self.spoken(phrases) + TestAudio.silence(1))
        let two = await eventually { rig.desktop.typed.joined() == "Hello there. How are you doing today?" }
        XCTAssertTrue(two, "\(rig.desktop.typed)")

        let typedWhileSpoken = rig.desktop.typed.count
        rig.host.endDictationCapture(cancel: false)
        let all = await eventually { rig.desktop.typed.count == typedWhileSpoken + 1 }
        try await rig.settle()
        XCTAssertTrue(all)
        XCTAssertEqual(rig.desktop.typed.last, " See you soon.")
        await rig.close()
    }

    func testTheGuidesPracticeBoxesArentTypedIntoAsTheyreSpoken() async throws {
        let rig = await liveRig()
        let box = PracticeRecorder(DictationTarget(multiLine: true, textBefore: ""))
        rig.host.practice.setActive(box)
        rig.host.beginDictationCapture(1)
        _ = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        rig.microphone.feed(Self.spoken(Self.threePhrases))

        // Shown as it's said, all of it: nothing was typed.
        let shown = await eventually { rig.log.previews.contains { $0?.contains("See you soon") == true } }
        XCTAssertTrue(shown)
        XCTAssertEqual(rig.desktop.typed, [])

        rig.host.endDictationCapture(cancel: false)
        let practised = await eventually { !box.inserted.value.isEmpty }
        XCTAssertTrue(practised)
        XCTAssertEqual(box.inserted.value, ["Hello there. How are you doing today? See you soon."])
        XCTAssertEqual(rig.desktop.typed, [])
        await rig.close()
    }

    func testTextThatCouldntBeTypedIsCopiedOnRequest() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        rig.host.copyUntypedText()
        let none = await eventually { rig.log.messages.contains("There's no untyped text.") }
        XCTAssertTrue(none)

        // Voice typing into a field that can't be checked keeps the text instead of typing it.
        rig.desktop.field = .unknown
        let host = rig.host
        try await host.runOnQueue { try await host.controller.handleTranscript("Hey Jarvis, start typing.", 0.9) }
        try await host.runOnQueue { try await host.controller.handleTranscript("hello there", 0.9) }
        try await rig.settle()
        XCTAssertEqual(rig.log.untyped, [true])
        XCTAssertEqual(rig.desktop.typed, [])

        rig.host.copyUntypedText()
        let copied = await eventually { rig.log.messages.contains("Copied the untyped text to the clipboard.") }
        try await rig.settle()
        XCTAssertTrue(copied)
        XCTAssertEqual(rig.copied, ["hello there"])
        XCTAssertEqual(rig.log.untyped, [true, false])
        await rig.close()
    }

    func testForgettingDeletesWhatWasLearned() async throws {
        let rig = HostRig { paths in
            let memory = PhraseMemory()
            memory.recordAppUse("Notes")
            LearnedStore(path: paths.learnedFile).save(memory)
        }
        XCTAssertTrue(TestFiles.exists(rig.paths.learnedFile))
        await rig.host.startForSelfTest()
        rig.host.forgetLearned()

        let forgot = await eventually { rig.log.messages.contains("Forgot everything I'd learned.") }
        XCTAssertTrue(forgot)
        XCTAssertFalse(TestFiles.exists(rig.paths.learnedFile))
        XCTAssertEqual(rig.host.memory?.appUses.count, 0)
        await rig.close()
    }

    func testSpeechWhileTheBrainWorksIsDroppedAndEscStopsIt() async throws {
        let brain = FakeBrain()
        let rig = HostRig(brain: brain)
        _ = await rig.startListening()
        let request = "Hey Jarvis, what's the weather in Bangalore?"
        rig.speech.wake.hears(request)
        rig.speech.english.hears(request)
        rig.microphone.feed(TestAudio.phrase())

        let thinking = await eventually { brain.requests == 1 }
        XCTAssertTrue(thinking)
        XCTAssertTrue(rig.host.controller.isBrainRunning)

        rig.microphone.feed(TestAudio.phrase())
        let dropped = await eventually {
            rig.log.messages.contains("Still working on your last request. Press Esc to stop it.")
        }
        XCTAssertTrue(dropped)

        rig.host.cancelBrainAction()
        let stopped = await eventually { rig.log.messages.contains("Stopped.") }
        XCTAssertTrue(stopped)

        // The brain's run ends just after it says so.
        let ended = await eventually { !rig.host.controller.isBrainRunning }
        XCTAssertTrue(ended)
        XCTAssertEqual(rig.speech.english.calls.count, 1)
        await rig.close()
    }

    func testAFinishedBrainDownloadSaysTheBrainIsReady() async throws {
        let brain = FakeBrain()
        let rig = HostRig(brain: brain)
        rig.host.startBrainDownload()
        brain.change(to: .downloading(received: 8 << 20, total: 2 << 30))
        XCTAssertEqual(rig.host.brainDownloadProgress?.received, Int64(8 << 20))
        brain.change(to: .installed)

        // Both changes have posted their events by now.
        rig.events.sync {}
        XCTAssertTrue(
            rig.log.messages.contains(
                "The AI brain is ready. Ask for anything, like “open the MrBeast video on YouTube”."))
        XCTAssertEqual(rig.log.brain, [.downloading(received: 8 << 20, total: 2 << 30), .installed])
        XCTAssertEqual(brain.calls, ["startDownload"])
        XCTAssertNil(rig.host.brainDownloadProgress)
        await rig.close()
        XCTAssertEqual(brain.calls, ["startDownload", "shutdown"])
    }

    func testAMicrophoneThatStopsSaysHowToStartAgain() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        rig.microphone.fail()

        let said = await eventually {
            rig.log.messages.contains("The microphone stopped. Press ⌃⇧Space to try again.")
        }
        XCTAssertTrue(said)
        XCTAssertEqual(rig.host.mode, .paused)
        await rig.close()
    }

    func testAMicrophoneItMayNotUseSaysWhereToAllowIt() async throws {
        let rig = HostRig()
        rig.microphone.startError = SystemMicrophone.Problem.notAllowed
        rig.host.start()

        let said = await eventually { rig.log.messages.contains(AssistantHost.microphoneProblem) }
        XCTAssertTrue(said)
        XCTAssertEqual(rig.host.mode, .paused)
        await rig.close()
    }

    func testWorkThatFailsSaysSoAndTheQueueCarriesOn() async throws {
        struct Broken: LocalizedError {
            var errorDescription: String? { "The box went away." }
        }

        let rig = HostRig()
        await rig.host.startForSelfTest()
        let ran = Locked(false)
        rig.host.enqueue { throw Broken() }
        rig.host.enqueue { ran.value = true }
        try await rig.settle()

        XCTAssertTrue(rig.log.messages.contains("That didn't work: The box went away."))
        XCTAssertTrue(ran.value)
        await rig.close()
    }

    func testQuittingStopsTheBrainAndFreesTheModels() async throws {
        let brain = FakeBrain()
        let rig = HostRig(brain: brain)
        _ = await rig.startListening()
        await rig.host.shutdown()

        XCTAssertEqual(brain.calls, ["shutdown"])
        XCTAssertFalse(rig.microphone.isRunning)
        XCTAssertTrue(rig.speech.english.closed)
        XCTAssertTrue(rig.speech.wake.closed)
        rig.folder.remove()
    }

    // MARK: Live Avatar and the microphone

    /// A Live Avatar session started during the first-run download doesn't wait for it; loading then doesn't turn
    /// the microphone on under the session, and ending the session does.
    func testAnAvatarSessionDuringStartupDoesntWaitForTheModelsAndKeepsTheMicrophone() async throws {
        let rig = HostRig(present: [FakeModels.vad])
        rig.models.holdsDownloads = true
        rig.host.start()
        let downloading = await eventually { rig.models.downloads.contains(FakeModels.small) }
        XCTAssertTrue(downloading)

        let suspended = Task { await rig.host.suspendForAvatar() }
        let prompt = await Blocking.finished(suspended, within: 2)
        XCTAssertTrue(prompt)

        rig.models.holdsDownloads = false
        let loaded = await eventually { !rig.speech.loaded.isEmpty }
        try await rig.settle()
        XCTAssertTrue(loaded)
        XCTAssertFalse(rig.microphone.isRunning)

        await rig.host.resumeAfterAvatar()
        let listening = await eventually { rig.microphone.isRunning && rig.host.mode != .paused }
        XCTAssertTrue(listening)
        await rig.close()
    }

    /// A session ended and the next one started at once: the second keeps the microphone (the hotkey doesn't start
    /// wake-word listening under it), and when it ends listening comes back as it was.
    func testABackToBackAvatarSessionKeepsTheMicrophoneAndListeningComesBackAfter() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        await rig.host.suspendForAvatar()
        XCTAssertFalse(rig.microphone.isRunning)

        await rig.host.resumeAfterAvatar()
        await rig.host.suspendForAvatar()
        try await rig.settle()
        XCTAssertFalse(rig.microphone.isRunning)

        rig.host.toggleListening()
        try await rig.settle()
        XCTAssertFalse(rig.microphone.isRunning)
        rig.host.toggleListening()

        await rig.host.resumeAfterAvatar()
        let listening = await eventually { rig.microphone.isRunning && rig.host.mode != .paused }
        XCTAssertTrue(listening)
        await rig.close()
    }

    /// A session that starts while wake-word listening is still coming back from the last one (its start running)
    /// keeps the microphone, and listening comes back after it.
    func testASessionStartedWhileListeningIsComingBackRestoresItAfter() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        await rig.host.suspendForAvatar()
        let before = rig.microphone.startsBegun
        rig.microphone.holdsStart = true
        await rig.host.resumeAfterAvatar()
        let starting = await eventually { rig.microphone.startsBegun > before }
        XCTAssertTrue(starting)

        let suspended = Task { await rig.host.suspendForAvatar() }
        try await Task.sleep(nanoseconds: 50_000_000)
        rig.microphone.holdsStart = false
        await suspended.value
        try await rig.settle()
        XCTAssertFalse(rig.microphone.isRunning)

        await rig.host.resumeAfterAvatar()
        let listening = await eventually { rig.microphone.isRunning && rig.host.mode != .paused }
        XCTAssertTrue(listening)
        await rig.close()
    }

    /// Live Avatar skips its microphone's audio while the dictation key records.
    func testTheDictationGateIsOnWhileTheDictationKeyRecords() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        let gate = rig.host.dictationGate()
        XCTAssertFalse(gate())

        rig.host.beginDictationCapture(1)
        let recording = await eventually { gate() }
        XCTAssertTrue(recording)
        rig.host.endDictationCapture(cancel: true)
        let ended = await eventually { !gate() }
        XCTAssertTrue(ended)
        await rig.close()
    }

    /// A dictation that can't start (the microphone fails) doesn't leave the gate closed, which would leave the live
    /// avatar deaf.
    func testTheDictationGateOpensAgainWhenARecordingCantStart() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        await rig.host.suspendForAvatar()
        let gate = rig.host.dictationGate()
        rig.microphone.startError = FakeMicrophone.Unplugged()
        rig.host.beginDictationCapture(1)
        XCTAssertTrue(gate(), "the avatar mutes at once")
        try await rig.settle()
        XCTAssertFalse(gate())
        await rig.close()
    }

    /// "Mute Jarvis's microphone": the headphones' press mutes Jarvis without closing the microphone (so the next press
    /// reaches it); what it hears is dropped and listening shows as paused, until the next press.
    func testTheHeadphonesMuteDropsWhatItHearsUntilTheNextPress() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        XCTAssertTrue(rig.host.headphoneMute(true))
        let muted = await eventually { rig.log.messages.contains(AssistantHost.headphoneMutedMessage) }
        XCTAssertTrue(muted)
        XCTAssertEqual(rig.host.mode, .paused)
        XCTAssertTrue(rig.microphone.isRunning)

        rig.speech.wake.hears("Hey Jarvis, open TextEdit.")
        rig.speech.english.hears("Hey Jarvis, open TextEdit.")
        rig.microphone.feed(TestAudio.phrase())
        try await rig.settle()
        XCTAssertEqual(rig.speech.wake.calls, [])

        XCTAssertTrue(rig.host.headphoneMute(false))
        let listening = await eventually { rig.host.mode == .standby }
        XCTAssertTrue(listening)
        rig.microphone.feed(TestAudio.phrase())
        let opened = await eventually { rig.desktop.opened == ["TextEdit"] }
        XCTAssertTrue(opened)
        await rig.close()
    }

    /// A mute press and an unmute press while the queue is busy: the mute's work finds Jarvis unmuted again and leaves
    /// listening on, rather than dropping every phrase while it shows as listening.
    func testAMuteUndoneBeforeItsWorkRunsLeavesJarvisListening() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        let gate = Locked(true)
        let busy = blockQueue(rig, gate)
        XCTAssertTrue(rig.host.headphoneMute(true))
        XCTAssertTrue(rig.host.headphoneMute(false))
        gate.value = false
        await busy.value
        try await rig.settle()

        XCTAssertEqual(rig.host.mode, .standby)
        XCTAssertFalse(rig.host.pausePending.value)
        XCTAssertTrue(rig.microphone.isRunning)
        rig.speech.wake.hears("Hey Jarvis, open TextEdit.")
        rig.speech.english.hears("Hey Jarvis, open TextEdit.")
        rig.microphone.feed(TestAudio.phrase())
        let opened = await eventually { rig.desktop.opened == ["TextEdit"] }
        XCTAssertTrue(opened)
        await rig.close()
    }

    /// The dictation key tapped before a mute press, both waiting on a busy queue: the dictation ends the mute, and
    /// afterwards voice listening carries on with the microphone on.
    func testADictationQueuedBeforeAMuteLeavesJarvisListening() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        _ = await rig.startListening()
        let gate = Locked(true)
        let busy = blockQueue(rig, gate)
        rig.host.beginDictationCapture(1)
        rig.host.headphoneMute(true)
        gate.value = false
        await busy.value
        let recording = await eventually { rig.log.labels.contains(DictationLabels.listening) }
        XCTAssertTrue(recording)
        rig.microphone.feed(TestAudio.tone(1))
        rig.speech.english.hears("hello world")
        rig.host.endDictationCapture(cancel: false)
        let typed = await eventually { rig.desktop.typed.count == 1 }
        try await rig.settle()

        XCTAssertTrue(typed)
        XCTAssertEqual(rig.host.mode, .standby)
        XCTAssertFalse(rig.host.pausePending.value)
        XCTAssertTrue(rig.microphone.isRunning)
        await rig.close()
    }

    /// Resuming listening and the dictation key end the headphones' mute and unmute the app's input; after the
    /// dictation, listening stays paused as it was.
    func testResumingOrDictatingEndsTheHeadphonesMute() async throws {
        var settings = HostRig.settings()
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        let released = Locked<[String]>([])
        rig.host.releaseInputMute = { reason in released.update { $0.append(reason) } }
        _ = await rig.startListening()
        XCTAssertEqual(released.value, [], "nothing was muted")

        rig.host.headphoneMute(true)
        let paused = await eventually { rig.host.mode == .paused }
        XCTAssertTrue(paused)
        rig.host.toggleListening()
        let resumed = await eventually { rig.host.mode == .standby }
        XCTAssertTrue(resumed)
        XCTAssertEqual(released.value, ["listening"])

        rig.host.headphoneMute(true)
        let pausedAgain = await eventually { rig.host.mode == .paused }
        XCTAssertTrue(pausedAgain)
        await dictate(rig, 1, "hello world")
        let typed = await eventually { rig.desktop.typed.count == 1 }
        try await rig.settle()
        XCTAssertTrue(typed)
        XCTAssertEqual(released.value, ["listening", "dictation"])
        XCTAssertEqual(rig.host.mode, .paused)
        XCTAssertFalse(rig.microphone.isRunning)
        await rig.close()
    }

    /// Live Avatar takes the microphone unmuted; a press while it has it changes nothing, and listening stays paused
    /// after it, as it was when the session began.
    func testLiveAvatarEndsTheHeadphonesMuteAndAPressDuringItChangesNothing() async throws {
        let rig = HostRig()
        let released = Locked<[String]>([])
        rig.host.releaseInputMute = { reason in released.update { $0.append(reason) } }
        _ = await rig.startListening()
        rig.host.headphoneMute(true)
        let paused = await eventually { rig.host.mode == .paused }
        XCTAssertTrue(paused)

        await rig.host.suspendForAvatar()
        XCTAssertEqual(released.value, ["Live Avatar"])
        XCTAssertFalse(rig.microphone.isRunning)
        XCTAssertFalse(rig.host.headphoneMute(true))

        await rig.host.resumeAfterAvatar()
        try await rig.settle()
        XCTAssertEqual(rig.host.mode, .paused)
        XCTAssertFalse(rig.microphone.isRunning)
        await rig.close()
    }

    /// Holds the host's work queue with an item of its own until `gate` is false, once that item is running.
    private func blockQueue(_ rig: HostRig, _ gate: Locked<Bool>) -> Task<Void, Never> {
        let running = Locked(false)
        let task = Task<Void, Never> {
            try? await rig.host.runOnQueue {
                running.value = true
                while gate.value {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
            }
        }

        while !running.value {
            Thread.sleep(forTimeInterval: 0.005)
        }

        return task
    }

    /// A dictation with the dictation key: `words` are what the speech model hears.
    private func dictate(_ rig: HostRig, _ id: Int, _ words: String) async {
        rig.host.beginDictationCapture(id)
        let recording = await eventually { rig.log.labels.filter { $0 == DictationLabels.listening }.count == id }
        XCTAssertTrue(recording)
        rig.microphone.feed(TestAudio.tone(1))
        rig.speech.english.hears(words)
        rig.host.endDictationCapture(cancel: false)
    }
}
