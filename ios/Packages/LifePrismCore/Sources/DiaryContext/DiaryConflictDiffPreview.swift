import Foundation
import LifePrismShared

public struct DiaryDiffLine: Sendable, Equatable, Identifiable {
    public var id: Int { lineNumber }
    public let lineNumber: Int
    public let text: String
    public let isMismatch: Bool

    public init(lineNumber: Int, text: String, isMismatch: Bool) {
        self.lineNumber = lineNumber
        self.text = text
        self.isMismatch = isMismatch
    }
}

public struct DiaryDiffPreviewSide: Sendable, Equatable {
    public let previewLines: [DiaryDiffLine]
    public let fullLines: [DiaryDiffLine]
    public let collapsedPrefixLines: Int
    public let collapsedSuffixLines: Int
    public let prefixNote: String?
    public let suffixNote: String?
    public let totalLineCount: Int

    public var isTruncated: Bool {
        collapsedPrefixLines > 0
            || collapsedSuffixLines > 0
            || prefixNote != nil
            || suffixNote != nil
    }

    public init(
        previewLines: [DiaryDiffLine],
        fullLines: [DiaryDiffLine],
        collapsedPrefixLines: Int,
        collapsedSuffixLines: Int,
        prefixNote: String?,
        suffixNote: String?,
        totalLineCount: Int
    ) {
        self.previewLines = previewLines
        self.fullLines = fullLines
        self.collapsedPrefixLines = collapsedPrefixLines
        self.collapsedSuffixLines = collapsedSuffixLines
        self.prefixNote = prefixNote
        self.suffixNote = suffixNote
        self.totalLineCount = totalLineCount
    }
}

public struct DiaryConflictDiffPreview: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case currentDeleted
        case currentAbsent
        case identical
        case lineDiff(firstMismatchLine: Int)
        case singleLineDiff(firstMismatchCharOffset: Int)
    }

    public let kind: Kind
    public let caption: String
    public let currentSide: DiaryDiffPreviewSide?
    public let conflictSide: DiaryDiffPreviewSide

    public init(
        kind: Kind,
        caption: String,
        currentSide: DiaryDiffPreviewSide?,
        conflictSide: DiaryDiffPreviewSide
    ) {
        self.kind = kind
        self.caption = caption
        self.currentSide = currentSide
        self.conflictSide = conflictSide
    }
}

public func buildDiaryConflictDiffPreview(
    review: DiaryConflictReview,
    maxPreviewLines: Int = 6,
    singleLineThreshold: Int = 100,
    singleLineLeadingContext: Int = 24
) -> DiaryConflictDiffPreview {
    buildDiaryConflictDiffPreview(
        currentState: review.currentSnapshot.state,
        currentContentMd: review.current?.contentMd,
        conflictContentMd: review.conflict.contentMd,
        maxPreviewLines: maxPreviewLines,
        singleLineThreshold: singleLineThreshold,
        singleLineLeadingContext: singleLineLeadingContext
    )
}

