import NateCore

enum CsoundFolding {
    /// 业务作用：只在词法确认为指令的原始 `instr` 和 `endin` 上发布实际乐器折叠范围。
    /// 参数说明:
    /// - snapshot: 本次分析固定的文档与修订。
    /// - language: 当前 Csound 的有序原生词表。
    /// - deadline: 文件扫描、层级追踪及区间转换的共同截止。
    /// 返回：完整物理行折叠列表，来源、规则或共同额度失效时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let tree = snapshot.text
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = CsoundScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Csound 折叠需要完整规则且不得超过 64 MiB 或 1048576 个物理行。")
        }
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        var metadata: [Int] = []
        metadata.reserveCapacity(tree.lineCount)
        var previousLevel = 1024
        var level = previousLevel
        var visible = false
        var previousStyle = CsoundStyle.plain
        var start = 0
        while start < tree.byteCount {
            let range = try NativeBackslashLines.range(in: tree, at: start, budget: &budget)
            let bytes = tree.bytes(in: range)
            let lastLine = tree.lineNumber(at: range.upper - 1)
            let bodyEnd = tree.lineRange(lastLine, includeEnding: false).upper - start
            let row = try CsoundScanner.scan(
                bytes,
                bodyEnd: bodyEnd,
                initial: CsoundScanner.initial,
                rules: rules,
                budget: &budget
            )
            for (index, byte) in bytes.enumerated() {
                try budget.consume()
                let style = row.styles[index]
                if style == .opcode, previousStyle != .opcode {
                    level += try levelChange(in: bytes, at: index, budget: &budget)
                }
                let nextIsLF = index + 1 < bytes.count && bytes[index + 1] == 10
                if byte == 10 || (byte == 13 && !nextIsLF) {
                    // 只有真实物理结束符提交标题标志，使未结束的末行措辞不会意外隐藏任何正文。
                    var flags = visible ? 0 : NativeFoldLevels.whiteFlag
                    if visible, level > previousLevel {
                        flags |= NativeFoldLevels.headerFlag
                    }
                    metadata.append(previousLevel | flags)
                    previousLevel = level
                    visible = false
                }
                else if byte != 32, !(9...13).contains(byte) {
                    visible = true
                }
                previousStyle = style
            }
            start = range.upper
        }
        metadata.append(previousLevel)
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "Csound",
            budget: &budget
        )
    }

    /// 业务作用：复验进入指令样式的原始拼写，把普通指令与乐器定义边界区分开。
    /// 参数说明:
    /// - bytes: 已按原词法结果约束的完整续行组。
    /// - start: 真正进入指令样式的原始起点。
    /// - budget: 折叠扫描与指令边界查找的共同额度。
    /// 返回：开端为一，闭合为负一，其余指令为零，额度失效时抛错。
    private static func levelChange(
        in bytes: [UInt8],
        at start: Int,
        budget: inout ANSILexingBudget
    ) throws -> Int {
        var end = start
        while end < bytes.count, end - start < 19,
            CsoundScanner.isWordByte(bytes[end], includesQuestion: false)
        {
            try budget.consume()
            end += 1
        }
        let name = bytes[start..<end]
        if name.elementsEqual("instr".utf8) {
            return 1
        }
        if name.elementsEqual("endin".utf8) {
            return -1
        }
        return 0
    }
}
