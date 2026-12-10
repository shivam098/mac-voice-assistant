import Foundation
import ThumbFreeCore
import ThumbFreeMac
import VoiceAssistantCore

/// What the hold-to-talk key is recording: its number; whether the hold is confirmed (held `HoldToTalkKeys.minimumHold`
/// with no other key), which is when it takes the microphone; and once Jarvis listens for it, the mode the controller
/// was in (`InteractionController.beginHeldCommand`).
struct HeldCommand: Equatable, Sendable {
    let id: Int
    var confirmed = false
    var before: InteractionMode?
}

// Hold-to-talk (Settings › Speed): hold the key, say a command, let go, and it runs as a command at once, with no wake
// word and no wait for a pause. Until the hold is confirmed (0.3 s with no other key: not a ⌘ shortcut) nothing changes:
// the microphone is never started, voice listening carries on, and the audio it hears is also kept for the command, so
// the first words aren't lost. Once confirmed, its recording is the dictation's (`capturing`), so the wake word isn't
// listened for while the key is held and Live Avatar's dictation gate covers it; it works while listening is paused
// (the microphone starts then) and during a Live Avatar session, as the dictation key does. Also the fast English
// model for commands, and the timing line.
extension AssistantHost {
    /// The label the pill shows while the hold-to-talk key is held: its own state, with the level meter and the words
    /// heard so far (`heardSoFar`).
    public static let holdToTalkLabel = StatusPill.holdToTalk

    /// How often the words heard so far are updated while the key is held.
    static let heldPreviewInterval: UInt64 = 600_000_000

    /// The most of a held command that's heard: Whisper's window (`audioContextSize` 768 covers 15 s).
    static let maxHeldSeconds = 15

    /// A hold recording this long is stopped (its key-up may have been lost): `maxHeldSeconds` and a margin.
    static let heldLimitSeconds = maxHeldSeconds + 2

    /// What the pill says when a hold went on too long.
    static let heldTooLong = "That hold went on too long, so I stopped listening. Hold the key again to give a command."

    // MARK: Hold-to-talk

    /// The hold-to-talk key went down on its own (`HoldToTalkKeys.Command.start`): while voice listening has the
    /// microphone, what it hears is also kept from now, until `showHeldCommand` (the key is still held: the hold is
    /// confirmed) or `endHeldCommand`. Nothing else changes yet, as this may be a ⌘ shortcut. `id` names this hold.
    public func beginHeldCommand(_ id: Int) {
        guard settings.holdToTalkKey != .off else { return }
        if controller.isBrainRunning {
            // As for speech: the request running would otherwise be followed by this one, late, on a changed screen.
            report(.info, "Still working on your last request. Press Esc to stop it.")
            return
        }

        guard !capturing.value, !captureRequested.value, heldCommand.value == nil else { return }
        captured.value = []
        limitReached.value = false
        heldCommand.value = HeldCommand(id: id)
        holdBuffering.value = parts.microphone.isRunning
    }

    /// The key has been held `HoldToTalkKeys.minimumHold` with no other key: the hold takes the microphone (starting it
    /// if listening is paused), voice listening's half-heard phrase is dropped (its audio is the command's), and Jarvis
    /// listens for the command, which the pill says.
    public func showHeldCommand(_ id: Int) {
        guard var held = heldCommand.value, held.id == id, !held.confirmed else { return }
        held.confirmed = true
        heldCommand.value = held
        captureRequested.value = true

        // A deliberate hold, as the dictation key, ends the headphones' mute (muted, the samples are dropped).
        releaseHeadphoneMute("hold-to-talk")
        generation.update { $0 += 1 }
        resetSegmenter()

        // Recording before the voice's feed stops, so no audio is missed in between.
        capturing.value = true
        holdBuffering.value = false
        enqueue { [self] in await confirmHeld(id) }
    }

