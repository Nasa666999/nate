import NateCore

enum GDScriptStyle: UInt8, CaseIterable, NativeByteStyle {
    case plain = 0
    case lineComment = 1
    case number = 2
    case string = 3
    case singleQuoted = 4
    case keyword = 5
    case tripleSingle = 6
    case tripleDouble = 7
    case className = 8
    case functionName = 9
    case operation = 10
    case identifier = 11
    case documentation = 12
    case unfinishedLiteral = 13
    case highlightedName = 14
    case annotation = 15
    case nodePath = 16
    case userOne = 128
    case userTwo = 129
    case userThree = 130
    case userFour = 131
    case userFive = 132
    case userSix = 133
    case userSeven = 134
    case userEight = 135

    /// 业务作用：在保留全部原生色号的同时，为编辑器提供正确的代码、注释和字面身份。
    /// 参数说明: 无。
    /// 返回：显示和结构分析共用的分类。
    var kind: SyntaxKind {
        switch self {
        case .lineComment, .documentation:
            return .comment
        case .string, .singleQuoted, .tripleSingle, .tripleDouble, .unfinishedLiteral, .nodePath:
            return .string
        case .number:
            return .number
        case .keyword, .highlightedName, .annotation, .userOne, .userTwo, .userThree, .userFour,
            .userFive, .userSix, .userSeven, .userEight:
            return .keyword
        case .operation:
            return .punctuation
        default:
            return .text
        }
    }

    /// 业务作用：采用原生字面对称闭合符，区分普通双引号和三引号。
    /// 参数说明: 无。
    /// 返回：受保护字面的原始结束标量，其它类别为空。
    var quote: UInt32? {
        switch self {
        case .string, .tripleDouble:
            return 34
        case .singleQuoted, .tripleSingle:
            return 39
        default:
            return nil
        }
    }

    /// 业务作用：区分能跨越真实物理行的三引号和需要终止判定的普通字面。
    /// 参数说明: 无。
    /// 返回：原生两种三引号类别为真。
    var isTriple: Bool {
        self == .tripleSingle || self == .tripleDouble
    }
}

struct GDScriptLexicalState: Equatable, Sendable {
    enum Declaration: Equatable, Sendable {
        case ordinary
        case className
        case functionName
    }

    var style = GDScriptStyle.plain
    var declaration = Declaration.ordinary
    var permitsUniquePath = false
    var pathQuote: UInt32?
    var warningCursor: GDScriptWarningState?
}

struct GDScriptScanner: NativeRowLexer {
    static let identifier = "gdscript"
    static let initial = GDScriptLexicalState()
    private static let operators = Set("%^&*()-+=|{}[]:;<>,/?!.~".utf8)
    private static let channels = ["instre1", "instre2"] + (1...8).map { "substyle\($0)" }
    private static let substyles: [GDScriptStyle] = [
        .userOne, .userTwo, .userThree, .userFour, .userFive, .userSix, .userSeven, .userEight,
    ]

    let bytes: [UInt8]
    var lineStart = 0
    var lineEnd: Int
    var firstNonWhite: Int?
    let rules: NativeOrderedWordRules
    var budget: ANSILexingBudget
    var state: GDScriptLexicalState
    var styles: [GDScriptStyle]
    var cursor = 0
    private var segment = 0
    private var hasExplicitRadix = false
    private var warnings: GDScriptIndentationWarnings?

    /// 业务作用：在当前完整物理行上固定原文、立即可见的前导空白和同源词法。
    /// 参数说明:
    /// - bytes: 含实际物理结束符的完整行送入。
    /// - initial: 同一份正文上一物理行留下的原生词法。
    /// - rules: 当前实际语言的完整原生词表。
    /// - warnings: 仅用于需要发布同源缩进警示的高亮请求。
    /// - budget: 读取、匹配和投影共用的额度。
    /// 返回：能对实际行末和保留注解位置分别取证的扫描器。
    private init(
        bytes: [UInt8],
        initial: GDScriptLexicalState,
        rules: NativeOrderedWordRules,
        warnings: GDScriptIndentationWarnings?,
        budget: ANSILexingBudget
    ) {
        self.bytes = bytes
        (lineEnd, firstNonWhite) = Self.physicalBounds(in: bytes, startingAt: 0)
        self.rules = rules
        self.budget = budget
        self.warnings = warnings
        state = initial
        styles = Array(repeating: .plain, count: bytes.count)
    }

