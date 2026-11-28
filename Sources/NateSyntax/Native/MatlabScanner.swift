import NateCore

enum MatlabStyle: UInt8, NativeByteStyle {
    case plain = 0
    case comment = 1
    case command = 2
    case number = 3
    case keyword = 4
    case singleString = 5
    case operation = 6
    case identifier = 7
    case doubleString = 8

    /// 业务作用：命令、字符串和注释中的括号保留各自颜色，同时排除在正文结构之外。
    /// 参数说明: 无。
    /// 返回：用于主题和编辑器结构分析的词法类别。
    var kind: SyntaxKind {
        switch self {
        case .comment, .command:
            return .comment
        case .singleString, .doubleString:
            return .string
        case .number:
            return .number
        case .operation:
            return .punctuation
        case .keyword:
            return .keyword
        case .plain, .identifier:
            return .text
        }
    }
}

struct MatlabState: Equatable, Sendable {
    var style = MatlabStyle.plain
    var transpose = false
    var indexDepth = 0
    var commentDepth = 0
    var scopeDepth = 0
    var expectsArguments = false
    var inArguments = false
    var inClass = false
}

struct MatlabScanner: NativeRowLexer {
    static let identifier = "matlab"
    static let initial = MatlabState()
    private static let operators = Set("%^&*()-+=|{}[]:;<>,/?!.~".utf8)
    private static let openers: Set<String> = [
        "if", "for", "switch", "while", "try", "do", "parfor", "classdef", "spmd", "arguments",
        "methods", "properties", "events", "function",
    ]
    private static let classSections: Set<String> = ["properties", "methods", "events"]
    private let bytes: [UInt8]
    private let bodyEnd: Int
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var styles: [MatlabStyle]
    private var state: MatlabState
    private var cursor = 0
    private var wordStart = 0
    private var hasNonspace = false
    private var declaringFunction = false

