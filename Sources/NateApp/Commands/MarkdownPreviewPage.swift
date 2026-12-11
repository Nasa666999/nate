import Foundation
import NateCore

enum MarkdownPreviewPage {
    struct Context {
        let root: URL?
        let allowsRemoteImages: Bool
        let deadline: ContinuousClock.Instant
        let references: MarkdownPreviewReferences
        let authorHeadingLines: [String: Int]
        var imageBudget = 8_388_608
        var remoteImageCount = 0
        var headingIDs: Set<String> = []
        var headingSuffixes: [String: Int] = [:]
    }

    static let maximumSourceBytes = 4_194_304
    static let maximumLines = 50_000
    static let maximumLineBytes = 65_536
    static let capacityMessage = "Markdown 预览最多读取 4 MiB 正文及五万个物理行。"
    private static let maximumBodyBytes = 16_777_216

    /// 业务作用：把已固定的 Markdown 行转为受限的被动页面，保留代码原文，禁止部分预览冒充完整内容。
    /// 参数说明:
    /// - source: 由用户打开预览时选择的完整正文快照。
    /// - location: 源文件的实际 URL，未命名正文不能解析本地资源。
    /// 返回：完整的离线 HTML；取消、行数、字节、输出或计算超限时抛错。
    static func render(
        _ source: PieceTree,
        location: URL? = nil
    ) throws -> String {
        document(body: try renderBody(source, location: location, allowsRemoteImages: false))
    }

    /// 业务作用：生成可在当前阅读区原地替换的被动正文，每个可定位块携带自身源行。
    /// 参数说明:
    /// - source: 当前已提交的完整正文快照。
    /// - location: 源文件 URL，指定相对资源的读取范围。
    /// - allowsRemoteImages: 是否提供逐张图片的联网入口。
    /// 返回：限额内的完整 HTML 正文，失败或取消时不交付部分页面。
    static func renderBody(
        _ source: PieceTree,
        location: URL?,
        allowsRemoteImages: Bool
    ) throws -> String {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        guard source.byteCount <= maximumSourceBytes, source.lineCount <= maximumLines else {
            throw NateError.message(capacityMessage)
        }
        try Task.checkCancellation()
        let lines: [MarkdownPreviewBlocks.SourceLine] = TextTransforms.lines(source.text()).enumerated().map {
            (line: $0.offset, text: $0.element.body)
        }
        var references = MarkdownPreviewReferences()
        var blocks: [MarkdownPreviewBlocks.Block] = []
        var row = 0
        try MarkdownPreviewBlocks.scan(
            lines,
            row: &row,
            scope: [],
            first: nil,
            references: &references,
            blocks: &blocks,
            deadline: deadline
        )
        // 先从实际标题预留作者锚点，正文顺序和自动生成的后缀都不能抢占这些位置。
        var authorHeadingLines: [String: Int] = [:]
        for case .heading(let headingLines, _) in blocks {
            try checkpoint(deadline)
            if let first = headingLines.first,
                let anchor = MarkdownPreviewOutline.headingAnchor(in: first.text),
                authorHeadingLines[anchor.fragment] == nil
            {
                authorHeadingLines[anchor.fragment] = first.line
            }
        }
        var context = Context(
            root: location?.deletingLastPathComponent(),
            allowsRemoteImages: allowsRemoteImages,
            deadline: deadline,
            references: references,
            authorHeadingLines: authorHeadingLines,
            headingIDs: Set(authorHeadingLines.keys)
        )
        var body = ""
        var bodyBytes = 0
        for block in blocks {
            try checkpoint(deadline)
            let html: String
            switch block {
            case .markup(let markup):
                html = markup
            case .literal(let line):
                html = literalLine(line.text, line: line.line) + "\n"
            case .unparsedLine(let line):
                html = "<p>" + literalLine(line.text, line: line.line) + "</p>\n"
            case .paragraph(let paragraph):
                html = try MarkdownPreviewParagraph.render(paragraph, context: &context)
            case .heading(let lines, let level):
                html = try heading(lines, level: level, context: &context)
            case .outline(let fragments):
                let entries = fragments.map { "<span data-target=\"\(escape($0))\"></span>" }.joined()
                html = "<template class=\"markdown-outline-targets\">\(entries)</template>"
            case .tableRow(let cells, let columns, let tag, let line):
                html = try MarkdownPreviewTable.renderRow(
                    cells,
                    columns: columns,
                    tag: tag,
                    line: line,
                    context: &context
                )
            }
            try append(html, to: &body, bytes: &bodyBytes)
        }
        return body
    }

    /// 业务作用：将代码、原始 HTML 或超限原文保留为可定位的字面文字。
    /// 参数说明:
    /// - text: 原始 HTML 的物理行正文。
    /// - line: 零基源码行。
    /// 返回：转义过且带定位属性的字面行。
    private static func literalLine(_ text: String, line: Int) -> String {
        "<span data-line=\"\(line)\">" + escape(text) + "</span>"
    }

    /// 业务作用：限制单次页面准备时间，过期工作不给阅读区交付部分正文。
    /// 参数说明:
    /// - deadline: 本次页面的统一时限。
    /// 返回：仍可继续时正常返回，取消或超时抛错。
    static func checkpoint(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard .now < deadline else {
            throw NateError.message("Markdown 预览超过五秒，未显示部分正文。")
        }
    }

