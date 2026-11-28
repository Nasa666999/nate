import NateCore

enum ForthStyle: UInt8, NativeByteStyle {
    case plain = 0
    case lineComment = 1
    case blockComment = 2
    case identifier = 3
    case control = 4
    case keyword = 5
    case definition = 6
    case prewordOne = 7
    case prewordTwo = 8
    case number = 9
    case string = 10
    case locals = 11

    /// 业务作用：提供 Forth 原生数字类别对应的主题和括号结构身份。
    /// 参数说明: 无。
    /// 返回：注释与双引号字面独立设为不透明，其它类别保留原生资源样式。
    var kind: SyntaxKind {
        switch self {
        case .lineComment, .blockComment:
            return .comment
        case .control, .keyword, .definition, .prewordOne, .prewordTwo:
            return .keyword
        case .number:
            return .number
        case .string:
            return .string
        case .plain, .identifier, .locals:
            return .text
        }
    }
}

enum ForthMode: Equatable, Sendable {
    case plain
    case lineComment
    case blockComment
    case word
    case number
    case literal
    case locals
    case definitionGap
    case definitionWord

    /// 业务作用：定义前空白和定义名称在词法中独立传播，对外产生同一原生定义样式。
    /// 参数说明: 无。
    /// 返回：当前活动语境已经确认的数字样式。
    var style: ForthStyle {
        switch self {
        case .plain:
            return .plain
        case .lineComment:
            return .lineComment
        case .blockComment:
            return .blockComment
        case .word:
            return .identifier
        case .number:
            return .number
        case .literal:
            return .string
        case .locals:
            return .locals
        case .definitionGap, .definitionWord:
            return .definition
        }
    }
}

struct ForthScanner: NativeRowLexer {
    static let identifier = "forth"
    static let initial = ForthMode.plain

    private static let wordStyles: [ForthStyle] = [
        .control, .keyword, .definition, .prewordOne, .prewordTwo, .string,
    ]
    let bytes: [UInt8]
    let bodyEnd: Int
    let rules: NativeOrderedWordRules
    var budget: ANSILexingBudget
    var mode: ForthMode
    private var cursor = 0
    private var start = 0

