import Foundation

public struct FullwidthKanaMetrics: Sendable, Equatable {
    let glyphs: EastAsianGlyphMetrics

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
        guard let glyphs = EastAsianGlyphMetrics(
            advances: advances, scalars: PlainHanLine.fullwidthKanaScalars, maximumGroups: 2
        )
        else {
            return nil
        }
        self.glyphs = glyphs
    }

    /// 业务作用：在纯假名索引对外提供现有的步距检查入口。
    /// 参数说明:
    /// - glyphs: 已经按纯全角假名完整集合验证的字形步距。
    /// 返回：同一测量的纯假名度量。
    init(glyphs: EastAsianGlyphMetrics) {
        self.glyphs = glyphs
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

    /// 业务作用：根据当前字体的实际字形归属识别另一种步距。
    /// 参数说明:
    /// - scalar: 纯假名行内已经确认的原标量。
    /// 返回：该标量采用第二种步距时为真。
    func usesSecondaryAdvance(_ scalar: UInt16) -> Bool {
        glyphs.group(of: scalar) == 1
    }

    /// 业务作用：用整数计数计算完整前缀距离，避免超长行在逐字符浮点累加后偏离真实位置。
    /// 参数说明:
    /// - total: 从原文行首起算的完整标量数。
    /// - secondary: 其中实际使用第二种步距的标量数。
    /// 返回：完整原文前缀的横向距离。
    func distance(total: Int, secondary: Int) -> Double {
        glyphs.distance(total: total, counts: .init(second: secondary))
    }
}

public struct FullwidthKanaWrapMetrics: Sendable, Equatable {
    public let glyphs: FullwidthKanaMetrics
    public let width: Double
    public let columns: Int
    let fittingWidth: Double

    /// 业务作用：将当前容器和实际字体的两种步距与原生验证的断行容量绑定。
    /// 参数说明:
    /// - glyphs: 按真实物理行首选择的当前字体步距。
    /// - width: 当前容器的实际排版宽度。
    /// - columns: 最窄真实字形的原生容纳上限。
    /// - fittingWidth: 当前原生引擎允许的实际视觉行拟合上界。
    /// 返回：有限且单行内可以有界验证的原生度量，失配时为空。
    public init?(glyphs: FullwidthKanaMetrics, width: Double, columns: Int, fittingWidth: Double) {
        guard !glyphs.isUniform, width.isFinite, width > 0, (1...8192).contains(columns),
            width / glyphs.narrowestGlyph.advance <= 8192,
            fittingWidth.isFinite, (width...width + 0.01).contains(fittingWidth)
        else {
            return nil
        }
        self.glyphs = glyphs
        self.width = width
        self.columns = columns
        self.fittingWidth = fittingWidth
    }
}

struct EastAsianGlyphDistances: Sendable {
    private struct Checkpoint: Sendable {
        var counts = EastAsianGlyphMetrics.Counts()
        var context = EastAsianGlyphMetrics.KanaContext.ordinary
    }

    let metrics: EastAsianGlyphMetrics
    let width: Double
    private let text: PieceTree
    private let checkpoints: [Checkpoint]
    private static let interval = 1024

    /// 业务作用：为已确认的三字节东亚文字建立实际字形步距的有界前缀计数。
    /// 参数说明:
    /// - text: 已由共享正文证明为对应独立三字节字形集合的行切片。
    /// - metrics: 当前原生字形证明的步距及分组。
    /// - deadline: 同一行布局的完整测量截止。
    /// 返回：只有整个原文计数成功才交付索引，取消和超时抛出错误。
    init(text: PieceTree, metrics: EastAsianGlyphMetrics, deadline: ContinuousClock.Instant) throws {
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
                let group = metrics.group(of: Self.scalar(in: bytes, at: index), context: &prefix.context)
                prefix.counts.add(group)
                character += 1
                if character.isMultiple(of: Self.interval) {
                    checkpoints.append(prefix)
                }
            }
        }
        try PlainHanLine.requireTime(until: deadline)
        self.text = text
        self.metrics = metrics
        self.checkpoints = checkpoints
        width = metrics.distance(total: count, counts: prefix.counts)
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
        return metrics.distance(total: character, counts: prefix(at: character).counts)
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
            let group = metrics.group(of: Self.scalar(in: bytes, at: index), context: &prefix.context)
            prefix.counts.add(group)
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
            let distance = metrics.distance(total: middle * Self.interval, counts: checkpoints[middle].counts)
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
            let group = metrics.group(of: Self.scalar(in: bytes, at: index), context: &prefix.context)
            prefix.counts.add(group)
            if metrics.distance(total: character + 1, counts: prefix.counts) > x {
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
