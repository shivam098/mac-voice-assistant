import AVFoundation
import Foundation
import ThumbFreeMac

/// Real-time 60 Hz blendshape, eye gaze, head orientation, and upper-body/hand gesture state for both avatar engines.
public struct AvatarExpressionFrame: Equatable, Sendable {
    public var jawOpen: Float = 0
    public var mouthWide: Float = 0
    public var mouthFunnel: Float = 0
    public var mouthPucker: Float = 0
    public var mouthSmile: Float = 0.14
    public var lipPress: Float = 0
    public var browInnerUp: Float = 0
    public var browOuterUp: Float = 0
    public var eyeBlinkLeft: Float = 0
    public var eyeBlinkRight: Float = 0
    public var gazeX: Float = 0
    public var gazeY: Float = 0
    public var headPitch: Float = 0
    public var headYaw: Float = 0
    public var headRoll: Float = 0
    public var gestureBeat: Float = 0
    public var gestureOpenPalm: Float = 0
    public var gestureThinkHand: Float = 0
    public var breathingPhase: Float = 0
    public var voiceEnergy: Float = 0
    public var micEnergy: Float = 0
    /// The words' visemes being spoken (from `TextLipSync`, strongest first, sil left out); empty when only the audio
    /// drives the mouth.
    public var visemes: [VisemeWeight] = []
    /// How much the renderers should follow `visemes` over the audio-only mouth shapes (0…1).
    public var visemeConfidence: Float = 0

    public init() {}
}

/// Deterministic acoustic-to-viseme and prosodic gesture analyzer operating on mono speech samples (24 kHz default).
public struct VisemeProsodyAnalyzer: Sendable {
    public struct VisemeSample: Equatable, Sendable {
        public var jawOpen: Float
        public var mouthWide: Float
        public var mouthFunnel: Float
        public var mouthPucker: Float
        public var lipPress: Float
        public var browLift: Float
        public var beatImpulse: Float
        public var energy: Float
    }

    private var smoothedEnergy: Float = 0
    private var previousEnergy: Float = 0
    private var smoothedJaw: Float = 0
    private var smoothedWide: Float = 0
    private var smoothedFunnel: Float = 0
    private var smoothedPucker: Float = 0
    private var smoothedPress: Float = 0
    private var smoothedBeat: Float = 0

    public init() {}

    public mutating func reset() {
        smoothedEnergy = 0
        previousEnergy = 0
        smoothedJaw = 0
        smoothedWide = 0
        smoothedFunnel = 0
        smoothedPucker = 0
        smoothedPress = 0
        smoothedBeat = 0
    }

    /// Extracts smooth lip-sync visemes and prosody beats from a short mono PCM slice (typically 16-25 ms at 24 kHz).
    public mutating func analyze(samples: ArraySlice<Float>, sampleRate: Double = 24_000) -> VisemeSample {
        guard !samples.isEmpty else {
            return decayToSilence()
        }

        var sumSquares: Float = 0
        var lowPass: Float = 0
        var lowSumSquares: Float = 0
        var highSumSquares: Float = 0
        var zeroCrossings = 0
        var prevSample: Float = 0
        let alpha: Float = 0.22 // ~950 Hz split at 24 kHz separating F1 vowel resonance from F2+/fricatives

        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            sumSquares += clamped * clamped
            lowPass += alpha * (clamped - lowPass)
            let high = clamped - lowPass
            lowSumSquares += lowPass * lowPass
            highSumSquares += high * high
            if (clamped >= 0 && prevSample < 0) || (clamped < 0 && prevSample >= 0) {
                zeroCrossings += 1
            }
            prevSample = clamped
        }

        let count = Float(samples.count)
        let rms = sqrt(sumSquares / max(1, count))
        // Perceptual loudness curve: normal speech RMS (~0.04..0.24) maps cleanly to 0..1
        let rawLevel = min(1.0, max(0.0, (rms - 0.008) * 5.2))
        let attack: Float = rawLevel > smoothedEnergy ? 0.52 : 0.24
        smoothedEnergy += attack * (rawLevel - smoothedEnergy)

        let totalBands = max(1e-6, lowSumSquares + highSumSquares)
        let highRatio = highSumSquares / totalBands
        let zcrHz = (Float(zeroCrossings) / max(1, count)) * Float(sampleRate * 0.5)

