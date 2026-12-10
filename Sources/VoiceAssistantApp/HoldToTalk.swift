import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ThumbFreeMac

/// Hold-to-talk for commands: hold a key (Right Command by default), say a command, let go, and it runs at once, with
/// no wake word and no wait for a pause; the speech is transcribed as the key goes up. Kept apart from its event tap
/// (`HoldToTalkTap`) so it can be tested, as ThumbFree's `FnTapKeys` is from its tap.
///
/// The key held alone is hold-to-talk; the key used with another (Right ⌘ C, ⌘-click) is a shortcut. Recording starts
/// as the key goes down, so the first words aren't lost, and a shortcut cancels it as soon as the other key or click
/// comes, which throws the audio away. A press shorter than `minimumHold` is a tap, also thrown away, and the host
/// shows nothing until the key has been held that long. Esc while holding cancels.
///
/// Secure Input (a password field, Terminal's Secure Keyboard Entry, a password manager) hides key-downs from event
/// taps but not modifier keys, so a hold can't be told from a shortcut (Right ⌘ V in a password box): as `FnTapKeys`
/// does for the dictation key, a press with Secure Input on never starts, and one where it's on when the key goes up
/// is cancelled, never run.
public struct HoldToTalkKeys: Sendable {
    /// The key to hold (`AppSettings.holdToTalkKey`): a modifier on the right of the keyboard, which nothing else in
    /// Voice Assistant uses (the dictation key is Fn or Right Option, the hotkeys ⌃⇧ chords), or none.
    public enum HoldKey: CaseIterable, Sendable {
        case rightCommand
        case rightShift
        case rightControl
        case off

        /// Its name in settings.json.
        public var settingsName: String {
            switch self {
            case .rightCommand: return "RightCommand"
            case .rightShift: return "RightShift"
            case .rightControl: return "RightControl"
            case .off: return "Off"
            }
        }

        /// What Settings and the guide call it.
        public var label: String {
            switch self {
            case .rightCommand: return "Right Command"
            case .rightShift: return "Right Shift"
            case .rightControl: return "Right Control"
            case .off: return "Off"
            }
        }

        /// A settings.json value, in any case and with spaces around it.
        public static func parse(_ name: String) -> HoldKey? {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            return allCases.first { $0.settingsName.caseInsensitiveCompare(trimmed) == .orderedSame }
        }

        /// The key's code (Carbon's kVK_…), its modifier flag, and the device bits (IOKit's IOLLEvent.h) of this key
        /// and of the same key on the left.
        var keyCode: Int64? {
            switch self {
            case .rightCommand: return 0x36
            case .rightShift: return 0x3C
            case .rightControl: return 0x3E
            case .off: return nil
            }
        }

        var flag: CGEventFlags {
            switch self {
            case .rightCommand: return .maskCommand
            case .rightShift: return .maskShift
            case .rightControl: return .maskControl
            case .off: return []
            }
        }

        var ownBit: UInt64 {
            switch self {
            case .rightCommand: return 0x10
            case .rightShift: return 0x04
            case .rightControl: return 0x2000
            case .off: return 0
            }
        }

        var leftBit: UInt64 {
            switch self {
            case .rightCommand: return 0x08
            case .rightShift: return 0x02
            case .rightControl: return 0x01
            case .off: return 0
            }
        }
    }

    /// A key as hold-to-talk cares about it.
    public enum Key: Equatable, Sendable {
        case hold
        case escape
        /// Any other key or modifier, a click or the scroll wheel.
        case other
    }

    public enum Command: Equatable, Sendable {
        /// The key went down on its own: start recording (show nothing yet).
        case start
        /// It was held at least `minimumHold` and let go: transcribe and run what was said.
        case finish
        /// A tap, a shortcut, or Esc: throw the recording away.
        case cancel
    }

    /// Shorter than this is a tap, not a hold: nothing is run, and the host shows "Listening" only after it.
    public static let minimumHold: TimeInterval = 0.3

    public let holdKey: HoldKey

    /// The key is down and its recording hasn't been cancelled.
    public private(set) var isHeld = false
    private var pressedAt: TimeInterval = 0
    private var cancelled = false

    public init(holdKey: HoldKey = .rightCommand) {
        self.holdKey = holdKey
    }

    /// - Parameters:
    ///   - othersHeld: For the hold key going down: another modifier is down too, so it's a chord, not a hold.
    ///   - secureInput: Secure Event Input is on (asked for the hold key's own changes only).
    ///   - time: When it happened, in seconds on a steady clock.
    public mutating func process(
        _ key: Key, down: Bool, othersHeld: Bool = false, secureInput: Bool = false, at time: TimeInterval
    ) -> Command? {
        guard holdKey != .off else { return nil }
        switch key {
        case .hold where down:
            // Modifier keys don't repeat: a second press means the release was lost, and the press in progress stays.
            guard !isHeld else { return nil }
            isHeld = true
            pressedAt = time

            // A chord, or a press whose other keys Secure Input may be hiding: held, but never started.
            cancelled = othersHeld || secureInput
            return cancelled ? nil : .start
        case .hold:
            guard isHeld else { return nil }
            isHeld = false
            if cancelled {
                return nil
            }

            if secureInput {
                return .cancel
            }

            return time - pressedAt < Self.minimumHold ? .cancel : .finish
        case .escape, .other:
            guard down, isHeld, !cancelled else { return nil }
            cancelled = true
            return .cancel
        }
    }

