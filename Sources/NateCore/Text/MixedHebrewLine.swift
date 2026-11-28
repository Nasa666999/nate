import Foundation

public struct MixedHebrewLine: Sendable {
    public let range: ByteRange
    public let characterCount: Int
    public let hasASCIIDigits: Bool
    public let containsTab: Bool
    public let markedPairs: [UInt32]
    public let markedDoubles: [UInt64]
    private let text: PieceTree
    private let identity: UUID
    private let leftToRightRuns: [Range<UInt32>]
    private let markOffsets: HebrewMarkOffsets
    private static let maximumRuns = 131_072
    private static let maximumRunCharacters = 8_192

    private enum Qualification: Error {
        case unsupported
    }

    /// 业务作用：为右到左长行保留完整的从左到右文字范围，保护混排窗口的原始字节与视觉方向。
    /// 参数说明:
    /// - source: 本次排版绑定的不可变原文根。
    /// - range: 不含结束符的完整物理行。
    /// - permitsMarks: 布局能保留每个基字母最多两个已知附标时为真。
    /// - permitsTabs: 当前布局另行取得原文制表网格时为真。
    /// - deadline: 正文扫描与布局准备共用的截止。
    /// 返回：支持的希伯来字形、普通空格及 ASCII 拉丁字母或数字得到确认时提供索引，超出范围或含未知字形时为空。
    public init?(
        text source: PieceTree,
        range: ByteRange,
        permitsMarks: Bool = false,
        permitsTabs: Bool = false,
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
        var runs: [Range<UInt32>] = []
        var unit: UInt32 = 0
        var runStart: UInt32?
        var runEnd: UInt32 = 0
        var lastStrongLatin = false
        var canBridgeSpace = false
        var readsDigits = false
        var hasTab = false
        var spacesAfterTab: UInt32?
        var clusters = HebrewMarkCollector()
        var anchors: [HebrewMarkOffsets.Anchor] = []
        var chunkStart = 0
        var marks = 0
        do {
            try text.forEachChunk(maximumBytes: 65_536) { chunk in
                try Self.verify(deadline)
                let bytes = chunk.bytes()
                var offset = 0
                while offset < bytes.count {
                    if permitsMarks, Int(unit).isMultiple(of: HebrewMarkOffsets.stride) {
                        anchors.append(
                            .init(
                                byte: chunkStart + offset,
                                marks: marks
                            )
                        )
                    }
                    let byte = bytes[offset]
                    if byte == 32 {
                        if permitsMarks {
                            clusters.begin(nil)
                        }
                        offset += 1
                    }
                    else if byte == 9, permitsTabs {
                        // Tab 自身与它之前的空格回到段落方向，Tab 之后仍继承前一个实际强方向。
                        if let start = runStart {
                            runs.append(start..<runEnd)
                            runStart = nil
                        }
                        spacesAfterTab = lastStrongLatin ? unit + 1 : nil
                        canBridgeSpace = false
                        hasTab = true
                        if permitsMarks {
                            clusters.begin(nil)
                        }
                        offset += 1
                    }
                    else if (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                    {
                        if permitsMarks {
                            clusters.begin(nil)
                        }
                        if byte > 57 {
                            lastStrongLatin = true
                        }
                        else {
                            readsDigits = true
                        }
                        // 数字在前一强方向为希伯来时保持自己的从左到右顺序，只有拉丁方向能跨过中间空格。
                        if let start = runStart, unit > runEnd, !(canBridgeSpace && lastStrongLatin) {
                            runs.append(start..<runEnd)
                            runStart = nil
                        }
                        if runStart == nil {
                            guard runs.count < Self.maximumRuns else {
                                throw Qualification.unsupported
                            }
                            runStart = spacesAfterTab ?? unit
                        }
                        spacesAfterTab = nil
                        runEnd = unit + 1
                        canBridgeSpace = lastStrongLatin
                        guard let start = runStart, runEnd - start <= Self.maximumRunCharacters else {
                            throw Qualification.unsupported
                        }
                        offset += 1
                    }
                    else {
                        guard offset + 1 < bytes.count else {
                            throw Qualification.unsupported
                        }
                        let following = bytes[offset + 1]
                        if PlainHebrewLine.contains(byte, following: following) {
                            if let start = runStart {
                                runs.append(start..<runEnd)
                                runStart = nil
                            }
                            lastStrongLatin = false
                            canBridgeSpace = false
                            spacesAfterTab = nil
                            if permitsMarks {
                                clusters.begin(0x05D0 + UInt16(following - 144))
                            }
                        }
                        else if permitsMarks, let mark = PlainHebrewLine.mark(byte, following: following),
                            clusters.add(mark, permitsDouble: true)
                        {
                            // 附标延续前一个原文字形，即使分块在基字母和附标之间也保留同一方向。
                            marks += 1
                        }
                        else {
                            throw Qualification.unsupported
                        }
                        offset += 2
                    }
                    unit += 1
                }
                chunkStart += bytes.count
            }
        }
        catch Qualification.unsupported {
            return nil
        }
        if let start = runStart {
            runs.append(start..<runEnd)
        }
        try Self.verify(deadline)
        guard !runs.isEmpty, Int(unit) == text.utf16Count else {
            return nil
        }
        self.range = range
        self.text = text
        characterCount = Int(unit)
        hasASCIIDigits = readsDigits
        containsTab = hasTab
        markedPairs = clusters.pairs.sorted()
        markedDoubles = clusters.doubles.sorted()
        markOffsets = HebrewMarkOffsets(anchors: clusters.pairs.isEmpty ? [] : anchors)
        identity = source.sourceIdentity
        leftToRightRuns = runs
    }

    /// 业务作用：窗口和编辑逻辑复用资格前确认原文根没有变化。
    /// 参数说明:
    /// - source: 当前实际编辑正文。
    /// 返回：仅初次建立索引的不可变原文为真。
    public func matches(_ source: PieceTree) -> Bool {
        identity == source.sourceIdentity
    }

    /// 业务作用：将混排的逻辑 UTF-16 端点映射到完整正文，避免将像素顺序用于编辑。
    /// 参数说明:
    /// - unit: 相对行首的 UTF-16 端点。
    /// 返回：真实绝对原字节端点，行外为空。
    public func byte(at unit: Int) -> Int? {
        text.byteOffset(utf16: unit).map { range.lower + $0 }
    }

    /// 业务作用：在同一原文识别逻辑 UTF-16 位置，供断行及方向范围索引使用。
    /// 参数说明:
    /// - byte: 完整正文中的绝对原字节位置。
    /// 返回：逻辑 UTF-16 端点，半个原标量或行外位置为空。
    func character(atByte byte: Int) -> Int? {
        guard (range.lower...range.upper).contains(byte) else {
            return nil
        }
        return text.utf16Offset(byte: byte - range.lower)
    }

    /// 业务作用：编辑光标由原字节定位逻辑列，附标随基字母共享一列。
    /// 参数说明:
    /// - byte: 完整正文中的实际 UTF-8 端点。
    /// 返回：无 Tab 时相对行首的逻辑列。含 Tab 或原端点无效时由实际制表索引提供。
    func column(atByte byte: Int) -> Int? {
        guard !containsTab, (range.lower...range.upper).contains(byte) else {
            return nil
        }
        return markOffsets.column(at: byte - range.lower, in: text)
    }

    /// 业务作用：由制表列定位完整字形末端，使原文替换范围不会截断附标组合。
    /// 参数说明:
    /// - column: 相对行首的逻辑编辑列。
    /// 返回：无 Tab 时该列最靠后的合法原字节端点，含 Tab 或行外为空。
    func byte(atColumn column: Int) -> Int? {
        guard !containsTab else {
            return nil
        }
        return markOffsets.byte(at: column, in: text).map {
            range.lower + $0
        }
    }

    /// 业务作用：原生窗口保留完整希伯来字形簇，且不改变该簇在整行中的原始端点。
    /// 参数说明:
    /// - unit: 相对逻辑行首的 UTF-16 端点。
    /// - roundingUp: 需要从组合内部扩到簇末时为真，否则回到基字母前。
    /// 返回：原文的完整簇端点，行外为空。
    public func clusterBoundary(at unit: Int, roundingUp: Bool) -> Int? {
        guard (0...characterCount).contains(unit) else {
            return nil
        }
        if markedPairs.isEmpty {
            return unit
        }
        return PlainHebrewLine.completeMarkCluster(
            in: text,
            at: unit,
            roundingUp: roundingUp,
            hasDoubles: !markedDoubles.isEmpty
        )
    }

    /// 业务作用：计算混排前缀的希伯来和 ASCII 字形数，两个方向复用实际字体各自的稳定步距。
    /// 参数说明:
    /// - unit: 相对逻辑行首的原 UTF-16 端点。
    /// 返回：无 Tab 时此前占据步距的两类字符数。真实 Tab 由实际栅格计量，原端点无效时为空。
    public func counts(before unit: Int) -> (hebrew: Int, ascii: Int)? {
        guard !containsTab, let byte = text.byteOffset(utf16: unit) else {
            return nil
        }
        let doubleByte = byte - unit
        return (doubleByte - markOffsets.count(before: unit, byte: byte, in: text), unit - doubleByte)
    }

    /// 业务作用：找到包含指定逻辑单位的从左到右完整范围，保留数值字串以及拉丁方向空格的归属。
    /// 参数说明:
    /// - unit: 需要检查的原始逻辑单位。
    /// 返回：该单位的完整从左到右范围。基本希伯来字母、段落方向空格或行外位置为空。
    public func leftToRightRun(containing unit: Int) -> Range<Int>? {
        guard unit >= 0, unit < characterCount else {
            return nil
        }
        let position = UInt32(unit)
        var lower = 0
        var upper = leftToRightRuns.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if leftToRightRuns[middle].upperBound <= position {
                lower = middle + 1
            }
            else {
                upper = middle
            }
        }
        guard lower < leftToRightRuns.count, leftToRightRuns[lower].contains(position) else {
            return nil
        }
        let range = leftToRightRuns[lower]
        return Int(range.lowerBound)..<Int(range.upperBound)
    }

