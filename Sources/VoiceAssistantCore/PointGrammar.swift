import ThumbFreeCore

/// "Show me" requests: "how do I …", "show me how to …", "where is …", "show me where …", "point to …" and "show me the
/// … button". Jarvis finds the control as a click would (`InteractionController.pointTo`) and only points at it: nothing
/// is clicked. "Show me" on its own still switches apps, tabs and the idea board's lists ("show me Notes", "show me my
/// reminders", "show me the second tab", "show me the numbers"): only a question word or a control's kind makes it a
/// question about the screen.
extension CommandParser {
    /// Leads of a question about how to do something; the rest is an action ("save this file").
    private static let howLeads = [
        "show me how to ", "show me how i can ", "show me how do i ", "show me where to ", "how do i ", "how can i ",
        "how would i ", "how should i ", "how do you ", "how to ",
    ]

    /// Leads of a question about where something is; the rest names it.
    private static let whereLeads = [
        "show me where to find ", "show me where i can find ", "show me where the ", "show me where ",
        "where can i find ", "where do i find ", "where would i find ", "where is the ", "where is ", "wheres the ",
        "wheres ", "where are the ", "where are ", "point me to ", "point me at ", "point to ", "point at ",
        "point out ", "point ",
    ]

    /// "Show me the Save button": "show me" with a control's kind, never "show me Notes" (an app) or "show me the
    /// second tab".
    private static let showLeads = ["show me the ", "show me ", "show the "]
    private static let controlKinds = [
        "button", "link", "icon", "menu item", "menu", "option", "field", "text box", "box", "checkbox", "check box",
        "switch", "toggle", "control",
    ]

    /// An action's verb before the control it's on: "how do I click Save" is about Save.
    private static let actionVerbs = [
        "click on ", "click ", "tap on ", "tap ", "press ", "hit ", "select ", "choose ", "pick ", "use ", "find ",
        "get to ", "go to ", "open ", "turn on ", "turn off ", "toggle ", "type in ", "type into ",
    ]

    /// What an action is done to besides the control: "save this file" is about Save.
    private static let actionObjects = [
        " this file", " this document", " this page", " this email", " this message", " this window", " in this app",
        " on this page", " in here", " here", " this", " that", " it",
    ]

    /// "Where is X" and the like: `.pointTo`, whose target is X and whose argument is the whole question. Nil when it
    /// isn't such a question.
    static func matchPoint(_ n: String) -> VoiceCommand? {
        for lead in howLeads where DotNet.startsWith(n, lead) {
            let action = DotNet.trim(DotNet.dropPrefix(n, lead))
            let target = pointTarget(controlOf(action))
            return target.name.isEmpty && target.ordinal == nil ? nil : VoiceCommand(.pointTo, n, target: target)
        }

        for lead in whereLeads where DotNet.startsWith(n, lead) {
            var name = DotNet.trim(DotNet.dropPrefix(n, lead))
            for tail in [" is located", " is", " are", " goes", " went", " on the screen", " on screen"]
            where DotNet.endsWith(name, tail) {
                name = DotNet.trim(NetText.dropSuffix(name, tail))
                break
            }

            let target = pointTarget(name)
            return target.name.isEmpty && target.ordinal == nil ? nil : VoiceCommand(.pointTo, n, target: target)
        }

        for lead in showLeads where DotNet.startsWith(n, lead) {
            let rest = DotNet.trim(DotNet.dropPrefix(n, lead))
            guard controlKinds.contains(where: { DotNet.endsWith(rest, " " + $0) }) else { continue }
            let target = pointTarget(rest)
            return target.name.isEmpty ? nil : VoiceCommand(.pointTo, n, target: target)
        }

        return nil
    }

    /// The question asks how to do something ("how do I …", "show me how to …"), rather than where a control is: a
    /// match then needs more of its name (`InteractionController.pointTo`).
    public static func isHowQuestion(_ question: String) -> Bool {
        howLeads.contains { DotNet.startsWith(question, $0) }
    }

    /// A control as said: "the subject field" is the text box called Subject (`parseTarget`, without the box's kind).
    private static func pointTarget(_ phrase: String) -> ElementTarget {
        var target = parseTarget(phrase)
        for kind in [" text box", " box", " field", " input", " area"] where DotNet.endsWith(target.name, kind) {
            target.name = DotNet.trim(NetText.dropSuffix(target.name, kind))
            break
        }

        return target
    }

    /// The control an action is about: "click the Save button" is "the Save button", "save this file" is "save".
    private static func controlOf(_ action: String) -> String {
        var text = action
        for verb in actionVerbs where DotNet.startsWith(text, verb) {
            text = DotNet.trim(DotNet.dropPrefix(text, verb))
            break
        }

        for object in actionObjects where DotNet.endsWith(text, object) && text.utf16.count > object.utf16.count {
            text = DotNet.trim(NetText.dropSuffix(text, object))
            break
        }

        return text
    }
}
