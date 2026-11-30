import Foundation

struct KanaWidthCorrection: Sendable {
    private(set) var width = 0.0
    private var error = 0.0

    /// 业务作用：累计全角假名字形的少量实测宽度差，同时抵消长前缀逐字累加的舍入误差。
    /// 参数说明:
    /// - delta: 分解组合相对实际基字原生宽度的差值。
    /// 返回：可继续用于同一正文前缀的累计差值。
    mutating func add(_ delta: Double) {
        let corrected = delta - error
        let updated = width + corrected
        error = (updated - width) - corrected
        width = updated
    }
}

public struct FullwidthKanaMetrics: Sendable, Equatable {
    public struct MarkedKana: Hashable, Sendable {
        public let base: UInt16
        public let mark: UInt16
    }

    public static let supportedMarkedKana: [MarkedKana] =
        PlainHanLine.voicedKanaBases.sorted().map { MarkedKana(base: $0, mark: 0x3099) }
        + PlainHanLine.semivoicedKanaBases.sorted().map { MarkedKana(base: $0, mark: 0x309A) }

    let glyphs: EastAsianGlyphMetrics
    private let corrections: [MarkedKana: Double]
    private let alternateCorrections: [MarkedKana: Double]

    /// 业务作用：让全角假名窗口读取已按真实段首确认的主步距。
    /// 参数说明: 无。
    /// 返回：许可集合内第一个假名实际采用的原生步距。
    public var primaryAdvance: Double {
        glyphs.primaryAdvance
    }

    /// 业务作用：固定原生全角假名的实际步距分组，确保字宽不从标量名称或 Unicode 宽度类别推断。
    /// 参数说明:
    /// - advances: 每个受支持标量在同一原生字体设置下确认的横向步距。
    /// 返回：完整集合采用一或两种有限正步距时建立度量。缺字或更多步距时为空。
    public init?(advances: [UInt16: Double]) {
        guard
            let glyphs = EastAsianGlyphMetrics(
                advances: advances,
                scalars: PlainHanLine.fullwidthKanaScalars,
                maximumGroups: 2
            )
        else {
            return nil
        }
        self.glyphs = glyphs
        corrections = [:]
        alternateCorrections = [:]
    }

    /// 业务作用：在纯假名索引对外提供现有的步距检查入口。
    /// 参数说明:
    /// - glyphs: 已经按纯全角假名完整集合验证的字形步距。
    /// - corrections: 当前原生分解组合相对基字的实测距离差。
    /// - alternateCorrections: 从原汉字继承次级级联时的原生距离差。
    /// 返回：同一测量的纯假名度量。
    init(
        glyphs: EastAsianGlyphMetrics,
        corrections: [MarkedKana: Double] = [:],
        alternateCorrections: [MarkedKana: Double] = [:]
    ) {
        self.glyphs = glyphs
        self.corrections = corrections
        self.alternateCorrections = alternateCorrections
    }

    /// 业务作用：为当前原生字体记录分解组合的实际宽度，防止将附标位置误当成对应预组字形。
    /// 参数说明:
    /// - advances: 所有已知分解组合从当前原生段落获得的总宽度。
    /// 返回：原生宽度完整且在排版上限内时得到可复验的度量，否则为空。
    public func measuringMarks(_ advances: [MarkedKana: Double]) -> Self? {
        guard glyphs.kanaCompanion == nil,
            let corrections = Self.corrections(from: advances, glyphs: glyphs, context: .ordinary)
        else {
            return nil
        }
        return Self(glyphs: glyphs, corrections: corrections)
    }

