import Foundation

enum MarkdownPreviewLiteralBlock {
    case until(String)
    case untilBlank

    private static let closingTags: Set<String> = ["pre", "script", "style", "textarea"]
    private static let blockTags: Set<String> = [
        "address", "article", "aside", "base", "basefont", "blockquote", "body", "caption", "center",
        "col", "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt", "fieldset", "figcaption",
        "figure", "footer", "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head",
        "header", "hr", "html", "iframe", "legend", "li", "link", "main", "menu", "menuitem", "nav",
        "noframes", "ol", "optgroup", "option", "p", "param", "search", "section", "summary", "table",
        "tbody", "td", "tfoot", "th", "thead", "title", "tr", "track", "ul",
    ]
    private static let standaloneTag = try? NSRegularExpression(
        pattern:
            #"\A(?:</[A-Za-z][A-Za-z0-9-]*[ \t]*>|<[A-Za-z][A-Za-z0-9-]*(?:[ \t]+[A-Za-z_:][A-Za-z0-9_.:-]*(?:[ \t]*=[ \t]*(?:[^ \t"'=<>\x60]+|"[^"]*"|'[^']*'))?)*[ \t]*/?>)[ \t]*\z"#
    )

    /// 业务作用：识别应作为字面原文呈现的 HTML 块，并固定终止条件。
    /// 参数说明:
    /// - line: 扣除块容器前缀后的物理行。
    /// - inParagraph: 当前是否正在积累普通段落，通用独立标签不能打断段落。
    /// 返回：合法开始行的结束规则，无匹配时按 Markdown 正常解析。
    static func opening(_ line: String, inParagraph: Bool) -> Self? {
        let indentation = line.utf8.prefix(4).prefix { $0 == 32 }.count
        let content = line.dropFirst(indentation)
        guard indentation <= 3, content.first == "<" else {
            return nil
        }
        if content.hasPrefix("<!--") {
            return .until("-->")
        }
        if content.hasPrefix("<?") {
            return .until("?>")
        }
        if content.hasPrefix("<![CDATA[") {
            return .until("]]>")
        }
        if content.hasPrefix("<!"), content.dropFirst(2).utf8.first.map(Self.isASCIILetter) == true {
            return .until(">")
        }
        let afterBracket = content.dropFirst()
        let closing = afterBracket.first == "/"
        let nameAndTail = closing ? afterBracket.dropFirst() : afterBracket
        let name = nameAndTail.utf8.prefix {
            Self.isASCIILetter($0) || (48...57).contains($0) || $0 == 45
        }
        guard let first = name.first, Self.isASCIILetter(first) else {
            return nil
        }
        let tail = nameAndTail.utf8.dropFirst(name.count)
        let tag = String(decoding: name, as: UTF8.self).lowercased()
        let boundary = tail.first.map { $0 == 32 || $0 == 9 || $0 == 62 } ?? true
        if !closing, boundary, closingTags.contains(tag) {
            return .until("</\(tag)>")
        }
        if (boundary || tail.starts(with: [47, 62])), blockTags.contains(tag) {
            return .untilBlank
        }
        // 只有独立且完整的普通标签可以开块，行内 HTML 仍由段落按字面呈现。
        guard !inParagraph, content.utf8.count <= 65_536 else {
            return nil
        }
        let tagLine = String(content)
        return standaloneTag?.firstMatch(in: tagLine, range: NSRange(tagLine.startIndex..., in: tagLine))
            == nil ? nil : .untilBlank
    }

    /// 业务作用：区分空行结束的 HTML 块，使后一段重新取得 Markdown 解析资格。
    /// 参数说明:
    /// - blank: 当前行是否只含物理空白。
    /// 返回：当前行在字面块之前终止该块时为真。
    func endsBefore(blank: Bool) -> Bool {
        if case .untilBlank = self {
            return blank
        }
        return false
    }

    /// 业务作用：核对显式结束标记，并保持标记所在物理行的字面内容。
    /// 参数说明:
    /// - line: 已纳入 HTML 字面块的源行。
    /// 返回：该行包含当前块的终止标记时为真。
    func endsAfter(_ line: String) -> Bool {
        guard case .until(let marker) = self else {
            return false
        }
        return line.range(of: marker, options: .caseInsensitive) != nil
    }

    /// 业务作用：HTML 块的标签名使用协议指定的 ASCII 字母边界。
    /// 参数说明:
    /// - byte: 待验证的原字节。
    /// 返回：属于 ASCII 大小写字母时为真。
    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }
}