    /// Keys may have been missed (the tap was turned off and on again): a press in progress is cancelled.
    public mutating func reset() -> Command? {
        defer {
            isHeld = false
            cancelled = false
        }

        return isHeld && !cancelled ? .cancel : nil
    }

    /// The event as hold-to-talk sees it; nil for the events it ignores (a key or button going up, this app's own
    /// keys). `othersHeld` is only meaningful for the hold key's own change.
    public static func change(
        _ event: HotkeyTap.Event, _ holdKey: HoldKey
    ) -> (key: Key, down: Bool, othersHeld: Bool)? {
        guard !event.fromThisApp, let code = holdKey.keyCode else { return nil }
        switch event.kind {
        case .flagsChanged where event.keyCode == code:
            let bits = event.flags.rawValue
            let sides = bits & (holdKey.ownBit | holdKey.leftBit)
            let down = sides == 0 ? event.flags.contains(holdKey.flag) : bits & holdKey.ownBit != 0
            let modifiers: [CGEventFlags] = [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
            let others = modifiers.contains { $0 != holdKey.flag && event.flags.contains($0) }
                || bits & holdKey.leftBit != 0
            return (.hold, down, others)
        case .flagsChanged, .mouseDown, .scroll:
            return (.other, true, false)
        case .keyDown:
            return (event.keyCode == 0x35 ? .escape : .other, true, false)
        case .mediaKey(let down):
            return down ? (.other, true, false) : nil
        case .keyUp, .mouseUp, .tapReenabled:
            return nil
        }
    }
}

/// The hold-to-talk key for the whole Mac: a Quartz event tap of its own (ThumbFreeMac's `HotkeyTap.SystemTap`, the
/// dictation key's kind) feeds key events to `HoldToTalkKeys`, and Start, Finish and Cancel are reported on the main
/// thread. It never keeps an event from the app in front.
@MainActor
public final class HoldToTalkTap {
    /// Runs on the main thread for each Start, Finish and Cancel, in order.
    public var onCommand: (@MainActor (HoldToTalkKeys.Command) -> Void)? {
        get { core.onCommand }
        set { core.onCommand = newValue }
    }

    public let holdKey: HoldToTalkKeys.HoldKey
    private let core: Core
    private let source: any HotkeyTap.EventSource

    /// - Parameters:
    ///   - source: Where the key events come from; a Quartz event tap of its own when nil.
    ///   - clock: Seconds on a steady clock, read on the tap's thread.
    ///   - secureInput: Whether Secure Event Input is on; `IsSecureEventInputEnabled()` when nil. Asked on the tap's
    ///     thread when the hold key goes down or up.
    public init(
        holdKey: HoldToTalkKeys.HoldKey, source: (any HotkeyTap.EventSource)? = nil,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        secureInput: (@Sendable () -> Bool)? = nil
    ) {
        self.holdKey = holdKey
        core = Core(holdKey: holdKey, clock: clock, secureInput: secureInput ?? { IsSecureEventInputEnabled() })
        self.source = source ?? HotkeyTap.SystemTap()
    }

    /// Forgets a press in progress (the host stopped a hold that went on too long: its key-up may have been lost).
    public func reset() {
        core.reset()
    }

    /// Installs the tap (again, after a permission changed).
    @discardableResult
    public func start() -> HotkeyTap.Mode {
        source.stop()
        core.reset()
        let core = self.core
        return source.start { event in core.handle(event) }
    }

    public func stop() {
        source.stop()
        core.reset()
    }

    /// `HoldToTalkKeys` behind a lock: events arrive on the tap's thread, the handler is set on the main thread.
    final class Core: @unchecked Sendable {
        private let lock = NSLock()
        private let clock: @Sendable () -> TimeInterval
        private let secureInput: @Sendable () -> Bool
        private var keys: HoldToTalkKeys
        private var handler: (@MainActor (HoldToTalkKeys.Command) -> Void)?

        init(
            holdKey: HoldToTalkKeys.HoldKey, clock: @escaping @Sendable () -> TimeInterval,
            secureInput: @escaping @Sendable () -> Bool
        ) {
            keys = HoldToTalkKeys(holdKey: holdKey)
            self.clock = clock
            self.secureInput = secureInput
        }

        var onCommand: (@MainActor (HoldToTalkKeys.Command) -> Void)? {
            get { lock.withLock { handler } }
            set { lock.withLock { handler = newValue } }
        }

        func reset() {
            _ = lock.withLock { keys.reset() }
        }

        /// The tap's thread. Never keeps the event from the app.
        func handle(_ event: HotkeyTap.Event) -> Bool {
            let time = clock()
            let holdKey = lock.withLock { keys.holdKey }
            let change = HoldToTalkKeys.change(event, holdKey)

            // Only the hold key's own presses ask about Secure Input, outside the lock.
            let secure = change?.key == .hold && secureInput()
            let command: HoldToTalkKeys.Command? = lock.withLock {
                if event.kind == .tapReenabled {
                    return keys.reset()
                }

                guard let change else { return nil }
                return keys.process(
                    change.key, down: change.down, othersHeld: change.othersHeld, secureInput: secure, at: time)
            }

            if let command {
                DispatchQueue.main.async { [self] in
                    MainActor.assumeIsolated { onCommand?(command) }
                }
            }

            return false
        }
    }
}
