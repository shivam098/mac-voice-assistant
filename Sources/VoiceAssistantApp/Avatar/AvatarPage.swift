import AppKit
import SwiftUI
import VoiceAssistantCore

/// Shared live avatar stage used both in the main `Live avatar` page and in the floating desktop companion panel.
public struct AvatarStageCard: View {
    @ObservedObject public var model: AvatarModel
    public var compact: Bool

    public init(model: AvatarModel, compact: Bool = false) {
        self.model = model
        self.compact = compact
    }

    public var body: some View {
        ZStack {
            stageBackground
            avatarRenderer
            stageOverlays
        }
        .clipShape(RoundedRectangle(cornerRadius: compact ? 16 : 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 16 : 14, style: .continuous)
                .strokeBorder(Color(Theme.border), lineWidth: 1))
    }

    private var stageBackground: some View {
        LinearGradient(
            colors: [
                Color(Colour(0x161926)),
                Color(Colour(0x0E1019)),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing)
    }

    @ViewBuilder
    private var avatarRenderer: some View {
        switch model.settings.engineStyle {
        case .human3D:
            Human3DAvatarView(
                expression: model.expression,
                turnState: model.turnState,
                compact: compact,
                isAnimating: model.isAnimating)
        case .photorealisticFace:
            PhotorealisticFaceView(
                expression: model.expression,
                turnState: model.turnState,
                customPortraitPath: model.settings.customPortraitPath,
                liveNeuralFrame: model.liveNeuralFrame,
                compact: compact)
        }
    }

    private var stageOverlays: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                AvatarStatePill(turnState: model.turnState, badge: model.statusBadge, compact: compact)
                Spacer(minLength: 8)
                if !compact {
                    engineQuickToggle
                }
            }
            .padding(compact ? 10 : 14)

            Spacer(minLength: 0)

            AvatarSubtitleBar(text: model.latestSubtitle, compact: compact)
                .padding(compact ? 10 : 14)
        }
    }

    private var engineQuickToggle: some View {
        HStack(spacing: 4) {
            ForEach(AvatarEngineStyle.allCases, id: \.self) { style in
                let active = model.settings.engineStyle == style
                Button {
                    model.setEngineStyle(style)
                } label: {
                    Text(verbatim: style == .human3D ? "3D Human" : "Photoreal Face")
                        .font(.system(size: 11, weight: active ? .semibold : .regular))
                        .foregroundStyle(active ? Color.white : Color.white.opacity(0.75))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Capsule().fill(active ? Color(Theme.accent) : Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.black.opacity(0.38)))
    }
}

struct AvatarStatePill: View {
    let turnState: AvatarTurnState
    let badge: String
    let compact: Bool

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            Text(verbatim: compact ? turnLabel : "\(turnLabel) · \(badge)")
                .font(.system(size: compact ? 11 : 12, weight: .medium))
                .foregroundStyle(Color.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.black.opacity(0.46)))
    }

    private var turnLabel: String {
        switch turnState {
        case .offline: return "Standby"
        case .connecting: return "Connecting"
        case .idle: return "Live"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .speaking: return "Speaking"
        case .acting: return "Running tool"
        case .error: return "Check setup"
        }
    }

    private var dotColor: Color {
        switch turnState {
        case .listening: return Color(Colour(0x34C759))
        case .speaking: return Color(Colour(0x7B6EF6))
        case .thinking, .acting, .connecting: return Color(Colour(0xF5A623))
        case .idle: return Color(Colour(0x4C8DF6))
        case .error: return Color(Colour(0xEA4335))
        case .offline: return Color(Colour(0x9AA0A6))
        }
    }
}

struct AvatarSubtitleBar: View {
    let text: String
    let compact: Bool

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: compact ? 11.5 : 13, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.95))
            .lineLimit(compact ? 2 : 3)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, compact ? 7 : 9)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(0.54)))
    }
}

/// The main window's `Live avatar` page: real-time 3D Human w/ Gestures + Photorealistic Face stage, Option C voice
/// architecture selector (Local VibeVoice-Realtime-0.5B + OpenAI Realtime + Gemini Live), transcript & text composer,
/// and Mac / Idea Board / Copilot CLI tool execution feed.
struct AvatarPage: View {
    @ObservedObject var model: AvatarModel

    var body: some View {
        ScrollView {
            AvatarPageContent(model: model)
                .padding(24)
                .frame(maxWidth: 980, alignment: .leading)
        }
    }
}

