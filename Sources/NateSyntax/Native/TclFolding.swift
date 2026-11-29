import NateCore

enum TclFolding {
    /// 业务作用：由 Tcl 实际命令、字面、花括号与注释组的层级建立原生可隐藏范围。
    /// 参数说明:
    /// - snapshot: 当前折叠动作实际绑定的正文及修订。
    /// - language: 当前 Tcl 模式的完整词表与原生样式资源。
    /// - deadline: 着色、分组和折叠发布共用的截止。
    /// 返回：完整同源折叠区；来源、额度或层级失败时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let tree = snapshot.text
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let metadata = try levels(tree: tree, language: language, deadline: deadline, budget: &budget)
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "Tcl",
            budget: &budget
        )
    }

    /// 业务作用：沿真实物理行复用同一词法器发布原始层级，并计入最终空行的层级证据。
    /// 参数说明:
    /// - tree: 一份完整的固定正文。
    /// - language: Tcl 原生规则使用的语言资源。
    /// - deadline: 本次完整解析的截止。
    /// - budget: 各行及最终层级转换的共同工作额度。
    /// 返回：每个物理行的原生数值。超过资源、行数、字节或工作容量时不返回部分结果。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = TclScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Tcl 折叠要求完整规则且正文最多 64 MiB 或 1048576 个物理行。")
        }
        var result = [Int]()
        result.reserveCapacity(tree.lineCount)
        var state = TclScanner.initial
        for line in 0..<tree.lineCount {
            let row = try TclScanner.classifiedRow(
                in: tree,
                at: tree.lineStart(line),
                initial: state,
                rules: rules,
                budget: &budget
            )
            // 任一行无法完整表达时不交还先前区域，防止异常层级把普通正文误隐藏。
            guard let level = row.level else {
                throw NateError.message("Tcl 折叠层级超出可表达范围。")
            }
            result.append(level)
            state = row.ending
        }
        // 保证词法层级与固定源整份一致后才允许构造可视折叠结果。
        try budget.check()
        return result
    }
}
