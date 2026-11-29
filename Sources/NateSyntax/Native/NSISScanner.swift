import NateCore

enum NSISStyle: UInt8, NativeByteStyle {
    case plain = 0
    case lineComment = 1
    case doubleQuote = 2
    case backtick = 3
    case singleQuote = 4
    case command = 5
    case variable = 6
    case label = 7
    case userKeyword = 8
    case section = 9
    case subsection = 10
    case conditional = 11
    case macro = 12
    case stringExpansion = 13
    case number = 14
    case sectionGroup = 15
    case page = 16
    case function = 17
    case blockComment = 18

    /// 业务作用：让安装脚本字面和注释参与呈现，同时从结构检测中隔离其正文。
    /// 参数说明: 无。
    /// 返回：数字样式对应的主题语义。
    var kind: SyntaxKind {
        switch self {
        case .plain:
            return .text
        case .lineComment, .blockComment:
            return .comment
        case .doubleQuote, .backtick, .singleQuote, .stringExpansion:
            return .string
        case .number:
            return .number
        case .section, .subsection, .sectionGroup, .page, .function:
            return .heading
        case .command, .variable, .label, .userKeyword, .conditional, .macro:
            return .keyword
        }
    }
}

struct NSISState: Equatable, Sendable {
    var mode = NSISStyle.plain
    var variable = false
    var braceVariable = false
    var previous: UInt8 = 0
    var penultimate: UInt8 = 0
    var hasPredecessor = false
}

struct NSISScanner: NativeRowLexer {
    static let identifier = "nsis"
    static let initial = NSISState()
    private static let groupStyles: [NSISStyle] = [.command, .variable, .label, .userKeyword]
    private static let sections: [String: NSISStyle] = [
        "!macro": .macro, "!macroend": .macro,
        "!ifdef": .conditional, "!ifndef": .conditional, "!endif": .conditional,
        "!if": .conditional, "!else": .conditional, "!ifmacrodef": .conditional, "!ifmacrondef": .conditional,
        "Section": .section, "SectionEnd": .section,
        "SubSection": .subsection, "SubSectionEnd": .subsection,
        "SectionGroup": .sectionGroup, "SectionGroupEnd": .sectionGroup,
        "PageEx": .page, "PageExEnd": .page, "Function": .function, "FunctionEnd": .function,
    ]

    private let bytes: [UInt8]
    private let lookahead: UInt8
    private let startsDocument: Bool
    private let rules: NativeOrderedWordRules
    private var state: NSISState
    private var budget: ANSILexingBudget
    private var styles: [NSISStyle]
    private var segment = 0

