import Foundation

struct MarkdownPreviewReferences {
    static let paragraphPrefix = "\u{E000}"

    private struct Definition {
        let text: String
        let target: URL
    }

    private var definitions: [[UInt8]: Definition] = [:]

    private enum LabelBoundary {
        case end(String.Index)
        case incomplete
        case invalid
    }

    /// 业务作用：验证并登记本页链接定义，使正文可以引用前后任意位置的首次有效声明。
    /// 参数说明:
    /// - line: 候选定义的原始物理行。
    /// - continuation: 按偏移读取同一容器内已通过原物理行限额的候选续行。
    /// 返回：有效定义占用的物理行数，无法解析时为零并保留原文。
    mutating func readDefinition(_ line: String, continuation: (Int) -> String?) -> Int {
        guard line.first == "[" else {
            return 0
        }
        var definition = line
        var consumed = 1
        var bytes = line.utf8.count
        var boundary = Self.labelBoundary(definition[...], after: definition.startIndex)
        while case .incomplete = boundary {
            guard let next = continuation(consumed - 1), !next.allSatisfy(\.isWhitespace),
                next.utf8.count < MarkdownPreviewPage.maximumSourceBytes - bytes
            else {
                return 0
            }
            bytes += next.utf8.count + 1
            definition += "\n" + next
            consumed += 1
            boundary = Self.labelBoundary(definition[...], after: definition.startIndex)
        }
        guard case .end(let end) = boundary, definition[definition.index(after: end)...].first == ":" else {
            return 0
        }
        let label = definition[definition.index(after: definition.startIndex)..<end]
        let name = Self.normalized(label)
        guard !name.isEmpty else {
            return 0
        }
        let tailStart = definition.distance(
            from: definition.startIndex,
            to: definition.index(end, offsetBy: 2)
        )
        if definition.dropFirst(tailStart).allSatisfy(\.isWhitespace) {
            guard let next = continuation(consumed - 1), !next.allSatisfy(\.isWhitespace),
                next.utf8.count < MarkdownPreviewPage.maximumSourceBytes - bytes
            else {
                return 0
            }
            definition += "\n" + next
            consumed += 1
        }
        var target = Self.validatedTarget(definition, label: label)
        let inlineTitle = Self.titleAfterAddress(definition.dropFirst(tailStart))
        if let extended = Self.extendedDefinition(
            definition,
            rows: consumed,
            inlineTitle: inlineTitle,
            continuation: continuation
        ), let extendedTarget = Self.validatedTarget(extended.text, label: label) {
            // 只有整段仍能解析成同一个定义，标题所在行才从正文消费。
            definition = extended.text
            consumed = extended.rows
            target = extendedTarget
        }
        guard let target else {
            return 0
        }
        if definitions[name] == nil {
            definitions[name] = Definition(text: definition, target: target)
        }
        return consumed
    }

    /// 业务作用：核对引用后缀实际解析到的地址，避免把相邻正文误计为不可见的地址行。
    /// 参数说明:
    /// - label: 方括号内的候选引用标签。
    /// 返回：首次有效定义的地址，没有对应定义时为空。
    func target(for label: String) -> URL? {
        definitions[Self.normalized(label[...])]?.target
    }

    /// 业务作用：区分语法完整的命名或折叠引用后缀与普通方括号文字，目标是否存在由定义表另行判断。
    /// 参数说明:
    /// - source: 紧随资源标签的一组方括号及其原文。
    /// 返回：合法后缀的标签；折叠引用为空标签，语法无效时无结果。
    static func suffixLabel(_ source: String) -> Substring? {
        guard source.first == "[", case .end(let end) = labelBoundary(source[...], after: source.startIndex),
            source.index(after: end) == source.endIndex
        else {
            return nil
        }
        let label = source[source.index(after: source.startIndex)..<end]
        return label.isEmpty || !label.unicodeScalars.allSatisfy(isLabelWhitespace) ? label : nil
    }

    /// 业务作用：让系统验证整个定义的地址、转义和标题，确保余下正文未被定义候选截走。
    /// 参数说明:
    /// - definition: 拟消费的完整物理行。
    /// - label: 原始引用标签。
    /// 返回：整段只有一个可引用定义时交付其已验证地址。
    private static func validatedTarget(_ definition: String, label: Substring) -> URL? {
        let probe = "[Nate][\(label)]\n\n" + definition
        guard let parsed = try? AttributedString(markdown: probe, options: blockOptions),
            String(parsed.characters) == "Nate"
        else {
            return nil
        }
        return parsed.runs.first?.link
    }

