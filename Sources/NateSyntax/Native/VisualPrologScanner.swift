import NateCore

enum VisualPrologStyle: UInt8, CaseIterable, NativeByteStyle {
    case plain = 0
    case major = 1
    case minor = 2
    case directive = 3
    case blockComment = 4
    case lineComment = 5
    case documentation = 6
    case unknownDocumentation = 7
    case identifier = 8
    case variable = 9
    case anonymous = 10
    case number = 11
    case operation = 12
    case quote = 16
    case escape = 17
    case invalidEscape = 18
    case string = 20
    case verbatimEnding = 22
    case embedded = 23
    case placeholder = 24

    /// 业务作用：在保留独立色号的同时区分主代码、文档词及受保护的嵌入正文。
    /// 参数说明: 无。
    /// 返回：供样式、折叠及结构分析共同使用的类别。
    var kind: SyntaxKind {
        switch self {
        case .major, .minor, .directive:
            return .keyword
        case .blockComment, .lineComment, .documentation, .unknownDocumentation:
            return .comment
        case .number:
            return .number
        case .operation:
            return .punctuation
        case .quote, .escape, .invalidEscape, .string, .verbatimEnding, .embedded, .placeholder:
            return .string
        default:
            return .text
        }
    }
}

struct VisualPrologLexicalState: Equatable, Sendable {
    enum Scope: UInt32 {
        case plain
        case comment
        case embedded
        case placeholder
    }

    var style = VisualPrologStyle.plain
    var quote: UInt32 = 0
    var verbatim = false
    private var scopes: UInt32 = 0

    /// 业务作用：在同一原文内记住嵌入、占位和注释交叠时实际能关闭的最内层。
    /// 参数说明: 无。
    /// 返回：当前栈顶的原生作用域。
    var currentScope: Scope {
        Scope(rawValue: scopes & 3) ?? .plain
    }

    /// 业务作用：嵌入正文内的注释保留嵌入样式，离开占位或嵌入后恢复正确的宿主。
    /// 参数说明: 无。
    /// 返回：已经确认的栈帧对下一原字节要求的颜色类别。
    var surroundingStyle: VisualPrologStyle {
        var visible = Scope.plain
        for shift in stride(from: 28, through: 0, by: -2) {
            let scope = Scope(rawValue: (scopes >> shift) & 3) ?? .plain
            if scope != .plain && (scope != .comment || visible != .embedded) {
                visible = scope
            }
        }
        switch visible {
        case .plain, .placeholder:
            return .plain
        case .comment:
            return .blockComment
        case .embedded:
            return .embedded
        }
    }

    /// 业务作用：只有实际嵌套开端能添加宿主帧，并在原生表示容量内完成状态变更。
    /// 参数说明:
    /// - scope: 原文字节确证的进入类别。
    /// 返回：保留原生十五层上限，达到上限后继续留在已经取得的作用域。
    mutating func enter(_ scope: Scope) {
        if scopes < 1 << 28 {
            scopes = (scopes << 2) | scope.rawValue
        }
    }

    /// 业务作用：失配的关闭标记不能解除外层注释、嵌入或占位保护。
    /// 参数说明:
    /// - scope: 当前关闭符实际允许终止的作用域。
    /// 返回：只有栈顶对应时结束该范围，随后仍依据剩余宿主判断。
    mutating func leave(_ scope: Scope) {
        if currentScope == scope {
            scopes >>= 2
        }
    }
}

struct VisualPrologScanner: NativeRowLexer {
    static let identifier = "visualprolog"
    static let initial = VisualPrologLexicalState()
    private static let channels = ["instre1", "instre2", "type1", "type2"]
    private static let operators = Set("%^&*()-+=|{}[]:;<>,/?!~.".utf8)
    private static let numbers = Set("0123456789abcdefABCDEFxoXO_".utf8)
    private static let simpleEscapes = Set("\"'\\nlrt".utf8)

    private let bytes: [UInt8]
    private let bodyEnd: Int
    private let rules: NativeOrderedWordRules
    private var state: VisualPrologLexicalState
    private var budget: ANSILexingBudget
    private var styles: [VisualPrologStyle]
    private var cursor = 0

