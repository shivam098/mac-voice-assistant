import ApplicationServices
import VoiceAssistantCore
import XCTest
@testable import VoiceAssistantMac

/// What has the focus (C#'s `CheckFocusedField`, `DescribeFocus`), the text before the cursor, the end of the box's
/// text, and the default button, read from fake apps.
final class FocusTests: XCTestCase {
    private func element(_ role: String, subrole: String? = nil) -> FakeElement {
        FakeElement(role: role, subrole: subrole, frame: CGRect(x: 10, y: 10, width: 100, height: 20))
    }

    // MARK: checkFocusedField

    func testATextBoxIsSafeAndAPasswordBoxIsnt() {
        let rig = Rig()
        rig.front(focus: .textField())
        XCTAssertEqual(.safe, rig.desktop.checkFocusedField())

        let password = FakeElement.textField()
        password[kAXSubroleAttribute] = kAXSecureTextFieldSubrole
        rig.front(focus: password)
        XCTAssertEqual(.password, rig.desktop.checkFocusedField())
    }

    /// Nothing focused in a window that describes what's in it is a window with no box: the text would be lost, so it
    /// isn't text (the dictation goes to the idea board). A window showing only a few empty groups (Chromium-based
    /// apps until asked), an Electron app, and a question that gets no answer can't be told: they stay unknown.
    func testNothingFocusedIsNoTextUnlessItCantBeTold() {
        let rig = Rig()
        let window = rig.front()
        rig.workspace.front = rig.workspace.app(42)
        window.children = [FakeElement(role: kAXGroupRole)]
        XCTAssertEqual(.unknown, rig.desktop.checkFocusedField(), "a shallow window may just not be described yet")

        let pane = FakeElement(role: kAXSplitGroupRole)
        pane.children = (0..<12).map { _ in FakeElement(role: kAXButtonRole) }
        window.children = [pane]
        XCTAssertEqual(.notText, rig.desktop.checkFocusedField())

        rig.workspace.electronApps = [42]
        XCTAssertEqual(.unknown, rig.desktop.checkFocusedField())

        rig.workspace.electronApps = []
        rig.front(focus: .textField())
        rig.ax.answers = false
        XCTAssertEqual(.unknown, rig.desktop.checkFocusedField())
    }

    func testWhatPositivelyTakesNoTextIsNotText() {
        let rig = Rig()
        for role in [kAXButtonRole, kAXListRole, kAXTableRole, kAXOutlineRole, kAXRowRole, "AXLink", kAXMenuItemRole,
                     kAXRadioButtonRole, kAXCheckBoxRole, kAXImageRole, kAXTabGroupRole] {
            rig.front(focus: element(role))
            XCTAssertEqual(.notText, rig.desktop.checkFocusedField(), role)
        }
    }

    /// Documents, panes, custom controls, spreadsheet cells, terminals and editable pages still get the text.
    func testAnythingElseIsSafe() {
        let rig = Rig()
        let terminal = FakeElement.textArea(editable: false)
        let editablePage = element("AXWebArea")
        editablePage["AXEditableAncestor"] = editablePage
        // A window with the focus: apps that draw their own text area (some terminals) leave it there.
        for focused in [editablePage, element(kAXGroupRole), element(kAXCellRole), terminal, element(kAXWindowRole)] {
            rig.front(focus: focused)
            XCTAssertEqual(.safe, rig.desktop.checkFocusedField())
        }
    }

    /// A web page being read or a label takes no text: typing there would be lost.
    func testAPageBeingReadOrALabelTakesNoText() {
        let rig = Rig()
        for role in ["AXWebArea", kAXStaticTextRole] {
            rig.front(focus: element(role))
            XCTAssertEqual(.notText, rig.desktop.checkFocusedField(), role)
        }
    }

    func testTheDockTakesNoText() {
        let rig = Rig()
        rig.front(7, "com.apple.dock", "Dock", window: nil, focus: element(kAXDockItemRole))
        XCTAssertEqual(.notText, rig.desktop.checkFocusedField())
        rig.ax.focused = nil
        XCTAssertEqual(.notText, rig.desktop.checkFocusedField())
    }

