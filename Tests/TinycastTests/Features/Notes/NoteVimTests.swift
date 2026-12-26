import Foundation
import Testing
@testable import Tinycast

extension NotesSuite {
    @Suite("Vim")
    struct NoteVimTests {
        private struct Session {
            var vim = NoteVim()
            var text: String
            var selection: NSRange

            init(_ text: String, caret: Int = 0) {
                self.text = text
                selection = NSRange(location: caret, length: 0)
            }

            mutating func send(_ keys: String) {
                for character in keys {
                    send(.character(character))
                }
            }

            mutating func send(_ key: NoteVimKey) {
                let outcome = vim.handle(key, source: text, selection: selection)
                guard outcome.handled else { return }
                let ns = text as NSString
                for action in outcome.actions {
                    switch action {
                    case .edit(let plan):
                        precondition(
                            plan.range.location >= 0
                                && NSMaxRange(plan.range) <= ns.length,
                            "Invalid edit range \(plan.range) for \(text.debugDescription)")
                        text = ns.replacingCharacters(in: plan.range, with: plan.replacement)
                        selection = plan.selection
                    case .select(let range):
                        selection = range
                    case .undo, .redo:
                        break
                    }
                }
            }

            mutating func reset() {
                vim.reset()
            }
        }

        @Test(
            arguments: [
                ("abc def", 0, "w", 4),
                ("abc def", 4, "b", 0),
                ("foo-bar baz", 0, "W", 8),
                ("foo-bar baz", 8, "B", 0),
                ("abc def", 0, "e", 2),
                ("foo-bar baz", 0, "E", 6),
                ("one\ntwo\nthree", 13, "gg", 0),
                ("one\ntwo\nthree", 13, "2gg", 4),
                ("one\ntwo\nthree", 0, "G", 8),
                ("one\ntwo\nthree", 0, "2G", 4),
                ("one\ntwo", 0, "$", 2),
                ("one\ntwo\nthree", 0, "2$", 6),
                ("one\ntwo", 5, "0", 4),
                ("one\n  two\nthree", 0, "j^", 6),
                ("abcd\nx\nabcd", 2, "j", 5),
                ("abcd\nx\nabcd", 2, "jj", 9),
                ("abc", 0, "h", 0),
                ("abc", 0, "l", 1),
                ("abc\n", 2, "e", 2),
                ("abc", 0, " ", 1)
            ] as [(String, Int, String, Int)])
        func motionsMoveTheCaret(source: String, caret: Int, keys: String, target: Int) {
            var session = Session(source, caret: caret)
            session.send(keys)
            #expect(session.selection == NSRange(location: target, length: 0))
        }

        @Test(
            arguments: [
                ("abc def", 0, "dw", "def", 0),
                ("abc def", 4, "dw", "abc ", 3),
                ("a b c d", 0, "d2w", "c d", 0),
                ("abc def", 4, "db", "def", 0),
                ("abc def", 0, "de", " def", 0),
                ("abc def", 2, "d$", "ab", 1),
                ("abc def", 4, "d0", "def", 0),
                ("  abc", 4, "d^", "  c", 2),
                ("one\ntwo\nthree", 4, "dd", "one\nthree", 4),
                ("one\ntwo\nthree", 8, "dd", "one\ntwo", 4),
                ("one\ntwo\nthree", 0, "dd", "two\nthree", 0),
                ("one\ntwo\nthree", 0, "2dd", "three", 0),
                ("one\ntwo\nthree", 4, "dj", "one", 0),
                ("one\ntwo\nthree", 4, "dk", "three", 0),
                ("one\ntwo\nthree", 4, "dG", "one", 0),
                ("one\ntwo\nthree", 4, "dgg", "three", 0),
                ("abc", 1, "D", "a", 0),
                ("abc", 2, "D", "ab", 1),
                ("abc\n", 4, "D", "abc\n", 4),
                ("abc", 2, "x", "ab", 1),
                ("abc", 1, "X", "bc", 0),
                ("a b c", 0, "2x", "b c", 0),
                ("abcd", 3, "3X", "d", 0),
                ("a\n\nb", 2, "x", "a\n\nb", 2)
            ] as [(String, Int, String, String, Int)])
        func operatorsEditTextAndClampTheCaret(
            source: String, caret: Int, keys: String, text: String, target: Int
        ) {
            var session = Session(source, caret: caret)
            session.send(keys)
            #expect(session.text == text)
            #expect(session.selection == NSRange(location: target, length: 0))
            #expect(session.vim.mode == .normal)
        }

