import Foundation
import ThumbFreeCore
import ThumbFreeMac
import VoiceAssistantCore

// Tap-to-dictate (Fn or Right Option), its live preview, Hindi + English, paste-last, and the text that couldn't be
// typed: the dictation half of windows-voice-assistant `AssistantHost`.
extension AssistantHost {
    // MARK: Tap-to-dictate

    /// Starts recording for a dictation, which works while listening is paused too. `id` names this recording in
    /// `captureStopped`.
    public func beginDictationCapture(_ id: Int) {
        captureRequested.value = true
        enqueue { [self] in await beginCapture(id) }
    }

    /// Stops the dictation's recording; transcribes and types it unless `cancel`.
    public func endDictationCapture(cancel: Bool) {
        captureRequested.value = false
        enqueue { [self] in try await endCapture(cancel: cancel) }
    }

    private func beginCapture(_ id: Int) async {
        // From here `capturing` says whether it records: the flag only covered the wait for the queue, and a start
        // that fails (no model yet, no microphone) mustn't leave the live avatar deaf.
        defer { captureRequested.value = false }
        if capturing.value {
            return
        }

        captureId.value = id
        guard let english = englishModel.value else {
            report(.warning, "Still loading the speech model…")
            raise(captureStopped, id)
            return
        }

        // A recording that ended early (cancelled, silence) may have kept a model that's no longer chosen.
        releaseAccurateIfUnused()
        captured.value = []

        // Muted with the headphones: the dictation key means listen. Voice listening stays paused.
        releaseHeadphoneMute("dictation")
        if !parts.microphone.isRunning {
            do {
                try await parts.microphone.start()
                captureStartedMicrophone = true
            } catch {
                Log.error("microphone start failed: \(Log.kind(of: error))")
                report(.error, Self.microphoneProblem)
                raise(captureStopped, id)
                return
            }
        }

        limitReached.value = false
        lastLevel.value = 0
        dictationSilence.value = AudioCapture.SilenceWatch(sampleRate: Self.sampleRate)
        dictationBusy.value = true

        // Phrases voice listening finished before the key was tapped (still queued) are dropped, not run mid-recording.
        generation.update { $0 += 1 }
        capturing.value = true
        // English dictation's own model once it's loaded; Whisper small.en until then.
        let englishDictation = dictationModel.value ?? english
        captureModel = englishDictation
        var previewModel: SpeechModel? = englishDictation
        if hinglishOn.value {
            let chosen = hinglishForTyping()
            if accurateOn.value && accurateModel.value == nil {
                // Retries after a failed download or load, too.
                ensureHinglishLoading()
            }

            if let chosen {
                captureModel = chosen

                // The accurate model takes seconds per pass: the live preview uses the fast one (or is skipped).
                previewModel = chosen === accurateModel.value ? hinglishModel.value : chosen
                if accurateOn.value && chosen !== accurateModel.value {
                    report(
                        .warning,
                        "The accurate Hindi + English model is still loading; this dictation uses the fast one.")
                }
            } else {
                ensureHinglishLoading()
                report(.warning, "The Hindi + English model isn't ready yet; this dictation uses English.")
            }
        }

        capturePractice.value = practice.active
        if capturePractice.value != nil {
            Log.info("dictation for the guide's practice box")
        }

        sounds.play(.startTyping)
        postActivity(DictationLabels.listening)

        // The last dictation's box is likely where this one goes: a word fixed there by hand is noticed now.
        checkCorrection()

        // Typed as it's spoken, by the model that types it: not by the accurate Hindi + English model, whose preview
        // runs on the fast one, nor into the guide's practice boxes.
        liveDictation = nil
        liveSession = nil
        liveSerial += 1
        let serial = liveSerial
        livePhrases.value = ([], 0)
        previewWords.value = 0
        previewText.value = ""
        if settings.liveTyping && capturePractice.value == nil, let model = captureModel,
           model !== accurateModel.value {
            liveDictation = try? controller.startLiveDictation()
        }

        if liveDictation != nil, let model = captureModel {
            if let streaming = model as? StreamingSpeechModel, let session = try? streaming.startSession() {
                Log.info("dictation typed as it's spoken, streaming")
                liveSession = session
                previewTask.value = Task.detached { [self] in await runStreaming(session, serial) }
            } else {
                Log.info("dictation typed as it's spoken")
                previewTask.value = Task.detached { [self] in await runPreview(model, live: serial) }
            }
        } else if settings.livePreview, let previewModel {
            previewTask.value = Task.detached { [self] in await runPreview(previewModel, live: nil) }
        }
    }

