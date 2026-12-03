import AppKit
import SwiftUI
import ThumbFreeMac
import VoiceAssistantBoard
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantApp

/// The idea board's page (see `Renderer`): the window at the board, at its size and at its smallest, Light and Dark;
/// each smart list (the Inbox with its triage bars and a suggestion, Today with Must do, Overdue, Plan your day and the
/// daily brief, Upcoming by day, Ideas & Brainstorms, Done & Archive); a search; a note open in place; the board by
/// stage and by kind; empty lists; the narrowest page; and the board's AI: the brief's card (the template, the brain's
/// wording, narrow), the suggestion chips (a summary, a duplicate, a retitle), the list's summary card, and the weekly
/// review's sheet at each step. Reduce motion is on, so nothing is caught mid-fade.
extension UIRenderTests {
    @MainActor
    func testTheIdeaBoard() throws {
        try Self.withoutMotion {
            let rig = PageRig()
            defer { rig.folder.remove() }
            let board = try Self.sampleBoard(rig)
            let model = rig.ideas(board, ai: BoardAssistant(board: board, brain: nil))
            let window = WindowModel(
                home: rig.home(board: board), settings: rig.settings(), help: HelpModel(keys: KeyNames()),
                board: model)
            window.show(.ideas)
            model.moveSelection(by: 1)
            Renderer.render(Self.window(window), "window-6-idea-board")
            Renderer.render(Self.window(window).background(Self.windowColour), "window-6-idea-board-dark", dark: true)
            Renderer.render(Self.smallestWindow(window), "window-6-idea-board-smallest")
            Renderer.render(
                Self.smallestWindow(window).background(Self.windowColour), "window-6-idea-board-smallest-dark",
                dark: true)
            Renderer.render(Self.page(model), "board-1-inbox")

            model.show(.today)
            // The brief's template, as the board's AI writes it without the brain.
            Renderer.render(Self.page(model), "board-2-today")
            Renderer.render(Self.page(model), "board-2-today-dark", dark: true)
            model.planning = true
            Renderer.render(Self.page(model), "board-3-today-plan-your-day")
            model.planning = false

            model.show(.upcoming)
            Renderer.render(Self.page(model), "board-4-upcoming")
            model.show(.ideas)
            Renderer.render(Self.page(model), "board-5-ideas-and-brainstorms")
            model.show(.done)
            Renderer.render(Self.page(model), "board-6-done-and-archive")

            model.query = "goa"
            Renderer.render(Self.page(model), "board-7-search")
            model.query = ""

            model.show(.anytime)
            let passport = try XCTUnwrap(board.items.first { $0.text == "Renew passport" })
            model.beginEdit(passport.id)
            Renderer.render(Self.page(model), "board-8-open-in-place")
            Renderer.render(Self.page(model), "board-8-open-in-place-dark", dark: true)
            let bank = try XCTUnwrap(board.items.first { $0.text == "Call the bank about the card" })
            model.show(.inbox)
            model.beginEdit(bank.id)
            Renderer.render(Self.page(model), "board-9-open-in-place-with-what-was-said")
            model.finishEdit(save: false)
            let call = try XCTUnwrap(board.items.first { $0.text == "Call mom" })
            model.show(.today)
            model.beginEdit(call.id)
            Renderer.render(Self.page(model), "board-18-open-in-place-with-a-due-time")
            model.finishEdit(save: false)

            model.show(.today)
            model.mode = .board
            Renderer.render(Self.page(model), "board-10-board-by-stage")
            Renderer.render(Self.page(model), "board-10-board-by-stage-dark", dark: true)
            model.show(.ideas)
            model.grouping = .kind
            Renderer.render(Self.page(model), "board-11-board-by-kind")
            model.mode = .list
            model.grouping = .stage

            let empty = rig.ideas(try rig.board())
            Renderer.render(Self.page(empty), "board-12-empty-today")
            empty.show(.inbox)
            Renderer.render(Self.page(empty), "board-13-empty-inbox")
            empty.filter = BoardFilter(pinnedOnly: true)
            empty.show(.anytime)
            Renderer.render(Self.page(empty), "board-14-empty-filtered")

            model.show(.inbox)
            Renderer.render(Self.page(model, width: Self.narrowest), "board-15-narrowest-window")
            model.show(.today)
            Renderer.render(Self.page(model, width: Self.narrowest), "board-16-narrowest-today")
            model.mode = .board
            Renderer.render(Self.page(model, width: Self.narrowest), "board-17-narrowest-board")
            model.mode = .list

            window.showBoard(.reminders)
            Renderer.render(Self.window(window), "window-6-idea-board-show-my-reminders")
            rig.runLater()
        }
    }

