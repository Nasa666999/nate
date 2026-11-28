import NateCore

enum HollywoodStyle: UInt8, NativeByteStyle {
    case plain = 0
    case lineComment = 1
    case blockComment = 2
    case number = 3
    case keyword = 4
    case standardAPI = 5
    case pluginAPI = 6
    case pluginMethod = 7
    case string = 8
    case blockString = 9
    case preprocessor = 10
    case operation = 11
    case identifier = 12
    case constant = 13
    case hexadecimal = 14

    /// 业务作用：呈现独立 API 与方法类别，使字符串或注释内的括号不参与正文结构。
    /// 参数说明: 无。
    /// 返回：主题、范围和原生文本服务使用的基础样式。
    var kind: SyntaxKind {
        switch self {
        case .lineComment, .blockComment:
            return .comment
        case .string, .blockString:
            return .string
        case .number, .hexadecimal:
            return .number
        case .operation:
            return .punctuation
        case .keyword, .standardAPI, .pluginAPI, .pluginMethod, .preprocessor, .constant:
            return .keyword
        case .plain, .identifier:
            return .text
        }
    }
}

struct HollywoodScanner: NativeRowLexer {
    static let identifier = "hollywood"
    static let initial = HollywoodStyle.plain
    private static let operators = Set("%&'()*+,-/:;<=>?[\\]^`{|}~".utf8)
    private static let matchedStyles: [HollywoodStyle] = [.keyword, .standardAPI, .pluginAPI, .pluginMethod]
    private let bytes: [UInt8]
    private let bodyEnd: Int
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var styles: [HollywoodStyle]
    private var mode: HollywoodStyle
    private var cursor = 0
    private var wordStart = 0
    private var inQuote = false

