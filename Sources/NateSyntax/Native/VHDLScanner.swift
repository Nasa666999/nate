import NateCore

enum VHDLStyle: UInt8, NativeByteStyle {
    case plain = 0
    case lineComment = 1
    case documentation = 2
    case number = 3
    case string = 4
    case operation = 5
    case identifier = 6
    case unterminatedString = 7
    case keyword = 8
    case standardOperator = 9
    case attribute = 10
    case standardFunction = 11
    case standardPackage = 12
    case standardType = 13
    case userWord = 14
    case blockComment = 15

    /// 业务作用：提供 VHDL 各数字样式的呈现类别，字面和注释独立于结构分析。
    /// 参数说明: 无。
    /// 返回：当前样式对应的主题类别。
    var kind: SyntaxKind {
        switch self {
        case .plain, .identifier:
            return .text
        case .lineComment, .documentation, .blockComment:
            return .comment
        case .string, .unterminatedString:
            return .string
        case .number:
            return .number
        case .operation, .standardOperator:
            return .punctuation
        case .keyword, .attribute, .standardFunction, .standardPackage, .standardType, .userWord:
            return .keyword
        }
    }

    /// 业务作用：给折叠分析提供与着色一致的注释隔离依据。
    /// 参数说明: 无。
    /// 返回：行注释、文档注释和块注释均为真。
    var isComment: Bool {
        self == .lineComment || self == .documentation || self == .blockComment
    }
}

struct VHDLState: Equatable, Sendable {
    var inBlockComment = false
    var pendingCharacterEnd = false
    var checksOpener = false
}

struct VHDLScanner: NativeRowLexer {
    static let identifier = "vhdl"
    static let initial = VHDLState()
    private static let groupStyles: [VHDLStyle] = [
        .keyword, .standardOperator, .attribute, .standardFunction, .standardPackage, .standardType,
        .userWord,
    ]

    private let bytes: [UInt8]
    private let lookahead: [UInt8]
    private let lineEnd: Int
    private let rules: NativeOrderedWordRules
    private var state: VHDLState
    private var budget: ANSILexingBudget
    private var styles: [VHDLStyle]
    private var cursor = 0

