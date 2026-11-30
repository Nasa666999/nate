import AppKit
import CoreText

@MainActor
struct NativeEastAsianGlyphFont {
    struct Glyph {
        let font: NSFont
        let glyph: CGGlyph
        let advance: CGFloat

        /// 业务作用：复验同一原标量在实际上下文及裁剪视口中的字形身份。
        /// 参数说明:
        /// - other: 同一原标量的另一份实际整形结果。
        /// - allowsAlias: 允许原生测量或显式级联使用不同字体描述对象，实际可绘字型必须相同。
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

    private let fontIndices: [UInt16: Int]
    private let fonts: [NSFont]

    private struct PositionedGlyph {
        let source: Int
        let glyph: Glyph
        let position: CGPoint
        let verticalAdvance: CGFloat
    }

    /// 业务作用：为同一原生段首已确认的全部字形建立可复现的级联属性。
    /// 参数说明:
    /// - base: 当前编辑视口实际使用的基础字体。
    /// - alphabet: 当前排版模式允许的完整原始标量集合。
    /// - shapes: 以该集合的相同顺序取得的真实整形结果。
    /// 返回：保留基础字体行高并确定每个原字形级联的实际渲染配置。
    init?(base: NSFont, alphabet: [UInt16], shapes: [Glyph]) {
        guard alphabet.count == shapes.count else {
            return nil
        }
        var actualFonts: [NSFont] = []
        var indices: [UInt16: Int] = [:]
        for (scalar, shape) in zip(alphabet, shapes) {
            if let index = actualFonts.firstIndex(where: {
                CFEqual($0, shape.font)
            }) {
                indices[scalar] = index
            }
            else {
                indices[scalar] = actualFonts.count
                actualFonts.append(shape.font)
            }
        }
        fontIndices = indices
        fonts = actualFonts.map { actual in
            Self.preservingBase(base, fallback: actual)
        }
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
    /// - alternate: 当前物理行确认的次级假名级联。
    /// - keepsFullwidthKanaClusters: 全角附标继承原基字的字体属性，整个组合保持在同一原生字形段。
    /// - usesAlternate: 按原文字形顺序推进并选择次级级联的函数。
    /// 返回：仅更改已确认字体的显示属性，原文字节和原生字符位置不变。
    func apply(
        to value: NSMutableAttributedString,
        alternate: Self? = nil,
        keepsFullwidthKanaClusters: Bool = false,
        usesAlternate: ((UInt16) -> Bool)? = nil
    ) {
        let available = fonts + (alternate?.fonts ?? [])
        var previous: Int?
        var start = 0
        for (index, scalar) in value.string.utf16.enumerated() {
            let current: Int?
            if keepsFullwidthKanaClusters, scalar == 0x3099 || scalar == 0x309A {
                // 在基字和附标之间换字体会改变原生整形距离，即使字体名称看起来相同。
                current = previous
            }
            else if usesAlternate?(scalar) == true, let alternate, let slot = alternate.fontIndices[scalar] {
                current = fonts.count + slot
            }
            else {
                current = fontIndices[scalar]
            }
            if current != previous {
                if let previous {
                    value.addAttribute(
                        .font,
                        value: available[previous],
                        range: NSRange(location: start, length: index - start)
                    )
                }
                start = index
                previous = current
            }
        }
        if let previous {
            value.addAttribute(.font, value: available[previous], range: NSRange(location: start, length: value.length - start))
        }
    }

    /// 业务作用：确认固定段首级联后全角分解原文仍使用同一字体、字形和附标位置。
    /// 参数说明:
    /// - raw: 含实际基础字体及原生间距属性的完整分解试样。
    /// - alternate: 当前混排行实际采用的次级级联，独立字体为空。
    /// - usesAlternate: 按实际混排原文推进级联并选择当前字形字体。
    /// 返回：固定与继承级联的全部字形及原始位置都吻合时为真。
    func preservesFullwidthKanaGlyphs(
        in raw: NSAttributedString,
        alternate: Self? = nil,
        usesAlternate: ((UInt16) -> Bool)? = nil
    ) -> Bool {
        let replay = NSMutableAttributedString(attributedString: raw)
        apply(
            to: replay,
            alternate: alternate,
            keepsFullwidthKanaClusters: true,
            usesAlternate: usesAlternate
        )
        guard let original = Self.positionedGlyphs(in: raw), let restored = Self.positionedGlyphs(in: replay),
            original.count == restored.count
        else {
            return false
        }
        return zip(original, restored).allSatisfy { before, after in
            before.source == after.source && before.glyph.matches(after.glyph, allowsAlias: true)
                && abs(before.position.x - after.position.x) < 0.000_000_01
                && abs(before.position.y - after.position.y) < 0.000_000_01
                && abs(before.verticalAdvance - after.verticalAdvance) < 0.000_000_01
        }
    }

    /// 业务作用：按原文 UTF-16 位置核对组合附标和基字的真实整形，允许一个位置生成多个字形。
    /// 参数说明:
    /// - text: 当前同一分解试样的实际属性文本。
    /// 返回：可验证字体、形态和原位置的所有原生字形；缺少证据时为空。
    private static func positionedGlyphs(in text: NSAttributedString) -> [PositionedGlyph]? {
        let line = CTLineCreateWithAttributedString(text)
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], !runs.isEmpty else {
            return nil
        }
        var glyphs: [PositionedGlyph] = []
        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let count = CTRunGetGlyphCount(run)
            guard let font = attributes[kCTFontAttributeName] as? NSFont, count > 0 else {
                return nil
            }
            var indexes = [CFIndex](repeating: 0, count: count)
            var shapes = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            CTRunGetStringIndices(run, CFRange(), &indexes)
            CTRunGetGlyphs(run, CFRange(), &shapes)
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetAdvances(run, CFRange(), &advances)
            for item in indexes.indices {
                guard (0..<text.length).contains(indexes[item]), shapes[item] != 0,
                    positions[item].x.isFinite, positions[item].y.isFinite,
                    advances[item].height.isFinite, advances[item].width.isFinite
                else {
                    return nil
                }
                glyphs.append(
                    PositionedGlyph(
                        source: indexes[item],
                        glyph: Glyph(font: font, glyph: shapes[item], advance: advances[item].width),
                        position: positions[item],
                        verticalAdvance: advances[item].height
                    )
                )
            }
        }
        return glyphs
    }

    /// 业务作用：读取实际有界视口设置下的独立东亚字形及各自级联字体。
    /// 参数说明:
    /// - characters: 当前需要证明的完整 BMP 标量序列。
    /// - base: 将实际传给 TextKit 视口的基础字体。
    /// - replay: 可选的段首级联，用于确认裁剪窗口可复现整段字形。
    /// 返回：与原标量逐一对应的已整形数据；缺字、组合或纵向推进时为空。
    static func glyphs(
        _ characters: [UInt16],
        from base: NSFont,
        replay: Self? = nil
    ) -> [Glyph]? {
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
        var result: [Glyph] = []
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
                    Glyph(
                        font: font,
                        glyph: glyphs[index],
                        advance: advance.width
                    )
                )
            }
        }
        return result.count == characters.count ? result : nil
    }
}
