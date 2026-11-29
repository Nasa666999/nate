import NateCore

enum VisualBasicStyle: UInt8, NativeByteStyle {
    case plain = 0
    case comment = 1
    case number = 2
    case keyword = 3
    case string = 4
    case directive = 5
    case operation = 6
    case identifier = 7
    case date = 8
    case stringEnd = 9
    case keyword2 = 10
    case keyword3 = 11
    case keyword4 = 12
    case provisionalFileNumber = 100

    /// 业务作用：用已经确认的类别呈现普通正文和用户词表，字面本身不提供配对资格。
    /// 参数说明: 无。
    /// 返回：对应的原生通用颜色和结构类别。
    var kind: SyntaxKind {
        switch self {
        case .plain, .identifier: return .text
        case .comment: return .comment
        case .number, .provisionalFileNumber: return .number
        case .keyword, .keyword2, .keyword3, .keyword4, .directive: return .keyword
        case .string, .date, .stringEnd: return .string
        case .operation: return .punctuation
        }
    }
}

struct VisualBasicScanner: NativeRowLexer {
    static let identifier = "vb"
    static let initial = VisualBasicStyle.plain
    private static let channels = ["instre1", "instre2", "type1", "type2"]
    private static let keywordStyles: [VisualBasicStyle] = [.keyword, .keyword2, .keyword3, .keyword4]
    private static let typeSuffix = Set("%&@!#$".utf8)
    private static let operations = Set("%^&*()-+=|{}[]:;<>,/\\?!.~".utf8)
    private static let numberPunctuation = Set(".+-_".utf8)

    private let bytes: [UInt8]
    private let bodyEnd: Int
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var styles: [VisualBasicStyle]
    private var mode: VisualBasicStyle
    private var cursor = 0
    private var start = 0
    private var fileDigits = 0
    private var hasCode = false

