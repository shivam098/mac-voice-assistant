import AppKit
import Combine
import Foundation
import VoiceAssistantBoard
import VoiceAssistantCore
import VoiceAssistantMac

/// Single conversation message displayed in the Live Avatar transcript feed.
public struct AvatarTranscriptTurn: Equatable, Identifiable, Sendable {
    public enum Role: String, Equatable, Sendable {
        case user
        case assistant
    }

    public let id: UUID
    public var role: Role
    public var text: String
    public var isStreaming: Bool

    public init(id: UUID = UUID(), role: Role, text: String, isStreaming: Bool = false) {
        self.id = id
        self.role = role
        self.text = text
        self.isStreaming = isStreaming
    }
}

public struct IdleAssistantControls: AssistantControls {
    public var mode: InteractionMode = .paused
    public var hinglishDictation: Bool = false
    public var hinglishAccurate: Bool = false
    public init() {}
    public func toggleListening() {}
    public func setDictationLanguage(hinglish: Bool, accurate: Bool) {}
    public func forgetLearned() {}
}

/// Coordinates Live Human Avatar Mode: settings, Keychain keys, 60 fps visemes/gestures, Option C voice backends,
/// Mac/Board/CLI agent tools, optional neural portrait frame WebSocket, and floating companion window state.
@MainActor
public final class AvatarModel: ObservableObject {
    @Published public var settings: AvatarSettings
    @Published public private(set) var turnState: AvatarTurnState = .offline
    @Published public private(set) var statusBadge: String = "Offline · Ready"
    @Published public private(set) var errorBanner: String?
    @Published public private(set) var expression = AvatarExpressionFrame()
    @Published public private(set) var turns: [AvatarTranscriptTurn] = []
    @Published public private(set) var toolEvents: [AvatarToolEvent] = []
    @Published public private(set) var isMuted = false
    @Published public private(set) var isInstallingVibeVoice = false
    @Published public private(set) var vibeVoiceReadySummary: String = "Checking local runtime…"
    @Published public private(set) var liveNeuralFrame: NSImage?

    @Published public var openAIKeyDraft: String = ""
    @Published public var geminiKeyDraft: String = ""
    @Published public var composerText: String = ""

    public var onToggleFloatingCompanion: (@MainActor (Bool) -> Void)?
    /// The live session's status as it changes (nil once it ends), for the notch and the menu bar.
    public var onSessionStatus: (@MainActor (AvatarSessionStatus?) -> Void)? {
        didSet { publishSessionStatus(force: true) }
    }
    public var onOpenBoard: (@MainActor (BoardList?) -> Void)?

    private let paths: AppPaths
    private let secrets: AvatarSecretStore
    private let assistant: AssistantControls
    private let audio: AvatarAudioPipeline
    private let toolBridge: AvatarToolBridge
    public let sidecar: VibeVoiceSidecarSupervisor

    private var activeBackend: AvatarVoiceBackend?
    private var sessionGeneration: UInt64 = 0
    private var isStartingSession = false
    private var visemeAnalyzer = VisemeProsodyAnalyzer()
    /// Lines the reply's words up with its audio so the lips form the words being said.
    private(set) var lipSync = TextLipSync()
    private var motionSynth = HumanMotionSynthesizer()
    private var frameTimer: Timer?
    private let autoAnimateEnabled: Bool
    private var mainPageVisible = false
    private var neuralFrameSocket: URLSessionWebSocketTask?
    private var neuralFrameSession: URLSession?
    private var neuralFrameTask: Task<Void, Never>?
    private var pausedHostForAvatar = false
    private var installTask: Task<Void, Never>?
    /// Conversation mode is on (local voice): anything said is answered. Off: only "Hey Jarvis …".
    private var conversationActive = true
    private var replySource: String?
    private var publishedStatus: AvatarSessionStatus?
    private var publishedAt: TimeInterval = 0
    /// Live Avatar's replies (local brain for chat, Copilot CLI for tasks); nil: one-off `copilot -p` as before.
    private let replies: AvatarReplyService?
    private let backendFactory: (@MainActor (AvatarSettings, AvatarSecretStore, AppPaths, AvatarToolBridge, VibeVoiceSidecarSupervisor) -> AvatarVoiceBackend)?

