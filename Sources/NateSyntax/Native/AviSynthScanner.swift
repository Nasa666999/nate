import NateCore

enum AviSynthStyle: UInt8, NativeByteStyle {
    case plain = 0
    case cComment = 1
    case bracketComment = 2
    case lineComment = 3
    case number = 4
    case operation = 5
    case identifier = 6
    case string = 7
    case tripleString = 8
    case keyword = 9
    case filter = 10
    case plugin = 11
    case function = 12
    case clip = 13
    case userDefined = 14

    /// 业务作用：按独立原生类别提供主题角色，注释与字面不进入代码结构识别。
    /// 参数说明: 无。
    /// 返回：语言资源缺省时使用的基础呈现和结构类别。
    var kind: SyntaxKind {
        switch self {
        case .cComment, .bracketComment, .lineComment:
            return .comment
        case .string, .tripleString:
            return .string
        case .number:
            return .number
        case .operation:
            return .punctuation
        case .keyword, .filter, .plugin, .function, .clip, .userDefined:
            return .keyword
        case .plain, .identifier:
            return .text
        }
    }
}

enum AviSynthMode: Equatable, Sendable {
    case plain
    case wordAfterCR
    case block(open: UInt8, depth: Int)
    case string
    case tripleString
}

struct AviSynthScanner: NativeRowLexer {
    static let identifier = "avs"
    static let initial = AviSynthMode.plain
    private static let wordStyles: [AviSynthStyle] = [
        .keyword, .filter, .plugin, .function, .clip, .userDefined,
    ]

    private let bytes: [UInt8]
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var mode: AviSynthMode
    private var cursor = 0