    /// Finder's desktop is a "window" whose role is AXScrollArea: its icons take no text, renaming one does.
    func testFindersDesktopTakesNoTextButARenameDoes() {
        let rig = Rig()
        let desktop = FakeElement(pid: 8, role: kAXScrollAreaRole)
        let icons = FakeElement(pid: 8, role: kAXGroupRole)
        desktop.children = [icons]
        rig.front(8, "com.apple.finder", "Finder", window: desktop, focus: nil)
        rig.ax.focused = icons
        XCTAssertEqual(.notText, rig.desktop.checkFocusedField())

        let rename = FakeElement.textField(pid: 8)
        icons.children = [rename]
        rig.ax.focused = rename
        XCTAssertEqual(.safe, rig.desktop.checkFocusedField())

        // A Finder window is no desktop: there only what positively takes no text is.
        let window = FakeElement.window(pid: 8, title: "Documents", number: 81)
        rig.front(8, "com.apple.finder", "Finder", window: window, focus: element(kAXGroupRole))
        XCTAssertEqual(.safe, rig.desktop.checkFocusedField())
    }

    // MARK: Where the focus is read

    /// When the system-wide element answers that nothing has the focus, the app taking the keys is asked: some apps
    /// answer for themselves when the system-wide element doesn't (ThumbFreeMac's reader asks them too).
    func testAsksTheAppTakingTheKeysWhenTheSystemSaysNothingHasTheFocus() {
        let rig = Rig()
        let box = FakeElement.textField(name: "Message")
        box.holds("Hi", cursor: 1)
        rig.front(focus: box)
        rig.ax.focused = nil
        XCTAssertEqual(.unknown, rig.desktop.checkFocusedField())

        rig.ax.focusedApp?[kAXFocusedUIElementAttribute] = box
        XCTAssertEqual(.safe, rig.desktop.checkFocusedField())
        XCTAssertEqual(FocusInfo(name: "Message", editable: true, inPage: false), rig.desktop.describeFocus())
        XCTAssertEqual(CaretText(before: "H", caretKnown: true), rig.desktop.readTextBeforeCaret())
        XCTAssertEqual(true, rig.desktop.focusedTextEndsWithNonWhitespace())
    }

    /// A question that gets no answer stays unanswered (fail closed): the apps aren't asked instead.
    func testNoAnswerIsNotAskedElsewhere() {
        let rig = Rig()
        let box = FakeElement.textField(name: "Message")
        rig.front(focus: box)
        rig.ax.focusedApp?[kAXFocusedUIElementAttribute] = box
        rig.workspace.front = rig.workspace.app(42)
        rig.ax.focusAnswers = false
        XCTAssertEqual(.unknown, rig.desktop.checkFocusedField())
        XCTAssertNil(rig.desktop.describeFocus())
        XCTAssertNil(rig.desktop.readTextBeforeCaret())
        XCTAssertNil(rig.desktop.focusedTextEndsWithNonWhitespace())

        // Nothing has the focus, and the app taking the keys doesn't answer: the app in front isn't asked either.
        rig.ax.focusAnswers = true
        rig.ax.focused = nil
        let other = FakeElement.app(pid: 43)
        other[kAXFocusedUIElementAttribute] = FakeElement.textField(pid: 43, name: "Other")
        rig.ax.apps[43] = other
        rig.workspace.run(43, "com.example.Other", "Other")
        rig.workspace.front = rig.workspace.app(43)
        rig.ax.focusedApp?.answers = false
        XCTAssertNil(rig.desktop.describeFocus())
    }

    /// When the app taking the keys isn't known either, the app in front is asked; this app never is.
    func testAsksTheAppInFrontButNeverThisApp() throws {
        let rig = Rig()
        let box = FakeElement.textField(name: "Notes")
        rig.front(focus: box)
        rig.ax.focused = nil
        rig.ax.focusedApp = nil
        rig.ax.apps[42]?[kAXFocusedUIElementAttribute] = box
        XCTAssertNil(rig.desktop.describeFocus())

        rig.workspace.front = rig.workspace.app(42)
        XCTAssertEqual("Notes", rig.desktop.describeFocus()?.name)
        XCTAssertEqual(.safe, rig.desktop.checkFocusedField())

        let own = try XCTUnwrap(rig.ax.application(Rig.own) as? FakeElement)
        own[kAXFocusedUIElementAttribute] = FakeElement.textField(pid: Rig.own, name: "Own")
        rig.workspace.front = RunningApp(processIdentifier: Rig.own, bundleIdentifier: "com.example.VoiceAssistant")
        XCTAssertNil(rig.desktop.describeFocus())

        rig.workspace.front = rig.workspace.app(42)
        rig.ax.focusedApp = own
        XCTAssertNil(rig.desktop.describeFocus())
    }