    /// The key was let go: what was said is transcribed and run as a command, unless `cancel` (a tap, a shortcut, Esc).
    /// An unconfirmed hold (a shortcut, a tap) is dropped as if it never happened.
    public func endHeldCommand(cancel: Bool) {
        let releasedAt = parts.clock()
        guard let held = heldCommand.value else { return }
        if !held.confirmed {
            if cancel {
                dropUnconfirmedHold()
                return
            }

            // Let go just as it was being confirmed.
            showHeldCommand(held.id)
        }

        captureRequested.value = false
        enqueue { [self] in try await endHeld(cancel: cancel, releasedAt: releasedAt) }
    }

    /// Whether the hold-to-talk key is recording a command now. Safe from any thread.
    public var isHoldingCommand: Bool { heldCommand.value?.confirmed == true }

    private func dropUnconfirmedHold() {
        holdBuffering.value = false
        heldCommand.value = nil
        captured.value = []
    }

    private func confirmHeld(_ id: Int) async {
        guard heldCommand.value?.id == id else { return }
        func stop(_ problem: String) {
            report(.warning, problem)
            heldCommand.value = nil
            capturing.value = false
            captured.value = []
            captureRequested.value = false
        }

        guard englishModel.value != nil else {
            stop("Still loading the speech model…")
            return
        }

        if !parts.microphone.isRunning {
            do {
                try await parts.microphone.start()
                captureStartedMicrophone = true
            } catch {
                Log.error("microphone start failed: \(Log.kind(of: error))")
                stop(Self.microphoneProblem)
                return
            }
        }

        lastLevel.value = 0
        dictationSilence.value = AudioCapture.SilenceWatch(sampleRate: Self.sampleRate)
        guard var held = heldCommand.value, held.id == id, let before = controller.beginHeldCommand() else { return }
        held.before = before
        heldCommand.value = held
        Log.info("hold-to-talk: listening")
        currentMode.value = controller.mode
        sounds.play(.wake)
        postActivity(Self.holdToTalkLabel)
        if settings.livePreview, let (model, _) = commandRecognizer() {
            heldPreview.value = Task.detached { [self] in await runHeldPreview(model, id) }
        }
    }

    /// The words heard so far, every `heldPreviewInterval` while the hold `id` records, for the pill (`heardSoFar`).
    private func runHeldPreview(_ model: SpeechModel, _ id: Int) async {
        var heard = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: Self.heldPreviewInterval)
            guard !Task.isCancelled, heldCommand.value?.id == id else { return }
            let audio = captured.value
            guard audio.count - heard >= Self.sampleRate * 3 / 10, audio.count >= Self.sampleRate / 2 else { continue }
            heard = audio.count
            let samples = Array(audio.prefix(Self.maxHeldSeconds * Self.sampleRate))

