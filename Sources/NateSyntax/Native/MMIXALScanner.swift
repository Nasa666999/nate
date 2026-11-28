import Darwin
import NateCore

enum MMIXALStyle: UInt8, NativeByteStyle {
    case leading = 0
    case comment = 1
    case label = 2
    case opcode = 3
    case beforeOpcode = 4
    case knownOpcode = 5
    case unknownOpcode = 6
    case afterOpcode = 7
    case operands = 8
    case decimal = 9
    case reference = 10
    case character = 11
    case string = 12
    case register = 13
    case hexadecimal = 14
    case operation = 15
    case symbol = 16
    case include = 17

    /// 业务作用：在主题覆盖和结构识别中保留 MMIXAL 的字面、不透明注释与原生名称身份。
    /// 参数说明: 无。
    /// 返回：与数字样式一起发布的编辑类别。
    var kind: SyntaxKind {
        switch self {
        case .comment, .include:
            return .comment
        case .knownOpcode, .register, .symbol:
            return .keyword
        case .character, .string:
            return .string
        case .decimal, .hexadecimal:
            return .number
        case .operation:
            return .punctuation
        default:
            return .text
        }
    }
}

struct MMIXALScanner {
    private let bytes: [UInt8]
    private let rules: NativeOrderedWordRules
    private var styles: [MMIXALStyle]
    private var style = MMIXALStyle.leading
    private var segment = 0
    private var cursor = 0

    /// 业务作用：在一个完整物理行上识别 MMIXAL 固定列、操作数、字面及行尾资格。
    /// 参数说明:
    /// - bytes: 已验证的完整物理行原字节，含实际换行符。
    /// - atEnd: 本行实际结束于文件末尾，允许完成末尾词元分类。
    /// - startsInOperands: 前行的未闭合字面在行界消费过渡，当前首字符按操作数处理。
    /// - rules: 当前固定的操作码、寄存器、预定义符号及全部样式。
    /// - budget: 原字节分类及词表查询的共同额度。
    /// 返回：完整原字节类别和下一行首字符的状态。取消或超限时由调用方舍弃全部临时结果。
    static func scan(
        _ bytes: [UInt8],
        atEnd: Bool,
        startsInOperands: Bool,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [MMIXALStyle], nextStartsInOperands: Bool) {
        var scanner = Self(bytes: bytes, rules: rules, styles: Array(repeating: .leading, count: bytes.count))
        let nextStartsInOperands = try scanner.scan(
            atEnd: atEnd,
            startsInOperands: startsInOperands,
            budget: &budget
        )
        return (scanner.styles, nextStartsInOperands)
    }

    /// 业务作用：按原生状态的退出与进入顺序处理每个源标量，保留行结束符和跨行首字符的原始类别。
    /// 参数说明:
    /// - atEnd: 当前行是否具有真实文件末尾资格。
    /// - startsInOperands: 当前行是否延续前行字面的单字符过渡。
    /// - budget: 行分类及词表查询的共同额度。
    /// 返回：下一行是否需要先接续操作数；失败时抛错。
    private mutating func scan(
        atEnd: Bool,
        startsInOperands: Bool,
        budget: inout ANSILexingBudget
    ) throws -> Bool {
        if startsInOperands {
            try budget.consume()
            style = .operands
            beginOperand(current.value)
            cursor += current.width
        }
        else if bytes.starts(with: [64, 105]) {
            style = .include
        }
        while cursor < bytes.count || atEnd && cursor == bytes.count {
            try budget.consume()
            let source = current
            let value = source.value
            let isSpace = isspace(Int32(value)) != 0
            if style == .leading, !isSpace {
                change(to: Self.isWord(value) ? (cursor == 0 ? .label : .beforeOpcode) : .comment)
            }
            switch style {
            case .operation:
                change(to: .operands)
            case .decimal where !Self.isDigit(value):
                if Self.isWord(value) {
                    style = .reference
                }
                else {
                    change(to: .operands)
                }
            case .label where !Self.isWord(value):
                change(to: .beforeOpcode)
            case .reference where !Self.isWord(value):
                try classifyReference(budget: &budget)
                change(to: .operands)
            case .beforeOpcode where !isSpace:
                change(to: .opcode)
            case .opcode where !Self.isWord(value):
                let known = try rules.contains(bytes[segment..<cursor], in: 0, budget: &budget)
                style = known ? .knownOpcode : .unknownOpcode
                change(to: .afterOpcode)
            case .string, .character:
                if value == (style == .string ? 34 : 39)
                    || cursor == bytes.count
                    || cursor == bytes.count - 1 && (value == 10 || value == 13)
                {
                    cursor = min(bytes.count, cursor + source.width)
                    change(to: .operands)
                    // 原生字面的关闭动作包含一格前进。行末前进后，下一行首字符先处理操作数再恢复列规则。
                    if cursor == bytes.count {
                        return !atEnd
                    }
                }
            case .register where !Self.isDigit(value):
                change(to: .operands)
            case .hexadecimal where !Self.isHexadecimal(value):
                change(to: .operands)
            default:
                break
            }
            beginOperand(current.value)
            cursor += current.width
        }
        change(to: .leading)
        return false
    }

