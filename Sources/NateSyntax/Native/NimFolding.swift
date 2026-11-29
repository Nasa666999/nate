import NateCore

enum NimFolding {
    private static let base = 1024

    /// 业务作用：按 Nim 实际缩进及原生注释和三引号角色生成多行折叠。
    /// 参数说明:
    /// - snapshot: 本次折叠固定的原文和修订。
    /// - language: 来源窗口使用的完整 Nim 定义。
    /// - deadline: 词法分析、行层级和最终范围的共同截止。
    /// 返回：完整可隐藏区域，来源、容量或共同额度失效时抛错。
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
            languageName: "Nim",
            budget: &budget
        )
    }

    /// 业务作用：先取得每条真实物理行的缩进身份，再确定注释及空白对其相邻块的归属。
    /// 参数说明:
    /// - tree: 当前完整不可变 UTF-8 正文。
    /// - language: 固定的 Nim 词表及原生样式。
    /// - deadline: 规则与折叠分析共同遵守的截止。
    /// - budget: 原始字节、状态和完整输出的共享工作量。
    /// 返回：原生逐行缩进标志，全部完成前不交付部分层级。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = NimScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Nim 折叠要求完整规则且正文最多 64 MiB 或 1048576 个物理行。")
        }
        var indents = [Int]()
        indents.reserveCapacity(tree.lineCount)
        var state = NimScanner.initial
        var start = 0
        while start < tree.byteCount {
            let group = try NimScanner.preparedRow(
                in: tree,
                at: start,
                initial: state,
                rules: rules,
                budget: &budget
            )
            state = group.ending
            while start < group.range.upper {
                let end = tree.lineRange(tree.lineNumber(at: start)).upper
                let local = (start - group.range.lower)..<(end - group.range.lower)
                indents.append(
                    try indentation(bytes: group.bytes[local], styles: group.styles[local], budget: &budget)
                )
                start = end
            }
        }
        if indents.count < tree.lineCount {
            indents.append(base | NativeFoldLevels.whiteFlag)
        }
        guard indents.count == tree.lineCount else {
            throw NateError.invalidRange
        }
        return try completeLevels(indents, budget: &budget)
    }

    /// 业务作用：八列制表和跨行字面沿同一原生缩进规则判断当前物理行是否能开启块。
    /// 参数说明:
    /// - bytes: 含实际行尾的完整物理行原文。
    /// - styles: 对应完整原字节的原生样式。
    /// - budget: 本次折叠扫描的共同额度。
    /// 返回：当前行的缩进级别以及是否作为不独立折叠的空白行。
    private static func indentation(
        bytes: ArraySlice<UInt8>,
        styles: ArraySlice<NimStyle>,
        budget: inout ANSILexingBudget
    )
        throws -> Int
    {
        var offset = bytes.startIndex
        var level = 0
        while offset + 1 < bytes.endIndex,
            bytes[offset] == 9 || bytes[offset] == 32 || styles[offset].isTripleLiteral
        {
            try budget.consume()
            level = bytes[offset] == 9 ? (level / 8 + 1) * 8 : level + 1
            offset += 1
        }
        let byte = bytes[offset]
        let comment = styles[offset].isComment
        if !comment {
            level += base
        }
        if byte == 9 || byte == 32 || byte == 10 || byte == 13 || comment {
            level |= NativeFoldLevels.whiteFlag
        }
        return level
    }

    /// 业务作用：连续空白和注释保留同一实际缩进范围，标题只由后继有效正文的更深层级触发。
    /// 参数说明:
    /// - indents: 当前固定源中所有物理行的完整原生缩进证据。
    /// - budget: 层级回填及原生输出共同使用的工作额度。
    /// 返回：与原物理行一一相符的层级和原生标题标志，额度耗尽时抛错。
    private static func completeLevels(_ indents: [Int], budget: inout ANSILexingBudget) throws -> [Int] {
        var output = Array(repeating: base, count: indents.count)
        let white = NativeFoldLevels.whiteFlag
        let mask = NativeFoldLevels.numberMask
        var line = 0
        var current = indents[0]
        while line < indents.count {
            try budget.consume()
            var next = line + 1
            let currentLevel = current & mask
            var observed = next < indents.count ? indents[next] : current
            if observed & white != 0 {
                observed = white | currentLevel
            }
            while next + 1 < indents.count, observed & white != 0 {
                try budget.consume()
                next += 1
                observed = indents[next]
            }
            let nextLevel = observed & mask
            var skippedLevel = nextLevel
            for skipped in stride(from: next - 1, to: line, by: -1) {
                try budget.consume()
                let indent = indents[skipped]
                if indent & mask > nextLevel {
                    skippedLevel = max(currentLevel, nextLevel)
                }
                output[skipped] = skippedLevel | (indent & white)
            }
            output[line] = current
            if current & white == 0 && currentLevel < nextLevel {
                output[line] |= NativeFoldLevels.headerFlag
            }
            line = next
            current = observed
        }
        try budget.check()
        return output
    }
}
