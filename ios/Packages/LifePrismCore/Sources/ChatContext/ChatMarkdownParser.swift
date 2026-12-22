import Foundation

public enum ChatMarkdownAlignment: Sendable, Equatable {
    case leading
    case center
    case trailing
}

public enum ChatMarkdownInline: Sendable, Equatable {
    case text(String)
    case strong([ChatMarkdownInline])
    case emphasis([ChatMarkdownInline])
    case strikethrough([ChatMarkdownInline])
    case code(String)
    case link(label: [ChatMarkdownInline], url: URL)
    case imageFallback(alt: String)
    case softBreak
}

public struct ChatMarkdownListItem: Sendable, Equatable {
    public let ordinal: Int?
    public let checked: Bool?
    public let blocks: [ChatMarkdownBlock]

    public init(ordinal: Int? = nil, checked: Bool? = nil, blocks: [ChatMarkdownBlock]) {
        self.ordinal = ordinal
        self.checked = checked
        self.blocks = blocks
    }
}

public indirect enum ChatMarkdownBlock: Sendable, Equatable {
    case heading(level: Int, inlines: [ChatMarkdownInline])
    case paragraph([ChatMarkdownInline])
    case codeBlock(language: String?, code: String, isClosed: Bool)
    case blockQuote([ChatMarkdownBlock])
    case list(ordered: Bool, items: [ChatMarkdownListItem])
    case table(
        headers: [[ChatMarkdownInline]],
        alignments: [ChatMarkdownAlignment],
        rows: [[[ChatMarkdownInline]]]
    )
    case thematicBreak
}

/// Pure-Swift, streaming-safe GFM Markdown parser for chat messages.
/// Mirrors Desktop `SafeMarkdown.tsx` safety guarantees:
/// - Disables raw HTML (emitted as plain text)
/// - Allows only `http://` and `https://` URLs with a non-empty host
/// - Renders Markdown images as safe inline fallback tokens (never fetches remote/local image URLs)
/// - Handles CJK punctuation adjacent to emphasis markers (e.g. `**重点：**正文`)
public enum ChatMarkdownParser {
    private static let maxBlockDepth = 8
    private static let maxInlineDepth = 8

    public static func parse(_ markdown: String) -> [ChatMarkdownBlock] {
        guard !markdown.isEmpty else { return [] }
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return parseBlocks(lines, depth: 0)
    }

    public static func safeExternalURL(from raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<"), trimmed.hasSuffix(">"), trimmed.count >= 2 {
            trimmed = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        guard let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    // MARK: - Block Parsing

    private static func parseBlocks(_ lines: [String], depth: Int) -> [ChatMarkdownBlock] {
        var blocks: [ChatMarkdownBlock] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]
            if isBlank(line) {
                index += 1
                continue
            }

            if let fence = parseFenceOpen(line) {
                let (block, nextIndex) = consumeCodeBlock(lines, start: index, open: fence)
                blocks.append(block)
                index = nextIndex
                continue
            }

            if let heading = parseAtxHeading(line) {
                blocks.append(heading)
                index += 1
                continue
            }

            if isThematicBreak(line) {
                blocks.append(.thematicBreak)
                index += 1
                continue
            }

            if depth < maxBlockDepth, isBlockQuoteLine(line) {
                let (block, nextIndex) = consumeBlockQuote(lines, start: index, depth: depth)
                blocks.append(block)
                index = nextIndex
                continue
            }

            if index + 1 < lines.count,
               let alignments = parseTableDelimiterRow(lines[index + 1]),
               let headerCells = parseTableRowCells(line),
               headerCells.count == alignments.count
            {
                let (block, nextIndex) = consumeTable(
                    lines,
                    start: index,
                    headerCells: headerCells,
                    alignments: alignments
                )
                blocks.append(block)
                index = nextIndex
                continue
            }

            if depth < maxBlockDepth, let marker = parseListMarker(line) {
                let (block, nextIndex) = consumeList(lines, start: index, firstMarker: marker, depth: depth)
                blocks.append(block)
                index = nextIndex
                continue
            }

            let (block, nextIndex) = consumeParagraphOrSetext(lines, start: index, depth: depth)
            blocks.append(block)
            index = nextIndex
        }

