import NateCore

enum Gui4CliFolding {
    /// 业务作用：使用实际着色识别全局与事件标题，避免把字面中的同名内容用作隐藏行的依据。
    /// 参数说明:
    /// - snapshot: 已固定原文及修订。
    /// - language: 当次调用绑定的完整 Gui4Cli 语言资源。
    /// - deadline: 同一轮词法与折叠范围转换的共同截止。
    /// 返回：全部可隐藏的物理行范围，来源、规则或额度失效时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let tree = snapshot.text
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = Gui4CliScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Gui4Cli 折叠需要完整规则且不得超过 64 MiB 或一百万物理行。")
        }
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        var state = Gui4CliScanner.initial
        var metadata: [Int] = []
        metadata.reserveCapacity(tree.lineCount)
        for line in 0..<tree.lineCount {
            try budget.check()
            let range = tree.lineRange(line)
            let body = tree.lineRange(line, includeEnding: false)
            guard range.count <= 1_048_576 else {
                throw NateError.message("Gui4Cli 折叠单个物理行超过 1 MiB。")
            }
            let bytes = tree.bytes(in: range)
            let scanned = try Gui4CliScanner.scan(
                bytes,
                bodyEnd: body.count,
                initial: state,
                rules: rules,
                budget: &budget
            )
            state = scanned.ending
            var header = false
            var visible = false
            for (byte, style) in zip(bytes, scanned.styles) {
                try budget.consume()
                header = header || style == .global || style == .event
                visible = visible || (byte != 32 && !(9...13).contains(byte))
            }
            var level = header ? 1024 : 1025
            if body.count < range.count {
                // 标题只有在真实物理结束符出现时才能开启折叠，文件末端的未结束标题只结束上一范围。
                if header {
                    level |= NativeFoldLevels.headerFlag
                }
                if !visible {
                    level |= NativeFoldLevels.whiteFlag
                }
            }
            metadata.append(level)
        }
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "Gui4Cli",
            budget: &budget
        )
    }
}
