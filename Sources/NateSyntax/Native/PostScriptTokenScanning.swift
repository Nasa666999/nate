import NateCore

extension PostScriptScanner {
    /// 业务作用：先确认旧类别的原生结束，再在同一读头处理能够立即开始的下一类别。
    /// 参数说明: 无。
    /// 返回：推进一个完整词法步骤，继续保留尚未关闭的跨行字面。
    mutating func step() throws {
        let current = scalar(at: cursor)
        let next = scalar(at: cursor + current.width).value
        switch state.style {
        case .comment, .documentValue:
            if cursor == lineEnd {
                setStyle(.plain)
            }
        case .documentComment:
            if current.value == 58 {
                cursor += 1
                setStyle(cursor == lineEnd ? .plain : .documentValue)
            }
            else if cursor == lineEnd {
                setStyle(.plain)
            }
            else if current.value != 13, Self.isWhite(current.value) {
                state.style = .comment
            }
        case .number:
            finishOrExtendNumber(current.value, next: next)
        case .name, .instruction:
            if Self.isBoundary(current.value) {
                for group in 0..<5 {
                    if try rules.contains(bytes[segment..<cursor], in: group, budget: &budget) {
                        state.style = .instruction
                        break
                    }
                }
                setStyle(.plain)
            }
        case .literalName, .immediateName:
            if Self.isBoundary(current.value) {
                setStyle(.plain)
            }
        case .arrayDelimiter, .dictionaryDelimiter, .procedureDelimiter:
            setStyle(.plain)
        case .text:
            try finishOrExtendText(current.value)
        case .hex:
            if current.value == 62 {
                cursor += 1
                setStyle(.plain)
            }
            else if !Self.isDigit(current.value, radix: 16), !Self.isWhite(current.value) {
                markBadByte()
            }
        case .ascii85:
            if current.value == 126, next == 62 {
                cursor += 2
                setStyle(.plain)
            }
            else if !(33...117).contains(current.value), current.value != 122, !Self.isWhite(current.value) {
                markBadByte()
            }
        case .plain, .badStringByte:
            break
        }
        if state.style == .plain {
            startToken()
        }
        cursor += scalar(at: cursor).width
    }

    /// 业务作用：按真实读头处的单独标点、数字和行首证据选择 PostScript 新词元。
    /// 参数说明: 无。
    /// 返回：切换到经确认的类别，成对前缀从完整字面开始处连续着色。
    private mutating func startToken() {
        let first = scalar(at: cursor)
        let current = first.value
        let next = scalar(at: cursor + first.width).value
        switch current {
        case 91, 93:
            setStyle(.arrayDelimiter)
        case 123, 125:
            setStyle(.procedureDelimiter)
        case 47:
            setStyle(next == 47 ? .immediateName : .literalName)
            if next == 47 {
                cursor += 1
            }
        case 60:
            setStyle(next == 60 ? .dictionaryDelimiter : next == 126 ? .ascii85 : .hex)
            if next == 60 || next == 126 {
                cursor += 1
            }
        case 62 where next == 62:
            setStyle(.dictionaryDelimiter)
            cursor += 1
        case 62, 41:
            markBadByte()
        case 40:
            setStyle(.text)
            state.textDepth = 1
        case 37:
            startComment(next: next)
        default:
            if Self.isDigit(current) {
                startNumber(point: false, sign: false)
            }
            else if current == 43 || current == 45 || current == 46, Self.isDigit(next) {
                startNumber(point: current == 46, sign: current != 46)
            }
            else if current == 43 || current == 45, next == 46, Self.isDigit(scalar(at: cursor + 2).value) {
                startNumber(point: false, sign: true)
            }
            else if !Self.isWhite(current) {
                setStyle(.name)
            }
        }
    }

    /// 业务作用：文档结构注释只使用实际行首的双百分号及明确的值前缀。
    /// 参数说明:
    /// - next: 百分号之后的真实原标量。
    /// 返回：开始普通注释、文档结构键或延续值。
    private mutating func startComment(next: UInt32) {
        guard cursor == 0, next == 37 else {
            setStyle(.comment)
            return
        }
        setStyle(.documentComment)
        cursor += 1
        if scalar(at: cursor + 1).value == 43 {
            cursor += 2
            setStyle(.documentValue)
        }
    }

    /// 业务作用：在已确认数字首部重置进制、小数点、指数和符号证据。
    /// 参数说明:
    /// - point: 数字首部是否已消费独立的小数点。
    /// - sign: 已消费的首字符是否是正负符号。
    /// 返回：开启一个未决定后续进制或指数的数字。
    private mutating func startNumber(point: Bool, sign: Bool) {
        setStyle(.number)
        radix = 0
        hasPoint = point
        hasExponent = false
        hasSign = sign
    }

    /// 业务作用：在数字的真实边界结算类别，并按原生进制和指数规则接受或退回名称。
    /// 参数说明:
    /// - current: 待处理的完整原标量。
    /// - next: 同一正文的后继完整标量。
    /// 返回：继续数字，或把已读取的完整前缀保留为名称。
    private mutating func finishOrExtendNumber(_ current: UInt32, next: UInt32) {
        if Self.isBoundary(current) {
            let previous = cursor > 0 ? bytes[cursor - 1] : 0
            if radix == 0, previous == 43 || previous == 45 || previous == 69 || previous == 101 {
                state.style = .name
            }
            setStyle(.plain)
        }
        else if current == 35 {
            guard !hasPoint, !hasExponent, !hasSign, radix == 0 else {
                state.style = .name
                return
            }
            radix = bytes[segment..<cursor].prefix(3).reduce(0) { value, digit in
                value * 10 + Int(digit - 48)
            }
            if !(2...36).contains(radix) {
                state.style = .name
            }
        }
        else if (current == 69 || current == 101), radix == 0 {
            if hasExponent {
                state.style = .name
            }
            else {
                hasExponent = true
                if next == 43 || next == 45 {
                    cursor += 1
                }
            }
        }
        else if current == 46 {
            if hasPoint || hasExponent || radix != 0 {
                state.style = .name
            }
            else {
                hasPoint = true
            }
        }
        else if !Self.isDigit(current, radix: radix == 0 ? 10 : radix) {
            state.style = .name
        }
    }

    /// 业务作用：正确隔离括号文本内部的递归括号和转义，只有外层闭合后才重新识别代码。
    /// 参数说明:
    /// - current: 当前 Text 字面的完整原标量。
    /// 返回：保留真实字面层级，超出有界层级时整份拒绝。
    private mutating func finishOrExtendText(_ current: UInt32) throws {
        if current == 40 {
            guard state.textDepth < 65_536 else {
                throw NateError.message("PostScript 文本字面超过 65536 层。")
            }
            state.textDepth += 1
        }
        else if current == 41 {
            state.textDepth -= 1
            if state.textDepth == 0 {
                cursor += 1
                setStyle(.plain)
            }
        }
        else if current == 92 {
            cursor += 1
        }
    }
}
