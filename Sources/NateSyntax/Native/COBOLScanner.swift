import NateCore

enum COBOLStyle: UInt8, NativeByteStyle, CaseIterable {
    case plain = 0
    case comment = 1
    case lineComment = 2
    case documentation = 3
    case number = 4
    case declaration = 5
    case string = 6
    case character = 7
    case reserved = 8
    case directive = 9
    case operation = 10
    case identifier = 11
    case statement = 16

    /// 业务作用：保留 COBOL 字面、注释及预处理与正文之间的结构边界。
    /// 参数说明: 无。
    /// 返回：用于原生编辑与外围呈现的通用颜色类别。
    var kind: SyntaxKind {
        switch self {
        case .comment, .lineComment, .documentation:
            return .comment
        case .string, .character:
            return .string
        case .declaration, .reserved, .directive, .statement:
            return .keyword
        case .number:
            return .number
        case .operation:
            return .punctuation
        default:
            return .text
        }
    }
}

struct COBOLMode: Equatable, Sendable {
    var style = COBOLStyle.plain
    var containment = 0
    var foldContainment = 0
    var documentationBytes = 0
    var previous: UInt8 = 32
}

struct COBOLScanner: NativeRowLexer {
    static let identifier = "cobol"
    static let initial = COBOLMode()
    static let division = 1
    static let declaratives = 2
    static let section = 4
    static let paragraph = 8
    static let suppressHeader = 16
    static let hierarchy = division | declaratives | section | paragraph
    private static let channels = ["instre1", "instre2", "type1"]
    private static let keywordStyles: [COBOLStyle] = [.declaration, .statement, .reserved]
    private static let operations = Set("%^&*()-+=|{}[]:;<>,/?!.~".utf8)

    private let bytes: [UInt8]
    private let bodyEnd: Int
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var state: COBOLMode
    private var styles: [COBOLStyle]
    private var segment = 0
    private var cursor = 0
    private var areaA = false
    private var documentationStart = 0

    /// 业务作用：固定整条物理行的列、上一行范围和同份词表，跨行状态不从可见切片推断。
    /// 参数说明:
    /// - bytes: 含真实结束符的当前物理行原字节。
    /// - bodyEnd: 当前物理行最后一个正文原字节之后的位置。
    /// - initial: 同一源上一行完成的确切词法及层级。
    /// - rules: 当前绑定的三个词表及原生颜色。
    /// - budget: 完整物理行共享的源读取和分类额度。
    /// 返回：可按原字节连续扫描的词法状态。
    private init(
        bytes: [UInt8],
        bodyEnd: Int,
        initial: COBOLMode,
        rules: NativeOrderedWordRules,
        budget: ANSILexingBudget
    ) {
        self.bytes = bytes
        self.bodyEnd = bodyEnd
        self.rules = rules
        self.budget = budget
        state = initial
        styles = Array(repeating: .plain, count: bytes.count)
        documentationStart = -initial.documentationBytes
    }

