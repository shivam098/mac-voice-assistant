import Foundation
import Security

/// Visual renderer for Jarvis's live human avatar mode.
public enum AvatarEngineStyle: String, CaseIterable, Codable, Sendable {
    case human3D
    case photorealisticFace

    public var title: String {
        switch self {
        case .human3D:
            return "3D Human + Gestures"
        case .photorealisticFace:
            return "Photorealistic Face"
        }
    }

    public var subtitle: String {
        switch self {
        case .human3D:
            return "60 fps 3D character with facial blendshapes, eye gaze, nods & two-hand speech gestures"
        case .photorealisticFace:
            return "Emma: a photoreal portrait lip-synced from a LivePortrait viseme atlas, with blinks & head motion (or your own photo)"
        }
    }
}

/// Option C Hybrid Voice Architecture: local VibeVoice-Realtime-0.5B or cloud speech-to-speech.
public enum AvatarVoiceProviderKind: String, CaseIterable, Codable, Sendable {
    case localVibeVoice
    case openAIRealtime
    case geminiLive

    public var title: String {
        switch self {
        case .localVibeVoice:
            return "Local · VibeVoice-Realtime-0.5B"
        case .openAIRealtime:
            return "Cloud · OpenAI Realtime"
        case .geminiLive:
            return "Cloud · Gemini Live"
        }
    }

    public var badge: String {
        switch self {
        case .localVibeVoice:
            return "LOCAL MPS"
        case .openAIRealtime:
            return "OPENAI S2S"
        case .geminiLive:
            return "GEMINI S2S"
        }
    }

    public var subtitle: String {
        switch self {
        case .localVibeVoice:
            return "Private on-device Whisper + Brain/CLI + Microsoft VibeVoice-0.5B (24 kHz MPS)"
        case .openAIRealtime:
            return "Full-duplex native speech-to-speech WebSocket (gpt-realtime) with barge-in & tools"
        case .geminiLive:
            return "Full-duplex native audio BidiGenerateContent WebSocket with barge-in & tools"
        }
    }
}

/// High-level conversational turn state driving avatar posture, gaze, nods, and gestures.
public enum AvatarTurnState: String, Equatable, Sendable {
    case offline
    case connecting
    case idle
    case listening
    case thinking
    case speaking
    case acting
    case error
}

/// Persistent settings for Live Human Avatar Mode (`~/Library/Application Support/VoiceAssistant/avatar.json`).
public struct AvatarSettings: Codable, Equatable, Sendable {
    public var engineStyle: AvatarEngineStyle
    public var voiceProvider: AvatarVoiceProviderKind
    public var openAIModel: String
    public var openAIVoice: String
    public var geminiModel: String
    public var geminiVoice: String
    public var vibeVoicePreset: String
    public var personaInstructions: String
    public var enableMacTools: Bool
    public var enableCLIAgentTools: Bool
    public var floatingCompanionVisible: Bool
    public var customPortraitPath: String?
    public var photorealSidecarURL: String

    public static let defaultInstructions =
        "You are Jarvis, a warm, perceptive, human-like voice assistant on macOS. "
        + "Speak naturally and concisely in 1 to 3 conversational sentences unless asked for detail. "
        + "Use your Mac, Idea Board, and CLI tools proactively whenever the user asks you to open apps, "
        + "search, type, take notes, set reminders, or inspect files and code."

    public static let openAIVoices = [
        "marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse",
    ]

    public static let geminiVoices = [
        "Puck", "Charon", "Kore", "Fenrir", "Aoede",
    ]

    public static let vibeVoicePresets = [
        "en-Carter_man", "en-Emma_woman", "en-Davis_man", "en-Frank_man", "en-Grace_woman",
        "en-Mike_man", "in-Samuel_man",
    ]

    public init(
        engineStyle: AvatarEngineStyle = .photorealisticFace,
        voiceProvider: AvatarVoiceProviderKind = .localVibeVoice,
        openAIModel: String = "gpt-realtime",
        openAIVoice: String = "marin",
        geminiModel: String = "models/gemini-2.5-flash-native-audio-preview-12-2025",
        geminiVoice: String = "Puck",
        vibeVoicePreset: String = "en-Carter_man",
        personaInstructions: String = AvatarSettings.defaultInstructions,
        enableMacTools: Bool = true,
        enableCLIAgentTools: Bool = true,
        floatingCompanionVisible: Bool = false,
        customPortraitPath: String? = nil,
        photorealSidecarURL: String = ""
    ) {
        self.engineStyle = engineStyle
        self.voiceProvider = voiceProvider
        self.openAIModel = openAIModel
        self.openAIVoice = openAIVoice
        self.geminiModel = geminiModel
        self.geminiVoice = geminiVoice
        self.vibeVoicePreset = vibeVoicePreset
        self.personaInstructions = personaInstructions
        self.enableMacTools = enableMacTools
        self.enableCLIAgentTools = enableCLIAgentTools
        self.floatingCompanionVisible = floatingCompanionVisible
        self.customPortraitPath = customPortraitPath
        self.photorealSidecarURL = photorealSidecarURL
    }

    public static func load(from path: String) -> AvatarSettings {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let decoded = try? JSONDecoder().decode(AvatarSettings.self, from: data)
        else {
            return AvatarSettings()
        }
        return decoded
    }

    @discardableResult
    public func save(to path: String) -> Bool {
        do {
            let folder = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(self)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            Log.warn("avatar: failed to save avatar.json: \(Log.kind(of: error))")
            return false
        }
    }
}

/// Keys stored in macOS Keychain or read from process environment variables.
public enum AvatarSecretAccount: String, Sendable {
    case openAIAPIKey = "openai-api-key"
    case geminiAPIKey = "gemini-api-key"
}

public protocol AvatarSecretStore: Sendable {
    func read(_ account: AvatarSecretAccount) -> String?
    @discardableResult
    func write(_ value: String, for account: AvatarSecretAccount) -> Bool
}

/// Reads secrets from Keychain (`com.voiceassistant.avatar`), falling back to environment variables so existing shell
/// exports (`OPENAI_API_KEY`, `GEMINI_API_KEY`, `GOOGLE_API_KEY`) work automatically.
public struct SystemAvatarSecretStore: AvatarSecretStore {
    public static let service = "com.voiceassistant.avatar"
    private let environment: [String: String]

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
    }

    public func read(_ account: AvatarSecretAccount) -> String? {
        if let keychainValue = Self.readKeychain(account: account.rawValue), !keychainValue.isEmpty {
            return keychainValue
        }
        switch account {
        case .openAIAPIKey:
            let env = environment["OPENAI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (env?.isEmpty == false) ? env : nil
        case .geminiAPIKey:
            for name in ["GEMINI_API_KEY", "GOOGLE_API_KEY"] {
                let env = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let env, !env.isEmpty {
                    return env
                }
            }
            return nil
        }
    }

    @discardableResult
    public func write(_ value: String, for account: AvatarSecretAccount) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account.rawValue,
        ]
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return true
        }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        return status == errSecSuccess
    }

    private static func readKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// In-memory secret store for deterministic unit tests.
public final class MemoryAvatarSecretStore: AvatarSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [AvatarSecretAccount: String]

    public init(_ initial: [AvatarSecretAccount: String] = [:]) {
        values = initial
    }

    public func read(_ account: AvatarSecretAccount) -> String? {
        lock.withLock { values[account] }
    }

    @discardableResult
    public func write(_ value: String, for account: AvatarSecretAccount) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock {
            if trimmed.isEmpty {
                values.removeValue(forKey: account)
            } else {
                values[account] = trimmed
            }
        }
        return true
    }
}
