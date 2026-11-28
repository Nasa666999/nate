import NateCore

enum Gui4CliStyle: UInt8, NativeByteStyle {
    case plain = 0
    case lineComment = 1
    case blockComment = 2
    case global = 3
    case event = 4
    case attribute = 5
    case control = 6
    case command = 7
    case string = 8
    case operation = 9
    case literalEscape = 10

    /// 业务作用：字符串转义保留原生操作符颜色，转义中的括号仍归于字面。
    /// 参数说明: 无。
    /// 返回：原生主题样式编号。字面转义映射到操作符编号。
    var paletteID: UInt8 {
        self == .literalEscape ? Self.operation.rawValue : rawValue
    }

    /// 业务作用：内部命令保持独立主题角色，注释及字面不会被当作通用代码结构。
    /// 参数说明: 无。
    /// 返回：原生主题、括号与文本服务共同使用的词元类别。
    var kind: SyntaxKind {
        switch self {
        case .lineComment, .blockComment:
            return .comment
        case .string, .literalEscape:
            return .string
        case .global, .event, .attribute, .control, .command:
            return .keyword
        case .operation:
            return .punctuation
        case .plain:
            return .text
        }
    }
}

struct Gui4CliState: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case plain
        case lineComment
        case blockComment
        case literal(UInt8)

        /// 业务作用：连续物理行使用真实活动上下文，以保留不同引号和注释的原字节样式。
        /// 参数说明: 无。
        /// 返回：当前未遇到更高优先级词元时的原生类别。
        var style: Gui4CliStyle {
            switch self {
            case .plain: .plain
            case .lineComment: .lineComment
            case .blockComment: .blockComment
            case .literal: .string
            }
        }

        /// 业务作用：只有非注释正文可识别实际引号和转义。
        /// 参数说明: 无。
        /// 返回：当前位于任一原生注释时为真。
        var isComment: Bool {
            self == .lineComment || self == .blockComment
        }
    }

    var mode = Mode.plain
    var seeksCommand = true
}

struct Gui4CliScanner: NativeRowLexer {
    static let identifier = "gui4cli"
    static let initial = Gui4CliState()
    private static let commandTerminators = Set("*/-+()=%[]<>,;:".utf8)
    private static let operators = Set("+-=!<>&|$".utf8)
    private static let orderedStyles: [Gui4CliStyle] = [.global, .attribute, .control, .command, .event]
    private static let commandBytes = 499

    private let bytes: [UInt8]
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var state: Gui4CliState
    private var cursor = 0

