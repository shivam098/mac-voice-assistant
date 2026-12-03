import AppKit
import SwiftUI
import VoiceAssistantBoard
import XCTest
@testable import VoiceAssistantApp

/// The board's AI (see `Renderer`): Today's brief card as the brain words it (Light and Dark) and on the narrowest
/// page; the suggestion chips on Inbox rows (a split, a duplicate, a new title, kind, stage and time) as rows and as
/// board cards; a brainstorm's summary waiting to be accepted; the Ideas & Brainstorms list's summary card; and the
/// weekly review's sheet at each of its steps (the second in Dark too).
extension UIRenderTests {
    @MainActor
    func testTheBoardsAI() throws {
        try Self.withoutMotion {
            let rig = PageRig()
            defer { rig.folder.remove() }
            let board = try Self.sampleBoard(rig)
            // Installed but not loaded: Summarize shows; nothing is asked unasked.
            let brain = ScriptedBrain(.sleeping) { _ in "" }
            let model = rig.ideas(board, ai: BoardAssistant(board: board, brain: brain))

            model.show(.today)
            Renderer.render(Self.aiPage(model, width: Self.aiNarrowest), "board-19-brief-narrowest")
            // The brain's wording, on a page without the AI (which would put its own brief back).
            let worded = rig.ideas(board)
            worded.show(.today)
            worded.brief = BoardModel.BriefCard(
                text: "The rent was due this morning, so start there. Your must-do is the passport form, and call mom "
                    + "at 6:30 PM. Three notes wait in your Inbox.",
                note: "Written by the AI brain · 4:00 PM")
            Renderer.render(Self.aiPage(worded), "board-20-brief-by-the-brain")
            Renderer.render(Self.aiPage(worded), "board-20-brief-by-the-brain-dark", dark: true)
            worded.brief?.working = true
            Renderer.render(Self.aiPage(worded), "board-20-brief-regenerating")

            let bank = try XCTUnwrap(board.items.first { $0.text == "Call the bank about the card" })
            let podcast = try XCTUnwrap(board.items.first { $0.text == "Podcast idea: chai and startups" })
            let older = try board.capture(
                .ideas, "ring the bank about my card", due: nil, as: BoardCapture(source: .voice))
            try board.setSuggestion(older.id, BoardSuggestion(duplicateOf: bank.id))
            try board.setSuggestion(
                bank.id, BoardSuggestion(
                    title: "Call the bank about the blocked card", kind: .task, stage: .today,
                    due: PageRig.date("2026-11-27 10:00")))
            try board.setSuggestion(podcast.id, BoardSuggestion(kind: .idea, stage: .someday))
            model.show(.inbox)
            Renderer.render(Self.aiPage(model), "board-21-suggestions")
            Renderer.render(Self.aiPage(model), "board-21-suggestions-dark", dark: true)
            model.mode = .board
            Renderer.render(Self.aiPage(model), "board-22-suggestions-on-the-board")
            model.mode = .list

            let names = try XCTUnwrap(board.items.first { $0.text == "Names for the app: Jarvis, Saathi, Dost" })
            try board.setSuggestion(
                names.id, BoardSuggestion(
                    notes: "Short, friendly names that work in Hindi and English.\n- Jarvis is known but generic\n"
                        + "- Saathi and Dost mean companion and friend\n- Next: ask the family to vote"))
            model.show(.ideas)
            Renderer.render(Self.aiPage(model), "board-23-summary-suggestion")
            model.ideasSummary = "Most ideas are about family and travel: a voice game for kids, offline use for the "
                + "whole family, and the app's name.\n- Pick a name first\n- The voice game could reuse the Goa quiz"
            Renderer.render(Self.aiPage(model), "board-24-ideas-summary")
            Renderer.render(Self.aiPage(model), "board-24-ideas-summary-dark", dark: true)
            model.rejectIdeasSummary()

            model.startWeeklyReview()
            let review = try XCTUnwrap(model.review)
            Renderer.render(Self.sheet(review), "board-25-weekly-review-1-inbox")
            review.go(to: .dueSoon)
            Renderer.render(Self.sheet(review), "board-25-weekly-review-2-overdue-and-upcoming")
            Renderer.render(Self.sheet(review), "board-25-weekly-review-2-overdue-and-upcoming-dark", dark: true)
            review.go(to: .anytime)
            Renderer.render(Self.sheet(review), "board-25-weekly-review-3-anytime")
            review.go(to: .someday)
            Renderer.render(Self.sheet(review), "board-25-weekly-review-4-someday")
            model.endWeeklyReview()
            XCTAssertEqual(brain.prompts, [], "the brain wasn't loaded: nothing was asked")
            rig.runLater()
        }
    }

    /// The page's width beside the window's sidebar at the window's smallest.
    @MainActor
    private static var aiNarrowest: CGFloat { MainWindow.minimumSize.width - 220 }

    @MainActor
    private static func aiPage(_ model: BoardModel, width: CGFloat? = nil) -> some View {
        BoardPage(model: model)
            .frame(width: width ?? MainWindow.size.width - 230, height: MainWindow.size.height)
            .background(Color(nsColor: .windowBackgroundColor))
    }

    @MainActor
    private static func sheet(_ review: WeeklyReviewModel) -> some View {
        WeeklyReviewSheet(model: review).background(Color(nsColor: .windowBackgroundColor))
    }
}