    /// 业务作用：在同一文件的三个原生词表中保留名称大小写、寄存器优先级和可选根前缀。
    /// 参数说明:
    /// - budget: 与当前源行共用的词表查询额度。
    /// 返回：更新待发布的完整引用类别。额度失效时抛错。
    private mutating func classifyReference(budget: inout ANSILexingBudget) throws {
        let captured = bytes[segment..<cursor].prefix(99)
        let word = captured.first == 58 ? captured.dropFirst() : captured
        if try rules.contains(word, in: 1, budget: &budget) {
            style = .register
        }
        else if try rules.contains(word, in: 2, budget: &budget) {
            style = .symbol
        }
    }

    /// 业务作用：按操作码后与操作数内部各自的空白含义建立原生词元起点。
    /// 参数说明:
    /// - value: 当前位置的完整 Unicode 标量值。
    /// 返回：更新当前待识别类别；独立注释由第一个操作数后空白终止词元序列。
    private mutating func beginOperand(_ value: UInt32) {
        guard style == .operands || style == .afterOpcode else {
            return
        }
        if style == .operands, isspace(Int32(value)) != 0 {
            change(to: .comment)
        }
        else if Self.isDigit(value) {
            change(to: .decimal)
        }
        else if Self.isWord(value) || value == 64 {
            change(to: .reference)
        }
        else {
            switch value {
            case 34:
                change(to: .string)
            case 39:
                change(to: .character)
            case 36:
                change(to: .register)
            case 35:
                change(to: .hexadecimal)
            default:
                if Self.operators.contains(UInt8(truncatingIfNeeded: value)) {
                    change(to: .operation)
                }
            }
        }
    }

    private static let operators = Set("+-|^*/%<>&~$,()[]".utf8)

    /// 业务作用：在真正的词元边界结算此前类别，重分类的操作码或引用仍覆盖完整原字节。
    /// 参数说明:
    /// - next: 为后续原字节开启的类别。
    /// 返回：写入未发布的样式段，到达 EOF 后只结算已有正文。
    private mutating func change(to next: MMIXALStyle) {
        let end = min(cursor, bytes.count)
        for position in segment..<end {
            styles[position] = style
        }
        segment = end
        style = next
    }

    /// 业务作用：从固定 UTF-8 原字节获取当前标量，使语法类别所用步距与正文坐标一致。
    /// 参数说明: 无。
    /// 返回：当前标量及步距。真实 EOF 哨兵为 NUL，且不写入源字节。
    private var current: (value: UInt32, width: Int) {
        guard cursor < bytes.count else {
            return (0, 1)
        }
        let first = bytes[cursor]
        if first < 0x80 {
            return (UInt32(first), 1)
        }
        let width = first < 0xE0 ? 2 : (first < 0xF0 ? 3 : 4)
        var value = UInt32(first & (0x7F >> width))
        for offset in 1..<width {
            value = value << 6 | UInt32(bytes[cursor + offset] & 0x3F)
        }
        return (value, width)
    }

    /// 业务作用：判定 MMIXAL 原生名称允许的 ASCII 字母、数字、冒号与下划线。
    /// 参数说明:
    /// - value: 原文的完整标量值。
    /// 返回：可继续名称时为真。
    private static func isWord(_ value: UInt32) -> Bool {
        isDigit(value) || (65...90).contains(value) || (97...122).contains(value)
            || value == 58 || value == 95
    }

    /// 业务作用：限制十进制操作数为原生的 ASCII 数字。
    /// 参数说明:
    /// - value: 原文的完整标量值。
    /// 返回：标量是 ASCII 数字时为真。
    private static func isDigit(_ value: UInt32) -> Bool {
        (48...57).contains(value)
    }

    /// 业务作用：识别十六进制操作数的有效尾部，原样保留后续名称。
    /// 参数说明:
    /// - value: 原文的完整标量值。
    /// 返回：标量是 ASCII 十六进制数字时为真。
    private static func isHexadecimal(_ value: UInt32) -> Bool {
        isDigit(value) || (65...70).contains(value) || (97...102).contains(value)
    }
}