    /// 业务作用：固定同一汉字或韩文混排行的分解组合原生宽度，包括实际采用的次级假名段。
    /// 参数说明:
    /// - glyphs: 完整物理段首的已验证混排字距。
    /// - advances: 正常级联中完整分解组合的实测宽度。
    /// - alternateAdvances: 需要次级假名段时实测的同一组合宽度。
    /// 返回：全部实际可达的字体状态均具备完整证据时提供混排度量。
    public static func measuringMixedMarks(
        glyphs: EastAsianGlyphMetrics,
        advances: [MarkedKana: Double],
        alternateAdvances: [MarkedKana: Double]
    ) -> Self? {
        guard glyphs.kanaCompanion != nil, glyphs.hasKanaContext == !alternateAdvances.isEmpty,
            let corrections = Self.corrections(from: advances, glyphs: glyphs, context: .ordinary)
        else {
            return nil
        }
        let alternate =
            glyphs.hasKanaContext
            ? Self.corrections(from: alternateAdvances, glyphs: glyphs, context: .alternate)
            : [:]
        guard let alternate else {
            return nil
        }
        return Self(glyphs: glyphs, corrections: corrections, alternateCorrections: alternate)
    }

    /// 业务作用：只在同一原生字体和级联状态下比较分解组合与它的基字步距。
    /// 参数说明:
    /// - advances: 当前字体状态已实测的全部分解组合。
    /// - glyphs: 同一字体状态所在的完整步距表。
    /// - context: 分解组合实际继承的假名级联状态。
    /// 返回：可安全累计的完整差值，未确认或可能使前缀无序时为空。
    private static func corrections(
        from advances: [MarkedKana: Double],
        glyphs: EastAsianGlyphMetrics,
        context: EastAsianGlyphMetrics.KanaContext
    ) -> [MarkedKana: Double]? {
        guard advances.count == Self.supportedMarkedKana.count else {
            return nil
        }
        var measured: [MarkedKana: Double] = [:]
        for word in Self.supportedMarkedKana {
            guard let advance = advances[word], advance.isFinite, advance > 0, advance <= 4096 else {
                return nil
            }
            var counts = EastAsianGlyphMetrics.Counts()
            var selected = context
            counts.add(glyphs.group(of: word.base, context: &selected))
            let delta = advance - glyphs.distance(total: 1, counts: counts)
            // 只有完成组合后的前缀保持有序，横向查找才可复用同一稀疏索引。
            guard delta >= -0.000_000_001 else {
                return nil
            }
            if delta > 0.000_000_001 {
                measured[word] = delta
            }
        }
        return measured
    }

    /// 业务作用：将已确认的分解字形宽度与同一位置的实际基字距离联系起来。
    /// 参数说明:
    /// - base: 原文紧邻的基字。
    /// - mark: 原文附标。
    /// - context: 基字已确定的原始假名段状态。
    /// 返回：在当前原生字体下测得的组合宽度差。
    func correction(
        for base: UInt16,
        mark: UInt16,
        context: EastAsianGlyphMetrics.KanaContext = .ordinary
    ) -> Double {
        let pair = MarkedKana(base: base, mark: mark)
        return (context == .alternate ? alternateCorrections[pair] : corrections[pair]) ?? 0
    }

    /// 业务作用：同一步距时继续复用正文的固定坐标，避免扫描不需要宽度索引的长行。
    /// 参数说明: 无。
    /// 返回：全部已验证标量使用相同步距时为真。
    public var isUniform: Bool {
        glyphs.isUniform
    }

    /// 业务作用：为原生换行校准提供实际最窄字形，得出任一视觉行可达到的最大字形数。
    /// 参数说明: 无。
    /// 返回：用于实际原生排版校准的标量及已确认步距。
    public var narrowestGlyph: (scalar: UInt16, advance: Double) {
        glyphs.narrowestGlyph
    }

    /// 业务作用：超窄软换行仍须展示完整首字形，量出最大独立字形或组合的实际宽度。
    /// 参数说明: 无。
    /// 返回：当前字体在已确认的字形范围内可能使用的最大步距。
    public var maximumClusterAdvance: Double {
        var width = glyphs.maximumAdvance
        for (context, values) in [
            (EastAsianGlyphMetrics.KanaContext.ordinary, corrections), (.alternate, alternateCorrections),
        ] {
            for (pair, addition) in values {
                var selected = context
                var counts = EastAsianGlyphMetrics.Counts()
                counts.add(glyphs.group(of: pair.base, context: &selected))
                width = max(width, glyphs.distance(total: 1, counts: counts) + addition)
            }
        }
        return width
    }

