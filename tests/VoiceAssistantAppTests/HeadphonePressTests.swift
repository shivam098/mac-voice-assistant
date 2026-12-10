import AVFoundation
import Foundation
import ThumbFreeMac
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// The headphones' press (AirPods' stem, AirPods Max's Digital Crown) while Jarvis listens with their microphone, on a
/// fake of AVAudioApplication's input mute: registering calls the handler once with the current state; a change is
/// asked through the handler, the state reads as before during the call, and it changes only when the handler returns
/// true. A press may come with either value: in the app every Digital Crown press came as "unmute" while unmuted,
/// where the probe (scripts/headphone-press-probe.swift) saw "mute". Also which microphone "Listen with" comes to.
final class HeadphonePressTests: XCTestCase {
    /// As the installed app saw it: every press asks to unmute while unmuted. Each is a press all the same.
    func testPressesThatAskToUnmuteWhileUnmutedPlayAndPause() {
        let rig = PressRig(.playPause)
        XCTAssertTrue(rig.press.start())
        rig.wait(HeadphonePress.quietWindow)
        for _ in 0..<3 {
            XCTAssertTrue(rig.tap(false), "accepted, so macOS shows no “Cannot Control Mic”")
            XCTAssertFalse(rig.control.isMuted)
            rig.wait(1)
        }

        XCTAssertEqual(rig.keys.presses, 3)
        XCTAssertEqual(rig.muted, [], "Jarvis's microphone is never muted")
    }

    /// As the probe saw it: a press asks to mute. It's accepted, then the input is unmuted again, and that echo isn't a
    /// press.
    func testAPressThatAsksToMuteIsAcceptedThenUnmuted() {
        let rig = PressRig(.playPause)
        rig.press.start()
        rig.wait(HeadphonePress.quietWindow)
        XCTAssertTrue(rig.tap(true))
        XCTAssertFalse(rig.control.isMuted)
        XCTAssertEqual(rig.control.changes, 2, "the press, then setting it back")
        XCTAssertEqual(rig.keys.presses, 1)

        rig.wait(1)
        rig.tap(true)
        XCTAssertEqual(rig.keys.presses, 2)
        XCTAssertFalse(rig.control.isMuted)
    }

    /// Calls within the quiet window after audio starts or changes come with no press: the handler's registration,
    /// the microphone starting, a route change.
    func testCallsJustAfterAudioStartsOrChangesArentPresses() {
        let rig = PressRig(.playPause)
        rig.press.start()
        XCTAssertEqual(rig.keys.presses, 0, "registering isn't a press")
        rig.tap(false)
        XCTAssertEqual(rig.keys.presses, 0, "still within the window of the registration")

        rig.wait(HeadphonePress.quietWindow)
        rig.activity.note("microphone start", microphone: true)
        rig.wait(1)
        rig.tap(false)
        rig.tap(true)
        XCTAssertEqual(rig.keys.presses, 0)
        XCTAssertFalse(rig.control.isMuted, "a call that wasn't a press still leaves the input unmuted")

        rig.wait(0.6)
        rig.tap(false)
        XCTAssertEqual(rig.keys.presses, 1)

        rig.wait(1)
        rig.activity.note("microphone route change")
        rig.tap(false)
        XCTAssertEqual(rig.keys.presses, 1)
    }

    func testASecondCallWithinTheBounceIsTheSamePress() {
        let rig = PressRig(.playPause)
        rig.press.start()
        rig.wait(HeadphonePress.quietWindow)
        rig.tap(false)
        rig.wait(0.1)
        rig.tap(false)
        XCTAssertEqual(rig.keys.presses, 1)

        rig.wait(HeadphonePress.bounce)
        rig.tap(false)
        XCTAssertEqual(rig.keys.presses, 2)
    }

    /// Setting the app's input back calls the handler, whatever value macOS gives it: that's no press.
    func testTheEchoOfSettingTheInputBackIsntAPressWhateverItsValue() {
        let rig = PressRig(.playPause)
        rig.press.start()
        rig.wait(HeadphonePress.quietWindow)
        rig.control.setState(true)
        rig.control.invertsChanges = true
        rig.press.releaseMute("listening")
        XCTAssertEqual(rig.keys.presses, 0)
        XCTAssertFalse(rig.control.isMuted)
    }

