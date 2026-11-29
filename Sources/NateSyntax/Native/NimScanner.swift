import NateCore

struct NimScanner: NativeRowLexer {
    private struct Row {
        let range: ByteRange
        let bytes: [UInt8]
        let styles: [NimStyle]
        let ending: NimLexicalState
        let pendingCharacter: Int?
    }

    static let identifier = "nim"
    static let initial = NimLexicalState()
    private static let maximumRowBytes = 1_048_576
    private static let functionOpenings: Set<String> = [
        "proc", "func", "macro", "method", "template", "iterator", "converter",
    ]
    private static let operators = Set("()[]{}:=;-\\/&%$!+<>|^?,.*~@".utf8)
    private let rules: NativeOrderedWordRules
    private let preceding: UInt32
    private var cursor: NimRowCursor
    private var state: NimLexicalState
    private var budget: ANSILexingBudget
    private var styles: [NimStyle]
    private var segment = 0

    /// 业务作用：固定当前 Nim 原生扫描使用的完整词表及实际数字样式。
    /// 参数说明:
    /// - language: 来源窗口选择的 Nim 定义。
    /// - deadline: 校验规则、原文和样式发布共用的截止。
    /// 返回：词表和有效样式齐全时提供本次配置。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1"],
            styleIDs: 0...16,
            comparisonBytes: 99,
            deadline: deadline
        )
    }

    /// 业务作用：物理行和文件末端分别提供终点证据，字面或词尾必须沿实际原文收束。
    /// 参数说明:
    /// - tree: 当前固定的完整 UTF-8 正文。
    /// - start: 已确认的物理行实际起点。
    /// - initial: 同一正文上一行留下的字面及注释状态。
    /// - rules: 当前完整词表和原生样式。
    /// - budget: 原文读取与分类共享的额度。
    /// 返回：完整一行或字符字面行组的原字节、样式与后继状态，容量或来源不成立时抛错。
    static func preparedRow(
        in tree: PieceTree,
        at start: Int,
        initial: NimLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [NimStyle], ending: NimLexicalState) {
        let first = try physicalRow(in: tree, at: start, initial: initial, rules: rules, budget: &budget)
        guard var pending = first.pendingCharacter, first.range.upper < tree.byteCount else {
            return (first.range, first.bytes, first.styles, first.ending)
        }
        var bytes = first.bytes
        var styles = first.styles
        var row = first
        repeat {
            let next = try physicalRow(
                in: tree,
                at: row.range.upper,
                initial: row.ending,
                rules: rules,
                maximumBytes: maximumRowBytes - bytes.count,
                budget: &budget
            )
            // 字符字面可跨行保留同一个开始端。后继确认缺少闭合符时，前序未定字节须和当前行一起标记。
            if next.styles.first == .unterminated {
                for index in pending..<styles.count {
                    try budget.consume()
                    styles[index] = .unterminated
                }
            }
            let previousCount = bytes.count
            bytes.append(contentsOf: next.bytes)
            styles.append(contentsOf: next.styles)
            row = next
            guard let open = next.pendingCharacter, next.range.upper < tree.byteCount else {
                break
            }
            if open != 0 {
                pending = previousCount + open
            }
        } while true
        try budget.check()
        return (ByteRange(start, row.range.upper), bytes, styles, row.ending)
    }

    /// 业务作用：读取单个物理行并保留尚需后继证据的字符字面起点。
    /// 参数说明:
    /// - tree: 当前固定的源正文。
    /// - start: 需要确认的物理行首原字节。
    /// - initial: 同一正文上一物理行的后继状态。
    /// - rules: 原生词表及样式。
    /// - maximumBytes: 当前物理行在连续行组中仍可读取的原字节额度。
    /// - budget: 读取、分类与发布共享的额度。
    /// 返回：单行原字节与样式，范围不完整或额度失效时抛错。
    private static func physicalRow(
        in tree: PieceTree,
        at start: Int,
        initial: NimLexicalState,
        rules: NativeOrderedWordRules,
        maximumBytes: Int = maximumRowBytes,
        budget: inout ANSILexingBudget
    ) throws -> Row {
        try budget.check()
        let line = tree.lineNumber(at: start)
        let range = tree.lineRange(line)
        // 先确认剩余额度再读取后继行，过长字面不会占用新缓冲或发布此前尚未确定的颜色。
        guard range.lower == start, range.upper > start, range.count <= maximumBytes else {
            throw NateError.message("Nim 原生着色需要完整物理行首，且单行或字符字面连续行组最多 1 MiB。")
        }
        let bytes = tree.bytes(in: range)
        let hasPhysicalEnd = tree.lineRange(line, includeEnding: false).upper < range.upper
        let result = try run(
            bytes,
            ending: hasPhysicalEnd,
            atDocumentEnd: range.upper == tree.byteCount,
            initial: initial,
            rules: rules,
            budget: &budget
        )
        return Row(
            range: range,
            bytes: bytes,
            styles: result.styles,
            ending: result.ending,
            pendingCharacter: result.pendingCharacter
        )
    }

    /// 业务作用：对已证单行原文执行同一 Nim 状态机，收束以实际字节范围为准。
    /// 参数说明:
    /// - bytes: 一条完整物理行的 UTF-8 原字节。
    /// - bodyEnd: 物理行尾之前的真实字节端点。
    /// - initial: 来源一致的上一物理行状态。
    /// - rules: 当前原生字形、词表及样式配置。
    /// - budget: 原始字节处理及发布的共同额度。
    /// 返回：完整样式和后继状态；非法端点或额度耗尽时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: NimLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [NimStyle], ending: NimLexicalState) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        let result = try run(
            bytes,
            ending: bodyEnd < bytes.count,
            atDocumentEnd: true,
            initial: initial,
            rules: rules,
            budget: &budget
        )
        return (result.styles, result.ending)
    }

    /// 业务作用：扫描完整物理行，并在全部状态确认后一次交付原样式。
    /// 参数说明:
    /// - bytes: 该行原始字节，含有实际物理行尾时一并读取。
    /// - ending: 本行是否以实际物理行尾结束。
    /// - atDocumentEnd: 紧接此范围后是否已到固定文件末端。
    /// - initial: 同源前序行的继续状态。
    /// - rules: 词表和全部数字样式。
    /// - budget: 本次行扫描和发布共用的工作额度。
    /// 返回：完整原生字节类别及后继状态；取消或超量时不发布部分结果。
    private static func run(
        _ bytes: [UInt8],
        ending: Bool,
        atDocumentEnd: Bool,
        initial: NimLexicalState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [NimStyle], ending: NimLexicalState, pendingCharacter: Int?) {
        var scanner = Self(
            rules: rules,
            preceding: initial.previous,
            cursor: NimRowCursor(
                bytes: bytes,
                ending: ending,
                atDocumentEnd: atDocumentEnd,
                previous: initial.previous
            ),
            state: initial,
            budget: budget,
            styles: Array(repeating: .plain, count: bytes.count)
        )
        while scanner.cursor.hasCurrent {
            if try !scanner.consumeContinuation() {
                try scanner.readContext()
                if scanner.cursor.hasCurrent, scanner.state.style == .plain {
                    try scanner.startContext()
                }
                if scanner.cursor.isLineEnd {
                    scanner.state.functionCandidate = false
                    scanner.state.rawString = false
                    scanner.state.rawIdentifier = false
                }
            }
            try scanner.cursor.forward(budget: &scanner.budget)
        }
        let pendingCharacter = scanner.state.style == .character ? scanner.segment : nil
        scanner.switchStyle(to: scanner.state.style)
        scanner.state.previous = scanner.cursor.previous
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.state, pendingCharacter)
    }

    /// 业务作用：只有允许转义的引号字面保留实际反斜杠和行尾后的状态。
    /// 参数说明: 无。
    /// 返回：消费了原反斜杠及完整物理行尾时为真，否则当前字节仍应正常扫描。
    private mutating func consumeContinuation() throws -> Bool {
        guard !state.rawString, state.style == .string || state.style == .character,
            cursor.scalar == 92, cursor.next == 10 || cursor.next == 13
        else {
            return false
        }
        // 原 CRLF 的两字节都属于同一个字面继续，不能在 CR 和 LF 之间切换语义。
        try cursor.forward(budget: &budget)
        if cursor.scalar == 13, cursor.next == 10 {
            try cursor.forward(budget: &budget)
        }
        return true
    }

    /// 业务作用：按当前已经确认的 Nim 词法范围处理真实关闭端、字面与嵌套注释。
    /// 参数说明: 无。
    /// 返回：推进当前状态及原字节范围，查询失败时抛错。
    private mutating func readContext() throws {
        switch state.style {
        case .operator:
            state.functionCandidate = false
            switchStyle(to: .plain)
        case .number:
            try readNumber()
        case .identifier:
            try readIdentifier()
        case .function, .backticks:
            if cursor.scalar == 96 {
                state.functionCandidate = false
                try closeLiteral()
            }
            else if cursor.isLineEnd {
                state.functionCandidate = false
                state.style = .unterminated
                try closeLiteral()
            }
        case .blockComment, .blockDocumentation:
            try readBlockComment()
        case .lineComment, .lineDocumentation:
            if cursor.offset == 0 || cursor.offset == cursor.bytes.count && cursor.ending {
                switchStyle(to: .plain)
            }
        case .string, .character:
            try readShortLiteral()
        case .tripleSingle:
            if cursor.matches([39, 39, 39]) {
                try cursor.forward(2, budget: &budget)
                try closeLiteral()
            }
        case .tripleDouble:
            if cursor.matches([34, 34, 34]) {
                while cursor.hasCurrent, cursor.scalar == 34 {
                    try cursor.forward(budget: &budget)
                }
                switchStyle(to: .plain)
            }
        default:
            break
        }
    }

    /// 业务作用：独立识别原始标识符、声明名称、数字、注释和引号开始端。
    /// 参数说明: 无。
    /// 返回：将已确认语法范围交给相应状态，真实多标量开始符作为整体消耗。
    private mutating func startContext() throws {
        let current = cursor.scalar
        if Self.digit(current) {
            try startNumber()
        }
        else if Self.word(current), current != 95, cursor.next == 34 {
            let rawStyle: NimStyle = cursor.matches([UInt8(current), 34, 34, 34]) ? .tripleDouble : .string
            state.rawString = true
            if current == 114 || current == 82 {
                switchStyle(to: rawStyle)
                try cursor.forward(rawStyle == .tripleDouble ? 3 : 1, budget: &budget)
            }
            else {
                state.rawIdentifier = true
                switchStyle(to: .identifier)
            }
        }
        else if current == 34 {
            state.rawString = false
            if cursor.matches([34, 34, 34]) {
                switchStyle(to: .tripleDouble)
                while cursor.hasCurrent, cursor.scalar == 34 {
                    try cursor.forward(budget: &budget)
                    if cursor.matches([34, 34, 34]) {
                        try cursor.forward(budget: &budget)
                        break
                    }
                }
            }
            else {
                switchStyle(to: .string)
            }
        }
        else if current == 39 {
            switchStyle(to: cursor.matches([39, 39, 39]) ? .tripleSingle : .character)
        }
        else if current == 96 {
            switchStyle(to: state.functionCandidate ? .function : .backticks)
        }
        else if Self.word(current) {
            switchStyle(to: .identifier)
        }
        else if current == 35 {
            if cursor.matches([35, 35, 91]) || cursor.matches([35, 91]) {
                state.depth += 1
                switchStyle(to: cursor.next == 35 ? .blockDocumentation : .blockComment)
                try cursor.forward(budget: &budget)
            }
            else {
                switchStyle(to: cursor.next == 35 ? .lineDocumentation : .lineComment)
            }
        }
        else {
            let symbol = UInt8(truncatingIfNeeded: current)
            if symbol == 0 || Self.operators.contains(symbol) {
                switchStyle(to: .operator)
            }
        }
    }

    /// 业务作用：使用原始拼写完成词表、子标识符和声明名称的分类。
    /// 参数说明: 无。
    /// 返回：完整发出当前原词。紧靠引号的普通原始字符串标识保留独立样式。
    private mutating func readIdentifier() throws {
        if !Self.word(cursor.scalar) {
            let original = cursor.bytes[segment..<min(cursor.offset, cursor.bytes.count)]
            let found = try rules.contains(original, in: 0, budget: &budget)
            let previous = segment == 0 ? preceding : UInt32(cursor.bytes[segment - 1])
            if state.functionCandidate {
                state.style = .function
            }
            else if found && previous != 46 {
                state.style = .keyword
            }
            let name = String(decoding: original.prefix(99), as: UTF8.self)
            state.functionCandidate = state.style == .keyword && Self.functionOpenings.contains(name)
            switchStyle(to: .plain)
        }
        if Self.word(cursor.scalar), cursor.scalar != 95, cursor.next == 34 {
            state.rawIdentifier = true
            try cursor.forward(budget: &budget)
            switchStyle(to: .plain)
        }
    }

    /// 业务作用：块注释只沿同类真实标记推进嵌套，外层关闭前不重新解释其中的原文。
    /// 参数说明: 无。
    /// 返回：更新嵌套深度和完整原生类别。
    private mutating func readBlockComment() throws {
        let document = state.style == .blockDocumentation
        if cursor.matches(document ? [93, 35, 35] : [93, 35]) {
            state.depth = max(0, state.depth - 1)
            try cursor.forward(document ? 2 : 1, budget: &budget)
            if state.depth == 0 {
                try closeLiteral()
            }
        }
        else if cursor.matches(document ? [35, 35, 91] : [35, 91]) {
            state.depth += 1
        }
    }

    /// 业务作用：同类引号及明确转义决定字面结束，缺少结束引号时只标记当前原生段落。
    /// 参数说明: 无。
    /// 返回：消费明确的转义或关闭端，否则保持原字面待后续确认。
    private mutating func readShortLiteral() throws {
        let character = state.style == .character
        let value = cursor.scalar
        if value == 92, character || !state.rawIdentifier && !state.rawString {
            if cursor.next == 34 || cursor.next == 39 || cursor.next == 92 {
                try cursor.forward(budget: &budget)
            }
        }
        else if !character, state.rawString, value == 34, cursor.next == 34 {
            try cursor.forward(budget: &budget)
        }
        else if value == (character ? 39 : 34) {
            try closeLiteral()
        }
        else if cursor.isLineEnd {
            state.style = .unterminated
            try closeLiteral()
        }
    }

    /// 业务作用：确认关闭符属于当前字面，剩余同行正文以普通词法重新开始。
    /// 参数说明: 无。
    /// 返回：完整消费关闭字节后发布原样式并回到普通状态。
    private mutating func closeLiteral() throws {
        try cursor.forward(budget: &budget)
        switchStyle(to: .plain)
    }

    /// 业务作用：结束此前已确认的真实原字节段，并切换继续扫描的语义。
    /// 参数说明:
    /// - style: 从当前原字节起使用的后继样式。
    /// 返回：已消费范围完整着色，文件末端哨兵不会产生样式字节。
    private mutating func switchStyle(to style: NimStyle) {
        let end = min(cursor.offset, styles.count)
        for byte in segment..<end {
            styles[byte] = state.style
        }
        segment = end
        state.style = style
    }

    /// 业务作用：普通标识符只沿 Nim 原生扫描器允许的 ASCII 名称字节继续。
    /// 参数说明:
    /// - value: 一个完整原 Unicode 标量。
    /// 返回：ASCII 字母、数字或下划线时为真。
    private static func word(_ value: UInt32) -> Bool {
        (65...90).contains(value) || (97...122).contains(value) || digit(value) || value == 95
    }

    /// 业务作用：数字字面仅由实际 ASCII 数字启动。
    /// 参数说明:
    /// - value: 一个完整原 Unicode 标量。
    /// 返回：十进制 ASCII 数字时为真。
    private static func digit(_ value: UInt32) -> Bool {
        (48...57).contains(value)
    }

    /// 业务作用：按开端证据固定数值的原始进制，后继检查沿同一候选判断错误样式。
    /// 参数说明: 无。
    /// 返回：建立数值样式，并为显式前缀消费适用的标量。
    private mutating func startNumber() throws {
        switchStyle(to: .number)
        state.number = .decimal
        state.decimalCount = 0
        if cursor.scalar == 48 {
            switch cursor.next {
            case 88, 120:
                state.number = .hexadecimal
            case 66, 98:
                state.number = .binary
            case 48...57, 111:
                state.number = .octal
            default:
                break
            }
            if state.number != .decimal {
                try cursor.forward(budget: &budget)
            }
        }
    }

    /// 业务作用：数值、类型后缀及点号共享实际原字节边界，保留非法进制候选的完整颜色。
    /// 参数说明: 无。
    /// 返回：确定当前数字范围或其点号边界，并更新已确认的进制或指数状态。
    private mutating func readNumber() throws {
        let current = cursor.scalar
        if current == 39 {
            if [73, 85, 70, 68, 105, 117, 102, 100].contains(cursor.next) {
                try cursor.forward(2, budget: &budget)
            }
        }
        else if current == 46 {
            if Self.digit(cursor.next) {
                try cursor.forward(budget: &budget)
            }
            else {
                switch state.number {
                case .binary, .octal, .exponent:
                    switchStyle(to: .operator)
                    return
                case .decimal:
                    state.decimalCount += 1
                    if state.decimalCount <= 1, cursor.next != 46, !Self.word(cursor.next) {
                        return
                    }
                case .hexadecimal:
                    state.decimalCount += 1
                    if state.decimalCount <= 1, Self.hexadecimal(cursor.next) {
                        return
                    }
                    switchStyle(to: .operator)
                    return
                case .invalid:
                    state.decimalCount += 1
                }
            }
        }
        else if current == 95 {
            if Self.digit(cursor.next) {
                try cursor.forward(budget: &budget)
            }
        }
        else if state.number == .decimal {
            if cursor.previous != 39, current == 101 || current == 69 {
                state.number = .exponent
                if cursor.next == 43 || cursor.next == 45 {
                    try cursor.forward(budget: &budget)
                }
                return
            }
            if Self.digit(current) {
                return
            }
        }
        else if state.number == .hexadecimal {
            if Self.hexadecimal(current) {
                return
            }
        }
        else if Self.digit(current) {
            if state.number != .exponent, !(state.number == .octal && current <= 55),
                !(state.number == .binary && current <= 49)
            {
                state.number = .invalid
            }
            return
        }
        state.style = state.number == .invalid ? .invalidNumber : .number
        switchStyle(to: .plain)
    }

    /// 业务作用：十六进制只使用真实的 ASCII 字母数字原字节。
    /// 参数说明:
    /// - value: 当前完整原 Unicode 标量。
    /// 返回：属于 ASCII 十六进制数字时为真。
    private static func hexadecimal(_ value: UInt32) -> Bool {
        digit(value) || (65...70).contains(value) || (97...102).contains(value)
    }
}
