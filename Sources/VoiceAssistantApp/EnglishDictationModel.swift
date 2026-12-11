import Foundation
import ThumbFreeCore

/// What English dictation is heard with (`AppSettings.englishDictationModel`): ThumbFree's English models, as its
/// tiers name them (ThumbFreeCore's `ModelCatalog`, the same files and hashes), or Whisper small.en, the voice
/// commands' model, which needs no download. Hindi + English dictation has its own models.
public enum EnglishDictationModel: CaseIterable, Sendable {
    /// NVIDIA Parakeet TDT 110M: fast, and more accurate than Whisper small.en at dictation.
    case standard

    /// NVIDIA Parakeet TDT 0.6B: the fewest mistakes, slower, a bigger download.
    case accurate

    /// Kroko's streaming model: words as you say them.
    case live

    /// Whisper small.en, as voice commands are heard.
    case whisper

    /// Its name in settings.json.
    public var settingsName: String {
        switch self {
        case .standard: return "Standard"
        case .accurate: return "Accurate"
        case .live: return "Live"
        case .whisper: return "Whisper"
        }
    }

    /// The model to download and load; nil for Whisper small.en, already loaded for commands.
    public var spec: ModelSpec? {
        switch self {
        case .standard: return ModelCatalog.englishFast
        case .accurate: return ModelCatalog.englishAccurate
        case .live: return ModelCatalog.englishLive
        case .whisper: return nil
        }
    }

    /// The model's name, for messages: "Parakeet 110M".
    public var name: String {
        switch self {
        case .standard: return "Parakeet 110M"
        case .accurate: return "Parakeet 0.6B"
        case .live: return "Kroko"
        case .whisper: return "Whisper small.en"
        }
    }

    /// Its download in whole megabytes ("136 MB"); empty for Whisper.
    public var downloadSize: String {
        guard let spec else { return "" }
        return "\(Int((Double(spec.bytes) / 1_000_000).rounded())) MB"
    }
}

/// How voice commands are heard (`AppSettings.commandRecognition`): Whisper small.en, which gives each transcript a
/// confidence (the default), or the fast English model, Parakeet 110M (English dictation's Standard model, loaded once
/// for both), which hears a short command in a fraction of the time but gives no confidence. The wake word is always
/// checked with Whisper, and so are commands while dictation is in Hindi + English.
public enum CommandRecognition: CaseIterable, Sendable {
    case whisper
    case fastEnglish

    /// Its name in settings.json ("Whisper" or "FastEnglish").
    public var settingsName: String {
        switch self {
        case .whisper: return "Whisper"
        case .fastEnglish: return "FastEnglish"
        }
    }

    /// What Settings calls it.
    public var label: String {
        switch self {
        case .whisper: return "Whisper"
        case .fastEnglish: return "Fast English model"
        }
    }

    /// A settings.json value, in any case and with spaces around it.
    public static func parse(_ name: String) -> CommandRecognition? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return allCases.first { $0.settingsName.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    /// The model it uses besides Whisper: Parakeet 110M.
    public static let fastModel = EnglishDictationModel.standard
}
