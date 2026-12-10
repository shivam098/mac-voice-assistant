import AppKit
import AVFoundation
import CoreAudio
import Foundation

/// What a press of the headphones' control does while Jarvis listens with their microphone (settings.json's
/// `headphonePress`). Since macOS 14, a single press of AirPods' stem or AirPods Max's Digital Crown (and some Beats)
/// is the "mute the microphone" gesture for an app using their microphone, so it no longer plays or pauses music: macOS
/// hands it to the app through AVAudioApplication's input-mute handler (`HeadphonePress`).
public enum HeadphonePressAction: String, CaseIterable, Equatable, Sendable {
    /// Jarvis keeps listening and the press plays or pauses what's playing, as it does without Jarvis.
    case playPause = "PlayPause"
    /// Jarvis stops hearing until the next press (listening shows as paused).
    case muteMicrophone = "MuteMicrophone"

    /// As settings.json writes it.
    public var settingsName: String { rawValue }

    /// A settings.json value, case aside; nil for one it doesn't know.
    public static func parse(_ name: String) -> HeadphonePressAction? {
        allCases.first { $0.rawValue.lowercased() == name.lowercased() }
    }
}

/// The app's input mute as macOS keeps it (AVAudioApplication on macOS 14 and later), or a fake in tests.
public protocol InputMuteControl: AnyObject, Sendable {
    /// The app's input is muted now. During a call of the handler it's still the state before the change.
    var isMuted: Bool { get }

    /// Core Audio's mute of all this process's input (kAudioHardwarePropertyProcessInputMute), for the log; nil when
    /// it can't be read.
    var processInputMute: Bool? { get }

    /// The block macOS calls on every change of the app's input mute, a headphone press's or `setMuted`'s, with the
    /// state asked for. It returns whether the app made the change: false leaves the state as it was (and a press then
    /// shows "Cannot Control Mic"). Nil removes it.
    func setHandler(_ handler: (@Sendable (Bool) -> Bool)?) throws

    /// Asks for a change, through the handler; throws when the handler refused it.
    func setMuted(_ muted: Bool) throws
}

/// The media keys, as the keyboard's ⏯ key sends them; a fake in tests.
public protocol MediaKeys: Sendable {
    func playPause()
}

/// When this app last started audio input or saw its audio route change: macOS calls the input-mute handler then too,
/// with no press (the app's input session going active, a Bluetooth profile switching), so `HeadphonePress` treats
/// calls for a short while after as no press. Safe from any thread.
public final class InputActivity: @unchecked Sendable {
    /// The app's own: the microphone (`ObservedInput`), Live Avatar's audio, and the system's audio changes.
    public static let shared = InputActivity()

    private let clock: @Sendable () -> TimeInterval
    private let state = Locked<(last: (reason: String, at: TimeInterval)?, microphone: TimeInterval?)>((nil, nil))
    private let observing = Locked(false)

    public init(clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    /// Something started or changed audio now; `microphone` when it's Jarvis's own microphone starting.
    public func note(_ reason: String, microphone: Bool = false) {
        let now = clock()
        state.update { state in
            state.last = (reason, now)
            if microphone {
                state.microphone = now
            }
        }
    }

    /// The last thing noted and when, and when the microphone last started.
    var snapshot: (last: (reason: String, at: TimeInterval)?, microphone: TimeInterval?) { state.value }

    /// Notes what the system changes: any audio engine's configuration in this app (a device's format, a Bluetooth
    /// profile switching), and the default input and output devices. Once.
    public func observeSystem() {
        guard !observing.exchange(true) else { return }
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { [weak self] _ in self?.note("audio engine configuration change") }

        let system = AudioObjectID(kAudioObjectSystemObject)
        let selectors = [
            (kAudioHardwarePropertyDefaultInputDevice, "default input change"),
            (kAudioHardwarePropertyDefaultOutputDevice, "default output change"),
        ]
        for (selector, reason) in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            // Kept for the app's life, so never removed.
            AudioObjectAddPropertyListenerBlock(system, &address, nil) { [weak self] _, _ in self?.note(reason) }
        }
    }
}

