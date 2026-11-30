import Foundation

public struct EastAsianGlyphMetrics: Sendable, Equatable {
    public enum KanaContext: Sendable, Equatable {
        case ordinary
        case afterHan
        case alternate
    }

    struct Counts: Sendable {
        var second = 0
        var third = 0

        /// 业务作用：累计已确认的非主步距字形，前缀坐标只保存整数。
        /// 参数说明:
        /// - group: 实际原生字体为该标量分配的步距组。
        /// 返回：更新对应组的计数，主步距由完整字符数扣减得到。
        mutating func add(_ group: UInt8) {
            second += group == 1 ? 1 : 0
            third += group == 2 ? 1 : 0
        }
    }

    public let primaryAdvance: Double
    let kanaCompanion: PlainHanLine.KanaCompanion?
    private let secondaryAdvance: Double
    private let tertiaryAdvance: Double
    private let firstScalar: UInt16
    private let groups: [UInt8]
    private let alternateKanaGroups: [UInt8]
    private let alternateStarters: Set<UInt16>
    private let sampleScalars: [UInt16]

    /// 业务作用：以基本汉字及全角假名的全部实际字形建立原生步距表。
    /// 参数说明:
    /// - advances: 按完整物理行级联逐个测得的横向步距。
    /// - alternateKanaAdvances: 从汉字之后切换级联时，所有全角假名在该连续段中的实际步距。
    /// - alternateStarters: 汉字之后会选择次级级联的假名段首。
    /// 返回：所有场景的字形完整并且共用一至三种有效步距时建立度量。
    public static func hanAndKana(
        advances: [UInt16: Double],
        alternateKanaAdvances: [UInt16: Double] = [:],
        alternateStarters: Set<UInt16> = []
    ) -> Self? {
        Self(
            advances: advances,
            scalars: PlainHanLine.hanAndKanaScalars,
            maximumGroups: 3,
            kanaCompanion: .han,
            alternateKanaAdvances: alternateKanaAdvances,
            alternateStarters: alternateStarters
        )
    }

    /// 业务作用：按物理段首的级联建立预组韩文与全角假名的完整步距表。
    /// 参数说明:
    /// - advances: 原字号下逐个确认的所有预组音节及全角假名字距。
    /// 返回：文字集完整且只需一至三种原生步距时交付度量。
    public static func hangulAndKana(advances: [UInt16: Double]) -> Self? {
        Self(
            advances: advances,
            scalars: PlainHanLine.hangulAndKanaScalars,
            maximumGroups: 3,
            kanaCompanion: .hangul
        )
    }

    /// 业务作用：给已限定的原文字形集合分配确定的步距组，使远端索引可以按原标量直接读取。
    /// 参数说明:
    /// - advances: 同一原生配置下每个合法标量的步距。
    /// - scalars: 所有合法标量，按编码顺序排列。
    /// - maximumGroups: 当前脚本最多允许的不同原生步距。
    /// - kanaCompanion: 混排行与全角假名相邻的文字类别，供索引复验。
    /// - alternateKanaAdvances: 已在真实原文上下文中确认的另一套完整假名字宽。
    /// - alternateStarters: 在汉字之后选择另一套假名字宽的假名段首。
    /// 返回：全量通过后交回紧凑映射，其余标量保留无资格标记。
    init?(
        advances: [UInt16: Double],
        scalars: [UInt16],
        maximumGroups: Int,
        kanaCompanion: PlainHanLine.KanaCompanion? = nil,
        alternateKanaAdvances: [UInt16: Double] = [:],
        alternateStarters: Set<UInt16> = []
    ) {
        let kana = PlainHanLine.fullwidthKanaScalars
        guard advances.count == scalars.count, let first = scalars.first, let last = scalars.last,
            alternateKanaAdvances.isEmpty == alternateStarters.isEmpty,
            alternateKanaAdvances.isEmpty
                || (alternateKanaAdvances.count == kana.count && alternateStarters.isSubset(of: kana))
        else {
            return nil
        }
        var widths: [Double] = []
        var samples: [UInt16] = []
        var groups = [UInt8](repeating: .max, count: Int(last) - Int(first) + 1)
        var alternateGroups = [UInt8](repeating: .max, count: alternateStarters.isEmpty ? 0 : 0x30FC - Int(first) + 1)
        for (isAlternate, repertoire, measured) in [
            (false, scalars, advances),
            (true, alternateStarters.isEmpty ? [] : kana, alternateKanaAdvances),
        ] {
            for scalar in repertoire {
                guard let advance = measured[scalar], (0.015625...4096).contains(advance) else {
                    return nil
                }
                let group: Int
                if let known = widths.firstIndex(of: advance) {
                    group = known
                }
                else {
                    guard widths.count < maximumGroups else {
                        return nil
                    }
                    group = widths.count
                    widths.append(advance)
                    samples.append(scalar)
                }
                if isAlternate {
                    alternateGroups[Int(scalar) - Int(first)] = UInt8(group)
                }
                else {
                    groups[Int(scalar) - Int(first)] = UInt8(group)
                }
            }
        }
        primaryAdvance = widths[0]
        self.kanaCompanion = kanaCompanion
        secondaryAdvance = widths.count > 1 ? widths[1] : widths[0]
        tertiaryAdvance = widths.count > 2 ? widths[2] : widths[0]
        firstScalar = first
        sampleScalars = samples
        self.groups = groups
        alternateKanaGroups = alternateGroups
        self.alternateStarters = alternateStarters
    }