        // Open vowels (/a/, /ɑ/, /ɔ/) have strong total energy with balanced F1/F2;
        // rounded vowels (/u/, /o/, /w/) concentrate energy in low F1/F2 (< 950 Hz);
        // front vowels & sibilants (/i/, /e/, /s/, /ʃ/) show elevated high-band ratio & ZCR;
        // bilabial closures (/m/, /b/, /p/) occur on brief inter-syllable dips while speaking.
        let speakingGate: Float = smoothedEnergy > 0.04 ? 1.0 : 0.0
        let targetJaw = min(1.0, smoothedEnergy * (1.05 - 0.30 * highRatio)) * speakingGate
        let spreadFactor = min(1.0, max(0.0, (highRatio - 0.28) * 2.1 + (zcrHz - 900) / 3200))
        let roundFactor = min(1.0, max(0.0, (0.62 - highRatio) * 1.9))

        let targetWide = min(0.95, smoothedEnergy * spreadFactor * 1.25) * speakingGate
        let targetFunnel = min(0.90, smoothedEnergy * roundFactor * 1.10) * speakingGate
        let targetPucker = min(0.80, targetFunnel * (1.0 - 0.45 * targetJaw))

        let syllableDip = max(0.0, previousEnergy - rawLevel)
        let targetPress: Float = (smoothedEnergy > 0.05 && rawLevel < 0.14 && syllableDip > 0.06)
            ? min(0.75, syllableDip * 3.2)
            : 0.0

        let energyRise = max(0.0, rawLevel - previousEnergy)
        previousEnergy = rawLevel
        let targetBeat = min(1.0, energyRise * 3.8 + smoothedEnergy * 0.35) * speakingGate

        smoothedJaw += (targetJaw > smoothedJaw ? 0.48 : 0.26) * (targetJaw - smoothedJaw)
        smoothedWide += 0.34 * (targetWide - smoothedWide)
        smoothedFunnel += 0.32 * (targetFunnel - smoothedFunnel)
        smoothedPucker += 0.30 * (targetPucker - smoothedPucker)
        smoothedPress += 0.42 * (targetPress - smoothedPress)
        smoothedBeat += (targetBeat > smoothedBeat ? 0.45 : 0.14) * (targetBeat - smoothedBeat)

        let browLift = min(0.85, smoothedBeat * 0.65 + smoothedEnergy * 0.20)
        return VisemeSample(
            jawOpen: smoothedJaw,
            mouthWide: smoothedWide,
            mouthFunnel: smoothedFunnel,
            mouthPucker: smoothedPucker,
            lipPress: smoothedPress,
            browLift: browLift,
            beatImpulse: smoothedBeat,
            energy: smoothedEnergy)
    }

    private mutating func decayToSilence() -> VisemeSample {
        smoothedEnergy *= 0.78
        previousEnergy *= 0.78
        smoothedJaw *= 0.74
        smoothedWide *= 0.76
        smoothedFunnel *= 0.76
        smoothedPucker *= 0.76
        smoothedPress *= 0.70
        smoothedBeat *= 0.82
        if smoothedEnergy < 0.004 {
            reset()
        }
        return VisemeSample(
            jawOpen: smoothedJaw,
            mouthWide: smoothedWide,
            mouthFunnel: smoothedFunnel,
            mouthPucker: smoothedPucker,
            lipPress: smoothedPress,
            browLift: smoothedBeat * 0.4,
            beatImpulse: smoothedBeat,
            energy: smoothedEnergy)
    }
}

/// Generates lifelike 60 Hz human motion (blinks, eye saccades, breathing, listening head nods, thinking gaze, and
/// beat-synced speaking hand/arm gestures) fused with real-time acoustic visemes.
public struct HumanMotionSynthesizer: Sendable {
    private var nextBlinkAt: Double = 2.4
    private var blinkStartAt: Double = -10
    private var nextSaccadeAt: Double = 1.1
    private var targetGazeX: Float = 0
    private var targetGazeY: Float = 0
    private var currentGazeX: Float = 0
    private var currentGazeY: Float = 0
    private var rngState: UInt64 = 0x9E37_79B9_7F4A_7C15
    private var smoothedPitch: Float = 0
    private var smoothedYaw: Float = 0
    private var smoothedRoll: Float = 0
    private var smoothedPalm: Float = 0
    private var smoothedThink: Float = 0
    private var smoothedSmile: Float = 0.14

