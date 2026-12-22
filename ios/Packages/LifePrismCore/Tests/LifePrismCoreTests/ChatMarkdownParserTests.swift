import ChatContext
import Foundation
import XCTest

final class ChatMarkdownParserTests: XCTestCase {
    func testHeadingsParagraphsAndSoftLineBreaks() {
        let md = """
        # 一级标题
        ## **重点**二级标题

        第一行正文
        第二行保留换行

        ---
        """
        let blocks = ChatMarkdownParser.parse(md)
        XCTAssertEqual(blocks, [
            .heading(level: 1, inlines: [.text("一级标题")]),
            .heading(level: 2, inlines: [.strong([.text("重点")]), .text("二级标题")]),
            .paragraph([.text("第一行正文"), .softBreak, .text("第二行保留换行")]),
            .thematicBreak,
        ])
    }

    func testCjkPunctuationAdjacentToBoldAndEmphasis() {
        let md = "**核心建议：**先散步十分钟，再写**「今日复盘」**和*轻柔提醒*，保留 foo_bar_baz 和 3 * 4 * 5。"
        let blocks = ChatMarkdownParser.parse(md)
        XCTAssertEqual(blocks, [
            .paragraph([
                .strong([.text("核心建议：")]),
                .text("先散步十分钟，再写"),
                .strong([.text("「今日复盘」")]),
                .text("和"),
                .emphasis([.text("轻柔提醒")]),
                .text("，保留 foo_bar_baz 和 3 * 4 * 5。"),
            ]),
        ])
    }

    func testInlineCodeStrikethroughAndNestedEmphasis() {
        let md = "试试 `let x = **not bold**`、~~旧方案~~ 和 ***非常关键*** 以及 **外层 *内层* 结尾**。"
        let blocks = ChatMarkdownParser.parse(md)
        XCTAssertEqual(blocks, [
            .paragraph([
                .text("试试 "),
                .code("let x = **not bold**"),
                .text("、"),
                .strikethrough([.text("旧方案")]),
                .text(" 和 "),
                .strong([.emphasis([.text("非常关键")])]),
                .text(" 以及 "),
                .strong([.text("外层 "), .emphasis([.text("内层")]), .text(" 结尾")]),
                .text("。"),
            ]),
        ])
    }

    func testFencedCodeBlocksClosedAndStreamingUnclosed() {
        let closed = """
        ```swift
        let answer = 42
        print(answer)
        ```
        """
        XCTAssertEqual(ChatMarkdownParser.parse(closed), [
            .codeBlock(language: "swift", code: "let answer = 42\nprint(answer)", isClosed: true),
        ])

        let streaming = """
        正在生成代码：

        ```python
        def hello():
            return "hi"
        """
        XCTAssertEqual(ChatMarkdownParser.parse(streaming), [
            .paragraph([.text("正在生成代码：")]),
            .codeBlock(language: "python", code: "def hello():\n    return \"hi\"", isClosed: false),
        ])
    }

    func testListsNestedListsAndTaskCheckboxes() {
        let md = """
        1. 第一项
          - [x] 已完成
          - [ ] 未完成
        2. 第二项
        """
        let blocks = ChatMarkdownParser.parse(md)
        XCTAssertEqual(blocks, [
            .list(ordered: true, items: [
                ChatMarkdownListItem(ordinal: 1, checked: nil, blocks: [
                    .paragraph([.text("第一项")]),
                    .list(ordered: false, items: [
                        ChatMarkdownListItem(ordinal: nil, checked: true, blocks: [.paragraph([.text("已完成")])]),
                        ChatMarkdownListItem(ordinal: nil, checked: false, blocks: [.paragraph([.text("未完成")])]),
                    ]),
                ]),
                ChatMarkdownListItem(ordinal: 2, checked: nil, blocks: [
                    .paragraph([.text("第二项")]),
                ]),
            ]),
        ])
    }

    func testBlockQuotesWithNestedMarkdown() {
        let md = """
        > 引用第一段
        >
        > - 引用中的条目
        """
        let blocks = ChatMarkdownParser.parse(md)
        XCTAssertEqual(blocks, [
            .blockQuote([
                .paragraph([.text("引用第一段")]),
                .list(ordered: false, items: [
                    ChatMarkdownListItem(blocks: [.paragraph([.text("引用中的条目")])]),
                ]),
            ]),
        ])
    }

    func testGfmTableWithAlignmentsEscapedPipeAndInlineCode() {
        let md = """
        | 名称 | 表达式 | 数值 |
        | :--- | :---: | ---: |
        | 管道 | `a | b` | 10 |
        | 转义 | a \\| b | **20** |
        """
        let blocks = ChatMarkdownParser.parse(md)
        XCTAssertEqual(blocks, [
            .table(
                headers: [[.text("名称")], [.text("表达式")], [.text("数值")]],
                alignments: [.leading, .center, .trailing],
                rows: [
                    [[.text("管道")], [.code("a | b")], [.text("10")]],
                    [[.text("转义")], [.text("a | b")], [.strong([.text("20")])]],
                ]
            ),
        ])
    }

    func testSafeLinkFilteringImageFallbackAndRawHtmlDisabled() throws {
        let safeURL = try XCTUnwrap(URL(string: "https://example.com/a(1)"))
        let autoURL = try XCTUnwrap(URL(string: "https://apple.com/ios/"))
        let md = """
        安全链接：[文档](https://example.com/a(1))，自动链接：https://apple.com/ios/，危险链接：[点击](javascript:alert(1))、[本地](file:///tmp/a)，图片：![日落](https://evil.example/a.png)，HTML：<script>alert(1)</script>
        """
        let blocks = ChatMarkdownParser.parse(md)
        XCTAssertEqual(blocks, [
            .paragraph([
                .text("安全链接："),
                .link(label: [.text("文档")], url: safeURL),
                .text("，自动链接："),
                .link(label: [.text("https://apple.com/ios/")], url: autoURL),
                .text("，危险链接：点击、本地，图片："),
                .imageFallback(alt: "日落"),
                .text("，HTML：<script>alert(1)</script>"),
            ]),
        ])
    }

    func testUnclosedStreamingInlineMarkersDegradeGracefully() {
        let md = "正在思考 **未闭合粗体 和 `未闭合代码 和 [未闭合链接](https://example.com"
        let blocks = ChatMarkdownParser.parse(md)
        XCTAssertEqual(blocks, [.paragraph([.text(md)])])
    }

    func testListContainingCodeBlockWithBlankLineAndHashComment() {
        let md = """
        - 示例：
          ```python
          # comment

          x = 1
          ```
        - 下一项
        """
        let blocks = ChatMarkdownParser.parse(md)
        XCTAssertEqual(blocks, [
            .list(ordered: false, items: [
                ChatMarkdownListItem(blocks: [
                    .paragraph([.text("示例：")]),
                    .codeBlock(language: "python", code: "# comment\n\nx = 1", isClosed: true),
                ]),
                ChatMarkdownListItem(blocks: [
                    .paragraph([.text("下一项")]),
                ]),
            ]),
        ])
    }

    func testTabIndentedNestedListDoesNotDropCharacters() {
        let md = "- 父项\n\t- 子项"
        let blocks = ChatMarkdownParser.parse(md)
        XCTAssertEqual(blocks, [
            .list(ordered: false, items: [
                ChatMarkdownListItem(blocks: [
                    .paragraph([.text("父项")]),
                    .list(ordered: false, items: [
                        ChatMarkdownListItem(blocks: [.paragraph([.text("子项")])]),
                    ]),
                ]),
            ]),
        ])
    }
}