    // MARK: describeFocus

    func testDescribesTheFocusedBox() {
        let rig = Rig()
        let page = FakeElement(role: "AXWebArea")
        let group = FakeElement(role: kAXGroupRole)
        let box = FakeElement.textField(name: "Search")
        page.children = [group]
        group.children = [box]
        let window = rig.front()
        window.children = [page]
        rig.ax.focused = box
        XCTAssertEqual(
            FocusInfo(name: "Search", editable: true, inPage: true, addressBar: false), rig.desktop.describeFocus())
    }

    /// Chromium's address bar says so in AXDOMClassList, in any language, and isn't in the page.
    func testRecognisesChromiumsAddressBar() {
        let rig = Rig()
        let omnibox = FakeElement.textField(name: "Adress- und Suchleiste")
        omnibox["AXDOMClassList"] = ["OmniboxViewViews"]
        rig.front(9, "com.google.Chrome", "Google Chrome", focus: omnibox)
        XCTAssertEqual(
            FocusInfo(name: "Adress- und Suchleiste", editable: true, inPage: false, addressBar: true),
            rig.desktop.describeFocus())
    }

    /// A name is the title, else the description, else the label's text, else the placeholder.
    func testNamesComeFromTitleDescriptionLabelOrPlaceholder() {
        let rig = Rig()
        let box = FakeElement.textField()
        rig.front(focus: box)
        box["AXPlaceholderValue"] = "Type a message"
        XCTAssertEqual("Type a message", rig.desktop.describeFocus()?.name)

        let label = FakeElement(role: kAXStaticTextRole)
        label[kAXValueAttribute] = "To:"
        box[kAXTitleUIElementAttribute] = label
        XCTAssertEqual("To:", rig.desktop.describeFocus()?.name)

        box[kAXDescriptionAttribute] = "Recipients"
        XCTAssertEqual("Recipients", rig.desktop.describeFocus()?.name)

        box[kAXTitleAttribute] = "To"
        XCTAssertEqual("To", rig.desktop.describeFocus()?.name)
    }

    func testNoFocusIsNoDescription() {
        let rig = Rig()
        rig.front()
        XCTAssertNil(rig.desktop.describeFocus())
        rig.front(focus: .textField())
        rig.ax.answers = false
        XCTAssertNil(rig.desktop.describeFocus())
    }

    // MARK: readTextBeforeCaret

    func testReadsTheTextBeforeTheCursor() {
        let rig = Rig()
        let box = FakeElement.textArea()
        box.holds("Hello world", cursor: 5)
        rig.front(focus: box)
        XCTAssertEqual(CaretText(before: "Hello", caretKnown: true), rig.desktop.readTextBeforeCaret())

        box.holds("Hello world", cursor: 5, selected: 3)
        XCTAssertEqual(
            CaretText(before: "Hello", caretKnown: true, hasSelection: true), rig.desktop.readTextBeforeCaret())
    }

    /// Without a cursor the whole text is read, the cursor taken to be at the end; without ranges, the value's start.
    func testWithoutACursorOrRangesTheValueIsRead() {
        let rig = Rig()
        let box = FakeElement.textArea()
        box.holds("Hello world", cursor: 5)
        box.givesRanges = false
        rig.front(focus: box)
        XCTAssertEqual(CaretText(before: "Hello", caretKnown: true), rig.desktop.readTextBeforeCaret())

        box.selection = nil
        XCTAssertEqual(CaretText(before: "Hello world", caretKnown: false), rig.desktop.readTextBeforeCaret())
    }