    /// Mute mode toggles Jarvis's own mute on each press, whatever the value says.
    func testMuteModeTogglesJarvisOnEachPressWhateverTheValue() {
        let rig = PressRig(.muteMicrophone)
        rig.press.start()
        rig.wait(HeadphonePress.quietWindow)
        rig.tap(false)
        XCTAssertEqual(rig.muted, [true])
        XCTAssertTrue(rig.jarvisMuted.value)
        rig.wait(1)
        rig.tap(false)
        XCTAssertEqual(rig.muted, [true, false])
        XCTAssertFalse(rig.jarvisMuted.value)
        XCTAssertFalse(rig.control.isMuted)

        rig.wait(1)
        rig.tap(true)
        XCTAssertEqual(rig.muted, [true, false, true])
        XCTAssertTrue(rig.control.isMuted, "left as macOS asked while Jarvis is muted")
        rig.wait(1)
        rig.tap(true)
        XCTAssertEqual(rig.muted, [true, false, true, false])
        XCTAssertFalse(rig.control.isMuted, "unmuted again once Jarvis is")
        XCTAssertEqual(rig.keys.presses, 0)
    }

    /// While Live Avatar has the microphone the host can't mute: the press is still accepted, nothing changes, and the
    /// input is left unmuted.
    func testAMuteTheHostCantDoChangesNothing() {
        let rig = PressRig(.muteMicrophone)
        rig.hostMutes.value = false
        rig.press.start()
        rig.wait(HeadphonePress.quietWindow)
        XCTAssertTrue(rig.tap(true))
        XCTAssertFalse(rig.control.isMuted)
        XCTAssertFalse(rig.jarvisMuted.value)
        XCTAssertEqual(rig.muted, [true])
    }

    /// The microphone's starts, and its device changes, open the quiet window.
    @MainActor
    func testTheMicrophonesStartsAndChangesAreNoted() throws {
        let clock = Locked<TimeInterval>(50)
        let activity = InputActivity(clock: { clock.value })
        let inner = FakeInput()
        let input = ObservedInput(inner, activity: activity)
        try input.start(buffers: { _ in }, changed: {})
        XCTAssertEqual(activity.snapshot.microphone, 50)
        XCTAssertEqual(activity.snapshot.last?.reason, "microphone start")

        clock.value = 60
        inner.changed?()
        XCTAssertEqual(activity.snapshot.last?.reason, "microphone input change")
        XCTAssertEqual(activity.snapshot.last?.at, 60)
        XCTAssertEqual(activity.snapshot.microphone, 50)
        input.stop()
        XCTAssertTrue(inner.stopped)
    }

    func testBeforeMacOS14ThereIsNoGesture() {
        let press = HeadphonePress(action: .playPause, control: nil, mediaKeys: FakeMediaKeys(), mute: { _ in true })
        XCTAssertFalse(press.start())
        press.releaseMute("listening")
    }

    func testTheHandlerIsRemovedOnStop() {
        let rig = PressRig(.playPause)
        rig.press.start()
        rig.press.stop()
        XCTAssertFalse(rig.control.hasHandler)
    }

    // MARK: Listen with

    func testTheBuiltInMicrophoneIsChosenWhileThereIsOneAndTheLidIsOpen() {
        let airPods = AudioInputDevice(id: 89, name: "AirPods Max", builtIn: false)
        let builtIn = AudioInputDevice(id: 78, name: "MacBook Pro Microphone", builtIn: true)
        let devices = [airPods, builtIn]

        XCTAssertEqual(MicrophoneRoute.choose(.selectedInput, devices: devices, lidClosed: false).device, nil)
        XCTAssertEqual(
            MicrophoneRoute.choose(.builtIn, devices: devices, lidClosed: false), MicrophoneRoute(device: builtIn))
        XCTAssertEqual(
            MicrophoneRoute.choose(.builtIn, devices: devices, lidClosed: true),
            MicrophoneRoute(device: nil, fallback: "the lid is closed"))
        XCTAssertEqual(
            MicrophoneRoute.choose(.builtIn, devices: [airPods], lidClosed: false),
            MicrophoneRoute(device: nil, fallback: "this Mac has no built-in microphone"))

        XCTAssertEqual(
            MicrophoneRoute(device: builtIn).description,
            "Listening with this Mac's built-in microphone (MacBook Pro Microphone).")
        XCTAssertEqual(
            MicrophoneRoute(device: nil, fallback: "the lid is closed").description,
            "No built-in microphone to listen with (the lid is closed): listening with the selected input.")
    }