    /// 业务作用：跳过定义地址，定位已在同一物理行开始的可选标题。
    /// 参数说明:
    /// - value: 从定义冒号之后开始的内容。
    /// 返回：地址后的标题候选，缺少候选时为空。
    private static func titleAfterAddress(_ value: Substring) -> Substring? {
        let address = value.drop(while: \.isWhitespace)
        let trailing: Substring
        if address.first == "<" {
            var escaped = false
            guard
                let close = address.dropFirst().firstIndex(where: { char in
                    defer { escaped = !escaped && char == "\\" }
                    return !escaped && char == ">"
                })
            else {
                return nil
            }
            trailing = address[address.index(after: close)...]
        }
        else {
            trailing = address.drop(while: { !$0.isWhitespace })
        }
        let title = trailing.drop(while: \.isWhitespace)
        return title.isEmpty ? nil : title
    }

    /// 业务作用：在当前定义与容器的范围内收集可选标题，边界无效时保留原先已验证的定义。
    /// 参数说明:
    /// - definition: 已收集的定义和地址。
    /// - rows: 已收集的物理行数。
    /// - inlineTitle: 地址所在行已经出现的标题候选。
    /// - continuation: 读取同一容器内已通过原物理行限额的下一行。
    /// 返回：新增标题行后的完整候选，标题无效或没有新增行时为空。
    private static func extendedDefinition(
        _ definition: String,
        rows: Int,
        inlineTitle: Substring?,
        continuation: (Int) -> String?
    ) -> (text: String, rows: Int)? {
        var appended: [String] = []
        var consumed = rows
        var bytes = definition.utf8.count
        let first: Substring
        if let inlineTitle {
            first = inlineTitle
        }
        else if let next = continuation(consumed - 1),
            next.utf8.count < MarkdownPreviewPage.maximumSourceBytes - bytes
        {
            first = next.drop(while: \.isWhitespace)
            appended.append(next)
            bytes += next.utf8.count + 1
            consumed += 1
        }
        else {
            return nil
        }
        guard let marker = first.first, marker == "\"" || marker == "'" || marker == "(" else {
            return nil
        }
        let close: Character = marker == "(" ? ")" : marker
        var fragment = first.dropFirst()
        while true {
            if let valid = titleEnd(on: fragment, marker: close) {
                guard valid, !appended.isEmpty else {
                    return nil
                }
                return (definition + "\n" + appended.joined(separator: "\n"), consumed)
            }
            guard let next = continuation(consumed - 1), !next.allSatisfy(\.isWhitespace),
                next.utf8.count < MarkdownPreviewPage.maximumSourceBytes - bytes
            else {
                return nil
            }
            fragment = next[...]
            appended.append(next)
            bytes += next.utf8.count + 1
            consumed += 1
        }
    }

    /// 业务作用：识别标题真实的闭合符，并拒绝闭合符后的普通文本。
    /// 参数说明:
    /// - line: 标题内当前物理行的文字。
    /// - marker: 当前标题的闭合字符。
    /// 返回：已经闭合且仅余空白为真，闭合后有正文为假，尚未闭合为空。
    private static func titleEnd(on line: Substring, marker: Character) -> Bool? {
        var escaped = false
        var cursor = line.startIndex
        while cursor < line.endIndex {
            let char = line[cursor]
            line.formIndex(after: &cursor)
            if !escaped, char == marker {
                return line[cursor...].allSatisfy(\.isWhitespace)
            }
            escaped = !escaped && char == "\\"
        }
        return nil
    }

