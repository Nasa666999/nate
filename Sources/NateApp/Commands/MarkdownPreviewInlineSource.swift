import Foundation

struct MarkdownPreviewInlineSource {
    struct Prepared {
        let text: String
        let marker: String?
    }

    private struct Label {
        let opening: Int
        let closing: Int
        let isImage: Bool
        let directEnd: Int?
    }

    private let bytes: [UInt8]
    private let lineStarts: [Int]
    private let marker: String?
    private var labels: [Label] = []
    private var firstLinePrefixBytes = 0

    private static let inlineHTML = try? NSRegularExpression(
        pattern:
            #"</[A-Za-z][A-Za-z0-9-]*[ \t\n]*>|<[A-Za-z][A-Za-z0-9-]*(?:[ \t\n]+[A-Za-z_:][A-Za-z0-9_.:-]*(?:[ \t\n]*=[ \t\n]*(?:[^ \t\n"'=<>\x60]+|"[^"]*"|'[^']*'))?)*[ \t\n]*/?>|<!--[\s\S]*?-->|<\?[\s\S]*?\?>|<!\[CDATA\[[\s\S]*?\]\]>|<![A-Za-z][^>]*>"#
    )

    /// 业务作用：记录系统解析所用的字节和各标签边界，供源码坐标和物理行核对。
    /// 参数说明:
    /// - value: 交给行内渲染的段落，允许含空图片标记。
    /// - marker: 为空图片说明临时插入的内部字符。
    /// 返回：受限段落的源码索引。
    init(_ value: String, marker: String? = nil) {
        let bytes = Array(value.utf8)
        self.bytes = bytes
        self.marker = marker
        lineStarts = [0] + bytes.indices.compactMap { bytes[$0] == 10 ? $0 + 1 : nil }
        if bytes.contains(91) {
            labels = scanLabels(value)
        }
    }

    /// 业务作用：记录系统引用解析的首行前缀，继续复用同一份正文索引。
    /// 参数说明:
    /// - prefix: 引用解析时临时插入首行的普通段落前缀。
    /// 返回：用相同正文核对系统源位置的索引。
    func withParserPrefix(_ prefix: String) -> Self {
        var source = self
        source.firstLinePrefixBytes = prefix.utf8.count
        return source
    }

    /// 业务作用：给空说明图片提供系统可识别的文本节点，链接中的空图片保有外层导航。
    /// 参数说明:
    /// - value: 尚未交给系统解析的源段落。
    /// - references: 已接纳的引用定义，供辨认空说明引用图片。
    /// 返回：只在实际图片标签中补入内部字符，物理换行和其他语法原样交付。
    static func prepare(_ value: String, references: MarkdownPreviewReferences) -> Prepared {
        guard value.contains("![]") else {
            return Prepared(text: value, marker: nil)
        }
        let source = Self(value)
        let emptyLabels = source.labels.filter {
            $0.isImage && $0.closing == $0.opening + 1
                && ($0.directEnd != nil
                    || source.namedReference(after: $0, references: references)?.target != nil)
        }
        guard !emptyLabels.isEmpty else {
            return Prepared(text: value, marker: nil)
        }
        // 选择原文未使用的私用字符。解析完成后，展示文字和资源替代文字都会去掉该字符。
        let used = Set(value.unicodeScalars)
        guard
            let scalar = (0xF0000...0xFFFFD).lazy.compactMap(UnicodeScalar.init).first(where: {
                !used.contains($0)
                    && value.range(
                        of: "&#(?:0*\($0.value)|[xX]0*\(String($0.value, radix: 16)));",
                        options: [.regularExpression, .caseInsensitive]
                    ) == nil
            })
        else {
            return Prepared(text: value, marker: nil)
        }
        var prepared: [UInt8] = []
        var offset = 0
        let marker = String(scalar)
        for label in emptyLabels {
            prepared.append(contentsOf: source.bytes[offset..<label.closing])
            prepared.append(contentsOf: marker.utf8)
            offset = label.closing
        }
        prepared.append(contentsOf: source.bytes[offset...])
        return Prepared(text: String(decoding: prepared, as: UTF8.self), marker: marker)
    }

