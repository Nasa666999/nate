import NateCore

extension SyntaxScanner {
    /// 业务作用：PHP 与 JSP 结构输入先确认真实模板边界，独立代码片段沿当前语言的注释和字面规则处理。
    /// 参数说明:
    /// - lastLine: 本次输入所需的末个物理行。
    /// - permit: 当前原文与操作仍有分析资格。
    /// 返回：其它语言为空，PHP 与 JSP 分别返回是否存在实际宿主标记。
    func structuralTemplateContext(through lastLine: Int, permit: @Sendable () -> Bool) throws -> Bool? {
        guard language.id == "php" || language.id == "jsp", let snapshot else {
            return nil
        }
        var lexical = SyntaxState()
        var firstContent = true
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 67_108_864)
        for line in 0...lastLine {
            try budget.check()
            guard permit() else {
                throw CancellationError()
            }
            let row = snapshot.text.lineRange(line)
            guard row.count <= 1_048_576 else {
                throw NateError.message("模板结构的前置词法超过单行 1 MiB。")
            }
            let source = snapshot.text.text(in: row)
            let bytes = Array(source.utf8)
            let opaque = SyntaxEngine.scan(
                source,
                base: row.lower,
                language: language,
                keywords: keywords,
                state: &lexical
            ).filter(\.isStructureOpaque)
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
                            return true
                        }
                        if firstContent, index + 1 < bytes.count,
                            bytes[index + 1] == 33 || bytes[index + 1] == 63
                                || bytes[index + 1] == 47 || NativeBasicCharacters.isLetter(bytes[index + 1])
                        {
                            return true
                        }
                    }
                }
                if !MarkupTag.whitespace(bytes[index]) {
                    firstContent = false
                }
            }
        }
        return false
    }

    /// 业务作用：结构输入使用真实代码范围，模板宿主与字面内容不建立 PHP 或 JSP 的括号和控制头。
    /// 参数说明:
    /// - text: 本次分析的连续物理行。
    /// - base: 同一正文的绝对字节起点。
    /// - template: 已确认的模板输入形态，其它语言为空。
    /// - state: 此分析通道持有的词法状态。
    /// 返回：代码词法和所有不可参与缩进的字节范围。
    func highlightForStructure(
        _ text: String,
        base: Int,
        template: Bool?,
        state: inout SyntaxState
    ) -> [SyntaxToken] {
        guard let template else {
            return highlight(text, base: base, state: &state)
        }
        if !template {
            return SyntaxEngine.scan(text, base: base, language: language, keywords: keywords, state: &state)
        }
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