    /// 业务作用：为 VB、VBA 和 VBS 选择同一内置模式及四组有序词表。
    /// 参数说明:
    /// - language: 当前完整内置语言资源。
    /// - deadline: 验证词表和扫描正文共用的截止时间。
    /// 返回：全部词表及原生色号完整时提供规则，否则为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: channels,
            styleIDs: 0...12,
            lowercasesASCII: true,
            deadline: deadline
        )
    }

    /// 业务作用：保留物理换行、真实文件末尾及上一行的稳定着色状态。
    /// 参数说明:
    /// - bytes: 含实际行尾的完整原始物理行。
    /// - bodyEnd: 真实行尾之前的排他原字节位置。
    /// - initial: 同源上一物理行仍可能延续的原生类别。
    /// - rules: 当前确认的四组词表及样式。
    /// - budget: 共用原字节、词表及发布预算。
    /// 返回：完整原字节颜色及下一物理行的状态；输入越界或扫描失败时不交付部分结果。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: VisualBasicStyle,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [VisualBasicStyle], ending: VisualBasicStyle) {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var scanner = Self(
            bytes: bytes,
            bodyEnd: bodyEnd,
            rules: rules,
            budget: budget,
            styles: Array(repeating: .plain, count: bytes.count),
            mode: initial
        )
        // 真正文件结尾的虚拟字符可结算日期或未闭合引号，物理换行则只使用真实字节。
        let end = bytes.count + (bodyEnd == bytes.count ? 1 : 0)
        while scanner.cursor < end {
            try scanner.step()
        }
        try scanner.publish(until: bytes.count, style: scanner.mode)
        budget = scanner.budget
        return (scanner.styles, scanner.mode)
    }

    /// 业务作用：先结算跨越当前字符的词元，再处理同一边界可能开始的下一个词元。
    /// 参数说明: 无。
    /// 返回：消耗一个原文字符及必要的已知语法后继，取消或超量时抛错。
    private mutating func step() throws {
        try budget.consume()
        let byte = current
        let atLineEnd = cursor >= bytes.count - (bodyEnd < bytes.count ? 1 : 0)
        switch mode {
        case .operation:
            try change(to: .plain)
        case .identifier where !Self.isWord(byte):
            try closeIdentifier()
        case .number where !Self.isNumber(byte):
            try change(to: .plain)
        case .string:
            if byte == 34 {
                if following == 34 {
                    try advance()
                }
                else {
                    if NativeBasicCharacters.lowercase(following) == 99 {
                        try advance()
                    }
                    try advance()
                    try change(to: .plain)
                }
            }
            else if atLineEnd {
                try closeAtLineEnd(as: .stringEnd)
            }
        case .comment, .directive:
            if atLineEnd {
                try closeAtLineEnd(as: mode)
            }
        case .provisionalFileNumber:
            try classifyFileNumber(byte)
        case .date:
            if atLineEnd {
                try closeAtLineEnd(as: .stringEnd)
            }
            else if byte == 35 {
                try advance()
                try change(to: .plain)
            }
        default:
            break
        }
        guard cursor < bytes.count else {
            cursor += 1
            return
        }
        if mode == .plain {
            try beginToken()
        }
        let recognized = current
        if cursor + 1 == bytes.count, bodyEnd < bytes.count {
            hasCode = false
        }
        if recognized != 32, !(9...13).contains(recognized) {
            hasCode = true
        }
        try advance()
    }

    /// 业务作用：识别行首预处理、文件号候选、基数前缀和独立标识符。
    /// 参数说明: 无。
    /// 返回：从当前原字节开启相应颜色和词元状态。
    private mutating func beginToken() throws {
        let byte = current
        let next: VisualBasicStyle
        let hasBasePrefix = byte == 38 && [98, 104, 111].contains(NativeBasicCharacters.lowercase(following))
        switch byte {
        case 39:
            next = .comment
        case 34:
            next = .string
        case 35:
            next = hasCode ? .provisionalFileNumber : .directive
            fileDigits = 0
        case 38 where hasBasePrefix:
            next = .number
        case 48...57:
            next = .number
        case 46 where Self.isDigit(following):
            next = .number
        case 65...90, 97...122, 95, 91, 128...255:
            next = .identifier
        default:
            next = Self.operations.contains(byte) ? .operation : .plain
        }
        if next != .plain {
            try change(to: next)
        }
        if hasBasePrefix {
            try advance()
        }
    }

    /// 业务作用：标识符类型后缀和右方括号仍着色为名称，词表使用原生截断规则及首个匹配组。
    /// 参数说明: 无。
    /// 返回：确定名称颜色或切入 REM 注释；预算不足时拒绝发布当前行。
    private mutating func closeIdentifier() throws {
        let hasType = Self.typeSuffix.contains(current)
        if hasType {
            try advance()
        }
        if current == 93 {
            try advance()
        }
        let end = min(cursor, start + 99)
        // 类型字符参与原生截取；截取时可见的最后一字节不再参与词表判断。
        let comparisonEnd = max(start, end - (hasType ? 1 : 0))
        let word = bytes[start..<comparisonEnd].map(NativeBasicCharacters.lowercase)
        if word.elementsEqual("rem".utf8) {
            mode = .comment
            return
        }
        for group in Self.keywordStyles.indices {
            if try rules.contains(word[...], in: group, budget: &budget) {
                mode = Self.keywordStyles[group]
                break
            }
        }
        try change(to: .plain)
    }

    /// 业务作用：在区分文件号与日期前保留整个井号词元，避免先行发布误分类的一部分。
    /// 参数说明:
    /// - byte: 井号词元当前的原字节。
    /// 返回：确认数字、日期或继续读取前缀。
    private mutating func classifyFileNumber(_ byte: UInt8) throws {
        if Self.isDigit(byte) {
            fileDigits += 1
            if fileDigits > 3 {
                mode = .date
            }
        }
        else if byte == 13 || byte == 10 || byte == 44 {
            mode = .number
            try change(to: .plain)
        }
        else {
            mode = .date
            if byte == 35 {
                try advance()
                try change(to: .plain)
            }
        }
    }

    /// 业务作用：把原生应着色的真实行尾保留在当前注释或未闭合字面中。
    /// 参数说明:
    /// - style: 结算的完整词元类别，可能是行尾错误。
    /// 返回：完整范围确认后进入普通正文，准备下一物理行。
    private mutating func closeAtLineEnd(as style: VisualBasicStyle) throws {
        mode = style
        hasCode = false
        try advance()
        try change(to: .plain)
    }

    /// 业务作用：先交付已经完成的连续词元，再开始新类别。
    /// 参数说明:
    /// - next: 当前边界之后的新词元类别。
    /// 返回：停止或超量时当前物理行不能交付。
    private mutating func change(to next: VisualBasicStyle) throws {
        try publish(until: min(cursor, bytes.count), style: mode)
        mode = next
    }

    /// 业务作用：每次着色覆盖词元的全部原字节，最终提交保留实际范围。
    /// 参数说明:
    /// - end: 已确认词元的排他末尾。
    /// - style: 验证完毕的实际颜色类别。
    /// 返回：完整词元在共同额度内写入，失败时拒绝整行结果。
    private mutating func publish(until end: Int, style: VisualBasicStyle) throws {
        for position in start..<end {
            try budget.consume()
            styles[position] = style
        }
        start = end
    }

    /// 业务作用：跨过完整 UTF-8 标量，后继词元只能从真实原字节边界开始。
    /// 参数说明: 无。
    /// 返回：保留实际字节消费与虚拟文件末尾的独立位置，预算失效时停止。
    private mutating func advance() throws {
        let byte = current
        let width = byte < 128 ? 1 : byte < 224 ? 2 : byte < 240 ? 3 : 4
        for _ in 1..<width {
            try budget.consume()
        }
        cursor += width
    }

    /// 业务作用：虚拟文件末尾无可提交的正文字符。
    /// 参数说明: 无。
    /// 返回：当前原字节，或者用于结算的虚拟零字节。
    private var current: UInt8 {
        cursor < bytes.count ? bytes[cursor] : 0
    }

    /// 业务作用：双引号和代码前缀只依据当前完整物理行中已取得的后继字节。
    /// 参数说明: 无。
    /// 返回：紧邻的后继字节，文件末尾为虚拟零字节。
    private var following: UInt8 {
        cursor + 1 < bytes.count ? bytes[cursor + 1] : 0
    }

    /// 业务作用：按原生 ASCII 数字分类，不把非 ASCII 单词内容吸收入日期前缀。
    /// 参数说明:
    /// - byte: 已定位的原始单字节。
    /// 返回：十进制 ASCII 数字为真。
    private static func isDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    /// 业务作用：识别点号、下划线和扩展字符组成的完整 VB 名称。
    /// 参数说明:
    /// - byte: 已定位的原始前导字节。
    /// 返回：该字符可以继续当前标识符时为真。
    private static func isWord(_ byte: UInt8) -> Bool {
        byte >= 128 || byte == 46 || byte == 95 || isDigit(byte) || NativeBasicCharacters.isLetter(byte)
    }

    /// 业务作用：保留原生数值类别采用的字面字符集合。
    /// 参数说明:
    /// - byte: 紧随当前数值的原始字节。
    /// 返回：该字节可以继续本数值颜色时为真。
    private static func isNumber(_ byte: UInt8) -> Bool {
        let lowercase = NativeBasicCharacters.lowercase(byte)
        return isDigit(byte) || (97...102).contains(lowercase) || numberPunctuation.contains(byte)
    }
}