    /// 业务作用：从展示文字或供再次解析的标签中移除空图片内部字符。
    /// 参数说明:
    /// - value: 来自本轮解析输入或结果的文字。
    /// 返回：保留原用户文字的清理结果。
    func visible(_ value: String) -> String {
        guard let marker else {
            return value
        }
        return value.replacingOccurrences(of: marker, with: "")
    }

    /// 业务作用：按系统行列取回源码，供跨行代码恢复归一化前的分界。
    /// 参数说明:
    /// - position: 系统返回的行内源码位置。
    /// 返回：核对范围后的原文，越界时为空。
    func text(at position: AttributedString.MarkdownSourcePosition) -> String? {
        range(at: position).map { String(decoding: bytes[$0], as: UTF8.self) }
    }

    /// 业务作用：按物理顺序为系统已经识别的资源核对完整标签与后缀，容忍行列压缩及代码内起点。
    /// 参数说明:
    /// - position: 系统返回的标签位置，可能缺失或偏离实际左括号。
    /// - target: 系统解析出的链接或图片地址。
    /// - rendered: 系统解析出的标签文字。
    /// - image: 当前资源是图片时为真。
    /// - references: 本文已验证的引用定义。
    /// - nextLabel: 此次解析中第一个尚未消费的候选标签。
    /// 返回：同一资源的标签原文和不可见后缀行数，并推进到该资源之后。
    func resource(
        at position: AttributedString.MarkdownSourcePosition?,
        target: URL,
        rendered: String,
        image: Bool,
        references: MarkdownPreviewReferences,
        nextLabel: inout Int
    ) -> (label: String, hiddenRows: Int)? {
        if !image, let span = position.flatMap(range(at:)), span.lowerBound > 0,
            bytes[span.lowerBound - 1] == 60
        {
            return nil
        }
        let expected = rendered.filter { !$0.isWhitespace }
        for index in nextLabel..<labels.count {
            let label = labels[index]
            guard label.isImage == image,
                let end = resourceEnd(label, target: target, references: references)
            else {
                continue
            }
            let beginning = image ? label.opening - 1 : label.opening
            let candidate = String(decoding: bytes[beginning..<end], as: UTF8.self)
            let sourceBytes = marker == nil ? end - beginning : visible(candidate).utf8.count
            let parsed =
                references.parse(candidate, sourceBytes: sourceBytes)
                ?? MarkdownPreviewInline.parseText(candidate, sourceBytes: sourceBytes)
            // 只有隔离解析仍产生同一目标、种类及可见文字才消费候选，避免匹配同地址的其他节点。
            guard let parsed, parsed.runs.count == 1, let run = parsed.runs.first,
                (image ? run.imageURL : run.link) == target,
                String(parsed.characters).filter({ !$0.isWhitespace }) == expected
            else {
                continue
            }
            nextLabel = index + 1
            while nextLabel < labels.count, labels[nextLabel].opening < end {
                nextLabel += 1
            }
            return (
                visible(String(decoding: bytes[(label.opening + 1)..<label.closing], as: UTF8.self)),
                bytes[(label.closing + 1)..<end].lazy.filter { $0 == 10 }.count
            )
        }
        return nil
    }

