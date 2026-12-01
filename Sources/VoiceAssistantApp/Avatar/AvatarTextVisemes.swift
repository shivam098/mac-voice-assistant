import Foundation

/// The 15 Oculus visemes (the set TalkingHead and ARKit-style rigs use), in a fixed order so weights can sit in arrays.
public enum OculusViseme: Int, CaseIterable, Sendable {
    case sil, pp, ff, th, dd, kk, ch, ss, nn, rr, aa, e, i, o, u

    /// The Oculus code: "PP", "kk", "aa", "E"…
    public var code: String {
        switch self {
        case .sil: return "sil"
        case .pp: return "PP"
        case .ff: return "FF"
        case .th: return "TH"
        case .dd: return "DD"
        case .kk: return "kk"
        case .ch: return "CH"
        case .ss: return "SS"
        case .nn: return "nn"
        case .rr: return "RR"
        case .aa: return "aa"
        case .e: return "E"
        case .i: return "I"
        case .o: return "O"
        case .u: return "U"
        }
    }

    public init?(code: String) {
        guard let match = Self.allCases.first(where: { $0.code == code }) else { return nil }
        self = match
    }

    public var isVowel: Bool {
        switch self {
        case .aa, .e, .i, .o, .u: return true
        default: return false
        }
    }

    /// How much of its own shape a viseme keeps against a neighbouring vowel: the lips must close for PP, touch the
    /// teeth for FF and spread for SS/CH, while tongue consonants take the vowel's lip shape.
    var lipDominance: Double {
        switch self {
        case .pp, .ff, .sil: return 1
        case .ss, .ch: return 0.9
        case .th: return 0.75
        case .rr: return 0.65
        case .dd, .nn, .kk: return 0.6
        case .aa, .e, .i, .o, .u: return 1
        }
    }

    /// Relative length (1 = an average phoneme), from TalkingHead's LipsyncEn.
    var relativeDuration: Double {
        switch self {
        case .aa: return 0.95
        case .e: return 0.90
        case .i: return 0.92
        case .o: return 0.96
        case .u: return 0.95
        case .pp: return 1.08
        case .ss: return 1.23
        case .dd: return 1.05
        case .kk: return 1.21
        case .nn, .rr: return 0.88
        case .th, .ff, .ch, .sil: return 1
        }
    }
}

/// One viseme of a text track, in relative time units (1 = an average phoneme, about 70 ms of speech).
public struct TextVisemeSegment: Equatable, Sendable {
    public var viseme: OculusViseme
    public var start: Double
    public var duration: Double
    public var end: Double { start + duration }
}

/// A reply's visemes back to back: words run together as in speech, punctuation becomes `sil` pauses.
public struct TextVisemeTrack: Equatable, Sendable {
    public var segments: [TextVisemeSegment] = []

    public var totalUnits: Double { segments.last?.end ?? 0 }
    public var isEmpty: Bool { segments.isEmpty }
    /// The punctuation pauses, which the speech usually pauses at too.
    public var pauses: [TextVisemeSegment] { segments.filter { $0.viseme == .sil } }

    public var visemes: [OculusViseme] { segments.map(\.viseme) }

    /// The index of the segment at `units` (clamped to the track).
    func index(at units: Double) -> Int {
        var low = 0
        var high = segments.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if segments[mid].start <= units {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }
}

/// English text to Oculus visemes with relative durations: the letter-to-sound rules of TalkingHead's LipsyncEn
/// (Mika Suominen, MIT; THIRD-PARTY-NOTICES.md), themselves adapted from NRL Report 7948 (Elovitz et al., 1976).
public enum LipsyncEnglish {
    /// Visemes of one word (A–Z and apostrophes), merged where a viseme repeats.
    public static func visemes(forWord word: String) -> [TextVisemeSegment] {
        let upper = Array(word.uppercased())
        var segments: [TextVisemeSegment] = []
        var t = 0.0
        var index = 0
        while index < upper.count {
            let letter = upper[index]
            guard let ruleset = RuleBook.shared.rules[letter] else {
                index += 1
                continue
            }
            var probe = upper
            probe[index] = Character(letter.lowercased())
            let test = String(probe)
            let range = NSRange(test.startIndex..., in: test)
            var moved = false
            for rule in ruleset where rule.regex.firstMatch(in: test, range: range) != nil {
                for viseme in rule.visemes {
                    if let last = segments.last, last.viseme == viseme {
                        let extra = 0.7 * viseme.relativeDuration
                        segments[segments.count - 1].duration += extra
                        t += extra
                    } else {
                        segments.append(TextVisemeSegment(viseme: viseme, start: t, duration: viseme.relativeDuration))
                        t += viseme.relativeDuration
                    }
                }
                index += rule.move
                moved = true
                break
            }
            if !moved {
                index += 1
            }
        }
        return segments
    }

