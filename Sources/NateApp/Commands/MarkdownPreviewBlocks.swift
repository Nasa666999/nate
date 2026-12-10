import Foundation

enum MarkdownPreviewBlocks {
    typealias SourceLine = (line: Int, text: String)

    struct Paragraph {
        var lines: [SourceLine] = []
        var tight = false
    }

    private struct CodeFence {
        let delimiter: UInt8
        let length: Int
        let indentation: Int
        let containerIndentation: Int
    }

    enum Block {
        case markup(String)
        case literal(SourceLine)
        case unparsedLine(SourceLine)
        case paragraph(Paragraph)
        case heading([SourceLine], level: Int)
        case outline([String])
        case tableRow([String], [MarkdownPreviewTable.Alignment], String, Int)
    }

    private struct OpenList {
        let marker: UInt8
        let element: String
        let indentation: Int
        let contentIndentation: Int
    }

    private typealias ListItem = (marker: UInt8, ordinal: Int?, padding: Int, content: String)

    private enum TextBlock {
        case heading(level: Int, title: Substring)
        case rule
    }

    /// 业务作用：在同一次块解析中确定引用作用域和字面边界，确保链接定义只来自实际 Markdown 内容。
    /// 参数说明:
    /// - lines: 保留原始物理行号的全文。
    /// - row: 下一条尚未消费的物理行偏移。
    /// - scope: 从外到内每层引用所处列表的内容缩进。
    /// - first: 已移除当前容器起始标记的首行。
    /// - references: 整页共享的有效链接定义。
    /// - blocks: 按原文顺序积累的语义块。
    /// - deadline: 整页的共同截止。
    /// 返回：消费当前容器中的行，游标停在第一个外部块或文末，取消或超时时抛错。
    static func scan(
        _ lines: [SourceLine],
        row: inout Int,
        scope: [Int],
        first: (line: Int, text: String, column: Int)?,
        references: inout MarkdownPreviewReferences,
        blocks: inout [Block],
        deadline: ContinuousClock.Instant
    ) throws {
        var fence: CodeFence?
        var literal: (rule: MarkdownPreviewLiteralBlock, indentation: Int)?
        var lists: [OpenList] = []
        var table: (columns: [MarkdownPreviewTable.Alignment], indentation: Int)?
        var paragraph = Paragraph()
        var pending = first
        while pending != nil || row < lines.count {
            try MarkdownPreviewPage.checkpoint(deadline)
            let sourceLine: Int
            let value: String
            let column: Int
            let overLimit: SourceLine?
            if let first = pending {
                (sourceLine, value, column) = first
                pending = nil
                overLimit = nil
            }
            else {
                let original = lines[row]
                sourceLine = original.line
                overLimit = original.text.utf8.count > MarkdownPreviewPage.maximumLineBytes ? original : nil
                let scoped = scopedLine(original.text, scope: scope)
                value = scoped.text
                column = scoped.column
                if !scoped.complete {
                    // 省略引用标记只延续已经打开的段落。代码、HTML、表格和新块都须有实际容器标记。
                    guard !paragraph.lines.isEmpty, continuesQuoteParagraph(value, column: column) else {
                        break
                    }
                    if let overLimit {
                        appendOverLimitLine(overLimit, paragraph: &paragraph, blocks: &blocks)
                    }
                    else {
                        paragraph.lines.append((sourceLine, value))
                    }
                    row += 1
                    continue
                }
                row += 1
            }

            let prefix = MarkdownPreviewIndentation(value.utf8[...], column: column)
            let indentation = prefix.columns
            let blank = prefix.body.isEmpty
            if let open = fence {
                if blank || indentation >= open.containerIndentation {
                    // 只有容器内、类型与长度相符的成行围栏才能关闭代码。
                    if overLimit == nil, indentation <= open.containerIndentation + 3,
                        let (candidate, suffix) = fencePrefix(prefix.body, indentation: indentation),
                        candidate.delimiter == open.delimiter, candidate.length >= open.length,
                        suffix.allSatisfy({ $0 == 32 || $0 == 9 })
                    {
                        fence = nil
                        blocks.append(.markup("</code></pre>\n"))
                    }
                    else {
                        blocks.append(.literal(overLimit ?? (sourceLine, prefix.removing(open.indentation))))
                    }
                    continue
                }
                // 先结束原列表项的代码，再用外层语义重新判断本行，避免后续项目进入代码。
                fence = nil
                blocks.append(.markup("</code></pre>\n"))
            }
            if let open = literal {
                if (blank || indentation >= open.indentation), !open.rule.endsBefore(blank: blank) {
                    let text = prefix.removing(open.indentation)
                    blocks.append(.literal(overLimit ?? (sourceLine, text)))
                    if open.rule.endsAfter(text) {
                        literal = nil
                        blocks.append(.markup("</pre>\n"))
                    }
                    continue
                }
                literal = nil
                blocks.append(.markup("</pre>\n"))
            }
            if let overLimit {
                // 原物理行已经超限，不能再作为表行、定义或容器标记，也不能参与相邻正文的行内配对。
                if table != nil {
                    blocks.append(.markup("</tbody></table>\n"))
                    table = nil
                }
                while let list = lists.last, indentation < list.contentIndentation {
                    flush(&paragraph, into: &blocks)
                    blocks.append(.markup(closeList(&lists)))
                }
                appendOverLimitLine(overLimit, paragraph: &paragraph, blocks: &blocks)
                continue
            }

            var containerIndentation =
                lists.last(where: { indentation >= $0.contentIndentation })?.contentIndentation ?? 0
            var text = containerIndentation == 0 ? value : prefix.removing(containerIndentation)
            var contentColumn = column + containerIndentation
            var recognized = recognizeTextBlock(text)
            let item =
                recognized == nil && indentation - containerIndentation <= 3
                ? listItem(prefix.body, column: column + indentation) : nil
            let inSameContainer = lists.isEmpty || containerIndentation == lists.last?.contentIndentation
            let setext =
                inSameContainer
                    && paragraph.lines.first.map({
                        $0.text.utf8.prefix(4).prefix { $0 == 32 }.count <= 3
                    }) == true ? setextLevel(text, column: contentColumn) : nil
            if let open = table {
                // 退回外层或开始新块时，当前行失去作为表体短行的资格。
                if indentation >= open.indentation,
                    item == nil, recognized == nil,
                    openingFence(text, column: contentColumn, containerIndentation: 0) == nil,
                    quoteText(text, column: contentColumn) == nil,
                    MarkdownPreviewLiteralBlock.opening(text, inParagraph: false) == nil,
                    let cells = MarkdownPreviewTable.cells(text, acceptsSingleCell: true)
                {
                    blocks.append(.tableRow(cells, open.columns, "td", sourceLine))
                    continue
                }
                blocks.append(.markup("</tbody></table>\n"))
                table = nil
            }
            let opensItem: Bool
            if let item, setext == nil,
                !inSameContainer || paragraph.lines.isEmpty || interruptsParagraph(item)
            {
                flush(&paragraph, into: &blocks)
                var next: (item: ListItem, indentation: Int)? = (item, indentation)
                while let candidate = next {
                    let (markup, content, hasTaskMarker) = listBlock(
                        candidate.item,
                        indentation: candidate.indentation,
                        line: sourceLine,
                        lists: &lists
                    )
                    blocks.append(.markup(markup))
                    containerIndentation = candidate.indentation + candidate.item.padding
                    contentColumn = column + containerIndentation
                    text = content
                    recognized = recognizeTextBlock(text)
                    let nestedPrefix = MarkdownPreviewIndentation(text.utf8[...], column: contentColumn)
                    // 同行首块可以继续开启子列表，达到容器层数上限后保留余下标记文字。
                    if !hasTaskMarker, lists.count < 16, recognized == nil, nestedPrefix.columns <= 3,
                        let nested = listItem(nestedPrefix.body, column: contentColumn + nestedPrefix.columns)
                    {
                        next = (nested, containerIndentation + nestedPrefix.columns)
                    }
                    else {
                        next = nil
                    }
                }
                opensItem = true
            }
            else {
                if !blank, !inSameContainer {
                    flush(&paragraph, into: &blocks)
                    while let list = lists.last, indentation < list.contentIndentation {
                        blocks.append(.markup(closeList(&lists)))
                    }
                }
                opensItem = false
            }

            if let open = openingFence(
                text,
                column: contentColumn,
                containerIndentation: containerIndentation
            ) {
                flush(&paragraph, into: &blocks)
                fence = open
                blocks.append(.markup("<pre data-line=\"\(sourceLine)\"><code>"))
            }
            else if scope.count < 16, let quote = quoteText(text, column: contentColumn) {
                flush(&paragraph, into: &blocks)
                blocks.append(.markup("<blockquote>"))
                try scan(
                    lines,
                    row: &row,
                    scope: scope + [containerIndentation],
                    first: (sourceLine, quote.text, quote.column),
                    references: &references,
                    blocks: &blocks,
                    deadline: deadline
                )
                blocks.append(.markup("</blockquote>\n"))
            }
            else if scope.isEmpty, containerIndentation == 0, row > 0,
                let declaration = try MarkdownPreviewOutline.declaration(
                    in: lines,
                    startingAt: row - 1,
                    deadline: deadline
                )
            {
                flush(&paragraph, into: &blocks)
                // 目录与样式提示只作为应用识别的声明，不把作者的标签及属性交给网页执行。
                blocks.append(.outline(declaration.fragments))
                row = declaration.nextRow
            }
            else if let opening = MarkdownPreviewLiteralBlock.opening(
                text,
                inParagraph: !paragraph.lines.isEmpty
            ) {
                flush(&paragraph, into: &blocks)
                // 原始 HTML 的全部内容都经统一转义，块内语法不能生成可导航对象。
                blocks.append(.markup("<pre class=\"raw-html\">"))
                blocks.append(.literal((sourceLine, text)))
                if opening.endsAfter(text) {
                    blocks.append(.markup("</pre>\n"))
                }
                else {
                    literal = (opening, containerIndentation)
                }
            }
            else if text.utf8.allSatisfy({ $0 == 32 || $0 == 9 }) {
                flush(&paragraph, into: &blocks)
                if lists.isEmpty {
                    blocks.append(.markup("<br>"))
                }
            }
            else if let level = setext {
                blocks.append(.heading(paragraph.lines, level: level))
                paragraph = Paragraph()
            }
            else if case .heading(let level, let title) = recognized {
                flush(&paragraph, into: &blocks)
                let trimmed = title.trimmingCharacters(in: .whitespaces)
                let withoutClosing = trimmed.dropLast(trimmed.reversed().prefix { $0 == "#" }.count)
                let content =
                    withoutClosing.isEmpty || withoutClosing.last?.isWhitespace == true
                    ? withoutClosing.trimmingCharacters(in: .whitespaces) : trimmed
                blocks.append(.heading([(sourceLine, content)], level: level))
            }
            else if case .rule = recognized {
                flush(&paragraph, into: &blocks)
                blocks.append(.markup("<hr data-line=\"\(sourceLine)\">\n"))
            }
            else {
                let content = MarkdownPreviewIndentation(text.utf8[...], column: contentColumn)
                if paragraph.lines.isEmpty, content.columns <= 3, content.body.first == 91 {
                    // 定义可跨行，探看过程中只有同一容器的物理行有资格进入候选。
                    let used = references.readDefinition(String(decoding: content.body, as: UTF8.self)) {
                        offset in
                        guard
                            let next = continuationLine(
                                at: row + offset,
                                in: lines,
                                scope: scope,
                                indentation: containerIndentation
                            ), continuesQuoteParagraph(next.text, column: next.column)
                        else {
                            return nil
                        }
                        return next.text
                    }
                    if used > 0 {
                        row += used - 1
                        continue
                    }
                }
                if content.columns <= 3,
                    let next = continuationLine(
                        at: row,
                        in: lines,
                        scope: scope,
                        indentation: containerIndentation
                    ),
                    MarkdownPreviewIndentation(next.text.utf8[...], column: next.column).columns <= 3,
                    let cells = MarkdownPreviewTable.cells(text),
                    let delimiter = MarkdownPreviewTable.cells(next.text),
                    delimiter.count == cells.count
                {
                    let alignment = delimiter.compactMap(MarkdownPreviewTable.alignment)
                    if alignment.count == cells.count {
                        flush(&paragraph, into: &blocks)
                        blocks.append(.markup("<table><thead>"))
                        blocks.append(.tableRow(cells, alignment, "th", sourceLine))
                        blocks.append(.markup("</thead><tbody>"))
                        table = (alignment, containerIndentation)
                        row += 1
                        continue
                    }
                }
                paragraph.lines.append((sourceLine, text))
                paragraph.tight = paragraph.tight || opensItem
            }
        }
        flush(&paragraph, into: &blocks)
        if fence != nil {
            blocks.append(.markup("</code></pre>"))
        }
        if literal != nil {
            blocks.append(.markup("</pre>"))
        }
        if table != nil {
            blocks.append(.markup("</tbody></table>"))
        }
        while !lists.isEmpty {
            blocks.append(.markup(closeList(&lists)))
        }
    }