    /// - Parameters:
    ///   - cancel: Throws the recording away instead of typing it.
    ///   - onlyId: Stops only if this recording is still the one in progress (the time limit).
    func endCapture(cancel: Bool, onlyId: Int? = nil) async throws {
        guard capturing.value else { return }
        if heldCommand.value != nil {
            // The hold-to-talk key's recording, not a dictation: only ever cancelled from here (pausing).
            if onlyId == nil {
                try await endHeld(cancel: true, releasedAt: parts.clock())
            }

            return
        }
        if let onlyId, onlyId != captureId.value {
            return
        }

        capturing.value = false
        let live = liveDictation
        liveDictation = nil
        let session = liveSession
        liveSession = nil
        defer {
            capturePractice.value = nil
            session?.close()
        }

        // "Transcribing…" straight away: stopping the live preview may wait for a pass that is still running.
        postActivity(cancel ? nil : DictationLabels.transcribing)
        defer {
            dictationBusy.value = false
            postActivity(nil)

            // The language may have changed during this recording.
            releaseAccurateIfUnused()
        }

        if captureStartedMicrophone || pausePending.value || controller.mode == .paused {
            // Release the microphone before waiting for a live preview pass that might still be transcribing.
            captureStartedMicrophone = false
            await stopMicrophone()
        }

        await stopPreview()
        let audio = captured.exchange([])
        if parts.microphone.isRunning {
            // Voice listening carries on; drop any half-heard phrase from before the key was tapped, and any phrase
            // the segmenter finished while the live preview was being stopped.
            generation.update { $0 += 1 }
            resetSegmenter()
        }

        sounds.play(cancel ? .standby : .stopTyping)
        if cancel {
            let typedSome = live.map { controller.cancelLiveDictation($0) } ?? false
            report(.info, typedSome ? "Dictation cancelled. The words already typed stay." : "Dictation cancelled.")
            return
        }

        guard let model = captureModel ?? englishModel.value, audio.count >= Self.sampleRate / 4 else { return }
        if let live, live.typedAny {
            try await finishLive(live, audio, model, session)
            return
        }

        // Nothing was typed while it was spoken: the whole recording is heard again, as for any dictation.
        session?.close()
        let previewed = previewText.value
        let previewHeard = Self.wordCount(previewed)
        let practice = capturePractice.value
        guard let pieces = try await transcribePieces(audio, model) else {
            Log.info("dictation result: no speech found audio=\(audio.count * 1000 / Self.sampleRate)ms "
                + "preview-words=\(previewWords.value)"
                + (practice == nil && previewHeard > 0 ? " (typing the preview's \(previewHeard) words)" : ""))
            guard practice == nil, previewHeard > 0 else {
                report(.info, "I didn't hear any speech.")
                return
            }

            try await typeOrRewrite(previewed)
            correctionCheckAt.value = parts.clock() + Self.correctionCheckDelay
            return
        }

        var text = pieces.filter { !$0.isEmpty }.joined(separator: " ")
        let words = Self.wordCount(TranscriptText.clean(text))
        let shown = previewWords.value
        let usesPreview = words == 0 && practice == nil && previewHeard > 0
        Log.info("dictation result: words=\(words) preview-words=\(shown)"
            + (usesPreview ? " (typing the preview's \(previewHeard) words)" : words == 0 ? " (nothing to type)"
                : words < shown ? " (fewer than the preview)" : ""))
        if let box = practice {
            try practiceDictation(text, box)
            return
        }

        if usesPreview {
            // The final pass heard nothing, but the preview showed words: they're typed (or filed) rather than lost.
            text = previewed
        }

        if try await rewroteDictation(text) {
            return
        }

        try insertDictation(text)
        correctionCheckAt.value = parts.clock() + Self.correctionCheckDelay
    }