    public init() {}

    public mutating func step(
        time: Double,
        turnState: AvatarTurnState,
        viseme: VisemeProsodyAnalyzer.VisemeSample,
        micEnergy: Float
    ) -> AvatarExpressionFrame {
        var frame = AvatarExpressionFrame()
        frame.voiceEnergy = viseme.energy
        frame.micEnergy = micEnergy
        frame.breathingPhase = Float(sin(time * 1.45)) * 0.5 + 0.5

        // Natural asymmetric human blink (~140 ms total: 50 ms close, 90 ms open)
        if time >= nextBlinkAt {
            blinkStartAt = time
            let interval = 2.2 + Double(nextUnitFloat()) * 3.4
            nextBlinkAt = time + interval
        }
        let blinkElapsed = time - blinkStartAt
        let blinkAmount: Float
        if blinkElapsed >= 0 && blinkElapsed < 0.05 {
            blinkAmount = Float(blinkElapsed / 0.05)
        } else if blinkElapsed >= 0.05 && blinkElapsed < 0.14 {
            blinkAmount = Float(1.0 - (blinkElapsed - 0.05) / 0.09)
        } else {
            blinkAmount = 0
        }
        frame.eyeBlinkLeft = min(1, max(0, blinkAmount))
        frame.eyeBlinkRight = min(1, max(0, blinkAmount * 0.98))

        // Natural eye micro-saccades + cognitive gaze shifts
        if time >= nextSaccadeAt {
            nextSaccadeAt = time + 0.8 + Double(nextUnitFloat()) * 1.9
            switch turnState {
            case .thinking, .acting:
                targetGazeX = (nextUnitFloat() - 0.3) * 0.42
                targetGazeY = 0.24 + nextUnitFloat() * 0.20
            case .listening:
                targetGazeX = (nextUnitFloat() - 0.5) * 0.14
                targetGazeY = (nextUnitFloat() - 0.5) * 0.10
            default:
                targetGazeX = (nextUnitFloat() - 0.5) * 0.24
                targetGazeY = (nextUnitFloat() - 0.5) * 0.16
            }
        }
        currentGazeX += 0.16 * (targetGazeX - currentGazeX)
        currentGazeY += 0.16 * (targetGazeY - currentGazeY)
        frame.gazeX = currentGazeX
        frame.gazeY = currentGazeY

        // Head orientation & empathetic listening nods
        let idlePitch = Float(sin(time * 1.1)) * 0.025
        let idleYaw = Float(sin(time * 0.63)) * 0.045
        let idleRoll = Float(cos(time * 0.82)) * 0.022

        var desiredPitch = idlePitch
        var desiredYaw = idleYaw
        var desiredRoll = idleRoll
        var desiredPalm: Float = 0
        var desiredThink: Float = 0
        var desiredSmile: Float = 0.14

        switch turnState {
        case .listening:
            let nodWave = Float(sin(time * 5.4))
            let activeNod = nodWave * (0.045 + min(0.085, micEnergy * 0.22))
            desiredPitch = activeNod - 0.02
            desiredYaw = idleYaw * 0.6
            desiredRoll = 0.035 + idleRoll * 0.5
            desiredSmile = 0.22
            frame.browInnerUp = 0.16 + min(0.25, micEnergy * 0.35)
            frame.browOuterUp = 0.10
        case .thinking, .acting:
            desiredPitch = -0.055 + Float(sin(time * 1.8)) * 0.02
            desiredYaw = 0.09 + Float(cos(time * 1.1)) * 0.03
            desiredRoll = -0.04
            desiredThink = 0.88
            desiredSmile = 0.08
            frame.browInnerUp = 0.34
            frame.browOuterUp = 0.12
        case .speaking:
            desiredPitch = idlePitch - viseme.beatImpulse * 0.075 + Float(sin(time * 3.1)) * 0.025
            desiredYaw = Float(sin(time * 1.35)) * 0.075
            desiredRoll = Float(sin(time * 1.05)) * 0.042
            desiredPalm = min(1.0, 0.32 + viseme.energy * 0.72)
            desiredSmile = 0.20 + viseme.mouthWide * 0.16
            frame.jawOpen = viseme.jawOpen
            frame.mouthWide = viseme.mouthWide
            frame.mouthFunnel = viseme.mouthFunnel
            frame.mouthPucker = viseme.mouthPucker
            frame.lipPress = viseme.lipPress
            frame.browInnerUp = viseme.browLift
            frame.browOuterUp = viseme.browLift * 0.72
            frame.gestureBeat = viseme.beatImpulse
        case .connecting:
            desiredPitch = -0.02
            desiredSmile = 0.16
            desiredPalm = 0.18
        case .idle, .offline, .error:
            desiredSmile = turnState == .error ? 0.03 : 0.15
        }

        smoothedPitch += 0.14 * (desiredPitch - smoothedPitch)
        smoothedYaw += 0.12 * (desiredYaw - smoothedYaw)
        smoothedRoll += 0.12 * (desiredRoll - smoothedRoll)
        smoothedPalm += 0.12 * (desiredPalm - smoothedPalm)
        smoothedThink += 0.10 * (desiredThink - smoothedThink)
        smoothedSmile += 0.14 * (desiredSmile - smoothedSmile)

        frame.headPitch = smoothedPitch
        frame.headYaw = smoothedYaw
        frame.headRoll = smoothedRoll
        frame.gestureOpenPalm = smoothedPalm
        frame.gestureThinkHand = smoothedThink
        frame.mouthSmile = smoothedSmile
        return frame
    }

