import Foundation

struct NoteVimBuffer {
    struct Line {
        let start: Int
        let contentEnd: Int
        let fullEnd: Int
    }

    let source: String
    let length: Int
    let lines: [Line]
    let newline: String
    private let text: NSString

    init(source: String) {
        self.source = source
        let text = source as NSString
        self.text = text
        length = text.length
        let ns = text
        var built: [Line] = []
        if ns.length == 0 {
            built = [Line(start: 0, contentEnd: 0, fullEnd: 0)]
        } else {
            var location = 0
            while location < ns.length {
                var start = 0
                var end = 0
                var contentEnd = 0
                ns.getLineStart(
                    &start, end: &end, contentsEnd: &contentEnd,
                    for: NSRange(location: location, length: 0))
                built.append(Line(start: start, contentEnd: contentEnd, fullEnd: end))
                guard end > location else { break }
                location = end
            }
            if let last = built.last, last.fullEnd == ns.length,
                last.contentEnd < last.fullEnd
            {
                built.append(Line(start: ns.length, contentEnd: ns.length, fullEnd: ns.length))
            }
        }
        lines = built
        var detected = "\n"
        for line in built where line.fullEnd > line.contentEnd {
            detected = ns.substring(
                with: NSRange(location: line.contentEnd, length: line.fullEnd - line.contentEnd))
            break
        }
        newline = detected
    }

