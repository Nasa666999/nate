import NateCore

struct SASIndentationPlan {
    private typealias Kind = SASIndentationLexer.Kind
    private typealias Token = SASIndentationLexer.Token

    private enum Scope: Equatable {
        case data
        case group
        case macro(String)
        case macroGroup
    }

    private enum RawDataTerminator {
        case semicolon
        case fourColumns
    }

    private struct Block {
        let scope: Scope
        let prefix: ByteRange
    }

    private struct Boundary {
        let prefix: ByteRange
        let increases: Bool
        var closer: Int?
    }

    private struct Statement {
        static let empty = Statement(
            start: 0,
            prefix: ByteRange(0, 0),
            head: .other,
            previous: .other,
            count: 0
        )

        let start: Int
        let prefix: ByteRange
        let head: Kind
        var second: Kind?
        var previous: Kind
        var count = 1
        var branch: Scope?

        /// 业务作用：在实际语句的顶层识别行内条件块，避免把表达式或赋值中的名称当作正文开端。
        /// 参数说明:
        /// - kind: 同一物理源中已经完成保护检查的词元。
        /// - topLevel: 该词位于表达式括号之外时为真。
        /// 返回：记录完整首词及可能的分支块，不改动文档。
        mutating func append(_ kind: Kind, topLevel: Bool) {
            if second == nil {
                second = kind
            }
            if topLevel {
                switch (head, previous, kind) {
                case (.word("if"), .word("then"), .word("do")),
                    (.word("else"), .word("then"), .word("do")),
                    (.word("else"), .word("else"), .word("do")),
                    (.word("when"), .marker(41), .word("do")),
                    (.word("otherwise"), .word("otherwise"), .word("do")):
                    branch = .group
                case (.word("%if"), .word("%then"), .word("%do")),
                    (.word("%else"), .word("%then"), .word("%do")),
                    (.word("%else"), .word("%else"), .word("%do")):
                    branch = .macroGroup
                case (_, .word("do"), .marker(61)), (_, .word("%do"), .marker(61)):
                    branch = nil
                default:
                    break
                }
            }
            previous = kind
            count += 1
        }

        /// 业务作用：确认一条无循环参数或具有名称参数的独立 DO 语句。
        /// 参数说明: 无。
        /// 返回：直接开始循环正文时为真，具有赋值或调用前缀时保持原缩进。
        var directlyOpensGroup: Bool {
            if second == nil {
                return true
            }
            if case .word = second {
                return true
            }
            return false
        }
    }

    private var lexer = SASIndentationLexer()
    private var alignment = NativeIndentationAlignment()
    private var delimiters = NativeIndentationDelimiters()
    private var blocks: [Block] = []
    private var statement = Statement.empty
    private var rawDataTerminator: RawDataTerminator?
    private var inProcedure = false

    /// 业务作用：在固定 SAS 正文中准备全部回车，保护引号、宏引号、原始数据和表达式。
    /// 参数说明:
    /// - snapshot: 所有光标共同绑定的固定原文及其修订。
    /// - ranges: 已核对原字节边界的完整输入目标。
    /// - deadline: 词法、结构与交回动作共用的截止。
    /// - permit: 当前输入仍能安全准备及交回的资格。
    /// 返回：全部回车动作。来源、容量或输入资格失效时整体抛错。
    static func actions(
        snapshot: DocumentSnapshot,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        let tree = snapshot.text
        var plan = Self()
        var result: [ByteRange: NewlineIndentationAction] = [:]
        try IndentationPhysicalRows.scan(in: tree, ranges: ranges, deadline: deadline, permit: permit) {
            physical,
            body,
            targets,
            budget in
            // 单行上限在展开原字节前核对，先前目标不会因后继超量而半提交。
            guard physical.count <= 1_048_576 else {
                throw NateError.message("SAS 结构缩进的物理行超过 1 MiB。")
            }
            try plan.prepare(body, targets: targets, in: tree, to: &result, budget: &budget)
        }
        return result
    }