    /// 业务作用：取出当前物理行在引用容器里的内容，供块判定和下一行检查共用。
    /// 参数说明:
    /// - value: 原始物理行正文。
    /// - scope: 从外到内的引用及各自列表缩进。
    /// 返回：已去掉可验证的容器前缀，以及标记完整性和内容起始列。
    private static func scopedLine(_ value: String, scope: [Int]) -> (
        text: String, complete: Bool, column: Int
    ) {
        var content = value
        var column = 0
        for indentation in scope {
            let prefix = MarkdownPreviewIndentation(content.utf8[...], column: column)
            guard prefix.columns >= indentation,
                let quote = quoteText(prefix.removing(indentation), column: column + indentation)
            else {
                return (content, false, column)
            }
            content = quote.text
            column = quote.column
        }
        return (content, true, column)
    }

    /// 业务作用：探看同一列表项和引用容器内的下一个物理行，定义和表格共用容器边界。
    /// 参数说明:
    /// - row: 待读的物理行偏移。
    /// - lines: 保留源行号的全文。
    /// - scope: 外层引用及各自的列表缩进。
    /// - indentation: 当前块所在列表项的内容缩进列数。
    /// 返回：可用于续行的内容和开始列，离开容器或全文时为空。
    private static func continuationLine(
        at row: Int,
        in lines: [SourceLine],
        scope: [Int],
        indentation: Int
    ) -> (text: String, column: Int)? {
        guard row < lines.count, lines[row].text.utf8.count <= MarkdownPreviewPage.maximumLineBytes else {
            return nil
        }
        let next = scopedLine(lines[row].text, scope: scope)
        let prefix = MarkdownPreviewIndentation(next.text.utf8[...], column: next.column)
        guard next.complete, prefix.columns >= indentation else {
            return nil
        }
        return (indentation == 0 ? next.text : prefix.removing(indentation), next.column + indentation)
    }

