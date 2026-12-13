import Foundation
import NateCore

struct MarkupTemplateLexing: Equatable, Sendable {
    enum Style {
        case plain, delimiter, keyword, number, operation, string, comment
        case phpHeredoc, phpNowdoc, phpStringVariable, phpComplexVariable
    }

    private enum Mode: Equatable, Sendable {
        case code, lineComment, blockComment, serverComment, quoted(UInt8), phpDocument(PHPDocumentString)
    }

    let language: String
    private var mode: Mode
    private var expressionDepth: Int?
    private var aspPageLanguage: ASPPageLanguage?
    private(set) var isASPDirective = false

    /// 业务作用：JSP 模板表达式使用独立词法，表达式中的操作符不作为 Java 结构输入。
    /// 参数说明: 无。
    /// 返回：当前服务器范围属于 EL 表达式时为真。
    var isJSPExpression: Bool { expressionDepth != nil }

    /// 业务作用：只有服务器代码主体可授权结构字符调整，宿主、EL 与字面状态沿用实际输入。
    /// 参数说明: 无。
    /// 返回：当前词法位置属于可参与括号结构的服务器代码时为真。
    var isStructuralCode: Bool {
        mode == .code && expressionDepth == nil
    }

    private static let jspExpressionKeywords: Set<String> = [
        "and", "div", "empty", "eq", "false", "ge", "gt", "instanceof", "le", "lt", "mod", "ne", "not",
        "null",
        "or", "true",
    ]

    /// 业务作用：JSP 正文与属性按各自有效的 EL 入口识别插值，转义写法保持在原宿主范围。
    /// 参数说明:
    /// - bytes: 当前连续的 UTF-8 片段。
    /// - start: 候选表达式起始位置。
    /// - inAttribute: 当前是否处于一个实际标记属性值内。
    /// - budget: 与宿主标记共用的扫描额度。
    /// 返回：有效 EL 开端取得独立扫描状态，转义或不适用的分隔符由宿主解释。
    static func jspExpression(
        in bytes: [UInt8],
        at start: Int,
        inAttribute: Bool,
        budget: inout ANSILexingBudget
    ) throws -> Self? {
        guard start + 1 < bytes.count, bytes[start + 1] == 123,
            bytes[start] == 36 || inAttribute && bytes[start] == 35
        else {
            return nil
        }
        var escape = start
        while escape > 0, bytes[escape - 1] == 92 {
            try budget.consume()
            escape -= 1
        }
        guard (start - escape).isMultiple(of: 2) else {
            return nil
        }
        return Self(language: "jsp", mode: .code, expressionDepth: 1)
    }

    /// 业务作用：只在宿主标记正文的真实服务器定界符处开启对应语言范围。
    /// 参数说明:
    /// - bytes: 当前原始 UTF-8。
    /// - start: 标记正文的候选左尖括号位置。
    /// - language: 用户实际选定的文件语言。
    /// - aspLanguage: 当前 ASP 页面已确认的脚本方言。
    /// 返回：当前模板状态与其开端的排他边界，无法证明时由宿主标记解释。
    static func opening(
        in bytes: [UInt8],
        at start: Int,
        language: String,
        aspLanguage: ASPPageLanguage
    ) -> (Self, Int)? {
        if language == "php" {
            if matches([60, 63, 61], in: bytes, at: start) {
                return (Self(language: language, mode: .code), start + 3)
            }
            let end = start + 5
            if end <= bytes.count,
                bytes[start..<end].map(NativeBasicCharacters.lowercase).elementsEqual("<?php".utf8),
                end == bytes.count || MarkupTag.whitespace(bytes[end])
            {
                return (Self(language: language, mode: .code), end)
            }
        }
        else if (language == "jsp" || language == "asp"), matches([60, 37], in: bytes, at: start) {
            if language == "jsp", matches([60, 37, 45, 45], in: bytes, at: start) {
                return (Self(language: language, mode: .serverComment), start + 4)
            }
            let end = start + 2
            let inline = end < bytes.count && [33, 61, 64].contains(bytes[end])
            var lexer = Self(language: language, mode: .code)
            if language == "asp" {
                lexer.isASPDirective = inline && bytes[end] == 64
                lexer.aspPageLanguage = aspLanguage
            }
            return (lexer, end + (inline ? 1 : 0))
        }
        return nil
    }

