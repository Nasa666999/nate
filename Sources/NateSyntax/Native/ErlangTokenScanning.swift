extension ErlangScanner {
    /// 业务作用：在普通 Erlang 语境中开始字面、注释、名称或数字，保留待判定类别的原起点。
    /// 参数说明: 无。
    /// 返回：当前位置可开始词元时提交新的活动范围。
    mutating func enter() {
        let active = scalar(at: cursor)
        let next = scalar(at: cursor + active.width).value
        switch active.value {
        case 34:
            setStyle(.string)
        case 36:
            setStyle(.character)
        case 37:
            comment = .comment
            commentLevelOpen = true
            phase = .comment
            setStyle(.comment)
        case 35:
            phase = .namePrefix(plain: .record, quoted: .quotedRecord)
            setStyle(.unresolved)
        case 63:
            phase = .namePrefix(plain: .macro, quoted: .quotedMacro)
            setStyle(.unresolved)
        case 39:
            phase = .quoted(.quotedAtom)
            setStyle(.unresolved)
        case 43, 45:
            if Self.digit(next) {
                radix = 0
                phase = .integer
                setStyle(.unresolved)
            }
            else if active.value == 45 {
                phase = .attribute
                setStyle(.unresolved)
            }
        case 48...57:
            radix = Int32(active.value - 48)
            phase = .integer
            setStyle(.unresolved)
        case 65...90, 95:
            setStyle(.variable)
        case 97...122:
            phase = .atom
            setStyle(.unresolved)
        default:
            if Self.operations.contains(active.value & 255) && active.value & 255 != 92 || active.value == 92
            {
                setStyle(.operation)
            }
        }
    }

    /// 业务作用：决定已取得类别的变量、字符串、字符和符号应在哪里结束。
    /// 参数说明: 无。
    /// 返回：保留合法延续状态，或在真实原字节端点完成当前词元。
    mutating func advanceFixedStyle() {
        let current = scalar(at: cursor).value
        switch style {
        case .variable:
            if !Self.word(current) {
                setStyle(.plain)
            }
        case .string:
            if current == 34, previous != 92 {
                advance()
                setStyle(.plain)
            }
        case .character:
            if previous == 92 || current != 92 {
                advance()
                setStyle(.plain)
            }
        case .operation:
            if previous == 46, [39, 42, 47, 92, 94].contains(current) {
                advance()
            }
            setStyle(.plain)
        default:
            break
        }
    }

    /// 业务作用：按文档注释、名称、属性和数字的各自语法结算暂定词元。
    /// 参数说明: 无。
    /// 返回：更新活动词元或提交完整原样式，超过额度时抛错。
    mutating func advanceCandidate() throws {
        let active = scalar(at: cursor)
        let current = active.value
        let next = scalar(at: cursor + active.width).value
        switch phase {
        case .idle:
            break
        case .comment:
            advanceComment()
        case .documentation(let macro):
            try advanceDocumentation(macro: macro)
        case .atom:
            try advanceAtom(current: current, next: next)
        case .node:
            if current == 64 {
                finish(.unresolved)
            }
            else if !Self.word(current) {
                finish(.node)
            }
        case .quoted(let result):
            if current == 64, result == .quotedAtom {
                phase = .quoted(.quotedNode)
            }
            else if current == 64, result == .quotedNode {
                finish(style)
            }
            else if current == 39, previous != 92 {
                advance()
                finish(result)
            }
        case .namePrefix(let plain, let quoted):
            if current == 39 {
                phase = .quoted(quoted)
            }
            else if plain == .record ? (97...122).contains(current) : Self.letter(current) {
                phase = .name(plain)
            }
            else {
                finish(.unresolved)
            }
        case .name(let result):
            if !Self.word(current) {
                finish(result)
            }
        case .integer, .based, .decimal, .exponent:
            advanceNumber(current: current, next: next)
        case .attribute:
            if !Self.word(current) {
                if try contains(in: 2) {
                    finish(.preprocessor)
                }
                else if try contains(in: 3) {
                    finish(.attribute)
                }
                else {
                    finish(.plain)
                }
            }
        }
    }

    /// 业务作用：使用实际分隔字符分别确认原子、函数、模块和内置名称，资源查询保留原大小写。
    /// 参数说明:
    /// - current: 当前真实标量。
    /// - next: 后续完整标量。
    /// 返回：必要时推进接收方名称或结束原子，词表预算不足时抛错。
    mutating func advanceAtom(current: UInt32, next: UInt32) throws {
        switch current {
        case 64:
            phase = .node
        case 58:
            if next == 32 {
                finish(.unresolved)
                return
            }
            advance()
            if Self.letter(next) || Self.digit(next) || next == 39 {
                style = .module
                setStyle(.module)
            }
            if next == 39 {
                phase = .quoted(.quotedAtom)
            }
        default:
            guard !Self.word(current) else {
                return
            }
            if try contains(in: 0) {
                finish(.keyword)
            }
            else if try contains(in: 1), !bytes[segment..<cursor].elementsEqual("erlang:".utf8) {
                finish(.builtIn)
            }
            else {
                finish(current == 40 || current == 47 ? .function : .atom)
            }
        }
    }

    /// 业务作用：用最多三个起始百分号判断注释归属，随后才识别实际文档标记。
    /// 参数说明: 无。
    /// 返回：推进注释级别、文档候选或收束真实物理行。
    mutating func advanceComment() {
        if commentLevelOpen, comment == .comment, scalar(at: cursor).value == 37 {
            comment = .functionComment
            style = comment
            advance()
        }
        if commentLevelOpen, comment == .functionComment, scalar(at: cursor).value == 37 {
            comment = .moduleComment
            style = comment
            advance()
        }
        commentLevelOpen = false
        let active = scalar(at: cursor)
        let next = scalar(at: cursor + active.width).value
        if comment != .comment, next == 64 {
            phase = .documentation(macro: active.value == 123)
            advance()
            setStyle(comment)
        }
        if cursor == bodyEnd {
            finish(comment)
        }
    }

    /// 业务作用：仅在已确认的文档注释中识别真实标记，并保留宏及普通说明的不同结束条件。
    /// 参数说明:
    /// - macro: 原注释标记前紧邻开花括号时为真。
    /// 返回：按完整原生词表确定样式与实际结束点，失去额度时抛错。
    mutating func advanceDocumentation(macro: Bool) throws {
        let current = scalar(at: cursor).value
        if !Self.letter(current), !Self.digit(current) {
            if macro, try contains(in: 5) {
                style = .documentationMacro
                let lineEnd = bodyEnd < bytes.count ? bytes.count - 1 : bytes.count
                while cursor < lineEnd, scalar(at: cursor).value != 125 {
                    try budget.consume()
                    advance()
                }
            }
            else if try contains(in: 4) {
                style = .documentation
            }
            setStyle(comment)
            phase = .comment
        }
        if cursor == bodyEnd {
            finish(comment)
        }
    }

    /// 业务作用：分别结算十进制、进制字面和科学记数法，保留缺字或无效进制的原生状态。
    /// 参数说明:
    /// - current: 已定位的完整标量。
    /// - next: 供小数点和指数符号取证的下一标量。
    /// 返回：推进数值阶段或在真实结束位置确定样式。
    mutating func advanceNumber(current: UInt32, next: UInt32) {
        let digit = Self.digit(current)
        let exponent = current == 69 || current == 101
        switch phase {
        case .integer:
            if digit {
                radix = radix &* 10 &+ Int32(current - 48)
            }
            else if current == 35 {
                if (2...36).contains(radix) {
                    phase = .based
                }
                else {
                    finish(.unresolved)
                }
            }
            else if current == 46, Self.digit(next) {
                phase = .decimal
            }
            else if exponent {
                exponentHasDigits = false
                phase = .exponent
            }
            else {
                finish(.number)
            }
        case .based:
            let value = digit ? Int(current) - 48 : Int(current | 32) - 97 + 10
            let standard = digit || Self.letter(current)
            if !standard || value >= Int(radix) {
                finish(standard ? .unresolved : .number)
            }
        case .decimal:
            if exponent {
                exponentHasDigits = false
                phase = .exponent
            }
            else if !digit {
                finish(.number)
            }
        case .exponent:
            if (current == 45 || current == 43), Self.digit(next) {
                advance()
            }
            else if digit {
                exponentHasDigits = true
            }
            else {
                finish(exponentHasDigits ? .number : .unresolved)
            }
        default:
            break
        }
    }
}
