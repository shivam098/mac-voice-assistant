import AppKit
import Foundation
import ThumbFreeCore
import VoiceAssistantBoard
import VoiceAssistantCore
import VoiceAssistantMac

/// Structured record of an agent/Mac/CLI tool execution shown in the Live Avatar activity feed.
public struct AvatarToolEvent: Equatable, Identifiable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case running
        case succeeded
        case failed
    }

    public let id: UUID
    public var name: String
    public var summary: String
    public var status: Status
    public var detail: String
    public var timestamp: Date

    public init(
        id: UUID = UUID(),
        name: String,
        summary: String,
        status: Status,
        detail: String = "",
        timestamp: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.status = status
        self.detail = detail
        self.timestamp = timestamp
    }
}

/// Executes Mac desktop actions, Idea Board operations, and Copilot CLI tasks for all three voice providers.
public final class AvatarToolBridge: @unchecked Sendable {
    private let desktop: JarvisDesktop?
    private let catalog: AppCatalog
    private let board: Board?
    private let cliRunner: @Sendable (String) async throws -> String
    private let clock: @Sendable () -> Date

    /// The note this bridge's last request captured, while nothing else has been asked since: the only one its
    /// "undo that" and "no, 6 pm" act on (never one from Quick Entry, dictation or an earlier turn).
    private let ownCapture = Locked<String?>(nil)

    public var onToolEvent: (@Sendable (AvatarToolEvent) -> Void)?
    public var onShowBoard: (@Sendable (BoardList?) -> Void)?

    public init(
        desktop: JarvisDesktop?,
        apps: [AppEntry] = [],
        board: Board?,
        clock: @escaping @Sendable () -> Date = { Date() },
        cliRunner: (@Sendable (String) async throws -> String)? = nil
    ) {
        self.desktop = desktop
        self.catalog = AppCatalog(apps, memory: nil)
        self.board = board
        self.clock = clock
        self.cliRunner = cliRunner ?? Self.defaultCopilotCLIRunner
    }

    public func updateDiscoveredApps(_ apps: [AppEntry]) {
        catalog.setDiscoveredApps(apps)
    }

    // MARK: Tool Schemas for OpenAI Realtime & Gemini Live

