enum PerlCallBinding: Sendable {
    case nullary
    case unary
    case list
    case blockList
    case sortList

    /// 业务作用：区分普通列表参数与可先接收独立代码块的原型，防止把块后的分隔符归入实参。
    /// 参数说明: 无。
    /// 返回：需要继续判定列表边界时给出起始位置，空原型和一元原型无需等待。
    var listStart: PerlListStart? {
        switch self {
        case .nullary, .unary:
            return nil
        case .list:
            return .ordinary
        case .blockList, .sortList:
            return .acceptsBlock
        }
    }
}

enum PerlListStart: Sendable {
    case ordinary
    case acceptsBlock
    case afterBlock
}

enum PerlPrototype: Sendable {
    case empty
    case optional
    case reference
    case alternatives
    case unary
    case leadingBlock
    case list

    /// 业务作用：按原型推断无括号调用的参数边界，避免将调用实参中的逗号当作外层常量分隔符。
    /// 参数说明: 无。
    /// 返回：空原型不接收实参，一元原型止于逗号，首位 & 允许先读代码块，再判定是否有后续列表。
    var binding: PerlCallBinding {
        switch self {
        case .empty:
            return .nullary
        case .unary:
            return .unary
        case .leadingBlock:
            return .blockList
        default:
            return .list
        }
    }

    /// 业务作用：逐片段识别 Perl 的一元、首参代码块和普通列表原型，不保存参数正文或执行子程序。
    /// 参数说明:
    /// - bytes: 原型括号内的连续原字节，可包含空白和可选参数标记。
    /// 返回：更新参数边界。首位 & 允许独立的代码块，转义的 & 只代表普通引用参数。
    mutating func consume(_ bytes: ArraySlice<UInt8>) {
        for byte in bytes where !PerlCodeContext.isWhitespace(byte) {
            switch self {
            case .empty, .optional:
                switch byte {
                case 59:
                    self = .optional
                case 92:
                    self = .reference
                case 38:
                    // 首个参数为代码块时，块后的第一个有效词元才决定是否继续读取同层列表。
                    self = .leadingBlock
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
            case .list, .leadingBlock:
                return
            }
        }
    }
}
