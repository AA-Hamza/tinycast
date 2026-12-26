import Foundation

enum NoteVimMode: String, Sendable, Equatable {
    case normal
    case insert
    case visual
    case visualLine

    var isVisual: Bool { self == .visual || self == .visualLine }
}

enum NoteVimKey: Equatable, Sendable {
    case character(Character)
    case escape
    case control(Character)
    case backspace
    case delete
    case returnKey
    case tab
    case left
    case right
    case up
    case down
    case home
    case end
}

struct NoteVimOutcome: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case edit(NoteEditPlan)
        case select(NSRange)
        case undo
        case redo
    }

    var actions: [Action] = []
    var handled = true

    static let passThrough = NoteVimOutcome(actions: [], handled: false)
    static let consumed = NoteVimOutcome()
}

/// Modal editing over the raw note source. The text view owns one value and applies its plans.
struct NoteVim: Equatable, Sendable {
    private enum PendingOperator: Character, Sendable {
        case delete = "d"
        case change = "c"
        case yank = "y"
    }

    private enum TextObjectKind: Sendable {
        case inside
        case around
    }

    private enum Motion: Sendable {
        case left
        case right
        case down
        case up
        case wordForward
        case wordForwardBig
        case wordBackward
        case wordBackwardBig
        case wordEnd
        case wordEndBig
        case lineStart
        case firstNonBlank
        case lineEnd
        case documentStart
        case documentEnd
        case nextLine
    }

    private struct Register: Equatable, Sendable {
        var text = ""
        var linewise = false
    }

    private struct MotionResult: Sendable {
        var target: Int
        var preferredColumn: Int?
        var linewise = false
        var inclusive = false
        /// The raw boundary before normal-mode clamping, so `dw` at the end keeps the last word.
        var operatorEnd: Int?
    }

    private(set) var mode: NoteVimMode = .normal
    private var pendingOperator: PendingOperator?
    private var pendingOperatorCount = 1
    private var pendingCount: Int?
    private var pendingG = false
    private var pendingTextObject: TextObjectKind?
    private var awaitingReplace = false
    private var replaceCount = 1
    private var preferredColumn: Int?
    private var visualAnchor: Int?
    private var visualCursor: Int?
    private var insertOrigin: Int?
    private var insertCommand: Character?
    private var register = Register()

    var hasPendingInput: Bool {
        mode != .normal || pendingOperator != nil || pendingCount != nil || pendingG
            || pendingTextObject != nil || awaitingReplace
    }

    init() {}

    /// A new document or toggling the setting begins in Normal mode; yanks stay in the register.
    mutating func reset() {
        mode = .normal
        clearPending()
        visualAnchor = nil
        visualCursor = nil
        insertOrigin = nil
        insertCommand = nil
        preferredColumn = nil
    }

    mutating func cancelPending() {
        clearPending()
        preferredColumn = nil
    }

    mutating func handle(
        _ key: NoteVimKey, source: String, selection: NSRange
    ) -> NoteVimOutcome {
        let buffer = NoteVimBuffer(source: source)
        let caret = buffer.rounded(selection.location)
        switch mode {
        case .insert:
            if key == .escape || key == .control("[") {
                return leaveInsert(buffer, caret: caret)
            }
            return .passThrough
        case .normal:
            return handleNormal(key, buffer, caret)
        case .visual, .visualLine:
            return handleVisual(key, buffer, caret)
        }
    }

    private mutating func leaveInsert(_ buffer: NoteVimBuffer, caret: Int) -> NoteVimOutcome {
        var target = caret
        let line = buffer.line(at: caret)
        let stayedInPlace = caret == insertOrigin
        if !(stayedInPlace && insertCommand != "a" && insertCommand != "A"),
            target > line.start, target <= line.contentEnd
        {
            target = max(line.start, buffer.characterBefore(target)?.location ?? line.start)
        }
        mode = .normal
        clearPending()
        visualAnchor = nil
        visualCursor = nil
        insertOrigin = nil
        insertCommand = nil
        preferredColumn = nil
        return NoteVimOutcome(actions: [.select(NSRange(location: target, length: 0))])
    }

    private mutating func clearPending() {
        pendingOperator = nil
        pendingOperatorCount = 1
        pendingCount = nil
        pendingG = false
        pendingTextObject = nil
        awaitingReplace = false
        replaceCount = 1
    }

    private mutating func appendCount(_ digit: Character) {
        let value = digit.wholeNumberValue ?? 0
        let current = pendingCount ?? 0
        pendingCount = min(max(current * 10 + value, 1), 99_999)
    }

    private func effectiveCount(_ defaultCount: Int? = 1) -> Int? {
        pendingCount ?? defaultCount
    }

