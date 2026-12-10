import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import IOKit
import ThumbFreeMac

/// Which microphone Jarvis listens with (settings.json's `listenWith`). Neither choice changes the Mac's default input
/// or output.
public enum MicrophoneSource: String, CaseIterable, Equatable, Sendable {
    /// The input chosen in System Settings › Sound, followed as it changes (AirPods when they connect): ThumbFreeMac's
    /// `AudioCapture` as it is.
    case selectedInput = "SelectedInput"
    /// This Mac's built-in microphone, so headphones keep their own microphone (and their press) free; the selected
    /// input while there's none (a Mac without one, or a MacBook with its lid closed).
    case builtIn = "BuiltIn"

    /// As settings.json writes it.
    public var settingsName: String { rawValue }

    /// A settings.json value, case aside; nil for one it doesn't know.
    public static func parse(_ name: String) -> MicrophoneSource? {
        allCases.first { $0.rawValue.lowercased() == name.lowercased() }
    }
}

/// An audio device with an input, as Core Audio lists it.
public struct AudioInputDevice: Equatable, Sendable {
    public var id: UInt32
    public var name: String
    /// Built into this Mac (Core Audio's transport type "built-in").
    public var builtIn: Bool

    public init(id: UInt32, name: String, builtIn: Bool) {
        self.id = id
        self.name = name
        self.builtIn = builtIn
    }
}

/// The microphone a `MicrophoneSource` comes to on this Mac now.
public struct MicrophoneRoute: Equatable, Sendable {
    /// The device to listen with; nil: the selected input (the Mac's default input device).
    public var device: AudioInputDevice?
    /// Why the built-in microphone was asked for and isn't used; nil otherwise.
    public var fallback: String?

    public init(device: AudioInputDevice?, fallback: String? = nil) {
        self.device = device
        self.fallback = fallback
    }

    /// The route for `source` with these input devices. A closed lid disconnects a MacBook's built-in microphone.
    public static func choose(
        _ source: MicrophoneSource, devices: [AudioInputDevice], lidClosed: Bool
    ) -> MicrophoneRoute {
        guard source == .builtIn else { return MicrophoneRoute(device: nil) }
        guard let builtIn = devices.first(where: \.builtIn) else {
            return MicrophoneRoute(device: nil, fallback: "this Mac has no built-in microphone")
        }

        if lidClosed {
            return MicrophoneRoute(device: nil, fallback: "the lid is closed")
        }

        return MicrophoneRoute(device: builtIn)
    }

    /// Whether listening must start again on another device: the route changed, or it follows the selected input and
    /// that changed.
    public static func needsRestart(
        from current: MicrophoneRoute, to next: MicrophoneRoute, defaultInputChanged: Bool
    ) -> Bool {
        current != next || (next.device == nil && defaultInputChanged)
    }

    /// What the log and the status say about it.
    public var description: String {
        if let device {
            return "Listening with this Mac's built-in microphone (\(device.name))."
        }

        if let fallback {
            return "No built-in microphone to listen with (\(fallback)): listening with the selected input."
        }

        return "Listening with the selected input."
    }
}

/// The Mac's audio devices and lid, as `ChosenInput` reads them; a fake in tests.
public protocol AudioDevices: AnyObject {
    /// The devices with an input.
    func inputs() -> [AudioInputDevice]

    /// The default input device (System Settings › Sound); nil when there's none.
    func defaultInput() -> UInt32?

    /// A MacBook's lid is closed.
    var lidClosed: Bool { get }

    /// Calls `changed` on the main thread when the devices or the default input change (true for the default input)
    /// and every few seconds (false), for the lid, until `unwatch`.
    func watch(_ changed: @escaping @MainActor @Sendable (_ defaultInput: Bool) -> Void)

    func unwatch()
}

/// The microphone `MicrophoneSource.builtIn` comes to, for ThumbFreeMac's `AudioCapture`: Core Audio's input unit
/// (AUHAL, input only) on the chosen device, which leaves the Mac's default input and output as they are. (Choosing the
/// device of AVAudioEngine's input node instead blocked for 3 to 6 seconds, the engine reconfiguring its output.) When
/// the route changes (the lid opens or closes, a device comes or goes, or the selected input changes while it's
/// followed) or the device's format changes, `changed` starts the capture again.
public final class ChosenInput: AudioCapture.Input {
    private let source: MicrophoneSource
    private let devices: AudioDevices
    private let note: (MicrophoneRoute) -> Void
    private var unit: AudioUnit?
    private var box: RenderBox?
    private var route: MicrophoneRoute?
    private var lastNoted: MicrophoneRoute?