    private mutating func nextUnitFloat() -> Float {
        rngState &+= 0x9E37_79B9_7F4A_7C15
        var z = rngState
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z = z ^ (z >> 31)
        return Float(z >> 40) / Float(1 << 24)
    }
}

/// PCM16 little-endian helpers and lightweight linear resampler for 16 kHz / 24 kHz voice streams.
public enum AvatarPCM {
    public static func int16DataToFloat32(_ data: Data) -> [Float] {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return [] }
        var output = [Float](repeating: 0, count: sampleCount)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for index in 0..<sampleCount {
                let lo = UInt16(base[index * 2])
                let hi = UInt16(base[index * 2 + 1])
                let signed = Int16(bitPattern: (hi << 8) | lo)
                output[index] = Float(signed) / 32768.0
            }
        }
        return output
    }

    public static func float32ToInt16Data(_ samples: [Float]) -> Data {
        guard !samples.isEmpty else { return Data() }
        var bytes = [UInt8](repeating: 0, count: samples.count * 2)
        for index in 0..<samples.count {
            let clamped = max(-1.0, min(1.0, samples[index]))
            let scaled = Int16(max(-32767.0, min(32767.0, clamped * 32767.0)))
            let bits = UInt16(bitPattern: scaled)
            bytes[index * 2] = UInt8(bits & 0xFF)
            bytes[index * 2 + 1] = UInt8((bits >> 8) & 0xFF)
        }
        return Data(bytes)
    }

    public static func resample(_ input: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
        guard !input.isEmpty, sourceRate > 0, targetRate > 0 else { return [] }
        if abs(sourceRate - targetRate) < 1.0 {
            return input
        }
        let ratio = sourceRate / targetRate
        let outCount = max(1, Int(Double(input.count) / ratio))
        var output = [Float](repeating: 0, count: outCount)
        let lastIndex = input.count - 1
        for i in 0..<outCount {
            let srcPos = Double(i) * ratio
            let idx0 = min(lastIndex, Int(srcPos))
            let idx1 = min(lastIndex, idx0 + 1)
            let frac = Float(srcPos - Double(idx0))
            output[i] = input[idx0] + (input[idx1] - input[idx0]) * frac
        }
        return output
    }

    public static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples {
            sum += sample * sample
        }
        return sqrt(sum / Float(samples.count))
    }
}

/// Time-aligned playback timeline so queued 24 kHz audio chunks drive mouth visemes at the exact moment they play.
final class PlaybackVisemeTimeline: @unchecked Sendable {
    private struct ScheduledChunk {
        let startTime: Double
        let endTime: Double
        let samples: [Float]
    }

    private let lock = NSLock()
    private var chunks: [ScheduledChunk] = []
    private var cursorEndTime: Double = 0
    private let sampleRate: Double = 24_000

