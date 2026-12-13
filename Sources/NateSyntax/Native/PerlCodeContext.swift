struct PerlCodeContext: Equatable, Sendable {
    private enum Tail: Equatable {
        case other
        case operand
        case variableName
        case fileHandleName
        case printCommand
        case printPackageName
        case packageHandleQualifier
        case indirectHandle
        case bracedHandle
        case qualifiedName
        case methodName
        case coreName
        case coreQualifier
        case useKeyword
        case constantKeyword
        case constantName(String)
        case packageKeyword
        case packageName
        case subKeyword
        case subName
        case controlHead
        case loopHead
        case loopVariable
        case controlBody
        case statementStart
        case statementEnd
    }

    private struct MarkedBrace: Equatable {
        let depth: Int
        let endsStatement: Bool
    }

    private var tail: Tail = .statementStart
    private var parenthesisDepth = 0
    private var controlHeadDepths: [Int] = []
    private var braceDepth = 0
    private var markedBraces: [MarkedBrace] = []
    private var constants: Set<String> = []

    /// 业务作用：打印句柄与语句块的闭合允许后面开启引用正文，保留普通值花括号的左移语义。
    /// 参数说明: 无。
    /// 返回：最近的有效词元是打印句柄或语句块闭合时为真。
    var allowsHeredocAfterBrace: Bool {
        tail == .bracedHandle || tail == .statementEnd
    }

    /// 业务作用：打印命令与标量位于相邻物理行时，后续带引号正文仍可使用已确认的间接句柄。
    /// 参数说明: 无。
    /// 返回：最近的有效词元是打印命令的间接标量句柄时为真。
    var followsIndirectHandle: Bool {
        tail == .indirectHandle
    }

    /// 业务作用：限定符及变量前缀后的名称继续按代码读取，跨行时也不能取得引用操作符的身份。
    /// 参数说明:
    /// - separated: 当前词元与前一词元之间有空白或物理行边界时为真。
    /// 返回：当前位置可以尝试识别独立 Perl 引用操作符时为真。
    func allowsQuoteOperator(separated: Bool) -> Bool {
        if tail == .packageHandleQualifier {
            // 打印命令后的包名句柄结束于空白；紧接 :: 的名称仍属于同一限定名称。
            return separated
        }
        return tail != .qualifiedName && tail != .methodName && tail != .coreQualifier
            && tail != .variableName && tail != .fileHandleName
            && tail != .subKeyword && tail != .packageKeyword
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
                case .printPackageName: tail = .packageHandleQualifier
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
            if tail == .loopHead {
                tail = .loopVariable
            }
            else {
                tail = tail == .printCommand && separated ? .fileHandleName : .variableName
            }
        case 37:
            // 已有左操作数时，百分号开启右侧表达式，不能占用下一行引用的名称。
            tail = continuesShift(quoteSeparated: true) ? .other : .variableName
        case 64:
            tail = .variableName
        case 40:
            parenthesisDepth += 1
            if tail == .controlHead || tail == .loopHead || tail == .subName,
                controlHeadDepths.count < 4096
            {
                controlHeadDepths.append(parenthesisDepth)
            }
            tail = .other
        case 41:
            if controlHeadDepths.last == parenthesisDepth {
                controlHeadDepths.removeLast()
                tail = .controlBody
            }
            else {
                tail = .operand
            }
            parenthesisDepth = max(0, parenthesisDepth - 1)
        case 93:
            tail = .operand
        case 59:
            tail = parenthesisDepth == 0 ? .statementStart : .other
        case 123:
            braceDepth += 1
            let endsStatement =
                tail == .controlBody || tail == .subName || tail == .packageName
                || tail == .statementStart || tail == .statementEnd
            // 稀疏记录有语法身份的开端；普通花括号仍推进深度，保持外层句柄和语句的配对。
            if tail == .printCommand || endsStatement, markedBraces.count < 4096 {
                markedBraces.append(MarkedBrace(depth: braceDepth, endsStatement: endsStatement))
            }
            tail = endsStatement ? .statementStart : .other
        case 125:
            if let mark = markedBraces.last, mark.depth == braceDepth {
                markedBraces.removeLast()
                tail = mark.endsStatement ? .statementEnd : .bracedHandle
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
                attachedToPrefix: start > 0 && [36, 37, 38, 58, 62, 64].contains(bytes[start - 1]),
                followedByQualifier: end + 1 < bytes.count && bytes[end] == 58 && bytes[end + 1] == 58
            )
        }
    }

    /// 业务作用：在已知词元边界区分变量、裸方法、已声明常量与可开启文件句柄的内置命令。
    /// 参数说明:
    /// - word: 当前完整名称的原字节。
    /// - attachedToPrefix: 名称紧随可能改变其解释的标点时为真。
    /// - followedByQualifier: 同一名称后直接接有双冒号时为真。
    /// 返回：更新续行状态，不查询或执行 Perl 代码。
    private mutating func consumeWord(
        _ word: ArraySlice<UInt8>,
        attachedToPrefix: Bool,
        followedByQualifier: Bool
    ) {
        switch tail {
        case .variableName, .methodName:
            tail = .operand
        case .fileHandleName:
            tail = .indirectHandle
        case .printCommand where followedByQualifier:
            tail = .printPackageName
        case .packageHandleQualifier where attachedToPrefix && followedByQualifier:
            tail = .printPackageName
        case .packageHandleQualifier where attachedToPrefix:
            tail = .other
        case .loopVariable:
            tail = .loopHead
        case .loopHead
        where word.elementsEqual("my".utf8) || word.elementsEqual("our".utf8)
            || word.elementsEqual("state".utf8):
            break
        case .qualifiedName:
            tail = .other
        case .useKeyword where word.elementsEqual("constant".utf8):
            tail = .constantKeyword
        case .constantKeyword where word.count <= 256:
            tail = .constantName(String(decoding: word, as: UTF8.self))
        case .packageKeyword:
            tail = .packageName
        case .subKeyword:
            tail = .subName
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
                if (2...8).contains(word.count), tail != .coreQualifier {
                    switch String(decoding: word, as: UTF8.self) {
                    case "if", "elsif", "unless", "while", "until", "given", "when":
                        tail = .controlHead
                        return
                    case "for", "foreach":
                        tail = .loopHead
                        return
                    case "else", "continue":
                        tail = .controlBody
                        return
                    case "BEGIN", "END", "CHECK", "INIT", "UNITCHECK":
                        tail = .controlBody
                        return
                    case "package":
                        tail = .packageKeyword
                        return
                    case "sub":
                        tail = .subKeyword
                        return
                    default:
                        break
                    }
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
