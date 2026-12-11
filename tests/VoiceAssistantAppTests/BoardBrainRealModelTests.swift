import Foundation
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp
@testable import VoiceAssistantBoard
@testable import VoiceAssistantMac

/// The board's AI (`BoardAI`) with the real on-device model rather than canned replies: realistic Inbox captures, two
/// brainstorm summaries, the Ideas & Brainstorms summary and the daily brief, each sent as `BoardAssistant` sends it
/// (`LlamaBrain.converse`, the app's llama-server) and read by the app's parsers. It prints each raw reply, what was
/// read from it and how long it took, and checks the rules a suggestion must keep (a duplicate only of the note it
/// repeats, a due time only when one was said, the brief's facts kept).
///
/// It runs only when JARVIS_REAL_BRAIN=1, with the installed brain (~/Library/Application Support/VoiceAssistant/brain,
/// or JARVIS_REAL_BRAIN_FOLDER). JARVIS_REAL_BRAIN_MODELS picks the models ("8b,4b" by default; a missing one is
/// skipped) and JARVIS_REAL_BRAIN_REPORT names a Markdown file for the results.
final class BoardBrainRealModelTests: XCTestCase {
    fileprivate static let india = TimeZone(secondsFromGMT: 19_800)!
    /// Thursday 3 December 2026, 10:00 in India.
    private static let now = at(2026, 12, 3, 10)

    /// What a capture should get: one of `kinds`, a stage among `stages` (or none), the due time said (nil: none may
    /// be set; `dueOptional`: may be left out), the note it repeats, whether it's split (nil: either way), and the
    /// words a new title (or the split's parts) must keep.
    struct Capture {
        var text: String
        var kinds: Set<BoardKind>
        var stages: Set<BoardStage> = [.anytime]
        var due: Date?
        var dueOptional = false
        var duplicate: String?
        var split: Bool? = false
        var keep: [String] = []
    }

    private static let existing: [(BoardList, String, BoardStage)] = [
        (.todo, "Pay Airtel broadband bill", .anytime),
        (.todo, "Renew car insurance before 15 Dec", .anytime),
        (.todo, "Ask Rahul for feedback on the pitch deck", .today),
        (.ideas, "UPI app for kirana stores", .anytime),
        (.brainstorm, "Plan Mom's 60th birthday surprise", .someday),
        (.todo, "Read Atomic Habits", .someday),
        (.ideas, "YouTube channel on personal finance in Hindi", .someday),
    ]

    private static let captures: [Capture] = [
        Capture(
            text: "call the bank about the card tomorrow", kinds: [.task],
            due: BoardGrammar.timeOnly("tomorrow", now: now, timeZone: india), dueOptional: true,
            keep: ["bank", "card"]),
        Capture(
            text: "goa trip flights and hotel", kinds: [.task, .idea, .brainstorm], stages: [.anytime, .someday],
            split: nil, keep: ["goa"]),
        Capture(
            text: "podcast idea chai and startups", kinds: [.idea, .brainstorm], stages: [.anytime, .someday],
            keep: ["podcast", "chai", "startup"]),
        Capture(text: "pay the airtel wifi bill", kinds: [.task], duplicate: "Pay Airtel broadband bill"),
        Capture(
            text: "buy milk, atta, eggs and dhaniya", kinds: [.task], stages: [.anytime, .today],
            keep: ["milk", "atta", "eggs", "dhaniya"]),
        Capture(
            text: "something about making the notes app better maybe", kinds: [.idea, .brainstorm],
            stages: [.anytime, .someday], keep: ["notes"]),
        Capture(
            text: "remind me to take my BP medicine at 9 pm", kinds: [.task], stages: [.anytime, .today],
            due: at(2026, 12, 3, 21), keep: ["medicine"]),
        Capture(text: "submit the GST return by friday 5 pm", kinds: [.task], due: at(2026, 12, 4, 17), keep: ["gst"]),
        Capture(
            text: "mom's birthday gift ideas", kinds: [.idea, .brainstorm], stages: [.anytime, .someday],
            keep: ["mom", "gift"]),
        // Two actions for one client: a split or one task are both fair.
        Capture(
            text: "email the client the revised quote and update the invoice sheet", kinds: [.task],
            stages: [.anytime, .today], split: nil, keep: ["quote", "invoice"]),
        Capture(
            text: "call the plumber and pay the maid's salary", kinds: [.task], split: true,
            keep: ["plumber", "maid"]),
        Capture(
            text: "dentist appointment next tuesday 11 am", kinds: [.task], due: at(2026, 12, 8, 11),
            keep: ["dentist"]),
    ]

