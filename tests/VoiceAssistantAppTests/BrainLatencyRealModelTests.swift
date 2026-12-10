import Foundation
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp
@testable import VoiceAssistantMac

/// How long the AI brain takes on the real on-device model, as the app runs it (`LlamaBrain`, the app's llama-server):
/// a launch (the model loads and warms up), the first plan, a live avatar chat, a plan after it, a plan as Fast mode
/// asks for it (a trimmed screen, fewer tokens), then a second launch, where the warm-up finds the prompt cache saved by
/// the first. It prints each step's time and the server's token counts (how much of the prompt was already cached),
/// and checks that the plan's fixed prefix is served from the cache.
///
/// It runs only when JARVIS_REAL_BRAIN=1, with the installed brain (~/Library/Application Support/VoiceAssistant/brain,
/// or JARVIS_REAL_BRAIN_FOLDER). JARVIS_REAL_BRAIN_MODELS picks the models ("8b,4b" by default; a missing one is
/// skipped) and JARVIS_REAL_BRAIN_REPORT names a Markdown file for the results.
final class BrainLatencyRealModelTests: XCTestCase {
    /// A screen as `ScreenSummary.format` writes one: a browser in front with its items, two windows behind.
    static let screen = """
        Windows (front first):
        1. "YouTube" (Safari), maximized, in front
        2. "Untitled" (TextEdit), behind
        3. "Inbox – Mail" (Mail), behind
        Items in "YouTube": edit "Search"; button "Search"; link "Home"; link "Shorts"; link "Subscriptions"; \
        link "MrBeast"; link "I Spent 7 Days Buried Alive"; link "Lofi hip hop radio - beats to relax/study to"; \
        button "Back"; button "Forward"; tab "YouTube"; tab "GitHub"; button "New Tab"; link "History"
        Items in "Untitled": edit "Untitled"; button "Bold"; button "Italic"
        """

    /// The same screen as Fast mode describes it (`ScreenSummary.Limits.fast`): the front window's items only, ten at
    /// most.
    static let fastScreen = """
        Windows (front first):
        1. "YouTube" (Safari), maximized, in front
        2. "Untitled" (TextEdit), behind
        3. "Inbox – Mail" (Mail), behind
        Items in "YouTube": edit "Search"; button "Search"; link "Home"; link "Shorts"; link "Subscriptions"; \
        link "MrBeast"; link "I Spent 7 Days Buried Alive"; link "Lofi hip hop radio - beats to relax/study to"; \
        button "Back"; button "Forward"
        """

    struct Step {
        var name: String
        var milliseconds: Int
        var timings: Timing?
    }

    struct Timing {
        var prompt: Int
        var cached: Int
        var promptMs: Int
        var reply: Int
        var replyMs: Int
    }

    func testTheBrainsLatencyWithTheRealModel() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["JARVIS_REAL_BRAIN"] == "1" else {
            throw XCTSkip("Set JARVIS_REAL_BRAIN=1 to time the AI brain on the installed model.")
        }

        let folder = environment["JARVIS_REAL_BRAIN_FOLDER"].flatMap { $0.isEmpty ? nil : $0 }
        let wanted = (environment["JARVIS_REAL_BRAIN_MODELS"] ?? "8b,4b").lowercased().split(separator: ",")
        var report = "# AI brain latency with the real model\n"
        var ran = 0
        for name in wanted {
            let tier: BrainModelTier
            switch name.trimmingCharacters(in: .whitespaces) {
            case "8b": tier = .large
            case "4b": tier = .standard
            default: continue
            }

            let files = BrainFiles(folder: folder, tier: tier)
            guard files.isInstalled else {
                Self.say("== \(tier.displayName): not installed (\(files.modelPath)), skipped")
                continue
            }

            ran += 1
            report += try await run(files)
        }

        if let path = environment["JARVIS_REAL_BRAIN_REPORT"], !path.isEmpty {
            try report.write(toFile: path, atomically: true, encoding: .utf8)
        }

