import Foundation

public struct PlainHebrewLine: Sendable {
    public let range: ByteRange
    public let characterCount: Int
    private let text: PieceTree
    private let sourceIdentity: UUID

    private enum Qualification: Error {
        case scalar
    }

    /// 业务作用：确认物理行只含基本希伯来字母及普通空格，为右到左窗口保留原文和稳定的字形边界。
    /// 参数说明:
    /// - source: 当前文档的固定原文树。
    /// - range: 排除物理结束符的完整行范围。
    /// - deadline: 与其它排版准备共用的截止。
    /// 返回：至少一个基本希伯来字母且全部标量资格确认时提供索引。未知字形或方向字符时为空。
    public init?(text source: PieceTree, range: ByteRange, deadline: ContinuousClock.Instant) throws {
        guard range.lower >= 0, range.upper > range.lower, range.upper <= source.byteCount,
            range.count <= ASCIITabColumns.maximumBytes, source.isBoundary(range.lower),
            source.isBoundary(range.upper)
        else {
            return nil
        }
        let text = try source.slicing(range)
        guard text.utf16Count < text.byteCount else {
            return nil
        }
        do {
            try text.forEachChunk(maximumBytes: 65_536) { chunk in
                // 完整资格先于坐标发布。分块遇到新脚本或附标时，整个原文范围交回通用排版。
                try Self.verify(deadline)
                let raw = chunk.bytes()
                var offset = 0
                while offset < raw.count {
                    if raw[offset] == 32 {
                        offset += 1
                        continue
                    }
                    guard offset + 1 < raw.count, Self.contains(raw[offset], following: raw[offset + 1])
                    else {
                        throw Qualification.scalar
                    }
                    offset += 2
                }
            }
        }
        catch Qualification.scalar {
            return nil
        }
        try Self.verify(deadline)
        self.range = range
        self.text = text
        characterCount = text.utf16Count
        sourceIdentity = source.sourceIdentity
    }

    /// 业务作用：与当前文档的固定根关联所有右到左坐标，替换正文后不使用旧窗口的资格。
    /// 参数说明:
    /// - source: 当前实际原文。
    /// 返回：仍为建立资格的不可变根时为真。
    public func matches(_ source: PieceTree) -> Bool {
        sourceIdentity == source.sourceIdentity
    }

    /// 业务作用：按真实 UTF-16 位置裁剪长行窗口，任何边界均落在完整希伯来字母或空格之间。
    /// 参数说明:
    /// - character: 相对逻辑行首的原 UTF-16 端点。
    /// 返回：完整正文中的绝对 UTF-8 位置，越界时为空。
    public func byte(at character: Int) -> Int? {
        text.byteOffset(utf16: character).map { range.lower + $0 }
    }

    /// 业务作用：编辑光标由原字节定位逻辑列，右到左视觉顺序不改变 Tab 的编辑列定义。
    /// 参数说明:
    /// - byte: 完整正文中的实际 UTF-8 端点。
    /// 返回：相对行首的列数。越界或位于多字节字符内部时为空。
    func character(atByte byte: Int) -> Int? {
        guard (range.lower...range.upper).contains(byte) else {
            return nil
        }
        return text.utf16Offset(byte: byte - range.lower)
    }

    /// 业务作用：计算逻辑前缀中两类字形的数量，字体步距可以分别计算且不读取整行。
    /// 参数说明:
    /// - character: 相对逻辑行首的原 UTF-16 端点。
    /// 返回：此前的字母与普通空格数量；请求非法边界时为空。
    public func counts(before character: Int) -> (letters: Int, spaces: Int)? {
        guard let bytes = text.byteOffset(utf16: character) else {
            return nil
        }
        // 已完整确认每个希伯来字母比其 UTF-16 位置多一个字节，空格在两个坐标系统各占一位。
        let letters = bytes - character
        return (letters, character - letters)
    }

    /// 业务作用：使希伯来文普通布局与真实制表证据使用相同的基本字母范围。
    /// 参数说明:
    /// - first: 当前标量的首原字节。
    /// - following: 紧随首字节的实际内容。
    /// 返回：这两个字节完整表示 U+05D0 至 U+05EA 内的基本字母时为真。
    static func contains(_ first: UInt8, following: UInt8) -> Bool {
        first == 215 && (144...170).contains(following)
    }

    /// 业务作用：跨分块核对后台准备资格，取消及截止后不提交任何正文坐标。
    /// 参数说明:
    /// - deadline: 本轮原字节及排版资格的共同截止。
    /// 返回：仍属于有效准备工作时继续，否则抛出错误。
    private static func verify(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw NateError.message("超长希伯来文行测量超过五秒预算。")
        }
    }
}
