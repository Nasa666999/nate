import NateCore

enum ErlangFolding {
    private static let base = 1024
    private static let opens = ["case", "if", "query", "receive"].map { Array($0.utf8) }
    private static let function = Array("fun".utf8)
    private static let ending = Array("end".utf8)

    /// 业务作用：按真实 Erlang 词法区间发布关键字、各类括号和显式注释折叠。
    /// 参数说明:
    /// - snapshot: 当前固定原文及修订。
    /// - language: 当前完整 Erlang 语言定义。
    /// - deadline: 词法、层级及范围发布的共同截止。
    /// 返回：来源范围内的完整折叠；超限或无完整词法证据时整体抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let tree = snapshot.text
        let metadata = try levels(tree: tree, language: language, deadline: deadline, budget: &budget)
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "Erlang",
            budget: &budget
        )
    }

    /// 业务作用：同源着色完成之后沿实际物理结束符推进折叠层级。
    /// 参数说明:
    /// - tree: 此次请求固定的原文。
    /// - language: 当前完整 Erlang 词表及呈现配置。
    /// - deadline: 整份分析的共同截止。
    /// - budget: 源读取、着色、层级和范围转换的共同额度。
    /// 返回：全部物理行对应的层级；超过容量或缺少证据时不发布局部结构。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = ErlangScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Erlang 折叠要求完整规则且正文最多 64 MiB 或 1048576 个物理行。")
        }
        var styled: [ErlangStyle] = []
        styled.reserveCapacity(tree.byteCount)
        var state = ErlangScanner.initial
        while styled.count < tree.byteCount {
            let group = try ErlangScanner.preparedRow(
                in: tree,
                at: styled.count,
                initial: state,
                rules: rules,
                budget: &budget
            )
            styled.append(contentsOf: group.styles)
            state = group.ending
        }
        let bytes = tree.bytes()
        var result = [Int]()
        result.reserveCapacity(tree.lineCount)
        var previousLevel = base
        var currentLevel = base
        var previousStyle = ErlangStyle.plain
        var keywordStart = 0
        for index in bytes.indices {
            try budget.consume()
            let style = styled[index]
            let byte = bytes[index]
            let next = index + 1
            let nextByte = next < bytes.count ? bytes[next] : 0
            if previousStyle != .keyword, style == .keyword {
                keywordStart = index
            }
            if previousStyle == .keyword, style != .keyword, style != .atom {
                let word = bytes[keywordStart...]
                let nextIsFunction = next < styled.count && styled[next] == .function
                if opens.contains(where: { word.starts(with: $0) })
                    || !nextIsFunction && word.starts(with: function)
                {
                    currentLevel += 1
                }
                else if word.starts(with: ending) {
                    currentLevel -= 1
                }
            }
            if style == .operation {
                switch byte {
                case 40, 91, 123:
                    currentLevel += 1
                case 41, 93, 125:
                    currentLevel -= 1
                default:
                    break
                }
            }
            if byte == 37, style == .comment || style == .functionComment || style == .moduleComment {
                if nextByte == 123 {
                    currentLevel += 1
                }
                else if nextByte == 125 {
                    currentLevel -= 1
                }
            }
            if byte == 10 || byte == 13 && nextByte != 10 {
                // 超出原生数字位域的层级与标题标志重叠，整份拒绝以免隐藏错误的正文行。
                guard (0...NativeFoldLevels.numberMask).contains(currentLevel) else {
                    throw NateError.message("Erlang 折叠层级超出可表达范围。")
                }
                result.append(
                    previousLevel | (currentLevel > previousLevel ? NativeFoldLevels.headerFlag : 0)
                )
                previousLevel = currentLevel
            }
            previousStyle = style
        }
        // 末行没有新区间可开始，但必须保留前一真实换行所建立的层级。
        result.append(previousLevel)
        try budget.check()
        return result
    }
}