    /// The end of a dictation typed as it's spoken: the audio after the phrases already kept is heard (a streaming
    /// session hears the rest and its last words), and the rest typed (`InteractionController.finishLiveDictation`).
    private func finishLive(
        _ live: LiveDictation, _ audio: [Float], _ model: SpeechModel, _ session: SpeechSession?
    ) async throws {
        let kept = livePhrases.value
        let phrases: [String]
        if let session {
            try await feed(session, Array(audio[min(session.acceptedSamples, audio.count)...]))
            phrases = try await Blocking.run(cancellable: false) { session.finish() }
                .map { TranscriptText.clean($0) }.filter { !$0.isEmpty }
        } else {
            let tail = Array(audio[min(kept.samples, audio.count)...])
            phrases = try await kept.phrases + (transcribePieces(tail, model) ?? []).filter { !$0.isEmpty }
        }

        // A streaming model's last phrase, cut at a pause, may end in a comma or nothing: the end ends a sentence.
        _ = try controller.finishLiveDictation(live, phrases: phrases, endsSentence: session != nil)
        Log.info("dictation typed as spoken: phrases=\(phrases.count) kept-before-end=\(kept.phrases.count)")
        correctionCheckAt.value = parts.clock() + Self.correctionCheckDelay
    }

    /// Gives a streaming session `audio`, 100 ms at a time.
    private func feed(_ session: SpeechSession, _ audio: [Float]) async throws {
        guard !audio.isEmpty else { return }
        let step = Self.sampleRate / 10
        try await Blocking.run(cancellable: false) {
            for start in stride(from: 0, to: audio.count, by: step) {
                session.accept(Array(audio[start..<min(audio.count, start + step)]))
            }
        }
    }

    /// Gives the streaming session (Live) the audio recorded since the last time, every 0.2 s, and hands what it has
    /// heard to the queue to be typed (`typeLive`) for the dictation `serial` counts.
    private func runStreaming(_ session: SpeechSession, _ serial: Int) async {
        do {
            while true {
                try await Task.sleep(nanoseconds: Self.streamInterval)
                let from = session.acceptedSamples
                let fresh = captured.update { audio in Array(audio[min(from, audio.count)...]) }
                try await feed(session, fresh)
                let phrases = session.finished.map { TranscriptText.clean($0) }.filter { !$0.isEmpty }
                let partial = TranscriptText.clean(session.partial)
                livePhrases.value = (phrases, session.acceptedSamples)
                notePreview(Self.joined(phrases, partial))
                if !Task.isCancelled {
                    enqueue { [self] in try typeLive(serial, phrases, partial) }
                }
            }
        } catch is CancellationError {
        } catch {
            Log.warn("streaming stopped: \(Log.kind(of: error))")
        }
    }

    /// The speech in `audio`, cut into pieces `model` can take and each transcribed and cleaned; nil when there's no
    /// speech in it.
    private func transcribePieces(_ audio: [Float], _ model: SpeechModel) async throws -> [String]? {
        if audio.isEmpty {
            return nil
        }

        // Whisper hears 14 s at a time; English dictation's own model as much as its spec allows (Parakeet 30 s), as
        // ThumbFree does: longer pieces keep its punctuation's context.
        let spec = model === dictationModel.value ? settings.englishDictationModel.spec : nil
        let maxMs = spec.map { $0.maxPieceSamples * 1000 / Self.sampleRate } ?? 14000
        let chunks: [[Float]]
        let regions: [SpeechRegion]
        if let detector = detector.value {
            regions = try await Blocking.run { try detector.detect(audio) }
            chunks = SpeechSegments.chunk(audio, regions, sampleRate: Self.sampleRate, maxMs: maxMs, padMs: 200)
        } else {
            regions = [SpeechRegion(start: 0, end: Double(audio.count) / Double(Self.sampleRate))]
            chunks = SpeechSegments.chunk(audio, regions, sampleRate: Self.sampleRate, maxMs: maxMs, padMs: 0)
        }

        // Where speech was found and how much of the recording was kept (no words or audio): a first region that
        // starts late, or little kept, shows the start was cut before the model heard it.
        let keptMs = chunks.reduce(0) { $0 + $1.count } * 1000 / Self.sampleRate
        let firstMs = regions.first.map { Int($0.start * 1000) }.map(String.init) ?? "none"
        Log.info("dictation speech: audio=\(audio.count * 1000 / Self.sampleRate)ms regions=\(regions.count) "
            + "first-at=\(firstMs)ms kept=\(keptMs)ms pieces=\(chunks.count)")

        if chunks.isEmpty {
            return nil
        }

        var pieces: [String] = []
        for chunk in chunks {
            let result = try await transcribe(model, chunk)
            let which = model === accurateModel.value
                ? " model=hinglish-accurate" : model === hinglishModel.value ? " model=hinglish"
                : spec.map { " model=\($0.id)" } ?? ""
            let audioMs = chunk.count * 1000 / Self.sampleRate
            Log.info("dictation chunk audio=\(audioMs)ms asr=\(Self.ms(result.elapsed))ms\(which)")
            if model === accurateModel.value && isPromptEcho(result.text) {
                Log.info("dropped a repeat of the vocabulary hint")
                continue
            }

            pieces.append(TranscriptText.clean(result.text))
        }

        return pieces
    }

