import CoreGraphics
import Foundation
import ThumbFreeMac
import VoiceAssistantCore
import VoiceAssistantMac
import XCTest
@testable import VoiceAssistantApp

/// Hold-to-talk (Settings › Speed): the key held alone records a command that runs when it's let go; a tap, a
/// shortcut with the key, or Esc throws it away. Also the fast English model hearing commands, Fast mode's model, and
/// Live Avatar not handing failed actions to Copilot CLI in Fast mode.
final class HoldToTalkTests: XCTestCase {
    // MARK: The keys

    func testHoldingTheKeyAloneStartsAndLettingGoFinishes() {
        var keys = HoldToTalkKeys()
        XCTAssertEqual(keys.process(.hold, down: true, at: 10), .start)
        XCTAssertTrue(keys.isHeld)
        XCTAssertNil(keys.process(.hold, down: true, at: 10.1), "modifiers don't repeat: the same press")
        XCTAssertEqual(keys.process(.hold, down: false, at: 11.2), .finish)
        XCTAssertFalse(keys.isHeld)
        XCTAssertNil(keys.process(.hold, down: false, at: 11.3), "a lost press isn't finished")
    }

    func testATapAShortcutOrEscCancelsAndAChordNeverStarts() {
        var keys = HoldToTalkKeys()
        XCTAssertEqual(keys.process(.hold, down: true, at: 0), .start)
        XCTAssertEqual(keys.process(.hold, down: false, at: HoldToTalkKeys.minimumHold - 0.01), .cancel, "a tap")

        XCTAssertEqual(keys.process(.hold, down: true, at: 5), .start)
        XCTAssertEqual(keys.process(.other, down: true, at: 5.1), .cancel, "Right ⌘ C is a shortcut")
        XCTAssertNil(keys.process(.other, down: true, at: 5.2))
        XCTAssertNil(keys.process(.hold, down: false, at: 6), "cancelled once")

        XCTAssertEqual(keys.process(.hold, down: true, at: 7), .start)
        XCTAssertEqual(keys.process(.escape, down: true, at: 7.5), .cancel)
        XCTAssertNil(keys.process(.hold, down: false, at: 8))

        XCTAssertNil(keys.process(.hold, down: true, othersHeld: true, at: 9), "⇧ then Right ⌘ is a chord")
        XCTAssertNil(keys.process(.hold, down: false, at: 10))

        XCTAssertEqual(keys.process(.hold, down: true, at: 11), .start)
        XCTAssertEqual(keys.reset(), .cancel, "keys missed while held")
        XCTAssertNil(keys.process(.hold, down: false, at: 12))

        var off = HoldToTalkKeys(holdKey: .off)
        XCTAssertNil(off.process(.hold, down: true, at: 0))
    }

    /// Under Secure Input the other keys of a shortcut are hidden (Right ⌘ V in a password box): a press then never
    /// starts, and a hold with it on as the key goes up is cancelled, never run.
    func testSecureInputNeverStartsAHoldAndCancelsOneOnRelease() {
        var keys = HoldToTalkKeys()
        XCTAssertNil(keys.process(.hold, down: true, secureInput: true, at: 0))
        XCTAssertNil(keys.process(.hold, down: false, at: 2), "nothing started, nothing to run")

        XCTAssertEqual(keys.process(.hold, down: true, at: 5), .start)
        XCTAssertEqual(keys.process(.hold, down: false, secureInput: true, at: 7), .cancel)

        XCTAssertEqual(keys.process(.hold, down: true, at: 10), .start, "and the next press works")
        XCTAssertEqual(keys.process(.hold, down: false, at: 11), .finish)
    }

