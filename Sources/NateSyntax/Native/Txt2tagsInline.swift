import NateCore

enum Txt2tagsInline {
    private enum Style: UInt8 {
        case strong = 2, emphasis = 4, underline, unordered = 13, ordered, strike = 16
        case link = 18, table, code

        /// 业务作用：将固定 txt2tags 样式映射到可配置的基础主题，并保留各自原生编号。
        /// 参数说明: 无。
        /// 返回：用于行内显示和富文本输出的类别。
        var kind: SyntaxKind {
            switch self {
            case .strong, .emphasis, .underline, .strike: return .keyword
            case .unordered, .ordered: return .punctuation
            case .link, .table, .code: return .string
            }
        }
    }

    /// 业务作用：在实际物理行中识别列表和行内样式，转义及同一字面范围内的符号不会另开样式。
    /// 参数说明:
    /// - bytes: 不含物理 CR 或 LF 的完整原字节。
    /// - base: 此行的绝对 UTF-8 起点。
    /// 返回：稳定次序、互不重叠的词法范围；不生成指向路径或网络的操作。
    static func scan(_ bytes: [UInt8], base: Int) -> [SyntaxToken] {
        var result: [SyntaxToken] = []
        var cursor = 0
        let firstContent = bytes.firstIndex(where: { $0 != 32 && $0 != 9 })
        let lastContent = bytes.lastIndex(where: { $0 != 32 && $0 != 9 })
        if let (range, style) = listMarker(in: bytes) {
            result.append(token(range, style: style, base: base))
            cursor = range.upperBound
        }
        var searchesForLinks = true
        while cursor < bytes.count {
            let first = bytes[cursor]
            if first == 92 {
                cursor += min(2, bytes.count - cursor)
                continue
            }
            if searchesForLinks,
                first == 91 || first == 33 && cursor + 1 < bytes.count && bytes[cursor + 1] == 91
            {
                if let closing = linkEnd(in: bytes, after: cursor + (first == 33 ? 2 : 1)) {
                    result.append(token(cursor..<closing, style: .link, base: base))
                    cursor = closing
                    continue
                }
                searchesForLinks = false
            }
            if let (style, length) = opening(in: bytes, at: cursor, startsLineContent: cursor == firstContent)
            {
                var end = cursor + length
                while end < bytes.count {
                    if bytes[end] == 92 {
                        end += min(2, bytes.count - end)
                        continue
                    }
                    // 表头的第二根竖线可以立即关闭首个表格片段。成对强调仍需有正文才闭合。
                    if (style == .table || end > cursor + length), bytes[end - 1] != 32,
                        end + length <= bytes.count, bytes[end..<(end + length)].allSatisfy({ $0 == first })
                    {
                        end += length
                        // 固定词法把强调后的第一个横向空白留在样式内，后继正文和转义保留自己的范围。
                        if style == .emphasis || style == .underline,
                            end < bytes.count, bytes[end] == 32 || bytes[end] == 9
                        {
                            end += 1
                        }
                        break
                    }
                    end += 1
                }
                result.append(token(cursor..<end, style: style, base: base))
                cursor = end
                continue
            }
            if first == 124, let firstContent, let lastContent,
                firstContent < cursor, bytes[firstContent] == 124,
                cursor == lastContent || cursor + 1 == lastContent && bytes[lastContent] == 124
            {
                // 末尾定界符可能有一根或两根竖线，整段只发布一次。
                let end = min(lastContent + 2, bytes.count)
                result.append(token(cursor..<end, style: .table, base: base))
                cursor = end
                continue
            }
            cursor += 1
        }
        return result
    }

    /// 业务作用：列表只在正文有效行首识别，普通的负号与数字表达式保持原文字样式。
    /// 参数说明:
    /// - bytes: 当前实际物理行的原字节。
    /// 返回：已确认的列表标记与样式，缺少后继空白时为空。
    private static func listMarker(in bytes: [UInt8]) -> (Range<Int>, Style)? {
        let start = bytes.prefix(while: { $0 == 32 || $0 == 9 }).count
        guard start + 1 < bytes.count else {
            return nil
        }
        let marker = bytes[start]
        if [43, 45, 58].contains(marker), MarkupTag.whitespace(bytes[start + 1]) {
            let end = start + (marker == 43 ? 2 : 1)
            return (start..<end, marker == 45 ? .unordered : .ordered)
        }
        let digits = bytes[start...].prefix(while: { (48...57).contains($0) }).count
        let dot = start + digits
        guard digits > 0, dot + 1 < bytes.count, bytes[dot] == 46, MarkupTag.whitespace(bytes[dot + 1]) else {
            return nil
        }
        return (start..<(dot + 1), .ordered)
    }

    /// 业务作用：成对标记只在存在紧邻的正文时开启，保留实际标点和字面边界。
    /// 参数说明:
    /// - bytes: 当前完整物理行。
    /// - start: 候选的起始原字节。
    /// - startsLineContent: 候选位于本行首个非横向空白字节时为真。
    /// 返回：有效样式及其开端长度，无明确开端时为空。
    private static func opening(in bytes: [UInt8], at start: Int, startsLineContent: Bool) -> (Style, Int)? {
        let first = bytes[start]
        if first == 124,
            startsLineContent && start + 1 < bytes.count && bytes[start + 1] == 124
                || start + 3 < bytes.count && bytes[start + 3] != 32
        {
            // 表头已由起始双竖线确认，首格的空格及制表符不参与定界判定。
            return (.table, 1)
        }
        guard start + 2 < bytes.count, bytes[start + 1] == first, bytes[start + 2] != 32 else {
            return nil
        }
        // 普通词尾的成对符号可能结束前面的转义文字，不能吞掉随后独立的强调范围。
        if start > 0, SyntaxEngine.isWord(bytes[start - 1]) || (48...57).contains(bytes[start - 1]) {
            return nil
        }
        switch first {
        case 42: return (.strong, 2)
        case 47: return (.emphasis, 2)
        case 95: return (.underline, 2)
        case 45: return (.strike, 2)
        case 96 where start + 3 < bytes.count && bytes[start + 3] != 32: return (.code, 2)
        default: return nil
        }
    }

    /// 业务作用：括号形式的链接和图片说明按原字节着色；转义括号不会截断同一标记。
    /// 参数说明:
    /// - bytes: 当前完整物理行。
    /// - start: 起始方括号后的第一个字节。
    /// 返回：找到未转义的结束方括号时提供排他端点。
    private static func linkEnd(in bytes: [UInt8], after start: Int) -> Int? {
        var cursor = start
        while cursor < bytes.count {
            switch bytes[cursor] {
            case 92: cursor += 2
            case 93: return cursor + 1
            default: cursor += 1
            }
        }
        return nil
    }

    /// 业务作用：将当前行的确认范围以绝对 UTF-8 位置发布，并保留主题可覆盖的固定词法编号。
    /// 参数说明:
    /// - range: 当前物理行内已确认的非空范围。
    /// - style: 固定 txt2tags 样式。
    /// - base: 该行在正文中的绝对字节起点。
    /// 返回：编辑器和富文本导出共用的呈现值。
    private static func token(_ range: Range<Int>, style: Style, base: Int) -> SyntaxToken {
        SyntaxToken(
            range: ByteRange(base + range.lowerBound, base + range.upperBound),
            kind: style.kind,
            lexicalStyle: "txt2tags:\(style.rawValue)",
            nativeStyle: style.rawValue
        )
    }
}
