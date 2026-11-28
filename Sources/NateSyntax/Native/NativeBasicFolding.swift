import NateCore

enum NativeBasicFolding {
    /// 业务作用：用各方言的实际行首短语和物理换行建立代码折叠范围。
    /// 参数说明:
    /// - snapshot: 当前编辑器的完整固定正文。
    /// - language: 正在折叠的 Basic 方言。
    /// - deadline: 原字节识别和范围转换的共同截止。
    /// 返回：可完整发布的原生行范围；文件、物理行、范围或时间超过额度时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: NativeBasicLanguage,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let source = snapshot.text
        guard source.byteCount <= 67_108_864, source.lineCount <= 1_048_576 else {
            throw NateError.message("Basic 折叠不得超过 64 MiB 或 1048576 个物理行。")
        }
        let starts: Set<String>
        let ends: Set<String>
        switch language {
        case .blitzbasic:
            starts = ["function", "type"]
            ends = ["end function", "end type"]
        case .purebasic:
            starts = ["procedure", "enumeration", "interface", "structure"]
            ends = ["endprocedure", "endenumeration", "endinterface", "endstructure"]
        case .freebasic:
            starts = ["function", "sub", "enum", "type", "union", "property", "destructor", "constructor"]
            ends = [
                "end function", "end sub", "end enum", "end type", "end union", "end property",
                "end destructor",
                "end constructor",
            ]
        }
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let base = 1024
        var level = base
        var rows: [Int] = []
        rows.reserveCapacity(source.lineCount)
        for line in 0..<source.lineCount {
            try budget.check()
            let range = source.lineRange(line)
            let body = source.lineRange(line, includeEnding: false)
            guard range.count <= 1_048_576 else {
                throw NateError.message("Basic 折叠单个物理行超过 1 MiB。")
            }
            // 原生折叠只发布具备实际结束符的物理行，未结束的文件末行保留基准层级。
            guard body.count < range.count else {
                rows.append(base)
                continue
            }
            let change = try levelChange(source.bytes(in: range), starts: starts, ends: ends, budget: &budget)
            let raw = level | (change > 0 ? NativeFoldLevels.headerFlag : 0)
            rows.append(raw)
            level = (raw + change) & ~NativeFoldLevels.headerFlag & ~NativeFoldLevels.whiteFlag
        }
        return try NativeFoldLevels.regions(
            metadata: rows,
            tree: source,
            languageName: language.rawValue,
            budget: &budget
        )
    }

    /// 业务作用：保留原生折叠对行首 ASCII 拼写和短语分隔符的要求，不依赖可配置关键字颜色。
    /// 参数说明:
    /// - bytes: 含实际物理结束符的当前原文。
    /// - starts: 当前方言可打开折叠的拼写。
    /// - ends: 当前方言可关闭折叠的拼写。
    /// - budget: 原始行首和输出范围共用的额度。
    /// 返回：层级增加为一、减少为负一，其余为零；超过额度时抛错。
    private static func levelChange(
        _ bytes: [UInt8],
        starts: Set<String>,
        ends: Set<String>,
        budget: inout ANSILexingBudget
    ) throws -> Int {
        var phrase: [UInt8] = []
        var endOfWord = false
        for byte in bytes {
            try budget.consume()
            // 只有确定的 ASCII 边界能使行首名称成为折叠标题，紧邻多字节字符时保留正文可见。
            guard byte < 128 else {
                return 0
            }
            if NativeBasicCharacters.isIdentifier(byte) {
                phrase.append(NativeBasicCharacters.lowercase(byte))
                endOfWord = true
                // 最长可匹配短语为 end constructor，后续字符无法缩短已读拼写。
                if phrase.count > 15 {
                    return 0
                }
            }
            else if endOfWord {
                let candidate = String(decoding: phrase, as: UTF8.self)
                if starts.contains(candidate) {
                    return 1
                }
                if ends.contains(candidate) {
                    return -1
                }
                guard NativeBasicCharacters.isSpace(byte) else {
                    return 0
                }
                phrase.append(32)
                endOfWord = false
            }
            else if !phrase.isEmpty || !NativeBasicCharacters.isSpace(byte) {
                return 0
            }
        }
        return 0
    }
}