    /// The lid opening brings the built-in microphone back; while the selected input stands in, a new selected input
    /// is followed; on the built-in microphone, it's ignored.
    func testListeningStartsAgainWhenTheRouteOrTheFollowedInputChanges() {
        let builtIn = MicrophoneRoute(device: AudioInputDevice(id: 78, name: "MacBook Pro Microphone", builtIn: true))
        let lidClosed = MicrophoneRoute(device: nil, fallback: "the lid is closed")
        XCTAssertTrue(MicrophoneRoute.needsRestart(from: lidClosed, to: builtIn, defaultInputChanged: false))
        XCTAssertTrue(MicrophoneRoute.needsRestart(from: builtIn, to: lidClosed, defaultInputChanged: false))
        XCTAssertTrue(MicrophoneRoute.needsRestart(from: lidClosed, to: lidClosed, defaultInputChanged: true))
        XCTAssertFalse(MicrophoneRoute.needsRestart(from: lidClosed, to: lidClosed, defaultInputChanged: false))
        XCTAssertFalse(MicrophoneRoute.needsRestart(from: builtIn, to: builtIn, defaultInputChanged: true))
    }

    /// A multichannel interface or aggregate device (4 channels here): the audio queue's interleaved samples become one
    /// buffer a channel, which AudioCapture's converter takes and averages to mono.
    func testAFourChannelInputBecomesAMonoCapture() throws {
        XCTAssertNil(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 4), "why a layout is needed")
        let format = try XCTUnwrap(ChosenInput.captureFormat(sampleRate: 48_000, channels: 4))
        XCTAssertEqual(format.channelCount, 4)
        XCTAssertEqual(format.commonFormat, .pcmFormatFloat32)
        XCTAssertFalse(format.isInterleaved)
        XCTAssertNil(ChosenInput.captureFormat(sampleRate: 48_000, channels: 0))

        // At the speech models' rate, so the converter only averages the channels.
        let speechRate = try XCTUnwrap(ChosenInput.captureFormat(sampleRate: 16_000, channels: 4))
        let interleaved: [Float] = [0.1, 0.2, 0.3, 0.4, -0.4, -0.4, 0, 0]
        let buffer = try XCTUnwrap(
            interleaved.withUnsafeBufferPointer {
                ChosenInput.pcmBuffer(interleaved: $0.baseAddress!, frames: 2, format: speechRate)
            })
        XCTAssertEqual(buffer.frameLength, 2)
        XCTAssertEqual(buffer.floatChannelData?[3][0], 0.4)
        XCTAssertEqual(buffer.floatChannelData?[1][1], -0.4)

        let converter = try XCTUnwrap(AudioCapture.Converter(inputFormat: speechRate))
        XCTAssertTrue(converter.accepts(buffer.format))
        let mono = converter.convert(buffer)
        XCTAssertEqual(mono.count, 2)
        XCTAssertEqual(mono[0], 0.25, accuracy: 0.0001)
        XCTAssertEqual(mono[1], -0.2, accuracy: 0.0001)
    }

    func testWithoutAnyInputDeviceTheChosenInputCantStart() {
        let devices = FakeAudioDevices()
        let input = ChosenInput(source: .builtIn, devices: devices) { _ in }
        XCTAssertThrowsError(try input.start(buffers: { _ in }, changed: {})) { error in
            XCTAssertEqual(error as? AudioCapture.Failure, .noMicrophone)
        }
        XCTAssertFalse(devices.watching)
    }
}

