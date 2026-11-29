import AppKit
import NateCore

@MainActor
struct NativeHanKanaFont {
    private struct Key: Hashable {
        let base: NSFont
        let first: UInt16
    }

    private enum Entry {
        case accepted(NativeHanKanaFont)
        case unavailable
    }

    private struct KanaContexts {
        let shapes: [NativeEastAsianGlyphFont.Glyph]
        let starters: Set<UInt16>
    }

    let firstFont: NSFont
    let metrics: EastAsianGlyphMetrics
    let rendering: NativeEastAsianGlyphFont
    let alternateRendering: NativeEastAsianGlyphFont?
    private static var measured: [Key: Entry] = [:]
    private static let basicHan = PlainHanLine.basicHanScalars
    private static let alphabet = basicHan + PlainHanLine.fullwidthKanaScalars

    /// 业务作用：按真实物理段首取得基本汉字与全角假名的实际原生字距和级联。
    /// 参数说明:
    /// - base: 当前编辑窗口实际基础字体。
    /// - first: 完整物理行的首个原标量。
    /// 返回：采用有限步距并且可在裁剪位置复现字体时交付当前度量，未知组合时为空。
    static func resolve(from base: NSFont, first: UInt16) -> Self? {
        let key = Key(base: base, first: first)
        if let cached = measured[key] {
            if case .accepted(let value) = cached {
                return value
            }
            return nil
        }
        let proof = measure(from: base, first: first)
        if measured.count >= 8 {
            measured.removeAll()
        }
        measured[key] = proof.map(Entry.accepted) ?? .unavailable
        return proof
    }

    /// 业务作用：确认两种文字的全部受支持标量在真实段首下的字体、字形及实际步距。
    /// 参数说明:
    /// - base: 当前会传给 TextKit 的原生基础字体。
    /// - first: 不经转换的物理行首，用于还原真实级联。
    /// 返回：通过多种相邻顺序及裁剪条件复验的配置，任何字形或步距无法同源时为空。
    private static func measure(from base: NSFont, first: UInt16) -> Self? {
        guard let native = NativeEastAsianGlyphFont.glyphs([first] + alphabet, from: base),
            let beginning = native.first
        else {
            return nil
        }
        let body = Array(native.dropFirst())
        let shapes = Dictionary(uniqueKeysWithValues: zip(alphabet, body))
        guard shapes[first]?.matches(beginning, allowsAlias: true) == true,
            let rendering = NativeEastAsianGlyphFont(base: base, alphabet: alphabet, shapes: body)
        else {
            return nil
        }
        // 汉字可由段首先选择的假名字体提供。必须检查真实邻接和裁剪，不能按文字区块推断字形。
        // Core Text 首次加载光学字号时可能生成不同描述对象，仍须验证可绘字型、字形及步距完全一致。
        for order in [Array(alphabet.reversed()), interspersedScalars()] {
            guard let original = NativeEastAsianGlyphFont.glyphs([first] + order, from: base),
                zip(order, original.dropFirst()).allSatisfy({
                    shapes[$0]?.matches($1, allowsAlias: true) == true
                }),
                let projected = NativeEastAsianGlyphFont.glyphs(order, from: base, replay: rendering),
                zip(order, projected).allSatisfy({
                    shapes[$0]?.matches($1, allowsAlias: true) == true
                })
            else {
                return nil
            }
        }
        let kana = PlainHanLine.fullwidthKanaScalars
        guard let contexts = measureKanaContexts(from: base, first: first, shapes: shapes) else {
            return nil
        }
        let alternate: NativeEastAsianGlyphFont?
        if contexts.starters.isEmpty {
            alternate = nil
        }
        else {
            // 假名段以次级字形开头时，裁剪到段内仍必须使用实际可绘字形，不能重新从裁剪首字猜测。
            guard let measured = NativeEastAsianGlyphFont(base: base, alphabet: kana, shapes: contexts.shapes),
                let replay = NativeEastAsianGlyphFont.glyphs(kana, from: base, replay: measured),
                zip(replay, contexts.shapes).allSatisfy({ $0.matches($1, allowsAlias: true) })
            else {
                return nil
            }
            alternate = measured
        }
        let alternateAdvances = Dictionary(uniqueKeysWithValues: zip(kana, contexts.shapes.map { Double($0.advance) }))
        guard let metrics = EastAsianGlyphMetrics.hanAndKana(
            advances: shapes.mapValues { Double($0.advance) },
            alternateKanaAdvances: alternateAdvances,
            alternateStarters: contexts.starters
        )
        else {
            return nil
        }
        return Self(
            firstFont: beginning.font,
            metrics: metrics,
            rendering: rendering,
            alternateRendering: alternate
        )
    }

