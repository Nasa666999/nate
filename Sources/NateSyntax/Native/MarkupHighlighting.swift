import Foundation
import NateCore

struct MarkupHighlightState: Equatable, Sendable {
    var lexer: MarkupLexing
    let source: UUID?
    let document: UUID?
    let revision: UInt64?
    let language: String
    var nextOffset = 0
    var opener: Int?
    var scriptOrigin: Int?
    var script = CLexicalState()
    var template: MarkupTemplateLexing?
    var aspPageLanguage = ASPPageLanguage.vbScript
    var aspDirective: [UInt8]?
}

enum MarkupHighlighting {
    private enum Paint: UInt8 {
        case plain, tag, attribute = 3, doubleQuote = 6, singleQuote, comment = 9, entity, processing = 12
        case cdata = 17, attributeValue = 19, declaration = 21
        case templateKeyword = 40, templateNumber, templateOperation, templateString, templateComment
        case phpComplexVariable = 104, phpHeredoc = 119, phpNowdoc = 120, phpStringVariable = 126

        /// 业务作用：把属性、声明和正文实体映射到编辑器主题，保持字面和注释的结构隔离。
        /// 参数说明: 无。
        /// 返回：此标记词法身份对应的编辑器样式类别。
        var kind: SyntaxKind {
            switch self {
            case .plain: return .text
            case .tag, .processing, .declaration: return .tag
            case .attribute, .templateKeyword: return .keyword
            case .comment, .templateComment: return .comment
            case .templateNumber: return .number
            case .templateOperation: return .punctuation
            case .doubleQuote, .singleQuote, .attributeValue, .entity, .cdata, .templateString: return .string
            case .phpHeredoc, .phpNowdoc, .phpStringVariable, .phpComplexVariable: return .string
            }
        }
    }

