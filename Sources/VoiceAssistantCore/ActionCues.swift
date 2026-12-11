import Foundation
import ThumbFreeCore

/// What Jarvis is doing, as the pill names it in a word (`AssistantStatus.phase`, `label`).
public enum AssistantPhase: Equatable, Sendable {
    case listening
    /// Hold-to-talk: listening while the key is held; letting go sends what was said.
    case listeningUntilRelease
    case thinking
    /// Showing where something is without acting ("show me …", "where is …").
    case pointing
    case acting
    case speaking
    /// Waiting for "yes" before an action that can't be undone or that sends, deletes or closes something.
    case confirming
    case done
    case failed

    public var label: String {
        switch self {
        case .listening: return "Listening"
        case .listeningUntilRelease: return "Listening, release to send"
        case .thinking: return "Thinking"
        case .pointing: return "Pointing"
        case .acting: return "Acting"
        case .speaking: return "Speaking"
        case .confirming: return "Say yes?"
        case .done: return "Done"
        case .failed: return "Couldn't"
        }
    }
}

/// A control Jarvis is about to act on, or (`intent == .show`) only points at: the pointer flies from the notch to
/// `rect` (Accessibility's coordinates: points from the main display's top left, y down) and a caption says what it's
/// doing there ("Click “Don't Save”").
public struct PointerCue: Equatable, Sendable {
    public enum Intent: Equatable, Sendable {
        /// The click, press or focus happens as the pointer lands.
        case act
        /// Nothing happens: "show me …", or a click waiting for "yes".
        case show
    }

    public var rect: ScreenRect
    public var caption: String
    public var intent: Intent

    /// It came after keys moved the focus there (`InteractionController.followFocus`), from another task, possibly
    /// after the command's status: the self-test leaves these out so its output doesn't depend on timing.
    public var followsFocus: Bool

    public init(rect: ScreenRect, caption: String, intent: Intent, followsFocus: Bool = false) {
        self.rect = rect
        self.caption = caption
        self.intent = intent
        self.followsFocus = followsFocus
    }

    /// How long the box and the caption stay after the pointer lands, in seconds.
    public var hold: TimeInterval { intent == .act ? 1.2 : 3 }

    /// What acting on `element` is called: "Click “Save”", "Type in “Subject”", "Choose “File › Save”", "Open “Docs”".
    public static func caption(for element: UiElement) -> String {
        let label = InteractionController.short(NameMatcher.cleanElementName(element.name), 40)
        switch element.role {
        case .textBox:
            return label.isEmpty ? "Type here" : "Type in “\(label)”"
        case .menuItem:
            return label.isEmpty ? "Choose this" : "Choose “\(label)”"
        case .link:
            return label.isEmpty ? "Open this link" : "Open “\(label)”"
        case .tab:
            return label.isEmpty ? "Go to this tab" : "Go to “\(label)”"
        default:
            return label.isEmpty ? "Click here" : "Click “\(label)”"
        }
    }
}

/// One step of a task with several (a plan of the AI brain's, or chained commands), as the checklist shows it.
public struct TaskStep: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case pending
        case running
        case done
        case failed
        /// Waiting for "yes", or for an answer to a question.
        case waiting
    }

    /// "Open “Mail”", "Click “Send”", "Press ⌘S": names are in “quotes”, as in status lines.
    public var title: String
    public var state: State

    public init(_ title: String, _ state: State = .pending) {
        self.title = title
        self.state = state
    }
}

/// The steps of a task with several, as they're planned and run (`InteractionController.onSteps`).
public struct StepChecklist: Equatable, Sendable {
    public var steps: [TaskStep]

    /// The task has ended (done, failed, stopped or waiting for an answer): the checklist goes soon after.
    public var finished: Bool

    /// The front window when the task started (Accessibility's coordinates), to attach the checklist to its top right
    /// corner; nil puts it by the notch.
    public var window: ScreenRect?

    public init(steps: [TaskStep], finished: Bool = false, window: ScreenRect? = nil) {
        self.steps = steps
        self.finished = finished
        self.window = window
    }
}

extension TaskStep {
    /// A step of the AI brain's plan, named as the checklist shows it.
    static func title(of step: BrainStep, _ platform: BrainPlatform) -> String {
        let named = InteractionController.first(step.target, step.text)
        let short = InteractionController.short(named, 30)
        switch step.tool {
        case .focusWindow:
            return "Switch to “\(short)”"
        case .openApp:
            return "Open “\(short)”"
        case .openUrl:
            return "Open “\(BrainSafety.normalizeUrl(named)?.host ?? short)”"
        case .webSearch:
            let query = step.text.isEmpty ? step.target : step.text
            return "Search for “\(InteractionController.short(query, 30))”"
        case .click:
            return "Click “\(short)”"
        case .typeText:
            return "Type “\(InteractionController.short(step.text.isEmpty ? step.target : step.text, 30))”"
        case .press:
            return "Press \(BrainSafety.normalizeChord(named).map { BrainSafety.keyPress($0, platform).shown } ?? named)"
        case .scroll:
            return NetText.containsOrdinalIgnoreCase(named, "up") ? "Scroll up" : "Scroll down"
        case .ask:
            return "Ask you first"
        }
    }

    /// A command of several said together ("open Notes and start typing"), named as the checklist shows it.
    static func title(of command: VoiceCommand) -> String {
        let argument = InteractionController.short(command.argument ?? "", 30)
        let target = InteractionController.short(command.target?.name ?? command.argument ?? "", 30)
        switch command.kind {
        case .openApp, .openInNewTab, .openInNewWindow:
            return "Open “\(argument)”"
        case .switchToApp:
            return "Switch to “\(argument)”"
        case .startTyping:
            return "Start typing"
        case .focusSearch:
            return "Go to the search box"
        case .focusAddressBar:
            return "Go to the address bar"
        case .searchFor:
            return "Search for “\(argument)”"
        case .pressKeys:
            return "Press \(command.argument ?? "")"
        case .selectTab:
            return target.isEmpty ? "Switch tab" : "Go to the “\(target)” tab"
        case .click:
            return target.isEmpty ? "Click" : "Click “\(target)”"
        case .focusField:
            return "Type in “\(target)”"
        case .pointTo:
            return "Show where it is"
        case .send:
            return "Send"
        case .board:
            return "Update the idea board"
        default:
            return DotNet.upperFirst(InteractionController.words(of: command.kind))
        }
    }
}

extension InteractionController {
    /// "scratchThat" is "scratch that": a command kind in words.
    static func words(of kind: CommandKind) -> String {
        var words = ""
        for character in "\(kind)" {
            if character.isUppercase {
                words += " " + character.lowercased()
            } else {
                words.append(character)
            }
        }

        return words
    }
}