    /// The tap asks about Secure Input when the hold key goes down or up, never for other keys.
    @MainActor
    func testTheTapAsksAboutSecureInputForTheHoldKey() async {
        let secure = Locked(true)
        let asked = Locked(0)
        let source = FakeKeySource()
        let tap = HoldToTalkTap(
            holdKey: .rightCommand, source: source, clock: { 0 },
            secureInput: { asked.update { $0 += 1 }; return secure.value })
        let commands = Locked<[HoldToTalkKeys.Command]>([])
        tap.onCommand = { command in commands.update { $0.append(command) } }
        tap.start()
        let down = HotkeyTap.Event(.flagsChanged, keyCode: 0x36, flags: CGEventFlags(rawValue: 0x10_0010))
        let up = HotkeyTap.Event(.flagsChanged, keyCode: 0x36, flags: [])
        source.send(down)
        source.send(HotkeyTap.Event(.keyUp, keyCode: 9))
        source.send(up)
        secure.value = false
        source.send(down)
        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(asked.value, 3)
        XCTAssertEqual(commands.value, [.start], "only the press without Secure Input started")
    }

    /// Right Command's own events: its key code, with the device bits telling it from Left Command.
    func testTheEventsAreReadForTheChosenKey() {
        let rightDown = HotkeyTap.Event(.flagsChanged, keyCode: 0x36, flags: CGEventFlags(rawValue: 0x10_0010))
        XCTAssertEqual(HoldToTalkKeys.change(rightDown, .rightCommand)?.key, .hold)
        XCTAssertEqual(HoldToTalkKeys.change(rightDown, .rightCommand)?.down, true)
        XCTAssertEqual(HoldToTalkKeys.change(rightDown, .rightCommand)?.othersHeld, false)

        let withLeft = HotkeyTap.Event(.flagsChanged, keyCode: 0x36, flags: CGEventFlags(rawValue: 0x10_0018))
        XCTAssertEqual(HoldToTalkKeys.change(withLeft, .rightCommand)?.othersHeld, true, "both Commands: a chord")

        let withShift = HotkeyTap.Event(.flagsChanged, keyCode: 0x36, flags: [.maskCommand, .maskShift])
        XCTAssertEqual(HoldToTalkKeys.change(withShift, .rightCommand)?.othersHeld, true)

        let rightUp = HotkeyTap.Event(.flagsChanged, keyCode: 0x36, flags: [])
        XCTAssertEqual(HoldToTalkKeys.change(rightUp, .rightCommand)?.down, false)

        let leftCommand = HotkeyTap.Event(.flagsChanged, keyCode: 0x37, flags: .maskCommand)
        XCTAssertEqual(HoldToTalkKeys.change(leftCommand, .rightCommand)?.key, .other)
        XCTAssertEqual(HoldToTalkKeys.change(HotkeyTap.Event(.keyDown, keyCode: 0x35), .rightCommand)?.key, .escape)
        XCTAssertEqual(HoldToTalkKeys.change(HotkeyTap.Event(.keyDown, keyCode: 8), .rightCommand)?.key, .other)
        XCTAssertEqual(HoldToTalkKeys.change(HotkeyTap.Event(.mouseDown), .rightCommand)?.key, .other, "⌘-click")
        XCTAssertNil(HoldToTalkKeys.change(HotkeyTap.Event(.keyUp, keyCode: 8), .rightCommand))
        XCTAssertNil(HoldToTalkKeys.change(HotkeyTap.Event(.keyDown, keyCode: 8, fromThisApp: true), .rightCommand))

        let rightShift = HotkeyTap.Event(.flagsChanged, keyCode: 0x3C, flags: CGEventFlags(rawValue: 0x2_0004))
        XCTAssertEqual(HoldToTalkKeys.change(rightShift, .rightShift)?.key, .hold)
        XCTAssertEqual(HoldToTalkKeys.change(rightShift, .rightCommand)?.key, .other)
    }

    // MARK: The host

