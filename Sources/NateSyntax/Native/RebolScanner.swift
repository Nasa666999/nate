import Darwin
import NateCore

enum RebolStyle: UInt8, NativeByteStyle, Hashable {
    case plain = 0
    case lineComment = 1
    case blockComment = 2
    case preface = 3
    case operation = 4
    case character = 5
    case quoted = 6
    case braced = 7
    case number = 8
    case pair = 9
    case tuple = 10
    case binary = 11
    case money = 12
    case issue = 13
    case tag = 14
    case file = 15
    case email = 16
    case url = 17
    case date = 18
    case time = 19
    case identifier = 20
    case word = 21
    case wordTwo = 22
    case wordThree = 23
    case wordFour = 24
    case wordFive = 25
    case wordSix = 26
    case wordSeven = 27
    case wordEight = 28

    /// 业务作用：把原生编号同时供主题和不透明字面判定使用，按实际语法区分命令与正文文本。
    /// 参数说明: 无。
    /// 返回：通用主题类别，独立资源编号仍随每个样式段保留。
    var kind: SyntaxKind {
        switch self {
        case .lineComment, .blockComment, .preface:
            return .comment
        case .operation:
            return .punctuation
        case .character, .quoted, .braced, .binary, .tag, .file, .email, .url:
            return .string
        case .number, .pair, .tuple, .money, .issue, .date, .time:
            return .number
        case .word, .wordTwo, .wordThree, .wordFour, .wordFive, .wordSix, .wordSeven, .wordEight:
            return .keyword
        case .plain, .identifier:
            return .text
        }
    }
}

struct RebolMode: Equatable, Sendable {
    var style = RebolStyle.preface
    var braceDepth = 0
    var pendingComment = false
}

struct RebolScanner {
    private let bytes: [UInt8]
    private let rules: NativeOrderedWordRules
    private var mode: RebolMode
    private var styles: [RebolStyle]
    private var cursor = 0
    private var segment = 0
    private var dots = 0

    private static let operators = Set("+-*/<>=?".utf8.map(UInt32.init))
    private static let wordPunctuation = Set("?!.'+-*&|=_~".utf8.map(UInt32.init))
    private static let brackets = Set("()[]".utf8.map(UInt32.init))
    private static let spacedTokens: Set<RebolStyle> = [
        .operation, .character, .number, .pair, .tuple, .file, .date, .time, .money, .issue, .url, .email,
    ]
    private static let bracketBoundTokens: Set<RebolStyle> = [
        .number, .pair, .tuple, .money, .issue, .email, .url, .date, .time,
    ]

    /// 业务作用：在完整物理行上保留 REBOL 真实词元类别、跨行括号字面和待定注释前缀。
    /// 参数说明:
    /// - bytes: 同一正文内完整物理行的原字节，含实际 CR 或 LF。
    /// - atEnd: 该行到达真实文件末尾时为真。
    /// - rules: 固定的词表顺序和原生样式。
    /// - mode: 前一完整行发布的词法状态。
    /// - budget: 分类、词表匹配和样式发布共用的额度。
    /// 返回：完整每字节原生样式与可继承状态。超量或取消时抛错。
    static func scan(
        _ bytes: [UInt8],
        atEnd: Bool,
        rules: NativeOrderedWordRules,
        mode: RebolMode,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [RebolStyle], mode: RebolMode) {
        var scanner = Self(
            bytes: bytes,
            rules: rules,
            mode: mode,
            styles: Array(repeating: .plain, count: bytes.count)
        )
        try scanner.scan(atEnd: atEnd, budget: &budget)
        return (scanner.styles, scanner.mode)
    }

    /// 业务作用：按真实行末、再终止并开始类别的顺序推进，保留跨行前言和大括号正文。
    /// 参数说明:
    /// - atEnd: 当前调用是否读取真实文件结束哨兵。
    /// - budget: 本行及完整呈现的共同额度。
    /// 返回：完成原字节结算；前缀、嵌套或时间额度超限时抛错。
    private mutating func scan(atEnd: Bool, budget: inout ANSILexingBudget) throws {
        while cursor < bytes.count || atEnd && cursor == bytes.count {
            try budget.consume()
            let token = source(at: cursor)
            if cursor == bytes.count
                || cursor == bytes.count - 1 && (token.value == 10 || token.value == 13)
            {
                switch mode.style {
                case .braced, .blockComment, .binary, .preface:
                    break
                default:
                    change(to: .plain)
                }
                cursor += token.width
                continue
            }
            if Self.isSpaceOrTab(token.value), Self.spacedTokens.contains(mode.style) {
                change(to: .plain)
            }
            try classifyCurrent(token.value, next: source(at: cursor + token.width).value, budget: &budget)
            try endCurrent(budget: &budget)
            let current = source(at: cursor)
            if Self.bracketBoundTokens.contains(mode.style), Self.brackets.contains(current.value) {
                change(to: .plain)
            }
            if mode.style == .plain {
                try startToken(current.value, next: source(at: cursor + current.width).value)
            }
            cursor += source(at: cursor).width
        }
        finish()
    }