/// A press of the headphones' control while Jarvis listens with their microphone, as `HeadphonePressAction` says.
///
/// The value macOS gives the handler can't be trusted: in the app, every Digital Crown press came as "unmute" while
/// the input was unmuted, though a probe saw "mute". So a call is a press whatever its value, except the echo of the
/// app's own `releaseMute`, a call within `quietWindow` of audio starting or changing (`InputActivity`: the handler's
/// registration, the microphone starting, a route change), and a second call within `bounce` of a press. The handler
/// always returns true, accepting the state macOS asks for (false makes macOS show "Cannot Control Mic"); afterwards
/// the app's input is set back to unmuted unless Jarvis itself is muted. Play/pause sends the media key and never
/// mutes anything; mute toggles Jarvis's own mute (`mute`, the host dropping samples) on each press. Each call is
/// logged with its value and the states, never audio. Safe from any thread.
public final class HeadphonePress: @unchecked Sendable {
    /// A second call this soon after a press is the same press.
    static let bounce: TimeInterval = 0.3

    /// Calls this soon after audio starts or changes aren't presses.
    static let quietWindow: TimeInterval = 1.5

    public let action: HeadphonePressAction
    private let control: InputMuteControl?
    private let mediaKeys: MediaKeys
    private let activity: InputActivity
    private let clock: @Sendable () -> TimeInterval
    private let post: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let mute: @Sendable (Bool) -> Bool
    private let jarvisMuted: @Sendable () -> Bool
    private let lock = NSLock()
    /// `releaseMute` is setting the app's input: a call meanwhile (macOS makes it during `setMuted`) is its echo,
    /// whatever its value.
    private var releasing = false
    private var lastPress: TimeInterval?

    /// - Parameters:
    ///   - control: The app's input mute; nil before macOS 14, where there's no such gesture.
    ///   - activity: When audio last started or changed; its clock must be `clock`'s.
    ///   - post: Where the media key is sent from: the main thread in the app.
    ///   - mute: Mutes (true) or unmutes Jarvis's microphone for `.muteMicrophone`; false when it couldn't.
    ///   - jarvisMuted: Jarvis's microphone is muted now (the host's state, which a resume or a dictation ends).
    public init(
        action: HeadphonePressAction, control: InputMuteControl?, mediaKeys: MediaKeys,
        activity: InputActivity = .shared,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        post: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { work in
            DispatchQueue.main.async(execute: work)
        },
        mute: @escaping @Sendable (Bool) -> Bool,
        jarvisMuted: @escaping @Sendable () -> Bool = { false }
    ) {
        self.action = action
        self.control = control
        self.mediaKeys = mediaKeys
        self.activity = activity
        self.clock = clock
        self.post = post
        self.mute = mute
        self.jarvisMuted = jarvisMuted
    }

    /// The app's input mute, on macOS 14 and later.
    public static func systemControl() -> InputMuteControl? {
        if #available(macOS 14, *) {
            return AudioApplicationMute()
        }

