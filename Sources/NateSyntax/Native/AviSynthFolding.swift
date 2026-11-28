import NateCore

enum AviSynthFolding {
    /// 业务作用：以原生 AviSynth 注释和代码运算符建立完整可隐藏的物理行范围。
    /// 参数说明:
    /// - snapshot: 当前固定正文及修订。
    /// - language: 当次选择的完整内置语言。
    /// - deadline: 词法、逐行级别与范围转换的共同截止。
    /// 返回：已复验的完整折叠区域。失去原文或预算资格时不得部分隐藏正文。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        guard let rules = AviSynthScanner.configured(language, deadline: deadline) else {
            throw NateError.message("AviSynth 折叠缺少完整词表或样式。")
        }
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let metadata = try levels(in: snapshot.text, rules: rules, budget: &budget)
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: snapshot.text,
            languageName: "AviSynth",
            budget: &budget
        )
    }

    /// 业务作用：以真实物理结束符发布 AviSynth 注释与花括号层级，行末尚未出现时保持已进入的级别。
    /// 参数说明:
    /// - tree: 当前同一不可变根中的完整原文。
    /// - rules: 与词法呈现一致的六组规则及样式。
    /// - budget: 词法、逐行级别与后续隐藏范围共用的额度。
    /// 返回：每个真实物理行的一份完整原生级别；任何边界或容量失效时抛错。
    static func levels(
        in tree: PieceTree,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576 else {
            throw NateError.message("AviSynth 折叠超过 64 MiB 或一百万物理行。")
        }
        var result: [Int] = []
        result.reserveCapacity(tree.lineCount)
        var mode = AviSynthScanner.initial
        var previous = AviSynthStyle.plain
        var level = 1024
        for row in 0..<tree.lineCount {
            try budget.check()
            let range = tree.lineRange(row)
            let body = tree.lineRange(row, includeEnding: false)
            guard range.count <= 1_048_576 else {
                throw NateError.message("AviSynth 折叠单行超过 1 MiB。")
            }
            let bytes = tree.bytes(in: range)
            let scan = try AviSynthScanner.scan(
                bytes,
                bodyEnd: body.count,
                initial: mode,
                rules: rules,
                budget: &budget
            )
            mode = scan.ending
            if body.count == range.count {
                // 没有真实结束符时，当前行保留进入时的级别，尚未完成的首行不能建立折叠标题。
                result.append(level)
                continue
            }
            var next = level
            var visible = false
            for offset in bytes.indices {
                try budget.consume()
                let byte = bytes[offset]
                let style = scan.styles[offset]
                if style == .cComment || style == .bracketComment {
                    if previous != style {
                        next += 1
                    }
                    else if offset + 1 < bytes.count, scan.styles[offset + 1] != style {
                        // 物理行末仍可在同一注释中，只有实际样式边界能够关闭当前折叠。
                        next -= 1
                    }
                }
                else if style == .operation {
                    if byte == 123 {
                        next += 1
                    }
                    else if byte == 125 {
                        next -= 1
                    }
                }
                previous = style
                visible = visible || (byte != 32 && !(9...13).contains(byte))
            }
            guard (0...NativeFoldLevels.numberMask).contains(next) else {
                throw NateError.message("AviSynth 原生折叠层级超出可表示范围。")
            }
            result.append(next > level && visible ? level | NativeFoldLevels.headerFlag : level)
            level = next
        }
        try budget.check()
        return result
    }
}