    /// 业务作用：只把能延续段落的无标记文字纳入引用，外部的新块保留自身容器。
    /// 参数说明:
    /// - text: 已移除实际存在的外层引用标记后的物理行。
    /// - column: 内容开头在物理行中的列。
    /// 返回：当前行可作为普通段落续行时为真。
    private static func continuesQuoteParagraph(_ text: String, column: Int) -> Bool {
        let prefix = MarkdownPreviewIndentation(text.utf8[...], column: column)
        return !prefix.body.isEmpty
            && recognizeTextBlock(text) == nil && quoteText(text, column: column) == nil
            && openingFence(text, column: column, containerIndentation: 0) == nil
            && (prefix.columns > 3
                || listItem(prefix.body, column: column + prefix.columns).map(interruptsParagraph) != true)
            && MarkdownPreviewLiteralBlock.opening(text, inParagraph: true) == nil
    }

    /// 业务作用：记录当前段落的完整物理行，避免后续块的行内标记参与本段解析。
    /// 参数说明:
    /// - paragraph: 当前容器中积累的段落。
    /// - blocks: 整页按源码顺序积累的块。
    /// 返回：提交非空段落并重置待积累状态。
    private static func flush(_ paragraph: inout Paragraph, into blocks: inout [Block]) {
        if !paragraph.lines.isEmpty {
            blocks.append(.paragraph(paragraph))
            paragraph = Paragraph()
        }
    }