    /// 业务作用：将从右向左累计步距覆盖的可视单位转换为真实逻辑范围，正确处理窗口边缘的部分从左到右文字。
    /// 参数说明:
    /// - units: 视觉上累积覆盖的单位范围，按整行右端从右向左编号。
    /// 返回：至多三段真实原字节区间，未覆盖的同方向文字不进入可见结果。
    public func visibleByteRanges(_ units: Range<Int>) -> [ByteRange] {
        visualUnitRanges(units).compactMap { range in
            guard let first = byte(at: range.lowerBound), let last = byte(at: range.upperBound) else {
                return nil
            }
            return ByteRange(first, last)
        }
    }

    /// 业务作用：同一方向字串的连续单位按实际视觉顺序反转，供可见读取及真实制表选区使用。
    /// 参数说明:
    /// - units: 需要在逻辑与视觉坐标间变换的完整原始 UTF-16 范围。
    /// - visualRow: 可选的完整原始视觉行，软换行只反转方向字串在该行的部分。
    /// 返回：至多三段坐标。完整字形超出原行或视觉行时为空。
    public func visualUnitRanges(_ units: Range<Int>, within visualRow: Range<Int>? = nil) -> [Range<Int>] {
        let row = visualRow ?? 0..<characterCount
        guard !units.isEmpty,
            let first = clusterBoundary(at: units.lowerBound, roundingUp: false),
            let last = clusterBoundary(at: units.upperBound, roundingUp: true),
            row.lowerBound <= first, last <= row.upperBound
        else {
            return []
        }
        var start = first
        var end = last
        var ranges: [Range<Int>] = []
        var tail: Range<Int>?
        if let run = leftToRightRun(containing: start) {
            let lower = max(row.lowerBound, run.lowerBound)
            let upper = min(row.upperBound, run.upperBound)
            let limit = min(end, upper)
            let first = lower + (upper - limit)
            let last = lower + (upper - start)
            ranges.append(first..<last)
            start = limit
        }
        if start < end, let run = leftToRightRun(containing: end - 1) {
            let lower = max(row.lowerBound, run.lowerBound)
            let upper = min(row.upperBound, run.upperBound)
            if end < upper {
                tail = (lower + upper - end)..<upper
                end = lower
            }
        }
        if start < end {
            ranges.append(start..<end)
        }
        if let tail {
            ranges.append(tail)
        }
        return ranges
    }