    /// The window's background, which a window drawn offscreen doesn't paint.
    private static var windowColour: Color { Color(nsColor: .windowBackgroundColor) }

    /// The page's width beside the window's sidebar at the window's smallest.
    @MainActor
    private static var narrowest: CGFloat { MainWindow.minimumSize.width - 220 }

    /// A board as it might be after a few days: notes said and typed waiting in the Inbox (one with the brain's
    /// suggestion), Today with a must-do and an overdue reminder, reminders later in the week, tasks, ideas and
    /// brainstorms, something for someday, and closed notes.
    @MainActor
    static func sampleBoard(_ rig: PageRig) throws -> BoardStore {
        let board = try rig.board()
        let at = { (text: String) in PageRig.date(text) }
        let goa = try board.capture(
            .ideas, "goa trip flights and hotel", due: nil,
            as: BoardCapture(source: .dictation, transcript: "goa trip flights and hotel"))
        try board.setSuggestion(
            goa.id, BoardSuggestion(kind: .task, stage: .today, split: ["Book Goa flights", "Book the hotel"]))
        try board.capture(
            .ideas, "Call the bank about the card", due: nil,
            as: BoardCapture(source: .voice, transcript: "hey jarvis note down call the bank about the card"))
        try board.capture(.ideas, "Podcast idea: chai and startups", due: nil, as: BoardCapture(source: .typed))

        try board.add(.reminders, "Pay the rent", due: at("2026-11-26 10:00"))
        try board.add(.reminders, "Call mom", due: at("2026-11-26 18:30"))
        let passport = try board.add(.todo, "Fill in the passport form")
        try board.moveToToday(passport.id, mustDo: true)
        try board.setPinned(passport.id, true)
        let gym = try board.add(.todo, "Gym, legs day")
        try board.moveToToday(gym.id)

        try board.add(.reminders, "Book the dentist for Thursday morning", due: at("2026-11-27 09:00"))
        try board.add(.reminders, "Stretch", due: at("2026-11-27 18:00"))
        try board.add(.reminders, "Car service", due: at("2026-11-30 11:00"))

        let renew = try board.add(.todo, "Renew passport")
        try board.setNotes(renew.id, "Photos from the studio on MG Road. Old passport and Aadhaar.")
        try board.add(.todo, "Buy stamps")
        try board.add(.todo, "Pay the electricity bill")
        let sitar = try board.add(.todo, "Learn the sitar")
        try board.setStage(sitar.id, .someday)
        let game = try board.add(.ideas, "A voice game for kids")
        try board.setNotes(game.id, "A quiz about Goa and its beaches for long drives")
        try board.setPinned(game.id, true)
        try board.add(.ideas, "Sticker pack of Indian street food")
        try board.add(.brainstorm, "Names for the app: Jarvis, Saathi, Dost")
        try board.add(.brainstorm, "Offline mode for the whole family")
        let plumber = try board.add(.todo, "Call the plumber")
        try board.setDone(plumber.id, true)
        let mug = try board.add(.ideas, "Mug with a Hindi pun")
        try board.archive(mug.id)
        return board
    }

    /// The page as the window shows it beside its sidebar, or `width` wide.
    @MainActor
    private static func page(_ model: BoardModel, width: CGFloat? = nil) -> some View {
        let shown: CGFloat = width ?? MainWindow.size.width - 230
        return BoardPage(model: model)
            .frame(width: shown, height: MainWindow.size.height)
            .background(Color(nsColor: .windowBackgroundColor))
    }

    /// The window's contents at its smallest.
    @MainActor
    private static func smallestWindow(_ model: WindowModel) -> some View {
        MainWindowView(model: model).frame(width: MainWindow.minimumSize.width, height: MainWindow.minimumSize.height)
    }
}
