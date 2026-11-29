import NateCore

struct COBOLIndentationPlan {
    private enum Block: String {
        case conditional = "end-if"
        case choice = "end-evaluate"
        case perform = "end-perform"
    }

    private struct Frame {
        let block: Block
        let prefix: ByteRange
        var whenPrefix: ByteRange?
    }

    private struct Item {
        let start: Int
        let end: Int
        let word: String?
        let period: Bool
    }

    private var frames: [Frame] = []
    private var alignment = NativeIndentationAlignment()

    /// 业务作用：COBOL 回车只在固定格式的真实代码区域继承匹配语句的缩进。
    /// 参数说明:
    /// - snapshot: 本次全部换行目标所属的固定正文。
    /// - language: 同一原文已绑定的 COBOL 词表和样式。
    /// - ranges: 已确认的实际换行目标。
    /// - deadline: 前置原文、词法及所有输入目标共用的截止。
    /// - permit: 当前操作仍可继续处理的资格。
    /// 返回：完整的多目标换行动作；原文或预算不足时整体失败。
    static func actions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        var plan = Self()
        var result: [ByteRange: NewlineIndentationAction] = [:]
        try NativeIndentationSource<COBOLScanner>.scan(
            in: snapshot.text,
            ranges: ranges,
            rules: COBOLScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, tree: snapshot.text, result: &result, budget: &budget)
        }
        return result
    }

    /// 业务作用：区分原始固定列、可执行语句和真实句号，为同一物理行的全部输入共用上下文。
    /// 参数说明:
    /// - row: 当前完整原字节和由 COBOL 扫描器确认的实际样式。
    /// - tree: 提供真实前导空白的同一原文。
    /// - result: 尚未对编辑器发布的动作映射。
    /// - budget: 原文范围及所有目标共用的额度。
    /// 返回：完整填充当前行的动作。没有准确固定列时沿用原前导空白。
    private mutating func prepare(
        _ row: NativeIndentationRow<COBOLScanner>,
        tree: PieceTree,
        result: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let leading = row.bytes.prefix { $0 == 32 || $0 == 9 }.count
        let contents = row.bytes.startIndex + leading
        let prefix = ByteRange(row.start, row.start + leading)
        let fixedArea = (7...71).contains(leading) && row.bytes.prefix(leading).allSatisfy { $0 == 32 }
        var front: ByteRange?
        var after: (prefix: ByteRange, extraLevel: Bool)?
        var end: Int?
        var pairs: Set<ByteRange> = []
        if contents < row.bytes.endIndex, !Self.nonCode(row.styles[contents]) {
            if fixedArea {
                // 固定格式第 72 列后的标识区域不能提供结束词或括号。
                let codeEnd = min(row.bytes.endIndex, row.bytes.startIndex + 72)
                let code = NativeIndentationRow<COBOLScanner>(
                    bytes: row.bytes[..<codeEnd],
                    styles: row.styles[..<codeEnd],
                    start: row.start,
                    targets: row.targets,
                    ending: row.ending
                )
                let items = try Self.items(code, startingAt: contents, budget: &budget)
                if let first = items.first, let last = items.last {
                    end = row.sourceOffset(last.end)
                    if leading >= 11 {
                        (front, after) = try begin(items, prefix: prefix)
                        pairs = try code.expandablePairs(operation: .operation, budget: &budget) {
                            row.bytes[$0] == 40 && $0 >= contents
                        }
                    }
                    // 真正的句末结束当前全部控制范围。数值小数点和字面里的句点保持原作用域。
                    for item in items {
                        try budget.consume()
                        if item.period, let outer = frames.first {
                            after = (outer.prefix, false)
                            frames.removeAll()
                        }
                        else if let word = item.word, let block = Block(rawValue: word),
                            let frame = frames.last, frame.block == block
                        {
                            frames.removeLast()
                            if first.start == item.start {
                                front = frame.prefix
                            }
                            after = (frame.prefix, false)
                        }
                    }
                }
            }
            else {
                // 源格式或指示列无法确认时，不把之前的固定列范围当成新行的结构依据。
                frames.removeAll()
            }
        }
        for target in row.targets {
            try budget.consume()
            let local = row.bytes.startIndex + target.lower - row.start
            if pairs.contains(target) {
                result[target] = .expandPair
            }
            else if target.isEmpty, local == contents, let front {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: front,
                    extraLevel: false,
                    in: tree
                )
            }
            else if let end, let after, target.lower >= end,
                target.upper <= row.sourceOffset(row.bytes.endIndex),
                local == row.bytes.endIndex || !Self.nonCode(row.styles[local])
            {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: after.prefix,
                    extraLevel: after.extraLevel,
                    in: tree
                )
            }
            else {
                result[target] = .inherit
            }
        }
    }

    /// 业务作用：固定区内只用已确认的语句首词和实际分支推进同一段的控制范围。
    /// 参数说明:
    /// - items: 当前物理行中由原始样式证实的代码项。
    /// - prefix: 当前行完整的原始前导空白。
    /// 返回：可证实的分支对齐和随后换行的约束；深度不足以确认时不交付部分状态。
    private mutating func begin(
        _ items: [Item],
        prefix: ByteRange
    ) throws -> (front: ByteRange?, after: (prefix: ByteRange, extraLevel: Bool)?) {
        let block: Block
        switch items[0].word {
        case "if":
            block = .conditional
        case "evaluate":
            block = .choice
        case "perform" where Self.inlinePerform(items):
            block = .perform
        case "else" where frames.last?.block == .conditional:
            guard let frame = frames.last else {
                return (nil, nil)
            }
            return (frame.prefix, (frame.prefix, true))
        case "when" where frames.last?.block == .choice:
            let index = frames.count - 1
            let branch = frames[index].whenPrefix ?? prefix
            frames[index].whenPrefix = branch
            return (branch, (branch, true))
        default:
            return (nil, nil)
        }
        // 深度超出范围时整批停止。遗失父级后不能从猜测出的较浅缩进继续编辑。
        guard frames.count < 4096 else {
            throw NateError.message("COBOL 回车的未闭合语句超过结构深度预算。")
        }
        frames.append(Frame(block: block, prefix: prefix, whenPrefix: nil))
        return (nil, (prefix, true))
    }

    /// 业务作用：仅能确认为行内 PERFORM 时增加层级，调用其它段落的已有写法沿用本行缩进。
    /// 参数说明:
    /// - items: 从实际 PERFORM 开始的已确认词元。
    /// 返回：无段落名的明确行内形式为真。
    private static func inlinePerform(_ items: [Item]) -> Bool {
        if items.count == 1 {
            return true
        }
        guard let second = items[1].word else {
            return false
        }
        return ["until", "varying", "with", "test", "forever"].contains(second)
            || items.count > 2 && items[2].word == "times"
    }

    /// 业务作用：从原生色号分离实际词、原样字面和能终止全部语句的分隔句号。
    /// 参数说明:
    /// - row: 当前真实物理行的原字节及对应色号。
    /// - start: 当前实际固定列正文起点。
    /// - budget: 前置词法与当前词元共享的读取额度。
    /// 返回：按真实顺序排列的结构依据，行末注释和预处理不参与。
    private static func items(
        _ row: NativeIndentationRow<COBOLScanner>,
        startingAt start: Int,
        budget: inout ANSILexingBudget
    ) throws -> [Item] {
        var output: [Item] = []
        var cursor = start
        while cursor < row.bytes.endIndex {
            try budget.consume()
            let byte = row.bytes[cursor]
            let style = row.styles[cursor]
            if [.comment, .lineComment, .documentation, .directive].contains(style) {
                break
            }
            if COBOLScanner.whitespace(byte) {
                cursor += 1
                continue
            }
            let first = cursor
            cursor += 1
            let named = [.statement, .declaration, .reserved, .identifier, .number].contains(style)
            if named || style == .string || style == .character {
                while cursor < row.bytes.endIndex, row.styles[cursor] == style,
                    (style == .string || style == .character || !COBOLScanner.whitespace(row.bytes[cursor]))
                {
                    try budget.consume()
                    cursor += 1
                }
            }
            let word =
                named && cursor - first < 100
                ? String(decoding: row.bytes[first..<cursor], as: UTF8.self).lowercased() : nil
            let period =
                style == .operation && byte == 46
                && (cursor == row.bytes.endIndex || COBOLScanner.whitespace(row.bytes[cursor]))
            output.append(Item(start: first, end: cursor, word: word, period: period))
        }
        return output
    }

    /// 业务作用：指示列注释、预处理和引号内部不能取得标识结构的资格。
    /// 参数说明:
    /// - style: 当前实际 COBOL 原生字节样式。
    /// 返回：当前字节属于受保护的非结构内容时为真。
    private static func nonCode(_ style: COBOLStyle) -> Bool {
        [.comment, .lineComment, .documentation, .directive, .string, .character].contains(style)
    }
}
