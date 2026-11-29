import NateCore

enum PostScriptFolding {
    private static let base = 1024

    /// 业务作用：只从 PostScript 词法确认的过程花括号发布真实折叠区域。
    /// 参数说明:
    /// - snapshot: 当前固定正文及修订。
    /// - language: 与正文使用的 PostScript 词表及样式。
    /// - deadline: 读取、着色和层级发布的共同截止。
    /// 返回：来源范围内的完整区域，规则或额度失效时拒绝部分结构。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let tree = snapshot.text
        let metadata = try levels(
            tree: tree,
            language: language,
            compact: true,
            deadline: deadline,
            budget: &budget
        )
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "PostScript",
            compact: true,
            budget: &budget
        )
    }

    /// 业务作用：对同一来源的实际物理行，区分代码过程、受保护字面和紧凑空白。
    /// 参数说明:
    /// - tree: 此次分析固定的不可变原文。
    /// - language: 当前语言的完整词表及样式。
    /// - compact: 是否保留原生空行标记。
    /// - deadline: 扫描和输出共用的截止。
    /// - budget: 所有行的累计工作额度。
    /// 返回：每个真实物理行的完整层级和标志，范围或容量不足时整份抛错。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        compact: Bool,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = PostScriptScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("PostScript 折叠要求完整规则且正文最多 64 MiB 或 1048576 个物理行。")
        }
        var state = PostScriptScanner.initial
        var result: [Int] = []
        result.reserveCapacity(tree.lineCount)
        var position = 0
        var level = base
        while position < tree.byteCount {
            let row = try PostScriptScanner.preparedRow(
                in: tree,
                at: position,
                initial: state,
                rules: rules,
                budget: &budget
            )
            position = row.range.upper
            state = row.ending
            // 原生过程规则只在看见真实结束符时发布层级，未终止末行仍维持初始层级。
            guard row.bytes.last == 10 || row.bytes.last == 13 else {
                break
            }
            var next = level
            var whitespace = true
            for index in row.bytes.indices {
                try budget.consume()
                let byte = row.bytes[index]
                whitespace = whitespace && (byte == 32 || (9...13).contains(byte))
                if row.styles[index] == .procedureDelimiter {
                    switch byte {
                    case 123:
                        next += 1
                    case 125:
                        next -= 1
                    default:
                        break
                    }
                }
            }
            // 层级越过原生数字位域会影响标志位，整份拒绝以免隐藏不相关的实际正文。
            guard (0...NativeFoldLevels.numberMask).contains(next) else {
                throw NateError.message("PostScript 折叠层级超出可表达范围。")
            }
            var value = level | (next << 16)
            if compact, whitespace {
                value |= NativeFoldLevels.whiteFlag
            }
            if level < next {
                value |= NativeFoldLevels.headerFlag
            }
            result.append(value)
            level = next
        }
        result.append(base)
        try budget.check()
        return result
    }
}
