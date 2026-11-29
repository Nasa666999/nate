import NateCore

enum COBOLFolding {
    /// 业务作用：只使用与当前快照一致的原词法层级确认 COBOL 多行范围。
    /// 参数说明:
    /// - snapshot: 当前编辑文档的不变正文。
    /// - language: 已绑定的完整 COBOL 词表及颜色。
    /// - deadline: 原文读取、词法和区间交付的共同截止。
    /// 返回：可用于正文投影的完整折叠区；失败时禁止沿用部分层级。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let metadata = try levels(
            tree: snapshot.text,
            language: language,
            deadline: deadline,
            budget: &budget
        )
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: snapshot.text,
            languageName: "COBOL",
            budget: &budget
        )
    }

    /// 业务作用：COBOL 折叠读取物理行的真实声明容器，紧邻层级可以撤回上一行的空折叠标题。
    /// 参数说明:
    /// - tree: 同一次词法分析的完整原始文本。
    /// - language: 当前 COBOL 模式的实际词表。
    /// - deadline: 本次接收正文和实际层级的共同截止。
    /// - budget: 词法和区间发布共用的工作额度。
    /// 返回：真实原生层级与标志，任何资格不足时不交付部分值。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        // 未验证的语言资源或部分源码不能取得隐藏正文的权限。
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = COBOLScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("COBOL 折叠要求完整规则及最多 64 MiB 或 1048576 个物理行。")
        }
        var state = COBOLScanner.initial
        var previous = 4095
        var result: [Int] = []
        result.reserveCapacity(tree.lineCount)
        var offset = 0
        while offset < tree.byteCount {
            let row = try COBOLScanner.preparedRow(
                in: tree,
                at: offset,
                initial: state,
                rules: rules,
                budget: &budget
            )
            offset = row.range.upper
            state = row.ending
            guard let last = row.bytes.last, last == 10 || last == 13 else {
                break
            }
            let byte = row.bytes[0]
            let comment = byte == 42 || byte == 47 || byte == 63
            let area = row.bytes.prefix(2).contains { !COBOLScanner.whitespace($0) }
            var visible = false
            for byte in row.bytes {
                try budget.consume()
                visible = visible || !COBOLScanner.whitespace(byte)
            }
            var level = (state.foldContainment & COBOLScanner.hierarchy).nonzeroBitCount | 1024
            if area, !comment {
                level -= 1
            }
            if area, visible, state.foldContainment & COBOLScanner.suppressHeader == 0, !comment {
                level |= 8192
            }
            if !result.isEmpty, level & 4095 <= previous & 4095 {
                result[result.count - 1] = previous & ~8192
            }
            result.append(level)
            previous = level
        }
        result.append(previous)
        return result
    }
}
