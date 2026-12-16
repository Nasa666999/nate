enum PerlCallBinding: Sendable {
    case nullary
    case unary
    case list
}

enum PerlPrototype: Sendable {
    case empty
    case optional
    case reference
    case alternatives
    case unary
    case list

    /// 业务作用：按原型推断无括号调用的参数边界，避免将调用实参中的逗号当作外层常量分隔符。
    /// 参数说明: 无。
    /// 返回：空原型不接收实参，单参数原型止于逗号，其余原型按列表读取。
    var binding: PerlCallBinding {
        switch self {
        case .empty:
            return .nullary
        case .unary:
            return .unary
        default:
            return .list
        }
    }

    /// 业务作用：逐片段识别 Perl 原型的单参数形态，不保存参数正文或执行子程序。
    /// 参数说明:
    /// - bytes: 原型括号内的连续原字节，可包含空白和可选参数标记。
    /// 返回：更新当前原型的判定状态，出现额外参数后不再按一元调用划分列表。
    mutating func consume(_ bytes: ArraySlice<UInt8>) {
        for byte in bytes where !PerlCodeContext.isWhitespace(byte) {
            switch self {
            case .empty, .optional:
                switch byte {
                case 59:
                    self = .optional
                case 92:
                    self = .reference
                case 36, 42, 43, 95:
                    self = .unary
                default:
                    self = .list
                }
            case .reference:
                // 引用类型集合如 \[$@] 表示一个实参可以接受的多种类型。
                self = byte == 91 ? .alternatives : .unary
            case .alternatives:
                if byte == 93 {
                    self = .unary
                }
            case .unary:
                self = .list
            case .list:
                return
            }
        }
    }
}