            // Never cancelled mid-run: the command's own transcription waits for it.
            guard let result = try? await transcribe(model, samples, cancellable: false) else { continue }
            let text = TranscriptText.clean(result.text)
            if !Task.isCancelled && !(samples.count < Self.sampleRate * 5 / 2 && Self.isHallucination(text)) {
                raise(heardSoFar, text.isEmpty ? nil : text)
            }
        }
    }

    /// Stops the words heard so far, waiting for a pass in progress so the model is free.
    private func stopHeldPreview() async {
        if let task = heldPreview.exchange(nil) {
            task.cancel()
            await task.value
        }
    }

    /// The held recording reached `heldLimitSeconds` (capture thread): the hold is stopped and thrown away, the key's
    /// state is forgotten (`heldCommandStopped`), and the pill says why.
    func heldLimitReached() {
        guard let held = heldCommand.value, held.confirmed else { return }
        Log.info("hold-to-talk: stopped at \(Self.heldLimitSeconds) s")
        captureRequested.value = false
        raise(heldCommandStopped, held.id)
        enqueue { [self] in
            guard heldCommand.value?.id == held.id else { return }
            try await endHeld(cancel: true, releasedAt: parts.clock(), notice: Self.heldTooLong)
        }
    }

    /// Stops the held command's recording; runs what was said unless `cancel`, when `notice` says why. Queue only.
    func endHeld(cancel: Bool, releasedAt: TimeInterval, notice: String? = nil) async throws {
        guard let held = heldCommand.exchange(nil) else { return }
        captureRequested.value = false
        capturing.value = false
        await stopHeldPreview()
        let audio = captured.exchange([])
        if captureStartedMicrophone || pausePending.value || controller.mode == .paused {
            captureStartedMicrophone = false
            await stopMicrophone()
        }

        if parts.microphone.isRunning {
            generation.update { $0 += 1 }
            resetSegmenter()
        }

        func restore() {
            if let notice {
                // Said while Jarvis still listens for the command, so the notch keeps it after standby comes back.
                let mode = currentMode.value
                post { [self] in status.send(AssistantStatus(mode: mode, kind: .warning, message: notice)) }
            }

            if let before = held.before {
                _ = controller.cancelHeldCommand(before)
            }

            currentMode.value = controller.mode
            postActivity(nil)
            raise(heardSoFar, nil)
        }

        if cancel {
            Log.info("hold-to-talk: cancelled")
            restore()
            return
        }

        let speech = try await speechIn(audio)
        guard !speech.isEmpty else {
            Log.info("hold-to-talk: no speech in \(audio.count * 1000 / Self.sampleRate)ms")
            restore()
            if held.before != nil {
                report(.info, "I didn't hear a command.")
            }

            return
        }

        let before = held.before ?? controller.beginHeldCommand() ?? controller.mode
        currentMode.value = controller.mode
        postActivity(DictationLabels.transcribing)
        guard let (model, fast) = commandRecognizer() else {
            restore()
            return
        }

        let result = try await transcribe(model, speech)
        let heardAt = parts.clock()
        let audioMs = speech.count * 1000 / Self.sampleRate
        Log.info(
            "hold-to-talk: audio=\(audioMs)ms asr=\(Self.ms(result.elapsed))ms model=\(fast ? "parakeet" : "whisper")")
        postActivity(nil)
        if audioMs < 2500 && Self.isHallucination(result.text) {
            _ = controller.cancelHeldCommand(before)
            currentMode.value = controller.mode
            return
        }

        do {
            try await actions.run { [self] in
                try await controller.handleHeldCommand(
                    result.text, result.probability, unscored: fast, before: before)
            }
            logTiming(
                via: "hold", asr: fast ? "parakeet" : "whisper", silenceMs: 0, speechEnd: releasedAt, heard: heardAt)
        } catch is ControllerBusy {
            report(.info, "Still working on your last request.")
        }

        currentMode.value = controller.mode
        postActivity(nil)
    }

    /// The speech in a held command's recording, from just before it starts to just after it ends (Silero), at most
    /// `maxHeldSeconds`; empty when there's none.
    private func speechIn(_ audio: [Float]) async throws -> [Float] {
        guard audio.count >= Self.sampleRate / 4 else { return [] }
        var speech = audio
        if let detector = detector.value {
            let regions = try await Blocking.run { try detector.detect(audio) }
            guard let first = regions.first, let last = regions.last else { return [] }
            let pad = 0.25
            let start = max(0, Int((first.start - pad) * Double(Self.sampleRate)))
            let end = min(audio.count, Int((last.end + pad) * Double(Self.sampleRate)))
            speech = start < end ? Array(audio[start..<end]) : []
        }

        return Array(speech.prefix(Self.maxHeldSeconds * Self.sampleRate))
    }

    // MARK: The fast English model for commands

    /// The model a command is heard with, and whether it's the fast English one (no confidence): Parakeet 110M when
    /// Settings › Command recognition says so, it's loaded, and dictation is in English; Whisper small.en otherwise.
    func commandRecognizer() -> (SpeechModel, Bool)? {
        if let fast = fastCommandModel() {
            return (fast, true)
        }

        return englishModel.value.map { ($0, false) }
    }

    /// Parakeet 110M for commands, when Settings › Command recognition › Fast English model is on, it's loaded, and
    /// dictation is in English (Hindi + English keeps Whisper); nil otherwise.
    func fastCommandModel() -> SpeechModel? {
        guard settings.commandRecognition == .fastEnglish, !hinglishOn.value else { return nil }
        return settings.englishDictationModel == CommandRecognition.fastModel
            ? dictationModel.value : commandModel.value
    }

    /// Downloads (the first time) and loads Parakeet 110M for commands in the background, unless English dictation
    /// loads it anyway (its Standard model). Commands are heard with Whisper meanwhile.
    func ensureCommandModelLoading() {
        guard settings.commandRecognition == .fastEnglish,
              settings.englishDictationModel != CommandRecognition.fastModel,
              let spec = CommandRecognition.fastModel.spec
        else { return }
        hinglishGate.withLock {
            if commandModel.value == nil && commandLoad == nil {
                commandLoad = Task.detached { [self] in await loadCommandModel(spec) }
            }
        }
    }

    private func loadCommandModel(_ spec: ModelSpec) async {
        let models = parts.models
        do {
            if !models.isInstalled(spec) {
                Log.info("downloading \(spec.id) for commands")
                try await models.download(spec) { _ in }
            }

            let speech = parts.speech
            let directory = models.directory(of: spec)
            let threads = settings.threads
            let started = parts.clock()
            let model = try await Blocking.run(cancellable: false) {
                try speech.loadDictationModel(spec, from: directory, threads: threads)
            }

            _ = try? await transcribe(model, Self.silence, cancellable: false)
            if Task.isCancelled {
                model.close()
                return
            }

            commandModel.value = model
            Log.info("\(spec.id) for commands loaded in \(Self.ms(parts.clock() - started)) ms")
        } catch is CancellationError {
        } catch {
            Log.error("\(spec.id) for commands failed: \(Log.kind(of: error))")
            report(.warning, "Couldn't get the fast English model for commands, so commands use Whisper.")
        }
    }

    // MARK: Timing

    /// The pause the segmenter waits for before a voice command's utterance ends.
    var segmenterSilenceMs: Int {
        currentMode.value == .dictation
            ? max(settings.endSilenceMs, settings.dictationEndSilenceMs) : settings.endSilenceMs
    }

    /// One line per command, for comparing Fast and Accurate (and hold-to-talk and the wake word) from the log, never
    /// words: the pause waited for (voice), end of speech to transcript, transcript to fixed command or plan, then to
    /// the action done. `speechEnd`: the utterance was ready (voice) or the key was let go (hold); `heard`: the
    /// transcript was ready. Nothing when no command ran.
    func logTiming(via: String, asr: String, silenceMs: Int, speechEnd: TimeInterval, heard: TimeInterval) {
        let toText = Int(((heard - speechEnd) * 1000).rounded())
        let handled = Int(((parts.clock() - heard) * 1000).rounded())
        if let line = Self.timingLine(
            controller.lastTiming, speed: settings.speed, via: via, asr: asr, silenceMs: silenceMs, toTextMs: toText,
            handledMs: handled) {
            Log.info(line)
        }
    }

    /// The timing line (`logTiming`): "timing: speed=fast via=hold asr=parakeet end→text=120ms text→plan=850ms
    /// →done=300ms total=1270ms". `handledMs` runs from the transcript to the action done, and includes the plan.
    static func timingLine(
        _ timing: CommandTiming, speed: AssistantSpeed, via: String, asr: String, silenceMs: Int, toTextMs: Int,
        handledMs: Int
    ) -> String? {
        guard timing.outcome != .nothing else { return nil }
        let decided = min(handledMs, timing.planMs ?? 0)
        let pause = silenceMs > 0 ? " pause=\(silenceMs)ms" : ""
        return "timing: speed=\(speed.settingsName.lowercased()) via=\(via) asr=\(asr)\(pause) end→text=\(toTextMs)ms "
            + "text→\(timing.outcome.rawValue)=\(decided)ms →done=\(handledMs - decided)ms "
            + "total=\(silenceMs + toTextMs + handledMs)ms"
    }
}