    private mutating func handleNormal(
        _ key: NoteVimKey, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        if awaitingReplace { return finishReplace(key, buffer, caret) }
        if pendingG { return finishPendingG(key, buffer, caret, visual: false) }
        if pendingOperator != nil, pendingTextObject != nil {
            return finishTextObject(key, buffer, caret)
        }
        switch key {
        case .escape:
            return cancelIfPending()
        case .control(let character) where character == "[":
            return cancelIfPending()
        case .control(let character) where character == "r":
            clearPending()
            preferredColumn = nil
            return NoteVimOutcome(actions: [.redo])
        case .backspace:
            return applyPendingMotion(.left, count: effectiveCount(), buffer, caret, visual: false)
        case .delete:
            guard pendingOperator == nil else { return cancelIfPending() }
            let count = pendingCount ?? 1
            clearPending()
            preferredColumn = nil
            return deleteCharacters(count, buffer, caret, forward: true)
        case .returnKey:
            guard pendingOperator == nil else {
                return applyPendingOperatorMotion(
                    .nextLine, count: effectiveCount(), buffer, caret)
            }
            return applyPendingMotion(
                .nextLine, count: effectiveCount(), buffer, caret, visual: false)
        case .tab:
            clearPending()
            preferredColumn = nil
            return NoteVimOutcome.consumed
        case .left:
            return applyPendingMotion(.left, count: effectiveCount(), buffer, caret, visual: false)
        case .right:
            return applyPendingMotion(.right, count: effectiveCount(), buffer, caret, visual: false)
        case .up:
            return applyPendingMotion(.up, count: effectiveCount(), buffer, caret, visual: false)
        case .down:
            return applyPendingMotion(.down, count: effectiveCount(), buffer, caret, visual: false)
        case .home:
            return applyPendingMotion(
                .lineStart, count: effectiveCount(), buffer, caret, visual: false)
        case .end:
            return applyPendingMotion(
                .lineEnd, count: effectiveCount(), buffer, caret, visual: false)
        case .control:
            clearPending()
            preferredColumn = nil
            return .consumed
        case .character(let character):
            return handleNormalCharacter(character, buffer, caret)
        }
    }

    private mutating func handleNormalCharacter(
        _ character: Character, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        if character.isASCII, character.isNumber {
            if character == "0", pendingCount == nil, pendingOperator == nil {
                return applyPendingMotion(.lineStart, count: nil, buffer, caret, visual: false)
            }
            if character == "0", pendingCount == nil, pendingOperator != nil {
                return resolvePendingOperatorMotion(.lineStart, count: nil, buffer, caret)
            }
            appendCount(character)
            return .consumed
        }
        if let pending = pendingOperator {
            return handlePendingOperator(character, pending, buffer, caret)
        }
        if character == "g" {
            pendingG = true
            return .consumed
        }
        if character == "d" || character == "c" || character == "y" {
            pendingOperator = PendingOperator(rawValue: character)
            pendingOperatorCount = pendingCount ?? 1
            pendingCount = nil
            return .consumed
        }
        if character == "r" {
            awaitingReplace = true
            replaceCount = pendingCount ?? 1
            pendingCount = nil
            return .consumed
        }
        switch character {
        case "u":
            clearPending()
            preferredColumn = nil
            return NoteVimOutcome(actions: [.undo])
        case "x":
            let count = pendingCount ?? 1
            clearPending()
            preferredColumn = nil
            return deleteCharacters(count, buffer, caret, forward: true)
        case "X":
            let count = pendingCount ?? 1
            clearPending()
            preferredColumn = nil
            return deleteCharacters(count, buffer, caret, forward: false)
        case "D":
            return applyPendingOperatorMotion(.lineEnd, count: effectiveCount(), buffer, caret)
        case "C":
            let count = pendingCount
            clearPending()
            let motion = resolve(.lineEnd, count: count, from: caret, in: buffer)
            return changeMotion(motion, buffer, caret)
        case "Y":
            let count = pendingCount ?? 1
            clearPending()
            preferredColumn = nil
            return yankLines(count, buffer, caret)
        case "s":
            let count = pendingCount ?? 1
            clearPending()
            preferredColumn = nil
            return changeCharacters(count, buffer, caret)
        case "S":
            let count = pendingCount ?? 1
            clearPending()
            preferredColumn = nil
            return changeLines(count, buffer, caret)
        case "p":
            let count = pendingCount ?? 1
            clearPending()
            preferredColumn = nil
            return paste(count, buffer, caret, after: true)
        case "P":
            let count = pendingCount ?? 1
            clearPending()
            preferredColumn = nil
            return paste(count, buffer, caret, after: false)
        case "J":
            let count = pendingCount ?? 2
            clearPending()
            preferredColumn = nil
            return joinLines(count, buffer, caret)
        case "v":
            clearPending()
            preferredColumn = nil
            mode = .visual
            visualAnchor = caret
            visualCursor = caret
            let selection = visualSelection(buffer)
            return NoteVimOutcome(actions: [.select(selection)])
        case "V":
            clearPending()
            preferredColumn = nil
            mode = .visualLine
            visualAnchor = caret
            visualCursor = caret
            let selection = visualSelection(buffer)
            return NoteVimOutcome(actions: [.select(selection)])
        case "i", "I", "a", "A", "o", "O":
            return enterInsert(character, buffer, caret)
        case " ":
            return applyPendingMotion(.right, count: effectiveCount(), buffer, caret, visual: false)
        case "h":
            return applyPendingMotion(.left, count: effectiveCount(), buffer, caret, visual: false)
        case "l":
            return applyPendingMotion(.right, count: effectiveCount(), buffer, caret, visual: false)
        case "j":
            return applyPendingMotion(.down, count: effectiveCount(), buffer, caret, visual: false)
        case "k":
            return applyPendingMotion(.up, count: effectiveCount(), buffer, caret, visual: false)
        case "w":
            return applyPendingMotion(
                .wordForward, count: effectiveCount(), buffer, caret, visual: false)
        case "W":
            return applyPendingMotion(
                .wordForwardBig, count: effectiveCount(), buffer, caret, visual: false)
        case "b":
            return applyPendingMotion(
                .wordBackward, count: effectiveCount(), buffer, caret, visual: false)
        case "B":
            return applyPendingMotion(
                .wordBackwardBig, count: effectiveCount(), buffer, caret, visual: false)
        case "e":
            return applyPendingMotion(
                .wordEnd, count: effectiveCount(), buffer, caret, visual: false)
        case "E":
            return applyPendingMotion(
                .wordEndBig, count: effectiveCount(), buffer, caret, visual: false)
        case "0":
            return applyPendingMotion(.lineStart, count: nil, buffer, caret, visual: false)
        case "^":
            return applyPendingMotion(
                .firstNonBlank, count: effectiveCount(), buffer, caret, visual: false)
        case "$":
            return applyPendingMotion(
                .lineEnd, count: effectiveCount(), buffer, caret, visual: false)
        case "G":
            return applyPendingMotion(
                .documentEnd, count: effectiveCount(nil), buffer, caret, visual: false)
        default:
            clearPending()
            preferredColumn = nil
            return .consumed
        }
    }

