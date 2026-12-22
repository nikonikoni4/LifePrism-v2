import ChatContext
import SwiftUI

/// Renders GFM Markdown for iOS chat messages using `ChatMarkdownParser`.
/// Conforms to `Equatable` so unchanged history turns skip re-parsing while the user types.
struct ChatMarkdownView: View, Equatable {
    let text: String
    let palette: LifePrismPalette
    var isUserBubble: Bool = false

    static func == (lhs: ChatMarkdownView, rhs: ChatMarkdownView) -> Bool {
        lhs.text == rhs.text
            && lhs.isUserBubble == rhs.isUserBubble
            && lhs.palette.phase == rhs.palette.phase
    }

    var body: some View {
        let blocks = ChatMarkdownParser.parse(text)
        ChatMarkdownBlocksView(
            blocks: blocks,
            palette: palette,
            textColor: palette.ink,
            isUserBubble: isUserBubble,
            blockSpacing: isUserBubble ? 8 : 10,
            listDepth: 0
        )
        .environment(\.openURL, OpenURLAction { url in
            guard let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host,
                  !host.isEmpty
            else {
                return .discarded
            }
            return .systemAction
        })
    }
}

private struct ChatMarkdownBlocksView: View {
    let blocks: [ChatMarkdownBlock]
    let palette: LifePrismPalette
    let textColor: Color
    let isUserBubble: Bool
    let blockSpacing: CGFloat
    let listDepth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: blockSpacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: ChatMarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let inlines):
            let style = headingStyle(for: level)
            Text(buildAttributedString(from: inlines, baseFont: style.font, baseColor: textColor))
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, style.topPadding)
                .frame(maxWidth: isUserBubble ? nil : .infinity, alignment: .leading)

        case .paragraph(let inlines):
            Text(buildAttributedString(from: inlines, baseFont: .body, baseColor: textColor))
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: isUserBubble ? nil : .infinity, alignment: .leading)

        case .codeBlock(let language, let code, _):
            ChatCodeBlockView(
                language: language,
                code: code,
                palette: palette,
                isUserBubble: isUserBubble
            )

        case .blockQuote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(palette.brand.opacity(0.65))
                    .frame(width: 3)
                ChatMarkdownBlocksView(
                    blocks: inner,
                    palette: palette,
                    textColor: palette.mute,
                    isUserBubble: isUserBubble,
                    blockSpacing: 6,
                    listDepth: listDepth
                )
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .frame(maxWidth: isUserBubble ? nil : .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isUserBubble ? palette.card.opacity(0.55) : palette.soft.opacity(0.55))
            )

        case .list(let ordered, let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        listMarker(ordered: ordered, index: idx, item: item)
                        ChatMarkdownBlocksView(
                            blocks: item.blocks,
                            palette: palette,
                            textColor: textColor,
                            isUserBubble: isUserBubble,
                            blockSpacing: 5,
                            listDepth: listDepth + 1
                        )
                    }
                    .frame(maxWidth: isUserBubble ? nil : .infinity, alignment: .leading)
                }
            }
            .padding(.leading, listDepth == 0 ? 2 : 6)

        case .table(let headers, let alignments, let rows):
            ChatMarkdownTableView(
                headers: headers,
                alignments: alignments,
                rows: rows,
                palette: palette,
                isUserBubble: isUserBubble,
                buildCellText: { inlines, bold in
                    buildAttributedString(
                        from: inlines,
                        baseFont: bold ? .subheadline.weight(.semibold) : .subheadline,
                        baseColor: textColor
                    )
                }
            )

        case .thematicBreak:
            Rectangle()
                .fill(palette.line)
                .frame(height: 1)
                .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func listMarker(ordered: Bool, index: Int, item: ChatMarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(checked ? palette.brand : palette.mute)
                .frame(minWidth: 16, alignment: .center)
        } else if ordered {
            Text("\(item.ordinal ?? (index + 1)).")
                .font(.body.monospacedDigit())
                .foregroundColor(palette.mute)
                .frame(minWidth: 18, alignment: .trailing)
        } else {
            Text(listDepth == 0 ? "•" : "◦")
                .font(.body.weight(.semibold))
                .foregroundColor(palette.brand)
                .frame(minWidth: 12, alignment: .center)
        }
    }

    private func headingStyle(for level: Int) -> (font: Font, topPadding: CGFloat) {
        switch level {
        case 1: return (.title3.weight(.semibold), 6)
        case 2: return (.headline.weight(.semibold), 5)
        case 3: return (.system(size: 16.5, weight: .semibold), 4)
        default: return (.body.weight(.semibold), 2)
        }
    }

    // MARK: - Inline AttributedString Builder

    private struct InlineStyle {
        var bold = false
        var italic = false
        var strikethrough = false
        var linkURL: URL?
    }

    private func buildAttributedString(
        from inlines: [ChatMarkdownInline],
        baseFont: Font,
        baseColor: Color
    ) -> AttributedString {
        var output = AttributedString()
        appendInlines(
            inlines,
            style: InlineStyle(),
            baseFont: baseFont,
            baseColor: baseColor,
            into: &output
        )
        return output
    }

    private func appendInlines(
        _ inlines: [ChatMarkdownInline],
        style: InlineStyle,
        baseFont: Font,
        baseColor: Color,
        into output: inout AttributedString
    ) {
        for inline in inlines {
            switch inline {
            case .text(let string):
                var segment = AttributedString(string)
                var font = baseFont
                if style.bold { font = font.bold() }
                if style.italic { font = font.italic() }
                segment.font = font
                segment.foregroundColor = style.linkURL != nil ? palette.brand : baseColor
                if style.strikethrough {
                    segment.strikethroughStyle = .single
                }
                if let url = style.linkURL {
                    segment.link = url
                    segment.underlineStyle = .single
                }
                output.append(segment)

            case .strong(let children):
                var next = style
                next.bold = true
                appendInlines(children, style: next, baseFont: baseFont, baseColor: baseColor, into: &output)

            case .emphasis(let children):
                var next = style
                next.italic = true
                appendInlines(children, style: next, baseFont: baseFont, baseColor: baseColor, into: &output)

            case .strikethrough(let children):
                var next = style
                next.strikethrough = true
                appendInlines(children, style: next, baseFont: baseFont, baseColor: baseColor, into: &output)

            case .code(let code):
                var segment = AttributedString(" \(code) ")
                segment.font = .callout.monospaced()
                segment.foregroundColor = style.linkURL != nil ? palette.brand : palette.ink
                segment.backgroundColor = isUserBubble ? palette.card.opacity(0.85) : palette.soft
                if style.strikethrough {
                    segment.strikethroughStyle = .single
                }
                if let url = style.linkURL {
                    segment.link = url
                }
                output.append(segment)

            case .link(let label, let url):
                var next = style
                next.linkURL = url
                appendInlines(label, style: next, baseFont: baseFont, baseColor: baseColor, into: &output)

            case .imageFallback(let alt):
                let caption = alt.isEmpty ? "[图片]" : "[图片：\(alt)]"
                var segment = AttributedString(caption)
                segment.font = .caption
                segment.foregroundColor = palette.mute
                segment.backgroundColor = isUserBubble ? palette.card.opacity(0.75) : palette.soft
                output.append(segment)

            case .softBreak:
                output.append(AttributedString("\n"))
            }
        }
    }
}

