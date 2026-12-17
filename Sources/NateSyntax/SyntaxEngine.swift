import Foundation
import NateCore

public enum SyntaxEngine {
    /// 业务作用：扫描固定行片段并传播跨行状态，不把呈现属性写回正文。
    /// 参数说明:
    /// - text: 逻辑行或连续片段。
    /// - base: 片段在快照中的 UTF-8 起点。
    /// - language: 当前语言规则。
    /// - state: 上一个安全边界的词法状态，完成后更新。
    /// 返回：用于独立绘制的语法范围。
    public static func highlight(
        _ text: String,
        base: Int,
        language: LanguageDefinition,
        state: inout SyntaxState
    ) -> [SyntaxToken] {
        SyntaxScanner(language: language).highlight(text, base: base, state: &state)
    }

    /// 业务作用：复用已确认的资源集合，维护当前片段的词法呈现并传播跨行注释状态。
    /// 参数说明:
    /// - text: 当前片段。
    /// - base: 原始正文字节起点。
    /// - language: 固定语言定义。
    /// - keywords: 与该定义一同建立的关键字集合。
    /// - perlGrammarKeywords: 随包的 Perl 关键字集合，用于区分限定符和字面引号。
    /// - snapshot: 供跨行标点标量确认来源和原始字节的快照，独立片段只使用本地证据。
    /// - state: 本流程独立词法状态。
    /// - deadline: 跨行字符串与 Perl 词法采用的共同截止。
    /// - allowsCoffeeInterpolation: 允许在外层字符串内单独扫描插值；表达式内部禁用重复进入。
    /// 返回：原始坐标中的样式片段，不产生编辑事务。
    static func scan(
        _ text: String,
        base: Int,
        language: LanguageDefinition,
        keywords: Set<String>,
        perlGrammarKeywords: Set<String>? = nil,
        snapshot: DocumentSnapshot? = nil,
        state: inout SyntaxState,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(5)),
        allowsCoffeeInterpolation: Bool = true
    ) -> [SyntaxToken] {
        if ["normal", "nfo"].contains(language.id) {
            return []
        }
        if state.supplementalLanguageBlock?.language != language.id {
            state.supplementalLanguageBlock = nil
        }
        if language.id != "perl" {
            state.pendingPerlHeredocs.removeAll()
            state.perlScalarContinuation = nil
            state.perlCodeContext = PerlCodeContext()
        }
        else if let continuation = state.perlScalarContinuation {
            // 已确认的标量可以跨过引用正文。每个中间片段都须同源，正文也不能越过后继标量的终点。
            let inHeredoc =
                state.supplementalDocumentBlock?.heredocMargin != nil || !state.pendingPerlHeredocs.isEmpty
            guard state.diagnostic == nil, continuation.matches(text, base: base, snapshot: snapshot),
                !inHeredoc || text.utf8.count < continuation.end - base
            else {
                state.diagnostic = "Perl 标量续片段与原快照、连续位置或实际字节不一致。"
                return []
            }
        }
        if state.supplementalDocumentBlock == nil, !state.pendingPerlHeredocs.isEmpty {
            // 排队的引用正文优先于尚未闭合的标量，同一开端行的多个定界符按声明顺序交接。
            state.supplementalDocumentBlock = state.pendingPerlHeredocs.removeFirst()
        }
        if state.supplementalDocumentBlock?.heredocMargin != nil
            || state.blockEnd.isEmpty && state.supplementalLanguageBlock == nil
                && !state.perlCodeContext.continuesImportGlob && state.perlScalarContinuation == nil,
            let tokens = SupplementalDocumentBlock.scan(
                text,
                base: base,
                language: language.id,
                state: &state.supplementalDocumentBlock
            )
        {
            // 正文和终止行只推进原文字节位置。最后一项闭合后再接回标量，不能重复登记实参。
            state.perlScalarContinuation?.next += text.utf8.count
            if state.supplementalDocumentBlock == nil, !state.pendingPerlHeredocs.isEmpty {
                // 下一份正文紧跟本次终止行，不能沿用队列开端所在行的换行格式。
                state.pendingPerlHeredocs[0].heredocLineStart = PerlHeredocLineStart(after: text.utf8.last)
            }
            return tokens
        }
        let bytes = Array(text.utf8)
        var result: [SyntaxToken] = []
        var i = 0
        var perlContext = language.id == "perl" ? state.perlCodeContext : nil
        var nextPerlDeadlineCheck = 0
        let perlDeadlineMessage = "Perl 高亮已超过共同截止，未发布部分样式。"
        /// 业务作用：只在当前片段内比较词法起止标记，拒绝越界读取。
        /// 参数说明:
        /// - value: 待匹配的字面标记。
        /// - at: 当前片段字节位置。
        /// 返回：原字节完全匹配时为真。
        func matches(_ value: String, at: Int) -> Bool {
            let token = Array(value.utf8)
            return !token.isEmpty && at + token.count <= bytes.count
                && bytes[at..<(at + token.count)].elementsEqual(token)
        }
        /// 业务作用：把局部词法片段转换为所属文档的呈现范围。
        /// 参数说明:
        /// - start: 片段内起始字节。
        /// - end: 不包含的结束字节。
        /// - kind: 呈现类型。
        /// - style: 已确定的原生样式身份，允许主题覆盖。
        /// 返回：非空片段进入语法结果，不产生正文修改。
        func emit(_ start: Int, _ end: Int, _ kind: SyntaxKind, style: String? = nil) {
            if end > start {
                result.append(
                    SyntaxToken(
                        range: ByteRange(
                            base + start,
                            base + end
                        ),
                        kind: kind,
                        lexicalStyle: style
                    )
                )
            }
        }
        if language.id == "markdown", bytes.first == 35 {
            emit(0, bytes.count, .heading)
            return result
        }
        if var continuation = state.perlScalarContinuation {
            // 只投影当前片段可见的部分，标量内的标点和闭合括号不能再进入声明。
            i = min(bytes.count, continuation.end - base)
            continuation.next += i
            state.perlScalarContinuation = continuation.next < continuation.end ? continuation : nil
            if state.perlScalarContinuation != nil, let comment = bytes.firstIndex(of: 35) {
                // 标量内注释仍由普通行注释分支着色，检查点接续位置包含完整行尾。
                i = comment
            }
            emit(0, i, .text, style: "perl:12")
        }
        while i < bytes.count {
            if perlContext != nil, i >= nextPerlDeadlineCheck {
                // 长行不必等到处理完成才发现取消或截止；失败时整行样式都不发布。
                guard !Task.isCancelled, ContinuousClock.now < deadline else {
                    state.diagnostic = perlDeadlineMessage
                    return []
                }
                nextPerlDeadlineCheck = i + 4096
            }
            if i == 0, perlContext?.continuesImportGlob == true,
                let end = perlContext?.importAngleEnd(in: bytes, at: i)
            {
                // 首段已经占据一个实参，续行中的结构符号都属于模式，只有最外层闭合后的代码才参与声明。
                i = end
                continue
            }
            let start = i
            var nextIsApostropheQualifier = false
            var isImportValueName = false
            var pendingPerlQuote = false
            var scannedPerlAngle = false
            var perlQuote: PerlQuotedFragment?
            var dynamicPerlQuoteFragment: PerlCodeContext.DynamicQuoteFragment?
            defer {
                if i > start, perlContext != nil {
                    let token = result.last.flatMap { candidate in
                        candidate.range.lower == base + start && candidate.range.upper == base + i
                            ? candidate : nil
                    }
                    perlContext?.consume(
                        in: bytes,
                        from: start,
                        to: i,
                        token: token,
                        nextIsApostropheQualifier: nextIsApostropheQualifier,
                        isImportValueName: isImportValueName,
                        pendingPerlQuote: pendingPerlQuote,
                        perlQuote: perlQuote,
                        dynamicQuoteFragment: dynamicPerlQuoteFragment,
                        scannedAngleOperand: scannedPerlAngle
                    )
                }
            }
            if language.id == "php",
                state.phpFragmentLiteral != nil || state.blockEnd.isEmpty && bytes[i] == 60
            {
                do {
                    if let end = try PHPDocumentString.fragmentEnd(
                        in: bytes,
                        at: i,
                        deadline: deadline,
                        state: &state.phpFragmentLiteral
                    ) {
                        i = end
                        emit(start, i, .string)
                        continue
                    }
                }
                catch {
                    // 无法确定字面终点时停止发布，余下标记不能取得结构资格。
                    state.diagnostic = error.localizedDescription
                    return []
                }
            }
            if var block = state.supplementalLanguageBlock {
                if block.awaitsFirstPerlDelimiter, PerlCodeContext.isWhitespace(bytes[i]) {
                    i += 1
                    continue
                }
                if block.hasPerlDelimiterGapComment(in: bytes, at: i) {
                    i = bytes.count
                    emit(start, i, .comment)
                    break
                }
                let opensPerlQuote = block.awaitsPerlQuoteDelimiter
                i = block.consume(in: bytes, from: i)
                if i > start {
                    perlQuote = block.perlQuotedFragment(
                        in: start..<i,
                        startsLiteral: opensPerlQuote,
                        includesOpeningDelimiter: opensPerlQuote
                    )
                    if perlContext != nil, perlQuote == nil {
                        dynamicPerlQuoteFragment = opensPerlQuote ? .opening : .continuation
                    }
                    result.append(
                        SyntaxToken(
                            range: ByteRange(base + start, base + i),
                            kind: block.kind,
                            lexicalStyle: block.style
                        )
                    )
                }
                state.supplementalLanguageBlock = block.depth == 0 ? nil : block
            }
            else if !state.blockEnd.isEmpty {
                while i < bytes.count && !matches(state.blockEnd, at: i) {
                    i += 1
                }
                if i < bytes.count {
                    i += state.blockEnd.utf8.count
                    state.blockEnd = ""
                }
                emit(start, i, .comment)
            }
            else if perlContext?.allowsQuoteOperator(
                separated: i == 0 || PerlCodeContext.isWhitespace(bytes[i - 1])
            ) != false,
                let (block, length) = SupplementalLanguageBlock.beginning(
                    in: bytes,
                    at: i,
                    language: language.id,
                    perlContext: perlContext
                )
            {
                var block = block
                if block.awaitsFirstPerlDelimiter {
                    // 后继定界符可决定引用身份，胖逗号仍可确认同名裸键。
                    i += length
                    pendingPerlQuote = block.awaitsPerlQuoteDelimiter
                    if keywords.contains(String(decoding: bytes[start..<i], as: UTF8.self)) {
                        emit(start, i, .keyword)
                    }
                    state.supplementalLanguageBlock = block
                    continue
                }
                let bodyStart = i + length
                i = block.consume(in: bytes, from: bodyStart)
                perlQuote = block.perlQuotedFragment(in: bodyStart..<i, startsLiteral: true)
                result.append(
                    SyntaxToken(
                        range: ByteRange(base + start, base + i),
                        kind: block.kind,
                        lexicalStyle: block.style
                    )
                )
                state.supplementalLanguageBlock = block.depth == 0 ? nil : block
            }
            else if bytes[i] == 60, let end = perlContext?.importAngleEnd(in: bytes, at: i) {
                scannedPerlAngle =
                    perlContext?.continuesImportGlob == true || end > i + 1 && bytes[end - 1] == 62
                i = end
            }
            else if let perlContext,
                let (body, end) = SupplementalDocumentBlock.perlHeredoc(
                    in: bytes,
                    at: i,
                    context: perlContext
                )
            {
                i = end
                if state.pendingPerlHeredocs.count < 64 {
                    state.pendingPerlHeredocs.append(body)
                }
                else {
                    state.diagnostic = "Perl 同一物理行的引用文档超出词法状态上限"
                }
                emit(start, i, .string, style: "perl:22")
            }
            else if language.id == "coffeescript", let end = CoffeeScriptLiterals.regexEnd(in: bytes, at: i) {
                i = end
                emit(start, i, .string, style: "coffeescript:14")
            }
            else if let perlContext, bytes[i] == 36,
                let end = PerlOperandScanner.scalarEnd(
                    in: bytes,
                    at: i,
                    inImport: perlContext.isReadingImport,
                    afterPrint: perlContext.isPrintPrefix,
                    sourceUsesUTF8: perlContext.sourceUsesUTF8,
                    base: base,
                    source: snapshot?.text,
                    pendingHeredocs: state.pendingPerlHeredocs,
                    deadline: deadline
                )
            {
                i = min(bytes.count, end)
                if end > i, let snapshot {
                    state.perlScalarContinuation = PerlSourceContinuation(
                        snapshot: snapshot,
                        next: base + i,
                        end: base + end
                    )
                    // 只对跨行确认的标量分离尾注，使首段仍只登记一次操作数，同行的 $#array 保持完整。
                    if let comment = bytes[start...].firstIndex(of: 35) {
                        i = comment
                    }
                }
                emit(start, i, .text, style: "perl:12")
            }
            else if let end = perlContext?.declarationNumberEnd(in: bytes, at: i) {
                i = end
                emit(start, i, .number)
            }
            else if matches(language.lineComment, at: i) {
                i = bytes.count
                emit(start, i, .comment)
                break
            }
            else if matches(language.blockStart, at: i), !language.blockEnd.isEmpty {
                state.blockEnd = language.blockEnd
                i += language.blockStart.utf8.count
                while i < bytes.count && !matches(state.blockEnd, at: i) {
                    i += 1
                }
                if i < bytes.count {
                    i += state.blockEnd.utf8.count
                    state.blockEnd = ""
                }
                emit(start, i, .comment)
            }
            else if bytes[i] == 34, language.id == "coffeescript", allowsCoffeeInterpolation {
                let literal = CoffeeScriptLiterals.doubleQuoted(in: bytes, at: i)
                for expression in literal.expressions {
                    let content = (expression.lowerBound + 2)..<(expression.upperBound - 1)
                    emit(i, expression.lowerBound, .string, style: "coffeescript:6")
                    emit(expression.lowerBound, content.lowerBound, .punctuation, style: "coffeescript:10")
                    var expressionState = SyntaxState()
                    result.append(
                        contentsOf: scan(
                            String(decoding: bytes[content], as: UTF8.self),
                            base: base + content.lowerBound,
                            language: language,
                            keywords: keywords,
                            state: &expressionState,
                            allowsCoffeeInterpolation: false
                        )
                    )
                    emit(content.upperBound, expression.upperBound, .punctuation, style: "coffeescript:10")
                    i = expression.upperBound
                }
                emit(i, literal.end, .string, style: "coffeescript:6")
                i = literal.end
            }
            else if bytes[i] == 39, perlContext?.usesApostropheQualifier(in: bytes, at: i) == true {
                i += 1
            }
            else if bytes[i] == 34 || bytes[i] == 39 || bytes[i] == 96 {
                let quote = bytes[i]
                var closed = false
                i += 1
                while i < bytes.count {
                    if bytes[i] == 92 {
                        i = min(bytes.count, i + 2)
                    }
                    else if bytes[i] == quote {
                        i += 1
                        closed = true
                        break
                    }
                    else {
                        i += 1
                    }
                }
                if !closed, perlContext?.isReadingImport == true {
                    // 普通引号和反引号都要等到实际闭合，续行的逗号、分号和花括号不能改变外层导入。
                    let block = SupplementalLanguageBlock(
                        language: "perl",
                        closing: String(UnicodeScalar(quote)),
                        kind: .string,
                        style: SyntaxKind.string.rawValue,
                        skipsEscapes: true
                    )
                    perlQuote = block.perlQuotedFragment(in: (start + 1)..<i, startsLiteral: true)
                    state.supplementalLanguageBlock = block
                }
                emit(start, i, .string)
            }
            else if (48...57).contains(bytes[i]) {
                i += 1
                while i < bytes.count
                    && ((48...57).contains(bytes[i]) || (65...70).contains(bytes[i])
                        || (97...102).contains(bytes[i]) || [46, 120, 88, 95].contains(bytes[i]))
                {
                    i += 1
                }
                emit(start, i, .number, style: language.id == "coffeescript" ? "coffeescript:4" : nil)
            }
            else if isWord(bytes[i]) {
                i += 1
                while i < bytes.count && (isWord(bytes[i]) || (48...57).contains(bytes[i])) {
                    i += 1
                }
                if i == start + 1, bytes[start] == 120, i < bytes.count, bytes[i] == 61,
                    i + 1 == bytes.count || bytes[i + 1] != 62,
                    let end = perlContext?.utf8OperatorEnd(in: bytes, at: start)
                {
                    i = end
                    continue
                }
                let word = String(decoding: bytes[start..<i], as: UTF8.self)
                if perlContext?.isReadingImport == true || perlContext?.followsIndirectHandle == true {
                    // 内置操作符与普通裸名称的语法不同，用户添加的着色词不能改变参数边界。
                    isImportValueName = !(perlGrammarKeywords ?? keywords).contains(word)
                }
                if i + 1 < bytes.count, bytes[i] == 39, isWord(bytes[i + 1]), let perlContext {
                    let separated = start == 0 || NativeBasicCharacters.isSpace(bytes[start - 1])
                    // 确认过的名称语境优先，独立内置命令后的单引号仍可开启实际字面值。
                    nextIsApostropheQualifier =
                        perlContext.expectsQualifiedNameComponent(separated: separated)
                        || !(perlGrammarKeywords ?? keywords).contains(word)
                }
                if keywords.contains(word) || keywords.contains(word.lowercased()) {
                    emit(start, i, .keyword)
                }
            }
            else if bytes[i] == 60 && ["xml", "html", "php", "jsp", "asp"].contains(language.id),
                ["xml", "html"].contains(language.id)
                    || i + 1 < bytes.count
                        && ((65...90).contains(bytes[i + 1]) || (97...122).contains(bytes[i + 1])
                            || [33, 47, 63].contains(bytes[i + 1]))
            {
                // 嵌入脚本中的比较和移位运算不能吞掉同行字符串或注释，只有标签起始外观进入标记分支。
                i += 1
                while i < bytes.count && bytes[i] != 62 {
                    i += 1
                }
                if i < bytes.count {
                    i += 1
                }
                emit(start, i, .tag)
            }
            else {
                if let end = perlContext?.utf8OperatorEnd(in: bytes, at: i) {
                    i = end
                }
                else if let perlContext, i + 1 < bytes.count,
                    bytes[i] == bytes[i + 1] && perlContext.formsRepeatedOperator(bytes[i])
                        || (bytes[i] == 45 || bytes[i] == 61) && bytes[i + 1] == 62
                {
                    i += 2
                }
                else {
                    i += 1
                }
            }
        }
        if let perlContext {
            guard !Task.isCancelled, ContinuousClock.now < deadline else {
                state.diagnostic = perlDeadlineMessage
                return []
            }
            // 无法完整保存功能声明时，后续原型和定界规则不再可信。
            guard !perlContext.featureArgumentBudgetExceeded else {
                state.diagnostic = "Perl 功能参数超出词法状态容量，未发布部分样式。"
                return []
            }
            // 未登记的包符号可能改变后续的左移或正文判定，超过容量时统一拒绝发布。
            guard !perlContext.packagePrototypeBudgetExceeded else {
                state.diagnostic = "Perl 包原型超出词法状态容量，未发布部分样式。"
                return []
            }
            state.perlCodeContext = perlContext
        }
        return result
    }

    /// 业务作用：识别词法标识符边界，UTF-8 非 ASCII 字节不被当成标点截断。
    /// 参数说明:
    /// - byte: 当前字节。
    /// 返回：可属于标识符的字节。
    static func isWord(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 || byte >= 128
    }
}