    func lineIndex(at offset: Int) -> Int {
        let probe = max(0, min(offset, length))
        var low = 0
        var high = lines.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if lines[middle].start <= probe {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return low
    }

    func line(at offset: Int) -> Line {
        lines[lineIndex(at: offset)]
    }

    func rounded(_ offset: Int) -> Int {
        let clamped = max(0, min(offset, length))
        guard clamped < length else { return clamped }
        return text.rangeOfComposedCharacterSequence(at: clamped).location
    }

    func characterRange(at offset: Int) -> NSRange? {
        guard offset >= 0, offset < length else { return nil }
        return text.rangeOfComposedCharacterSequence(at: offset)
    }

    func characterBefore(_ offset: Int) -> NSRange? {
        let clamped = max(0, min(offset, length))
        guard clamped > 0 else { return nil }
        return text.rangeOfComposedCharacterSequence(at: clamped - 1)
    }

    func characterRange(from offset: Int, count: Int, limit: Int) -> NSRange? {
        let start = rounded(offset)
        let endLimit = max(0, min(limit, length))
        guard start < endLimit else { return nil }
        var end = start
        for _ in 0..<max(1, count) {
            guard end < endLimit, let current = characterRange(at: end) else { break }
            let next = min(NSMaxRange(current), endLimit)
            guard next > end else { break }
            end = next
        }
        guard end > start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    func substring(_ range: NSRange) -> String {
        let location = max(0, min(range.location, length))
        let maxLength = max(0, length - location)
        let safeLength = max(0, min(range.length, maxLength))
        return text.substring(with: NSRange(location: location, length: safeLength))
    }

    func isLineTerminator(at offset: Int) -> Bool {
        guard offset >= 0, offset < length else { return false }
        let unit = text.character(at: offset)
        return unit == 10 || unit == 13
    }

    func firstNonWhitespace(in line: Line) -> Int {
        let range = NSRange(location: line.start, length: line.contentEnd - line.start)
        var offset = line.start
        for character in text.substring(with: range) {
            if !character.isWhitespace { return offset }
            offset += character.utf16.count
        }
        return line.contentEnd
    }

    func lastCharacterStart(in line: Line) -> Int {
        guard line.contentEnd > line.start else { return line.start }
        return characterBefore(line.contentEnd)?.location ?? line.start
    }

    func offset(in line: Line, column: Int) -> Int {
        guard line.contentEnd > line.start else { return line.start }
        let last = lastCharacterStart(in: line)
        let maxColumn = max(0, last - line.start)
        let clamped = max(0, min(column, maxColumn))
        var result = max(line.start, min(rounded(line.start + clamped), last))
        if result < line.start { result = line.start }
        return result
    }

    func normalTarget(for raw: Int) -> Int {
        let clamped = max(0, min(raw, length))
        if clamped == length, length > 0, !isLineTerminator(at: length - 1) {
            return characterBefore(length)?.location ?? length
        }
        return rounded(clamped)
    }

    // MARK: - Words

    private enum WordClass {
        case whitespace
        case word
        case punctuation
    }

    private func wordClass(_ character: Character, bigWord: Bool) -> WordClass {
        if character.isWhitespace { return .whitespace }
        if bigWord { return .word }
        if character.isLetter || character.isNumber || character == "_" { return .word }
        return .punctuation
    }

    private func index(at offset: Int) -> String.Index {
        String.Index(utf16Offset: max(0, min(offset, length)), in: source)
    }

    private func offset(of index: String.Index) -> Int {
        index.utf16Offset(in: source)
    }

    func wordForward(from offset: Int, count: Int, bigWord: Bool) -> Int {
        var current = index(at: rounded(offset))
        let end = source.endIndex
        for _ in 0..<max(1, count) {
            guard current < end else { break }
            let kind = wordClass(source[current], bigWord: bigWord)
            if kind != .whitespace {
                while current < end, wordClass(source[current], bigWord: bigWord) == kind {
                    current = source.index(after: current)
                }
            }
            while current < end, wordClass(source[current], bigWord: bigWord) == .whitespace {
                current = source.index(after: current)
            }
        }
        return self.offset(of: current)
    }

    func wordBackward(from offset: Int, count: Int, bigWord: Bool) -> Int {
        var current = index(at: rounded(offset))
        let start = source.startIndex
        for _ in 0..<max(1, count) {
            guard current > start else { break }
            var probe = source.index(before: current)
            while probe > start, wordClass(source[probe], bigWord: bigWord) == .whitespace {
                probe = source.index(before: probe)
            }
            let kind = wordClass(source[probe], bigWord: bigWord)
            guard kind != .whitespace else {
                current = start
                break
            }
            while probe > start {
                let previous = source.index(before: probe)
                guard wordClass(source[previous], bigWord: bigWord) == kind else { break }
                probe = previous
            }
            current = probe
        }
        return self.offset(of: current)
    }

    func wordEnd(from offset: Int, count: Int, bigWord: Bool) -> Int {
        guard !source.isEmpty else { return 0 }
        var current = index(at: rounded(offset))
        let end = source.endIndex
        for _ in 0..<max(1, count) {
            let previous = current
            if current < end {
                current = source.index(after: current)
            }
            while current < end, wordClass(source[current], bigWord: bigWord) == .whitespace {
                current = source.index(after: current)
            }
            guard current < end else {
                current = previous
                break
            }
            let kind = wordClass(source[current], bigWord: bigWord)
            guard kind != .whitespace else { continue }
            while true {
                let next = source.index(after: current)
                guard next < end, wordClass(source[next], bigWord: bigWord) == kind else { break }
                current = next
            }
        }
        return self.offset(of: current)
    }

    func wordTextObject(at offset: Int, around: Bool, bigWord: Bool) -> NSRange? {
        guard !source.isEmpty else { return nil }
        let position = min(rounded(offset), length - 1)
        let current = index(at: position)
        let kind = wordClass(source[current], bigWord: bigWord)
        let start = source.startIndex
        let end = source.endIndex
        var first = current
        var last = current
        if kind == .whitespace {
            while first > start {
                let previous = source.index(before: first)
                guard wordClass(source[previous], bigWord: bigWord) == .whitespace else { break }
                first = previous
            }
            while true {
                let next = source.index(after: last)
                guard next < end, wordClass(source[next], bigWord: bigWord) == .whitespace else {
                    break
                }
                last = next
            }
            let location = self.offset(of: first)
            return NSRange(location: location, length: self.offset(of: source.index(after: last)) - location)
        }
        while first > start {
            let previous = source.index(before: first)
            guard wordClass(source[previous], bigWord: bigWord) == kind else { break }
            first = previous
        }
        while true {
            let next = source.index(after: last)
            guard next < end, wordClass(source[next], bigWord: bigWord) == kind else { break }
            last = next
        }
        var location = self.offset(of: first)
        var objectEnd = self.offset(of: source.index(after: last))
        if around {
            let after = source.index(after: last)
            if after < end, isHorizontalSpace(source[after]) {
                var whitespace = after
                while whitespace < end, isHorizontalSpace(source[whitespace]) {
                    let next = source.index(after: whitespace)
                    if next == end || !isHorizontalSpace(source[next]) {
                        objectEnd = self.offset(of: next)
                        break
                    }
                    whitespace = next
                }
            } else if first > start {
                var preceding = first
                while preceding > start {
                    let previous = source.index(before: preceding)
                    guard isHorizontalSpace(source[previous]) else { break }
                    preceding = previous
                    location = self.offset(of: preceding)
                }
            }
        }
        return NSRange(location: location, length: objectEnd - location)
    }

    private func isHorizontalSpace(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }

    // MARK: - Lines

    func linewiseText(first: Int, last: Int) -> String {
        let firstLine = lines[first]
        let lastLine = lines[last]
        let range = NSRange(
            location: firstLine.start, length: lastLine.fullEnd - firstLine.start)
        var result = text.substring(with: range)
        if result.isEmpty || result.last?.isNewline != true {
            result += newline
        }
        return result
    }

    func linewiseDeleteRange(first: Int, last: Int) -> NSRange {
        let firstLine = lines[first]
        let lastLine = lines[last]
        var start = firstLine.start
        let end = lastLine.fullEnd
        if lastLine.fullEnd == lastLine.contentEnd, first > 0 {
            start = lines[first - 1].contentEnd
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    func linewiseChangeRange(first: Int, last: Int) -> NSRange {
        let firstLine = lines[first]
        let lastLine = lines[last]
        let start = firstLine.start
        let end = max(start, lastLine.contentEnd)
        return NSRange(location: start, length: end - start)
    }
}