        if ran == 0 {
            throw XCTSkip("No brain model is installed.")
        }
    }

    private func run(_ files: BrainFiles) async throws -> String {
        var steps: [Step] = []

        // The first launch finds no saved prompt cache; the test leaves none behind.
        let cache = (files.folder as NSString).appendingPathComponent("prompt-cache")
        let saved = (cache as NSString).appendingPathComponent(
            LlamaBrain(files: files, keepLoaded: 0).promptCacheFile)
        try? FileManager.default.removeItem(atPath: saved)
        defer { try? FileManager.default.removeItem(atPath: saved) }
        let first = try await launch(files, "launch 1", &steps)
        defer { first.shutdown() }
        steps.append(try await plan(first, "plan 1", "open the MrBeast video"))
        let chat = AvatarReplyService.chatTurns("how's your day going", [], AvatarSettings())
        steps.append(try await timed(first, "avatar chat") { try await first.converse(chat, maxTokens: 60) })
        steps.append(try await plan(first, "plan 2 (after chat)", "search youtube for lofi beats"))
        steps.append(try await timed(first, "plan, Fast") {
            try await first.complete(
                BrainPrompt.messages(Self.fastScreen, "open the MrBeast video"), maxTokens: BrainPlan.fastMaxTokens)
        })
        first.shutdown()

        // The next launch: the warm-up restores the prompt cache the first one saved.
        let second = try await launch(files, "launch 2", &steps)
        defer { second.shutdown() }
        steps.append(try await plan(second, "plan after launch 2", "open the MrBeast video"))

        let label = files.displayName
        var markdown = "\n## \(label)\n\n| Step | ms | Prompt tokens | Cached | Prompt ms | Reply tokens | Reply ms |\n"
            + "|---|---|---|---|---|---|---|\n"
        for step in steps {
            let t = step.timings
            var cells = [step.name, "\(step.milliseconds)"]
            let numbers: [Int?] = [t?.prompt, t?.cached, t?.promptMs, t?.reply, t?.replyMs]
            cells += numbers.map { $0.map(String.init) ?? "" }
            markdown += "| " + cells.joined(separator: " | ") + " |\n"
            Self.say("-- \(label) \(step.name): \(step.milliseconds) ms"
                + (t.map { ", prompt \($0.prompt) (\($0.cached) cached) in \($0.promptMs) ms, reply \($0.reply) in "
                    + "\($0.replyMs) ms" } ?? ""))
        }

        // The plan's fixed prefix (instructions and examples, about 700 tokens) is read once, then cached.
        for step in steps where step.name.hasPrefix("plan") {
            XCTAssertGreaterThan(step.timings?.cached ?? 0, 500, "\(label) \(step.name): the prefix wasn't cached")
        }

        return markdown
    }

    /// Starts the server, loads the model and warms it up as the app does at launch.
    private func launch(_ files: BrainFiles, _ name: String, _ steps: inout [Step]) async throws -> LlamaBrain {
        let lines = Locked<[String]>([])
        let brain = LlamaBrain(
            files: files, keepLoaded: 0, http: URLSessionBrainHTTP(), launcher: ServerSupervisor(output: "/dev/null"),
            unavailableReason: nil, idleCheckInterval: 0)
        brain.onLog = { _, line in lines.update { $0.append(line) } }
        // As the app does (`AppParts.makeBrain`).
        brain.extraWarmUps = [AvatarReplyService.chatTurns("hello", [], AvatarSettings())]
        let started = Date()
        try await brain.ensureReady()
        steps.append(Step(name: "\(name): load", milliseconds: Self.milliseconds(since: started)))
        let warming = Date()
        lines.value = []
        await brain.warmUpNow()
        steps.append(Step(
            name: "\(name): warm-up", milliseconds: Self.milliseconds(since: warming),
            timings: lines.value.compactMap(Self.timing).first))
        brain.onLog = { _, line in lines.update { $0.append(line) } }
        logs[ObjectIdentifier(brain)] = lines
        return brain
    }

    private var logs: [ObjectIdentifier: Locked<[String]>] = [:]

    private func plan(_ brain: LlamaBrain, _ name: String, _ request: String) async throws -> Step {
        try await timed(brain, name) { try await brain.complete(BrainPrompt.messages(Self.screen, request)) }
    }

    private func timed(_ brain: LlamaBrain, _ name: String, _ work: () async throws -> String) async throws -> Step {
        let lines = try XCTUnwrap(logs[ObjectIdentifier(brain)])
        lines.value = []
        let started = Date()
        _ = try await work()
        return Step(
            name: name, milliseconds: Self.milliseconds(since: started), timings: lines.value.compactMap(Self.timing).last)
    }

    /// "brain: prompt 812 tokens (540 cached) in 900 ms, reply 40 tokens in 2000 ms" (`LlamaTimings.logLine`).
    static func timing(_ line: String) -> Timing? {
        let numbers = line.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard line.hasPrefix("brain: prompt"), numbers.count == 5 else { return nil }
        return Timing(
            prompt: numbers[0], cached: numbers[1], promptMs: numbers[2], reply: numbers[3], replyMs: numbers[4])
    }

    private static func milliseconds(since start: Date) -> Int {
        Int((Date().timeIntervalSince(start) * 1000).rounded())
    }

    private static func say(_ line: String) {
        print(line)
        fflush(stdout)
    }
}
