import NateCore

enum CsoundStyle: UInt8, NativeByteStyle {
    case plain = 0
    case comment = 1
    case number = 2
    case operation = 3
    case identifier = 5
    case opcode = 6
    case header = 7
    case userKeyword = 8
    case parameter = 10
    case audioVariable = 11
    case controlVariable = 12
    case initialVariable = 13
    case globalVariable = 14

    /// 业务作用：原生算符参与代码结构，分号注释内的符号不参与括号和结构定位。
    /// 参数说明: 无。
    /// 返回：呈现与编辑结构共同使用的词元类别。
    var kind: SyntaxKind {
        switch self {
        case .comment:
            return .comment
        case .number:
            return .number
        case .operation:
            return .punctuation
        case .opcode, .header, .userKeyword:
            return .keyword
        case .plain, .identifier, .parameter, .audioVariable, .controlVariable, .initialVariable,
            .globalVariable:
            return .text
        }
    }
}

enum CsoundScanner: NativeRowLexer {
    static let identifier = "csound"
    static let initial = CsoundStyle.plain
    static let readsBackslashContinuations = true
    private static let operators = Set("*/-+()=^[]<&>,|~%:".utf8)
    private static let wordStyles: [CsoundStyle] = [.opcode, .header, .userKeyword]
    private static let comparisonBytes = 99

    /// 业务作用：固定指令、头部声明和自定义词表的优先级，折叠与呈现共享同一分类。
    /// 参数说明:
    /// - language: 当前 Csound 正文的完整语言资源。
    /// - deadline: 九十九原字节比较和后续分析的共同截止。
    /// 返回：三组词表及配置样式验证通过时提供规则，否则为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1"],
            styleIDs: 0...15,
            comparisonBytes: comparisonBytes,
            deadline: deadline
        )
    }

    /// 业务作用：对完整续行组着色，跨行名称先纳入原反斜杠与换行再作词表比较。
    /// 参数说明:
    /// - bytes: 包含实际反斜杠与物理结束符的完整原文。
    /// - bodyEnd: 最后一个物理行正文结束的位置。
    /// - initial: 上一个完整行组之后的原生状态。
    /// - rules: 绑定的词表、实际主题和规则身份。
    /// - budget: 正文扫描与词表比较共享的额度。
    /// 返回：整组原字节类别及下组的默认状态，失去额度或边界无效时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: CsoundStyle,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [CsoundStyle], ending: CsoundStyle) {
        guard initial == .plain, (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        var styles = Array(repeating: CsoundStyle.plain, count: bytes.count)
        var mode = initial
        var tokenStart = 0
        var cursor = 0
        while cursor < bytes.count {
            try budget.consume()
            let byte = bytes[cursor]
            let nextByte = cursor + 1 < bytes.count ? bytes[cursor + 1] : 0
            if byte == 92, nextByte == 10 || nextByte == 13 {
                // 续行先于任何状态退出，分号注释、数值或算符覆盖整个真实结束符。
                let end =
                    nextByte == 13 && cursor + 2 < bytes.count && bytes[cursor + 2] == 10
                    ? cursor + 3 : cursor + 2
                for index in cursor..<end {
                    styles[index] = mode
                }
                cursor = end
                continue
            }
            let scalar = scalar(in: bytes, at: cursor)
            let word = scalar.value < 128 && isWordByte(byte, includesQuestion: true)
            let isOperator = operators.contains(UInt8(truncatingIfNeeded: scalar.value))
            switch mode {
            case .identifier where !word:
                try classify(
                    bytes,
                    range: tokenStart..<cursor,
                    rules: rules,
                    styles: &styles,
                    budget: &budget
                )
                mode = .plain
            case .number where !word,
                .operation where !isOperator,
                .comment where byte == 10 || (byte == 13 && nextByte != 10):
                mode = .plain
            default:
                break
            }
            if mode == .plain {
                tokenStart = cursor
                if byte == 59 {
                    mode = .comment
                }
                else if (48...57).contains(byte) || (byte == 46 && (48...57).contains(nextByte)) {
                    mode = .number
                }
                else if word || byte == 37 || byte == 64 || byte == 36 {
                    mode = .identifier
                }
                else if isOperator {
                    mode = .operation
                }
            }
            for index in cursor..<scalar.end {
                styles[index] = mode
            }
            cursor = scalar.end
        }
        if mode == .identifier {
            // 文件末端的原生终点让最后一个名称完成比较，包括末端恰好是续行的情况。
            try classify(bytes, range: tokenStart..<cursor, rules: rules, styles: &styles, budget: &budget)
        }
        return (styles, .plain)
    }

    /// 业务作用：以原生名称上限优先进行区分大小写的词表比较，再按原前缀区分变量和参数。
    /// 参数说明:
    /// - bytes: 完整词法行组的原字节。
    /// - range: 名称涵盖的原始字节范围。
    /// - rules: 当前固定的有序词表。
    /// - styles: 尚未发布且与原字节一一对应的样式。
    /// - budget: 有限查询和重着色共同使用的额度。
    /// 返回：成功时将整个名称设为最终类别，消耗超量时抛错。
    private static func classify(
        _ bytes: [UInt8],
        range: Range<Int>,
        rules: NativeOrderedWordRules,
        styles: inout [CsoundStyle],
        budget: inout ANSILexingBudget
    ) throws {
        let spelling = bytes[range].prefix(comparisonBytes)
        var style: CsoundStyle
        switch bytes[range.lowerBound] {
        case 112: style = .parameter
        case 97: style = .audioVariable
        case 107: style = .controlVariable
        case 105: style = .initialVariable
        case 103: style = .globalVariable
        default: style = .identifier
        }
        for (group, candidate) in wordStyles.enumerated() {
            if try rules.contains(spelling, in: group, budget: &budget) {
                style = candidate
                break
            }
        }
        if style != .identifier {
            for index in range {
                try budget.consume()
                styles[index] = style
            }
        }
    }

    /// 业务作用：保持原生 UTF-8 标量和实际算符比较的低字节语义，同时拒绝在标量内部开始样式。
    /// 参数说明:
    /// - bytes: 当前保证为有效 UTF-8 的原文。
    /// - start: 当前标量所在的原字节起点。
    /// 返回：完整标量值及它的排他末端。
    private static func scalar(in bytes: [UInt8], at start: Int) -> (value: UInt32, end: Int) {
        let first = bytes[start]
        guard first >= 128 else {
            return (UInt32(first), start + 1)
        }
        var end = start + 1
        let mask: UInt8 = first < 224 ? 31 : first < 240 ? 15 : 7
        var value = UInt32(first & mask)
        while end < bytes.count, bytes[end] & 0xC0 == 0x80 {
            value = value << 6 | UInt32(bytes[end] & 63)
            end += 1
        }
        return (value, end)
    }

    /// 业务作用：用原生 ASCII 名称边界识别着色与指令折叠，问号仅参与名称着色。
    /// 参数说明:
    /// - byte: 原始单字节候选。
    /// - includesQuestion: 当前边界是否用于普通名称着色。
    /// 返回：可以继续当前原生词元时为真。
    static func isWordByte(_ byte: UInt8, includesQuestion: Bool) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || byte == 46 || byte == 95 || (includesQuestion && byte == 63)
    }
}
