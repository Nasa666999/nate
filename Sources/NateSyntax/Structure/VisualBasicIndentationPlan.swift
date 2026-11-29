import NateCore

struct VisualBasicIndentationPlan {
    private struct Token {
        let lower: Int
        let upper: Int
        let word: String?
        let operation: UInt8?
    }

    private struct Frame {
        let name: String
        let prefix: ByteRange
        var casePrefix: ByteRange?
    }

    private struct Continuation {
        let prefix: ByteRange
        let tokens: [Token]
    }

    private struct Decision {
        let edge: ByteRange?
        let origin: ByteRange?
        let increase: Bool
    }

    private static let modifiers: Set<String> = [
        "public", "protected", "private", "friend", "shared", "static", "partial", "overloads", "overrides",
        "overridable", "notoverridable", "mustinherit", "notinheritable", "shadows", "async", "iterator",
        "default", "readonly", "writeonly", "narrowing", "widening",
    ]
    private static let namedBlocks: Set<String> = [
        "namespace", "module", "class", "structure", "interface", "enum", "type", "sub", "function",
    ]
    private var frames: [Frame] = []
    private var continuation: Continuation?
    private var possibleProperty: ByteRange?
    private var alignment = NativeIndentationAlignment()

    /// 业务作用：为 VB 家族的全部回车目标共用已验证的原生词法、物理行和控制结构。
    /// 参数说明:
    /// - snapshot: 全部编辑目标绑定的固定原文及修订。
    /// - language: 已选择的 VB 家族原生语言资源。
    /// - ranges: 已核对原字节范围的所有输入目标。
    /// - deadline: 词法、结构及后续输入共用的截止。
    /// - permit: 当前输入仍有资格继续准备时为真。
    /// 返回：据实际结构确认的完整动作；失去原文或工作额度时拒绝交付。
    static func actions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        var plan = Self()
        var result: [ByteRange: NewlineIndentationAction] = [:]
        try NativeIndentationSource<VisualBasicScanner>.scan(
            in: snapshot.text,
            ranges: ranges,
            rules: VisualBasicScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, tree: snapshot.text, result: &result, budget: &budget)
        }
        return result
    }

    /// 业务作用：保留真实前导空白和续行开端，在实际语句结束之后应用确认的层级。
    /// 参数说明:
    /// - row: 当前物理行、原生着色和属于本行的有效目标。
    /// - tree: 提供原始前导空白的同一正文。
    /// - result: 尚未提交给编辑器的完整动作表。
    /// - budget: 源读取、结构及全部目标共享的额度。
    /// 返回：当前行全部输入取得一项动作；缺少明确结构时继承原缩进。
    private mutating func prepare(
        _ row: NativeIndentationRow<VisualBasicScanner>,
        tree: PieceTree,
        result: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let leading = row.bytes.prefix { $0 == 32 || $0 == 9 }.count
        let start = row.bytes.startIndex + leading
        let prefix = ByteRange(row.start, row.start + leading)
        let tokens = try Self.code(row, startingAt: start, budget: &budget)
        let previous = continuation
        let last = tokens.last
        let decision: Decision?
        if let last, last.word == "_", last.lower > start,
            row.bytes[last.lower - 1] == 32 || row.bytes[last.lower - 1] == 9
        {
            // 显式续行必须保留实际头部来源，不能以续行字面或中途截断的词组开始一个新块。
            let retained = previous?.tokens ?? []
            guard retained.count + tokens.count <= 4096 else {
                throw NateError.message("VB 回车的连续语句头部超过可验证范围。")
            }
            continuation = Continuation(
                prefix: previous?.prefix ?? prefix,
                tokens: retained + tokens.dropLast()
            )
            decision = nil
        }
        else if last != nil {
            continuation = nil
            decision = try statement(
                (previous?.tokens ?? []) + tokens,
                prefix: previous?.prefix ?? prefix,
                budget: &budget
            )
        }
        else {
            continuation = nil
            decision = nil
        }
        let pairs = try row.expandablePairs(operation: .operation, budget: &budget) {
            row.bytes[$0] == 40
        }
        for target in row.targets {
            try budget.consume()
            let local = row.bytes.startIndex + target.lower - row.start
            if pairs.contains(target) {
                result[target] = .expandPair
            }
            else if let edge = decision?.edge, target.isEmpty, local == start, previous == nil {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: edge,
                    extraLevel: false,
                    in: tree
                )
            }
            else if let decision, let last, local >= last.upper,
                target.upper <= row.sourceOffset(row.bytes.endIndex),
                local == row.bytes.endIndex || !Self.protected(row.styles[local])
            {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: decision.origin,
                    extraLevel: decision.increase,
                    in: tree
                )
            }
            else {
                result[target] = .inherit
            }
        }
    }

    /// 业务作用：只让已确认的块头、分支和闭合字取得结构对齐资格。
    /// 参数说明:
    /// - tokens: 同一完整语句的原生代码项，可包含明确续行。
    /// - prefix: 该语句头部实际使用的原始前导空白。
    /// - budget: 结构头部与全部输入共用的工作额度。
    /// 返回：当前语句的实际起尾对齐；未识别语句保持普通缩进。
    private mutating func statement(
        _ tokens: [Token],
        prefix: ByteRange,
        budget: inout ANSILexingBudget
    ) throws -> Decision? {
        // 单一行标签后可出现真实块语句；其余冒号通常分隔同一行语句，不能据此猜测新块。
        var fields = tokens[...]
        if fields.count > 2, fields[fields.startIndex].operation == nil,
            fields[fields.startIndex + 1].operation == 58
        {
            fields = fields.dropFirst(2)
        }
        let priorProperty = possibleProperty
        possibleProperty = nil
        for field in fields {
            try budget.consume()
            if field.operation == 58 {
                return nil
            }
        }
        fields = fields.drop(while: { Self.modifiers.contains($0.word ?? "") })
        guard let first = fields.first?.word else {
            return nil
        }
        let second = fields.dropFirst().first?.word
        switch first {
        case "end":
            return close(second)
        case "endif":
            return close("if")
        case "next":
            return close("for")
        case "loop":
            return close("do")
        case "wend":
            return close("while")
        case "else", "elseif":
            if first == "elseif", fields.last?.word != "then" {
                return nil
            }
            return branch(in: "if")
        case "catch", "finally":
            return branch(in: "try")
        case "case":
            guard frames.last?.name == "select" else {
                return nil
            }
            let index = frames.count - 1
            let anchor = frames[index].casePrefix ?? prefix
            frames[index].casePrefix = anchor
            return Decision(edge: anchor, origin: anchor, increase: true)
        case "property":
            if let second, ["get", "let", "set"].contains(second) {
                return try open(first, at: prefix)
            }
            // 自动属性没有方法体。只有下一实际语句给出访问器后才确认块的原始空白。
            possibleProperty = prefix
            return nil
        case "get", "set":
            if let priorProperty {
                _ = try open("property", at: priorProperty)
            }
            return frames.last?.name == "property" ? try open(first, at: prefix) : nil
        case "if" where fields.count >= 3 && fields.last?.word == "then":
            return try open(first, at: prefix)
        case "select" where second == "case":
            return try open(first, at: prefix)
        case "do", "try":
            return try open(first, at: prefix)
        case "for", "while", "with", "using":
            return fields.count > 1 ? try open(first, at: prefix) : nil
        default:
            if Self.namedBlocks.contains(first), fields.count > 1, fields.dropFirst().first?.operation != 40,
                !((first == "sub" || first == "function") && frames.last?.name == "interface")
            {
                return try open(first, at: prefix)
            }
            return nil
        }
    }

    /// 业务作用：为真实代码块记录可复用的原始前导空白，嵌套不足时禁止猜测外层。
    /// 参数说明:
    /// - name: 已确认的块类型。
    /// - prefix: 该块实际开端的原字节空白。
    /// 返回：下一行按实际开端增加一级；深度超过 4096 层时中止整次输入。
    private mutating func open(_ name: String, at prefix: ByteRange) throws -> Decision {
        guard frames.count < 4096 else {
            throw NateError.message("VB 回车超过 4096 层已确认的控制结构。")
        }
        frames.append(Frame(name: name, prefix: prefix, casePrefix: nil))
        return Decision(edge: nil, origin: prefix, increase: true)
    }

    /// 业务作用：只闭合当前最内层匹配的真实代码块。
    /// 参数说明:
    /// - name: 当前结束语句标识的块类型。
    /// 返回：沿真实开端对齐，陌生或未确认的结束词继承原缩进。
    private mutating func close(_ name: String?) -> Decision? {
        guard let name, let frame = frames.last, frame.name == name else {
            return nil
        }
        frames.removeLast()
        return Decision(edge: frame.prefix, origin: frame.prefix, increase: false)
    }

    /// 业务作用：块分支沿真实开端对齐，分支正文重新增加一级。
    /// 参数说明:
    /// - name: 该分支要求的外层块名称。
    /// 返回：当前正处于该语句的有效作用域时提供对齐，否则为空。
    private func branch(in name: String) -> Decision? {
        guard let frame = frames.last, frame.name == name else {
            return nil
        }
        return Decision(edge: frame.prefix, origin: frame.prefix, increase: true)
    }

    /// 业务作用：只让真实代码词参与结构判断，保留字面作为不可拆的单一语句项。
    /// 参数说明:
    /// - row: 当前完整原字节与对应的原生样式。
    /// - start: 已跳过前导空白的当前索引。
    /// - budget: 与全部目标共用的源读取和分类额度。
    /// 返回：有限的完整代码项目，原注释或预处理尾部不会提供结构词。
    private static func code(
        _ row: NativeIndentationRow<VisualBasicScanner>,
        startingAt start: Int,
        budget: inout ANSILexingBudget
    ) throws -> [Token] {
        var output: [Token] = []
        var index = start
        while index < row.bytes.endIndex {
            try budget.consume()
            let style = row.styles[index]
            let byte = row.bytes[index]
            if style == .comment || style == .directive {
                break
            }
            if byte == 32 || (9...13).contains(byte) {
                index += 1
                continue
            }
            let lower = index
            let wordStyle =
                style == .identifier || style == .keyword || style == .keyword2 || style == .keyword3
                || style == .keyword4
            index += 1
            if wordStyle || protected(style) || style == .number {
                while index < row.bytes.endIndex, row.styles[index] == style {
                    try budget.consume()
                    index += 1
                }
            }
            let word =
                wordStyle && index - lower <= 32
                ? String(
                    decoding: row.bytes[lower..<index].map(NativeBasicCharacters.lowercase),
                    as: UTF8.self
                ) : nil
            output.append(
                Token(lower: lower, upper: index, word: word, operation: style == .operation ? byte : nil)
            )
            guard output.count <= 4096 else {
                throw NateError.message("VB 回车的单行代码项超过可验证范围。")
            }
        }
        return output
    }

    /// 业务作用：避免引号、日期和指令中的内容取得代码结构或回车修改权限。
    /// 参数说明:
    /// - style: 编辑目标所属原字节的实际词法类别。
    /// 返回：注释、字面或预处理内容为真。
    private static func protected(_ style: VisualBasicStyle) -> Bool {
        style == .string || style == .stringEnd || style == .date || style == .comment || style == .directive
    }
}
