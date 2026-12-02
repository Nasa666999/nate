public struct EmoticonClusterLine: Sendable {
    private let text: PieceTree
    private let origin: Int
    public let glyphCount: Int
    public let characterCount: Int

    /// 业务作用：固定混排独立表情与肤色组合的逻辑行，供原生窗口按完整字形计列。
    /// 参数说明:
    /// - text: 本次布局使用的不可变正文。
    /// - range: 同一正文上排除物理行结束符的完整字节范围。
    /// 返回：只有两类字形均出现且每个修饰符均有已验证基字时才建立索引。
    public init?(text: PieceTree, range: ByteRange) {
        guard range.lower >= 0, range.upper > range.lower, range.upper <= text.byteCount,
            range.count.isMultiple(of: 4), text.byte(at: range.lower) == 0xF0,
            let slice = try? text.slicing(range), let evidence = slice.root.emoticonSkinTone,
            slice.utf16Count == range.count / 2,
            !evidence.startsWithModifier, evidence.baseCount > range.count / 8,
            evidence.baseCount < range.count / 4
        else {
            return nil
        }
        self.text = slice
        origin = range.lower
        glyphCount = evidence.baseCount
        characterCount = slice.utf16Count
    }

    /// 业务作用：将窗口裁剪或光标限制在完整字形两端，修饰符与代理项内部不产生新位置。
    /// 参数说明:
    /// - character: 行首起算的原 UTF-16 位置。
    /// - forward: 为真时向完整字形后端收束。
    /// 返回：仍属本行的真实字形端点，越界位置收束为行首或行尾。
    public func boundary(at character: Int, forward: Bool) -> Int {
        let offset = min(characterCount, max(0, character))
        let scalar = offset - offset % 2
        if isModifier(at: scalar) {
            return forward ? scalar + 2 : scalar - 2
        }
        if scalar == offset {
            return scalar
        }
        if !forward {
            return scalar
        }
        return isModifier(at: scalar + 2) ? scalar + 4 : scalar + 2
    }

    /// 业务作用：以窗口使用的合法 UTF-16 端点定位同一正文的绝对字节。
    /// 参数说明:
    /// - character: 行首起算的原 UTF-16 位置。
    /// 返回：完整字形之间的原字节端点，位于字形内部或行外时为空。
    public func byte(at character: Int) -> Int? {
        guard (0...characterCount).contains(character), character.isMultiple(of: 2),
            !isModifier(at: character)
        else {
            return nil
        }
        return origin + character * 2
    }

    /// 业务作用：取得完整字形之前的列数，用于在原生整行横坐标内平移局部窗口。
    /// 参数说明:
    /// - character: 行首起算的原 UTF-16 位置。
    /// 返回：此前已完成的字形数，非完整端点或越界时为空。
    public func glyphColumn(at character: Int) -> Int? {
        guard let byte = byte(at: character) else {
            return nil
        }
        var cursor = byte - origin
        var total = 0
        var node = text.root
        while let left = node.left, let right = node.right {
            if cursor < left.count {
                node = left
            }
            else {
                guard let count = left.emoticonSkinTone?.baseCount else {
                    return nil
                }
                total += count
                cursor -= left.count
                node = right
            }
        }
        if cursor == node.count, let count = node.emoticonSkinTone?.baseCount {
            return total + count
        }
        for position in stride(from: 2, to: cursor, by: 4)
        where node.bytes[position] != EmoticonSkinTone.modifierThirdByte {
            total += 1
        }
        return total
    }

    /// 业务作用：按已确认的完整表情列定位远端光标，跳过原文同源节点后只扫描最后一片叶。
    /// 参数说明:
    /// - column: 从行首起算的完整字形列。
    /// 返回：该字形的原 UTF-16 起点或行末端点，非法列为空。
    public func character(atGlyph column: Int) -> Int? {
        guard (0...glyphCount).contains(column) else {
            return nil
        }
        if column == glyphCount {
            return characterCount
        }
        var remaining = column
        var before = 0
        var node = text.root
        while let left = node.left, let right = node.right {
            guard let count = left.emoticonSkinTone?.baseCount else {
                return nil
            }
            if remaining < count {
                node = left
            }
            else {
                remaining -= count
                before += left.count
                node = right
            }
        }
        for position in stride(from: 2, to: node.count, by: 4)
        where node.bytes[position] != EmoticonSkinTone.modifierThirdByte {
            if remaining == 0 {
                return (before + position - 2) / 2
            }
            remaining -= 1
        }
        return nil
    }

    /// 业务作用：只在已确认的正文索引内辨认完整肤色修饰符，复用不可变原字节。
    /// 参数说明:
    /// - character: 本行内完整标量起点或行尾的 UTF-16 位置。
    /// 返回：当前位置是已与前一基字配对的肤色修饰符时为真。
    private func isModifier(at character: Int) -> Bool {
        text.byte(at: character * 2 + 2) == EmoticonSkinTone.modifierThirdByte
    }
}