    /// What the dictation key does with its text (the self-test's `ptt:` too): rewrites the selected text when the
    /// text asks to and some is selected, else types it. On the host's queue.
    func typeOrRewrite(_ text: String) async throws {
        if try await rewroteDictation(text) {
            return
        }

        try insertDictation(text)
    }

    /// The dictation asked to rewrite the selected text ("make this shorter") and text was selected: the AI brain
    /// rewrote it, or said why it didn't, as a voice action, so Esc (and pausing) stops it. False: a dictation to type.
    private func rewroteDictation(_ text: String) async throws -> Bool {
        guard controller.mayRewrite(text) else { return false }
        let handled = Locked(false)
        do {
            try await actions.run { [self] in
                handled.value = try await controller.rewriteDictation(text) != nil
            }
        } catch is ControllerBusy {
            // The queue rules it out; the text is then typed as usual.
            return false
        }

        return handled.value
    }

    /// A dictation for the guide's practice box: laid out as the dictation key would type it into a box like it, and
    /// given to the box. Nothing is typed, filed or kept.
    private func practiceDictation(_ text: String, _ box: PracticeTarget) throws {
        let laidOut: String
        do {
            laidOut = try controller.practiceDictation(text, into: box.target)
        } catch is ControllerBusy {
            enqueue { [self] in try practiceDictation(text, box) }
            return
        }

        if DotNet.isNullOrWhiteSpace(laidOut) {
            report(.info, "I didn't catch anything to type.")
            return
        }

        box.insert(laidOut)
    }

    // MARK: Learning from corrections

    /// How long after a dictation is typed a word fixed by hand in it is looked for, unless another dictation starts
    /// first.
    static let correctionCheckDelay: TimeInterval = 20

    func checkCorrectionWhenDue() {
        guard let due = correctionCheckAt.value, parts.clock() >= due, !capturing.value else { return }
        correctionCheckAt.value = nil
        checkCorrection()
    }

    /// Asks, through `wordSuggested`, whether to add a word of the last dictation fixed by hand into a spelling the
    /// word list doesn't have yet. Nothing is added without "Add".
    func checkCorrection() {
        guard let found = controller.correctedWord() else { return }
        let listed = settings.dictationVocabulary + controller.learnedWords
        guard !listed.contains(where: { DotNet.equalsOrdinalIgnoreCase($0, found.to) }) else { return }
        Log.info("a word of the last dictation was fixed by hand: asking to add it")
        raise(wordSuggested, WordSuggestion(heard: found.from, word: found.to))
    }

    /// "What do you do?" in the first-run guide: the role's names and terms (ThumbFreeCore's `Professions`) are added
    /// to "Words I use often" and spell dictation from the next one, and settings.json keeps the role and the words, as
    /// Settings' Save does. `done` gets the words added (none when they were all there), through `post`; nil when
    /// settings.json couldn't be saved.
    public func addProfession(_ role: String, done: @escaping @Sendable ([String]?) -> Void) {
        enqueue { [self] in
            let added: [String]?
            do {
                var file = try AppSettings.loadForEdit(from: paths.settingsFile)
                let before = file.dictationVocabulary
                let words = SettingsModel.rows(Professions.addTo(before.joined(separator: "\n"), role))
                file.profession = role
                file.dictationVocabulary = words
                try file.save(to: paths.settingsFile)
                let new = words.filter { word in !before.contains { DotNet.equalsOrdinalIgnoreCase($0, word) } }
                for word in new {
                    controller.learnWord(word)
                    raise(wordAdded, word)
                }

                added = new
            } catch {
                Log.warn("couldn't save a profession's words: \(Log.kind(of: error))")
                report(.warning, "Couldn't save your field's words to the settings.")
                added = nil
            }

            post { done(added) }
        }
    }

