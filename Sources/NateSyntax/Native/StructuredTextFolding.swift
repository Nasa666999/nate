import NateCore

enum StructuredTextFolding {
    private static let begins: Set<String> = [
        "action", "case", "configuration", "for", "function", "function_block", "if", "initial_step",
        "repeat", "resource", "step", "struct", "transition", "type", "var", "var_input", "var_output",
        "var_in_out", "var_temp", "var_external", "var_access", "var_config", "var_global", "while",
    ]
    private static let ends: Set<String> = [
        "end_action", "end_case", "end_configuration", "end_for", "end_function", "end_function_block",
        "end_if", "end_repeat", "end_resource", "end_step", "end_struct", "end_transition", "end_type",
        "end_var", "end_while",
    ]

    /// 业务作用：从实际词法关键词和块注释建立 Structured Text 的物理行折叠层级。
    /// 参数说明:
    /// - snapshot: 当前折叠请求的完整原文及修订。
    /// - language: 当前有效的 Structured Text 词表。
    /// - deadline: 读取、分类与转换完整层级的共同截止。
    /// 返回：原文所属的多行范围，证据或预算不足时整份拒绝。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let tree = snapshot.text
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = StructuredTextScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Structured Text 折叠需要完整词法资源，正文最多 64 MiB 和 1048576 行。")
        }
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        var state = StructuredTextScanner.initial
        var level = 1024
        var metadata: [Int] = []
        metadata.reserveCapacity(tree.lineCount)
        for line in 0..<tree.lineCount {
            let range = tree.lineRange(line)
            guard range.count <= 1_048_576 else {
                throw NateError.message("Structured Text 折叠的单行原文超过 1 MiB。")
            }
            let bytes = tree.bytes(in: range)
            let body = tree.lineRange(line, includeEnding: false).count
            let scanned = try StructuredTextScanner.scan(
                bytes,
                bodyEnd: body,
                initial: state,
                rules: rules,
                budget: &budget
            )
            let original = level
            var cursor = 0
            while cursor < body {
                try budget.consume()
                let start = cursor
                let style = scanned.styles[cursor]
                repeat {
                    cursor += 1
                } while cursor < body && scanned.styles[cursor] == style
                switch style {
                case .keyword:
                    if cursor > start + 1 {
                        let word = String(
                            decoding: bytes[start..<cursor].map(NativeBasicCharacters.lowercase),
                            as: UTF8.self
                        )
                        if begins.contains(word) {
                            level += 1
                        }
                        else if ends.contains(word) {
                            level = max(1024, level - 1)
                        }
                    }
                case .comment:
                    if start > 0 || state != .comment {
                        level += 1
                    }
                    if cursor < body || scanned.ending != .comment {
                        level = max(1024, level - 1)
                    }
                default:
                    break
                }
                guard level <= NativeFoldLevels.numberMask else {
                    throw NateError.message("Structured Text 折叠层级超过容量。")
                }
            }
            let white = bytes.prefix(body).allSatisfy(NativeBasicCharacters.isSpace)
            let flags =
                white ? NativeFoldLevels.whiteFlag : level > original ? NativeFoldLevels.headerFlag : 0
            metadata.append(original | flags)
            state = scanned.ending
        }
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "Structured Text",
            compact: true,
            budget: &budget
        )
    }
}
