import NateCore

enum VisualBasicFolding {
    /// 业务作用：把 VB 家族真实缩进层级接入编辑器折叠范围。
    /// 参数说明:
    /// - snapshot: 当前原字节正文及修订。
    /// - language: 已选的 VB、VBA 和 VBS 共用资源。
    /// - deadline: 层级准备和范围发布共用的截止。
    /// 返回：原文所属的完整折叠候选，超出共同额度时抛错。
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
            languageName: "VB / VBS",
            compact: true,
            budget: &budget
        )
    }

    /// 业务作用：折叠取物理缩进和撇号注释的原生空行标志，保持真实混合行尾。
    /// 参数说明:
    /// - tree: 当前分析绑定的完整原字节正文。
    /// - language: 已确认的原生分组规则。
    /// - deadline: 资源、正文预读和最终层级共用的截止。
    /// - budget: 整份层级与编辑器发布共同的步数额度。
    /// 返回：每条真实物理行的原生级别；文件末尾无结束符时保留初始末行级别。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        // 层级失去完整源、资源或有限位域时不能打开部分正文隐藏功能。
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            VisualBasicScanner.configured(language, deadline: deadline) != nil
        else {
            throw NateError.message("VB 折叠要求完整规则及最多 64 MiB 或 1048576 个物理行。")
        }
        var source: [Int] = []
        source.reserveCapacity(tree.lineCount + 1)
        for line in 0..<tree.lineCount {
            source.append(try indentation(of: line, in: tree, budget: &budget))
        }
        source.append(1024 | NativeFoldLevels.whiteFlag)
        var result: [Int] = []
        result.reserveCapacity(tree.lineCount)
        for line in 0..<(tree.lineCount - 1) {
            try budget.consume()
            let current = source[line]
            let next = source[line + 1]
            var level = current
            if current & NativeFoldLevels.whiteFlag == 0 {
                if (current & NativeFoldLevels.numberMask) < (next & NativeFoldLevels.numberMask) {
                    level |= NativeFoldLevels.headerFlag
                }
                else if next & NativeFoldLevels.whiteFlag != 0,
                    (current & NativeFoldLevels.numberMask) < (source[line + 2] & NativeFoldLevels.numberMask)
                {
                    // 紧邻的空白或撇号注释只推迟一次后继缩进判断，空白行自身不能获得标题。
                    level |= NativeFoldLevels.headerFlag
                }
            }
            result.append(level)
        }
        result.append(1024)
        try budget.check()
        return result
    }

    /// 业务作用：折叠按固定八列制表网格测算物理前缀，编辑器 Tab 偏好只用于输入。
    /// 参数说明:
    /// - line: 当前正文中的真实物理行。
    /// - tree: 产生完整范围的同一原文。
    /// - budget: 当前行在全局折叠分析中持有的读取额度。
    /// 返回：真实数字级别以及空行标志，超过原生安全位域时拒绝。
    private static func indentation(of line: Int, in tree: PieceTree, budget: inout ANSILexingBudget) throws
        -> Int
    {
        var offset = tree.lineStart(line)
        var column = 0
        try budget.consume()
        while let byte = tree.byte(at: offset), byte == 32 || byte == 9 {
            try budget.consume()
            column = byte == 9 ? (column / 8 + 1) * 8 : column + 1
            guard column <= NativeFoldLevels.numberMask - 1024 else {
                throw NateError.message("VB 折叠的物理缩进超过原生层级范围。")
            }
            offset += 1
        }
        let first = tree.byte(at: offset)
        let white = first == nil || first == 39 || first == 10 || first == 13
        return (column + 1024) | (white ? NativeFoldLevels.whiteFlag : 0)
    }
}
