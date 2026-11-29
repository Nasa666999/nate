import NateCore

enum VerilogStyle: UInt8, NativeByteStyle {
    case plain = 0
    case blockComment = 1
    case lineComment = 2
    case documentation = 3
    case number = 4
    case keyword = 5
    case string = 6
    case secondaryKeyword = 7
    case systemTask = 8
    case preprocessor = 9
    case operation = 10
    case identifier = 11
    case unterminatedString = 12
    case user = 19
    case commentKeyword = 20
    case inputPort = 21
    case outputPort = 22
    case bidirectionalPort = 23
    case portConnection = 24

    /// 业务作用：保留 Verilog 各原生样式的角色，字面和注释的正文不参与结构选择。
    /// 参数说明: 无。
    /// 返回：当前数字样式的主题类别。
    var kind: SyntaxKind {
        switch self {
        case .plain, .identifier, .portConnection:
            return .text
        case .blockComment, .lineComment, .documentation, .commentKeyword:
            return .comment
        case .string, .unterminatedString:
            return .string
        case .number:
            return .number
        case .operation:
            return .punctuation
        case .keyword, .secondaryKeyword, .systemTask, .preprocessor, .user, .inputPort, .outputPort,
            .bidirectionalPort:
            return .keyword
        }
    }
}

struct VerilogState: Equatable, Sendable {
    var style = VerilogStyle.plain
    var commentStyle = VerilogStyle.plain
    var escapedName = false
    var continued = false
    var protectedRegion = false
    var afterDot = false
    var resumesToken = false
}

enum VerilogCharacters {
    /// 业务作用：限制原生基础名称的开端，系统任务符号属于名称。
    /// 参数说明:
    /// - value: 当前固定正文的真实 Unicode 标量值。
    /// 返回：属于名称的 ASCII 字符时为真。
    static func startsName(_ value: UInt32) -> Bool {
        isDigit(value) || (65...90).contains(value) || (97...122).contains(value) || value == 95
            || value == 36
    }

    /// 业务作用：为词法及结构折叠使用一致的基础名称终止条件。
    /// 参数说明:
    /// - value: 当前固定正文的原始标量。
    /// 返回：可以继续当前名称或原生数字字面时为真。
    static func continuesName(_ value: UInt32) -> Bool {
        startsName(value) || value == 39
    }

    /// 业务作用：确定原生数值起始的 ASCII 十进制证据。
    /// 参数说明:
    /// - value: 完整原文中的一个标量。
    /// 返回：属于十进制数字时为真。
    static func isDigit(_ value: UInt32) -> Bool {
        (48...57).contains(value)
    }

    /// 业务作用：转义名称在实际 ASCII 空白终止，Unicode 文字及原字节保持原样。
    /// 参数说明:
    /// - value: 已确认的真实标量。
    /// 返回：属于 Verilog 转义路径的 ASCII 空白时为真。
    static func isSpace(_ value: UInt32) -> Bool {
        value == 32 || (9...13).contains(value)
    }

    /// 业务作用：按传统运算符检测提供符号角色，并保留标量的完整 UTF-8 边界。
    /// 参数说明:
    /// - value: 读头当前位置的真实 Unicode 标量。
    /// 返回：传统低字节或 Verilog 专有符号可开启运算符类别时为真。
    static func isOperation(_ value: UInt32) -> Bool {
        if value == 35 || value == 64 {
            return true
        }
        switch UInt8(truncatingIfNeeded: value) {
        case 33, 37, 38, 40...47, 58...63, 91, 93, 94, 123...126:
            return true
        default:
            return false
        }
    }
}