    /// - Parameter note: Called on the main thread with the route each time it differs from the last one used.
    public init(
        source: MicrophoneSource, devices: AudioDevices = CoreAudioDevices(),
        note: @escaping (MicrophoneRoute) -> Void
    ) {
        self.source = source
        self.devices = devices
        self.note = note
    }

    deinit {
        stop()
    }

    public func start(
        buffers: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        changed: @escaping @MainActor @Sendable () -> Void
    ) throws {
        stop()
        let route = MicrophoneRoute.choose(source, devices: devices.inputs(), lidClosed: devices.lidClosed)
        guard let device = route.device?.id ?? devices.defaultInput() else { throw AudioCapture.Failure.noMicrophone }
        let (unit, box) = try Self.open(device, buffers: buffers, changed: changed)
        self.unit = unit
        self.box = box
        self.route = route
        if route != lastNoted {
            lastNoted = route
            note(route)
        }

        let source = self.source
        devices.watch { [weak self] defaultInput in
            guard let self, let current = self.route else { return }
            let next = MicrophoneRoute.choose(source, devices: self.devices.inputs(), lidClosed: self.devices.lidClosed)
            if MicrophoneRoute.needsRestart(from: current, to: next, defaultInputChanged: defaultInput) {
                changed()
            }
        }
    }

    public func stop() {
        devices.unwatch()
        route = nil
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
        box = nil
    }

    /// The input unit on `device`, started, sending its audio as Float32 buffers at the device's rate and channels.
    private static func open(
        _ device: AudioDeviceID, buffers: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        changed: @escaping @MainActor @Sendable () -> Void
    ) throws -> (AudioUnit, RenderBox) {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var made: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &made) == noErr, let unit = made
        else { throw AudioCapture.Failure.noMicrophone }

        do {
            var on: UInt32 = 1
            var off: UInt32 = 0
            var chosen = device
            try check(AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on,
                UInt32(MemoryLayout<UInt32>.size)))
            try check(AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off,
                UInt32(MemoryLayout<UInt32>.size)))
            try check(AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &chosen,
                UInt32(MemoryLayout<AudioDeviceID>.size)))

            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitGetProperty(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size))
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0,
                  let format = AVAudioFormat(
                      standardFormatWithSampleRate: hardware.mSampleRate,
                      channels: AVAudioChannelCount(hardware.mChannelsPerFrame))
            else { throw AudioCapture.Failure.noMicrophone }

            var wanted = format.streamDescription.pointee
            try check(AudioUnitSetProperty(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &wanted, size))

            let box = RenderBox(unit: unit, format: format, buffers: buffers, changed: changed)
            var callback = AURenderCallbackStruct(
                inputProc: RenderBox.render, inputProcRefCon: Unmanaged.passUnretained(box).toOpaque())
            try check(AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
            try check(AudioUnitAddPropertyListener(
                unit, kAudioUnitProperty_StreamFormat, RenderBox.formatChanged,
                Unmanaged.passUnretained(box).toOpaque()))
            try check(AudioUnitInitialize(unit))
            try check(AudioOutputUnitStart(unit))
            return (unit, box)
        } catch {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    /// What the input unit's callbacks reach: the unit to render from, the format, and where the audio goes. Kept
    /// alive by `ChosenInput` until the unit is disposed of.
    private final class RenderBox: @unchecked Sendable {
        let unit: AudioUnit
        let format: AVAudioFormat
        let buffers: @Sendable (AVAudioPCMBuffer) -> Void
        let changed: @MainActor @Sendable () -> Void

        init(
            unit: AudioUnit, format: AVAudioFormat, buffers: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
            changed: @escaping @MainActor @Sendable () -> Void
        ) {
            self.unit = unit
            self.format = format
            self.buffers = buffers
            self.changed = changed
        }

        /// The audio thread: a slice of the device's audio is ready.
        static let render: AURenderCallback = { refCon, flags, time, bus, frames, _ in
            let box = Unmanaged<RenderBox>.fromOpaque(refCon).takeUnretainedValue()
            guard let buffer = AVAudioPCMBuffer(pcmFormat: box.format, frameCapacity: frames) else { return noErr }
            buffer.frameLength = frames
            let status = AudioUnitRender(box.unit, flags, time, bus, frames, buffer.mutableAudioBufferList)
            if status == noErr {
                box.buffers(buffer)
            }

            return noErr
        }

        /// The device's rate or channels changed: the capture starts again on the new format. (Its own setup's
        /// notices, with the format it already has, are ignored.)
        static let formatChanged: AudioUnitPropertyListenerProc = { refCon, unit, _, scope, element in
            guard scope == kAudioUnitScope_Input, element == 1 else { return }
            let box = Unmanaged<RenderBox>.fromOpaque(refCon).takeUnretainedValue()
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let status = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scope, element, &hardware, &size)
            guard status == noErr,
                  hardware.mSampleRate != box.format.sampleRate
                    || hardware.mChannelsPerFrame != box.format.channelCount
            else { return }

            let changed = box.changed
            DispatchQueue.main.async {
                MainActor.assumeIsolated { changed() }
            }
        }
    }
}

