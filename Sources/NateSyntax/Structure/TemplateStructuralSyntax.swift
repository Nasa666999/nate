import NateCore

enum StructuralTemplateContext: Equatable {
    case otherLanguage
    case fragment
    case template
    case undetermined
}

extension SyntaxScanner {
    /// 业务作用：从固定正文确认 PHP 与 JSP 模板，首个服务器区之前的宿主也采用模板规则。
    /// 参数说明:
    /// - lastRequiredLine: 所有实际编辑目标中的最末物理行。
    /// - permit: 当前原文与操作仍有分析资格。
    /// 返回：确认的正文形态；仅后置检查超出容量时保留未判定状态，目标范围超限或失去资格时抛错。
    func structuralTemplateContext(
        through lastRequiredLine: Int,
        permit: @Sendable () -> Bool
    ) throws -> StructuralTemplateContext {
        guard language.id == "php" || language.id == "jsp", let snapshot else {
            return .otherLanguage
        }
        var lexical = SyntaxState()
        var firstContent = true
        let maximumBytes = 67_108_864
        var remainingBytes = maximumBytes
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: maximumBytes)
        // 光标位置不能限定模板判定范围。找到定界符前，后续行仍可能确认当前光标属于宿主。
        for line in 0..<snapshot.text.lineCount {
            try budget.check()
            guard permit() else {
                throw CancellationError()
            }
            let row = snapshot.text.lineRange(line)
            guard line < 1_048_576, row.count <= 1_048_576, row.count <= remainingBytes else {
                // 后置原文只能提供模板形态证据，超限时保留所请求范围的普通输入，不猜测代码结构。
                if line > lastRequiredLine {
                    return .undetermined
                }
                throw NateError.message("模板结构判定超过单行 1 MiB、64 MiB 原文或一百万行。")
            }
            remainingBytes -= row.count
            let source = snapshot.text.text(in: row)
            let bytes = Array(source.utf8)
            let opaque = SyntaxEngine.scan(
                source,
                base: row.lower,
                language: language,
                keywords: keywords,
                state: &lexical,
                deadline: deadline
            ).filter(\.isStructureOpaque)
            // 不完整的字面词法不能证明后续服务器标记属于宿主。
            if let diagnostic = lexical.diagnostic {
                throw NateError.message(diagnostic)
            }
            var token = opaque.startIndex
            for index in bytes.indices {
                try budget.consume()
                if bytes[index] == 60 {
                    let position = row.lower + index
                    while token < opaque.endIndex, opaque[token].range.upper <= position {
                        token += 1
                    }
                    if token == opaque.endIndex || opaque[token].range.lower > position {
                        if MarkupTemplateLexing.opening(
                            in: bytes,
                            at: index,
                            language: language.id,
                            aspLanguage: .vbScript
                        ) != nil {
                            return .template
                        }
                        if firstContent, index + 1 < bytes.count,
                            bytes[index + 1] == 33 || bytes[index + 1] == 63
                                || bytes[index + 1] == 47 || NativeBasicCharacters.isLetter(bytes[index + 1])
                        {
                            return .template
                        }
                    }
                }
                if !MarkupTag.whitespace(bytes[index]) {
                    firstContent = false
                }
            }
        }
        try budget.check()
        guard permit() else {
            throw CancellationError()
        }
        return .fragment
    }

    /// 业务作用：结构输入使用真实代码范围，模板宿主与字面内容不建立 PHP 或 JSP 的括号和控制头。
    /// 参数说明:
    /// - text: 本次分析的连续物理行。
    /// - base: 同一正文的绝对字节起点。
    /// - template: 已确认的模板输入形态；未判定时由输入计划采用普通输入。
    /// - state: 此分析通道持有的词法状态。
    /// 返回：代码词法和所有不可参与缩进的字节范围。
    func highlightForStructure(
        _ text: String,
        base: Int,
        template: StructuralTemplateContext,
        state: inout SyntaxState
    ) -> [SyntaxToken] {
        switch template {
        case .otherLanguage:
            return highlight(text, base: base, state: &state)
        case .fragment:
            return SyntaxEngine.scan(
                text,
                base: base,
                language: language,
                keywords: keywords,
                state: &state,
                deadline: deadline
            )
        case .undetermined:
            return []
        case .template:
            return MarkupHighlighting.highlight(
                text,
                base: base,
                language: language,
                keywords: keywords,
                snapshot: snapshot,
                deadline: deadline,
                protectHost: true,
                state: &state
            )
        }
    }
}