    /// 业务作用：从同一正文连续识别 HTML 和 XML 标签、属性、注释、CDATA 与嵌入 JavaScript。
    /// 参数说明:
    /// - text: 当前显示片段，保留实际 UTF-8 字节。
    /// - base: 原文中此片段的起点。
    /// - language: 当前标记方言及可用的脚本词法资源。
    /// - keywords: 从当前服务器语言资源确认的关键字。
    /// - snapshot: 固定原文及修订，用于复验跨行标签和传播状态。
    /// - deadline: 本次显示任务的共同截止。
    /// - protectHost: 结构输入所需的宿主与表达式遮罩。
    /// - state: 本次显示通道持有的同源检查点。
    /// 返回：原字节上的完整呈现；超限、过期或失去来源时不交付部分词法。
    static func highlight(
        _ text: String,
        base: Int,
        language: LanguageDefinition,
        keywords: Set<String>,
        snapshot: DocumentSnapshot?,
        deadline: ContinuousClock.Instant,
        protectHost: Bool = false,
        state: inout SyntaxState
    ) -> [SyntaxToken] {
        guard state.diagnostic == nil else {
            return []
        }
        let dialect: MarkupDialect = language.id == "xml" ? .xml : .html
        var checkpoint =
            state.markupHighlight
            ?? MarkupHighlightState(
                lexer: MarkupLexing(dialect: dialect),
                source: snapshot?.text.sourceIdentity,
                document: snapshot?.id,
                revision: snapshot?.revision,
                language: language.id
            )
        do {
            guard text.utf8.count <= 1_048_576, base == checkpoint.nextOffset,
                base <= Int.max - text.utf8.count, checkpoint.lexer.dialect == dialect,
                checkpoint.source == snapshot?.text.sourceIdentity, checkpoint.document == snapshot?.id,
                checkpoint.revision == snapshot?.revision, checkpoint.language == language.id
            else {
                throw NateError.message("标记高亮需要同源连续片段，单个片段最多 1 MiB。")
            }
            var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 8_388_608)
            let bytes = Array(text.utf8)
            let end = base + bytes.count
            if let snapshot {
                guard snapshot.text.isBoundary(base), snapshot.text.isBoundary(end),
                    snapshot.text.bytes(in: ByteRange(base, end)).elementsEqual(bytes)
                else {
                    throw NateError.message("标记高亮的呈现片段与固定正文不一致。")
                }
            }
            let tokens = try scan(
                bytes,
                base: base,
                language: language,
                keywords: keywords,
                snapshot: snapshot,
                protectHost: protectHost,
                checkpoint: &checkpoint,
                budget: &budget
            )
            try budget.check()
            checkpoint.nextOffset = end
            state.markupHighlight = checkpoint
            return tokens
        }
        catch {
            state.diagnostic = error.localizedDescription
            return []
        }
    }

    /// 业务作用：按现有标记边界推进样式，并只在真实 HTML 脚本正文内应用脚本词法。
    /// 参数说明:
    /// - bytes: 已验证的连续原字节。
    /// - base: 原文绝对起点。
    /// - language: 当前方言及脚本资源。
    /// - keywords: 服务器端代码可用的完整词表。
    /// - snapshot: 已确认的源正文。
    /// - protectHost: 仅向结构分析交付服务器代码时为真。
    /// - checkpoint: 同一文档先前片段留下的标记及脚本状态。
    /// - budget: 整个片段共同的扫描预算。
    /// 返回：可按原字节直接投影的完整样式片段。
    private static func scan(
        _ bytes: [UInt8],
        base: Int,
        language: LanguageDefinition,
        keywords: Set<String>,
        snapshot: DocumentSnapshot?,
        protectHost: Bool,
        checkpoint: inout MarkupHighlightState,
        budget: inout ANSILexingBudget
    ) throws -> [SyntaxToken] {
        var paints = [Paint](repeating: .plain, count: bytes.count)
        var scripts: [SyntaxToken] = []
        var scriptStart: Int?
        var rawTag = false
        var cursor = 0
        let scriptKeywords = language.embeddedScriptRules?.groups.first ?? []
        while cursor < bytes.count {
            try budget.consume()
            if var template = checkpoint.template {
                let span = try template.read(
                    in: bytes,
                    at: cursor,
                    keywords: keywords,
                    scriptKeywords: scriptKeywords,
                    budget: &budget
                )
                let color: Paint
                switch span.style {
                case .delimiter: color = .processing
                case .keyword: color = .templateKeyword
                case .number: color = .templateNumber
                case .operation: color = .templateOperation
                case .string: color = .templateString
                case .phpHeredoc: color = .phpHeredoc
                case .phpNowdoc: color = .phpNowdoc
                case .phpStringVariable: color = .phpStringVariable
                case .phpComplexVariable: color = .phpComplexVariable
                case .comment: color = .templateComment
                case .plain: color = .plain
                }
                let opaque = protectHost && (template.isJSPExpression || span.style == .delimiter)
                for index in cursor..<span.end {
                    paints[index] = opaque ? .comment : color
                }
                if let count = checkpoint.aspDirective?.count {
                    if span.closed {
                        // 只有完整页指令能改变后续代码的方言，残缺或未知声明保留原状态。
                        if let source = checkpoint.aspDirective,
                            let dialect = ASPPageLanguage.declared(in: source)
                        {
                            checkpoint.aspPageLanguage = dialect
                        }
                        checkpoint.aspDirective = nil
                    }
                    else if span.end - cursor <= 4096 - count {
                        checkpoint.aspDirective?.append(contentsOf: bytes[cursor..<span.end])
                    }
                    else {
                        checkpoint.aspDirective = nil
                    }
                }
                checkpoint.template = span.closed ? nil : template
                cursor = span.end
                continue
            }
            let mode = checkpoint.lexer.mode
            let byte = bytes[cursor]
            if language.id == "jsp", byte == 36 || byte == 35 {
                let stage = checkpoint.lexer.tag.stage
                let inAttribute =
                    mode == .tag && (stage == .quoted || stage == .unquoted || stage == .beforeValue)
                if mode == .data || inAttribute,
                    let expression = try MarkupTemplateLexing.jspExpression(
                        in: bytes,
                        at: cursor,
                        inAttribute: inAttribute,
                        budget: &budget
                    )
                {
                    if inAttribute, stage == .beforeValue {
                        checkpoint.lexer.consume(byte)
                    }
                    // EL 内的引号和尖括号交给表达式解释，宿主仍持有进入表达式之前的属性状态。
                    paints[cursor] = protectHost ? .comment : .processing
                    paints[cursor + 1] = paints[cursor]
                    checkpoint.template = expression
                    cursor += 2
                    continue
                }
            }
            if mode == .data, byte == 60,
                let (template, end) = MarkupTemplateLexing.opening(
                    in: bytes,
                    at: cursor,
                    language: language.id,
                    aspLanguage: checkpoint.aspPageLanguage
                )
            {
                for index in cursor..<end {
                    paints[index] = protectHost ? .comment : .processing
                }
                checkpoint.template = template
                if template.isASPDirective {
                    checkpoint.aspDirective = []
                }
                cursor = end
                continue
            }
            let closesRaw = mode == .raw && rawEnd(at: cursor, bytes: bytes, lexer: checkpoint.lexer)
            rawTag = rawTag || closesRaw
            if !protectHost, mode == .raw, checkpoint.scriptOrigin != nil, !rawTag,
                !checkpoint.lexer.rawClosing
            {
                scriptStart = scriptStart ?? cursor
            }
            else if let start = scriptStart {
                scripts += try scriptTokens(
                    bytes[start..<cursor],
                    base: base + start,
                    language: language,
                    checkpoint: &checkpoint,
                    deadline: budget.deadline
                )
                scriptStart = nil
            }
            if mode == .data, byte == 38,
                let end = entityEnd(in: bytes, at: cursor)
            {
                for index in cursor..<end {
                    paints[index] = protectHost ? .comment : .entity
                }
                cursor = end
                continue
            }
            if mode == .data, byte == 60, cursor + 1 < bytes.count,
                MarkupTag.whitespace(bytes[cursor + 1]) || bytes[cursor + 1] == 62
            {
                cursor += 1
                continue
            }
            if mode == .data, byte == 60 {
                checkpoint.opener = base + cursor
            }
            paints[cursor] =
                protectHost
                ? .comment
                : paint(
                    byte,
                    mode: mode,
                    tag: checkpoint.lexer.tag,
                    isRawTag: rawTag || checkpoint.lexer.rawClosing
                )
            checkpoint.lexer.consume(byte)
            if mode == .raw, checkpoint.lexer.mode != .raw {
                rawTag = false
                checkpoint.scriptOrigin = nil
                checkpoint.script = CLexicalState()
            }
            if mode == .bang, let opener = checkpoint.opener,
                checkpoint.lexer.mode == .comment || checkpoint.lexer.mode == .cdata
            {
                let paint: Paint = protectHost || checkpoint.lexer.mode == .comment ? .comment : .cdata
                for index in max(0, opener - base)...cursor {
                    paints[index] = paint
                }
            }
            if mode == .tag, checkpoint.lexer.mode == .raw,
                checkpoint.lexer.rawName.elementsEqual("script".utf8), language.embeddedScriptRules != nil,
                let opener = checkpoint.opener
            {
                let range = ByteRange(opener, base + cursor + 1)
                if range.count <= 65_536 {
                    let tag: [UInt8]
                    if let snapshot {
                        tag = snapshot.text.bytes(in: range)
                    }
                    else {
                        tag = opener >= base ? Array(bytes[(opener - base)...cursor]) : []
                    }
                    if !tag.isEmpty, try HTMLScriptAttributes.allowsInline(tag, check: budget.check) {
                        checkpoint.scriptOrigin = range.upper
                    }
                }
            }
            cursor += 1
            guard scripts.count <= 65_536 else {
                throw NateError.message("标记高亮的词元数量超过 65536 项。")
            }
        }
        if let start = scriptStart {
            scripts += try scriptTokens(
                bytes[start...],
                base: base + start,
                language: language,
                checkpoint: &checkpoint,
                deadline: budget.deadline
            )
        }
        var start = 0
        while start < paints.count {
            try budget.consume()
            let paint = paints[start]
            var end = start + 1
            while end < paints.count, paints[end] == paint {
                end += 1
            }
            if paint != .plain {
                guard scripts.count < 65_536 else {
                    throw NateError.message("标记高亮的词元数量超过 65536 项。")
                }
                scripts.append(
                    SyntaxToken(
                        range: ByteRange(base + start, base + end),
                        kind: paint.kind,
                        lexicalStyle: language.id + ":" + String(paint.rawValue),
                        nativeStyle: paint.rawValue >= 104 ? paint.rawValue : nil
                    )
                )
            }
            start = end
        }
        return scripts.sorted { $0.range.lower < $1.range.lower }
    }

    /// 业务作用：属性引号及标记的边界采用现有解析状态，避免把引号内的尖括号解释为标签。
    /// 参数说明:
    /// - byte: 当前原字节。
    /// - mode: 已确认的标记状态。
    /// - tag: 属性与引号的当前状态。
    /// - isRawTag: 当前字符进入了实际原始文本结束标签。
    /// 返回：当前字节所属的独立呈现类别。
    private static func paint(_ byte: UInt8, mode: MarkupMode, tag: MarkupTag, isRawTag: Bool) -> Paint {
        switch mode {
        case .data: return byte == 60 ? .tag : .plain
        case .less: return byte == 63 ? .processing : .tag
        case .bang, .declaration: return .declaration
        case .comment: return .comment
        case .cdata: return .cdata
        case .processing: return .processing
        case .raw: return isRawTag ? .tag : .plain
        case .tag:
            switch tag.stage {
            case .quoted: return tag.quote == 34 ? .doubleQuote : .singleQuote
            case .beforeValue where byte == 34 || byte == 39:
                return byte == 34 ? .doubleQuote : .singleQuote
            case .beforeValue, .unquoted:
                return MarkupTag.whitespace(byte) || byte == 62 ? .tag : .attributeValue
            case .beforeAttribute, .attribute, .afterAttribute:
                return MarkupTag.whitespace(byte) || [47, 61, 62].contains(byte) ? .tag : .attribute
            default: return .tag
            }
        }
    }

    /// 业务作用：仅在原始元素的实际结束标签处分离脚本与标记，比较符号仍由脚本解释。
    /// 参数说明:
    /// - cursor: 当前候选原字节位置。
    /// - bytes: 当前完整呈现片段。
    /// - lexer: 已确认的原始元素名称及转义状态。
    /// 返回：同名闭合记号及后继边界都符合时为真。
    private static func rawEnd(at cursor: Int, bytes: [UInt8], lexer: MarkupLexing) -> Bool {
        let end = cursor + lexer.rawExpected.count
        guard bytes[cursor] == 60, end < bytes.count, !lexer.ambiguousScript,
            !lexer.rawName.elementsEqual("plaintext".utf8),
            bytes[cursor..<end].map(NativeBasicCharacters.lowercase) == lexer.rawExpected
        else {
            return false
        }
        let separator = bytes[end]
        return separator == 62 || separator == 47 || MarkupTag.whitespace(separator)
    }

    /// 业务作用：独立识别有明确结束符的实体外观，避免误占普通正文的单个 &。
    /// 参数说明:
    /// - bytes: 已验证的当前原文。
    /// - start: 当前 & 原字节的位置。
    /// 返回：完整实体外观的排他终点；缺少真实结尾时为空。
    private static func entityEnd(in bytes: [UInt8], at start: Int) -> Int? {
        let end = min(bytes.count, start + 35)
        var i = start + 1
        if i < end, bytes[i] == 35 {
            i += 1
        }
        let body = i
        while i < end, NativeBasicCharacters.isLetter(bytes[i]) || (48...57).contains(bytes[i]) {
            i += 1
        }
        return i > body && i < end && bytes[i] == 59 ? i + 1 : nil
    }

    /// 业务作用：复用脚本的原生样式和行间状态，并把脚本相对字节映射回标记文档。
    /// 参数说明:
    /// - bytes: 当前脚本正文的实际片段。
    /// - base: 此片段的原文绝对起点。
    /// - language: 当前已验证的脚本资源。
    /// - checkpoint: 同一标签的脚本状态。
    /// - deadline: 当前语法与脚本共用的截止。
    /// 返回：绝对文档坐标的词元；脚本无法完整分类时不发布本次结果。
    private static func scriptTokens(
        _ bytes: ArraySlice<UInt8>,
        base: Int,
        language: LanguageDefinition,
        checkpoint: inout MarkupHighlightState,
        deadline: ContinuousClock.Instant
    ) throws -> [SyntaxToken] {
        guard let origin = checkpoint.scriptOrigin, !bytes.isEmpty else {
            return []
        }
        var state = SyntaxState()
        state.c = checkpoint.script
        let tokens = CLexing.highlight(
            String(decoding: bytes, as: UTF8.self),
            base: base - origin,
            language: "javascript.js",
            keywords: [],
            secondaryKeywords: [],
            globalClasses: [],
            documentationKeywords: [],
            scriptRules: language.embeddedScriptRules,
            deadline: deadline,
            state: &state
        )
        if let diagnostic = state.diagnostic {
            throw NateError.message(diagnostic)
        }
        checkpoint.script = state.c
        return tokens.map { token in
            SyntaxToken(
                range: ByteRange(token.range.lower + origin, token.range.upper + origin),
                kind: token.kind,
                foreground: token.foreground,
                background: token.background,
                fontStyle: token.fontStyle,
                lexicalStyle: token.lexicalStyle
            )
        }
    }
}
