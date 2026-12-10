import AVFoundation
import Foundation
import ThumbFreeMac
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// The headphones' press (AirPods' stem, AirPods Max's Digital Crown) while Jarvis listens with their microphone, on a
/// fake of AVAudioApplication's input mute that behaves as the probe (scripts/headphone-press-probe.swift) saw macOS
/// 27 behave: registering calls the handler once with the current state; a change is asked through the handler, the
/// state reads as before during the call, and it changes only when the handler returns true (`setMuted` throws
/// otherwise). Also which microphone "Listen with" comes to.
final class HeadphonePressTests: XCTestCase {
    func testAPressPlaysOrPausesAndJarvisStaysUnmutedSoTheNextPressDoesToo() {
        let rig = PressRig(.playPause)
        XCTAssertTrue(rig.press.start())
        XCTAssertEqual(rig.keys.presses, 0, "registering isn't a press")

        XCTAssertFalse(rig.tap(), "the handler refuses the mute")
        XCTAssertFalse(rig.control.isMuted)
        XCTAssertEqual(rig.keys.presses, 1)

        rig.clock.update { $0 += 1 }
        XCTAssertFalse(rig.tap())
        XCTAssertEqual(rig.keys.presses, 2)
        XCTAssertEqual(rig.muted, [], "Jarvis's microphone is never muted")
    }

    func testASecondCallWithinTheBounceIsTheSamePress() {
        let rig = PressRig(.playPause)
        rig.press.start()
        rig.tap()
        rig.clock.update { $0 += 0.1 }
        rig.tap()
        XCTAssertEqual(rig.keys.presses, 1)

        rig.clock.update { $0 += HeadphonePress.bounce }
        rig.tap()
        XCTAssertEqual(rig.keys.presses, 2)
    }

    /// Should macOS mute the input although the handler said no, it's unmuted again after play/pause, and a press on
    /// the muted state (asking to unmute) still counts as a press.
    func testAnInputMutedAnywayIsUnmutedAfterPlayPause() {
        let rig = PressRig(.playPause)
        rig.press.start()
        rig.control.forceMuted = true
        rig.tap()
        XCTAssertEqual(rig.keys.presses, 1)
        XCTAssertFalse(rig.control.isMuted)
        XCTAssertEqual(rig.keys.presses, 1, "unmuting isn't another press")

        rig.control.forceMuted = false
        rig.control.setState(true)
        rig.clock.update { $0 += 1 }
        rig.tap()
        XCTAssertEqual(rig.keys.presses, 2)
        XCTAssertFalse(rig.control.isMuted)
    }

    func testMuteModeMutesAndUnmutesJarvisPressByPress() {
        let rig = PressRig(.muteMicrophone)
        rig.press.start()
        XCTAssertTrue(rig.tap())
        XCTAssertTrue(rig.control.isMuted)
        rig.clock.update { $0 += 1 }
        XCTAssertTrue(rig.tap())
        XCTAssertFalse(rig.control.isMuted)
        XCTAssertEqual(rig.muted, [true, false])
        XCTAssertEqual(rig.keys.presses, 0)
    }

    /// While Live Avatar has the microphone the host can't mute: the press changes nothing.
    func testAMuteTheHostCantDoLeavesTheInputUnmuted() {
        let rig = PressRig(.muteMicrophone)
        rig.hostMutes.value = false
        rig.press.start()
        XCTAssertFalse(rig.tap())
        XCTAssertFalse(rig.control.isMuted)
        XCTAssertEqual(rig.muted, [true])
    }

    /// A resume or a dictation unmutes the app's input itself; its echo through the handler isn't a press, and the
    /// next press mutes again.
    func testReleasingTheMuteIsntAPress() {
        let rig = PressRig(.muteMicrophone)
        rig.press.start()
        rig.tap()
        rig.press.releaseMute("listening")
        XCTAssertFalse(rig.control.isMuted)
        XCTAssertEqual(rig.muted, [true])

        rig.press.releaseMute("listening")
        XCTAssertEqual(rig.control.changes, 2, "nothing to release the second time")
        rig.clock.update { $0 += 1 }
        rig.tap()
        XCTAssertEqual(rig.muted, [true, true])
        XCTAssertTrue(rig.control.isMuted)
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

/// A HeadphonePress on fakes, with a clock the test moves; what it posts to the main thread runs after each press.
private final class PressRig {
    let control = FakeInputMute()
    let keys = FakeMediaKeys()
    let clock = Locked<TimeInterval>(100)
    let hostMutes = Locked(true)
    private let calls = Locked<[Bool]>([])
    private let posted = Locked<[@Sendable () -> Void]>([])
    let press: HeadphonePress

    init(_ action: HeadphonePressAction) {
        let clock = self.clock, calls = self.calls, hostMutes = self.hostMutes, posted = self.posted
        press = HeadphonePress(
            action: action, control: control, mediaKeys: keys, clock: { clock.value },
            post: { work in posted.update { $0.append(work) } },
            mute: { muted in
                calls.update { $0.append(muted) }
                return hostMutes.value
            })
    }

    /// What the host was asked: true to mute, false to unmute.
    var muted: [Bool] { calls.value }

    /// A press of the headphones, then what it posted. What the handler returned.
    @discardableResult
    func tap() -> Bool {
        let done = control.gesture()
        for work in posted.exchange([]) {
            work()
        }

        return done
    }
}

/// AVAudioApplication's input mute as the probe saw it behave.
private final class FakeInputMute: InputMuteControl, @unchecked Sendable {
    private let lock = NSLock()
    private var state = false
    private var handler: (@Sendable (Bool) -> Bool)?
    private var changeCount = 0

    /// The gesture mutes the input whatever the handler says.
    var forceMuted = false

    var isMuted: Bool { lock.withLock { state } }
    var hasHandler: Bool { lock.withLock { handler != nil } }
    /// How many changes were asked for, the gesture's and `setMuted`'s.
    var changes: Int { lock.withLock { changeCount } }

    func setHandler(_ handler: (@Sendable (Bool) -> Bool)?) throws {
        lock.withLock { self.handler = handler }
        _ = handler?(isMuted)
    }

    func setMuted(_ muted: Bool) throws {
        guard ask(muted) else { throw NSError(domain: NSOSStatusErrorDomain, code: 2_003_329_396) }
    }

    func setState(_ muted: Bool) {
        lock.withLock { state = muted }
    }

    /// A press: asks for the other state. What the handler returned.
    @discardableResult
    func gesture() -> Bool {
        let wanted = !isMuted
        let done = ask(wanted)
        if forceMuted {
            lock.withLock { state = true }
        }

        return done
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
