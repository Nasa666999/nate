import NateCore

struct NimIndentationPlan {
    private static let suites: Set<String> = [
        "if", "elif", "else", "when", "while", "for", "block", "try", "except", "finally", "of", "case",
        "static", "defer",
    ]
    private static let routines: Set<String> = [
        "proc", "func", "iterator", "method", "converter", "macro", "template",
    ]
    private static let sections: Set<String> = ["let", "var", "const", "type", "using"]
    private static let types: Set<String> = ["object", "enum", "tuple", "concept"]

    private enum Terminal {
        case other
        case headerWord(String)
        case colon
        case equal
        case open
        case continuation
    }

    private var origin: ByteRange?
    private var expectedClosers = NativeIndentationDelimiters()
    private var suite = false
    private var routine = false
    private var assigned = false
    private var statements = 0
    private var alignment = NativeIndentationAlignment()

    /// 业务作用：根据 Nim 的原生代码、跨行声明和缩进级别，为每个回车目标准备完整动作。
    /// 参数说明:
    /// - snapshot: 全部输入目标共同引用的固定正文。
    /// - language: 当前实际使用的 Nim 语言定义。
    /// - ranges: 已确认原字节边界的全部替换范围。
    /// - deadline: 原文、词法、层级和发布共有的截止。
    /// - permit: 当前输入动作继续准备的资格。
    /// 返回：完整的逐范围动作。词法、额度和继续资格失效时整批抛错。
    static func actions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        let tree = snapshot.text
        var plan = Self()
        var output: [ByteRange: NewlineIndentationAction] = [:]
        try NativeIndentationSource<NimScanner>.scan(
            in: tree,
            ranges: ranges,
            rules: NimScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, tree: tree, output: &output, budget: &budget)
        }
        return output
    }

    /// 业务作用：从真实 Nim 代码推进逻辑头部，只给完成的语句头或已确认继续的表达式增加缩进。
    /// 参数说明:
    /// - row: 已按固定正文分类且不含物理结束符的当前行。
    /// - tree: 同一固定正文，供复用实际逻辑开端空白。
    /// - output: 本次输入准备中的逐范围动作。
    /// - budget: 原生词法与结构分类共用的剩余工作额度。
    /// 返回：更新词法后继的结构状态及当前目标动作；预算或括号容量失效时抛错。
    private mutating func prepare(
        _ row: NativeIndentationRow<NimScanner>,
        tree: PieceTree,
        output: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let start = row.bytes.startIndex
        let end = row.bytes.endIndex
        let indent = row.bytes.prefix { $0 == 9 || $0 == 32 }.count
        let rowPrefix = ByteRange(row.start, row.start + indent)
        let closingTargets = Set(row.targets.lazy.filter(\.isEmpty).map(\.upper))
        var closingOrigins: [Int: ByteRange] = [:]
        var index = start + indent
        var terminal = Terminal.other
        var lastCode = index
        var hasCode = false
        while index < end {
            try budget.consume()
            let byte = row.bytes[index]
            let style = row.styles[index]
            if style.isComment || byte == 9 || byte == 32 {
                index += 1
                continue
            }
            hasCode = true
            if origin == nil {
                origin = rowPrefix
            }
            terminal = .other
            if style == .keyword {
                let wordStart = index
                index += 1
                while index < end && row.styles[index] == .keyword && Self.isWordByte(row.bytes[index]) {
                    try budget.consume()
                    index += 1
                }
                if index - wordStart <= 12 && expectedClosers.isEmpty {
                    let word = String(decoding: row.bytes[wordStart..<index], as: UTF8.self)
                    terminal = accept(word)
                }
            }
            else {
                if style == .operator {
                    var closedOrigin: ByteRange?
                    terminal = try accept(
                        byte,
                        in: row,
                        at: index,
                        prefix: rowPrefix,
                        closedOrigin: &closedOrigin
                    )
                    let position = row.sourceOffset(index)
                    if let closedOrigin, closedOrigin.lower < row.start, closingTargets.contains(position) {
                        closingOrigins[position] = closedOrigin
                    }
                }
                index += 1
            }
            statements = min(2, statements + 1)
            lastCode = index
        }
        let continuation: Bool
        let change: NewlineIndentationAction
        switch terminal {
        case .open:
            continuation = true
            change = .increase
        case .colon where suite,
            .equal where routine:
            continuation = false
            change =
                try row.targets.isEmpty
                ? .inherit : alignment.action(from: rowPrefix, anchoredAt: origin, extraLevel: true, in: tree)
        case .headerWord(let word)
        where (statements == 1 && Self.sections.contains(word))
            || (assigned && Self.types.contains(word)):
            continuation = false
            change =
                try row.targets.isEmpty
                ? .inherit : alignment.action(from: rowPrefix, anchoredAt: origin, extraLevel: true, in: tree)
        case .continuation:
            continuation = true
            change = expectedClosers.isEmpty ? .increase : .inherit
        default:
            continuation = !expectedClosers.isEmpty
            change = .inherit
        }
        let pairs = try row.expandablePairs(operation: .operator, budget: &budget)
        let bodyEnd = row.sourceOffset(end)
        let remainsInComment = row.ending?.style == .blockComment || row.ending?.style == .blockDocumentation
        for target in row.targets {
            try budget.consume()
            let point = target.lower - row.start + start
            let insideComment =
                point > start && point < end
                && row.styles[point].isComment && row.styles[point - 1].isComment
            if pairs.contains(target) {
                output[target] = .expandPair
            }
            else if target.isEmpty, let closing = closingOrigins[target.lower] {
                output[target] = try alignment.action(
                    from: rowPrefix,
                    anchoredAt: closing,
                    extraLevel: false,
                    in: tree
                )
            }
            else if hasCode && point >= lastCode && target.upper <= bodyEnd && !insideComment
                && !remainsInComment
            {
                output[target] = change
            }
            else {
                output[target] = .inherit
            }
        }
        if hasCode && !continuation {
            resetStatement()
        }
    }

    /// 业务作用：识别流控分支、过程、匿名过程和声明区的真实 Nim 关键字。
    /// 参数说明:
    /// - word: 当前完整的原生关键字。
    /// 返回：当前结构终结符；更新逻辑头已取得的证据。
    private mutating func accept(_ word: String) -> Terminal {
        if statements == 0 || assigned || word == "do" {
            suite = suite || Self.suites.contains(word) || word == "do"
            routine = routine || Self.routines.contains(word)
        }
        return word == "and" || word == "or" || word == "xor" ? .continuation : .headerWord(word)
    }

    /// 业务作用：只用原生运算符判定括号配对、语句终点和真正的单字节块标记。
    /// 参数说明:
    /// - byte: 当前真实代码运算符的字节。
    /// - row: 已确认样式的完整物理行。
    /// - index: 当前字节在同一行切片中的位置。
    /// - prefix: 当前开端真实物理行的原始水平空白。
    /// - closedOrigin: 当前闭合端成功配对时记录实际开端行的空白。
    /// 返回：本字节的结构终结符；超过 4096 层括号时抛错。
    private mutating func accept(
        _ byte: UInt8,
        in row: NativeIndentationRow<NimScanner>,
        at index: Int,
        prefix: ByteRange,
        closedOrigin: inout ByteRange?
    ) throws -> Terminal {
        switch byte {
        case 40, 91, 123:
            try expectedClosers.open(byte, at: prefix, languageName: "Nim")
            return .open
        case 41, 93, 125:
            closedOrigin = expectedClosers.close(byte)
        case 58, 61:
            let hasPrefix =
                index > row.bytes.startIndex
                && row.styles[index - 1] == .operator && Self.isOperatorByte(row.bytes[index - 1])
            let hasSuffix =
                index + 1 < row.bytes.endIndex
                && row.styles[index + 1] == .operator && Self.isOperatorByte(row.bytes[index + 1])
            if !hasPrefix && !hasSuffix && expectedClosers.isEmpty {
                if byte == 58 {
                    return .colon
                }
                assigned = true
                return .equal
            }
        case 44:
            return .continuation
        default:
            if Self.isOperatorByte(byte) {
                return .continuation
            }
        }
        return .other
    }

    /// 业务作用：结束已经处理完的语句，避免上一行的声明资格流到下一条语句。
    /// 参数说明: 无。
    /// 返回：清除当前逻辑头部，保留可供后续目标复用的已确认前缀。
    private mutating func resetStatement() {
        origin = nil
        suite = false
        routine = false
        assigned = false
        statements = 0
    }

    /// 业务作用：限制关键词证据只读取单个完整基本名称。
    /// 参数说明:
    /// - byte: 当前已确认关键字中的原字节。
    /// 返回：是 ASCII 名称字符时为真。
    private static func isWordByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 95
    }

    /// 业务作用：区分单独冒号或等号与相邻字符组成的 Nim 运算符。
    /// 参数说明:
    /// - byte: 当前已分类的运算符原字节。
    /// 返回：是可连接到多字符运算符的 ASCII 字节时为真。
    private static func isOperatorByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 33, 36...38, 42, 43, 45...47, 58, 60...64, 92, 94, 124, 126:
            return true
        default:
            return false
        }
    }
}