    private mutating func cancelIfPending() -> NoteVimOutcome {
        guard hasPendingInput else { return .passThrough }
        clearPending()
        preferredColumn = nil
        return .consumed
    }

    private mutating func finishReplace(
        _ key: NoteVimKey, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        let count = replaceCount
        awaitingReplace = false
        replaceCount = 1
        guard case .character(let character) = key else { return .consumed }
        clearPending()
        preferredColumn = nil
        let line = buffer.line(at: caret)
        guard let range = buffer.characterRange(from: caret, count: count, limit: line.contentEnd)
        else { return .consumed }
        let original = buffer.substring(range)
        guard !original.isEmpty else { return .consumed }
        let replacedCount = original.count
        let replacement = String(repeating: character, count: replacedCount)
        let selection = range.location + (replacedCount - 1) * String(character).utf16.count
        return NoteVimOutcome(
            actions: [
                .edit(
                    NoteEditPlan(
                        range: range, replacement: replacement,
                        selection: NSRange(location: selection, length: 0)))
            ])
    }

    private func motion(for character: Character) -> Motion? {
        switch character {
        case "h": .left
        case "l": .right
        case "j": .down
        case "k": .up
        case "w": .wordForward
        case "W": .wordForwardBig
        case "b": .wordBackward
        case "B": .wordBackwardBig
        case "e": .wordEnd
        case "E": .wordEndBig
        case "0": .lineStart
        case "^": .firstNonBlank
        case "$": .lineEnd
        case "G": .documentEnd
        default: nil
        }
    }

    private mutating func handlePendingOperator(
        _ character: Character, _ pending: PendingOperator,
        _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        if character == "g" {
            pendingG = true
            return .consumed
        }
        if character == "i" || character == "a" {
            pendingTextObject = character == "i" ? .inside : .around
            return .consumed
        }
        if character == pending.rawValue {
            let count = pendingOperatorCount * (pendingCount ?? 1)
            clearPending()
            preferredColumn = nil
            return operateLines(pending, count: count, buffer, caret)
        }
        guard let resolvedMotion = motion(for: character) else {
            clearPending()
            preferredColumn = nil
            return .consumed
        }
        let resolved: Motion =
            if pending == .change, resolvedMotion == .wordForward {
                .wordEnd
            } else if pending == .change, resolvedMotion == .wordForwardBig {
                .wordEndBig
            } else {
                resolvedMotion
            }
        let count: Int? =
            pendingCount == nil && pendingOperatorCount == 1
            ? nil : pendingOperatorCount * (pendingCount ?? 1)
        return resolvePendingOperatorMotion(resolved, count: count, buffer, caret)
    }

    private mutating func finishTextObject(
        _ key: NoteVimKey, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        guard case .character(let character) = key, let pending = pendingOperator,
            let kind = pendingTextObject
        else {
            clearPending()
            preferredColumn = nil
            return .consumed
        }
        let big = character == "W"
        guard character == "w" || big else {
            clearPending()
            preferredColumn = nil
            return .consumed
        }
        let around = kind == .around
        clearPending()
        preferredColumn = nil
        guard
            let range = buffer.wordTextObject(
                at: caret, around: around, bigWord: big), range.length > 0
        else { return .consumed }
        return applyOperatorToRange(pending, range: range, buffer, caret)
    }

    private mutating func finishPendingG(
        _ key: NoteVimKey, _ buffer: NoteVimBuffer, _ caret: Int, visual: Bool
    ) -> NoteVimOutcome {
        pendingG = false
        guard case .character("g") = key else {
            clearPending()
            preferredColumn = nil
            return .consumed
        }
        if visual {
            let count = pendingCount
            pendingCount = nil
            return moveVisual(.documentStart, count: count, buffer)
        }
        if let pending = pendingOperator {
            let count: Int? =
                pendingCount == nil && pendingOperatorCount == 1
                ? nil : pendingOperatorCount * (pendingCount ?? 1)
            clearPending()
            let result = resolve(.documentStart, count: count, from: caret, in: buffer)
            preferredColumn = nil
            return applyOperator(pending, result: result, buffer, caret)
        }
        let count = pendingCount
        pendingCount = nil
        return applyPendingMotion(.documentStart, count: count, buffer, caret, visual: false)
    }

