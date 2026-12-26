import AppKit
import Testing
@testable import Tinycast

extension NotesSuite.NotesEditorTests {
    @Test(arguments: [false, true])
    func vimKeysEditThroughPerformEditUndoAndRedo(rendering: Bool) throws {
        let editor = try EditorFixture(
            source: "alpha beta", rendering: rendering, id: "VimKeys.md", vim: true)
        editor.caret(at: 0)

        try editor.press("d")
        try editor.press("w")

        #expect(editor.text.string == "beta")
        #expect(editor.changes.sources == ["beta"])
        #expect(editor.text.vimMode == .normal)
        #expect(editor.undo.canUndo)

        try editor.press("u")
        #expect(editor.text.string == "alpha beta")
        #expect(editor.changes.sources.last == "alpha beta")

        try editor.press("r", modifiers: [.control])
        #expect(editor.text.string == "beta")
        #expect(editor.changes.sources.last == "beta")
    }

    @Test func vimInsertModeReportsModesAndEscapesBeforeThePanel() throws {
        let editor = try EditorFixture(
            source: "abc", rendering: true, id: "VimInsert.md", vim: true)
        editor.caret(at: 3)

        try editor.press("a")
        #expect(editor.text.vimMode == .insert)
        #expect(editor.changes.vimModes == [.insert])

        editor.type("!")
        #expect(editor.text.string == "abc!")
        #expect(editor.changes.sources.last == "abc!")

        #expect(editor.text.handleVimEscape())
        #expect(editor.text.vimMode == .normal)
        #expect(editor.text.selectedRange() == NSRange(location: 3, length: 0))
        #expect(editor.changes.vimModes == [.insert, .normal])
        #expect(!editor.text.handleVimEscape())
    }

    @Test func vimEscapeCancelsPendingNormalAndVisualBeforeHidingThePanel() throws {
        let editor = try EditorFixture(
            source: "one two", id: "VimEscape.md", vim: true)
        editor.caret(at: 0)

        try editor.press("d")
        #expect(editor.text.handleVimEscape())
        #expect(editor.text.vimMode == .normal)
        #expect(editor.text.string == "one two")
        #expect(!editor.text.handleVimEscape())

        try editor.press("v")
        #expect(editor.text.vimMode == .visual)
        #expect(editor.changes.vimModes.last == .visual)
        #expect(editor.text.selectedRange() == NSRange(location: 0, length: 1))

        #expect(editor.text.handleVimEscape())
        #expect(editor.text.vimMode == .normal)
        #expect(editor.changes.vimModes.last == .normal)
    }

    @Test func vimVisualYanksPastesAndWordObjectsShareTheUndoStack() throws {
        let lines = try EditorFixture(
            source: "one\ntwo\nthree", id: "VimVisual.md", vim: true)
        lines.caret(at: 0)

        try lines.press("V")
        try lines.press("j")
        try lines.press("y")
        #expect(lines.text.vimMode == .normal)

        try lines.press("p")
        let pasted = "one\none\ntwo\ntwo\nthree"
        #expect(lines.text.string == pasted)
        #expect(lines.changes.sources.last == pasted)

        try lines.press("u")
        #expect(lines.text.string == "one\ntwo\nthree")

        let words = try EditorFixture(
            source: "alpha beta gamma", id: "VimWords.md", vim: true)
        words.caret(at: 6)
        try words.press("d")
        try words.press("i")
        try words.press("w")
        #expect(words.text.string == "alpha  gamma")
        #expect(words.text.selectedRange() == NSRange(location: 6, length: 0))
        words.undo.undo()
        #expect(words.text.string == "alpha beta gamma")
    }

    @Test func vimTogglingAndInstallingNotesResetModesButKeepYanks() throws {
        let editor = try EditorFixture(
            source: "one\ntwo", id: "VimReset.md", vim: true)
        editor.caret(at: 0)
        try editor.press("y")
        try editor.press("y")
        try editor.press("i")
        #expect(editor.text.vimMode == .insert)

        editor.install(source: "uno\ndos", id: "VimNext.md", epoch: 2)
        #expect(editor.text.string == "uno\ndos")
        #expect(editor.text.vimMode == .normal)
        #expect(editor.changes.vimModes.last == .normal)

        try editor.press("P")
        #expect(editor.text.string == "one\nuno\ndos")
        #expect(editor.changes.sources.last == "one\nuno\ndos")

        try editor.press("v")
        #expect(editor.text.vimMode == .visual)
        editor.text.setVimMode(false)
        #expect(editor.text.vimMode == .normal)
        #expect(editor.changes.vimModes.last == .normal)
        editor.text.setVimMode(true)
        #expect(editor.text.vimMode == .normal)
    }

    @Test func vimOffLeavesModesNormalAndEscapeToThePanel() throws {
        let editor = try EditorFixture(source: "abc", id: "VimOff.md")
        #expect(editor.text.vimMode == .normal)
        #expect(!editor.text.handleVimEscape())

        editor.text.setVimMode(true)
        try editor.press("v")
        #expect(editor.text.vimMode == .visual)
        editor.text.setVimMode(false)
        #expect(editor.text.vimMode == .normal)
        #expect(!editor.text.handleVimEscape())
    }

    @Test(arguments: [true, false])
    func vimEditsPreserveTheRawMarkdownSourceAndRenderedStyling(rendering: Bool) throws {
        let source = "plain **bold** text"
        let editor = try EditorFixture(
            source: source, rendering: rendering, id: "VimMarkdown.md", vim: true)
        editor.caret(at: 0)

        try editor.press("$")
        try editor.press("a")
        editor.type("!")

        #expect(editor.text.string == source + "!")
        #expect(editor.changes.sources.last == source + "!")
        #expect(editor.text.handleVimEscape())
        if rendering {
            let bold = try editor.range(of: "bold").location
            let font = try #require(editor.font(at: bold))
            #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
        }

        editor.undo.undo()
        #expect(editor.text.string == source)
        #expect(editor.changes.sources.last == source)
    }
}

extension EditorFixture {
    func press(
        _ characters: String, code: Int = 0, modifiers: NSEvent.ModifierFlags = []
    ) throws {
        text.keyDown(with: try key(characters, code: code, modifiers: modifiers))
    }
}