    /// Held, said and let go: the command runs at once, heard with the fast English model (no Whisper), while the
    /// pill says to let go; the wake word isn't listened for meanwhile; and the log has the timing without words.
    func testAHeldCommandIsHeardWithTheFastEnglishModelAndRunsOnRelease() async throws {
        var settings = HostRig.settings()
        settings.englishDictationModel = .standard
        settings.commandRecognition = .fastEnglish
        settings.livePreview = false
        let rig = HostRig(settings: settings)
        _ = await rig.startListening()
        let loaded = await eventually { rig.host.dictationModel.value != nil }
        XCTAssertTrue(loaded)

        rig.speech.dictation.always = "Open TextEdit."
        rig.host.beginHeldCommand(1)
        XCTAssertFalse(rig.host.capturing.value, "not until the hold is confirmed")
        rig.host.showHeldCommand(1)
        XCTAssertTrue(rig.host.capturing.value)
        XCTAssertTrue(rig.host.dictationGate()(), "Live Avatar doesn't take it as a turn")
        let shown = await eventually { rig.log.labels.contains(AssistantHost.holdToTalkLabel) }
        XCTAssertTrue(shown)
        XCTAssertEqual(rig.host.mode, .command)
        rig.microphone.feed(TestAudio.phrase())
        rig.host.endHeldCommand(cancel: false)

        let opened = await eventually { rig.desktop.opened == ["TextEdit"] }
        XCTAssertTrue(opened)
        XCTAssertEqual(rig.speech.english.calls, [], "not Whisper")
        XCTAssertEqual(rig.speech.wake.calls, [], "no wake word check while held")
        XCTAssertEqual(rig.speech.dictation.calls.count, 1)
        XCTAssertFalse(rig.host.capturing.value)
        XCTAssertFalse(rig.host.dictationGate()())
        try await rig.settle()
        XCTAssertEqual(rig.host.controller.lastTiming, CommandTiming(outcome: .command))
        XCTAssertEqual(rig.host.mode, .standby, "one hold, one command: back to standby")
        XCTAssertTrue(rig.log.messages.contains("Opening TextEdit…"), "the result was shown")
        await rig.close()
    }

    /// One line per command, comparable between Fast and Accurate, hold-to-talk and the wake word: no words.
    func testTheTimingLineSaysWhereTheTimeWent() {
        XCTAssertEqual(
            AssistantHost.timingLine(
                CommandTiming(outcome: .plan, planMs: 850), speed: .fast, via: "hold", asr: "parakeet", silenceMs: 0,
                toTextMs: 120, handledMs: 1150),
            "timing: speed=fast via=hold asr=parakeet end→text=120ms text→plan=850ms →done=300ms total=1270ms")
        XCTAssertEqual(
            AssistantHost.timingLine(
                CommandTiming(outcome: .command), speed: .accurate, via: "voice", asr: "whisper", silenceMs: 600,
                toTextMs: 400, handledMs: 90),
            "timing: speed=accurate via=voice asr=whisper pause=600ms end→text=400ms text→command=0ms →done=90ms "
                + "total=1090ms")
        XCTAssertNil(
            AssistantHost.timingLine(
                CommandTiming(outcome: .nothing), speed: .fast, via: "voice", asr: "whisper", silenceMs: 600,
                toTextMs: 1, handledMs: 1))
    }

    /// A tap or a shortcut with the key throws the recording away and runs nothing; with Whisper (the default) a held
    /// command is heard with Whisper.
    func testACancelledHoldRunsNothingAndWhisperIsTheDefault() async throws {
        let rig = HostRig(settings: Self.withoutLiveWords)
        _ = await rig.startListening()
        rig.speech.english.always = "Open TextEdit."
        rig.host.beginHeldCommand(1)
        rig.host.showHeldCommand(1)
        rig.microphone.feed(TestAudio.phrase())
        rig.host.endHeldCommand(cancel: true)
        try await rig.settle()
        XCTAssertEqual(rig.desktop.opened, [])
        XCTAssertEqual(rig.speech.english.calls, [])
        XCTAssertEqual(rig.host.mode, .standby, "a cancelled hold goes back to standby")

        rig.host.beginHeldCommand(2)
        rig.host.showHeldCommand(2)
        rig.microphone.feed(TestAudio.phrase())
        rig.host.endHeldCommand(cancel: false)
        let opened = await eventually { rig.desktop.opened == ["TextEdit"] }
        XCTAssertTrue(opened)
        XCTAssertEqual(rig.speech.english.calls.count, 1)
        await rig.close()
    }