    private mutating func resolvePendingOperatorMotion(
        _ motion: Motion, count: Int?, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        guard let pending = pendingOperator else {
            clearPending()
            return .passThrough
        }
        let result = resolve(motion, count: count, from: caret, in: buffer)
        clearPending()
        preferredColumn = nil
        return applyOperator(pending, result: result, buffer, caret)
    }

    private mutating func applyPendingOperatorMotion(
        _ motion: Motion, count: Int?, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        let pending = pendingOperator ?? .delete
        let result = resolve(motion, count: count, from: caret, in: buffer)
        clearPending()
        preferredColumn = nil
        return applyOperator(pending, result: result, buffer, caret)
    }

    private mutating func applyPendingMotion(
        _ motion: Motion, count: Int?, _ buffer: NoteVimBuffer, _ caret: Int, visual: Bool
    ) -> NoteVimOutcome {
        if visual { return moveVisual(motion, count: count, buffer) }
        if pendingOperator != nil {
            return applyPendingOperatorMotion(motion, count: count, buffer, caret)
        }
        let result = resolve(motion, count: count, from: caret, in: buffer)
        clearPending()
        preferredColumn = result.preferredColumn
        return NoteVimOutcome(actions: [.select(NSRange(location: result.target, length: 0))])
    }

    private func resolve(
        _ motion: Motion, count requestedCount: Int?, from caret: Int, in buffer: NoteVimBuffer
    ) -> MotionResult {
        let count = max(1, requestedCount ?? 1)
        switch motion {
        case .left, .right:
            let line = buffer.line(at: caret)
            let lineEnd = buffer.lastCharacterStart(in: line)
            var target = min(max(caret, line.start), lineEnd)
            if motion == .left {
                for _ in 0..<count {
                    guard target > line.start, let previous = buffer.characterBefore(target) else {
                        break
                    }
                    target = max(line.start, previous.location)
                }
            } else {
                for _ in 0..<count {
                    guard target < lineEnd, let current = buffer.characterRange(at: target) else {
                        break
                    }
                    let next = NSMaxRange(current)
                    guard next <= lineEnd else { break }
                    target = next
                }
            }
            return MotionResult(target: target, preferredColumn: nil)
        case .down, .up:
            let index = buffer.lineIndex(at: caret)
            let line = buffer.lines[index]
            let desired = preferredColumn ?? max(0, caret - line.start)
            let delta = motion == .down ? count : -count
            let targetIndex = min(max(index + delta, 0), buffer.lines.count - 1)
            let targetLine = buffer.lines[targetIndex]
            let target = buffer.offset(in: targetLine, column: desired)
            return MotionResult(target: target, preferredColumn: desired, linewise: true)
        case .wordForward, .wordForwardBig:
            let big = motion == .wordForwardBig
            let raw = buffer.wordForward(from: caret, count: count, bigWord: big)
            let lineEnd = buffer.line(at: caret).contentEnd
            return MotionResult(
                target: buffer.normalTarget(for: raw), preferredColumn: nil,
                operatorEnd: min(raw, lineEnd))
        case .wordBackward, .wordBackwardBig:
            let big = motion == .wordBackwardBig
            let raw = buffer.wordBackward(from: caret, count: count, bigWord: big)
            return MotionResult(target: raw, preferredColumn: nil, operatorEnd: raw)
        case .wordEnd, .wordEndBig:
            let big = motion == .wordEndBig
            let raw = buffer.wordEnd(from: caret, count: count, bigWord: big)
            return MotionResult(target: raw, preferredColumn: nil, inclusive: true)
        case .lineStart:
            return MotionResult(target: buffer.line(at: caret).start, preferredColumn: nil)
        case .firstNonBlank:
            return MotionResult(
                target: buffer.firstNonWhitespace(in: buffer.line(at: caret)),
                preferredColumn: nil)
        case .lineEnd:
            let index = buffer.lineIndex(at: caret)
            let targetIndex = min(index + count - 1, buffer.lines.count - 1)
            let line = buffer.lines[targetIndex]
            return MotionResult(
                target: buffer.lastCharacterStart(in: line), preferredColumn: nil,
                inclusive: true)
        case .documentStart:
            let index =
                requestedCount.map { min(max($0 - 1, 0), buffer.lines.count - 1) } ?? 0
            return MotionResult(
                target: buffer.firstNonWhitespace(in: buffer.lines[index]),
                preferredColumn: nil, linewise: true)
        case .documentEnd:
            let index =
                requestedCount.map { min(max($0 - 1, 0), buffer.lines.count - 1) }
                ?? (buffer.lines.count - 1)
            return MotionResult(
                target: buffer.firstNonWhitespace(in: buffer.lines[index]),
                preferredColumn: nil, linewise: true)
        case .nextLine:
            let index = min(buffer.lineIndex(at: caret) + count, buffer.lines.count - 1)
            return MotionResult(
                target: buffer.firstNonWhitespace(in: buffer.lines[index]),
                preferredColumn: nil, linewise: true)
        }
    }

    private struct OperatorTarget {
        var yankText: String
        var linewise: Bool
        var deleteRange: NSRange
        var changeRange: NSRange
        var selectionStart: Int
        var lineRange: (first: Int, last: Int)?
    }

    private func rangeTarget(_ range: NSRange, _ buffer: NoteVimBuffer) -> OperatorTarget {
        OperatorTarget(
            yankText: buffer.substring(range), linewise: false, deleteRange: range,
            changeRange: range, selectionStart: range.location, lineRange: nil)
    }

