import Foundation

enum MarkdownPreviewParagraph {
    struct LinkLabel {
        fileprivate let lines: [String]
        fileprivate let parts: [ParagraphPart]

        var rowCount: Int {
            lines.count
        }
    }

    fileprivate enum ParagraphPart {
        case line(Int, AttributedString?, Bool)
        case code(Int, AttributedString, [String])
        case link(Int, URL, InlinePresentationIntent, LinkLabel, Int)
        case image(Int, URL, [String], Int)
    }

    /// 业务作用：按物理行渲染段落，跨行资源语法的全部源行仍可定位。
    /// 参数说明:
    /// - paragraph: 同一段落的物理行及其列表布局。
    /// - context: 整页共享的行内渲染限制。
    /// 返回：完整段落，超出时限或体积失败。
    static func render(
        _ paragraph: MarkdownPreviewBlocks.Paragraph,
        context: inout MarkdownPreviewPage.Context
    ) throws -> String {
        let lines = paragraph.lines
        let parsed =
            lines.count > 1
            ? MarkdownPreviewInline.parse(
                lines.map(\.text).joined(separator: "\n"),
                references: context.references
            )
            : nil
        let html = try renderLines(lines, parsed: parsed, context: &context)
        return paragraph.tight ? html : "<p>" + html + "</p>\n"
    }

    /// 业务作用：还原链接内的行内语义，同时用已解析的外层节点核对标签可见文字。
    /// 参数说明:
    /// - visible: 系统给出的外层链接可见文字。
    /// - source: 经括号边界校验的标签源码，缺失时按系统文字显示。
    /// - references: 整页的引用定义，供链接中的图片使用。
    /// 返回：可直接渲染的标签及其所占物理行，不建立嵌套链接。
    static func linkLabel(
        _ visible: String,
        source: String?,
        references: MarkdownPreviewReferences
    ) -> LinkLabel {
        let original = visible.components(separatedBy: "\n")
        let lines = source?.components(separatedBy: "\n") ?? original
        if let source {
            let parsed =
                MarkdownPreviewInline.parse(source, references: references)
                ?? MarkdownPreviewInline.Parsed(
                    value: AttributedString(source),
                    source: MarkdownPreviewInlineSource(source)
                )
            if parsed.source.visible(String(parsed.value.characters)).filter({ !$0.isWhitespace })
                == visible.filter({ !$0.isWhitespace }),
                let parts = layout(parsed, lineCount: lines.count, references: references, allowsLinks: false)
            {
                return LinkLabel(lines: lines, parts: parts)
            }
        }
        let visibleRows =
            original.count == lines.count
            ? original : [visible] + Array(repeating: "", count: lines.count - 1)
        return LinkLabel(
            lines: lines,
            parts: visibleRows.enumerated().map { .line($0.offset, AttributedString($0.element), true) }
        )
    }

    /// 业务作用：呈现一个链接的完整标签，把远程图片的显式加载动作放在链接之外。
    /// 参数说明:
    /// - label: 已分派源码行的标签。
    /// - sourceLines: 标签在原文中的物理行，调用方已提供单行定位时可为空。
    /// - context: 整页的资源权限、图片预算和准备时限。
    /// 返回：可放入单个链接的 HTML 和独立的图片加载动作。
    static func renderLabel(
        _ label: LinkLabel,
        sourceLines: ArraySlice<MarkdownPreviewBlocks.SourceLine>? = nil,
        context: inout MarkdownPreviewPage.Context
    ) throws -> (html: String, actions: String) {
        let numbers = sourceLines?.map(\.line)
        let lines = label.lines.enumerated().map { (numbers?[$0.offset] ?? $0.offset, $0.element) }
        return try renderParts(
            label.parts,
            lines: lines,
            mapLines: numbers != nil && lines.count > 1,
            linked: true,
            context: &context
        )
    }

