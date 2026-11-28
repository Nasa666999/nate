import Foundation

public struct PlainHebrewLine: Sendable {
    public let range: ByteRange
    public let characterCount: Int
    public let markedPairs: [UInt32]
    public let markedDoubles: [UInt64]
    private let text: PieceTree
    private let sourceIdentity: UUID
    private let markOffsets: HebrewMarkOffsets

    private enum Qualification: Error {
        case scalar
    }

    /// 业务作用：确认右到左窗口的稳定希伯来字形资格，按需收集附标组合及原字节位置。
    /// 参数说明:
    /// - source: 当前文档的固定原文树。
    /// - range: 排除物理结束符的完整行范围。
    /// - permitsSingleMarks: 是否允许一个基本希伯来字母紧跟一个可识别附标。
    /// - permitsDoubleMarks: 是否允许同一基字母带最多两个可识别附标。
    /// - deadline: 与其它排版准备共用的截止。
    /// 返回：至少一个基本希伯来字母且全部标量资格确认时提供索引。未知字形或方向字符时为空。
    public init?(
        text source: PieceTree,
        range: ByteRange,
        permitsSingleMarks: Bool = false,
        permitsDoubleMarks: Bool = false,
        deadline: ContinuousClock.Instant
    ) throws {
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
        var clusters = HebrewMarkCollector()
        var anchors: [HebrewMarkOffsets.Anchor] = []
        var chunkStart = 0
        var units = 0
        var marks = 0
        let readsMarks = permitsSingleMarks || permitsDoubleMarks
        do {
            try text.forEachChunk(maximumBytes: 65_536) { chunk in
                // 全部字形先确认且分块保留前一个原始字母，未知内容不能取得任何分段坐标资格。
                try Self.verify(deadline)
                let raw = chunk.bytes()
                var offset = 0
                while offset < raw.count {
                    if readsMarks, units.isMultiple(of: HebrewMarkOffsets.stride) {
                        anchors.append(
                            .init(
                                byte: chunkStart + offset,
                                marks: marks
                            )
                        )
                    }
                    units += 1
                    if raw[offset] == 32 {
                        offset += 1
                        clusters.begin(nil)
                        continue
                    }
                    guard offset + 1 < raw.count else {
                        throw Qualification.scalar
                    }
                    let first = raw[offset]
                    let second = raw[offset + 1]
                    if Self.contains(first, following: second) {
                        clusters.begin(0x05D0 + UInt16(second - 144))
                    }
                    else if readsMarks, let scalar = Self.mark(first, following: second),
                        clusters.add(scalar, permitsDouble: permitsDoubleMarks)
                    {
                        marks += 1
                    }
                    else {
                        throw Qualification.scalar
                    }
                    offset += 2
                }
                chunkStart += raw.count
            }
        }
        catch Qualification.scalar {
            return nil
        }
        try Self.verify(deadline)
        self.range = range
        self.text = text
        characterCount = text.utf16Count
        markedPairs = clusters.pairs.sorted()
        markedDoubles = clusters.doubles.sorted()
        markOffsets = HebrewMarkOffsets(anchors: clusters.pairs.isEmpty ? [] : anchors)
        sourceIdentity = source.sourceIdentity
    }

    /// 业务作用：与当前文档的固定根关联所有右到左坐标，替换正文后不使用旧窗口的资格。
    /// 参数说明:
    /// - source: 当前实际原文。
    /// 返回：仍为建立资格的不可变根时为真。
    public func matches(_ source: PieceTree) -> Bool {
        sourceIdentity == source.sourceIdentity
    }

    /// 业务作用：将真实 UTF-16 位置恢复为原字节标量端点；窗口再通过簇边界避免剪开附标组合。
    /// 参数说明:
    /// - character: 相对逻辑行首的原 UTF-16 端点。
    /// 返回：完整正文中的绝对 UTF-8 位置，越界时为空。
    public func byte(at character: Int) -> Int? {
        text.byteOffset(utf16: character).map { range.lower + $0 }
    }