/// A HeadphonePress on fakes, with a clock the test moves (its `InputActivity`'s too) and a host whose mute it
/// keeps; what it posts to the main thread runs after each call.
private final class PressRig {
    let control = FakeInputMute()
    let keys = FakeMediaKeys()
    let clock = Locked<TimeInterval>(100)
    let hostMutes = Locked(true)
    let jarvisMuted = Locked(false)
    let activity: InputActivity
    private let calls = Locked<[Bool]>([])
    private let posted = Locked<[@Sendable () -> Void]>([])
    let press: HeadphonePress

    init(_ action: HeadphonePressAction) {
        let clock = self.clock, calls = self.calls, hostMutes = self.hostMutes, posted = self.posted
        let jarvisMuted = self.jarvisMuted
        activity = InputActivity(clock: { clock.value })
        press = HeadphonePress(
            action: action, control: control, mediaKeys: keys, activity: activity, clock: { clock.value },
            post: { work in posted.update { $0.append(work) } },
            mute: { muted in
                calls.update { $0.append(muted) }
                guard hostMutes.value else { return false }
                jarvisMuted.value = muted
                return true
            },
            jarvisMuted: { jarvisMuted.value })
    }

    /// What the host was asked: true to mute, false to unmute.
    var muted: [Bool] { calls.value }

    func wait(_ seconds: TimeInterval) {
        clock.update { $0 += seconds }
    }

    /// A press of the headphones, as macOS calls the handler with `value`, then what it posted. What the handler
    /// returned.
    @discardableResult
    func tap(_ value: Bool) -> Bool {
        let done = control.gesture(value)
        for work in posted.exchange([]) {
            work()
        }

        return done
    }
}

/// AVAudioApplication's input mute.
private final class FakeInputMute: InputMuteControl, @unchecked Sendable {
    private let lock = NSLock()
    private var state = false
    private var handler: (@Sendable (Bool) -> Bool)?
    private var changeCount = 0

    /// `setMuted` calls the handler with the opposite value.
    var invertsChanges = false

    var isMuted: Bool { lock.withLock { state } }
    var processInputMute: Bool? { false }
    var hasHandler: Bool { lock.withLock { handler != nil } }
    /// How many changes were asked for, the gesture's and `setMuted`'s.
    var changes: Int { lock.withLock { changeCount } }

    func setHandler(_ handler: (@Sendable (Bool) -> Bool)?) throws {
        lock.withLock { self.handler = handler }
        _ = handler?(isMuted)
    }

    func setMuted(_ muted: Bool) throws {
        let done = ask(invertsChanges ? !muted : muted)
        guard done else { throw NSError(domain: NSOSStatusErrorDomain, code: 2_003_329_396) }
        lock.withLock { state = muted }
    }

    func setState(_ muted: Bool) {
        lock.withLock { state = muted }
    }

    /// A press, asking for `value`. What the handler returned.
    @discardableResult
    func gesture(_ value: Bool) -> Bool {
        ask(value)
    }

    private func ask(_ muted: Bool) -> Bool {
        let handler = lock.withLock { () -> (@Sendable (Bool) -> Bool)? in
            changeCount += 1
            return self.handler
        }

        let done = handler?(muted) ?? true
        if done {
            lock.withLock { state = muted }
        }

        return done
    }
}

private final class FakeInput: AudioCapture.Input {
    var changed: (@MainActor @Sendable () -> Void)?
    var stopped = false

    func start(
        buffers: @escaping @Sendable (AVAudioPCMBuffer) -> Void, changed: @escaping @MainActor @Sendable () -> Void
    ) throws {
        self.changed = changed
    }

    func stop() {
        stopped = true
    }
}

private final class FakeMediaKeys: MediaKeys, @unchecked Sendable {
    private let count = Locked(0)

    var presses: Int { count.value }

    func playPause() {
        count.update { $0 += 1 }
    }
}

private final class FakeAudioDevices: AudioDevices {
    var devices: [AudioInputDevice] = []
    var defaultDevice: UInt32?
    var lidClosed = false
    private(set) var watching = false

    func inputs() -> [AudioInputDevice] { devices }

    func defaultInput() -> UInt32? { defaultDevice }

    func watch(_ changed: @escaping @MainActor @Sendable (Bool) -> Void) {
        watching = true
    }

    func unwatch() {
        watching = false
    }
}
