import AppKit
import NateCore

@MainActor
struct NativeFullwidthKanaFont {
    let metrics: FullwidthKanaMetrics
    let firstFont: NSFont
    let rendering: NativeEastAsianGlyphFont
    private static var profiles: [NSFont: [UInt16: Self]] = [:]

    /// 业务作用：复用同一基础字体和物理段首标量的原生级联证据。
    /// 参数说明:
    /// - base: 实际主题与字号所用的基础字体。
    /// - first: 同一物理行的首个实际字符。
    /// 返回：整个许可字形集合可按此段首复现的字体和字距，缺少证据时为空。
    static func resolve(from base: NSFont, first: UInt16) -> Self? {
        if let cached = profiles[base] {
            return cached[first]
        }
        let measured = measure(from: base)
        if profiles.count >= 32 {
            profiles.removeAll()
        }
        profiles[base] = measured
        return measured[first]
    }

    /// 业务作用：逐个确认真实段首对全角假名字形的级联影响，并让等效的段首共享完整证明。
    /// 参数说明:
    /// - base: 当前实际基础字体。
    /// 返回：每个已能稳定重排的段首及对应的完整级联配置。
    private static func measure(from base: NSFont) -> [UInt16: Self] {
        let characters = PlainHanLine.fullwidthKanaScalars
        var accepted: [UInt16: Self] = [:]
        var contexts: [(glyphs: [NativeEastAsianGlyphFont.Glyph], layout: Self?)] = []
        for (index, first) in characters.enumerated() {
            guard let reference = NativeEastAsianGlyphFont.glyphs([first] + characters, from: base), let firstGlyph = reference.first else {
                continue
            }
            let alphabet = Array(reference.dropFirst())
            // 段首插入点也使用实际字形步距，不能用只在后续位置成立的字体结果替代。
            guard firstGlyph.matches(alphabet[index]) else {
                continue
            }
            // 相同大小的字形仍可能来自不同字体。对照完整字形序列后才能复用段首证据。
            if let known = contexts.first(where: { existing in
                zip(existing.glyphs, alphabet).allSatisfy {
                    $0.matches($1)
                }
            }) {
                accepted[first] = known.layout
                continue
            }
            guard contexts.count < 4 else {
                continue
            }
            let proof = measureContext(first: first, firstFont: firstGlyph.font, alphabet: alphabet, base: base)
            contexts.append((alphabet, proof))
            accepted[first] = proof
        }
        return accepted
    }

    /// 业务作用：固定真实段首的字体级联，并确认裁掉段首后仍能复现原字体、字形和步距。
    /// 参数说明:
    /// - first: 代表该级联的实际段首标量。
    /// - firstFont: 段首实际整形所用的字体。
    /// - alphabet: 同一真实段首下完整字形集合的整形结果。
    /// - base: 当前可见视口使用的基础字体。
    /// 返回：完全可复验的级联选择，否则为空。
    private static func measureContext(
        first: UInt16,
        firstFont: NSFont,
        alphabet: [NativeEastAsianGlyphFont.Glyph],
        base: NSFont
    ) -> Self? {
        let shapes = Dictionary(uniqueKeysWithValues: zip(PlainHanLine.fullwidthKanaScalars, alphabet))
        let sample = fullwidthKanaProofText()
        guard let contextual = NativeEastAsianGlyphFont.glyphs([first] + sample, from: base),
            zip(sample, contextual.dropFirst()).allSatisfy({ scalar, glyph in
                shapes[scalar]?.matches(glyph) == true
            })
        else {
            return nil
        }
        let advances = shapes.mapValues { glyph in
            Double(glyph.advance)
        }
        guard let metrics = FullwidthKanaMetrics(advances: advances) else {
            return nil
        }
        guard let rendering = NativeEastAsianGlyphFont(
            base: base, alphabet: PlainHanLine.fullwidthKanaScalars, shapes: alphabet
        ) else {
            return nil
        }
        let layout = Self(
            metrics: metrics,
            firstFont: firstFont,
            rendering: rendering
        )
        // 从不同的原字形开始裁剪仍须选择段首原有的真实字体，不能由局部首字符重新决定级联。
        for cropped in [sample, Array(PlainHanLine.fullwidthKanaScalars.reversed())] {
            guard let replayed = NativeEastAsianGlyphFont.glyphs(cropped, from: base, replay: rendering),
                zip(cropped, replayed).allSatisfy({
                    shapes[$0]?.matches($1, allowsAlias: true) == true
                })
            else {
                return nil
            }
        }
        return layout
    }

    /// 业务作用：覆盖纯日文段落中平假名、片假名、小假名和长音符的相邻整形。
    /// 参数说明: 无。
    /// 返回：完整受支持字形表及实际的假名相邻上下文，供同一原生字体复验。
    private static func fullwidthKanaProofText() -> [UInt16] {
        let characters = PlainHanLine.fullwidthKanaScalars
        let contexts: [(UInt16, UInt16)] = [
            (0x3042, 0x30A2),
            (0x30A2, 0x3042),
            (0x3063, 0x30A1),
            (0x3071, 0x30D1),
            (0x30FC, 0x30A2),
        ]
        return characters + contexts.flatMap { before, after in
            characters.flatMap { character in
                [before, character, after]
            }
        }
    }
}