    /// 业务作用：编辑光标由原字节定位逻辑列，附标随基字母共享一个编辑列。
    /// 参数说明:
    /// - byte: 完整正文中的实际 UTF-8 端点。
    /// 返回：相对行首的列数。越界或位于多字节字符内部时为空。
    func column(atByte byte: Int) -> Int? {
        guard (range.lower...range.upper).contains(byte),
            let column = markOffsets.column(at: byte - range.lower, in: text)
        else {
            return nil
        }
        return column
    }

    /// 业务作用：从真实逻辑列回到原字节边界，不能把光标移进附标组合内部。
    /// 参数说明:
    /// - column: 需要定位的实际逻辑列。
    /// 返回：该列最靠后的合法原字节端点，超出整行时为空。
    func byte(atColumn column: Int) -> Int? {
        markOffsets.byte(at: column, in: text).map {
            range.lower + $0
        }
    }

    /// 业务作用：原生切片只从完整字形簇边界绘制，避免把原本贴附的希伯来附标变成单独字形。
    /// 参数说明:
    /// - character: 相对完整行的原 UTF-16 候选端点。
    /// - roundingUp: 附标内部向后扩到完整组合时为真，向前扩回基字母时为假。
    /// 返回：同一原文的完整簇边界，越界时为空。
    public func clusterBoundary(at character: Int, roundingUp: Bool) -> Int? {
        guard (0...characterCount).contains(character) else {
            return nil
        }
        if markedPairs.isEmpty {
            return character
        }
        return Self.completeMarkCluster(
            in: text,
            at: character,
            roundingUp: roundingUp,
            hasDoubles: !markedDoubles.isEmpty
        )
    }

    /// 业务作用：不换行和真实 Tab 窗口共用原字节簇边界，分块不会把附标从基字母拆开。
    /// 参数说明:
    /// - text: 当前已经确认附标资格的完整行切片。
    /// - character: 当前行内的实际 UTF-16 端点。
    /// - roundingUp: 向簇末尾扩张为真。
    /// - hasDoubles: 当前原文确实含双附标时为真。
    /// 返回：此位置的完整簇端点，普通边界保留原位置。
    static func completeMarkCluster(
        in text: PieceTree,
        at character: Int,
        roundingUp: Bool,
        hasDoubles: Bool
    ) -> Int {
        guard let offset = text.byteOffset(utf16: character),
            let first = text.byte(at: offset), let next = text.byte(at: offset + 1),
            Self.mark(first, following: next) != nil
        else {
            return character
        }
        let direction = roundingUp ? 1 : -1
        let neighbor = offset + 2 * direction
        if hasDoubles, let first = text.byte(at: neighbor),
            let second = text.byte(at: neighbor + 1),
            Self.mark(first, following: second) != nil
        {
            return character + 2 * direction
        }
        return character + direction
    }

    /// 业务作用：计算逻辑前缀中两类字形的数量，字体步距可以分别计算且不读取整行。
    /// 参数说明:
    /// - character: 相对逻辑行首的原 UTF-16 端点。
    /// 返回：此前的字母与普通空格数量；请求非法边界时为空。
    public func counts(before character: Int) -> (letters: Int, spaces: Int)? {
        guard let bytes = text.byteOffset(utf16: character) else {
            return nil
        }
        let doubleWidth = bytes - character
        return (
            doubleWidth - markOffsets.count(before: character, byte: bytes, in: text), character - doubleWidth
        )
    }

    /// 业务作用：限定候选单附标的实际希伯来标量，字体需对已出现的每一种组合进一步确认。
    /// 参数说明:
    /// - first: 当前候选标量的首原字节。
    /// - following: 紧邻的下一原字节。
    /// 返回：受支持的单附标标量；其它词形和控制字符为空。
    static func mark(_ first: UInt8, following: UInt8) -> UInt16? {
        guard first == 214 || first == 215, (128...191).contains(following) else {
            return nil
        }
        let unit = UInt16(first & 31) << 6 | UInt16(following & 63)
        return isMark(unit) ? unit : nil
    }