    private func lineTarget(
        _ buffer: NoteVimBuffer, first: Int, last: Int
    ) -> OperatorTarget {
        OperatorTarget(
            yankText: buffer.linewiseText(first: first, last: last), linewise: true,
            deleteRange: buffer.linewiseDeleteRange(first: first, last: last),
            changeRange: buffer.linewiseChangeRange(first: first, last: last),
            selectionStart: buffer.lines[first].start, lineRange: (first, last))
    }

    private mutating func applyOperator(
        _ pending: PendingOperator, result: MotionResult,
        _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        if result.linewise {
            let first = min(buffer.lineIndex(at: caret), buffer.lineIndex(at: result.target))
            let last = max(buffer.lineIndex(at: caret), buffer.lineIndex(at: result.target))
            return apply(
                pending, target: lineTarget(buffer, first: first, last: last), buffer, caret,
                visual: false)
        }
        var range: NSRange
        if result.inclusive {
            let start = min(caret, result.target)
            var end = max(caret, result.target)
            if end < buffer.length, let character = buffer.characterRange(at: end),
                !buffer.isLineTerminator(at: end)
            {
                end = NSMaxRange(character)
            }
            range = NSRange(location: start, length: max(0, end - start))
        } else {
            let boundary = result.operatorEnd ?? result.target
            let start = min(caret, boundary)
            let end = max(caret, boundary)
            range = NSRange(location: start, length: end - start)
        }
        return applyOperatorToRange(pending, range: range, buffer, caret)
    }

    private mutating func applyOperatorToRange(
        _ pending: PendingOperator, range: NSRange,
        _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        apply(pending, target: rangeTarget(range, buffer), buffer, caret, visual: false)
    }

    /// Applies a plan after deriving the caret the post-edit buffer can actually hold.
    private func editPlan(
        in buffer: NoteVimBuffer, range: NSRange, replacement: String,
        desiredSelection: Int, normal: Bool, lineRange: (first: Int, last: Int)? = nil
    ) -> NoteEditPlan {
        let source = (buffer.source as NSString).replacingCharacters(in: range, with: replacement)
        let updated = NoteVimBuffer(source: source)
        let selection: NSRange
        if normal {
            let target: Int
            if let lineRange {
                target = linewiseCaret(
                    in: updated, first: lineRange.first, last: lineRange.last,
                    oldLineCount: buffer.lines.count)
            } else {
                target = normalCaret(in: updated, desired: desiredSelection)
            }
            selection = NSRange(location: target, length: 0)
        } else {
            selection = NSRange(location: min(max(desiredSelection, 0), updated.length), length: 0)
        }
        return NoteEditPlan(range: range, replacement: replacement, selection: selection)
    }

    private func normalCaret(in buffer: NoteVimBuffer, desired: Int) -> Int {
        let clamped = min(max(desired, 0), buffer.length)
        guard clamped < buffer.length else {
            guard buffer.length > 0 else { return 0 }
            if buffer.isLineTerminator(at: buffer.length - 1) { return clamped }
            return buffer.characterBefore(buffer.length)?.location ?? clamped
        }
        if buffer.isLineTerminator(at: clamped) {
            let line = buffer.line(at: clamped)
            guard line.contentEnd > line.start else { return clamped }
            return buffer.lastCharacterStart(in: line)
        }
        return buffer.rounded(clamped)
    }

    private func linewiseCaret(
        in buffer: NoteVimBuffer, first: Int, last: Int, oldLineCount: Int
    ) -> Int {
        let caretLine: Int
        if last < oldLineCount - 1 {
            caretLine = min(first, buffer.lines.count - 1)
        } else if first > 0 {
            caretLine = min(first - 1, buffer.lines.count - 1)
        } else {
            caretLine = 0
        }
        let line = buffer.lines[max(0, min(caretLine, buffer.lines.count - 1))]
        return buffer.firstNonWhitespace(in: line)
    }

    private mutating func apply(
        _ pending: PendingOperator, target: OperatorTarget, _ buffer: NoteVimBuffer,
        _ caret: Int, visual: Bool
    ) -> NoteVimOutcome {
        switch pending {
        case .yank:
            register = Register(text: target.yankText, linewise: target.linewise)
            guard visual else {
                clearPending()
                preferredColumn = nil
                return .consumed
            }
            mode = .normal
            visualAnchor = nil
            visualCursor = nil
            clearPending()
            preferredColumn = nil
            return NoteVimOutcome(
                actions: [.select(NSRange(location: target.selectionStart, length: 0))])
        case .delete:
            let range = target.deleteRange
            guard range.length > 0 else {
                if visual { mode = .normal; visualAnchor = nil; visualCursor = nil }
                clearPending()
                preferredColumn = nil
                return .consumed
            }
            register = Register(text: target.yankText, linewise: target.linewise)
            if visual { mode = .normal; visualAnchor = nil; visualCursor = nil }
            clearPending()
            preferredColumn = nil
            return NoteVimOutcome(actions: [
                .edit(
                    editPlan(
                        in: buffer, range: range, replacement: "", desiredSelection: range.location,
                        normal: true, lineRange: target.lineRange))
            ])
        case .change:
            register = Register(text: target.yankText, linewise: target.linewise)
            let range = target.changeRange
            mode = .insert
            visualAnchor = nil
            visualCursor = nil
            clearPending()
            preferredColumn = nil
            let location = min(range.location, buffer.length - range.length)
            insertOrigin = location
            insertCommand = "c"
            guard range.length > 0 else {
                return NoteVimOutcome(actions: [.select(NSRange(location: location, length: 0))])
            }
            return NoteVimOutcome(actions: [
                .edit(
                    NoteEditPlan(
                        range: range, replacement: "",
                        selection: NSRange(location: location, length: 0)))
            ])
        }
    }

