import NateCore

enum StructuredTextStyle: UInt8, NativeByteStyle {
    case plain, comment, lineComment, keyword, type, function, functionBlock, number, hex
    case pragma, operation, prefix, singleQuote, doubleQuote, stringEnd, identifier, date, variable,
        pragmaWord

    /// 业务作用：区分真实代码、注释和字面，使主题与折叠分别使用正确的词法类别。
    /// 参数说明: 无。
    /// 返回：与原生样式对应的通用主题类别。
    var kind: SyntaxKind {
        switch self {
        case .plain, .identifier: return .text
        case .comment, .lineComment: return .comment
        case .keyword, .type, .function, .functionBlock, .variable, .pragmaWord: return .keyword
        case .number, .hex, .date: return .number
        case .pragma, .singleQuote, .doubleQuote, .stringEnd: return .string
        case .operation, .prefix: return .punctuation
        }
    }
}

struct StructuredTextScanner: NativeRowLexer {
    static let identifier = "fcST"
    static let initial = StructuredTextStyle.plain
    private static let groups = ["instre1", "instre2", "type1", "type2", "type3", "type4"]
    private static let words: [StructuredTextStyle] = [
        .keyword, .type, .function, .functionBlock, .variable, .pragmaWord,
    ]
    private static let punctuation = Set(",.+-*/:;<=>[]()%&".utf8)
    private static let dates = Set("_.-:dmshDMSH".utf8)

    /// 业务作用：固定 Structured Text 按原顺序使用的六组词表与原样式。
    /// 参数说明:
    /// - language: 当前内置语言资源。
    /// - deadline: 词表校验与正文扫描共用的截止。
    /// 返回：完整的官方词表和样式定义，无效资源返回空值。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: groups,
            styleIDs: 0...18,
            comparisonBytes: 255,
            lowercasesASCII: true,
            deadline: deadline
        )
    }

    /// 业务作用：按真实物理行区分块注释、引号、日期数值和原始词表。
    /// 参数说明:
    /// - bytes: 已确认的整条物理行原字节，包含实际结束符。
    /// - bodyEnd: 正文与行尾的原字节边界。
    /// - initial: 同源上一物理行的块注释状态。
    /// - rules: 当前页面有效的完整词表。
    /// - budget: 当前读取、分类和发布使用的执行额度。
    /// 返回：原字节对应的全部样式，以及唯一可延续的块注释状态。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: StructuredTextStyle,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [StructuredTextStyle], ending: StructuredTextStyle) {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var state = initial
        var start = 0
        var styles = [StructuredTextStyle](repeating: .plain, count: bytes.count)
        for index in 0...bytes.count {
            try budget.consume()
            let byte = index < bytes.count ? bytes[index] : 0
            let previous = index > 0 ? bytes[index - 1] : 0
            let next = index + 1 < bytes.count ? bytes[index + 1] : 0
            let digit = (48...57).contains(byte)
            let identifier = NativeBasicCharacters.isIdentifier(byte) || byte >= 128
            let hex = NativeBasicCharacters.isHexadecimal(byte) || byte == 95
            let date = digit || dates.contains(byte)
            var resolved: StructuredTextStyle?
            switch state {
            case .comment:
                if byte == 41, previous == 42, index > start + 1 || start == 0 && initial == .comment {
                    styles[start...index].update(repeating: .comment)
                    start = index + 1
                    state = .plain
                }
            case .lineComment, .stringEnd:
                break
            case .singleQuote, .doubleQuote:
                if byte == 13 || byte == 10 {
                    resolved = state
                }
                else if byte == (state == .singleQuote ? 39 : 34), previous != 36 {
                    styles[start...index].update(repeating: state)
                    start = index + 1
                    state = .plain
                }
            case .pragma:
                if byte == 125 {
                    styles[start...index].update(repeating: .pragma)
                    start = index + 1
                    state = .plain
                }
            case .prefix:
                resolved = .prefix
            case .number:
                if !digit, ![46, 69, 95, 101].contains(byte) {
                    resolved = .number
                }
            case .hex:
                if !hex {
                    if date {
                        state = .date
                    }
                    else {
                        resolved = identifier ? .plain : .hex
                    }
                }
            case .date:
                if !date {
                    resolved = identifier ? .plain : .date
                }
            case .identifier:
                if !identifier {
                    let group = try rules.matchingGroup(for: bytes[start..<index], budget: &budget)
                    resolved = group.map { words[$0] } ?? .identifier
                }
            default:
                break
            }
            if let resolved {
                styles[start..<index].update(repeating: resolved)
                state =
                    index >= bodyEnd && (state == .singleQuote || state == .doubleQuote) ? .stringEnd : .plain
                start = index
                if resolved == .prefix {
                    state = hex ? .hex : date ? .date : .plain
                }
            }
            if state == .plain, start <= index, index < bodyEnd {
                start = index
                switch byte {
                case 48...57: state = .number
                case 47 where next == 47: state = .lineComment
                case 40 where next == 42: state = .comment
                case 123: state = .pragma
                case 39: state = .singleQuote
                case 34: state = .doubleQuote
                case 35: state = .prefix
                case _ where identifier: state = .identifier
                case _ where punctuation.contains(byte): styles[index] = .operation
                default: break
                }
            }
        }
        if state != .plain, start < bytes.count {
            styles[start...].update(repeating: state)
        }
        return (styles, state == .comment ? .comment : .plain)
    }
}

private extension ArraySlice where Element == StructuredTextStyle {
    /// 业务作用：发布已确定词元的连续样式，保留样式数组与正文的一一对应。
    /// 参数说明:
    /// - style: 整个词元已经确认的原生样式。
    /// 返回：该段原字节使用同一确认的样式。
    mutating func update(repeating style: StructuredTextStyle) {
        for index in indices {
            self[index] = style
        }
    }
}