    /// At most the last 20,000 UTF-16 units (C#'s MaxChars), fetched on their own with one more; half an emoji cut at
    /// the start goes, where C# keeps it.
    func testReadsAtMostTheLast20000Units() {
        let rig = Rig()
        let box = FakeElement.textArea()
        box.holds(String(repeating: "a", count: 25_000))
        rig.front(focus: box)
        XCTAssertEqual(20_000, rig.desktop.readTextBeforeCaret()?.before.utf16.count)
        XCTAssertEqual(4_999, rig.ax.rangesRead.last?.location)
        XCTAssertEqual(20_001, rig.ax.rangesRead.last?.length)

        box.holds("x😀" + String(repeating: "b", count: 19_999))
        XCTAssertEqual(String(repeating: "b", count: 19_999), rig.desktop.readTextBeforeCaret()?.before)
    }

    func testPasswordsAndReadOnlyText() {
        let rig = Rig()
        let password = FakeElement.textField()
        password[kAXSubroleAttribute] = kAXSecureTextFieldSubrole
        password.holds("secret")
        rig.front(focus: password)
        XCTAssertNil(rig.desktop.readTextBeforeCaret())

        let output = FakeElement.textArea(editable: false)
        output.holds("$ ls")
        rig.front(focus: output)
        XCTAssertEqual(CaretText(before: "$ ls", caretKnown: true, editable: false), rig.desktop.readTextBeforeCaret())

        rig.ax.focused = nil
        XCTAssertNil(rig.desktop.readTextBeforeCaret())
    }

    /// A web page's editor whose value can't be set takes text all the same (AXEditableAncestor).
    func testAWebEditorIsEditable() {
        let rig = Rig()
        let editor = FakeElement.textArea(editable: false)
        editor["AXEditableAncestor"] = editor
        editor.holds("Dear Sam")
        rig.front(focus: editor)
        XCTAssertEqual(true, rig.readTextEditable())
    }

    // MARK: focusedTextEndsWithNonWhitespace

    /// The end of the box's whole text (C#'s `HasTrailingText` reads the ValuePattern's value), wherever the cursor is,
    /// read on its own.
    func testTellsWhetherTheTextEndsInAWord() {
        let rig = Rig()
        let box = FakeElement.textField()
        rig.front(focus: box)
        for (text, ends) in [("Hello", true), ("Hello ", false), ("", false), ("Hi 😀", true), ("a\n", false)] {
            box.holds(text, cursor: 0)
            XCTAssertEqual(ends, rig.desktop.focusedTextEndsWithNonWhitespace(), text)
        }

        box.holds("Hello world")
        rig.ax.rangesRead.removeAll()
        _ = rig.desktop.focusedTextEndsWithNonWhitespace()
        XCTAssertEqual([9], rig.ax.rangesRead.map(\.location))
        XCTAssertEqual([2], rig.ax.rangesRead.map(\.length))

        box.givesRanges = false
        XCTAssertEqual(true, rig.desktop.focusedTextEndsWithNonWhitespace())
    }

    func testUnknownForPasswordsAndControlsWithoutText() {
        let rig = Rig()
        let password = FakeElement.textField()
        password[kAXSubroleAttribute] = kAXSecureTextFieldSubrole
        password.holds("secret")
        rig.front(focus: password)
        XCTAssertNil(rig.desktop.focusedTextEndsWithNonWhitespace())

        rig.front(focus: element(kAXButtonRole))
        XCTAssertNil(rig.desktop.focusedTextEndsWithNonWhitespace())
    }

    // MARK: dictationTarget

    /// The text selected in the focused box, which a rewrite replaces: what the app says is selected, else the
    /// selected range of its text; none with nothing selected, and never from a password box.
    func testTheSelectedTextIsReadButNeverFromAPasswordBox() {
        let rig = Rig()
        let notes = FakeElement.textArea()
        notes.holds("Shopping\nMilk and eggs", cursor: 9, selected: 4)
        rig.front(focus: notes)
        XCTAssertEqual(rig.desktop.selectedText(), "Milk")

        notes[kAXSelectedTextAttribute] = "Milk and"
        XCTAssertEqual(rig.desktop.selectedText(), "Milk and")

        let field = FakeElement.textField()
        field.holds("Hello")
        rig.front(focus: field)
        XCTAssertNil(rig.desktop.selectedText())

        let password = FakeElement.textField()
        password[kAXSubroleAttribute] = kAXSecureTextFieldSubrole
        password.holds("secret", cursor: 0, selected: 6)
        password[kAXSelectedTextAttribute] = "secret"
        rig.front(focus: password)
        XCTAssertNil(rig.desktop.selectedText())
    }