        return blocks
    }

    // MARK: - Fenced Code Blocks

    private struct FenceOpen {
        let char: Character
        let length: Int
        let language: String?
    }

    private static func parseFenceOpen(_ line: String) -> FenceOpen? {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard indent <= 3, let first = rest.first, first == "`" || first == "~" else { return nil }
        var count = 0
        var cursor = rest.startIndex
        while cursor < rest.endIndex, rest[cursor] == first {
            count += 1
            cursor = rest.index(after: cursor)
        }
        guard count >= 3 else { return nil }
        let info = String(rest[cursor...]).trimmingCharacters(in: .whitespaces)
        // CommonMark: backtick fence info strings cannot contain backticks (prevents inline ```code``` false positives).
        if first == "`", info.contains("`") { return nil }
        let language = info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init)
        return FenceOpen(char: first, length: count, language: language?.isEmpty == true ? nil : language)
    }

    private static func isFenceClose(_ line: String, open: FenceOpen) -> Bool {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard indent <= 3 else { return false }
        var count = 0
        var cursor = rest.startIndex
        while cursor < rest.endIndex, rest[cursor] == open.char {
            count += 1
            cursor = rest.index(after: cursor)
        }
        guard count >= open.length else { return false }
        return rest[cursor...].allSatisfy(isHorizontalSpace)
    }

    private static func consumeCodeBlock(
        _ lines: [String],
        start: Int,
        open: FenceOpen
    ) -> (ChatMarkdownBlock, Int) {
        var codeLines: [String] = []
        var index = start + 1
        var closed = false

        while index < lines.count {
            if isFenceClose(lines[index], open: open) {
                closed = true
                index += 1
                break
            }
            codeLines.append(lines[index])
            index += 1
        }

        let code = codeLines.joined(separator: "\n")
        return (.codeBlock(language: open.language, code: code, isClosed: closed), index)
    }

    // MARK: - Headings & Thematic Breaks

    private static func parseAtxHeading(_ line: String) -> ChatMarkdownBlock? {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard indent <= 3, rest.first == "#" else { return nil }
        var level = 0
        var cursor = rest.startIndex
        while cursor < rest.endIndex, rest[cursor] == "#", level < 7 {
            level += 1
            cursor = rest.index(after: cursor)
        }
        guard level >= 1, level <= 6 else { return nil }
        if cursor < rest.endIndex {
            guard isHorizontalSpace(rest[cursor]) else { return nil }
        }
        var title = String(rest[cursor...]).trimmingCharacters(in: .whitespaces)
        // Strip optional closing hashes preceded by whitespace.
        if title.hasSuffix("#") {
            var end = title.endIndex
            while end > title.startIndex, title[title.index(before: end)] == "#" {
                end = title.index(before: end)
            }
            if end == title.startIndex {
                title = ""
            } else if isHorizontalSpace(title[title.index(before: end)]) {
                title = String(title[..<end]).trimmingCharacters(in: .whitespaces)
            }
        }
        return .heading(level: level, inlines: parseInlines(title, depth: 0))
    }

    private static func parseSetextLevel(_ line: String) -> Int? {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard indent <= 3 else { return nil }
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let first = trimmed.first, first == "=" || first == "-" else { return nil }
        guard trimmed.allSatisfy({ $0 == first }) else { return nil }
        return first == "=" ? 1 : 2
    }

    private static func isThematicBreak(_ line: String) -> Bool {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard indent <= 3 else { return false }
        var marker: Character?
        var count = 0
        for ch in rest {
            if isHorizontalSpace(ch) { continue }
            if ch == "-" || ch == "*" || ch == "_" {
                if let existing = marker, existing != ch { return false }
                marker = ch
                count += 1
            } else {
                return false
            }
        }
        return count >= 3
    }

    // MARK: - Blockquotes

    private static func isBlockQuoteLine(_ line: String) -> Bool {
        let (indent, rest) = stripLeadingSpaces(line, maxCount: 3)
        return indent <= 3 && rest.first == ">"
    }

    private static func stripBlockQuotePrefix(_ line: String) -> String {
        let (_, rest) = stripLeadingSpaces(line, maxCount: 3)
        guard rest.first == ">" else { return line }
        let afterMarker = rest.dropFirst()
        if afterMarker.first == " " {
            return String(afterMarker.dropFirst())
        }
        return String(afterMarker)
    }

    private static func consumeBlockQuote(
        _ lines: [String],
        start: Int,
        depth: Int
    ) -> (ChatMarkdownBlock, Int) {
        var inner: [String] = []
        var index = start
        while index < lines.count, isBlockQuoteLine(lines[index]) {
            inner.append(stripBlockQuotePrefix(lines[index]))
            index += 1
        }
        return (.blockQuote(parseBlocks(inner, depth: depth + 1)), index)
    }

    // MARK: - GFM Tables

    private static func parseTableRowCells(_ line: String) -> [String]? {
        guard line.contains("|") else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        var cells: [String] = []
        var current = ""
        let chars = Array(trimmed)
        var i = 0
        var inCode = false
        var codeTicks = 0

        while i < chars.count {
            let ch = chars[i]
            if ch == "`" {
                var ticks = 0
                while i + ticks < chars.count, chars[i + ticks] == "`" {
                    ticks += 1
                }
                if !inCode {
                    inCode = true
                    codeTicks = ticks
                } else if ticks == codeTicks {
                    inCode = false
                    codeTicks = 0
                }
                current.append(contentsOf: repeatElement("`", count: ticks))
                i += ticks
                continue
            }
            if !inCode, ch == "\\", i + 1 < chars.count, chars[i + 1] == "|" {
                current.append("|")
                i += 2
                continue
            }
            if !inCode, ch == "|" {
                cells.append(current)
                current = ""
                i += 1
                continue
            }
            current.append(ch)
            i += 1
        }
        cells.append(current)

        if trimmed.hasPrefix("|"), !cells.isEmpty {
            cells.removeFirst()
        }
        if hasUnescapedTrailingPipe(chars), !cells.isEmpty {
            cells.removeLast()
        }
        guard !cells.isEmpty else { return nil }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func hasUnescapedTrailingPipe(_ chars: [Character]) -> Bool {
        guard chars.last == "|" else { return false }
        var backslashes = 0
        var idx = chars.count - 2
        while idx >= 0, chars[idx] == "\\" {
            backslashes += 1
            idx -= 1
        }
        return backslashes % 2 == 0
    }

    private static func parseTableDelimiterRow(_ line: String) -> [ChatMarkdownAlignment]? {
        guard let rawCells = parseTableRowCells(line), !rawCells.isEmpty else { return nil }
        var alignments: [ChatMarkdownAlignment] = []
        for cell in rawCells {
            let trimmed = cell.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            let leftColon = trimmed.hasPrefix(":")
            let rightColon = trimmed.hasSuffix(":")
            let coreStart = leftColon ? trimmed.index(after: trimmed.startIndex) : trimmed.startIndex
            let coreEnd = rightColon && trimmed.count > 1 ? trimmed.index(before: trimmed.endIndex) : trimmed.endIndex
            guard coreStart < coreEnd else { return nil }
            let core = trimmed[coreStart..<coreEnd]
            guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
            if leftColon && rightColon {
                alignments.append(.center)
            } else if rightColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func consumeTable(
        _ lines: [String],
        start: Int,
        headerCells: [String],
        alignments: [ChatMarkdownAlignment]
    ) -> (ChatMarkdownBlock, Int) {
        let headers = headerCells.map { parseInlines($0, depth: 0) }
        var rows: [[[ChatMarkdownInline]]] = []
        var index = start + 2

        while index < lines.count {
            let line = lines[index]
            if isBlank(line)
                || parseFenceOpen(line) != nil
                || parseAtxHeading(line) != nil
                || isThematicBreak(line)
                || isBlockQuoteLine(line)
            {
                break
            }
            guard let rawCells = parseTableRowCells(line) else { break }
            var row: [[ChatMarkdownInline]] = []
            for col in 0..<alignments.count {
                if col < rawCells.count {
                    row.append(parseInlines(rawCells[col], depth: 0))
                } else {
                    row.append([])
                }
            }
            rows.append(row)
            index += 1
        }

        return (.table(headers: headers, alignments: alignments, rows: rows), index)
    }

    // MARK: - Lists (Unordered, Ordered, Nested & Task Lists)

    private struct ListMarker {
        let indent: Int
        let contentIndent: Int
        let ordered: Bool
        let ordinal: Int?
        let checked: Bool?
        let remainder: String
    }

    private static func parseListMarker(_ line: String) -> ListMarker? {
        let (indent, restSub) = leadingIndentAndRest(line)
        let rest = String(restSub)
        guard let first = rest.first else { return nil }

        // Unordered: `- `, `* `, `+ `
        if first == "-" || first == "*" || first == "+" {
            let after = rest.dropFirst()
            if after.isEmpty {
                return ListMarker(
                    indent: indent,
                    contentIndent: indent + 2,
                    ordered: false,
                    ordinal: nil,
                    checked: nil,
                    remainder: ""
                )
            }
            guard let second = after.first, isHorizontalSpace(second) else { return nil }
            let rawRemainder = String(after.dropFirst())
            let (checked, cleanRemainder) = extractTaskCheckbox(rawRemainder)
            return ListMarker(
                indent: indent,
                contentIndent: indent + 2,
                ordered: false,
                ordinal: nil,
                checked: checked,
                remainder: cleanRemainder
            )
        }

        // Ordered: `1. ` or `1) `
        if first.isASCII, first.isNumber {
            var digits = ""
            var cursor = rest.startIndex
            while cursor < rest.endIndex, rest[cursor].isASCII, rest[cursor].isNumber, digits.count < 9 {
                digits.append(rest[cursor])
                cursor = rest.index(after: cursor)
            }
            guard !digits.isEmpty, cursor < rest.endIndex else { return nil }
            let delim = rest[cursor]
            guard delim == "." || delim == ")" else { return nil }
            let afterDelim = rest.index(after: cursor)
            let markerWidth = digits.count + 1
            if afterDelim == rest.endIndex {
                return ListMarker(
                    indent: indent,
                    contentIndent: indent + markerWidth + 1,
                    ordered: true,
                    ordinal: Int(digits),
                    checked: nil,
                    remainder: ""
                )
            }
            guard isHorizontalSpace(rest[afterDelim]) else { return nil }
            let remainder = String(rest[rest.index(after: afterDelim)...])
            return ListMarker(
                indent: indent,
                contentIndent: indent + markerWidth + 1,
                ordered: true,
                ordinal: Int(digits),
                checked: nil,
                remainder: remainder
            )
        }

        return nil
    }

    private static func extractTaskCheckbox(_ text: String) -> (Bool?, String) {
        let chars = Array(text)
        guard chars.count >= 3, chars[0] == "[", chars[2] == "]" else {
            return (nil, text)
        }
        let stateChar = chars[1]
        let checked: Bool
        if stateChar == " " {
            checked = false
        } else if stateChar == "x" || stateChar == "X" {
            checked = true
        } else {
            return (nil, text)
        }
        if chars.count == 3 {
            return (checked, "")
        }
        guard isHorizontalSpace(chars[3]) else { return (nil, text) }
        return (checked, String(chars.dropFirst(4)))
    }

    private static func consumeList(
        _ lines: [String],
        start: Int,
        firstMarker: ListMarker,
        depth: Int
    ) -> (ChatMarkdownBlock, Int) {
        let baseIndent = firstMarker.indent
        let ordered = firstMarker.ordered
        var items: [ChatMarkdownListItem] = []
        var index = start

        while index < lines.count {
            guard let marker = parseListMarker(lines[index]),
                  marker.indent == baseIndent,
                  marker.ordered == ordered,
                  !isThematicBreak(lines[index])
            else {
                break
            }

            var itemLines: [String] = [marker.remainder]
            index += 1

            var activeFence: FenceOpen? = parseFenceOpen(marker.remainder)
            var continuationStrip: Int?

            while index < lines.count {
                let candidate = lines[index]

                if let fence = activeFence {
                    let stripped = stripUpTo(candidate, spaces: continuationStrip ?? marker.contentIndent)
                    itemLines.append(stripped)
                    if isFenceClose(stripped, open: fence) {
                        activeFence = nil
                    }
                    index += 1
                    continue
                }

                if isBlank(candidate) {
                    // Look ahead past consecutive blank lines to see if the list item or list continues.
                    var lookahead = index
                    while lookahead < lines.count, isBlank(lines[lookahead]) {
                        lookahead += 1
                    }
                    guard lookahead < lines.count else {
                        index = lookahead
                        break
                    }
                    let nextLine = lines[lookahead]
                    let nextIndent = leadingSpaceCount(nextLine)
                    if nextIndent > baseIndent {
                        for _ in index..<lookahead { itemLines.append("") }
                        index = lookahead
                        continue
                    }
                    if let nextMarker = parseListMarker(nextLine),
                       nextMarker.indent == baseIndent,
                       nextMarker.ordered == ordered,
                       !isThematicBreak(nextLine)
                    {
                        index = lookahead
                        break
                    }
                    index = lookahead
                    break
                }

                let candidateIndent = leadingSpaceCount(candidate)
                if candidateIndent <= baseIndent {
                    if isThematicBreak(candidate)
                        || parseAtxHeading(candidate) != nil
                        || parseFenceOpen(candidate) != nil
                        || isBlockQuoteLine(candidate)
                    {
                        break
                    }
                    if let nextMarker = parseListMarker(candidate), nextMarker.indent <= baseIndent {
                        break
                    }
                    // Lazy continuation line inside the current item paragraph.
                    itemLines.append(candidate.trimmingCharacters(in: .whitespaces))
                    index += 1
                    continue
                }

                // Indented continuation (nested list, indented paragraph, code block, or blockquote).
                let stripCount = continuationStrip ?? min(candidateIndent, marker.contentIndent)
                if continuationStrip == nil {
                    continuationStrip = stripCount
                }
                let stripped = stripUpTo(candidate, spaces: stripCount)
                if let opened = parseFenceOpen(stripped) {
                    activeFence = opened
                }
                itemLines.append(stripped)
                index += 1
            }

            let parsedBlocks = parseBlocks(itemLines, depth: depth + 1)
            let finalBlocks: [ChatMarkdownBlock] = parsedBlocks.isEmpty ? [.paragraph([])] : parsedBlocks
            items.append(ChatMarkdownListItem(
                ordinal: marker.ordinal,
                checked: marker.checked,
                blocks: finalBlocks
            ))
        }

        return (.list(ordered: ordered, items: items), index)
    }

    // MARK: - Paragraphs & Setext Headings

    private static func consumeParagraphOrSetext(
        _ lines: [String],
        start: Int,
        depth: Int
    ) -> (ChatMarkdownBlock, Int) {
        var collected: [String] = [lines[start]]
        var index = start + 1

        while index < lines.count {
            let line = lines[index]
            if isBlank(line) { break }

            if let level = parseSetextLevel(line) {
                let text = collected.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return (.heading(level: level, inlines: parseInlines(text, depth: 0)), index + 1)
            }

            if parseFenceOpen(line) != nil
                || parseAtxHeading(line) != nil
                || isThematicBreak(line)
                || (depth < maxBlockDepth && isBlockQuoteLine(line))
            {
                break
            }

            if index + 1 < lines.count,
               let alignments = parseTableDelimiterRow(lines[index + 1]),
               let headerCells = parseTableRowCells(line),
               headerCells.count == alignments.count
            {
                break
            }

            if depth < maxBlockDepth, let marker = parseListMarker(line), !marker.remainder.isEmpty {
                break
            }

            collected.append(line)
            index += 1
        }

        let joined = collected.joined(separator: "\n")
        return (.paragraph(parseInlines(joined, depth: 0)), index)
    }

    // MARK: - Inline Parsing

    public static func parseInlines(_ raw: String) -> [ChatMarkdownInline] {
        parseInlines(raw, depth: 0)
    }

    private static func parseInlines(_ raw: String, depth: Int) -> [ChatMarkdownInline] {
        guard !raw.isEmpty else { return [] }
        let chars = Array(raw)
        var result: [ChatMarkdownInline] = []
        var textBuffer = ""
        var i = 0

        func flushText() {
            guard !textBuffer.isEmpty else { return }
            if case .text(let prev) = result.last {
                result[result.count - 1] = .text(prev + textBuffer)
            } else {
                result.append(.text(textBuffer))
            }
            textBuffer = ""
        }

        while i < chars.count {
            let ch = chars[i]

            // Soft line break
            if ch == "\n" {
                flushText()
                result.append(.softBreak)
                i += 1
                continue
            }

            // Backslash escape for ASCII punctuation
            if ch == "\\", i + 1 < chars.count, isEscapablePunctuation(chars[i + 1]) {
                textBuffer.append(chars[i + 1])
                i += 2
                continue
            }

            // Inline code span
            if ch == "`" {
                var tickCount = 0
                while i + tickCount < chars.count, chars[i + tickCount] == "`" {
                    tickCount += 1
                }
                if let closeStart = findClosingBackticks(in: chars, from: i + tickCount, count: tickCount) {
                    var content = String(chars[(i + tickCount)..<closeStart])
                    if content.count >= 2,
                       content.first == " ",
                       content.last == " ",
                       content.contains(where: { $0 != " " })
                    {
                        content = String(content.dropFirst().dropLast())
                    }
                    flushText()
                    result.append(.code(content))
                    i = closeStart + tickCount
                    continue
                } else {
                    textBuffer.append(contentsOf: repeatElement("`", count: tickCount))
                    i += tickCount
                    continue
                }
            }

            // Markdown image -> safe fallback text
            if ch == "!", i + 1 < chars.count, chars[i + 1] == "[",
               let parsed = parseBracketLink(in: chars, openBracketIndex: i + 1)
            {
                flushText()
                result.append(.imageFallback(alt: parsed.label.trimmingCharacters(in: .whitespacesAndNewlines)))
                i = parsed.nextIndex
                continue
            }

            // Markdown link [label](url)
            if ch == "[", depth < maxInlineDepth,
               let parsed = parseBracketLink(in: chars, openBracketIndex: i)
            {
                flushText()
                let labelInlines = parseInlines(parsed.label, depth: depth + 1)
                if let url = safeExternalURL(from: parsed.destination) {
                    result.append(.link(label: labelInlines.isEmpty ? [.text(url.absoluteString)] : labelInlines, url: url))
                } else {
                    appendCoalescing(labelInlines, to: &result)
                }
                i = parsed.nextIndex
                continue
            }

            // Angle-bracket autolink <https://...>
            if ch == "<", let (url, urlText, nextIndex) = parseAngleAutolink(in: chars, from: i) {
                flushText()
                result.append(.link(label: [.text(urlText)], url: url))
                i = nextIndex
                continue
            }

            // Bare http(s):// autolink
            if (ch == "h" || ch == "H"),
               let (url, urlText, nextIndex) = parseBareAutolink(in: chars, from: i)
            {
                flushText()
                result.append(.link(label: [.text(urlText)], url: url))
                i = nextIndex
                continue
            }

            // Strikethrough ~~...~~
            if ch == "~", i + 1 < chars.count, chars[i + 1] == "~", depth < maxInlineDepth {
                if let closeIndex = findClosingDelimiter(in: chars, from: i + 2, marker: "~", count: 2, requireWordBoundary: false) {
                    let inner = String(chars[(i + 2)..<closeIndex])
                    if !inner.isEmpty, !inner.first!.isWhitespace, !inner.last!.isWhitespace {
                        flushText()
                        result.append(.strikethrough(parseInlines(inner, depth: depth + 1)))
                        i = closeIndex + 2
                        continue
                    }
                }
            }

            // Bold-italic ***...*** or ___...___
            if (ch == "*" || ch == "_"),
               i + 2 < chars.count,
               chars[i + 1] == ch,
               chars[i + 2] == ch,
               depth < maxInlineDepth
            {
                let needsBoundary = (ch == "_")
                let validOpen = !needsBoundary || !isAsciiWordChar(i > 0 ? chars[i - 1] : nil)
                if validOpen,
                   let closeIndex = findClosingDelimiter(in: chars, from: i + 3, marker: ch, count: 3, requireWordBoundary: needsBoundary)
                {
                    let inner = String(chars[(i + 3)..<closeIndex])
                    if !inner.isEmpty, !inner.first!.isWhitespace, !inner.last!.isWhitespace {
                        flushText()
                        result.append(.strong([.emphasis(parseInlines(inner, depth: depth + 1))]))
                        i = closeIndex + 3
                        continue
                    }
                }
            }

            // Bold **...** or __...__
            if (ch == "*" || ch == "_"),
               i + 1 < chars.count,
               chars[i + 1] == ch,
               depth < maxInlineDepth
            {
                let needsBoundary = (ch == "_")
                let validOpen = !needsBoundary || !isAsciiWordChar(i > 0 ? chars[i - 1] : nil)
                if validOpen,
                   let closeIndex = findClosingDelimiter(in: chars, from: i + 2, marker: ch, count: 2, requireWordBoundary: needsBoundary)
                {
                    let inner = String(chars[(i + 2)..<closeIndex])
                    if !inner.isEmpty, !inner.first!.isWhitespace, !inner.last!.isWhitespace {
                        flushText()
                        result.append(.strong(parseInlines(inner, depth: depth + 1)))
                        i = closeIndex + 2
                        continue
                    }
                }
            }

            // Italic *...* or _..._
            if (ch == "*" || ch == "_"), depth < maxInlineDepth {
                let needsBoundary = (ch == "_")
                let validOpen = !needsBoundary || !isAsciiWordChar(i > 0 ? chars[i - 1] : nil)
                let notDouble = (i + 1 >= chars.count || chars[i + 1] != ch)
                if validOpen && notDouble,
                   let closeIndex = findClosingDelimiter(in: chars, from: i + 1, marker: ch, count: 1, requireWordBoundary: needsBoundary)
                {
                    let inner = String(chars[(i + 1)..<closeIndex])
                    if !inner.isEmpty, !inner.first!.isWhitespace, !inner.last!.isWhitespace {
                        flushText()
                        result.append(.emphasis(parseInlines(inner, depth: depth + 1)))
                        i = closeIndex + 1
                        continue
                    }
                }
            }

            textBuffer.append(ch)
            i += 1
        }

        flushText()
        return result
    }

    // MARK: - Inline Scanning Helpers

    private static func findClosingBackticks(in chars: [Character], from start: Int, count: Int) -> Int? {
        var i = start
        while i < chars.count {
            if chars[i] == "`" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" {
                    run += 1
                }
                if run == count {
                    return i
                }
                i += run
                continue
            }
            i += 1
        }
        return nil
    }

    private static func findClosingDelimiter(
        in chars: [Character],
        from start: Int,
        marker: Character,
        count: Int,
        requireWordBoundary: Bool
    ) -> Int? {
        var i = start
        while i + count <= chars.count {
            let ch = chars[i]

            if ch == "\\", i + 1 < chars.count {
                i += 2
                continue
            }

            // Skip inline code spans so markers inside `...` never close outer emphasis.
            if ch == "`" {
                var ticks = 0
                while i + ticks < chars.count, chars[i + ticks] == "`" {
                    ticks += 1
                }
                if let close = findClosingBackticks(in: chars, from: i + ticks, count: ticks) {
                    i = close + ticks
                } else {
                    i += ticks
                }
                continue
            }

            if ch == marker {
                var run = 0
                while i + run < chars.count, chars[i + run] == marker {
                    run += 1
                }
                let boundaryOK = !requireWordBoundary || !isAsciiWordChar(i + count < chars.count ? chars[i + count] : nil)
                if count == 1 {
                    // For single `*` / `_`, only match an exact single run (or trailing single of a 3+ run when closing `***`).
                    if run == 1 && boundaryOK && i > start && !chars[i - 1].isWhitespace {
                        return i
                    }
                } else if run >= count && boundaryOK && i > start && !chars[i - 1].isWhitespace {
                    // Take the last `count` markers of a longer run (e.g. `**a *b***` closes `*` then `**`).
                    return i + (run - count)
                }
                i += run
                continue
            }

            i += 1
        }
        return nil
    }

    private struct BracketLinkMatch {
        let label: String
        let destination: String
        let nextIndex: Int
    }

    private static func parseBracketLink(in chars: [Character], openBracketIndex: Int) -> BracketLinkMatch? {
        var i = openBracketIndex + 1
        var bracketDepth = 1
        while i < chars.count, bracketDepth > 0 {
            let ch = chars[i]
            if ch == "\\", i + 1 < chars.count {
                i += 2
                continue
            }
            if ch == "`" {
                var ticks = 0
                while i + ticks < chars.count, chars[i + ticks] == "`" { ticks += 1 }
                if let close = findClosingBackticks(in: chars, from: i + ticks, count: ticks) {
                    i = close + ticks
                } else {
                    i += ticks
                }
                continue
            }
            if ch == "[" { bracketDepth += 1 }
            else if ch == "]" { bracketDepth -= 1 }
            i += 1
        }
        guard bracketDepth == 0 else { return nil }
        let closeBracketIndex = i - 1
        guard closeBracketIndex + 1 < chars.count, chars[closeBracketIndex + 1] == "(" else { return nil }

        let label = String(chars[(openBracketIndex + 1)..<closeBracketIndex])
        var j = closeBracketIndex + 2
        var parenDepth = 1
        while j < chars.count, parenDepth > 0 {
            let ch = chars[j]
            if ch == "\\", j + 1 < chars.count {
                j += 2
                continue
            }
            if ch == "\n" { return nil }
            if ch == "(" { parenDepth += 1 }
            else if ch == ")" { parenDepth -= 1 }
            j += 1
        }
        guard parenDepth == 0 else { return nil }
        let rawTarget = String(chars[(closeBracketIndex + 2)..<(j - 1)]).trimmingCharacters(in: .whitespaces)
        let destination = extractLinkDestination(rawTarget)
        return BracketLinkMatch(label: label, destination: destination, nextIndex: j)
    }

    private static func extractLinkDestination(_ raw: String) -> String {
        if raw.hasPrefix("<"), let endAngle = raw.firstIndex(of: ">") {
            return String(raw[raw.index(after: raw.startIndex)..<endAngle])
        }
        if let firstSpace = raw.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            return String(raw[..<firstSpace])
        }
        return raw
    }

    private static func parseAngleAutolink(in chars: [Character], from start: Int) -> (URL, String, Int)? {
        var i = start + 1
        while i < chars.count {
            let ch = chars[i]
            if ch == ">" {
                let candidate = String(chars[(start + 1)..<i])
                guard let url = safeExternalURL(from: candidate) else { return nil }
                return (url, candidate, i + 1)
            }
            if ch.isWhitespace || ch == "<" { return nil }
            i += 1
        }
        return nil
    }

    private static func parseBareAutolink(in chars: [Character], from start: Int) -> (URL, String, Int)? {
        // Must not be mid-word or inside an unclosed Markdown link destination `](https://...`.
        if start > 0, isAsciiWordChar(chars[start - 1]) { return nil }
        if start >= 2, chars[start - 1] == "(", chars[start - 2] == "]" { return nil }
        let remaining = chars.count - start
        guard remaining >= 8 else { return nil }
        let prefix = String(chars[start..<min(chars.count, start + 8)]).lowercased()
        guard prefix.hasPrefix("https://") || prefix.hasPrefix("http://") else { return nil }

        var end = start
        while end < chars.count {
            let ch = chars[end]
            if ch.isWhitespace || ch == "<" || ch == ">" || ch == "\"" || ch == "'" || isCjkStopPunctuation(ch) {
                break
            }
            end += 1
        }

        while end > start {
            let last = chars[end - 1]
            if last == "." || last == "," || last == ";" || last == ":" || last == "!" || last == "?" {
                end -= 1
                continue
            }
            if last == ")" {
                let slice = chars[start..<end]
                let opens = slice.filter { $0 == "(" }.count
                let closes = slice.filter { $0 == ")" }.count
                if closes > opens {
                    end -= 1
                    continue
                }
            }
            break
        }

        let candidate = String(chars[start..<end])
        guard let url = safeExternalURL(from: candidate) else { return nil }
        return (url, candidate, end)
    }

    // MARK: - Low-Level Character Helpers

    private static func appendCoalescing(_ items: [ChatMarkdownInline], to result: inout [ChatMarkdownInline]) {
        for item in items {
            if case .text(let next) = item, case .text(let prev) = result.last {
                result[result.count - 1] = .text(prev + next)
            } else {
                result.append(item)
            }
        }
    }

    private static func isBlank(_ line: String) -> Bool {
        line.allSatisfy(isHorizontalSpace)
    }

    private static func isHorizontalSpace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t"
    }

    private static func leadingSpaceCount(_ line: String) -> Int {
        leadingIndentAndRest(line).indent
    }

    private static func leadingIndentAndRest(_ line: String) -> (indent: Int, rest: Substring) {
        var count = 0
        var cursor = line.startIndex
        while cursor < line.endIndex {
            let ch = line[cursor]
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 4 }
            else { break }
            cursor = line.index(after: cursor)
        }
        return (count, line[cursor...])
    }

    private static func stripLeadingSpaces(_ line: String, maxCount: Int) -> (Int, Substring) {
        var count = 0
        var cursor = line.startIndex
        while cursor < line.endIndex, count < maxCount, line[cursor] == " " {
            count += 1
            cursor = line.index(after: cursor)
        }
        return (count, line[cursor...])
    }

    private static func stripUpTo(_ line: String, spaces: Int) -> String {
        var remaining = spaces
        var cursor = line.startIndex
        while cursor < line.endIndex, remaining > 0 {
            let ch = line[cursor]
            if ch == " " {
                remaining -= 1
                cursor = line.index(after: cursor)
            } else if ch == "\t" {
                remaining = max(0, remaining - 4)
                cursor = line.index(after: cursor)
            } else {
                break
            }
        }
        return String(line[cursor...])
    }

    private static func isAsciiWordChar(_ ch: Character?) -> Bool {
        guard let ch, ch.isASCII else { return false }
        return ch.isLetter || ch.isNumber
    }

    private static func isEscapablePunctuation(_ ch: Character) -> Bool {
        switch ch {
        case "\\", "`", "*", "_", "{", "}", "[", "]", "(", ")", "#", "+", "-", ".", "!", "|", "~", ">":
            return true
        default:
            return false
        }
    }

    private static func isCjkStopPunctuation(_ ch: Character) -> Bool {
        switch ch {
        case "，", "。", "；", "：", "！", "？", "（", "）", "【", "】", "《", "》", "「", "」", "『", "』", "、":
            return true
        default:
            return false
        }
    }
}
