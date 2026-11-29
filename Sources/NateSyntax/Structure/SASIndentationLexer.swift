import NateCore

struct SASIndentationLexer {
    enum Kind: Equatable {
        case word(String)
        case marker(UInt8)
        case literal
        case comment
        case other
    }

    struct Token {
        let kind: Kind
        let span: ByteRange
        let continues: Bool
    }

    private enum Mode {
        case code
        case quote(UInt8)
        case blockComment
        case statementComment
        case macroQuote(Int)
    }

    private var mode = Mode.code
    private var startsStatement = true
    private var nextMacroQuote = false
    private var expressionDepth = 0

    /// 业务作用：读取 SAS 回车所需的真实语句边界，识别会吞掉分号及括号的语言正文。
    /// 参数说明:
    /// - bytes: 当前物理行的原始正文，不含行尾。
    /// - start: 本行在固定文档中的实际起点。
    /// - budget: 本次回车的共享词法和结构额度。
    /// 返回：按原字节排列的词元及跨行保护状态。受限容量耗尽时抛错。
    mutating func tokens(
        in bytes: [UInt8],
        at start: Int,
        budget: inout ANSILexingBudget
    ) throws -> [Token] {
        var result: [Token] = []
        var cursor = 0
        while cursor < bytes.count {
            try budget.consume()
            let lower = cursor
            let byte = bytes[cursor]
            let next = cursor + 1 < bytes.count ? bytes[cursor + 1] : 0
            let kind: Kind
            let continues: Bool
            switch mode {
            case .code:
                continues = false
                if byte == 9 || byte == 32 || byte == 12 {
                    cursor += 1
                    continue
                }
                if byte == 47 && next == 42 {
                    mode = .blockComment
                    cursor += 2
                    try consumeOpaque(in: bytes, cursor: &cursor, budget: &budget)
                    kind = .comment
                }
                else if byte == 37 && next == 42 || byte == 42 && startsStatement {
                    mode = .statementComment
                    cursor += byte == 37 ? 2 : 1
                    try consumeOpaque(in: bytes, cursor: &cursor, budget: &budget)
                    kind = .comment
                }
                else if byte == 39 || byte == 34 || byte == 40 && nextMacroQuote {
                    // 引号和宏引号中的分号、括号都属于正文，不能先被当作语句层级发布。
                    mode = byte == 40 ? .macroQuote(1) : .quote(byte)
                    nextMacroQuote = false
                    cursor += 1
                    try consumeOpaque(in: bytes, cursor: &cursor, budget: &budget)
                    startsStatement = false
                    kind = .literal
                }
                else {
                    kind = try consumeCode(in: bytes, cursor: &cursor, budget: &budget)
                }
            case .blockComment, .statementComment:
                continues = true
                try consumeOpaque(in: bytes, cursor: &cursor, budget: &budget)
                kind = .comment
            case .quote, .macroQuote:
                continues = true
                try consumeOpaque(in: bytes, cursor: &cursor, budget: &budget)
                kind = .literal
            }
            result.append(
                Token(
                    kind: kind,
                    span: ByteRange(start + lower, start + cursor),
                    continues: continues
                )
            )
        }
        return result
    }

    /// 业务作用：判断物理行末端仍属于注释、引号或宏引号时能否继续使用结构缩进。
    /// 参数说明: 无。
    /// 返回：仍在原始受保护正文中时为真。
    var holdsOpaqueText: Bool {
        switch mode {
        case .code:
            return false
        default:
            return true
        }
    }

    /// 业务作用：只在实际保护端点解除注释和两种引号，完整跳过 SAS 的双写及宏转义。
    /// 参数说明:
    /// - bytes: 当前物理行的原始正文。
    /// - cursor: 首个待复验字节，结束时停在真实闭合端之后或行末。
    /// - budget: 当次语句和保护范围共享的额度。
    /// 返回：消费实际保护正文，跨行未闭合时保持当前模式。
    private mutating func consumeOpaque(
        in bytes: [UInt8],
        cursor: inout Int,
        budget: inout ANSILexingBudget
    ) throws {
        while cursor < bytes.count {
            try budget.consume()
            let byte = bytes[cursor]
            let next = cursor + 1 < bytes.count ? bytes[cursor + 1] : 0
            cursor += 1
            switch mode {
            case .blockComment:
                if byte == 42, next == 47 {
                    cursor += 1
                    mode = .code
                    return
                }
            case .statementComment:
                if byte == 59 {
                    mode = .code
                    return
                }
            case .quote(let quote):
                if byte == quote {
                    if next == quote {
                        cursor += 1
                    }
                    else {
                        mode = .code
                        return
                    }
                }
            case .macroQuote(let depth):
                if byte == 37, Self.macroEscapes.contains(next) {
                    cursor += 1
                }
                else if byte == 40 {
                    mode = .macroQuote(depth + 1)
                }
                else if byte == 41 {
                    if depth == 1 {
                        mode = .code
                        return
                    }
                    mode = .macroQuote(depth - 1)
                }
            case .code:
                return
            }
        }
    }

    /// 业务作用：从正常代码读出完整 SAS 名称或单一语法标记，避免长名称冒充结构关键字。
    /// 参数说明:
    /// - bytes: 当前物理行的原始正文。
    /// - cursor: 仍未消费的原字节位置。
    /// - budget: 词元数量及原字节遍历的共享额度。
    /// 返回：准确到原字节的一个名称或记号，长名称使用无关键字身份的词元。
    private mutating func consumeCode(
        in bytes: [UInt8],
        cursor: inout Int,
        budget: inout ANSILexingBudget
    ) throws -> Kind {
        let start = cursor
        let byte = bytes[start]
        cursor += 1
        nextMacroQuote = false
        if Self.nameStart(byte) || byte == 37 && cursor < bytes.count && Self.nameStart(bytes[cursor]) {
            while cursor < bytes.count, Self.nameByte(bytes[cursor]) {
                try budget.consume()
                cursor += 1
            }
            startsStatement = false
            let word: String
            if cursor - start <= 32 {
                word = String(
                    decoding: bytes[start..<cursor].map { (65...90).contains($0) ? $0 + 32 : $0 },
                    as: UTF8.self
                )
            }
            else {
                word = ""
            }
            nextMacroQuote = word == "%str" || word == "%nrstr"
            return .word(word)
        }
        switch byte {
        case 40, 91, 123:
            expressionDepth += 1
        case 41, 93, 125:
            expressionDepth = max(0, expressionDepth - 1)
        default:
            break
        }
        startsStatement = byte == 59 && expressionDepth == 0
        return Self.structureMarkers.contains(byte) ? .marker(byte) : .other
    }

    private static let macroEscapes = Set<UInt8>([37, 39, 40, 41, 34])
    private static let structureMarkers = Set<UInt8>([40, 41, 59, 61, 91, 93, 123, 125])

    /// 业务作用：区分词法名称开头与会被解释成结构的 ASCII 标记。
    /// 参数说明:
    /// - byte: 当前名称的候选起始字节。
    /// 返回：字母、下划线或非 ASCII 名称字节为真。
    private static func nameStart(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 || byte >= 128
    }

    /// 业务作用：保留完整名称边界，带数字或扩展字节的名称不会截断成语句关键字。
    /// 参数说明:
    /// - byte: 名称中相邻的下一个原字节。
    /// 返回：可以继续占用当前名称时为真。
    private static func nameByte(_ byte: UInt8) -> Bool {
        nameStart(byte) || (48...57).contains(byte)
    }
}
