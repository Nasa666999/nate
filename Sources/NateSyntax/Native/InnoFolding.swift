import NateCore

enum InnoFolding {
    /// 业务作用：从已确认的原生分节样式发布可隐藏的物理范围，连续空节不收起下一分节。
    /// 参数说明:
    /// - snapshot: 本次固定的完整正文和修订。
    /// - language: 正在使用的 Inno Setup 词表与呈现资源。
    /// - deadline: 行组分类和范围发布共享的截止。
    /// 返回：当前正文的完整分节折叠；资源、文件、行组或共同额度失效时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let tree = snapshot.text
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = InnoScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Inno Setup 折叠需要完整规则且不得超过 64 MiB 或 1048576 个物理行。")
        }
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        var state = InnoScanner.initial
        let base = 1024
        let header = base | NativeFoldLevels.headerFlag
        var metadata = Array(repeating: base, count: tree.lineCount)
        var previous = base
        var cursor = 0
        while cursor < tree.byteCount {
            let group = try InnoScanner.preparedRow(
                in: tree,
                at: cursor,
                initial: state,
                rules: rules,
                budget: &budget
            )
            state = group.ending
            while cursor < group.range.upper {
                let line = tree.lineNumber(at: cursor)
                let end = tree.lineRange(line).upper
                let local = (cursor - group.range.lower)..<(end - group.range.lower)
                let section = try containsSection(group.styles[local], budget: &budget)
                if section {
                    // 连续分节之间没有可隐藏正文，上一分节必须保持空节。
                    if previous == header, line > 0 {
                        metadata[line - 1] = base
                    }
                    metadata[line] = header
                }
                else {
                    metadata[line] = (previous & NativeFoldLevels.numberMask) + (previous == header ? 1 : 0)
                }
                previous = metadata[line]
                cursor = end
            }
        }
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "Inno Setup",
            budget: &budget
        )
    }

    /// 业务作用：只允许真实分节取得折叠标题，注释或未识别文本中的同形括号保持正文。
    /// 参数说明:
    /// - styles: 同一行的全部已确认原字节类别。
    /// - budget: 行级证据和输出共用的额度。
    /// 返回：找到真实分节为真；资格失效时停止整份折叠。
    private static func containsSection(_ styles: ArraySlice<InnoStyle>, budget: inout ANSILexingBudget)
        throws -> Bool
    {
        for style in styles {
            try budget.consume()
            if style == .section {
                return true
            }
        }
        return false
    }
}