    /// 业务作用：固定 NSIS 四组原词表和全部原生数字样式。
    /// 参数说明:
    /// - language: 当前编辑器实际采用的 NSIS 定义。
    /// - deadline: 词表验证和正文着色共用的截止。
    /// 返回：原生规则完整时提供匹配配置，否则为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1", "type2"],
            styleIDs: 0...18,
            comparisonBytes: 99,
            deadline: deadline
        )
    }

    /// 业务作用：绑定实际物理行及紧邻右边界，避免把连续换行伪装成文件末端。
    /// 参数说明:
    /// - tree: 当前固定正文。
    /// - start: 此物理行的实际字节起点。
    /// - initial: 同一正文上一段的引号、注释与邻接状态。
    /// - rules: 本次扫描固定的 NSIS 词表和样式。
    /// - budget: 读取、分类和发布共用的工作配额。
    /// 返回：一行完整原字节与类别；来源边界或额度失效时不发布样式。
    static func preparedRow(
        in tree: PieceTree,
        at start: Int,
        initial: NSISState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [NSISStyle], ending: NSISState) {
        try budget.check()
        let range = tree.lineRange(tree.lineNumber(at: start))
        guard range.lower == start, range.upper > start, range.count <= 1_048_576 else {
            throw NateError.message("NSIS 着色需要完整物理行首，且单行最多 1 MiB。")
        }
        let bytes = tree.bytes(in: range)
        let result = try run(
            bytes,
            lookahead: tree.byte(at: range.upper) ?? 32,
            initial: initial,
            rules: rules,
            budget: &budget
        )
        return (range, bytes, result.styles, result.ending)
    }

    /// 业务作用：通过同一分类过程解释仅有当前物理行原文的请求。
    /// 参数说明:
    /// - bytes: 一条完整物理行的原始 UTF-8。
    /// - bodyEnd: 真实结束符之前的原字节端点。
    /// - initial: 同一原文之前的传播状态。
    /// - rules: 当前规则和呈现配置。
    /// - budget: 字节分类的共享额度与截止时间。
    /// 返回：此物理行的完整类别和后继状态，非法边界或额度失效时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: NSISState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [NSISStyle], ending: NSISState) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        return try run(bytes, lookahead: 32, initial: initial, rules: rules, budget: &budget)
    }

    /// 业务作用：先在隔离行建立完整字节样式，成功后才交付传播状态。
    /// 参数说明:
    /// - bytes: 当前词法行的真实 UTF-8。
    /// - lookahead: 下一物理行的第一个原字节，文件末端使用结束值。
    /// - initial: 绑定原文的前一段状态。
    /// - rules: 当前脚本确定的词表与主题样式。
    /// - budget: 原文字节和候选查询使用的共享额度。
    /// 返回：实际样式和后继状态，取消或超量时没有部分结果。
    private static func run(
        _ bytes: [UInt8],
        lookahead: UInt8,
        initial: NSISState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [NSISStyle], ending: NSISState) {
        var scanner = Self(
            bytes: bytes,
            lookahead: lookahead,
            startsDocument: !initial.hasPredecessor,
            rules: rules,
            state: initial,
            budget: budget,
            styles: Array(repeating: .plain, count: bytes.count)
        )
        for position in bytes.indices {
            try scanner.budget.consume()
            try scanner.step(at: position)
        }
        scanner.paint(through: bytes.count - 1, as: scanner.state.mode)
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：按真实字节邻接处理普通词、三类引号及两类注释。
    /// 参数说明:
    /// - position: 当前完整行内的原字节位置。
    /// 返回：完成此字节及其已确认范围的分类，查询预算失效时抛错。
    private mutating func step(at position: Int) throws {
        let byte = bytes[position]
        let next = position + 1 < bytes.count ? bytes[position + 1] : lookahead
        switch state.mode {
        case .plain:
            if byte == 59 || byte == 35 {
                paint(through: position - 1, as: .plain)
                state.mode = .lineComment
            }
            else if let quote = Self.quote(byte) {
                paint(through: position - 1, as: .plain)
                open(quote)
            }
            else if Self.wordByte(byte) || byte == 36 || byte == 33 {
                paint(through: position - 1, as: .plain)
                state.mode = .command
                if Self.digit(byte) && (Self.endOfLine(next) || next == 9 || next == 32) {
                    paint(through: position, as: .number)
                }
            }
            else if byte == 47 && next == 42 {
                paint(through: position - 1, as: .plain)
                state.mode = .blockComment
            }
        case .lineComment:
            if Self.endOfLine(next) {
                if byte == 92 {
                    // 紧邻原行尾的反斜杠保持注释传播，反斜杠自身按普通字节呈现。
                    paint(through: position - 2, as: .lineComment)
                    paint(through: position, as: .plain)
                }
                else {
                    paint(through: position, as: .lineComment)
                    state.mode = .plain
                }
            }
        case .blockComment:
            if state.previous == 42 && byte == 47 {
                paint(through: position, as: .blockComment)
                state.mode = .plain
            }
        case .doubleQuote, .backtick, .singleQuote:
            try stringBoundary(at: position, byte: byte, next: next)
        case .command:
            try commandBoundary(at: position, byte: byte, next: next)
        default:
            throw NateError.invalidRange
        }
        if state.mode == .lineComment || state.mode == .blockComment {
            paint(through: position, as: state.mode)
        }
        else if state.mode == .doubleQuote || state.mode == .backtick || state.mode == .singleQuote {
            try stringExpansion(at: position, byte: byte, next: next)
        }
        state.penultimate = state.previous
        state.previous = byte
        state.hasPredecessor = true
    }

    /// 业务作用：按开始引号的类型和当前物理行尾识别关闭或继续的字面语义。
    /// 参数说明:
    /// - position: 当前字节在此物理行的真实位置。
    /// - byte: 当前原字节。
    /// - next: 紧邻后继原字节或文件结束值。
    /// 返回：字面可明确继续时保留模式；实际结束时先着色再回到普通状态。
    private mutating func stringBoundary(at position: Int, byte: UInt8, next: UInt8) throws {
        if state.previous == 92 && state.penultimate == 36 {
            return
        }
        if Self.quote(byte) == state.mode {
            paint(through: position, as: state.mode)
            state.mode = .plain
            return
        }
        if Self.endOfLine(next) {
            if position + 1 < bytes.count, try continuesAfterWhitespace(at: position) {
                paint(through: position + 1, as: state.mode)
            }
            else {
                paint(through: position, as: state.mode)
                state.mode = .plain
            }
        }
    }

    /// 业务作用：只有位于同一物理行的真实尾随反斜杠才允许字面跨行。
    /// 参数说明:
    /// - position: 同行真实物理结束符之前的候选位置。
    /// 返回：前面的尾部空白之后存在续行字节时为真，查询预算失效时抛错。
    private mutating func continuesAfterWhitespace(at position: Int) throws -> Bool {
        var cursor = position
        let first = startsDocument ? 1 : 0
        while cursor >= first {
            try budget.consume()
            let byte = bytes[cursor]
            if byte == 92 {
                return true
            }
            guard byte == 9 || byte == 32 || Self.endOfLine(byte) else {
                return false
            }
            cursor -= 1
        }
        return false
    }

    /// 业务作用：使用可见词边界再确定普通命令的类别，紧随字面的标点仍可启动自身语义。
    /// 参数说明:
    /// - position: 当前词边界或真实词尾的位置。
    /// - byte: 此位置的原字节。
    /// - next: 物理相邻的下一原字节。
    /// 返回：按确定的词边界推进实际样式，词表查询失败时抛错。
    private mutating func commandBoundary(at position: Int, byte: UInt8, next: UInt8) throws {
        if byte == 36 || byte == 92 && [110, 114, 116].contains(next) {
            state.mode = .plain
        }
        else if byte == 125 || Self.wordByte(byte) && !Self.wordByte(next) && next != 125 {
            let mode = try classify(through: position)
            paint(through: position, as: mode)
            state.mode = .plain
        }
        else if byte != 123 && !Self.wordByte(byte) {
            if try classify(through: position - 1) == .number {
                paint(through: position - 1, as: .number)
            }
            state.mode = .plain
            if let quote = Self.quote(byte) {
                open(quote)
            }
            else if byte == 35 || byte == 59 {
                state.mode = .lineComment
            }
        }
    }

    /// 业务作用：在三个引号类型内区分已配置变量、成对美元符和明确支持的转义表达式。
    /// 参数说明:
    /// - position: 当前引号内容中的原字节位置。
    /// - byte: 当前已确认原字节。
    /// - next: 未消费的紧邻后继原字节。
    /// 返回：只有完整证据才发布变量样式，不跨越当前已验证范围。
    private mutating func stringExpansion(at position: Int, byte: UInt8, next: UInt8) throws {
        if state.variable && byte == 36 {
            state.variable = false
            return
        }
        if state.variable && byte == 92 && [110, 114, 116, 34, 39, 96].contains(next) {
            paint(through: position + 1, as: .stringExpansion)
            state.variable = false
        }
        else if state.variable && !Self.wordByte(next) {
            if try classify(through: position) == .variable {
                paint(through: position, as: .stringExpansion)
            }
            state.variable = false
        }
        else if state.braceVariable && next == 125 {
            paint(through: position + 1, as: .stringExpansion)
            state.braceVariable = false
        }
        if byte == 36 {
            paint(through: position - 1, as: state.mode)
            state.braceVariable = next == 123
            state.variable = !state.braceVariable
        }
    }

    /// 业务作用：按保留名称、原生四组词表及字面语义的原次序确认候选。
    /// 参数说明:
    /// - end: 候选的最后原字节位置，最多读取词表比较所需的 99 字节。
    /// 返回：确定的类别；无匹配或候选为空时为普通类别。
    private mutating func classify(through end: Int) throws -> NSISStyle {
        guard segment <= end, end < bytes.count else {
            return .plain
        }
        let prefix = bytes[segment...end].prefix(99)
        let word = prefix.prefix(while: { $0 != 0 })
        if let reserved = Self.sections[String(decoding: word, as: UTF8.self)] {
            return reserved
        }
        for (group, style) in Self.groupStyles.enumerated() {
            if try rules.contains(word, in: group, budget: &budget) {
                return style
            }
        }
        if word.count >= 4, word.dropFirst().first == 123, word.last == 125 {
            return .variable
        }
        if !prefix.isEmpty, prefix.allSatisfy(Self.digit) {
            return .number
        }
        return .plain
    }

    /// 业务作用：切换引号时清除上一字面未完成的变量证据。
    /// 参数说明:
    /// - quote: 当前物理字节已确认的引号类别。
    /// 返回：后续字节按这一真实引号及全新的变量状态解释。
    private mutating func open(_ quote: NSISStyle) {
        state.mode = quote
        state.variable = false
        state.braceVariable = false
    }

    /// 业务作用：只封闭尚未发布的有界行内样式范围，前向证据不能覆盖先前已确认的类别。
    /// 参数说明:
    /// - end: 当前类别最后一个真实字节位置。
    /// - style: 适用于待发布字节的原生类别。
    /// 返回：样式从下一个未发布位置连续推进；已处理端点保持原值。
    private mutating func paint(through end: Int, as style: NSISStyle) {
        let last = min(end, styles.count - 1)
        guard segment <= last else {
            return
        }
        for index in segment...last {
            styles[index] = style
        }
        segment = last + 1
    }

    /// 业务作用：识别会关闭同类字符串的三个明确分隔符。
    /// 参数说明:
    /// - byte: 当前候选原字节。
    /// 返回：对应真实引号样式，其余字节为空。
    private static func quote(_ byte: UInt8) -> NSISStyle? {
        switch byte {
        case 34:
            return .doubleQuote
        case 39:
            return .singleQuote
        case 96:
            return .backtick
        default:
            return nil
        }
    }

    /// 业务作用：确定可参与命令、标签及变量词表的原生连续字节。
    /// 参数说明:
    /// - byte: 一个完整的原始字节。
    /// 返回：仅原生 ASCII 名称允许的字节为真。
    private static func wordByte(_ byte: UInt8) -> Bool {
        byte == 46 || byte == 95 || digit(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// 业务作用：数字样式只接受 NSIS 的十进制原字节。
    /// 参数说明:
    /// - byte: 候选中的源字节。
    /// 返回：ASCII 数字为真。
    private static func digit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    /// 业务作用：原生字面和注释折返点以实际 CR 或 LF 为准。
    /// 参数说明:
    /// - byte: 当前原文的单一字节。
    /// 返回：属于物理行尾字节时为真。
    private static func endOfLine(_ byte: UInt8) -> Bool {
        byte == 13 || byte == 10
    }
}
