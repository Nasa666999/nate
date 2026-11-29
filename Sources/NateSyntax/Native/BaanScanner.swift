import NateCore

enum BaanStyle: UInt8, CaseIterable, NativeByteStyle {
    case plain = 0
    case comment = 1
    case documentation = 2
    case number = 3
    case keyword = 4
    case string = 5
    case preprocessor = 6
    case operation = 7
    case identifier = 8
    case brokenString = 9
    case builtin = 10
    case abbreviatedFunction = 11
    case subsection = 12
    case section = 13
    case predefinedVariable = 14
    case predefinedAttribute = 15
    case enumeration = 16
    case configured = 17
    case tableDefinition = 18
    case tableSQL = 19
    case libraryFunction = 20
    case domainName = 21
    case functionName = 22
    case objectName = 23
    case definitionName = 24

    /// 业务作用：保留全部原生颜色编号，同时把真实字面、注释和代码标点交给各自的作用域。
    /// 参数说明: 无。
    /// 返回：编辑器界面与独立结构分析使用的类别。
    var kind: SyntaxKind {
        switch self {
        case .comment, .documentation:
            return .comment
        case .string, .brokenString:
            return .string
        case .number:
            return .number
        case .operation:
            return .punctuation
        case .keyword, .preprocessor, .builtin, .abbreviatedFunction, .subsection, .section,
            .predefinedVariable, .predefinedAttribute, .enumeration, .configured:
            return .keyword
        default:
            return .text
        }
    }
}

struct BaanLexicalState: Equatable, Sendable {
    var style = BaanStyle.plain
    var carriedLine: BaanLineContext?
}

struct BaanLineContext: Equatable, Sendable {
    var domain = false
    var function = false
    var object = false
    var definition = false
    var ignoresQuote = false
    var hexadecimal = false
}

struct BaanScanner: NativeRowLexer {
    static let identifier = "baanc"
    static let initial = BaanLexicalState()
    private static let channels = [
        "instre1", "instre2", "type1", "type2", "type3", "type4", "type5", "type6", "type7",
    ]
    private static let operators = Set("#^&*()-+=|{}[]:;<>,/?!\"~\\".utf8)
    private static let tags: Set<String> = [
        "#context_off", "#context_on", "#define", "#elif", "#else", "#endif", "#ident", "#if", "#ifdef",
        "#ifndef",
        "#include", "#pragma", "#undef",
    ]
    private static let definitionTags: Set<String> = ["#define", "#undef", "#ifdef", "#if", "#ifndef"]
    private static let channelStyles: [BaanStyle] = [
        .keyword, .builtin, .abbreviatedFunction, .subsection, .section, .predefinedVariable,
        .predefinedAttribute, .enumeration, .configured,
    ]

    private let bytes: [UInt8]
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var styles: [BaanStyle]
    private var state: BaanLexicalState
    private var cursor = 0
    private var segment = 0
    private var lineEnd: Int
    private var firstVisible: Int?
    private var line: BaanLineContext
    private var advancedPastBrokenString = false

    /// 业务作用：将当前物理续行组与实际词法资源、真实首字节和先前作用域绑定。
    /// 参数说明:
    /// - bytes: 连续物理行组的完整原字节。
    /// - initial: 同一正文的上一段原生词法状态。
    /// - rules: 本次使用的完整九组词表。
    /// - budget: 所有词法步骤和显示交付的共同额度。
    /// 返回：能够区分原文件端和所有实际物理行尾的扫描器。
    private init(
        bytes: [UInt8],
        initial: BaanLexicalState,
        rules: NativeOrderedWordRules,
        budget: ANSILexingBudget
    ) {
        self.bytes = bytes
        self.rules = rules
        self.budget = budget
        state = initial
        line = initial.carriedLine ?? BaanLineContext()
        state.carriedLine = nil
        (lineEnd, firstVisible) = Self.physicalBounds(in: bytes, at: 0)
        styles = Array(repeating: .plain, count: bytes.count)
    }