    /// 业务作用：以真实字符串和注释状态保护模板闭合，服务器语言的正文不冒充宿主标签。
    /// 参数说明:
    /// - bytes: 当前显示片段的固定原文。
    /// - start: 扫描器的下一个原始字节。
    /// - keywords: 当前语言规则确认的关键字。
    /// - scriptKeywords: ASP 选用 JScript 时的脚本关键字原字节。
    /// - budget: 模板与宿主标记共用的工作额度。
    /// 返回：完整样式范围及是否重新开放宿主标记扫描。
    mutating func read(
        in bytes: [UInt8],
        at start: Int,
        keywords: Set<String>,
        scriptKeywords: Set<Data>,
        budget: inout ANSILexingBudget
    ) throws -> (end: Int, style: Style, closed: Bool) {
        let byte = bytes[start]
        let close: [UInt8] = language == "php" ? [63, 62] : [37, 62]
        let vbScript = !isASPDirective && aspPageLanguage == .vbScript
        switch mode {
        case .phpDocument(var literal):
            let span = try literal.read(in: bytes, at: start, budget: &budget)
            // PHP 结束标记在文档字符串内没有作用，确认同名行首定界符后才恢复 PHP 代码。
            mode = span.finished ? .code : .phpDocument(literal)
            return (span.end, span.style, false)
        case .serverComment:
            if Self.matches([45, 45, 37, 62], in: bytes, at: start) {
                return (start + 4, .delimiter, true)
            }
            return (start + 1, .comment, false)
        case .blockComment:
            if Self.matches([42, 47], in: bytes, at: start) {
                mode = .code
                return (start + 2, .comment, false)
            }
            return (start + 1, .comment, false)
        case .quoted(let quote):
            if vbScript, byte == quote, start + 1 < bytes.count, bytes[start + 1] == quote {
                return (start + 2, .string, false)
            }
            if byte == quote {
                mode = .code
            }
            else if byte == 92, !vbScript, !isASPDirective, start + 1 < bytes.count {
                // 反斜杠后的非 ASCII 标量以完整边界继续着色，下一字节仍在同一字符串状态。
                return (start + 2, .string, false)
            }
            return (start + 1, .string, false)
        case .lineComment:
            if Self.matches(close, in: bytes, at: start) {
                return (start + close.count, .delimiter, true)
            }
            if byte == 10 || byte == 13 {
                mode = .code
            }
            return (start + 1, .comment, false)
        case .code:
            break
        }
        if let depth = expressionDepth {
            switch byte {
            case 123:
                expressionDepth = depth + 1
                return (start + 1, .operation, false)
            case 125:
                expressionDepth = depth - 1
                // 集合及映射的内部右括号归属原表达式，最外层结束后才恢复宿主属性或正文。
                return (start + 1, depth == 1 ? .delimiter : .operation, depth == 1)
            default:
                break
            }
        }
        else if Self.matches(close, in: bytes, at: start) {
            return (start + close.count, .delimiter, true)
        }
        if language == "php", Self.matches([60, 60, 60], in: bytes, at: start),
            let (literal, end) = try PHPDocumentString.open(in: bytes, after: start + 3, budget: &budget)
        {
            mode = .phpDocument(literal)
            return (end, literal.style, false)
        }
        if vbScript, byte == 39 {
            mode = .lineComment
            return (start + 1, .comment, false)
        }
        if expressionDepth == nil, !vbScript, !isASPDirective, Self.matches([47, 42], in: bytes, at: start) {
            mode = .blockComment
            return (start + 2, .comment, false)
        }
        if expressionDepth == nil, !vbScript, !isASPDirective, Self.matches([47, 47], in: bytes, at: start) {
            mode = .lineComment
            return (start + 2, .comment, false)
        }
        if language == "php", byte == 35, !Self.matches([35, 91], in: bytes, at: start) {
            mode = .lineComment
            return (start + 1, .comment, false)
        }
        if byte == 34 || byte == 39 || language == "php" && byte == 96 {
            mode = .quoted(byte)
            return (start + 1, .string, false)
        }
        if (48...57).contains(byte) {
            var end = start + 1
            while end < bytes.count, (48...57).contains(bytes[end]) || bytes[end] == 46 || bytes[end] == 95 {
                try budget.consume()
                end += 1
            }
            return (end, .number, false)
        }
        if SyntaxEngine.isWord(byte) || byte == 36 {
            var end = start + 1
            while end < bytes.count, SyntaxEngine.isWord(bytes[end]) || (48...57).contains(bytes[end]) {
                try budget.consume()
                end += 1
            }
            if !isASPDirective, aspPageLanguage == .javaScript {
                return (end, scriptKeywords.contains(Data(bytes[start..<end])) ? .keyword : .plain, false)
            }
            let name = String(decoding: bytes[start..<end], as: UTF8.self)
            let keyword =
                expressionDepth == nil
                ? keywords.contains(name) || language != "jsp" && keywords.contains(name.lowercased())
                : Self.jspExpressionKeywords.contains(name)
            return (end, keyword ? .keyword : .plain, false)
        }
        return (start + 1, MarkupTag.whitespace(byte) ? .plain : .operation, false)
    }

    /// 业务作用：只以完整原字节认定模板分隔符，禁止跨片段猜测结束。
    /// 参数说明:
    /// - marker: 所属模板的实际定界符。
    /// - bytes: 当前已取得的原文。
    /// - offset: 当前候选起点。
    /// 返回：完整记号位于当前片段且相等时为真。
    private static func matches(_ marker: [UInt8], in bytes: [UInt8], at offset: Int) -> Bool {
        marker.count <= bytes.count - offset && bytes[offset..<(offset + marker.count)].elementsEqual(marker)
    }
}

struct PHPDocumentString: Equatable, Sendable {
    let delimiter: [UInt8]
    let style: MarkupTemplateLexing.Style
    private var atLineStart = false
    private var complexVariable = false