    /// 业务作用：汇集完整页面并限制生成体积，防止转义或图片膨胀耗尽视图内存。
    /// 参数说明:
    /// - block: 转义后即将加入的块。
    /// - body: 本轮尚未发布的正文。
    /// - bytes: 已累积的 UTF-8 字节数。
    /// 返回：更新页面和字节数，容量不足时整页失败。
    static func append(_ block: String, to body: inout String, bytes: inout Int) throws {
        let count = block.utf8.count
        guard count <= maximumBodyBytes - bytes else {
            throw NateError.message("Markdown 预览的页面正文超过 16 MiB，未显示部分正文。")
        }
        body += block
        bytes += count
    }

    /// 业务作用：为 ATX 与下划线标题生成可见文字锚点，并保留各正文行的源位置。
    /// 参数说明:
    /// - lines: 已去除块标记的标题正文及其原始行号。
    /// - level: 由 Markdown 标记声明的标题层级。
    /// - context: 本页的锚点和行内解析预算。
    /// 返回：可逐行定位的标题块，首个作者声明保留原锚点，其余冲突使用可用后缀。
    private static func heading(
        _ lines: [MarkdownPreviewBlocks.SourceLine],
        level: Int,
        context: inout Context
    ) throws -> String {
        guard let first = lines.first else {
            return ""
        }
        let anchor = MarkdownPreviewOutline.headingAnchor(in: first.text)
        var content = lines
        if let anchor {
            content[0].text = anchor.title
        }
        let title = content.map(\.text).joined(separator: "\n")
        // 解析结果同时决定可见标题与锚点，链接目的地和行内标记不参与定位。
        let attributed = MarkdownPreviewInline.parse(title, references: context.references)
        let visible = attributed.map { $0.source.visible(String($0.value.characters)) } ?? title
        let base = anchor?.fragment ?? MarkdownPreviewInline.headingSlug(visible) ?? "section"
        var id = base
        let ownsReservedID = anchor != nil && context.authorHeadingLines[base] == first.line
        if !ownsReservedID && !context.headingIDs.insert(id).inserted {
            var number = context.headingSuffixes[base, default: 1]
            repeat {
                try checkpoint(context.deadline)
                id = "\(base)-\(number)"
                number += 1
            } while !context.headingIDs.insert(id).inserted
            context.headingSuffixes[base] = number
        }
        let html: String
        if lines.count > 1 {
            html = try MarkdownPreviewParagraph.renderLines(content, parsed: attributed, context: &context)
        }
        else if let attributed {
            html = try MarkdownPreviewInline.render(attributed, context: &context)
        }
        else {
            html = escape(title)
        }
        return "<h\(level) id=\"\(id)\" data-line=\"\(first.line)\">\(html)</h\(level)>\n"
    }

    /// 业务作用：将来源文字保留在 HTML 文字位置，链接、标签及脚本外观不能成为活动页面内容。
    /// 参数说明:
    /// - text: 需要显示的原文或失败原因。
    /// 返回：经 HTML 转义的完整文字。
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// 业务作用：为生成内容施加离线策略，只开放排版样式和已嵌入的被动位图。
    /// 参数说明:
    /// - body: 应用已经转义和验证的 HTML 正文。
    /// 返回：WebKit 可直接读取的独立离线页面。
    static func document(body: String) -> String {
        """
        <!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <style>
        :root{color-scheme:light dark;--text:#243247;--paper:#fff;--code:#edf2f7;--muted:#56667a;--line:#dae2ec}
        @media(prefers-color-scheme:dark){:root{--text:#e2e8f0;--paper:#202226;--code:#303640;--muted:#b1bdcc;--line:#414b57}}
        body{font:16px -apple-system;padding:32px;line-height:1.6;color:var(--text);background:var(--paper)}
        pre{background:var(--code);padding:16px;overflow:auto}
        p,li,blockquote,h1,h2,h3,h4,h5,h6{white-space:pre-wrap;overflow-wrap:anywhere}
        code{background:var(--code)}
        blockquote{border-left:3px solid #3689df;padding-left:16px;color:var(--muted)}
        h1,h2{border-bottom:1px solid var(--line)}
        a,button{color:inherit}
        table{border-collapse:collapse}
        td,th{border:1px solid var(--line);padding:.3em .6em;overflow-wrap:anywhere}
        th{background:var(--code)}
        .align-left{text-align:left}.align-center{text-align:center}.align-right{text-align:right}
        img{max-width:100%;height:auto}
        .reference{text-decoration:underline dotted;text-underline-offset:.18em}
        @media(max-width:240px){body{margin-inline:0;padding-inline:4vw}blockquote,ul,ol{margin-inline:0;padding-inline-start:8vw}pre{padding-inline:4vw}}
        \(MarkdownOutlineReading.style)
        </style>
        <main>\(body)</main>
        <details class="markdown-outline" hidden>
          <summary>本文目录</summary>
          <nav aria-label="本文目录"></nav>
        </details>
        """
    }
}
