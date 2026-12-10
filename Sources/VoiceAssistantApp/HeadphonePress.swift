import AppKit
import AVFoundation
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

    /// The block macOS calls on every change of the app's input mute, a headphone press's or `setMuted`'s, with the
    /// state asked for. It returns whether the app made the change: false leaves the state as it was. Nil removes it.
    func setHandler(_ handler: (@Sendable (Bool) -> Bool)?) throws

    /// Asks for a change, through the handler; throws when the handler refused it.
    func setMuted(_ muted: Bool) throws
}

/// The media keys, as the keyboard's ⏯ key sends them; a fake in tests.
public protocol MediaKeys: Sendable {
    func playPause()
}

/// A press of the headphones' control while Jarvis listens with their microphone, as `HeadphonePressAction` says.
///
/// The handler is told the state macOS asks for. A call asking for the state the app is in already isn't a press (one
/// comes as the handler is registered), and neither is the echo of the app's own `releaseMute`. For play/pause the
/// handler sends the media key and returns false, so the app's input stays unmuted and the next press asks to mute
/// again (with the handler registered, macOS mutes nothing itself: the app's handler does the muting). For mute, the
/// host drops the microphone's samples (`mute`) and the handler returns true when it did. Safe from any thread.
public final class HeadphonePress: @unchecked Sendable {
    /// A second call this soon after a press is the same press.
    static let bounce: TimeInterval = 0.3

    /// The handler's echo of `releaseMute` is expected for this long.
    static let echoWindow: TimeInterval = 2

    public let action: HeadphonePressAction
    private let control: InputMuteControl?
    private let mediaKeys: MediaKeys
    private let clock: @Sendable () -> TimeInterval
    private let post: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let mute: @Sendable (Bool) -> Bool
    private let lock = NSLock()
    private var echo: (muted: Bool, at: TimeInterval)?
    private var lastPress: TimeInterval?

    /// - Parameters:
    ///   - control: The app's input mute; nil before macOS 14, where there's no such gesture.
    ///   - post: Where the media key is sent from: the main thread in the app.
    ///   - mute: Mutes (true) or unmutes Jarvis's microphone for `.muteMicrophone`; false when it couldn't.
    public init(
        action: HeadphonePressAction, control: InputMuteControl?, mediaKeys: MediaKeys,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        post: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { work in
            DispatchQueue.main.async(execute: work)
        },
        mute: @escaping @Sendable (Bool) -> Bool
    ) {
        self.action = action
        self.control = control
        self.mediaKeys = mediaKeys
        self.clock = clock
        self.post = post
        self.mute = mute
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

    /// Sets the app's input back to unmuted when it's muted: Jarvis listens again (`reason` says why, for the log).
    public func releaseMute(_ reason: String) {
        guard let control, control.isMuted else { return }
        let now = clock()
        lock.withLock { echo = (false, now) }
        do {
            try control.setMuted(false)
            Log.info("headphones: input unmuted (\(reason))")
        } catch {
            lock.withLock { echo = nil }
            Log.warn("headphones: couldn't unmute the input: \(Log.kind(of: error))")
        }
    }

    /// The input-mute handler: what to do with a call asking for `muted`, and whether the state may change.
    func handle(_ muted: Bool) -> Bool {
        let current = control?.isMuted ?? false
        let now = clock()
        enum Call { case echo, same, bounce, press }
        let call: Call = lock.withLock {
            if let expected = echo, expected.muted == muted, now - expected.at < Self.echoWindow {
                echo = nil
                return .echo
            }

            if muted == current {
                return .same
            }

            if let last = lastPress, now - last < Self.bounce {
                return .bounce
            }

            lastPress = now
            return .press
        }

        switch call {
        case .echo, .same:
            return true
        case .bounce:
            Log.info("headphones: second call within \(Int(Self.bounce * 1000)) ms ignored")
            return false
        case .press:
            break
        }

        switch action {
        case .playPause:
            Log.info("headphones: press → play/pause")
            let keys = mediaKeys
            post { [weak self] in
                keys.playPause()
                // Returning false keeps the input unmuted; should macOS have muted it anyway, the next press must
                // still come as a press to mute.
                self?.releaseMute("play/pause")
            }

            return false
        case .muteMicrophone:
            let done = mute(muted)
            Log.info("headphones: press → \(muted ? "mute" : "unmute")\(done ? "" : " (not now)")")
            return done
        }
    }
}

/// AVAudioApplication's input mute (macOS 14 and later).
@available(macOS 14, *)
final class AudioApplicationMute: InputMuteControl, @unchecked Sendable {
    var isMuted: Bool { AVAudioApplication.shared.isInputMuted }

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
