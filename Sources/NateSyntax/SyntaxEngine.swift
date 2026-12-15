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
    /// - source: 同一快照的原文，用于确认跨行标点标量，独立片段只使用本地证据。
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
        source: PieceTree? = nil,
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
            state.remainingPerlScalarBytes = 0
            state.perlCodeContext = PerlCodeContext()
        }
        else if state.supplementalDocumentBlock == nil, !state.pendingPerlHeredocs.isEmpty {
            // 引用正文从下一物理行开始，同一开端行的多个定界符按声明顺序交接。
            state.supplementalDocumentBlock = state.pendingPerlHeredocs.removeFirst()
        }
        if state.supplementalDocumentBlock?.requiresExactClose == true
            || state.blockEnd.isEmpty && state.supplementalLanguageBlock == nil
                && !state.perlCodeContext.continuesImportGlob && state.remainingPerlScalarBytes == 0,
            let tokens = SupplementalDocumentBlock.scan(
                text,
                base: base,
                language: language.id,
                state: &state.supplementalDocumentBlock
            )
        {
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
        if state.remainingPerlScalarBytes > 0 {
            // 开头片段已登记一次操作数。检查点只传递剩余字节数，续行的标点和闭合括号不能再进入声明。
            i = min(bytes.count, state.remainingPerlScalarBytes)
            state.remainingPerlScalarBytes -= i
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
            var perlQuote: PerlQuotedFragment?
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
                        perlQuote: perlQuote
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
                let end = perlScalarEnd(
                    in: bytes,
                    at: i,
                    inImport: perlContext.isReadingImport,
                    base: base,
                    source: state.pendingPerlHeredocs.isEmpty ? source : nil,
                    deadline: deadline
                )
            {
                i = min(bytes.count, end)
                state.remainingPerlScalarBytes = end - i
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
                let word = String(decoding: bytes[start..<i], as: UTF8.self)
                if perlContext?.isReadingImport == true {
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
                if let perlContext, i + 1 < bytes.count,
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

    /// 业务作用：识别导入中的标点标量，避免变量名中的分隔符或引号改变实参边界。
    /// 参数说明:
    /// - bytes: 当前物理片段的原字节。
    /// - start: 美元符号及本行可选空白后的候选位置。
    /// - base: 当前片段在同一快照中的字节起点。
    /// - source: 可连续取证的原文，无法确认后续内容时为空。
    /// - deadline: 所属高亮任务的共同截止。
    /// 返回：相对当前片段起点的排他终点，可跨物理行。普通名称、包限定和复合解引用交回代码扫描。
    private static func perlImportPunctuationEnd(
        in bytes: [UInt8],
        at start: Int,
        base: Int,
        source: PieceTree?,
        deadline: ContinuousClock.Instant
    ) -> Int? {
        /// 业务作用：复验控制变量和包限定符的紧邻字节，不跨过空白拼接名称。
        /// 参数说明:
        /// - offset: 从当前片段起点计数的原始字节位置。
        /// 返回：当前片段或同一快照中的字节，缺少后继时为空。
        func byte(at offset: Int) -> UInt8? {
            if offset < bytes.count {
                return bytes[offset]
            }
            guard let source, base >= 0, offset < source.byteCount - base else {
                return nil
            }
            return source.byte(at: base + offset)
        }

        /// 业务作用：在允许留白的标量边界查找下一字节，跨行空白不能引入额外列表项。
        /// 参数说明:
        /// - offset: 名称或花括号的候选起点。
        /// 返回：首个非空白字节和它的排他终点，原文或预算不足时不确认标量。
        func significantByte(from offset: Int) -> (UInt8, Int)? {
            var cursor = offset
            while cursor < bytes.count {
                if !PerlCodeContext.isWhitespace(bytes[cursor]) {
                    return (bytes[cursor], cursor + 1)
                }
                cursor += 1
            }
            // 独立片段没有可靠的后继，只有与快照逐字节相符的物理行才可继续判定。
            guard let source, base >= 0, bytes.count < source.byteCount - base,
                bytes.last == 10 || bytes.last == 13,
                source.bytes(in: ByteRange(base, base + bytes.count)) == bytes
            else {
                return nil
            }
            if let next = byte(at: cursor), !PerlCodeContext.isWhitespace(next) {
                return (next, cursor + 1)
            }
            // 只在当前行无法确认时分块查阅后文，不为长空白复制整段正文，也不延长高亮任务的截止。
            let limit = min(source.byteCount - base, 64 * 1024 * 1024)
            while cursor < limit {
                guard !Task.isCancelled, ContinuousClock.now < deadline else {
                    return nil
                }
                let end = min(cursor + 4096, limit)
                let chunk = source.bytes(in: ByteRange(base + cursor, base + end))
                if let index = chunk.firstIndex(where: {
                    !PerlCodeContext.isWhitespace($0)
                }) {
                    return (chunk[index], cursor + index + 1)
                }
                cursor = end
            }
            return nil
        }

        guard var (mark, end) = significantByte(from: start) else {
            return nil
        }
        let braced = mark == 123
        if braced {
            guard let name = significantByte(from: end) else {
                return nil
            }
            (mark, end) = name
        }
        guard "!\"$%&'()+,-./:;<=>?@[\\]^`{|}~".utf8.contains(mark) else {
            return nil
        }
        if mark == 94, let suffix = byte(at: end), suffix == 63 || (65...95).contains(suffix) {
            // 控制变量的第二个字节也属于名称，例如 $^[ 中的左方括号不能开启下标。
            end += 1
        }
        if braced {
            // 只合并完整的标点名称，${$ref} 等解引用仍需逐层读取。
            guard let (closing, limit) = significantByte(from: end), closing == 125 else {
                return nil
            }
            return limit
        }
        guard let next = byte(at: end) else {
            return end
        }
        // 根包限定符是后续名称的一部分，不能把 $'name 或 $::name 截成独立标量。
        if mark == 39 && isWord(next) || mark == 58 && next == 58 {
            return nil
        }
        // 第二个美元符号引出变量引用时，保留其名称、限定符或花括号供下一步扫描。
        if mark == 36,
            isWord(next) || (48...57).contains(next) || next == 36 || next == 123
                || next == 58 && byte(at: end + 1) == 58
        {
            return nil
        }
        return end
    }

    /// 业务作用：识别 Perl 特殊标量及数组末索引，保留它们在续行中的左操作数身份。
    /// 参数说明:
    /// - bytes: 当前已进入代码区的物理片段。
    /// - start: 已确认的美元符号位置。
    /// - inImport: 正在读取功能或常量导入时为真，需先区分特殊标量和引用开端。
    /// - base: 当前片段的快照字节起点。
    /// - source: 同一快照的连续原文，待处理引用文档隔断代码时不跨行查阅。
    /// - deadline: 跨行确认变量名时适用的共同截止。
    /// 返回：已确认标量或末索引的排他终点。花括号中的复合解引用仍交给代码扫描。
    private static func perlScalarEnd(
        in bytes: [UInt8],
        at start: Int,
        inImport: Bool,
        base: Int,
        source: PieceTree?,
        deadline: ContinuousClock.Instant
    ) -> Int? {
        var name = start + 1
        while inImport, name < bytes.count, PerlCodeContext.isWhitespace(bytes[name]) {
            name += 1
        }
        if inImport, name == bytes.count || bytes[name] != 35 {
            return perlImportPunctuationEnd(
                in: bytes,
                at: name,
                base: base,
                source: source,
                deadline: deadline
            )
        }
        guard name < bytes.count else {
            return nil
        }
        var end = name + 1
        if [33, 45, 63, 64, 124].contains(bytes[name]) {
            return end
        }
        if bytes[name] == 94, end < bytes.count, (65...90).contains(bytes[end]) {
            return end + 1
        }
        if bytes[name] == 36, end == bytes.count || !isWord(bytes[end]) && bytes[end] != 123 {
            return end
        }
        guard bytes[name] == 35, end < bytes.count else {
            return nil
        }
        if bytes[end] == 123 {
            // 解引用表达式继续走代码扫描，以保留嵌套括号、字符串与注释的实际范围。
            return end
        }
        if bytes[end] == 36 {
            end += 1
        }
        if end + 1 < bytes.count, bytes[end] == 58, bytes[end + 1] == 58 {
            end += 2
        }
        guard end < bytes.count, isWord(bytes[end]) else {
            return nil
        }
        end += 1
        while end < bytes.count {
            if isWord(bytes[end]) || (48...57).contains(bytes[end]) {
                end += 1
            }
            else if end + 2 < bytes.count, bytes[end] == 58, bytes[end + 1] == 58,
                isWord(bytes[end + 2])
            {
                end += 3
            }
            else {
                break
            }
        }
        return end
    }

    /// 业务作用：识别词法标识符边界，UTF-8 非 ASCII 字节不被当成标点截断。
    /// 参数说明:
    /// - byte: 当前字节。
    /// 返回：可属于标识符的字节。
    static func isWord(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 || byte >= 128
    }
}
