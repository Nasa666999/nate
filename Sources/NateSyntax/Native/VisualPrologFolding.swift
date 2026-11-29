import NateCore

enum VisualPrologFolding {
    private static let base = 1024

    /// 业务作用：从同一 Visual Prolog 原文及确证代码括号构建可展开的源行范围。
    /// 参数说明:
    /// - snapshot: 当前固定正文及修订。
    /// - language: 实际 Visual Prolog 定义和样式。
    /// - deadline: 词法及折叠使用的共同截止。
    /// 返回：完整折叠区间；未能确认全部来源或额度失效时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let tree = snapshot.text
        let metadata = try levels(tree: tree, language: language, deadline: deadline, budget: &budget)
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "Visual Prolog",
            budget: &budget
        )
    }

    /// 业务作用：逐物理行保存实际主代码花括号造成的父子层级，嵌入、注释和字面内的括号不参与。
    /// 参数说明:
    /// - tree: 词法、行尾及折叠共同持有的固定原文。
    /// - language: 当前实际词表和全部原生样式。
    /// - deadline: 这一分析使用的共同截止。
    /// - budget: 一次完整分析使用的工作额度。
    /// 返回：原生当前层级、后继层级及末行空白标记；任一层未完成则整体抛错。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        // 不以不完整的上下文启用折叠，未扫描的注释或嵌入正文可能改变括号归属。
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = VisualPrologScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Visual Prolog 折叠需要完整规则且正文最多 64 MiB 或 1048576 个物理行。")
        }
        if tree.byteCount == 0 {
            return [base]
        }
        var level = base
        var state = VisualPrologScanner.initial
        var result: [Int] = []
        result.reserveCapacity(tree.lineCount)
        for number in 0..<tree.lineCount {
            try budget.consume()
            let range = tree.lineRange(number)
            if range.isEmpty {
                result.append(Self.packed(level, next: level, flags: NativeFoldLevels.whiteFlag))
                continue
            }
            let row = try VisualPrologScanner.preparedRow(
                in: tree,
                at: range.lower,
                initial: state,
                rules: rules,
                budget: &budget
            )
            state = row.ending
            var next = level
            for index in row.bytes.indices {
                try budget.consume()
                if row.styles[index] != .operation {
                    continue
                }
                if row.bytes[index] == 123 {
                    next += 1
                }
                else if row.bytes[index] == 125 {
                    next -= 1
                }
            }
            result.append(
                Self.packed(level, next: next, flags: next > level ? NativeFoldLevels.headerFlag : 0)
            )
            level = next
        }
        try budget.check()
        return result
    }

    /// 业务作用：将真实物理行的当前及后继折叠层级按原生字段位置连同标记发布。
    /// 参数说明:
    /// - level: 当前行开端的层级。
    /// - next: 当前正文结束后下一物理行的层级。
    /// - flags: 已确认的正文标题或虚拟末行空白标记。
    /// 返回：保持原生有符号字段的完整层级。
    private static func packed(_ level: Int, next: Int, flags: Int) -> Int {
        Int(Int32(truncatingIfNeeded: level | (next << 16) | flags))
    }
}