    /// "Add": `word` is spelled that way from the next dictation, and added to "Words I use often" in settings.json.
    public func addLearnedWord(_ word: String) {
        enqueue { [self] in
            controller.learnWord(word)
            do {
                var file = try AppSettings.loadForEdit(from: paths.settingsFile)
                if !file.dictationVocabulary.contains(where: { DotNet.equalsOrdinalIgnoreCase($0, word) }) {
                    file.dictationVocabulary.append(word)
                    try file.save(to: paths.settingsFile)
                }

                raise(wordAdded, word)
                report(.success, "Added “\(word)” to Words I use often.")
            } catch {
                Log.warn("couldn't add a learned word to the settings: \(Log.kind(of: error))")
                report(.warning, "“\(word)” is spelled that way until Voice Assistant restarts; couldn't save it.")
            }
        }
    }

    /// The recording reached `maxDictationSeconds`: finish it as if the key was tapped.
    func finishAtLimit(_ id: Int) async throws {
        guard capturing.value, id == captureId.value else { return }
        let seconds = settings.maxDictationSeconds
        Log.info("dictation reached the \(seconds)s limit")
        raise(captureStopped, id)
        try await endCapture(cancel: false, onlyId: id)
        let limit = seconds % 60 == 0 ? "\(seconds / 60) minute\(seconds == 60 ? "" : "s")" : "\(seconds) seconds"
        report(.info, "Dictation stops by itself after \(limit). Tap \(settings.dictationKeyLabel) to keep going.")
    }

    /// The controller's `insertDictation`. If another call was running, which the queue rules out, the text is kept
    /// and typed once that call has ended (the controller's contract).
    private func insertDictation(_ text: String) throws {
        do {
            try controller.insertDictation(text)
        } catch is ControllerBusy {
            enqueue { [self] in try insertDictation(text) }
        }
    }

    // MARK: The live preview

    /// Types what's final of the dictation `serial` counts, if it's still being spoken, and shows the rest (on the
    /// queue). The next update brings the same phrases again if the controller was busy.
    func typeLive(_ serial: Int, _ phrases: [String], _ partial: String) throws {
        guard let live = liveDictation, serial == liveSerial, capturing.value else { return }
        let pending: String
        do {
            pending = try controller.updateLiveDictation(live, phrases: phrases, partial: partial)
        } catch is ControllerBusy {
            return
        }

        if settings.livePreview {
            raise(dictationPreview, DotNet.replace(DotNet.replace(pending, "\r", ""), "\n", " ↵ "))
        }
    }

    /// Transcribes the recording so far every 0.6 s and shows it as it grows (C#'s `RunPreviewAsync`). For a dictation
    /// typed as it's spoken (`live`, its serial), each pause also ends a phrase, which is kept and handed to the queue
    /// to be typed (`typeLive`).
    private func runPreview(_ model: SpeechModel, live serial: Int?) async {
        let rate = Self.sampleRate
        var detect: (([Float]) throws -> [SpeechRegion])?
        if let detector = detector.value {
            detect = { try detector.detect($0) }
        }

        let preview = DictationPreview(
            transcribe: { [self] audio in
                // Never cancelled mid-run: the final transcription waits for it.
                let result = try await transcribe(model, audio, cancellable: false)
                let text = TranscriptText.clean(result.text)
                return audio.count < rate * 5 / 2 && Self.isHallucination(text) ? "" : text
            },
            detect: detect,
            sampleRate: rate,
            phrasePauseMs: serial == nil ? nil : Self.phrasePauseMs)
        var seen = 0
        var updates = 0
        var busy: TimeInterval = 0
        var shown: String?
        do {
            while true {
                try await Task.sleep(nanoseconds: Self.previewInterval)
                let committed = preview.committedSamples
                let newAudio: [Float]? = captured.update { audio in
                    guard audio.count - seen >= rate * 3 / 10 else { return nil }
                    seen = audio.count
                    return Array(audio[min(committed, seen)..<seen])
                }

                guard let pending = newAudio, pending.count >= rate / 2 else { continue }
                let started = parts.clock()
                let text = try await preview.update(pending)
                busy += parts.clock() - started
                updates += 1
                if let serial {
                    let phrases = preview.phrases
                    let partial = preview.tentative
                    livePhrases.value = (phrases, preview.committedSamples)
                    notePreview(Self.joined(phrases, partial))
                    if !Task.isCancelled {
                        enqueue { [self] in try typeLive(serial, phrases, partial) }
                    }

                    continue
                }
                let formatted = text.isEmpty
                    ? "" : DotNet.replace(DotNet.replace(formatter.format(text), "\r", ""), "\n", " ↵ ")
                if !Task.isCancelled && formatted != shown {
                    shown = formatted
                    previewWords.value = Self.wordCount(formatted)
                    notePreview(text)
                    raise(dictationPreview, formatted)
                    capturePractice.value?.showLive(formatted.isEmpty ? nil : formatted)
                }
            }
        } catch is CancellationError {
        } catch {
            Log.warn("live preview stopped: \(Log.kind(of: error))")
        }

        if updates > 0 {
            Log.info("live preview updates=\(updates) avg=\(Self.ms(busy / Double(updates)))ms")
        }
    }

