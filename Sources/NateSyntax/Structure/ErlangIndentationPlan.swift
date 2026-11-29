import NateCore

struct ErlangIndentationPlan {
    private enum BlockKind: String {
        case selection = "case"
        case conditional = "if"
        case reception = "receive"
        case attempt = "try"
        case sequence = "begin"
        case function = "fun"
        case maybe = "maybe"
    }

    private struct Block {
        let kind: BlockKind
        let prefix: ByteRange
    }

    private struct Boundary {
        let prefix: ByteRange
        let increases: Bool
    }

    private struct FunctionHead {
        let prefix: ByteRange
        var hasName = false
    }

    private var blocks: [Block] = []
    private var delimiters = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()
    private var functionHead: FunctionHead?

    /// 业务作用：为同一份 Erlang 正文准备全部回车目标，语句、分支及闭合端只采用真实代码样式。
    /// 参数说明:
    /// - snapshot: 当前编辑事务使用的固定正文。
    /// - language: 当前实际语言的完整词表和样式。
    /// - ranges: 每个光标或选区的真实原字节范围。
    /// - deadline: 所有准备与提交共用的截止。
    /// - permit: 本次输入仍可进行的资格。
    /// 返回：完整回车动作集合；缺少同源证据或失去资格时整体抛错。
    static func actions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        let tree = snapshot.text
        var plan = Self()
        var result: [ByteRange: NewlineIndentationAction] = [:]
        try NativeIndentationSource<ErlangScanner>.scan(
            in: tree,
            ranges: ranges,
            rules: ErlangScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, in: tree, to: &result, budget: &budget)
        }
        return result
    }

    /// 业务作用：只在真实光标前缀确认结构后增加缩进，闭合对齐保留原开端的 Tab 与空格。
    /// 参数说明:
    /// - row: 当前已完整着色的物理行和本行输入目标。
    /// - tree: 与这行及其开端同源的固定正文。
    /// - result: 此次输入尚未提交的逐目标动作。
    /// - budget: 当前全部光标及语法读取共享的工作额度。
    /// 返回：推进结构并记录本行的动作，正文保持不变。
    private mutating func prepare(
        _ row: NativeIndentationRow<ErlangScanner>,
        in tree: PieceTree,
        to result: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let first = row.bytes.startIndex
        let end = row.bytes.endIndex
        let indent = row.bytes.prefix { $0 == 9 || $0 == 32 }.count
        let prefix = ByteRange(row.start, row.start + indent)
        let firstCode = first + indent
        let requested = Set(row.targets.lazy.filter(\.isEmpty).map(\.lower))
        var closing: [Int: ByteRange] = [:]
        var terminal: Boundary?
        var lastCode = firstCode
        var index = firstCode
        while index < end {
            try budget.consume()
            let start = index
            let byte = row.bytes[start]
            let style = row.styles[start]
            index += 1
            if byte == 9 || byte == 32 || style.kind == .comment {
                continue
            }
            if style == .keyword || style == .variable {
                while index < end, row.styles[index] == style, ErlangScanner.word(UInt32(row.bytes[index])) {
                    try budget.consume()
                    index += 1
                }
            }
            lastCode = index
            if var head = functionHead {
                if style == .variable, !head.hasName {
                    head.hasName = true
                    functionHead = head
                    terminal = nil
                    continue
                }
                functionHead = nil
                if style == .operation, byte == 40 {
                    // 模块或本地函数引用未进入参数列表时不能被当作匿名函数的块开端。
                    try open(.function, at: head.prefix)
                }
            }
            if style == .keyword, index - start <= 8 {
                let word = String(decoding: row.bytes[start..<index], as: UTF8.self)
                terminal = try accept(word, at: prefix, beginsLine: start == firstCode)
            }
            else if style == .operation {
                if byte == 62, start > firstCode, row.bytes[start - 1] == 45,
                    row.styles[start - 1] == .plain || row.styles[start - 1] == .operation
                {
                    terminal = Boundary(prefix: prefix, increases: true)
                }
                else if (byte == 46 || byte == 44 || byte == 59), terminal?.increases == false {
                    // 真实句尾仍按刚完成的闭合块对齐，例如 end. 或 end,。
                    continue
                }
                else {
                    terminal = try operate(byte, at: prefix)
                }
            }
            else {
                terminal = nil
            }
            let position = row.sourceOffset(start)
            if let terminal, !terminal.increases, terminal.prefix.lower < row.start,
                requested.contains(position)
            {
                closing[position] = terminal.prefix
            }
        }
        let pairs = try row.expandablePairs(operation: .operation, budget: &budget)
        for target in row.targets {
            try budget.consume()
            let point = target.lower - row.start + first
            if pairs.contains(target) {
                result[target] = .expandPair
            }
            else if target.isEmpty, let origin = closing[target.lower] {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: origin,
                    extraLevel: false,
                    in: tree
                )
            }
            else if let terminal, point >= lastCode, target.upper <= row.sourceOffset(end),
                !Self.insideLiteralOrComment(at: point, row: row)
            {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: terminal.prefix,
                    extraLevel: terminal.increases,
                    in: tree
                )
            }
            else {
                result[target] = .inherit
            }
        }
    }

    /// 业务作用：保留当前真实原子、字符串、注释和未判定名称的编辑前缀，不让其中的符号改变回车结构。
    /// 参数说明:
    /// - point: 当前物理行切片中的实际光标位置。
    /// - row: 当前原生样式及后继状态。
    /// 返回：光标仍在受保护内容内部时为真。
    private static func insideLiteralOrComment(at point: Int, row: NativeIndentationRow<ErlangScanner>)
        -> Bool
    {
        if point == row.bytes.endIndex {
            return row.ending == .string || row.ending == .unresolved
        }
        guard point > row.bytes.startIndex, point < row.bytes.endIndex else {
            return false
        }
        let current = row.styles[point]
        return current == row.styles[point - 1]
            && (current.kind == .comment || current.kind == .string || current == .quotedMacro
                || current == .unresolved)
    }

    /// 业务作用：确认适用的 Erlang 开端、分支及闭合，并保持函数引用的非块身份。
    /// 参数说明:
    /// - word: 当前已取得关键字样式的完整原始 ASCII 词。
    /// - prefix: 此词所在行的实际原始缩进。
    /// - beginsLine: 此词是本行首个真实代码词时为真。
    /// 返回：可以影响下一行的真实结构边界；结构深度超量时抛错。
    private mutating func accept(_ word: String, at prefix: ByteRange, beginsLine: Bool) throws -> Boundary? {
        if let block = BlockKind(rawValue: word) {
            if block == .function {
                functionHead = FunctionHead(prefix: prefix)
                return nil
            }
            try open(block, at: prefix)
            return block == .selection ? nil : Boundary(prefix: prefix, increases: true)
        }
        if word == "end", let block = blocks.popLast() {
            return Boundary(prefix: block.prefix, increases: false)
        }
        guard let block = blocks.last else {
            return nil
        }
        let branch =
            switch (block.kind, word) {
            case (.selection, "of"), (.attempt, "of"):
                true
            case (.reception, "after"), (.attempt, "after"), (.attempt, "catch"), (.maybe, "else"):
                beginsLine
            default:
                false
            }
        return branch ? Boundary(prefix: block.prefix, increases: true) : nil
    }

    /// 业务作用：在真实代码分隔符的开端保存原前缀，闭合只配对最内层同类结构。
    /// 参数说明:
    /// - byte: 当前已分类为代码符号的原字节。
    /// - prefix: 该符号所在行的原始缩进。
    /// 返回：开闭结构对应的回车动作依据；括号深度超量时抛错。
    private mutating func operate(_ byte: UInt8, at prefix: ByteRange) throws -> Boundary? {
        switch byte {
        case 40, 91, 123:
            try delimiters.open(byte, at: prefix, languageName: "Erlang")
            return Boundary(prefix: prefix, increases: true)
        case 41, 93, 125:
            return delimiters.close(byte).map { Boundary(prefix: $0, increases: false) }
        default:
            return nil
        }
    }

    /// 业务作用：只在已确认的 Erlang 代码开端记录实际块与原始行前缀。
    /// 参数说明:
    /// - kind: 当前真实块类别。
    /// - prefix: 块开端的水平原始空白。
    /// 返回：加入有界层级。超过 4096 层时整次回车准备失败。
    private mutating func open(_ kind: BlockKind, at prefix: ByteRange) throws {
        guard blocks.count < 4096 else {
            throw NateError.message("Erlang 语言缩进超过 4096 层代码块。")
        }
        blocks.append(Block(kind: kind, prefix: prefix))
    }
}