    /// 业务作用：为制表混排补齐请求两侧的实际强方向，局部段落不能凭空重置数字和空格方向。
    /// 参数说明:
    /// - units: 必须由同一原文完整呈现的逻辑 UTF-16 范围。
    /// - capacity: 允许交给原生排版的连续原文单位上限。
    /// 返回：包含相邻实际强字符的连续范围。达到上限仍缺少方向证据时为空。
    public func tabContext(for units: Range<Int>, capacity: Int) -> Range<Int>? {
        guard containsTab, !units.isEmpty, units.lowerBound >= 0, units.upperBound <= characterCount,
            capacity >= units.count
        else {
            return nil
        }
        let room = capacity - units.count
        let first = units.lowerBound - min(units.lowerBound, room)
        let last = units.upperBound + min(characterCount - units.upperBound, room)
        let preceding = strongUnit(in: first..<units.lowerBound, backward: true)
        let following = strongUnit(in: units.upperBound..<last, backward: false)
        // 未读区间可能包含会改变 Tab 后数字的真实强字符，只有实际行边界可以提供默认方向。
        guard let start = preceding ?? (first == 0 ? 0 : nil),
            let end = following.map({ $0 + 1 }) ?? (last == characterCount ? characterCount : nil),
            end - start <= capacity
        else {
            return nil
        }
        return start..<end
    }