    /// The whole text's track. `cache` keeps converted words between calls (a streamed reply is converted again on
    /// every delta).
    public static func track(for text: String, cache: inout [String: [TextVisemeSegment]]) -> TextVisemeTrack {
        var track = TextVisemeTrack()
        var t = 0.0
        var pendingPause = 0.0
        var word = ""

        func flushWord() {
            guard !word.isEmpty else { return }
            let visemes: [TextVisemeSegment]
            if let cached = cache[word] {
                visemes = cached
            } else {
                visemes = Self.visemes(forWord: word)
                if cache.count > 4_000 {
                    cache.removeAll()
                }
                cache[word] = visemes
            }
            word = ""
            guard !visemes.isEmpty else { return }
            if pendingPause > 0, !track.segments.isEmpty {
                track.segments.append(TextVisemeSegment(viseme: .sil, start: t, duration: pendingPause))
                t += pendingPause
            }
            pendingPause = 0
            for segment in visemes {
                if let last = track.segments.last, last.viseme == segment.viseme, last.viseme != .sil {
                    let extra = 0.7 * segment.duration
                    track.segments[track.segments.count - 1].duration += extra
                    t += extra
                } else {
                    track.segments.append(TextVisemeSegment(viseme: segment.viseme, start: t, duration: segment.duration))
                    t += segment.duration
                }
            }
        }

        for character in preprocess(text) {
            if ("A"..."Z").contains(character) || character == "'" {
                word.append(character)
                continue
            }
            flushWord()
            if let pause = pauseUnits[character] {
                pendingPause = max(pendingPause, pause)
            }
        }
        flushWord()
        return track
    }

    public static func track(for text: String) -> TextVisemeTrack {
        var cache: [String: [TextVisemeSegment]] = [:]
        return track(for: text, cache: &cache)
    }

    /// Pauses in relative units; other separators (spaces, hyphens, quotes) run the words together.
    private static let pauseUnits: [Character: Double] = [
        ",": 2.5, ";": 3, ":": 3, ".": 4, "!": 4, "?": 4, "…": 4, "\n": 4, "—": 2, "–": 2,
    ]

    /// Uppercase ASCII words, numbers and symbols spelled out, accents dropped, curly apostrophes straightened.
    static func preprocess(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "’", with: "'")
        for (symbol, words) in [("%", " percent "), ("€", " euros "), ("&", " and "), ("+", " plus "),
                                ("$", " dollars "), ("@", " at "), ("=", " equals ")] {
            s = s.replacingOccurrences(of: symbol, with: words)
        }
        if s.rangeOfCharacter(from: .decimalDigits) != nil {
            s = s.replacingOccurrences(of: #"(\d),(\d{3})"#, with: "$1$2", options: .regularExpression)
            s = spellNumbers(in: s)
        }
        s = s.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
        return s.uppercased()
    }

