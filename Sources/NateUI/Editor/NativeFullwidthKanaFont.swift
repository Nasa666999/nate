import AppKit
import NateCore

@MainActor
struct NativeFullwidthKanaFont {
    let metrics: FullwidthKanaMetrics
    let firstFont: NSFont
    let rendering: NativeEastAsianGlyphFont
    private static var profiles: [NSFont: [UInt16: Self]] = [:]

    private struct MarkedProof: Hashable {
        let font: NSFont
        let first: UInt16
        let appearance: NSAppearance.Name
        let validatesCascade: Bool
    }

    private static var markedProfiles: [MarkedProof: FullwidthKanaMetrics] = [:]
    private static var rejectedMarkedProfiles: Set<MarkedProof> = []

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

    /// 业务作用：从当前原生 AppKit 环境确认分解假名的真实步距，继承实际视图的字体与外观。
    /// 参数说明:
    /// - base: 当前视图正在使用的实际基础字体。
    /// - first: 完整物理行的原始首字符。
    /// - appearance: 当前显示环境的原生视图外观。
    /// - validatesCascade: 裁剪后的软换行还须复现物理段首继承的原生字形。
    /// 返回：已验证全部分解组合并可重用的实际度量；环境或字形证据不足时为空。
    static func markedMetrics(
        from base: NSFont,
        first: UInt16,
        appearance: NSAppearance,
        validatesCascade: Bool = false
    ) -> FullwidthKanaMetrics? {
        let key = MarkedProof(
            font: base,
            first: first,
            appearance: appearance.name,
            validatesCascade: validatesCascade
        )
        if let metrics = markedProfiles[key] {
            return metrics
        }
        guard !rejectedMarkedProfiles.contains(key), let ordinary = resolve(from: base, first: first)
        else {
            return nil
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        let measured = measureMarks(
            from: base,
            first: first,
            appearance: appearance,
            ordinary: ordinary.metrics,
            replay: validatesCascade ? ordinary.rendering : nil,
            deadline: deadline
        )
        // 临时超时不能成为字体不适用的证据，下次布局仍可重新测量。
        guard ContinuousClock.now < deadline else {
            return nil
        }
        if let measured {
            if markedProfiles.count >= 32 {
                markedProfiles.removeAll()
            }
            markedProfiles[key] = measured
        }
        else {
            if rejectedMarkedProfiles.count >= 32 {
                rejectedMarkedProfiles.removeAll()
            }
            rejectedMarkedProfiles.insert(key)
        }
        return measured
    }

    /// 业务作用：用实际 TextKit 字形片段核对同一分解组合，不以预组字体或脱离窗口的字体推断替代。
    /// 参数说明:
    /// - font: 当前真实基础字体。
    /// - first: 完整原始物理行的首标量。
    /// - appearance: 当前实窗使用的原生外观。
    /// - ordinary: 已通过实际级联证明的独立基字步距。
    /// - replay: 有界软换行必须能复现的真实物理段首级联，横向直接测量时为空。
    /// - deadline: 本次原生字体测量的共同截止。
    /// 返回：同一组合能在真实段首及当前允许的相邻字形中复现宽度时得到完整度量。
    private static func measureMarks(
        from font: NSFont,
        first: UInt16,
        appearance: NSAppearance,
        ordinary: FullwidthKanaMetrics,
        replay: NativeEastAsianGlyphFont?,
        deadline: ContinuousClock.Instant
    ) -> FullwidthKanaMetrics? {
        let head = String(decoding: [first], as: UTF16.self)
        var advances: [FullwidthKanaMetrics.MarkedKana: Double] = [:]
        for pair in FullwidthKanaMetrics.supportedMarkedKana {
            // 缺少任一实测组合时不能试用其它相似字形宽度，避免误交付后继光标位置。
            guard ContinuousClock.now < deadline else {
                return nil
            }
            let cluster = String(decoding: [pair.base, pair.mark], as: UTF16.self)
            var widths: [Double] = []
            let contexts =
                pair.base == first
                ? [("", "あ"), (head, ""), (head + "ア", "ぁ"), (head + "う\u{3099}", "カ")]
                : [(head, ""), (head + "ア", "ぁ"), (head + "う\u{3099}", "カ")]
            for (before, after) in contexts {
                let text = PieceTree(before + cluster + after)
                let candidate = LineLayout(
                    snapshot: DocumentSnapshot(id: UUID(), revision: 0, text: text),
                    range: ByteRange(0, text.byteCount),
                    font: font,
                    width: 64_000,
                    tokens: [],
                    rtl: false,
                    appearance: appearance,
                    nativeASCII: true
                )
                let lower = before.utf16.count
                // 相同步距也可能来自不同字形或附标位置，裁剪前须复验原生整形。
                guard candidate.isSingleVisualLine,
                    replay?.preservesFullwidthKanaGlyphs(in: candidate.content.rendered) != false
                else {
                    return nil
                }
                widths.append(Double(candidate.caret(at: lower + 2).minX - candidate.caret(at: lower).minX))
            }
            guard let canonicalWidth = widths.first, canonicalWidth.isFinite,
                widths.allSatisfy({ abs($0 - canonicalWidth) < 0.000_000_01 })
            else {
                return nil
            }
            advances[pair] = canonicalWidth
        }
        return ordinary.measuringMarks(advances)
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
            guard let reference = NativeEastAsianGlyphFont.glyphs([first] + characters, from: base),
                let firstGlyph = reference.first
            else {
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
            let proof = measureContext(
                first: first,
                firstFont: firstGlyph.font,
                alphabet: alphabet,
                base: base
            )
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
        guard
            let rendering = NativeEastAsianGlyphFont(
                base: base,
                alphabet: PlainHanLine.fullwidthKanaScalars,
                shapes: alphabet
            )
        else {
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
        return characters
            + contexts.flatMap { before, after in
                characters.flatMap { character in
                    [before, character, after]
                }
            }
    }
}