        @Test(
            arguments: [
                ("foo bar baz", 5, "diw", "foo  baz", 4),
                ("foo bar baz", 5, "daw", "foo baz", 4),
                ("foo-bar baz", 0, "diW", " baz", 0),
                ("foo-bar baz", 0, "daW", "baz", 0),
                ("a b c", 2, "daw", "a c", 2),
                ("a...b", 1, "diw", "ab", 1),
                ("foo   bar", 4, "diw", "foobar", 3)
            ] as [(String, Int, String, String, Int)])
        func wordTextObjectsDeleteInsideOrAround(
            source: String, caret: Int, keys: String, text: String, target: Int
        ) {
            var session = Session(source, caret: caret)
            session.send(keys)
            #expect(session.text == text)
            #expect(session.selection == NSRange(location: target, length: 0))
        }

        @Test func insertCommandsSelectTheirInsertionPointAndEnterInsertMode() {
            var i = Session("abc", caret: 1)
            i.send("i")
            #expect(i.vim.mode == .insert)
            #expect(i.selection == NSRange(location: 1, length: 0))
            i.send(.escape)
            #expect(i.vim.mode == .normal)
            #expect(i.selection == NSRange(location: 1, length: 0))

            var a = Session("abc", caret: 1)
            a.send("a")
            #expect(a.selection == NSRange(location: 2, length: 0))
            a.send(.escape)
            #expect(a.selection == NSRange(location: 1, length: 0))

            var I = Session("  abc", caret: 0)
            I.send("I")
            #expect(I.selection == NSRange(location: 2, length: 0))
            I.send(.escape)
            #expect(I.selection == NSRange(location: 2, length: 0))

            var A = Session("abc", caret: 0)
            A.send("A")
            #expect(A.selection == NSRange(location: 3, length: 0))
            A.send(.escape)
            #expect(A.selection == NSRange(location: 2, length: 0))

            var o = Session("a\nb", caret: 0)
            o.send("o")
            #expect(o.text == "a\n\nb")
            #expect(o.selection == NSRange(location: 2, length: 0))
            #expect(o.vim.mode == .insert)
            o.send(.escape)
            #expect(o.vim.mode == .normal)

            var lastLine = Session("abc", caret: 0)
            lastLine.send("o")
            #expect(lastLine.text == "abc\n")
            #expect(lastLine.selection == NSRange(location: 4, length: 0))

            var O = Session("a\nb", caret: 2)
            O.send("O")
            #expect(O.text == "a\n\nb")
            #expect(O.selection == NSRange(location: 2, length: 0))

            var crlf = Session("abc\r\ndef", caret: 0)
            crlf.send("o")
            #expect(crlf.text == "abc\r\n\r\ndef")
            #expect(crlf.selection == NSRange(location: 5, length: 0))
        }

        @Test func escapingInsertLeavesTheCaretOnTheTypedCharacter() {
            var typed = Session("abc", caret: 0)
            typed.send("i")
            typed.text = "aXbc"
            typed.selection = NSRange(location: 2, length: 0)
            typed.send(.escape)
            #expect(typed.selection == NSRange(location: 1, length: 0))

            var appended = Session("abc", caret: 1)
            appended.send("a")
            appended.text = "abXc"
            appended.selection = NSRange(location: 3, length: 0)
            appended.send(.escape)
            #expect(appended.selection == NSRange(location: 2, length: 0))
        }

        @Test(
            arguments: [
                ("abc def", 4, "cw", "abc ", 4),
                ("foo-bar baz", 0, "cW", " baz", 0),
                ("foo bar baz", 5, "ciw", "foo  baz", 4),
                ("abc", 1, "s", "ac", 1),
                ("one\ntwo", 0, "S", "\ntwo", 0),
                ("abc", 1, "C", "a", 1),
                ("one\ntwo", 0, "cc", "\ntwo", 0),
                ("abcd", 0, "vlc", "cd", 0)
            ] as [(String, Int, String, String, Int)])
        func changesEnterInsertModeAndLeaveTheCaretAtTheChange(
            source: String, caret: Int, keys: String, text: String, target: Int
        ) {
            var session = Session(source, caret: caret)
            session.send(keys)
            #expect(session.text == text)
            #expect(session.selection == NSRange(location: target, length: 0))
            #expect(session.vim.mode == .insert)
        }

