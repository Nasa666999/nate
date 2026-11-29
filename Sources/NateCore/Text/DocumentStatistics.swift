public struct DocumentStatistics: Sendable {
    public struct Counts: Sendable, Equatable {
        public let lines: Int
        public let graphemes: Int
        public let scalars: Int
        public let utf16Units: Int
        public let bytes: Int
        public let words: Int
    }

    public let wholeDocument: Counts
    public let selection: Counts?

    /// 业务作用：统计一份固定正文和真实选区，顺序计算字形而不为大文件复制全文或逐字回读索引。
    /// 参数说明:
    /// - text: 具有合法 UTF-8 及精确行索引的不可变正文。
    /// - ranges: 当前视图选择覆盖的实际原字节，不含虚拟补白。
    /// 返回：全文及实际选择的完整指标；无非空选择时不产生选择指标，取消或位置无效时抛错。
    public init(text: PieceTree, ranges: [ByteRange]) throws {
        try Task.checkCancellation()
        var merged: [ByteRange] = []
        for (index, range) in ranges.sorted(by: { $0.lower < $1.lower }).enumerated() {
            if index & 255 == 0 {
                try Task.checkCancellation()
            }
            guard range.lower <= range.upper, text.isBoundary(range.lower), text.isBoundary(range.upper)
            else {
                throw NateError.invalidRange
            }
            if range.isEmpty {
                continue
            }
            if let last = merged.last, last.upper >= range.lower {
                merged[merged.count - 1].upper = max(last.upper, range.upper)
            }
            else {
                merged.append(range)
            }
        }

        var full = StatisticsScanner()
        try text.forEachChunk(maximumBytes: 64 * 1024) { chunk in
            try full.read(chunk.bytes())
        }
        try Task.checkCancellation()
        let completed = Counts(
            lines: text.lineCount,
            graphemes: full.graphemes,
            scalars: full.scalars,
            utf16Units: text.utf16Count,
            bytes: text.byteCount,
            words: full.words
        )
        wholeDocument = completed
        guard !merged.isEmpty else {
            selection = nil
            return
        }

        var selected = StatisticsScanner()
        var lines = 0
        var lastLine = -1
        var bytes = 0
        var units = 0
        for range in merged {
            try Task.checkCancellation()
            let first = text.lineNumber(at: range.lower)
            let final = text.lineNumber(at: range.upper - 1)
            lines += max(0, final - max(first, lastLine + 1) + 1)
            lastLine = final
            guard let startUnits = text.utf16Offset(byte: range.lower),
                let endUnits = text.utf16Offset(byte: range.upper)
            else {
                throw NateError.invalidRange
            }
            units += endUnits - startUnits
            bytes += range.count
            if range.count == text.byteCount {
                selection = Counts(
                    lines: lines,
                    graphemes: completed.graphemes,
                    scalars: completed.scalars,
                    utf16Units: units,
                    bytes: bytes,
                    words: completed.words
                )
                return
            }
            // 不连续选区之间的原文仍存在，禁止把两端拼成同一字形或单词。
            selected.resetContext()
            var start = range.lower
            while start < range.upper {
                var end = min(start + 64 * 1024, range.upper)
                while !text.isBoundary(end) {
                    end -= 1
                }
                try selected.read(text.bytes(in: ByteRange(start, end)))
                start = end
            }
        }
        try Task.checkCancellation()
        selection = Counts(
            lines: lines,
            graphemes: selected.graphemes,
            scalars: selected.scalars,
            utf16Units: units,
            bytes: bytes,
            words: selected.words
        )
    }
}

private struct StatisticsScanner {
    private var previous: GraphemeClass?
    private var oddRegionalRun = false
    private var lastNonExtendIsPictograph = false
    private var joinerFollowsPictograph = false
    private var indicConsonant = false
    private var indicLinker = false
    private var insideWord = false
    var graphemes = 0
    var scalars = 0
    var words = 0

    /// 业务作用：结束一个不连续的源范围，上一个范围的前缀信息不能影响接下来的统计。
    /// 参数说明: 无。
    /// 返回：保留已累计计数并清空词与字形上下文。
    mutating func resetContext() {
        previous = nil
        oddRegionalRun = false
        lastNonExtendIsPictograph = false
        joinerFollowsPictograph = false
        indicConsonant = false
        indicLinker = false
        insideWord = false
    }

    /// 业务作用：顺序使用固定 Unicode 属性统计扩展字形，通过常量状态延续跨正文分块的连写。
    /// 参数说明:
    /// - bytes: 标量边界上截取的合法 UTF-8，普通正文分块按原序连续传入。
    /// 返回：完整累计源标量、字形和空白分隔词，取消时不交付部分统计。
    mutating func read(_ bytes: [UInt8]) throws {
        try Task.checkCancellation()
        let chunk = String(decoding: bytes, as: UTF8.self)
        for scalar in chunk.unicodeScalars {
            let flags = GraphemePropertyData.properties(scalar.value)
            let kind = GraphemeClass(rawValue: flags & 15) ?? .other
            let indic = (flags >> 4) & 3
            let pictograph = flags & 64 != 0
            let boundary: Bool
            if let previous {
                boundary =
                    previous.fixedBoundary(before: kind)
                    ?? !(indic == 1 && indicLinker || pictograph && joinerFollowsPictograph
                    || kind == .regional && oddRegionalRun)
            }
            else {
                boundary = true
            }
            scalars += 1
            if boundary {
                graphemes += 1
                let beginsWord = !scalar.properties.isWhitespace
                if beginsWord && !insideWord {
                    words += 1
                }
                insideWord = beginsWord
            }
            oddRegionalRun = kind == .regional && !oddRegionalRun
            joinerFollowsPictograph = kind == .joiner && lastNonExtendIsPictograph
            if kind != .extend {
                lastNonExtendIsPictograph = pictograph
            }
            if indic == 3 {
                indicLinker = indicConsonant
            }
            else if indic != 2 {
                indicConsonant = indic == 1
                indicLinker = false
            }
            previous = kind
        }
    }
}
