import Foundation

enum MarkdownPreviewOutline {
    struct Declaration {
        let fragments: [String]
        let nextRow: Int
    }

    private static let opening = "<nav class=\"doc-toc\" aria-label=\"本文目录\">"
    private static let styleReferences: Set<String> = [
        "<link rel=\"stylesheet\" href=\"assets/reading.css\">",
        "<link rel=\"stylesheet\" href=\"reading.css\">",
    ]

    /// 业务作用：识别手工编排的文档目录，把固定格式中的本页片段当作数据读取。
    /// 参数说明:
    /// - lines: 保留原始物理行号的正文。
    /// - start: 当前顶层行的偏移。
    /// - deadline: 整次预览准备的共同截止。
    /// 返回：完整目录声明及其后的物理行；格式不完整时交回原有字面 HTML 处理。
    static func declaration(
        in lines: [MarkdownPreviewBlocks.SourceLine],
        startingAt start: Int,
        deadline: ContinuousClock.Instant
    ) throws -> Declaration? {
        let first = lines[start].text
        guard first.first == "<" else {
            return nil
        }
        let startOfList = styleReferences.contains(first) ? start + 1 : start
        guard startOfList + 3 < lines.count, lines[startOfList].text == opening,
            lines[startOfList + 1].text == "<strong>本文目录</strong>",
            lines[startOfList + 2].text == "<ul>"
        else {
            return nil
        }
        var row = startOfList + 3
        var fragments: [String] = []
        let prefix = "<li><a href=\"#"
        let suffix = "</a></li>"
        while row < lines.count, lines[row].text != "</ul>" {
            try MarkdownPreviewPage.checkpoint(deadline)
            let text = lines[row].text.trimmingCharacters(in: .whitespaces)
            guard text.utf8.count <= MarkdownPreviewPage.maximumLineBytes, text.hasPrefix(prefix),
                text.hasSuffix(suffix),
                let end = text.dropFirst(prefix.count).firstIndex(of: "\""),
                text[end...].hasPrefix("\">"),
                let fragment = localFragment(text[text.index(text.startIndex, offsetBy: prefix.count)..<end])
            else {
                return nil
            }
            fragments.append(fragment)
            row += 1
        }
        guard !fragments.isEmpty, row + 1 < lines.count, lines[row + 1].text == "</nav>" else {
            return nil
        }
        return Declaration(fragments: fragments, nextRow: row + 2)
    }

    /// 业务作用：兼容标题开头的空锚点声明，显示章节正文并保留其稳定跳转目标。
    /// 参数说明:
    /// - text: 首条标题源码去除 Markdown 标记后的内容。
    /// 返回：经过验证的本页片段和标题文字；普通标题仍交给原有行内解析。
    static func headingAnchor(in text: String) -> (fragment: String, title: String)? {
        let prefix = "<a id=\""
        let suffix = "\" class=\"doc-section-anchor\"></a>"
        let body = text.dropFirst(prefix.count)
        guard text.hasPrefix(prefix), let marker = body.range(of: suffix),
            let fragment = localFragment(body[..<marker.lowerBound])
        else {
            return nil
        }
        let title = text[marker.upperBound...].trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : (fragment, title)
    }

    /// 业务作用：目录仅引用与页面标题相同规则的本地片段。
    /// 参数说明:
    /// - value: 从固定声明中提取的原片段。
    /// 返回：有效的 Unicode 片段；空值或带其他属性的文本无法进入目录。
    private static func localFragment(_ value: Substring) -> String? {
        let text = String(value)
        guard let fragment = MarkdownPreviewInline.headingSlug(text), fragment == text else {
            return nil
        }
        return fragment
    }
}