    /// Queues `samples` after what's already playing; when they'll play (start, end), or nil for nothing.
    @discardableResult
    func enqueue(samples: [Float], now: Double) -> (start: Double, end: Double)? {
        guard !samples.isEmpty else { return nil }
        return lock.withLock {
            let start = max(now, cursorEndTime)
            let duration = Double(samples.count) / sampleRate
            let end = start + duration
            chunks.append(ScheduledChunk(startTime: start, endTime: end, samples: samples))
            cursorEndTime = end
            return (start, end)
        }
    }

    func clear() {
        lock.withLock {
            chunks.removeAll()
            cursorEndTime = 0
        }
    }

    func isPlaying(at now: Double) -> Bool {
        lock.withLock { now < cursorEndTime }
    }

    /// Reads ~20 ms (480 samples @ 24 kHz) around `now`, pruning finished chunks.
    func slice(at now: Double, windowSamples: Int = 480) -> [Float] {
        lock.withLock {
            chunks.removeAll { $0.endTime < now - 0.05 }
            guard let active = chunks.first(where: { now >= $0.startTime && now < $0.endTime }) else {
                return []
            }
            let offset = max(0, Int((now - active.startTime) * sampleRate))
            guard offset < active.samples.count else { return [] }
            let end = min(active.samples.count, offset + windowSamples)
            return Array(active.samples[offset..<end])
        }
    }
}

/// Full-duplex microphone + 24 kHz streaming speaker pipeline with echo-guarded barge-in detection and 60 Hz visemes.
public final class AvatarAudioPipeline: @unchecked Sendable {
    public static let outputSampleRate: Double = 24_000

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var configObserver: NSObjectProtocol?
    private var fullDuplexActive = false
    /// Bumped by every stop and (re)start: an engine built for an older generation is torn down, not kept.
    private var engineGeneration: UInt64 = 0
    private var lastPlaybackEndTime: Double = 0
    private let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private let timeline = PlaybackVisemeTimeline()

    private var muted = false
    private var micCaptureSampleRate: Double = 24_000
    private var latestMicEnergy: Float = 0
    private var consecutiveBargeFrames = 0

    public var onMicPCM16: (@Sendable (Data, Float) -> Void)?
    public var onMicFloatSamples: (@Sendable ([Float], Double) -> Void)?
    public var onUserBargeIn: (@Sendable () -> Void)?
    public var onPlaybackFinished: (@Sendable () -> Void)?
    private var inputGate: (@Sendable () -> Bool)?
    /// True while another part of the app owns what the microphone hears (the dictation key): its audio is skipped.
    public var inputSuspended: (@Sendable () -> Bool)? {
        get { lock.withLock { inputGate } }
        set { lock.withLock { inputGate = newValue } }
    }

    public init() {}

    deinit {
        stop()
    }

    public var isMuted: Bool {
        get { lock.withLock { muted } }
        set { lock.withLock { muted = newValue } }
    }

    public var currentMicEnergy: Float {
        lock.withLock { latestMicEnergy }
    }

    public var isCurrentlyPlaying: Bool {
        timeline.isPlaying(at: Self.now())
    }

    /// True while speaker audio is playing or within a short acoustic room-tail window (`350 ms`) after playback ends.
    public var isSpeakerOrTailActive: Bool {
        let now = Self.now()
        if timeline.isPlaying(at: now) {
            return true
        }
        let tailEnd = lock.withLock { lastPlaybackEndTime }
        return now < tailEnd
    }

    /// Starts full-duplex audio I/O, requesting macOS Microphone permission if needed.
    public func start(micSampleRate: Double) async throws {
        try await Self.ensureMicrophonePermission()
        try stopAndStartEngine(micSampleRate: micSampleRate, onlyIfGeneration: nil)
    }

    /// Best-effort output-only engine startup for offline viseme/voice preview (no microphone tap or permission prompt).
    public func ensureOutputPlaybackOnly() {
        let alreadyHasPlayer = lock.withLock { playerNode != nil }
        guard !alreadyHasPlayer else { return }
        let audioEngine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        audioEngine.attach(player)
        audioEngine.connect(player, to: audioEngine.mainMixerNode, format: outputFormat)
        audioEngine.prepare()
        do {
            InputActivity.shared.note("Live Avatar audio start")
            try audioEngine.start()
            player.play()
            lock.withLock {
                if self.engine == nil {
                    self.engine = audioEngine
                    self.playerNode = player
                    self.fullDuplexActive = false
                } else {
                    player.stop()
                    audioEngine.stop()
                }
            }
        } catch {
            audioEngine.stop()
        }
    }