    struct Model {
        var label: String
        var tier: BrainModelTier
    }

    struct Row {
        var name: String
        var reply: String
        var milliseconds: Int
        var json: Bool
        var think: Bool
        var read: String
        var problems: [String]
    }

    func testTheBoardsPromptsWithTheRealModel() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["JARVIS_REAL_BRAIN"] == "1" else {
            throw XCTSkip("Set JARVIS_REAL_BRAIN=1 to run the board's prompts on the installed brain.")
        }

        let folder = environment["JARVIS_REAL_BRAIN_FOLDER"].flatMap { $0.isEmpty ? nil : $0 }
        let wanted = (environment["JARVIS_REAL_BRAIN_MODELS"] ?? "8b,4b").lowercased().split(separator: ",")
        let models = wanted.compactMap { name -> Model? in
            switch DotNet.trim(String(name)) {
            case "8b": return Model(label: "Qwen3 8B", tier: .large)
            case "4b": return Model(label: "Qwen3 4B", tier: .standard)
            default: return nil
            }
        }

        var report = "# Board AI with the real model\n"
        var ran = 0
        for model in models {
            let files = BrainFiles(folder: folder, tier: model.tier)
            guard files.isInstalled else {
                Self.say("== \(model.label): not installed (\(files.modelPath)), skipped")
                continue
            }

            ran += 1
            report += try await run(model, files)
        }

        if let path = environment["JARVIS_REAL_BRAIN_REPORT"], !path.isEmpty {
            try report.write(toFile: path, atomically: true, encoding: .utf8)
        }

