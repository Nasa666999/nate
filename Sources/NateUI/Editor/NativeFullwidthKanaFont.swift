import AppKit
import CoreText
import NateCore

@MainActor
struct NativeFullwidthKanaFont {
    private struct KanaGlyph {
        let font: NSFont
        let glyph: CGGlyph
        let advance: CGFloat

        /// 业务作用：复验同一原标量在实际上下文及裁剪视口中的字形身份。
        /// 参数说明:
        /// - other: 同一原标量的另一份实际整形结果。
        /// - allowsAlias: 复验显式级联视口时允许字形字体的描述对象由新级联生成。
        /// 返回：原生字形、步距及实际字体都一致时为真。
        func matches(_ other: Self, allowsAlias: Bool = false) -> Bool {
            guard glyph == other.glyph, advance == other.advance else {
                return false
            }
            if CFEqual(font, other.font) {
                return true
            }
            let lhs = font as CTFont
            let rhs = other.font as CTFont
            // 级联复现可生成不同描述对象，必须验证实际可绘字型、矩阵和变体轴仍完整相同。
            guard allowsAlias, font.pointSize == other.font.pointSize,
                CTFontGetMatrix(lhs) == CTFontGetMatrix(rhs),
                CTFontGetSymbolicTraits(lhs) == CTFontGetSymbolicTraits(rhs),
                CFEqual(CTFontCopyGraphicsFont(lhs, nil), CTFontCopyGraphicsFont(rhs, nil))
            else {
                return false
            }
            switch (CTFontCopyVariation(lhs), CTFontCopyVariation(rhs)) {
            case (nil, nil):
                return true
            case (let left?, let right?):
                return CFEqual(left, right)
            default:
                return false
            }
        }
    }

    let metrics: FullwidthKanaMetrics
    let firstFont: NSFont
    private let fontIndices: [UInt16: Int]
    private let fonts: [NSFont]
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
        var contexts: [(glyphs: [KanaGlyph], layout: Self?)] = []
        for (index, first) in characters.enumerated() {
            guard let reference = kanaGlyphs([first] + characters, from: base), let firstGlyph = reference.first else {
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
        alphabet: [KanaGlyph],
        base: NSFont
    ) -> Self? {
        let shapes = Dictionary(uniqueKeysWithValues: zip(PlainHanLine.fullwidthKanaScalars, alphabet))
        let sample = fullwidthKanaProofText()
        guard let contextual = kanaGlyphs([first] + sample, from: base),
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
        var actualFonts: [NSFont] = []
        var indices: [UInt16: Int] = [:]
        for scalar in PlainHanLine.fullwidthKanaScalars {
            guard let glyph = shapes[scalar] else {
                return nil
            }
            if let index = actualFonts.firstIndex(where: {
                CFEqual($0, glyph.font)
            }) {
                indices[scalar] = index
            }
            else {
                indices[scalar] = actualFonts.count
                actualFonts.append(glyph.font)
            }
        }
        let aliases = actualFonts.map { actual in
            preservingBase(base, fallback: actual)
        }
        let layout = Self(
            metrics: metrics,
            firstFont: firstFont,
            fontIndices: indices,
            fonts: aliases
        )
        // 从不同的原字形开始裁剪仍须选择段首原有的真实字体，不能由局部首字符重新决定级联。
        for cropped in [sample, Array(PlainHanLine.fullwidthKanaScalars.reversed())] {
            guard let replayed = kanaGlyphs(cropped, from: base, replay: layout),
                zip(cropped, replayed).allSatisfy({
                    shapes[$0]?.matches($1, allowsAlias: true) == true
                })
            else {
                return nil
            }
        }
        return layout
    }

    /// 业务作用：固定真正参与排版的级联字体，同时保留原基础字体的 Cocoa 段落行高属性。
    /// 参数说明:
    /// - base: 当前实际的原生基础字体。
    /// - fallback: 已证明该原标量应采用的真实级联字体。
    /// 返回：同字号的原生字体描述，按需要的真实字形优先级级联。
    private static func preservingBase(_ base: NSFont, fallback: NSFont) -> NSFont {
        let attributes = [kCTFontCascadeListAttribute: [CTFontCopyFontDescriptor(fallback as CTFont)]] as CFDictionary
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(CTFontCopyFontDescriptor(base as CTFont), attributes)
        return CTFontCreateWithFontDescriptor(descriptor, base.pointSize, nil) as NSFont
    }

    /// 业务作用：按实际原标量为裁剪视口复现完整物理行的字形级联。
    /// 参数说明:
    /// - value: 保留原字节映射的完整视口属性文本。
    /// 返回：仅更改已确认字体的显示属性，原文字节和原生字符位置不变。
    func apply(to value: NSMutableAttributedString) {
        var previous: Int?
        var start = 0
        for (index, scalar) in value.string.utf16.enumerated() {
            let current = fontIndices[scalar]
            if current != previous {
                if let previous {
                    value.addAttribute(
                        .font,
                        value: fonts[previous],
                        range: NSRange(location: start, length: index - start)
                    )
                }
                start = index
                previous = current
            }
        }
        if let previous {
            value.addAttribute(.font, value: fonts[previous], range: NSRange(location: start, length: value.length - start))
        }
    }

    /// 业务作用：读取实际有界视口设置下的独立假名字形及各自级联字体。
    /// 参数说明:
    /// - characters: 当前需要证明的完整 BMP 标量序列。
    /// - base: 将实际传给 TextKit 视口的基础字体。
    /// - replay: 可选的段首级联，用于确认裁剪窗口可复现整段字形。
    /// 返回：与原标量逐一对应的已整形数据；缺字、组合或纵向推进时为空。
    private static func kanaGlyphs(
        _ characters: [UInt16],
        from base: NSFont,
        replay: Self? = nil
    ) -> [KanaGlyph]? {
        // 测量使用与实际有界视口相同的连字和字距设置，默认字距不能作为固定宽度证据。
        let text = NSMutableAttributedString(
            string: String(decoding: characters, as: UTF16.self),
            attributes: [.font: base, .ligature: 0, .kern: 0]
        )
        replay?.apply(to: text)
        let line = CTLineCreateWithAttributedString(text)
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else {
            return nil
        }
        var result: [KanaGlyph] = []
        result.reserveCapacity(characters.count)
        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let count = CTRunGetGlyphCount(run)
            let range = CTRunGetStringRange(run)
            guard let font = attributes[kCTFontAttributeName] as? NSFont,
                count > 0, count <= characters.count - result.count,
                range.location == result.count, range.length == count,
                CTRunGetStatus(run).intersection([.rightToLeft, .nonMonotonic]).isEmpty
            else {
                return nil
            }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            CTRunGetAdvances(run, CFRange(), &advances)
            CTRunGetStringIndices(run, CFRange(), &indices)
            for index in glyphs.indices {
                let advance = advances[index]
                guard glyphs[index] != 0, indices[index] == range.location + index,
                    advance.height == 0, advance.width.isFinite, advance.width > 0, advance.width <= 4096
                else {
                    return nil
                }
                result.append(
                    KanaGlyph(
                        font: font,
                        glyph: glyphs[index],
                        advance: advance.width
                    )
                )
            }
        }
        return result.count == characters.count ? result : nil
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
