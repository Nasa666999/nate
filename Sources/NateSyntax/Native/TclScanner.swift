import NateCore

struct TclScanner: NativeRowLexer {
    static let identifier = "tcl"
    static let initial = TclState()
    private static let commandStyles: [TclStyle] = [.command, .itclCommand, .tkKeyword, .tkCommand]
    private static let userStyles: [TclStyle] = [.user1, .user2, .user3, .user4]

    private let bytes: [UInt8]
    private let lineEnd: Int
    private let beforeLine: UInt8
    private let rules: NativeOrderedWordRules
    private var state: TclState
    private var budget: ANSILexingBudget
    private var styles: [TclStyle]
    private var start = 0
    private var cursor = 0
    private var previous: UInt32
    private var level: Int?

    /// 业务作用：固定 Tcl、iTcl、Tk、展开与四组用户词表的优先级。
    /// 参数说明:
    /// - language: 当前文档实际采用的 Tcl 语言定义。
    /// - deadline: 原生词表验证和扫描共用的截止。
    /// 返回：语言和全部数字样式完备时提供配置，否则为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "type1", "instre2", "type2", "type3", "type4", "type5", "type6", "type7"],
            styleIDs: 0...21,
            deadline: deadline
        )
    }

    /// 业务作用：从固定原文获得同一物理行的完整分类和可继续传播的状态。
    /// 参数说明:
    /// - tree: 本次分析固定的不可变正文。
    /// - start: 当前物理行的真实起点。
    /// - initial: 同一固定正文上一段的原生状态。
    /// - rules: 当前语言的完整词表与样式。
    /// - budget: 源字节、词法及投影共用的额度。
    /// 返回：完整物理行的原字节和样式；超出容量或截止时抛错。
    static func preparedRow(
        in tree: PieceTree,
        at start: Int,
        initial: TclState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [TclStyle], ending: TclState) {
        let row = try classifiedRow(in: tree, at: start, initial: initial, rules: rules, budget: &budget)
        return (row.range, row.bytes, row.styles, row.ending)
    }

    /// 业务作用：使着色和折叠共享原生读头对同一物理行的解释，包括实际文件末端。
    /// 参数说明:
    /// - tree: 同一冻结正文。
    /// - start: 要读取的行首，末尾空行允许与真实文件末端重合。
    /// - initial: 结合真实前置分隔符的传播状态。
    /// - rules: 固定语言词法规则。
    /// - budget: 解析各区间共用的工作额度。
    /// 返回：物理行范围、原字节、着色及可选层级数据。来源或预算无法成立时抛错。
    static func classifiedRow(
        in tree: PieceTree,
        at start: Int,
        initial: TclState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [TclStyle], ending: TclState, level: Int?) {
        try budget.check()
        let currentLine = tree.lineNumber(at: start)
        let range = tree.lineRange(currentLine)
        guard range.lower == start, range.count <= 1_048_576 else {
            throw NateError.message("Tcl 原生着色需要完整物理行首，且单行最多 1 MiB。")
        }
        let bytes = tree.bytes(in: range)
        let physicalEnd = tree.lineRange(currentLine, includeEnding: false).upper < range.upper
        let result = try run(
            bytes,
            lineEnd: physicalEnd ? bytes.count - 1 : bytes.count,
            previous: tree.byte(at: start - 1) ?? 0,
            documentStart: start == 0,
            initial: initial,
            rules: rules,
            budget: &budget
        )
        return (range, bytes, result.styles, result.ending, result.level)
    }

    /// 业务作用：为完整行的按需词法调用使用同一原生着色规则。
    /// 参数说明:
    /// - bytes: 不经转换的物理行 UTF-8 字节。
    /// - bodyEnd: 新行结束符之前的字节位置。
    /// - initial: 上一段真实来源中的继续状态。
    /// - rules: 当前原生词法规则。
    /// - budget: 匹配、前向与投影共享的额度。
    /// 返回：完整原字节样式及后继状态；边界无效、取消或超时均抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: TclState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [TclStyle], ending: TclState) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        let result = try run(
            bytes,
            lineEnd: bodyEnd < bytes.count ? bytes.count - 1 : bytes.count,
            previous: 0,
            documentStart: true,
            initial: initial,
            rules: rules,
            budget: &budget
        )
        return (result.styles, result.ending)
    }

    /// 业务作用：在固定原文及共享额度内完成着色和折叠证据的同次处理。
    /// 参数说明:
    /// - bytes: 已验证的完整 UTF-8 行。
    /// - lineEnd: 真实物理结束符或文件末端的字节位置。
    /// - previous: 紧邻前置物理行的原字节。
    /// - documentStart: 当前物理行是否处于固定正文起点。
    /// - initial: 已确认的传播状态。
    /// - rules: 当前原生规则和样式。
    /// - budget: 工作、读头推进与发布共用的额度。
    /// 返回：完整物理行输出，源工作额度失效时不发送部分词法证据。
    private static func run(
        _ bytes: [UInt8],
        lineEnd: Int,
        previous: UInt8,
        documentStart: Bool,
        initial: TclState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [TclStyle], ending: TclState, level: Int?) {
        var scanner = Self(
            bytes: bytes,
            lineEnd: lineEnd,
            beforeLine: previous,
            rules: rules,
            state: initial,
            budget: budget,
            styles: Array(repeating: .plain, count: bytes.count),
            previous: UInt32(previous),
            level: documentStart ? 9216 : 1024
        )
        try scanner.classify()
        try scanner.setStyle(scanner.state.style)
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.state, scanner.level)
    }

    /// 业务作用：按原生读头处理命令位置、反斜杠、字面和变量替换，分别保留物理行的实际末端。
    /// 参数说明: 无。
    /// 返回：推进至实际行末；共同额度失效时抛错。
    private mutating func classify() throws {
        while cursor <= lineEnd {
            try budget.consume()
            let character = TclCharacter.read(bytes, at: cursor)
            let value = character.value
            let following = TclCharacter.read(bytes, at: cursor + character.width).value
            if value == 13 && following == 10 {
                advance(character)
                continue
            }
            try continueLine(for: value, following: following)
            if state.bracedName {
                if value == 125 {
                    state.bracedName = false
                    try setStyle(.operation)
                    try consumeAndSet(.plain)
                    continue
                }
                try setStyle(.bracedName)
                if cursor != lineEnd {
                    advance(character)
                    continue
                }
            }
            else if state.style == .plain || state.style == .operation {
                state.expectedCommand =
                    state.expectedCommand
                    && (TclCharacter.isSpace(value) || TclCharacter.isWordStart(value) || value == 35)
            }
            else if state.style == .substitution {
                switch value {
                case 40:
                    state.substitutionParenthesis = true
                    try setStyle(.operation)
                    try consumeAndSet(.substitution)
                    advance(TclCharacter.read(bytes, at: cursor))
                    continue
                case 41:
                    state.substitutionParenthesis = false
                    try setStyle(.operation)
                    advance(character)
                    continue
                case 36:
                    advance(character)
                    continue
                case 44:
                    try setStyle(.operation)
                    if state.substitutionParenthesis {
                        try consumeAndSet(.substitution)
                    }
                    else {
                        advance(character)
                    }
                    continue
                default:
                    if !TclCharacter.isWordPart(value) {
                        try setStyle(.plain)
                        state.substitutionParenthesis = false
                    }
                }
            }
            else if !state.style.isComment && !TclCharacter.isWordPart(value) {
                if (state.style == .identifier && state.expectedCommand) || state.style == .modifier {
                    try finishWord(following: value)
                }
                else if state.style == .identifier {
                    try setStyle(.plain)
                }
            }
            if cursor == lineEnd {
                try finishLine(character)
                break
            }
            if state.escaped {
                state.escaped = false
                if value == 35 && TclCharacter.isNumberPart(following) {
                    try consumeAndSet(.number)
                    advance(TclCharacter.read(bytes, at: cursor))
                }
                else {
                    advance(character)
                }
                continue
            }
            state.escaped = value == 92
            if state.style.isComment {
                advance(character)
                continue
            }
            if cursor == 0 {
                state.visible = false
                if state.style != .quote {
                    try setStyle(.plain)
                    state.expectedCommand = TclCharacter.isWordStart(value) || TclCharacter.isSpace(value)
                }
            }
            switch state.style {
            case .number where !TclCharacter.isNumberPart(value):
                try setStyle(.plain)
            case .quote:
                if value == 34 {
                    try consumeAndSet(.plain)
                    state.visible = true
                }
                else if value == 91 || value == 93 || value == 36 {
                    try setStyle(.operation)
                    state.expectedCommand = value == 91
                    try consumeAndSet(.quote)
                }
                else {
                    advance(character)
                }
                continue
            case .operation:
                try setStyle(.plain)
            default:
                break
            }
            try beginToken(value, following: following)
            advance(TclCharacter.read(bytes, at: cursor))
        }
    }

    /// 业务作用：按前一物理行已确认的注释、引号和注释框条件恢复当前模式。
    /// 参数说明:
    /// - value: 当前物理行的首个有效原生标量。
    /// - next: 紧邻的后继原生标量。
    /// 返回：切换到可延续模式；已有区间发布超过额度时抛错。
    private mutating func continueLine(for value: UInt32, following next: UInt32) throws {
        guard state.continuing != .ordinary else {
            return
        }
        try setStyle(.plain)
        switch state.continuing {
        case .comment:
            try setStyle(.lineComment)
        case .quote:
            try setStyle(.quote)
        case .box where value == 35 || value == 32 && next == 35:
            try setStyle(.commentBox)
        default:
            break
        }
        state.continuing = .ordinary
    }

    /// 业务作用：在实际命令边界解析 Tcl 名称，用户词表覆盖普通命令组及精确展开语法。
    /// 参数说明:
    /// - following: 原词元之后的真实标量。
    /// 返回：用匹配样式结算实际字节范围，词表查询或输出超过额度时抛错。
    private mutating func finishWord(following: UInt32) throws {
        var matched = state.style
        if state.commentFold || state.expectedCommand {
            var word = bytes[start..<min(cursor, bytes.count)].prefix(99).prefix { $0 != 0 }
            if word.last == 13 {
                word = word.dropLast()
            }
            word = word.drop(while: { $0 == 58 })
            for position in Self.commandStyles.indices {
                if try rules.contains(word, in: position, budget: &budget) {
                    matched = Self.commandStyles[position]
                    break
                }
            }
            if matched == state.style, following == 125, byte(at: cursor - word.count - 1) == 123,
                try rules.contains(word, in: 4, budget: &budget)
            {
                matched = .expansion
            }
            for position in Self.userStyles.indices {
                if try rules.contains(word, in: position + 5, budget: &budget) {
                    matched = Self.userStyles[position]
                    break
                }
            }
        }
        state.style = matched
        state.expectedCommand = false
        try setStyle(.plain)
    }

    /// 业务作用：在真实命令或表达式中识别标量、注释和替换边界。
    /// 参数说明:
    /// - value: 当前原文标量。
    /// - next: 紧邻后继标量。
    /// 返回：更新模式及结构深度；配额耗尽时抛错。
    private mutating func beginToken(_ value: UInt32, following next: UInt32) throws {
        if value == 35 {
            if state.visible {
                if state.expectedCommand {
                    try setStyle(.commandComment)
                }
            }
            else {
                try setStyle(.lineComment)
                if next == 126 {
                    try setStyle(.blockComment)
                }
                if cursor == 0 && (next == 35 || next == 45) {
                    try setStyle(.commentBox)
                }
            }
        }
        if !TclCharacter.isSpace(value) {
            state.visible = true
        }
        if value == 92 {
            state.escaped = true
            return
        }
        guard state.style == .plain else {
            return
        }
        if TclCharacter.isWordStart(value) {
            try setStyle(.identifier)
        }
        else if TclCharacter.isDigit(value) && !TclCharacter.isWordPart(previous) {
            try setStyle(.number)
        }
        else {
            switch value {
            case 34:
                try setStyle(.quote)
            case 123, 125:
                try setStyle(.operation)
                state.expectedCommand = true
                state.foldDepth += value == 123 ? 1 : -1
            case 91, 93, 40, 41:
                if value == 91 {
                    state.expectedCommand = true
                }
                try setStyle(.operation)
            case 59:
                state.expectedCommand = true
            case 36:
                state.substitutionParenthesis = false
                if next == 123 {
                    try setStyle(.operation)
                    advance(TclCharacter.read(bytes, at: cursor))
                    try consumeAndSet(.bracedName)
                    state.bracedName = true
                }
                else {
                    try setStyle(.substitution)
                }
            case 35:
                if (TclCharacter.isSpace(previous) || TclCharacter.isOperation(previous))
                    && TclCharacter.isHex(next)
                {
                    try setStyle(.number)
                }
            case 45:
                try setStyle(TclCharacter.isDigit(next) ? .number : .modifier)
            default:
                if TclCharacter.isOperation(value) {
                    try setStyle(.operation)
                }
            }
        }
    }

    /// 业务作用：在真实物理终点建立上一层和后继层的折叠证据，同时确认跨行模式。
    /// 参数说明:
    /// - character: 已到达的实际结束符或文件末端哨兵。
    /// 返回：完成行样式及可选层级；额度失效时抛错。
    private mutating func finishLine(_ character: TclCharacter) throws {
        level = state.finishFold()
        let nextStyle: TclStyle
        if state.style == .quote {
            state.continuing = .quote
            nextStyle = .quote
        }
        else if state.escaped && state.style.isComment {
            state.continuing = .comment
            nextStyle = .plain
        }
        else if state.style == .commentBox && !state.escaped {
            state.continuing = .box
            nextStyle = .commentBox
        }
        else {
            state.continuing = .ordinary
            nextStyle = .plain
        }
        advance(character)
        try setStyle(nextStyle)
        state.escaped = false
        state.previousFoldDepth = state.foldDepth
        state.visible = false
    }

    /// 业务作用：提交旧区间后移动到新原生类别，原字节始终由已知范围写入。
    /// 参数说明:
    /// - style: 读头当前位置将使用的新样式。
    /// 返回：结束先前区间并更新模式，额度耗尽时抛错。
    private mutating func setStyle(_ style: TclStyle) throws {
        let upper = min(cursor, bytes.count)
        while start < upper {
            try budget.consume()
            styles[start] = state.style
            start += 1
        }
        state.style = style
    }

    /// 业务作用：消耗一个确定分隔符后切换样式，让分隔符仍保留旧类别。
    /// 参数说明:
    /// - style: 已完成分隔符所开启的新原生样式。
    /// 返回：推进到下一真实原文位置，额度耗尽时抛错。
    private mutating func consumeAndSet(_ style: TclStyle) throws {
        advance(TclCharacter.read(bytes, at: cursor))
        try setStyle(style)
    }

    /// 业务作用：沿真实 Unicode 标量的字节宽度推进，并保留紧邻左侧证据。
    /// 参数说明:
    /// - character: 当前读头已经确认的标量。
    /// 返回：更新原字节位置和紧邻前缀。
    private mutating func advance(_ character: TclCharacter) {
        previous = character.value
        cursor += character.width
    }

    /// 业务作用：为精确展开词查询实际近邻字节；物理行前取同源结束符。
    /// 参数说明:
    /// - index: 当前行内的字节位置。
    /// 返回：原字节或原生界外查询值。
    private func byte(at index: Int) -> UInt8 {
        if index == -1 {
            return beforeLine
        }
        return (0..<bytes.count).contains(index) ? bytes[index] : 0
    }
}