    /// 业务作用：让原字节筛选和原生 UTF-16 制表距离使用同一组可测量的附标。
    /// 参数说明:
    /// - unit: 实际希伯来单附标候选标量。
    /// 返回：标量属于候选组合范围时为真。
    static func isMark(_ unit: UInt16) -> Bool {
        (0x05B0...0x05BD).contains(unit) || [0x05BF, 0x05C1, 0x05C2, 0x05C4, 0x05C5, 0x05C7].contains(unit)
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

struct HebrewMarkOffsets: Sendable {
    struct Anchor: Sendable {
        let byte: Int
        let marks: Int
    }

    static let stride = 2048
    let anchors: [Anchor]

    /// 业务作用：在已确认的原行查找编辑列，附标与基字母共用同一个列。
    /// 参数说明:
    /// - byte: 相对行首的原字节位置。
    /// - text: 建立检查点时使用的不可变原行。
    /// 返回：有效端点的逻辑列，其它位置为空。
    func column(at byte: Int, in text: PieceTree) -> Int? {
        guard let unit = text.utf16Offset(byte: byte) else {
            return nil
        }
        return unit - count(before: unit, byte: byte, in: text)
    }

    /// 业务作用：按实际逻辑列找回完整字形的原字节端点，制表不能截断附标。
    /// 参数说明:
    /// - column: 相对原行起点的逻辑编辑列。
    /// - text: 建立检查点时使用的不可变原行。
    /// 返回：该列最靠后的合法原字节端点，行外为空。
    func byte(at column: Int, in text: PieceTree) -> Int? {
        if anchors.isEmpty {
            return text.byteOffset(utf16: column)
        }
        guard column >= 0, let maximum = self.column(at: text.byteCount, in: text), column <= maximum else {
            return nil
        }
        var low = 0
        var high = text.utf16Count + 1
        while low + 1 < high {
            let middle = low + (high - low) / 2
            guard let byte = text.byteOffset(utf16: middle) else {
                return nil
            }
            let cell = middle - count(before: middle, byte: byte, in: text)
            if cell <= column {
                low = middle
            }
            else {
                high = middle
            }
        }
        return text.byteOffset(utf16: low)
    }

    /// 业务作用：从最近的原字节检查点确定前缀附标数，无需从原行首重复解码。
    /// 参数说明:
    /// - unit: 已确认的相对原 UTF-16 位置。
    /// - byte: 与该位置匹配的相对原字节端点。
    /// - text: 仅含已确认 ASCII 和双字节希伯来标量的同一原行。
    /// 返回：该端点之前的附标数，无附标时为零。
    func count(before unit: Int, byte: Int, in text: PieceTree) -> Int {
        guard !anchors.isEmpty else {
            return 0
        }
        let anchor = anchors[min(unit / Self.stride, anchors.count - 1)]
        let raw = text.bytes(in: ByteRange(anchor.byte, byte))
        var count = anchor.marks
        var offset = 0
        while offset < raw.count {
            if raw[offset] < 128 {
                offset += 1
            }
            else {
                count += PlainHebrewLine.mark(raw[offset], following: raw[offset + 1]) == nil ? 0 : 1
                offset += 2
            }
        }
        return count
    }
}

struct HebrewMarkCollector {
    private(set) var pairs: Set<UInt32> = []
    private(set) var doubles: Set<UInt64> = []
    private var base: UInt16?
    private var first: UInt16?

    /// 业务作用：新的真实字符结束前一字形的附标资格，分块本身不重置字形。
    /// 参数说明:
    /// - letter: 新的希伯来基字母。空白、真实 Tab 和从左到右字符传空值。
    /// 返回：只有新的实际基字母获得继续接收原文附标的资格。
    mutating func begin(_ letter: UInt16?) {
        base = letter
        first = nil
    }

    /// 业务作用：记录必须交给实际字体验证的完整附标组合，孤立或超出范围的附标不能进入窗口索引。
    /// 参数说明:
    /// - mark: 已识别的候选附标标量。
    /// - permitsDouble: 当前窗口可保留同一基字母的第二附标时为真。
    /// 返回：附标属于当前完整字形时记录其原始顺序并返回真。
    mutating func add(_ mark: UInt16, permitsDouble: Bool) -> Bool {
        guard let base else {
            return false
        }
        if let first {
            guard permitsDouble else {
                return false
            }
            doubles.insert(UInt64(base) << 32 | UInt64(first) << 16 | UInt64(mark))
            begin(nil)
        }
        else {
            pairs.insert(UInt32(base) << 16 | UInt32(mark))
            first = mark
        }
        return true
    }
}
