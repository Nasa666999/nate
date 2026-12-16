import Foundation

enum PerlHeredocMargin: Sendable {
    case exact
    case indented

    /// 业务作用：只让独占物理行的标签结束引用正文，保留标签自身的空格和 UTF-8 拼写。
    /// 参数说明:
    /// - line: 已去掉 CR 或 LF 的原始行。
    /// - label: 开端给出的实际闭合标签，可以为空。
    /// 返回：普通标签从行首精确匹配，可缩进标签只允许在其前面增加空格和制表符。
    func matches(_ line: Substring.UTF8View, label: String) -> Bool {
        if self == .exact {
            return line.elementsEqual(label.utf8)
        }
        // 先匹配完整后缀再检查前缀，不能用两端去空白的结果提前关闭正文。
        let length = label.utf8.count
        return line.suffix(length).elementsEqual(label.utf8)
            && line.dropLast(length).allSatisfy { byte in
                byte == 32 || byte == 9
            }
    }
}

extension SupplementalDocumentBlock {
    // Perl 的标签缓冲还需容纳前后换行和结尾空字节，容量按还原后的实际标签字节计算。
    private static let perlLabelLimit = 253

    /// 业务作用：识别 Perl 引用文档开端，将下一物理行起的正文交给对应的定界状态。
    /// 参数说明:
    /// - bytes: 尚在扫描的代码行原字节。
    /// - start: 当前可识别代码词元的位置。
    /// - context: 扫描至当前位置的 Perl 续行语境。
    /// 返回：确认的正文状态及开端的排他终点；移位、残缺或超长标签交回常规词法。
    static func perlHeredoc(in bytes: [UInt8], at start: Int, context: PerlCodeContext) -> (Self, Int)? {
        guard bytes[start] == 60, start + 2 < bytes.count, bytes[start + 1] == 60 else {
            return nil
        }
        let indented = bytes[start + 2] == 126
        let first = start + (indented ? 3 : 2)
        var cursor = first
        while cursor < bytes.count, bytes[cursor] == 32 || bytes[cursor] == 9 {
            cursor += 1
        }
        // 必须先排除已有左操作数的移位，否则一个合法的位运算会使后续代码全部变成正文。
        guard cursor < bytes.count,
            !perlFollowsShiftOperand(
                in: bytes,
                at: start,
                markerAt: indented ? start + 2 : cursor,
                context: context
            )
        else {
            return nil
        }
        let marker = bytes[cursor]
        let label: String
        let style: String
        if marker == 39 || marker == 34 || marker == 96 {
            guard let quoted = perlQuotedLabel(in: bytes, cursor: &cursor) else {
                return nil
            }
            label = quoted
            style = marker == 39 ? "perl:23" : (marker == 34 ? "perl:24" : "perl:25")
        }
        else {
            // 只有带引号的开端允许标签前留白。反斜杠必须与裸标签紧邻，正文采用单引号语义。
            guard cursor == first else {
                return nil
            }
            if marker == 92 {
                cursor += 1
            }
            guard let bare = perlBareLabel(in: bytes, cursor: &cursor) else {
                return nil
            }
            label = bare
            style = marker == 92 ? "perl:23" : "perl:24"
        }
        return (
            Self(
                language: "perl",
                closer: [label],
                kind: .string,
                style: style,
                heredocMargin: indented ? .indented : .exact
            ),
            cursor
        )
    }

    /// 业务作用：读取引号中的闭合标签，只还原用于转义同类引号的反斜杠。
    /// 参数说明:
    /// - bytes: 开端所在的物理行。
    /// - cursor: 开引号的位置，成功时推进到闭引号之后。
    /// 返回：原字节对应的标签；到行尾尚未闭合或超出标签容量时为空。
    private static func perlQuotedLabel(in bytes: [UInt8], cursor: inout Int) -> String? {
        let quote = bytes[cursor]
        cursor += 1
        var label: [UInt8] = []
        var escaped = false
        while cursor < bytes.count {
            let byte = bytes[cursor]
            cursor += 1
            if byte == 10 || byte == 13 {
                return nil
            }
            if byte == quote {
                if !escaped {
                    return String(decoding: label, as: UTF8.self)
                }
                // 奇数个反斜杠使紧邻的引号进入标签，之前的成对反斜杠仍按原字节保留。
                label.removeLast()
            }
            guard label.count < perlLabelLimit else {
                return nil
            }
            label.append(byte)
            escaped = byte == 92 && !escaped
        }
        return nil
    }

