import Foundation

enum MarkdownPreviewInline {
    struct Parsed {
        let value: AttributedString
        let source: MarkdownPreviewInlineSource
    }

    private static let inlineSyntax = CharacterSet(charactersIn: "\\*_~`[<&")

    /// 业务作用：分别限制作者原文和空图片说明的内部扩张，保证到达原文限额的语义仍可解析。
    /// 参数说明:
    /// - preparedBytes: 实际交给系统的行内正文长度。
    /// - sourceBytes: 插入内部标记前的原文字节数。
    /// 返回：原文和内部扩张均有界时为真。
    static func canParse(preparedBytes: Int, sourceBytes: Int) -> Bool {
        // 每个四字节内部标记对应至少三个原文字节，扩张仍随原文长度有界。
        sourceBytes <= MarkdownPreviewPage.maximumSourceBytes
            && preparedBytes <= sourceBytes + sourceBytes / 3 * 4
    }

    /// 业务作用：让标题和片段引用共享稳定的 Unicode 锚点，去除可能改变属性结构的字符。
    /// 参数说明:
    /// - title: 标题文字或已解码的同文档片段。
    /// 返回：由字母、数字、组合标记和连字符构成的定位键，只含被移除字符时为空。
    static func headingSlug(_ title: String) -> String? {
        var slug = ""
        var separator = false
        for scalar in title.precomposedStringWithCanonicalMapping.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || CharacterSet.nonBaseCharacters.contains(scalar)
            {
                if separator, !slug.isEmpty {
                    slug.append("-")
                }
                slug.unicodeScalars.append(scalar)
                separator = false
            }
            else if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar == "-" {
                separator = true
            }
        }
        return slug.isEmpty ? nil : slug
    }

    /// 业务作用：在同一次解析中取得可见正文和原文位置，引用解析继续使用已登记的定义。
    /// 参数说明:
    /// - value: 已通过物理行限额并确定块类型的行内投影。
    /// - references: 本页预先验证的链接定义。
    /// 返回：系统行内语义与用于定位的实际输入，无标记或失败时返回空。
    static func parse(_ value: String, references: MarkdownPreviewReferences) -> Parsed? {
        let sourceBytes = value.utf8.count
        guard sourceBytes <= MarkdownPreviewPage.maximumSourceBytes,
            value.rangeOfCharacter(from: inlineSyntax) != nil
        else {
            return nil
        }
        let prepared = MarkdownPreviewInlineSource.prepare(value, references: references)
        let source = MarkdownPreviewInlineSource(prepared.text, marker: prepared.marker)
        // 源位置区分地址相同的独立节点，也可恢复系统返回文字中省略的语法。
        if let linked = references.parse(
            prepared.text,
            sourcePositions: true,
            sourceBytes: sourceBytes,
            source: source
        ) {
            return Parsed(
                value: linked,
                source: source.withParserPrefix(MarkdownPreviewReferences.paragraphPrefix)
            )
        }
        guard let parsed = parseText(prepared.text, sourcePositions: true, sourceBytes: sourceBytes) else {
            return nil
        }
        return Parsed(value: parsed, source: source)
    }

    /// 业务作用：使用有容量限制的系统解析器还原样式，必要时提供源码行列。
    /// 参数说明:
    /// - value: 已确定块边界的待显示行内内容。
    /// - sourcePositions: 是否需要映射行内节点的原物理行和出现边界。
    /// - sourceBytes: 内部标记插入前的原文字节数，直接解析原文时可省略。
    /// 返回：成功解析的行内语义，输入无标记、超长或解析失败时为空。
    static func parseText(
        _ value: String,
        sourcePositions: Bool = false,
        sourceBytes: Int? = nil
    ) -> AttributedString? {
        // 系统行内解析不可中途撤销，先限制单次输入，较长原文仍可作为普通文字阅读。
        let bytes = value.utf8.count
        guard canParse(preparedBytes: bytes, sourceBytes: sourceBytes ?? bytes),
            value.rangeOfCharacter(from: inlineSyntax) != nil
        else {
            return nil
        }
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .throwError,
            appliesSourcePositionAttributes: sourcePositions
        )
        return try? AttributedString(markdown: value, options: options)
    }

    /// 业务作用：将块的原始行内内容转换成被动 HTML，保留标题、单行段落和表格中的链接样式。
    /// 参数说明:
    /// - value: 原始行内文字。
    /// - context: 本页的后台截止和资源授权。
    /// 返回：完整 HTML 片段，解析超限或失败时转义并显示原文。
    static func render(_ value: String, context: inout MarkdownPreviewPage.Context) throws -> String {
        guard let parsed = parse(value, references: context.references) else {
            return MarkdownPreviewPage.escape(value)
        }
        return try render(parsed, context: &context)
    }

    /// 业务作用：将已解析内容和源位置一起提交，保留链接内的样式和换行。
    /// 参数说明:
    /// - parsed: 同次解析的语义和输入位置。
    /// - context: 本页资源与时限。
    /// 返回：经过转义的完整 HTML。
    static func render(_ parsed: Parsed, context: inout MarkdownPreviewPage.Context) throws -> String {
        try render(parsed.value, context: &context, source: parsed.source)
    }

    /// 业务作用：将已解析的行内样式转换为被动 HTML，仅同页片段可直接导航。
    /// 参数说明:
    /// - attributed: 同一次解析得出的显示文字和行内意图。
    /// - context: 本页截止、图片读取范围及资源预算。
    /// - source: 取得原始链接标签所需的源码位置。
    /// - escapedText: 单个代码跨度已经转义并添加定位节点的 HTML。
    /// 返回：经过转义的完整片段，取消或超时停止整页。
    static func render(
        _ attributed: AttributedString,
        context: inout MarkdownPreviewPage.Context,
        source: MarkdownPreviewInlineSource? = nil,
        escapedText: String? = nil
    ) throws -> String {
        var result = ""
        var nextLabel = 0
        for run in attributed.runs {
            try MarkdownPreviewPage.checkpoint(context.deadline)
            let raw = String(attributed[run.range].characters)
            let visible = source?.visible(raw) ?? raw
            let intent = run.inlinePresentationIntent ?? []
            guard let target = run.imageURL ?? run.link else {
                result += applyStyles(escapedText ?? MarkdownPreviewPage.escape(visible), intent: intent)
                continue
            }
            let image = run.imageURL != nil
            let label = source?.resource(
                at: run.markdownSourcePosition,
                target: target,
                rendered: raw,
                image: image,
                references: context.references,
                nextLabel: &nextLabel
            )?.label
            if image {
                let alt = raw == "\u{FFFC}" && run.markdownSourcePosition == nil ? "" : visible
                result += try imageMarkup(target, alt: alt, context: &context).body
            }
            else {
                let parsed = MarkdownPreviewParagraph.linkLabel(
                    visible,
                    source: label,
                    references: context.references
                )
                let rendered = try MarkdownPreviewParagraph.renderLabel(parsed, context: &context)
                result += linkMarkup(target, label: rendered.html, intent: intent) + rendered.actions
            }
        }
        return result
    }

    /// 业务作用：为一个已验证的链接保留唯一交互节点，外链地址只用于显示提示。
    /// 参数说明:
    /// - target: 系统解析出的链接目标。
    /// - label: 已转义的整段标签及源行定位。
    /// - intent: 外围行内标记赋予链接的样式。
    /// 返回：同页片段锚点或外部地址提示。
    static func linkMarkup(_ target: URL, label: String, intent: InlinePresentationIntent) -> String {
        let label = applyStyles(label, intent: intent)
        if target.absoluteString.hasPrefix("#"),
            let fragment = target.fragment?.removingPercentEncoding,
            let id = headingSlug(fragment)
        {
            return "<a href=\"#\(id)\">\(label)</a>"
        }
        // 空定位键和外部地址没有导航资格，方便通过提示查看原地址。
        return
            "<span class=\"reference\" title=\"\(MarkdownPreviewPage.escape(target.absoluteString))\">\(label)</span>"
    }

    /// 业务作用：把可信文本的行内样式转换为被动的语义标签。
    /// 参数说明:
    /// - markup: 已转义的文字或应用生成的定位内容。
    /// - intent: 系统解析的代码、强调、粗体和删除样式。
    /// 返回：添加样式的可显示 HTML。
    private static func applyStyles(_ markup: String, intent: InlinePresentationIntent) -> String {
        var text = markup
        if intent.contains(.code) {
            text = "<code>" + text + "</code>"
        }
        if intent.contains(.emphasized) {
            text = "<em>" + text + "</em>"
        }
        if intent.contains(.stronglyEmphasized) {
            text = "<strong>" + text + "</strong>"
        }
        if intent.contains(.strikethrough) {
            text = "<del>" + text + "</del>"
        }
        return text
    }

    /// 业务作用：嵌入已验证位图，或提供可读原因以及逐张加载的用户入口。
    /// 参数说明:
    /// - target: Markdown 图片地址。
    /// - alt: 作者提供的替代文字。
    /// - linked: 图片位于链接内时，显式加载动作放在外部并与占位关联。
    /// - context: 本页的目录授权、时限和图片预算。
    /// 返回：图片或占位及必要的独立远程操作，只有当前阅读区可请求远程图片。
    static func imageMarkup(
        _ target: URL,
        alt: String,
        linked: Bool = false,
        context: inout MarkdownPreviewPage.Context
    ) throws -> (body: String, action: String) {
        let alternative = MarkdownPreviewPage.escape(alt)
        let label = alt.isEmpty ? "图片" : alternative
        if let image = MarkdownPreviewImage.local(
            target,
            root: context.root,
            deadline: context.deadline,
            budget: &context.imageBudget
        ) {
            return (
                "<img src=\"\(image.source)\" alt=\"\(alternative)\" width=\"\(image.width)\" height=\"\(image.height)\">",
                ""
            )
        }
        try MarkdownPreviewPage.checkpoint(context.deadline)
        let address = MarkdownPreviewPage.escape(target.absoluteString)
        if MarkdownPreviewImage.isRemote(target) {
            if context.allowsRemoteImages, context.remoteImageCount < 128 {
                context.remoteImageCount += 1
                let slot = context.remoteImageCount
                let destination = linked ? " data-image-slot=\"\(slot)\"" : ""
                let button =
                    "<button type=\"button\" data-image=\"\(address)\" data-alt=\"\(alternative)\" title=\"\(address)\"\(destination)>\(label) · 加载远程图片</button>"
                // 加载动作须独立接收可信点击，避免链接导航与远程请求共用一个交互节点。
                return linked
                    ? ("<span data-image-placeholder=\"\(slot)\">\(label)</span>", button) : (button, "")
            }
            return ("<span class=\"reference\" title=\"\(address)\">\(label) · 远程图片未加载</span>", "")
        }
        let reason = context.root == nil ? "源文件尚无位置" : "图片不可用"
        return ("<span class=\"reference\" title=\"\(address)\">\(label) · \(reason)</span>", "")
    }
}
