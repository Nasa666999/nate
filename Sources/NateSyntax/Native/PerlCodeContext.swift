struct PerlCodeContext: Equatable, Sendable {
    private enum Tail: Equatable {
        case other
        case operand
        case variableName
        case fileHandleName
        case printCommand
        case indirectHandle
        case bracedHandle
        case qualifiedName
        case methodName
        case coreName
        case coreQualifier
        case useKeyword
        case constantKeyword
        case constantName(String)
    }

    private var tail: Tail = .other
    private var braceDepth = 0
    private var printHandleDepths: [Int] = []
    private var constants: Set<String> = []

    /// 业务作用：已配对的打印句柄允许开启后续引用正文，即使闭合与命令分处不同物理行。
    /// 参数说明: 无。
    /// 返回：最近的有效词元是打印命令的句柄闭合时为真。
    var followsBracedHandle: Bool {
        tail == .bracedHandle
    }

    /// 业务作用：打印命令与标量位于相邻物理行时，后续带引号正文仍可使用已确认的间接句柄。
    /// 参数说明: 无。
    /// 返回：最近的有效词元是打印命令的间接标量句柄时为真。
    var followsIndirectHandle: Bool {
        tail == .indirectHandle
    }

    /// 业务作用：限定符及变量前缀后的名称继续按代码读取，跨行时也不能取得引用操作符的身份。
    /// 参数说明: 无。
    /// 返回：当前位置可以尝试识别独立 Perl 引用操作符时为真。
    var allowsQuoteOperator: Bool {
        tail != .qualifiedName && tail != .methodName && tail != .coreQualifier
            && tail != .variableName && tail != .fileHandleName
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
                tail = .methodName
                return
            }
            if first == 61, following == 62 {
                // 只有完整的 use constant 名称及定界符才注册操作数，普通裸词不能借此吞掉引用正文。
                if case .constantName(let name) = tail, constants.count < 4096 {
                    constants.insert(name)
                }
                tail = .other
                return
            }
        }
        switch first {
        case 36:
            let separated = start == 0 || NativeBasicCharacters.isSpace(bytes[start - 1])
            tail = tail == .printCommand && separated ? .fileHandleName : .variableName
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
            if !SyntaxEngine.isWord(first) {
                tail = .other
                return
            }
            consumeWord(
                bytes[start..<end],
                attachedToPrefix: start > 0 && [36, 37, 38, 58, 62, 64].contains(bytes[start - 1])
            )
        }
    }

    /// 业务作用：在已知词元边界区分变量、裸方法、已声明常量与可开启文件句柄的内置命令。
    /// 参数说明:
    /// - word: 当前完整名称的原字节。
    /// - attachedToPrefix: 名称紧随可能改变其解释的标点时为真。
    /// 返回：更新续行状态，不查询或执行 Perl 代码。
    private mutating func consumeWord(_ word: ArraySlice<UInt8>, attachedToPrefix: Bool) {
        switch tail {
        case .variableName, .methodName:
            tail = .operand
        case .fileHandleName:
            tail = .indirectHandle
        case .qualifiedName:
            tail = .other
        case .useKeyword where word.elementsEqual("constant".utf8):
            tail = .constantKeyword
        case .constantKeyword where word.count <= 256:
            tail = .constantName(String(decoding: word, as: UTF8.self))
        default:
            // 仅比较本词元，已扫描的限定符决定名称能否取得内置命令的身份。
            if tail == .coreQualifier || !attachedToPrefix {
                if (3...6).contains(word.count),
                    word.elementsEqual("print".utf8) || word.elementsEqual("printf".utf8)
                        || word.elementsEqual("say".utf8)
                {
                    tail = .printCommand
                    return
                }
                if word.elementsEqual("CORE".utf8), tail != .coreQualifier {
                    tail = .coreName
                    return
                }
                if word.elementsEqual("use".utf8), tail != .coreQualifier {
                    tail = .useKeyword
                    return
                }
            }
            if !constants.isEmpty, word.count <= 256,
                constants.contains(String(decoding: word, as: UTF8.self))
            {
                tail = .operand
            }
            else {
                tail = .other
            }
        }
    }
}