    /// Stops the live preview and waits for a pass in progress, so the model is free.
    func stopPreview() async {
        if let task = previewTask.exchange(nil) {
            task.cancel()
            await task.value
        }

        raise(dictationPreview, nil)
        capturePractice.value?.showLive(nil)
    }

    // MARK: Paste last, and text that couldn't be typed

    /// Types the last dictation again where the cursor is.
    public func pasteLastTranscript() {
        enqueue { [self] in try repeatLastTranscript() }
    }

    private func repeatLastTranscript() throws {
        do {
            try controller.repeatLastTranscript()
        } catch is ControllerBusy {
            enqueue { [self] in try repeatLastTranscript() }
        }
    }

    /// Copies dictated text that couldn't be typed (focus moved) to the clipboard, then forgets it.
    public func copyUntypedText() {
        enqueue { [self] in copyUntyped() }
    }

    private func copyUntyped() {
        let text = controller.untypedText
        if !controller.clearUntypedText() {
            enqueue { [self] in copyUntyped() }
            return
        }

        if let text, !text.isEmpty {
            let copy = parts.copyText
            post { copy(text) }
            report(.success, "Copied the untyped text to the clipboard.")
        } else {
            report(.info, "There's no untyped text.")
        }
    }

    // MARK: Hindi + English

    /// Switches dictation between English and Hindi + English (the language hotkey), keeping the fast or accurate
    /// choice. It applies from the next phrase.
    public func toggleDictationLanguage() {
        enqueue { [self] in applyDictationLanguage(!hinglishOn.value, accurateOn.value) }
    }

    /// Sets the dictation language (the menu); `accurate` picks the larger Hindi + English model. Choosing the
    /// current one again retries a model that failed to download or load.
    public func setDictationLanguage(hinglish: Bool, accurate: Bool = false) {
        enqueue { [self] in
            if hinglish != hinglishOn.value || (hinglish && accurate != accurateOn.value) {
                applyDictationLanguage(hinglish, hinglish ? accurate : accurateOn.value)
            } else if hinglish && englishModel.value != nil {
                ensureHinglishLoading()
            }
        }
    }

    private func applyDictationLanguage(_ on: Bool, _ accurate: Bool) {
        hinglishOn.value = on
        accurateOn.value = accurate
        StateFlags.set(paths.hinglishDictationFlag, on)
        StateFlags.set(paths.hinglishAccurateFlag, accurate)
        let name = on ? accurate ? "hinglish-accurate" : "hinglish" : "english"
        Log.info("dictation language: \(name)")
        raise(dictationLanguageChanged, DictationLanguage(hinglish: on, accurate: accurate))
        if !accurate {
            // Not wanted any more: stop its download or load and free its memory (about 1 GB).
            hinglishGate.withLock { accurateLoad }?.cancel()
            releaseAccurateIfUnused()
        }

        if !on {
            report(.info, "Dictation language: English.")
        } else if let ready = hinglishForTyping(), !accurate || ready === accurateModel.value {
            report(
                .info,
                accurate
                    ? "Dictation language: Hindi + English, accurate (slower; Hindi is typed in Roman letters)."
                    : "Dictation language: Hindi + English (Hindi is typed in Roman letters).")
        } else if englishModel.value != nil {
            ensureHinglishLoading()
        }
    }

