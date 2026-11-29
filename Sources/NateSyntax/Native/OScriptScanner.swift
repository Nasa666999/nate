import NateCore

enum OScriptStyle: UInt8, NativeByteStyle, CaseIterable {
    case plain = 0
    case lineComment = 1
    case blockComment = 2
    case documentation = 3
    case preprocessor = 4
    case number = 5
    case singleQuoted = 6
    case doubleQuoted = 7
    case constant = 8
    case identifier = 9
    case global = 10
    case keyword = 11
    case operation = 12
    case label = 13
    case type = 14
    case function = 15
    case object = 16
    case property = 17
    case method = 18

    /// 业务作用：文档说明、实际字面与普通代码使用各自的编辑结构作用域。
    /// 参数说明: 无。
    /// 返回：原生着色编号对应的通用界面及结构类别。
    var kind: SyntaxKind {
        switch self {
        case .lineComment, .blockComment, .documentation:
            return .comment
        case .singleQuoted, .doubleQuoted:
            return .string
        case .preprocessor, .keyword, .type, .constant, .function, .object:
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

struct OScriptMode: Equatable, Sendable {
    var style = OScriptStyle.plain
    var firstToken = true
    var firstIdentifier = true
    var closesDocumentation = false
    var finishesPreviousIteration = false
}

struct OScriptScanner: NativeRowLexer {
    static let identifier = "oscript"
    static let initial = OScriptMode()
    private static let channels = ["instre1", "instre2", "type1", "type2", "type3", "type4"]
    private static let operations = Set("%^&*()-+={}[]:;<>,/?!.~|\\".utf8).union([0])
    private static let ordinaryRoles: [OScriptStyle] = [.keyword, .constant, .operation, .type, .function]

    private let bytes: [UInt8]
    private let lineEnd: Int
    private let limit: Int
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var styleBytes: [OScriptStyle]
    private var state: OScriptMode
    private var cursor = 0
    private var segment = 0

    /// 业务作用：把实际行尾、来源状态和完整词表固定于同一个有界原生读头。
    /// 参数说明:
    /// - bytes: 当前完整物理行的原字节，保留实际结束符。
    /// - bodyEnd: 来源逻辑正文最后一个原字节之后的位置。
    /// - initial: 同一源在前一物理行确定的词法。
    /// - rules: 当前语言的六组规则及完整色号。
    /// - budget: 此次行扫描、词表查找与发布共用的额度。
    /// 返回：能独立区分真实结束符及虚拟文件结束的读头。
    private init(
        bytes: [UInt8],
        bodyEnd: Int,
        initial: OScriptMode,
        rules: NativeOrderedWordRules,
        budget: ANSILexingBudget
    ) {
        self.bytes = bytes
        lineEnd = bodyEnd < bytes.count ? bytes.count - 1 : bytes.count
        limit = bytes.count + (bodyEnd == bytes.count ? 1 : 0)
        self.rules = rules
        self.budget = budget
        state = initial
        styleBytes = Array(repeating: .plain, count: bytes.count)
    }

    /// 业务作用：只有实际语言身份、六组词表及全部颜色齐全时才解释该正文。
    /// 参数说明:
    /// - language: 当前选择且绑定快照的完整 OScript 资源。
    /// - deadline: 共享源资格和词法工作截止。
    /// 返回：通过全部规则及容量复验时提供原生词表。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: channels,
            styleIDs: OScriptStyle.allCases.map { Int($0.rawValue) },
            deadline: deadline
        )
    }

    /// 业务作用：用实际物理行及固定前序作用域产生每个原字节的 OScript 色号。
    /// 参数说明:
    /// - bytes: 当前物理行的真实 UTF-8 字节。
    /// - bodyEnd: 当前正文在原物理范围内的实际结束。
    /// - initial: 同一原文的前序原生状态。
    /// - rules: 当前绑定的六组原生有序词表。
    /// - budget: 源读取、着色与输出的共同额度。
    /// 返回：完整原颜色及后继状态；容量、取消或时间不足时拒绝交付。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: OScriptMode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [OScriptStyle], ending: OScriptMode) {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, bodyEnd: bodyEnd, initial: initial, rules: rules, budget: budget)
        while scanner.cursor < scanner.limit {
            try scanner.budget.consume()
            try scanner.step()
        }
        scanner.publishPrevious(as: scanner.state.style, then: scanner.state.style)
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styleBytes, scanner.state)
    }

    /// 业务作用：先处理活动范围的真实终点，再让同一字符按原生先后顺序取得下一作用域。
    /// 参数说明: 无。
    /// 返回：推进一个或多个完整标量；特殊行尾的后继起点一并带入下一物理行。
    private mutating func step() throws {
        if !state.finishesPreviousIteration {
            if cursor == 0 {
                state.firstToken = true
                state.firstIdentifier = true
            }
            else if state.style != .plain && state.style != .identifier {
                state.firstIdentifier = false
            }
            try finishCurrent()
        }
        state.finishesPreviousIteration = false
        if cursor >= limit {
            // 某些作用域消耗实际行尾并在同一轮继续，下一原字不能提前重置首词与首标识符身份。
            state.finishesPreviousIteration = lineEnd < bytes.count
            return
        }
        if state.style == .plain {
            startNew()
        }
        let current = scalar(at: cursor)
        if current.value != 9 && current.value != 32 {
            state.firstToken = false
        }
        cursor += current.width
    }

    /// 业务作用：只在原字面闭合、真实行尾或完整词表证据处收束当前活动范围。
    /// 参数说明: 无。
    /// 返回：保留仍活动的范围，或推进已识别终点并提交已完成的原字节样式。
    private mutating func finishCurrent() throws {
        let current = scalar(at: cursor)
        let value = current.value
        let next = scalar(at: cursor + current.width).value
        switch state.style {
        case .operation:
            change(to: .plain)
        case .identifier:
            if !Self.isIdentifier(value) {
                try finishIdentifier(before: value)
                state.firstIdentifier = false
            }
        case .global:
            if !Self.isIdentifier(value) {
                change(to: .plain)
            }
        case .property:
            if !Self.isIdentifier(value) {
                publishPrevious(as: value == 40 ? .method : .property, then: .plain)
            }
        case .number:
            let exponent = value == 69 || value == 101
            let signedExponent = (value == 43 || value == 45) && (next == 69 || next == 101)
            if !Self.isDigit(value) && !exponent && value != 46 && !signedExponent {
                change(to: .plain)
            }
        case .singleQuoted, .doubleQuoted:
            let quote: UInt32 = state.style == .singleQuoted ? 39 : 34
            if value == quote {
                cursor += current.width
                if next != quote {
                    change(to: .plain)
                }
            }
            else if cursor == lineEnd {
                cursor += current.width
                change(to: .plain)
            }
        case .blockComment:
            if value == 42 && next == 47 {
                cursor += 2
                change(to: .plain)
            }
        case .lineComment:
            if cursor == lineEnd {
                cursor += current.width
                change(to: .plain)
            }
        case .preprocessor:
            if cursor - segment == 10, !Self.isAlpha(value), !Self.isDigit(value),
                bytes[segment..<cursor].map(Self.lower).elementsEqual("#ifdef doc".utf8)
            {
                state.style = .documentation
                state.closesDocumentation = false
            }
            else if cursor == lineEnd {
                cursor += current.width
                change(to: .plain)
            }
        case .documentation:
            if state.firstToken && value == 35 && next == 101 {
                state.closesDocumentation = true
            }
            else if cursor == lineEnd, state.closesDocumentation {
                cursor += current.width
                change(to: .plain)
                state.closesDocumentation = false
            }
        default:
            break
        }
    }

    /// 业务作用：识别原始引号、注释、指令、全局变量、数字和成员点号的真实起始。
    /// 参数说明: 无。
    /// 返回：只改变活动类别及已确定的标记读头，正文范围保持原样。
    private mutating func startNew() {
        let current = scalar(at: cursor)
        let byte = current.value
        let next = scalar(at: cursor + current.width).value
        if byte == 39 || byte == 34 {
            change(to: byte == 39 ? .singleQuoted : .doubleQuoted)
        }
        else if byte == 47 && (next == 47 || next == 42) {
            change(to: next == 47 ? .lineComment : .blockComment)
            cursor += 1
        }
        else if byte == 35, state.firstToken {
            change(to: .preprocessor)
        }
        else if byte == 36 {
            change(to: .global)
        }
        else if Self.isDigit(byte) {
            change(to: .number)
        }
        else if (byte == 46 || byte == 43 || byte == 45), Self.isDigit(next) {
            change(to: .number)
            cursor += 1
        }
        else if byte == 46, Self.isIdentifierStart(next) {
            change(to: .operation)
            cursor += 1
            change(to: .property)
        }
        else if Self.isIdentifierStart(byte) {
            change(to: .identifier)
        }
        else if Self.operations.contains(UInt8(truncatingIfNeeded: byte)) {
            change(to: .operation)
        }
    }

    /// 业务作用：只有首标识符可获得标签，紧邻实点号或圆括号时按对应对象和调用词表分类。
    /// 参数说明:
    /// - following: 原标识符后第一个真实完整标量。
    /// 返回：根据原生比较容量提交正确的名称样式，并保留所需标点样式。
    private mutating func finishIdentifier(before following: UInt32) throws {
        if following == 58, state.firstIdentifier {
            cursor += 1
            publishPrevious(as: .label, then: .plain)
            return
        }
        let spelling = bytes[segment..<min(cursor, bytes.count)].prefix(99).map(Self.lower)
        if following == 40 {
            let call: OScriptStyle
            if try rules.contains(spelling[...], in: 0, budget: &budget) {
                call = .keyword
            }
            else if try rules.contains(spelling[...], in: 2, budget: &budget) {
                call = .operation
            }
            else if try rules.contains(spelling[...], in: 4, budget: &budget) {
                call = .function
            }
            else {
                call = .method
            }
            publishPrevious(as: call, then: .operation)
        }
        else if following == 46, try rules.contains(spelling[...], in: 5, budget: &budget) {
            publishPrevious(as: .object, then: .operation)
        }
        else {
            let group = try rules.matchingGroup(for: spelling[...], budget: &budget)
            let category = group.flatMap {
                Self.ordinaryRoles.indices.contains($0) ? Self.ordinaryRoles[$0] : nil
            }
            publishPrevious(as: category ?? .identifier, then: .plain)
        }
    }

    /// 业务作用：当前活动颜色仅覆盖已经解释的真实原始范围。
    /// 参数说明:
    /// - style: 后继实际字节所属的词法作用域。
    /// 返回：前序范围按原活动色号交付，空范围没有新增样式。
    private mutating func change(to style: OScriptStyle) {
        publishPrevious(as: state.style, then: style)
    }

    /// 业务作用：完整词元才能回填其原字节分类，虚拟文件结束没有可以公开的原字节。
    /// 参数说明:
    /// - previous: 活动原范围已经确认的最终样式。
    /// - next: 后继字节采用的活动作用域。
    /// 返回：提交当前原色号并更新实际边界。
    private mutating func publishPrevious(as previous: OScriptStyle, then next: OScriptStyle) {
        let end = min(cursor, bytes.count)
        for position in segment..<end {
            styleBytes[position] = previous
        }
        segment = end
        state.style = next
    }

    /// 业务作用：按原文完整标量推进，同时保留原始 UTF-8 范围及真实文件结束。
    /// 参数说明:
    /// - position: 当前或后继的实际 UTF-8 起点。
    /// 返回：标量与原字节宽度，超出物理范围时取得原生命令的结束哨兵。
    private func scalar(at position: Int) -> (value: UInt32, width: Int) {
        guard position < bytes.count else {
            return (0, 1)
        }
        let lead = bytes[position]
        if lead < 128 {
            return (UInt32(lead), 1)
        }
        let width = lead < 224 ? 2 : lead < 240 ? 3 : 4
        guard position + width <= bytes.count else {
            return (UInt32(lead), 1)
        }
        let mask: UInt8 = width == 2 ? 31 : width == 3 ? 15 : 7
        var code = UInt32(lead & mask)
        for tail in bytes[(position + 1)..<(position + width)] {
            code = code << 6 | UInt32(tail & 63)
        }
        return (code, width)
    }

    /// 业务作用：词表归一只改变原生指定的 ASCII 大写，外部词表原拼写保持。
    /// 参数说明:
    /// - byte: 当前待查原名的实际字节。
    /// 返回：ASCII 小写或不变的原字节。
    static func lower(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }

    /// 业务作用：真实原生命名不吸收非 ASCII 模式的字母。
    /// 参数说明:
    /// - value: 待确认的完整编码标量。
    /// 返回：原生大小写英文字符时为真。
    static func isAlpha(_ value: UInt32) -> Bool {
        (65...90).contains(value) || (97...122).contains(value)
    }

    /// 业务作用：数字与词表候选共用相同的原生数字范围。
    /// 参数说明:
    /// - value: 原文的实际标量。
    /// 返回：为 ASCII 十进制数字时为真。
    static func isDigit(_ value: UInt32) -> Bool {
        (48...57).contains(value)
    }

    /// 业务作用：当前原始字符是否能开始标识符或成员名称。
    /// 参数说明:
    /// - value: 原文完整候选标量。
    /// 返回：为 ASCII 英文字符或下划线时为真。
    private static func isIdentifierStart(_ value: UInt32) -> Bool {
        isAlpha(value) || value == 95
    }

    /// 业务作用：刚完成的实际名称必须在原生词法证实的边界终止。
    /// 参数说明:
    /// - value: 当前或后继的真实完整原字符。
    /// 返回：允许作为原生确切名称后续部分时为真。
    static func isIdentifier(_ value: UInt32) -> Bool {
        isIdentifierStart(value) || isDigit(value)
    }
}
