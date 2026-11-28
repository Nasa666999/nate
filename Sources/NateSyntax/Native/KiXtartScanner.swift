import NateCore

enum KiXtartStyle: UInt8, NativeByteStyle {
    case plain = 0
    case lineComment = 1
    case doubleQuoted = 2
    case singleQuoted = 3
    case number = 4
    case variable = 5
    case macro = 6
    case keyword = 7
    case function = 8
    case operation = 9
    case blockComment = 10
    case identifier = 31

    /// 业务作用：按原生类别决定主题角色，并使注释和引号内的字符对编辑结构不透明。
    /// 参数说明: 无。
    /// 返回：可供原生主题、括号和缩进共用的类别。
    var kind: SyntaxKind {
        switch self {
        case .lineComment, .blockComment:
            return .comment
        case .doubleQuoted, .singleQuoted:
            return .string
        case .number:
            return .number
        case .keyword, .function, .macro:
            return .keyword
        case .operation:
            return .punctuation
        case .variable, .plain, .identifier:
            return .text
        }
    }
}

enum KiXtartMode: Equatable, Sendable {
    case plain
    case blockComment
    case doubleQuoted
    case singleQuoted
}

struct KiXtartScanner: NativeRowLexer {
    static let identifier = "kix"
    static let initial = KiXtartMode.plain

    private let bytes: [UInt8]
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var mode: KiXtartMode
    private var cursor = 0

    /// 业务作用：扫描完整 KiXtart 物理行，跨行保持原生块注释、单引号或双引号的活动状态。
    /// 参数说明:
    /// - bytes: 完整物理行和实际行结束符的原字节。
    /// - bodyEnd: 真实结束符之前的源字节端点。
    /// - initial: 同一原文前一行确认的活动状态。
    /// - rules: 有序命令、函数及宏词表和原生样式。
    /// - budget: 词法、名称查找及投影共用的额度。
    /// 返回：全部原字节类别与下一物理行的状态。无完整行或额度失效时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: KiXtartMode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [KiXtartStyle], ending: KiXtartMode) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, rules: rules, budget: budget, mode: initial)
        var styles: [KiXtartStyle] = []
        styles.reserveCapacity(bytes.count)
        while scanner.cursor < bytes.count {
            let begin = scanner.cursor
            let style = try scanner.token(lineCommentEnd: bytes.count > bodyEnd ? bytes.count - 1 : bodyEnd)
            styles.append(contentsOf: repeatElement(style, count: scanner.cursor - begin))
        }
        try scanner.budget.check()
        budget = scanner.budget
        return (styles, scanner.mode)
    }

    /// 业务作用：按原生优先级切分完整词元，在分隔出现时才决定名称归属。
    /// 参数说明:
    /// - lineCommentEnd: 最后一个物理结束字节或真实文件末端的位置。
    /// 返回：当前位置至推进后端点的原生类别。预算耗尽时抛错。
    private mutating func token(lineCommentEnd: Int) throws -> KiXtartStyle {
        try budget.consume()
        let start = cursor
        let byte = bytes[start]
        cursor += 1
        if mode != .plain {
            cursor = start
            return try opaque()
        }
        let next = cursor < bytes.count ? bytes[cursor] : 0
        switch byte {
        case 59:
            // CRLF 的 CR 属于行注释，原生扫描在 LF 上恢复普通类别。
            while cursor < lineCommentEnd {
                try budget.consume()
                cursor += 1
            }
            return .lineComment
        case 47 where next == 42:
            mode = .blockComment
            return try opaque()
        case 34, 39:
            mode = byte == 34 ? .doubleQuoted : .singleQuoted
            return try opaque()
        case 36:
            try advance(while: Self.isWord)
            return .variable
        case 64:
            try advance(while: Self.isWord)
            // 原生名称缓冲区包含 @，宏名可比较的原始字节比普通名称少一个。
            return try matches((start + 1)..<min(cursor, start + 99), group: 2) ? .macro : .plain
        default:
            if Self.isDigit(byte) || ((byte == 46 || byte == 38) && Self.isDigit(next)) {
                try advance(while: Self.isDigit)
                return .number
            }
            if Self.isOperation(byte) {
                try advance(while: Self.isOperation)
                return .operation
            }
            if Self.isWord(byte) {
                try advance(while: Self.isWord)
                let name = start..<min(cursor, start + 99)
                if try matches(name, group: 0) {
                    return .keyword
                }
                return try matches(name, group: 1) ? .function : .identifier
            }
            return .plain
        }
    }

    /// 业务作用：只接受当前真实模式的关闭符，未关闭时将状态留给同源下一物理行。
    /// 参数说明: 无。
    /// 返回：整个遮蔽词元的真实原生类别，额度不足时抛错。
    private mutating func opaque() throws -> KiXtartStyle {
        let style: KiXtartStyle
        switch mode {
        case .blockComment:
            style = .blockComment
        case .doubleQuoted:
            style = .doubleQuoted
        case .singleQuoted:
            style = .singleQuoted
        case .plain:
            throw NateError.invalidRange
        }
        while cursor < bytes.count {
            try budget.consume()
            let byte = bytes[cursor]
            let closesBlock =
                mode == .blockComment && byte == 47 && cursor > 0 && bytes[cursor - 1] == 42
            cursor += 1
            if closesBlock || (mode == .doubleQuoted && byte == 34) || (mode == .singleQuoted && byte == 39) {
                mode = .plain
                break
            }
        }
        return style
    }

    /// 业务作用：将同类相邻原字节纳入一个完整词元，读取每一个端点前扣减共同额度。
    /// 参数说明:
    /// - accepts: 对源字节应用的原生类别判据。
    /// 返回：光标停在词元之后。额度失效时抛错。
    private mutating func advance(while accepts: (UInt8) -> Bool) throws {
        while cursor < bytes.count, accepts(bytes[cursor]) {
            try budget.consume()
            cursor += 1
        }
    }

    /// 业务作用：按原生 ASCII 小写规则比较原始有限候选，词表顺序由语法位置决定。
    /// 参数说明:
    /// - range: 原字节候选的比较范围。
    /// - group: 当前语法区域所用的确切词表。
    /// 返回：实际匹配时为真。额度失效时抛错。
    private mutating func matches(_ range: Range<Int>, group: Int) throws -> Bool {
        let spelling = bytes[range].map { byte in
            (65...90).contains(byte) ? byte + 32 : byte
        }
        return try rules.contains(spelling[...], in: group, budget: &budget)
    }

    /// 业务作用：按原生含重音字符策略判定标识符、变量和宏的连续名称字节。
    /// 参数说明:
    /// - byte: 原文中的单一未更改字节。
    /// 返回：数字、ASCII 字母、下划线及非 ASCII UTF-8 字节均可延续名称。
    private static func isWord(_ byte: UInt8) -> Bool {
        byte >= 128 || byte == 95 || isDigit(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// 业务作用：数字状态仅在 ASCII 数字上继续，类型或进制有效性由语言本身决定。
    /// 参数说明:
    /// - byte: 当前数字候选字节。
    /// 返回：原始十进制数字字符时为真。
    private static func isDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    /// 业务作用：区分 KiXtart 原生运算符与普通分隔符，保留连续操作符的整段样式。
    /// 参数说明:
    /// - byte: 当前非注释、非字面中的源字节。
    /// 返回：原生运算符组成员时为真。
    private static func isOperation(_ byte: UInt8) -> Bool {
        switch byte {
        case 38, 42, 43, 45, 47, 60, 61, 62, 124:
            return true
        default:
            return false
        }
    }
}
