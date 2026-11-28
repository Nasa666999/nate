struct RegexCollatingElement: Hashable, Sendable {
    let first: UInt16
    let second: UInt16?

    private static let names = Dictionary(
        uniqueKeysWithValues: ("""
        NUL SOH STX ETX EOT ENQ ACK alert backspace tab newline vertical-tab form-feed carriage-return
        SO SI DLE DC1 DC2 DC3 DC4 NAK SYN ETB CAN EM SUB ESC IS4 IS3 IS2 IS1
        space exclamation-mark quotation-mark number-sign dollar-sign percent-sign ampersand apostrophe
        left-parenthesis right-parenthesis asterisk plus-sign comma hyphen period slash
        zero one two three four five six seven eight nine colon semicolon less-than-sign equals-sign
        greater-than-sign question-mark commercial-at A B C D E F G H I J K L M N O P Q R S T U V W X Y Z
        left-square-bracket backslash right-square-bracket circumflex underscore grave-accent
        a b c d e f g h i j k l m n o p q r s t u v w x y z left-curly-bracket vertical-line
        right-curly-bracket tilde DEL
        """
        .split { $0.isWhitespace }.enumerated().map { (String($0.element), UInt16($0.offset)) })
    )

    private static let digraphs: Set<String> = [
        "ae", "Ae", "AE", "ch", "Ch", "CH", "ll", "Ll", "LL", "ss", "Ss", "SS",
        "nj", "Nj", "NJ", "dz", "Dz", "DZ", "lj", "Lj", "LJ",
    ]

    /// 业务作用：在固定 Boost 排序名称表中寻找原生单位，再回退到保留原 UTF-16 的单单位外观。
    /// 参数说明:
    /// - name: 命名转义或字符类中界定完整的原始名称。
    /// 返回：当前规则下存在的单单位或双单位排序元素，未知多单位名称为空。
    static func lookup(_ name: String) -> Self? {
        let original = name.utf16
        let narrowed = String(decoding: original.lazy.map { UInt8(truncatingIfNeeded: $0) }, as: UTF8.self)
        if let unit = names[narrowed] {
            return Self(first: unit, second: nil)
        }
        if digraphs.contains(narrowed), let first = narrowed.utf16.first, let second = narrowed.utf16.last {
            return Self(first: first, second: second)
        }
        if original.count == 1, let unit = original.first {
            return Self(first: unit, second: nil)
        }
        return nil
    }

    /// 业务作用：保持固定排序表在当前大小写开关下比较原 UTF-16 单位的先后关系。
    /// 参数说明:
    /// - sensitive: 按指定大小写比较时为真。
    /// 返回：先比较第一单位，再按可选的第二单位比较的整数次序。
    func order(sensitive: Bool) -> UInt32 {
        UInt32(Self.translated(first, sensitive: sensitive)) << 16
            | UInt32(Self.translated(second ?? 0, sensitive: sensitive))
    }

    /// 业务作用：固定排序表仅对 ASCII 大小写进行原生折叠，避免等价类隐式改变 Unicode 字符身份。
    /// 参数说明:
    /// - unit: 字符类比较的实际 UTF-16 单位。
    /// - sensitive: 是否按原大小写比较。
    /// 返回：当前排序规则采用的原单位或 ASCII 小写。
    static func translated(_ unit: UInt16, sensitive: Bool) -> UInt16 {
        !sensitive && (65...90).contains(unit) ? unit + 32 : unit
    }
}