    /// 业务作用：用外观后缀重分类已有名称或数字，并按词表末组优先验证完整名称。
    /// 参数说明:
    /// - value: 当前真实标量。
    /// - next: 紧邻的下一真实标量或文件末尾哨兵。
    /// - budget: 当前完整任务的词表与词法额度。
    /// 返回：重分类完整原始词元，空间和分隔符按其自身规则继续处理。
    private mutating func classifyCurrent(
        _ value: UInt32,
        next: UInt32,
        budget: inout ANSILexingBudget
    ) throws {
        if mode.style == .identifier {
            if value == 58, next != 32 && !(9...13).contains(next) {
                mode.style = .url
            }
            else if value == 64 {
                mode.style = .email
            }
            else if value == 36 {
                mode.style = .money
            }
        }
        if mode.style == .identifier || mode.style.rawValue >= RebolStyle.word.rawValue {
            if isalnum(Int32(value)) == 0, !Self.wordPunctuation.contains(value) {
                let word = bytes[segment..<cursor]
                let prefix = word.prefix(99).prefix { $0 != 0 }
                mode.pendingComment = prefix.elementsEqual("comment".utf8) {
                    (65...90).contains($0) ? $0 + 32 == $1 : $0 == $1
                }
                if let group = try rules.matchingGroup(for: word, budget: &budget),
                    let style = RebolStyle(rawValue: RebolStyle.wordEight.rawValue - UInt8(group))
                {
                    mode.style = style
                }
                // 修饰路径仍属于当前词元，后续分隔符按完整原始拼写再次判断。
                if value != 47 {
                    change(to: .plain)
                }
            }
        }
        else if mode.style == .number {
            switch value {
            case 120:
                mode.style = .pair
            case 58:
                mode.style = .time
            case 45, 47:
                mode.style = .date
            case 46:
                dots += 1
                if dots >= 2 {
                    mode.style = .tuple
                }
            default:
                break
            }
        }
    }

    /// 业务作用：关闭真实字面并保留嵌套层次。前言只有遇到完整 REBOL 文件头才交还代码解析。
    /// 参数说明:
    /// - budget: 前言横跨空白的读取与词法步数的共同额度。
    /// 返回：更新当前类别或推进已确认的字面定界符；预算失效时抛错。
    private mutating func endCurrent(budget: inout ANSILexingBudget) throws {
        let token = source(at: cursor)
        let value = token.value
        switch mode.style {
        case .quoted, .character:
            if value == 94, source(at: cursor + token.width).value == 34 {
                cursor += token.width
                return
            }
            if value == 34 {
                cursor += token.width
                change(to: .plain)
            }
        case .braced, .blockComment:
            if value == 125 {
                mode.braceDepth -= 1
                if mode.braceDepth == 0 {
                    cursor += token.width
                    change(to: .plain)
                }
            }
            else if value == 123 {
                try pushBrace()
            }
        case .binary, .tag:
            if value == (mode.style == .binary ? 125 : 62) {
                cursor += token.width
                change(to: .plain)
            }
        case .preface:
            let signature = "rebol".utf8
            if bytes.dropFirst(cursor).prefix(signature.count).elementsEqual(
                signature,
                by: {
                    (65...90).contains($0) ? $0 + 32 == $1 : $0 == $1
                }
            ) {
                var next = cursor + signature.count
                while Self.isSpaceOrTab(UInt32(byte(at: next))) {
                    try budget.consume()
                    next += 1
                }
                if byte(at: next) == 91 {
                    change(to: .plain)
                }
            }
        default:
            break
        }
    }

