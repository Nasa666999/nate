import NateCore

enum MatlabFolding {
    /// 业务作用：以同一原文的已确认关键字和物理块注释建立 MATLAB 代码及注释折叠。
    /// 参数说明:
    /// - snapshot: 完整正文及其固定修订。
    /// - language: 当前实际语言词表和数字样式。
    /// - deadline: 原字节分类与折叠发布的共同截止。
    /// 返回：可在当前修订中隐藏的完整范围；来源、行或额度失效时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let source = snapshot.text
        guard source.byteCount <= 67_108_864, source.lineCount <= 1_048_576,
            let rules = MatlabScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("MATLAB 折叠需要完整规则且不得超过 64 MiB 或 1048576 个物理行。")
        }
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        var state = MatlabScanner.initial
        var level = 1024
        var rows: [Int] = []
        rows.reserveCapacity(source.lineCount)
        for line in 0..<source.lineCount {
            try budget.check()
            let range = source.lineRange(line)
            let body = source.lineRange(line, includeEnding: false)
            guard range.count <= 1_048_576 else {
                throw NateError.message("MATLAB 折叠单个物理行超过 1 MiB。")
            }
            let bytes = source.bytes(in: range)
            let scanned = try MatlabScanner.scan(
                bytes,
                bodyEnd: body.count,
                initial: state,
                rules: rules,
                budget: &budget
            )
            state = scanned.ending
            let change = try levelChange(bytes, styles: scanned.styles, budget: &budget)
            rows.append(level | (change > 0 ? NativeFoldLevels.headerFlag : 0))
            level += change
        }
        return try NativeFoldLevels.regions(
            metadata: rows,
            tree: source,
            languageName: "MATLAB",
            budget: &budget
        )
    }

    /// 业务作用：根据原生样式过滤索引的 end、字符串与命令，并累计真实块注释和关键字层级变动。
    /// 参数说明:
    /// - bytes: 当前完整物理行的原字节。
    /// - styles: 与当前原字节对应的已确认类别。
    /// - budget: 原字节分析和范围发布共用的工作额度。
    /// 返回：本行实际层级变动，超过额度时抛错。
    private static func levelChange(
        _ bytes: [UInt8],
        styles: [MatlabStyle],
        budget: inout ANSILexingBudget
    ) throws -> Int {
        var change = 0
        var wordStart: Int?
        var hasNonspace = false
        for position in bytes.indices {
            try budget.consume()
            let byte = bytes[position]
            let style = styles[position]
            if !hasNonspace, style == .comment, byte == 37, position + 1 < bytes.count {
                let marker = bytes[position + 1]
                if marker == 123 || marker == 125,
                    try MatlabScanner.hasWhitespaceTail(bytes, after: position + 2, budget: &budget)
                {
                    change += marker == 123 ? 1 : -1
                }
            }
            if !MatlabCharacters.isSpace(byte) {
                hasNonspace = true
            }
            guard style == .keyword else {
                continue
            }
            if wordStart == nil {
                wordStart = position
            }
            if let start = wordStart, position == bytes.count - 1 || styles[position + 1] != .keyword {
                if position - start < 99 {
                    let word = bytes[start...position].map { value in
                        (65...90).contains(value) ? value + 32 : value
                    }
                    change += MatlabScanner.foldChange(String(decoding: word, as: UTF8.self))
                }
                wordStart = nil
            }
        }
        return change
    }
}
