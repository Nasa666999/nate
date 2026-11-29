import NateCore

enum ErlangStyle: UInt8, NativeByteStyle {
    case plain = 0
    case comment = 1
    case variable = 2
    case number = 3
    case keyword = 4
    case string = 5
    case operation = 6
    case atom = 7
    case function = 8
    case character = 9
    case macro = 10
    case record = 11
    case preprocessor = 12
    case node = 13
    case functionComment = 14
    case moduleComment = 15
    case documentation = 16
    case documentationMacro = 17
    case quotedAtom = 18
    case quotedMacro = 19
    case quotedRecord = 20
    case quotedNode = 21
    case builtIn = 22
    case module = 23
    case attribute = 24
    case unresolved = 31

    /// 业务作用：把独立 Erlang 类别映射为编辑器主题和结构识别使用的语义。
    /// 参数说明: 无。
    /// 返回：该原生样式的主题语义。
    var kind: SyntaxKind {
        switch self {
        case .comment, .functionComment, .moduleComment, .documentation, .documentationMacro:
            return .comment
        case .number:
            return .number
        case .keyword, .preprocessor, .builtIn, .attribute, .macro, .quotedMacro:
            return .keyword
        case .string, .character, .quotedAtom, .quotedNode, .quotedRecord:
            return .string
        case .operation:
            return .punctuation
        default:
            return .text
        }
    }
}

struct ErlangScanner: NativeRowLexer {
    enum Phase: Equatable {
        case idle
        case comment
        case documentation(macro: Bool)
        case atom
        case node
        case quoted(ErlangStyle)
        case namePrefix(plain: ErlangStyle, quoted: ErlangStyle)
        case name(ErlangStyle)
        case integer
        case based
        case decimal
        case exponent
        case attribute
    }

    static let identifier = "erlang"
    static let initial = ErlangStyle.plain
    static let operations = Set("%^&*()-+=|{}[]:;<>,/?! .~\\".utf8.filter { $0 != 32 }.map(UInt32.init))

    let rules: NativeOrderedWordRules
    var budget: ANSILexingBudget
    var phase = Phase.idle
    var style: ErlangStyle
    var comment: ErlangStyle = .comment
    var commentLevelOpen = true
    var radix: Int32 = 0
    var exponentHasDigits = false
    var bytes: [UInt8] = []
    var styles: [ErlangStyle] = []
    var cursor = 0
    var segment = 0
    var bodyEnd = 0
    var previous: UInt32 = 0

    /// 业务作用：固定本次扫描的词表、原生样式和已确认的起始词法上下文。
    /// 参数说明:
    /// - style: 同一正文上一段已确认的持续样式。
    /// - rules: 此次完整词表及主题样式。
    /// - budget: 原文读取、着色与词表查询共用的额度。
    /// 返回：准备接收第一物理行的独立扫描器。
    init(style: ErlangStyle, rules: NativeOrderedWordRules, budget: ANSILexingBudget) {
        self.style = style
        self.rules = rules
        self.budget = budget
    }