    public init(
        paths: AppPaths,
        assistant: AssistantControls,
        desktop: JarvisDesktop? = nil,
        apps: [AppEntry] = [],
        board: Board? = nil,
        secrets: AvatarSecretStore = SystemAvatarSecretStore(),
        audio: AvatarAudioPipeline = AvatarAudioPipeline(),
        replies: AvatarReplyService? = nil,
        autoAnimate: Bool = true,
        backendFactory: (@MainActor (AvatarSettings, AvatarSecretStore, AppPaths, AvatarToolBridge, VibeVoiceSidecarSupervisor) -> AvatarVoiceBackend)? = nil
    ) {
        self.paths = paths
        self.assistant = assistant
        self.secrets = secrets
        self.audio = audio
        self.autoAnimateEnabled = autoAnimate
        self.backendFactory = backendFactory
        let loaded = AvatarSettings.load(from: paths.avatarSettingsFile)
        self.settings = loaded
        self.openAIKeyDraft = secrets.read(.openAIAPIKey) ?? ""
        self.geminiKeyDraft = secrets.read(.geminiAPIKey) ?? ""
        self.sidecar = VibeVoiceSidecarSupervisor(paths: paths)
        self.replies = replies
        self.toolBridge = AvatarToolBridge(
            desktop: desktop, apps: apps, board: board,
            cliRunner: replies.map { replies -> @Sendable (String) async throws -> String in
                { @Sendable prompt in try await replies.askCopilot(prompt).0 }
            })
        audio.inputSuspended = assistant.dictationGate()

        wireCallbacks()
        stepAnimation(at: 0)
        if autoAnimate {
            refreshVibeVoiceAvailability()
            syncAnimationLoopState()
        }
    }

    public var isSessionActive: Bool {
        activeBackend != nil && turnState != .offline
    }

    public var isAnimating: Bool {
        frameTimer != nil
    }

    public func updateDiscoveredApps(_ apps: [AppEntry]) {
        toolBridge.updateDiscoveredApps(apps)
    }

    public func setMainPageVisible(_ visible: Bool) {
        guard mainPageVisible != visible else { return }
        mainPageVisible = visible
        syncAnimationLoopState()
    }

    public var latestSubtitle: String {
        if let last = turns.last {
            let prefix = last.role == .user ? "You: " : ""
            return prefix + last.text
        }
        return isSessionActive
            ? "Speak naturally or ask Jarvis to open apps, manage your board, or run a CLI task."
            : "Start Live Session to talk face-to-face with Jarvis."
    }

    // MARK: Settings & Keys

    public func setEngineStyle(_ style: AvatarEngineStyle) {
        guard settings.engineStyle != style else { return }
        settings.engineStyle = style
        persistSettings()
        reconnectNeuralFrameStreamIfNeeded()
    }

    public func setVoiceProvider(_ provider: AvatarVoiceProviderKind) {
        guard settings.voiceProvider != provider else { return }
        let shouldRestart = activeBackend != nil || isStartingSession
        settings.voiceProvider = provider
        settings.save(to: paths.avatarSettingsFile)
        if shouldRestart {
            Task {
                await stopSession()
                await startSession()
            }
        } else {
            refreshVibeVoiceAvailability()
        }
    }

    public func persistSettings() {
        settings.save(to: paths.avatarSettingsFile)
        let snapshot = settings
        if let backend = activeBackend {
            Task {
                await backend.updateSettings(snapshot)
            }
        }
    }

    public func updatePhotorealSidecarURL() {
        persistSettings()
        reconnectNeuralFrameStreamIfNeeded()
    }

    public func saveAPIKeys() {
        secrets.write(openAIKeyDraft, for: .openAIAPIKey)
        secrets.write(geminiKeyDraft, for: .geminiAPIKey)
        errorBanner = nil
    }

    public func setFloatingCompanion(_ visible: Bool) {
        settings.floatingCompanionVisible = visible
        persistSettings()
        onToggleFloatingCompanion?(visible)
        syncAnimationLoopState()
    }

