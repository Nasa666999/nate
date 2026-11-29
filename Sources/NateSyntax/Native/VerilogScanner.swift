import NateCore

struct VerilogScanner: NativeRowLexer {
    static let identifier = "verilog"
    static let initial = VerilogState()
    static let readsBackslashContinuations = true
    private static let groups: [VerilogStyle] = [.keyword, .secondaryKeyword, .systemTask, .user]
    private static let protected = Array("protected".utf8)
    private static let endProtected = Array("endprotected".utf8)

    private var text: VerilogSource
    private let rules: NativeOrderedWordRules
    private var state: VerilogState
    private var budget: ANSILexingBudget
    private var styles: [VerilogStyle]
    private var segment = 0

    /// 业务作用：固定 Verilog 原生关键字、系统任务、用户名称与文档注释词表的顺序。
    /// 参数说明:
    /// - language: 当前文档实际的 Verilog 语言定义。
    /// - deadline: 资源验证与全部着色共用的截止。
    /// 返回：资源及全部定义的样式完整时提供规则，否则为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        guard let styles = language.lexicalStyles, (19...24).allSatisfy({ styles[String($0)] != nil }) else {
            return nil
        }
        return NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1", "type2", "type3"],
            styleIDs: 0...12,
            deadline: deadline
        )
    }

    /// 业务作用：沿真实续行组解释 Verilog 样式，字面、指令和注释只用同一固定原文确认。
    /// 参数说明:
    /// - bytes: 包含原始换行字符的物理行或连续行组。
    /// - bodyEnd: 最后一个物理行真正的正文终点。
    /// - initial: 上个同源行组的实证词法状态。
    /// - rules: 当前已通过验证的原生规则。
    /// - budget: 读取、分类与样式输出共享的额度。
    /// 返回：完整原字节样式和后继状态，工作配额或边界失效时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: VerilogState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [VerilogStyle], ending: VerilogState) {
        var scanner = Self(
            text: try VerilogSource(bytes: bytes, bodyEnd: bodyEnd),
            rules: rules,
            state: initial,
            budget: budget,
            styles: Array(repeating: .plain, count: bytes.count)
        )
        try scanner.classify()
        try scanner.setStyle(scanner.state.style)
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：推进实际 Verilog 源读头，在代码、注释、保护态及原生续行之间转换。
    /// 参数说明: 无。
    /// 返回：将所有原字节分类。共同预算失效时抛错，未完成分析不交付。
    private mutating func classify() throws {
        while text.hasCurrent {
            try budget.consume()
            if state.resumesToken {
                state.resumesToken = false
                try beginToken()
                finishStep()
                continue
            }
            if text.isAtRowStart {
                if state.style == .string {
                    // 行首切断已发布字面范围，当前不完整字面不会向更早的普通行泄漏。
                    try setStyle(.string)
                }
                if state.style == .preprocessor && !state.continued {
                    try setStyle(.plain)
                }
            }
            if text.isAtBodyEnd {
                state.escapedName = false
            }
            let current = text.scalars
            if current.current == 92 && text.cursor + 1 >= text.bodyEnd {
                // 续行来自真实反斜杠及物理分隔符。两处原字节以同一个词法片段继续处理。
                text.advance()
                if text.scalars.current == 13 && text.scalars.next == 10 {
                    text.advance()
                }
                state.continued = true
                text.advance()
                text.advance()
                continue
            }
            if state.style == .commentKeyword && !VerilogCharacters.continuesName(current.current) {
                let word = text.bytes[segment..<min(text.cursor, text.bytes.count)]
                if try !rules.contains(word, in: 4, budget: &budget) {
                    state.style = state.commentStyle
                }
                try setStyle(state.commentStyle)
            }
            try terminateToken(current.current, following: current.next)
            if text.hasCurrent {
                try beginToken()
                finishStep()
            }
            else if state.style == .plain && !text.includesFileEnd {
                // 某些闭合操作已推进到下一行开头。新的读头先完成同一个词法步骤再进入通常行首处理。
                state.resumesToken = true
            }
        }
    }

    /// 业务作用：处理现有词元的边界和跨行延续，决定当前标量是否仍处于注释或字面中。
    /// 参数说明:
    /// - value: 当前真实标量。
    /// - next: 真正紧随的下一个标量。
    /// 返回：更新原生模式、读头与样式；配额不足时抛错。
    private mutating func terminateToken(_ value: UInt32, following next: UInt32) throws {
        switch state.style {
        case .operation:
            try setStyle(.plain)
        case .number:
            if !VerilogCharacters.continuesName(value) && value != 63 {
                try setStyle(.plain)
            }
        case .identifier:
            if !state.escapedName && !VerilogCharacters.continuesName(value) {
                try finishName()
            }
        case .preprocessor:
            if !VerilogCharacters.continuesName(value) || text.isAtBodyEnd {
                try setStyle(.plain)
            }
        case .blockComment:
            if value == 42 && next == 47 {
                text.advance()
                try consumeAndSet(.plain)
            }
            else if VerilogCharacters.startsName(value) {
                state.commentStyle = .blockComment
                try setStyle(.commentKeyword)
            }
        case .lineComment, .documentation:
            if text.isAtRowStart {
                try setStyle(.plain)
            }
            else if VerilogCharacters.startsName(value) {
                state.commentStyle = state.style
                try setStyle(.commentKeyword)
            }
        case .string:
            if value == 92 && (next == 34 || next == 39 || next == 92) {
                text.advance()
            }
            else if value == 34 {
                try consumeAndSet(.plain)
            }
            else if text.isAtBodyEnd {
                state.style = .unterminatedString
                if value == 13 && next == 10 {
                    text.advance()
                }
                try consumeAndSet(.plain)
            }
        default:
            break
        }
    }

    /// 业务作用：按已确认的真实名称和端口连接上下文分配首个匹配的颜色组。
    /// 参数说明: 无。
    /// 返回：完成该名称的原始字节区间与下一个原生状态；工作额度不足时抛错。
    private mutating func finishName() throws {
        if state.afterDot {
            state.afterDot = false
        }
        else {
            let word = text.bytes[segment..<min(text.cursor, text.bytes.count)]
            for index in Self.groups.indices {
                if try rules.contains(word, in: index, budget: &budget) {
                    state.style = Self.groups[index]
                    break
                }
            }
        }
        try setStyle(.plain)
    }

    /// 业务作用：按代码上下文确认词元起点，保护区中文字保持作为不透明原文。
    /// 参数说明: 无。
    /// 返回：从真实读头开启恰当样式，未证明的保护区正文保持默认状态。
    private mutating func beginToken() throws {
        guard state.style == .plain, text.hasCurrent else {
            return
        }
        let current = text.scalars
        let value = current.current
        let next = current.next
        if value == 96 {
            try beginDirective()
        }
        else if !state.protectedRegion {
            if VerilogCharacters.isDigit(value) || value == 39
                || (value == 46 && VerilogCharacters.isDigit(next))
            {
                try setStyle(.number)
            }
            else if VerilogCharacters.startsName(value) {
                try setStyle(.identifier)
            }
            else if value == 47 && next == 42 {
                try setStyle(.blockComment)
                text.advance()
            }
            else if value == 47 && next == 47 {
                try setStyle(text.matches([47, 47, 33]) ? .documentation : .lineComment)
            }
            else if value == 34 {
                try setStyle(.string)
            }
            else if value == 92 {
                state.escapedName = true
                try setStyle(.identifier)
            }
            else if VerilogCharacters.isOperation(value) {
                try setStyle(.operation)
                if value == 46 {
                    state.afterDot = true
                }
                else if value == 59 {
                    state.afterDot = false
                }
            }
        }
    }

    /// 业务作用：使用已确认的反引号及正文名称进入或离开 Verilog 保护段。
    /// 参数说明: 无。
    /// 返回：更新指令样式与保护段状态；已确认指令之前不改变后续普通代码的解释。
    private mutating func beginDirective() throws {
        try setStyle(.preprocessor)
        text.advance()
        while text.hasCurrent && (text.scalars.current == 32 || text.scalars.current == 9) {
            try budget.consume()
            text.advance()
        }
        if text.isAtBodyEnd {
            try setStyle(.plain)
        }
        else if text.matches(Self.protected) {
            // 只有真实指令能冻结后续结构解释，保留保护段中的文件原字节。
            state.protectedRegion = true
        }
        else if text.matches(Self.endProtected) {
            // 明确结束保护后恢复普通代码和字面识别。
            state.protectedRegion = false
        }
    }

    /// 业务作用：保留当前标量的原生类别并推进到下一个位置。
    /// 参数说明: 无。
    /// 返回：更新转义名称的实际空白边界及读头。
    private mutating func finishStep() {
        if state.escapedName && VerilogCharacters.isSpace(text.scalars.current) {
            state.escapedName = false
        }
        text.advance()
    }

    /// 业务作用：完整结算当前区间，再在同一读头切换新的原生类别。
    /// 参数说明:
    /// - style: 从当前原字节边界开始的新样式。
    /// 返回：所处理字节保留旧类别，共同工作额度耗尽时抛错。
    private mutating func setStyle(_ style: VerilogStyle) throws {
        let end = min(text.cursor, text.bytes.count)
        while segment < end {
            try budget.consume()
            styles[segment] = state.style
            segment += 1
        }
        state.style = style
    }

    /// 业务作用：让闭合标记留在它真正结束的分类内，再移动读头。
    /// 参数说明:
    /// - style: 在闭合标记之后启用的状态。
    /// 返回：推进源坐标并完成旧区间，工作额度失效时抛错。
    private mutating func consumeAndSet(_ style: VerilogStyle) throws {
        text.advance()
        try setStyle(style)
    }
}