public func buildDiaryConflictDiffPreview(
    currentState: ResourceState,
    currentContentMd: String?,
    conflictContentMd: String,
    maxPreviewLines: Int = 6,
    singleLineThreshold: Int = 100,
    singleLineLeadingContext: Int = 24
) -> DiaryConflictDiffPreview {
    let normalizedConflict = normalizeDiaryContent(conflictContentMd)
    let conflictLines = normalizedConflict.components(separatedBy: "\n")
    let previewLimit = max(1, maxPreviewLines)

    switch currentState {
    case .deleted:
        return DiaryConflictDiffPreview(
            kind: .currentDeleted,
            caption: "当前日记已删除",
            currentSide: nil,
            conflictSide: makeLineSide(
                lines: conflictLines,
                anchor: 0,
                maxPreviewLines: previewLimit,
                mismatchIndex: nil
            )
        )
    case .absent:
        return DiaryConflictDiffPreview(
            kind: .currentAbsent,
            caption: "当前暂无日记",
            currentSide: nil,
            conflictSide: makeLineSide(
                lines: conflictLines,
                anchor: 0,
                maxPreviewLines: previewLimit,
                mismatchIndex: nil
            )
        )
    case .active:
        break
    }

    let normalizedCurrent = normalizeDiaryContent(currentContentMd ?? "")
    let currentLines = normalizedCurrent.components(separatedBy: "\n")

    if utf8Equal(normalizedCurrent, normalizedConflict) {
        return DiaryConflictDiffPreview(
            kind: .identical,
            caption: "两版正文一致",
            currentSide: makeLineSide(
                lines: currentLines,
                anchor: 0,
                maxPreviewLines: previewLimit,
                mismatchIndex: nil
            ),
            conflictSide: makeLineSide(
                lines: conflictLines,
                anchor: 0,
                maxPreviewLines: previewLimit,
                mismatchIndex: nil
            )
        )
    }

    if currentLines.count == 1,
       conflictLines.count == 1,
       max(normalizedCurrent.count, normalizedConflict.count) > singleLineThreshold
    {
        let offset = commonCharacterPrefixCount(normalizedCurrent, normalizedConflict)
        let charAnchor = max(0, offset - max(0, singleLineLeadingContext))
        return DiaryConflictDiffPreview(
            kind: .singleLineDiff(firstMismatchCharOffset: offset),
            caption: "正文内容有差异",
            currentSide: makeSingleLineSide(
                fullText: normalizedCurrent,
                charAnchor: charAnchor,
                leadingContext: max(0, singleLineLeadingContext)
            ),
            conflictSide: makeSingleLineSide(
                fullText: normalizedConflict,
                charAnchor: charAnchor,
                leadingContext: max(0, singleLineLeadingContext)
            )
        )
    }

    let sharedCount = min(currentLines.count, conflictLines.count)
    var firstMismatch = 0
    while firstMismatch < sharedCount && utf8Equal(currentLines[firstMismatch], conflictLines[firstMismatch]) {
        firstMismatch += 1
    }
    let anchor = max(0, firstMismatch - 1)

    return DiaryConflictDiffPreview(
        kind: .lineDiff(firstMismatchLine: firstMismatch + 1),
        caption: "第 \(firstMismatch + 1) 行起有差异",
        currentSide: makeLineSide(
            lines: currentLines,
            anchor: anchor,
            maxPreviewLines: previewLimit,
            mismatchIndex: firstMismatch
        ),
        conflictSide: makeLineSide(
            lines: conflictLines,
            anchor: anchor,
            maxPreviewLines: previewLimit,
            mismatchIndex: firstMismatch
        )
    )
}

private func makeLineSide(
    lines: [String],
    anchor: Int,
    maxPreviewLines: Int,
    mismatchIndex: Int?
) -> DiaryDiffPreviewSide {
    let safeAnchor = min(max(0, anchor), max(0, lines.count - 1))
    let end = min(lines.count, safeAnchor + maxPreviewLines)
    let preview = (safeAnchor..<end).map { idx in
        DiaryDiffLine(
            lineNumber: idx + 1,
            text: lines[idx],
            isMismatch: mismatchIndex == idx
        )
    }
    let full = lines.enumerated().map { idx, line in
        DiaryDiffLine(
            lineNumber: idx + 1,
            text: line,
            isMismatch: mismatchIndex == idx
        )
    }
    let suffix = max(0, lines.count - end)
    return DiaryDiffPreviewSide(
        previewLines: preview,
        fullLines: full,
        collapsedPrefixLines: safeAnchor,
        collapsedSuffixLines: suffix,
        prefixNote: safeAnchor > 0 ? "前 \(safeAnchor) 行相同" : nil,
        suffixNote: suffix > 0 ? "还有 \(suffix) 行" : nil,
        totalLineCount: lines.count
    )
}

private func makeSingleLineSide(
    fullText: String,
    charAnchor: Int,
    leadingContext: Int
) -> DiaryDiffPreviewSide {
    let effectiveAnchor: Int
    if charAnchor <= 0 {
        effectiveAnchor = 0
    } else if charAnchor < fullText.count {
        effectiveAnchor = charAnchor
    } else {
        effectiveAnchor = max(0, fullText.count - leadingContext)
    }
    let previewText: String
    if effectiveAnchor > 0 {
        let startIdx = fullText.index(fullText.startIndex, offsetBy: effectiveAnchor)
        previewText = "…" + String(fullText[startIdx...])
    } else {
        previewText = fullText
    }
    return DiaryDiffPreviewSide(
        previewLines: [DiaryDiffLine(lineNumber: 1, text: previewText, isMismatch: true)],
        fullLines: [DiaryDiffLine(lineNumber: 1, text: fullText, isMismatch: true)],
        collapsedPrefixLines: 0,
        collapsedSuffixLines: 0,
        prefixNote: effectiveAnchor > 0 ? "前文相同" : nil,
        suffixNote: nil,
        totalLineCount: 1
    )
}

private func commonCharacterPrefixCount(_ lhs: String, _ rhs: String) -> Int {
    var count = 0
    var i = lhs.startIndex
    var j = rhs.startIndex
    while i < lhs.endIndex && j < rhs.endIndex && lhs[i] == rhs[j] {
        count += 1
        i = lhs.index(after: i)
        j = rhs.index(after: j)
    }
    return count
}