    /// 业务作用：所有字形同宽时复用原字节直算位置，无需扫描全文建立宽度索引。
    /// 参数说明: 无。
    /// 返回：完整字形集合只用一种真实步距时为真。
    public var isUniform: Bool {
        sampleScalars.count == 1
    }

    /// 业务作用：裁剪后的首字位于上下文相关假名段时，从原文检查点恢复级联。
    /// 参数说明: 无。
    /// 返回：混排字形需要额外段首级联证据时为真。
    public var hasKanaContext: Bool {
        !alternateStarters.isEmpty
    }

    /// 业务作用：为混排附标测量提供能够真实触发次级级联的原文段首。
    /// 参数说明: 无。
    /// 返回：级联有次级假名段时，其字节顺序最靠前的有效段首。
    public var alternateKanaStarter: UInt16? {
        alternateStarters.min()
    }

    /// 业务作用：为原生容器校准提供实际最窄字形。
    /// 参数说明: 无。
    /// 返回：实际最窄组的原标量及对应步距。
    public var narrowestGlyph: (scalar: UInt16, advance: Double) {
        if primaryAdvance <= secondaryAdvance && primaryAdvance <= tertiaryAdvance {
            return (sampleScalars[0], primaryAdvance)
        }
        if secondaryAdvance <= tertiaryAdvance {
            return (sampleScalars[1], secondaryAdvance)
        }
        return (sampleScalars[2], tertiaryAdvance)
    }

    /// 业务作用：容器比单个字形还窄时也保留完整字形的可见右端。
    /// 参数说明: 无。
    /// 返回：当前级联中最宽的单个有效字形步距。
    public var maximumAdvance: Double {
        max(primaryAdvance, secondaryAdvance, tertiaryAdvance)
    }

    /// 业务作用：从已经通过该字形集合验证的原文直接定位原生步距组。
    /// 参数说明:
    /// - scalar: 已通过完整脚本资格验证的原 UTF-16 标量。
    /// 返回：实际使用的零起始步距组。
    func group(of scalar: UInt16) -> UInt8 {
        groups[Int(scalar) - Int(firstScalar)]
    }

    /// 业务作用：复验原生可见片段上的标量已属于完整行的字形和级联证据。
    /// 参数说明:
    /// - scalar: 裁剪中将参与排版的单个原标量。
    /// 返回：字形表能提供该标量的位置和步距时为真。
    func containsGlyph(_ scalar: UInt16) -> Bool {
        let index = Int(scalar) - Int(firstScalar)
        return groups.indices.contains(index) && groups[index] != .max
    }

    /// 业务作用：让宽度索引和原生渲染沿相同原字形确定连续假名段的实际级联。
    /// 参数说明:
    /// - scalar: 已验证的行内完整东亚标量。
    /// - context: 处理该标量前的原文级联状态。
    /// 返回：当前字形采用次级级联时为真，同时推进状态到下一原字形。
    public func usesAlternateKana(_ scalar: UInt16, context: inout KanaContext) -> Bool {
        guard hasKanaContext else {
            return false
        }
        if scalar >= 0x4E00 {
            context = .afterHan
            return false
        }
        if context == .afterHan {
            context = alternateStarters.contains(scalar) ? .alternate : .ordinary
        }
        return context == .alternate
    }