    /// The model that types Hindi + English: the accurate one when it's chosen and loaded, else the fast one.
    func hinglishForTyping() -> SpeechModel? {
        if accurateOn.value, let accurate = accurateModel.value {
            return accurate
        }

        return hinglishModel.value
    }

    /// "Words I use often" for spelling (ThumbFreeCore's `Vocabulary.correct`): each entry, a line or a part of one
    /// between commas, once, case aside, in order. All of them: only the Whisper hint stops at 40
    /// (`vocabularyPrompt`), so words added later keep working.
    static func wordList(_ rows: [String]) -> [String] {
        var seen = Set<String>()
        return rows.flatMap { DotNet.split($0, [","]) }.map { DotNet.trim($0) }
            .filter { !$0.isEmpty && seen.insert(DotNet.lowerInvariant($0)).inserted }
    }

    /// The user's vocabulary as a Whisper prompt ("GitHub Copilot, vibe coding, …"); nil when there's none.
    var vocabularyPrompt: String? {
        let words = settings.dictationVocabulary.map { DotNet.trim($0) }.filter { !$0.isEmpty }.prefix(40)
        return words.isEmpty ? nil : words.joined(separator: ", ")
    }

    /// Keeps what the preview heard, unless it's nothing: words it showed are typed even if a later pass, or the final
    /// one, hears none.
    func notePreview(_ heard: String) {
        if !DotNet.isNullOrWhiteSpace(heard) {
            previewText.value = heard
        }
    }

    /// The phrases and the words being said after them, one space apart.
    static func joined(_ phrases: [String], _ partial: String) -> String {
        (phrases + [partial]).filter { !DotNet.isNullOrWhiteSpace($0) }.joined(separator: " ")
    }