    /// 业务作用：让有关的引用与定义在同一次系统解析中匹配，避免每行复制整个文档的定义。
    /// 参数说明:
    /// - text: 待显示的行内文字。
    /// - sourcePositions: 是否需要保留代码跨度在整段输入中的源位置。
    /// - sourceBytes: 插入内部标记前的原文长度，直接解析原文时可省略。
    /// - source: 与正文一致的行内范围索引，已建立时可直接复用。
    /// 返回：至少有一个匹配定义时交付解析后的行内内容，无匹配或解析失败时继续沿用普通行内解析。
    func parse(
        _ text: String,
        sourcePositions: Bool = false,
        sourceBytes: Int? = nil,
        source: MarkdownPreviewInlineSource? = nil
    ) -> AttributedString? {
        let preparedBytes = text.utf8.count
        let originalBytes = sourceBytes ?? preparedBytes
        guard !definitions.isEmpty, text.contains("["),
            MarkdownPreviewInline.canParse(preparedBytes: preparedBytes, sourceBytes: originalBytes)
        else {
            return nil
        }
        var referenced: [String] = []
        var seen: Set<[UInt8]> = []
        var remaining = MarkdownPreviewPage.maximumSourceBytes - originalBytes
        for label in (source ?? MarkdownPreviewInlineSource(text)).referenceNames() {
            let name = Self.normalized(label[...])
            guard let definition = definitions[name], seen.insert(name).inserted else {
                continue
            }
            // 定义和行内正文来自互不重叠的源范围，共用整页预算，定义无需计入物理行额度。
            let bytes = definition.text.utf8.count + 1
            guard bytes <= remaining else {
                return nil
            }
            remaining -= bytes
            referenced.append(definition.text)
        }
        guard !referenced.isEmpty else {
            return nil
        }
        // 前缀固定为普通段落，行内代码、原始 HTML 文字和引用的解释仍由系统负责。
        let material = Self.paragraphPrefix + text + "\n\n" + referenced.joined(separator: "\n")
        var options = Self.blockOptions
        options.appliesSourcePositionAttributes = sourcePositions
        guard let parsed = try? AttributedString(markdown: material, options: options),
            parsed.characters.first == Self.paragraphPrefix.first,
            parsed.runs.contains(where: { $0.link != nil || $0.imageURL != nil })
        else {
            return nil
        }
        let first = parsed.characters.index(after: parsed.startIndex)
        guard text.contains("\n") else {
            return AttributedString(parsed[first...])
        }
        // 完整解析会把软换行折叠成带属性的空格，恢复该边界以保留段落的物理行定位。
        var result = AttributedString()
        for run in parsed.runs where run.range.upperBound > first {
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.softBreak) || intent.contains(.lineBreak) {
                result.append(AttributedString("\n"))
            }
            else {
                result.append(
                    AttributedString(parsed[max(first, run.range.lowerBound)..<run.range.upperBound])
                )
            }
        }
        return result
    }

    private static let blockOptions = AttributedString.MarkdownParsingOptions(
        allowsExtendedAttributes: false,
        interpretedSyntax: .full,
        failurePolicy: .throwError
    )

    /// 业务作用：按引用标签的长度和转义边界查找结束符，嵌套括号仍可独立作为候选。
    /// 参数说明:
    /// - text: 物理行或有界行内文字。
    /// - start: 当前标签起点的左括号。
    /// 返回：标签右括号、仍可接续的未闭合标签，或不能作为引用的边界。
    private static func labelBoundary(_ text: Substring, after start: String.Index) -> LabelBoundary {
        var cursor = text.index(after: start)
        var escaped = false
        for _ in 0...999 {
            guard cursor < text.endIndex else {
                return .incomplete
            }
            let character = text[cursor]
            if !escaped, character == "]" {
                return .end(cursor)
            }
            if !escaped, character == "[" {
                return .invalid
            }
            escaped = !escaped && character == "\\"
            text.formIndex(after: &cursor)
        }
        return .invalid
    }

    /// 业务作用：按 Markdown 规则折叠空白与大小写，同时保留不同 Unicode 规范形式的字节差异。
    /// 参数说明:
    /// - label: 标签括号之间的原始文字。
    /// 返回：以折叠后的 UTF-8 字节为键，首次有效定义只覆盖完全匹配的标签。
    private static func normalized(_ label: Substring) -> [UInt8] {
        let folded = label.unicodeScalars.split(whereSeparator: isLabelWhitespace)
            .map { String($0) }.joined(separator: " ")
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        return Array(folded.utf8)
    }

    /// 业务作用：限定引用键允许折叠的空白，保留不换行空格等可区分不同定义的字符。
    /// 参数说明:
    /// - scalar: 原始引用标签中的一个 Unicode 标量。
    /// 返回：普通空格、Tab 或行结束符时为真。
    private static func isLabelWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value == 32 || scalar.value == 9 || scalar.value == 10 || scalar.value == 13
    }
}
