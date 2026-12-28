import AppKit
import Carbon.HIToolbox

@MainActor
final class NoteTextView: NSTextView, InjectableTextView {
    var editorUndoManager: UndoManager?
    weak var editing: NoteTextViewEditing?
    /// True during `mouseDown`'s drag loop; revealing mid-drag would shift text under the pointer.
    private(set) var isDragSelecting = false
    private(set) var isSteppingByCharacter = false
    private var vim = NoteVim()
    private var isVimEnabled = false
    private var reportedVimMode: NoteVimMode = .normal
    private var blockCursorActive = false

    var vimMode: NoteVimMode { vim.mode }

    private var usesBlockCursor: Bool { isVimEnabled && vim.mode == .normal }

    /// Internal for tests; the block replaces the native thin caret only in Vim Normal mode.
    var showsVimBlockCursor: Bool {
        usesBlockCursor && selectedRange().length == 0 && !hasMarkedText()
    }

    /// Tracked here because the window still names this view first responder while it resigns.
    private var isFirstResponder = false
    private var keyObservers: [NotificationToken] = []

    private static let checkboxSlop: CGFloat = 3

    override var undoManager: UndoManager? { editorUndoManager }

    var isFocused: Bool { isFirstResponder && window?.isKeyWindow == true }

    private var rendersMarkdown: Bool { editing?.rendersMarkdown == true }

    /// One undoable replacement that reaches `textDidChange`, so autosave and restyling see it.
    @discardableResult
    func performEdit(_ plan: NoteEditPlan) -> Bool {
        breakUndoCoalescing()
        guard let textStorage, shouldChangeText(in: plan.range, replacementString: plan.replacement)
        else { return false }
        textStorage.replaceCharacters(in: plan.range, with: plan.replacement)
        didChangeText()
        setSelectedRange(plan.selection)
        breakUndoCoalescing()
        return true
    }

    func replaceUnchangedSelection(
        with text: String, source: String, range: NSRange
    ) -> Bool {
        guard isEditable, range.length > 0, string == source, selectedRange() == range else {
            return false
        }
        return performEdit(
            NoteEditPlan(
                range: range, replacement: text,
                selection: NSRange(location: range.location + (text as NSString).length, length: 0)))
    }

    func format(_ action: NoteEditAction) {
        perform(action)
    }

    func find(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        performTextFinderAction(item)
    }

    /// The frame never gets shorter than the clip view, so only the layout knows the text's height.
    func textHeight(upTo limit: CGFloat) -> CGFloat {
        guard let textLayoutManager else { return frame.height }
        var height: CGFloat = 0
        // Summed: until the next draw, the lines below an edit keep their old origins.
        textLayoutManager.enumerateTextLayoutFragments(
            from: textLayoutManager.documentRange.location, options: [.ensuresLayout]
        ) { fragment in
            height += fragment.layoutFragmentFrame.height
            return height < limit
        }
        return height + textContainerInset.height * 2
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard textStorage?.length == 0 else { return }
        NSAttributedString(
            string: String(localized: "Start writing…"),
            attributes: [
                .font: NoteMarkdownTypography.body,
                .foregroundColor: NSColor(Theme.Colors.textTertiary)
            ]
        ).draw(at: textContainerOrigin)
    }

    /// AppKit invalidates only the thin caret; the Vim block needs the rest of its glyph redrawn.
    override func setNeedsDisplay(_ invalidRect: NSRect, avoidAdditionalLayout flag: Bool) {
        guard usesBlockCursor, invalidRect.width >= 0.5, invalidRect.width <= 1.5,
            invalidRect.height >= 4
        else {
            super.setNeedsDisplay(invalidRect, avoidAdditionalLayout: flag)
            return
        }
        let margin = Self.maximumBlockCursorWidth
        let expanded = NSRect(
            x: invalidRect.minX - margin, y: invalidRect.minY,
            width: invalidRect.width + margin * 2, height: invalidRect.height)
        super.setNeedsDisplay(expanded, avoidAdditionalLayout: flag)
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        guard showsVimBlockCursor else {
            super.drawInsertionPoint(in: rect, color: color, turnedOn: flag)
            return
        }
        super.drawInsertionPoint(
            in: vimBlockCursorRect(for: rect), color: NSColor(Theme.Colors.vimCursor),
            turnedOn: flag)
    }

    private static var maximumBlockCursorWidth: CGFloat {
        ceil(max(NoteMarkdownTypography.heading1.pointSize, NoteMarkdownTypography.body.pointSize) * 2)
    }

