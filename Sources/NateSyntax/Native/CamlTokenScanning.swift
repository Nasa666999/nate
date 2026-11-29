extension CamlScanner {
    private static let signStarts = Set("!?~=<>@^|&+-*/$%()[]{};,:.#".utf8)
    private static let signContinues = Set("!$%&*+-./:<=>?@^|~".utf8)
    private static let signEnds = Set(")]};,'\"#".utf8)
    private static let inclusiveEnds = Set(")]};,".utf8)

    /// 业务作用：在当前完整标量上推进原生词法，决定原字节应随现有词元还是进入下一语境。
    /// 参数说明: 无。
    /// 返回：推进当前标量或在另一语境重验同一位置；超过工作额度时抛错。
    mutating func step() throws {
        let scalar = scalar(at: cursor)
        let current = scalar.value
        let next = self.scalar(at: cursor + scalar.width).value
        let previous = state.previous
        var transition: CamlStyle?
        var paintEnd = cursor
        var consumes = true
        var priorSubstitute: UInt32?
        switch state.style {
        case .plain, .extendedComment:
            (transition, priorSubstitute) = begin(current, next: next)
        case .identifier:
            if !Self.isWord(current), current != 39 {
                try classifyIdentifier()
                transition = .plain
                consumes = false
            }
        case .tag:
            if !Self.isWord(current), current != 39 {
                transition = .plain
                consumes = false
            }
        case .lineDirective:
            if !Self.isDigit(current) {
                transition = .plain
                consumes = false
            }
        case .operation:
            let terminal = Self.contains(current, in: Self.signEnds)
            let smlOperator = isSML && (current == 92 || current == 96)
            if Self.isWord(current) || Self.isSpace(current) || terminal
                || !isSML && current == 96 || !Self.contains(current, in: Self.signContinues) && !smlOperator
            {
                if terminal, Self.contains(current, in: Self.inclusiveEnds) {
                    if current == 41 && previous == 40 || current == 93 && previous == 91 {
                        state.style = .keyword
                    }
                    paintEnd += 1
                }
                else {
                    consumes = false
                }
                transition = .plain
            }
        case .number:
            if !continuesNumber(current, after: previous) {
                transition = .plain
                consumes = false
            }
        case .character where !isSML:
            if current == 92 {
                hasCharacterEscape = true
                if previous == 92 {
                    priorSubstitute = 32
                }
            }
            else if current == 39 && previous != 92 || cursor >= lastPhysicalPosition {
                transition = .plain
                if current == 39 {
                    paintEnd += 1
                }
                else {
                    state.style = .identifier
                }
            }
            else if !hasCharacterEscape, cursor - tokenStart >= 2 {
                // 只有完整闭引号或转义能确认字符字面，否则先保留类型变量的原始范围并重新判断当前字符。
                state.style = .identifier
                consumes = false
            }
        case .character, .string:
            if isSML, current == 92, previous != 92, Self.isSpace(next) {
                state.gapOrigin = state.style
                transition = .literalGap
            }
            else if current == 92, previous == 92 {
                priorSubstitute = 32
            }
            else if current == 34 && previous != 92 || isSML && cursor >= lastPhysicalPosition {
                transition = .plain
                if current == 34 {
                    paintEnd += 1
                }
            }
        case .literalGap:
            if current == 92 {
                // 间隔的结束转义交还此前真实字面，跨行字符仍采用字符样式。
                transition = state.gapOrigin
                paintEnd += 1
                priorSubstitute = 32
            }
        case .comment, .commentOne, .commentTwo, .commentThree:
            if current == 40, next == 42 {
                state.nesting += 1
                transition = CamlStyle(rawValue: state.style.rawValue + 1)
                advance()
                priorSubstitute = 32
            }
            else if current == 41, previous == 42 {
                if state.nesting > 0 {
                    state.nesting -= 1
                    transition = CamlStyle(rawValue: state.style.rawValue - 1)
                }
                else {
                    transition = .plain
                }
                paintEnd += 1
            }
        case .keyword, .secondary, .type:
            break
        }
        if let transition {
            paint(until: paintEnd)
            state.style = transition
        }
        if consumes {
            advance(as: priorSubstitute)
        }
    }

    /// 业务作用：从普通语境确认名称、字面或注释的真实开端，并消费同属开端的下一个标量。
    /// 参数说明:
    /// - current: 当前完整原标量。
    /// - next: 后续完整标量。
    /// 返回：可确认的新类别，以及可用于下一次续接的词法前驱占位。
    private mutating func begin(_ current: UInt32, next: UInt32) -> (CamlStyle?, UInt32?) {
        tokenStart = cursor
        if Self.startsWord(current) {
            return (.identifier, nil)
        }
        if !isSML, current == 96, Self.startsWord(next) {
            return (.tag, nil)
        }
        if !isSML, current == 35, Self.isDigit(next) {
            return (.lineDirective, nil)
        }
        if Self.isDigit(current) {
            numberBase = 10
            if current == 48 {
                acceptBase(startingWith: next)
            }
            return (.number, nil)
        }
        if !isSML, current == 39 {
            hasCharacterEscape = false
            return (.character, nil)
        }
        if isSML, current == 35, next == 34 {
            advance()
            return (.character, nil)
        }
        if current == 34 {
            return (.string, nil)
        }
        if current == 40, next == 42 {
            advance()
            return (.comment, 32)
        }
        if Self.contains(current, in: Self.signStarts) || isSML && (current == 92 || current == 96) {
            return (.operation, nil)
        }
        return (nil, nil)
    }

    /// 业务作用：解释已经确定的前导零和实际方言词表允许的进制标记。
    /// 参数说明:
    /// - next: 紧邻数字零的实际原标量。
    /// 返回：固定有效进制，并消费确实属于该字面的标记。
    private mutating func acceptBase(startingWith next: UInt32) {
        var marker = next
        if isSML, marker == 119 {
            advance()
            marker = scalar(at: cursor + 1).value
        }
        if marker == 120 || !isSML && marker == 88 {
            numberBase = 16
        }
        else if !isSML, marker == 98 || marker == 66 {
            numberBase = 2
        }
        else if !isSML, marker == 111 || marker == 79 {
            numberBase = 8
        }
        else if marker == 0 {
            // 零标量仍然有真实原字节，不能通过它构造一个超出进制表的索引。
            numberBase = 0
        }
        else {
            return
        }
        advance()
    }

    /// 业务作用：根据当前进制、原有小数点和指数符号确认完整数字字面。
    /// 参数说明:
    /// - current: 当前完整原标量。
    /// - previous: 已确定属于该数字的前驱。
    /// 返回：当前字符仍可归入原生数字字面时为真。
    private func continuesNumber(_ current: UInt32, after previous: UInt32) -> Bool {
        let previousDigit = Self.isDigit(previous, base: numberBase)
        let underscore = !isSML && previous == 95
        if Self.isDigit(current, base: numberBase) || !isSML && current == 95 {
            return true
        }
        if !isSML, [76, 108, 110].contains(current), underscore || previousDigit {
            return true
        }
        guard numberBase == 10 else {
            return false
        }
        if current == 46, underscore || previousDigit {
            return true
        }
        if current == 69 || current == 101 {
            return previousDigit || underscore || !isSML && previous == 46
        }
        let sign = isSML ? current == 126 : current == 43 || current == 45
        return sign && (previous == 69 || previous == 101)
    }

    /// 业务作用：名称只有达到实际结束位置才获三组原生词表的分类。
    /// 参数说明: 无。
    /// 返回：确定该词的原生样式，超过共同查询额度时整体失败。
    private mutating func classifyIdentifier() throws {
        guard cursor - tokenStart < 24 else {
            return
        }
        let spelling = bytes[tokenStart..<min(cursor, bytes.count)]
        if spelling.count == 1, state.previous == 95 {
            state.style = .keyword
        }
        else if try rules.contains(spelling, in: 0, budget: &budget) {
            state.style = .keyword
        }
        else if try rules.contains(spelling, in: 1, budget: &budget) {
            state.style = .secondary
        }
        else if try rules.contains(spelling, in: 2, budget: &budget) {
            state.style = .type
        }
    }

    /// 业务作用：按原生窄字符符号表的实际比较语义匹配字符，包括真实 NUL。
    /// 参数说明:
    /// - value: 当前原始 Unicode 标量。
    /// - set: 本次可匹配的原生 ASCII 符号集合。
    /// 返回：原生符号表中具有该窄值时为真。
    private static func contains(_ value: UInt32, in set: Set<UInt8>) -> Bool {
        let byte = UInt8(truncatingIfNeeded: value)
        return byte == 0 || set.contains(byte)
    }
}