private struct ChatCodeBlockView: View {
    let language: String?
    let code: String
    let palette: LifePrismPalette
    let isUserBubble: Bool

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language?.isEmpty == false ? language! : "代码")
                    .font(.caption.monospaced())
                    .foregroundColor(palette.mute)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    copyTextToPasteboard(code)
                    copied = true
                    resetTask?.cancel()
                    resetTask = Task {
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        guard !Task.isCancelled else { return }
                        copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        Text(copied ? "已复制" : "复制")
                    }
                    .font(.caption)
                    .foregroundColor(copied ? palette.brand : palette.mute)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "已复制代码" : "复制代码")
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(isUserBubble ? palette.soft.opacity(0.65) : palette.soft)

            ScrollView(.horizontal, showsIndicators: true) {
                Text(verbatim: code)
                    .font(.system(size: 13.5, design: .monospaced))
                    .foregroundColor(palette.ink)
                    .lineSpacing(3)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isUserBubble ? palette.card.opacity(0.9) : palette.soft.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(palette.line, lineWidth: 1)
        )
        .onDisappear {
            resetTask?.cancel()
        }
    }
}

private struct ChatMarkdownTableView: View {
    let headers: [[ChatMarkdownInline]]
    let alignments: [ChatMarkdownAlignment]
    let rows: [[[ChatMarkdownInline]]]
    let palette: LifePrismPalette
    let isUserBubble: Bool
    let buildCellText: ([ChatMarkdownInline], Bool) -> AttributedString

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { col, cell in
                        cellView(
                            cell,
                            col: col,
                            isHeader: true,
                            isLastCol: col == headers.count - 1,
                            background: isUserBubble ? palette.card.opacity(0.85) : palette.soft
                        )
                    }
                }

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    let rowBg = rowIdx.isMultiple(of: 2) ? Color.clear : palette.soft.opacity(0.32)
                    Rectangle()
                        .fill(palette.line)
                        .frame(height: 0.75)
                        .gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(0..<headers.count, id: \.self) { col in
                            let cell = col < row.count ? row[col] : []
                            cellView(
                                cell,
                                col: col,
                                isHeader: false,
                                isLastCol: col == headers.count - 1,
                                background: rowBg
                            )
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(palette.line, lineWidth: 1)
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cellView(
        _ inlines: [ChatMarkdownInline],
        col: Int,
        isHeader: Bool,
        isLastCol: Bool,
        background: Color
    ) -> some View {
        let align = col < alignments.count ? alignments[col] : .leading
        return Text(buildCellText(inlines, isHeader))
            .multilineTextAlignment(textAlignment(align))
            .lineSpacing(3)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(minWidth: 64, maxWidth: 220, maxHeight: .infinity, alignment: frameAlignment(align))
            .background(background)
            .overlay(alignment: .trailing) {
                if !isLastCol {
                    Rectangle().fill(palette.line.opacity(0.75)).frame(width: 0.75)
                }
            }
    }

    private func frameAlignment(_ alignment: ChatMarkdownAlignment) -> Alignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private func textAlignment(_ alignment: ChatMarkdownAlignment) -> TextAlignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}