    private static func spellNumbers(in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\d+(?:\.\d+)?"#) else { return text }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += " " + numberWords(ns.substring(with: match.range)) + " "
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    private static let ones = ["", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
    private static let teens = ["ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
                                "eighteen", "nineteen"]
    private static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
    private static let digitNames = ["oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]

    static func numberWords(_ number: String) -> String {
        let parts = number.split(separator: ".", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            return numberWords(parts[0]) + " point " + digits(parts[1])
        }
        if number.count > 1, number.hasPrefix("0") {
            return digits(number)
        }
        guard number.count <= 12, let value = Int(number) else { return digits(number) }
        if value == 0 {
            return "zero"
        }
        // Years read in pairs: 1999 → nineteen ninety nine, 2025 → twenty twenty five.
        if (1100...1999).contains(value) || (2010...2099).contains(value), value % 100 != 0 {
            let low = value % 100
            return belowHundred(value / 100) + " " + (low < 10 ? "oh " + ones[low] : belowHundred(low))
        }
        return spell(value)
    }

    private static func digits(_ text: String) -> String {
        text.compactMap { $0.wholeNumberValue }.map { digitNames[$0] }.joined(separator: " ")
    }

    private static func spell(_ value: Int) -> String {
        var parts: [String] = []
        var rest = value
        for (scale, name) in [(1_000_000_000, "billion"), (1_000_000, "million"), (1_000, "thousand")] where rest >= scale {
            parts.append(belowThousand(rest / scale) + " " + name)
            rest %= scale
        }
        if rest > 0 {
            parts.append(belowThousand(rest))
        }
        return parts.joined(separator: " ")
    }

    private static func belowThousand(_ value: Int) -> String {
        guard value >= 100 else { return belowHundred(value) }
        let rest = value % 100
        return ones[value / 100] + " hundred" + (rest > 0 ? " " + belowHundred(rest) : "")
    }

    private static func belowHundred(_ value: Int) -> String {
        if value < 10 { return ones[value] }
        if value < 20 { return teens[value - 10] }
        return (tens[value / 10] + " " + ones[value % 10]).trimmingCharacters(in: .whitespaces)
    }

    /// LipsyncEn's rules compiled to regular expressions. A rule `LEFT[LETTERS]RIGHT=VISEMES` matches when the word,
    /// uppercase except for the letter being read, has LETTERS there with the contexts around it.
    final class RuleBook: @unchecked Sendable {
        struct Rule {
            let regex: NSRegularExpression
            let move: Int
            let visemes: [OculusViseme]
        }

        static let shared = RuleBook()
        let rules: [Character: [Rule]]

        private init() {
            var compiled: [Character: [Rule]] = [:]
            for (letter, lines) in RuleBook.source {
                compiled[letter] = lines.compactMap(RuleBook.compile)
            }
            rules = compiled
        }

        private static func compile(_ line: String) -> Rule? {
            let chars = Array(line)
            guard let open = chars.firstIndex(of: "["), let close = chars.firstIndex(of: "]"),
                  let equals = chars.firstIndex(of: "="), open < close, close < equals
            else {
                return nil
            }
            var letters = chars[(open + 1)..<close].map(String.init)
            guard !letters.isEmpty else { return nil }
            letters[0] = letters[0].lowercased()
            let pattern = chars[..<open].map(op).joined()
                + letters.map { NSRegularExpression.escapedPattern(for: $0) }.joined()
                + chars[(close + 1)..<equals].map(op).joined()
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            let visemes = String(chars[(equals + 1)...]).split(separator: " ").compactMap {
                OculusViseme(code: String($0))
            }
            return Rule(regex: regex, move: letters.count, visemes: visemes)
        }

        private static func op(_ character: Character) -> String {
            switch character {
            case "#": return "[AEIOUY]+"
            case ".": return "[BDVGJLMNRWZ]"
            case "%": return "(?:ER|E|ES|ED|ING|ELY)"
            case "&": return "(?:[SCGZXJ]|CH|SH)"
            case "@": return "(?:[TSRDLZNJ]|TH|CH|SH)"
            case "^": return "[BCDFGHJKLMNPQRSTVWXZ]"
            case "+": return "[EIY]"
            case ":": return "[BCDFGHJKLMNPQRSTVWXZ]*"
            case " ": return "\\b"
            default: return NSRegularExpression.escapedPattern(for: String(character))
            }
        }

        // From LipsyncEn, with its two typos fixed ("[HOUR]=aa EE" → "aa U RR", "[OUP]=U OO" → "U PP") and an H before
        // a vowel left to that vowel's shape ("[H]#=I" → "[H]#="), as the lips already form it while the H is breathed.
        private static let source: [Character: [String]] = [
            "A": [
                "[A] =aa", " [ARE] =aa RR", " [AR]O=aa RR", "[AR]#=E RR",
                " ^[AS]#=E SS", "[A]WA=aa", "[AW]=aa", " :[ANY]=E nn I",
                "[A]^+#=E", "#:[ALLY]=aa nn I", " [AL]#=aa nn", "[AGAIN]=aa kk E nn",
                "#:[AG]E=I kk", "[A]^+:#=aa", ":[A]^+ =E", "[A]^%=E",
                " [ARR]=aa RR", "[ARR]=aa RR", " :[AR] =aa RR", "[AR] =E",
                "[AR]=aa RR", "[AIR]=E RR", "[AI]=E", "[AY]=E", "[AU]=aa",
                "#:[AL] =aa nn", "#:[ALS] =aa nn SS", "[ALK]=aa kk", "[AL]^=aa nn",
                " :[ABLE]=E PP aa nn", "[ABLE]=aa PP aa nn", "[ANG]+=E nn kk", "[A]=aa",
            ],
            "B": [
                " [BE]^#=PP I", "[BEING]=PP I I nn", " [BOTH] =PP O TH",
                " [BUS]#=PP I SS", "[BUIL]=PP I nn", "[B]=PP",
            ],
            "C": [
                " [CH]^=kk", "^E[CH]=kk", "[CH]=CH", " S[CI]#=SS aa",
                "[CI]A=SS", "[CI]O=SS", "[CI]EN=SS", "[C]+=SS",
                "[CK]=kk", "[COM]%=kk aa PP", "[C]=kk",
            ],
            "D": [
                "#:[DED] =DD I DD", ".E[D] =DD", "#^:E[D] =DD", " [DE]^#=DD I",
                " [DO] =DD U", " [DOES]=DD aa SS", " [DOING]=DD U I nn",
                " [DOW]=DD aa", "[DU]A=kk U", "[D]=DD",
            ],
            "E": [
                "#:[E] =", "'^:[E] =", " :[E] =I", "#[ED] =DD", "#:[E]D =",
                "[EV]ER=E FF", "[E]^%=I", "[ERI]#=I RR I", "[ERI]=E RR I",
                "#:[ER]#=E", "[ER]#=E RR", "[ER]=E", " [EVEN]=I FF E nn",
                "#:[E]W=", "@[EW]=U", "[EW]=I U", "[E]O=I", "#:&[ES] =I SS",
                "#:[E]S =", "#:[ELY] =nn I", "#:[EMENT]=PP E nn DD", "[EFUL]=FF U nn",
                "[EE]=I", "[EARN]=E nn", " [EAR]^=E", "[EAD]=E DD", "#:[EA] =I aa",
                "[EA]SU=E", "[EA]=I", "[EIGH]=E", "[EI]=I", " [EYE]=aa", "[EY]=I",
                "[EU]=I U", "[E]=E",
            ],
            "F": ["[FUL]=FF U nn", "[F]=FF"],
            "G": [
                "[GIV]=kk I FF", " [G]I^=kk", "[GE]T=kk E", "SU[GGES]=kk kk E SS",
                "[GG]=kk", " B#[G]=kk", "[G]+=kk", "[GREAT]=kk RR E DD",
                "#[GH]=", "[G]=kk",
            ],
            "H": [
                " [HAV]=I aa FF", " [HERE]=I I RR", " [HOUR]=aa U RR", "[HOW]=I aa",
                "[H]#=", "[H]=",
            ],
            "I": [
                " [IN]=I nn", " [I] =aa", "[IN]D=aa nn", "[IER]=I E",
                "#:R[IED] =I DD", "[IED] =aa DD", "[IEN]=I E nn", "[IE]T=aa E",
                " :[I]%=aa", "[I]%=I", "[IE]=I", "[I]^+:#=I", "[IR]#=aa RR",
                "[IZ]%=aa SS", "[IS]%=aa SS", "[I]D%=aa", "+^[I]^+=I",
                "[I]T%=aa", "#^:[I]^+=I", "[I]^+=aa", "[IR]=E", "[IGH]=aa",
                "[ILD]=aa nn DD", "[IGN] =aa nn", "[IGN]^=aa nn", "[IGN]%=aa nn",
                "[IQUE]=I kk", "[I]=I",
            ],
            "J": ["[J]=kk"],
            "K": [" [K]N=", "[K]=kk"],
            "L": ["[LO]C#=nn O", "L[L]=", "#^:[L]%=aa nn", "[LEAD]=nn I DD", "[L]=nn"],
            "M": ["[MOV]=PP U FF", "[M]=PP"],
            "N": [
                "E[NG]+=nn kk", "[NG]R=nn kk", "[NG]#=nn kk", "[NGL]%=nn kk aa nn",
                "[NG]=nn", "[NK]=nn kk", " [NOW] =nn aa", "[N]=nn",
            ],
            "O": [
                "[OF] =aa FF", "[OROUGH]=E O", "#:[OR] =E", "#:[ORS] =E SS",
                "[OR]=aa RR", " [ONE]=FF aa nn", "[OW]=O", " [OVER]=O FF E",
                "[OV]=aa FF", "[O]^%=O", "[O]^EN=O", "[O]^I#=O", "[OL]D=O nn",
                "[OUGHT]=aa DD", "[OUGH]=aa FF", " [OU]=aa", "H[OU]S#=aa",
                "[OUS]=aa SS", "[OUR]=aa RR", "[OULD]=U DD", "^[OU]^L=aa",
                "[OUP]=U PP", "[OU]=aa", "[OY]=O", "[OING]=O I nn", "[OI]=O",
                "[OOR]=aa RR", "[OOK]=U kk", "[OOD]=U DD", "[OO]=U", "[O]E=O",
                "[O] =O", "[OA]=O", " [ONLY]=O nn nn I", " [ONCE]=FF aa nn SS",
                "[ON'T]=O nn DD", "C[O]N=aa", "[O]NG=aa", " ^:[O]N=aa",
                "I[ON]=aa nn", "#:[ON] =aa nn", "#^[ON]=aa nn", "[O]ST =O",
                "[OF]^=aa FF", "[OTHER]=aa TH E", "[OSS] =aa SS", "#^:[OM]=aa PP",
                "[O]=aa",
            ],
            "P": ["[PH]=FF", "[PEOP]=PP I PP", "[POW]=PP aa", "[PUT] =PP U DD", "[P]=PP"],
            "Q": ["[QUAR]=kk FF aa RR", "[QU]=kk FF", "[Q]=kk"],
            "R": [" [RE]^#=RR I", "[R]=RR"],
            "S": [
                "[SH]=SS", "#[SION]=SS aa nn", "[SOME]=SS aa PP", "#[SUR]#=SS E",
                "[SUR]#=SS E", "#[SU]#=SS U", "#[SSU]#=SS U", "#[SED] =SS DD",
                "#[S]#=SS", "[SAID]=SS E DD", "^[SION]=SS aa nn", "[S]S=",
                ".[S] =SS", "#:.E[S] =SS", "#^:##[S] =SS", "#^:#[S] =SS",
                "U[S] =SS", " :#[S] =SS", " [SCH]=SS kk", "[S]C+=",
                "#[SM]=SS PP", "#[SN]'=SS aa nn", "[S]=SS",
            ],
            "T": [
                " [THE] =TH aa", "[TO] =DD U", "[THAT] =TH aa DD", " [THIS] =TH I SS",
                " [THEY]=TH E", " [THERE]=TH E RR", "[THER]=TH E", "[THEIR]=TH E RR",
                " [THAN] =TH aa nn", " [THEM] =TH E PP", "[THESE] =TH I SS",
                " [THEN]=TH E nn", "[THROUGH]=TH RR U", "[THOSE]=TH O SS",
                "[THOUGH] =TH O", " [THUS]=TH aa SS", "[TH]=TH", "#:[TED] =DD I DD",
                "S[TI]#N=CH", "[TI]O=SS", "[TI]A=SS", "[TIEN]=SS aa nn",
                "[TUR]#=CH E", "[TU]A=CH U", " [TWO]=DD U", "[T]=DD",
            ],
            "U": [
                " [UN]I=I U nn", " [UN]=aa nn", " [UPON]=aa PP aa nn",
                "@[UR]#=U RR", "[UR]#=I U RR", "[UR]=E", "[U]^ =aa",
                "[U]^^=aa", "[UY]=aa", " G[U]#=", "G[U]%=", "G[U]#=FF",
                "#N[U]=I U", "@[U]=I", "[U]=I U",
            ],
            "V": ["[VIEW]=FF I U", "[V]=FF"],
            "W": [
                " [WERE]=FF E", "[WA]S=FF aa", "[WA]T=FF aa", "[WHERE]=FF E RR",
                "[WHAT]=FF aa DD", "[WHOL]=I O nn", "[WHO]=I U", "[WH]=FF",
                "[WAR]=FF aa RR", "[WOR]^=FF E", "[WR]=RR", "[W]=FF",
            ],
            "X": [" [X]=SS", "[X]=kk SS"],
            "Y": [
                "[YOUNG]=I aa nn", " [YOU]=I U", " [YES]=I E SS", " [Y]=I",
                "#^:[Y] =I", "#^:[Y]I=I", " :[Y] =aa", " :[Y]#=aa",
                " :[Y]^+:#=I", " :[Y]^#=I", "[Y]=I",
            ],
            "Z": ["[Z]=SS"],
        ]
    }
}

/// When a stretch of the assistant's speech audio plays (on the speaker clock) and its loudness, 100 frames a second.
public struct ScheduledSpeechAudio: Equatable, Sendable {
    public static let frameSeconds = 0.01

    public var start: Double
    public var end: Double
    /// RMS of each 10 ms of the audio, from `start`.
    public var envelope: [Float]

    public init(start: Double, end: Double, envelope: [Float]) {
        self.start = start
        self.end = end
        self.envelope = envelope
    }

    public static func envelope(of samples: [Float], sampleRate: Double) -> [Float] {
        let frame = max(1, Int(sampleRate * frameSeconds))
        var result: [Float] = []
        result.reserveCapacity(samples.count / frame + 1)
        var index = 0
        while index < samples.count {
            let end = min(samples.count, index + frame)
            var sum: Float = 0
            for sample in samples[index..<end] {
                sum += sample * sample
            }
            result.append(sqrt(sum / Float(end - index)))
            index = end
        }
        return result
    }
}

/// The text-driven mouth at one moment: a weight per `OculusViseme` (sil takes what the others leave), how much to
/// trust it over the audio-only analysis, and how loud the speech is there (0…1).
public struct TextVisemeSample: Equatable, Sendable {
    public var weights: [Float]
    public var confidence: Float
    public var loudness: Float

    public func weight(_ viseme: OculusViseme) -> Float {
        weights[viseme.rawValue]
    }

    /// The strongest speaking visemes (not sil), strongest first.
    public func top(_ count: Int) -> [VisemeWeight] {
        OculusViseme.allCases.dropFirst()
            .map { VisemeWeight(viseme: $0, weight: weights[$0.rawValue]) }
            .filter { $0.weight > 0.002 }
            .sorted { $0.weight > $1.weight }
            .prefix(count)
            .map { $0 }
    }
}

public struct VisemeWeight: Equatable, Sendable {
    public var viseme: OculusViseme
    public var weight: Float

    public init(viseme: OculusViseme, weight: Float) {
        self.viseme = viseme
        self.weight = weight
    }
}

/// Lines the assistant's words up with the speech audio actually playing, so the mouth says what the voice says.
///
/// Each assistant turn (an utterance) collects its reply text and the audio it's played with. Its viseme track starts
/// when the audio's speech starts and is stretched over that speech: until generation finishes the length is estimated
/// from the text (and never shorter than the audio already queued), then the real length is used. The punctuation
/// pauses are anchored to the pauses found in the audio, so each phrase re-syncs. The playhead eases toward that map
/// instead of jumping when it's re-estimated, consecutive visemes crossfade (~70 ms), and wherever the audio is silent
/// for more than a stop consonant's closure the mouth relaxes to sil. With no text (or once the audio outruns text
/// still streaming in) the confidence drops and the audio-only analysis takes over.
public struct TextLipSync: Sendable {
    /// Seconds of speech per relative unit before a pause in the audio has shown the real rate.
    static let defaultSecondsPerUnit = 0.072
    /// Half of each viseme-to-viseme crossfade, in seconds.
    static let crossfadeHalfWidth = 0.035
    /// The shortest silence in the audio taken as a phrase pause.
    static let minimumPauseSeconds = 0.14

    struct Utterance: Sendable {
        var text = ""
        var textComplete = false
        var track = TextVisemeTrack()
        var audioStart: Double?
        var audioEnd: Double = 0
        var envelope: [Float] = []
        var peak: Float = 0
        var audioFinished = false
        var map: SpeechMap?
        var playhead: Double = 0
        var lastSampleTime: Double?
        var confidence: Float = 0
    }

    private(set) var utterances: [Utterance] = []
    private var wordCache: [String: [TextVisemeSegment]] = [:]

    public init() {}

    public var isEmpty: Bool { utterances.isEmpty }

    /// More of the reply's text (a streamed transcript delta).
    public mutating func appendText(_ delta: String) {
        guard !delta.isEmpty else { return }
        let index = openTextIndex()
        utterances[index].text += delta
        rebuildTrack(index)
    }

    /// The reply's whole text.
    public mutating func completeText(_ full: String) {
        let index = openTextIndex()
        utterances[index].text = full
        utterances[index].textComplete = true
        rebuildTrack(index)
    }

    /// A chunk of the reply's audio, as scheduled on the speaker.
    public mutating func appendAudio(_ audio: ScheduledSpeechAudio) {
        guard audio.end > audio.start else { return }
        let index: Int
        if let open = utterances.firstIndex(where: { !$0.audioFinished && ($0.audioStart != nil || !$0.text.isEmpty) }) {
            index = open
        } else {
            utterances.append(Utterance())
            index = utterances.count - 1
        }
        var utterance = utterances[index]
        let start = utterance.audioStart ?? audio.start
        utterance.audioStart = start
        let offset = max(0, Int(((audio.start - start) / ScheduledSpeechAudio.frameSeconds).rounded()))
        if utterance.envelope.count < offset {
            utterance.envelope.append(contentsOf: repeatElement(0, count: offset - utterance.envelope.count))
        }
        utterance.envelope.removeLast(max(0, utterance.envelope.count - offset))
        utterance.envelope.append(contentsOf: audio.envelope)
        utterance.peak = max(utterance.peak, audio.envelope.max() ?? 0)
        utterance.audioEnd = max(utterance.audioEnd, audio.end)
        utterance.map = nil
        utterances[index] = utterance
        trim()
    }

    /// The voice stopped generating (the provider left the speaking state): the queued audio is all there is.
    public mutating func finishGeneration() {
        utterances.removeAll { $0.audioStart == nil && $0.textComplete }
        for index in utterances.indices where utterances[index].audioStart != nil && !utterances[index].audioFinished {
            utterances[index].audioFinished = true
            utterances[index].map = nil
        }
    }

    /// Barge-in or a new turn: forget everything.
    public mutating func clear() {
        utterances.removeAll()
    }

    /// The text-driven mouth at `time` (speaker clock), or nil when the audio-only analysis should drive it.
    public mutating func sample(at time: Double) -> TextVisemeSample? {
        utterances.removeAll { $0.audioFinished && time > $0.audioEnd + 1.0 }
        guard let index = utterances.lastIndex(where: { utterance in
            guard let start = utterance.audioStart else { return false }
            return time >= start - 0.05 && time <= utterance.audioEnd + 0.25
        }) else {
            return nil
        }
        var utterance = utterances[index]
        defer { utterances[index] = utterance }
        guard !utterance.track.isEmpty, let audioStart = utterance.audioStart else { return nil }
        if utterance.map == nil {
            utterance.map = SpeechMap(utterance: utterance)
        }
        guard let map = utterance.map else { return nil }

        let target = map.units(at: time)
        let rate = map.unitsPerSecond(at: time)
        let fresh = utterance.lastSampleTime == nil
        let dt = utterance.lastSampleTime.map { time - $0 } ?? -1
        let continuous = dt > 0 && dt <= 0.25
        if !continuous {
            utterance.playhead = target
        } else {
            // Ease toward the map rather than jumping when it is re-estimated. Never run backwards, and when the
            // estimate grows (the voice is slower than guessed) slow down rather than stop mid-word.
            let predicted = utterance.playhead + dt * rate
            let eased = predicted + (target - predicted) * (1 - exp(-dt / 0.12))
            let slowest = utterance.playhead + dt * rate * 0.35
            utterance.playhead = min(utterance.track.totalUnits, max(slowest, eased))
        }

        let envelopeAt = { (seconds: Double) -> Float in
            let frame = Int(((seconds - audioStart) / ScheduledSpeechAudio.frameSeconds).rounded(.down))
            return utterance.envelope.indices.contains(frame) ? utterance.envelope[frame] : 0
        }
        // Gate: any voice from 90 ms ago to 40 ms ahead keeps the mouth speaking, so the silent closure of a stop
        // consonant (p, b, t, k) doesn't count as a pause.
        var windowPeak: Float = 0
        var loudSum: Float = 0
        for step in -9...4 {
            let value = envelopeAt(time + Double(step) * ScheduledSpeechAudio.frameSeconds)
            windowPeak = max(windowPeak, value)
            if (-2...2).contains(step) {
                loudSum += value
            }
        }
        let threshold = max(0.004, utterance.peak * 0.08)
        let gate = smoothstep(threshold, threshold * 3, windowPeak)
        let loudness = utterance.peak > 0 ? min(1, (loudSum / 5) / (utterance.peak * 0.6)) : 0

        var targetConfidence: Float = 1
        if !utterance.textComplete && target >= utterance.track.totalUnits - 0.01 && gate > 0.5 {
            // The voice is ahead of the transcript that has streamed in so far.
            targetConfidence = 0
        }
        if fresh && time - audioStart < 0.2 {
            utterance.confidence = targetConfidence
        } else {
            // Hand over between the text and the audio-only mouth gently (text arriving mid-speech, or running out).
            let step = continuous ? dt : 1.0 / 60.0
            utterance.confidence += (targetConfidence - utterance.confidence) * Float(1 - exp(-step / 0.12))
        }
        utterance.lastSampleTime = time
        guard utterance.confidence > 0.01 else { return nil }

        var weights = Self.crossfadedWeights(
            track: utterance.track, at: utterance.playhead,
            halfWidthUnits: Self.crossfadeHalfWidth * (rate > 0.5 ? rate : 1 / Self.defaultSecondsPerUnit))
        var speaking: Float = 0
        for viseme in OculusViseme.allCases.dropFirst() {
            weights[viseme.rawValue] *= gate
            speaking += weights[viseme.rawValue]
        }
        weights[OculusViseme.sil.rawValue] = max(0, 1 - speaking)
        return TextVisemeSample(weights: weights, confidence: utterance.confidence, loudness: loudness)
    }

    /// Weights at `units` with each boundary crossfaded over `2 × halfWidthUnits` (narrower between short visemes, so
    /// every viseme, a bilabial closure included, still reaches its full shape).
    static func crossfadedWeights(track: TextVisemeTrack, at units: Double, halfWidthUnits: Double) -> [Float] {
        var weights = [Float](repeating: 0, count: OculusViseme.allCases.count)
        guard !track.isEmpty else {
            weights[OculusViseme.sil.rawValue] = 1
            return weights
        }
        let segments = track.segments
        let current = track.index(at: units)
        func halfWidth(after index: Int) -> Double {
            guard index + 1 < segments.count else { return 0 }
            return min(halfWidthUnits, 0.45 * segments[index].duration, 0.45 * segments[index + 1].duration)
        }
        for index in max(0, current - 1)...min(segments.count - 1, current + 1) {
            let segment = segments[index]
            var weight = 1.0
            if index > 0 {
                let h = halfWidth(after: index - 1)
                if h > 0 {
                    weight *= smoothstepD((units - (segment.start - h)) / (2 * h))
                } else if units < segment.start {
                    weight = 0
                }
            }
            if index + 1 < segments.count {
                let h = halfWidth(after: index)
                if h > 0 {
                    weight *= 1 - smoothstepD((units - (segment.end - h)) / (2 * h))
                } else if units >= segment.end {
                    weight = 0
                }
            }
            // Tongue consonants barely show on the lips: most of their weight goes to the neighbouring vowel's shape
            // (coarticulation), so "today" keeps its rounded and open vowels instead of flapping shut on every D.
            let dominance = segment.viseme.lipDominance
            if dominance < 1, let vowel = [index + 1, index - 1].first(where: {
                segments.indices.contains($0) && segments[$0].viseme.isVowel
            }) {
                weights[segment.viseme.rawValue] += Float(weight * dominance)
                weights[segments[vowel].viseme.rawValue] += Float(weight * (1 - dominance))
            } else {
                weights[segment.viseme.rawValue] += Float(weight)
            }
        }
        return weights
    }

    private mutating func openTextIndex() -> Int {
        if let index = utterances.firstIndex(where: { !$0.textComplete }) {
            return index
        }
        utterances.append(Utterance())
        trim()
        return utterances.count - 1
    }

    private mutating func rebuildTrack(_ index: Int) {
        utterances[index].track = LipsyncEnglish.track(for: utterances[index].text, cache: &wordCache)
        utterances[index].map = nil
    }

    private mutating func trim() {
        if utterances.count > 8 {
            utterances.removeFirst(utterances.count - 8)
        }
    }
}

/// Speaker time → track units for one utterance: piecewise linear through the speech onset, the punctuation pauses
/// matched to silences in the audio, and the (estimated or real) end of the speech.
struct SpeechMap: Sendable {
    /// (seconds, effective units): effective units count a text pause the voice didn't make as almost nothing.
    private(set) var timeAnchors: [(time: Double, effective: Double)] = []
    /// (units, effective units), monotonic.
    private(set) var warp: [(units: Double, effective: Double)] = []
    let totalUnits: Double

    init?(utterance: TextLipSync.Utterance) {
        guard let audioStart = utterance.audioStart, !utterance.track.isEmpty else { return nil }
        let frame = ScheduledSpeechAudio.frameSeconds
        let envelope = utterance.envelope
        let threshold = max(0.004, utterance.peak * 0.08)
        let voiced = envelope.map { $0 >= threshold }
        totalUnits = utterance.track.totalUnits

        let firstVoiced = voiced.firstIndex(of: true)
        let lastVoiced = voiced.lastIndex(of: true)
        let onset = audioStart + Double(firstVoiced ?? 0) * frame
        let speechEnd = audioStart + Double((lastVoiced ?? max(0, envelope.count - 1)) + 1) * frame

        // Silences between voiced stretches.
        var audioPauses: [(start: Double, end: Double)] = []
        if let firstVoiced, let lastVoiced {
            var run: Int?
            for index in firstVoiced...lastVoiced {
                if !voiced[index] {
                    run = run ?? index
                } else if let start = run {
                    if Double(index - start) * frame >= TextLipSync.minimumPauseSeconds {
                        audioPauses.append((audioStart + Double(start) * frame, audioStart + Double(index) * frame))
                    }
                    run = nil
                }
            }
        }

        var secondsPerUnit = TextLipSync.defaultSecondsPerUnit
        var lastTime = onset
        var lastUnits = 0.0
        var lastEffective = 0.0
        var nextAudioPause = 0
        timeAnchors = [(onset, 0)]
        warp = [(0, 0)]
        for pause in utterance.track.pauses {
            let effectiveStart = lastEffective + (pause.start - lastUnits)
            let predicted = lastTime + (effectiveStart - timeAnchors.last!.effective) * secondsPerUnit
            let tolerance = max(0.35, 0.3 * (predicted - lastTime))
            var best: Int?
            var bestDistance = Double.infinity
            for candidate in nextAudioPause..<audioPauses.count where audioPauses[candidate].start > lastTime {
                let distance = abs(audioPauses[candidate].start - predicted)
                if distance <= tolerance && distance < bestDistance {
                    best = candidate
                    bestDistance = distance
                }
            }
            warp.append((pause.start, effectiveStart))
            if let best {
                let matched = audioPauses[best]
                let effectiveEnd = effectiveStart + pause.duration
                timeAnchors.append((matched.start, effectiveStart))
                timeAnchors.append((matched.end, effectiveEnd))
                warp.append((pause.end, effectiveEnd))
                if effectiveStart > 0 {
                    secondsPerUnit = min(0.14, max(0.04, (matched.start - onset) / effectiveStart))
                }
                lastTime = matched.end
                lastEffective = effectiveEnd
                nextAudioPause = best + 1
            } else {
                lastEffective = effectiveStart + pause.duration * 0.12
                warp.append((pause.end, lastEffective))
            }
            lastUnits = pause.end
        }
        let totalEffective = lastEffective + (totalUnits - lastUnits)
        warp.append((totalUnits, totalEffective))

        let anchoredEffective = timeAnchors.last!.effective
        var end: Double
        if utterance.audioFinished {
            end = speechEnd
        } else {
            end = timeAnchors.last!.time + (totalEffective - anchoredEffective) * secondsPerUnit
            if utterance.textComplete {
                // The text has to cover at least all the speech queued so far.
                end = max(end, speechEnd)
            }
        }
        end = max(end, timeAnchors.last!.time + 0.05)
        if totalEffective > anchoredEffective {
            timeAnchors.append((end, totalEffective))
        }
    }

    func units(at time: Double) -> Double {
        let effective = Self.interpolate(timeAnchors.map { ($0.time, $0.effective) }, at: time)
        return Self.interpolate(warp.map { ($0.effective, $0.units) }, at: effective)
    }

    /// The local speaking rate in units per second (0 before the speech starts and after it ends).
    func unitsPerSecond(at time: Double) -> Double {
        let step = 0.02
        return max(0, (units(at: time + step) - units(at: time - step)) / (2 * step))
    }

    /// Piecewise-linear through `points` (x ascending), clamped at both ends.
    private static func interpolate(_ points: [(Double, Double)], at x: Double) -> Double {
        guard let first = points.first, let last = points.last else { return 0 }
        if x <= first.0 { return first.1 }
        if x >= last.0 { return last.1 }
        for index in 1..<points.count where x <= points[index].0 {
            let (x0, y0) = points[index - 1]
            let (x1, y1) = points[index]
            guard x1 > x0 else { return y1 }
            return y0 + (y1 - y0) * (x - x0) / (x1 - x0)
        }
        return last.1
    }
}

/// How each viseme shapes the face: jaw, lip spreading, rounding, protrusion and closure (the 3D human's blendshapes
/// and the custom portrait's mouth), and blending the text-driven shape with the audio-only analysis.
public enum VisemeArticulation {
    struct Shape {
        var jaw: Float = 0
        var wide: Float = 0
        var funnel: Float = 0
        var pucker: Float = 0
        var press: Float = 0
    }

    static func shape(_ viseme: OculusViseme) -> Shape {
        switch viseme {
        case .sil: return Shape()
        case .pp: return Shape(jaw: 0, wide: 0.05, press: 1)
        case .ff: return Shape(jaw: 0.08, wide: 0.2, press: 0.4)
        case .th: return Shape(jaw: 0.2, wide: 0.25)
        case .dd: return Shape(jaw: 0.22, wide: 0.28)
        case .kk: return Shape(jaw: 0.3, wide: 0.22)
        case .ch: return Shape(jaw: 0.16, funnel: 0.5, pucker: 0.35)
        case .ss: return Shape(jaw: 0.07, wide: 0.6)
        case .nn: return Shape(jaw: 0.16, wide: 0.22)
        case .rr: return Shape(jaw: 0.2, funnel: 0.4, pucker: 0.3)
        case .aa: return Shape(jaw: 0.9, wide: 0.15)
        case .e: return Shape(jaw: 0.5, wide: 0.6)
        case .i: return Shape(jaw: 0.26, wide: 0.82)
        case .o: return Shape(jaw: 0.5, funnel: 0.65, pucker: 0.15)
        case .u: return Shape(jaw: 0.2, funnel: 0.4, pucker: 0.75)
        }
    }

    /// The text visemes' mouth (its jaw opening scaled by the speech's loudness), mixed with the audio-only analysis by
    /// the text's confidence; brows, beats and energy stay the audio's.
    public static func blend(
        _ text: TextVisemeSample, with audio: VisemeProsodyAnalyzer.VisemeSample
    ) -> VisemeProsodyAnalyzer.VisemeSample {
        var mixed = Shape()
        for viseme in OculusViseme.allCases {
            let weight = text.weight(viseme)
            guard weight > 0 else { continue }
            let shape = shape(viseme)
            mixed.jaw += weight * shape.jaw
            mixed.wide += weight * shape.wide
            mixed.funnel += weight * shape.funnel
            mixed.pucker += weight * shape.pucker
            mixed.press += weight * shape.press
        }
        let jaw = min(1, mixed.jaw * (0.45 + 0.75 * text.loudness))
        let c = text.confidence
        var result = audio
        result.jawOpen = c * jaw + (1 - c) * audio.jawOpen
        result.mouthWide = c * min(1, mixed.wide) + (1 - c) * audio.mouthWide
        result.mouthFunnel = c * min(1, mixed.funnel) + (1 - c) * audio.mouthFunnel
        result.mouthPucker = c * min(1, mixed.pucker) + (1 - c) * audio.mouthPucker
        result.lipPress = c * min(1, mixed.press) + (1 - c) * audio.lipPress
        return result
    }
}

private func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
    let t = min(1, max(0, (x - edge0) / (edge1 - edge0)))
    return t * t * (3 - 2 * t)
}

private func smoothstepD(_ x: Double) -> Double {
    let t = min(1, max(0, x))
    return t * t * (3 - 2 * t)
}