    private mutating func operateLines(
        _ pending: PendingOperator, count: Int, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        let current = buffer.lineIndex(at: caret)
        let last = min(current + max(1, count) - 1, buffer.lines.count - 1)
        let target = lineTarget(buffer, first: current, last: last)
        return apply(pending, target: target, buffer, caret, visual: false)
    }

    // MARK: - Visual mode

    private mutating func handleVisual(
        _ key: NoteVimKey, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        if pendingG { return finishPendingG(key, buffer, caret, visual: true) }
        switch key {
        case .escape, .control("["):
            return leaveVisual(buffer)
        case .control:
            return .consumed
        case .left:
            return moveVisual(.left, count: pendingCount, buffer)
        case .right:
            return moveVisual(.right, count: pendingCount, buffer)
        case .up:
            return moveVisual(.up, count: pendingCount, buffer)
        case .down:
            return moveVisual(.down, count: pendingCount, buffer)
        case .home:
            return moveVisual(.lineStart, count: pendingCount, buffer)
        case .end:
            return moveVisual(.lineEnd, count: pendingCount, buffer)
        case .backspace:
            return moveVisual(.left, count: pendingCount, buffer)
        case .returnKey:
            return moveVisual(.nextLine, count: pendingCount, buffer)
        case .tab:
            return .consumed
        case .delete:
            return apply(.delete, target: visualTarget(buffer), buffer, caret, visual: true)
        case .character(let character):
            return handleVisualCharacter(character, buffer, caret)
        }
    }

    private mutating func handleVisualCharacter(
        _ character: Character, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        if character.isASCII, character.isNumber {
            if character == "0", pendingCount == nil {
                return moveVisual(.lineStart, count: nil, buffer)
            }
            appendCount(character)
            return .consumed
        }
        switch character {
        case "g":
            pendingG = true
            return .consumed
        case "v":
            if mode == .visual { return leaveVisual(buffer) }
            mode = .visual
            return NoteVimOutcome(actions: [.select(visualSelection(buffer))])
        case "V":
            if mode == .visualLine { return leaveVisual(buffer) }
            mode = .visualLine
            return NoteVimOutcome(actions: [.select(visualSelection(buffer))])
        case "o":
            if let anchor = visualAnchor, let cursor = visualCursor {
                visualAnchor = cursor
                visualCursor = anchor
            }
            return NoteVimOutcome(actions: [.select(visualSelection(buffer))])
        case "d", "x":
            return apply(.delete, target: visualTarget(buffer), buffer, caret, visual: true)
        case "c", "s":
            return apply(.change, target: visualTarget(buffer), buffer, caret, visual: true)
        case "y":
            return apply(.yank, target: visualTarget(buffer), buffer, caret, visual: true)
        case "p", "P":
            return replaceVisualSelection(buffer)
        case "G":
            let count = pendingCount
            pendingCount = nil
            return moveVisual(.documentEnd, count: count, buffer)
        default:
            guard let resolved = motion(for: character) else {
                clearPending()
                preferredColumn = nil
                return .consumed
            }
            let count = pendingCount
            pendingCount = nil
            return moveVisual(resolved, count: count, buffer)
        }
    }

    private mutating func moveVisual(
        _ motion: Motion, count: Int?, _ buffer: NoteVimBuffer
    ) -> NoteVimOutcome {
        let origin = buffer.rounded(visualCursor ?? visualAnchor ?? 0)
        let result = resolve(motion, count: count, from: origin, in: buffer)
        pendingCount = nil
        pendingG = false
        visualCursor = result.target
        if visualAnchor == nil { visualAnchor = result.target }
        preferredColumn = result.preferredColumn
        return NoteVimOutcome(actions: [.select(visualSelection(buffer))])
    }

    private mutating func leaveVisual(_ buffer: NoteVimBuffer) -> NoteVimOutcome {
        let target = buffer.rounded(visualCursor ?? visualAnchor ?? 0)
        mode = .normal
        visualAnchor = nil
        visualCursor = nil
        clearPending()
        preferredColumn = nil
        return NoteVimOutcome(actions: [.select(NSRange(location: target, length: 0))])
    }

    private func visualTarget(_ buffer: NoteVimBuffer) -> OperatorTarget {
        guard let anchor = visualAnchor, let cursor = visualCursor else {
            return rangeTarget(NSRange(location: 0, length: 0), buffer)
        }
        if mode == .visualLine {
            let first = min(buffer.lineIndex(at: anchor), buffer.lineIndex(at: cursor))
            let last = max(buffer.lineIndex(at: anchor), buffer.lineIndex(at: cursor))
            return lineTarget(buffer, first: first, last: last)
        }
        let start = min(buffer.rounded(anchor), buffer.rounded(cursor))
        let last = max(buffer.rounded(anchor), buffer.rounded(cursor))
        var end = last
        if let character = buffer.characterRange(at: last) { end = NSMaxRange(character) }
        return rangeTarget(NSRange(location: start, length: max(0, end - start)), buffer)
    }

