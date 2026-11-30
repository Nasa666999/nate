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
        public let contextEndByte: Int?
    }

    public struct Boundary: Sendable {
        public let character: Int
        public let byte: Int
        fileprivate var tabContextStart: (character: Int, byte: Int)? = nil
    }

    public struct TabMeasurement: Sendable {
        public let width: Double
        public let vertical: VerticalMetrics
        public let distances: [Double]
        public let rightOverhang: Double

        /// 业务作用：一次原生整形同时取得相邻接缝和后续原文起点的实际位置。
        /// 参数说明:
        /// - width: 同一原文窗口的实际总宽度。
        /// - vertical: 当前整形所得的完整垂直字形度量。
        /// - distances: 按请求位置给出的实际右到左距离。
        /// - rightOverhang: 尾随 Tab 造成的制表网格右端与原生边界间距。
        /// 返回：来自同一字体、相位与原文的原生证据。
        public init(width: Double, vertical: VerticalMetrics, distances: [Double], rightOverhang: Double = 0)
        {
            self.width = width
            self.vertical = vertical
            self.distances = distances
            self.rightOverhang = rightOverhang
        }
    }

    public struct ContextRequest: Sendable {
        public let text: String
        public let positions: [Int]
    }

    private struct MeasurementKey: Hashable {
        let bytes: Data
        let boundary: Int?
    }

    private struct TabMeasurementKey: Hashable {
        let bytes: Data
        let positions: [Int]
        let firstTabStop: Double?
    }

    private enum Refusal: Error {
        case unsupported
    }

    private enum MarkBase: Equatable {
        case arabic
        case hebrew(Int)
        case latin
    }

    public let range: ByteRange
    public let characterCount: Int
    public let anchors: [Anchor]
    public let hasMixedDirection: Bool
    public let includesDirectionalIsolates: Bool
    public let includesDirectionalEmbeddings: Bool
    public let includesDirectionalMarks: Bool
    public let rightOverhang: Double
    private let tabInterval: Double?
    private let identity: UUID
    private static let targetCharacters = 2048
    private static let targetTabbedCharacters = 256
    private static let targetDirectionalCharacters = 1024
    private static let contextBatchSize = 8
    private static let contextWords = 3
    private static let maximumMixedSectionCharacters = 8192
    private static let maximumDirectionalScopeDepth = 62
    private static let asciiNumericPunctuation = Set("%+,-./:".utf8)
    private static let asciiSentencePunctuation = Set("!?;".utf8)
    private static let asciiBracketPairs = Dictionary(uniqueKeysWithValues: zip("([{".utf8, ")]}".utf8))
    private static let asciiBracketClosers = Set(")]}".utf8)

    /// 业务作用：用原文空格分隔相邻的阿拉伯文整形范围，沿实际字距建立右到左距离索引。
    /// 参数说明:
    /// - source: 以不可变正文保留真实 Unicode 标量的完整文档。
    /// - range: 排除实际物理换行的完整原字节范围。
    /// - deadline: 资格验证与全部整形衡量共同使用的截止。
    /// - permitsLatinAndDigits: 允许横向窗口保留拉丁与希伯来字母、数字及支持的数字标点。
    /// - permitsDirectionalIsolates: 调用方会按真实原文恢复完整隔离及其外部方向时为真。
    /// - permitsDirectionalEmbeddings: 调用方会保留由 PDF 或所属隔离的 PDI 闭合的嵌入与覆盖时为真。
    /// - permitsDirectionalMarks: 调用方保留 ALM、LRM 与 RLM 的原文位置并复验其原生方向时为真。
    /// - tabs: 当前字体的实际制表间距，以及可复验完整制表或显式方向上下文的测量器。
    /// - measureIndependentContexts: 可选的原生批量测量器，只接收不依赖制表相位的原文。
    /// - measure: 原生字形工具，第二参数为复验接缝所在的逻辑 UTF-16 位置。
    /// 返回：所有分段与相邻位置均能复现时提供完整索引，未知方向、组合或字体时为空。
    public init?(
        text source: PieceTree,
        range: ByteRange,
        deadline: ContinuousClock.Instant,
        permitsLatinAndDigits: Bool = false,
        permitsDirectionalIsolates: Bool = false,
        permitsDirectionalEmbeddings: Bool = false,
        permitsDirectionalMarks: Bool = false,
        tabs: (interval: Double, measure: (String, [Int], Double?) -> TabMeasurement?)? = nil,
        measureIndependentContexts: (([ContextRequest]) -> [TabMeasurement?])? = nil,
        measure: (String, Int?) -> Measurement?
    ) throws {
        guard
            let evidence = try Self.scanSections(
                in: source,
                range: range,
                deadline: deadline,
                permitsLatinAndDigits: permitsLatinAndDigits,
                permitsNumericPunctuation: permitsLatinAndDigits,
                permitsPairedPunctuation: permitsLatinAndDigits,
                permitsTabs: tabs != nil,
                permitsDirectionalIsolates: permitsDirectionalIsolates,
                permitsDirectionalEmbeddings: permitsDirectionalEmbeddings,
                permitsDirectionalMarks: permitsDirectionalMarks,
                tabAnchorCharacters: Self.targetTabbedCharacters,
                directionalAnchorCharacters: Self.targetDirectionalCharacters
            )
        else {
            return nil
        }
        let boundaries = evidence.boundaries
        self.range = range
        characterCount = boundaries[boundaries.count - 1].character
        hasMixedDirection = evidence.mixed
        includesDirectionalIsolates = evidence.isolates
        includesDirectionalEmbeddings = evidence.embeddings
        includesDirectionalMarks = evidence.marks
        identity = source.sourceIdentity
        if evidence.tabbed || evidence.isolates || evidence.embeddings || evidence.marks {
            guard let tabs, tabs.interval.isFinite, tabs.interval > 0,
                let confirmed = try Self.contextAnchors(
                    in: source,
                    boundaries: boundaries,
                    interval: evidence.tabbed ? tabs.interval : nil,
                    trailingTabs: evidence.trailingTabs,
                    deadline: deadline,
                    measure: tabs.measure,
                    measureIndependentContexts: measureIndependentContexts
                )
            else {
                return nil
            }
            tabInterval = evidence.tabbed ? tabs.interval : nil
            anchors = confirmed.anchors
            rightOverhang = confirmed.rightOverhang
            return
        }
        tabInterval = nil
        rightOverhang = 0
        var anchors = [
            Anchor(
                character: 0,
                byte: range.lower,
                distance: 0,
                contextEndByte: nil
            )
        ]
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
                let next = Self.context(
                    in: text,
                    beforeSeam: false,
                    protectsPairs: evidence.pairedPunctuation
                )
                // 空格分隔连写词。两侧可能采用不同的级联字体，共同整形须复现两侧垂直度量的并集及实际水平接缝。
                guard previous.vertical == shape.vertical,
                    let left = Self.cachedMeasurement(previous.edge, in: &cache, measure: measure),
                    let right = Self.cachedMeasurement(next, in: &cache, measure: measure),
                    let joined = Self.cachedMeasurement(
                        previous.edge + next,
                        boundary: previous.edge.utf16.count,
                        in: &cache,
                        measure: measure
                    ),
                    joined.width.isFinite,
                    joined.vertical.ascent == max(left.vertical.ascent, right.vertical.ascent),
                    joined.vertical.descent == max(left.vertical.descent, right.vertical.descent),
                    joined.vertical.leading == max(left.vertical.leading, right.vertical.leading),
                    let boundary = joined.distanceToBoundary, boundary.isFinite,
                    abs(boundary - left.width) < 0.000_000_1,
                    abs(joined.width - boundary - right.width) < 0.000_000_1
                else {
                    return nil
                }
            }
            previous = (
                Self.context(
                    in: text,
                    beforeSeam: true,
                    needsArabic: evidence.mixed,
                    protectsPairs: evidence.pairedPunctuation
                ),
                shape.vertical
            )
            let nextDistance = distance + shape.width
            guard nextDistance.isFinite, nextDistance > distance else {
                return nil
            }
            distance = nextDistance
            anchors.append(
                Anchor(character: end.character, byte: end.byte, distance: distance, contextEndByte: nil)
            )
        }
        try Self.requireTime(until: deadline)
        self.anchors = anchors
    }

    /// 业务作用：为制表或显式方向范围建立横向索引，保留断点前后真实强词及其实际原生方向。
    /// 参数说明:
    /// - source: 当前物理行所属的不可变原文。
    /// - boundaries: 原字节和强方向已确认的连续切分端点。
    /// - interval: 含真实 Tab 时为当前字体和语言的制表间距。
    /// - trailingTabs: 原物理行末尾空白中含有真实 Tab 时为真。
    /// - deadline: 完整正文和原生接缝共用的截止。
    /// - measure: 固定当前字体及方向的原生整形器。
    /// - measureIndependentContexts: 不含 Tab 的片段可共用的有界原生测量。
    /// 返回：接缝像素距离一致时提供完整锚点及行末空白对应的制表网格偏移。
    private static func contextAnchors(
        in source: PieceTree,
        boundaries: [Boundary],
        interval: Double?,
        trailingTabs: Bool,
        deadline: ContinuousClock.Instant,
        measure: (String, [Int], Double?) -> TabMeasurement?,
        measureIndependentContexts: (([ContextRequest]) -> [TabMeasurement?])?
    ) throws -> (anchors: [Anchor], rightOverhang: Double)? {
        let terminal = boundaries[boundaries.count - 1].byte
        var anchors = [Anchor(character: 0, byte: boundaries[0].byte, distance: 0, contextEndByte: nil)]
        anchors.reserveCapacity(boundaries.count)
        var cache: [TabMeasurementKey: TabMeasurement] = [:]
        var preceding: (character: Int, byte: Int, distance: Double)?
        var metrics: VerticalMetrics?
        var rightOverhang = 0.0
        for (ordinal, limits) in zip(boundaries, boundaries.dropFirst()).enumerated() {
            try requireTime(until: deadline)
            if interval == nil, let measureIndependentContexts, ordinal.isMultiple(of: contextBatchSize) {
                let upper = min(boundaries.count - 1, ordinal + contextBatchSize)
                // 无真实 Tab 的片段可以独立整形。先测一组原文，再沿原顺序复验每个接缝。
                guard
                    premeasureContexts(
                        in: source,
                        boundaries: boundaries,
                        sections: ordinal..<upper,
                        terminal: terminal,
                        cache: &cache,
                        measure: measureIndependentContexts
                    )
                else {
                    return nil
                }
                try requireTime(until: deadline)
            }
            let (start, end) = limits
            let current = anchors[anchors.count - 1]
            let origin = preceding ?? (start.character, start.byte, current.distance)
            let context = contextRequest(
                in: source,
                start: start,
                end: end,
                origin: (origin.character, origin.byte),
                terminal: terminal
            )
            let nextContext = end.tabContextStart
            let firstTab = interval.flatMap {
                nextTabStop(after: origin.distance, interval: $0)
            }
            let key = TabMeasurementKey(
                bytes: Data(context.request.text.utf8),
                positions: context.request.positions,
                firstTabStop: firstTab
            )
            let offered = cache[key] ?? measure(context.request.text, context.request.positions, firstTab)
            let terminalTabs = trailingTabs && end.byte == terminal
            guard let shape = offered, shape.distances.count == context.request.positions.count,
                metrics == nil || metrics == shape.vertical, shape.width.isFinite, shape.width > 0,
                shape.rightOverhang.isFinite, shape.rightOverhang >= 0,
                terminalTabs || shape.rightOverhang == 0
            else {
                return nil
            }
            if cache.count >= 128, interval != nil || measureIndependentContexts == nil {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = shape
            var distances = shape.distances.makeIterator()
            // 从前一段末尾的实际强字母重排接缝。失去已确认位置时，整段不能再用于编辑和命中。
            if start.character > origin.character {
                guard let observed = distances.next(),
                    abs(origin.distance + observed - current.distance) < 0.000_001
                else {
                    return nil
                }
            }
            if let nextContext {
                guard let offset = distances.next(), origin.distance + offset > current.distance else {
                    return nil
                }
                preceding = (nextContext.character, nextContext.byte, origin.distance + offset)
            }
            else {
                preceding = (start.character, start.byte, current.distance)
            }
            let distance = origin.distance + (context.endByte == nil ? shape.width : distances.next() ?? .nan)
            guard distance.isFinite, distance > current.distance,
                let preceding, preceding.distance.isFinite, preceding.distance < distance
            else {
                return nil
            }
            metrics = shape.vertical
            // 尾随 Tab 的全行边界与制表网格的右端分开保存，内部锚点仍使用同一实际制表网格。
            if terminalTabs {
                rightOverhang = shape.rightOverhang
            }
            anchors.append(
                Anchor(
                    character: end.character,
                    byte: end.byte,
                    distance: distance,
                    contextEndByte: context.endByte
                )
            )
        }
        try requireTime(until: deadline)
        return (anchors, rightOverhang)
    }

    /// 业务作用：在有限原文窗口内预取独立方向度量，减少接缝验证前等待原生整形的时间。
    /// 参数说明:
    /// - source: 拥有所有输入端点的同一不可变正文。
    /// - boundaries: 原文强方向已经核定的合法原文边界。
    /// - sections: 当前准备的一组连续分段索引。
    /// - terminal: 原物理行真实字节末端。
    /// - cache: 只保存同一字体、方向、原字节与端点的证据。
    /// - measure: 每个输入使用独立原生排版对象的测量器。
    /// 返回：各原文段均取得度量时为真，位置发布仍需要调用方逐段核验。
    private static func premeasureContexts(
        in source: PieceTree,
        boundaries: [Boundary],
        sections: Range<Int>,
        terminal: Int,
        cache: inout [TabMeasurementKey: TabMeasurement],
        measure: ([ContextRequest]) -> [TabMeasurement?]
    ) -> Bool {
        if cache.count + sections.count > 128 {
            cache.removeAll(keepingCapacity: true)
        }
        var missing: [TabMeasurementKey: ContextRequest] = [:]
        for section in sections {
            let start = boundaries[section]
            let end = boundaries[section + 1]
            let prior = boundaries[max(0, section - 1)]
            let origin = start.tabContextStart ?? (prior.character, prior.byte)
            let request = contextRequest(
                in: source,
                start: start,
                end: end,
                origin: origin,
                terminal: terminal
            ).request
            let key = TabMeasurementKey(
                bytes: Data(request.text.utf8),
                positions: request.positions,
                firstTabStop: nil
            )
            if cache[key] == nil {
                missing[key] = request
            }
        }
        if missing.isEmpty {
            return true
        }
        let requests = Array(missing)
        let measured = measure(requests.map(\.value))
        guard measured.count == requests.count else {
            return false
        }
        for (item, result) in zip(requests, measured) {
            guard let result else {
                return false
            }
            cache[item.key] = result
        }
        return true
    }

    /// 业务作用：为接缝的预先测量和按序复核生成完全相同的原文切片与插入点。
    /// 参数说明:
    /// - source: 提供实际字节的同一不可变正文。
    /// - start: 该段起点，对应上次公布的右到左距离。
    /// - end: 该段拟公布的末端。
    /// - origin: 参与整形的真实前文起点。
    /// - terminal: 原物理行实际末端。
    /// 返回：原文及按核对顺序排列的插入点，以及实际接入后继文字时的末端位置。
    private static func contextRequest(
        in source: PieceTree,
        start: Boundary,
        end: Boundary,
        origin: (character: Int, byte: Int),
        terminal: Int
    ) -> (request: ContextRequest, endByte: Int?) {
        let tail = contextEnd(in: source, from: end.byte, through: terminal)
        let positions = [
            start.character > origin.character ? start.character - origin.character : nil,
            end.tabContextStart.map { $0.character - origin.character },
            tail > end.byte ? end.character - origin.character : nil,
        ].compactMap { $0 }
        let text = source.text(in: ByteRange(origin.byte, tail))
        return (ContextRequest(text: text, positions: positions), tail > end.byte ? tail : nil)
    }

    /// 业务作用：保留分界后的实际阿拉伯词，使制表及显式方向边缘沿完整段落的上下文整形。
    /// 参数说明:
    /// - source: 含字节位置的原文。
    /// - boundary: 已从强阿拉伯字母起步的原分界。
    /// - terminal: 原物理行实际末端。
    /// 返回：原词的尾端，位于分隔符、后续方向边界或物理行末。
    private static func contextEnd(in source: PieceTree, from boundary: Int, through terminal: Int) -> Int {
        var end = boundary
        while end < terminal, let byte = source.byte(at: end), byte != 32, byte != 9 {
            // 保留开始于强字母的真实词头，避免证据附带一个无法在当前片段闭合的方向范围。
            if byte == 0xE2, terminal - end >= 3, let second = source.byte(at: end + 1),
                let third = source.byte(at: end + 2),
                directionalScope(second: second, third: third, permitsIsolates: true, permitsEmbeddings: true)
                    != nil
            {
                break
            }
            end += 1
        }
        return end
    }

    /// 业务作用：从完整行的原生距离恢复局部右端之后的首个实际制表位。
    /// 参数说明:
    /// - distance: 从完整逻辑右端到窗口右端的实测距离。
    /// - interval: 当前字体的制表间距。
    /// 返回：需要设显式停靠时返回局部距离，已在整行网格或者无 Tab 时用默认停靠。
    private static func nextTabStop(after distance: Double, interval: Double) -> Double? {
        let phase = distance.truncatingRemainder(dividingBy: interval)
        guard phase > 0.000_001, interval - phase > 0.000_001 else {
            return nil
        }
        return interval - phase
    }

    /// 业务作用：取已确认横向窗口所需的首个真实制表位。
    /// 参数说明:
    /// - distance: 当前窗口右端的整行相对距离。
    /// 返回：实际间距内的局部右对齐停靠位置；无需恢复相位时为空。
    public func firstTabStop(after distance: Double) -> Double? {
        tabInterval.flatMap { Self.nextTabStop(after: distance, interval: $0) }
    }

    /// 业务作用：让横向窗口选择需要保持原始制表相位的整形方式。
    /// 参数说明: 无。
    /// 返回：来源物理行包含已通过整行制表证据的真实 Tab 时为真。
    public var isTabbed: Bool {
        tabInterval != nil
    }

    /// 业务作用：恢复接缝旁的实际连写词和空格，无需重复整形相邻的完整段落。
    /// 参数说明:
    /// - text: 已确认可以在空格处分隔的原段。
    /// - beforeSeam: 片段位于接缝之前时从尾端读取，否则从头端读取。
    /// - needsArabic: 混排接缝前需要实际阿拉伯字母提供数字方向依据。
    /// - protectsPairs: 裁剪范围包含已确认的括号配对，切口必须在配对之外。
    /// 返回：包含原接缝空格及相邻完整词的 UTF-8 原文。
    private static func context(
        in text: String,
        beforeSeam: Bool,
        needsArabic: Bool = false,
        protectsPairs: Bool = false
    ) -> String {
        let bytes = text.utf8
        var words = 0
        var inWord = false
        var depth = 0
        if beforeSeam {
            var includesArabic = false
            for position in bytes.indices.reversed() {
                if bytes[position] == 32 {
                    if inWord {
                        words += 1
                        if words >= contextWords, depth == 0, includesArabic || !needsArabic {
                            return String(text[bytes.index(after: position)...])
                        }
                    }
                    inWord = false
                }
                else {
                    inWord = true
                    if protectsPairs {
                        if asciiBracketClosers.contains(bytes[position]) {
                            depth += 1
                        }
                        else if asciiBracketPairs[bytes[position]] != nil {
                            depth -= 1
                        }
                    }
                    // 接缝可能只含波斯扩展字母，按整个阿拉伯区块的原字节解码后再判定强方向。
                    if needsArabic, !includesArabic, (0xD8...0xDB).contains(bytes[position]) {
                        let next = bytes.index(after: position)
                        if next < bytes.endIndex {
                            let scalar = UInt16(bytes[position] & 31) << 6 | UInt16(bytes[next] & 63)
                            includesArabic = isStrongArabicLetter(scalar)
                        }
                    }
                }
            }
        }
        else {
            for position in bytes.indices {
                if bytes[position] == 32 {
                    if inWord {
                        words += 1
                        if words >= contextWords, depth == 0 {
                            return String(text[..<position])
                        }
                    }
                    inWord = false
                }
                else {
                    inWord = true
                    if protectsPairs {
                        if asciiBracketPairs[bytes[position]] != nil {
                            depth += 1
                        }
                        else if asciiBracketClosers.contains(bytes[position]) {
                            depth -= 1
                        }
                    }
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
        try sourceSections(in: source, range: range, deadline: deadline, permitsLatinAndDigits: false)?
            .boundaries
    }

    /// 业务作用：以真实空格与强阿拉伯方向找到长行可以独立整形的字节锚点。
    /// 参数说明:
    /// - source: 拥有完整当前物理行的固定正文。
    /// - range: 需要验证的完整原物理行。
    /// - deadline: 字节扫描和字体测量共用的实际截止。
    /// - permitsLatinAndDigits: 是否允许有界的数字、拉丁与希伯来字母及数字标点混排。
    /// - permitsNumericPunctuation: 调用方会复验当前排版中的数字标点时为真。
    /// - permitsPairedPunctuation: 当前排版会复验保留完整配对的 ASCII 括号时为真。
    /// - permitsTabs: 当前排版会按实际视觉行复验真实制表位时为真。
    /// - permitsDirectionalIsolates: 调用方会保留原文完整双向隔离范围时为真。
    /// 返回：已确认的原字节边界、混排状态及括号证据；方向或配对超出证据时为空。
    public static func sourceSections(
        in source: PieceTree,
        range: ByteRange,
        deadline: ContinuousClock.Instant,
        permitsLatinAndDigits: Bool,
        permitsNumericPunctuation: Bool = false,
        permitsPairedPunctuation: Bool = false,
        permitsTabs: Bool = false,
        permitsDirectionalIsolates: Bool = false
    ) throws -> (boundaries: [Boundary], mixed: Bool, pairedPunctuation: Bool)? {
        try sourceSections(
            in: source,
            range: range,
            deadline: deadline,
            permitsLatinAndDigits: permitsLatinAndDigits,
            permitsNumericPunctuation: permitsNumericPunctuation,
            permitsPairedPunctuation: permitsPairedPunctuation,
            permitsTabs: permitsTabs,
            permitsDirectionalIsolates: permitsDirectionalIsolates,
            permitsDirectionalEmbeddings: false
        ).map { ($0.boundaries, $0.mixed, $0.pairedPunctuation) }
    }

    /// 业务作用：向原生软换行交付原文切分端点和需要在视口保留的显式方向范围。
    /// 参数说明:
    /// - source: 包含实际物理行的不可变正文。
    /// - range: 排除原行结束符的完整原字节范围。
    /// - deadline: 原文扫描与原生排版共用的截止。
    /// - permitsLatinAndDigits: 调用方能按原文恢复混排方向时为真。
    /// - permitsNumericPunctuation: 调用方能保留原数字词时为真。
    /// - permitsPairedPunctuation: 调用方能保留完整括号对时为真。
    /// - permitsTabs: 调用方采用实际 Tab 停靠时为真。
    /// - permitsDirectionalIsolates: 调用方会保留完整原文隔离范围时为真。
    /// - permitsDirectionalEmbeddings: 调用方会保留由 PDF 或所属隔离的 PDI 闭合的嵌入与覆盖时为真。
    /// - permitsDirectionalMarks: 调用方让 TextKit 在原文位置解析 ALM、LRM 与 RLM 时为真。
    /// 返回：源端点、混排与实际成对范围的证据；原文不足以支持安全续排时为空。
    public static func sourceSections(
        in source: PieceTree,
        range: ByteRange,
        deadline: ContinuousClock.Instant,
        permitsLatinAndDigits: Bool,
        permitsNumericPunctuation: Bool = false,
        permitsPairedPunctuation: Bool = false,
        permitsTabs: Bool = false,
        permitsDirectionalIsolates: Bool = false,
        permitsDirectionalEmbeddings: Bool,
        permitsDirectionalMarks: Bool = false
    ) throws -> (
        boundaries: [Boundary], mixed: Bool, pairedPunctuation: Bool, isolates: Bool, embeddings: Bool
    )? {
        guard
            let evidence = try scanSections(
                in: source,
                range: range,
                deadline: deadline,
                permitsLatinAndDigits: permitsLatinAndDigits,
                permitsNumericPunctuation: permitsNumericPunctuation,
                permitsPairedPunctuation: permitsPairedPunctuation,
                permitsTabs: permitsTabs,
                permitsDirectionalIsolates: permitsDirectionalIsolates,
                permitsDirectionalEmbeddings: permitsDirectionalEmbeddings,
                permitsDirectionalMarks: permitsDirectionalMarks,
                tabAnchorCharacters: targetCharacters,
                directionalAnchorCharacters: targetCharacters
            )
        else {
            return nil
        }
        return (
            evidence.boundaries, evidence.mixed, evidence.pairedPunctuation, evidence.isolates,
            evidence.embeddings
        )
    }

    /// 业务作用：在一次原字节扫描中记录整形切口、完整括号与末尾制表的方向条件。
    /// 参数说明:
    /// - source: 用于测量的完整不可变正文。
    /// - range: 排除实际行结束符的源范围。
    /// - deadline: 原文扫描和取证共用的截止。
    /// - permitsLatinAndDigits: 调用方可以恢复混排方向时为真。
    /// - permitsNumericPunctuation: 调用方可以整体处理数字标点时为真。
    /// - permitsPairedPunctuation: 调用方会保留整个括号作用域时为真。
    /// - permitsTabs: 调用方可复验真实制表位置时为真。
    /// - permitsDirectionalIsolates: 调用方能按原文复验完整隔离范围时为真。
    /// - permitsDirectionalEmbeddings: 调用方能按原文复验完整嵌入与覆盖范围时为真。
    /// - permitsDirectionalMarks: 调用方能保留零宽强方向标记及其相邻正文时为真。
    /// - tabAnchorCharacters: 发现真实制表符后，各段实际方向证据的目标字符数。
    /// - directionalAnchorCharacters: 无 Tab 显式方向范围的实际方向证据目标字符数。
    /// 返回：已确认的边界与行末制表证据；任意原文片段缺少资格时为空。
    private static func scanSections(
        in source: PieceTree,
        range: ByteRange,
        deadline: ContinuousClock.Instant,
        permitsLatinAndDigits: Bool,
        permitsNumericPunctuation: Bool,
        permitsPairedPunctuation: Bool,
        permitsTabs: Bool,
        permitsDirectionalIsolates: Bool,
        permitsDirectionalEmbeddings: Bool,
        permitsDirectionalMarks: Bool,
        tabAnchorCharacters: Int,
        directionalAnchorCharacters: Int
    ) throws -> (
        boundaries: [Boundary], mixed: Bool, pairedPunctuation: Bool, tabbed: Bool, trailingTabs: Bool,
        isolates: Bool, embeddings: Bool, marks: Bool
    )? {
        guard range.lower >= 0, range.lower < range.upper, range.upper <= source.byteCount,
            range.count <= ASCIITabColumns.maximumBytes,
            source.isBoundary(range.lower), source.isBoundary(range.upper)
        else {
            return nil
        }
        let text = try source.slicing(range)
        var result = [Boundary(character: 0, byte: range.lower)]
        var mixedBoundaries = result
        var characters = 0
        var sectionStart = 0
        var mixedStart = 0
        var word = 0
        var markBase: MarkBase?
        var chunkStart = range.lower
        var hasArabic = false
        var hasMixed = false
        var hasPairs = false
        var hasTabs = false
        var trailingTabs = false
        var hasIsolates = false
        var hasEmbeddings = false
        var hasDirectionMarks = false
        var previousStrongWord: (character: Int, byte: Int)?
        var closingBrackets: [UInt8] = []
        var directionScopes: [(isolates: Bool, bracketDepth: Int)] = []
        do {
            try text.forEachChunk(maximumBytes: 65_536) { chunk in
                try requireTime(until: deadline)
                let bytes = chunk.bytes()
                var offset = 0
                while offset < bytes.count {
                    let first = bytes[offset]
                    characters += 1
                    if first == 32 || permitsTabs && first == 9 {
                        // Tab 分隔原文，但可能移动相邻方向字串。使用混排锚点保留实际强方向。
                        hasMixed = hasMixed || first == 9
                        hasTabs = hasTabs || first == 9
                        trailingTabs = trailingTabs || first == 9
                        word = 0
                        markBase = nil
                        offset += 1
                        if characters - sectionStart >= targetCharacters {
                            sectionStart = characters
                            result.append(Boundary(character: characters, byte: chunkStart + offset))
                        }
                        continue
                    }
                    trailingTabs = false
                    guard word < targetCharacters else {
                        throw Refusal.unsupported
                    }
                    if first == 0xE2, bytes.count - offset >= 3,
                        bytes[offset + 1] == 0x80, (0x8C...0x8D).contains(bytes[offset + 2])
                    {
                        // 零宽连接控制属于前一个阿拉伯字形簇并改变相邻连写，不能被当作空格、切口或独立强方向。
                        guard markBase == .arabic else {
                            throw Refusal.unsupported
                        }
                        word += 1
                        offset += 3
                        continue
                    }
                    if permitsLatinAndDigits, first == 0xE2, bytes.count - offset >= 3,
                        let control = directionalScope(
                            second: bytes[offset + 1],
                            third: bytes[offset + 2],
                            permitsIsolates: permitsDirectionalIsolates,
                            permitsEmbeddings: permitsDirectionalEmbeddings
                        )
                    {
                        if control.closes {
                            let closingIndex: Int
                            if control.isolates {
                                // PDI 还会结束所属隔离内尚未关闭的嵌入。必须保留所有这些范围的原文字节。
                                guard let isolate = directionScopes.lastIndex(where: { $0.isolates }) else {
                                    throw Refusal.unsupported
                                }
                                closingIndex = isolate
                            }
                            else {
                                // PDF 只结束当前嵌入，并且不能越过隔离边界。
                                guard directionScopes.last?.isolates == false else {
                                    throw Refusal.unsupported
                                }
                                closingIndex = directionScopes.count - 1
                            }
                            // 跨方向范围的括号需要更大的上下文才能确定方向，不能交给当前切片。
                            guard
                                directionScopes[closingIndex...].allSatisfy({
                                    $0.bracketDepth == closingBrackets.count
                                })
                            else {
                                throw Refusal.unsupported
                            }
                            directionScopes.removeSubrange(closingIndex...)
                        }
                        else {
                            // 同向控制符每次最多增加两级。右到左基级用同一深度限制保留最大 125 级的预算。
                            guard directionScopes.count < maximumDirectionalScopeDepth else {
                                throw Refusal.unsupported
                            }
                            directionScopes.append((control.isolates, closingBrackets.count))
                        }
                        hasMixed = true
                        hasIsolates = hasIsolates || control.isolates
                        hasEmbeddings = hasEmbeddings || !control.isolates
                        markBase = nil
                        word += 1
                        offset += 3
                        continue
                    }
                    if permitsLatinAndDigits, permitsDirectionalMarks, bytes.count - offset >= 2,
                        first == 0xD8 && bytes[offset + 1] == 0x9C
                            || first == 0xE2 && bytes.count - offset >= 3 && bytes[offset + 1] == 0x80
                                && (0x8E...0x8F).contains(bytes[offset + 2])
                    {
                        // 标记改变原文方向而不占用字宽。续排切口仍要以实际可见阿拉伯字母为证据。
                        hasMixed = true
                        hasDirectionMarks = true
                        markBase = nil
                        word += 1
                        offset += first == 0xD8 ? 2 : 3
                        continue
                    }
                    if permitsLatinAndDigits, permitsPairedPunctuation,
                        asciiBracketPairs[first] != nil || asciiBracketClosers.contains(first)
                    {
                        // 括号方向可能依赖内部和此前的实际字母。完整配对才能留在同一个整形片段。
                        if let expected = asciiBracketPairs[first] {
                            // Unicode 双向配对栈只有 63 层。超过实测边界不能沿部分配对决定方向。
                            guard closingBrackets.count < 63 else {
                                throw Refusal.unsupported
                            }
                            closingBrackets.append(expected)
                        }
                        else {
                            guard closingBrackets.count > (directionScopes.last?.bracketDepth ?? 0),
                                closingBrackets.popLast() == first
                            else {
                                throw Refusal.unsupported
                            }
                        }
                        hasMixed = true
                        hasPairs = true
                        markBase = nil
                        word += 1
                        offset += 1
                        continue
                    }
                    let asciiLatin = first < 128 && isStrongLatinLetter(UInt16(first))
                    if permitsLatinAndDigits,
                        (48...57).contains(first) || asciiLatin || asciiSentencePunctuation.contains(first)
                            || permitsNumericPunctuation && asciiNumericPunctuation.contains(first)
                    {
                        hasMixed = true
                        markBase = asciiLatin ? .latin : nil
                        word += 1
                        offset += 1
                        continue
                    }
                    if permitsLatinAndDigits, (0xC3...0xC9).contains(first), offset + 1 < bytes.count {
                        let scalar = UInt16(first & 31) << 6 | UInt16(bytes[offset + 1] & 63)
                        // 带变音符号的预组拉丁字母仍是强左到右字母。保留两枚原字节且不改变阿拉伯续排锚点。
                        guard isStrongLatinLetter(scalar) else {
                            throw Refusal.unsupported
                        }
                        hasMixed = true
                        markBase = .latin
                        word += 1
                        offset += 2
                        continue
                    }
                    if permitsLatinAndDigits, first == 0xE1, offset + 2 < bytes.count {
                        let scalar =
                            UInt16(first & 15) << 12 | UInt16(bytes[offset + 1] & 63) << 6
                            | UInt16(bytes[offset + 2] & 63)
                        // Latin Extended Additional 的三枚原字节仍对应一个强左到右单元，原生整形保留实际字形。
                        guard isStrongLatinLetter(scalar) else {
                            throw Refusal.unsupported
                        }
                        hasMixed = true
                        markBase = .latin
                        word += 1
                        offset += 3
                        continue
                    }
                    if permitsLatinAndDigits, (0xCC...0xCD).contains(first), offset + 1 < bytes.count {
                        let scalar = UInt16(first & 31) << 6 | UInt16(bytes[offset + 1] & 63)
                        // 原组合字形必须拥有同一词内的拉丁基字母，数字、分隔符和方向控制都不能提供附着证据。
                        guard markBase == .latin, isLatinCombiningMark(scalar) else {
                            throw Refusal.unsupported
                        }
                        word += 1
                        offset += 2
                        continue
                    }
                    if permitsLatinAndDigits, (0xD6...0xD7).contains(first), offset + 1 < bytes.count {
                        let scalar = UInt16(first & 31) << 6 | UInt16(bytes[offset + 1] & 63)
                        // 希伯来字母采用强 R，阿拉伯字母采用 AL。将两者交给同一原生片段保留数字的原方向，不在希伯来字母处建立横向接缝。
                        if isStrongHebrewLetter(scalar) {
                            markBase = .hebrew(0)
                        }
                        else {
                            // 原附标须属于正在扫描的希伯来字母。孤立附标或第三个附标超出当前的组合字形证据。
                            guard PlainHebrewLine.isMark(scalar), case .hebrew(let marks) = markBase,
                                marks < 2
                            else {
                                throw Refusal.unsupported
                            }
                            markBase = .hebrew(marks + 1)
                        }
                        hasMixed = true
                        word += 1
                        offset += 2
                        continue
                    }
                    if permitsLatinAndDigits, permitsNumericPunctuation, first == 0xE2,
                        bytes.count - offset >= 3,
                        bytes[offset + 1] == 0x88, bytes[offset + 2] == 0x92
                    {
                        // Unicode 负号参与原数字串的方向解析。保留 UTF-8 原字节和一个 UTF-16 单元。
                        hasMixed = true
                        markBase = nil
                        word += 1
                        offset += 3
                        continue
                    }
                    guard offset + 1 < bytes.count, (216...219).contains(first) else {
                        throw Refusal.unsupported
                    }
                    let scalar = UInt16(first & 31) << 6 | UInt16(bytes[offset + 1] & 63)
                    if permitsLatinAndDigits,
                        (0x0660...0x0669).contains(scalar) || (0x06F0...0x06F9).contains(scalar)
                            || scalar == 0x061B || scalar == 0x061F || scalar == 0x06D4
                            || permitsNumericPunctuation && isNumericPunctuation(scalar)
                    {
                        // 阿拉伯语句末标点的强方向会影响相邻数字，由 TextKit 解析原文，但续排锚点仍使用可见阿拉伯字母。
                        hasMixed = true
                        markBase = nil
                        word += 1
                        offset += 2
                        continue
                    }
                    let letter = isStrongArabicLetter(scalar)
                    let mark = (0x064B...0x065F).contains(scalar) || scalar == 0x0670
                    // 额外方向字符及孤立附标需要更长原生上下文；过大的整形词也不能在窗口边缘截断。
                    guard letter || mark && markBase == .arabic else {
                        throw Refusal.unsupported
                    }
                    if permitsLatinAndDigits, letter, word == 0, closingBrackets.isEmpty,
                        directionScopes.isEmpty
                    {
                        let here = (character: characters - 1, byte: chunkStart + offset)
                        let needsContext = hasTabs || hasIsolates || hasEmbeddings || hasDirectionMarks
                        let target =
                            hasTabs
                            ? tabAnchorCharacters
                            : (needsContext ? directionalAnchorCharacters : targetCharacters)
                        if here.character - mixedStart >= target {
                            let context = previousStrongWord.flatMap { word in
                                needsContext && word.character > mixedStart ? word : nil
                            }
                            // 从作用域之外的强字母续排。保留同一片段内的前一强词，接缝不用再排完整前段。
                            mixedStart = here.character
                            mixedBoundaries.append(
                                Boundary(character: here.character, byte: here.byte, tabContextStart: context)
                            )
                        }
                        previousStrongWord = here
                    }
                    hasArabic = true
                    markBase = .arabic
                    word += 1
                    offset += 2
                }
                chunkStart += bytes.count
            }
        }
        catch Refusal.unsupported {
            return nil
        }
        guard hasArabic, closingBrackets.isEmpty, directionScopes.isEmpty else {
            return nil
        }
        if hasMixed {
            mixedBoundaries.append(Boundary(character: characters, byte: range.upper))
            // 双向作用域无法在规定窗口内走到强阿拉伯字母时，拒绝使用部分方向证据。
            guard
                zip(mixedBoundaries, mixedBoundaries.dropFirst()).allSatisfy({
                    $1.character - $0.character <= maximumMixedSectionCharacters
                })
            else {
                return nil
            }
            return (
                mixedBoundaries, true, hasPairs, hasTabs, trailingTabs, hasIsolates, hasEmbeddings,
                hasDirectionMarks
            )
        }
        if result.last?.byte != range.upper {
            result.append(Boundary(character: characters, byte: range.upper))
        }
        return (result, false, false, false, false, false, false, false)
    }

    /// 业务作用：让资格扫描与实际软换行共用同一组需要保留原词的数字标点。
    /// 参数说明:
    /// - scalar: 原文中已经确认的 UTF-16 单元。
    /// 返回：该标点需要原词内的方向上下文时为真。
    public static func isNumericPunctuation(_ scalar: UInt16) -> Bool {
        scalar < 128 && asciiNumericPunctuation.contains(UInt8(scalar))
            || scalar == 0x060C || (0x066A...0x066C).contains(scalar) || scalar == 0x2212
    }

    /// 业务作用：让软换行沿已确认的原文括号范围恢复完整双向配对。
    /// 参数说明:
    /// - scalar: 真实原文中的一个 UTF-16 单元。
    /// 返回：支持的开括号为一、闭括号为负一，其它原字形不改变配对上下文。
    public static func pairedPunctuationDepthChange(_ scalar: UInt16) -> Int {
        guard scalar < 128 else {
            return 0
        }
        let byte = UInt8(scalar)
        if asciiBracketPairs[byte] != nil {
            return 1
        }
        return asciiBracketClosers.contains(byte) ? -1 : 0
    }

    /// 业务作用：使软换行视口能够沿完整 Unicode 隔离范围还原原文字形和方向。
    /// 参数说明:
    /// - scalar: 当前已确认原文中的实际 UTF-16 单元。
    /// 返回：LRI、RLI、FSI 提高一层，PDI 降低一层，其它字符不改变隔离边界。
    public static func directionalIsolateDepthChange(_ scalar: UInt16) -> Int {
        if (0x2066...0x2068).contains(scalar) {
            return 1
        }
        return scalar == 0x2069 ? -1 : 0
    }

    /// 业务作用：让软换行视口保留显式嵌入与覆盖的全部原文及其原生方向。
    /// 参数说明:
    /// - scalar: 当前原文的单个 UTF-16 单元。
    /// 返回：LRE、RLE、LRO 和 RLO 提高一层，PDF 降低一层，其它字符不改变嵌入边界。
    public static func directionalEmbeddingDepthChange(_ scalar: UInt16) -> Int {
        switch scalar {
        case 0x202A, 0x202B, 0x202D, 0x202E:
            return 1
        case 0x202C:
            return -1
        default:
            return 0
        }
    }

    /// 业务作用：识别会影响原文排序且可能与可见字符共用原生停靠位置的强方向标记。
    /// 参数说明:
    /// - scalar: 原文中的单个 UTF-16 单元。
    /// 返回：ALM、LRM 或 RLM 为真，其它字符依照其实际方向与字形测量。
    public static func isDirectionalMark(_ scalar: UInt16) -> Bool {
        scalar == 0x061C || scalar == 0x200E || scalar == 0x200F
    }

    /// 业务作用：从扫描到的原 UTF-8 边界区分隔离、嵌入、覆盖与各自的闭合字符。
    /// 参数说明:
    /// - second: 以 E2 开头的原标量第二个字节。
    /// - third: 完整原标量的第三个字节。
    /// - permitsIsolates: 调用方可以用完整隔离范围建立原生证据时为真。
    /// - permitsEmbeddings: 调用方可以用完整嵌入或覆盖范围建立原生证据时为真。
    /// 返回：允许且已知的范围类别与开闭标记，其它字符返回空。
    private static func directionalScope(
        second: UInt8,
        third: UInt8,
        permitsIsolates: Bool,
        permitsEmbeddings: Bool
    ) -> (isolates: Bool, closes: Bool)? {
        if permitsIsolates, second == 0x81, (0xA6...0xA9).contains(third) {
            return (true, third == 0xA9)
        }
        if permitsEmbeddings, second == 0x80, (0xAA...0xAE).contains(third) {
            return (false, third == 0xAC)
        }
        return nil
    }

    /// 业务作用：用真实强 AL 字母确定长行上下文和续排锚点，字母形态仍由原生字体按原文决定。
    /// 参数说明:
    /// - scalar: 当前原文的 Unicode 标量。
    /// 返回：基本阿拉伯字母、伸展符或波斯语常用的六个扩展字母为真。
    public static func isStrongArabicLetter(_ scalar: UInt16) -> Bool {
        switch scalar {
        case 0x0620...0x064A, 0x067E, 0x0686, 0x0698, 0x06A9, 0x06AF, 0x06CC:
            return true
        default:
            return false
        }
    }

    /// 业务作用：识别阿拉伯文混排中由 TextKit 解析为强 R 的希伯来字母。
    /// 参数说明:
    /// - scalar: 当前原文的 Unicode 标量。
    /// 返回：基本希伯来字母（含末形）为真，其它符号走各自的布局证据。
    public static func isStrongHebrewLetter(_ scalar: UInt16) -> Bool {
        (0x05D0...0x05EA).contains(scalar)
    }

    /// 业务作用：原文扫描和原生视行续排共用已验证的强左到右拉丁字母范围。
    /// 参数说明:
    /// - scalar: 当前原文的 Unicode 标量。
    /// 返回：ASCII、Latin-1 Supplement、Latin Extended-A、Latin Extended-B 或 Latin Extended Additional
    /// 中已经支持的拉丁字母为真。
    public static func isStrongLatinLetter(_ scalar: UInt16) -> Bool {
        (65...90).contains(scalar) || (97...122).contains(scalar)
            || (0x00C0...0x00D6).contains(scalar) || (0x00D8...0x00F6).contains(scalar)
            || (0x00F8...0x024F).contains(scalar) || (0x1E00...0x1EFF).contains(scalar)
    }

    /// 业务作用：识别常用拉丁字母规范分解产生的附标，保留真实组合字形的原字节。
    /// 参数说明:
    /// - scalar: 源文中候选组合附标的 Unicode 标量。
    /// 返回：属于已支持的拉丁规范附标范围时为真，调用方还须确认附着字母。
    private static func isLatinCombiningMark(_ scalar: UInt16) -> Bool {
        switch scalar {
        case 0x0300...0x0304, 0x0306...0x030C, 0x031B, 0x0323...0x0328, 0x032D...0x032E,
            0x0330...0x0331:
            return true
        default:
            return false
        }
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
