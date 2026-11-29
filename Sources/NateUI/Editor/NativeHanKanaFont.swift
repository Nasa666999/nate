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

    let firstFont: NSFont
    let metrics: EastAsianGlyphMetrics
    let rendering: NativeEastAsianGlyphFont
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
            let metrics = EastAsianGlyphMetrics.hanAndKana(advances: shapes.mapValues { Double($0.advance) }),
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
        return Self(
            firstFont: beginning.font,
            metrics: metrics,
            rendering: rendering
        )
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
