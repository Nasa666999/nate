enum CoffeeScriptLiterals {
    /// 业务作用：只在可开始值的上下文识别单行正则，字符类和转义内的斜杠保留为正文。
    /// 参数说明:
    /// - bytes: 当前代码片段的真实字节。
    /// - start: 候选斜杠的位置。
    /// 返回：完整正则及标志的排他终点，除法、超限和未闭合候选交回普通词法。
    static func regexEnd(in bytes: [UInt8], at start: Int) -> Int? {
        guard bytes[start] == 47, start + 1 < bytes.count,
            ![9, 10, 13, 32, 47, 61].contains(bytes[start + 1]),
            canStartValue(in: bytes, at: start)
        else {
            return nil
        }
        var cursor = start + 1
        var inClass = false
        let limit = min(bytes.count, start + 4096)
        while cursor < limit {
            switch bytes[cursor] {
            case 10, 13:
                return nil
            case 92:
                guard cursor + 1 < bytes.count, bytes[cursor + 1] != 10, bytes[cursor + 1] != 13 else {
                    return nil
                }
                cursor += 1
            case 91:
                inClass = true
            case 93:
                inClass = false
            case 47 where !inClass:
                cursor += 1
                while cursor < bytes.count
                    && [100, 103, 105, 109, 115, 117, 118, 121].contains(bytes[cursor])
                {
                    cursor += 1
                }
                return cursor
            default:
                break
            }
            cursor += 1
        }
        return nil
    }

    /// 业务作用：识别双引号内实际闭合的插值，使表达式从字面样式中独立出来。
    /// 参数说明:
    /// - bytes: 当前实际物理片段。
    /// - start: 双引号开端。
    /// 返回：字符串的排他终点，以及含开端与闭合花括号的插值范围。
    static func doubleQuoted(in bytes: [UInt8], at start: Int) -> (end: Int, expressions: [Range<Int>]) {
        var cursor = start + 1
        var expressions: [Range<Int>] = []
        while cursor < bytes.count {
            switch bytes[cursor] {
            case 34:
                return (cursor + 1, expressions)
            case 92:
                cursor += min(2, bytes.count - cursor)
            case 35 where cursor + 1 < bytes.count && bytes[cursor + 1] == 123:
                guard let closing = interpolationClose(in: bytes, after: cursor + 2) else {
                    // 边界未闭合时保留为字面，不把后续正文当成插值发布。
                    return (skipQuote(in: bytes, from: cursor + 2, quote: 34), expressions)
                }
                expressions.append(cursor..<(closing + 1))
                cursor = closing + 1
            default:
                cursor += 1
            }
        }
        return (cursor, expressions)
    }

    /// 业务作用：用最近的定界符或引入表达式的词排除两个值之间的除法。
    /// 参数说明:
    /// - bytes: 当前片段。
    /// - start: 正则候选开端。
    /// 返回：行首或允许直接跟值的位置为真。
    private static func canStartValue(in bytes: [UInt8], at start: Int) -> Bool {
        var cursor = start
        while cursor > 0 && (bytes[cursor - 1] == 32 || bytes[cursor - 1] == 9) {
            cursor -= 1
        }
        guard cursor > 0 else {
            return true
        }
        if [10, 13, 33, 37, 38, 40, 42, 43, 44, 45, 58, 59, 60, 61, 62, 63, 91, 94, 123, 124, 126]
            .contains(bytes[cursor - 1])
        {
            return true
        }
        let end = cursor
        while cursor > 0 && NativeBasicCharacters.isIdentifier(bytes[cursor - 1]) {
            cursor -= 1
        }
        return ["return", "throw", "then", "else", "when", "and", "or", "not", "is", "isnt", "in", "of"]
            .contains(String(decoding: bytes[cursor..<end], as: UTF8.self))
    }

    /// 业务作用：平衡表达式的花括号，嵌套字面、正则和转义里面的花括号不关闭外层插值。
    /// 参数说明:
    /// - bytes: 当前字符串所在片段。
    /// - start: 插值开端后的实际字节位置。
    /// 返回：本物理行中实际匹配的闭合花括号，无法确认时为空。
    private static func interpolationClose(in bytes: [UInt8], after start: Int) -> Int? {
        var cursor = start
        var depth = 1
        while cursor < bytes.count {
            let byte = bytes[cursor]
            switch byte {
            case 10, 13, 35:
                return nil
            case 34, 39, 96:
                cursor = skipQuote(in: bytes, from: cursor + 1, quote: byte)
                continue
            case 47:
                if let end = regexEnd(in: bytes, at: cursor) {
                    cursor = end
                    continue
                }
            case 123:
                depth += 1
            case 125:
                depth -= 1
                if depth == 0 {
                    return cursor
                }
            default:
                break
            }
            cursor += 1
        }
        return nil
    }

    /// 业务作用：跳过表达式内的单行字面，保留转义的引号和物理行边界。
    /// 参数说明:
    /// - bytes: 含实际引号的原始片段。
    /// - start: 开端后的实际字节位置。
    /// - quote: 和开端相同的闭合字节。
    /// 返回：闭合后的排他终点，缺少闭合时停在行尾。
    private static func skipQuote(in bytes: [UInt8], from start: Int, quote: UInt8) -> Int {
        var cursor = start
        while cursor < bytes.count, bytes[cursor] != 10, bytes[cursor] != 13 {
            if bytes[cursor] == quote {
                return cursor + 1
            }
            cursor += bytes[cursor] == 92 ? min(2, bytes.count - cursor) : 1
        }
        return cursor
    }
}
