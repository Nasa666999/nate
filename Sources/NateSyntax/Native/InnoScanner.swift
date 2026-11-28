import NateCore

enum InnoStyle: UInt8, NativeByteStyle {
    case plain = 0
    case comment = 1
    case setting = 2
    case parameter = 3
    case section = 4
    case directive = 5
    case expansion = 6
    case pascalComment = 7
    case pascalKeyword = 8
    case userKeyword = 9
    case doubleString = 10
    case singleString = 11

    /// 业务作用：安装脚本设置、分节和 Pascal 字面各自保留原生呈现与结构资格。
    /// 参数说明: 无。
    /// 返回：对应数字样式的界面类型及注释或字面范围。
    var kind: SyntaxKind {
        switch self {
        case .plain:
            return .text
        case .comment, .pascalComment, .directive:
            return .comment
        case .doubleString, .singleString, .expansion:
            return .string
        case .section:
            return .heading
        case .setting, .parameter, .pascalKeyword, .userKeyword:
            return .keyword
        }
    }
}

struct InnoState: Equatable, Sendable {
    enum Scope: Equatable, Sendable {
        case configuration
        case pascal
        case messages
    }

    enum Mode: Equatable, Sendable {
        case plain
        case identifier
        case section
        case directive
        case expansion
        case comment
        case doubleString
        case singleString
        case pascalCurly
        case pascalRound
        case pascalLine
    }

    var scope = Scope.configuration
    var mode = Mode.plain
    var name: [UInt8] = []
}

struct InnoScanner: NativeRowLexer {
    static let identifier = "inno"
    static let initial = InnoState()
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var state: InnoState
    private var bytes: [UInt8] = []
    private var styles: [InnoStyle] = []
    private var cursor = 0
    private var segmentStart = 0
    private var leadingWhitespace = true

