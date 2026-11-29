import NateCore

enum PostScriptStyle: UInt8, NativeByteStyle {
    case plain = 0
    case comment = 1
    case documentComment = 2
    case documentValue = 3
    case number = 4
    case name = 5
    case instruction = 6
    case literalName = 7
    case immediateName = 8
    case arrayDelimiter = 9
    case dictionaryDelimiter = 10
    case procedureDelimiter = 11
    case text = 12
    case hex = 13
    case ascii85 = 14
    case badStringByte = 15

    /// 业务作用：保留原生样式编号，并分别提供注释、实际代码分隔符和字面的结构身份。
    /// 参数说明: 无。
    /// 返回：供呈现和原文结构查询共同使用的类别。
    var kind: SyntaxKind {
        switch self {
        case .comment, .documentComment, .documentValue:
            return .comment
        case .number:
            return .number
        case .instruction:
            return .keyword
        case .arrayDelimiter, .dictionaryDelimiter, .procedureDelimiter:
            return .punctuation
        case .text, .hex, .ascii85, .badStringByte:
            return .string
        default:
            return .text
        }
    }
}

struct PostScriptLexicalState: Equatable, Sendable {
    var style = PostScriptStyle.plain
    var textDepth = 0
}

struct PostScriptScanner: NativeRowLexer {
    static let identifier = "postscript"
    static let initial = PostScriptLexicalState()
    let bytes: [UInt8]
    let rules: NativeOrderedWordRules
    let lineEnd: Int
    var state: PostScriptLexicalState
    var budget: ANSILexingBudget
    var styles: [PostScriptStyle]
    var cursor = 0
    var segment = 0
    var radix = 0
    var hasPoint = false
    var hasExponent = false
    var hasSign = false

    /// 业务作用：固定一份真实物理行的原字节、字面层级和完整规则。
    /// 参数说明:
    /// - bytes: 当前行及其物理结束符的完整原字节。
    /// - bodyEnd: 结束符前的正文边界。
    /// - initial: 同一原文上一物理行的可信字面状态。
    /// - rules: 当前语言的有序词表及原生样式。
    /// - budget: 识别和输出共同使用的工作额度。
    /// 返回：可以在实际行尾结算类别的扫描器。
    private init(
        bytes: [UInt8],
        bodyEnd: Int,
        initial: PostScriptLexicalState,
        rules: NativeOrderedWordRules,
        budget: ANSILexingBudget
    ) {
        self.bytes = bytes
        self.rules = rules
        self.budget = budget
        lineEnd = bodyEnd < bytes.count ? bytes.count - 1 : bytes.count
        state = initial
        styles = Array(repeating: .plain, count: bytes.count)
    }

    /// 业务作用：固定 PostScript 的五组原生词表及所有样式，旧规则不能继续向新输入发布。
    /// 参数说明:
    /// - language: 当前实际打开的语言定义。
    /// - deadline: 词表准备和后续扫描共享的截止。
    /// 返回：完整有序规则，来源或容量不符时为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1", "type2", "type3"],
            styleIDs: 0...15,
            comparisonBytes: 99,
            deadline: deadline
        )
    }

    /// 业务作用：用固定正文识别 PostScript 的词表、连续字面与折叠标记，不将视口片段误认作文件尾。
    /// 参数说明:
    /// - bytes: 当前完整物理行的原始 UTF-8。
    /// - bodyEnd: 正文在物理结束符前的末端。
    /// - initial: 同一来源上一个物理行的末态。
    /// - rules: 当前完整词表和样式。
    /// - budget: 词元、匹配及发布共同使用的额度。
    /// 返回：完整原字节类别与延续状态，边界或额度失效时整份拒绝。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: PostScriptLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [PostScriptStyle], ending: PostScriptLexicalState) {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, bodyEnd: bodyEnd, initial: initial, rules: rules, budget: budget)
        let limit = bytes.count + (bodyEnd == bytes.count ? 1 : 0)
        while scanner.cursor < limit {
            try scanner.budget.consume()
            try scanner.step()
        }
        scanner.setStyle(scanner.state.style)
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：在实际原字节位置读取完整标量，区分扫描读头与文件末端哨兵。
    /// 参数说明:
    /// - offset: 当前物理行中的已确认原字节位置。
    /// 返回：实际标量及其 UTF-8 宽度，源文件末端返回一个零值哨兵。
    func scalar(at offset: Int) -> (value: UInt32, width: Int) {
        guard offset < bytes.count else {
            return (0, 1)
        }
        let leading = bytes[offset]
        guard leading >= 128 else {
            return (UInt32(leading), 1)
        }
        let width = leading < 224 ? 2 : leading < 240 ? 3 : 4
        var value = UInt32(leading & (127 >> width))
        for continuation in 1..<width {
            value = value << 6 | UInt32(bytes[offset + continuation] & 63)
        }
        return (value, width)
    }

    /// 业务作用：先发布已确定的原字节样式，再进入新的词法类别。
    /// 参数说明:
    /// - style: 当前读头将开始使用的已确认样式。
    /// 返回：仅更新实际原字节区间，末端哨兵不进入样式输出。
    mutating func setStyle(_ style: PostScriptStyle) {
        let end = min(cursor, bytes.count)
        for offset in segment..<end {
            styles[offset] = state.style
        }
        segment = end
        state.style = style
    }

    /// 业务作用：只给原生规则指出的第一个不合规字节附加独立颜色，余下 UTF-8 原字节沿用当前字面。
    /// 参数说明: 无。
    /// 返回：发布错误字节及前面完整类别，源文件末端哨兵保持无样式。
    mutating func markBadByte() {
        setStyle(state.style)
        if cursor < bytes.count {
            styles[cursor] = .badStringByte
            segment = cursor + 1
        }
    }

    /// 业务作用：按 PostScript 制表与实际文件结束符定义识别词元边界。
    /// 参数说明:
    /// - value: 当前完整原始标量。
    /// 返回：属于原生白空字符时为真，真实 NUL 属于该集合。
    static func isWhite(_ value: UInt32) -> Bool {
        value == 32 || (9...10).contains(value) || value == 12 || value == 13 || value == 0
    }

    private static let separate = Set("[]{}/<>()%".utf8.map(UInt32.init))

    /// 业务作用：识别能够独立开始下一 PostScript 词元的原标点和空白。
    /// 参数说明:
    /// - value: 当前完整标量。
    /// 返回：前一个名称、数值或引用在此边界结束时为真。
    static func isBoundary(_ value: UInt32) -> Bool {
        separate.contains(value) || isWhite(value)
    }

    /// 业务作用：按实际十六进制和有界进制规则验证数字附加字符。
    /// 参数说明:
    /// - value: 当前待确认的原标量。
    /// - radix: 数字已得到确认的进制。
    /// 返回：按原生 ASCII 字符范围确认能归入该数字。
    static func isDigit(_ value: UInt32, radix: Int = 10) -> Bool {
        if (48...57).contains(value) {
            return Int(value - 48) < radix
        }
        let lower = value | 32
        return (97...122).contains(lower) && Int(lower - 97) + 10 < radix
    }
}
