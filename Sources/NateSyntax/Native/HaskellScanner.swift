import NateCore

enum HaskellStyle: UInt8, CaseIterable, NativeByteStyle {
    case plain = 0
    case identifier = 1
    case keyword = 2
    case number = 3
    case string = 4
    case character = 5
    case className = 6
    case module = 7
    case constructor = 8
    case dataName = 9
    case importName = 10
    case operation = 11
    case instanceName = 12
    case lineComment = 13
    case blockComment = 14
    case nestedComment = 15
    case innerComment = 16
    case pragma = 17
    case preprocessor = 18
    case unfinishedLiteral = 19
    case reservedOperation = 20

    /// 业务作用：在原生编号与主题之外，为编辑器结构提供真实字面和注释身份。
    /// 参数说明: 无。
    /// 返回：表达式、运算、字面或注释对应的样式类别。
    var kind: SyntaxKind {
        switch self {
        case .keyword, .pragma, .preprocessor:
            return .keyword
        case .number:
            return .number
        case .string, .character, .unfinishedLiteral:
            return .string
        case .lineComment, .blockComment, .nestedComment, .innerComment:
            return .comment
        case .operation, .reservedOperation:
            return .punctuation
        default:
            return .text
        }
    }

    /// 业务作用：折叠扫描把块注释当作水平前导，把行注释留作独立的空白证据。
    /// 参数说明: 无。
    /// 返回：真实块注释的三个循环类别为真。
    var isBlockComment: Bool {
        (Self.blockComment.rawValue...Self.innerComment.rawValue).contains(rawValue)
    }
}

struct HaskellLexicalState: Equatable, Sendable {
    enum Words: Equatable, Sendable {
        case ordinary
        case importHead
        case importedModule
        case importAlias
        case moduleHead
        case foreignWords
        case typeHead
    }

    var style = HaskellStyle.plain
    var beforePreprocessor = HaskellStyle.plain
    var words = Words.ordinary
    var nesting = 0
    var insidePragma = false
}

struct HaskellScanner: NativeRowLexer {
    static let identifier = "haskell"
    static let initial = HaskellLexicalState()
    private static let operators = Set("!#$%&*+-./:<=>?@^|~\\".utf8)
    private static let punctuation = Set(",;()[]{}".utf8)
    private static let blockStart: [UInt8] = [123, 45]
    private static let blockEnd: [UInt8] = [45, 125]
    private static let pragmaStart: [UInt8] = [123, 45, 35]
    private static let pragmaEnd: [UInt8] = [35, 45, 125]

    let bytes: [UInt8]
    let ending: Int
    let rules: NativeOrderedWordRules
    var budget: ANSILexingBudget
    var state: HaskellLexicalState
    var styles: [HaskellStyle]
    var cursor = 0
    private var segment = 0
    private var numberBase = 10
    private var permitsDecimalPoint = true
    private var checksDashes = false
    private var continuedOperator = false

    /// 业务作用：固定一个物理行的原始字节、同源状态和实际应用的词表。
    /// 参数说明:
    /// - bytes: 当前完整物理行及真实结束符。
    /// - bodyEnd: 正文的实际结束位置。
    /// - initial: 同一来源上一行的词法结果。
    /// - rules: 当前语言完整的有序原生词表。
    /// - budget: 当前文档的共同分析额度。
    /// 返回：能够按实际行尾结算字面的扫描器。
    private init(
        bytes: [UInt8],
        bodyEnd: Int,
        initial: HaskellLexicalState,
        rules: NativeOrderedWordRules,
        budget: ANSILexingBudget
    ) {
        self.bytes = bytes
        ending = bodyEnd < bytes.count ? bytes.count - 1 : bytes.count
        self.rules = rules
        self.budget = budget
        state = initial
        styles = Array(repeating: .plain, count: bytes.count)
    }