    private func visualSelection(_ buffer: NoteVimBuffer) -> NSRange {
        guard let anchor = visualAnchor, let cursor = visualCursor else {
            return NSRange(location: 0, length: 0)
        }
        if mode == .visualLine {
            let first = min(buffer.lineIndex(at: anchor), buffer.lineIndex(at: cursor))
            let last = max(buffer.lineIndex(at: anchor), buffer.lineIndex(at: cursor))
            let start = buffer.lines[first].start
            let end = buffer.lines[last].fullEnd
            return NSRange(location: start, length: max(0, end - start))
        }
        let start = min(buffer.rounded(anchor), buffer.rounded(cursor))
        let last = max(buffer.rounded(anchor), buffer.rounded(cursor))
        var end = last
        if let character = buffer.characterRange(at: last) { end = NSMaxRange(character) }
        return NSRange(location: start, length: max(0, end - start))
    }

    private mutating func replaceVisualSelection(_ buffer: NoteVimBuffer) -> NoteVimOutcome {
        guard !register.text.isEmpty else { return .consumed }
        let wasLinewise = mode == .visualLine
        let target = visualTarget(buffer)
        let range: NSRange
        var replacement = register.text
        var caretLine: Int?
        if wasLinewise, let anchor = visualAnchor, let cursor = visualCursor {
            let first = min(buffer.lineIndex(at: anchor), buffer.lineIndex(at: cursor))
            let last = max(buffer.lineIndex(at: anchor), buffer.lineIndex(at: cursor))
            let firstLine = buffer.lines[first]
            let lastLine = buffer.lines[last]
            range = NSRange(location: firstLine.start, length: lastLine.fullEnd - firstLine.start)
            if register.linewise || lastLine.fullEnd == lastLine.contentEnd {
                caretLine = first
            } else {
                // Linewise selections keep their row break when filled with charwise text.
                if replacement.hasSuffix("\n") || replacement.hasSuffix("\r") {
                    replacement = String(replacement.dropLast(replacement.hasSuffix("\r\n") ? 2 : 1))
                }
                replacement += buffer.newline
                caretLine = first
            }
        } else {
            range = target.changeRange
        }
        mode = .normal
        visualAnchor = nil
        visualCursor = nil
        clearPending()
        preferredColumn = nil
        let updatedSource = (buffer.source as NSString).replacingCharacters(in: range, with: replacement)
        let updated = NoteVimBuffer(source: updatedSource)
        let selection: Int
        if let caretLine {
            let line = updated.lines[min(caretLine, updated.lines.count - 1)]
            selection = updated.firstNonWhitespace(in: line)
        } else {
            selection = normalCaret(in: updated, desired: range.location)
        }
        return NoteVimOutcome(actions: [
            .edit(
                NoteEditPlan(
                    range: range, replacement: replacement,
                    selection: NSRange(location: selection, length: 0)))
        ])
    }

    // MARK: - Insertion and direct edits

    private mutating func enterInsert(
        _ command: Character, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        clearPending()
        preferredColumn = nil
        guard mode != .insert else { return .consumed }
        switch command {
        case "i":
            mode = .insert
            insertOrigin = caret
            insertCommand = command
            return NoteVimOutcome(
                actions: [.select(NSRange(location: caret, length: 0))])
        case "I":
            mode = .insert
            let location = buffer.firstNonWhitespace(in: buffer.line(at: caret))
            insertOrigin = location
            insertCommand = command
            return NoteVimOutcome(
                actions: [.select(NSRange(location: location, length: 0))])
        case "a":
            mode = .insert
            let line = buffer.line(at: caret)
            var location = line.start
            if line.contentEnd > line.start {
                if caret < line.contentEnd, let character = buffer.characterRange(at: caret) {
                    location = min(NSMaxRange(character), line.contentEnd)
                } else {
                    location = line.contentEnd
                }
            }
            insertOrigin = location
            insertCommand = command
            return NoteVimOutcome(
                actions: [.select(NSRange(location: location, length: 0))])
        case "A":
            mode = .insert
            let location = buffer.line(at: caret).contentEnd
            insertOrigin = location
            insertCommand = command
            return NoteVimOutcome(
                actions: [.select(NSRange(location: location, length: 0))])
        case "o":
            let line = buffer.line(at: caret)
            let newline = buffer.newline
            let insertion = line.fullEnd
            let location =
                line.fullEnd > line.contentEnd
                ? insertion
                : insertion + newline.utf16.count
            mode = .insert
            insertOrigin = location
            insertCommand = command
            return NoteVimOutcome(actions: [
                .edit(
                    NoteEditPlan(
                        range: NSRange(location: insertion, length: 0), replacement: newline,
                        selection: NSRange(location: location, length: 0)))
            ])
        case "O":
            let line = buffer.line(at: caret)
            let newline = buffer.newline
            mode = .insert
            insertOrigin = line.start
            insertCommand = command
            return NoteVimOutcome(actions: [
                .edit(
                    NoteEditPlan(
                        range: NSRange(location: line.start, length: 0), replacement: newline,
                        selection: NSRange(location: line.start, length: 0)))
            ])
        default:
            return .consumed
        }
    }