/// The Mac's input devices and lid through Core Audio and IOKit.
public final class CoreAudioDevices: AudioDevices {
    /// How often the lid is looked at while watching.
    static let lidInterval: TimeInterval = 3

    private var watchId: Int?
    private var timer: Timer?

    public init() {}

    deinit {
        unwatch()
    }

    public func inputs() -> [AudioInputDevice] {
        var address = Self.address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter(Self.hasInput).map { id in
            AudioInputDevice(
                id: id, name: Self.name(id),
                builtIn: Self.uint32(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn)
        }
    }

    public func defaultInput() -> UInt32? {
        let id = Self.uint32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        return id == nil || id == kAudioObjectUnknown ? nil : id
    }

    /// IOKit's AppleClamshellState on the power manager's root domain; false on a Mac without a lid.
    public var lidClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let state = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return (state?.takeRetainedValue() as? Bool) ?? false
    }

    public func watch(_ changed: @escaping @MainActor @Sendable (_ defaultInput: Bool) -> Void) {
        unwatch()
        let id = Self.handlers.add(changed)
        let clientData = UnsafeMutableRawPointer(bitPattern: id)
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in Self.watched {
            var address = Self.address(selector)
            AudioObjectAddPropertyListener(system, &address, Self.callback, clientData)
        }

        watchId = id
        timer = Timer.scheduledTimer(withTimeInterval: Self.lidInterval, repeats: true) { _ in
            MainActor.assumeIsolated { changed(false) }
        }
    }

    public func unwatch() {
        timer?.invalidate()
        timer = nil
        guard let id = watchId else { return }
        watchId = nil
        Self.handlers.remove(id)
        let clientData = UnsafeMutableRawPointer(bitPattern: id)
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in Self.watched {
            var address = Self.address(selector)
            AudioObjectRemovePropertyListener(system, &address, Self.callback, clientData)
        }
    }

    private static let watched = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]

    /// Called by Core Audio on a thread of its own, with the listener's number as the client data. As ThumbFreeMac's
    /// `DefaultInputWatcher`, a function and a number rather than a block, so removing the listener finds it, and the
    /// number is looked up behind a lock, so a call that comes after `unwatch` finds nothing.
    private static let callback: AudioObjectPropertyListenerProc = { _, count, addresses, clientData in
        let id = Int(bitPattern: clientData)
        let defaultInput = (0..<Int(count)).contains {
            addresses[$0].mSelector == kAudioHardwarePropertyDefaultInputDevice
        }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                handlers.handler(id)?(defaultInput)
            }
        }

        return noErr
    }

    private static let handlers = Handlers()

    private final class Handlers: @unchecked Sendable {
        private let lock = NSLock()
        private var last = 0
        private var handlers: [Int: @MainActor @Sendable (Bool) -> Void] = [:]

        func add(_ handler: @escaping @MainActor @Sendable (Bool) -> Void) -> Int {
            lock.withLock {
                last += 1
                handlers[last] = handler
                return last
            }
        }

        func remove(_ id: Int) {
            lock.withLock { handlers[id] = nil }
        }

        func handler(_ id: Int) -> (@MainActor @Sendable (Bool) -> Void)? {
            lock.withLock { handlers[id] }
        }
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func hasInput(_ device: AudioDeviceID) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func name(_ device: AudioDeviceID) -> String {
        var address = address(kAudioObjectPropertyName)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let value else {
            return "?"
        }

        return value.takeRetainedValue() as String
    }
}
