import NateCore

enum CamlStyle: UInt8, NativeByteStyle {
    case plain = 0
    case identifier = 1
    case tag = 2
    case keyword = 3
    case secondary = 4
    case type = 5
    case lineDirective = 6
    case operation = 7
    case number = 8
    case character = 9
    case literalGap = 10
    case string = 11
    case comment = 12
    case commentOne = 13
    case commentTwo = 14
    case commentThree = 15
    case extendedComment = 16

    /// 业务作用：在保留 Caml 原生样式编号的同时，明确实际字面、注释和普通代码的结构身份。
    /// 参数说明: 无。
    /// 返回：对应的主题及结构类别。
    var kind: SyntaxKind {
        switch self {
        case .keyword, .secondary, .type, .lineDirective:
            return .keyword
        case .operation:
            return .punctuation
        case .number:
            return .number
        case .character, .literalGap, .string:
            return .string
        case .comment, .commentOne, .commentTwo, .commentThree, .extendedComment:
            return .comment
        default:
            return .text
        }
    }
}

struct CamlLexicalState: Equatable, Sendable {
    var style = CamlStyle.plain
    var previous: UInt32 = 0
    var nesting = 0
    var gapOrigin = CamlStyle.string
    var isSML: Bool?
}

struct CamlScanner: NativeRowLexer {
    static let identifier = "caml"
    static let initial = CamlLexicalState()

    let bytes: [UInt8]
    let lastPhysicalPosition: Int
    let isSML: Bool
    let rules: NativeOrderedWordRules
    var budget: ANSILexingBudget
    var state: CamlLexicalState
    var styles: [CamlStyle]
    var cursor = 0
    var segment = 0
    var tokenStart = 0
    var numberBase = 10
    var hasCharacterEscape = false

    /// 业务作用：固定当前原文的完整物理行、原生词表和可续接的注释或字面状态。
    /// 参数说明:
    /// - bytes: 当前不可变的完整行原字节。
    /// - bodyEnd: 正文结束符之前的字节端点。
    /// - initial: 同一来源和词表留下的行首状态。
    /// - rules: 当前语言的实际完整词表和样式。
    /// - budget: 原文读取、匹配和输出共享的额度。
    /// 返回：可以处理真实物理行的扫描器，来源或预算失效时抛错。
    init(
        bytes: [UInt8],
        bodyEnd: Int,
        initial: CamlLexicalState,
        rules: NativeOrderedWordRules,
        budget: ANSILexingBudget
    ) throws {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var budget = budget
        let sml = Self.smlKeyword
        if let configured = initial.isSML {
            isSML = configured
        }
        else {
            isSML = try rules.contains(sml[...], in: 0, budget: &budget)
        }
        self.bytes = bytes
        self.rules = rules
        self.budget = budget
        lastPhysicalPosition = bodyEnd < bytes.count ? bytes.count - 1 : bytes.count
        styles = Array(repeating: .plain, count: bytes.count)
        state = initial
        state.isSML = isSML
    }

    private static let smlKeyword = Array("andalso".utf8)

