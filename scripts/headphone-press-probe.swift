// A standalone probe of the AirPods / Beats "press to mute" gesture (macOS 14 and later), for Voice Assistant's
// headphone press setting (docs/design.md, "Headphone press"). It opens a microphone the way Voice Assistant does
// (AVAudioEngine's input), registers AVAudioApplication's input-mute handler, and prints each call with what the
// system says about the app's input mute, plus the microphone's level once a second. Nothing is recorded or saved.
//
//   swift scripts/headphone-press-probe.swift [--seconds 30] [--device default|builtin] [--return false|true]
//                                             [--no-reset] [--simulate] [--post-media-key]
//
//   --device builtin   listen with this Mac's built-in microphone (the system's default input stays as it is)
//   --return true      the handler returns true (the mute happens) instead of false (refused, as the app does for
//                      play/pause); then the app's input is set back to unmuted after each press, unless --no-reset
//   --simulate         mute and unmute from the probe itself (no press needed), to watch the handler and the samples
//   --post-media-key   send play/pause for real on each press (off: a dry run that only says it would)
//
// Press the Digital Crown (AirPods Max) or the stem (AirPods Pro) while it runs. Ctrl+C stops it.
import AVFoundation
import AppKit
import CoreAudio
import Foundation

var seconds = 30.0
var useBuiltIn = false
var handlerReturns = false
var resetAfterMute = true
var simulate = false
var postMediaKey = false
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--seconds": seconds = Double(arguments.next() ?? "") ?? seconds
    case "--device": useBuiltIn = arguments.next() == "builtin"
    case "--return": handlerReturns = arguments.next() == "true"
    case "--no-reset": resetAfterMute = false
    case "--simulate": simulate = true
    case "--post-media-key": postMediaKey = true
    default:
        print("unknown argument \(argument)")
        exit(2)
    }
}

let start = Date()
func say(_ line: String) {
    print(String(format: "%7.3f ", Date().timeIntervalSince(start)) + line)
    fflush(stdout)
}

func property<Value>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: Value,
                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Value? {
    var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var value = initial
    var size = UInt32(MemoryLayout<Value>.size)
    return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
}

func name(_ device: AudioDeviceID) -> String {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let value else { return "?" }
    return value.takeRetainedValue() as String
}

let system = AudioObjectID(kAudioObjectSystemObject)
func defaultInput() -> AudioDeviceID {
    property(system, kAudioHardwarePropertyDefaultInputDevice, AudioDeviceID(0)) ?? 0
}
func processInputMute() -> String {
    property(system, kAudioHardwarePropertyProcessInputMute, UInt32(0)).map { String($0) } ?? "n/a"
}

func builtInMicrophone() -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
    var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return nil }
    return devices.first { device in
        var streams = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var streamSize: UInt32 = 0
        let hasInput = AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamSize) == noErr && streamSize > 0
        let transport = property(device, kAudioDevicePropertyTransportType, UInt32(0))
        return hasInput && transport == kAudioDeviceTransportTypeBuiltIn
    }
}

/// NX_KEYTYPE_PLAY (IOKit/hidsystem/ev_keymap.h) down then up, as a system-defined event (subtype 8).
func sendPlayPause() {
    for down in [true, false] {
        let data1 = (16 << 16) | ((down ? 0xA : 0xB) << 8)
        let event = NSEvent.otherEvent(
            with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00),
            timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)
        event?.cgEvent?.post(tap: .cghidEventTap)
    }
}

let level = NSLock()
var sum: Float = 0
var count = 0
var zeros = 0

let engine = AVAudioEngine()
let input = engine.inputNode
let before = defaultInput()
if useBuiltIn {
    guard var device = builtInMicrophone(), let unit = input.audioUnit else {
        say("no built-in microphone")
        exit(1)
    }

    let status = AudioUnitSetProperty(
        unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
        UInt32(MemoryLayout<AudioDeviceID>.size))
    say("chose \(name(device)) (\(device)): status \(status)")
}

let format = input.outputFormat(forBus: 0)
say("input format \(format.sampleRate) Hz × \(format.channelCount); default input \(name(before)) (\(before))")
input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10), format: format) { buffer, _ in
    guard let data = buffer.floatChannelData?[0] else { return }
    let frames = Int(buffer.frameLength)
    level.lock()
    for frame in 0..<frames {
        sum += data[frame] * data[frame]
        if data[frame] == 0 { zeros += 1 }
    }

    count += frames
    level.unlock()
}

engine.prepare()
do {
    try engine.start()
} catch {
    say("engine didn't start: \(error)")
    exit(1)
}

if #available(macOS 14, *) {
    let app = AVAudioApplication.shared
    var expecting: Bool?
    do {
        try app.setInputMuteStateChangeHandler { muted in
            let thread = Thread.isMainThread ? "main" : "other"
            say("handler(\(muted)) on \(thread) thread; isInputMuted=\(app.isInputMuted) "
                + "processInputMute=\(processInputMute())")
            if expecting == muted {
                expecting = nil
                say("  (our own reset)")
                return true
            }

            if muted == app.isInputMuted {
                say("  (the state it's in already: not a press)")
                return true
            }

            if postMediaKey {
                DispatchQueue.main.async { sendPlayPause() }
                say("  posted play/pause")
            } else if !simulate {
                say("  would post play/pause (dry run)")
            }

            if muted && handlerReturns && resetAfterMute && !simulate {
                DispatchQueue.main.async {
                    expecting = false
                    do {
                        try app.setInputMuted(false)
                        say("  reset: setInputMuted(false) ok; isInputMuted=\(app.isInputMuted)")
                    } catch {
                        say("  reset failed: \(error)")
                    }
                }
            }

            say("  returning \(handlerReturns)")
            return handlerReturns
        }
        say("input-mute handler registered; isInputMuted=\(app.isInputMuted) processInputMute=\(processInputMute())")
    } catch {
        say("couldn't register the handler: \(error)")
    }

    NotificationCenter.default.addObserver(
        forName: AVAudioApplication.inputMuteStateChangeNotification, object: nil, queue: nil
    ) { note in
        say("notification: \(note.userInfo?[AVAudioApplication.muteStateKey] ?? "?")")
    }

    if simulate {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            say("simulate: setInputMuted(true)")
            do {
                try app.setInputMuted(true)
                say("  setInputMuted(true) ok; isInputMuted=\(app.isInputMuted)")
            } catch {
                say("  setInputMuted(true) failed: \(error)")
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            say("simulate: setInputMuted(false)")
            do {
                try app.setInputMuted(false)
                say("  setInputMuted(false) ok; isInputMuted=\(app.isInputMuted)")
            } catch {
                say("  setInputMuted(false) failed: \(error)")
            }
        }
    }
} else {
    say("macOS 13: no input-mute gesture")
}

Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    level.lock()
    let rms = count > 0 ? (sum / Float(count)).squareRoot() : 0
    let zeroShare = count > 0 ? Float(zeros) / Float(count) : 0
    sum = 0
    count = 0
    zeros = 0
    level.unlock()
    say(String(format: "level %.5f, zero samples %.0f%%, default input %@", rms, zeroShare * 100, name(defaultInput())))
}

DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
    engine.stop()
    say("default input before \(name(before)) (\(before)), after \(name(defaultInput())) (\(defaultInput()))")
    exit(0)
}

RunLoop.main.run()
