public enum EmoticonSkinTone {
    public static let bases: [UInt32] = Array(0x1F645...0x1F647) + Array(0x1F64B...0x1F64F)
    public static let modifiers: ClosedRange<UInt32> = 0x1F3FB...0x1F3FF
    static let modifierThirdByte: UInt8 = 0x8F

    struct Evidence: Sendable {
        let baseCount: Int
        let startsWithModifier: Bool
        let endsWithModifiableBase: Bool
    }

    private enum ScalarKind: Equatable {
        case independent
        case modifiable
        case modifier
    }

    /// 业务作用：在已确认的表情来源中判断裁剪边缘是否会切开肤色组合。
    /// 参数说明:
    /// - text: 当前不可变正文。
    /// - byte: 待确认的绝对标量起始字节。
    /// 返回：从此字节起存在完整肤色修饰符时为真。
    public static func beginsModifier(in text: PieceTree, at byte: Int) -> Bool {
        guard byte >= 0, byte <= text.byteCount - 4, text.byte(at: byte) == 0xF0,
            text.byte(at: byte + 1) == 0x9F, text.byte(at: byte + 2) == modifierThirdByte,
            let last = text.byte(at: byte + 3)
        else {
            return false
        }
        return (0xBB...0xBF).contains(last)
    }

    /// 业务作用：缓存正文叶片中的完整表情列及肤色接缝，允许可打印 ASCII 中断配对语境。
    /// 参数说明:
    /// - bytes: 已处于完整标量边界的原文字节叶片。
    /// 返回：独立表情和有效肤色配对的基字数量与首尾状态，遇到其它原文或不合格附标时为空。
    static func inspect(_ bytes: [UInt8]) -> Evidence? {
        guard !bytes.isEmpty else {
            return nil
        }
        var count = 0
        var position = 0
        var startsWithModifier = false
        var endsWithModifiableBase = false
        while position < bytes.count {
            if (32...126).contains(bytes[position]) {
                endsWithModifiableBase = false
                position += 1
                continue
            }
            guard bytes.count - position >= 4, let kind = kind(in: bytes, at: position) else {
                return nil
            }
            if kind == .modifier {
                // 只有叶首可能借用上一节点的基字，其它修饰符必须紧随可接受肤色的原字形。
                guard position == 0 || endsWithModifiableBase else {
                    return nil
                }
                startsWithModifier = startsWithModifier || position == 0
            }
            else {
                count += 1
            }
            endsWithModifiableBase = kind == .modifiable
            position += 4
        }
        return Evidence(
            baseCount: count,
            startsWithModifier: startsWithModifier,
            endsWithModifiableBase: endsWithModifiableBase
        )
    }

    /// 业务作用：区分允许单独呈现的表情、可接肤色的基字和必须依附前字的修饰符。
    /// 参数说明:
    /// - bytes: 当前不可变 UTF-8 叶片。
    /// - position: 叶片中有四个可读字节的候选标量起点。
    /// 返回：异于当前字体复验范围的标量为空。
    private static func kind(in bytes: [UInt8], at position: Int) -> ScalarKind? {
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
            return .modifier
        }
        guard (0x1F600...0x1F64F).contains(scalar) else {
            return nil
        }
        return bases.contains(scalar) ? .modifiable : .independent
    }
}
