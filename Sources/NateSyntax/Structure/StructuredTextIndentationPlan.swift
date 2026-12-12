import NateCore

struct StructuredTextIndentationPlan {
    private struct Frame {
        let closer: String
        let prefix: ByteRange
    }

    private struct Statement {
        var first: String?
        var last: String?
        var firstIndex = 0
        var end = 0
        var count = 0
        var semicolons = 0
        var balanced = true
        var mismatched = false
        var terminators: Set<String> = []
    }

    private struct Header {
        let first: String
        let terminator: String
        let prefix: ByteRange
        var hasArguments: Bool
    }

    private static let controlHeaders = [
        "if": "then", "elsif": "then", "case": "of", "for": "do", "while": "do",
    ]
    private static let declarationHeaders: Set<String> = [
        "program", "function", "function_block", "configuration", "resource", "type", "struct",
        "var", "var_input", "var_output", "var_in_out", "var_temp", "var_external", "var_access",
        "var_config", "var_global",
    ]

    private var frames: [Frame] = []
    private var pendingHeader: Header?
    private var delimiters = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()

    /// 业务作用：让全部换行目标基于同一份 Structured Text 原文与词法传播确定缩进。
    /// 参数说明:
    /// - snapshot: 当前输入占用的不可变正文与修订。
    /// - language: Structured Text 的词表和原生样式。
    /// - ranges: 已验证的实际换行目标。
    /// - deadline: 分析与交付的共同截止。
    /// - permit: 当前编辑动作的继续资格。
    /// 返回：全部目标的结构或继承动作；没有完整词法或执行资格时整批失败。
    static func actions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        var plan = Self()
        var result: [ByteRange: NewlineIndentationAction] = [:]
        try NativeIndentationSource<StructuredTextScanner>.scan(
            in: snapshot.text,
            ranges: ranges,
            rules: StructuredTextScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, tree: snapshot.text, result: &result, budget: &budget)
        }
        return result
    }

    /// 业务作用：将真实块和正确匹配的分支锚定在实际开端的原空白，并保护字面和未完成输入。
    /// 参数说明:
    /// - row: 当前物理行的完整词法与输入目标。
    /// - tree: 原前缀和目标使用的同一不可变正文。
    /// - result: 事务尚未交付的逐目标动作。
    /// - budget: 扫描和全部动作共用的额度。
    /// 返回：结构可证时对齐或增级，其余位置维持当前行的缩进。
    private mutating func prepare(
        _ row: NativeIndentationRow<StructuredTextScanner>,
        tree: PieceTree,
        result: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let leading = row.bytes.prefix { $0 == 32 || $0 == 9 }.count
        let prefix = ByteRange(row.start, row.start + leading)
        let statement = try self.statement(in: row, prefix: prefix, budget: &budget)
        let header = finishHeader(statement, prefix: prefix)
        let closer = frames.last?.closer
        var origin: ByteRange?
        var addedLevel = false
        if header != nil || statement.balanced, let first = header?.first ?? statement.first {
            let completeControl = header != nil
            if first == closer, statement.count == 1 || statement.count == 2 && statement.last == ";" {
                origin = frames.removeLast().prefix
            }
            else if (first == "else" && statement.count == 1 || first == "elsif" && completeControl),
                closer == "end_if" || first == "else" && closer == "end_case"
            {
                origin = frames.last?.prefix
                addedLevel = true
            }
            else if statement.semicolons == 0,
                completeControl && first != "elsif" || first == "repeat" && statement.count == 1
                    || Self.declarationHeaders.contains(first)
                        && (first.hasPrefix("var") || first == "struct" || statement.count >= 2)
            {
                // 结束词只允许消费同名的当前内层块，未闭合或错配不能改变外层锚点。
                guard frames.count < 4096 else {
                    throw NateError.message("Structured Text 结构缩进超过 4096 层。")
                }
                let opening = header?.prefix ?? prefix
                frames.append(
                    Frame(closer: first.hasPrefix("var") ? "end_var" : "end_" + first, prefix: opening)
                )
                origin = opening
                addedLevel = true
            }
        }
        for target in row.targets {
            try budget.consume()
            let offset = row.bytes.startIndex + target.lower - row.start
            let atCodeEnd =
                offset >= statement.end && offset <= row.bytes.endIndex
                && (offset == row.bytes.endIndex || row.styles[offset] == .plain)
                && row.ending != .comment
            if target.isEmpty, let origin,
                atCodeEnd || offset == statement.firstIndex && origin != prefix && header?.prefix != origin
            {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: origin,
                    extraLevel: atCodeEnd && addedLevel,
                    in: tree
                )
            }
            else {
                result[target] = .inherit
            }
        }
    }

    /// 业务作用：把跨物理行的控制头绑定到开端空白，只有实际结束关键字与匹配的分隔符才授予块缩进。
    /// 参数说明:
    /// - statement: 当前行已验证的代码词、终点与配对证据。
    /// - prefix: 当前物理行的原缩进范围。
    /// 返回：控制头完整时提供开端。注释行可保持等待，错配、语句分隔或其它控制头撤销旧等待。
    private mutating func finishHeader(_ statement: Statement, prefix: ByteRange) -> Header? {
        if statement.count == 0 {
            return nil
        }
        let first = statement.first
        if var header = pendingHeader {
            pendingHeader = nil
            let startsAnotherStatement =
                first.map {
                    Self.controlHeaders[$0] != nil || Self.declarationHeaders.contains($0)
                        || $0.hasPrefix("end_") || ["else", "repeat", "until", "return", "exit"].contains($0)
                } ?? false
            if !startsAnotherStatement, statement.semicolons == 0, !statement.mismatched {
                if statement.last == header.terminator, delimiters.isEmpty,
                    statement.count > 1 || header.hasArguments
                {
                    return header
                }
                if !statement.terminators.contains(header.terminator) {
                    header.hasArguments = true
                    pendingHeader = header
                }
                return nil
            }
        }
        guard let first, let terminator = Self.controlHeaders[first],
            statement.semicolons == 0, !statement.mismatched
        else {
            return nil
        }
        let header = Header(
            first: first,
            terminator: terminator,
            prefix: prefix,
            hasArguments: statement.count > 1
        )
        if statement.last == terminator, statement.balanced, statement.count > 2 {
            return header
        }
        if !statement.terminators.contains(terminator) {
            pendingHeader = header
        }
        return nil
    }

    /// 业务作用：只从可见代码获得行首、结束标记和配对证据，注释和字面不能建立结构。
    /// 参数说明:
    /// - row: 当前完整物理行及已分类的原字节。
    /// - prefix: 当前行物理前导空白，用于绑定括号归属。
    /// - budget: 当前全部目标沿用的分析额度。
    /// 返回：有界的单行语句摘要与真实括号状态。
    private mutating func statement(
        in row: NativeIndentationRow<StructuredTextScanner>,
        prefix: ByteRange,
        budget: inout ANSILexingBudget
    ) throws -> Statement {
        var result = Statement(balanced: delimiters.isEmpty)
        var cursor = row.bytes.startIndex
        while cursor < row.bytes.endIndex {
            let index = cursor
            let byte = row.bytes[index]
            let style = row.styles[index]
            cursor += 1
            try budget.consume()
            if byte == 32 || byte == 9 || style.kind == .comment {
                continue
            }
            var word: String?
            if style == .keyword {
                while cursor < row.bytes.endIndex && row.styles[cursor] == .keyword {
                    try budget.consume()
                    cursor += 1
                }
                word = String(
                    decoding: row.bytes[index..<cursor].map(NativeBasicCharacters.lowercase),
                    as: UTF8.self
                )
                if let word, word == "then" || word == "of" || word == "do" {
                    result.terminators.insert(word)
                }
            }
            else if style == .operation {
                switch byte {
                case 40, 91:
                    try delimiters.open(byte, at: prefix, languageName: "Structured Text")
                case 41, 93:
                    if delimiters.close(byte) == nil {
                        result.balanced = false
                        result.mismatched = true
                    }
                case 59:
                    result.semicolons += 1
                    word = ";"
                default:
                    break
                }
            }
            if result.count == 0 {
                result.first = word
                result.firstIndex = index
            }
            result.last = word
            result.end = cursor
            result.count += 1
        }
        result.balanced = result.balanced && delimiters.isEmpty
        return result
    }
}