    /// 业务作用：固定 VHDL 七组词表的优先级和所有原生数字样式。
    /// 参数说明:
    /// - language: 当前正文实际采用的语言定义。
    /// - deadline: 词表验证和正文着色共有的截止。
    /// 返回：规则能完整匹配时提供配置，否则为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1", "type2", "type3", "type4", "type5"],
            styleIDs: 0...15,
            deadline: deadline
        )
    }

    /// 业务作用：绑定固定物理行和最短右侧上下文，允许插入点跨行时保持已确认的字符字面。
    /// 参数说明:
    /// - tree: 当前窗口的不可变原文。
    /// - start: 完整物理行的实际字节起点。
    /// - initial: 同一正文上一行的块注释或字符字面传播状态。
    /// - rules: 当前实际绑定的完整词表及样式。
    /// - budget: 原文读取、识别与投影共用的工作额度。
    /// 返回：完整原字节范围及分类。行边界、容量或期限失效时抛错。
    static func preparedRow(
        in tree: PieceTree,
        at start: Int,
        initial: VHDLState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [VHDLStyle], ending: VHDLState) {
        try budget.check()
        let row = tree.lineNumber(at: start)
        let range = tree.lineRange(row)
        guard range.lower == start, range.upper > start, range.count <= 1_048_576 else {
            throw NateError.message("VHDL 着色需要完整物理行首，且单行最多 1 MiB。")
        }
        let bytes = tree.bytes(in: range)
        let upper = range.upper + min(4, tree.byteCount - range.upper)
        let ahead = tree.bytes(in: ByteRange(range.upper, upper))
        let hasEnding = tree.lineRange(row, includeEnding: false).upper < range.upper
        let result = try run(
            bytes,
            ahead: ahead,
            lineEnd: hasEnding ? bytes.count - 1 : bytes.count,
            initial: initial,
            rules: rules,
            budget: &budget
        )
        return (range, bytes, result.styles, result.ending)
    }

    /// 业务作用：使用相同词法规则解释自包含的完整 VHDL 行。
    /// 参数说明:
    /// - bytes: 完整物理行的原始 UTF-8。
    /// - bodyEnd: 实际行尾序列之前的正文端点。
    /// - initial: 同源上一行的传播状态。
    /// - rules: 固定语言配置。
    /// - budget: 共享的词法额度和截止。
    /// 返回：全部原始字节样式与后继状态，边界非法或超时时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: VHDLState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [VHDLStyle], ending: VHDLState) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        return try run(
            bytes,
            ahead: [],
            lineEnd: bodyEnd < bytes.count ? bytes.count - 1 : bytes.count,
            initial: initial,
            rules: rules,
            budget: &budget
        )
    }

    /// 业务作用：扫描固定输入，在全部行状态通过检查后交还样式与额度。
    /// 参数说明:
    /// - bytes: 当前物理行原字节。
    /// - ahead: 右侧最多四个原字节，只用于确认字符字面边界。
    /// - lineEnd: 物理行最后一个换行字节的位置，文件末尾时为行长度。
    /// - initial: 先前同源行已确认的状态。
    /// - rules: 当前原生样式和匹配规则。
    /// - budget: 读取、扫描和发布的共享额度。
    /// 返回：本行原生字节样式及后继状态，失败时不发布部分结果。
    private static func run(
        _ bytes: [UInt8],
        ahead: [UInt8],
        lineEnd: Int,
        initial: VHDLState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [VHDLStyle], ending: VHDLState) {
        var scanner = Self(
            bytes: bytes,
            lookahead: ahead,
            lineEnd: lineEnd,
            rules: rules,
            state: initial,
            budget: budget,
            styles: Array(repeating: .plain, count: bytes.count)
        )
        try scanner.classify()
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：按原生词法优先级区分注释、普通及扩展名称、数字、字面与运算符。
    /// 参数说明: 无。
    /// 返回：推进完整物理行的样式。配额耗尽时结束本次扫描。
    private mutating func classify() throws {
        if state.pendingCharacterEnd {
            try append(to: 1, as: .string)
            state.pendingCharacterEnd = false
        }
        while cursor < bytes.count {
            let first = bytes[cursor]
            let second = byte(at: cursor + 1)
            let checksOpener = state.checksOpener
            state.checksOpener = false
            if state.inBlockComment {
                var end = cursor
                while end < bytes.count && !(bytes[end] == 42 && byte(at: end + 1) == 47) {
                    try budget.consume()
                    end += 1
                }
                if end < bytes.count {
                    end += 2
                    state.inBlockComment = false
                    state.checksOpener = true
                }
                try append(to: end, as: .blockComment)
            }
            else if Self.isDigit(first) || (first == 46 && Self.isDigit(second)) {
                var end = cursor + 1
                while end < bytes.count && (Self.isWordByte(bytes[end]) || bytes[end] == 35) {
                    try budget.consume()
                    end += 1
                }
                try append(to: end, as: .number)
            }
            else if Self.isNameStart(first) {
                var end = cursor + 1
                while end < bytes.count && Self.isNameStart(bytes[end]) {
                    try budget.consume()
                    end += 1
                }
                let group = try rules.matchingGroup(for: bytes[cursor..<end], budget: &budget)
                try append(to: end, as: group.map { Self.groupStyles[$0] } ?? .identifier)
            }
            else if first == 45 && second == 45 {
                try append(to: lineEnd, as: byte(at: cursor + 2) == 33 ? .documentation : .lineComment)
            }
            else if first == 47 && second == 42 {
                // 块注释从斜杠起着色，紧接的星号仍可参与同处闭合，后一行继承同一状态。
                state.inBlockComment = true
                try append(to: cursor + 1, as: .blockComment)
            }
            else if first == 34 {
                try quotedString(checksOpener: checksOpener)
            }
            else if first == 39 && byte(at: cursor + 2) == 39
                && (second != 40 || byte(at: cursor + 4) != 39)
            {
                let end = cursor + 3
                state.pendingCharacterEnd = end > bytes.count
                try append(to: min(end, bytes.count), as: .string)
            }
            else if first == 92 {
                var end = checksOpener ? cursor : cursor + 1
                while end < lineEnd && bytes[end] != 92 {
                    try budget.consume()
                    end += 1
                }
                try append(to: min(end + 1, bytes.count), as: .identifier)
                state.checksOpener = true
            }
            else {
                let width = first < 128 ? 1 : first < 224 ? 2 : first < 240 ? 3 : 4
                let narrowed = Self.narrowedScalar(bytes, at: cursor, width: width)
                let style: VHDLStyle
                switch narrowed {
                case 33, 37, 38, 40...45, 46, 47, 58...63, 91, 93, 94, 123...126:
                    style = .operation
                default:
                    style = .plain
                }
                try append(to: cursor + width, as: style)
            }
        }
    }

    /// 业务作用：区分双引号转义、正常闭合及触及真实行尾的未闭合字面。
    /// 参数说明:
    /// - checksOpener: 前一分隔符已推进读头但尚未消耗当前标记时，按原生重新检查该标记。
    /// 返回：将整段字面标记后推进，配额耗尽时抛错。
    private mutating func quotedString(checksOpener: Bool) throws {
        var end = checksOpener ? cursor : cursor + 1
        // 字面、扩展名称及块注释的结束分隔符已前移读头。下一标记当场进入新状态后仍要复查一次。
        state.checksOpener = true
        while end < lineEnd {
            try budget.consume()
            if bytes[end] == 34 {
                end += 1
                if byte(at: end) != 34 {
                    try append(to: end, as: .string)
                    return
                }
            }
            end += 1
        }
        // 未闭合状态横跨当前片段的所有字节，所以先取得完整物理行再决定字面类别。
        try append(to: bytes.count, as: .unterminatedString)
    }

    /// 业务作用：为已判定的连续原字节分配同一类别。
    /// 参数说明:
    /// - end: 完整词元之后的物理行内字节位置。
    /// - style: 本片段已确认的原生类别。
    /// 返回：推进发送位置，工作额度耗尽时抛错。
    private mutating func append(to end: Int, as style: VHDLStyle) throws {
        while cursor < end {
            try budget.consume()
            styles[cursor] = style
            cursor += 1
        }
    }

    /// 业务作用：读取当前行或同源右侧证据，以判断短分隔符和字符字面。
    /// 参数说明:
    /// - offset: 从当前物理行开始计数的字节位置。
    /// 返回：已知原字节或原生文件尾字节值。
    private func byte(at offset: Int) -> UInt8 {
        if offset < bytes.count {
            return bytes[offset]
        }
        let next = offset - bytes.count
        return next < lookahead.count ? lookahead[next] : 0
    }

    /// 业务作用：按传统运算符判定使用标量低字节，仍保留真实 UTF-8 字节宽度。
    /// 参数说明:
    /// - bytes: 当前行已确认的原始 UTF-8。
    /// - start: 标量首字节的位置。
    /// - width: 完整原始标量字节数。
    /// 返回：用于传统运算符判定的标量低字节。
    private static func narrowedScalar(_ bytes: [UInt8], at start: Int, width: Int) -> UInt8 {
        var value = bytes[start]
        for offset in 1..<width {
            value = (value << 6) | (bytes[start + offset] & 63)
        }
        return value
    }

    /// 业务作用：确定 VHDL 原生标识符的 ASCII 起始及延续边界。
    /// 参数说明:
    /// - byte: 固定原文中的一个字节。
    /// 返回：符合基本名称字符集时为真。
    static func isNameStart(_ byte: UInt8) -> Bool {
        isDigit(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 95
    }

    /// 业务作用：确定传统数字和折叠候选中包含点号的边界。
    /// 参数说明:
    /// - byte: 固定原文中的一个字节。
    /// 返回：是名称字符或点号时为真。
    static func isWordByte(_ byte: UInt8) -> Bool {
        isNameStart(byte) || byte == 46
    }

    /// 业务作用：限制原生数字识别只接受 ASCII 十进制字符。
    /// 参数说明:
    /// - byte: 固定原文中的一个字节。
    /// 返回：位于 ASCII 数字字符集时为真。
    private static func isDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }
}