    /// 业务作用：单独保留完整超限物理行，前后的合规行各自保有跨行资源匹配。
    /// 参数说明:
    /// - line: 带有作者原始容器前缀及源位置的超限行。
    /// - paragraph: 超限行之前尚未发布的段落。
    /// - blocks: 整页按源码顺序积累的块。
    /// 返回：先发布前段，再保存原文行，下一段从新范围开始解析。
    private static func appendOverLimitLine(
        _ line: SourceLine,
        paragraph: inout Paragraph,
        blocks: inout [Block]
    ) {
        flush(&paragraph, into: &blocks)
        blocks.append(.unparsedLine(line))
    }

    /// 业务作用：按内外层次封闭当前列表，确保子列表始终属于实际父项。
    /// 参数说明:
    /// - lists: 当前打开的列表容器及项。
    /// 返回：关闭最内层列表和项目的标签。
    private static func closeList(_ lists: inout [OpenList]) -> String {
        "</li></" + lists.removeLast().element + ">\n"
    }

    /// 业务作用：按缩进建立嵌套列表，并把任务完成状态映射为不可编辑的复选框。
    /// 参数说明:
    /// - item: 当前标记、起始编号、内容缩进与原始项文字。
    /// - indentation: 该标记相对当前容器的列数。
    /// - line: 该项的零基源码行。
    /// - lists: 已打开的列表及项目。
    /// 返回：打开当前项的标签、项正文及是否已识别为任务段落。
    private static func listBlock(
        _ item: ListItem,
        indentation: Int,
        line: Int,
        lists: inout [OpenList]
    ) -> (markup: String, content: String, hasTaskMarker: Bool) {
        var block = ""
        while let current = lists.last, indentation < current.indentation {
            block += closeList(&lists)
        }
        let nested = lists.last.map { indentation >= $0.contentIndentation && lists.count < 16 } ?? false
        let opensList = nested || lists.last?.marker != item.marker
        if !nested, !lists.isEmpty {
            block += opensList ? closeList(&lists) : "</li>\n"
        }
        let element = item.ordinal == nil ? "ul" : "ol"
        let current = OpenList(
            marker: item.marker,
            element: element,
            indentation: indentation,
            contentIndentation: indentation + item.padding
        )
        if opensList {
            lists.append(current)
            let start = item.ordinal.map { " start=\"\($0)\"" } ?? ""
            block += "<\(element)\(start)>"
        }
        else {
            // 相邻编号的标记宽度可以变化，每一项的块归属以本行的内容位置为准。
            lists[lists.count - 1] = current
        }
        var content = item.content
        var task = ""
        let startsTask = content.hasPrefix("[ ]") || content.hasPrefix("[x]") || content.hasPrefix("[X]")
        if startsTask, content.dropFirst(3).first?.isWhitespace != false {
            let checked = content.hasPrefix("[ ]") ? "" : " checked"
            task = "<input type=\"checkbox\" disabled\(checked)> "
            content = String(content.dropFirst(3).drop(while: \.isWhitespace))
        }
        return (block + "<li data-line=\"\(line)\">" + task, content, !task.isEmpty)
    }

