enum NativeBasicCharacters {
    /// 业务作用：识别允许结束词元并分隔折叠短语的原生空白。
    /// 参数说明:
    /// - byte: 原始候选字节。
    /// 返回：水平空白或实际 CR、LF 时为真。
    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }

    /// 业务作用：识别 Basic 名称和文档标签开始处的 ASCII 字母类。
    /// 参数说明:
    /// - byte: 原始候选字节。
    /// 返回：ASCII 大小写字母或下划线时为真。
    static func isLetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || byte == 95
    }

    /// 业务作用：只让 Basic 原生 ASCII 名称字符进入关键字及折叠短语。
    /// 参数说明:
    /// - byte: 原始候选字节。
    /// 返回：原生字母类或 ASCII 数字时为真。
    static func isIdentifier(_ byte: UInt8) -> Bool {
        isLetter(byte) || (48...57).contains(byte)
    }

    /// 业务作用：维持原生十进制外观的连续小数点和数字。
    /// 参数说明:
    /// - byte: 原始候选字节。
    /// 返回：ASCII 数字或小数点时为真。
    static func isDecimal(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || byte == 46
    }

    /// 业务作用：用原生十六进制字符界定带前缀数值的尾部。
    /// 参数说明:
    /// - byte: 原始候选字节。
    /// 返回：原生十六进制数字时为真。
    static func isHexadecimal(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    /// 业务作用：识别能保持同一运算符词元的实际 ASCII 标点。
    /// 参数说明:
    /// - byte: 原始候选字节。
    /// 返回：字节属于 Basic 的运算符类别时为真。
    static func isOperator(_ byte: UInt8) -> Bool {
        switch byte {
        case 33, 35...47, 58...64, 91...94, 96, 123...126:
            return true
        default:
            return false
        }
    }

    /// 业务作用：用相同的原生 ASCII 小写规则比较词表与折叠短语。
    /// 参数说明:
    /// - byte: 原始候选字节。
    /// 返回：ASCII 大写字母对应的小写，其它字节保持原值。
    static func lowercase(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }
}