    /// Until the hold is confirmed (a ⌘ shortcut may still follow) nothing changes: a paused microphone isn't started,
    /// and voice listening keeps what it was hearing, which still runs.
    func testAnUnconfirmedHoldTouchesNeitherTheMicrophoneNorVoiceListening() async throws {
        let rig = HostRig(settings: Self.withoutLiveWords)
        _ = await rig.startListening()
        rig.speech.wake.hears("Hey Jarvis, open TextEdit.")
        rig.speech.english.hears("Hey Jarvis, open TextEdit.")
        let generation = rig.host.generation.value
        rig.host.beginHeldCommand(1)
        rig.microphone.feed(TestAudio.phrase())
        rig.host.endHeldCommand(cancel: true)
        let opened = await eventually { rig.desktop.opened == ["TextEdit"] }
        XCTAssertTrue(opened, "the speech heard meanwhile isn't dropped")
        XCTAssertEqual(rig.host.generation.value, generation)
        XCTAssertFalse(rig.host.capturing.value)

        rig.host.toggleListening()
        let paused = await eventually { rig.log.messages.contains("Paused. Microphone is off.") }
        XCTAssertTrue(paused)
        let starts = rig.microphone.startsBegun
        rig.host.beginHeldCommand(2)
        try await rig.settle()
        rig.host.endHeldCommand(cancel: true)
        try await rig.settle()
        XCTAssertEqual(rig.microphone.startsBegun, starts, "a shortcut never turns the microphone on")
        XCTAssertFalse(rig.microphone.isRunning)

        rig.host.beginHeldCommand(3)
        rig.host.showHeldCommand(3)
        let started = await eventually { rig.microphone.isRunning }
        XCTAssertTrue(started, "a confirmed hold does")
        rig.host.endHeldCommand(cancel: true)
        let stopped = await eventually { !rig.microphone.isRunning }
        XCTAssertTrue(stopped)
        XCTAssertEqual(rig.host.mode, .paused)
        await rig.close()
    }

    /// What's said in the 0.3 s before the hold is confirmed is part of the command.
    func testTheFirstWordsBeforeTheHoldIsConfirmedAreKept() async throws {
        let rig = HostRig(settings: Self.withoutLiveWords)
        _ = await rig.startListening()
        rig.speech.english.always = "Open TextEdit."
        rig.host.beginHeldCommand(1)
        let first = TestAudio.tone(0.25)
        rig.microphone.feed(first)
        rig.host.showHeldCommand(1)
        _ = await eventually { rig.log.labels.contains(AssistantHost.holdToTalkLabel) }
        let rest = TestAudio.tone(1) + TestAudio.silence(0.5)
        rig.microphone.feed(rest)
        rig.host.endHeldCommand(cancel: false)
        let opened = await eventually { rig.desktop.opened == ["TextEdit"] }
        XCTAssertTrue(opened)
        XCTAssertEqual(rig.speech.english.calls, [first.count + rest.count])
        await rig.close()
    }

    /// A hold whose key-up was lost doesn't record forever: past the limit it's stopped and thrown away, the keys are
    /// told to forget the press, and the pill says so.
    func testAHoldThatGoesOnTooLongIsStopped() async throws {
        let rig = HostRig(settings: Self.withoutLiveWords)
        _ = await rig.startListening()
        rig.speech.english.always = "Open TextEdit."
        let stopped = Locked<[Int]>([])
        let subscription = rig.host.heldCommandStopped.subscribe { id in stopped.update { $0.append(id) } }
        defer { subscription.cancel() }
        rig.host.beginHeldCommand(7)
        rig.host.showHeldCommand(7)
        _ = await eventually { rig.log.labels.contains(AssistantHost.holdToTalkLabel) }
        rig.microphone.feed(TestAudio.tone(Double(AssistantHost.heldLimitSeconds) + 1))
        let said = await eventually { rig.log.messages.contains(AssistantHost.heldTooLong) }
        XCTAssertTrue(said)
        XCTAssertEqual(stopped.value, [7])
        XCTAssertFalse(rig.host.capturing.value)
        XCTAssertFalse(rig.host.isHoldingCommand)
        rig.host.endHeldCommand(cancel: false)
        try await rig.settle()
        XCTAssertEqual(rig.desktop.opened, [], "nothing stale runs")
        XCTAssertEqual(rig.speech.english.calls, [])
        XCTAssertEqual(rig.host.mode, .standby)
        await rig.close()
    }

    /// The host's settings without the words heard so far, so only the command's own transcription hears the audio.
    static var withoutLiveWords: AppSettings {
        var settings = HostRig.settings()
        settings.livePreview = false
        return settings
    }