    /// 业务作用：在同一语言定义下绑定三个原生词表、色号和可重复的匹配上限。
    /// 参数说明:
    /// - language: 当前明确选择的 Haskell 定义。
    /// - deadline: 此次规则和词法工作共用的截止。
    /// 返回：固定规则及其来源身份，缺少完整组或样式时为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1"],
            styleIDs: HaskellStyle.allCases.map { Int($0.rawValue) },
            deadline: deadline
        )
    }

    /// 业务作用：沿真实物理行传播 Haskell 词法，视口片段不作为字面或注释结束。
    /// 参数说明:
    /// - bytes: 当前物理行的完整原字节。
    /// - bodyEnd: 实际换行符之前的正文字节端点。
    /// - initial: 来自同一来源和词表的上一行状态。
    /// - rules: 此次选择的完整原生规则。
    /// - budget: 原始扫描和发布共用的额度。
    /// 返回：原字节对应的完整样式及后续物理行状态，容量不足时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: HaskellLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [HaskellStyle], ending: HaskellLexicalState) {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, bodyEnd: bodyEnd, initial: initial, rules: rules, budget: budget)
        let limit = bytes.count + (bodyEnd == bytes.count ? 1 : 0)
        while scanner.cursor < limit {
            try scanner.budget.consume()
            try scanner.step()
        }
        scanner.setStyle(scanner.state.style)
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：按真实行尾和保护上下文解释当前词法位置，控制预处理分支的作用范围。
    /// 参数说明: 无。
    /// 返回：消费一个词或推进状态；原生额度失效时抛错。
    private mutating func step() throws {
        let current = scalar()
        let next = scalar(at: cursor + current.width).value
        let value = current.value
        if state.style != .preprocessor {
            state.beforePreprocessor = state.style
        }

        if value == 92, next == 10 || next == 13, state.style == .string || state.style == .preprocessor {
            // 反斜线消耗实际的完整物理行尾，下一行可继续正文且不得回写此前的字面样式。
            cursor = bytes.count
            return
        }
        if cursor == 0, value == 35 {
            setStyle(.preprocessor)
            cursor += 1
            return
        }
        switch state.style {
        case .preprocessor:
            if cursor == ending {
                setStyle(state.beforePreprocessor)
            }
            cursor += current.width
        case .operation:
            try consumeOperator(startingWith: value, followedBy: next)
        case .identifier:
            try consumeWord(startingWith: value)
        case .string, .character:
            if cursor == ending {
                state.style = .unfinishedLiteral
                cursor += current.width
                setStyle(.plain)
            }
            else if value == (state.style == .string ? 34 : 39) {
                cursor += current.width
                try skipHashes(atMost: 1)
                setStyle(.plain)
            }
            else if value == 92 {
                cursor += current.width + scalar(at: cursor + current.width).width
            }
            else {
                cursor += current.width
            }
        case .number:
            try consumeNumber(value, followedBy: next)
        case .lineComment:
            consumeLineComment(value, width: current.width)
        case .blockComment, .nestedComment, .innerComment:
            try consumeBlockComment(width: current.width)
        case .pragma:
            consumePragma(value, width: current.width)
        default:
            startToken(value, followedBy: next, width: current.width)
        }
    }

    /// 业务作用：从无保护代码判定原始名称、运算符、注释和字面开端。
    /// 参数说明:
    /// - value: 当前完整源标量。
    /// - next: 同一行下一完整源标量。
    /// - width: 当前源标量占用的字节。
    /// 返回：推进原字节或切入可持续的词法状态。
    private mutating func startToken(_ value: UInt32, followedBy next: UInt32, width: Int) {
        if Self.isDigit(value, radix: 10) {
            state.words = .ordinary
            setStyle(.number)
            if value == 48, next == 88 || next == 120 || next == 79 || next == 111 {
                numberBase = next == 88 || next == 120 ? 16 : 8
                permitsDecimalPoint = false
                cursor += 2
            }
            else {
                numberBase = 10
                permitsDecimalPoint = true
                cursor += width
            }
        }
        else if matches(Self.pragmaStart) {
            setStyle(.pragma)
            state.insidePragma = true
            cursor += 3
        }
        else if value == 45, next == 45 {
            setStyle(.lineComment)
            checksDashes = true
            cursor += 2
        }
        else if matches(Self.blockStart) {
            setStyle(.blockComment)
            state.nesting = 1
            cursor += 2
        }
        else if value == 34 {
            setStyle(.string)
            cursor += width
        }
        else if value == 39 {
            state.words = .ordinary
            setStyle(.character)
            cursor += width
            startQuoteName()
        }
        else if Self.isOperator(value) {
            state.words = .ordinary
            setStyle(.operation)
        }
        else if value < 128, Self.punctuation.contains(UInt8(value)) {
            setStyle(.operation)
            cursor += width
            setStyle(.plain)
        }
        else if Self.isWordStart(value) {
            setStyle(.identifier)
        }
        else {
            cursor += width
        }
    }

    /// 业务作用：处理 Haskell 引用及提升名称，分辨普通字符字面和实际词元。
    /// 参数说明: 无。
    /// 返回：保留原引号字节所属的完整分类。
    private mutating func startQuoteName() {
        let current = scalar()
        let next = scalar(at: cursor + current.width).value
        if current.value == 39, Self.isWordStart(next) {
            cursor += current.width
            state.style = .identifier
        }
        else if next != 39 {
            if Self.isWordStart(current.value) {
                state.style = .identifier
            }
            else if current.value == 58 {
                continuedOperator = false
                state.style = .operation
            }
            else if current.value == 91 || current.value == 40 {
                state.style = .operation
                cursor += current.width
                setStyle(.plain)
            }
        }
    }

    /// 业务作用：只在同一真实数字的可用进制和续写规则内保持数字分类。
    /// 参数说明:
    /// - value: 当前候选数字标量。
    /// - next: 当前候选后面的真实标量。
    /// 返回：前进到首个不属于数字的字节，并保留可用的 MagicHash。
    private mutating func consumeNumber(_ value: UInt32, followedBy next: UInt32) throws {
        if cursor == ending {
            setStyle(.plain)
            cursor += 1
        }
        else if Self.isDigit(value, radix: numberBase) {
            cursor += 1
        }
        else if value == 46, permitsDecimalPoint, Self.isDigit(next, radix: numberBase) {
            cursor += 2
            permitsDecimalPoint = false
        }
        else if numberBase == 10, value == 69 || value == 101,
            Self.isDigit(next, radix: 10) || next == 43 || next == 45
        {
            cursor += next == 43 || next == 45 ? 2 : 1
        }
        else {
            try skipHashes(atMost: 2)
            setStyle(.plain)
        }
    }

    /// 业务作用：区分真实运算符、构造器运算符与最多九十九字节的保留名称。
    /// 参数说明:
    /// - current: 原运算符当前标量。
    /// - next: 其后的真实标量，用于确认独立双冒号。
    /// 返回：完整原运算符及主题类别；词表额度失效时拒绝结果。
    private mutating func consumeOperator(startingWith current: UInt32, followedBy next: UInt32) throws {
        let constructor =
            current == 58 && !continuedOperator
            && !(next == 58 && !Self.isOperator(UInt32(byte(at: cursor + 2))))
        continuedOperator = false
        var value = scalar()
        while Self.isOperator(value.value) {
            try budget.consume()
            cursor += value.width
            value = scalar()
        }
        let reserved = try rules.contains(bytes[segment..<min(cursor, bytes.count)], in: 2, budget: &budget)
        state.style = reserved ? .reservedOperation : constructor ? .constructor : .operation
        setStyle(.plain)
    }

    /// 业务作用：按真实名称边界解释模块限定、导入和外部接口词，保留原字节大小写。
    /// 参数说明:
    /// - current: 名称内首个真实标量，引用前导仍在相同词元内。
    /// 返回：确定完整名称的样式及下一实际语法模式。
    private mutating func consumeWord(startingWith current: UInt32) throws {
        var style: HaskellStyle = Self.isUpper(current) ? .constructor : .identifier
        cursor += scalar().width
        while cursor < bytes.count {
            try budget.consume()
            let value = scalar()
            if Self.isWord(value.value) {
                cursor += value.width
            }
            else if value.value == 46, style == .constructor {
                let next = scalar(at: cursor + value.width).value
                if Self.isWordStart(next) {
                    style = Self.isUpper(next) ? .constructor : .identifier
                    cursor += value.width
                }
                else if Self.isOperator(next) {
                    cursor += value.width
                    style = next == 58 ? .constructor : .operation
                    var operation = scalar()
                    while Self.isOperator(operation.value) {
                        try budget.consume()
                        cursor += operation.width
                        operation = scalar()
                    }
                    break
                }
                else {
                    break
                }
            }
            else {
                break
            }
        }
        try skipHashes(atMost: nil)
        let candidate = bytes[segment..<min(cursor, bytes.count)]
        let word = String(decoding: candidate.prefix(99), as: UTF8.self)
        var following = HaskellLexicalState.Words.ordinary
        if try rules.contains(candidate, in: 0, budget: &budget) {
            style = .keyword
        }
        else if style == .constructor {
            if state.words == .importHead || state.words == .importAlias {
                style = .module
                following = .importedModule
            }
            else if state.words == .moduleHead {
                style = .module
            }
        }
        else if state.words == .importHead, word == "qualified" || word == "safe" {
            style = .keyword
            following = .importHead
        }
        else if state.words == .importedModule, word == "as" || word == "hiding" {
            style = .keyword
            following = word == "as" ? .importAlias : .ordinary
        }
        else if state.words == .typeHead, word == "family" {
            style = .keyword
        }
        if state.words == .foreignWords, try rules.contains(candidate, in: 1, budget: &budget) {
            style = .keyword
            following = .foreignWords
        }
        switch word {
        case "import" where state.words != .foreignWords:
            following = .importHead
        case "module":
            following = .moduleHead
        case "foreign":
            following = .foreignWords
        case "type", "data":
            following = .typeHead
        default:
            break
        }
        state.style = style
        setStyle(.plain)
        state.words = following
    }

    /// 业务作用：仅把完整连字符序列和后继符号证明为运算符，注释后恢复真实外围。
    /// 参数说明:
    /// - value: 当前连续注释的真实源标量。
    /// - width: 当前源标量的字节宽度。
    /// 返回：结束行注释或保持原保护。
    private mutating func consumeLineComment(_ value: UInt32, width: Int) {
        if cursor == ending {
            setStyle(state.insidePragma ? .pragma : .plain)
            cursor += width
        }
        else if checksDashes, value != 45, !state.insidePragma {
            checksDashes = false
            if Self.isOperator(value) {
                continuedOperator = true
                state.style = .operation
            }
        }
        else {
            cursor += width
        }
    }

    /// 业务作用：保持三类块注释的实际嵌套及内部 pragma 归属，只有真实闭合端可解除保护。
    /// 参数说明:
    /// - width: 当前完整标量的字节宽度。
    /// 返回：消费真实块标记并恢复外围状态；注释嵌套容量不足时抛错。
    private mutating func consumeBlockComment(width: Int) throws {
        if matches(Self.blockStart) {
            // 栈容量不足时不能提前暴露深层注释中的源代码与折叠边界。
            guard state.nesting < 1_048_576 else {
                throw NateError.message("Haskell 块注释超过 1048576 层。")
            }
            setStyle(Self.blockStyle(for: state.nesting))
            cursor += 2
            state.nesting += 1
        }
        else if matches(Self.blockEnd) {
            cursor += 2
            state.nesting = max(0, state.nesting - 1)
            if state.nesting == 0 {
                setStyle(state.insidePragma ? .pragma : .plain)
            }
            else {
                setStyle(Self.blockStyle(for: state.nesting - 1))
            }
        }
        else {
            cursor += width
        }
    }

    /// 业务作用：保持 pragma 正文，允许其中的普通行注释和嵌套块注释按原生边界返回。
    /// 参数说明:
    /// - value: 当前 pragma 的实际标量。
    /// - width: 该标量的原字节宽度。
    /// 返回：推进 pragma 或将后续原文交给已确认的注释状态。
    private mutating func consumePragma(_ value: UInt32, width: Int) {
        if matches(Self.pragmaEnd) {
            cursor += 3
            setStyle(.plain)
            state.insidePragma = false
        }
        else if value == 45, byte(at: cursor + 1) == 45 {
            setStyle(.lineComment)
            cursor += 2
            checksDashes = false
        }
        else if matches(Self.blockStart) {
            setStyle(Self.blockStyle(for: state.nesting))
            cursor += 2
            state.nesting = 1
        }
        else {
            cursor += width
        }
    }

    /// 业务作用：以原生三色循环区分同一范围里的实际注释深度。
    /// 参数说明:
    /// - level: 当前注释开端之前已经存在的深度。
    /// 返回：对应实际注释层的原生编号。
    private static func blockStyle(for level: Int) -> HaskellStyle {
        HaskellStyle(rawValue: HaskellStyle.blockComment.rawValue + UInt8(level % 3)) ?? .blockComment
    }

    /// 业务作用：按真实词元的 MagicHash 限制消费后缀，绝不把相邻运算符并入已有字面。
    /// 参数说明:
    /// - limit: 当前类别允许的井号数量，无上限时为空。
    /// 返回：推进完整实际后缀，超过本次扫描的共同额度时抛错。
    private mutating func skipHashes(atMost limit: Int?) throws {
        let first = cursor
        while byte(at: cursor) == 35, limit.map({ cursor - first < $0 }) != false {
            try budget.consume()
            cursor += 1
        }
    }

    /// 业务作用：只有已消费的原始逻辑区间才能提交样式，虚拟行尾不进入编辑源。
    /// 参数说明:
    /// - style: 完成当前区间后开始采用的真实类别。
    /// 返回：完整写入先前范围，并保持后续证据独立。
    private mutating func setStyle(_ style: HaskellStyle) {
        let end = min(cursor, bytes.count)
        for index in segment..<end {
            styles[index] = state.style
        }
        segment = end
        state.style = style
    }

    /// 业务作用：在同一行的实际字节上匹配注释和 pragma 定界符。
    /// 参数说明:
    /// - marker: 需要完整出现的 ASCII 序列。
    /// 返回：当前物理行的原字节恰好匹配时为真。
    private func matches(_ marker: [UInt8]) -> Bool {
        cursor < bytes.count && bytes[cursor...].starts(with: marker)
    }

    /// 业务作用：安全读取实际坐标附近的一个原字节。
    /// 参数说明:
    /// - index: 当前物理行内偏移。
    /// 返回：已有原字节，文档外返回零值哨兵。
    private func byte(at index: Int) -> UInt8 {
        index < bytes.count ? bytes[index] : 0
    }

    /// 业务作用：按完整 UTF-8 字符定位候选词类，逐字节色号保持同一标量范围。
    /// 参数说明:
    /// - index: 显式读取的位置，默认采用当前读头。
    /// 返回：真实标量和值宽，文件末位置为一个零值哨兵。
    private func scalar(at index: Int? = nil) -> (value: UInt32, width: Int) {
        let index = index ?? cursor
        let first = byte(at: index)
        if first < 128 {
            return (UInt32(first), 1)
        }
        let width = first < 224 ? 2 : first < 240 ? 3 : 4
        var value = UInt32(first & (127 >> width))
        for offset in 1..<width {
            value = (value << 6) | UInt32(byte(at: index + offset) & 63)
        }
        return (value, width)
    }

    /// 业务作用：原生数值仅以 ASCII 数字及实际进制接受后继。
    /// 参数说明:
    /// - value: 待判断的源标量。
    /// - radix: 当前已解析的 8、10 或 16 进制。
    /// 返回：可成为该数字的一部分时为真。
    private static func isDigit(_ value: UInt32, radix: Int) -> Bool {
        if (48...57).contains(value) {
            return value - 48 < radix
        }
        return radix == 16 && ((65...70).contains(value) || (97...102).contains(value))
    }

    /// 业务作用：辨认构造器和模块需要的大写和 Unicode 标题字母。
    /// 参数说明:
    /// - value: 完整候选标量。
    /// 返回：真实大写词类为真。
    private static func isUpper(_ value: UInt32) -> Bool {
        value < 128 ? (65...90).contains(value) : HaskellCharacterClass.nonASCII(value) == .upperLetter
    }

    /// 业务作用：标识符必须从实际字母或下划线开始，不能借用数字和附标。
    /// 参数说明:
    /// - value: 完整候选标量。
    /// 返回：原生允许的名称开头为真。
    private static func isWordStart(_ value: UInt32) -> Bool {
        if value < 128 {
            return value == 95 || (65...90).contains(value) || (97...122).contains(value)
        }
        let category = HaskellCharacterClass.nonASCII(value)
        return category == .letter || category == .upperLetter
    }

    /// 业务作用：允许数字及撇号延续实际名称，避免提前提交短关键字。
    /// 参数说明:
    /// - value: 当前名称后实际标量。
    /// 返回：名称仍续接时为真。
    private static func isWord(_ value: UInt32) -> Bool {
        if value < 128 {
            return isWordStart(value) || value == 39 || (48...57).contains(value)
        }
        let category = HaskellCharacterClass.nonASCII(value)
        return category == .letter || category == .upperLetter || category == .number
    }

    /// 业务作用：只将 Haskell 支持的原始标点和 Unicode 符号声明为运算符。
    /// 参数说明:
    /// - value: 当前候选完整标量。
    /// 返回：可加入真实运算符词元时为真。
    private static func isOperator(_ value: UInt32) -> Bool {
        value < 128
            ? operators.contains(UInt8(value))
            : HaskellCharacterClass.nonASCII(value) == .symbol
    }
}