        if ran == 0 {
            throw XCTSkip("No brain model is installed.")
        }
    }

    private func run(_ model: Model, _ files: BrainFiles) async throws -> String {
        let brain = LlamaBrain(
            files: files, keepLoaded: 0, http: URLSessionBrainHTTP(), launcher: ServerSupervisor(output: "/dev/null"),
            unavailableReason: nil, idleCheckInterval: 0)
        defer { brain.shutdown() }
        let started = Date()
        try await brain.ensureReady()
        let loaded = Self.milliseconds(since: started)
        Self.say("== \(model.label): loaded in \(loaded) ms")

        let board = try BoardStore(path: nil, clock: { Self.now }, timeZone: Self.india)
        for (list, text, stage) in Self.existing {
            try board.capture(list, text, due: nil, as: BoardCapture(stage: stage))
        }

        var rows: [Row] = []
        for capture in Self.captures {
            let item = try board.capture(.ideas, capture.text, due: nil, as: BoardCapture(source: .voice))
            let entry = try XCTUnwrap(board.entry(item.id))
            let request = BoardAI.suggestionPrompt(
                for: entry, among: board.entries, now: Self.now, timeZone: Self.india)
            let (reply, ms) = try await ask(brain, request.prompt)
            let suggestion = BoardAI.parseSuggestion(
                reply, for: entry, candidates: request.candidates, now: Self.now, timeZone: Self.india)
            let problems = judge(suggestion, capture, board, ms)
            rows.append(Row(
                name: capture.text, reply: reply, milliseconds: ms, json: BoardAI.jsonObject(in: reply) != nil,
                think: reply.contains("<think"), read: describe(suggestion, board), problems: problems))
            try board.archive(item.id)
        }

        rows += try await summaries(brain, board)
        rows.append(try await brief(brain))

        for row in rows {
            Self.say("-- \(row.name) (\(row.milliseconds) ms)\n   reply: \(Self.flat(row.reply))\n   read: \(row.read)"
                + (row.problems.isEmpty ? "" : "\n   PROBLEMS: " + row.problems.joined(separator: "; ")))
        }

        let suggestions = rows.prefix(Self.captures.count)
        let valid = suggestions.filter(\.json).count
        let clean = rows.filter(\.problems.isEmpty).count
        let times = suggestions.map(\.milliseconds).sorted()
        let median = times[times.count / 2]
        let summary = "\(model.label): JSON \(valid)/\(suggestions.count), clean \(clean)/\(rows.count), "
            + "suggestion median \(median) ms, slowest \(times.last ?? 0) ms, think blocks "
            + "\(rows.filter(\.think).count), loaded in \(loaded) ms"
        Self.say("== " + summary)

        var markdown = "\n## \(summary)\n\n| Case | ms | JSON | Read | Problems | Raw reply |\n"
            + "|---|---|---|---|---|---|\n"
        for row in rows {
            markdown += "| \(Self.cell(row.name)) | \(row.milliseconds) | \(row.json ? "yes" : "no") | "
                + "\(Self.cell(row.read)) | \(Self.cell(row.problems.joined(separator: "; "))) | "
                + "\(Self.cell(String(row.reply.prefix(400)))) |\n"
        }

        for row in rows {
            XCTAssertFalse(row.think, "\(model.label), \(row.name): a <think> block")
        }

        for row in suggestions {
            XCTAssertTrue(row.json, "\(model.label), \(row.name): no JSON in \(row.reply)")
        }

        return markdown
    }

    // MARK: Summaries and the brief

    private func summaries(_ brain: LlamaBrain, _ board: BoardStore) async throws -> [Row] {
        let podcast = BoardEntry(
            BoardItem(list: .brainstorm, text: "Podcast on chai and startups", created: Self.now),
            BoardExtras(
                kind: .brainstorm,
                notes: """
                    Format: 30 min episodes, two hosts, recorded at a chai tapri in Koramangala.
                    Guests: early stage founders from Bangalore, maybe one VC per month.
                    Name ideas: Chai Pe Startup, Cutting Chai Capital.
                    Need a decent mic setup, budget around 25k.
                    Release weekly on Spotify and YouTube, shorts on Instagram.
                    """))
        let wedding = BoardEntry(
            BoardItem(list: .brainstorm, text: "Cousin's wedding in Jaipur", created: Self.now),
            BoardExtras(
                kind: .brainstorm,
                transcript: "okay so for priya's wedding in jaipur in february we need to book train tickets early "
                    + "because it's peak season, figure out what to gift, probably gold or something from tanishq, "
                    + "and I need a sherwani, maybe rent one instead of buying, and ask mom whether we're staying at "
                    + "the hotel or with chacha"))
        let ideas = board.views().ideas() + [podcast, wedding]

        var rows: [Row] = []
        for (name, entries, facts) in [
            ("summary: podcast brainstorm", [podcast], ["chai", "mic", "weekly"]),
            ("summary: wedding brainstorm", [wedding], ["train", "gift", "sherwani"]),
            ("summary: ideas & brainstorms", ideas, ["kirana", "podcast"]),
        ] {
            let (reply, ms) = try await ask(brain, BoardAI.summaryPrompt(for: entries))
            let summary = BoardAI.parseSummary(reply)
            var problems: [String] = []
            if let summary {
                let missing = facts.filter { !summary.lowercased().contains($0) }
                if !missing.isEmpty {
                    problems.append("leaves out \(missing.joined(separator: ", "))")
                }

                if !summary.contains("- ") {
                    problems.append("no key points")
                }
            } else {
                problems.append("unreadable")
            }

            if ms > Int(BoardAssistant.summaryTimeout * 1000) {
                problems.append("over the app's \(Int(BoardAssistant.summaryTimeout)) s")
            }

            rows.append(Row(
                name: name, reply: reply, milliseconds: ms, json: summary != nil, think: reply.contains("<think"),
                read: summary ?? "nil", problems: problems))
        }

        return rows
    }

    private func brief(_ brain: LlamaBrain) async throws -> Row {
        let facts = BoardBrief(
            day: BoardDay(Self.now, in: Self.india),
            overdue: [BoardBrief.Note(title: "Pay electricity bill", due: at(2026, 12, 2, 18))],
            mustDo: [BoardBrief.Note(title: "Send GST invoice to Ravi")],
            dueToday: [
                BoardBrief.Note(title: "Dentist appointment", due: at(2026, 12, 3, 16)),
                BoardBrief.Note(title: "Call Mom", due: at(2026, 12, 3, 18, 30)),
            ],
            planned: [BoardBrief.Note(title: "Buy groceries"), BoardBrief.Note(title: "Read chapter 4")],
            inbox: 3)
        let (reply, ms) = try await ask(brain, BoardAI.briefPrompt(facts, timeZone: Self.india))
        let text = BoardAI.parseBrief(reply, facts, timeZone: Self.india)
        var problems: [String] = []
        if let text {
            let lower = text.lowercased()
            let missing = ["overdue", "electricity", "gst", "dentist", "mom", "4:00", "6:30", "inbox", "3 "]
                .filter { !lower.contains($0) }
            if !missing.isEmpty {
                problems.append("leaves out \(missing.joined(separator: ", "))")
            }
        } else {
            problems.append("not used (the template is shown instead)")
        }

        if ms > Int(BoardAssistant.timeout * 1000) {
            problems.append("over the app's \(Int(BoardAssistant.timeout)) s")
        }

        return Row(
            name: "daily brief", reply: reply, milliseconds: ms, json: text != nil, think: reply.contains("<think"),
            read: text ?? "nil", problems: problems)
    }

    // MARK: Judging

    private func judge(_ suggestion: BoardSuggestion?, _ capture: Capture, _ board: BoardStore, _ ms: Int) -> [String] {
        var problems: [String] = []
        if ms > Int(BoardAssistant.timeout * 1000) {
            problems.append("over the app's \(Int(BoardAssistant.timeout)) s")
        }

        let original = suggestion?.duplicateOf.flatMap { board.entry($0)?.item.text }
        if original != capture.duplicate {
            problems.append(
                original.map { "a duplicate of \"\($0)\", which it isn't" } ?? "missed the duplicate")
        }

        guard capture.duplicate == nil, let suggestion else {
            if suggestion == nil && capture.duplicate == nil && !capture.kinds.contains(.idea) {
                problems.append("no suggestion")
            }

            return problems
        }

        if let kind = suggestion.kind, !capture.kinds.contains(kind) {
            problems.append("kind \(kind.rawValue)")
        }

        if suggestion.kind == nil && !capture.kinds.contains(.idea) {
            problems.append("no kind")
        }

        if let stage = suggestion.stage, !capture.stages.contains(stage) {
            problems.append("stage \(stage.rawValue)")
        }

        if let due = suggestion.due, due != capture.due {
            problems.append("due \(Self.stamp(due)), not \(capture.due.map(Self.stamp) ?? "none")")
        } else if suggestion.due == nil, let due = capture.due, !capture.dueOptional {
            problems.append("missed the due time \(Self.stamp(due))")
        }

        if capture.split == true && suggestion.split.isEmpty {
            problems.append("no split")
        } else if capture.split == false && !suggestion.split.isEmpty {
            problems.append("split")
        }

        let worded = ([suggestion.title].compactMap { $0 } + suggestion.split).joined(separator: " ").lowercased()
        let lost = capture.keep.filter { !worded.isEmpty && !worded.contains($0) }
        if !lost.isEmpty {
            problems.append("the new wording leaves out \(lost.joined(separator: ", "))")
        }

        return problems
    }

    private func describe(_ suggestion: BoardSuggestion?, _ board: BoardStore) -> String {
        guard let suggestion else { return "nil" }
        var parts: [String] = []
        if let id = suggestion.duplicateOf {
            parts.append("duplicate of \"\(board.entry(id)?.item.text ?? id)\"")
        }

        if let title = suggestion.title {
            parts.append("title \"\(title)\"")
        }

        if let kind = suggestion.kind {
            parts.append("kind \(kind.rawValue)")
        }

        if let stage = suggestion.stage {
            parts.append("stage \(stage.rawValue)")
        }

        if let due = suggestion.due {
            parts.append("due \(Self.stamp(due))")
        }

        if !suggestion.split.isEmpty {
            parts.append("split \(suggestion.split)")
        }

        return parts.joined(separator: ", ")
    }

    // MARK: Helpers

    private func ask(_ brain: LlamaBrain, _ prompt: BoardAI.Prompt) async throws -> (String, Int) {
        let messages = [ChatTurn(role: "system", content: prompt.system), ChatTurn(role: "user", content: prompt.user)]
        let started = Date()
        let reply = try await brain.converse(messages, maxTokens: prompt.maxTokens)
        return (reply, Self.milliseconds(since: started))
    }

    private static func stamp(_ date: Date) -> String {
        BoardBrief.day(date, india) + " " + BoardBrief.time(date, india)
    }

    private static func milliseconds(since start: Date) -> Int {
        Int((Date().timeIntervalSince(start) * 1000).rounded())
    }

    private static func flat(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: "⏎")
    }

    private static func cell(_ text: String) -> String {
        flat(text).replacingOccurrences(of: "|", with: "\\|")
    }

    private static func say(_ line: String) {
        print(line)
        fflush(stdout)
    }
}

/// A moment on India's wall clock.
private func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = BoardBrainRealModelTests.india
    return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}
