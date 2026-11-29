import NateCore

enum HaskellFolding {
    private struct Indentation {
        let level: Int
        let whitespace: Bool
    }

    private static let base = 1024

    /// 业务作用：仅从当前 Haskell 词法确认的有效缩进和空白层级构建真实折叠。
    /// 参数说明:
    /// - snapshot: 完整原文及其不可变修订。
    /// - language: 当前有效的 Haskell 语言配置。
    /// - deadline: 词法、缩进与折叠范围使用同一截止。
    /// 返回：能够隐藏的完整原始行范围，来源或额度失效时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let tree = snapshot.text
        let metadata = try levels(
            tree: tree,
            language: language,
            compact: false,
            deadline: deadline,
            budget: &budget
        )
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "Haskell",
            budget: &budget
        )
    }

    /// 业务作用：按实际原始缩进确定原生层级，允许独立注释和预处理行沿用邻接代码关系。
    /// 参数说明:
    /// - tree: 同一份词法和行范围共同持有的固定原文。
    /// - language: 当前实际词表及完整原生样式。
    /// - compact: 是否保留原生空白标记和紧凑注释归属。
    /// - deadline: 此次全部折叠工作共用的截止。
    /// - budget: 源扫描、逐行层级和后续投影共用的工作量。
    /// 返回：覆盖全部物理行的原生层级，任何容量或词法失败时抛错。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        compact: Bool,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        // 只有完整前缀和全部真实行都能取证时才建立层级，部分折叠会隐藏无关正文。
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = HaskellScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Haskell 折叠要求完整规则且正文最多 64 MiB 或 1048576 个物理行。")
        }
        var indentation: [Indentation] = []
        indentation.reserveCapacity(tree.lineCount)
        var state = HaskellScanner.initial
        for line in 0..<tree.lineCount {
            try budget.consume()
            let range = tree.lineRange(line)
            if range.isEmpty {
                indentation.append(Indentation(level: base, whitespace: true))
                continue
            }
            let row = try HaskellScanner.preparedRow(
                in: tree,
                at: range.lower,
                initial: state,
                rules: rules,
                budget: &budget
            )
            state = row.ending
            indentation.append(try indent(in: row.bytes, styles: row.styles, budget: &budget))
        }
        var result = Array(repeating: base, count: indentation.count)
        var line = 0
        var current = indentation[0]
        let last = indentation.count - 1
        while line <= last {
            try budget.consume()
            var next = min(line + 1, last)
            var following = next == line ? current : indentation[next]
            if following.whitespace {
                following = Indentation(level: current.level, whitespace: true)
            }
            while next < last, following.whitespace {
                try budget.consume()
                next += 1
                following = indentation[next]
            }
            let surrounding = max(current.level, following.level)
            var retained = following.level
            if next > line + 1 {
                for skipped in stride(from: next - 1, through: line + 1, by: -1) {
                    try budget.consume()
                    let value = indentation[skipped]
                    if value.level > following.level, compact || !value.whitespace {
                        retained = surrounding
                    }
                    result[skipped] =
                        retained | (compact && value.whitespace ? NativeFoldLevels.whiteFlag : 0)
                }
            }
            let header =
                !current.whitespace && following.level > current.level ? NativeFoldLevels.headerFlag : 0
            let white = compact && current.whitespace ? NativeFoldLevels.whiteFlag : 0
            result[line] = current.level | header | white
            current = following
            line = max(line + 1, next)
        }
        try budget.check()
        return result
    }

    /// 业务作用：从原字节和已验证词法计算原生缩进，块注释中的源位置仍参与列计算。
    /// 参数说明:
    /// - bytes: 完整物理行的真实字节。
    /// - styles: 同一原文字节对应的原生类别。
    /// - budget: 所有行的共同扫描额度。
    /// 返回：固定八列 Tab 的真实前导层级，以及该行是否仅提供空白或注释依据。
    private static func indent(
        in bytes: [UInt8],
        styles: [HaskellStyle],
        budget: inout ANSILexingBudget
    ) throws -> Indentation {
        let last = bytes.count - 1
        var offset = 0
        var level = base
        while offset < last {
            try budget.consume()
            let byte = bytes[offset]
            if byte == 9 {
                level += 8 - level % 8
            }
            else if byte == 32 || styles[offset].isBlockComment {
                level += 1
            }
            else {
                break
            }
            offset += 1
        }
        // 缩进触及原生标志位时不能把列值解释为标题或空白标志。
        guard level <= NativeFoldLevels.numberMask else {
            throw NateError.message("Haskell 折叠缩进超过原生层级容量。")
        }
        let byte = bytes[offset]
        let style = styles[offset]
        return Indentation(
            level: level,
            whitespace: byte == 9 || byte == 10 || byte == 13 || byte == 32
                || style.kind == .comment || style == .preprocessor
        )
    }
}
