import Darwin
import NateCore

enum SmalltalkStyle: UInt8, NativeByteStyle {
    case plain = 0
    case string = 1
    case number = 2
    case comment = 3
    case symbol = 4
    case binary = 5
    case boolean = 6
    case receiver = 7
    case parent = 8
    case nilValue = 9
    case global = 10
    case returnValue = 11
    case special = 12
    case keywordSend = 13
    case assign = 14
    case character = 15
    case specialSelector = 16

    /// 业务作用：原生主题沿独立 Smalltalk 类别呈现，字面和注释对代码括号保持不透明。
    /// 参数说明: 无。
    /// 返回：同一真实词元在主题和通用结构查询中使用的类别。
    var kind: SyntaxKind {
        switch self {
        case .string, .symbol, .character:
            return .string
        case .comment:
            return .comment
        case .number:
            return .number
        case .boolean, .receiver, .parent, .nilValue, .returnValue, .keywordSend, .specialSelector:
            return .keyword
        case .binary, .special, .assign:
            return .punctuation
        case .plain, .global:
            return .text
        }
    }
}

enum SmalltalkMode: Equatable, Sendable {
    case plain
    case quoted(SmalltalkStyle)
}

struct SmalltalkScanner: NativeRowLexer {
    static let identifier = "smalltalk"
    static let initial = SmalltalkMode.plain
    private static let specials = Set("()[]{};.^:".utf8)
    private static let binarySelectors = Set("~@%&*-+=|\\/,<>?!".utf8)

    private let bytes: [UInt8]
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var mode: SmalltalkMode
    private var cursor = 0