        @Test(
            arguments: [
                ("abc", 1, "rX", "aXc", 1),
                ("abcdef", 1, "3rX", "aXXXef", 3),
                ("abc", 2, "rX", "abX", 2)
            ] as [(String, Int, String, String, Int)])
        func replaceChangesCharactersWithoutEnteringInsertMode(
            source: String, caret: Int, keys: String, text: String, target: Int
        ) {
            var session = Session(source, caret: caret)
            session.send(keys)
            #expect(session.text == text)
            #expect(session.selection == NSRange(location: target, length: 0))
            #expect(session.vim.mode == .normal)
        }

        @Test(
            arguments: [
                ("abc", 0, "Yp", "abc\nabc", 4),
                ("abc\ndef", 0, "yyjp", "abc\ndef\nabc", 8),
                ("abc\ndef", 4, "yyP", "abc\ndef\ndef", 4),
                ("abc", 0, "ylp", "aabc", 1),
                ("abc", 1, "ylP", "abbc", 1),
                ("abc def", 0, "dwp", "dabc ef", 4),
                ("abc def ghi", 0, "2ywp", "aabc def bc def ghi", 8)
            ] as [(String, Int, String, String, Int)])
        func pasteUsesTheYankRegisterAndPlacesTheCaret(
            source: String, caret: Int, keys: String, text: String, target: Int
        ) {
            var session = Session(source, caret: caret)
            session.send(keys)
            #expect(session.text == text)
            #expect(session.selection == NSRange(location: target, length: 0))
            #expect(session.vim.mode == .normal)
        }

        @Test(
            arguments: [
                ("abc\ndef", 0, "J", "abc def", 3),
                ("a\nb\nc\nd", 0, "3J", "a b c\nd", 1),
                ("abc\n\ndef", 0, "2J", "abc\ndef", 2)
            ] as [(String, Int, String, String, Int)])
        func joinLinesMergesTrimmedFollowingLines(
            source: String, caret: Int, keys: String, text: String, target: Int
        ) {
            var session = Session(source, caret: caret)
            session.send(keys)
            #expect(session.text == text)
            #expect(session.selection == NSRange(location: target, length: 0))
        }

        @Test func resetReturnsToNormalAndKeepsTheYankRegister() {
            var session = Session("one\ntwo", caret: 0)
            session.send("yy")
            session.send("i")
            #expect(session.vim.mode == .insert)
            session.reset()
            #expect(session.vim.mode == .normal)
            #expect(!session.vim.hasPendingInput)
            session.text = "new"
            session.selection = NSRange(location: 0, length: 0)
            session.send("p")
            #expect(session.text == "new\none")
            #expect(session.selection == NSRange(location: 4, length: 0))
        }

        @Test func visualModeSelectsAndEditsCharacters() {
            var delete = Session("abcd")
            delete.send("vl")
            #expect(delete.vim.mode == .visual)
            #expect(delete.selection == NSRange(location: 0, length: 2))
            delete.send("d")
            #expect(delete.text == "cd")
            #expect(delete.selection == NSRange(location: 0, length: 0))
            #expect(delete.vim.mode == .normal)

            var change = Session("abcd")
            change.send("vlc")
            #expect(change.text == "cd")
            #expect(change.selection == NSRange(location: 0, length: 0))
            #expect(change.vim.mode == .insert)

            var yank = Session("abcd")
            yank.send("vly")
            #expect(yank.vim.mode == .normal)
            #expect(yank.selection == NSRange(location: 0, length: 0))
            yank.selection = NSRange(location: 2, length: 0)
            yank.send("p")
            #expect(yank.text == "abcabd")

            var paste = Session("abcd")
            paste.send("ylvlp")
            #expect(paste.text == "acd")
            #expect(paste.selection == NSRange(location: 0, length: 0))

            var swap = Session("abcd", caret: 1)
            swap.send("vlo")
            #expect(swap.selection == NSRange(location: 1, length: 2))
            swap.send("h")
            #expect(swap.selection == NSRange(location: 0, length: 3))

            var escape = Session("abcd")
            escape.send("vl")
            escape.send(.escape)
            #expect(escape.vim.mode == .normal)
            #expect(escape.selection == NSRange(location: 1, length: 0))
        }