    /// 业务作用：沿 Perl 词字符读取裸标签，允许数字起始，保留后面的代码标点。
    /// 参数说明:
    /// - bytes: 开端所在的物理行。
    /// - cursor: 首个候选字符的位置，成功时推进到标签的排他终点。
    /// 返回：非空且未超量的完整标签，不能用截短的标签决定正文范围。
    private static func perlBareLabel(in bytes: [UInt8], cursor: inout Int) -> String? {
        let start = cursor
        // 多取一个完整 UTF-8 标量，以区分恰好到达上限的标签与仍有名称后缀的超长标签。
        let limit = min(bytes.count, start + perlLabelLimit + 4)
        let candidate = String(decoding: bytes[start..<limit], as: UTF8.self)
        characters: for scalar in candidate.unicodeScalars {
            let properties = scalar.properties
            switch properties.generalCategory {
            case .decimalNumber, .connectorPunctuation, .nonspacingMark, .spacingMark, .enclosingMark:
                break
            default:
                if !properties.isAlphabetic && !properties.isJoinControl {
                    break characters
                }
            }
            cursor += scalar.utf8.count
            guard cursor - start <= perlLabelLimit else {
                return nil
            }
        }
        return cursor == start ? nil : String(decoding: bytes[start..<cursor], as: UTF8.self)
    }

    /// 业务作用：区分 Perl 的左移操作数和打印语句可选的文件句柄，按代码上下文决定能否开启引用正文。
    /// 参数说明:
    /// - bytes: 当前已识别到候选指令的原始代码行。
    /// - start: 两个左尖括号的首字节。
    /// - marker: 双尖括号后首个非空白标记的位置，含可缩进标记。
    /// - context: 当前原字节边界之前已扫描的代码语境。
    /// 返回：已有左移操作数时为真；可在当前位置开始引用表达式时为假。
    private static func perlFollowsShiftOperand(
        in bytes: [UInt8],
        at start: Int,
        markerAt marker: Int,
        context: PerlCodeContext
    ) -> Bool {
        if context.allowsHeredocAfterPrefix {
            return false
        }
        if context.followsIndirectHandle {
            // 标量与 << 有间隔、标记紧随 << 时才能采用间接文件句柄形态。
            let separated = start == 0 || NativeBasicCharacters.isSpace(bytes[start - 1])
            return !separated || marker != start + 2
        }
        if context.continuesShift(quoteSeparated: false) {
            return true
        }
        var end = start
        while end > 0, bytes[end - 1] == 32 || bytes[end - 1] == 9 {
            end -= 1
        }
        guard end > 0 else {
            return context.continuesShift(quoteSeparated: marker != start + 2)
        }
        if end > 1, bytes[end - 2] == 36, [33, 36, 63].contains(bytes[end - 1]) {
            return true
        }
        if end >= 2, [43, 45].contains(bytes[end - 1]), bytes[end - 2] == bytes[end - 1],
            end == 2 || bytes[end - 3] != bytes[end - 1]
        {
            return true
        }
        let name = perlNameStart(in: bytes, before: end)
        if name < end, name >= 2, bytes[name - 2] == 36, bytes[name - 1] == 35 {
            return true
        }
        guard name < end, name > 0, [36, 64, 37].contains(bytes[name - 1]) else {
            let previous = bytes[end - 1]
            if previous == 62, end >= 2, bytes[end - 2] == 61 {
                return false
            }
            return (48...57).contains(previous) || [34, 39, 41, 62, 93, 96, 125].contains(previous)
        }
        return true
    }

    /// 业务作用：沿 Perl 名称的原字节识别变量或关键字边界，包限定和 UTF-8 名称作为同一词元处理。
    /// 参数说明:
    /// - bytes: 当前代码行。
    /// - end: 候选名称的排他终点。
    /// 返回：名称的下界；末尾没有名称成分时返回原终点。
    private static func perlNameStart(in bytes: [UInt8], before end: Int) -> Int {
        var start = end
        while start > 0 {
            let byte = bytes[start - 1]
            if SyntaxEngine.isWord(byte) || (48...57).contains(byte) {
                start -= 1
            }
            else if byte == 58, start > 1, bytes[start - 2] == 58 {
                start -= 2
            }
            else {
                break
            }
        }
        return start
    }
}
