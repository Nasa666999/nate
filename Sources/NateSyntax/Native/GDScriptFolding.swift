import NateCore

enum GDScriptFolding {
    private struct RowIndentation {
        let level: Int
        let whitespace: Bool
        let lineComment: Bool
    }

    private static let base = 1024

    /// 业务作用：依据同一 GDScript 正文的实际缩进和逻辑行生成可展开的代码折叠。
    /// 参数说明:
    /// - snapshot: 此次折叠绑定的完整源文本及修订。
    /// - language: 当前完整 GDScript 语言配置。
    /// - deadline: 原文读取和范围交回共用的截止。
    /// 返回：全部真实原字节折叠范围，容量或来源资格失效时抛错。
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
            languageName: "GDScript",
            budget: &budget
        )
    }

    /// 业务作用：按原生 GDScript 规则给独立空白和注释行分配邻接代码层级。
    /// 参数说明:
    /// - tree: 同一快照内的完整原字节正文。
    /// - language: 当前实际规则及关联语言。
    /// - compact: 是否保留紧凑行的原生空白标志。
    /// - deadline: 原文扫描、层级和范围的共同截止。
    /// - budget: 真实物理行及后续投影的共享额度。
    /// 返回：完整逐行层级和标题；容量或规则不足时拒绝部分折叠。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        compact: Bool,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        // 全部物理范围及规则均复验后才能发布折叠，过量缩进不得隐藏后继正文。
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            GDScriptScanner.configured(language, deadline: deadline) != nil
        else {
            throw NateError.message("GDScript 折叠要求完整规则且正文最多 64 MiB 或 1048576 个物理行。")
        }
        var rows: [RowIndentation] = []
        rows.reserveCapacity(tree.lineCount)
        for index in 0..<tree.lineCount {
            try budget.consume()
            let range = tree.lineRange(index)
            // 单行超出原生范围时仍能编辑原文，不能分段猜测缩进所属。
            guard range.count <= 1_048_576 else {
                throw NateError.message("GDScript 折叠物理行超过 1 MiB。")
            }
            rows.append(try indent(in: tree.bytes(in: range), budget: &budget))
        }

        var output = Array(repeating: base, count: rows.count)
        var index = 0
        let last = rows.count - 1
        var current = rows[0]
        while index <= last {
            try budget.consume()
            var next = min(index + 1, last)
            var following = next == index ? current : rows[next]
            if following.whitespace {
                following = RowIndentation(level: current.level, whitespace: true, lineComment: false)
            }
            var minimumComment = current.level
            while next < last, following.whitespace || following.lineComment {
                try budget.consume()
                if following.lineComment {
                    minimumComment = min(minimumComment, following.level)
                }
                next += 1
                following = rows[next]
            }
            let after = next < last ? following.level : minimumComment
            let before = max(current.level, after)
            var layer = after
            if next > index + 1 {
                for skipped in stride(from: next - 1, through: index + 1, by: -1) {
                    try budget.consume()
                    let row = rows[skipped]
                    if row.level > after, compact || !row.whitespace && !row.lineComment {
                        layer = before
                    }
                    output[skipped] = layer | (compact && row.whitespace ? NativeFoldLevels.whiteFlag : 0)
                }
            }
            let header =
                !current.whitespace && current.level < following.level ? NativeFoldLevels.headerFlag : 0
            let white = compact && current.whitespace ? NativeFoldLevels.whiteFlag : 0
            output[index] = current.level | header | white
            current = following
            index = max(index + 1, next)
        }
        try budget.check()
        return output
    }

    /// 业务作用：物理行按固定八列真实 Tab 计缩进，原生独立注释只以实际首字节确认。
    /// 参数说明:
    /// - bytes: 包含实际结束符的当前完整物理行。
    /// - budget: 读取原文和元数据的共同额度。
    /// 返回：层级和原始行身份，超出位域时抛错。
    private static func indent(in bytes: [UInt8], budget: inout ANSILexingBudget) throws -> RowIndentation {
        var offset = 0
        var level = base
        while offset < bytes.count, bytes[offset] == 32 || bytes[offset] == 9 {
            try budget.consume()
            level += bytes[offset] == 9 ? 8 - level % 8 : 1
            offset += 1
        }
        // 数字层级必须保持在原标志位以下，过量时不能将普通行发布为标题。
        guard level <= NativeFoldLevels.numberMask else {
            throw NateError.message("GDScript 折叠缩进超过原生层级容量。")
        }
        let next = offset < bytes.count ? bytes[offset] : 0
        return RowIndentation(
            level: level,
            whitespace: bytes.isEmpty || next == 10 || next == 13,
            lineComment: offset + 1 < bytes.count && next == 35
        )
    }
}
