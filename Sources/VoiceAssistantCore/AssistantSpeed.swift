import ThumbFreeCore

/// Settings › Speed: how Jarvis trades accuracy for speed. `accurate` is how it has always worked. `fast` keeps the AI
/// brain's work small so a request is done in about a second: a shorter screen description (`ScreenSummary.Limits.fast`,
/// the menus only when the request names one), a shorter plan (`BrainPlan.fastMaxTokens`) and no second plan after a
/// window opens, short waits for windows to appear, and no hand-off to slower helpers when it can't (it says so, with
/// `fastModeHint`).
public enum AssistantSpeed: CaseIterable, Sendable {
    case accurate
    case fast

    /// Its name in settings.json ("Accurate" or "Fast").
    public var settingsName: String {
        switch self {
        case .accurate: return "Accurate"
        case .fast: return "Fast"
        }
    }

    /// A settings.json value, in any case; nil for anything else.
    public static func parse(_ name: String) -> AssistantSpeed? {
        allCases.first { DotNet.equalsOrdinalIgnoreCase($0.settingsName, DotNet.trim(name)) }
    }

    /// What Fast mode adds when it couldn't do something: Accurate may.
    public static let fastModeHint = "For harder requests, switch Speed to Accurate in Settings."
}

/// How long one command took, for the log (`InteractionController.lastTiming`): whether it ran a fixed command or the AI
/// brain's plan, and how long the plan took to come back. Never words.
public struct CommandTiming: Equatable, Sendable {
    public enum Outcome: String, Sendable {
        /// Nothing ran: ignored, unclear, or not addressed to Jarvis.
        case nothing
        /// A fixed command ran.
        case command
        /// The AI brain planned it.
        case plan
    }

    public var outcome: Outcome

    /// From the request reaching the AI brain (the screen read, then the model's reply) until its plan was read, in
    /// milliseconds; nil without a plan.
    public var planMs: Int?

    public init(outcome: Outcome, planMs: Int? = nil) {
        self.outcome = outcome
        self.planMs = planMs
    }
}