    /// 业务作用：固定原生词表的实际优先级，使着色与事件折叠使用同一份规则。
    /// 参数说明:
    /// - language: 当前选择的完整 Gui4Cli 资源。
    /// - deadline: 词表配置和原文扫描共用的截止。
    /// 返回：原生五个词表和十类样式均有效时提供规则，否则为空。
    static func configured(
        _ language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) -> NativeOrderedWordRules? {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "type1", "type2", "type3", "instre2"],
            styleIDs: 0...9,
            comparisonBytes: commandBytes,
            deadline: deadline
        )
    }

    /// 业务作用：扫描真实物理行，按分号、实际换行及注释状态传播下一命令的起点资格。
    /// 参数说明:
    /// - bytes: 当前完整物理行及原始结束符。
    /// - bodyEnd: 结束符之前的原字节端点。
    /// - initial: 同一原文先前已确认的连续状态。
    /// - rules: 本轮固定的内部词表和原生样式。
    /// - budget: 词表查询、字形分类与结果投影的共同额度。
    /// 返回：全部原字节的实际样式及下一行状态，范围无效或额度耗尽时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: Gui4CliState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [Gui4CliStyle], ending: Gui4CliState) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, rules: rules, budget: budget, state: initial)
        var styles: [Gui4CliStyle] = []
        styles.reserveCapacity(bytes.count)
        while scanner.cursor < bytes.count {
            let begin = scanner.cursor
            let style = try scanner.token()
            styles.append(contentsOf: repeatElement(style, count: scanner.cursor - begin))
        }
        try scanner.budget.check()
        budget = scanner.budget
        return (styles, scanner.state)
    }

    /// 业务作用：只有实际命令起点才查词表，其它位置按注释、引号、转义和物理行规则解释。
    /// 参数说明: 无。
    /// 返回：当前推进范围的完整原生类别；预算失效时抛错。
    private mutating func token() throws -> Gui4CliStyle {
        let first = bytes[cursor]
        if state.seeksCommand {
            if Self.isSpace(first) {
                _ = try takeScalar()
                return state.mode.style
            }
            state.seeksCommand = false
            if Self.canStartCommand(first) {
                return try command()
            }
        }
        _ = try takeScalar()
        let next = cursor < bytes.count ? bytes[cursor] : 0
        switch first {
        case 47 where state.mode != .blockComment && state.mode.style != .string:
            if next == 47 || next == 42 {
                _ = try takeScalar()
                state.mode = next == 47 ? .lineComment : .blockComment
            }
            return state.mode.style
        case 42 where state.mode == .blockComment && next == 47:
            _ = try takeScalar()
            state.mode = .plain
            return .blockComment
        case 34, 39:
            if state.mode == .plain {
                state.mode = .literal(first)
                return .string
            }
            if state.mode == .literal(first) {
                state.mode = .plain
                return .string
            }
            return state.mode.style
        case 59 where state.mode == .plain:
            state.seeksCommand = true
            return .operation
        case 92 where !state.mode.isComment:
            // 转义消耗下一个完整原字符。若下一个实际字符是结束符，常规命令起点规则不重复处理它。
            _ = try takeScalar()
            return state.mode.style == .string ? .literalEscape : .operation
        case 10, 13:
            let active = state.mode.style
            if state.mode == .lineComment {
                state.mode = .plain
            }
            else if state.mode != .blockComment {
                state.seeksCommand = true
            }
            return active
        case let value where state.mode == .plain && Self.operators.contains(value):
            return .operation
        default:
            return state.mode.style
        }
    }

    /// 业务作用：以原生有界名称和 ASCII 大写比较识别命令，保留常量、事件和属性的实际优先级。
    /// 参数说明: 无。
    /// 返回：初始命令词及有效范围的样式，未匹配时作为普通正文。
    private mutating func command() throws -> Gui4CliStyle {
        var spelling: [UInt8] = []
        while cursor < bytes.count, spelling.count < Self.commandBytes {
            let next = bytes[cursor]
            guard !Self.isSpace(next), !Self.commandTerminators.contains(next) else {
                break
            }
            // 原生命令词表使用单字节比较缓冲区，呈现范围仍完整覆盖原始 Unicode 字符。
            let byte = UInt8(truncatingIfNeeded: try takeScalar())
            spelling.append((97...122).contains(byte) ? byte - 32 : byte)
        }
        state.mode = .plain
        for (group, style) in Self.orderedStyles.enumerated() {
            if try rules.contains(spelling[...], in: group, budget: &budget) {
                return style
            }
        }
        return .plain
    }

    /// 业务作用：按原始标量推进词法状态，转义和查词不会拆开实际 UTF-8。
    /// 参数说明: 无。
    /// 返回：当前标量及更新后的实际位置，行末为零，失去额度则抛错。
    private mutating func takeScalar() throws -> UInt32 {
        guard cursor < bytes.count else {
            return 0
        }
        try budget.consume()
        let first = bytes[cursor]
        cursor += 1
        guard first >= 128 else {
            return UInt32(first)
        }
        let mask: UInt8 = first < 224 ? 31 : first < 240 ? 15 : 7
        var scalar = UInt32(first & mask)
        while cursor < bytes.count, bytes[cursor] & 0xC0 == 0x80 {
            scalar = scalar << 6 | UInt32(bytes[cursor] & 63)
            cursor += 1
        }
        return scalar
    }

    /// 业务作用：首个命令仅跳过原生认可的水平空白和物理结束符。
    /// 参数说明:
    /// - byte: 当前原字节候选。
    /// 返回：空格、真实 Tab、CR 或 LF 时为真。
    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }

    /// 业务作用：只有原生名称起始字符允许查词，以免将注释、符号或真实引号当作命令。
    /// 参数说明:
    /// - byte: 首个非空白的原字节。
    /// 返回：ASCII 字母、数字、点、下划线或反斜线时为真。
    private static func canStartCommand(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || byte == 46 || byte == 92 || byte == 95
    }
}