    /// 业务作用：同时绑定两组原生名称和八个独立用户组，不使用其它语言继承来的同名字段。
    /// 参数说明:
    /// - language: 当前选择的 GDScript 规则。
    /// - deadline: 候选准备和正文分析的共同截止。
    /// 返回：完整词表与全样式字节标识，缺失或者无效时为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: channels,
            styleIDs: GDScriptStyle.allCases.map { Int($0.rawValue) },
            deadline: deadline
        )
    }

    /// 业务作用：按实际物理行保留长字面、节点路径、声明名称和前导注解的完整原生样式。
    /// 参数说明:
    /// - bytes: 当前完整物理行原字节。
    /// - bodyEnd: 实际行尾前的真实边界。
    /// - initial: 上一行已经确认的词法类别。
    /// - rules: 同一语言资源和当前选择的词表。
    /// - budget: 全行词法及输出使用的共同额度。
    /// 返回：完整原字节类别和后继行状态；容量或取消失效时整体抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: GDScriptLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [GDScriptStyle], ending: GDScriptLexicalState) {
        let result = try scan(
            bytes,
            bodyEnd: bodyEnd,
            initial: initial,
            rules: rules,
            atEOF: bodyEnd == bytes.count,
            budget: &budget
        )
        return (result.styles, result.ending)
    }

    /// 业务作用：普通引号跨真实反斜杠续行时需要完整后继取证，未闭合末态会决定先前全部续行样式。
    /// 参数说明:
    /// - tree: 本次分析的固定原文。
    /// - start: 已核对的实际物理行起点。
    /// - initial: 同一份源文本先前已发布的原生状态。
    /// - rules: 当前实际绑定的 GDScript 词表。
    /// - budget: 读取、扫描和交回范围共用的额度。
    /// 返回：完整连续行组及各字节样式，超出额度时拒绝半段字面。
    static func preparedRow(
        in tree: PieceTree,
        at start: Int,
        initial: GDScriptLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [GDScriptStyle], ending: GDScriptLexicalState) {
        let range = try NativeBackslashLines.range(in: tree, at: start, budget: &budget)
        let last = tree.lineNumber(at: range.upper - 1)
        let body = tree.lineRange(last, includeEnding: false)
        let bytes = tree.bytes(in: range)
        let result = try scan(
            bytes,
            bodyEnd: body.upper - range.lower,
            initial: initial,
            rules: rules,
            atEOF: range.upper == tree.byteCount,
            budget: &budget
        )
        return (range, bytes, result.styles, result.ending)
    }

    /// 业务作用：在原生着色的同一读头上保留实际缩进警示，跨行证据完整后才交给显示。
    /// 参数说明:
    /// - tree: 高亮请求固定的原文。
    /// - start: 当前完整行组在原文中的起点。
    /// - initial: 之前相邻范围的词法及警示读头状态。
    /// - rules: 当前固定的 GDScript 词表和样式。
    /// - budget: 原文、词法和警示范围共用的工作额度。
    /// 返回：包含样式及独立警示的完整原字节区间；缺失后继或累计范围超过 1 MiB 时拒绝整份。
    static func preparedHighlight(
        in tree: PieceTree,
        at start: Int,
        initial: GDScriptLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> NativeHighlightedRow<Self> {
        var end = start
        var bytes: [UInt8] = []
        var styles: [GDScriptStyle] = []
        var warnings: [ByteRange] = []
        var state = initial
        repeat {
            let group = try NativeBackslashLines.range(in: tree, at: end, budget: &budget)
            // 警示可能跨过未闭合普通字面的行尾，先确认同一有界范围再分割视口。
            guard group.upper - start <= 1_048_576 else {
                throw NateError.message("GDScript 缩进警示需要完整的 1 MiB 内连续原文。")
            }
            let raw = tree.bytes(in: group)
            let last = tree.lineNumber(at: group.upper - 1)
            let body = tree.lineRange(last, includeEnding: false)
            let prepared = try scan(
                raw,
                bodyEnd: body.upper - group.lower,
                initial: state,
                rules: rules,
                atEOF: group.upper == tree.byteCount,
                warnings: GDScriptIndentationWarnings(tree: tree, origin: end, state: state.warningCursor),
                budget: &budget
            )
            end = group.upper
            bytes.append(contentsOf: raw)
            styles.append(contentsOf: prepared.styles)
            warnings.append(contentsOf: prepared.warnings)
            state = prepared.ending
        } while state.warningCursor?.pending != nil && end < tree.byteCount
        return NativeHighlightedRow(
            range: ByteRange(start, end),
            bytes: bytes,
            styles: styles,
            ending: state,
            indentationWarnings: warnings
        )
    }

    /// 业务作用：区分已复验的真正文件末端及连续行组的显示边界。
    /// 参数说明:
    /// - bytes: 当前连续行组的完整原字节。
    /// - bodyEnd: 最后一个物理行正文结束位置。
    /// - initial: 进入该范围之前的同源词法状态。
    /// - rules: 当前固定的语法资源。
    /// - atEOF: 此范围已抵达真实文档末端时为真。
    /// - warnings: 正文呈现所绑定的缩进警示读头，纯结构分析不需要此附加通道。
    /// - budget: 分析及输出的共同额度。
    /// 返回：一次交回完整行组，不提前发布尚未结算的原生字符串。
    private static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: GDScriptLexicalState,
        rules: NativeOrderedWordRules,
        atEOF: Bool,
        warnings: GDScriptIndentationWarnings? = nil,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [GDScriptStyle], ending: GDScriptLexicalState, warnings: [ByteRange]) {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, initial: initial, rules: rules, warnings: warnings, budget: budget)
        let limit = bytes.count + (atEOF ? 1 : 0)
        while scanner.cursor < limit {
            try scanner.budget.consume()
            try scanner.step()
        }
        scanner.setStyle(scanner.state.style)
        try scanner.budget.check()
        budget = scanner.budget
        scanner.state.warningCursor = scanner.warnings?.state
        return (scanner.styles, scanner.state, scanner.warnings?.ranges ?? [])
    }

    /// 业务作用：先结算当前词法上下文，再允许同一真实字节进入另一个合法范围。
    /// 参数说明: 无。
    /// 返回：推进原读头或切换词法，任何不能确认的状态不提前发布。
    private mutating func step() throws {
        while cursor > lineEnd, lineEnd < bytes.count {
            lineStart = lineEnd + 1
            (lineEnd, firstNonWhite) = Self.physicalBounds(in: bytes, startingAt: lineStart)
        }
        let skipsStart = try cursor == lineStart && warnings?.beginsLine(at: cursor, budget: &budget) == false
        let current = scalar(at: cursor)
        let next = scalar(at: cursor + current.width).value
        if cursor == lineEnd {
            if !skipsStart {
                warnings?.state.line += 1
            }
            state.permitsUniquePath = false
            if state.style == .string || state.style == .singleQuoted {
                warnings?.state.skipsNextLineStart = true
                state.style = .unfinishedLiteral
                cursor += current.width
                setStyle(.plain)
                return
            }
        }
        if state.style.quote == nil {
            warnings?.observes(cursor)
        }

        switch state.style {
        case .operation:
            state.declaration = .ordinary
            setStyle(.plain)
        case .number:
            let value = current.value
            let sign = value == 43 || value == 45
            let former = byte(at: cursor - 1)
            if Self.isASCIIWord(value) || !hasExplicitRadix && sign && (former == 69 || former == 101) {
                cursor += current.width
                return
            }
            setStyle(.plain)
        case .identifier:
            if current.value != 46, Self.isWord(current.value) {
                cursor += current.width
                return
            }
            try finishIdentifier()
        case .lineComment, .documentation:
            if current.value != 10, current.value != 13 {
                cursor += current.width
                return
            }
            setStyle(.plain)
        case .annotation:
            if Self.isWordStart(current.value) {
                cursor += current.width
                return
            }
            setStyle(.plain)
        case .nodePath:
            if let quote = state.pathQuote {
                if current.value == quote {
                    state.pathQuote = nil
                }
                cursor += current.width
                return
            }
            if current.value == 34 || current.value == 39 {
                state.pathQuote = current.value
                cursor += current.width
                return
            }
            if Self.isPath(current.value) {
                cursor += current.width
                return
            }
            setStyle(.plain)
        case .string, .singleQuoted, .tripleSingle, .tripleDouble:
            consumeString(current.value, width: current.width, next: next)
            return
        default:
            break
        }
        startToken(current.value, width: current.width, next: next)
    }

    /// 业务作用：从真实未保护正文开始合法词元，节点路径和注解依赖明确的实际位置。
    /// 参数说明:
    /// - value: 当前完整 UTF-8 标量。
    /// - width: 当前标量的原字节数。
    /// - next: 真实后继标量或文件端哨兵。
    /// 返回：消费原字节并为之后合法后缀保留词法位置。
    private mutating func startToken(_ value: UInt32, width: Int, next: UInt32) {
        if Self.isDigit(value) || value == 46 && Self.isDigit(next) {
            hasExplicitRadix =
                value == 48
                && (next == 120 || next == 88 || next == 111
                    || next == 79 || next == 98 || next == 66)
            setStyle(.number)
        }
        else if value == 36 || value == 37 && (state.permitsUniquePath || cursor == firstNonWhite) {
            state.permitsUniquePath = false
            setStyle(.nodePath)
        }
        else if value == 96 || value < 128 && Self.operators.contains(UInt8(value)) {
            state.permitsUniquePath = value != 41 && value != 93 && value != 125
            setStyle(.operation)
        }
        else if value == 35 {
            setStyle(next == 35 ? .documentation : .lineComment)
        }
        else if value == 64 {
            setStyle(cursor == firstNonWhite ? .annotation : .operation)
        }
        else if value == 34 || value == 39 {
            let quote = UInt8(value)
            let triple = byte(at: cursor + 1) == quote && byte(at: cursor + 2) == quote
            if triple {
                setStyle(value == 34 ? .tripleDouble : .tripleSingle)
                cursor += 2
            }
            else {
                setStyle(value == 34 ? .string : .singleQuoted)
            }
        }
        else if Self.isWordStart(value) {
            setStyle(.identifier)
        }
        cursor += width
    }

    /// 业务作用：从实际声明与资源优先级派发完整的大小写敏感名称。
    /// 参数说明: 无。
    /// 返回：确定一个已终结名称的原生色号，更新实际声明头，预算不足时抛错。
    private mutating func finishIdentifier() throws {
        let candidate = bytes[segment..<min(cursor, bytes.count)]
        var style = GDScriptStyle.identifier
        if try rules.contains(candidate, in: 0, budget: &budget) {
            style = .keyword
        }
        else if state.declaration == .className {
            style = .className
        }
        else if state.declaration == .functionName {
            style = .functionName
        }
        else if try rules.contains(candidate, in: 1, budget: &budget) {
            if byte(at: segment - 1) != 46 {
                style = .highlightedName
            }
        }
        else {
            for position in Self.substyles.indices.reversed() {
                if try rules.contains(candidate, in: position + 2, acceptsPrefixes: false, budget: &budget) {
                    style = Self.substyles[position]
                    break
                }
            }
        }
        state.declaration = .ordinary
        if style == .keyword {
            let word = String(decoding: candidate.prefix(99), as: UTF8.self)
            if word == "class" {
                state.declaration = .className
            }
            else if word == "func" {
                state.declaration = .functionName
            }
        }
        state.style = style
        setStyle(.plain)
    }

    /// 业务作用：依据原生结束符和相邻换行保护实际字符串，错误行尾不能影响已完成的前文。
    /// 参数说明:
    /// - value: 当前字面的完整原始标量。
    /// - width: 当前字节宽度。
    /// - next: 当前标量之后的真实字符。
    /// 返回：连续推进多行语义或在唯一有效的闭合端回到代码。
    private mutating func consumeString(_ value: UInt32, width: Int, next: UInt32) {
        let triple = state.style.isTriple
        if value == 92 {
            if !triple, next == 10 || next == 13 {
                // 普通引号只有显式反斜杠才可继续下一物理行，完整结束符属于旧字面。
                let observed = next == 13 && byte(at: cursor + width + 1) == 10 ? cursor + width : cursor
                warnings?.observes(observed)
                warnings?.state.line += 1
                state.permitsUniquePath = false
                cursor = lineEnd + 1
                return
            }
            warnings?.observes(cursor + width)
            cursor += width + scalar(at: cursor + width).width
            return
        }
        if let quote = state.style.quote, value == quote,
            !triple || byte(at: cursor + 1) == UInt8(quote) && byte(at: cursor + 2) == UInt8(quote)
        {
            cursor += triple ? 3 : width
            warnings?.observes(cursor)
            setStyle(.plain)
        }
        else {
            warnings?.observes(cursor)
            cursor += width
        }
    }

    /// 业务作用：只把已消费的实际原字节发布为一个词法范围，虚拟端点不进入文档。
    /// 参数说明:
    /// - style: 在本区间结束后采用的真实词法类别。
    /// 返回：保存原区间并建立下一段的实际起点。
    private mutating func setStyle(_ style: GDScriptStyle) {
        let end = min(cursor, bytes.count)
        for index in segment..<end {
            styles[index] = state.style
        }
        segment = end
        state.style = style
    }

    /// 业务作用：从受限物理行读取相邻的真实原字节，用于明确前缀和引号。
    /// 参数说明:
    /// - index: 当前物理行内的候选字节偏移。
    /// 返回：范围内为原字节，空白起点之外或文件端为零值。
    private func byte(at index: Int) -> UInt8 {
        bytes.indices.contains(index) ? bytes[index] : 0
    }

    /// 业务作用：续行组内也要按真实行首判断注解和唯一节点，且 CRLF 只触发一次物理结束。
    /// 参数说明:
    /// - bytes: 当前已确认范围中的原始字节。
    /// - start: 连续范围中当前物理行的原始起点。
    /// 返回：真实物理末位及该行首个非水平空白字节。
    private static func physicalBounds(in bytes: [UInt8], startingAt start: Int) -> (Int, Int?) {
        let ending = bytes[start...].firstIndex { $0 == 10 || $0 == 13 } ?? bytes.count
        let last =
            ending + 1 < bytes.count && bytes[ending] == 13 && bytes[ending + 1] == 10
            ? ending + 1 : ending
        let visible = bytes[start..<ending].firstIndex { $0 != 9 && $0 != 32 }
        return (last, visible)
    }

    /// 业务作用：按完整 UTF-8 标量识别 Unicode XID，不使用源字节的单个编码尾片决定名称。
    /// 参数说明:
    /// - offset: 已确认在实际候选标量开头的原字节位置。
    /// 返回：原始标量和其完整编码宽度，文件端表示为单字节零值哨兵。
    private func scalar(at offset: Int) -> (value: UInt32, width: Int) {
        let first = byte(at: offset)
        if first < 128 {
            return (UInt32(first), 1)
        }
        let width = first < 224 ? 2 : first < 240 ? 3 : 4
        var value = UInt32(first & (127 >> width))
        for index in 1..<width {
            value = (value << 6) | UInt32(byte(at: offset + index) & 63)
        }
        return (value, width)
    }

    /// 业务作用：整数前缀及小数起点按真实原生 ASCII 数字决定。
    /// 参数说明:
    /// - value: 当前候选源标量。
    /// 返回：ASCII 十进制数字为真。
    private static func isDigit(_ value: UInt32) -> Bool {
        (48...57).contains(value)
    }

    /// 业务作用：原生数字在 ASCII 标识符尾部及小数点处继续着色，保留不完整编辑状态。
    /// 参数说明:
    /// - value: 数字候选内的下一个实际标量。
    /// 返回：可延续原生数字候选的 ASCII 字节为真。
    private static func isASCIIWord(_ value: UInt32) -> Bool {
        isDigit(value) || (65...90).contains(value) || (97...122).contains(value) || value == 46
            || value == 95
    }

    /// 业务作用：基于完整名称起点区分真实 Unicode 标识符和只能继续名称的附标。
    /// 参数说明:
    /// - value: 当前待验证的候选标量。
    /// 返回：原生允许的名称首字符为真。
    private static func isWordStart(_ value: UInt32) -> Bool {
        value < 128
            ? ((65...90).contains(value) || (97...122).contains(value) || value == 95)
            : GDScriptIdentifierClass.fromNonASCII(value) == .start
    }

    /// 业务作用：完整识别合法 Unicode 名称的组成范围，防止部分关键词提前着色。
    /// 参数说明:
    /// - value: 名称后待确认的实际标量。
    /// 返回：原生可继续当前位置的名称为真。
    private static func isWord(_ value: UInt32) -> Bool {
        value < 128 ? isASCIIWord(value) : GDScriptIdentifierClass.fromNonASCII(value) != .other
    }

    /// 业务作用：节点路径除了名称还允许实际斜杠和百分号，独立的小数点仍由代码处理。
    /// 参数说明:
    /// - value: 未被引号保护时的路径候选标量。
    /// 返回：可以延伸实际节点路径的字符为真。
    private static func isPath(_ value: UInt32) -> Bool {
        value == 37 || value == 47 || value != 46 && isWord(value)
    }
}