    /// 业务作用：按 Erlang 实际的六列定义接入口径一致的关键字、文档和属性。
    /// 参数说明:
    /// - language: 当前实际绑定的语言定义。
    /// - deadline: 与正文分类共享的截止。
    /// 返回：完整规则；语言、词表或样式无效时为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        guard language.lexicalStyles?["31"] != nil else {
            return nil
        }
        return NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1", "type2", "type3", "type4"],
            styleIDs: 0...24,
            deadline: deadline
        )
    }

    /// 业务作用：未结算的原子或模块名称跨行时只向同一原文读取，取得闭合证据后一次提供样式。
    /// 参数说明:
    /// - tree: 当前视图使用的不可变正文。
    /// - start: 已确认的实际物理行首。
    /// - initial: 同一正文上一个已确认组留下的样式。
    /// - rules: 当前完整语言资源。
    /// - budget: 读原文、识别和发布的共用额度。
    /// 返回：完整物理行或未决词元覆盖的连续行组；来源、时限或容量失效时抛错。
    static func preparedRow(
        in tree: PieceTree,
        at start: Int,
        initial: ErlangStyle,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [ErlangStyle], ending: ErlangStyle) {
        var scanner = Self(style: initial, rules: rules, budget: budget)
        var end = start
        repeat {
            try scanner.budget.check()
            let line = tree.lineNumber(at: end)
            let range = tree.lineRange(line)
            guard range.lower == end, range.upper > end, range.upper - start <= 1_048_576 else {
                // 多行悬而未决的词元在收到完整上下文之前不能为旧物理行发布可变样式。
                throw NateError.message("Erlang 高亮需要完整物理行首，且连续词法行组最多 1 MiB。")
            }
            let contentEnd = tree.lineRange(line, includeEnding: false).upper
            end = range.upper
            try scanner.append(
                tree.bytes(in: range),
                bodyLength: contentEnd - range.lower,
                fileEnd: end == tree.byteCount && contentEnd == end
            )
        } while scanner.phase != .idle && end < tree.byteCount
        scanner.setStyle(scanner.style)
        budget = scanner.budget
        return (ByteRange(start, end), scanner.bytes, scanner.styles, scanner.style)
    }

    /// 业务作用：用固定 Erlang 规则解释已提供的完整物理行。
    /// 参数说明:
    /// - bytes: 该行完整原始 UTF-8。
    /// - bodyEnd: 第一行结束字节或文件末端的位置。
    /// - initial: 已确认的起始词法样式。
    /// - rules: 当前语言规则和样式。
    /// - budget: 全部词法工作共享的额度。
    /// 返回：完整字节样式及后继状态；非法边界或超量时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: ErlangStyle,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [ErlangStyle], ending: ErlangStyle) {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var scanner = Self(style: initial, rules: rules, budget: budget)
        try scanner.append(bytes, bodyLength: bodyEnd, fileEnd: bodyEnd == bytes.count)
        scanner.setStyle(scanner.style)
        budget = scanner.budget
        return (scanner.styles, scanner.style)
    }

    /// 业务作用：把实际物理行加入当前完整证据，真实 EOF 可结算待定词元。
    /// 参数说明:
    /// - row: 当前物理行实际原字节。
    /// - bodyLength: 排除实际行结束符的正文长度。
    /// - fileEnd: 当前结束点为真实文件末端时为真。
    /// 返回：更新已确认的词元、活动范围与读头。取消或超量时整体失败。
    mutating func append(_ row: [UInt8], bodyLength: Int, fileEnd: Bool) throws {
        bodyEnd = bytes.count + bodyLength
        try budget.check()
        bytes.append(contentsOf: row)
        styles.append(contentsOf: repeatElement(.plain, count: row.count))
        let end = bytes.count + (fileEnd ? 1 : 0)
        while cursor < end {
            try budget.consume()
            if phase == .idle {
                advanceFixedStyle()
            }
            else {
                try advanceCandidate()
            }
            if cursor < end {
                if style == .plain {
                    enter()
                }
                advance()
            }
        }
    }

    /// 业务作用：在已确认的 UTF-8 读头上取当下及后继完整标量，词法不会读取半个字。
    /// 参数说明:
    /// - position: 已知标量边界或文件末端。
    /// 返回：原始标量及 UTF-8 宽度，文件外位置使用零值。
    func scalar(at position: Int) -> (value: UInt32, width: Int) {
        guard position < bytes.count else {
            return (0, 1)
        }
        let first = bytes[position]
        guard first >= 128 else {
            return (UInt32(first), 1)
        }
        let width = first < 224 ? 2 : first < 240 ? 3 : 4
        var value = UInt32(first & (127 >> width))
        for index in (position + 1)..<(position + width) {
            value = value << 6 | UInt32(bytes[index] & 63)
        }
        return (value, width)
    }

    /// 业务作用：把当前来源标量推进到完整 UTF-8 边界，并保留转义判定需要的前驱。
    /// 参数说明: 无。
    /// 返回：更新读头及前一个标量。
    mutating func advance() {
        let current = scalar(at: cursor)
        previous = current.value
        cursor += current.width
    }

    /// 业务作用：把已经确定的词元样式发布给原字节范围，再建立一个候选词元端点。
    /// 参数说明:
    /// - next: 从当前读头起开始的样式。
    /// 返回：待处理范围收束并切换样式。
    mutating func setStyle(_ next: ErlangStyle) {
        let end = min(cursor, bytes.count)
        for index in segment..<end {
            styles[index] = style
        }
        segment = end
        style = next
    }

    /// 业务作用：结束一个已分类的词元，下一个标量由默认语境重新识别。
    /// 参数说明:
    /// - result: 当前已确认词元的原生样式。
    /// 返回：该词元字节已完成着色并退出候选阶段。
    mutating func finish(_ result: ErlangStyle) {
        style = result
        setStyle(.plain)
        phase = .idle
    }

    /// 业务作用：按语法实际 ASCII 数字范围识别数值和名称。
    /// 参数说明:
    /// - scalar: 当前完整 Unicode 标量。
    /// 返回：属于 ASCII 数字时为真。
    static func digit(_ scalar: UInt32) -> Bool {
        (48...57).contains(scalar)
    }

    /// 业务作用：确认 Erlang 普通名称使用的实际 ASCII 字母。
    /// 参数说明:
    /// - scalar: 当前完整标量。
    /// 返回：大写或小写 ASCII 字母为真。
    static func letter(_ scalar: UInt32) -> Bool {
        (65...90).contains(scalar) || (97...122).contains(scalar)
    }

    /// 业务作用：以 Erlang 原生名称字符界定单词的位置。
    /// 参数说明:
    /// - scalar: 当前完整标量。
    /// 返回：普通名称允许继续消费时为真。
    static func word(_ scalar: UInt32) -> Bool {
        letter(scalar) || digit(scalar) || scalar == 95
    }

    /// 业务作用：用当前完整候选原字节查询独立 Erlang 词表。
    /// 参数说明:
    /// - group: 当前词法上下文授权的词表位置。
    /// 返回：候选精确匹配或原生前缀匹配时为真，超过额度时抛错。
    mutating func contains(in group: Int) throws -> Bool {
        try rules.contains(bytes[segment..<min(cursor, bytes.count)], in: group, budget: &budget)
    }
}
