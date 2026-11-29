import NateCore

enum OScriptFolding {
    private struct Row {
        let bytes: [UInt8]
        let styles: [OScriptStyle]

        /// 业务作用：连续折叠只使用行首真正由原生词法确认的 // 注释。
        /// 参数说明: 无。
        /// 返回：跳过实际水平空白后，首标记同时属于真实单行注释时为真。
        var lineComment: Bool {
            guard let first = bytes.dropLast().firstIndex(where: { $0 != 9 && $0 != 32 }) else {
                return false
            }
            return bytes[first] == 47 && bytes[first + 1] == 47 && styles[first] == .lineComment
        }
    }

    private static let base = 1024
    private static let starts: Set<String> = ["if", "for", "switch", "function", "while", "repeat"]
    private static let ends: Set<String> = ["end", "until"]

    /// 业务作用：从原生块注释、连续注释及已确认关键字建立真实 OScript 折叠范围。
    /// 参数说明:
    /// - snapshot: 当前正文的不可变快照。
    /// - language: 与快照绑定的完整 OScript 色号及词表。
    /// - deadline: 原字节、层级和范围交付共用的截止。
    /// 返回：同一原文的完整多行范围，来源不完整时整体失败。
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
            languageName: "OScript",
            budget: &budget
        )
    }

    /// 业务作用：按原生物理行顺序保留前后注释及正文关键字层级，及时确认 EOF 所属的真实层。
    /// 参数说明:
    /// - tree: 样式与折叠共享的固定源文本。
    /// - language: 当前确定的 OScript 六组词表和全部样式。
    /// - deadline: 此次准备的共同截止。
    /// - budget: 所有原生层级及源定位共用额度。
    /// 返回：每个实际物理行的原生层级；发生中断时无可发布的部分结果。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        // 连续块及关键字必须从原文读取，容量或规则缺失时禁止隐藏任何部分正文。
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = OScriptScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("OScript 折叠要求完整规则及最多 64 MiB 或 1048576 个物理行。")
        }
        var state = OScriptScanner.initial
        var offset = 0
        var row = try nextRow(in: tree, offset: &offset, state: &state, rules: rules, budget: &budget)
        var previousComment = false
        var previousStyle = OScriptStyle.plain
        var level = base
        var result: [Int] = []
        result.reserveCapacity(tree.lineCount)
        while let current = row {
            row = try nextRow(in: tree, offset: &offset, state: &state, rules: rules, budget: &budget)
            let startLevel = level
            var visible = false
            var wordStart: Int?
            for index in current.bytes.indices {
                try budget.consume()
                let character = current.bytes[index]
                let style = current.styles[index]
                let isEnd = index == current.bytes.count - 1 && (character == 10 || character == 13)
                let nextStyle =
                    index < current.bytes.count - 1 ? current.styles[index + 1] : row?.styles.first
                let following = index < current.bytes.count - 1 ? current.bytes[index + 1] : row?.bytes.first
                if style == .blockComment {
                    if previousStyle != .blockComment {
                        level += 1
                    }
                    else if nextStyle != .blockComment, !isEnd {
                        level -= 1
                    }
                }
                if isEnd, current.lineComment, previousComment != (row?.lineComment ?? false) {
                    level += previousComment ? -1 : 1
                }
                if previousStyle != .keyword, style == .keyword {
                    wordStart = index
                }
                if previousStyle == .keyword, OScriptScanner.isIdentifier(UInt32(character)),
                    !OScriptScanner.isIdentifier(UInt32(following ?? 32)), let wordStart
                {
                    let word = String(
                        decoding: current.bytes[wordStart...index].prefix(8).map(OScriptScanner.lower),
                        as: UTF8.self
                    )
                    if starts.contains(word) {
                        level += 1
                    }
                    else if ends.contains(word) {
                        level = max(base, level - 1)
                    }
                }
                if character != 32 && !(9...13).contains(character) {
                    visible = true
                }
                if isEnd {
                    let flag = level > startLevel && visible ? NativeFoldLevels.headerFlag : 0
                    result.append(startLevel | flag)
                }
                previousStyle = style
            }
            previousComment = current.lineComment
            if current.bytes.last != 10 && current.bytes.last != 13 {
                result.append(startLevel)
            }
        }
        if result.count < tree.lineCount {
            result.append(level)
        }
        guard result.count == tree.lineCount else {
            throw NateError.invalidRange
        }
        try budget.check()
        return result
    }

    /// 业务作用：逐行读取同一原文的完整颜色并准备相邻行，避免用视口子串推导折叠。
    /// 参数说明:
    /// - tree: 当前固定原文。
    /// - offset: 需要继续准备的已确认实际物理行首。
    /// - state: 同一原文的已确认词法状态。
    /// - rules: 样式与词法共有的已确认词表。
    /// - budget: 取正文和提交折叠的共同额度。
    /// 返回：当前实际物理行及其原始样式，真实文件末端为空。
    private static func nextRow(
        in tree: PieceTree,
        offset: inout Int,
        state: inout OScriptMode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> Row? {
        guard offset < tree.byteCount else {
            return nil
        }
        let row = try OScriptScanner.preparedRow(
            in: tree,
            at: offset,
            initial: state,
            rules: rules,
            budget: &budget
        )
        offset = row.range.upper
        state = row.ending
        return Row(bytes: row.bytes, styles: row.styles)
    }
}
