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

/// The microphone `MicrophoneSource.builtIn` comes to, for ThumbFreeMac's `AudioCapture`: an input audio queue on the
/// chosen device, which leaves the Mac's default input and output as they are. (Choosing the device of AVAudioEngine's
/// input node instead blocked for 3 to 6 seconds, the engine reconfiguring its output.) The audio queue reads the
/// device on Core Audio's real-time thread into buffers made in advance and hands each full one (100 ms) to a serial
/// queue of its own, where it's turned into an `AVAudioPCMBuffer` for `buffers` and given back: nothing of this app
/// runs on the real-time thread. When the route changes (the lid opens or closes, a device comes or goes, or the selected
/// input changes while it's followed) or the device stops by itself, `changed` starts the capture again.
public final class ChosenInput: AudioCapture.Input {
    /// The buffers the audio queue fills in turn, 100 ms each.
    static let queueBuffers = 3

    private let source: MicrophoneSource
    private let devices: AudioDevices
    private let note: (MicrophoneRoute) -> Void
    private var audioQueue: AudioQueueRef?
    private var session: QueueSession?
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
        let (audioQueue, session) = try Self.open(device, buffers: buffers, changed: changed)
        self.audioQueue = audioQueue
        self.session = session
        self.route = route
        if route != lastNoted {
            if lastNoted != nil {
                InputActivity.shared.note("microphone route change")
            }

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
        guard let audioQueue, let session else { return }
        session.stopping.value = true
        AudioQueueStop(audioQueue, true)
        // A full buffer already handed to the serial queue is done with before the buffers go.
        session.queue.sync {}
        AudioQueueDispose(audioQueue, true)
        self.audioQueue = nil
        self.session = nil
    }

    /// The format of the buffers `buffers` gets: Float32, one buffer a channel, at the device's rate, with any number
    /// of channels (AVAudioFormat's standard format has no layout for more than two, so a multichannel interface or
    /// aggregate device needs one). Nil for no rate or no channels.
    static func captureFormat(sampleRate: Double, channels: Int) -> AVAudioFormat? {
        guard sampleRate > 0, channels > 0,
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))
        else { return nil }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false,
                             channelLayout: layout)
    }

    /// `frames` frames of interleaved samples, as the audio queue gives them, in a buffer of `format` (one channel a
    /// buffer). Nil when the channels don't match.
    static func pcmBuffer(
        interleaved samples: UnsafePointer<Float>, frames: Int, format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let channels = Int(format.channelCount)
        guard frames > 0, !format.isInterleaved,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let data = buffer.floatChannelData
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<channels {
            let out = data[channel]
            for frame in 0..<frames {
                out[frame] = samples[frame * channels + channel]
            }
        }

        return buffer
    }

    /// An input audio queue on `device`, started, at the device's rate and channels.
    private static func open(
        _ device: AudioDeviceID, buffers: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        changed: @escaping @MainActor @Sendable () -> Void
    ) throws -> (AudioQueueRef, QueueSession) {
        guard let uid = CoreAudioDevices.uid(device), let rate = CoreAudioDevices.sampleRate(device),
              let channels = CoreAudioDevices.inputChannels(device),
              let format = captureFormat(sampleRate: rate, channels: channels)
        else { throw AudioCapture.Failure.noMicrophone }

        let bytesPerFrame = UInt32(MemoryLayout<Float>.size * channels)
        var interleaved = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame, mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32, mReserved: 0)
        let session = QueueSession(format: format, buffers: buffers, changed: changed)
        var made: AudioQueueRef?
        try check(AudioQueueNewInputWithDispatchQueue(&made, &interleaved, 0, session.queue) {
            audioQueue, buffer, _, _, _ in session.filled(audioQueue, buffer)
        })
        guard let audioQueue = made else { throw AudioCapture.Failure.noMicrophone }

        do {
            var deviceUID = uid
            try check(AudioQueueSetProperty(
                audioQueue, kAudioQueueProperty_CurrentDevice, &deviceUID, UInt32(MemoryLayout<CFString>.size)))
            let bytes = bytesPerFrame * UInt32(max(rate / 10, 1))
            for _ in 0..<queueBuffers {
                var buffer: AudioQueueBufferRef?
                try check(AudioQueueAllocateBuffer(audioQueue, bytes, &buffer))
                if let buffer {
                    try check(AudioQueueEnqueueBuffer(audioQueue, buffer, 0, nil))
                }
            }

            try check(AudioQueueAddPropertyListener(
                audioQueue, kAudioQueueProperty_IsRunning, QueueSession.runningChanged,
                Unmanaged.passUnretained(session).toOpaque()))
            try check(AudioQueueStart(audioQueue, nil))
            return (audioQueue, session)
        } catch {
            session.stopping.value = true
            AudioQueueDispose(audioQueue, true)
            throw error
        }
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    /// What the audio queue's callbacks reach: the serial queue its full buffers come to, the format they're turned
    /// into, and where they go. Kept alive by `ChosenInput` until the audio queue is disposed of.
    private final class QueueSession: @unchecked Sendable {
        let queue = DispatchQueue(label: "VoiceAssistant.ChosenInput", qos: .userInitiated)
        let format: AVAudioFormat
        let buffers: @Sendable (AVAudioPCMBuffer) -> Void
        let changed: @MainActor @Sendable () -> Void
        /// `stop` is stopping the audio queue: its buffers aren't given back, and its stopping isn't the device's.
        let stopping = Locked(false)

        init(
            format: AVAudioFormat, buffers: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
            changed: @escaping @MainActor @Sendable () -> Void
        ) {
            self.format = format
            self.buffers = buffers
            self.changed = changed
        }

        /// The serial queue: a buffer is full. Its audio goes on, and the buffer back to the audio queue.
        func filled(_ audioQueue: AudioQueueRef, _ buffer: AudioQueueBufferRef) {
            let frames = Int(buffer.pointee.mAudioDataByteSize) / (MemoryLayout<Float>.size * Int(format.channelCount))
            let samples = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)
            if let pcm = ChosenInput.pcmBuffer(interleaved: samples, frames: frames, format: format) {
                buffers(pcm)
            }

            if !stopping.value {
                AudioQueueEnqueueBuffer(audioQueue, buffer, 0, nil)
            }
        }

        /// The audio queue stopped: when `stop` didn't stop it (the device went away), the capture starts again.
        static let runningChanged: AudioQueuePropertyListenerProc = { userData, audioQueue, _ in
            guard let userData else { return }
            let session = Unmanaged<QueueSession>.fromOpaque(userData).takeUnretainedValue()
            var running: UInt32 = 1
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioQueueGetProperty(audioQueue, kAudioQueueProperty_IsRunning, &running, &size) == noErr,
                  running == 0, !session.stopping.value
            else { return }

            let changed = session.changed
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

    /// The device's unique ID, which an audio queue is given.
    static func uid(_ device: AudioDeviceID) -> CFString? {
        var address = address(kAudioDevicePropertyDeviceUID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue()
    }

    /// The device's rate now; nil when it has none.
    static func sampleRate(_ device: AudioDeviceID) -> Double? {
        var address = address(kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0 else { return nil }
        return rate
    }

    /// The device's input channels, over all its input streams; nil when it has none.
    static func inputChannels(_ device: AudioDeviceID) -> Int? {
        var address = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return nil }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let channels = list.reduce(0) { $0 + Int($1.mNumberChannels) }
        return channels > 0 ? channels : nil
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