    /// 业务作用：为原生视口逐项复验两种宽度，不能只用相同的行末坐标掩盖互换的字形距离。
    /// 参数说明:
    /// - units: 一条完整视觉行上的原始独立假名。
    /// 返回：同一视觉行从行首到每个字符末尾的实际横向距离，包含非法或超量原文时为空。
    public func caretPositions(in units: String.UTF16View) -> [Double]? {
        guard units.count <= 8192 else {
            return nil
        }
        return glyphs.caretPositions(in: units)
    }

    /// 业务作用：用实际基字步距核对分解假名，附标处保留原始 UTF-16 单元且不产生独立插入点。
    /// 参数说明:
    /// - units: 当前完整全角假名片段的原始 UTF-16，保留实际附标。
    /// - startingAt: 片段之前真实原文已确认的假名级联状态。
    /// 返回：以原文位置对齐的几何，完整字形内的端点为空；任何未确认组合使整份结果为空。
    public func markedCaretPositions(
        in units: String.UTF16View,
        startingAt: EastAsianGlyphMetrics.KanaContext = .ordinary
    ) -> [Double?]? {
        var context = startingAt
        return markedCaretPositions(in: units, advancingContext: &context)
    }

    /// 业务作用：沿同一原文顺序核对分解字形端点，让相邻视觉行继承原文假名级联。
    /// 参数说明:
    /// - units: 当前视觉行未经规范化的完整 UTF-16。
    /// - advancingContext: 从实际前文取得的级联，仅在全部有效时推进至当前行末。
    /// 返回：从当前行原点起算的完整坐标，组合内部无光标位置；范围无法验证时为空。
    public func markedCaretPositions(
        in units: String.UTF16View,
        advancingContext: inout EastAsianGlyphMetrics.KanaContext
    ) -> [Double?]? {
        guard units.count <= 65_536 else {
            return nil
        }
        var previous: UInt16 = 0
        var glyphCount = 0
        var counts = EastAsianGlyphMetrics.Counts()
        var context = advancingContext
        var correction = KanaWidthCorrection()
        var positions: [Double?] = []
        positions.reserveCapacity(units.count + 1)
        for scalar in units {
            if PlainHanLine.isFullwidthKanaMark(scalar) {
                guard PlainHanLine.permitsFullwidthKanaMark(scalar, after: previous) else {
                    return nil
                }
                positions.append(nil)
                correction.add(self.correction(for: previous, mark: scalar, context: context))
            }
            else {
                guard glyphs.containsGlyph(scalar) else {
                    return nil
                }
                positions.append(glyphs.distance(total: glyphCount, counts: counts) + correction.width)
                glyphCount += 1
                counts.add(glyphs.group(of: scalar, context: &context))
            }
            previous = scalar
        }
        positions.append(glyphs.distance(total: glyphCount, counts: counts) + correction.width)
        advancingContext = context
        return positions
    }

}

public struct FullwidthKanaWrapMetrics: Sendable, Equatable {
    public let glyphs: FullwidthKanaMetrics
    public let width: Double
    public let columns: Int
    public let includesMarks: Bool
    let fittingWidth: Double

    /// 业务作用：将当前容器和实际字体证据与原生验证的断行容量绑定。
    /// 参数说明:
    /// - glyphs: 按真实物理行首选择的当前字体步距。
    /// - width: 当前容器的实际排版宽度。
    /// - columns: 最窄真实字形的原生容纳上限。
    /// - fittingWidth: 当前原生引擎允许的实际视觉行拟合上界。
    /// - includesMarks: 当前度量需要复验完整分解假名，包括与基字等宽的组合。
    /// 返回：有限且单行内可以有界验证的原生度量，失配时为空。
    public init?(
        glyphs: FullwidthKanaMetrics,
        width: Double,
        columns: Int,
        fittingWidth: Double,
        includesMarks: Bool = false
    ) {
        guard (!glyphs.isUniform || includesMarks), width.isFinite, width > 0, (1...8192).contains(columns),
            width / glyphs.narrowestGlyph.advance <= 8192,
            fittingWidth.isFinite, (width...width + 0.01).contains(fittingWidth)
        else {
            return nil
        }
        self.glyphs = glyphs
        self.width = width
        self.columns = columns
        self.fittingWidth = fittingWidth
        self.includesMarks = includesMarks
    }
}