    /// Live typing types into the box that had the focus when the dictation started: that same element, not another
    /// box, and not nothing.
    func testTheBoxADictationStartedInIsToldApartFromAnother() {
        let rig = Rig()
        let notes = FakeElement.textArea()
        rig.front(focus: notes)
        let box = rig.desktop.focusedBox()
        XCTAssertTrue(box === notes)
        XCTAssertEqual(rig.desktop.isStillFocused(notes), true)

        rig.front(focus: FakeElement.textField())
        XCTAssertEqual(rig.desktop.isStillFocused(notes), false)

        rig.front()
        XCTAssertEqual(rig.desktop.isStillFocused(notes), false, "nothing has the focus")
    }

    /// The box as dictation's smart formatting reads it, by ThumbFreeMac's `FocusedField` rules: a text area takes
    /// line breaks, a text field doesn't, other roles don't say; a search field, or a box whose label or identifier
    /// says "search" (browsers' address bars), is a search box; with the text before the cursor.
    func testTheDictationTargetSaysWhatKindOfBoxHasTheFocus() {
        let rig = Rig()
        let notes = FakeElement.textArea()
        notes.holds("Shopping\nMilk", cursor: 9)
        rig.front(focus: notes)
        XCTAssertEqual(DictationTarget(multiLine: true, textBefore: "Shopping\n"), rig.desktop.dictationTarget())

        let subject = FakeElement.textField(name: "Subject")
        subject.holds("Re: ")
        rig.front(focus: subject)
        XCTAssertEqual(DictationTarget(multiLine: false, textBefore: "Re: "), rig.desktop.dictationTarget())

        rig.front(focus: element("AXWebArea"))
        XCTAssertEqual(DictationTarget(multiLine: nil), rig.desktop.dictationTarget())

        let searchField = element(kAXTextFieldRole, subrole: kAXSearchFieldSubrole)
        let omnibox = FakeElement.textField(name: "Address and search bar")
        let safari = FakeElement.textField()
        safari["AXIdentifier"] = "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD"
        let googleBox = FakeElement.textArea()
        googleBox["AXPlaceholderValue"] = "Search"
        for box in [searchField, omnibox, safari, googleBox] {
            rig.front(focus: box)
            XCTAssertEqual(
                DictationTarget(multiLine: false, search: true), rig.desktop.dictationTarget(), "\(box.attributes)")
        }
    }

    /// Email layout's apps, as ThumbFree tells them (`FieldRules`): an email app by its bundle identifier, or a browser
    /// whose window's title names a webmail, but not its search box. A password box gives nothing.
    func testTheDictationTargetIsAnEmailInMailAndWebmailButNotInAPasswordBox() {
        let rig = Rig()
        rig.front(43, "com.apple.mail", "Mail", focus: FakeElement(pid: 43, role: "AXWebArea"))
        XCTAssertEqual(DictationTarget(multiLine: nil, email: true), rig.desktop.dictationTarget())

        let gmail = FakeElement.window(pid: 44, title: "Inbox (3) - shivam@example.com - Gmail", number: 440)
        let compose = FakeElement.textArea(pid: 44, name: "Message Body")
        rig.front(44, "com.google.Chrome", "Google Chrome", window: gmail, focus: compose)
        XCTAssertEqual(true, rig.desktop.dictationTarget()?.email)
        let search = FakeElement.textField(pid: 44, name: "Search mail")
        rig.front(44, "com.google.Chrome", "Google Chrome", window: gmail, focus: search)
        XCTAssertEqual(DictationTarget(multiLine: false, search: true), rig.desktop.dictationTarget())

        rig.front(45, "com.apple.TextEdit", "TextEdit", window: .window(pid: 45, title: "Gmail notes", number: 450),
                  focus: .textArea(pid: 45))
        XCTAssertEqual(false, rig.desktop.dictationTarget()?.email, "not a browser")

        let password = FakeElement.textField()
        password[kAXSubroleAttribute] = kAXSecureTextFieldSubrole
        rig.front(focus: password)
        XCTAssertNil(rig.desktop.dictationTarget())
    }

