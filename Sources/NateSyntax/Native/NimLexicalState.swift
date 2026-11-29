import NateCore

enum NimStyle: UInt8, NativeByteStyle {
    case plain = 0
    case blockComment = 1
    case blockDocumentation = 2
    case lineComment = 3
    case lineDocumentation = 4
    case number = 5
    case string = 6
    case character = 7
    case keyword = 8
    case tripleSingle = 9
    case tripleDouble = 10
    case backticks = 11
    case function = 12
    case unterminated = 13
    case invalidNumber = 14
    case `operator` = 15
    case identifier = 16

    /// 业务作用：保留 Nim 的实际字面、注释和符号角色，为配对及折叠区分可解释原文。
    /// 参数说明: 无。
    /// 返回：数字样式对应的主题与结构角色。
    var kind: SyntaxKind {
        switch self {
        case .plain:
            return .text
        case .blockComment, .blockDocumentation, .lineComment, .lineDocumentation:
            return .comment
        case .string, .character, .tripleSingle, .tripleDouble, .backticks, .unterminated:
            return .string
        case .number, .invalidNumber:
            return .number
        case .keyword:
            return .keyword
        case .function:
            return .heading
        case .operator:
            return .punctuation
        case .identifier:
            return .text
        }
    }

    /// 业务作用：原生引号跨行参与连续布局，但字面内部不可建立代码折叠。
    /// 参数说明: 无。
    /// 返回：三引号的任一原生样式为真。
    var isTripleLiteral: Bool {
        self == .tripleSingle || self == .tripleDouble
    }

    /// 业务作用：折叠缩进区分正文行、普通注释与文档注释。
    /// 参数说明: 无。
    /// 返回：任何原生注释样式为真。
    var isComment: Bool {
        switch self {
        case .blockComment, .blockDocumentation, .lineComment, .lineDocumentation:
            return true
        default:
            return false
        }
    }
}

struct NimLexicalState: Equatable, Sendable {
    enum Number: Equatable, Sendable {
        case binary
        case octal
        case exponent
        case hexadecimal
        case decimal
        case invalid
    }

    var style = NimStyle.plain
    var depth = 0
    var number = Number.decimal
    var decimalCount = 0
    var functionCandidate = false
    var rawString = false
    var rawIdentifier = false
    var previous: UInt32 = 0
}

struct NimRowCursor {
    let bytes: [UInt8]
    let ending: Bool
    let atDocumentEnd: Bool
    var offset = 0
    var previous: UInt32

    /// 业务作用：在实际文件末尾保留词法收束位置；普通行只遍历已确认的完整原字节。
    /// 参数说明: 无。
    /// 返回：当前仍应进行词法判断时为真。
    var hasCurrent: Bool {
        offset < bytes.count || atDocumentEnd && offset == bytes.count
    }

    /// 业务作用：物理 CR、LF 及 CRLF 的末字节驱动该行状态收束，EOF 独立确认末行。
    /// 参数说明: 无。
    /// 返回：当前是已确认的唯一本行结束位置时为真。
    var isLineEnd: Bool {
        (ending && offset == bytes.count - 1) || (atDocumentEnd && offset == bytes.count)
    }

    /// 业务作用：原生词法条件按完整标量解释，原字节坐标用于样式发布。
    /// 参数说明: 无。
    /// 返回：当前完整 Unicode 值，文件末端使用结束值。
    var scalar: UInt32 {
        unit(at: offset).value
    }

    /// 业务作用：前向邻接字符仍来自同一个连续 UTF-8 物理范围。
    /// 参数说明: 无。
    /// 返回：当前标量之后的完整 Unicode 值。
    var next: UInt32 {
        unit(at: offset + unit(at: offset).size).value
    }

    /// 业务作用：确认语法提示中的 ASCII 分隔字节完整属于当前原文。
    /// 参数说明:
    /// - content: 要复验的原生 ASCII 分隔符序列。
    /// 返回：当前原字节从当前位置完整匹配目标时为真。
    func matches(_ content: [UInt8]) -> Bool {
        offset <= bytes.count && bytes[offset...].starts(with: content)
    }

    /// 业务作用：在同一真实 UTF-8 范围内按实际标量推进，避免着色位置落在标量内部。
    /// 参数说明:
    /// - count: 调用方已确认要消费的连续标量数量。
    /// - budget: 当前物理行的共同截止及额度。
    /// 返回：更新原字节位置与前驱值，额度失效时抛错。
    mutating func forward(_ count: Int = 1, budget: inout ANSILexingBudget) throws {
        for _ in 0..<count where hasCurrent {
            try budget.consume()
            let value = unit(at: offset)
            previous = value.value
            offset += value.size
        }
    }

    /// 业务作用：将已验证的源 UTF-8 字节转为完整标量，词法控制仍按各自明确字符范围判断。
    /// 参数说明:
    /// - position: 由游标的原字节步长得到的标量起点。
    /// 返回：原始标量和消耗字节，源范围结束时提供一次结束值。
    private func unit(at position: Int) -> (value: UInt32, size: Int) {
        guard position < bytes.count else {
            return (0, 1)
        }
        let first = bytes[position]
        if first < 128 {
            return (UInt32(first), 1)
        }
        let size = first < 224 ? 2 : first < 240 ? 3 : 4
        var value = UInt32(first & (0x7F >> size))
        for extra in 1..<size {
            value = value << 6 | UInt32(bytes[position + extra] & 63)
        }
        return (value, size)
    }
}
