import NateCore

struct HaskellIndentationPlan {
    private struct Header {
        let prefix: ByteRange
        let depth: Int
    }

    private struct Boundary {
        let prefix: ByteRange
        let increases: Bool
    }

    private struct Opener {
        let byte: UInt8
        let end: Int
    }

    private var cases: [Header] = []
    private var bindings: [Header] = []
    private var modulePrefix: ByteRange?
    private var alignment = NativeIndentationAlignment()
    private var delimiters = NativeIndentationDelimiters()
    private var followsExpressionOpener = false
    private var inQuasiquotation = false
    private static let operationBytes = Set("!#$%&*+-./:<=>?@^|~\\".utf8)
    private static let expressionOpeners: Set<String> = ["=", "<-", "->", "=>", "::", "$"]

    /// 业务作用：从同一 Haskell 原文准备全部回车，保留布局关键字和实际括号的开闭位置。
    /// 参数说明:
    /// - snapshot: 本次编辑共同持有的完整正文及修订。
    /// - language: 当前真实 Haskell 定义和词表。
    /// - ranges: 复验完原字节边界后的全部输入目标。
    /// - deadline: 词法、结构及交回动作共用的截止。
    /// - permit: 本次输入继续分析并交回动作的资格。
    /// 返回：全部逐目标动作，来源、状态或预算失效时整批抛错。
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
        try NativeIndentationSource<HaskellScanner>.scan(
            in: tree,
            ranges: ranges,
            rules: HaskellScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, in: tree, to: &result, budget: &budget)
        }
        return result
    }

    /// 业务作用：共享已验证的原生行状态和实际开闭标点，逐一准备当前行的全部回车。
    /// 参数说明:
    /// - row: 同一正文的原始物理行及其词法和目标。
    /// - tree: 所有原空白共同所属的固定正文。
    /// - result: 未提交的全部动作集合。
    /// - budget: 同一输入原字节与结构识别的共享工作量。
    /// 返回：保存本行实际结构和保护范围，下一行继续使用同一来源。
    private mutating func prepare(
        _ row: NativeIndentationRow<HaskellScanner>,
        in tree: PieceTree,
        to result: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let first = row.bytes.startIndex
        let end = row.bytes.endIndex
        let width = row.bytes.prefix { $0 == 9 || $0 == 32 }.count
        let prefix = ByteRange(row.start, row.start + width)
        var cursor = first + width
        var lastCode: Int?
        var nextExpression = followsExpressionOpener
        var opener: Opener?
        var pairs: [ByteRange] = []
        var closers: [Int: ByteRange] = [:]
        var boundary: Boundary?
        var quotations: [ByteRange] = []
        while cursor < end {
            try budget.consume()
            if inQuasiquotation || Self.beginsQuasiquotation(in: row, at: cursor) {
                // 独立自定义正文里的代码状字符只作用于引用内容，不能取得外围缩进权限。
                let start = cursor
                cursor = try consumeQuasiquotation(in: row, at: cursor, budget: &budget)
                quotations.append(ByteRange(row.sourceOffset(start), row.sourceOffset(cursor)))
                opener = nil
                nextExpression = false
                lastCode = cursor
                boundary = nil
                continue
            }

            let position = cursor
            let byte = row.bytes[position]
            let style = row.styles[position]
            cursor += 1
            if byte == 9 || byte == 32 {
                continue
            }
            if style.kind == .comment {
                opener = nil
                continue
            }
            let wasExpression = nextExpression
            nextExpression = false
            let previous = opener
            opener = nil
            boundary = nil
            if style == .keyword, (65...122).contains(byte) {
                while cursor < end, row.styles[cursor] == style, (65...122).contains(row.bytes[cursor]) {
                    try budget.consume()
                    cursor += 1
                }
                let word = String(decoding: row.bytes[position..<cursor], as: UTF8.self)
                boundary = try keyword(
                    word,
                    on: prefix,
                    firstOnRow: lastCode == nil,
                    expression: wasExpression
                )
                if word == "in", let boundary, boundary.prefix.lower < row.start {
                    closers[row.sourceOffset(position)] = boundary.prefix
                }
                nextExpression = word == "case" || word == "then" || word == "else" || word == "in"
            }
            else if style == .operation, byte == 40 || byte == 91 || byte == 123 {
                try delimiters.open(byte, at: prefix, languageName: "Haskell")
                opener = Opener(byte: byte, end: row.sourceOffset(cursor))
                boundary = Boundary(prefix: prefix, increases: true)
                nextExpression = true
            }
            else if style == .operation, byte == 41 || byte == 93 || byte == 125 {
                if let origin = delimiters.close(byte) {
                    if let previous, byte == (previous.byte == 40 ? 41 : previous.byte + 2) {
                        pairs.append(ByteRange(previous.end, row.sourceOffset(position)))
                    }
                    // 结束实际括号后才收回其内部未闭合的布局头部，防止越过显式作用域配对。
                    while let head = cases.last, head.depth > delimiters.depth {
                        cases.removeLast()
                        try budget.consume()
                    }
                    while let head = bindings.last, head.depth > delimiters.depth {
                        bindings.removeLast()
                        try budget.consume()
                    }
                    boundary = Boundary(
                        prefix: origin,
                        increases: origin == prefix && delimiters.lastOrigin == prefix
                    )
                    if origin.lower < row.start {
                        closers[row.sourceOffset(position)] = origin
                    }
                }
            }
            else if (style == .operation || style == .reservedOperation), Self.operationBytes.contains(byte) {
                while cursor < end, row.styles[cursor] == style,
                    Self.operationBytes.contains(row.bytes[cursor]) || row.bytes[cursor] >= 128
                {
                    try budget.consume()
                    cursor += 1
                }
                let text = String(decoding: row.bytes[position..<cursor], as: UTF8.self)
                nextExpression = Self.expressionOpeners.contains(text)
                if nextExpression {
                    boundary = Boundary(prefix: prefix, increases: true)
                }
            }
            lastCode = cursor
        }
        if lastCode != nil {
            followsExpressionOpener = nextExpression
        }
        var pairIndex = 0
        var quotedIndex = 0
        for target in row.targets {
            try budget.consume()
            while pairIndex < pairs.count, pairs[pairIndex].upper < target.lower {
                pairIndex += 1
                try budget.consume()
            }
            while quotedIndex < quotations.count, quotations[quotedIndex].upper <= target.lower {
                quotedIndex += 1
                try budget.consume()
            }
            let position = first + target.lower - row.start
            let quoted = quotedIndex < quotations.count && quotations[quotedIndex].lower <= target.lower
            if quoted || position == end && inQuasiquotation {
                result[target] = .inherit
            }
            else if pairIndex < pairs.count,
                pairs[pairIndex].lower <= target.lower, target.upper <= pairs[pairIndex].upper
            {
                result[target] = .expandPair
            }
            else if target.isEmpty, let origin = closers[target.lower] {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: origin,
                    extraLevel: false,
                    in: tree
                )
            }
            else if let boundary, let lastCode, position >= lastCode, target.upper <= row.sourceOffset(end),
                !Self.opaquePosition(position, in: row)
            {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: boundary.prefix,
                    extraLevel: boundary.increases,
                    in: tree
                )
            }
            else {
                result[target] = .inherit
            }
        }
    }

    /// 业务作用：只对真实关联的布局关键字借用开端的原始缩进，模块头保持顶层原空白。
    /// 参数说明:
    /// - word: 原生词法已经确认的完整关键字。
    /// - prefix: 当前物理行真实前导空白。
    /// - firstOnRow: 当前词是该物理行第一个有效代码词时为真。
    /// - expression: 当前位置已由真实运算符或语法头部引向一个表达式时为真。
    /// 返回：可兑现的真实开端或闭合动作，关键字容量耗尽时抛错。
    private mutating func keyword(_ word: String, on prefix: ByteRange, firstOnRow: Bool, expression: Bool)
        throws -> Boundary?
    {
        let depth = delimiters.depth
        switch word {
        case "module" where firstOnRow && depth == 0:
            modulePrefix = prefix
        case "import", "data", "type", "class", "instance", "newtype":
            if firstOnRow, depth == 0 {
                modulePrefix = nil
            }
        case "case":
            guard cases.count < 4096 else {
                throw NateError.message("Haskell 回车缩进超过 4096 个候选 case。")
            }
            cases.append(Header(prefix: prefix, depth: depth))
        case "of":
            if let active = cases.last, active.depth == depth {
                cases.removeLast()
                return Boundary(prefix: active.prefix, increases: true)
            }
        case "let":
            if expression {
                guard bindings.count < 4096 else {
                    throw NateError.message("Haskell 回车缩进超过 4096 个表达式绑定。")
                }
                bindings.append(Header(prefix: prefix, depth: depth))
            }
            return Boundary(prefix: prefix, increases: true)
        case "in":
            // 只有可确认处于表达式内的 let 才能给 in 提供闭合依据，do 中的局部声明不参与匹配。
            if let active = bindings.last, active.depth == depth {
                bindings.removeLast()
                return Boundary(prefix: active.prefix, increases: true)
            }
        case "where":
            if let modulePrefix, depth == 0 {
                self.modulePrefix = nil
                return Boundary(prefix: modulePrefix, increases: false)
            }
            return Boundary(prefix: prefix, increases: true)
        case "do", "then", "else":
            return Boundary(prefix: prefix, increases: true)
        default:
            break
        }
        return nil
    }

    /// 业务作用：确认命名 Haskell 引用的真实前导，模板表达式和普通列表仍由代码分隔符处理。
    /// 参数说明:
    /// - row: 已有原生词法证据的源物理行。
    /// - start: 待识别的实际开方括号位置。
    /// 返回：存在直接相邻的完整引用名称及竖线时为真。
    private static func beginsQuasiquotation(in row: NativeIndentationRow<HaskellScanner>, at start: Int)
        -> Bool
    {
        let end = row.bytes.endIndex
        guard start + 2 < end, row.bytes[start] == 91, row.styles[start] == .operation else {
            return false
        }
        var cursor = start + 1
        let first = row.bytes[cursor]
        guard (65...90).contains(first) || (97...122).contains(first) || first == 95 else {
            return false
        }
        while cursor < end, cursor - start <= 99 {
            let byte = row.bytes[cursor]
            if byte == 124 {
                return row.styles[cursor] == .operation
            }
            guard
                (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                    || byte == 46 || byte == 95 || byte == 39
            else {
                return false
            }
            cursor += 1
        }
        return false
    }

    /// 业务作用：引用语法内的实际闭合端是唯一能重新开放 Haskell 结构识别的位置。
    /// 参数说明:
    /// - row: 当前固定原文的实际物理行。
    /// - start: 引用正文在当前行的已证起点。
    /// - budget: 全部原字节识别共享额度。
    /// 返回：闭合端之后的原字节或真实行尾，仍开放时保留传播状态。
    private mutating func consumeQuasiquotation(
        in row: NativeIndentationRow<HaskellScanner>,
        at start: Int,
        budget: inout ANSILexingBudget
    ) throws -> Int {
        inQuasiquotation = true
        let end = row.bytes.endIndex
        var cursor = start
        while cursor + 1 < end {
            try budget.consume()
            if row.bytes[cursor] == 124, row.bytes[cursor + 1] == 93 {
                inQuasiquotation = false
                return cursor + 2
            }
            cursor += 1
        }
        return end
    }

    /// 业务作用：回车目标若仍处于原生字面、注释或外部指令，只能继承原始空白。
    /// 参数说明:
    /// - position: 目标在当前行切片中的实际原字节位置。
    /// - row: 已完成原生着色及跨行状态的物理源。
    /// 返回：该目标仍属受保护原文时为真。
    private static func opaquePosition(_ position: Int, in row: NativeIndentationRow<HaskellScanner>) -> Bool
    {
        if position == row.bytes.endIndex {
            guard let style = row.ending?.style else {
                return false
            }
            return style.kind == .string || style.kind == .comment || style == .pragma
                || style == .preprocessor
        }
        guard position > row.bytes.startIndex else {
            return false
        }
        let style = row.styles[position]
        return style == row.styles[position - 1]
            && (style.kind == .string || style.kind == .comment || style == .pragma || style == .preprocessor)
    }
}