    /// A glyph-wide block, at least Obsidian's half-em and capped at two ems for tabs.
    func vimBlockCursorRect(for caretRect: NSRect) -> NSRect {
        let selection = selectedRange()
        let source = string as NSString
        let location = min(max(selection.location, 0), source.length)
        let attributes =
            location < source.length
            ? textStorage?.attributes(at: location, effectiveRange: nil) ?? typingAttributes
            : typingAttributes
        let font = blockCursorFont(attributes)
        let minimum = font.pointSize * 0.5
        let maximum = font.pointSize * 2
        var glyphX: CGFloat?
        var glyphWidth: CGFloat = 0
        if location < source.length, let layout = textLayoutManager, let content = textContentStorage {
            let range = source.rangeOfComposedCharacterSequence(at: location)
            if let start = content.location(content.documentRange.location, offsetBy: range.location),
                let end = content.location(start, offsetBy: range.length),
                let textRange = NSTextRange(location: start, end: end)
            {
                var minX = CGFloat.greatestFiniteMagnitude
                var maxX = -CGFloat.greatestFiniteMagnitude
                layout.enumerateTextSegments(in: textRange, type: .standard, options: []) {
                    _, segment, _, _ in
                    minX = min(minX, segment.minX)
                    maxX = max(maxX, segment.maxX)
                    return true
                }
                if minX.isFinite, maxX.isFinite {
                    glyphX = minX
                    glyphWidth = max(0, maxX - minX)
                }
            }
        }
        let width = min(max(glyphWidth, minimum), maximum)
        let x = glyphX.map { $0 + textContainerOrigin.x } ?? caretRect.midX
        return NSRect(x: x, y: caretRect.minY, width: width, height: caretRect.height)
    }

    private func blockCursorFont(_ attributes: [NSAttributedString.Key: Any]) -> NSFont {
        let stored =
            attributes[.font] as? NSFont
            ?? typingAttributes[.font] as? NSFont
            ?? font
            ?? NoteMarkdownTypography.body
        return stored.pointSize < NoteMarkdownTypography.body.pointSize * 0.5
            ? NoteMarkdownTypography.body : stored
    }

    // MARK: - Vim

    func setVimMode(_ enabled: Bool) {
        guard enabled != isVimEnabled else { return }
        isVimEnabled = enabled
        vim.reset()
        reportVimMode()
        syncBlockCursorPresentation()
    }

    func resetVimForDocument() {
        vim.reset()
        reportVimMode()
        syncBlockCursorPresentation()
    }

    /// Panel Escape reaches the text view through this before it hides the window.
    func handleVimEscape() -> Bool {
        guard isVimEnabled, !hasMarkedText() else { return false }
        guard vim.mode != .normal || vim.hasPendingInput else { return false }
        let outcome = vim.handle(.escape, source: string, selection: selectedRange())
        guard outcome.handled else { return false }
        applyVim(outcome)
        return true
    }

    private func reportVimMode() {
        guard vim.mode != reportedVimMode else { return }
        reportedVimMode = vim.mode
        editing?.vimModeChanged()
    }

    private func syncBlockCursorPresentation() {
        guard usesBlockCursor != blockCursorActive else { return }
        blockCursorActive = usesBlockCursor
        needsDisplay = true
        if window != nil { updateInsertionPointStateAndRestartTimer(true) }
    }

    private func applyVim(_ outcome: NoteVimOutcome) {
        for action in outcome.actions {
            switch action {
            case .edit(let plan):
                performEdit(plan)
            case .select(let range):
                let length = (string as NSString).length
                let location = min(range.location, length)
                let selection = NSRange(location: location, length: min(range.length, length - location))
                setSelectedRange(selection)
                scrollRangeToVisible(selection)
            case .undo:
                breakUndoCoalescing()
                editorUndoManager?.undo()
            case .redo:
                breakUndoCoalescing()
                editorUndoManager?.redo()
            }
        }
        reportVimMode()
        syncBlockCursorPresentation()
    }

    /// Digits match by key code, since shifted and optioned digits vary by keyboard layout.
    private enum DigitKey {
        static let zero: UInt16 = 0x1D
        static let one: UInt16 = 0x12
        static let two: UInt16 = 0x13
        static let three: UInt16 = 0x14
        static let seven: UInt16 = 0x1A
        static let eight: UInt16 = 0x1C
        static let nine: UInt16 = 0x19
    }