    /// 业务作用：在已确认的有界原文中定位真实强方向，Tab、附标及数字不替代基字母。
    /// 参数说明:
    /// - units: 可以读取的连续原 UTF-16 范围。
    /// - backward: 需要获取靠近范围末端的证据时为真。
    /// 返回：最近已确认强字符的相对逻辑位置，无匹配时为空。
    private func strongUnit(in units: Range<Int>, backward: Bool) -> Int? {
        guard let start = text.byteOffset(utf16: units.lowerBound),
            let end = text.byteOffset(utf16: units.upperBound), start < end
        else {
            return nil
        }
        let raw = text.bytes(in: ByteRange(start, end))
        let strong: (Int) -> Bool = { offset in
            let byte = raw[offset]
            return (65...90).contains(byte) || (97...122).contains(byte)
                || (offset + 1 < raw.count && PlainHebrewLine.contains(byte, following: raw[offset + 1]))
        }
        let offset = backward ? raw.indices.last(where: strong) : raw.indices.first(where: strong)
        return offset.flatMap { text.utf16Offset(byte: start + $0) }
    }

    /// 业务作用：后台排版结束前复验共同截止与取消，过期原文不会取得窗口资格。
    /// 参数说明:
    /// - deadline: 扫描开始时确定的共同截止。
    /// 返回：任务仍有资格时继续。失权时抛错。
    private static func verify(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw NateError.message("超长双向行的测量超过时间预算。")
        }
    }
}
