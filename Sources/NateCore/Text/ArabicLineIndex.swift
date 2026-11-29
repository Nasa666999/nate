import Foundation

public struct ArabicLineIndex: Sendable {
    public struct VerticalMetrics: Equatable, Sendable {
        public let ascent: Double
        public let descent: Double
        public let leading: Double

        /// 业务作用：让每个原生分段复验同一段落的垂直字形度量。
        /// 参数说明:
        /// - ascent: 实际基线以上的字形度量。
        /// - descent: 实际基线以下的字形度量。
        /// - leading: 原生字体提供的行距。
        /// 返回：用于判断切片是否会改变默认行高的度量。
        public init(ascent: Double, descent: Double, leading: Double) {
            self.ascent = ascent
            self.descent = descent
            self.leading = leading
        }
    }

    public struct Measurement: Sendable {
        public let width: Double
        public let vertical: VerticalMetrics
        public let distanceToBoundary: Double?

        /// 业务作用：保留一次完整原生整形的宽度，以及复验相邻片段所需的内部坐标。
        /// 参数说明:
        /// - width: 字形从原段落右端到左端的实际距离。
        /// - vertical: 原生整形所得的实际垂直度量。
        /// - distanceToBoundary: 请求内部接缝时，从右端到该原端点的距离。
        /// 返回：原生整形所得的测量值，调用方继续复验有效性。
        public init(width: Double, vertical: VerticalMetrics, distanceToBoundary: Double? = nil) {
            self.width = width
            self.vertical = vertical
            self.distanceToBoundary = distanceToBoundary
        }
    }

    public struct Anchor: Sendable {
        public let character: Int
        public let byte: Int
        public let distance: Double
    }

    public struct Boundary: Sendable {
        public let character: Int
        public let byte: Int
    }

    private struct MeasurementKey: Hashable {
        let bytes: Data
        let boundary: Int?
    }

    private enum Refusal: Error {
        case unsupported
    }

    public let range: ByteRange
    public let characterCount: Int
    public let anchors: [Anchor]
    private let identity: UUID
    private static let targetCharacters = 2048
    private static let contextWords = 3