    public func chooseCustomPortrait() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.prompt = "Use Portrait"
        if panel.runModal() == .OK, let url = panel.url {
            settings.customPortraitPath = url.path
            settings.engineStyle = .photorealisticFace
            persistSettings()
        }
    }

    public func resetToBuiltInPortrait() {
        settings.customPortraitPath = nil
        persistSettings()
    }

    // MARK: Session Lifecycle

    public func toggleSession() {
        Task {
            if activeBackend != nil || isStartingSession {
                await stopSession()
            } else {
                await startSession()
            }
        }
    }

    public func startSession() async {
        guard activeBackend == nil, !isStartingSession else { return }
        isStartingSession = true
        defer {
            isStartingSession = false
            publishSessionStatus(force: true)
        }

        sessionGeneration &+= 1
        let gen = sessionGeneration
        saveAPIKeys()
        settings.save(to: paths.avatarSettingsFile)
        errorBanner = nil
        turnState = .connecting
        statusBadge = "Starting…"
        conversationActive = true
        replySource = nil
        syncAnimationLoopState()
        publishSessionStatus(force: true)

        // Suspend background wake-word mic serialized on AssistantHost's queue so the two engines never contend.
        pausedHostForAvatar = true
        await assistant.suspendForAvatar()
        guard sessionGeneration == gen else {
            await restoreHostListeningIfNeeded()
            return
        }

        let backend = makeBackend()
        activeBackend = backend
        backend.onEvent = { [weak self, weak backend] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self,
                          let backend,
                          self.sessionGeneration == gen,
                          self.activeBackend === backend
                    else { return }
                    self.handleProviderEvent(event)
                }
            }
        }

        do {
            try await audio.start(micSampleRate: backend.requiredMicSampleRate)
            guard sessionGeneration == gen else {
                audio.stop()
                await backend.disconnect()
                if activeBackend === backend { activeBackend = nil }
                await restoreHostListeningIfNeeded()
                return
            }
            try await backend.connect()
            guard sessionGeneration == gen else {
                audio.stop()
                await backend.disconnect()
                if activeBackend === backend { activeBackend = nil }
                await restoreHostListeningIfNeeded()
                return
            }
            reconnectNeuralFrameStreamIfNeeded()
            syncAnimationLoopState()
        } catch {
            guard sessionGeneration == gen else { return }
            audio.stop()
            await backend.disconnect()
            if activeBackend === backend {
                activeBackend = nil
            }
            await restoreHostListeningIfNeeded()
            turnState = .error
            if let micErr = error as? SystemMicrophone.Problem, micErr == .notAllowed {
                errorBanner = "Microphone access is turned off. Allow Voice Assistant in System Settings › Privacy & Security › Microphone."
            } else {
                errorBanner = error.localizedDescription
            }
            statusBadge = "Connection failed"
            syncAnimationLoopState()
        }
    }

    public func stopSession() async {
        sessionGeneration &+= 1
        let backend = activeBackend
        activeBackend = nil
        audio.stop()
        stopNeuralFrameStream()
        if let backend {
            await backend.disconnect()
        }
        visemeAnalyzer.reset()
        lipSync.clear()
        turnState = .offline
        statusBadge = "Offline · Ready"
        publishSessionStatus(force: true)
        await restoreHostListeningIfNeeded()
        syncAnimationLoopState()
    }

    public func toggleMute() {
        isMuted.toggle()
        audio.isMuted = isMuted
    }

    public func interruptSpeaking() {
        audio.interruptPlayback()
        visemeAnalyzer.reset()
        lipSync.clear()
        if turnState == .speaking {
            turnState = isSessionActive ? .idle : .offline
        }
        if let backend = activeBackend {
            Task { await backend.interruptAssistant() }
        }
    }

    public func sendComposerMessage() {
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        composerText = ""
        Task {
            if !isSessionActive {
                await startSession()
            }
            await activeBackend?.sendUserText(trimmed)
        }
    }

    /// Plays a deterministic synthetic voice cadence preview so users (and UI tests) can see lip-sync & hand gestures
    /// immediately even without starting the microphone.
    public func playDemoGreeting() {
        let sampleRate = 24_000.0
        let duration = 2.1
        let total = Int(sampleRate * duration)
        var samples = [Float](repeating: 0, count: total)
        for i in 0..<total {
            let t = Double(i) / sampleRate
            // Syllable envelope ("Hey there! I'm Jarvis, ready to help on your Mac.")
            let syllable = max(0.0, sin(t * 14.5)) * (0.55 + 0.45 * sin(t * 4.2))
            let f1 = sin(2.0 * .pi * (190.0 + 35.0 * sin(t * 3.0)) * t)
            let f2 = 0.48 * sin(2.0 * .pi * (620.0 + 420.0 * sin(t * 7.5)) * t)
            let f3 = 0.22 * sin(2.0 * .pi * 2150.0 * t)
            samples[i] = Float((f1 + f2 + f3) * 0.22 * syllable)
        }
        turns.append(
            AvatarTranscriptTurn(
                role: .assistant,
                text: "Hey there — I'm Jarvis. Switch between 3D Human and Photorealistic Face anytime!"))
        trimTurns()
        audio.ensureOutputPlaybackOnly()
        turnState = .speaking
        syncAnimationLoopState()
        lipSync.clear()
        lipSync.completeText("Hey there! I'm Jarvis, ready to help on your Mac.")
        if let scheduled = audio.enqueueFloatSamples(samples, sampleRate: sampleRate) {
            lipSync.appendAudio(scheduled)
        }
        lipSync.finishGeneration()
    }

    func applyExpressionForPreview(_ frame: AvatarExpressionFrame, turnState: AvatarTurnState = .speaking) {
        self.expression = frame
        self.turnState = turnState
    }

    public func installOrWarmVibeVoice() {
        guard !isInstallingVibeVoice else { return }
        isInstallingVibeVoice = true
        vibeVoiceReadySummary = "Preparing VibeVoice-Realtime-0.5B…"
        installTask = Task.detached(priority: .utility) { [sidecar] in
            if sidecar.discoverPythonWithVibeVoice() != nil {
                let st = await sidecar.ensureStarted()
                await MainActor.run { [weak self] in
                    self?.isInstallingVibeVoice = false
                    self?.applySidecarStatus(st)
                }
            } else {
                do {
                    try await sidecar.installManagedRuntime()
                    let st = sidecar.status
                    await MainActor.run { [weak self] in
                        self?.isInstallingVibeVoice = false
                        self?.applySidecarStatus(st)
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        self?.isInstallingVibeVoice = false
                        self?.errorBanner = error.localizedDescription
                    }
                }
            }
        }
    }

    public func shutdown() async {
        frameTimer?.invalidate()
        frameTimer = nil
        installTask?.cancel()
        installTask = nil
        // Quitting: wake-word listening isn't started again just before the host shuts down.
        pausedHostForAvatar = false
        await stopSession()
        sidecar.stop()
        replies?.close()
    }

    // MARK: Internal Wiring

    private func makeBackend() -> AvatarVoiceBackend {
        if let backendFactory {
            return backendFactory(settings, secrets, paths, toolBridge, sidecar)
        }
        switch settings.voiceProvider {
        case .openAIRealtime:
            return OpenAIRealtimeBackend(
                settings: settings,
                apiKey: secrets.read(.openAIAPIKey) ?? "",
                toolBridge: toolBridge)
        case .geminiLive:
            return GeminiLiveBackend(
                settings: settings,
                apiKey: secrets.read(.geminiAPIKey) ?? "",
                toolBridge: toolBridge)
        case .localVibeVoice:
            let local = LocalVibeVoiceBackend(
                settings: settings,
                paths: paths,
                toolBridge: toolBridge,
                sidecar: sidecar,
                replies: replies,
                runCommand: { [assistant] request, plan in await assistant.runAvatarRequest(request, plan: plan) },
                jarvisAwaitsAnswer: { [assistant] in assistant.avatarAwaitingAnswer() },
                fastMode: assistant.fastMode)
            let audioRef = audio
            local.isSpeakerActive = { [weak audioRef] in
                audioRef?.isSpeakerOrTailActive ?? false
            }
            return local
        }
    }

    private func wireCallbacks() {
        audio.onMicPCM16 = { [weak self] pcm16, _ in
            guard let self else { return }
            // Hop only lightweight pointer read; backend send is thread-safe.
            Task { @MainActor [weak self] in
                guard let self, let backend = self.activeBackend else { return }
                let floats = AvatarPCM.int16DataToFloat32(pcm16)
                backend.sendMicPCM16(pcm16, floatSamples: floats, sampleRate: backend.requiredMicSampleRate)
            }
        }

        audio.onUserBargeIn = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.interruptSpeaking()
                }
            }
        }

        audio.onPlaybackFinished = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !self.audio.isCurrentlyPlaying {
                        self.activeBackend?.playbackFinished()
                    }
                    if self.turnState == .speaking && !self.audio.isCurrentlyPlaying {
                        self.turnState = self.isSessionActive ? .idle : .offline
                        self.syncAnimationLoopState()
                    }
                }
            }
        }

        toolBridge.onToolEvent = { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.recordToolEvent(event)
                }
            }
        }

        toolBridge.onShowBoard = { [weak self] list in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.onOpenBoard?(list)
                }
            }
        }

        sidecar.onStatusChanged = { [weak self] st in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.applySidecarStatus(st)
                }
            }
        }
    }

    func handleProviderEvent(_ event: AvatarProviderEvent) {
        switch event {
        case .stateChanged(let next):
            if next != .speaking {
                lipSync.finishGeneration()
            }
            if next == .idle && audio.isCurrentlyPlaying {
                turnState = .speaking
            } else {
                turnState = next
            }
        case .statusBadge(let label):
            statusBadge = label
        case .userTranscript(let text):
            if let lastIndex = turns.indices.last,
               turns[lastIndex].role == .user,
               turns[lastIndex].isStreaming
            {
                turns[lastIndex].text = text
                turns[lastIndex].isStreaming = false
            } else {
                turns.append(AvatarTranscriptTurn(role: .user, text: text, isStreaming: false))
                trimTurns()
            }
        case .userTranscriptDelta(let delta):
            if let lastIndex = turns.indices.last,
               turns[lastIndex].role == .user,
               turns[lastIndex].isStreaming
            {
                turns[lastIndex].text += delta
            } else {
                turns.append(AvatarTranscriptTurn(role: .user, text: delta, isStreaming: true))
                trimTurns()
            }
        case .userTranscriptCompleted:
            if let lastIndex = turns.indices.last,
               turns[lastIndex].role == .user,
               turns[lastIndex].isStreaming
            {
                turns[lastIndex].isStreaming = false
            }
        case .assistantTranscriptDelta(let delta):
            lipSync.appendText(delta)
            if let lastIndex = turns.indices.last,
               turns[lastIndex].role == .assistant,
               turns[lastIndex].isStreaming
            {
                turns[lastIndex].text += delta
            } else {
                turns.append(AvatarTranscriptTurn(role: .assistant, text: delta, isStreaming: true))
                trimTurns()
            }
        case .assistantTranscriptCompleted(let full):
            lipSync.completeText(full)
            if let lastIndex = turns.indices.last,
               turns[lastIndex].role == .assistant,
               turns[lastIndex].isStreaming
            {
                turns[lastIndex].text = full
                turns[lastIndex].isStreaming = false
            } else {
                turns.append(AvatarTranscriptTurn(role: .assistant, text: full, isStreaming: false))
                trimTurns()
            }
        case .audioPCM16(let pcm, let rate):
            turnState = .speaking
            if let scheduled = audio.enqueuePCM16(pcm, sampleRate: rate) {
                lipSync.appendAudio(scheduled)
            }
        case .audioFloat32(let floats, let rate):
            turnState = .speaking
            if let scheduled = audio.enqueueFloatSamples(floats, sampleRate: rate) {
                lipSync.appendAudio(scheduled)
            }
        case .clearAudioPlayback:
            audio.interruptPlayback()
            visemeAnalyzer.reset()
            lipSync.clear()
        case .error(let msg):
            errorBanner = msg
        case .conversation(let active):
            conversationActive = active
        case .replySource(let source):
            replySource = source
        }

        publishSessionStatus()
    }

    /// What the live session is doing, or nil without one.
    public var sessionStatus: AvatarSessionStatus? {
        guard activeBackend != nil || isStartingSession else { return nil }
        return Self.sessionStatus(
            starting: isStartingSession, turnState: turnState, playing: audio.isCurrentlyPlaying,
            conversationActive: conversationActive, turns: turns,
            runningAction: toolEvents.first { $0.status == .running }?.summary, source: replySource,
            error: errorBanner, micLevel: isMuted ? 0 : Double(expression.micEnergy),
            voiceLevel: Double(expression.voiceEnergy))
    }

    /// A running session's status from what the model knows: speaking while audio plays, then the turn's state;
    /// listening (or waiting for "Hey Jarvis" once conversation mode has ended) otherwise.
    static func sessionStatus(
        starting: Bool, turnState: AvatarTurnState, playing: Bool, conversationActive: Bool,
        turns: [AvatarTranscriptTurn], runningAction: String?, source: String?, error: String?, micLevel: Double,
        voiceLevel: Double
    ) -> AvatarSessionStatus {
        func shortened(_ text: String?) -> String? {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text.count > 110 ? String(text.prefix(110)) + "…" : text
        }

        let lastUser = turns.last { $0.role == .user }?.text
        let lastReply = turns.last.flatMap { $0.role == .assistant ? $0.text : nil }
        if starting || turnState == .connecting {
            return AvatarSessionStatus(phase: .starting)
        }

        if turnState == .speaking || playing {
            return AvatarSessionStatus(phase: .speaking, detail: shortened(lastReply), level: voiceLevel)
        }

        switch turnState {
        case .thinking:
            return AvatarSessionStatus(phase: .thinking, detail: shortened(lastUser), source: source)
        case .acting:
            return AvatarSessionStatus(phase: .acting, detail: shortened(runningAction ?? lastUser))
        default:
            return AvatarSessionStatus(
                phase: conversationActive ? .listening : .waitingForWake,
                detail: turnState == .error ? shortened(error) : nil, level: micLevel)
        }
    }

    /// Tells `onSessionStatus` what changed; a level alone at most 15 times a second.
    private func publishSessionStatus(force: Bool = false) {
        guard let onSessionStatus else { return }
        let status = sessionStatus?.rounded()
        guard force || status != publishedStatus else { return }
        let now = AvatarAudioPipeline.now()
        if !force, let status, let published = publishedStatus, status.phase == published.phase,
           status.detail == published.detail, status.source == published.source, now - publishedAt < 1.0 / 15 {
            return
        }

        publishedStatus = status
        publishedAt = now
        onSessionStatus(status)
    }

    private func recordToolEvent(_ event: AvatarToolEvent) {
        defer { publishSessionStatus() }
        if let idx = toolEvents.firstIndex(where: { $0.id == event.id }) {
            toolEvents[idx] = event
        } else {
            toolEvents.insert(event, at: 0)
            if toolEvents.count > 20 {
                toolEvents.removeLast(toolEvents.count - 20)
            }
        }
    }

    private func trimTurns() {
        if turns.count > 24 {
            turns.removeFirst(turns.count - 24)
        }
    }

    private func refreshVibeVoiceAvailability() {
        let currentStatus = sidecar.status
        switch currentStatus {
        case .ready(_, let device):
            vibeVoiceReadySummary = "VibeVoice-Realtime-0.5B running on \(device) · 24 kHz streaming"
            return
        case .starting:
            vibeVoiceReadySummary = "Loading VibeVoice-Realtime-0.5B onto Apple Silicon MPS…"
            return
        case .installing(let msg):
            vibeVoiceReadySummary = msg
            return
        case .fallbackSystemVoice(let note):
            vibeVoiceReadySummary = note
            return
        case .stopped:
            break
        }

        let sidecarRef = sidecar
        Task.detached(priority: .utility) { [weak self] in
            let available = sidecarRef.discoverPythonWithVibeVoice() != nil
            await MainActor.run { [weak self] in
                guard let self, case .stopped = self.sidecar.status else { return }
                if available {
                    self.vibeVoiceReadySummary = "VibeVoice-Realtime-0.5B detected locally (Apple Silicon MPS ready)"
                } else {
                    self.vibeVoiceReadySummary =
                        "VibeVoice-0.5B not installed yet (macOS Neural Voice active; 1-click install available)"
                }
            }
        }
    }

    private func applySidecarStatus(_ st: VibeVoiceSidecarSupervisor.Status) {
        switch st {
        case .stopped:
            refreshVibeVoiceAvailability()
        case .installing(let msg):
            vibeVoiceReadySummary = msg
        case .starting:
            vibeVoiceReadySummary = "Loading VibeVoice-Realtime-0.5B onto Apple Silicon MPS…"
        case .ready(_, let device):
            vibeVoiceReadySummary = "VibeVoice-Realtime-0.5B running on \(device) · 24 kHz streaming"
            if settings.voiceProvider == .localVibeVoice && isSessionActive {
                statusBadge = "Local · VibeVoice-0.5B (\(device))"
            }
        case .fallbackSystemVoice(let note):
            vibeVoiceReadySummary = note
        }
    }

    private func restoreHostListeningIfNeeded() async {
        guard pausedHostForAvatar else { return }
        pausedHostForAvatar = false
        await assistant.resumeAfterAvatar()
    }

    // MARK: 60 Hz Expression & Optional Neural Frame Stream

    private func syncAnimationLoopState() {
        guard autoAnimateEnabled else { return }
        let shouldRun =
            mainPageVisible
            || settings.floatingCompanionVisible
            || activeBackend != nil
            || isStartingSession
            || turnState == .speaking
            || audio.isCurrentlyPlaying
        if shouldRun {
            if frameTimer == nil {
                startAnimationLoop()
            }
        } else if let timer = frameTimer {
            timer.invalidate()
            frameTimer = nil
        }
    }

    private func startAnimationLoop() {
        guard frameTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stepAnimation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    /// Deterministic step hook (also callable directly by unit tests).
    public func stepAnimation(at explicitTime: Double? = nil) {
        let now = explicitTime ?? AvatarAudioPipeline.now()
        let slice = audio.currentVisemeSlice()
        var viseme = visemeAnalyzer.analyze(samples: slice[...], sampleRate: 24_000)
        let words = lipSync.sample(at: now)
        if let words {
            viseme = VisemeArticulation.blend(words, with: viseme)
        }
        if turnState == .speaking && slice.isEmpty && !audio.isCurrentlyPlaying {
            turnState = isSessionActive ? .idle : .offline
            syncAnimationLoopState()
        }
        let effectiveState: AvatarTurnState = audio.isCurrentlyPlaying ? .speaking : turnState
        var frame = motionSynth.step(
            time: now,
            turnState: effectiveState,
            viseme: viseme,
            micEnergy: audio.currentMicEnergy)
        if let words, effectiveState == .speaking {
            frame.visemes = words.top(4)
            frame.visemeConfidence = words.confidence
        }
        expression = frame
        publishSessionStatus()
    }

    /// The neural portrait stream runs only during a live session (`startSession` opens it once connected).
    private func reconnectNeuralFrameStreamIfNeeded() {
        stopNeuralFrameStream()
        let raw = settings.photorealSidecarURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard activeBackend != nil,
              settings.engineStyle == .photorealisticFace,
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss"
        else {
            return
        }

        let urlSession = URLSession(configuration: .ephemeral)
        let ws = urlSession.webSocketTask(with: url)
        neuralFrameSession = urlSession
        neuralFrameSocket = ws
        ws.resume()
        neuralFrameTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                guard let message = try? await ws.receive() else { break }
                let imageData: Data?
                switch message {
                case .data(let d):
                    imageData = d
                case .string(let s):
                    imageData = Data(base64Encoded: s)
                @unknown default:
                    imageData = nil
                }
                if let imageData, let decoded = NSImage(data: imageData) {
                    await MainActor.run { [weak self] in
                        self?.liveNeuralFrame = decoded
                    }
                }
            }
            await MainActor.run { [weak self] in
                self?.liveNeuralFrame = nil
            }
        }
    }

    private func stopNeuralFrameStream() {
        neuralFrameTask?.cancel()
        neuralFrameTask = nil
        neuralFrameSocket?.cancel(with: .normalClosure, reason: nil)
        neuralFrameSocket = nil
        neuralFrameSession?.invalidateAndCancel()
        neuralFrameSession = nil
        liveNeuralFrame = nil
    }
}