    /// Words in `text`, for the log's counts.
    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).filter { $0 != "↵" }.count
    }

    /// On near-silence Whisper can repeat its prompt; such text is dropped instead of typed.
    func isPromptEcho(_ text: String) -> Bool {
        guard let prompt = vocabularyPrompt else { return false }
        let heard = TranscriptText.normalize(text)
        return !heard.isEmpty && DotNet.contains(TranscriptText.normalize(prompt), heard)
    }

    /// Frees the accurate model once it's no longer chosen. A recording that started with it keeps it until it has been
    /// transcribed.
    func releaseAccurateIfUnused() {
        guard !accurateOn.value, !capturing.value, let model = accurateModel.exchange(nil) else { return }

        // Freeing waits for a pass in progress, so it happens off the queue.
        DispatchQueue.global(qos: .utility).async { model.close() }
        Log.info("hinglish-accurate model unloaded")
    }

    /// Downloads (the first time) and loads English dictation's model in the background (`englishDictationModel`), so
    /// dictation and commands keep working with Whisper small.en meanwhile. Nothing for Whisper itself.
    func ensureDictationModelLoading() {
        guard settings.englishDictationModel.spec != nil else { return }
        hinglishGate.withLock {
            if dictationModel.value == nil && dictationLoad == nil {
                dictationLoad = Task.detached { [self] in await loadDictationModel() }
            }
        }
    }

    private func loadDictationModel() async {
        let choice = settings.englishDictationModel
        guard let spec = choice.spec else { return }
        defer {
            // Allows another try after a failure.
            hinglishGate.withLock { dictationLoad = nil }
        }

        let models = parts.models
        let downloading = !models.isInstalled(spec)
        if downloading {
            Log.info("downloading \(spec.id)")
            report(
                .info,
                "Downloading the English dictation model (\(choice.name), about \(choice.downloadSize), one time)… "
                    + "Dictation uses Whisper small.en meanwhile.")
            do {
                let lastTenth = Locked(0)
                try await models.download(spec) { [weak self] percent in
                    guard let self, percent / 10 > lastTenth.value && percent < 100 else { return }
                    lastTenth.value = percent / 10
                    self.report(.info, "Downloading the English dictation model… \(percent)%")
                }

                Log.info("downloaded \(spec.id)")
            } catch is CancellationError {
                Log.info("download of \(spec.id) cancelled")
                return
            } catch {
                Log.error("download of \(spec.id) failed: \(Log.kind(of: error))")
                report(
                    .error,
                    "Couldn't download the English dictation model, so dictation uses Whisper small.en. Check the "
                        + "internet connection and restart Voice Assistant.")
                return
            }
        }

        do {
            let started = parts.clock()
            let speech = parts.speech
            let directory = models.directory(of: spec)
            let threads = settings.threads
            let model = try await Blocking.run(cancellable: false) {
                try speech.loadDictationModel(spec, from: directory, threads: threads)
            }

            do {
                // Not cancellable: the recognizer runs to its end, which must come before the model is freed.
                _ = try await transcribe(model, Self.silence, cancellable: false)
            } catch {
                model.close()
                throw error
            }

            if Task.isCancelled {
                // The app is quitting.
                model.close()
                return
            }

            dictationModel.value = model
            Log.info("\(spec.id) loaded in \(Self.ms(parts.clock() - started)) ms")
            if downloading {
                report(.success, "English dictation now uses \(choice.name).")
            }
        } catch is CancellationError {
        } catch {
            Log.error("\(spec.id) load failed: \(Log.kind(of: error))")
            report(.error, "Couldn't load the English dictation model, so dictation uses Whisper small.en.")
        }
    }

    /// Downloads (the first time) and loads the Hindi + English model or models in the background, so commands keep
    /// working meanwhile. The accurate choice loads both: the fast model drives the live preview.
    func ensureHinglishLoading() {
        hinglishGate.withLock {
            if hinglishModel.value == nil && hinglishLoad == nil {
                hinglishLoad = Task.detached { [self] in await loadHinglish(accurate: false) }
            }

            if accurateOn.value && accurateModel.value == nil && accurateLoad == nil {
                accurateLoad = Task.detached { [self] in await loadHinglish(accurate: true) }
            }
        }
    }

    private func loadHinglish(accurate: Bool) async {
        let file = accurate ? settings.hinglishAccurateModelFile : settings.hinglishModelFile
        let what = accurate ? "accurate Hindi + English model (about 830 MB" : "Hindi + English model (about 80 MB"
        let name = accurate ? "hinglish-accurate" : "hinglish"
        defer {
            // Allows another try after a failure.
            hinglishGate.withLock {
                if accurate {
                    accurateLoad = nil
                } else {
                    hinglishLoad = nil
                }
            }
        }

        do {
            guard try await ensureModel(file, firstRun: false, what: what), let path = parts.models.find(file) else {
                return
            }

            let started = parts.clock()
            let speech = parts.speech

            // Measured on Windows: a word list helps the accurate model spell jargon but makes the fast one output
            // garbage.
            let options = WhisperOptions(
                threads: settings.threads, audioContextSize: settings.audioContextSize,
                prompt: accurate ? vocabularyPrompt : nil)
            let model = try await Blocking.run(cancellable: false) { try speech.loadModel(at: path, options: options) }
            do {
                // Not cancellable: Whisper runs to its end, which must come before the model is freed.
                _ = try await transcribe(model, Self.silence, cancellable: false)
            } catch {
                model.close()
                throw error
            }

            if Task.isCancelled || (accurate && !accurateOn.value) {
                // Another language was chosen (or the app is quitting) while it loaded.
                model.close()
                Log.info("\(name) model no longer needed after loading; unloaded")
                return
            }

            if accurate {
                accurateModel.value = model
            } else {
                hinglishModel.value = model
            }

            Log.info("\(name) model loaded in \(Self.ms(parts.clock() - started)) ms")
            if hinglishOn.value && accurate == accurateOn.value {
                report(
                    .success,
                    accurate
                        ? "Accurate Hindi + English dictation is ready (a few seconds per phrase; Hindi is typed in "
                            + "Roman letters)."
                        : "Hindi + English dictation is ready (Hindi is typed in Roman letters).")
            }
        } catch is CancellationError {
        } catch {
            Log.error("\(name) model load failed: \(Log.kind(of: error))")
            let short = what.components(separatedBy: " (")[0]
            report(.error, "Couldn't load the \(short). Delete it from the models folder and switch it on again.")
        }
    }
}

/// A word of a dictation that was fixed by hand: what was typed, and how it's written now.
public struct WordSuggestion: Equatable, Sendable {
    public let heard: String
    public let word: String

    public init(heard: String, word: String) {
        self.heard = heard
        self.word = word
    }
}