    /// 业务作用：识别代码围栏的原始 ASCII 字节，保留标记种类、长度与外层缩进供闭合时核对。
    /// 参数说明:
    /// - candidate: 已按当前块的缩进移除前导空格的物理行字节。
    /// - indentation: 实际去除的缩进列数。
    /// - containerIndentation: 围栏所属列表项的内容缩进。
    /// 返回：由至少三个同类型标记组成的合法前缀及其余原字节，否则返回空。
    private static func fencePrefix(
        _ candidate: String.UTF8View.SubSequence,
        indentation: Int,
        containerIndentation: Int = 0
    ) -> (CodeFence, String.UTF8View.SubSequence)? {
        guard let marker = candidate.first, marker == 96 || marker == 126 else {
            return nil
        }
        let length = candidate.prefix(while: { $0 == marker }).count
        guard length >= 3 else {
            return nil
        }
        return (
            CodeFence(
                delimiter: marker,
                length: length,
                indentation: indentation,
                containerIndentation: containerIndentation
            ),
            candidate.dropFirst(length)
        )
    }

    /// 业务作用：限定围栏的起始缩进和说明文字，记录代码必须结束的容器边界。
    /// 参数说明:
    /// - text: 已去除所属列表标记或续行缩进的内容。
    /// - column: 内容开头在物理行中的列。
    /// - containerIndentation: 同一列表项后续物理行必须保留的缩进。
    /// 返回：合法围栏的标记和容器位置，否则为空。
    private static func openingFence(_ text: String, column: Int, containerIndentation: Int) -> CodeFence? {
        let prefix = MarkdownPreviewIndentation(text.utf8[...], column: column)
        guard prefix.columns <= 3,
            let (fence, suffix) = fencePrefix(
                prefix.body,
                indentation: containerIndentation + prefix.columns,
                containerIndentation: containerIndentation
            ),
            fence.delimiter == 126 || !suffix.contains(96)
        else {
            return nil
        }
        return fence
    }