        @Test func visualLineSelectsWholeLinesAndPastesLinewiseRegisters() {
            var select = Session("one\ntwo\nthree", caret: 0)
            select.send("Vj")
            #expect(select.vim.mode == .visualLine)
            #expect(select.selection == NSRange(location: 0, length: 8))
            select.send("y")
            #expect(select.vim.mode == .normal)
            #expect(select.selection == NSRange(location: 0, length: 0))
            select.send("p")
            #expect(select.text == "one\none\ntwo\ntwo\nthree")
            #expect(select.selection == NSRange(location: 4, length: 0))

            var delete = Session("one\ntwo\nthree", caret: 4)
            delete.send("Vjd")
            #expect(delete.text == "one")
            #expect(delete.vim.mode == .normal)

            var replace = Session("one\ntwo", caret: 0)
            replace.send("yyjVp")
            #expect(replace.text == "one\none\n")
            #expect(replace.selection == NSRange(location: 4, length: 0))
            #expect(replace.vim.mode == .normal)

            var charwise = Session("one\ntwo\nthree", caret: 0)
            charwise.send("yljVp")
            #expect(charwise.text == "one\no\nthree")
            #expect(charwise.selection == NSRange(location: 4, length: 0))

            var lastLine = Session("one\ntwo", caret: 0)
            lastLine.send("yyjVp")
            #expect(lastLine.text == "one\none\n")
            #expect(lastLine.selection == NSRange(location: 4, length: 0))

            var lastLineCharwise = Session("one\ntwo", caret: 0)
            lastLineCharwise.send("yljVp")
            #expect(lastLineCharwise.text == "one\no")
            #expect(lastLineCharwise.selection == NSRange(location: 4, length: 0))
        }

        @Test func escapeCancelsPendingInputAndPassesThroughInNormalMode() {
            var session = Session("abc def")
            let idle = session.vim.handle(.escape, source: session.text, selection: session.selection)
            #expect(!idle.handled)
            #expect(session.vim.mode == .normal)

            _ = session.vim.handle(
                .character("d"), source: session.text, selection: session.selection)
            let cancel = session.vim.handle(.escape, source: session.text, selection: session.selection)
            #expect(cancel.handled)
            #expect(cancel.actions.isEmpty)
            #expect(!session.vim.hasPendingInput)

            session.send("i")
            let insertEscape = session.vim.handle(
                .escape, source: session.text, selection: session.selection)
            #expect(insertEscape.handled)
            #expect(session.vim.mode == .normal)

            session.send("i")
            let controlBracket = session.vim.handle(
                .control("["), source: session.text, selection: session.selection)
            #expect(controlBracket.handled)
            #expect(session.vim.mode == .normal)
        }

        @Test func undoAndRedoAreModelActionsAndRedoClearsPendingInput() {
            var session = Session("abc")
            let undo = session.vim.handle(.character("u"), source: session.text, selection: session.selection)
            #expect(undo.handled)
            #expect(undo.actions == [.undo])

            session.send("d")
            let redo = session.vim.handle(
                .control("r"), source: session.text, selection: session.selection)
            #expect(redo.handled)
            #expect(redo.actions == [.redo])
            #expect(session.vim.mode == .normal)
            #expect(!session.vim.hasPendingInput)
        }

        @Test func unicodeMotionsAndEditsUseWholeGraphemes() {
            let emoji = "🧑🏽‍💻"
            var move = Session("a\(emoji)b")
            move.send("l")
            #expect(move.selection == NSRange(location: 1, length: 0))
            move.send("l")
            #expect(move.selection == NSRange(location: 1 + emoji.utf16.count, length: 0))

            var delete = Session("a\(emoji)b", caret: 1)
            delete.send("x")
            #expect(delete.text == "ab")
            #expect(delete.selection == NSRange(location: 1, length: 0))

            var replace = Session("a\(emoji)b", caret: 1)
            replace.send("rX")
            #expect(replace.text == "aXb")

            var combining = Session("ae\u{301}b", caret: 1)
            combining.send("x")
            #expect(combining.text == "ab")

            var word = Session("héllo wörld", caret: 0)
            word.send("dw")
            #expect(word.text == "wörld")
            #expect(word.selection == NSRange(location: 0, length: 0))

            var end = Session("héllo", caret: 0)
            end.send("e")
            #expect(end.selection == NSRange(location: "héll".utf16.count, length: 0))
        }
    }
}