    /// 业务作用：COBOL 词法只接受当前模式的完整三组词和全部有效原生色号。
    /// 参数说明:
    /// - language: 当前模式的已绑定语言资源。
    /// - deadline: 当前源及颜色校验共用的截止。
    /// 返回：可用的有序原生词表，资源缺失或超限时为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: channels,
            styleIDs: COBOLStyle.allCases.map { Int($0.rawValue) },
            deadline: deadline
        )
    }

    /// 业务作用：完整扫描实际列、词表、真实行结束符及跨行声明作用域。
    /// 参数说明:
    /// - bytes: 当前物理行的完整原字节。
    /// - bodyEnd: 当前正文的排他字节结尾。
    /// - initial: 同一原文前一行的稳定词法及层级。
    /// - rules: 当前语言验证通过的三个词表和颜色。
    /// - budget: 从输入扫描到样式交付的共同额度。
    /// 返回：完整颜色和后继状态。活动中止或范围不完整时拒绝交付。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: COBOLMode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [COBOLStyle], ending: COBOLMode) {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, bodyEnd: bodyEnd, initial: initial, rules: rules, budget: budget)
        try scanner.run()
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：实际行尾的层级须先确定，紧随终止字节的词法才可影响后一真实行。
    /// 参数说明: 无。
    /// 返回：原字节颜色、引号传播及行级别全部完成后更新扫描结果。
    private mutating func run() throws {
        for index in bytes.indices {
            try budget.consume()
            cursor = index
            let byte = bytes[index]
            let next = index + 1 < bytes.count ? bytes[index + 1] : 0
            if index <= 1, !areaA {
                areaA = !Self.whitespace(byte)
            }
            if index >= bodyEnd, index == bytes.count - 1 {
                if state.style == .character {
                    paint(until: index + 1, as: state.style)
                    state.style = .plain
                }
                // END DECLARATIVES 所在行需要关闭标记，只有其后续物理行可以丢弃声明容器。
                state.foldContainment = state.containment
                if state.containment & Self.suppressHeader != 0 {
                    state.containment &= ~(Self.suppressHeader | Self.declaratives | Self.section)
                }
            }
            switch state.style {
            case .plain:
                inspectPlain(byte, following: next)
            case .identifier:
                if !Self.alphanumeric(byte), byte != 45 {
                    try finishWord()
                    inspectWordBoundary(byte)
                }
            default:
                inspectLiteral(byte)
            }
            state.previous = byte
        }
        paint(until: bytes.count, as: state.style)
        state.documentationBytes =
            state.style == .documentation ? min(3, bytes.count - documentationStart) : 0
    }

    /// 业务作用：原生指示列与行首标记进入确切的 COBOL 通道，普通运算符仍拥有自己的原字节样式。
    /// 参数说明:
    /// - byte: 当前列的真实字节。
    /// - next: 同一原文下一字节或文件结尾哨兵。
    /// 返回：确认起始状态或完整提交单字节运算符。
    private mutating func inspectPlain(_ byte: UInt8, following next: UInt8) {
        if Self.alphanumeric(byte) || byte == 36 && Self.alpha(next) {
            change(to: .identifier)
        }
        else if cursor == 6 && (byte == 42 || byte == 47) || byte == 42 && next == 62 {
            change(to: .lineComment)
        }
        else if cursor == 0 && (byte == 42 || byte == 47) {
            let double = next == 42
            change(to: double ? .documentation : .lineComment)
            documentationStart = cursor
        }
        else if cursor == 0, byte == 63 {
            change(to: .directive)
        }
        else {
            inspectWordBoundary(byte)
        }
    }

    /// 业务作用：标识符之后的确切字符继续使用同一列中的引号及注释权限。
    /// 参数说明:
    /// - byte: 当前非标识符字节。
    /// 返回：发布当前运算符，或进入对应的原生字面与指示列状态。
    private mutating func inspectWordBoundary(_ byte: UInt8) {
        if cursor == 6, byte == 42 || byte == 47 {
            change(to: .lineComment)
        }
        else if byte == 34 {
            change(to: .string)
        }
        else if byte == 39 {
            change(to: .character)
        }
        else if Self.operations.contains(byte) {
            paint(until: cursor, as: .plain)
            paint(until: cursor + 1, as: .operation)
        }
    }

    /// 业务作用：三组原生声明、语句及保留字保持固定优先级，只有实际前导区域能改变折叠层级。
    /// 参数说明: 无。
    /// 返回：完成当前原字节范围的标识符、数值或词表样式并记录合法容器变化。
    private mutating func finishWord() throws {
        let word = bytes[segment..<cursor].prefix(99).map { byte in
            (65...90).contains(byte) ? byte + 32 : byte
        }
        var style = COBOLStyle.identifier
        if let first = word.first, (Self.digit(first) || first == 46 || first == 118),
            word.dropFirst().allSatisfy({ Self.digit($0) || $0 == 118 })
        {
            style = .number
        }
        else {
            for (index, candidate) in Self.keywordStyles.enumerated() {
                if try rules.contains(word[...], in: index, budget: &budget) {
                    style = candidate
                    break
                }
            }
        }
        if areaA {
            applyContainment(String(decoding: word, as: UTF8.self))
        }
        paint(until: cursor, as: style)
        state.style = .plain
    }

    /// 业务作用：只在已确认的前导声明区域继承 DIVISION、DECLARATIVES、SECTION 和段落关系。
    /// 参数说明:
    /// - word: 当前从原字节完整获取的标准化词。
    /// 返回：更新原生分组，声明区域以外的同名词保持已有层级。
    private mutating func applyContainment(_ word: String) {
        switch word {
        case "division":
            state.containment = Self.division
            areaA = false
        case "declaratives":
            let closes = state.containment & Self.declaratives != 0
            state.containment = Self.division | Self.declaratives
            if closes {
                state.containment |= Self.suppressHeader | Self.section
            }
            areaA = false
        case "section":
            state.containment = (state.containment & ~Self.paragraph) | Self.section
            areaA = false
        case "end" where state.containment & Self.declaratives != 0:
            state.containment = Self.division | Self.declaratives | Self.section | Self.suppressHeader
        default:
            state.containment |= Self.paragraph
        }
    }

    /// 业务作用：实际引号、物理结束符及续行保持各自的 COBOL 词法边界。
    /// 参数说明:
    /// - byte: 当前作用域待消费的实际字节。
    /// 返回：到达原生终点时提交原字节；可继续的文档注释及预处理保持原有状态。
    private mutating func inspectLiteral(_ byte: UInt8) {
        let end = byte == 13 || byte == 10
        switch state.style {
        case .directive where end && state.previous != 92 && state.previous != 13,
            .comment where end, .lineComment where end,
            .documentation where end && cursor - documentationStart > 2,
            .string where end:
            change(to: .plain)
        case .character where byte == 39, .string where byte == 34:
            paint(until: cursor + 1, as: state.style)
            state.style = .plain
        default:
            break
        }
    }

    /// 业务作用：新词法只从当前真实源端点开始，既有范围按此前状态完整交付。
    /// 参数说明:
    /// - style: 从当前字节开始的原生状态。
    /// 返回：提交此前未发布范围，并更新当前状态。
    private mutating func change(to style: COBOLStyle) {
        paint(until: cursor, as: state.style)
        state.style = style
    }

    /// 业务作用：只向原字节数组写入已经分类的有序连续区间。
    /// 参数说明:
    /// - end: 已验证的排他原字节终点。
    /// - style: 该原始范围的原生色号。
    /// 返回：完整写入区间并推进源端点。
    private mutating func paint(until end: Int, as style: COBOLStyle) {
        for index in segment..<end {
            styles[index] = style
        }
        segment = end
    }

    /// 业务作用：固定参考以 ASCII 空白判断实际列和折叠的可见内容。
    /// 参数说明:
    /// - byte: 当前原文中的实际字节。
    /// 返回：空格及 Tab 至 CR 的控制字节为真。
    static func whitespace(_ byte: UInt8) -> Bool {
        byte == 32 || (9...13).contains(byte)
    }

    /// 业务作用：数值格式及标识符共享真实 ASCII 数字边界。
    /// 参数说明:
    /// - byte: 当前实际原字节。
    /// 返回：ASCII 十进制数字为真。
    private static func digit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    /// 业务作用：确认预处理名称能使用前置美元符号的原生字母条件。
    /// 参数说明:
    /// - byte: 待判定的实际原字节。
    /// 返回：大小写 ASCII 字母为真。
    private static func alpha(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// 业务作用：标识符的数字和字母必须来自实际单字节语法。
    /// 参数说明:
    /// - byte: 当前原文的标识符候选字节。
    /// 返回：ASCII 字母或数字为真。
    private static func alphanumeric(_ byte: UInt8) -> Bool {
        alpha(byte) || digit(byte)
    }
}
