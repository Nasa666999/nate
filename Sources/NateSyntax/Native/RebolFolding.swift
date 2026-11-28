import NateCore

enum RebolFolding {
    /// 业务作用：仅在 REBOL 确认代码范围中折叠真正的方括号结构。
    /// 参数说明:
    /// - snapshot: 同一份固定完整正文。
    /// - language: 当前原生词表及呈现规则。
    /// - deadline: 源读取、原生词法分类与范围发布的共同截止。
    /// 返回：最多 65536 个原字节范围；任何来源或预算失效时保留正文可见。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let tree = snapshot.text
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let metadata = try levels(tree: tree, language: language, budget: &budget)
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "REBOL",
            budget: &budget
        )
    }

    /// 业务作用：沿完整原生词法检查点计算 REBOL 的真实逐行折叠级别及白行标记。
    /// 参数说明:
    /// - tree: 同一份完整不可变正文。
    /// - language: 本次固定词法规则。
    /// - budget: 全部行、词法和范围的共同额度。
    /// 返回：每一实际物理行的级别，过深、源行过长或规则失效时不交付半份结构。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        try budget.check()
        let lineCount = tree.lineCount
        guard tree.byteCount <= 64 * 1_048_576, lineCount <= 1_048_576,
            let rules = RebolLexing.rules(language: language, deadline: budget.deadline)
        else {
            throw NateError.message("REBOL 折叠缺少词法规则或超过正文与行数预算。")
        }
        var metadata: [Int] = []
        var mode = RebolMode()
        var level = 1024
        for row in 0..<lineCount {
            try budget.consume()
            let range = tree.lineRange(row)
            guard range.count <= 1_048_576 else {
                throw NateError.message("REBOL 折叠需要不超过 1 MiB 的完整物理行。")
            }
            if row + 1 == lineCount {
                // 只有真实物理行尾才确认白行或标题，末行继承先前已确认的层级。
                metadata.append(level)
                break
            }
            let raw = tree.bytes(in: range)
            let lexical = try RebolScanner.scan(raw, atEnd: false, rules: rules, mode: mode, budget: &budget)
            mode = lexical.mode
            var next = level
            var visible = false
            for (byte, style) in zip(raw, lexical.styles) {
                try budget.consume()
                if style == .plain {
                    if byte == 91 {
                        next += 1
                    }
                    else if byte == 93 {
                        next -= 1
                    }
                }
                visible = visible || (byte != 32 && !(9...13).contains(byte))
            }
            // 不能让不可表示的层级折回低位并隐藏无关正文。
            guard (0...NativeFoldLevels.numberMask).contains(next) else {
                throw NateError.message("REBOL 折叠层级超过可表示范围。")
            }
            let flags =
                visible ? (next > level ? NativeFoldLevels.headerFlag : 0) : NativeFoldLevels.whiteFlag
            metadata.append(level | flags)
            level = next
        }
        try budget.check()
        return metadata
    }
}