    /// Chat apps (by bundle identifier, or a browser whose title names a chat site) and developer apps (editors,
    /// terminals, JetBrains' IDEs).
    func testTheDictationTargetKnowsChatAndDeveloperApps() {
        let rig = Rig()
        rig.front(46, "com.tinyspeck.slackmacgap", "Slack", focus: FakeElement.textArea(pid: 46))
        XCTAssertEqual(DictationTarget(multiLine: true, chat: true), rig.desktop.dictationTarget())

        let slack = FakeElement.window(pid: 47, title: "general (Channel) - Acme - Slack", number: 470)
        rig.front(47, "com.google.Chrome", "Google Chrome", window: slack, focus: FakeElement.textArea(pid: 47))
        XCTAssertEqual(true, rig.desktop.dictationTarget()?.chat)

        rig.front(48, "com.microsoft.VSCode", "Code", focus: FakeElement.textArea(pid: 48))
        XCTAssertEqual(DictationTarget(multiLine: true, code: true), rig.desktop.dictationTarget())
        rig.front(49, "com.jetbrains.intellij", "IntelliJ IDEA", focus: FakeElement.textArea(pid: 49))
        XCTAssertEqual(true, rig.desktop.dictationTarget()?.code)
        rig.front(50, "com.apple.TextEdit", "TextEdit", focus: FakeElement.textArea(pid: 50))
        XCTAssertEqual(DictationTarget(multiLine: true), rig.desktop.dictationTarget())
    }

    // MARK: describeDefaultButton

    func testReadsTheWindowsDefaultButton() {
        let rig = Rig()
        let window = rig.front(focus: .textField())
        XCTAssertEqual(.noButton, rig.desktop.describeDefaultButton())

        let erase = element(kAXButtonRole)
        erase[kAXTitleAttribute] = "Erase"
        window[kAXDefaultButtonAttribute] = erase
        XCTAssertEqual(.named("Erase"), rig.desktop.describeDefaultButton())

        // A button that says nothing: its name couldn't be read, which counts as unknown.
        erase[kAXTitleAttribute] = nil
        XCTAssertEqual(.named(""), rig.desktop.describeDefaultButton())
    }

    /// Return goes to a sheet while it's open: the focus's sheet, or the sheet on the focus's window, or with nothing
    /// focused the sheet on the app's window. A sheet whose default button can't be read (the save panel's buttons are
    /// another process's) is unknown.
    func testASheetsDefaultButtonIsTheOneReturnPresses() {
        let rig = Rig()
        let window = rig.front()
        let send = element(kAXButtonRole)
        send[kAXTitleAttribute] = "Send"
        window[kAXDefaultButtonAttribute] = send
        let sheet = FakeElement(role: kAXSheetRole)
        let delete = element(kAXButtonRole)
        delete[kAXTitleAttribute] = "Delete"
        sheet[kAXDefaultButtonAttribute] = delete
        let field = FakeElement.textField()
        let behind = FakeElement.textField()
        sheet.children = [field, delete]
        window.children = [behind, sheet]
        XCTAssertEqual(.named("Delete"), rig.desktop.describeDefaultButton())

        rig.ax.focused = field
        XCTAssertEqual(.named("Delete"), rig.desktop.describeDefaultButton())

        rig.ax.focused = behind
        XCTAssertEqual(.named("Delete"), rig.desktop.describeDefaultButton())

        sheet[kAXDefaultButtonAttribute] = nil
        XCTAssertEqual(.unknown, rig.desktop.describeDefaultButton())
    }

    func testUnknownWhenTheWindowCantBeTold() {
        let rig = Rig()
        rig.front(focus: .textField())
        rig.ax.answers = false
        XCTAssertEqual(.unknown, rig.desktop.describeDefaultButton())

        rig.ax.answers = true
        rig.ax.focusedApp = nil
        rig.ax.focused = nil
        XCTAssertEqual(.unknown, rig.desktop.describeDefaultButton())
    }

    func testAnAppWithoutAWindowHasNoDefaultButton() {
        let rig = Rig()
        rig.front()
        rig.ax.focusedApp?[kAXFocusedWindowAttribute] = nil
        XCTAssertEqual(.noButton, rig.desktop.describeDefaultButton())
    }
}

extension Rig {
    /// Whether the text before the cursor counts as editable.
    func readTextEditable() -> Bool? { desktop.readTextBeforeCaret()?.editable }
}