    /// 业务作用：要求三组词表和原生编号完整可用，避免切换到另一规则后继续旧词法。
    /// 参数说明:
    /// - language: 当前视口实际选择的语言定义。
    /// - deadline: 与正文识别共用的截止。
    /// 返回：完整的有序规则；词表、样式或资源超量时为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1"],
            styleIDs: 0...16,
            comparisonBytes: 23,
            deadline: deadline
        )
    }

    /// 业务作用：按同一份源字节产出完整 Caml 分类，保留跨行注释及字面，不把局部视口当作文件末尾。
    /// 参数说明:
    /// - bytes: 当前完整物理行的 UTF-8。
    /// - bodyEnd: 排除物理结束符的正文末端。
    /// - initial: 同一来源中已经确认的上一行状态。
    /// - rules: 此次固定语法和样式。
    /// - budget: 整次词法扫描共用的工作额度。
    /// 返回：完整原字节样式及下一行状态，超量或取消时整体失败。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: CamlLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [CamlStyle], ending: CamlLexicalState) {
        var scanner = try Self(bytes: bytes, bodyEnd: bodyEnd, initial: initial, rules: rules, budget: budget)
        let end = bytes.count + (bodyEnd == bytes.count ? 1 : 0)
        while scanner.cursor < end {
            try scanner.budget.consume()
            try scanner.step()
        }
        scanner.paint(until: bytes.count)
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：按已确认的 UTF-8 边界读取完整字符，字面判定以真实标量推进并保留原字节偏移。
    /// 参数说明:
    /// - index: 当前标量的真实原字节位置。
    /// 返回：完整标量及宽度。文件边界外提供零值哨兵。
    func scalar(at index: Int) -> (value: UInt32, width: Int) {
        guard index < bytes.count else {
            return (0, 1)
        }
        let leading = bytes[index]
        guard leading >= 128 else {
            return (UInt32(leading), 1)
        }
        let width = leading < 224 ? 2 : leading < 240 ? 3 : 4
        var value = UInt32(leading & (127 >> width))
        for offset in 1..<width {
            value = value << 6 | UInt32(bytes[index + offset] & 63)
        }
        return (value, width)
    }

    /// 业务作用：推进一个完整原标量，同时保留区别真实转义和相邻反斜杠所需的前驱。
    /// 参数说明:
    /// - substitute: 词法已处理的转义占位，原始正文始终保持。
    /// 返回：更新当前读头与后继语法要复验的前驱。
    mutating func advance(as substitute: UInt32? = nil) {
        let current = scalar(at: cursor)
        state.previous = substitute ?? current.value
        cursor += current.width
    }

    /// 业务作用：只有确认完整分类后才把原生样式写入当前原字节区间。
    /// 参数说明:
    /// - end: 已确认的类别结束位置，可到达真实文件末端。
    /// 返回：提交当前类别的字节范围并推进待发布起点。
    mutating func paint(until end: Int) {
        let upper = min(end, bytes.count)
        for index in segment..<upper {
            styles[index] = state.style
        }
        segment = upper
    }

    /// 业务作用：按固定 ASCII 范围判断 Caml 系列词法器接受的名称首字母。
    /// 参数说明:
    /// - value: 当前实际完整标量。
    /// 返回：普通 ASCII 字母或下划线时为真。
    static func startsWord(_ value: UInt32) -> Bool {
        (65...90).contains(value) || (97...122).contains(value) || value == 95
    }

    /// 业务作用：按实际进制标记识别完整数字字面，不把超出进制的字符提前并入。
    /// 参数说明:
    /// - scalar: 当前完整标量。
    /// - base: 当前数字字面的实际进制，零表示前导零后遇到真实 NUL。
    /// 返回：标量属于当前进制或 NUL 数字分支的样式范围时为真。
    static func isDigit(_ scalar: UInt32, base: Int = 10) -> Bool {
        if base == 0 {
            // NUL 数字分支按原生对应范围收束，不从实际标量反查无效的进制位置。
            return (48...57).contains(scalar) || scalar >= 65
        }
        if (48...57).contains(scalar) {
            return Int(scalar - 48) < base
        }
        let normalized = scalar | 32
        return (97...102).contains(normalized) && Int(normalized - 97) + 10 < base
    }

    /// 业务作用：识别普通 Caml 原生名称组成，引用型后缀由字面和名称扫描分别处理。
    /// 参数说明:
    /// - value: 当前实际完整标量。
    /// 返回：字母、下划线或十进制数字时为真。
    static func isWord(_ value: UInt32) -> Bool {
        startsWord(value) || isDigit(value)
    }

    /// 业务作用：按原生空白身份终止符号或确认 SML 字符串的间隔。
    /// 参数说明:
    /// - value: 当前完整标量。
    /// 返回：ASCII 水平和垂直空白时为真。
    static func isSpace(_ value: UInt32) -> Bool {
        (9...13).contains(value) || value == 32
    }
}