    /// 业务作用：在代码区选择原生运算符、数字与各类字面开端，实际原语法优先级决定冲突。
    /// 参数说明:
    /// - value: 当前真实标量。
    /// - next: 紧随其后的完整标量。
    /// 返回：确立当前词元的起始类别；大括号层次超限时拒绝发布状态。
    private mutating func startToken(_ value: UInt32, next: UInt32) throws {
        let third = UInt32(byte(at: cursor + 2))
        if Self.isOperation(value, next, third) {
            change(to: .operation)
        }
        else if value == 35 && next == 123
            || Self.isDigit(value) && next == 35 && third == 123
            || Self.isDigit(value) && Self.isDigit(next) && third == 35 && byte(at: cursor + 3) == 123
        {
            change(to: .binary)
        }
        else if isalpha(Int32(value)) != 0
            || Self.wordPunctuation.contains(value) && (![43, 45, 46].contains(value) || !Self.isDigit(next))
        {
            change(to: .identifier)
        }
        else if Self.isDigit(value) || [43, 44, 45, 46].contains(value) {
            dots = 0
            change(to: .number)
        }
        else {
            switch value {
            case 34:
                change(to: .quoted)
            case 123:
                change(to: mode.pendingComment ? .blockComment : .braced)
                try pushBrace()
            case 59:
                change(to: .lineComment)
            case 36:
                change(to: .money)
            case 37:
                change(to: .file)
            case 60:
                change(to: .tag)
            case 35 where next == 34:
                change(to: .character)
                cursor += 1
            case 35 where next != 123:
                change(to: .issue)
            default:
                break
            }
        }
    }

    /// 业务作用：嵌套字面及块注释共享明确深度上限，过深内容拒绝部分着色。
    /// 参数说明: 无。
    /// 返回：把当前真实左大括号计入字面深度，超过 4096 层时抛错。
    private mutating func pushBrace() throws {
        guard mode.braceDepth < 4096 else {
            throw NateError.message("REBOL 字面和块注释的嵌套超过 4096 层。")
        }
        mode.braceDepth += 1
    }

    /// 业务作用：以当前状态结算完整源字节并为下一类别记录真实起点。
    /// 参数说明:
    /// - style: 当前词元之后的实际原生类别。
    /// 返回：更新尚未提交的样式与分类位置，正文保持。
    private mutating func change(to style: RebolStyle) {
        finish()
        mode.style = style
    }

    /// 业务作用：已重分类的当前词元整体使用同一原生编号，排除文件尾部哨兵。
    /// 参数说明: 无。
    /// 返回：发布至本行私有缓冲区，读取失败时仍由外层整体丢弃。
    private mutating func finish() {
        let end = min(cursor, bytes.count)
        for position in segment..<end {
            styles[position] = mode.style
        }
        segment = end
    }

    /// 业务作用：读取与 Lexilla 字节参照一致的相对字节。
    /// 参数说明:
    /// - position: 当前完整源行的相对原字节位置。
    /// 返回：真实字节，越过本行时提供 NUL 哨兵。
    private func byte(at position: Int) -> UInt8 {
        position < bytes.count ? bytes[position] : 0
    }

    /// 业务作用：局部扫描按完整 UTF-8 标量前进，原生词法不拆开源字形编码。
    /// 参数说明:
    /// - position: 同一源行内经前序步距确认的标量起点。
    /// 返回：真实标量与原字节步距，文件末尾为 NUL 哨兵。
    private func source(at position: Int) -> (value: UInt32, width: Int) {
        let first = byte(at: position)
        if first < 0x80 {
            return (UInt32(first), 1)
        }
        let width = first < 0xE0 ? 2 : (first < 0xF0 ? 3 : 4)
        var value = UInt32(first & (0x7F >> width))
        for offset in 1..<width {
            value = value << 6 | UInt32(bytes[position + offset] & 0x3F)
        }
        return (value, width)
    }

    /// 业务作用：单字符和双字符算符仅在各自末端的普通空格或真实 Tab 前取得类别。
    /// 参数说明:
    /// - first: 候选算符起点的实际标量。
    /// - second: 相邻标量。
    /// - third: 紧邻候选起点的第三个原字节。
    /// 返回：当前前缀存在完整算符时为真。
    private static func isOperation(_ first: UInt32, _ second: UInt32, _ third: UInt32) -> Bool {
        if isSpaceOrTab(second) {
            return operators.contains(first)
        }
        guard isSpaceOrTab(third) else {
            return false
        }
        switch (first, second) {
        case (42, 42), (47, 47), (60, 61), (60, 62), (62, 61), (61, 61), (61, 63), (63, 63):
            return true
        default:
            return false
        }
    }

    /// 业务作用：采用原生十进制字面起点规则。
    /// 参数说明:
    /// - value: 当前真实标量。
    /// 返回：ASCII 十进制数字时为真。
    private static func isDigit(_ value: UInt32) -> Bool {
        (48...57).contains(value)
    }

    /// 业务作用：区分普通横向空白与已独立处理的物理换行及控制字符。
    /// 参数说明:
    /// - value: 当前真实标量。
    /// 返回：原生语法承认的普通空格或 Tab 时为真。
    private static func isSpaceOrTab(_ value: UInt32) -> Bool {
        value == 32 || value == 9
    }
}