    public func stop() {
        _ = takeDown(onlyIfGeneration: nil)
    }

    /// Stops the current engine and starts a new generation, in one step under the lock; with `expected`, only while
    /// that engine is still the current full-duplex one. The new generation, or nil when it wasn't.
    private func takeDown(onlyIfGeneration expected: UInt64?) -> UInt64? {
        typealias Parts = (generation: UInt64, engine: AVAudioEngine?, player: AVAudioPlayerNode?,
                           observer: NSObjectProtocol?, tapped: Bool)
        let taken: Parts? = lock.withLock {
            if let expected, engineGeneration != expected || !fullDuplexActive {
                return nil
            }

            engineGeneration &+= 1
            let current = (engineGeneration, engine, playerNode, configObserver, fullDuplexActive)
            engine = nil
            playerNode = nil
            configObserver = nil
            fullDuplexActive = false
            lastPlaybackEndTime = 0
            latestMicEnergy = 0
            consecutiveBargeFrames = 0
            return current
        }

        guard let taken else { return nil }
        timeline.clear()
        if let observer = taken.observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if taken.tapped {
            taken.engine?.inputNode.removeTap(onBus: 0)
        }
        taken.player?.stop()
        taken.engine?.stop()
        return taken.generation
    }

    /// Immediately stops speaker output (barge-in interruption) and resets the viseme timeline.
    public func interruptPlayback() {
        timeline.clear()
        let player = lock.withLock { () -> AVAudioPlayerNode? in
            lastPlaybackEndTime = 0
            return playerNode
        }
        player?.stop()
        player?.play()
    }

    /// Enqueues 24 kHz mono signed 16-bit PCM audio bytes for gapless playback and lip-sync; when they'll play.
    @discardableResult
    public func enqueuePCM16(_ data: Data, sampleRate: Double = 24_000) -> ScheduledSpeechAudio? {
        let floatSamples = AvatarPCM.int16DataToFloat32(data)
        return enqueueFloatSamples(floatSamples, sampleRate: sampleRate)
    }