struct EastAsianGlyphDistances: Sendable {
    private struct Checkpoint: Sendable {
        var counts = EastAsianGlyphMetrics.Counts()
        var context = EastAsianGlyphMetrics.KanaContext.ordinary
        var marks = 0
        var previous: UInt16 = 0
        var correction = KanaWidthCorrection()

        /// 业务作用：在同一不可变前缀中记录实际字形宽度及其所占的原始附标数。
        /// 参数说明:
        /// - scalar: 已确认原字形的一个 UTF-16 单元。
        /// - metrics: 当前原文字体与已确认步距。
        /// - markedKana: 当前原文已确认的分解假名宽度。
        /// 返回：前缀累计位置更新，附标保留原文字位置。
        mutating func append(
            _ scalar: UInt16,
            metrics: EastAsianGlyphMetrics,
            markedKana: FullwidthKanaMetrics?
        ) {
            if let markedKana, PlainHanLine.isFullwidthKanaMark(scalar) {
                marks += 1
                correction.add(markedKana.correction(for: previous, mark: scalar, context: context))
            }
            else {
                counts.add(metrics.group(of: scalar, context: &context))
            }
            if markedKana != nil {
                previous = scalar
            }
        }

        /// 业务作用：把索引记录的基字宽度和真实分解字体的附标差值共同换算为全行坐标。
        /// 参数说明:
        /// - character: 前缀已读取的原始 UTF-16 单元数。
        /// - metrics: 已确认的基字实际步距。
        /// 返回：该前缀的完整原生横向距离。
        func distance(through character: Int, metrics: EastAsianGlyphMetrics) -> Double {
            metrics.distance(total: character - marks, counts: counts) + correction.width
        }
    }

    let metrics: EastAsianGlyphMetrics
    let width: Double
    private let text: PieceTree
    let markedKana: FullwidthKanaMetrics?
    private let checkpoints: [Checkpoint]
    private static let interval = 1024

    /// 业务作用：为已确认的三字节东亚文字建立实际字形步距的有界前缀计数。
    /// 参数说明:
    /// - text: 已由共享正文证明为对应独立三字节字形集合的行切片。
    /// - metrics: 当前原生字形证明的步距及分组。
    /// - markedKana: 已取证的分解假名实际度量，独立字形行为空。
    /// - deadline: 同一行布局的完整测量截止。
    /// 返回：只有整个原文计数成功才交付索引，取消和超时抛出错误。
    init(
        text: PieceTree,
        metrics: EastAsianGlyphMetrics,
        markedKana: FullwidthKanaMetrics? = nil,
        deadline: ContinuousClock.Instant
    ) throws {
        let count = text.byteCount / 3
        var prefix = Checkpoint()
        var checkpoints = [prefix]
        checkpoints.reserveCapacity(count / Self.interval + 1)
        var character = 0
        try text.forEachChunk(maximumBytes: 65_536) { chunk in
            // 逐块复验共同截止与任务权，测量失效时不能发布部分行宽或导航坐标。
            try PlainHanLine.requireTime(until: deadline)
            let bytes = chunk.bytes()
            for index in stride(from: 0, to: bytes.count, by: 3) {
                prefix.append(
                    Self.scalar(in: bytes, at: index),
                    metrics: metrics,
                    markedKana: markedKana
                )
                character += 1
                if character.isMultiple(of: Self.interval) {
                    checkpoints.append(prefix)
                }
            }
        }
        try PlainHanLine.requireTime(until: deadline)
        self.text = text
        self.metrics = metrics
        self.markedKana = markedKana
        self.checkpoints = checkpoints
        width = prefix.distance(through: count, metrics: metrics)
    }

