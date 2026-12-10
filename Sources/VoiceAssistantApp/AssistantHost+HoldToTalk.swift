import Foundation
import ThumbFreeCore
import ThumbFreeMac
import VoiceAssistantCore

/// What the hold-to-talk key is recording: its number, and once the key has been held long enough to show, the mode
/// the controller was in (`InteractionController.beginHeldCommand`).
struct HeldCommand: Equatable, Sendable {
    let id: Int
    var before: InteractionMode?
}

// Hold-to-talk (Settings › Speed): hold the key, say a command, let go, and it runs as a command at once, with no wake
// word and no wait for a pause. Its recording is the dictation's (`capturing`), so the wake word isn't listened for
// while the key is held and Live Avatar's dictation gate covers it; it works while listening is paused and during a
// Live Avatar session, as the dictation key does. Also the fast English model for commands, and the timing line.
extension AssistantHost {
    /// The label the pill shows while the hold-to-talk key is held.
    public static let holdToTalkLabel = "Listening, release to send"

    /// The most of a held command that's heard: Whisper's window (`audioContextSize` 768 covers 15 s).
    static let maxHeldSeconds = 15

    // MARK: Hold-to-talk

    /// The hold-to-talk key went down on its own (`HoldToTalkKeys.Command.start`): records from now, quietly, until
    /// `showHeldCommand` (the key is still held) or `endHeldCommand`. `id` names this hold.
    public func beginHeldCommand(_ id: Int) {
        guard settings.holdToTalkKey != .off else { return }
        if controller.isBrainRunning {
            // As for speech: the request running would otherwise be followed by this one, late, on a changed screen.
            report(.info, "Still working on your last request. Press Esc to stop it.")
            return
        }

        captureRequested.value = true
        enqueue { [self] in await beginHeld(id) }
    }

    /// The key has been held `HoldToTalkKeys.minimumHold`: Jarvis listens for a command, and the pill says so.
    public func showHeldCommand(_ id: Int) {
        enqueue { [self] in showHeld(id) }
    }

    /// The key was let go: what was said is transcribed and run as a command, unless `cancel` (a tap, a shortcut, Esc).
    public func endHeldCommand(cancel: Bool) {
        let releasedAt = parts.clock()
        captureRequested.value = false
        enqueue { [self] in try await endHeld(cancel: cancel, releasedAt: releasedAt) }
    }

    /// Whether the hold-to-talk key is recording a command now. Safe from any thread.
    public var isHoldingCommand: Bool { heldCommand.value != nil }

    private func beginHeld(_ id: Int) async {
        defer { captureRequested.value = false }
        guard !capturing.value, heldCommand.value == nil else { return }
        guard englishModel.value != nil else {
            report(.warning, "Still loading the speech model…")
            return
        }

        captured.value = []
        if !parts.microphone.isRunning {
            do {
                try await parts.microphone.start()
                captureStartedMicrophone = true
            } catch {
                Log.error("microphone start failed: \(Log.kind(of: error))")
                report(.error, Self.microphoneProblem)
                return
            }
        }

        lastLevel.value = 0
        dictationSilence.value = AudioCapture.SilenceWatch(sampleRate: Self.sampleRate)

        // The wake word isn't listened for while the key is held: phrases voice listening was hearing are dropped.
        generation.update { $0 += 1 }
        resetSegmenter()
        heldCommand.value = HeldCommand(id: id)
        capturing.value = true
    }

    private func showHeld(_ id: Int) {
        guard var held = heldCommand.value, held.id == id, held.before == nil, capturing.value,
              let before = controller.beginHeldCommand()
        else { return }
        held.before = before
        heldCommand.value = held
        Log.info("hold-to-talk: listening")
        currentMode.value = controller.mode
        sounds.play(.wake)
        postActivity(Self.holdToTalkLabel)
    }

    /// Stops the held command's recording; runs what was said unless `cancel`. Queue only.
    func endHeld(cancel: Bool, releasedAt: TimeInterval) async throws {
        guard let held = heldCommand.exchange(nil) else { return }
        capturing.value = false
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
            if let before = held.before {
                _ = controller.cancelHeldCommand(before)
            }

            currentMode.value = controller.mode
            postActivity(nil)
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
