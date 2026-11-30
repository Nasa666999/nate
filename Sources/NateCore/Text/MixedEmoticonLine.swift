public struct MixedEmoticonLine: Sendable {
    private let text: PieceTree
    private let origin: Int
    private let asciiAdvance: Double
    private let emoticonAdvance: Double
    private let range: ByteRange
    public let characterCount: Int
    public let width: Double

    /// 业务作用：固定具有可打印 ASCII 和独立表情的整条逻辑行，以两类实际字距共享原字节坐标。
    /// 参数说明:
    /// - text: 当前不可变正文。
    /// - range: 逻辑行正文范围，排除物理行结束符。
    /// - asciiAdvance: 调用方已确认的 ASCII 单字形步距。
    /// - emoticonAdvance: 调用方已确认的完整独立表情步距。
    /// 返回：只包含两类且均实际存在时提供有限前缀索引，其它原文或无效步距返回空。
    public init?(text: PieceTree, range: ByteRange, asciiAdvance: Double, emoticonAdvance: Double) {
        guard asciiAdvance.isFinite, asciiAdvance > 0, emoticonAdvance.isFinite, emoticonAdvance > 0,
            text.containsOnlyPrintableASCIIAndEmoticons(in: range),
            let start = text.utf16Offset(byte: range.lower), let end = text.utf16Offset(byte: range.upper)
        else {
            return nil
        }
        let units = end - start
        let supplementary = range.count - units
        guard supplementary > 0, supplementary < units else {
            return nil
        }
        let width = Self.distance(
            bytes: range.count,
            units: units,
            ascii: asciiAdvance,
            emoticon: emoticonAdvance
        )
        guard width.isFinite else {
            return nil
        }
        self.text = text
        self.range = range
        origin = start
        self.asciiAdvance = asciiAdvance
        self.emoticonAdvance = emoticonAdvance
        characterCount = units
        self.width = width
    }

    /// 业务作用：在同一快照中把混排布局端点变回完整 UTF-8 字节位置。
    /// 参数说明:
    /// - character: 本逻辑行中相对的 UTF-16 位置。
    /// 返回：合法标量的绝对原字节端点；越界或处于代理项内部时为空。
    public func byte(at character: Int) -> Int? {
        guard (0...characterCount).contains(character) else {
            return nil
        }
        return text.byteOffset(utf16: origin + character)
    }

    /// 业务作用：为裁剪和坐标平移取得完整原文前缀的实际混排长度。
    /// 参数说明:
    /// - character: 当前逻辑行的相对 UTF-16 端点。
    /// 返回：原文中该完整标量之前的距离，半代理项及越界位置为空。
    public func distance(to character: Int) -> Double? {
        guard let end = byte(at: character) else {
            return nil
        }
        return Self.distance(
            bytes: end - range.lower,
            units: character,
            ascii: asciiAdvance,
            emoticon: emoticonAdvance
        )
    }

    /// 业务作用：沿不可变正文查找远处真实字形边界，仅展开最终有界叶片。
    /// 参数说明:
    /// - x: 相对逻辑行起点的横向距离。
    /// 返回：不越过该位置的最后一个原文 UTF-16 端点；非法系统坐标为空。
    public func character(atOrBefore x: Double) -> Int? {
        guard x.isFinite else {
            return nil
        }
        if x >= width {
            return characterCount
        }
        var remaining = max(0, x)
        return seek(in: text.root, lower: range.lower, upper: range.upper, remaining: &remaining).units
    }

    /// 业务作用：用节点的 UTF-8 和 UTF-16 聚合计数越过完整子树，按实际步距消费剩余距离。
    /// 参数说明:
    /// - node: 当前正文节点。
    /// - lower: 此节点中的合法原字节下限。
    /// - upper: 此节点中的合法原字节上限。
    /// - remaining: 还未被已证实原文前缀消耗的距离。
    /// 返回：已经越过的 UTF-16 单元，以及本节点请求范围是否已完整消耗。
    private func seek(
        in node: PieceNode,
        lower: Int,
        upper: Int,
        remaining: inout Double
    ) -> (units: Int, complete: Bool) {
        if lower == 0, upper == node.count {
            let width = Self.distance(
                bytes: node.count,
                units: node.utf16Count,
                ascii: asciiAdvance,
                emoticon: emoticonAdvance
            )
            if width <= remaining {
                remaining -= width
                return (node.utf16Count, true)
            }
        }
        if let left = node.left, let right = node.right {
            let leading: (units: Int, complete: Bool) =
                lower < left.count
                ? seek(in: left, lower: lower, upper: min(upper, left.count), remaining: &remaining)
                : (0, true)
            guard leading.complete, upper > left.count else {
                return leading
            }
            let trailing = seek(
                in: right,
                lower: max(0, lower - left.count),
                upper: upper - left.count,
                remaining: &remaining
            )
            return (leading.units + trailing.units, trailing.complete)
        }
        var cursor = lower
        var units = 0
        while cursor < upper {
            // 整行来源已拒绝其它多字节字形，因此四字节表情作为同一个端点推进。
            let face = node.bytes[cursor] == 0xF0
            let advance = face ? emoticonAdvance : asciiAdvance
            guard remaining >= advance else {
                return (units, false)
            }
            remaining -= advance
            cursor += face ? 4 : 1
            units += face ? 2 : 1
        }
        return (units, true)
    }

    /// 业务作用：由两种编码宽度反推出两类字形数量，避免展开未请求的正文前缀。
    /// 参数说明:
    /// - bytes: 已验证范围的 UTF-8 字节数。
    /// - units: 同一范围的 UTF-16 单元数。
    /// - ascii: 当前实际 ASCII 单字形步距。
    /// - emoticon: 当前实际完整表情步距。
    /// 返回：原范围在这两类字体步距下的横向前缀距离。
    private static func distance(bytes: Int, units: Int, ascii: Double, emoticon: Double) -> Double {
        let count = (bytes - units) / 2
        return Double(units - count * 2) * ascii + Double(count) * emoticon
    }
}
