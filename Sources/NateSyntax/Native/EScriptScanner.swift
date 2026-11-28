import NateCore

enum EScriptStyle: UInt8, NativeByteStyle {
    case plain = 0
    case blockComment = 1
    case lineComment = 2
    case documentation = 3
    case number = 4
    case primary = 5
    case string = 6
    case operation = 7
    case identifier = 8
    case brace = 9
    case intrinsic = 10
    case control = 11

    /// 业务作用：将独立的 eScript 原生样式映射到主题与括号检测共用的基础类别。
    /// 参数说明: 无。
    /// 返回：注释和字符串保持不透明类别，其它原生数字身份仍独立保留。
    var kind: SyntaxKind {
        switch self {
        case .blockComment, .lineComment, .documentation:
            return .comment
        case .number:
            return .number
        case .primary, .intrinsic, .control:
            return .keyword
        case .string:
            return .string
        case .operation, .brace:
            return .punctuation
        case .plain, .identifier:
            return .text
        }
    }
}

struct EScriptScanner {
    let bytes: [UInt8]
    let rules: EScriptRules
    var budget: ANSILexingBudget
    var mode: EScriptStyle
    private var cursor = 0
    private var start = 0

    /// 业务作用：沿续行组保留 eScript 字面和注释，完整收束有序词表后才交付原字节样式。
    /// 参数说明:
    /// - bytes: 包含所有续行的真实原字节。
    /// - initial: 上一个完整组留下的词法状态。
    /// - rules: 当前文档已经确认的有序词表。
    /// - budget: 正文、词表查找和样式发放共用的额度。
    /// 返回：每个原字节取得一项样式，续组可承接的词法状态保留在扫描器中；额度失效时整组拒绝。
    static func scan(
        _ bytes: [UInt8],
        initial: EScriptStyle,
        rules: EScriptRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [EScriptStyle], ending: EScriptStyle) {
        var scanner = EScriptScanner(bytes: bytes, rules: rules, budget: budget, mode: initial)
        let styles = try scanner.scan()
        budget = scanner.budget
        return (styles, scanner.mode)
    }

    /// 业务作用：先处理跨物理行反斜杠，再按当前样式决定结束标记和同一原字节上的下一类样式。
    /// 参数说明: 无。
    /// 返回：完整组原字节的连续样式，所有位置只能由当前活动类别交付一次。
    private mutating func scan() throws -> [EScriptStyle] {
        var styles: [EScriptStyle] = []
        styles.reserveCapacity(bytes.count)
        while cursor < bytes.count {
            try budget.consume()
            let current = byte(at: cursor)
            let next = byte(at: cursor + 1)
            if current == 92, next == 10 || next == 13 {
                // 物理续行发生于所有样式之前，词表比较仍包含实际反斜杠及换行字节。
                cursor += next == 13 && byte(at: cursor + 2) == 10 ? 3 : 2
                continue
            }
            switch mode {
            case .operation, .brace, .number:
                try change(to: .plain, styles: &styles)
            case .identifier:
                if !Self.word(current) {
                    mode = try rules.style(for: bytes[start..<cursor], budget: &budget)
                    try change(to: .plain, styles: &styles)
                }
            case .blockComment, .documentation:
                if current == 42 && next == 47 {
                    cursor += 2
                    try change(to: .plain, styles: &styles)
                }
            case .lineComment:
                if current == 10 || current == 13 && next != 10 {
                    try change(to: .plain, styles: &styles)
                }
            case .string:
                if current == 92, next == 92 || next == 34 {
                    cursor += 1
                }
                else if current == 34 {
                    cursor += 1
                    try change(to: .plain, styles: &styles)
                }
            case .plain, .primary, .intrinsic, .control:
                break
            }
            if mode == .plain, cursor < bytes.count {
                let opening = Self.opening(byte(at: cursor), next: byte(at: cursor + 1))
                if opening != .plain {
                    try change(to: opening, styles: &styles)
                    if opening == .blockComment {
                        cursor += 1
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
        if mode == .identifier {
            // 文档结束处仍须按完整词表分类，尚未输出的活动范围没有后续正文可以改变样式。
            mode = try rules.style(for: bytes[start..<cursor], budget: &budget)
            try change(to: .plain, styles: &styles)
        }
        try change(to: mode, styles: &styles)
        try budget.check()
        return styles
    }

    /// 业务作用：向候选范围交付当前样式后才切换身份，相邻字面不会覆盖已完成的原字节。
    /// 参数说明:
    /// - next: 接下来采用的语言样式。
    /// - styles: 本组已完成的候选样式。
    /// 返回：当前活动区间被完整交付；步骤不足时拒绝整个操作。
    private mutating func change(to next: EScriptStyle, styles: inout [EScriptStyle]) throws {
        for _ in start..<cursor {
            try budget.consume()
            styles.append(mode)
        }
        start = cursor
        mode = next
    }

    /// 业务作用：接近实际区间尾部时提供用于结束当前词元的哨兵。
    /// 参数说明:
    /// - position: 本组需要读取的原字节位置。
    /// 返回：保留范围内原字节，范围外取零。
    private func byte(at position: Int) -> UInt8 {
        position < bytes.count ? bytes[position] : 0
    }

    /// 业务作用：按 eScript 的起始字节和紧邻后继识别单字节运算、字面及两类实际注释。
    /// 参数说明:
    /// - byte: 当前默认状态下尚未归类的字节。
    /// - next: 真实后继字节，范围末尾为哨兵。
    /// 返回：应开启的样式，无专用身份时沿用默认样式。
    private static func opening(_ byte: UInt8, next: UInt8) -> EScriptStyle {
        if digit(byte) || byte == 46 && digit(next) {
            return .number
        }
        if word(byte) || byte == 35 {
            return .identifier
        }
        switch byte {
        case 47 where next == 42:
            return .blockComment
        case 47 where next == 47:
            return .lineComment
        case 34:
            return .string
        case 33, 38, 42, 43, 45, 47, 58, 60, 61, 62, 63, 124:
            return .operation
        case 123, 125:
            return .brace
        default:
            return .plain
        }
    }

    /// 业务作用：名称在句点、前导标记以外的特殊字节及非 ASCII 标量前收束。
    /// 参数说明:
    /// - byte: 当前名称候选的原字节。
    /// 返回：可以作为名称的 ASCII 字母、数字或下划线时为真。
    private static func word(_ byte: UInt8) -> Bool {
        digit(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 95
    }

    /// 业务作用：数字和句点后数字只有 ASCII 十进制起始语义。
    /// 参数说明:
    /// - byte: 待判定的原字节。
    /// 返回：属于十进制数字字节时为真。
    private static func digit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }
}