    /// 业务作用：确定已识别资源可以消费的直接地址、命名引用或简写定义边界。
    /// 参数说明:
    /// - label: 同一段落内的候选标签。
    /// - target: 系统已经识别的地址。
    /// - references: 文档中的引用定义。
    /// 返回：资源结束之后的字节偏移，候选没有可核对目标时为空。
    private func resourceEnd(_ label: Label, target: URL, references: MarkdownPreviewReferences) -> Int? {
        if let end = label.directEnd {
            return end
        }
        if let reference = namedReference(after: label, references: references) {
            // 语法完整的引用后缀占据本次候选边界，目标缺失时也不能将前面的标签作为简写复用。
            return reference.target == target ? reference.end : nil
        }
        let name = String(decoding: bytes[(label.opening + 1)..<label.closing], as: UTF8.self)
        return references.target(for: name) == target ? label.closing + 1 : nil
    }

    /// 业务作用：判断紧随标签的引用语法，让未定义的完整后缀也能占据真实边界。
    /// 参数说明:
    /// - label: 引用正文的标签。
    /// - references: 文档接纳的引用定义。
    /// 返回：语法合法后缀的结束位置和可选目标，没有合法后缀时为空。
    private func namedReference(after label: Label, references: MarkdownPreviewReferences) -> (
        target: URL?, end: Int
    )? {
        referenceSuffix(after: label).map { (references.target(for: $0.name), $0.end) }
    }

    /// 业务作用：收集正文可能采用的引用名，系统解析器仍负责决定候选是否构成有效链接或图片。
    /// 参数说明: 无。
    /// 返回：跳过代码跨度、字面 HTML、转义和直接地址的引用候选，沿原文次序返回。
    func referenceNames() -> [String] {
        var names: [String] = []
        for label in labels where label.directEnd == nil {
            if let suffix = referenceSuffix(after: label) {
                names.append(suffix.name)
            }
            else if label.closing - label.opening <= 999 * 4 + 1,
                let name = MarkdownPreviewReferences.suffixLabel(
                    String(decoding: bytes[label.opening...label.closing], as: UTF8.self)
                ), !name.isEmpty
            {
                names.append(String(name))
            }
        }
        return names
    }

    /// 业务作用：识别命名与折叠引用后缀，允许采集候选时尚未查找定义。
    /// 参数说明:
    /// - label: 引用的显示标签。
    /// 返回：合法后缀指向的定义名和结束偏移，无合法后缀时为空。
    private func referenceSuffix(after label: Label) -> (name: String, end: Int)? {
        let start = label.closing + 1
        guard start < bytes.count, bytes[start] == 91,
            let end = delimiterEnd(
                from: start + 1,
                marker: 93,
                permitsNewline: true,
                maximumBytes: 999 * 4 + 1
            )
        else {
            return nil
        }
        let suffix = String(decoding: bytes[start..<end], as: UTF8.self)
        guard let explicit = MarkdownPreviewReferences.suffixLabel(suffix) else {
            return nil
        }
        let name =
            explicit.isEmpty
            ? String(decoding: bytes[(label.opening + 1)..<label.closing], as: UTF8.self) : String(explicit)
        return (name, end)
    }

    /// 业务作用：按语法优先级建立标签括号配对，字面代码、转义和 HTML 的括号不参与匹配。
    /// 参数说明:
    /// - value: 与当前源码索引相同的完整段落文字。
    /// 返回：按开括号的物理顺序排列的闭合标签。
    private func scanLabels(_ value: String) -> [Label] {
        let code = codeEnds()
        let html = Self.htmlEnds(in: value)
        var stack: [(opening: Int, image: Bool)] = []
        var result: [Label] = []
        var cursor = 0
        while cursor < bytes.count {
            let byte = bytes[cursor]
            if byte == 92, cursor + 1 < bytes.count, [33, 60, 91, 92, 93, 96].contains(bytes[cursor + 1]) {
                cursor += 2
                continue
            }
            if let end = code[cursor] ?? html[cursor] {
                cursor = end
                continue
            }
            if byte == 33, cursor + 1 < bytes.count, bytes[cursor + 1] == 91 {
                stack.append((cursor + 1, true))
                cursor += 2
                continue
            }
            if byte == 91 {
                stack.append((cursor, false))
            }
            else if byte == 93, let start = stack.popLast() {
                let suffix = cursor + 1
                let end =
                    suffix < bytes.count && bytes[suffix] == 40 ? verifiedDestinationEnd(after: suffix) : nil
                result.append(
                    Label(opening: start.opening, closing: cursor, isImage: start.image, directEnd: end)
                )
                if let end {
                    cursor = end
                    continue
                }
            }
            cursor += 1
        }
        return result.sorted { $0.opening < $1.opening }
    }