    /// 业务作用：在用户选择的 BaanC 定义上完整确认关键词组、缩写和所有原生色号。
    /// 参数说明:
    /// - language: 当前选中且与正文相关的语言设置。
    /// - deadline: 规则准备与后继分析共用的截止。
    /// 返回：九组规则齐全且可安全绑定时提供实际词表。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: channels,
            styleIDs: BaanStyle.allCases.map { Int($0.rawValue) },
            comparisonBytes: 999,
            deadline: deadline
        )
    }

    /// 业务作用：从已验证的 BaanC 物理行原文保留各字节样式和可继续的文档作用域。
    /// 参数说明:
    /// - bytes: 当前有效的完整物理行或续行组。
    /// - bodyEnd: 最后一物理行的真实正文末端。
    /// - initial: 该行之前固定的原生状态。
    /// - rules: 当前语言的完整词表。
    /// - budget: 原字节扫描与结果交付共用的工作额度。
    /// 返回：完整样式及后继状态；输入或容量无效时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: BaanLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [BaanStyle], ending: BaanLexicalState) {
        try scan(
            bytes,
            bodyEnd: bodyEnd,
            initial: initial,
            rules: rules,
            atEOF: bodyEnd == bytes.count,
            budget: &budget
        )
    }

    /// 业务作用：先取得从真实行首延续的所有 ^ 字面行，全部结束证据就绪后才能发布先前字符串样式。
    /// 参数说明:
    /// - tree: 当前操作固定的完整源文本。
    /// - start: 当前合法物理行首的真实原字节位置。
    /// - initial: 来源最接近的已确认词法状态。
    /// - rules: 与当次分析绑定的完整 BaanC 规则。
    /// - budget: 源读取、词法和窗口交付共享的额度。
    /// 返回：连续原始范围与完整字节类别，跨度超过 1 MiB 时整份拒绝。
    static func preparedRow(
        in tree: PieceTree,
        at start: Int,
        initial: BaanLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [BaanStyle], ending: BaanLexicalState) {
        var end = start
        repeat {
            try budget.consume()
            let row = tree.lineRange(tree.lineNumber(at: end))
            // 先保证整组原字节同时可读，错误尾行可以重新确定先前未闭合字符串的全部归属。
            guard row.lower == end, row.upper > end, row.upper - start <= 1_048_576 else {
                throw NateError.message("BaanC 高亮要求完整物理行首，且连续行组最多 1 MiB。")
            }
            end = row.upper
        } while end < tree.byteCount && tree.byte(at: end) == 94
        let range = ByteRange(start, end)
        let body = tree.lineRange(tree.lineNumber(at: end - 1), includeEnding: false)
        let bytes = tree.bytes(in: range)
        let result = try scan(
            bytes,
            bodyEnd: body.upper - start,
            initial: initial,
            rules: rules,
            atEOF: end == tree.byteCount,
            budget: &budget
        )
        return (range, bytes, result.styles, result.ending)
    }

    /// 业务作用：真实文件末端可以终止数字、词表与字面，视口或连续组边界不能冒充文件末端。
    /// 参数说明:
    /// - bytes: 完整物理范围中的实际字节。
    /// - bodyEnd: 最后一物理行正文实际终点。
    /// - initial: 同一正文前序完整状态。
    /// - rules: 已确认的九组着色规则。
    /// - atEOF: 当前范围已经抵达真正的原文件末端。
    /// - budget: 所有原生词法步骤的共同额度。
    /// 返回：全部原字节类别与可继续的作用域。
    private static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: BaanLexicalState,
        rules: NativeOrderedWordRules,
        atEOF: Bool,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [BaanStyle], ending: BaanLexicalState) {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, initial: initial, rules: rules, budget: budget)
        let limit = bytes.count + (atEOF ? 1 : 0)
        while scanner.cursor < limit {
            try scanner.budget.consume()
            try scanner.step()
        }
        scanner.change(to: scanner.state.style)
        if scanner.advancedPastBrokenString {
            scanner.state.carriedLine = scanner.line
        }
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：先结算当前活动词元或保护段，再判断同一个原字节能否取得新词法身份。
    /// 参数说明: 无。
    /// 返回：推进原始读头并保持文档、字符串、标记和实际源码边界。
    private mutating func step() throws {
        while cursor > lineEnd, lineEnd < bytes.count {
            (lineEnd, firstVisible) = Self.physicalBounds(in: bytes, at: lineEnd + 1)
            if !advancedPastBrokenString {
                line = BaanLineContext()
            }
            advancedPastBrokenString = false
        }
        let current = scalar(at: cursor)
        let value = current.value
        let next = scalar(at: cursor + current.width).value
        switch state.style {
        case .number:
            if value == 32 || value == 9 || value == 13 || value == 10 || Self.isOperation(value) {
                change(to: .plain)
            }
            else if Self.numericPart(value, hexadecimal: line.hexadecimal) {
                cursor += current.width
                return
            }
            else {
                line.hexadecimal = false
                state.style = .identifier
                change(to: .plain)
            }
        case .identifier:
            if Self.isWord(value) {
                cursor += current.width
                return
            }
            try finishName(followedBy: value)
        case .operation:
            change(to: .plain)
        case .preprocessor:
            if Self.space(value) || Self.isOperation(value) {
                change(to: .plain)
            }
            else {
                cursor += current.width
                return
            }
        case .comment:
            if value == 10 || value == 13 {
                change(to: .plain)
            }
            else {
                cursor += current.width
                return
            }
        case .documentation:
            if matches("enddllusage") {
                cursor += 11
                change(to: .plain)
                return
            }
            if matches("endfunctionusage") {
                cursor += 16
                change(to: .plain)
                return
            }
            cursor += current.width
            return
        case .string:
            if value == 34 {
                cursor += current.width
                change(to: .plain)
            }
            else if cursor == lineEnd, next != 94 {
                state.style = .brokenString
                cursor += current.width
                change(to: .plain)
                // 原生扫描在结束错误字面时已进入下行，同行的声明和指令上下文因此继续到下一次行尾。
                advancedPastBrokenString = cursor <= bytes.count
            }
            else {
                cursor += current.width
            }
            return
        default:
            break
        }
        if Self.numberStart(value, next: next) {
            let sign = value == 43 || value == 45
            if value == 48 && next | 32 == 120
                || sign && next == 48 && (byte(at: cursor + 2) | 32 == 120)
            {
                line.hexadecimal = true
            }
            change(to: .number)
        }
        else if matches("dllusage") || matches("functionusage") {
            change(to: .documentation)
            cursor = max(cursor + current.width, lineEnd + 1)
            return
        }
        else if Self.digit(value) || Self.alpha(value) || value == 95 {
            change(to: .identifier)
        }
        else if value == 124 {
            change(to: .comment)
        }
        else if value == 34, !line.ignoresQuote {
            change(to: .string)
        }
        else if value == 35, cursor == firstVisible {
            try readPreprocessor()
            return
        }
        else if Self.isOperation(UInt32(UInt8(truncatingIfNeeded: value))) {
            change(to: .operation)
        }
        cursor += current.width
    }

    /// 业务作用：仅行首完整指令可以影响对象、定义名称和同行引号的着色。
    /// 参数说明: 无。
    /// 返回：保留指令或普通标识符的活动范围，并更新真实后继名称和引号角色。
    private mutating func readPreprocessor() throws {
        let start = cursor
        var end = start + 1
        var last = start
        while end < bytes.count {
            let next = scalar(at: end)
            if Self.space(next.value) || Self.isOperation(next.value) {
                break
            }
            try budget.consume()
            last = end
            end += next.width
        }
        // 原生指令用固定大小的 C 字符串比较，实际 NUL 终止其拼写，但依旧属于活动词元原字节。
        let naturalEnd = end == bytes.count && end <= lineEnd
        let prefix = bytes[start..<min(naturalEnd ? end : last, start + 999)]
        var letters = prefix.prefix { $0 != 0 }.map(Self.lower)
        if !naturalEnd, letters.count < 998 {
            let lastValue = UInt8(truncatingIfNeeded: scalar(at: last).value)
            if lastValue != 0 {
                letters.append(lastValue)
            }
        }
        let spelling = String(decoding: letters, as: UTF8.self)
        change(to: Self.tags.contains(spelling) ? .preprocessor : .identifier)
        cursor = end
        if spelling == "#include" || spelling == "#pragma" {
            line.object = true
            line.ignoresQuote = true
        }
        else if Self.definitionTags.contains(spelling) {
            line.definition = true
            line.ignoresQuote = false
        }
    }

    /// 业务作用：声明、九组有序词表和 BaanC 表名规则只在真正的完整名称终止时生效。
    /// 参数说明:
    /// - following: 原名称结束后的真实标量，可能为配置要求的冒号或圆括号。
    /// 返回：为已验证原词元分配其唯一真实类别，共同额度不足时抛错。
    private mutating func finishName(followedBy following: UInt32) throws {
        let lower = segment
        let upper = min(cursor, bytes.count)
        let raw = bytes[lower..<min(upper, lower + 999)].map(Self.lower)
        // 词表查找使用 NUL 之前的拼写，固定长度名称模板仍需核对真实有界字节。
        let token = raw.firstIndex(of: 0).map { Array(raw[..<$0]) } ?? raw
        let colon = following == 58 && upper - lower == token.count
        let style: BaanStyle
        if try rules.containsBaan(token, in: 0, followedByColon: colon, budget: &budget) {
            if token.elementsEqual("domain".utf8) {
                line.domain = true
            }
            else if token.elementsEqual("function".utf8) {
                line.function = true
            }
            style = .keyword
        }
        else if line.domain {
            style = .domainName
            line.domain = false
        }
        else if line.function {
            style = .functionName
            line.function = false
        }
        else if let configured = try configuredClass(for: token, followedBy: following) {
            style = configured
        }
        else if line.object {
            style = .objectName
            line.object = false
        }
        else if line.definition {
            style = .definitionName
            line.definition = false
        }
        else {
            style = BaanNames.classify(raw, count: upper - lower)
        }
        state.style = style
        change(to: .plain)
    }

    /// 业务作用：次级词表各自保留作用域，缩写的函数必须紧邻左括号才能具有函数身份。
    /// 参数说明:
    /// - token: 当前原字节已按实际 ASCII 规则转写的候选名称。
    /// - following: 完整名称紧邻的实际原标量。
    /// 返回：第一个有效组的原生类别，组内识别耗尽共同额度时抛错。
    private mutating func configuredClass(for token: [UInt8], followedBy following: UInt32) throws
        -> BaanStyle?
    {
        for group in Self.channelStyles.indices.dropFirst() {
            if try rules.containsBaan(token, in: group, followedByColon: following == 58, budget: &budget) {
                return group == 2 && following != 40 ? .identifier : Self.channelStyles[group]
            }
        }
        return nil
    }

    /// 业务作用：以完整 ASCII 前缀确认文档开始与结束，注释样式只覆盖实际标记字节。
    /// 参数说明:
    /// - word: 固定 BaanC 文档关键字。
    /// 返回：源原字节在当前读头以同样前缀开始时为真。
    private func matches(_ word: String) -> Bool {
        let end = cursor + word.utf8.count
        return end <= bytes.count && bytes[cursor..<end].map(Self.lower).elementsEqual(word.utf8)
    }

    /// 业务作用：把活动样式分配给先前已解释的原字节，状态更改只影响下一个真实范围。
    /// 参数说明:
    /// - style: 此范围结束后使用的下一个原生类别。
    /// 返回：先前的原字节全部得到已确认样式，虚拟结束位置没有可发布字节。
    private mutating func change(to style: BaanStyle) {
        let end = min(cursor, bytes.count)
        for index in segment..<end {
            styles[index] = state.style
        }
        segment = end
        state.style = style
    }

    /// 业务作用：在续行组内确定真实行结束及新预处理能否开始的位置，CRLF 仍是一个物理结束。
    /// 参数说明:
    /// - bytes: 当前完整续行组的原字节。
    /// - start: 该组内新的真实物理行首。
    /// 返回：物理行末处理位置和首个非空白原字节。
    private static func physicalBounds(in bytes: [UInt8], at start: Int) -> (Int, Int?) {
        let ending = bytes[start...].firstIndex { $0 == 10 || $0 == 13 } ?? bytes.count
        let last =
            ending + 1 < bytes.count && bytes[ending] == 13 && bytes[ending + 1] == 10
            ? ending + 1 : ending
        let visible = bytes[start..<ending].firstIndex {
            !space(UInt32($0))
        }
        return (last, visible)
    }

    /// 业务作用：按原生 ASCII 规则归一语法名称，资源原大小写仍保留其既定匹配语义。
    /// 参数说明:
    /// - value: 实际原候选字节。
    /// 返回：ASCII 大写对应小写，其它原字节保持。
    static func lower(_ value: UInt8) -> UInt8 {
        (65...90).contains(value) ? value + 32 : value
    }

    /// 业务作用：内置词元只使用已明确的 ASCII 字母范围。
    /// 参数说明:
    /// - value: 当前实际代码点。
    /// 返回：属于原生 ASCII 字母时为真。
    static func alpha(_ value: UInt32) -> Bool {
        (65...90).contains(value) || (97...122).contains(value)
    }

    /// 业务作用：数字首部或专用名称中的数字必须是原生词法接受的单字节十进制。
    /// 参数说明:
    /// - value: 当前实际代码点。
    /// 返回：ASCII 数字时为真。
    static func digit(_ value: UInt32) -> Bool {
        (48...57).contains(value)
    }

    /// 业务作用：词元是否结束采用原生空白集合，真实换行仍由物理行状态处理。
    /// 参数说明:
    /// - value: 当前实际代码点。
    /// 返回：属于原生 ASCII 空白时为真。
    static func space(_ value: UInt32) -> Bool {
        value == 32 || (9...13).contains(value)
    }

    /// 业务作用：明确识别代码运算符对数值、指令和正文的不同终止作用。
    /// 参数说明:
    /// - value: 待确认的实际代码点或原生单字节运算符候选。
    /// 返回：源标量属于 BaanC 原生算符时为真。
    private static func isOperation(_ value: UInt32) -> Bool {
        value < 128 && operators.contains(UInt8(value))
    }

    /// 业务作用：BaanC 名称中允许点号、下划线和美元符；配置的冒号只作为独立后继证据。
    /// 参数说明:
    /// - value: 当前实际代码点。
    /// 返回：原字节可以继续同一个实际标识符时为真。
    private static func isWord(_ value: UInt32) -> Bool {
        alpha(value) || digit(value) || value == 46 || value == 95 || value == 36
    }

    /// 业务作用：数字入口支持实际十进制、点首、小写或大写指数及带符号形式。
    /// 参数说明:
    /// - value: 当前候选起始标量。
    /// - next: 紧邻的完整实际后继。
    /// 返回：真实前缀符合原生起始规则时为真。
    private static func numberStart(_ value: UInt32, next: UInt32) -> Bool {
        digit(value) || value == 46 && digit(next)
            || (value == 45 || value == 43) && (digit(next) || next == 46)
            || (value | 32 == 101) && (digit(next) || next == 43 || next == 45)
    }

    /// 业务作用：已进入的数字沿本行实际进制及原生指数的允许字符延续。
    /// 参数说明:
    /// - value: 当前源字节解释出的实际标量。
    /// - hexadecimal: 此行扫描已经确认采用十六进制规则时为真。
    /// 返回：当前字符仍属于数字候选时为真。
    private static func numericPart(_ value: UInt32, hexadecimal: Bool) -> Bool {
        let lower = value | 32
        return digit(value) || value == 46 || lower == 101 || value == 43 || value == 45
            || hexadecimal && (lower == 120 || (97...102).contains(lower))
    }

    /// 业务作用：相邻字符查证允许检查原文件端，端点不会向正文写入虚构字节。
    /// 参数说明:
    /// - index: 请求的原字节位置。
    /// 返回：实际范围内原字节或结束哨兵。
    private func byte(at index: Int) -> UInt8 {
        bytes.indices.contains(index) ? bytes[index] : 0
    }

    /// 业务作用：标识符首尾和独立颜色投影共享完整 UTF-8 标量，不能用编码尾片改变代码类别。
    /// 参数说明:
    /// - start: 当前完整原标量的位置。
    /// 返回：实际代码点及原字节宽度，超出已确认文本时为单宽哨兵。
    private func scalar(at start: Int) -> (value: UInt32, width: Int) {
        let lead = byte(at: start)
        if lead < 128 {
            return (UInt32(lead), 1)
        }
        let width = lead >= 240 ? 4 : lead >= 224 ? 3 : 2
        var value = UInt32(lead & (0x7F >> width))
        for offset in 1..<width {
            value = value << 6 | UInt32(byte(at: start + offset) & 63)
        }
        return (value, width)
    }
}