    /// 业务作用：用原文空格分隔相邻的阿拉伯文整形范围，沿实际字距建立右到左距离索引。
    /// 参数说明:
    /// - source: 以不可变正文保留真实 Unicode 标量的完整文档。
    /// - range: 排除实际物理换行的完整原字节范围。
    /// - deadline: 资格验证与全部整形衡量共同使用的截止。
    /// - measure: 原生字形工具，第二参数为复验接缝所在的逻辑 UTF-16 位置。
    /// 返回：所有分段与相邻位置均能复现时提供完整索引，未知方向、组合或字体时为空。
    public init?(
        text source: PieceTree,
        range: ByteRange,
        deadline: ContinuousClock.Instant,
        measure: (String, Int?) -> Measurement?
    ) throws {
        guard let boundaries = try Self.sourceBoundaries(in: source, range: range, deadline: deadline)
        else {
            return nil
        }
        var anchors = [Anchor(character: 0, byte: range.lower, distance: 0)]
        anchors.reserveCapacity(boundaries.count)
        var previous: (edge: String, vertical: VerticalMetrics)?
        var cache: [MeasurementKey: Measurement] = [:]
        var distance = 0.0
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            try Self.requireTime(until: deadline)
            let text = source.text(in: ByteRange(start.byte, end.byte))
            guard let shape = Self.cachedMeasurement(text, in: &cache, measure: measure),
                shape.width.isFinite, shape.width > 0
            else {
                return nil
            }
            if let previous {
                let next = Self.context(in: text, beforeSeam: false)
                // 空格分隔连写词。验证两侧真实词语共同整形的接缝，避免重排整个相邻段落消耗窗口预算。
                guard previous.vertical == shape.vertical,
                    let left = Self.cachedMeasurement(previous.edge, in: &cache, measure: measure),
                    let right = Self.cachedMeasurement(next, in: &cache, measure: measure),
                    let joined = Self.cachedMeasurement(
                        previous.edge + next,
                        boundary: previous.edge.utf16.count,
                        in: &cache,
                        measure: measure
                    ),
                    joined.width.isFinite, joined.vertical == left.vertical,
                    joined.vertical == right.vertical,
                    let boundary = joined.distanceToBoundary, boundary.isFinite,
                    abs(boundary - left.width) < 0.000_000_1,
                    abs(joined.width - boundary - right.width) < 0.000_000_1
                else {
                    return nil
                }
            }
            previous = (Self.context(in: text, beforeSeam: true), shape.vertical)
            let nextDistance = distance + shape.width
            guard nextDistance.isFinite, nextDistance > distance else {
                return nil
            }
            distance = nextDistance
            anchors.append(Anchor(character: end.character, byte: end.byte, distance: distance))
        }
        try Self.requireTime(until: deadline)
        self.range = range
        characterCount = boundaries[boundaries.count - 1].character
        self.anchors = anchors
        identity = source.sourceIdentity
    }

    /// 业务作用：恢复接缝旁的实际连写词和空格，无需重复整形相邻的完整段落。
    /// 参数说明:
    /// - text: 已确认可以在空格处分隔的原段。
    /// - beforeSeam: 片段位于接缝之前时从尾端读取，否则从头端读取。
    /// 返回：包含原接缝空格及相邻完整词的 UTF-8 原文。
    private static func context(in text: String, beforeSeam: Bool) -> String {
        let bytes = text.utf8
        var words = 0
        var inWord = false
        if beforeSeam {
            for position in bytes.indices.reversed() {
                if bytes[position] == 32 {
                    if inWord {
                        words += 1
                        if words == contextWords {
                            return String(text[bytes.index(after: position)...])
                        }
                    }
                    inWord = false
                }
                else {
                    inWord = true
                }
            }
        }
        else {
            for position in bytes.indices {
                if bytes[position] == 32 {
                    if inWord {
                        words += 1
                        if words == contextWords {
                            return String(text[..<position])
                        }
                    }
                    inWord = false
                }
                else {
                    inWord = true
                }
            }
        }
        return text
    }

    /// 业务作用：同一字体任务可以重用完全相同的整形输入，避免重复词段占用可见排版预算。
    /// 参数说明:
    /// - text: 仍保留原始 UTF-8 顺序的待整形正文。
    /// - boundary: 需要同时确认的可选 UTF-16 接缝位置。
    /// - cache: 当前不可变布局任务最多保留的度量。
    /// - measure: 使用当前固定方向和字体的原生整形器。
    /// 返回：该输入的实际原生度量；整形无法验证时为空。
    private static func cachedMeasurement(
        _ text: String,
        boundary: Int? = nil,
        in cache: inout [MeasurementKey: Measurement],
        measure: (String, Int?) -> Measurement?
    ) -> Measurement? {
        // 规范等价的 Swift 字符串可能有不同的原始附标位置，按原字节及接缝比较才能重用坐标。
        let key = MeasurementKey(bytes: Data(text.utf8), boundary: boundary)
        if let cached = cache[key] {
            return cached
        }
        guard let measured = measure(text, boundary) else {
            return nil
        }
        if cache.count >= 128 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = measured
        return measured
    }

    /// 业务作用：远端命中只可沿创建时的完整原文定位。
    /// 参数说明:
    /// - source: 当前文档使用的正文根。
    /// 返回：与建立字形索引的同一不可变根对应时为真。
    public func matches(_ source: PieceTree) -> Bool {
        identity == source.sourceIdentity
    }

    /// 业务作用：按原文逻辑位置找到可安全恢复完整整形的分段起点。
    /// 参数说明:
    /// - character: 行内相对 UTF-16 位置。
    /// 返回：包含该位置的分段整数索引，行尾归入最后一段。
    public func section(containing character: Int) -> Int {
        find(character, by: \.character)
    }

    /// 业务作用：按远端像素位置找出要显示的真实原字节分段。
    /// 参数说明:
    /// - distance: 从完整右边缘向左计的布局距离。
    /// 返回：对应的分段整数索引，超过边界时使用最近一段。
    public func section(atDistance distance: Double) -> Int {
        find(distance, by: \.distance)
    }

    /// 业务作用：在完整正序原文及严格递增的距离索引中定位有界分段。
    /// 参数说明:
    /// - value: 当前需要查找的字符或距离坐标。
    /// - key: 与该坐标对应的单调锚点属性。
    /// 返回：锚点之间的实际分段，不返回仅用于表示整行末尾的端点。
    private func find<Value: Comparable>(_ value: Value, by key: KeyPath<Anchor, Value>) -> Int {
        var low = 0
        var high = anchors.count - 1
        while high - low > 1 {
            let middle = low + (high - low) / 2
            if anchors[middle][keyPath: key] <= value {
                low = middle
            }
            else {
                high = middle
            }
        }
        return low
    }

    /// 业务作用：先确认物理行方向单一且整形可在真实空格处切分，禁止把附标或连写词拆成独立片段。
    /// 参数说明:
    /// - source: 当前文档的固定原字节。
    /// - range: 要检查的完整物理行正文。
    /// - deadline: 当前长行定位共用的截止。
    /// 返回：按原字节排序的完整切分端点；方向、字形或词长度超出证据时为空。
    public static func sourceBoundaries(
        in source: PieceTree,
        range: ByteRange,
        deadline: ContinuousClock.Instant
    ) throws -> [Boundary]? {
        guard range.lower >= 0, range.lower < range.upper, range.upper <= source.byteCount,
            range.count <= ASCIITabColumns.maximumBytes,
            source.isBoundary(range.lower), source.isBoundary(range.upper)
        else {
            return nil
        }
        let text = try source.slicing(range)
        var result = [Boundary(character: 0, byte: range.lower)]
        var characters = 0
        var sectionStart = 0
        var word = 0
        var chunkStart = range.lower
        var hasArabic = false
        do {
            try text.forEachChunk(maximumBytes: 65_536) { chunk in
                try requireTime(until: deadline)
                let bytes = chunk.bytes()
                var offset = 0
                while offset < bytes.count {
                    characters += 1
                    if bytes[offset] == 32 {
                        word = 0
                        offset += 1
                        if characters - sectionStart >= targetCharacters {
                            sectionStart = characters
                            result.append(Boundary(character: characters, byte: chunkStart + offset))
                        }
                        continue
                    }
                    guard offset + 1 < bytes.count, (216...217).contains(bytes[offset]) else {
                        throw Refusal.unsupported
                    }
                    let scalar = UInt16(bytes[offset] & 31) << 6 | UInt16(bytes[offset + 1] & 63)
                    let letter = (0x0620...0x063F).contains(scalar) || (0x0640...0x064A).contains(scalar)
                    let mark = (0x064B...0x065F).contains(scalar) || scalar == 0x0670
                    // 额外方向字符及孤立附标需要更长原生上下文；过大的整形词也不能在窗口边缘截断。
                    guard (letter || mark && word > 0), word < targetCharacters else {
                        throw Refusal.unsupported
                    }
                    hasArabic = true
                    word += 1
                    offset += 2
                }
                chunkStart += bytes.count
            }
        }
        catch Refusal.unsupported {
            return nil
        }
        guard hasArabic else {
            return nil
        }
        if result.last?.byte != range.upper {
            result.append(Boundary(character: characters, byte: range.upper))
        }
        return result
    }

    /// 业务作用：资格扫描和原生字形测量共享一次实际任务预算。
    /// 参数说明:
    /// - deadline: 收到当前原文时固定的截止。
    /// 返回：动作仍有效才能继续，过期或取消时丢弃未完成索引。
    private static func requireTime(until deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw NateError.message("超长阿拉伯文原生定位超过五秒预算。")
        }
    }
}
