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
            alternateKanaAdvances: alternateKanaAdvances,
            alternateStarters: alternateStarters
        )
    }

    /// 业务作用：给已限定的原文字形集合分配确定的步距组，使远端索引可以按原标量直接读取。
    /// 参数说明:
    /// - advances: 同一原生配置下每个合法标量的步距。
    /// - scalars: 所有合法标量，按编码顺序排列。
    /// - maximumGroups: 当前脚本最多允许的不同原生步距。
    /// - alternateKanaAdvances: 已在真实原文上下文中确认的另一套完整假名字宽。
    /// - alternateStarters: 在汉字之后选择另一套假名字宽的假名段首。
    /// 返回：全量通过后交回紧凑映射，其余标量保留无资格标记。
    init?(
        advances: [UInt16: Double],
        scalars: [UInt16],
        maximumGroups: Int,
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

    /// 业务作用：为原生容器校准提供实际最窄字形。
    /// 参数说明: 无。
    /// 返回：实际最窄组的原标量及对应步距。
    var narrowestGlyph: (scalar: UInt16, advance: Double) {
        if primaryAdvance <= secondaryAdvance && primaryAdvance <= tertiaryAdvance {
            return (sampleScalars[0], primaryAdvance)
        }
        if secondaryAdvance <= tertiaryAdvance {
            return (sampleScalars[1], secondaryAdvance)
        }
        return (sampleScalars[2], tertiaryAdvance)
    }

    /// 业务作用：从已经通过该字形集合验证的原文直接定位原生步距组。
    /// 参数说明:
    /// - scalar: 已通过完整脚本资格验证的原 UTF-16 标量。
    /// 返回：实际使用的零起始步距组。
    func group(of scalar: UInt16) -> UInt8 {
        groups[Int(scalar) - Int(firstScalar)]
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
        let count = units.count
        guard count <= 65_536 else {
            return nil
        }
        var positions = [0.0]
        positions.reserveCapacity(count + 1)
        var counts = Counts()
        var context = startingAt
        for scalar in units {
            let index = Int(scalar) - Int(firstScalar)
            guard groups.indices.contains(index), groups[index] != .max else {
                return nil
            }
            counts.add(group(of: scalar, context: &context))
            positions.append(distance(total: positions.count, counts: counts))
        }
        return positions
    }
}