    /// 业务作用：Forth 一次完整处理真实物理行，保留跨行块注释、局部变量、定义前缀及字面状态。
    /// 参数说明:
    /// - bytes: 当前物理行包含实际换行符的完整原字节。
    /// - bodyEnd: 结束符之前的原字节偏移。
    /// - initial: 由同一正文前一行确认的活动模式。
    /// - rules: 当前语言的六组有序名称及完整样式。
    /// - budget: 当前轮正文准备、扫描和样式发布的共同额度。
    /// 返回：完整行各个原字节的样式及下一行可延续的模式；预算失效时不得发布部分结果。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: ForthMode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [ForthStyle], ending: ForthMode) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, bodyEnd: bodyEnd, rules: rules, budget: budget, mode: initial)
        let styles = try scanner.scan()
        budget = scanner.budget
        return (styles, scanner.mode)
    }

    /// 业务作用：原生 Forth 候选只有在实际空白到来时才允许查询词表，正文结束按原始哨兵收束。
    /// 参数说明: 无。
    /// 返回：有序的完整原字节样式，所有词元各自提交一次。
    private mutating func scan() throws -> [ForthStyle] {
        var styles: [ForthStyle] = []
        styles.reserveCapacity(bytes.count)
        while cursor < bytes.count {
            try budget.consume()
            let byte = bytes[cursor]
            switch mode {
            case .lineComment:
                if cursor == bodyEnd {
                    try change(to: .plain, styles: &styles)
                }
            case .blockComment, .literal, .locals:
                let closer: UInt8 = mode == .blockComment ? 41 : mode == .literal ? 34 : 125
                if byte == closer {
                    cursor += 1
                    try change(to: .plain, styles: &styles)
                }
            case .word, .number:
                if Self.space(byte) {
                    let group = try rules.matchingGroup(for: bytes[start..<cursor], budget: &budget)
                    let style = group.map { Self.wordStyles[$0] } ?? mode.style
                    try change(to: style == .string ? .literal : .plain, previous: style, styles: &styles)
                }
                else if mode == .number, !Self.numberPart(byte) {
                    // 数字前缀也能开头为名称，必须将整个尚未提交的原始词元一并归入名称。
                    mode = .word
                }
            case .definitionGap:
                if !Self.space(byte) {
                    mode = .definitionWord
                }
            case .definitionWord:
                if Self.space(byte) {
                    try change(to: .plain, styles: &styles)
                }
            case .plain:
                break
            }
            if mode == .plain, cursor < bytes.count {
                let next = opening()
                if next != .plain {
                    try change(to: next, styles: &styles)
                    if bytes[cursor] == 59, next == .definitionWord {
                        cursor += 1
                        try change(to: .plain, styles: &styles)
                    }
                }
            }
            if cursor < bytes.count {
                cursor += 1
                while cursor < bytes.count, bytes[cursor] & 0xC0 == 0x80 {
                    try budget.consume()
                    cursor += 1
                }
            }
        }
        if mode == .number, bodyEnd == bytes.count {
            // 真实 EOF 哨兵没有词表空白资格，候选数字与其它未结束名称同样保持标识符身份。
            mode = .word
        }
        try change(to: mode, styles: &styles)
        try budget.check()
        return styles
    }

    /// 业务作用：根据前后实际空白区分 Forth 注释、定义、数字前缀和可包含协议符号的名称。
    /// 参数说明: 无。
    /// 返回：真实的起始模式，没有合法开头时使用默认样式。
    private func opening() -> ForthMode {
        let byte = bytes[cursor]
        let next = cursor + 1 < bytes.count ? bytes[cursor + 1] : 0
        let previousIsSpace = cursor == 0 || Self.space(bytes[cursor - 1])
        if byte == 92, previousIsSpace, Self.space(next) {
            return .lineComment
        }
        if byte == 40, previousIsSpace, cursor == bodyEnd || Self.space(next) {
            return .blockComment
        }
        if Self.hex(byte)
            || [36, 45, 46].contains(byte) && Self.hex(next)
            || byte == 37 && (next == 48 || next == 49)
        {
            return .number
        }
        if Self.wordStart(byte) {
            return .word
        }
        if byte == 123 {
            return .locals
        }
        if byte == 58, Self.space(next) {
            return .definitionGap
        }
        if byte == 59, previousIsSpace, cursor == bodyEnd || Self.space(next) {
            return .definitionWord
        }
        return .plain
    }

    /// 业务作用：完成当前原生词元后才切换下一语境，相邻分类不能重复覆盖原始字节。
    /// 参数说明:
    /// - next: 当前完整范围交付后的活动词法模式。
    /// - previous: 可选的词表实际样式，缺席时沿活动词元样式。
    /// - styles: 本轮尚未发布的候选原字节列表。
    /// 返回：当前模式从真实端点变更，步骤耗尽时整行拒绝。
    private mutating func change(
        to next: ForthMode,
        previous: ForthStyle? = nil,
        styles: inout [ForthStyle]
    ) throws {
        let style = previous ?? mode.style
        for _ in start..<cursor {
            try budget.consume()
            styles.append(style)
        }
        start = cursor
        mode = next
    }

    /// 业务作用：限定 Forth 原生终止空白，Unicode 空白保留为当前词元原字节。
    /// 参数说明:
    /// - byte: 参与分隔的原始单字节。
    /// 返回：原生 ASCII 空白边界时为真。
    private static func space(_ byte: UInt8) -> Bool {
        byte == 32 || (9...13).contains(byte)
    }

    /// 业务作用：判断可以开启数字或在候选数字中继续的 ASCII 十六进制字形。
    /// 参数说明:
    /// - byte: 数字候选的待判断字节。
    /// 返回：十六进制字形时为真。
    private static func hex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    /// 业务作用：数字内部可保留规范中同时用于标点或数值的句点。
    /// 参数说明:
    /// - byte: 数字前缀之后的待判断字节。
    /// 返回：仍可能属于数字候选时为真。
    private static func numberPart(_ byte: UInt8) -> Bool {
        hex(byte) || byte == 46
    }

    /// 业务作用：从语言标准中的符号和 ASCII 字母辨认可作为名称开头的原字节。
    /// 参数说明:
    /// - byte: 当前默认模式下获取的原始字节。
    /// 返回：拥有符号或 ASCII 名称资格时为真。
    private static func wordStart(_ byte: UInt8) -> Bool {
        if (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) {
            return true
        }
        switch byte {
        case 33, 35, 39, 40, 42, 43, 44, 45, 46, 47, 60, 61, 62, 63, 64, 91, 92, 93, 95:
            return true
        default:
            return false
        }
    }
}
