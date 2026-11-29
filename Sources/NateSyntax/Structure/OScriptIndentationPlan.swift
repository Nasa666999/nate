import NateCore

struct OScriptIndentationPlan {
    private enum Block: String {
        case conditional = "if"
        case counted = "for"
        case loop = "while"
        case choice = "switch"
        case iterative = "repeat"
        case function
    }

    private struct Frame {
        let role: Block
        let prefix: ByteRange
        let depth: Int
        var waiting: Bool
    }

    private struct Item {
        let offset: Int
        let end: Int
        let word: String?
        let symbol: UInt8?
        let style: OScriptStyle
    }

    private struct Transition {
        let origin: ByteRange
        let opens: Bool
    }

    private var frames: [Frame] = []
    private var directives: [ByteRange] = []
    private var delimiters = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()

    /// 业务作用：按同一原文为 OScript 回车确认匹配结束词、真实分支和完整表达式括号。
    /// 参数说明:
    /// - snapshot: 当前编辑全部目标所属的固定正文和修订。
    /// - language: 当前 OScript 语言的完整词法及词表。
    /// - ranges: 已复验全部源边界的实际换行目标。
    /// - deadline: 源读取、范围计算与输入交付共用的截止。
    /// - permit: 当前操作继续读取的资格。
    /// 返回：每个合法范围的完整动作；来源和预算不足时整批失败。
    static func actions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        var plan = Self()
        var result: [ByteRange: NewlineIndentationAction] = [:]
        try NativeIndentationSource<OScriptScanner>.scan(
            in: snapshot.text,
            ranges: ranges,
            rules: OScriptScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, tree: snapshot.text, result: &result, budget: &budget)
        }
        return result
    }

    /// 业务作用：沿实际原样式取得当前行的正文、分支或闭合，再同时准备该行全部换行目标。
    /// 参数说明:
    /// - row: 当前物理行完整原样式及其编辑目标。
    /// - tree: 原始前导空白和目标位置共同所属的正文。
    /// - result: 尚未发布的完整操作映射。
    /// - budget: 原文、作用域、括号和交付共用的有界额度。
    /// 返回：仅为有充分句法证据的范围改变缩进，其他范围继承同一原行。
    private mutating func prepare(
        _ row: NativeIndentationRow<OScriptScanner>,
        tree: PieceTree,
        result: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let leading = row.bytes.prefix { $0 == 32 || $0 == 9 }.count
        let prefix = ByteRange(row.start, row.start + leading)
        let items = try Self.items(in: row, after: leading, budget: &budget)
        let first = items.first
        let depth = delimiters.depth
        var transition: Transition?
        var front: ByteRange?
        var pairable = false
        if let first, let directive = verifiedDirective(for: first, in: row, after: leading) {
            transition = try prepareDirective(directive, at: prefix)
            if transition?.origin != prefix {
                front = transition?.origin
            }
        }
        else if let first {
            pairable = true
            if let word = first.word, first.style == .keyword || first.style == .label && word == "default:" {
                let choice = try prepareKeyword(word, items: items, prefix: prefix, depth: depth)
                transition = choice?.transition
                front = choice?.before
            }
            for item in items {
                try budget.consume()
                guard let byte = item.symbol else {
                    continue
                }
                if byte == 40 || byte == 91 || byte == 123 {
                    try delimiters.open(byte, at: prefix, languageName: "OScript")
                    if item.offset == items.last?.offset {
                        transition = Transition(origin: prefix, opens: true)
                    }
                }
                else if byte == 41 || byte == 93 || byte == 125, let prior = delimiters.close(byte) {
                    // 真实括号闭合后，内部尚未结束的语法块失去影响外侧缩进的资格。
                    while let last = frames.last, last.depth > delimiters.depth {
                        try budget.consume()
                        frames.removeLast()
                    }
                    if item.offset == first.offset {
                        front = prior
                        if items.count == 1 {
                            transition = Transition(origin: prior, opens: false)
                        }
                    }
                }
            }
            if let last = frames.last, last.waiting {
                if last.depth == delimiters.depth {
                    frames[frames.count - 1].waiting = false
                    transition = Transition(origin: last.prefix, opens: true)
                }
                else if let end = items.last?.symbol, end != 40 && end != 91 && end != 123 {
                    transition = nil
                }
            }
        }
        let pairs = pairable ? try row.expandablePairs(operation: .operation, budget: &budget) : []
        for target in row.targets {
            try budget.consume()
            if pairs.contains(target) {
                result[target] = .expandPair
            }
            else if target.isEmpty, target.lower == first?.offset, let front {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: front,
                    extraLevel: false,
                    in: tree
                )
            }
            else if let transition, let last = items.last, target.lower >= last.end,
                target.upper <= row.sourceOffset(row.bytes.endIndex),
                target.lower == row.sourceOffset(row.bytes.endIndex)
                    || ![.lineComment, .blockComment, .documentation, .singleQuoted, .doubleQuoted].contains(
                        row.styles[row.bytes.startIndex + target.lower - row.start]
                    )
            {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: transition.origin,
                    extraLevel: transition.opens,
                    in: tree
                )
            }
            else {
                result[target] = .inherit
            }
        }
    }

    /// 业务作用：相同括号深度下的真正结束词及分支才能引用当前原始锚点。
    /// 参数说明:
    /// - word: 行首已被词法确认的实际保留词。
    /// - items: 当前物理行有序的代码证据。
    /// - prefix: 当前行真实前导空白。
    /// - depth: 当前实际代码括号深度。
    /// 返回：逐项确认的分支或闭合，无可信匹配时为空值。
    private mutating func prepareKeyword(
        _ word: String,
        items: [Item],
        prefix: ByteRange,
        depth: Int
    ) throws -> (transition: Transition?, before: ByteRange?)? {
        if word == "end" || word == "until" {
            // 错误的关闭类型不能消费当前块或导致回车意外缩进到更外层。
            guard let last = frames.last, last.depth == depth,
                word == "until"
                    ? last.role == .iterative && items.count > 1
                    : last.role != .iterative && items.count == 1
            else {
                return nil
            }
            frames.removeLast()
            return (Transition(origin: last.prefix, opens: false), last.prefix)
        }
        if let last = frames.last, last.depth == depth, !last.waiting {
            if last.role == .conditional, word == "elseif", items.count > 1 {
                frames[frames.count - 1].waiting = true
                return (nil, last.prefix)
            }
            if last.role == .conditional && word == "else" && items.count == 1
                || last.role == .choice
                    && (word == "case" && items.count > 1 || word == "default" || word == "default:")
            {
                return (Transition(origin: last.prefix, opens: true), last.prefix)
            }
        }
        guard let role = Block(rawValue: word),
            role == .iterative ? items.count == 1 : items.count > 1,
            role != .function || items.contains(where: { $0.symbol == 40 }),
            role != .counted || items.contains(where: { $0.word == "in" || $0.symbol == 61 }),
            !items.dropFirst().contains(where: { $0.word == (role == .iterative ? "until" : "end") })
        else {
            return nil
        }
        guard frames.count < 4096 else {
            throw NateError.message("OScript 结构缩进超过 4096 层代码块。")
        }
        frames.append(Frame(role: role, prefix: prefix, depth: depth, waiting: true))
        return nil
    }

    /// 业务作用：某些真实行尾传播着色会跳过下一行首标记，已开放指令仍可用原字节确认其合法边界。
    /// 参数说明:
    /// - first: 当前物理行首个已确认的词元及其颜色。
    /// - row: 当前完整物理原文，含真实光标坐标。
    /// - leading: 当前行实际水平前导空白的字节长度。
    /// 返回：已着色的指令或可用于已有指令的分支及结束，受保护文本不取得资格。
    private func verifiedDirective(
        for first: Item,
        in row: NativeIndentationRow<OScriptScanner>,
        after leading: Int
    ) -> String? {
        if first.style == .preprocessor {
            return first.word
        }
        let start = row.bytes.startIndex + leading
        guard !directives.isEmpty, first.style == .plain, row.bytes[start] == 35 else {
            return nil
        }
        let raw = row.bytes[start...].prefix(8).prefix { $0 != 9 && $0 != 32 }
        let word = String(decoding: raw.map(OScriptScanner.lower), as: UTF8.self)
        return ["#elif", "#else", "#endif"].contains(word) ? word : nil
    }

    /// 业务作用：独立预处理范围按原有明确指令对齐，文档注释内部无指令权限。
    /// 参数说明:
    /// - directive: 已确认原生命令至第一个空白的规范拼写。
    /// - prefix: 当前实际行的水平空白。
    /// 返回：成对指令或真实预处理正文的缩进动作。
    private mutating func prepareDirective(_ directive: String, at prefix: ByteRange) throws -> Transition? {
        switch directive {
        case "#if", "#ifdef", "#ifndef":
            guard directives.count < 4096 else {
                throw NateError.message("OScript 结构缩进超过 4096 层预处理指令。")
            }
            directives.append(prefix)
            return Transition(origin: prefix, opens: true)
        case "#elif", "#else":
            return directives.last.map { Transition(origin: $0, opens: true) }
        case "#endif":
            return directives.popLast().map { Transition(origin: $0, opens: false) }
        default:
            return nil
        }
    }

    /// 业务作用：只给真实代码词、指令及括号语法身份，字面原文可作参数但不能产生作用域。
    /// 参数说明:
    /// - row: 当前物理行完整原字节与对应样式。
    /// - leading: 本行真实前导空白的相对字节长度。
    /// - budget: 本次原文读取与完整动作共用的工作额度。
    /// 返回：已确认的有界且按来源排序的词元。
    private static func items(
        in row: NativeIndentationRow<OScriptScanner>,
        after leading: Int,
        budget: inout ANSILexingBudget
    ) throws -> [Item] {
        var cursor = row.bytes.startIndex + leading
        var result: [Item] = []
        while cursor < row.bytes.endIndex {
            try budget.consume()
            let start = cursor
            let choice = row.styles[start]
            let byte = row.bytes[start]
            cursor += 1
            if byte == 9 || byte == 32 || choice == .lineComment || choice == .blockComment
                || choice == .documentation
            {
                continue
            }
            if choice != .operation {
                while cursor < row.bytes.endIndex, row.styles[cursor] == choice,
                    row.bytes[cursor] != 9, row.bytes[cursor] != 32
                {
                    try budget.consume()
                    cursor += 1
                }
            }
            let word =
                (choice == .keyword || choice == .preprocessor || choice == .label) && cursor - start <= 99
                ? String(decoding: row.bytes[start..<cursor].map(OScriptScanner.lower), as: UTF8.self) : nil
            result.append(
                Item(
                    offset: row.sourceOffset(start),
                    end: row.sourceOffset(cursor),
                    word: word,
                    symbol: choice == .operation ? byte : nil,
                    style: choice
                )
            )
        }
        return result
    }
}
