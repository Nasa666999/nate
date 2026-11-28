import Foundation

public struct MixedHebrewLine: Sendable {
    public let range: ByteRange
    public let characterCount: Int
    public let hasASCIIDigits: Bool
    private let text: PieceTree
    private let identity: UUID
    private let leftToRightRuns: [Range<UInt32>]
    private static let maximumRuns = 131_072
    private static let maximumRunCharacters = 8_192

    private enum Qualification: Error {
        case unsupported
    }

    /// 业务作用：为右到左长行保留完整的从左到右文字范围，保护混排窗口的原始字节与视觉方向。
    /// 参数说明:
    /// - source: 本次排版绑定的不可变原文根。
    /// - range: 不含结束符的完整物理行。
    /// - deadline: 正文扫描与布局准备共用的截止。
    /// 返回：普通空格、基本希伯来字母、ASCII 拉丁字母和数字得到确认时提供索引，超出范围或含未确认字形时为空。
    public init?(
        text source: PieceTree,
        range: ByteRange,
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
        do {
            try text.forEachChunk(maximumBytes: 65_536) { chunk in
                try Self.verify(deadline)
                let bytes = chunk.bytes()
                var offset = 0
                while offset < bytes.count {
                    let byte = bytes[offset]
                    if byte == 32 {
                        offset += 1
                    }
                    else if (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                    {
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
                            runStart = unit
                        }
                        runEnd = unit + 1
                        canBridgeSpace = lastStrongLatin
                        guard let start = runStart, runEnd - start <= Self.maximumRunCharacters else {
                            throw Qualification.unsupported
                        }
                        offset += 1
                    }
                    else {
                        guard offset + 1 < bytes.count, byte == 0xD7,
                            (0x90...0xAA).contains(bytes[offset + 1])
                        else {
                            throw Qualification.unsupported
                        }
                        if let start = runStart {
                            runs.append(start..<runEnd)
                            runStart = nil
                        }
                        lastStrongLatin = false
                        canBridgeSpace = false
                        offset += 2
                    }
                    unit += 1
                }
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

    /// 业务作用：在同一原文识别字符逻辑列，用于制表与编辑而非视觉反转。
    /// 参数说明:
    /// - byte: 完整正文中的绝对原字节位置。
    /// 返回：逻辑 UTF-16 端点，半个原标量或行外位置为空。
    func character(atByte byte: Int) -> Int? {
        guard (range.lower...range.upper).contains(byte) else {
            return nil
        }
        return text.utf16Offset(byte: byte - range.lower)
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
        guard units.lowerBound >= 0, units.upperBound <= characterCount, !units.isEmpty else {
            return []
        }
        var start = units.lowerBound
        var end = units.upperBound
        var ranges: [Range<Int>] = []
        var tail: Range<Int>?
        if let run = leftToRightRun(containing: start) {
            let limit = min(end, run.upperBound)
            let first = run.lowerBound + (run.upperBound - limit)
            let last = run.lowerBound + (run.upperBound - start)
            ranges.append(first..<last)
            start = limit
        }
        if start < end, let run = leftToRightRun(containing: end - 1), end < run.upperBound {
            let first = run.lowerBound + (run.upperBound - end)
            tail = first..<run.upperBound
            end = run.lowerBound
        }
        if start < end {
            ranges.append(start..<end)
        }
        if let tail {
            ranges.append(tail)
        }
        return ranges.compactMap { range in
            guard let first = byte(at: range.lowerBound), let last = byte(at: range.upperBound) else {
                return nil
            }
            return ByteRange(first, last)
        }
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
