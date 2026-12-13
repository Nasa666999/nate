struct PerlCodeContext: Equatable, Sendable {
    private enum Tail {
        case other
        case operand
        case variableName
        case fileHandleName
        case printCommand
        case indirectHandle
        case bracedHandle
        case qualifiedName
        case coreName
        case coreQualifier
    }

    private var tail: Tail = .other
    private var braceDepth = 0
    private var printHandleDepths: [Int] = []

    /// 业务作用：已配对的打印句柄允许开启后续引用正文，即使闭合与命令分处不同物理行。
    /// 参数说明: 无。
    /// 返回：最近的有效词元是打印命令的句柄闭合时为真。
    var followsBracedHandle: Bool {
        tail == .bracedHandle
    }

    /// 业务作用：限定符及变量前缀后的名称继续按代码读取，跨行时也不能取得引用操作符的身份。
    /// 参数说明: 无。
    /// 返回：当前位置可以尝试识别独立 Perl 引用操作符时为真。
    var allowsQuoteOperator: Bool {
        tail != .qualifiedName && tail != .coreQualifier && tail != .variableName && tail != .fileHandleName
    }

    /// 业务作用：当尖括号左侧没有本行代码时，沿最后确认的词元区分续接左移与引用正文。
    /// 参数说明:
    /// - quoteSeparated: 引号与两个尖括号之间存在水平空白时为真。
    /// 返回：前一行已有左操作数时为真；紧接引用定界符的间接文件句柄仍可开启正文。
    func continuesShift(quoteSeparated: Bool) -> Bool {
        tail == .operand || tail == .indirectHandle && quoteSeparated
    }

    /// 业务作用：沿已扫描的原始代码更新 Perl 续行语境，空白和注释不会改变上一词元的含义。
    /// 参数说明:
    /// - bytes: 当前物理片段的原字节。
    /// - start: 当前词元的起点。
    /// - end: 当前词元的排他终点。
    /// - token: 已确认的呈现词元；没有独立样式的源码仍按原字节更新状态。
    /// 返回：保留随后判断移位和文件句柄所需的词元状态。
    mutating func consume(in bytes: [UInt8], from start: Int, to end: Int, token: SyntaxToken?) {
        let first = bytes[start]
        if token?.kind == .comment || NativeBasicCharacters.isSpace(first) {
            return
        }
        if token?.kind == .string || token?.kind == .number || token?.nativeStyle == 12 {
            tail = .operand
            return
        }
        if end - start == 2 {
            let following = bytes[start + 1]
            if first == following, first == 43 || first == 45 {
                tail = tail == .operand || tail == .indirectHandle ? .operand : .other
                return
            }
            if first == 58, following == 58 {
                switch tail {
                case .operand: tail = .variableName
                case .indirectHandle: tail = .fileHandleName
                case .coreName: tail = .coreQualifier
                default: tail = .qualifiedName
                }
                return
            }
            if first == 45, following == 62 {
                tail = .qualifiedName
                return
            }
        }
        switch first {
        case 36:
            tail = tail == .printCommand ? .fileHandleName : .variableName
        case 37:
            // 已有左操作数时，百分号开启右侧表达式，不能占用下一行引用的名称。
            tail = continuesShift(quoteSeparated: true) ? .other : .variableName
        case 64:
            tail = .variableName
        case 41, 93:
            tail = .operand
        case 123:
            braceDepth += 1
            // 只保存有打印语义的开端，普通嵌套仍推进深度，以免内层闭合消费外层句柄。
            if tail == .printCommand, printHandleDepths.count < 4096 {
                printHandleDepths.append(braceDepth)
            }
            tail = .other
        case 125:
            if printHandleDepths.last == braceDepth {
                printHandleDepths.removeLast()
                tail = .bracedHandle
            }
            else {
                tail = .operand
            }
            braceDepth = max(0, braceDepth - 1)
        default:
            if SyntaxEngine.isWord(first), tail == .variableName || tail == .fileHandleName {
                tail = tail == .fileHandleName ? .indirectHandle : .operand
            }
            else if tail == .coreQualifier
                || tail != .qualifiedName
                    && (start == 0 || ![36, 37, 38, 58, 62, 64].contains(bytes[start - 1]))
            {
                let word = bytes[start..<end]
                // 仅依据已扫描的限定符识别内置命令，长名称的每段都只比较当前词元。
                if (3...6).contains(word.count),
                    word.elementsEqual("print".utf8) || word.elementsEqual("printf".utf8)
                        || word.elementsEqual("say".utf8)
                {
                    tail = .printCommand
                }
                else {
                    tail = word.elementsEqual("CORE".utf8) && tail != .coreQualifier ? .coreName : .other
                }
            }
            else {
                tail = .other
            }
        }
    }
}