    /// 业务作用：从物理行读取列表标记和内容缩进，有序列表首项保留源编号。
    /// 参数说明:
    /// - item: 已去除前导空格的物理行字节。
    /// - column: 列表标记所在的物理列。
    /// 返回：标记、可选起始数字、内容位置与项文字；不合法时为空。
    private static func listItem(_ item: String.UTF8View.SubSequence, column: Int) -> ListItem? {
        let digits = item.prefix(10).prefix(while: { (48...57).contains($0) })
        guard digits.count <= 9, let marker = item.dropFirst(digits.count).first else {
            return nil
        }
        let ordinal: Int?
        if digits.isEmpty {
            guard marker == 42 || marker == 43 || marker == 45 else {
                return nil
            }
            ordinal = nil
        }
        else {
            guard marker == 46 || marker == 41 else {
                return nil
            }
            ordinal = Int(String(decoding: digits, as: UTF8.self))
        }
        let width = digits.count + 1
        let remainder = item.dropFirst(width)
        if let first = remainder.first, first != 32 && first != 9 {
            return nil
        }
        let prefix = MarkdownPreviewIndentation(remainder, column: column + width)
        let padding = width + max(1, prefix.columns)
        return (marker, ordinal, padding, String(decoding: prefix.body, as: UTF8.self))
    }

    /// 业务作用：保护正在阅读的段落，只有非空项目且从首号开始的有序标记才可中断段落。
    /// 参数说明:
    /// - item: 已识别的列表标记、编号与内容。
    /// 返回：项目可中断已有段落时为真，无序项目只要求内容非空。
    private static func interruptsParagraph(_ item: ListItem) -> Bool {
        !item.content.isEmpty && (item.ordinal == nil || item.ordinal == 1)
    }

    /// 业务作用：共用标题和分隔线的判定，使表格边界与后续正文渲染一致。
    /// 参数说明:
    /// - value: 不含物理行尾的原始正文行。
    /// 返回：标题或分隔线，普通文字返回空。
    private static func recognizeTextBlock(_ value: String) -> TextBlock? {
        let content = value.drop(while: { $0 == " " })
        let hashes = content.prefix(7).prefix { $0 == "#" }.count
        let suffix = content.dropFirst(hashes)
        if (1...6).contains(hashes), suffix.first?.isWhitespace != false {
            return .heading(level: hashes, title: suffix)
        }
        if let marker = content.first, marker == "-" || marker == "*" || marker == "_",
            content.allSatisfy({ $0 == marker || $0 == " " || $0 == "\t" }),
            content.lazy.filter({ $0 == marker }).prefix(3).count == 3
        {
            return .rule
        }
        return nil
    }

    /// 业务作用：仅移除当前层的引用标记，让内部标题、列表和围栏继续按块解析。
    /// 参数说明:
    /// - value: 已移除外层容器标记的物理行。
    /// - column: 内容开头在物理行中的列。
    /// 返回：引用内容和开始列，普通行返回空。
    private static func quoteText(_ value: String, column: Int) -> (text: String, column: Int)? {
        let prefix = MarkdownPreviewIndentation(value.utf8[...], column: column)
        guard prefix.columns <= 3, prefix.body.first == 62 else {
            return nil
        }
        let start = column + prefix.columns + 1
        let tail = MarkdownPreviewIndentation(prefix.body.dropFirst(), column: start)
        let removed = min(1, tail.columns)
        return (tail.removing(removed), start + removed)
    }

    /// 业务作用：仅在已有段落时将成行的下划线解释为标题层级。
    /// 参数说明:
    /// - line: 紧随候选标题文字的原始物理行。
    /// - column: 内容开头在物理行中的列。
    /// 返回：全为等号时为一级，全为连字符时为二级，其它形式不作下划线标题。
    private static func setextLevel(_ line: String, column: Int) -> Int? {
        let prefix = MarkdownPreviewIndentation(line.utf8[...], column: column)
        guard prefix.columns <= 3 else {
            return nil
        }
        guard let marker = prefix.body.first, marker == 61 || marker == 45 else {
            return nil
        }
        return prefix.body.drop(while: { $0 == marker }).allSatisfy { $0 == 32 || $0 == 9 }
            ? (marker == 61 ? 1 : 2) : nil
    }
}