    /// 业务作用：从固定行首到任意真实字符端点求完整距离，只读取一个索引间隔的原文。
    /// 参数说明:
    /// - character: 行内真实 UTF-16 端点。
    /// 返回：合法端点的完整坐标，超出行边界时为空。
    func distance(through character: Int) -> Double? {
        let count = text.byteCount / 3
        guard (0...count).contains(character) else {
            return nil
        }
        if character == count {
            return width
        }
        return prefix(at: character).distance(through: character, metrics: metrics)
    }

    /// 业务作用：裁剪发生在假名段内部时，沿原文恢复窗口起点继承的级联。
    /// 参数说明:
    /// - character: 同一逻辑行内的真实 UTF-16 端点。
    /// 返回：窗口首字符之前的原文级联状态，行外位置为空。
    func kanaContext(before character: Int) -> EastAsianGlyphMetrics.KanaContext? {
        guard (0...text.utf16Count).contains(character) else {
            return nil
        }
        return prefix(at: character).context
    }

    /// 业务作用：从附近共享检查点复原坐标与级联，依赖上下文的片段也不扫描前面整行。
    /// 参数说明:
    /// - character: 已经验证落在真实行范围内的完整端点。
    /// 返回：到目标端点之前完整标量的宽度计数和最终假名段状态。
    private func prefix(at character: Int) -> Checkpoint {
        let block = character / Self.interval
        var prefix = checkpoints[block]
        let bytes = text.bytes(in: ByteRange(block * Self.interval * 3, character * 3))
        for index in stride(from: 0, to: bytes.count, by: 3) {
            prefix.append(
                Self.scalar(in: bytes, at: index),
                metrics: metrics,
                markedKana: markedKana
            )
        }
        return prefix
    }

    /// 业务作用：从横向距离定位某一有界原生片段，不访问此前所有正文。
    /// 参数说明:
    /// - x: 相对完整行首的有限横向距离。
    /// 返回：不越过目标距离的最后一个真实字符端点，无效距离时为空。
    func character(atOrBefore x: Double) -> Int? {
        guard x.isFinite, (0...width).contains(x) else {
            return nil
        }
        let count = text.byteCount / 3
        if x == width {
            return count
        }
        var lower = 0
        var upper = checkpoints.count
        while lower + 1 < upper {
            let middle = lower + (upper - lower) / 2
            // 二分与块内扫描使用同一完整宽度，避免累计附标位移让命中越过原字形。
            let distance = checkpoints[middle].distance(through: middle * Self.interval, metrics: metrics)
            if distance <= x {
                lower = middle
            }
            else {
                upper = middle
            }
        }
        var character = lower * Self.interval
        var prefix = checkpoints[lower]
        let bytes = text.bytes(in: ByteRange(character * 3, min(count, character + Self.interval) * 3))
        for index in stride(from: 0, to: bytes.count, by: 3) {
            prefix.append(
                Self.scalar(in: bytes, at: index),
                metrics: metrics,
                markedKana: markedKana
            )
            if prefix.distance(through: character + 1, metrics: metrics) > x {
                break
            }
            character += 1
        }
        return character
    }

    /// 业务作用：从已经证明为固定三字节的正文中读取完整原标量。
    /// 参数说明:
    /// - bytes: 在真实字形边界截取的原 UTF-8 分块。
    /// - index: 分块内某一完整原标量的起点。
    /// 返回：对应的原 UTF-16 单元。
    private static func scalar(in bytes: [UInt8], at index: Int) -> UInt16 {
        let first = UInt16(bytes[index] & 15)
        let second = UInt16(bytes[index + 1] & 63)
        let third = UInt16(bytes[index + 2] & 63)
        return (first << 12) | (second << 6) | third
    }
}