    /// 业务作用：按原字节分类一整物理行，并仅从同一正文继承字符串、引用符号或注释。
    /// 参数说明:
    /// - bytes: 包含实际结束符的物理行原字节。
    /// - bodyEnd: 原始物理结束符以前的字节端点。
    /// - initial: 已确认的前行连续词法状态。
    /// - rules: 本轮实际选择器及独立原生样式。
    /// - budget: 资源匹配、词元扫描和结果投影的共同额度。
    /// 返回：完整原字节类别与后续状态；来源范围不符或预算耗尽时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: SmalltalkMode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [SmalltalkStyle], ending: SmalltalkMode) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, rules: rules, budget: budget, mode: initial)
        var styles: [SmalltalkStyle] = []
        styles.reserveCapacity(bytes.count)
        while scanner.cursor < bytes.count {
            let start = scanner.cursor
            let style = try scanner.token()
            styles.append(contentsOf: repeatElement(style, count: scanner.cursor - start))
        }
        try scanner.budget.check()
        budget = scanner.budget
        return (styles, scanner.mode)
    }

    /// 业务作用：从真实词元首字节按原生优先级分配样式，已有字面首先取得后续原文。
    /// 参数说明: 无。
    /// 返回：精确覆盖本轮推进的原字节类别，额度失效时抛错。
    private mutating func token() throws -> SmalltalkStyle {
        if case .quoted(let style) = mode {
            return try quoted(style)
        }
        let start = cursor
        let first = byte()
        try advanceScalar()
        switch first {
        case 34, 39:
            return try quoted(first == 34 ? .comment : .string)
        case 35:
            return try symbol()
        case 36:
            // 字符字面只消耗其后一个实际 Unicode 标量，连续字节不能误作其它词元。
            try advanceScalar()
            return .character
        case 58 where byte() == 61:
            try advanceScalar()
            return .assign
        case 94:
            return .returnValue
        case let value where Self.specials.contains(value):
            return .special
        case let value where Self.isDecimal(value) || value == 45 && Self.isDecimal(byte()):
            try number(starting: start)
            return .number
        case let value where Self.isLetter(value):
            return try identifier(starting: start)
        case let value where Self.binarySelectors.contains(value):
            try advance(while: Self.binarySelectors.contains)
            return .binary
        default:
            return .plain
        }
    }

    /// 业务作用：连续引号只在真实终止符出现时释放原文，字符串中的成对单引号保持内部。
    /// 参数说明:
    /// - style: 原始注释、字符串或引号符号的类别。
    /// 返回：本次词元的类别；行结束时仍未关闭则保留同一活动状态。
    private mutating func quoted(_ style: SmalltalkStyle) throws -> SmalltalkStyle {
        mode = .quoted(style)
        let quote: UInt8 = style == .comment ? 34 : 39
        while cursor < bytes.count {
            let ends = byte() == quote
            try advanceScalar()
            if ends {
                if style != .comment, byte() == quote {
                    try advanceScalar()
                }
                else {
                    mode = .plain
                    break
                }
            }
        }
        return style
    }

    /// 业务作用：保留井号前缀的专用样式，符号、特殊标点和引用字面分别按首字节处理。
    /// 参数说明: 无。
    /// 返回：井号及其确认后续的类别，遇引号则保留同源跨行续接状态。
    private mutating func symbol() throws -> SmalltalkStyle {
        let next = byte()
        if Self.specials.contains(next) {
            return .special
        }
        try advanceScalar()
        if next == 39 {
            return try quoted(.symbol)
        }
        if Self.isLetter(next) {
            try advance { Self.isNameByte($0) || $0 == 58 }
        }
        else if Self.binarySelectors.contains(next) {
            try advance(while: Self.binarySelectors.contains)
        }
        return .symbol
    }

    /// 业务作用：选择器表按原始大小写和实际名称边界优先匹配，普通消息和全局名分开显示。
    /// 参数说明:
    /// - start: 当前名称的首原字节位置。
    /// 返回：完整限定名称的样式。达到 254 字节名称容量后，后续字节进入下一词元。
    private mutating func identifier(starting start: Int) throws -> SmalltalkStyle {
        while cursor - start < 254, Self.isNameByte(byte()) {
            try advanceScalar()
        }
        let colon = byte() == 58
        if colon {
            try advanceScalar()
        }
        let name = bytes[start..<cursor]
        if try rules.contains(name, in: 0, budget: &budget) {
            return .specialSelector
        }
        if colon {
            return .keywordSend
        }
        if Self.isUpper(bytes[start]) {
            return .global
        }
        switch String(decoding: name, as: UTF8.self) {
        case "self":
            return .receiver
        case "super":
            return .parent
        case "nil":
            return .nilValue
        case "true", "false":
            return .boolean
        default:
            return .plain
        }
    }

    /// 业务作用：确认十进制、指定进制、小数、指数和带刻度数字的真实词元范围。
    /// 参数说明:
    /// - start: 有符号或无符号数字的首原字节位置。
    /// 返回：推进到当前数字的真实尾端；超出原生前缀容量的数字由后续词元继续处理。
    private mutating func number(starting start: Int) throws {
        while cursor - start < 255, Self.isDecimal(byte()) {
            try advanceScalar()
        }
        var radix: Int32 = 10
        if byte() == 114 {
            let first = bytes[start] == 45 ? start + 1 : start
            // 进制的有效范围沿用原生整数转换，包括已超过可表示范围的有界名称。
            radix = String(decoding: bytes[first..<cursor], as: UTF8.self).withCString {
                atoi($0)
            }
            try advanceScalar()
            if byte() == 45 {
                try advanceScalar()
            }
            try advance { Self.isDigit($0, radix: radix) }
        }
        if byte() == 46 {
            // 点号只有后面存在该进制的实际数字才属于当前字面，否则保留独立语句分隔。
            guard Self.isDigit(byte(ahead: 1), radix: radix) else {
                return
            }
            try advanceScalar()
            try advance { Self.isDigit($0, radix: radix) }
        }
        switch byte() {
        case 115:
            try advanceScalar()
            try advance(while: Self.isDecimal)
        case 101, 100, 113:
            try advanceScalar()
            if byte() == 43 || byte() == 45 {
                try advanceScalar()
            }
            try advance { Self.isDigit($0, radix: radix) }
        default:
            break
        }
    }

    /// 业务作用：在同一词元内跳过已经确认符合边界规则的原文。
    /// 参数说明:
    /// - accepts: 对当前词元后继字节的类别约束。
    /// 返回：停止在首个不匹配字节或完整行末端；耗尽预算时抛错。
    private mutating func advance(while accepts: (UInt8) -> Bool) throws {
        while cursor < bytes.count, accepts(byte()) {
            try advanceScalar()
        }
    }

    /// 业务作用：扫描以原字节保存位置，但单字符字面消耗一个完整 Unicode 标量。
    /// 参数说明: 无。
    /// 返回：移到下一合法原始标量端点，行末不移动；失去总预算时抛错。
    private mutating func advanceScalar() throws {
        guard cursor < bytes.count else {
            return
        }
        try budget.consume()
        cursor += 1
        while cursor < bytes.count, bytes[cursor] & 0xC0 == 0x80 {
            cursor += 1
        }
    }

    /// 业务作用：前向规则只能查看当前完整物理行中的实际字节。
    /// 参数说明:
    /// - ahead: 相对当前扫描位置的前向字节偏量。
    /// 返回：实际字节，行末使用不匹配任何名称或操作符的零值。
    private func byte(ahead: Int = 0) -> UInt8 {
        let position = cursor + ahead
        return position < bytes.count ? bytes[position] : 0
    }

    /// 业务作用：Smalltalk 普通名称仅由原生定义的字母和 ASCII 数字组成。
    /// 参数说明:
    /// - byte: 当前原字节候选。
    /// 返回：允许该字节继续名称时为真。
    private static func isNameByte(_ byte: UInt8) -> Bool {
        isLetter(byte) || isDecimal(byte)
    }

    /// 业务作用：保持名称开头和下一条消息的原始 ASCII 字母边界。
    /// 参数说明:
    /// - byte: 当前原字节候选。
    /// 返回：为字母或下划线时为真。
    private static func isLetter(_ byte: UInt8) -> Bool {
        isUpper(byte) || (97...122).contains(byte) || byte == 95
    }

    /// 业务作用：用相同的 ASCII 大写规则识别全局名称和进制数位。
    /// 参数说明:
    /// - byte: 原始候选字节。
    /// 返回：该字节属于 ASCII 大写范围时为真。
    private static func isUpper(_ byte: UInt8) -> Bool {
        (65...90).contains(byte)
    }

    /// 业务作用：严格区分十进制前缀和其它书写中的相似字形。
    /// 参数说明:
    /// - byte: 当前原字节候选。
    /// 返回：是原始 ASCII 十进制数位时为真。
    private static func isDecimal(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    /// 业务作用：按当前实际进制确定数字边界，字母数位只接受大写。
    /// 参数说明:
    /// - byte: 原文中的数位候选。
    /// - radix: 从可比较原始前缀取得的整数进制。
    /// 返回：候选在当前进制内有数值时为真。
    private static func isDigit(_ byte: UInt8, radix: Int32) -> Bool {
        if isDecimal(byte) {
            return Int32(byte - 48) < radix
        }
        return isUpper(byte) && Int32(byte - 65) + 10 < radix
    }
}