    /// 业务作用：按反引号长度登记代码闭合位置，转义后剩余的反引号也可以开启跨度。
    /// 参数说明: 无。
    /// 返回：起始字节到同长度闭合标记之后的索引。
    private func codeEnds() -> [Int: Int] {
        var ends: [Int: Int] = [:]
        var nextByLength: [Int: Int] = [:]
        var cursor = bytes.count
        while cursor > 0 {
            cursor -= 1
            if bytes[cursor] == 96 {
                let end = cursor + 1
                while cursor > 0, bytes[cursor - 1] == 96 {
                    cursor -= 1
                }
                let length = end - cursor
                if length > 1 {
                    ends[cursor + 1] = nextByLength[length - 1]
                }
                ends[cursor] = nextByLength.updateValue(end, forKey: length)
            }
        }
        return ends
    }

    /// 业务作用：标记字面 HTML 的原文范围，属性值中的方括号不能闭合 Markdown 标签。
    /// 参数说明:
    /// - value: 当前段落文字。
    /// 返回：HTML 显示原文在 UTF-8 中的起止位置。
    private static func htmlEnds(in value: String) -> [Int: Int] {
        guard value.contains("<"), let inlineHTML else {
            return [:]
        }
        var ends: [Int: Int] = [:]
        let utf8 = value.utf8
        for match in inlineHTML.matches(in: value, range: NSRange(value.startIndex..., in: value)) {
            if let range = Range(match.range, in: value) {
                ends[utf8.distance(from: utf8.startIndex, to: range.lowerBound)] =
                    utf8.distance(from: utf8.startIndex, to: range.upperBound)
            }
        }
        return ends
    }

    /// 业务作用：校验系统行列是否可映射到本段实际源字节，防止误取其它段落的内容。
    /// 参数说明:
    /// - position: 系统返回的行内元素位置，行列从 1 开始。
    /// 返回：闭合源范围换算后的半开字节范围，非法位置返回空。
    private func range(at position: AttributedString.MarkdownSourcePosition) -> Range<Int>? {
        guard lineStarts.indices.contains(position.startLine - 1),
            lineStarts.indices.contains(position.endLine - 1),
            position.startColumn > 0, position.endColumn > 0
        else {
            return nil
        }
        let lower =
            lineStarts[position.startLine - 1] + position.startColumn - 1
            - (position.startLine == 1 ? firstLinePrefixBytes : 0)
        let upper =
            lineStarts[position.endLine - 1] + position.endColumn
            - (position.endLine == 1 ? firstLinePrefixBytes : 0)
        return lower >= 0 && lower < upper && upper <= bytes.count ? lower..<upper : nil
    }

    /// 业务作用：用系统解析结果确认直接后缀可以消费，保留无效后缀前的简写引用及其后续原文。
    /// 参数说明:
    /// - opening: 候选后缀左圆括号在源码中的偏移。
    /// 返回：系统消费完整后缀时的结束偏移，候选无效时为空。
    private func verifiedDestinationEnd(after opening: Int) -> Int? {
        guard let end = destinationEnd(after: opening) else {
            return nil
        }
        let suffix = String(decoding: bytes[opening..<end], as: UTF8.self)
        // 使用固定标签隔离后缀语法；空地址也会消费完整后缀，但系统不会产生 URL 属性。
        guard let parsed = MarkdownPreviewInline.parseText("[Nate]" + suffix),
            String(parsed.characters) == "Nate"
        else {
            return nil
        }
        return end
    }