    /// With the live preview on, the words heard so far go to the pill while the key is held (its live-words hook), and
    /// are cleared when a hold is thrown away.
    func testTheWordsHeardSoFarShowWhileTheKeyIsHeld() async throws {
        let rig = HostRig()
        _ = await rig.startListening()
        rig.speech.english.always = "open text"
        let heard = Locked<[String?]>([])
        let subscription = rig.host.heardSoFar.subscribe { text in heard.update { $0.append(text) } }
        defer { subscription.cancel() }
        rig.host.beginHeldCommand(1)
        rig.host.showHeldCommand(1)
        _ = await eventually { rig.log.labels.contains(AssistantHost.holdToTalkLabel) }
        rig.microphone.feed(TestAudio.tone(1.2))
        let shown = await eventually { heard.value.contains("open text") }
        XCTAssertTrue(shown)
        rig.host.endHeldCommand(cancel: true)
        let cleared = await eventually { heard.value.last == .some(nil) }
        XCTAssertTrue(cleared)
        await rig.close()
    }

    // MARK: Fast mode

    /// Fast mode runs the standard model when Large is chosen, if it's on this Mac; settings apply at a restart, so
    /// it's decided once, never mid-use.
    func testFastModeRunsTheStandardModelWhenItsHere() {
        var settings = AppSettings()
        settings.brainModel = .large
        XCTAssertEqual(AppParts.brainTier(settings) { _ in true }, .large, "Accurate runs what's chosen")
        settings.speed = .fast
        XCTAssertEqual(AppParts.brainTier(settings) { _ in true }, .standard)
        XCTAssertEqual(AppParts.brainTier(settings) { $0 == .large }, .large, "only Large was downloaded")
        settings.brainModelPath = "~/Models/mine.gguf"
        XCTAssertEqual(AppParts.brainTier(settings) { _ in true }, .large, "a model chosen in settings.json")
    }

    /// An action Jarvis couldn't do goes to Copilot CLI in Accurate; Fast mode says so at once, with the hint.
    func testFastModeNeverHandsAFailedActionToCopilotCLI() async {
        let asked = Locked(0)
        let replies = AvatarReplyService(
            localChat: { _ in "Chat." }, session: { _ in asked.update { $0 += 1 }; return "Copilot did it." },
            once: nil)
        var avatar = AvatarSettings()
        avatar.enableCLIAgentTools = true
        let folder = TempFolder()
        defer { folder.remove() }
        let paths = AppPaths(data: folder.path, logs: folder.file("logs"))
        func backend(fast: Bool) -> LocalVibeVoiceBackend {
            LocalVibeVoiceBackend(
                settings: avatar, paths: paths,
                toolBridge: AvatarToolBridge(desktop: FakeDesktop(), apps: [], board: nil, cliRunner: { _ in "CLI" }),
                sidecar: VibeVoiceSidecarSupervisor(paths: paths), replies: replies, fastMode: fast)
        }

        let fast = await backend(fast: true).replyToFailedAction("open zzyzx", "Zzyzx isn't installed.", avatar)
        XCTAssertEqual(asked.value, 0)
        XCTAssertEqual(fast.1, "action-failed")
        XCTAssertEqual(fast.0, "Sorry, I couldn't do that. Zzyzx isn't installed. " + AssistantSpeed.fastModeHint)

        let accurate = await backend(fast: false).replyToFailedAction("open zzyzx", "Zzyzx isn't installed.", avatar)
        XCTAssertEqual(asked.value, 1)
        XCTAssertEqual(accurate.0, "Copilot did it.")
    }
}

/// Key events from the test: `send` hands one to the tap's handler at once.
private final class FakeKeySource: HotkeyTap.EventSource {
    private var handler: (@Sendable (HotkeyTap.Event) -> Bool)?

    func start(_ handler: @escaping @Sendable (HotkeyTap.Event) -> Bool) -> HotkeyTap.Mode {
        self.handler = handler
        return .listenOnly
    }

    func stop() {
        handler = nil
    }

    func send(_ event: HotkeyTap.Event) {
        _ = handler?(event)
    }
}