    /// 业务作用：验证汉字后的每个可能假名段首，并确认级联变更只作用于连续假名。
    /// 参数说明:
    /// - base: 当前实际原生基础字体。
    /// - first: 完整物理行的原始段首。
    /// - shapes: 物理段首下的原字形映射。
    /// 返回：经过不同汉字及假名邻接顺序复验的次级字形与段首；存在未知级联时为空。
    private static func measureKanaContexts(
        from base: NSFont, first: UInt16, shapes: [UInt16: NativeEastAsianGlyphFont.Glyph]
    ) -> KanaContexts? {
        let kana = PlainHanLine.fullwidthKanaScalars
        guard let inherited = NativeEastAsianGlyphFont.glyphs([first, 0x4E2D, 0x3094] + kana, from: base) else {
            return nil
        }
        let alternate = Array(inherited.dropFirst(3))
        let byScalar = Dictionary(uniqueKeysWithValues: zip(kana, alternate))
        var candidates: Set<UInt16>?
        for (han, order) in [(UInt16(0x4E2D), kana), (0x9FFF, Array(kana.reversed()))] {
            var input = [first]
            input.reserveCapacity(1 + kana.count * (order.count + 2) + 1)
            for starter in kana {
                input.append(han)
                input.append(starter)
                input.append(contentsOf: order)
            }
            input.append(han)
            guard let actual = NativeEastAsianGlyphFont.glyphs(input, from: base) else {
                return nil
            }
            var starters: Set<UInt16> = []
            let groupSize = order.count + 2
            for (index, starter) in kana.enumerated() {
                let offset = 1 + index * groupSize
                let range = (offset + 1)..<(offset + groupSize)
                // 次级级联必须在下一个原汉字前结束，切错范围会影响整行后续坐标。
                guard shapes[han]?.matches(actual[offset], allowsAlias: true) == true,
                    shapes[han]?.matches(actual[offset + groupSize], allowsAlias: true) == true
                else {
                    return nil
                }
                if range.allSatisfy({ shapes[input[$0]]?.matches(actual[$0], allowsAlias: true) == true }) {
                    continue
                }
                guard range.allSatisfy({ byScalar[input[$0]]?.matches(actual[$0], allowsAlias: true) == true }) else {
                    return nil
                }
                starters.insert(starter)
            }
            guard candidates == nil || candidates == starters else {
                return nil
            }
            candidates = starters
        }
        guard let starters = candidates else {
            return nil
        }
        return KanaContexts(shapes: starters.isEmpty ? [] : alternate, starters: starters)
    }

    /// 业务作用：让全部获准假名出现在不同真实汉字的左右，核对两种文字的相邻级联。
    /// 参数说明: 无。
    /// 返回：覆盖两种文字完整范围的交错样本，原 Unicode 标量保持不变。
    private static func interspersedScalars() -> [UInt16] {
        let kana = PlainHanLine.fullwidthKanaScalars
        var sample: [UInt16] = []
        sample.reserveCapacity(basicHan.count + kana.count * 2)
        for (index, han) in basicHan.enumerated() {
            if index.isMultiple(of: 113) {
                sample.append(kana[(index / 113) % kana.count])
            }
            sample.append(han)
        }
        sample.append(contentsOf: kana)
        return sample
    }
}