    private mutating func deleteCharacters(
        _ count: Int, _ buffer: NoteVimBuffer, _ caret: Int, forward: Bool
    ) -> NoteVimOutcome {
        let line = buffer.line(at: caret)
        let range: NSRange
        if forward {
            guard
                let found = buffer.characterRange(
                    from: caret, count: count, limit: line.contentEnd), found.length > 0
            else { return .consumed }
            range = found
        } else {
            var start = min(caret, line.contentEnd)
            var remaining = count
            while remaining > 0, start > line.start,
                let previous = buffer.characterBefore(start)
            {
                start = max(line.start, previous.location)
                remaining -= 1
            }
            guard start < caret else { return .consumed }
            range = NSRange(location: start, length: caret - start)
        }
        register = Register(text: buffer.substring(range), linewise: false)
        return NoteVimOutcome(actions: [
            .edit(
                editPlan(
                    in: buffer, range: range, replacement: "", desiredSelection: range.location,
                    normal: true))
        ])
    }

    private mutating func changeCharacters(
        _ count: Int, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        let line = buffer.line(at: caret)
        guard
            let range = buffer.characterRange(
                from: caret, count: count, limit: line.contentEnd), range.length > 0
        else {
            mode = .insert
            insertOrigin = caret
            insertCommand = "c"
            return NoteVimOutcome(
                actions: [.select(NSRange(location: caret, length: 0))])
        }
        register = Register(text: buffer.substring(range), linewise: false)
        mode = .insert
        insertOrigin = range.location
        insertCommand = "c"
        return NoteVimOutcome(actions: [
            .edit(
                NoteEditPlan(
                    range: range, replacement: "",
                    selection: NSRange(location: range.location, length: 0)))
        ])
    }

    private mutating func changeMotion(
        _ motion: MotionResult, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        applyOperator(.change, result: motion, buffer, caret)
    }

    private mutating func changeLines(
        _ count: Int, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        operateLines(.change, count: count, buffer, caret)
    }

    private mutating func yankLines(
        _ count: Int, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        operateLines(.yank, count: count, buffer, caret)
    }

    private mutating func paste(
        _ count: Int, _ buffer: NoteVimBuffer, _ caret: Int, after: Bool
    ) -> NoteVimOutcome {
        guard !register.text.isEmpty else { return .consumed }
        let line = buffer.line(at: caret)
        let pasted = String(repeating: register.text, count: max(1, count))
        let insertion: Int
        let replacement: String
        let selection: Int
        if register.linewise {
            if after {
                if line.fullEnd > line.contentEnd {
                    insertion = line.fullEnd
                    replacement = pasted
                    selection = insertion
                } else {
                    var stripped = pasted
                    if stripped.hasSuffix("\r\n") {
                        stripped.removeLast(2)
                    } else if stripped.hasSuffix("\n") || stripped.hasSuffix("\r") {
                        stripped.removeLast()
                    }
                    insertion = line.contentEnd
                    replacement = buffer.newline + stripped
                    selection = insertion + buffer.newline.utf16.count
                }
            } else {
                insertion = line.start
                replacement = pasted
                selection = insertion
            }
        } else {
            var insertionPoint = min(caret, line.contentEnd)
            if after, caret < line.contentEnd, let character = buffer.characterRange(at: caret) {
                insertionPoint = min(NSMaxRange(character), line.contentEnd)
            }
            let range = NSRange(location: insertionPoint, length: 0)
            var location = insertionPoint
            if !pasted.isEmpty {
                let ns = pasted as NSString
                let last = ns.rangeOfComposedCharacterSequence(at: ns.length - 1)
                location = insertionPoint + last.location
            }
            return NoteVimOutcome(actions: [
                .edit(
                    NoteEditPlan(
                        range: range, replacement: pasted,
                        selection: NSRange(location: location, length: 0)))
            ])
        }
        let caret = min(selection, buffer.length + replacement.utf16.count)
        return NoteVimOutcome(actions: [
            .edit(
                NoteEditPlan(
                    range: NSRange(location: insertion, length: 0), replacement: replacement,
                    selection: NSRange(location: caret, length: 0)))
        ])
    }

    private mutating func joinLines(
        _ count: Int, _ buffer: NoteVimBuffer, _ caret: Int
    ) -> NoteVimOutcome {
        let current = buffer.lineIndex(at: caret)
        let last = min(current + max(1, count) - 1, buffer.lines.count - 1)
        guard last > current else { return .consumed }
        let firstLine = buffer.lines[current]
        let firstContent = buffer.substring(
            NSRange(
                location: firstLine.start, length: firstLine.contentEnd - firstLine.start))
        var suffix = ""
        for index in (current + 1)...last {
            let line = buffer.lines[index]
            let raw = buffer.substring(
                NSRange(
                    location: line.start, length: line.contentEnd - line.start))
            let trimmed = raw.drop(while: { $0 == " " || $0 == "\t" })
            guard !trimmed.isEmpty else { continue }
            if !suffix.isEmpty || !firstContent.isEmpty { suffix += " " }
            suffix += trimmed
        }
        let range = NSRange(
            location: firstLine.contentEnd, length: buffer.lines[last].contentEnd - firstLine.contentEnd)
        guard buffer.substring(range) != suffix else { return .consumed }
        return NoteVimOutcome(actions: [
            .edit(
                editPlan(
                    in: buffer, range: range, replacement: suffix,
                    desiredSelection: firstLine.contentEnd, normal: true))
        ])
    }
}
