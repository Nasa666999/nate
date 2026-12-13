struct PerlCodeContext: Equatable, Sendable {
    private typealias Name = [UInt8]

    private enum Tail: Equatable {
        case other
        case operand
        case variableName
        case fileHandleName
        case printCommand
        case printArguments
        case indirectHandle
        case bareHandle
        case bracedHandle
        case namePrefix(Name?, forPrint: Bool)
        case qualifiedName(Name?, forPrint: Bool)
        case methodName
        case coreName
        case coreQualifier
        case useKeyword
        case constantKeyword
        case constantName(Name)
        case packageKeyword
        case packageName(Name?)
        case packageQualifier(Name?)
        case subKeyword
        case subName
        case subQualifier
        case subAttribute
        case subAttributeName
        case controlHead
        case loopHead
        case loopVariable
        case controlBody
        case labelName
        case statementStart
        case statementEnd
    }

    private struct MarkedBrace: Equatable {
        let depth: Int
        let endsStatement: Bool
    }

    private struct MarkedParenthesis: Equatable {
        let depth: Int
        let closing: Tail
    }

    private struct PackageScope: Equatable {
        let depth: Int
        let previous: Name?
    }

    private var tail: Tail = .statementStart
    private var parenthesisDepth = 0
    private var markedParentheses: [MarkedParenthesis] = []
    private var braceDepth = 0
    private var markedBraces: [MarkedBrace] = []
    private static let rootPackage = Name("main".utf8)
    private var currentPackage: Name? = Self.rootPackage
    private var packageScopes: [PackageScope] = []
    // Perl 的符号身份取决于原字节，包名和标识符都需保留组合字符的原写法。
    private var constants: Set<Name> = []

    /// 业务作用：确认可直接跟引用正文的语句块和打印句柄，保留普通值花括号的左移语义。
    /// 参数说明: 无。
    /// 返回：裸句柄、花括号句柄或语句块结束后为真。
    var allowsHeredocAfterPrefix: Bool {
        tail == .bracedHandle || tail == .bareHandle || tail == .statementEnd
    }

    /// 业务作用：在打印命令和它的实参列表开端保留文件句柄的语法资格。
    /// 参数说明: 无。
    /// 返回：最近词元是打印命令或该命令的首个左圆括号时为真。
    private var isPrintPrefix: Bool {
        tail == .printCommand || tail == .printArguments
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
        if case .qualifiedName(_, let forPrint) = tail {
            // 打印命令后的包名句柄结束于空白；紧接 :: 的名称仍属于同一限定名称。
            return forPrint && separated
        }
        if case .packageQualifier = tail {
            return false
        }
        return tail != .methodName && tail != .coreQualifier
            && tail != .variableName && tail != .fileHandleName
            && tail != .subKeyword && tail != .packageKeyword
            && tail != .subQualifier && tail != .subAttribute && tail != .subAttributeName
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
        if case .packageName = tail,
            token?.kind == .number || first == 46 && end < bytes.count && (48...57).contains(bytes[end])
        {
            return
        }
        if tail == .constantKeyword, token?.kind == .string, first == 39 || first == 34,
            (3...258).contains(end - start), bytes[end - 1] == first
        {
            let name = bytes[(start + 1)..<(end - 1)]
            // 只登记无需插值或转义求值的名称，确认胖逗号后才作为常量使用。
            if SyntaxEngine.isWord(bytes[start + 1]),
                name.allSatisfy({ SyntaxEngine.isWord($0) || (48...57).contains($0) })
            {
                tail = .constantName(Name(name))
                return
            }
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
                case .namePrefix(let name, let forPrint): tail = .qualifiedName(name, forPrint: forPrint)
                case .printCommand, .printArguments:
                    tail = .qualifiedName(Self.rootPackage, forPrint: true)
                case .packageKeyword: tail = .packageQualifier(Self.rootPackage)
                case .packageName(let name): tail = .packageQualifier(name)
                case .coreName: tail = .coreQualifier
                case .subKeyword, .subName: tail = .subQualifier
                case .other, .statementStart, .statementEnd:
                    tail = .qualifiedName(Self.rootPackage, forPrint: false)
                default:
                    tail = .qualifiedName(nil, forPrint: false)
                }
                return
            }
            if first == 45, following == 62 {
                tail = .methodName
                return
            }
            if first == 61, following == 62 {
                // 只有完整的 use constant 名称及定界符才注册操作数，普通裸词不能借此吞掉引用正文。
                if case .constantName(let name) = tail, let currentPackage, constants.count < 4096 {
                    constants.insert(currentPackage + [58, 58] + name)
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
            else if tail == .printArguments || tail == .printCommand && separated {
                tail = .fileHandleName
            }
            else {
                tail = .variableName
            }
        case 37:
            // 已有左操作数时，百分号开启右侧表达式，不能占用下一行引用的名称。
            tail = continuesShift(quoteSeparated: true) ? .other : .variableName
        case 64:
            tail = .variableName
        case 40:
            parenthesisDepth += 1
            let closing: Tail?
            switch tail {
            case .controlHead, .loopHead:
                closing = .controlBody
            case .subName, .subAttributeName:
                closing = tail
            default:
                closing = nil
            }
            // 返回命名声明时保留其身份，属性仍可延续到真正的函数体。
            if let closing, markedParentheses.count < 4096 {
                markedParentheses.append(MarkedParenthesis(depth: parenthesisDepth, closing: closing))
            }
            tail = tail == .printCommand ? .printArguments : .other
        case 41:
            if let mark = markedParentheses.last, mark.depth == parenthesisDepth {
                markedParentheses.removeLast()
                tail = mark.closing
            }
            else {
                tail = .operand
            }
            parenthesisDepth = max(0, parenthesisDepth - 1)
        case 93:
            tail = .operand
        case 58:
            switch tail {
            case .subName, .subAttributeName:
                tail = .subAttribute
            case .labelName:
                tail = .statementStart
            default:
                tail = .other
            }
        case 59:
            if case .packageName(let name) = tail {
                selectPackage(name)
            }
            tail = parenthesisDepth == 0 ? .statementStart : .other
        case 123:
            braceDepth += 1
            let endsStatement: Bool
            if case .packageName(let name) = tail {
                selectPackage(name)
                endsStatement = true
            }
            else {
                endsStatement =
                    tail == .controlBody || tail == .subName || tail == .subAttributeName
                    || tail == .statementStart
                    || tail == .statementEnd
            }
            // 稀疏记录有语法身份的开端；普通花括号仍推进深度，保持外层句柄和语句的配对。
            if isPrintPrefix || endsStatement, markedBraces.count < 4096 {
                markedBraces.append(MarkedBrace(depth: braceDepth, endsStatement: endsStatement))
            }
            tail = endsStatement ? .statementStart : .other
        case 125:
            // 包声明只作用于所属块；退出后，裸常量应查询外层的包。
            if let scope = packageScopes.last, scope.depth == braceDepth {
                currentPackage = scope.previous
                packageScopes.removeLast()
            }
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
            if tail == .statementStart || tail == .statementEnd {
                // 标签和冒号属于同一物理行，双冒号和表达式里的冒号仍使用各自的语义。
                var separator = end
                while separator < bytes.count, bytes[separator] == 32 || bytes[separator] == 9 {
                    separator += 1
                }
                if separator < bytes.count, bytes[separator] == 58,
                    separator + 1 == bytes.count || bytes[separator + 1] != 58
                {
                    tail = .labelName
                    return
                }
            }
            consumeWord(
                bytes[start..<end],
                attachedToPrefix: start > 0 && [36, 37, 38, 58, 62, 64].contains(bytes[start - 1]),
                followedByQualifier: end + 1 < bytes.count && bytes[end] == 58 && bytes[end + 1] == 58
            )
        }
    }

    /// 业务作用：在完整包声明的边界切换常量作用域，并为离开花括号保留外层包。
    /// 参数说明:
    /// - name: 已识别的包名；超出名称预算时为空。
    /// 返回：切换当前包，同一深度的多次声明仍恢复到进入该块时的包。
    private mutating func selectPackage(_ name: Name?) {
        if braceDepth > 0, packageScopes.last?.depth != braceDepth {
            // 只保存首次进入该深度时的包，后续同层声明共用这一还原点。
            guard packageScopes.count < 4096 else {
                return
            }
            packageScopes.append(PackageScope(depth: braceDepth, previous: currentPackage))
        }
        currentPackage = name
    }

    /// 业务作用：拼接已扫描的限定名，限制保存名称所需的空间和逐词元处理时间。
    /// 参数说明:
    /// - word: 紧接限定符的名称成分。
    /// - prefix: 已确认的左侧包名；为空时表示限定链不完整或超出预算。
    /// - isPackage: 当前名称是包时，折叠显式的根包前缀。
    /// 返回：完整且未超预算的名称；无法确认时为空，后续成分不单独当作完整包名。
    private static func qualifiedName(
        _ word: ArraySlice<UInt8>,
        after prefix: Name?,
        isPackage: Bool
    ) -> Name? {
        if isPackage, prefix == Self.rootPackage {
            return word.count <= 256 ? Name(word) : nil
        }
        let limit = isPackage ? 256 : 514
        guard let prefix, prefix.count + 2 + word.count <= limit else {
            return nil
        }
        return prefix + [58, 58] + word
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
        case _ where isPrintPrefix && followedByQualifier:
            let name = word.count <= 256 ? Name(word) : nil
            tail = .namePrefix(name, forPrint: true)
        case .qualifiedName(let prefix, let forPrint) where !forPrint || attachedToPrefix:
            let name = Self.qualifiedName(word, after: prefix, isPackage: followedByQualifier)
            if followedByQualifier {
                tail = .namePrefix(name, forPrint: forPrint)
            }
            else if let name, constants.contains(name) {
                tail = .operand
            }
            else if forPrint, let last = word.last, (48...57).contains(last) {
                tail = .bareHandle
            }
            else {
                tail = .other
            }
        case .loopVariable:
            tail = .loopHead
        case .loopHead
        where word.elementsEqual("my".utf8) || word.elementsEqual("our".utf8)
            || word.elementsEqual("state".utf8):
            break
        case .useKeyword where word.elementsEqual("constant".utf8):
            tail = .constantKeyword
        case .constantKeyword where word.count <= 256:
            tail = .constantName(Name(word))
        case .packageKeyword:
            let name = word.count <= 256 ? Name(word) : nil
            tail = .packageName(name)
        case .packageQualifier(let prefix):
            tail = .packageName(Self.qualifiedName(word, after: prefix, isPackage: true))
        case .packageName
        where word.first == 118 && word.count > 1 && word.dropFirst().allSatisfy({ (48...57).contains($0) }):
            break
        case .subKeyword, .subQualifier:
            tail = .subName
        case .subAttribute, .subAttributeName:
            tail = .subAttributeName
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
            if followedByQualifier {
                let name = word.count <= 256 ? Name(word) : nil
                tail = .namePrefix(name, forPrint: false)
            }
            else if let currentPackage, !constants.isEmpty, word.count <= 256,
                constants.contains(currentPackage + [58, 58] + word)
            {
                tail = .operand
            }
            else if isPrintPrefix, let last = word.last, (48...57).contains(last) {
                // 名称末尾的数字属于裸句柄，声明过的常量已在上方保留操作数身份。
                tail = .bareHandle
            }
            else {
                tail = .other
            }
        }
    }
}