    /// 业务作用：固定关键字、标准 API、插件 API 和插件方法四组规则，按原生后组优先呈现。
    /// 参数说明:
    /// - language: 当前 Hollywood 的原生主题及完整词表。
    /// - deadline: 词表与正文分析共用的截止。
    /// 返回：四组规则和完整数字样式均有效时提供资源，否则为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1", "type2"],
            styleIDs: 0...14,
            deadline: deadline
        )
    }

    /// 业务作用：按实际物理行分类原文，并将多行注释和双方括号字面传播到下一行。
    /// 参数说明:
    /// - bytes: 包含真实结束符的当前完整物理行。
    /// - bodyEnd: 结束符之前的原字节端点。
    /// - initial: 同一正文前一物理行的已确认状态。
    /// - rules: 当前绑定的完整四组词表和样式。
    /// - budget: 字形、词表与输出的共同额度。
    /// 返回：完整原字节样式及下一物理行的状态，超出额度或原文边界时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: HollywoodStyle,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [HollywoodStyle], ending: HollywoodStyle) {
        guard (0...bytes.count).contains(bodyEnd) else {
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
        while scanner.cursor < bytes.count {
            try scanner.step()
        }
        if scanner.mode == .identifier {
            try scanner.finishWord()
        }
        budget = scanner.budget
        let ending = scanner.mode == .blockComment || scanner.mode == .blockString ? scanner.mode : .plain
        return (scanner.styles, ending)
    }

    /// 业务作用：先按原始引号域与词法状态处理闭合，再让同一位置取得新类别。
    /// 参数说明: 无。
    /// 返回：推进当前原文范围；失去共同额度时中止整行发布。
    private mutating func step() throws {
        let byte = bytes[cursor]
        if byte == 34, cursor == 0 || bytes[cursor - 1] != 92 {
            inQuote.toggle()
        }
        switch mode {
        case .identifier where !Self.isName(byte):
            try finishWord()
        case .operation,
            .preprocessor where !Self.isName(byte), .constant where !Self.isName(byte):
            mode = .plain
        case .number where !Self.isDigit(byte) && byte != 46:
            mode = .plain
        case .hexadecimal where !Self.isHex(byte):
            mode = .plain
        case .string where byte == 34:
            try takeScalar()
            mode = .plain
        case .string, .lineComment:
            if bodyEnd < bytes.count, cursor == bytes.count - 1 {
                mode = .plain
            }
        case .blockComment where byte == 42 && following == 47 && !inQuote,
            .blockString where byte == 93 && following == 93 && !inQuote:
            // 引号域内的同形字符保留原样，真正闭合后的首个字符立即取得自己的词法类别。
            try takeScalar()
            try takeScalar()
            mode = .plain
        default:
            break
        }
        if cursor < bytes.count {
            if mode == .plain {
                try startToken()
            }
            try takeScalar()
        }
    }

    /// 业务作用：以同一实际开端分别识别注释、字面、数字、名称、常量及预处理。
    /// 参数说明: 无。
    /// 返回：当前类别与已消耗的多字符前缀，额度失效时抛错。
    private mutating func startToken() throws {
        let byte = bytes[cursor]
        switch byte {
        case 59:
            mode = .lineComment
        case 47 where following == 42:
            mode = .blockComment
            try takeScalar()
        case 91 where following == 91:
            mode = .blockString
            try takeScalar()
        case 34:
            mode = .string
        case 36:
            mode = .hexadecimal
        case 48 where following == 120 || following == 88:
            mode = .hexadecimal
            try takeScalar()
        case 46 where Self.isDigit(following):
            mode = .number
            try takeScalar()
        case 48...57:
            mode = .number
        case 35:
            mode = .constant
        case 64:
            mode = .preprocessor
        case let candidate where Self.operators.contains(candidate):
            mode = .operation
        case let candidate where Self.isName(candidate):
            wordStart = cursor
            mode = .identifier
        default:
            break
        }
    }

    /// 业务作用：按九十九原字节及 ASCII 小写比较完整候选，保留后组词表覆盖优先级。
    /// 参数说明: 无。
    /// 返回：待发布的完整名称获得最终样式；共同额度失效时抛错。
    private mutating func finishWord() throws {
        let spelling = bytes[wordStart..<cursor].prefix(99).map(Self.lowercase)
        var style = HollywoodStyle.identifier
        for (group, matched) in Self.matchedStyles.enumerated() {
            if try rules.contains(spelling[...], in: group, budget: &budget) {
                style = matched
            }
        }
        if style != .identifier {
            for index in wordStart..<cursor {
                try budget.consume()
                styles[index] = style
            }
        }
        mode = .plain
    }

    /// 业务作用：沿真实 UTF-8 标量推进分类，保证代码样式不会拆开同一个原始字形标量。
    /// 参数说明: 无。
    /// 返回：写入当前完整标量的样式并取得下一原字节位置，预算失效时抛错。
    private mutating func takeScalar() throws {
        try budget.consume()
        styles[cursor] = mode
        cursor += 1
        while cursor < bytes.count, bytes[cursor] & 0xC0 == 0x80 {
            styles[cursor] = mode
            cursor += 1
        }
    }

    /// 业务作用：仅在同一物理行内识别两字节前缀。
    /// 参数说明: 无。
    /// 返回：紧随当前字符的原字节，行尾用零表示缺少后继。
    private var following: UInt8 {
        cursor + 1 < bytes.count ? bytes[cursor + 1] : 0
    }

    /// 业务作用：识别带点插件名称及真实折叠开端使用的同一 ASCII 名称范围。
    /// 参数说明:
    /// - byte: 当前字符或标量的首个实际源字节。
    /// 返回：属于原生名称类别时为真。
    static func isName(_ byte: UInt8) -> Bool {
        isDigit(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || byte == 33 || byte == 36 || byte == 46 || byte == 95
    }

    /// 业务作用：十进制数字边界与原生字符分类一致。
    /// 参数说明:
    /// - byte: 当前参与数字或名称比较的原字节。
    /// 返回：ASCII 十进制数字时为真。
    private static func isDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    /// 业务作用：十六进制前缀后仅真实十六进制字符参与当前数值。
    /// 参数说明:
    /// - byte: 当前前缀之后的候选原字节。
    /// 返回：属于 ASCII 十六进制数字时为真。
    private static func isHex(_ byte: UInt8) -> Bool {
        isDigit(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    /// 业务作用：词表及折叠关键词沿相同 ASCII 大小写规则比较。
    /// 参数说明:
    /// - byte: 原始名称中的单个有效字节。
    /// 返回：大写 ASCII 字母转换为小写，其余字节保持原值。
    static func lowercase(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }
}
