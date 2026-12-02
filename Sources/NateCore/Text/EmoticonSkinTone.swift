public enum EmoticonSkinTone {
    public static let bases: [UInt32] = Array(0x1F645...0x1F647) + Array(0x1F64B...0x1F64F)
    public static let modifiers: ClosedRange<UInt32> = 0x1F3FB...0x1F3FF

    struct Evidence: Sendable {
        let startsWithModifier: Bool
        let endsWithBase: Bool
    }

    /// 业务作用：单个正文叶片分别保存基字与肤色相位，使叶片断在两者之间也能确认完整字形。
    /// 参数说明:
    /// - bytes: 已处于完整标量边界的原文字节叶片。
    /// 返回：只包含许可基字与修饰符且严格交替时提供首尾相位，其它叶片为空。
    static func inspect(_ bytes: [UInt8]) -> Evidence? {
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 4), let first = isModifier(bytes, at: 0) else {
            return nil
        }
        var last = first
        for position in stride(from: 4, to: bytes.count, by: 4) {
            guard let modifier = isModifier(bytes, at: position), modifier != last else {
                return nil
            }
            last = modifier
        }
        return Evidence(startsWithModifier: first, endsWithBase: !last)
    }

    /// 业务作用：只识别可进入实际字体复验的八种基字与五种肤色修饰符。
    /// 参数说明:
    /// - bytes: 当前不可变 UTF-8 叶片。
    /// - position: 叶片中有四个可读字节的候选标量起点。
    /// 返回：修饰符为真、支持的基字为假，其余原文为空。
    private static func isModifier(_ bytes: [UInt8], at position: Int) -> Bool? {
        guard bytes[position] == 0xF0, bytes[position + 1] == 0x9F else {
            return nil
        }
        let third = bytes[position + 2]
        let last = bytes[position + 3]
        guard (0x80...0xBF).contains(third), (0x80...0xBF).contains(last) else {
            return nil
        }
        let scalar = 0x1F000 | (UInt32(third & 0x3F) << 6) | UInt32(last & 0x3F)
        if modifiers.contains(scalar) {
            return true
        }
        return bases.contains(scalar) ? false : nil
    }
}
