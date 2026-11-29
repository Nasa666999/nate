import NateCore

enum TclStyle: UInt8, NativeByteStyle {
    case plain = 0
    case commandComment = 1
    case lineComment = 2
    case number = 3
    case quotedWord = 4
    case quote = 5
    case operation = 6
    case identifier = 7
    case substitution = 8
    case bracedName = 9
    case modifier = 10
    case expansion = 11
    case command = 12
    case itclCommand = 13
    case tkKeyword = 14
    case tkCommand = 15
    case user1 = 16
    case user2 = 17
    case user3 = 18
    case user4 = 19
    case commentBox = 20
    case blockComment = 21

    /// 业务作用：分别呈现 Tcl 命令、替换、注释与字面，并保留真实结构分隔符。
    /// 参数说明: 无。
    /// 返回：当前原生样式的主题类别。
    var kind: SyntaxKind {
        switch self {
        case .plain, .identifier:
            return .text
        case .commandComment, .lineComment, .commentBox, .blockComment:
            return .comment
        case .quotedWord, .quote, .substitution, .bracedName:
            return .string
        case .number:
            return .number
        case .operation:
            return .punctuation
        case .modifier, .expansion, .command, .itclCommand, .tkKeyword, .tkCommand, .user1, .user2, .user3,
            .user4:
            return .keyword
        }
    }

    /// 业务作用：为跨行保护状态及注释折叠使用同一组原生注释证据。
    /// 参数说明: 无。
    /// 返回：具体样式属于任何 Tcl 注释时为真。
    var isComment: Bool {
        switch self {
        case .commandComment, .lineComment, .commentBox, .blockComment:
            return true
        default:
            return false
        }
    }
}

struct TclState: Equatable, Sendable {
    enum Continuation: Equatable, Sendable {
        case ordinary
        case comment
        case quote
        case box
    }

    var continuing = Continuation.ordinary
    var style = TclStyle.plain
    var expectedCommand = false
    var bracedName = false
    var substitutionParenthesis = false
    var escaped = false
    var visible = false
    var foldDepth = 0
    var previousFoldDepth = 0
    var commentFold = false

    /// 业务作用：结算真实物理行的代码与注释组层级，保护折叠区的有效边界。
    /// 参数说明: 无。
    /// 返回：原生起止层级及标志。层级超出位域时只撤销折叠证据，着色状态仍继续传播。
    mutating func finishFold() -> Int? {
        if style != .commandComment && style.isComment {
            if foldDepth == 0 {
                foldDepth += 1
                commentFold = true
            }
        }
        else if visible && commentFold {
            foldDepth -= 1
            previousFoldDepth -= 1
            commentFold = false
        }
        let entry = 1024 + previousFoldDepth
        // 已超出原生位域的行不能成为可见区域边界，保留完整句法供编辑未闭合的正文。
        guard (0...NativeFoldLevels.numberMask).contains(entry), (-1024...3071).contains(foldDepth) else {
            return nil
        }
        let flag: Int
        if foldDepth > previousFoldDepth {
            flag = NativeFoldLevels.headerFlag
        }
        else {
            flag = visible ? 0 : NativeFoldLevels.whiteFlag
        }
        return flag + entry + (foldDepth << 17) + (commentFold ? 65_536 : 0)
    }
}

struct TclCharacter {
    let value: UInt32
    let width: Int

    /// 业务作用：保留原生按 Unicode 标量前进的字节边界，并提供明确的文件尾证据。
    /// 参数说明:
    /// - bytes: 已绑定固定文档的完整 UTF-8 行。
    /// - index: 原始行内的标量首字节或末端。
    /// 返回：解码字面标量及真实宽度，末端用原生 NUL 查询值。
    static func read(_ bytes: [UInt8], at index: Int) -> Self {
        guard index < bytes.count else {
            return Self(value: 0, width: 1)
        }
        let first = bytes[index]
        if first < 128 {
            return Self(value: UInt32(first), width: 1)
        }
        let width: Int
        let mask: UInt8
        if first < 224 {
            width = 2
            mask = 31
        }
        else if first < 240 {
            width = 3
            mask = 15
        }
        else {
            width = 4
            mask = 7
        }
        var value = UInt32(first & mask)
        for offset in 1..<width {
            value = value << 6 | UInt32(bytes[index + offset] & 63)
        }
        return Self(value: value, width: width)
    }

    /// 业务作用：确认 Tcl 命名空间及变量的真实词元前缀。
    /// 参数说明:
    /// - scalar: 固定原文中的一个标量。
    /// 返回：合法名称起始或原生非 ASCII 名称字符时为真。
    static func isWordStart(_ scalar: UInt32) -> Bool {
        scalar >= 128 || (65...90).contains(scalar) || (97...122).contains(scalar) || scalar == 58
            || scalar == 95
    }

    /// 业务作用：识别命令、词表候选和变量的原生完整长度。
    /// 参数说明:
    /// - scalar: 固定原文中的一个标量。
    /// 返回：可以延续一个完整 Tcl 名称时为真。
    static func isWordPart(_ scalar: UInt32) -> Bool {
        isWordStart(scalar) || isDigit(scalar) || scalar == 46
    }

    /// 业务作用：按 Tcl 原生规则判断数字开端。
    /// 参数说明:
    /// - scalar: 固定原文中的一个标量。
    /// 返回：属于 ASCII 十进制范围时为真。
    static func isDigit(_ scalar: UInt32) -> Bool {
        (48...57).contains(scalar)
    }

    /// 业务作用：判断十六进制数字及颜色字面可使用的数字标记。
    /// 参数说明:
    /// - scalar: 固定原文中的一个标量。
    /// 返回：属于 ASCII 十六进制字符时为真。
    static func isHex(_ scalar: UInt32) -> Bool {
        isDigit(scalar) || (65...70).contains(scalar) || (97...102).contains(scalar)
    }

    /// 业务作用：给连续数字保留原生指数及小数符号的完整样式。
    /// 参数说明:
    /// - scalar: 固定原文中的一个标量。
    /// 返回：属于 Tcl 数字样式允许的真实字符时为真。
    static func isNumberPart(_ scalar: UInt32) -> Bool {
        isHex(scalar) || scalar == 43 || scalar == 45 || scalar == 46
    }

    /// 业务作用：保持原生命令位置和紧凑折叠共同使用的空白边界。
    /// 参数说明:
    /// - scalar: 固定原文中的一个标量。
    /// 返回：传统低字节属于 ASCII 空白时为真。
    static func isSpace(_ scalar: UInt32) -> Bool {
        let byte = UInt8(truncatingIfNeeded: scalar)
        return byte == 32 || (9...13).contains(byte)
    }

    /// 业务作用：区分 Tcl 实际符号与普通文本，保留标量的真实 UTF-8 宽度。
    /// 参数说明:
    /// - scalar: 固定原文中的一个标量。
    /// 返回：传统运算符规则认识该标量低字节时为真。
    static func isOperation(_ scalar: UInt32) -> Bool {
        switch UInt8(truncatingIfNeeded: scalar) {
        case 33, 37, 38, 40...47, 58...63, 91, 93, 94, 123...126:
            return true
        default:
            return false
        }
    }
}