struct AvatarPageContent: View {
    @ObservedObject var model: AvatarModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
            if let err = model.errorBanner {
                errorCard(err)
            }
            mainStageAndChatRow
            architectureConfigCard
            if !model.toolEvents.isEmpty {
                toolEventsCard
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Live avatar")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Color(Theme.text))
                Theme.label(
                    "Talk face-to-face with natural lip-sync, eye contact, head nods and hand gestures — locally or via cloud speech-to-speech.",
                    size: 13,
                    colour: Theme.muted)
            }
            Spacer(minLength: 12)
            Button {
                model.setFloatingCompanion(!model.settings.floatingCompanionVisible)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.settings.floatingCompanionVisible ? "pip.exit" : "pip.enter")
                    Text(verbatim: model.settings.floatingCompanionVisible ? "Dock companion" : "Pop out companion")
                }
            }
            .buttonStyle(ThemeButtonStyle.standard)
        }
        .padding(.bottom, 16)
    }

    private func errorCard(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(Theme.danger))
            Theme.label(message, size: 13, colour: Theme.danger)
            Spacer(minLength: 8)
        }
        .themeCard(Colour(0xFDECEA), padding: 12)
    }

    private var mainStageAndChatRow: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                AvatarStageCard(model: model, compact: false)
                    .frame(height: 390)
                sessionControlsBar
            }
            .frame(maxWidth: .infinity)

            transcriptAndComposerCard
                .frame(width: 340)
        }
        .padding(.bottom, 12)
    }

    private var sessionControlsBar: some View {
        HStack(spacing: 8) {
            if model.isSessionActive {
                Button {
                    model.toggleSession()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "phone.down.fill")
                        Text(verbatim: "End live session")
                    }
                }
                .buttonStyle(
                    ThemeButtonStyle(
                        normal: Theme.danger, hover: Colour(0xA92315), pressed: Colour(0x8E1C10),
                        foreground: .white, border: Theme.danger))
            } else {
                Button {
                    model.toggleSession()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform.and.mic")
                        Text(verbatim: "Start live session")
                    }
                }
                .buttonStyle(ThemeButtonStyle.primary)
            }

            Button {
                model.toggleMute()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: model.isMuted ? "mic.slash.fill" : "mic.fill")
                    Text(verbatim: model.isMuted ? "Unmute" : "Mute")
                }
            }
            .buttonStyle(ThemeButtonStyle.standard)
            .disabled(!model.isSessionActive)

            Button {
                model.interruptSpeaking()
            } label: {
                Text(verbatim: "Interrupt")
            }
            .buttonStyle(ThemeButtonStyle.standard)
            .disabled(model.turnState != .speaking)

            Spacer(minLength: 4)

            Button {
                model.playDemoGreeting()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "play.fill")
                    Text(verbatim: "Preview gesture")
                }
            }
            .buttonStyle(ThemeButtonStyle.standard)
        }
    }

    private var transcriptAndComposerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "Conversation")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(Theme.text))

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if model.turns.isEmpty {
                        Theme.label(
                            "Try saying:\n• “Hey Jarvis, what’s a clean Swift concurrency pattern?”\n• “Add ‘ship avatar mode’ to my to-do list”\n• “Open Safari” or “Ask Copilot CLI to summarize git status”",
                            size: 12.5,
                            colour: Theme.muted)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(model.turns) { turn in
                            AvatarTurnBubble(turn: turn)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 318)

            HStack(spacing: 6) {
                TextField("Ask or command Jarvis…", text: $model.composerText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
                    .onSubmit {
                        model.sendComposerMessage()
                    }
                Button("Send") {
                    model.sendComposerMessage()
                }
                .buttonStyle(ThemeButtonStyle.primary)
            }
        }
        .padding(15)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.card)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(Theme.border), lineWidth: 1))
    }

    private var architectureConfigCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: "Human avatar & Option C hybrid voice engine")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(Theme.text))

            HStack(alignment: .top, spacing: 18) {
                voiceProviderColumn
                Divider()
                faceAndToolsColumn
            }
        }
        .themeCard()
    }

    private var voiceProviderColumn: some View {
        let providers: [AvatarVoiceProviderKind] = AvatarVoiceProviderKind.allCases
        return VStack(alignment: .leading, spacing: 10) {
            Theme.label("Voice architecture (Option C: Local + Cloud S2S)", size: 12, colour: Theme.muted)

            ForEach(providers, id: \.self) { (provider: AvatarVoiceProviderKind) in
                let selected = model.settings.voiceProvider == provider
                Button {
                    model.setVoiceProvider(provider)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(Color(selected ? Theme.accent : Theme.muted))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: provider.title)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color(Theme.text))
                            Text(verbatim: provider.subtitle)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(Theme.muted))
                        }
                    }
                }
                .buttonStyle(.plain)
            }

            providerSpecificSetup
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var providerSpecificSetup: some View {
        switch model.settings.voiceProvider {
        case .localVibeVoice:
            VStack(alignment: .leading, spacing: 8) {
                Theme.label(model.vibeVoiceReadySummary, size: 12, colour: Theme.muted)
                HStack(spacing: 8) {
                    Text(verbatim: "Voice preset:")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.muted))
                    Picker("", selection: $model.settings.vibeVoicePreset) {
                        Text("Carter (Warm Male)").tag("en-Carter_man")
                        Text("Davis (Expressive Male)").tag("en-Davis_man")
                        Text("Emma (Natural Female)").tag("en-Emma_woman")
                        Text("Grace (Bright Female)").tag("en-Grace_woman")
                    }
                    .labelsHidden()
                    .frame(width: 190)
                    .onChange(of: model.settings.vibeVoicePreset) { _ in model.persistSettings() }

                    Button(model.isInstallingVibeVoice ? "Preparing…" : "Warm MPS Engine") {
                        model.installOrWarmVibeVoice()
                    }
                    .buttonStyle(ThemeButtonStyle.standard)
                    .disabled(model.isInstallingVibeVoice)
                }
            }

        case .openAIRealtime:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    SecureField("OpenAI API key (sk-…) or OPENAI_API_KEY env", text: $model.openAIKeyDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                    Button("Save key") { model.saveAPIKeys() }
                        .buttonStyle(ThemeButtonStyle.standard)
                }
                HStack(spacing: 8) {
                    Text(verbatim: "Voice:")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.muted))
                    Picker("", selection: $model.settings.openAIVoice) {
                        ForEach(AvatarSettings.openAIVoices, id: \.self) { voice in
                            Text(voice.capitalized).tag(voice)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 140)
                    .onChange(of: model.settings.openAIVoice) { _ in model.persistSettings() }
                }
            }

        case .geminiLive:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    SecureField("Gemini API key (AIza…) or GEMINI_API_KEY env", text: $model.geminiKeyDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                    Button("Save key") { model.saveAPIKeys() }
                        .buttonStyle(ThemeButtonStyle.standard)
                }
                HStack(spacing: 8) {
                    Text(verbatim: "Voice:")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.muted))
                    Picker("", selection: $model.settings.geminiVoice) {
                        ForEach(AvatarSettings.geminiVoices, id: \.self) { voice in
                            Text(voice).tag(voice)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 140)
                    .onChange(of: model.settings.geminiVoice) { _ in model.persistSettings() }
                }
            }
        }
    }

    private var faceAndToolsColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            Theme.label("Face renderer & agent capabilities", size: 12, colour: Theme.muted)

            HStack(spacing: 8) {
                Button("Choose portrait photo…") {
                    model.chooseCustomPortrait()
                }
                .buttonStyle(ThemeButtonStyle.standard)

                if model.settings.customPortraitPath != nil {
                    Button("Use studio face") {
                        model.resetToBuiltInPortrait()
                    }
                    .buttonStyle(ThemeButtonStyle.standard)
                }
            }

            Toggle("Enable Mac actions & Idea Board tools", isOn: $model.settings.enableMacTools)
                .font(.system(size: 13))
                .onChange(of: model.settings.enableMacTools) { _ in model.persistSettings() }

            Toggle("Enable Copilot CLI coding & terminal tasks", isOn: $model.settings.enableCLIAgentTools)
                .font(.system(size: 13))
                .onChange(of: model.settings.enableCLIAgentTools) { _ in model.persistSettings() }

            VStack(alignment: .leading, spacing: 4) {
                Theme.label("Optional neural portrait WebSocket (LiteAvatar / LivePortrait):", size: 11.5, colour: Theme.muted)
                TextField("ws://127.0.0.1:8765/frames (optional)", text: $model.settings.photorealSidecarURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit { model.updatePhotorealSidecarURL() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var toolEventsCard: some View {
        let recentEvents = Array(model.toolEvents.prefix(5))
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "Recent agent & Mac actions")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(Theme.text))

            ForEach(recentEvents) { (event: AvatarToolEvent) in
                HStack(spacing: 8) {
                    Image(systemName: toolSymbol(event.status))
                        .foregroundStyle(toolColor(event.status))
                    Text(verbatim: event.summary)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(Theme.text))
                    Theme.label(event.detail, size: 12.5, colour: Theme.muted, wrap: false)
                    Spacer(minLength: 0)
                }
            }
        }
        .themeCard()
    }

    private func toolSymbol(_ status: AvatarToolEvent.Status) -> String {
        switch status {
        case .running: return "bolt.horizontal.circle.fill"
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        }
    }

    private func toolColor(_ status: AvatarToolEvent.Status) -> Color {
        switch status {
        case .running: return Color(Colour(0xF5A623))
        case .succeeded: return Color(Colour(0x34C759))
        case .failed: return Color(Theme.danger)
        }
    }
}

private struct AvatarTurnBubble: View {
    let turn: AvatarTranscriptTurn

    var body: some View {
        let isUser = turn.role == .user
        let bg = isUser ? Theme.accentSoft : Colour(0xF5F5F7)
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: isUser ? "You" : "Jarvis")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(isUser ? Theme.accent : Theme.muted))
            Text(verbatim: turn.text)
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.text))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(bg)))
    }
}
