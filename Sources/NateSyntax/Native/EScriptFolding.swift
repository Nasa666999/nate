import NateCore

enum EScriptFolding {
    private static let numberMask = 4095
    private static let whiteFlag = 4096
    private static let headerFlag = 8192

    private struct Group {
        let range: ByteRange
        let bytes: [UInt8]
        let styles: [EScriptStyle]
    }

    private struct FoldState {
        var level = 1024
        var nextLevel = 1024
        var visible = false
        var previousStyle = EScriptStyle.plain
        var previousWord = ""
        var wordStart = 0
    }

    /// 业务作用：采用原始 eScript 注释、控制词和真实换行的折叠元数据建立可收起区域。
    /// 参数说明:
    /// - snapshot: 本轮固定且完整的正文。
    /// - language: 当前 eScript 的完整有序词表与样式。
    /// - deadline: 读取、词法和结构折叠共享的截止。
    /// 返回：最多 65536 区域；证据、层级和预算不足时整份拒绝，避免隐藏无确切边界的正文。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let tree = snapshot.text
        let metadata = try levels(tree: tree, language: language, compact: true, budget: &budget)
        var ends = Array(repeating: metadata.count - 1, count: metadata.count)
        var open: [Int] = []
        for (line, entry) in metadata.enumerated() {
            try budget.consume()
            let level = entry & numberMask
            while let previous = open.last, level <= metadata[previous] & numberMask {
                ends[previous] = line - 1
                open.removeLast()
            }
            if entry & headerFlag != 0 {
                open.append(line)
            }
        }
        var result: [FoldRegion] = []
        for (line, entry) in metadata.enumerated() where entry & headerFlag != 0 {
            try budget.consume()
            let end = ends[line]
            if end > line {
                guard result.count < 65_536 else {
                    throw NateError.message("eScript 折叠超过 65536 个完整范围。")
                }
                result.append(
                    FoldRegion(
                        range: ByteRange(tree.lineRange(line).lower, tree.lineRange(end).upper),
                        startLine: line,
                        endLine: end,
                        level: 0
                    )
                )
            }
        }
        try budget.check()
        return result
    }

    /// 业务作用：连续消费同一原文的原生类别，折叠层级必须服从真实前后字符和物理行结束符。
    /// 参数说明:
    /// - tree: 固定原始正文树。
    /// - language: 当前语言定义。
    /// - compact: 空白物理行是否保留原生白行标记。
    /// - budget: 词法级别与折叠范围共用的额度。
    /// 返回：每个物理行的原始层级及标记；缺少词法规则、来源、可表示层级或预算时抛错。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        compact: Bool,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        try budget.check()
        guard tree.byteCount <= 64 * 1_048_576, tree.lineCount <= 1_048_576,
            let rules = EScriptRules(language: language, deadline: budget.deadline)
        else {
            throw NateError.message("eScript 折叠缺少完整规则或超过正文及行数预算。")
        }
        var mode = EScriptStyle.plain
        var state = FoldState()
        var output: [Int] = []
        var current = try group(at: 0, tree: tree, rules: rules, mode: &mode, budget: &budget)
        while let window = current {
            let following = try group(
                at: window.range.upper,
                tree: tree,
                rules: rules,
                mode: &mode,
                budget: &budget
            )
            for index in window.bytes.indices {
                try budget.consume()
                let offset = window.range.lower + index
                let byte = window.bytes[index]
                let next =
                    window.bytes.indices.contains(index + 1)
                    ? window.bytes[index + 1] : following?.bytes.first ?? 0
                let style = window.styles[index]
                let nextStyle =
                    window.styles.indices.contains(index + 1)
                    ? window.styles[index + 1] : following?.styles.first ?? .plain
                let atEnd = byte == 10 || byte == 13 && next != 10
                if style.kind == .comment {
                    if state.previousStyle.kind != .comment {
                        state.nextLevel += 1
                    }
                    else if nextStyle.kind != .comment, !atEnd {
                        state.nextLevel -= 1
                    }
                    if style == .lineComment, byte == 47, next == 47 {
                        switch tree.byte(at: offset + 2) {
                        case 123:
                            state.nextLevel += 1
                        case 125:
                            state.nextLevel -= 1
                        default:
                            break
                        }
                    }
                }
                if state.previousStyle == .plain, style == .control {
                    state.wordStart = offset
                }
                if style == .control, Self.word(byte), !Self.word(next) {
                    let end = min(state.wordStart + 31, offset + 1)
                    let raw = tree.bytes(in: ByteRange(state.wordStart, end))
                    let word = String(
                        decoding: raw.prefix(while: { $0 != 0 }).map {
                            (65...90).contains($0) ? $0 + 32 : $0
                        },
                        as: UTF8.self
                    )
                    state.nextLevel += change(for: word, after: state.previousWord)
                    state.previousWord = word
                }
                if atEnd {
                    // 只有见到实际行结束才可标记可收起的标题，末行的未闭合结构不能继续隐藏正文。
                    guard (0...numberMask).contains(state.nextLevel) else {
                        throw NateError.message("eScript 折叠层级超出原生范围，正文保持可见。")
                    }
                    let flags =
                        state.visible
                        ? (state.nextLevel > state.level ? headerFlag : 0) : (compact ? whiteFlag : 0)
                    output.append(state.level | flags)
                    state.level = state.nextLevel
                    state.previousWord = ""
                    state.visible = false
                }
                if byte != 32 && !(9...13).contains(byte) {
                    state.visible = true
                }
                state.previousStyle = style
            }
            current = following
        }
        output.append(state.level)
        // 物理行计数失配将使折叠指向错误正文，拒绝发布当前全部候选。
        guard output.count == tree.lineCount else {
            throw NateError.invalidRange
        }
        try budget.check()
        return output
    }

    /// 业务作用：读取单个完整续行组的原字节类别，为组末提供后继字节和注释资格。
    /// 参数说明:
    /// - offset: 当前实际物理行的首字节。
    /// - tree: 所有组共用的固定正文。
    /// - rules: 文档的完整词法规则。
    /// - mode: 前组已经确认的活动词法状态。
    /// - budget: 读取和折叠共享的额度。
    /// 返回：本组字节和明确类别，在真实 EOF 时为空。
    private static func group(
        at offset: Int,
        tree: PieceTree,
        rules: EScriptRules,
        mode: inout EScriptStyle,
        budget: inout ANSILexingBudget
    ) throws -> Group? {
        if offset == tree.byteCount {
            return nil
        }
        let group = try EScriptLexing.readGroup(in: tree, at: offset, budget: &budget)
        let output = try EScriptScanner.scan(group.bytes, initial: mode, rules: rules, budget: &budget)
        mode = output.ending
        return Group(range: group.range, bytes: group.bytes, styles: output.styles)
    }

    /// 业务作用：eScript 折叠在控制组名称结束时使用实际 ASCII 边界，句点仍属于折叠比较边界。
    /// 参数说明:
    /// - byte: 原文字节或真实 EOF 哨兵。
    /// 返回：原生折叠仍视作词的一部分时为真。
    private static func word(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || byte == 46 || byte == 95
    }

    /// 业务作用：从已经确认的控制词推进行级，前置 end 以及同一行的 else if 采用明确的上下文规则。
    /// 参数说明:
    /// - word: 当前已观察到完整终点的控制词。
    /// - previous: 同一物理行中上一个控制词。
    /// 返回：当前控制词对行级的净变化。
    private static func change(for word: String, after previous: String) -> Int {
        if previous == "end" {
            return 0
        }
        if word == "elseif" || previous == "else" && word == "if" {
            return -1
        }
        switch word {
        case "for", "foreach", "program", "function", "while", "case", "if":
            return 1
        case "endfor", "endforeach", "endprogram", "endfunction", "endwhile", "endcase", "endif":
            return -1
        default:
            return 0
        }
    }
}