    /// 业务作用：用一次物理行分析供多个光标共用作用域、原空白及保护范围。
    /// 参数说明:
    /// - body: 此物理行去除行尾后的原字节范围。
    /// - targets: 当前行已按原字节排序的输入目标。
    /// - tree: 所有语句、前缀和目标所属的固定正文。
    /// - result: 尚未交回的完整动作集合。
    /// - budget: 正文扫描、结构及输入目标共同额度。
    /// 返回：取得同一文档来源的逐目标动作，跨行状态保留至下一实际物理行。
    private mutating func prepare(
        _ body: ByteRange,
        targets: [ByteRange],
        in tree: PieceTree,
        to result: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let bytes = tree.bytes(in: body)
        if let terminator = rawDataTerminator {
            // 原始数据里的引号和语句都没有代码作用，只有独立的结束记录能重新开放结构识别。
            for _ in bytes {
                try budget.consume()
            }
            let endsData: Bool
            switch terminator {
            case .semicolon:
                let record = bytes.drop(while: Self.horizontal)
                endsData = record.first == 59 && record.dropFirst().allSatisfy(Self.horizontal)
            case .fourColumns:
                endsData = bytes.starts(with: [59, 59, 59, 59])
            }
            if endsData {
                rawDataTerminator = nil
            }
            for target in targets {
                try budget.consume()
                result[target] = .inherit
            }
            return
        }
        let prefix = ByteRange(body.lower, body.lower + bytes.prefix(while: Self.horizontal).count)
        let tokens = try lexer.tokens(in: bytes, at: body.lower, budget: &budget)
        var beforeCloser: [Int: ByteRange] = [:]
        var pairs: [ByteRange] = []
        var lastCode = body.lower
        var boundary: Boundary?
        var previous: Token?
        for token in tokens {
            try budget.consume()
            if token.kind == .comment {
                previous = nil
                continue
            }
            let former = previous
            previous = token
            lastCode = token.span.upper
            let precedingBoundary = boundary
            boundary = nil
            if token.kind == .marker(59), delimiters.isEmpty {
                let completion = try endStatement()
                if let completion {
                    boundary = completion
                }
                else if let closer = precedingBoundary?.closer, closer == former?.span.lower {
                    boundary = precedingBoundary
                }
            }
            else {
                boundary = try consume(token, on: prefix)
                if token.kind == .marker(41) && former?.kind == .marker(40)
                    || token.kind == .marker(93) && former?.kind == .marker(91)
                    || token.kind == .marker(125) && former?.kind == .marker(123),
                    let former
                {
                    pairs.append(ByteRange(former.span.upper, token.span.lower))
                }
            }
            if let closer = boundary?.closer, let origin = boundary?.prefix, origin.lower < body.lower {
                beforeCloser[closer] = origin
            }
        }

        var tokenIndex = 0
        var pairIndex = 0
        for target in targets {
            try budget.consume()
            while tokenIndex < tokens.count, tokens[tokenIndex].span.upper <= target.lower {
                try budget.consume()
                tokenIndex += 1
            }
            while pairIndex < pairs.count, pairs[pairIndex].upper < target.lower {
                try budget.consume()
                pairIndex += 1
            }
            if pairIndex < pairs.count, target.lower >= pairs[pairIndex].lower,
                target.upper <= pairs[pairIndex].upper
            {
                result[target] = .expandPair
            }
            else if target.isEmpty, let origin = beforeCloser[target.lower] {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: origin,
                    extraLevel: false,
                    in: tree
                )
            }
            else if target.lower >= lastCode, target.upper <= body.upper, let boundary,
                !isOpaque(at: target.lower, in: tokens, from: tokenIndex, end: body.upper)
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

    /// 业务作用：保留完整语句起点及真实表达式括号，区分跨行条件正文和闭合端。
    /// 参数说明:
    /// - token: 当前原始物理行中的下一个非注释词元。
    /// - prefix: 当前行的实际前导空白范围。
    /// 返回：可由该词单独证明的行尾或闭合动作，括号容量耗尽时抛错。
    private mutating func consume(_ token: Token, on prefix: ByteRange) throws -> Boundary? {
        var boundary: Boundary?
        switch token.kind {
        case .marker(40), .marker(91), .marker(123):
            if case .marker(let opener) = token.kind {
                try delimiters.open(opener, at: prefix, languageName: "SAS")
                boundary = Boundary(prefix: prefix, increases: true)
            }
        case .marker(41), .marker(93), .marker(125):
            if case .marker(let closer) = token.kind, let origin = delimiters.close(closer) {
                boundary = Boundary(
                    prefix: origin,
                    increases: origin == prefix && delimiters.lastOrigin == prefix,
                    closer: token.span.lower
                )
            }
        default:
            break
        }

        if statement.count == 0 {
            statement = Statement(
                start: token.span.lower,
                prefix: prefix,
                head: token.kind,
                previous: token.kind
            )
        }
        else {
            statement.append(token.kind, topLevel: delimiters.isEmpty)
        }
        guard delimiters.isEmpty else {
            return boundary
        }
        let dataBranch = statement.head == .word("if") && token.kind == .word("then") && !inProcedure
        let macroBranch = statement.head == .word("%if") && token.kind == .word("%then")
        if dataBranch || macroBranch {
            return Boundary(prefix: statement.prefix, increases: true)
        }
        return boundary
    }

    /// 业务作用：在真实分号结算明确的组和 DATA 步，按语句起点保持跨行原缩进。
    /// 参数说明: 无。
    /// 返回：已确认的结构变化；未知语句或不匹配的闭合端没有缩进权威。
    private mutating func endStatement() throws -> Boundary? {
        guard statement.count > 0 else {
            return nil
        }
        let completed = statement
        statement = .empty
        let origin = completed.prefix
        if let scope = completed.branch, scope == .macroGroup || !inProcedure {
            return try open(scope, at: origin)
        }
        switch completed.head {
        case .word("%macro"):
            if case .word(let name) = completed.second, !name.isEmpty {
                return try open(.macro(name), at: origin)
            }
        case .word("%mend"):
            if case .macro(let name) = blocks.last?.scope,
                completed.count == 1 || completed.count == 2 && completed.second == .word(name)
            {
                return close(.macro(name), for: completed)
            }
        case .word("%do") where completed.directlyOpensGroup:
            return try open(.macroGroup, at: origin)
        case .word("%end") where completed.count == 1:
            return close(.macroGroup, for: completed)
        case .word("proc"), .word("data"):
            if completed.second == .literal || completed.second != nil && completed.directlyOpensGroup,
                blocks.last?.scope != .group
            {
                // 新步可以隐式结束旧 DATA 步，但不得跨越仍开放的任意语句组。
                if blocks.last?.scope == .data {
                    blocks.removeLast()
                }
                inProcedure = completed.head == .word("proc")
                if !inProcedure {
                    return try open(.data, at: origin)
                }
            }
        case .word("quit") where completed.count == 1:
            inProcedure = false
        case .word("run")
        where completed.count == 1 || completed.second == .word("cancel") && completed.count == 2:
            return close(.data, for: completed)
        case .word("do") where !inProcedure && completed.directlyOpensGroup:
            return try open(.group, at: origin)
        case .word("select") where !inProcedure && (completed.count == 1 || completed.second == .marker(40)):
            return try open(.group, at: origin)
        case .word("end") where !inProcedure && completed.count == 1:
            return close(.group, for: completed)
        case .word("datalines"), .word("cards"), .word("lines"):
            if blocks.last?.scope == .data, completed.count == 1 {
                rawDataTerminator = .semicolon
            }
        case .word("datalines4"), .word("cards4"), .word("lines4"):
            if blocks.last?.scope == .data, completed.count == 1 {
                rawDataTerminator = .fourColumns
            }
        default:
            break
        }
        return nil
    }

    /// 业务作用：为完整 SAS 开端保存真实物理前缀，并保持整次编辑的结构容量上限。
    /// 参数说明:
    /// - scope: 由完整语句确认的块类别。
    /// - prefix: SAS 实际语句开头所在物理行的原水平空白。
    /// 返回：正文增加一级的动作，超过 4096 层时整批抛错。
    private mutating func open(_ scope: Scope, at prefix: ByteRange) throws -> Boundary {
        // 超限时不能使用不完整的开端栈推定后面任一光标的对齐。
        guard blocks.count < 4096 else {
            throw NateError.message("SAS 语言缩进超过 4096 层语句块。")
        }
        blocks.append(Block(scope: scope, prefix: prefix))
        return Boundary(prefix: prefix, increases: true)
    }

    /// 业务作用：只有与当前实际最内层相符的结束语句可使用开端原空白。
    /// 参数说明:
    /// - scope: 完整结束语句声明的作用域。
    /// - completed: 提供实际闭合词起点和当前行原空白的完整语句。
    /// 返回：真实开端的闭合动作，缺少相符开端时为空并保留现有层级。
    private mutating func close(_ scope: Scope, for completed: Statement) -> Boundary? {
        // 不跨越不同类别的活跃块；未完成的编辑不能把更外层当成当前闭合端。
        guard blocks.last?.scope == scope else {
            return nil
        }
        let opening = blocks.removeLast()
        return Boundary(
            prefix: opening.prefix,
            increases: opening.prefix == completed.prefix && blocks.last?.prefix == opening.prefix,
            closer: completed.start
        )
    }

    /// 业务作用：限制原字节中的注释和字面区域，避免在保护内容里使用实际代码缩进。
    /// 参数说明:
    /// - offset: 当前回车的实际源字节。
    /// - tokens: 当前物理行的全部词元。
    /// - index: 首个结束于当前源字节之后的候选词元下标。
    /// - end: 当前物理行的正文结束位置。
    /// 返回：仍处于受保护正文内部时为真。
    private func isOpaque(at offset: Int, in tokens: [Token], from index: Int, end: Int) -> Bool {
        if offset == end {
            return lexer.holdsOpaqueText
        }
        guard index < tokens.count else {
            return false
        }
        let token = tokens[index]
        return (token.kind == .comment || token.kind == .literal)
            && (token.span.lower < offset || token.span.lower == offset && token.continues)
    }

    /// 业务作用：只用可由编辑器直接保留的水平原字节作为缩进或数据终止记录的外围空白。
    /// 参数说明:
    /// - byte: 实际物理行中的字节。
    /// 返回：空格或真 Tab 时为真。
    private static func horizontal(_ byte: UInt8) -> Bool {
        byte == 9 || byte == 32
    }
}