    /// 业务作用：固定 MATLAB 大小写敏感词表与九种原生呈现类别。
    /// 参数说明:
    /// - language: 当前窗口绑定的语言及样式资源。
    /// - deadline: 规则验证和正文分析的共同截止。
    /// 返回：完整有效的 MATLAB 规则；缺少资源或超过额度时为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1"],
            styleIDs: 0...8,
            deadline: deadline
        )
    }

    /// 业务作用：根据实际物理行分类 MATLAB 原文，传播索引、注释和函数参数块的语境。
    /// 参数说明:
    /// - bytes: 当前完整物理行及其真实结束符。
    /// - bodyEnd: 实际换行之前的原字节边界。
    /// - initial: 同一正文上一物理行的已确认语境。
    /// - rules: 当前 MATLAB 的完整词表与样式。
    /// - budget: 原字节、范围与词表识别共用的工作额度。
    /// 返回：与原字节连续对应的类别和可继续传播的状态，边界或额度无效时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: MatlabState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [MatlabStyle], ending: MatlabState) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        var scanner = Self(
            bytes: bytes,
            bodyEnd: bodyEnd,
            rules: rules,
            budget: budget,
            styles: Array(repeating: .plain, count: bytes.count),
            state: initial
        )
        while scanner.cursor < bytes.count {
            try scanner.step()
        }
        if scanner.state.style == .keyword {
            try scanner.finishWord()
        }
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：按顺序复验函数与类的上下文，再结束旧词元并识别同位置的新词元。
    /// 参数说明: 无。
    /// 返回：推进完整原字节字符；额度不足时中止该行。
    private mutating func step() throws {
        let byte = at(cursor)
        let previous = at(cursor - 1)
        let following = at(cursor + 1)
        let first = !hasNonspace
        if previous == 59 {
            declaringFunction = false
        }
        if state.expectsArguments, !declaringFunction, !state.inArguments,
            state.style != .keyword, state.style != .comment, state.style != .plain,
            !(state.style == .operation && previous == 59)
        {
            // 函数参数块前只允许注释和空白，真实正文开始后撤销等待资格。
            state.expectsArguments = false
        }
        if state.scopeDepth == 0 {
            state.inClass = false
        }
        if !MatlabCharacters.isSpace(byte) {
            hasNonspace = true
        }
        switch state.style {
        case .operation where previous == 46:
            if byte == 42 || byte == 47 || byte == 92 || byte == 94 || byte == 39 {
                try take(.operation)
                state.style = .plain
                state.transpose = byte == 39
            }
            else if byte == 46, following == 46 {
                styles[cursor - 1] = .comment
                state.style = .comment
                state.transpose = false
            }
            else {
                state.style = .plain
            }
        case .operation:
            state.style = .plain
        case .keyword where !MatlabCharacters.isName(byte):
            try finishWord()
        case .number where !MatlabCharacters.isNumberTail(byte, previous: previous):
            state.style = .plain
            state.transpose = true
        case .singleString where byte == 39:
            try take(.singleString)
            if following == 39 {
                try take(.singleString)
                return
            }
            state.style = .plain
        case .doubleString where byte == 34:
            try take(.doubleString)
            state.style = .plain
        case .singleString where cursor == bodyEnd, .doubleString where cursor == bodyEnd:
            state.style = .plain
        case .command where bodyEnd < bytes.count && cursor == bytes.count - 1:
            state.style = .plain
            state.transpose = false
        case .comment:
            try advanceComment(first: first, byte: byte, following: following)
        default:
            break
        }
        guard cursor < bytes.count else {
            return
        }
        if state.style == .plain {
            try beginToken(first: first && cursor < bodyEnd)
        }
        try take(state.style)
    }

    /// 业务作用：只在真实行首和完整空白尾部上升降块注释深度，普通行注释在物理结束符前释放正文。
    /// 参数说明:
    /// - first: 当前字节前是否尚无本行的非空白字符。
    /// - byte: 当前原字节。
    /// - following: 当前字节之后的原字节。
    /// 返回：消费已确认的块标记或保留当前注释语境，超过额度时抛错。
    private mutating func advanceComment(first: Bool, byte: UInt8, following: UInt8) throws {
        if first, byte == 37, following == 123 || following == 125,
            try Self.hasWhitespaceTail(bytes, after: cursor + 2, budget: &budget)
        {
            if following == 123 {
                state.commentDepth += 1
            }
            else {
                state.commentDepth = max(0, state.commentDepth - 1)
            }
            try take(.comment)
            if following == 125, state.commentDepth == 0 {
                try take(.comment)
                state.style = .plain
            }
            state.transpose = false
        }
        else if state.commentDepth == 0, byte == 13 || byte == 10 {
            state.style = .plain
            state.transpose = false
        }
    }

    /// 业务作用：在真实普通正文中区分转置、字符串、运行命令的字面样式和代码索引深度。
    /// 参数说明:
    /// - first: 当前起点是否具备块注释要求的物理行首资格。
    /// 返回：建立当前词元及后续语境，遇到无法完成的行尾验证时抛错。
    private mutating func beginToken(first: Bool) throws {
        let byte = at(cursor)
        let following = at(cursor + 1)
        if byte == 37 {
            if first, following == 123, try Self.hasWhitespaceTail(bytes, after: cursor + 2, budget: &budget)
            {
                state.commentDepth += 1
            }
            state.style = .comment
        }
        else if byte == 33, following != 61 {
            state.style = .command
        }
        else if byte == 39 {
            state.style = state.transpose ? .operation : .singleString
        }
        else if byte == 34 {
            state.style = .doubleString
        }
        else if MatlabCharacters.isDigit(byte) || (byte == 46 && MatlabCharacters.isDigit(following)) {
            state.style = .number
        }
        else if MatlabCharacters.isLetter(byte) {
            wordStart = cursor
            state.style = .keyword
        }
        else if byte == 64 || byte == 92
            || Self.operators.contains(MatlabCharacters.operatorColorByte(bytes, at: cursor))
        {
            switch byte {
            case 40, 91, 123:
                state.indexDepth += 1
                state.transpose = false
            case 41, 93, 125:
                state.indexDepth = max(0, state.indexDepth - 1)
                state.transpose = true
            default:
                state.transpose = false
            }
            state.style = .operation
        }
        else {
            state.transpose = false
        }
    }

    /// 业务作用：以完整 ASCII 名称和当前语境判断真实关键字、索引端点及参数与类成员标题。
    /// 参数说明: 无。
    /// 返回：提交整个名称的原生颜色及结构语境；词表或原字节额度失效时抛错。
    private mutating func finishWord() throws {
        let word = bytes[wordStart..<min(cursor, wordStart + 99)]
        let spelling = String(decoding: word, as: UTF8.self)
        let wasExpecting = state.expectsArguments
        let declarationScope = declaringFunction || state.inArguments
        var style = MatlabStyle.keyword
        state.transpose = false
        if try rules.contains(word, in: 0, budget: &budget) {
            state.expectsArguments = declarationScope && wasExpecting
            switch spelling {
            case "end" where state.indexDepth > 0:
                style = .number
            case "end":
                state.inArguments = false
            case "function":
                declaringFunction = true
                state.expectsArguments = true
            case "classdef":
                state.inClass = true
            default:
                break
            }
        }
        else if wasExpecting, !declarationScope, spelling == "arguments" {
            state.inArguments = true
        }
        else {
            state.expectsArguments = declarationScope && wasExpecting
            if !state.inClass || state.scopeDepth > 2 || !Self.classSections.contains(spelling) {
                style = .identifier
                state.transpose = true
            }
        }
        if style == .keyword {
            state.scopeDepth += Self.foldChange(spelling)
        }
        else {
            for offset in wordStart..<cursor {
                try budget.consume()
                styles[offset] = style
            }
        }
        state.style = .plain
    }

    /// 业务作用：判定已确认关键字在 MATLAB 中打开还是结束一个结构层级。
    /// 参数说明:
    /// - spelling: 调用位置按原生规则取得的关键字拼写。
    /// 返回：打开结构为一，结束结构为负一，其余为零。
    static func foldChange(_ spelling: String) -> Int {
        if openers.contains(spelling) {
            return 1
        }
        return spelling.hasPrefix("end") || spelling == "until" ? -1 : 0
    }

    /// 业务作用：使用原生物理行末端界限验证块注释标记后的空白。
    /// 参数说明:
    /// - bytes: 含真实物理结束符的行。
    /// - start: 完整标记之后的原字节位置。
    /// - budget: 行末空白扫描及其它词法处理共用的额度。
    /// 返回：标记持续到物理末端前为空白时为真，超量时抛错。
    static func hasWhitespaceTail(_ bytes: [UInt8], after start: Int, budget: inout ANSILexingBudget) throws
        -> Bool
    {
        for offset in start..<max(start, bytes.count - 1) {
            try budget.consume()
            if !MatlabCharacters.isSpace(bytes[offset]) {
                return false
            }
        }
        return true
    }

    /// 业务作用：按完整 UTF-8 字符赋予原始类别，后续视口边界不能切开已确认字形。
    /// 参数说明:
    /// - style: 当前字符实际获得的原生词法类别。
    /// 返回：推进一个完整字符，额度用尽时抛错。
    private mutating func take(_ style: MatlabStyle) throws {
        let byte = at(cursor)
        let width = MatlabCharacters.scalarWidth(leading: byte)
        let end = min(bytes.count, cursor + width)
        while cursor < end {
            try budget.consume()
            styles[cursor] = style
            cursor += 1
        }
    }

    /// 业务作用：为同一物理行的相邻字节提供原始比较值，避免访问虚构正文。
    /// 参数说明:
    /// - offset: 该行中的候选原字节位置。
    /// 返回：位置有效时提供相应字节，否则为零。
    private func at(_ offset: Int) -> UInt8 {
        bytes.indices.contains(offset) ? bytes[offset] : 0
    }
}