    // MARK: - Keys

    override func keyDown(with event: NSEvent) {
        guard isVimEnabled, !hasMarkedText(), window?.firstResponder === self else {
            super.keyDown(with: event)
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.contains(.command) || modifiers.contains(.option) {
            super.keyDown(with: event)
            return
        }
        guard let key = Self.vimKey(for: event) else {
            if vim.mode != .insert { vim.cancelPending() }
            super.keyDown(with: event)
            return
        }
        let outcome = vim.handle(key, source: string, selection: selectedRange())
        if outcome.handled {
            applyVim(outcome)
            return
        }
        if vim.mode != .insert { vim.cancelPending() }
        super.keyDown(with: event)
    }

    private static func vimKey(for event: NSEvent) -> NoteVimKey? {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == [.control] {
            guard let characters = event.charactersIgnoringModifiers?.lowercased(),
                let character = characters.first
            else { return nil }
            return .control(character)
        }
        guard modifiers.isEmpty || modifiers == [.shift] else { return nil }
        switch Int(event.keyCode) {
        case kVK_Escape: return .escape
        case kVK_Delete: return .backspace
        case kVK_ForwardDelete: return .delete
        case kVK_Return, kVK_ANSI_KeypadEnter: return .returnKey
        case kVK_Tab: return .tab
        case kVK_LeftArrow: return .left
        case kVK_RightArrow: return .right
        case kVK_UpArrow: return .up
        case kVK_DownArrow: return .down
        case kVK_Home: return .home
        case kVK_End: return .end
        default: break
        }
        guard let characters = event.characters, characters.count == 1,
            let character = characters.first
        else { return nil }
        return .character(character)
    }

    override func insertNewline(_ sender: Any?) {
        guard !perform(.newline) else { return }
        super.insertNewline(sender)
    }

    override func deleteBackward(_ sender: Any?) {
        guard !perform(.deleteBackward) else { return }
        super.deleteBackward(sender)
    }

    /// The `[] ` input rule; the plan writes the space itself, so the typed one is dropped.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        let caret = selectedRange()
        if string as? String == " ", caret.length == 0,
            replacementRange.location == NSNotFound || replacementRange == caret,
            perform(.typedSpace)
        {
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func moveLeft(_ sender: Any?) {
        steppingByCharacter { super.moveLeft(sender) }
    }

    override func moveRight(_ sender: Any?) {
        steppingByCharacter { super.moveRight(sender) }
    }

    override func moveBackward(_ sender: Any?) {
        steppingByCharacter { super.moveBackward(sender) }
    }

    private func steppingByCharacter(_ move: () -> Void) {
        isSteppingByCharacter = true
        defer { isSteppingByCharacter = false }
        move()
    }

    override func insertTab(_ sender: Any?) {
        guard !perform(.indent) else { return }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        guard !perform(.outdent) else { return }
        super.insertBacktab(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.charactersIgnoringModifiers?.lowercased() == "z",
            modifiers == .command || modifiers == [.command, .shift]
        {
            guard !event.isARepeat else { return true }
            breakUndoCoalescing()
            if modifiers == .command {
                editorUndoManager?.undo()
            } else {
                editorUndoManager?.redo()
            }
            return true
        }
        guard rendersMarkdown, let action = Self.chord(for: event) else {
            return super.performKeyEquivalent(with: event)
        }
        if !event.isARepeat { perform(action) }
        return true
    }

    override func paste(_ sender: Any?) {
        guard !pasteLink(from: .general) else { return }
        super.paste(sender)
    }

    /// Pasting a lone URL over selected text makes a link; anything else pastes as plain text.
    func pasteLink(from pasteboard: NSPasteboard) -> Bool {
        guard let string = pasteboard.string(forType: .string) else { return false }
        return perform(.pasteURL(string))
    }

    @discardableResult
    private func perform(_ action: NoteEditAction) -> Bool {
        guard let editing, editing.rendersMarkdown, !hasMarkedText() else { return false }
        let plan = NoteMarkdownEditing.plan(
            action, source: string, selection: selectedRange(), markdown: editing.markdown)
        guard let plan else { return false }
        performEdit(plan)
        return true
    }

    private static func chord(for event: NSEvent) -> NoteEditAction? {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        switch modifiers {
        case [.command]:
            switch key {
            case "b": return .toggleInline(.bold)
            case "i": return .toggleInline(.italic)
            case "e": return .toggleInline(.code)
            case "k": return .toggleLink
            default: return nil
            }
        case [.command, .shift]:
            if key == "x" { return .toggleInline(.strikethrough) }
            if key == "b" { return .toggleQuote }
            switch event.keyCode {
            case DigitKey.seven: return .toggleList(.ordered)
            case DigitKey.eight: return .toggleList(.bullet)
            case DigitKey.nine: return .toggleList(.task)
            default: return nil
            }
        case [.command, .option]:
            if key == "c" { return .toggleCodeBlock }
            switch event.keyCode {
            case DigitKey.one: return .setHeading(level: 1)
            case DigitKey.two: return .setHeading(level: 2)
            case DigitKey.three: return .setHeading(level: 3)
            case DigitKey.zero: return .setHeading(level: 0)
            default: return nil
            }
        default:
            return nil
        }
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
        guard rendersMarkdown else { return super.mouseDown(with: event) }
        guard !toggleTask(atContainerPoint: containerPoint(for: event)) else { return }
        isDragSelecting = true
        super.mouseDown(with: event)
        isDragSelecting = false
        editing?.dragSelectionEnded()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard rendersMarkdown, checkboxLine(atContainerPoint: containerPoint(for: event)) != nil else {
            return
        }
        NSCursor.arrow.set()
    }

    /// Toggles the task whose drawn box is under the point, leaving the caret where it was.
    func toggleTask(atContainerPoint point: CGPoint) -> Bool {
        guard let lineIndex = checkboxLine(atContainerPoint: point) else { return false }
        return perform(.toggleTask(lineIndex: lineIndex))
    }

    /// The source offset of the link edge a click landed on, when it is within a glyph's outer 30%.
    func linkEdge(ofLinkAt characterIndex: Int, clickedAt point: CGPoint) -> Int? {
        guard let storage = textStorage, characterIndex < storage.length else { return nil }
        var link = NSRange()
        let whole = NSRange(location: 0, length: storage.length)
        guard storage.attribute(.link, at: characterIndex, longestEffectiveRange: &link, in: whole) != nil,
            link.length > 0
        else { return nil }
        let edgeFraction: CGFloat = 0.3
        if let first = glyphFrame(at: link.location), first.minY <= point.y, point.y <= first.maxY,
            point.x <= first.minX + first.width * edgeFraction
        {
            return link.location
        }
        if let last = glyphFrame(at: NSMaxRange(link) - 1), last.minY <= point.y, point.y <= last.maxY,
            point.x >= last.maxX - last.width * edgeFraction
        {
            return NSMaxRange(link)
        }
        return nil
    }

    func containerPoint(for event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
    }

    private func checkboxLine(atContainerPoint point: CGPoint) -> Int? {
        guard let editing, let content = textContentStorage,
            let fragment = textLayoutManager?.textLayoutFragment(for: point) as? NoteBlockLayoutFragment,
            case .task(let level, _) = fragment.decoration.shape
        else { return nil }
        let firstLine = fragment.firstLine
        let box = NoteCheckboxGeometry.rect(
            level: level, firstLineHeight: firstLine.height,
            bodyPointSize: fragment.decoration.bodyPointSize
        ).offsetBy(dx: 0, dy: fragment.layoutFragmentFrame.minY + firstLine.minY)
        guard box.insetBy(dx: -Self.checkboxSlop, dy: -Self.checkboxSlop).contains(point) else { return nil }
        let start = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
        return editing.markdown.lineIndex(at: start)
    }

    private func glyphFrame(at characterIndex: Int) -> CGRect? {
        guard let layout = textLayoutManager, let content = textContentStorage,
            let start = content.location(content.documentRange.location, offsetBy: characterIndex),
            let end = content.location(start, offsetBy: 1),
            let range = NSTextRange(location: start, end: end)
        else { return nil }
        var frame: CGRect?
        layout.enumerateTextSegments(in: range, type: .standard, options: []) { _, segment, _, _ in
            frame = segment
            return false
        }
        return frame
    }

    // MARK: - Focus and appearance

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        isFirstResponder = true
        editing?.focusChanged()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        isFirstResponder = false
        editing?.focusChanged()
        return true
    }

    /// The panel keeps its first responder while another app is active, so key state is focus too.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyObservers = []
        guard let window else { return }
        let center = NotificationCenter.default
        keyObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.editing?.focusChanged() }
            }
            return NotificationToken(token, center: center)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        editing?.appearanceChanged()
    }
}