    /// 业务作用：固定分节、设置、参数、指令、Pascal 和自定义六组词表与原生样式。
    /// 参数说明:
    /// - language: 来源窗口实际采用的 Inno Setup 定义。
    /// - deadline: 词表验证和真实正文分析的共同截止。
    /// 返回：全部词表与数字样式有效时提供规则，否则为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1", "type2", "type3", "type4"],
            styleIDs: 0...12,
            comparisonBytes: 1_048_576,
            deadline: deadline
        )
    }

    /// 业务作用：对已确定的完整原字节区间分类，保留 Pascal 注释和上一个原生名称。
    /// 参数说明:
    /// - bytes: 完整物理行或已确认的指令行组。
    /// - bodyEnd: 最后一物理行结束符之前的原字节边界。
    /// - initial: 同一原文上一段的已确认范围状态。
    /// - rules: 本次分析绑定的六组词表与样式。
    /// - budget: 规则查询和完整分类共用的额度。
    /// 返回：当前区间的全部类别及继续状态；边界、截止或额度失效时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: InnoState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [InnoStyle], ending: InnoState) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        var scanner = Self(rules: rules, budget: budget, state: initial)
        try scanner.append(bytes)
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：预处理名称尚未结束时继续到下一物理行，再一次发布此前全部原始行的样式。
    /// 参数说明:
    /// - tree: 此次呈现对应的完整不可变正文。
    /// - start: 当前完整物理行的真实起点。
    /// - initial: 同源上一段获得的 Pascal、消息或设置区状态。
    /// - rules: 已固定的六组词表及样式。
    /// - budget: 物理行读取、字节处理和完整发布的共享额度。
    /// 返回：从物理行首开始的完整连续范围；行组超过 1 MiB、起点无效或取消时抛错。
    static func preparedRow(
        in tree: PieceTree,
        at start: Int,
        initial: InnoState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [InnoStyle], ending: InnoState) {
        var scanner = Self(rules: rules, budget: budget, state: initial)
        var end = start
        repeat {
            try scanner.budget.check()
            let row = tree.lineRange(tree.lineNumber(at: end))
            // 尚未确认的指令可能改变此前整段颜色，超量行组不能部分发布。
            guard row.lower == end, row.upper > end, row.upper - start <= 1_048_576 else {
                throw NateError.message("Inno Setup 高亮需要完整物理行首，且连续指令行最多 1 MiB。")
            }
            try scanner.append(tree.bytes(in: row))
            end = row.upper
        } while end < tree.byteCount && scanner.state.mode == .directive
        budget = scanner.budget
        return (ByteRange(start, end), scanner.bytes, scanner.styles, scanner.state)
    }

    /// 业务作用：扩展实际指令行组时继续同一词元，使此前字节仍可获得最后确认的类别。
    /// 参数说明:
    /// - chunk: 紧接当前已读范围的同源完整物理行。
    /// 返回：已确认类别全部写在候选数组，预算失效时抛错。
    private mutating func append(_ chunk: [UInt8]) throws {
        bytes.append(contentsOf: chunk)
        styles.append(contentsOf: repeatElement(.plain, count: chunk.count))
        while cursor < bytes.count {
            try budget.consume()
            try step()
            cursor += 1
        }
    }

    /// 业务作用：按实际行首、设置区及先前字面状态识别下一原字节。
    /// 参数说明: 无。
    /// 返回：当前字节和已闭合词元获得确认类别，超出共享工作量时抛错。
    private mutating func step() throws {
        let byte = bytes[cursor]
        let previous = adjacent(cursor - 1)
        let next = adjacent(cursor + 1)
        let atEnding = byte == 10 || byte == 13
        let blank = Self.isBlank(byte)
        let atStart = previous == 0 || previous == 10 || (previous == 13 && byte != 10)
        leadingWhitespace = atStart || (leadingWhitespace && Self.isBlank(previous))

        if state.mode == .identifier, !Self.isName(byte) {
            try finishName()
            state.mode = .plain
        }
        else if state.mode == .directive, blank || atEnding, Self.isLetter(previous) {
            if try rules.contains(state.name[...], in: 3, budget: &budget) {
                try paint(.directive, end: cursor)
            }
            state.mode = .plain
        }

        switch state.mode {
        case .plain:
            beginToken(byte, previous: previous, next: next)
        case .identifier:
            state.name.append(Self.lowercase(byte))
        case .section:
            try advanceSection(byte)
        case .directive:
            if Self.isLetter(byte) {
                if previous == 35 || Self.isBlank(previous) {
                    state.name.removeAll(keepingCapacity: true)
                }
                state.name.append(Self.lowercase(byte))
            }
        case .expansion:
            if byte == 125 {
                try paint(.expansion, end: cursor + 1)
                state.mode = .plain
            }
            else if atEnding {
                state.mode = .plain
            }
        case .doubleString, .singleString:
            if !atEnding {
                styles[cursor] = state.mode == .doubleString ? .doubleString : .singleString
            }
            if atEnding || byte == (state.mode == .doubleString ? 34 : 39) {
                state.mode = .plain
            }
        case .comment, .pascalLine:
            if atEnding {
                state.mode = .plain
            }
            else {
                styles[cursor] = state.mode == .comment ? .comment : .pascalComment
            }
        case .pascalCurly, .pascalRound:
            styles[cursor] = .pascalComment
            if state.mode == .pascalCurly ? byte == 125 : (byte == 41 && previous == 42) {
                state.mode = .plain
            }
        }
    }

    /// 业务作用：按实际代码区、消息区与语法前缀建立词元，Pascal 注释不与配置展开共用资格。
    /// 参数说明:
    /// - byte: 当前可开始新词元的原始字节。
    /// - previous: 紧邻的前一个原始字节。
    /// - next: 紧邻的后一个原始字节。
    /// 返回：建立确定的新类别或保留普通正文。
    private mutating func beginToken(_ byte: UInt8, previous: UInt8, next: UInt8) {
        if state.scope != .pascal, byte == 59, leadingWhitespace {
            state.mode = .comment
            styles[cursor] = .comment
        }
        else if byte == 91, leadingWhitespace {
            segmentStart = cursor
            state.name.removeAll(keepingCapacity: true)
            state.mode = .section
        }
        else if byte == 35, leadingWhitespace {
            segmentStart = cursor
            state.mode = .directive
        }
        else if state.scope != .pascal, byte == 123, previous != 123, next != 123 {
            segmentStart = cursor
            state.mode = .expansion
        }
        else if state.scope == .pascal,
            byte == 123 || (byte == 40 && next == 42) || (byte == 47 && next == 47)
        {
            switch byte {
            case 123:
                state.mode = .pascalCurly
            case 40:
                state.mode = .pascalRound
            default:
                state.mode = .pascalLine
            }
            styles[cursor] = .pascalComment
        }
        else if state.scope != .messages, byte == 34 || byte == 39 {
            state.mode = byte == 34 ? .doubleString : .singleString
            styles[cursor] = byte == 34 ? .doubleString : .singleString
        }
        else if state.scope != .messages, Self.isLetter(byte) || byte == 95 {
            segmentStart = cursor
            state.name = [Self.lowercase(byte)]
            state.mode = .identifier
        }
    }

    /// 业务作用：完整且已配置的分节标识才能改变后续 Pascal、消息或安装配置的解释方式。
    /// 参数说明:
    /// - byte: 当前分节中的实际原字节。
    /// 返回：取得真实闭合并通过词表验证时发布分节颜色并交换语境，超出额度时抛错。
    private mutating func advanceSection(_ byte: UInt8) throws {
        if byte == 93 {
            state.mode = .plain
            guard try rules.contains(state.name[...], in: 0, budget: &budget) else {
                return
            }
            try paint(.section, end: cursor + 1)
            let name = String(decoding: state.name, as: UTF8.self)
            // 只在已知的完整分节边界更新后续词法权限；未识别分节保留原语境。
            switch name {
            case "code":
                state.scope = .pascal
            case "messages", "custommessages":
                state.scope = .messages
            default:
                state.scope = .configuration
            }
        }
        else if Self.isName(byte) {
            state.name.append(Self.lowercase(byte))
        }
        else {
            state.mode = .plain
        }
    }

    /// 业务作用：设置与参数须取得真实后继分隔符；Pascal 名称和自定义组使用各自定义。
    /// 参数说明: 无。
    /// 返回：只为符合当前位置及完整词表的名称着色，额度失效时抛错。
    private mutating func finishName() throws {
        if state.scope == .pascal {
            if try rules.contains(state.name[...], in: 4, budget: &budget) {
                try paint(.pascalKeyword, end: cursor)
            }
            return
        }
        let lookahead = try settingSeparator()
        if lookahead == 61, try rules.contains(state.name[...], in: 1, budget: &budget) {
            try paint(.setting, end: cursor)
        }
        else if lookahead == 58, try rules.contains(state.name[...], in: 2, budget: &budget) {
            try paint(.parameter, end: cursor)
        }
        else if try rules.contains(state.name[...], in: 5, budget: &budget) {
            try paint(.userKeyword, end: cursor)
        }
    }

    /// 业务作用：只有紧随名称且同一物理行内的真实分隔符可赋予配置字段样式。
    /// 参数说明: 无。
    /// 返回：跳过水平空白后的实际字节；到末尾时为零，超出额度时抛错。
    private mutating func settingSeparator() throws -> UInt8 {
        var offset = cursor
        while offset < bytes.count, Self.isBlank(bytes[offset]) {
            try budget.consume()
            offset += 1
        }
        return adjacent(offset)
    }

    /// 业务作用：取得完整名称、分节或结束标记后，统一发布整个词元的既定样式。
    /// 参数说明:
    /// - style: 根据实际定位取得的词元类别。
    /// - end: 此词元的完整原字节结束位置。
    /// 返回：更新已确认范围，额度不足时中止全部行组。
    private mutating func paint(_ style: InnoStyle, end: Int) throws {
        for offset in segmentStart..<end {
            try budget.consume()
            styles[offset] = style
        }
    }

    /// 业务作用：读取完整范围中的直接相邻字节，物理结束后的虚构字节不会形成实际标记。
    /// 参数说明:
    /// - offset: 当前已读行组中的候选位置。
    /// 返回：边界内为原始内容，边界外为零。
    private func adjacent(_ offset: Int) -> UInt8 {
        bytes.indices.contains(offset) ? bytes[offset] : 0
    }

    /// 业务作用：限定可参与字段分隔及前导位置判断的水平空白。
    /// 参数说明:
    /// - byte: 实际原始字节。
    /// 返回：ASCII 空格或真实 Tab 时为真。
    private static func isBlank(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9
    }

    /// 业务作用：只让原生 ASCII 字母进入预处理名称。
    /// 参数说明:
    /// - byte: 实际原始字节。
    /// 返回：ASCII 大写或小写字母时为真。
    private static func isLetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// 业务作用：识别安装脚本名称可连续使用的字母、数字和下划线。
    /// 参数说明:
    /// - byte: 实际原始字节。
    /// 返回：字节可延续词元时为真。
    private static func isName(_ byte: UInt8) -> Bool {
        isLetter(byte) || (48...57).contains(byte) || byte == 95
    }

    /// 业务作用：用原生一致的 ASCII 小写拼写查找安装脚本各组名称。
    /// 参数说明:
    /// - byte: 已确认参加词表比较的字节。
    /// 返回：ASCII 大写映射为小写，其它字节保持原值。
    private static func lowercase(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }
}
