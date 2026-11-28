import NateCore

enum HollywoodFolding {
    /// 业务作用：按原生首个名称和真实物理行边界建立 Hollywood 函数折叠，块注释正文不能制造折叠标题。
    /// 参数说明:
    /// - snapshot: 本次固定的真实正文和修订。
    /// - language: Hollywood 当前实际绑定的词表和样式。
    /// - deadline: 原字节扫描、词法分类及范围转换的共同截止。
    /// 返回：完整物理折叠范围；超过文件、行、范围或共同额度时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let source = snapshot.text
        guard source.byteCount <= 67_108_864, source.lineCount <= 1_048_576,
            let rules = HollywoodScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Hollywood 折叠需要完整规则且不得超过 64 MiB 或 1048576 个物理行。")
        }
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        var lexicalState = HollywoodScanner.initial
        var level = 1024
        var rows: [Int] = []
        rows.reserveCapacity(source.lineCount)
        for line in 0..<source.lineCount {
            try budget.check()
            let range = source.lineRange(line)
            let body = source.lineRange(line, includeEnding: false)
            guard range.count <= 1_048_576 else {
                throw NateError.message("Hollywood 折叠单个物理行超过 1 MiB。")
            }
            let bytes = source.bytes(in: range)
            let classified = try HollywoodScanner.scan(
                bytes,
                bodyEnd: body.count,
                initial: lexicalState,
                rules: rules,
                budget: &budget
            )
            lexicalState = classified.ending
            let change = try levelChange(
                bytes,
                styles: classified.styles,
                bodyEnd: body.count,
                budget: &budget
            )
            // 未结束的文件末行只有层级，真实物理换行才允许首个函数标记改变可隐藏范围。
            rows.append(level | (change > 0 && body.count < range.count ? NativeFoldLevels.headerFlag : 0))
            level += change
        }
        return try NativeFoldLevels.regions(
            metadata: rows,
            tree: source,
            languageName: "Hollywood",
            budget: &budget
        )
    }

    /// 业务作用：只比较首个实际名称的 ASCII 小写拼写，忽略普通字词、标点和块注释内部名称。
    /// 参数说明:
    /// - bytes: 与词法状态一致的完整当前物理行。
    /// - styles: 此行每个实际原字节的已确认样式。
    /// - bodyEnd: 实际结束符之前的源端点。
    /// - budget: 原文可见性、名称识别及发布使用的共同额度。
    /// 返回：函数开始为一、结束为负一，其余为零，额度失效时抛错。
    private static func levelChange(
        _ bytes: [UInt8],
        styles: [HollywoodStyle],
        bodyEnd: Int,
        budget: inout ANSILexingBudget
    ) throws -> Int {
        var start = 0
        while start < bodyEnd, bytes[start] == 32 || bytes[start] == 9 {
            try budget.consume()
            start += 1
        }
        guard start < bodyEnd, styles[start] != .blockComment, HollywoodScanner.isName(bytes[start]) else {
            return 0
        }
        var end = start + 1
        while end < bodyEnd, end - start < 12, HollywoodScanner.isName(bytes[end]) {
            try budget.consume()
            end += 1
        }
        let name = bytes[start..<end].map(HollywoodScanner.lowercase)
        if name.elementsEqual("function".utf8) {
            return 1
        }
        if name.elementsEqual("endfunction".utf8) {
            return -1
        }
        return 0
    }
}