    /// Enqueues mono Float32 samples (resampled to 24 kHz if needed) onto the speaker and viseme timeline; when they'll
    /// play on the speaker clock (`now()`), with their loudness envelope for the text lip-sync.
    @discardableResult
    public func enqueueFloatSamples(_ samples: [Float], sampleRate: Double = 24_000) -> ScheduledSpeechAudio? {
        guard !samples.isEmpty else { return nil }
        let normalized = abs(sampleRate - Self.outputSampleRate) < 1.0
            ? samples
            : AvatarPCM.resample(samples, from: sampleRate, to: Self.outputSampleRate)
        guard !normalized.isEmpty,
              let slot = timeline.enqueue(samples: normalized, now: Self.now())
        else {
            return nil
        }
        let scheduled = ScheduledSpeechAudio(
            start: slot.start, end: slot.end,
            envelope: ScheduledSpeechAudio.envelope(of: normalized, sampleRate: Self.outputSampleRate))

        guard let player = lock.withLock({ playerNode }),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(normalized.count)),
              let channel = buffer.floatChannelData?[0]
        else {
            return scheduled
        }
        buffer.frameLength = AVAudioFrameCount(normalized.count)
        normalized.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                channel.update(from: base, count: normalized.count)
            }
        }
        if !player.isPlaying {
            player.play()
        }
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            let now = Self.now()
            if !self.timeline.isPlaying(at: now) {
                self.lock.withLock {
                    self.lastPlaybackEndTime = now + 0.35
                }
                self.onPlaybackFinished?()
            }
        }
        return scheduled
    }

    public func currentVisemeSlice() -> [Float] {
        timeline.slice(at: Self.now())
    }

    /// Replaces the engine with a new full-duplex one. With `onlyIfGeneration` (a device change), only while that
    /// engine is still the current one. The new engine is kept only if nothing stopped or restarted the pipeline while
    /// it was being built; otherwise it's torn down, so a rebuild racing `stop()` can't leave the microphone on.
    private func stopAndStartEngine(micSampleRate: Double, onlyIfGeneration: UInt64?) throws {
        guard let generation = takeDown(onlyIfGeneration: onlyIfGeneration) else { return }
        let audioEngine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        audioEngine.attach(player)
        audioEngine.connect(player, to: audioEngine.mainMixerNode, format: outputFormat)

        let input = audioEngine.inputNode
        if #available(macOS 14.0, *) {
            // Best-effort hardware voice processing (echo cancellation); continue cleanly if the active audio device
            // doesn't support aggregate voice-processing I/O.
            try? input.setVoiceProcessingEnabled(true)
        }

        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(
                domain: "AvatarAudioPipeline", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No working microphone input device was found."])
        }

        lock.withLock {
            self.micCaptureSampleRate = micSampleRate
        }

        input.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.handleMicBuffer(buffer, hardwareRate: hwFormat.sampleRate)
        }

        audioEngine.prepare()
        InputActivity.shared.note("Live Avatar audio start")
        do {
            try audioEngine.start()
            InputActivity.shared.note("Live Avatar audio start")
        } catch {
            input.removeTap(onBus: 0)
            audioEngine.stop()
            throw error
        }
        player.play()

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            Self.rebuildQueue.async { [weak self] in
                guard let self else { return }
                let rate = self.lock.withLock { self.micCaptureSampleRate }
                try? self.stopAndStartEngine(micSampleRate: rate, onlyIfGeneration: generation)
            }
        }

        let kept = lock.withLock { () -> Bool in
            guard engineGeneration == generation else { return false }
            self.engine = audioEngine
            self.playerNode = player
            self.configObserver = observer
            self.fullDuplexActive = true
            return true
        }
        if !kept {
            NotificationCenter.default.removeObserver(observer)
            input.removeTap(onBus: 0)
            player.stop()
            audioEngine.stop()
        }
    }

    /// Device-change rebuilds, one at a time.
    private static let rebuildQueue = DispatchQueue(label: "AvatarAudioPipeline.rebuild", qos: .userInitiated)

    private func handleMicBuffer(_ buffer: AVAudioPCMBuffer, hardwareRate: Double) {
        let (mutedNow, gate) = lock.withLock { (muted, inputGate) }
        let isMutedNow = mutedNow || (gate?() ?? false)
        if isMutedNow {
            lock.withLock {
                latestMicEnergy = 0
                consecutiveBargeFrames = 0
            }
            return
        }

        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channel = buffer.floatChannelData?[0] else { return }
        let raw = Array(UnsafeBufferPointer(start: channel, count: frameCount))
        let targetRate = lock.withLock { micCaptureSampleRate }
        let resampled = AvatarPCM.resample(raw, from: hardwareRate, to: targetRate)
        let rms = AvatarPCM.rms(resampled)
        let energy = min(1.0, max(0.0, (rms - 0.006) * 6.5))

        let playing = timeline.isPlaying(at: Self.now())
        var triggerBarge = false
        lock.withLock {
            latestMicEnergy = energy
            // Require stronger sustained energy while speaker is active so room bleed doesn't false-interrupt.
            let threshold: Float = playing ? 0.34 : 0.16
            if playing && energy >= threshold {
                consecutiveBargeFrames += 1
                if consecutiveBargeFrames == 4 {
                    triggerBarge = true
                }
            } else {
                consecutiveBargeFrames = 0
            }
        }

        if triggerBarge {
            onUserBargeIn?()
        }

        onMicFloatSamples?(resampled, targetRate)
        let pcm16 = AvatarPCM.float32ToInt16Data(resampled)
        onMicPCM16?(pcm16, energy)
    }

    static func now() -> Double {
        ProcessInfo.processInfo.systemUptime
    }

    private static func ensureMicrophonePermission() async throws {
        let permissions = Permissions()
        switch permissions.status(.microphone) {
        case .granted:
            return
        case .denied:
            throw SystemMicrophone.Problem.notAllowed
        case .notDetermined:
            let granted: Permissions.Status = await withCheckedContinuation { continuation in
                permissions.request(.microphone) { continuation.resume(returning: $0) }
            }
            if granted != .granted {
                throw SystemMicrophone.Problem.notAllowed
            }
        }
    }
}
