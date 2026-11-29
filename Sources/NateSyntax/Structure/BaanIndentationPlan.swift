import NateCore

struct BaanIndentationPlan {
    private enum Block {
        case conditional
        case counted
        case loop
        case repeatLoop
        case cases
        case query
    }

    private enum DirectiveBlock {
        case conditional
        case context
    }

    private struct Frame {
        let block: Block
        let prefix: ByteRange
        let depth: Int
        var hasBody: Bool
    }

    private struct Item {
        let offset: Int
        let end: Int
        let word: String?
        let symbol: UInt8?
        let style: BaanStyle
    }

    private struct Boundary {
        let prefix: ByteRange
        let expands: Bool
    }

    private static let closers: [String: Block] = [
        "endif": .conditional, "endfor": .counted, "endwhile": .loop,
        "until": .repeatLoop, "endcase": .cases, "endselect": .query,
    ]
    private static let queryBranches: Set<String> = ["selectdo", "selecteos", "selectempty", "selecterror"]
    private var blocks: [Frame] = []
    private var directives: [(role: DirectiveBlock, prefix: ByteRange)] = []
    private var delimiters = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()
    private var hasMacro = false

    /// 业务作用：从同一原文确定 BaanC 回车所依赖的条件、循环、程序段、查询和编译指令。
    /// 参数说明:
    /// - snapshot: 全部目标共享的固定原文及修订。
    /// - language: 当前完整的 BaanC 原生词法及词表。
    /// - ranges: 本次输入有效的全部替换范围。
    /// - deadline: 读取、结构及交付共用的截止。
    /// - permit: 当前编辑继续准备的资格。
    /// 返回：全部有效目标的缩进动作，来源、容量或期限失效时整体抛错。
    static func actions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        var plan = Self()
        var actions: [ByteRange: NewlineIndentationAction] = [:]
        try NativeIndentationSource<BaanScanner>.scan(
            in: snapshot.text,
            ranges: ranges,
            rules: BaanScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, in: snapshot.text, into: &actions, budget: &budget)
        }
        return actions
    }

    /// 业务作用：按确凿的词法和真实括号推进同一物理行，再将结果提供给全部输入目标。
    /// 参数说明:
    /// - row: 当前源字节、独立样式与回车目标。
    /// - tree: 开端、对齐前缀与当前行共同所属的固定正文。
    /// - actions: 尚未提交的全部回车动作。
    /// - budget: 词法、结构、配对和发布之间共用的额度。
    /// 返回：只写入已确认作用域，全批状态失效时上抛。
    private mutating func prepare(
        _ row: NativeIndentationRow<BaanScanner>,
        in tree: PieceTree,
        into actions: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let horizontal = row.bytes.prefix { $0 == 32 || $0 == 9 }.count
        let prefix = ByteRange(row.start, row.start + horizontal)
        let items = try Self.items(in: row, from: row.bytes.startIndex + horizontal, budget: &budget)
        let first = items.first
        let continuation = hasMacro && row.bytes.first == 94 && row.styles.first == .operation
        hasMacro = continuation || first?.style == .preprocessor && first?.word == "#define"
        if continuation {
            // 宏跨真实行维持独立源语境，其关键字和括号不能改变正文中的任何活动块。
            for target in row.targets {
                try budget.consume()
                actions[target] = .inherit
            }
            return
        }
        var boundary: Boundary?
        var before: [Int: ByteRange] = [:]
        var mayPair = false
        if let first, first.style == .preprocessor, let directive = first.word {
            boundary = try prepareDirective(directive, at: prefix)
            if let boundary, boundary.prefix != prefix {
                before[first.offset] = boundary.prefix
            }
        }
        else if let first {
            mayPair = true
            let depth = delimiters.depth
            if (first.style == .section || first.style == .subsection),
                items.count == 2, items[1].symbol == 58, depth == 0
            {
                // 完整程序段标题建立新语境，不能使用上一段未闭合的正文首字。
                blocks.removeAll()
                boundary = Boundary(prefix: prefix, expands: true)
            }
            else if first.style == .keyword, let word = first.word {
                boundary = try prepareKeyword(word, items: items, at: prefix, depth: depth)
                if let boundary,
                    Self.closers[word] != nil || word == "else"
                        || word == "case" || word == "default" || Self.queryBranches.contains(word)
                {
                    before[first.offset] = boundary.prefix
                }
            }
            for item in items {
                try budget.consume()
                if let byte = item.symbol {
                    if byte == 40 || byte == 91 || byte == 123 {
                        try delimiters.open(byte, at: prefix, languageName: "BaanC")
                        if item.offset == items.last?.offset {
                            boundary = Boundary(prefix: prefix, expands: true)
                        }
                    }
                    else if byte == 41 || byte == 93 || byte == 125, let origin = delimiters.close(byte) {
                        // 已经离开真实括号，内部未完整闭合的关键字不能影响外层的回车结果。
                        while let block = blocks.last, block.depth > delimiters.depth {
                            try budget.consume()
                            blocks.removeLast()
                        }
                        if item.offset == first.offset {
                            before[item.offset] = origin
                            if items.count == 1 {
                                boundary = Boundary(prefix: origin, expands: false)
                            }
                        }
                    }
                }
                else if item.word == "then", let frame = blocks.last, frame.block == .conditional,
                    !frame.hasBody, frame.depth == delimiters.depth
                {
                    blocks[blocks.count - 1].hasBody = true
                    if item.offset == items.last?.offset {
                        boundary = Boundary(prefix: frame.prefix, expands: true)
                    }
                }
            }
            if delimiters.depth > depth && items.last?.symbol != 40 && items.last?.symbol != 91
                && items.last?.symbol != 123
            {
                boundary = nil
            }
        }
        let pairs = mayPair ? try row.expandablePairs(operation: .operation, budget: &budget) : []
        for target in row.targets {
            try budget.consume()
            if pairs.contains(target) {
                actions[target] = .expandPair
            }
            else if target.isEmpty, let opening = before[target.lower] {
                actions[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: opening,
                    extraLevel: false,
                    in: tree
                )
            }
            else if let boundary, let final = items.last, target.lower >= final.end,
                target.upper <= row.sourceOffset(row.bytes.endIndex),
                target.lower == row.sourceOffset(row.bytes.endIndex)
                    || ![.comment, .documentation, .string, .brokenString].contains(
                        row.styles[row.bytes.startIndex + target.lower - row.start]
                    )
            {
                actions[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: boundary.prefix,
                    extraLevel: boundary.expands,
                    in: tree
                )
            }
            else {
                actions[target] = .inherit
            }
        }
    }

    /// 业务作用：按真实条件编译和上下文指令保存各自的成对行前缀。
    /// 参数说明:
    /// - word: 已经分类为确切预处理指令的实际原词。
    /// - prefix: 当前物理行的原始前导空白。
    /// 返回：已确认的编译正文或对齐边界，未配对指令不取得新前缀。
    private mutating func prepareDirective(_ word: String, at prefix: ByteRange) throws -> Boundary? {
        switch word {
        case "#if", "#ifdef", "#ifndef", "#context_on":
            guard directives.count < 4096 else {
                throw NateError.message("BaanC 结构缩进超过 4096 层预处理指令。")
            }
            directives.append((word == "#context_on" ? .context : .conditional, prefix))
            return Boundary(prefix: prefix, expands: true)
        case "#else", "#elif":
            if let last = directives.last, last.role == .conditional {
                return Boundary(prefix: last.prefix, expands: true)
            }
        case "#endif", "#context_off":
            if let last = directives.last, last.role == (word == "#endif" ? .conditional : .context) {
                directives.removeLast()
                return Boundary(prefix: last.prefix, expands: false)
            }
        default:
            break
        }
        return nil
    }

    /// 业务作用：证明正文、分支或闭合属于当前最内层同种块，与真实表达式深度共同确认。
    /// 参数说明:
    /// - word: 当前行首已确认的独立保留词。
    /// - items: 当前行的完整真实源词元，排除注释。
    /// - prefix: 当前行真实前导空白。
    /// - depth: 进入本行时已经开放的真实代码括号层级。
    /// 返回：真实正文或闭合动作，无法建立关联时沿用当前行缩进。
    private mutating func prepareKeyword(
        _ word: String,
        items: [Item],
        at prefix: ByteRange,
        depth: Int
    ) throws -> Boundary? {
        guard let first = items.first else {
            return nil
        }
        if let closes = Self.closers[word] {
            // 闭合只在同种最内层块验证通过时消费原开端，异常输入保留已有安全范围。
            guard let last = blocks.last, last.block == closes, last.depth == depth else {
                return nil
            }
            blocks.removeLast()
            return Boundary(prefix: last.prefix, expands: false)
        }
        if let last = blocks.last, last.depth == depth {
            let conditional = last.block == .conditional && word == "else"
            let cases = last.block == .cases && (word == "case" || word == "default")
            let query = last.block == .query && Self.queryBranches.contains(word)
            if conditional || cases || query {
                let completed = !cases || items.last?.symbol == 58
                blocks[blocks.count - 1].hasBody = completed
                return completed ? Boundary(prefix: last.prefix, expands: true) : nil
            }
        }
        let block: Block
        switch word {
        case "if" where items.count > 1:
            block = .conditional
        case "for"
        where items.count > 1 && items[1].word != "update"
            && items.contains(where: { $0.symbol == 61 }) && items.contains(where: { $0.word == "to" }):
            block = .counted
        case "while" where items.count > 1:
            block = .loop
        case "repeat" where items.count == 1:
            block = .repeatLoop
        case "on" where items.count > 2 && items[1].word == "case":
            block = .cases
        case "select" where items.count > 1:
            guard blocks.last?.block != .query || blocks.last?.depth != depth || blocks.last?.hasBody == true
            else {
                return nil
            }
            block = .query
        default:
            return nil
        }
        let closingWord = Self.closers.first { $0.value == block }?.key
        guard !items.dropFirst().contains(where: { $0.word == closingWord && $0.style == first.style }) else {
            return nil
        }
        guard blocks.count < 4096 else {
            throw NateError.message("BaanC 结构缩进超过 4096 层正文块。")
        }
        let opensBody = block != .conditional && block != .query
        blocks.append(Frame(block: block, prefix: prefix, depth: depth, hasBody: opensBody))
        return opensBody ? Boundary(prefix: prefix, expands: true) : nil
    }

    /// 业务作用：从实际颜色身份提取关键词、程序段与代码算符，字面和用法说明留在原作用域。
    /// 参数说明:
    /// - row: 当前完整的物理行原文及其原生分类。
    /// - initial: 跳过原始水平空白后的第一个字节。
    /// - budget: 原文件及全部候选动作共用的额度。
    /// 返回：带有真实源位置的有界词元序列，注释内的标记不参与结构。
    private static func items(
        in row: NativeIndentationRow<BaanScanner>,
        from initial: Int,
        budget: inout ANSILexingBudget
    ) throws -> [Item] {
        var index = initial
        var output: [Item] = []
        while index < row.bytes.endIndex {
            try budget.consume()
            let start = index
            let style = row.styles[index]
            let value = row.bytes[index]
            index += 1
            if value == 9 || value == 32 || style == .comment || style == .documentation {
                continue
            }
            if style != .operation {
                while index < row.bytes.endIndex, row.styles[index] == style,
                    row.bytes[index] != 32, row.bytes[index] != 9
                {
                    try budget.consume()
                    index += 1
                }
            }
            let canName =
                style == .keyword || style == .preprocessor || style == .section || style == .subsection
            let word =
                canName && index - start <= 999
                ? String(decoding: row.bytes[start..<index].map(BaanScanner.lower), as: UTF8.self) : nil
            output.append(
                Item(
                    offset: row.sourceOffset(start),
                    end: row.sourceOffset(index),
                    word: word,
                    symbol: style == .operation ? value : nil,
                    style: style
                )
            )
        }
        return output
    }
}
