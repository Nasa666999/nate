enum MatlabCharacters {
    /// 业务作用：让原生操作符颜色保留对字符值低八位的比较，结构判断仍使用实际 ASCII 字节。
    /// 参数说明:
    /// - bytes: 本行完整 UTF-8 原文。
    /// - offset: 该字符的原始起点。
    /// 返回：原生操作符颜色判断使用的字符值低八位。
    static func operatorColorByte(_ bytes: [UInt8], at offset: Int) -> UInt8 {
        let first = bytes[offset]
        let width = scalarWidth(leading: first)
        guard width > 1, offset + width <= bytes.count else {
            return first
        }
        let last = offset + width - 1
        return (bytes[last - 1] & 3) << 6 | (bytes[last] & 63)
    }

    /// 业务作用：以 UTF-8 字符边界确定一个原生样式覆盖的完整原字节数量。
    /// 参数说明:
    /// - byte: 有效 UTF-8 字符的首字节。
    /// 返回：该字符的一至四字节宽度。
    static func scalarWidth(leading byte: UInt8) -> Int {
        if byte < 128 {
            return 1
        }
        if byte < 224 {
            return 2
        }
        return byte < 240 ? 3 : 4
    }

    /// 业务作用：识别可用于注释标记边界的原生空白，不将 Unicode 正文字符误当分隔符。
    /// 参数说明:
    /// - byte: 待判断的原始字节。
    /// 返回：原生 ASCII 空白时为真。
    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 32 || (9...13).contains(byte)
    }

    /// 业务作用：区分原生名称的 ASCII 字母起点与普通正文。
    /// 参数说明:
    /// - byte: 待判断的原始字节。
    /// 返回：ASCII 大写或小写字母时为真。
    static func isLetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// 业务作用：判断数值或名称可能包含的十进制数字。
    /// 参数说明:
    /// - byte: 待判断的原始字节。
    /// 返回：ASCII 数字时为真。
    static func isDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    /// 业务作用：将当前原生名称中的下划线和数字与起始字母一起比较词表。
    /// 参数说明:
    /// - byte: 当前名称后继候选字节。
    /// 返回：仍属于当前名称时为真。
    static func isName(_ byte: UInt8) -> Bool {
        isLetter(byte) || isDigit(byte) || byte == 95
    }

    /// 业务作用：按原生数字外观保留指数、数制、复数和整数类型后缀的完整样式范围。
    /// 参数说明:
    /// - byte: 当前数字外观的原始候选字节。
    /// - previous: 直接相邻的原始前导字节。
    /// 返回：允许延续当前数字颜色时为真。
    static func isNumberTail(_ byte: UInt8, previous: UInt8) -> Bool {
        if isDigit(byte) || (65...70).contains(byte) || (97...102).contains(byte) {
            return true
        }
        switch byte {
        case 46, 73, 74, 83, 85, 95, 105, 106, 115, 117:
            return true
        case 43, 45:
            return previous == 69 || previous == 101
        case 88, 120:
            return previous == 48
        default:
            return false
        }
    }
}