    /// 业务作用：统一正文和链接标签的行位、硬换行、行内代码及获准图片的输出。
    /// 参数说明:
    /// - parts: 已按原物理行切分的显示片段。
    /// - lines: 对应的源行与原文字。
    /// - mapLines: 是否生成参与编辑器同步的定位节点。
    /// - linked: 当前片段是否会放入链接内，远程加载动作必须作为独立节点输出。
    /// - context: 整页的资源权限、预算和准备时限。
    /// 返回：完整 HTML 片段；链接中的远程操作另行附加，超时或超量时抛错。
    private static func renderParts(
        _ parts: [ParagraphPart],
        lines: [MarkdownPreviewBlocks.SourceLine],
        mapLines: Bool,
        linked: Bool,
        context: inout MarkdownPreviewPage.Context
    ) throws -> (html: String, actions: String) {
        var html = ""
        var bytes = 0
        var actions = ""
        var lastMappedLine: Int?
        for part in parts {
            try MarkdownPreviewPage.checkpoint(context.deadline)
            let markup: String
            switch part {
            case .line(let index, let slice, let endsLine):
                let element = lines[index]
                let hasNextLine = endsLine && index < lines.count - 1
                let spaces = hasNextLine ? element.text.reversed().prefix { $0 == " " }.count : 0
                let slashes =
                    hasNextLine && spaces == 0 ? element.text.reversed().prefix { $0 == "\\" }.count : 0
                let removed = spaces >= 2 ? spaces : slashes % 2
                let separator = hasNextLine ? (removed > 0 ? "<br>" : "\n") : ""
                let contents: String
                if var parsed = slice {
                    if spaces >= 2 {
                        // 空格参与语法判定，展示时才去掉换行标记占用的尾部空格。
                        let trailing = parsed.characters.reversed().prefix { $0 == " " }.count
                        let start = parsed.characters.index(parsed.endIndex, offsetBy: -trailing)
                        parsed.removeSubrange(start..<parsed.endIndex)
                    }
                    contents = try MarkdownPreviewInline.render(parsed, context: &context)
                }
                else {
                    contents = try MarkdownPreviewInline.render(
                        String(element.text.dropLast(removed)),
                        context: &context
                    )
                }
                let content =
                    mapLines && !(contents.isEmpty && lastMappedLine == index)
                    ? lineSpan(contents, line: element.line) : contents
                markup = content + separator
            case .code(let index, let parsed, let pieces):
                // 代码内的换行按空格显示，各列出的源行仍属于同一个代码跨度。
                let mapped = pieces.enumerated().map {
                    let escaped = MarkdownPreviewPage.escape($0.element)
                    return mapLines ? lineSpan(escaped, line: lines[index + $0.offset].line) : escaped
                }.joined()
                markup = try MarkdownPreviewInline.render(parsed, context: &context, escapedText: mapped)
                lastMappedLine = index + pieces.count - 1
            case .link(let index, let target, let intent, let label, let hidden):
                let afterLabel = index + label.rowCount
                let rendered = try renderLabel(
                    label,
                    sourceLines: lines[index..<afterLabel],
                    context: &context
                )
                let link =
                    MarkdownPreviewInline.linkMarkup(target, label: rendered.html, intent: intent)
                    + rendered.actions
                var mapped = label.rowCount == 1 ? lineSpan(link, line: lines[index].line) : link
                // 地址和引用后缀占用源码行。对应节点只供同步定位，交互仍由原链接承载。
                for row in afterLabel..<(afterLabel + hidden) {
                    mapped += lineSpan("", line: lines[row].line)
                }
                markup = mapped
                lastMappedLine = afterLabel + hidden - 1
            case .image(let index, let target, let pieces, let hidden):
                let alt = pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }.joined(separator: " ")
                // 每张图片只经过一次鉴权和预算检查，额外物理行只提供定位。
                let image = try MarkdownPreviewInline.imageMarkup(
                    target,
                    alt: alt,
                    linked: linked,
                    context: &context
                )
                actions += image.action
                let end = index + pieces.count + hidden
                markup =
                    mapLines
                    ? (index..<end).map { lineSpan($0 == index ? image.body : "", line: lines[$0].line) }
                        .joined()
                    : image.body
                lastMappedLine = end - 1
            }
            try MarkdownPreviewPage.append(markup, to: &html, bytes: &bytes)
        }
        return (html, actions)
    }

    /// 业务作用：将段落或多行标题的行内语义映射到原始物理行，跨行链接和图片各自只呈现一次。
    /// 参数说明:
    /// - lines: 保留源行号和显式换行标记的正文。
    /// - parsed: 整段的系统解析结果，缺少整段语义时逐行呈现。
    /// - context: 整页的引用定义、资源权限与渲染预算。
    /// 返回：含源行定位的行内 HTML，取消或超限时抛错。
    static func renderLines(
        _ lines: [MarkdownPreviewBlocks.SourceLine],
        parsed: MarkdownPreviewInline.Parsed?,
        context: inout MarkdownPreviewPage.Context
    ) throws -> String {
        let parts =
            parsed.flatMap {
                layout($0, lineCount: lines.count, references: context.references, allowsLinks: true)
            } ?? lines.indices.map { .line($0, nil, true) }
        return try renderParts(parts, lines: lines, mapLines: true, linked: false, context: &context).html
    }

    /// 业务作用：在完整语义上分派物理行，包含地址的不可见行和代码跨度归一成空格的换行。
    /// 参数说明:
    /// - parsed: 系统解析的语义和已校验的源码范围。
    /// - lineCount: 必须覆盖的源物理行数。
    /// - references: 本页可核对的引用后缀和图片定义。
    /// - allowsLinks: 链接标签中的内容只能沿用外层链接资格。
    /// 返回：覆盖范围一致时交付片段，定位证据不足时为空。
    private static func layout(
        _ parsed: MarkdownPreviewInline.Parsed,
        lineCount: Int,
        references: MarkdownPreviewReferences,
        allowsLinks: Bool
    ) -> [ParagraphPart]? {
        var result: [ParagraphPart] = []
        var index = 0
        var nextLabel = 0
        var pending = AttributedString()
        for run in parsed.value.runs {
            var value = AttributedString(parsed.value[run.range])
            let raw = String(value.characters)
            let visible = parsed.source.visible(raw)
            let mapped: (part: ParagraphPart, rows: Int)?
            if let target = run.imageURL {
                let source = parsed.source.resource(
                    at: run.markdownSourcePosition,
                    target: target,
                    rendered: raw,
                    image: true,
                    references: references,
                    nextLabel: &nextLabel
                )
                let alt = raw == "\u{FFFC}" && run.markdownSourcePosition == nil ? "" : visible
                let pieces = labelPieces(alt, source: source?.label) ?? [alt]
                let hidden = source?.hiddenRows ?? 0
                mapped = (.image(index, target, pieces, hidden), pieces.count + hidden)
            }
            else if allowsLinks, let target = run.link {
                let source = parsed.source.resource(
                    at: run.markdownSourcePosition,
                    target: target,
                    rendered: raw,
                    image: false,
                    references: references,
                    nextLabel: &nextLabel
                )
                let label = linkLabel(visible, source: source?.label, references: references)
                let hidden = source?.hiddenRows ?? 0
                mapped = (
                    .link(index, target, run.inlinePresentationIntent ?? [], label, hidden),
                    label.rowCount + hidden
                )
            }
            else if run.inlinePresentationIntent?.contains(.code) == true,
                let raw = run.markdownSourcePosition.flatMap({ parsed.source.text(at: $0) }),
                let pieces = codePieces(visible, source: raw)
            {
                value.link = nil
                mapped = (.code(index, value, pieces), pieces.count)
            }
            else {
                mapped = nil
            }
            if let mapped {
                if !pending.characters.isEmpty {
                    result.append(.line(index, pending, false))
                    pending = AttributedString()
                }
                result.append(mapped.part)
                index += mapped.rows - 1
                continue
            }
            // 标签重新解析时产生的链接属性不能给外层锚点添加第二个交互目标。
            value.link = nil
            if raw != visible {
                let intent = value.inlinePresentationIntent
                value = AttributedString(visible)
                value.inlinePresentationIntent = intent
            }
            var start = value.startIndex
            for cursor in value.characters.indices where value.characters[cursor] == "\n" {
                pending.append(AttributedString(value[start..<cursor]))
                result.append(.line(index, pending, true))
                index += 1
                pending = AttributedString()
                start = value.characters.index(after: cursor)
            }
            pending.append(AttributedString(value[start...]))
        }
        guard index == lineCount - 1 else {
            return nil
        }
        result.append(.line(index, pending, true))
        return result
    }

    /// 业务作用：恢复图片替代文字的物理行边界，保留系统已解析的资源地址。
    /// 参数说明:
    /// - visible: 系统解析结果中的可见文字。
    /// - source: 此元素的标签源码，位置不可用时为空。
    /// 返回：跨行的可见内容和源行数，单行元素由普通行内渲染处理。
    private static func labelPieces(_ visible: String, source: String?) -> [String]? {
        let pieces = visible.components(separatedBy: "\n")
        guard let source, source.contains("\n") else {
            return pieces.count > 1 ? pieces : nil
        }
        let sourceCount = source.utf8.lazy.filter { $0 == 10 }.count + 1
        if pieces.count == sourceCount {
            return pieces
        }
        // 引用式图片由系统完整解析，标签中的换行可能被移除。仅在显示文字吻合时采用重建的分界。
        let reparsed = MarkdownPreviewInline.parseText(source).map { String($0.characters) } ?? source
        let restored = reparsed.components(separatedBy: "\n")
        if restored.count == sourceCount, restored.joined() == pieces.joined() {
            return restored
        }
        return [visible] + Array(repeating: "", count: sourceCount - 1)
    }

    /// 业务作用：恢复代码跨度归一化换行的源码位置，同时保持代码实际显示的空格。
    /// 参数说明:
    /// - visible: 已解析的单个代码跨度文字。
    /// - source: 与该跨度对应的源码文字。
    /// 返回：逐物理行的代码文字，无法与显示文字核对时为空。
    private static func codePieces(_ visible: String, source: String) -> [String]? {
        guard source.contains("\n") else {
            return nil
        }
        var pieces = source.components(separatedBy: "\n")
        for index in pieces.indices.dropLast() {
            pieces[index].append(" ")
        }
        let normalized = pieces.joined()
        if normalized != visible {
            guard normalized.first == " ", normalized.last == " ",
                normalized.dropFirst().dropLast() == visible
            else {
                return nil
            }
            pieces[0].removeFirst()
            if pieces[pieces.count - 1].isEmpty {
                pieces[pieces.count - 2].removeLast()
            }
            else {
                pieces[pieces.count - 1].removeLast()
            }
        }
        return pieces
    }

    /// 业务作用：把可信的行内标记关联到原物理行，供阅读区和源码视口同步。
    /// 参数说明:
    /// - markup: 已经转义或由应用生成的行内片段。
    /// - line: 原始零基源码行。
    /// 返回：具备定位属性的行内容器。
    private static func lineSpan(_ markup: String, line: Int) -> String {
        "<span data-line=\"\(line)\">\(markup)</span>"
    }
}