    public static func openAIToolDefinitions(enableMac: Bool, enableCLI: Bool) -> [[String: Any]] {
        var tools: [[String: Any]] = []
        if enableMac {
            tools.append([
                "type": "function",
                "name": "open_mac_app",
                "description": "Open or bring a macOS application to the front by name (for example Safari, Chrome, Notes, Terminal, Xcode, Slack).",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "app_name": ["type": "string", "description": "Name of the macOS application to open or activate."],
                    ],
                    "required": ["app_name"],
                ],
            ])
            tools.append([
                "type": "function",
                "name": "open_url_or_search",
                "description": "Open an https URL in the browser or run a web search query.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "query_or_url": ["type": "string", "description": "Either a full https:// URL or a search query."],
                    ],
                    "required": ["query_or_url"],
                ],
            ])
            tools.append([
                "type": "function",
                "name": "type_into_active_app",
                "description": "Type or paste text into the currently focused macOS text box (refuses password fields and terminal command windows).",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "The text to insert at the cursor."],
                    ],
                    "required": ["text"],
                ],
            ])
            tools.append([
                "type": "function",
                "name": "manage_idea_board",
                "description": "Add, list, or complete items on Jarvis's Idea Board (lists: ideas, brainstorm, todo, reminders); undo the note just saved (undo_last, within 10 seconds) or move the reminder just set (change_time with the new time as text, within 20 seconds).",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "action": [
                            "type": "string",
                            "enum": ["add", "list", "complete", "open", "undo_last", "change_time"],
                            "description": "Operation to perform on the Idea Board.",
                        ],
                        "list": [
                            "type": "string",
                            "enum": ["ideas", "brainstorm", "todo", "reminders"],
                            "description": "Target board column. Leave it out to save a note to the Inbox.",
                        ],
                        "text": [
                            "type": "string",
                            "description": "Note/task/reminder text (may include natural reminder times like 'tomorrow at 5 pm' or 'in 30 minutes'); for change_time, the new time ('6 pm', 'Friday', 'tomorrow at 9').",
                        ],
                    ],
                    "required": ["action"],
                ],
            ])
        }
        if enableCLI {
            tools.append([
                "type": "function",
                "name": "ask_copilot_cli",
                "description": "Delegate a technical, coding, repository, or local Mac CLI inquiry to GitHub Copilot CLI and return its concise result.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "prompt": ["type": "string", "description": "Concise task or question for Copilot CLI."],
                    ],
                    "required": ["prompt"],
                ],
            ])
        }
        return tools
    }

    public static func geminiFunctionDeclarations(enableMac: Bool, enableCLI: Bool) -> [[String: Any]] {
        let openAITools = openAIToolDefinitions(enableMac: enableMac, enableCLI: enableCLI)
        return openAITools.compactMap { item in
            guard let name = item["name"] as? String,
                  let description = item["description"] as? String,
                  let parameters = item["parameters"] as? [String: Any]
            else {
                return nil
            }
            return [
                "name": name,
                "description": description,
                "parameters": parameters,
            ]
        }
    }

    // MARK: Execution

    public func execute(
        name: String,
        argumentsJSON: String,
        enableMac: Bool = true,
        enableCLI: Bool = true
    ) async -> String {
        let args = Self.parseArguments(argumentsJSON)
        return await execute(name: name, arguments: args, enableMac: enableMac, enableCLI: enableCLI)
    }

    public func execute(
        name: String,
        arguments: [String: Any],
        enableMac: Bool = true,
        enableCLI: Bool = true
    ) async -> String {
        let action = (arguments["action"] as? String ?? "").lowercased()
        if name != "manage_idea_board" || (action != "undo_last" && action != "change_time") {
            // Anything else asked makes the last capture stale; an add sets it again.
            ownCapture.value = nil
        }

        let eventID = UUID()
        let summary = Self.describeCall(name: name, arguments: arguments)
        emit(AvatarToolEvent(id: eventID, name: name, summary: summary, status: .running, timestamp: clock()))

        do {
            let output: String
            switch name {
            case "open_mac_app":
                guard enableMac else { throw ToolError("Mac desktop tools are turned off.") }
                let appName = (arguments["app_name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                output = try await openMacApp(appName)
            case "open_url_or_search":
                guard enableMac else { throw ToolError("Mac desktop tools are turned off.") }
                let target = (arguments["query_or_url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                output = try await openURLOrSearch(target)
            case "type_into_active_app":
                guard enableMac else { throw ToolError("Mac desktop tools are turned off.") }
                let text = arguments["text"] as? String ?? ""
                output = try typeIntoActiveApp(text)
            case "manage_idea_board":
                guard enableMac else { throw ToolError("Mac desktop tools are turned off.") }
                output = try manageIdeaBoard(arguments)
            case "ask_copilot_cli":
                guard enableCLI else { throw ToolError("Copilot CLI tool is turned off.") }
                let prompt = (arguments["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty else { throw ToolError("Prompt is empty.") }
                output = try await cliRunner(prompt)
            default:
                throw ToolError("Unknown tool '\(name)'.")
            }

            emit(
                AvatarToolEvent(
                    id: eventID, name: name, summary: summary, status: .succeeded, detail: output, timestamp: clock()))
            return output
        } catch {
            let message = (error as? ToolError)?.message ?? error.localizedDescription
            emit(
                AvatarToolEvent(
                    id: eventID, name: name, summary: summary, status: .failed, detail: message, timestamp: clock()))
            return "Tool error: \(message)"
        }
    }

    /// Fast-path local intent router for Local VibeVoice mode so common spoken Mac/Board commands execute immediately
    /// and return a natural human spoken confirmation. Returns nil when conversational LLM handling should run instead.
    public func tryHandleDirectLocalIntent(_ utterance: String, enableMac: Bool) async -> String? {
        if case .handled(let reply) = await handleDirectLocalIntent(utterance, enableMac: enableMac) {
            return reply
        }

        return nil
    }

    /// What a quick action did with `utterance`: handled it (the spoken confirmation), tried and failed (why: "open
    /// the Edge browser" when there's no such app), or nil when it isn't one.
    public enum DirectIntentResult: Equatable, Sendable {
        case handled(String)
        case failed(String)
    }

    public func handleDirectLocalIntent(_ utterance: String, enableMac: Bool) async -> DirectIntentResult? {
        guard enableMac else { return nil }
        var openFailure: String?
        let trimmed = Self.command(from: utterance)
        let lower = trimmed.lowercased()

        if let appTarget = Self.extractPrefix(
            from: trimmed,
            prefixes: ["open ", "launch ", "switch to ", "bring up "]),
           !lower.contains("http"),
           !lower.contains("board"),
           !lower.contains("reminder"),
           appTarget.split(separator: " ").count <= 4
        {
            let result = await execute(
                name: "open_mac_app",
                arguments: ["app_name": appTarget],
                enableMac: enableMac,
                enableCLI: false)
            if !result.hasPrefix("Tool error:") {
                return .handled(result)
            }

            // "switch to Spanish" isn't an app that's missing: only "open/launch/bring up" fail as an action.
            if !lower.hasPrefix("switch to ") {
                openFailure = String(result.dropFirst("Tool error:".count)).trimmingCharacters(in: .whitespaces)
            }
        }

        // Right after this bridge's own capture: "undo that" takes it back, "no, 6 pm" moves the reminder just set
        // (the same board calls as voice commands make). Anything else said first makes it stale.
        if let own = ownedRecentCapture(within: BoardStore.undoWindow), !own.done, BoardGrammar.isUndo(trimmed) {
            return .handled(await execute(
                name: "manage_idea_board", arguments: ["action": "undo_last"], enableMac: enableMac, enableCLI: false))
        }

        if let own = ownedRecentCapture(within: BoardStore.correctionWindow), let due = own.due, !own.done,
           BoardGrammar.correction(trimmed, from: due, now: clock()) != nil {
            return .handled(await execute(
                name: "manage_idea_board", arguments: ["action": "change_time", "text": trimmed], enableMac: enableMac,
                enableCLI: false))
        }

        ownCapture.value = nil

        if let reminderText = Self.extractPrefix(
            from: trimmed,
            prefixes: ["remind me to ", "add a reminder to ", "set a reminder to ", "remind me "])
        {
            return .handled(await execute(
                name: "manage_idea_board",
                arguments: ["action": "add", "list": "reminders", "text": reminderText],
                enableMac: enableMac,
                enableCLI: false))
        }

        if let ideaText = Self.extractPrefix(
            from: trimmed,
            prefixes: ["add to my ideas ", "add an idea ", "save idea "])
        {
            return .handled(await execute(
                name: "manage_idea_board",
                arguments: ["action": "add", "list": "ideas", "text": ideaText],
                enableMac: enableMac,
                enableCLI: false))
        }

        // "Note down …" says to keep it, not where: the Inbox.
        if let noteText = Self.extractPrefix(from: trimmed, prefixes: ["note down "]) {
            return .handled(await execute(
                name: "manage_idea_board",
                arguments: ["action": "add", "text": noteText],
                enableMac: enableMac,
                enableCLI: false))
        }

        if let todoText = Self.extractPrefix(
            from: trimmed,
            prefixes: ["add to my todo ", "add to my to-do ", "add todo ", "add task "])
        {
            return .handled(await execute(
                name: "manage_idea_board",
                arguments: ["action": "add", "list": "todo", "text": todoText],
                enableMac: enableMac,
                enableCLI: false))
        }

        if lower.contains("show my reminders") || lower.contains("what are my reminders") {
            return .handled(await execute(
                name: "manage_idea_board",
                arguments: ["action": "list", "list": "reminders"],
                enableMac: enableMac,
                enableCLI: false))
        }

        if lower.contains("show my idea board") || lower.contains("open idea board") || lower.contains("show my ideas") {
            return .handled(await execute(
                name: "manage_idea_board",
                arguments: ["action": "open", "list": "ideas"],
                enableMac: enableMac,
                enableCLI: false))
        }

        if let searchQuery = Self.extractPrefix(
            from: trimmed,
            prefixes: ["search the web for ", "search google for ", "look up on the web "])
        {
            return .handled(await execute(
                name: "open_url_or_search",
                arguments: ["query_or_url": searchQuery],
                enableMac: enableMac,
                enableCLI: false))
        }

        return openFailure.map { .failed($0) }
    }

    // MARK: Individual Tool Implementations

    private func openMacApp(_ rawName: String) async throws -> String {
        guard !rawName.isEmpty else { throw ToolError("No application name was provided.") }
        if rawName.contains("/") || rawName.contains("\\") || rawName.contains("..") || rawName.contains("\0") {
            throw ToolError("Invalid application name '\(rawName)'.")
        }
        // "the App Store", "the Edge browser": as Jarvis's own commands take app names.
        let cleaned = CommandParser.cleanAppName(TranscriptText.normalize(rawName))
        let resolved: AppResolution = {
            if case .found = catalog.resolve(rawName) { return catalog.resolve(rawName) }
            return cleaned.isEmpty ? .notFound : catalog.resolve(cleaned)
        }()
        if case .found(let entry) = resolved, let desktop {
            let res = try await desktop.openOrActivate(entry, newWindow: false)
            if res.success {
                return res.message.isEmpty ? "Opened \(entry.name)." : res.message
            }
        }

        // Fallback to NSWorkspace lookup strictly contained within /Applications or /System/Applications
        let opened: Bool = await MainActor.run {
            if rawName.contains("."),
               let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rawName)
            {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                return true
            }
            let allowedRoots = ["/Applications/", "/System/Applications/"]
            let candidates = [
                "/Applications/\(rawName).app",
                "/System/Applications/\(rawName).app",
                "/System/Applications/Utilities/\(rawName).app",
            ]
            for path in candidates {
                let candidateURL = URL(fileURLWithPath: path).standardizedFileURL
                let canonical = candidateURL.path
                guard allowedRoots.contains(where: { canonical.hasPrefix($0) }),
                      FileManager.default.fileExists(atPath: canonical)
                else {
                    continue
                }
                NSWorkspace.shared.openApplication(
                    at: candidateURL, configuration: NSWorkspace.OpenConfiguration())
                return true
            }
            return false
        }
        if opened {
            return "Opened \(rawName)."
        }
        throw ToolError("Couldn't find an application named '\(rawName)' on this Mac.")
    }

    private func openURLOrSearch(_ target: String) async throws -> String {
        guard !target.isEmpty else { throw ToolError("Empty URL or search query.") }
        let urlString: String
        if target.lowercased().hasPrefix("http://") || target.lowercased().hasPrefix("https://") {
            urlString = target
        } else if !target.contains(" ") && target.contains(".") {
            urlString = "https://\(target)"
        } else {
            let encoded = target.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? target
            urlString = "https://www.google.com/search?q=\(encoded)"
        }

        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            throw ToolError("Invalid web address '\(target)'.")
        }

        let opened = await MainActor.run { NSWorkspace.shared.open(url) }
        guard opened else {
            throw ToolError("macOS couldn't open \(url.host ?? urlString).")
        }
        if urlString.contains("google.com/search?") {
            return "Searched the web for “\(target)”."
        }
        return "Opened \(url.host ?? urlString) in your browser."
    }

    private func typeIntoActiveApp(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ToolError("Nothing to type.") }
        guard let desktop else { throw ToolError("Desktop typing is unavailable.") }

        if let fg = desktop.foregroundWindow(), desktop.isCommandWindow(fg) {
            throw ToolError("Refused to type directly into a terminal or command window for safety.")
        }
        switch desktop.checkFocusedField() {
        case .password:
            throw ToolError("Refused to type into a password field.")
        case .elevated, .unknown:
            throw ToolError("Focused window couldn't be verified as a safe text box.")
        case .notText:
            throw ToolError("No editable text field currently has focus.")
        case .safe:
            try desktop.typeText(text)
            return "Typed \(trimmed.count) characters into the active field."
        }
    }

    private func manageIdeaBoard(_ arguments: [String: Any]) throws -> String {
        guard let board else { throw ToolError("Idea Board is unavailable.") }
        let action = (arguments["action"] as? String ?? "list").lowercased()
        let named = (arguments["list"] as? String).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let list = Self.parseBoardList(named ?? "ideas")
        // A list that was named (or a reminder) is already triaged; a note with no list waits in the Inbox.
        let targeted = !(named ?? "").isEmpty && named != "inbox"
        let rawText = (arguments["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        switch action {
        case "open":
            onShowBoard?(list)
            return "Opened your \(Theme.listName(list)) board."
        case "add":
            guard !rawText.isEmpty else { throw ToolError("Missing note or reminder text.") }
            if list == .reminders {
                let parsed = ReminderTime.parse(rawText, now: clock())
                let taskText = parsed.task.isEmpty ? rawText : parsed.task
                let now = clock()
                // "…today" with no clock time, once its default time has passed: on Today, with no card at once.
                let late = parsed.due.map { $0 <= now && !BoardGrammar.hasClockTime(rawText) } ?? false
                let added = try board.capture(
                    .reminders, taskText, due: late ? nil : parsed.due,
                    as: BoardCapture(stage: late ? .today : .anytime, source: .voice))
                ownCapture.value = added.id
                if late {
                    return "Saved to Today with no time (\(Self.time(parsed.due)) has passed): “\(added.text)”."
                }

                if let due = added.due {
                    return InteractionController.readBack(due, clock(), .autoupdatingCurrent) + ": “\(added.text)”."
                }
                return "Added reminder “\(added.text)”."
            } else {
                let added = try board.capture(
                    list, rawText, due: nil, as: BoardCapture(stage: targeted ? .anytime : .inbox, source: .voice))
                ownCapture.value = added.id
                return targeted
                    ? "Added to \(Theme.listName(list)): “\(added.text)”." : "Saved to your Inbox: “\(added.text)”."
            }
        case "undo_last":
            guard ownedRecentCapture(within: BoardStore.undoWindow) != nil,
                  let removed = try board.undoLastCapture(within: BoardStore.undoWindow)
            else { throw ToolError("Nothing to undo: a note can be undone for 10 seconds after it's saved.") }
            ownCapture.value = nil
            return "Removed “\(removed.text)” from your board."
        case "change_time":
            guard let recent = board.recentCapture(within: BoardStore.correctionWindow),
                  recent.item.id == ownCapture.value, let due = recent.item.due, !recent.item.done
            else { throw ToolError("No reminder was set in the last 20 seconds to change.") }
            let now = clock()
            guard let correction = BoardGrammar.correction(rawText, from: due, now: now)
                ?? BoardGrammar.correction("make it " + rawText, from: due, now: now)
            else { throw ToolError("I couldn't read “\(rawText)” as a time.") }
            switch correction {
            case .todayNoTime(let passed):
                let item = try board.moveToTodayWithoutTime(recent.item.id)
                return "Moved to Today with no time (\(Self.time(passed)) has passed): "
                    + "“\(item?.text ?? recent.item.text)”."
            case .passed:
                throw ToolError("That time has passed. The reminder stays at \(ReminderTime.describe(due)).")
            case .reschedule(let moved):
                let item = try board.reschedule(recent.item.id, to: moved)
                return "Reminder moved to \(ReminderTime.describe(moved)): “\(item?.text ?? recent.item.text)”."
            case .undo:
                throw ToolError("I couldn't read “\(rawText)” as a time.")
            }
        case "complete":
            guard !rawText.isEmpty else { throw ToolError("Specify which item to mark complete.") }
            if let done = try board.completeMatching(rawText, list: list) {
                return "Marked “\(done.text)” done."
            }
            return "Couldn't find an open item matching “\(rawText)”."
        default:
            let openItems = board.items.filter { $0.list == list && !$0.done }
            if openItems.isEmpty {
                return "You have no open items in \(Theme.listName(list))."
            }
            let summary = openItems.prefix(5).map(\.text).joined(separator: "; ")
            return "Open \(Theme.listName(list)) (\(openItems.count)): \(summary)."
        }
    }

    // MARK: Helpers

    /// The board's latest capture, if this bridge made it in its last request and it's at most `window` seconds old.
    private func ownedRecentCapture(within window: TimeInterval) -> BoardItem? {
        guard let own = ownCapture.value, let recent = board?.recentCapture(within: window), recent.item.id == own
        else { return nil }
        return recent.item
    }

    /// "9:00 AM", on this Mac's clock.
    private static func time(_ date: Date?) -> String {
        guard let date else { return "Its time" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm a"
        return formatter.string(from: date)
    }

    private func emit(_ event: AvatarToolEvent) {
        onToolEvent?(event)
    }

    private static func parseBoardList(_ raw: String) -> BoardList {
        switch raw {
        case "brainstorm": return .brainstorm
        case "todo", "to-do", "tasks": return .todo
        case "reminders", "reminder": return .reminders
        default: return .ideas
        }
    }

    private static func parseArguments(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return [:]
        }
        return object
    }

    private static func describeCall(name: String, arguments: [String: Any]) -> String {
        switch name {
        case "open_mac_app":
            return "Open app: \(arguments["app_name"] as? String ?? "")"
        case "open_url_or_search":
            return "Web: \(arguments["query_or_url"] as? String ?? "")"
        case "type_into_active_app":
            let count = (arguments["text"] as? String ?? "").count
            return "Type text (\(count) chars)"
        case "manage_idea_board":
            let action = arguments["action"] as? String ?? "list"
            let list = arguments["list"] as? String ?? "ideas"
            return "Board (\(action) · \(list))"
        case "ask_copilot_cli":
            let prompt = arguments["prompt"] as? String ?? ""
            let preview = prompt.count > 44 ? String(prompt.prefix(44)) + "…" : prompt
            return "Copilot CLI: \(preview)"
        default:
            return name
        }
    }

    /// The command in a politely or casually phrased request: "Hey Jarvis, can you please open VS Code for me?" →
    /// "open VS Code". Wake words, "can/could/would/will you", "please", "I want you to" and a trailing "for me",
    /// "please" or "now" come off, with the punctuation around them.
    static func command(from utterance: String) -> String {
        let leading = [
            "hey jarvis", "hi jarvis", "ok jarvis", "okay jarvis", "jarvis", "okay", "ok", "so", "um", "uh",
            "can you please", "could you please", "would you please", "will you please", "can you", "could you",
            "would you", "will you", "please", "i want you to", "i'd like you to", "i would like you to", "go ahead and",
            "just",
        ]
        let trailing = ["for me", "please", "now", "right now", "thanks", "thank you"]
        let edges = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        var text = utterance.trimmingCharacters(in: edges)
        var changed = true
        while changed {
            changed = false
            for phrase in leading {
                // Only a phrase with words after it: "Jarvis" alone or "please" alone stays.
                if let rest = AvatarSpeech.remainder(of: text, after: phrase), !rest.isEmpty {
                    text = rest
                    changed = true
                    break
                }
            }

            let lowered = text.lowercased()
            for word in trailing where lowered.hasSuffix(" " + word) || lowered.hasSuffix("," + word) {
                text = String(text.dropLast(word.count)).trimmingCharacters(in: edges)
                changed = true
                break
            }
        }

        return text
    }

    private static func extractPrefix(from text: String, prefixes: [String]) -> String? {
        let lower = text.lowercased()
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let value = String(text.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            if !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private struct ToolError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    @Sendable
    static func defaultCopilotCLIRunner(_ prompt: String) async throws -> String {
        let candidates = [
            "/opt/homebrew/bin/copilot",
            "/usr/local/bin/copilot",
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/copilot"),
        ]
        guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw ToolError("GitHub Copilot CLI binary was not found at /opt/homebrew/bin/copilot.")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        // The owner chose to let Copilot CLI act without asking (as the open ACP session does).
        process.arguments = ["-p", prompt, "-s", "--allow-all"]
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let stdoutBuffer = Locked(Data())
        let stderrBuffer = Locked(Data())
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                stdoutBuffer.update { data in
                    if data.count < 131_072 { data.append(chunk) }
                }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                stderrBuffer.update { data in
                    if data.count < 65_536 { data.append(chunk) }
                }
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let resumed = Locked(false)
                let finish: @Sendable (Result<String, Error>) -> Void = { result in
                    guard !resumed.exchange(true) else { return }
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(with: result)
                }

                let timeoutItem = DispatchWorkItem {
                    if process.isRunning {
                        process.terminate()
                    }
                    finish(.failure(ToolError("Copilot CLI timed out after 35 seconds.")))
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 35, execute: timeoutItem)

                process.terminationHandler = { proc in
                    timeoutItem.cancel()
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    let tailOut = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let tailErr = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let stdoutData = stdoutBuffer.update { data -> Data in
                        if !tailOut.isEmpty && data.count < 131_072 { data.append(tailOut) }
                        return data
                    }
                    let stderrData = stderrBuffer.update { data -> Data in
                        if !tailErr.isEmpty && data.count < 65_536 { data.append(tailErr) }
                        return data
                    }
                    let stdout = String(data: stdoutData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let stderr = String(data: stderrData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if proc.terminationStatus == 0, !stdout.isEmpty {
                        let clipped = stdout.count > 900 ? String(stdout.prefix(900)) + "…" : stdout
                        finish(.success(clipped))
                    } else {
                        let reason = stderr.isEmpty ? "Copilot CLI exited with code \(proc.terminationStatus)." : stderr
                        finish(.failure(ToolError(reason)))
                    }
                }

                do {
                    try process.run()
                } catch {
                    timeoutItem.cancel()
                    finish(.failure(error))
                }
            }
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }
    }
}