    /// 业务作用：从原文字节收集直接地址及可选标题的候选范围，供系统进一步核对。
    /// 参数说明:
    /// - opening: 链接地址左圆括号在源码中的偏移。
    /// 返回：候选右括号之后的位置，无法找到闭合结构时为空。
    private func destinationEnd(after opening: Int) -> Int? {
        var cursor = skipWhitespace(from: opening + 1)
        if cursor < bytes.count, bytes[cursor] == 60 {
            guard
                let end = delimiterEnd(
                    from: cursor + 1,
                    marker: 62,
                    permitsNewline: false,
                    invalidUnescapedByte: 60
                )
            else {
                return nil
            }
            cursor = end
        }
        else {
            var depth = 0
            while cursor < bytes.count, !Self.isWhitespace(bytes[cursor]) {
                let byte = bytes[cursor]
                if byte == 92, cursor + 1 < bytes.count, !Self.isWhitespace(bytes[cursor + 1]) {
                    cursor += 2
                    continue
                }
                if byte == 40 {
                    depth += 1
                }
                else if byte == 41 {
                    if depth == 0 {
                        return cursor + 1
                    }
                    depth -= 1
                }
                cursor += 1
            }
            guard depth == 0 else {
                return nil
            }
        }
        let afterDestination = cursor
        cursor = skipWhitespace(from: cursor)
        if cursor < bytes.count, bytes[cursor] == 41 {
            return cursor + 1
        }
        guard cursor > afterDestination, cursor < bytes.count else {
            return nil
        }
        let title = bytes[cursor]
        guard title == 34 || title == 39 || title == 40,
            let end = delimiterEnd(from: cursor + 1, marker: title == 40 ? 41 : title, permitsNewline: true)
        else {
            return nil
        }
        cursor = skipWhitespace(from: end)
        return cursor < bytes.count && bytes[cursor] == 41 ? cursor + 1 : nil
    }

    /// 业务作用：寻找地址包装符或标题的终止位置，转义字符不参与闭合。
    /// 参数说明:
    /// - start: 包装符之后的源字节偏移。
    /// - marker: 对应的闭合字节。
    /// - permitsNewline: 当前语法是否允许跨物理行。
    /// - invalidUnescapedByte: 出现时使当前语法失效的未转义字节。
    /// - maximumBytes: 引用后缀的最大扫描字节数，地址和标题使用已受限的段落范围。
    /// 返回：结束标记之后的位置，缺少有效闭合符时为空。
    private func delimiterEnd(
        from start: Int,
        marker: UInt8,
        permitsNewline: Bool,
        invalidUnescapedByte: UInt8? = nil,
        maximumBytes: Int? = nil
    ) -> Int? {
        var cursor = start
        var escaped = false
        let limit = maximumBytes.map { min(bytes.count, start + $0) } ?? bytes.count
        while cursor < limit {
            let byte = bytes[cursor]
            if (!permitsNewline && byte == 10) || (!escaped && byte == invalidUnescapedByte) {
                return nil
            }
            if !escaped, byte == marker {
                return cursor + 1
            }
            escaped = !escaped && byte == 92
            cursor += 1
        }
        return nil
    }

    /// 业务作用：跳过链接地址语法允许的空白。
    /// 参数说明:
    /// - start: 待检查的源字节偏移。
    /// 返回：首个非空白字节或段落末尾。
    private func skipWhitespace(from start: Int) -> Int {
        var cursor = start
        while cursor < bytes.count, Self.isWhitespace(bytes[cursor]) {
            cursor += 1
        }
        return cursor
    }

    /// 业务作用：限定地址语法内可用作分隔的空白字节。
    /// 参数说明:
    /// - byte: 已按 UTF-8 读取的源字节。
    /// 返回：ASCII 空格、Tab 或物理换行为真。
    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10
    }
}