    /// 业务作用：固定当前物理行的全部原始字符、边界、有效词表及前方来源状态。
    /// 参数说明:
    /// - bytes: 已按真实物理行切分并保留实际结束符的原文。
    /// - bodyEnd: 同一片段中第一个真实结束符的位置，没有结束符时等于字节数。
    /// - rules: 当前完整且相互独立的四组词表和样式。
    /// - state: 上一物理行确认的宿主作用域和字面状态。
    /// - budget: 从扫描到样式投影共享的工作额度。
    /// 返回：只解释同一来源的完整当前物理行。
    private init(
        bytes: [UInt8],
        bodyEnd: Int,
        rules: NativeOrderedWordRules,
        state: VisualPrologLexicalState,
        budget: ANSILexingBudget
    ) {
        self.bytes = bytes
        self.bodyEnd = bodyEnd
        self.rules = rules
        self.state = state
        self.budget = budget
        styles = Array(repeating: .plain, count: bytes.count)
    }

    /// 业务作用：把 Visual Prolog 主词、次词、指令和文档词的原字节词表绑定到当前解释。
    /// 参数说明:
    /// - language: 当前显示或结构分析使用的语言定义。
    /// - deadline: 词表准备、扫描及发布共用的截止。
    /// 返回：四组有序规则及可达样式完整时才创建有效词法输入。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: channels,
            styleIDs: VisualPrologStyle.allCases.map { Int($0.rawValue) },
            comparisonBytes: 999,
            deadline: deadline
        )
    }

    /// 业务作用：扫描完整物理行的所有原字节，为下一行保留实际的注释、嵌入及跨行原样字面。
    /// 参数说明:
    /// - bytes: 当前原文的实际物理行，含存在的结束符。
    /// - bodyEnd: 原 CR、LF 或 CRLF 前的物理正文终点。
    /// - initial: 同一来源前一行完成后的确证状态。
    /// - rules: 当前已固定的四组词表及原生样式。
    /// - budget: 原文、词法与显示的统一工作额度。
    /// 返回：整个原字节区间的样式及后继状态。行容量或共同截止失效时整体抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: VisualPrologLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [VisualPrologStyle], ending: VisualPrologLexicalState) {
        guard bytes.count <= 1_048_576, (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, bodyEnd: bodyEnd, rules: rules, state: initial, budget: budget)
        while scanner.cursor < bytes.count {
            try scanner.budget.consume()
            try scanner.step()
        }
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：只有当前词法上下文允许时才进入主代码或各自的受保护语义。
    /// 参数说明: 无。
    /// 返回：推进至少一个原字节，准确保存受保护区和宿主关系。
    private mutating func step() throws {
        let current = scalar(at: cursor)
        if state.style == .string {
            try readString(current.value, width: current.width)
        }
        else if state.style == .blockComment || state.style == .lineComment {
            try readComment(current.value, width: current.width)
        }
        else if state.style == .embedded {
            try readEmbedded(current.value, width: current.width)
        }
        else {
            try readToken(current.value, width: current.width)
        }
    }

    /// 业务作用：根据完整原标量识别主代码词、引用开端、数字及真实结构标点。
    /// 参数说明:
    /// - value: 当前标量的代码点。
    /// - width: 该标量在原文中的字节数。
    /// 返回：消费整个实际词元或明确开端，后续结构只借用相应确认样式。
    private mutating func readToken(_ value: UInt32, width: Int) throws {
        let next = scalar(at: cursor + width)
        let classification = VisualPrologCharacterClass.classify(value)
        if value == 64, let quote = Self.verbatimQuote(for: next.value) {
            state.quote = quote
            state.verbatim = true
            state.style = .string
            emit(.quote, through: cursor + width + next.width)
        }
        else if Self.decimal(value) || value == 46 && Self.decimal(next.value) {
            var end = cursor + width
            while end < bodyEnd, Self.numbers.contains(bytes[end]) {
                try budget.consume()
                end += 1
            }
            emit(.number, through: end)
        }
        else if classification == .lowercase || classification == .uppercase || value == 95 {
            try readName(classification, width: width)
        }
        else if matches(47, 42) {
            state.enter(.comment)
            state.style = .blockComment
            emit(.blockComment, through: cursor + 2)
        }
        else if value == 37 {
            state.style = .lineComment
            emit(.lineComment, through: cursor + width)
        }
        else if matches(91, 124) {
            state.enter(.embedded)
            state.style = .embedded
            emit(.embedded, through: cursor + 2)
        }
        else if matches(123, 124) {
            state.enter(.placeholder)
            state.style = state.currentScope == .embedded ? .embedded : .plain
            emit(.placeholder, through: cursor + 2)
        }
        else if matches(124, 125) {
            var end = cursor + 2
            if byte(at: end) == 58 {
                end += 1
                end = try nameEnd(after: end)
            }
            state.leave(.placeholder)
            state.style = state.surroundingStyle
            emit(.placeholder, through: end)
        }
        else if value == 39 || value == 34 {
            state.quote = value
            state.verbatim = false
            state.style = .string
            emit(.quote, through: cursor + width)
        }
        else if value == 35 {
            var end = cursor + width
            while end < bodyEnd {
                let item = scalar(at: end)
                if VisualPrologCharacterClass.classify(item.value) != .lowercase {
                    break
                }
                try budget.consume()
                end += item.width
            }
            let spelling = bytes[(cursor + width)..<min(end, cursor + 999)]
            let style: VisualPrologStyle =
                try rules.contains(spelling, in: 2, budget: &budget) ? .directive : .identifier
            emit(style, through: end)
        }
        else {
            let ASCII = UInt8(truncatingIfNeeded: value)
            emit(value == 92 || Self.operators.contains(ASCII) ? .operation : .plain, through: cursor + width)
        }
    }

    /// 业务作用：主词与次词按实际优先级着色，结束关键字使用同一物理行的相邻真实名称。
    /// 参数说明:
    /// - classification: 当前名称的首标量类别。
    /// - width: 首标量实际占用的原字节数。
    /// 返回：完整名称按其真实字节范围发布，有限前看不截断显示内容。
    private mutating func readName(_ classification: VisualPrologCharacterClass, width: Int) throws {
        let end = try nameEnd(after: cursor + width)
        let style: VisualPrologStyle
        if classification == .uppercase {
            style = .variable
        }
        else if classification != .lowercase {
            style = .anonymous
        }
        else {
            var spelling = bytes[cursor..<end].prefix(999)
            if spelling.elementsEqual([101, 110, 100]) {
                var after = end
                while after < bodyEnd, bytes[after] == 32 {
                    try budget.consume()
                    after += 1
                }
                var wordEnd = after
                while wordEnd < bodyEnd, wordEnd - after < 100, (97...122).contains(bytes[wordEnd]) {
                    try budget.consume()
                    wordEnd += 1
                }
                spelling = bytes[after..<wordEnd]
            }
            if try rules.contains(spelling, in: 0, budget: &budget) {
                style = .major
            }
            else if try rules.contains(spelling, in: 1, budget: &budget) {
                style = .minor
            }
            else {
                style = .identifier
            }
        }
        emit(style, through: end)
    }

    /// 业务作用：按固定 Unicode 分类推进真实标识符和占位名称后缀。
    /// 参数说明:
    /// - start: 当前名称首字节之后或待检查占位后缀的原字节位置。
    /// 返回：不会拆开 UTF-8 标量的名称边界，共同额度耗尽时抛错。
    private mutating func nameEnd(after start: Int) throws -> Int {
        var end = start
        while end < bodyEnd {
            let item = scalar(at: end)
            let role = VisualPrologCharacterClass.classify(item.value)
            if role == .other || role == .delimiter && item.value != 95 {
                break
            }
            try budget.consume()
            end += item.width
        }
        return end
    }

    /// 业务作用：注释中的文档标记拥有独立色号，但不能把实际注释正文交给主代码。
    /// 参数说明:
    /// - value: 注释中的当前原标量。
    /// - width: 当前标量的原字节数。
    /// 返回：推进原始注释、文档词或实际开闭端，保持当前宿主。
    private mutating func readComment(_ value: UInt32, width: Int) throws {
        let style = state.style
        if style == .lineComment, cursor == bodyEnd {
            state.style = state.currentScope == .comment ? .blockComment : .plain
            emit(state.style, through: cursor + width)
        }
        else if style == .blockComment, matches(42, 47) {
            state.leave(.comment)
            state.style = state.surroundingStyle
            emit(style, through: cursor + 2)
        }
        else if style == .blockComment, matches(47, 42) {
            state.enter(.comment)
            emit(style, through: cursor + 2)
        }
        else if value == 64 {
            let start = cursor + width
            var end = start
            while end < bodyEnd, (65...90).contains(bytes[end]) || (97...122).contains(bytes[end]) {
                try budget.consume()
                end += 1
            }
            let spelling = bytes[start..<min(end, start + 998)]
            let valid = try rules.contains(spelling, in: 3, budget: &budget)
            emit(valid ? .documentation : .unknownDocumentation, through: end)
            if style == .blockComment, matches(42, 47) {
                state.leave(.comment)
                state.style = state.surroundingStyle
                emit(style, through: cursor + 2)
            }
            else if cursor < bodyEnd {
                emit(style, through: cursor + scalar(at: cursor).width)
            }
        }
        else {
            emit(style, through: cursor + width)
        }
    }

    /// 业务作用：嵌入文本可以嵌套自身；占位正文通过不同的已确认标记短暂进入宿主规则。
    /// 参数说明:
    /// - value: 当前嵌入文本的完整原标量。
    /// - width: 当前标量对应的字节数。
    /// 返回：按宿主栈保留嵌入、嵌入注释和占位的独立原字节范围。
    private mutating func readEmbedded(_ value: UInt32, width: Int) throws {
        if matches(124, 93) {
            state.leave(.embedded)
            state.style = state.surroundingStyle
            emit(.embedded, through: cursor + 2)
        }
        else if matches(91, 124) {
            state.enter(.embedded)
            emit(.embedded, through: cursor + 2)
        }
        else if matches(123, 124), state.currentScope != .comment {
            state.style = .plain
            try readToken(value, width: width)
        }
        else if matches(47, 42) {
            state.enter(.comment)
            emit(.embedded, through: cursor + 2)
        }
        else if matches(42, 47) {
            state.leave(.comment)
            state.style = state.surroundingStyle
            emit(.embedded, through: cursor + 2)
        }
        else {
            emit(.embedded, through: cursor + width)
        }
    }

    /// 业务作用：区分原样多行字面、真正闭合和普通转义，错误范围不泄漏到后续源代码。
    /// 参数说明:
    /// - value: 当前引号内部的原标量。
    /// - width: 当前标量的原字节数。
    /// 返回：把当前源字节发布为字符串、结束符或有效与无效转义，保留合法的跨行状态。
    private mutating func readString(_ value: UInt32, width: Int) throws {
        if cursor >= bodyEnd {
            if state.verbatim {
                emit(.verbatimEnding, through: bytes.count)
            }
            else {
                state.quote = 0
                state.style = .plain
                emit(.invalidEscape, through: bytes.count)
            }
        }
        // 原生闭合比较采用原分隔符的低字节，双写转义仍依据实际完整后继标量。
        else if value == UInt32(UInt8(truncatingIfNeeded: state.quote)) {
            let next = scalar(at: cursor + width)
            if state.verbatim, next.value == state.quote {
                emit(.escape, through: cursor + width + next.width)
            }
            else {
                state.quote = 0
                state.style = .plain
                emit(.quote, through: cursor + width)
            }
        }
        else if !state.verbatim, value == 92 {
            try readEscape()
        }
        else {
            emit(.string, through: cursor + width)
        }
    }

    /// 业务作用：普通字符串只有已定义的转义或完整四字符十六进制转义才取得有效颜色。
    /// 参数说明: 无。
    /// 返回：有限的已消费原字节保持对应颜色，转义的真实换行闭合普通字面。
    private mutating func readEscape() throws {
        let start = cursor + 1
        let next = scalar(at: start)
        if start == bodyEnd, start < bytes.count {
            state.style = .plain
            state.quote = 0
            emit(.invalidEscape, through: start + next.width)
            return
        }
        var end = min(bytes.count, start + next.width)
        var valid = next.value < 128 && Self.simpleEscapes.contains(UInt8(next.value))
        if next.value == 117 {
            var digits = 0
            while digits < 4, end < bodyEnd {
                let byte = bytes[end]
                guard Self.decimal(UInt32(byte)) || (65...70).contains(byte) || (97...102).contains(byte)
                else {
                    break
                }
                try budget.consume()
                digits += 1
                end += 1
            }
            valid = digits == 4
        }
        emit(valid ? .escape : .invalidEscape, through: end)
    }

    /// 业务作用：只接受真正可用作原样字面的 Unicode 分隔符，并为成对符号选择真实闭合端。
    /// 参数说明:
    /// - value: 紧邻原样字面标记的真实 Unicode 标量。
    /// 返回：合法闭合标量，普通词和保留标点不能开启原样字面。
    private static func verbatimQuote(for value: UInt32) -> UInt32? {
        guard value <= 0x7FFF else {
            return nil
        }
        switch value {
        case 40:
            return 41
        case 41:
            return 40
        case 60:
            return 62
        case 62:
            return 60
        case 91, 123:
            return value + 2
        case 93, 125:
            return value - 2
        case 44, 46, 59, 95:
            return nil
        default:
            return VisualPrologCharacterClass.classify(value) == .delimiter ? value : nil
        }
    }

    /// 业务作用：数字入口只使用原生词元允许的 ASCII 十进制前缀。
    /// 参数说明:
    /// - value: 当前实际标量。
    /// 返回：ASCII 十进制数字时为真。
    private static func decimal(_ value: UInt32) -> Bool {
        (48...57).contains(value)
    }

    /// 业务作用：双字节结构标记只在原文中完整相邻时取得匹配。
    /// 参数说明:
    /// - first: 当前应确认的 ASCII 首字节。
    /// - second: 当前应确认的 ASCII 后继字节。
    /// 返回：实际连续原字节匹配时为真。
    private func matches(_ first: UInt8, _ second: UInt8) -> Bool {
        byte(at: cursor) == first && byte(at: cursor + 1) == second
    }

    /// 业务作用：记录已完整分类的真实原字节并推进词法读头。
    /// 参数说明:
    /// - style: 对此完整原字节区间确认的原生色号。
    /// - end: 此区间的字节右边界。
    /// 返回：每个真实字节只在已确定类别后发布，虚拟末点不进入原文。
    private mutating func emit(_ style: VisualPrologStyle, through end: Int) {
        for position in cursor..<end {
            styles[position] = style
        }
        cursor = end
    }

    /// 业务作用：访问已固定当前行的原字节，虚拟端点只用于终止判定。
    /// 参数说明:
    /// - position: 当前物理行内的候选字节位置。
    /// 返回：真实原字节或行末哨兵。
    private func byte(at position: Int) -> UInt8 {
        bytes.indices.contains(position) ? bytes[position] : 0
    }

    /// 业务作用：依据实际 UTF-8 边界识别名称、Unicode 引号以及需要单独保护的原字节。
    /// 参数说明:
    /// - position: 已由扫描器确认的原标量起点。
    /// 返回：完整代码点及字节宽度；物理范围外使用单宽的终止哨兵。
    private func scalar(at position: Int) -> (value: UInt32, width: Int) {
        let lead = byte(at: position)
        if lead < 128 {
            return (UInt32(lead), 1)
        }
        let width = lead >= 240 ? 4 : lead >= 224 ? 3 : 2
        var value = UInt32(lead & (0x7F >> width))
        for offset in 1..<width {
            value = (value << 6) | UInt32(byte(at: position + offset) & 63)
        }
        return (value, width)
    }
}