    /// 业务作用：独立 PHP 片段借用服务器区的文档字符串边界，字面中的标记及括号不能开启模板或代码块。
    /// 参数说明:
    /// - bytes: 当前物理片段的原字节。
    /// - start: 尚未被常规词法消费的位置。
    /// - deadline: 当前结构分析的共同截止。
    /// - state: 跨物理行保留的实际文档字符串。
    /// 返回：已确认字面范围的排他终点；普通代码为空，超出词法额度时抛错。
    static func fragmentEnd(
        in bytes: [UInt8],
        at start: Int,
        deadline: ContinuousClock.Instant,
        state: inout Self?
    ) throws -> Int? {
        var cursor = start
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 8_388_608)
        if state == nil {
            guard bytes.count - start >= 3, bytes[start..<(start + 3)].elementsEqual([60, 60, 60]),
                let (opener, end) = try open(in: bytes, after: start + 3, budget: &budget)
            else {
                return nil
            }
            state = opener
            cursor = end
        }
        guard var literal = state else {
            return nil
        }
        while cursor < bytes.count {
            try budget.consume()
            let span = try literal.read(in: bytes, at: cursor, budget: &budget)
            cursor = span.end
            if span.finished {
                state = nil
                return cursor
            }
        }
        state = literal
        return cursor
    }

    /// 业务作用：只在 PHP 代码中确认带物理换行的 heredoc 或 nowdoc 引用，引用名比较保留原字节。
    /// 参数说明:
    /// - bytes: 当前位置所属的原文片段。
    /// - start: 三个左尖括号后的原字节偏移。
    /// - budget: 宿主标记和模板共用的扫描额度。
    /// 返回：完整引用名、正文样式及开端结束位置，未闭合或格式不符时为空。
    static func open(
        in bytes: [UInt8],
        after start: Int,
        budget: inout ANSILexingBudget
    ) throws -> (Self, Int)? {
        var end = start
        while end < bytes.count, bytes[end] == 32 || bytes[end] == 9 {
            try budget.consume()
            end += 1
        }
        guard end < bytes.count else {
            return nil
        }
        let quote = bytes[end] == 34 || bytes[end] == 39 ? bytes[end] : nil
        if quote != nil {
            end += 1
        }
        guard end < bytes.count, SyntaxEngine.isWord(bytes[end]) else {
            return nil
        }
        let nameStart = end
        end += 1
        while end < bytes.count, isIdentifierByte(bytes[end]) {
            try budget.consume()
            end += 1
        }
        let name = bytes[nameStart..<end]
        if let quote {
            guard end < bytes.count, bytes[end] == quote else {
                return nil
            }
            end += 1
        }
        guard end < bytes.count, bytes[end] == 13 || bytes[end] == 10 else {
            return nil
        }
        return (Self(delimiter: Array(name), style: quote == 39 ? .phpNowdoc : .phpHeredoc), end)
    }

    /// 业务作用：文档字符串只在物理行首的完整引用名结束，内容中的宿主关闭标记始终属于字面。
    /// 参数说明:
    /// - bytes: 当前连续原文。
    /// - start: 下一个未处理的原字节。
    /// - budget: 当前任务的共同扫描额度。
    /// 返回：完整字节区间的样式，以及是否在该位置恢复 PHP 普通扫描。
    mutating func read(
        in bytes: [UInt8],
        at start: Int,
        budget: inout ANSILexingBudget
    ) throws -> (end: Int, style: MarkupTemplateLexing.Style, finished: Bool) {
        let byte = bytes[start]
        let next = start + 1
        if complexVariable {
            complexVariable = byte != 125
            return (next, .phpComplexVariable, false)
        }
        if byte == 13 || byte == 10 {
            atLineStart = true
            return (next, style, false)
        }
        if atLineStart {
            if byte == 32 || byte == 9 {
                return (next, style, false)
            }
            atLineStart = false
            let end = start + delimiter.count
            if end <= bytes.count, (end == bytes.count || !Self.isIdentifierByte(bytes[end])),
                bytes[start..<end].elementsEqual(delimiter)
            {
                return (end, style, true)
            }
        }
        guard style == .phpHeredoc, next < bytes.count else {
            return (next, style, false)
        }
        let following = bytes[next]
        if byte == 92, following == 36 || following == 123 {
            return (next + 1, style, false)
        }
        if (byte == 123 && following == 36 || byte == 36 && following == 123),
            next + 1 < bytes.count, SyntaxEngine.isWord(bytes[next + 1])
        {
            complexVariable = true
            return (next + 1, .phpComplexVariable, false)
        }
        if byte == 36, SyntaxEngine.isWord(following) {
            var end = next + 1
            while end < bytes.count, Self.isIdentifierByte(bytes[end]) {
                try budget.consume()
                end += 1
            }
            return (end, .phpStringVariable, false)
        }
        return (next, style, false)
    }

    /// 业务作用：完整结束名不能截取更长 PHP 标识符的前缀。
    /// 参数说明:
    /// - byte: 紧随已确认证据的原字节。
    /// 返回：仍可属于同一标识符时为真。
    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        SyntaxEngine.isWord(byte) || (48...57).contains(byte)
    }
}