    /// 业务作用：着色和折叠绑定同一批 AviSynth 词表及样式，配置不会在两个入口间各自取值。
    /// 参数说明:
    /// - language: 当前完整内置语言定义。
    /// - deadline: 资源准备和原文分析的共同截止。
    /// 返回：六组有序词表与全部实际原生样式；来源或预算不符时为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1", "type2", "type3", "type4"],
            styleIDs: 0...14,
            deadline: deadline
        )
    }

    /// 业务作用：分类完整 AviSynth 物理行，并保留同类嵌套注释、引号与原生 CR 名称状态。
    /// 参数说明:
    /// - bytes: 完整物理行与实际结束符的未更改字节。
    /// - bodyEnd: 该物理行真实正文的字节端点。
    /// - initial: 同一原文之前确定的词法状态。
    /// - rules: 当前六组有序词表和实际样式资源。
    /// - budget: 词法扫描、名称查找和呈现共用的期限及步数。
    /// 返回：整行的原生数字类别与下一行状态；范围、嵌套或额度不符时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: AviSynthMode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [AviSynthStyle], ending: AviSynthMode) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, rules: rules, budget: budget, mode: initial)
        var styles: [AviSynthStyle] = []
        styles.reserveCapacity(bytes.count)
        while scanner.cursor < bytes.count {
            let begin = scanner.cursor
            let style = try scanner.token()
            styles.append(contentsOf: repeatElement(style, count: scanner.cursor - begin))
        }
        try scanner.budget.check()
        budget = scanner.budget
        return (styles, scanner.mode)
    }

    /// 业务作用：每个词元先根据活动语境确定起点，再按当前词表区分命令、插件和属性。
    /// 参数说明: 无。
    /// 返回：本次消耗原字节的统一类别，共同期限失效时抛错。
    private mutating func token() throws -> AviSynthStyle {
        switch mode {
        case .block(let open, let depth):
            return try block(open: open, depth: depth)
        case .string, .tripleString:
            return try string(triple: mode == .tripleString)
        case .wordAfterCR:
            // 独立 CR 可以启动原生名称，后继 ASCII 词属于同一候选；CR 前缀不能出现在已确认词表。
            mode = .plain
            let start = cursor
            try advance(while: Self.word)
            if cursor > start {
                return .identifier
            }
        case .plain:
            break
        }
        try budget.consume()
        let start = cursor
        let byte = bytes[cursor]
        let next = following(1)
        cursor += 1
        if Self.digit(byte) || byte == 46 && Self.digit(next) {
            try advance(while: { Self.digit($0) || $0 == 46 || $0 == 43 || $0 == 45 })
            return .number
        }
        if (byte == 47 || byte == 91) && next == 42 {
            try budget.consume()
            cursor += 1
            return try block(open: byte, depth: 1)
        }
        if byte == 35 {
            // 此处整条物理结束符仍属于行注释，下一独立物理行重新判定。
            try advance(while: { _ in true })
            return .lineComment
        }
        if byte == 34 {
            // 三引号从第二个引号开始检查原生结束模式，保留连续引号的真实重叠边界。
            return try string(triple: next == 34 && following(1) == 34)
        }
        if byte == 32 || byte == 10 || byte == 44 && Self.digit(next) {
            return .plain
        }
        // 原生类别比较使用 Unicode 标量的低字节，但完整 UTF-8 字形仍作为单一呈现范围。
        var key = byte
        while cursor < bytes.count, bytes[cursor] & 0xC0 == 0x80 {
            try budget.consume()
            key = (key << 6) | (bytes[cursor] & 0x3F)
            cursor += 1
        }
        if Self.operation(key) {
            return .operation
        }
        try advance(while: Self.word)
        if byte == 13, cursor == bytes.count {
            mode = .wordAfterCR
        }
        let group = try rules.matchingGroup(for: bytes[start..<cursor], budget: &budget)
        return group.map { Self.wordStyles[$0] } ?? .identifier
    }

    /// 业务作用：只对同类注释标记改变嵌套层级，行中可继续识别后继代码。
    /// 参数说明:
    /// - open: 已确认的斜杠或左方括号。
    /// - depth: 当前完整原文的活动注释层级。
    /// 返回：已消费的全部原字节样式，超出嵌套上限或额度时抛错。
    private mutating func block(open: UInt8, depth: Int) throws -> AviSynthStyle {
        var remaining = depth
        let close: UInt8 = open == 47 ? 47 : 93
        while cursor < bytes.count {
            try budget.consume()
            if bytes[cursor] == open, following(1) == 42 {
                guard remaining < 4096 else {
                    throw NateError.message("AviSynth 注释嵌套超过 4096 层。")
                }
                try budget.consume()
                remaining += 1
                cursor += 2
            }
            else if bytes[cursor] == 42, following(1) == close {
                try budget.consume()
                remaining -= 1
                cursor += 2
                if remaining == 0 {
                    break
                }
            }
            else {
                cursor += 1
            }
        }
        mode = remaining == 0 ? .plain : .block(open: open, depth: remaining)
        return open == 47 ? .cComment : .bracketComment
    }

    /// 业务作用：用同一引号类型关闭字面；尚未关闭的原文继续保持跨行不透明。
    /// 参数说明:
    /// - triple: 当前是由连续三个双引号界定的字面时为真。
    /// 返回：两种独立原生字面类别；期限失效时抛错。
    private mutating func string(triple: Bool) throws -> AviSynthStyle {
        mode = triple ? .tripleString : .string
        while cursor < bytes.count {
            try budget.consume()
            if bytes[cursor] == 34, !triple || following(1) == 34 && following(2) == 34 {
                if triple {
                    try budget.consume()
                    try budget.consume()
                }
                cursor += triple ? 3 : 1
                mode = .plain
                break
            }
            cursor += 1
        }
        return triple ? .tripleString : .string
    }

    /// 业务作用：顺序消费合格原字节，词元在离开当前物理行前仍由同一预算审查。
    /// 参数说明:
    /// - accepts: 本轮认可的连续字节判据。
    /// 返回：停在首个不合格原字节或行末，超量时抛错。
    private mutating func advance(while accepts: (UInt8) -> Bool) throws {
        while cursor < bytes.count, accepts(bytes[cursor]) {
            try budget.consume()
            cursor += 1
        }
    }

    /// 业务作用：取得同一原物理行内的前瞻字节，超范围时不得读取其它正文。
    /// 参数说明:
    /// - distance: 相对当前扫描位置的字节距离。
    /// 返回：实际原字节或用于比较的零值。
    private func following(_ distance: Int) -> UInt8 {
        cursor + distance < bytes.count ? bytes[cursor + distance] : 0
    }

    /// 业务作用：确定原生数值和名称中的十进制 ASCII 成员。
    /// 参数说明:
    /// - byte: 当前源字节。
    /// 返回：十进制 ASCII 数字成员为真。
    private static func digit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    /// 业务作用：原生名称的后续字节只接纳 ASCII 字母、数字和下划线。
    /// 参数说明:
    /// - byte: 当前候选后继原字节。
    /// 返回：可继续当前名称时为真。
    private static func word(_ byte: UInt8) -> Bool {
        digit(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 95
    }

    /// 业务作用：只有真实代码运算符中的括号可供编辑结构和折叠使用。
    /// 参数说明:
    /// - byte: 尚未分配给其它词法类别的源字节。
    /// 返回：AviSynth 原生代码运算符为真。
    private static func operation(_ byte: UInt8) -> Bool {
        switch byte {
        case 33, 37, 38, 40, 41, 42, 43, 44, 45, 46, 47, 58, 59, 60, 61, 62, 63, 91, 93, 94, 123, 124,
            125, 126:
            return true
        default:
            return false
        }
    }
}