    /// 业务作用：使用已恢复的级联状态计算当前完整字形的实际步距组。
    /// 参数说明:
    /// - scalar: 已验证的完整东亚标量。
    /// - context: 原文当前位置之前的级联状态。
    /// 返回：采用真实上下文字形的步距组，并推进状态。
    func group(of scalar: UInt16, context: inout KanaContext) -> UInt8 {
        if usesAlternateKana(scalar, context: &context) {
            return alternateKanaGroups[Int(scalar) - Int(firstScalar)]
        }
        return group(of: scalar)
    }

    /// 业务作用：用整数分类计数求插入点坐标，避免长前缀不断累加浮点误差。
    /// 参数说明:
    /// - total: 完整前缀的原标量数。
    /// - counts: 前缀内非主步距的两个整数计数。
    /// 返回：原标量前缀对应的横向距离。
    func distance(total: Int, counts: Counts) -> Double {
        Double(total - counts.second - counts.third) * primaryAdvance
            + Double(counts.second) * secondaryAdvance + Double(counts.third) * tertiaryAdvance
    }

    /// 业务作用：逐个验证实际视口的原生插入点，避免字宽互换时出现相同段末位置。
    /// 参数说明:
    /// - units: 实际渲染的有界原文 UTF-16 单元。
    /// - startingAt: 裁剪起点的原文假名级联状态。
    /// 返回：含首个零坐标的完整插入点列表，字形未覆盖或超过 65536 字符时为空。
    public func caretPositions(in units: String.UTF16View, startingAt: KanaContext = .ordinary) -> [Double]? {
        var context = startingAt
        return caretPositions(in: units, advancingContext: &context)
    }

    /// 业务作用：让相邻原生视觉行按原文顺序共同继承连续假名状态。
    /// 参数说明:
    /// - units: 当前视觉行实际排版的有界原文。
    /// - advancingContext: 进入当前视觉行前的状态，成功时推进至该行末尾。
    /// 返回：当前行从零起算的原标量插入点；不合格时保留原状态并返回空。
    public func caretPositions(in units: String.UTF16View, advancingContext: inout KanaContext) -> [Double]? {
        let count = units.count
        guard count <= 65_536 else {
            return nil
        }
        var positions = [0.0]
        positions.reserveCapacity(count + 1)
        var counts = Counts()
        var context = advancingContext
        for scalar in units {
            guard containsGlyph(scalar) else {
                return nil
            }
            counts.add(group(of: scalar, context: &context))
            positions.append(distance(total: positions.count, counts: counts))
        }
        advancingContext = context
        return positions
    }
}

public struct HanKanaWrapMetrics: Sendable, Equatable {
    public let glyphs: EastAsianGlyphMetrics
    public let markedKana: FullwidthKanaMetrics?
    public let width: Double
    public let columns: Int
    let fittingWidth: Double

    /// 业务作用：将当前混排级联与 TextKit 已确认的实际容器容量绑定。
    /// 参数说明:
    /// - glyphs: 按完整原文物理段首确认的混排行字形。
    /// - width: 当前原生编辑器容器的真实横向宽度。
    /// - columns: 最窄合法字形在当前容器中的最大实际个数。
    /// - fittingWidth: 当前原生拟合容差下的真实断行上界。
    /// - markedKana: 同一字体与段首下已确认的分解组合宽度，无附标的原文为空。
    /// 返回：完整有界的断行条件，字形或容量证据不足时为空。
    public init?(
        glyphs: EastAsianGlyphMetrics,
        width: Double,
        columns: Int,
        fittingWidth: Double,
        markedKana: FullwidthKanaMetrics? = nil
    ) {
        guard glyphs.kanaCompanion != nil,
            !glyphs.isUniform || glyphs.hasKanaContext || markedKana != nil,
            markedKana.map({ $0.glyphs == glyphs }) != false,
            width.isFinite, width > 0, (1...8192).contains(columns),
            width / glyphs.narrowestGlyph.advance <= 8192,
            fittingWidth.isFinite, (width...width + 0.01).contains(fittingWidth)
        else {
            return nil
        }
        self.glyphs = glyphs
        self.markedKana = markedKana
        self.width = width
        self.columns = columns
        self.fittingWidth = fittingWidth
    }
}