        return nil
    }

    /// Registers the handler. False when there's no gesture to handle (macOS 13) or macOS refused it.
    @discardableResult
    public func start() -> Bool {
        guard let control else {
            Log.info("headphones: no press gesture before macOS 14")
            return false
        }

        // Registering calls the handler once with the current state.
        activity.note("handler registered")
        do {
            try control.setHandler { [weak self] muted in self?.handle(muted) ?? true }
        } catch {
            Log.warn("headphones: couldn't take the press gesture: \(Log.kind(of: error))")
            return false
        }

        Log.info("headphones: a press \(action == .playPause ? "plays or pauses" : "mutes or unmutes Jarvis")")
        return true
    }

    public func stop() {
        try? control?.setHandler(nil)
    }

    /// Sets the app's input back to unmuted when it's muted (`reason` says why, for the log).
    public func releaseMute(_ reason: String) {
        guard let control, control.isMuted else { return }
        lock.withLock { releasing = true }
        defer { lock.withLock { releasing = false } }
        do {
            try control.setMuted(false)
            Log.info("headphones: input unmuted (\(reason))")
        } catch {
            Log.warn("headphones: couldn't unmute the input: \(Log.kind(of: error))")
        }
    }

    /// The input-mute handler: what to do with a call asking for `muted`. Always true: the state macOS asks for is
    /// accepted, and set back afterwards when Jarvis isn't muted.
    func handle(_ muted: Bool) -> Bool {
        let now = clock()
        let inputMuted = control?.isMuted ?? false
        let processMuted = control?.processInputMute
        let seen = activity.snapshot
        enum Call: Equatable { case echo, quiet, bounce, press }
        let call: Call = lock.withLock {
            if releasing {
                return .echo
            }

            if let last = seen.last, now - last.at < Self.quietWindow {
                return .quiet
            }

            if let last = lastPress, now - last < Self.bounce {
                return .bounce
            }

            lastPress = now
            return .press
        }

        let verdict: String
        switch call {
        case .echo:
            verdict = "our own change"
        case .quiet:
            let before = Self.ms(now - (seen.last?.at ?? now))
            verdict = "no press: \(seen.last?.reason ?? "audio change") \(before) ms before"
        case .bounce:
            verdict = "the same press"
        case .press:
            verdict = action == .playPause
                ? "press → play/pause" : "press → \(jarvisMuted() ? "unmute" : "mute") Jarvis"
        }

        Log.info("headphones: call(\(muted ? "mute" : "unmute")) inputMuted=\(inputMuted) processInputMute="
            + (processMuted.map { "\($0)" } ?? "?") + " sinceMicStart="
            + (seen.microphone.map { "\(Self.ms(now - $0)) ms" } ?? "never") + ": \(verdict)")
        guard call != .echo else { return true }

        if call == .press {
            switch action {
            case .playPause:
                let keys = mediaKeys
                post { keys.playPause() }
            case .muteMicrophone:
                let wanted = !jarvisMuted()
                if !mute(wanted) {
                    Log.info("headphones: Jarvis not \(wanted ? "muted" : "unmuted") now")
                }
            }
        }

        // Accepting may leave the app's input muted: unmuted again, after this call, unless Jarvis is muted.
        post { [weak self] in
            guard let self, !(self.action == .muteMicrophone && self.jarvisMuted()) else { return }
            self.releaseMute(call == .press ? "after a press" : "after a call that wasn't one")
        }

        return true
    }

    private static func ms(_ seconds: TimeInterval) -> Int { Int((seconds * 1000).rounded()) }
}

/// AVAudioApplication's input mute (macOS 14 and later).
@available(macOS 14, *)
final class AudioApplicationMute: InputMuteControl, @unchecked Sendable {
    var isMuted: Bool { AVAudioApplication.shared.isInputMuted }

    var processInputMute: Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessInputMute, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &value)
        return status == noErr ? value != 0 : nil
    }

    func setHandler(_ handler: (@Sendable (Bool) -> Bool)?) throws {
        try AVAudioApplication.shared.setInputMuteStateChangeHandler(handler)
    }

    func setMuted(_ muted: Bool) throws {
        try AVAudioApplication.shared.setInputMuted(muted)
    }
}

/// The ⏯ media key (NX_KEYTYPE_PLAY), sent as the keyboard sends it: a system-defined event of subtype 8
/// (NX_SUBTYPE_AUX_CONTROL_BUTTONS), down then up, which macOS gives to whatever is playing (Music, Spotify, a
/// browser). Sending it needs the Accessibility permission Jarvis already has.
public struct SystemMediaKeys: MediaKeys {
    /// NX_KEYTYPE_PLAY in IOKit/hidsystem/ev_keymap.h.
    static let playKey = 16

    public init() {}

    public func playPause() {
        guard CGPreflightPostEventAccess() else {
            Log.warn("headphones: play/pause not sent: no permission to send keys")
            return
        }

        for down in [true, false] {
            let state = down ? 0xA : 0xB
            let event = NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state) << 8),
                timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: (Self.playKey << 16) | (state << 8),
                data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}
