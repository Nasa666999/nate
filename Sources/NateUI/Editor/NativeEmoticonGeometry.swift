import AppKit
import CoreText
import NateCore

@MainActor
enum NativeEmoticonGeometry {
    enum Source: Hashable {
        case independent
        case skinTones
        case mixedSkinTones
    }

    private struct Key: Hashable {
        let font: NSFont
        let appearance: NSAppearance.Name
        var source: Source = .independent
    }

    private struct Glyph: Equatable {
        let font: String
        let id: CGGlyph
        let advance: CGFloat
    }

    private enum Proof {
        case verified(CGFloat)
        case unavailable
    }

    private static var cache: [Key: Proof] = [:]
    private static var mixedCache: [Key: Bool] = [:]

    /// 业务作用：只把已由系统彩色字形和 TextKit 实际插入点确认的步距交给超长横向表情行。
    /// 参数说明:
    /// - font: 来源视图的实际基础字体。
    /// - appearance: 来源视图用于布局的实际外观。
    /// - source: 原文包含的完整独立表情及肤色组合类别。
    /// 返回：每个完整表情的真实横向推进；字体级联或实际坐标不一致时为空。
    static func advance(font: NSFont, appearance: NSAppearance, source: Source = .independent) -> CGFloat? {
        let key = Key(font: font, appearance: appearance.name, source: source)
        if let cached = cache[key] {
            if case .verified(let value) = cached {
                return value
            }
            return nil
        }
        let measured = measure(font: font, appearance: appearance, source: source)
        if cache.count >= 64 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = measured.map(Proof.verified) ?? .unavailable
        return measured
    }

    /// 业务作用：仅当三类局部窗口具有相同的实际行高及相加的原生字距时，才允许全行混排平移。
    /// 参数说明:
    /// - font: 来源视图的实际基础字体。
    /// - appearance: 来源视图用于布局的实际外观。
    /// - asciiAdvance: 可打印 ASCII 已确认的每字形步距。
    /// - emoticonAdvance: 系统彩色表情已确认的每字形步距。
    /// - source: 当前完整原文允许同 ASCII 并排的表情类别。
    /// 返回：纯 ASCII、纯表情及相邻混排的原生插入点都匹配时为真。
    static func provesPrintableASCIIMixture(
        font: NSFont,
        appearance: NSAppearance,
        asciiAdvance: CGFloat,
        emoticonAdvance: CGFloat,
        source: Source = .independent
    ) -> Bool {
        let key = Key(font: font, appearance: appearance.name, source: source)
        if let cached = mixedCache[key] {
            return cached
        }
        let ascii = (32...126).map { String(UnicodeScalar(UInt8($0))) }
        let emoticons = (0x1F600...0x1F64F).compactMap { UnicodeScalar($0).map(String.init) }
        let mixed = ascii.enumerated().flatMap { offset, letter in
            [letter, emoticons[offset % emoticons.count], emoticons[(offset * 17) % emoticons.count], letter]
        }
        var samples = [ascii, emoticons, mixed]
        if source == .mixedSkinTones {
            let tones = skinToneSamples
            let combined = tones.enumerated().flatMap { offset, tone in
                [ascii[offset], tone, emoticons[offset], ascii[(offset * 23) % ascii.count]]
            }
            samples.append(tones)
            samples.append(combined)
        }
        var firstCaret: NSRect?
        let verified = samples.allSatisfy { clusters in
            let tree = PieceTree(clusters.joined())
            let layout = LongLineWindow.project(
                snapshot: DocumentSnapshot(id: UUID(), revision: 0, text: tree),
                range: ByteRange(0, tree.byteCount),
                font: font,
                appearance: appearance,
                width: CGFloat(clusters.count) * max(asciiAdvance, emoticonAdvance),
                theme: nil,
                language: nil,
                fontZoomAdjustment: 0,
                tabWidth: 4
            )
            let origin = layout.caret(at: 0)
            let reference = firstCaret ?? origin
            // 视口可能完全由其中一类文字组成，行高或基线变化会使滚动及命中采用不同坐标。
            guard layout.isSingleVisualLine, layout.characterCount == tree.utf16Count,
                abs(origin.minX) < 0.02, abs(origin.minY - reference.minY) < 0.01,
                abs(origin.height - reference.height) < 0.02
            else {
                return false
            }
            firstCaret = reference
            var offset = 0
            var distance: CGFloat = 0
            for cluster in clusters {
                let units = cluster.utf16.count
                offset += units
                distance += units == 1 ? asciiAdvance : emoticonAdvance
                let caret = layout.caret(at: offset)
                if abs(caret.minX - distance) >= 0.02 || abs(caret.minY - origin.minY) >= 0.01 {
                    return false
                }
            }
            return true
        }
        if mixedCache.count >= 64 {
            mixedCache.removeAll(keepingCapacity: true)
        }
        mixedCache[key] = verified
        return verified
    }

    /// 业务作用：为颜色级联及混排对照提供同一组已允许的完整肤色组合。
    /// 参数说明: 无。
    /// 返回：由八个基字及五种修饰符组成的 40 个原字形样本。
    private static var skinToneSamples: [String] {
        let bases = EmoticonSkinTone.bases.compactMap { UnicodeScalar($0) }
        let tones = EmoticonSkinTone.modifiers.compactMap { UnicodeScalar($0) }
        return bases.flatMap { base in
            tones.map { String(base) + String($0) }
        }
    }

    /// 业务作用：每对相邻表情的系统字形能够独立呈现时，才按整组字符确认完整行前缀步距。
    /// 参数说明:
    /// - font: 本次测量的真实基础字体。
    /// - appearance: 核对 TextKit 坐标时使用的外观。
    /// - source: 当前完整原文已确认的字形类别。
    /// 返回：通过全部相邻组合、整组字形和原生插入边界复验的统一步距。
    private static func measure(font: NSFont, appearance: NSAppearance, source: Source) -> CGFloat? {
        let independent = (0x1F600...0x1F64F).compactMap { UnicodeScalar($0).map(String.init) }
        let samples: [String]
        switch source {
        case .independent:
            samples = independent
        case .skinTones:
            samples = skinToneSamples
        case .mixedSkinTones:
            samples = independent + skinToneSamples
        }
        // 相同字号也可能得到不同原生级联，必须检查真实字形数量、身份和全部横向步距。
        guard let original = glyphs(in: samples, font: font), let first = original.first,
            original.allSatisfy({ $0.font == first.font && $0.advance == first.advance }),
            provesAdjacentGlyphs(samples, original: original, font: font)
        else {
            return nil
        }
        let ordered = samples + samples.reversed()
        let paragraphs = source == .mixedSkinTones ? [ordered, independent, skinToneSamples] : [ordered]
        var reference: NSRect?
        for paragraph in paragraphs {
            let tree = PieceTree(paragraph.joined())
            let layout = LongLineWindow.project(
                snapshot: DocumentSnapshot(id: UUID(), revision: 0, text: tree),
                range: ByteRange(0, tree.byteCount),
                font: font,
                appearance: appearance,
                width: CGFloat(paragraph.count) * first.advance,
                theme: nil,
                language: nil,
                fontZoomAdjustment: 0,
                tabWidth: 4
            )
            let origin = layout.caret(at: 0)
            let expected = reference ?? origin
            // 混排行的某一视口可能完全落在纯字形区段，三种局部正文必须共享同一行高及基线。
            guard layout.isSingleVisualLine, layout.characterCount == tree.utf16Count,
                origin.minX == 0, abs(origin.minY - expected.minY) < 0.01,
                abs(origin.height - expected.height) < 0.02
            else {
                return nil
            }
            reference = origin
            var offset = 0
            for (index, cluster) in paragraph.enumerated() {
                offset += cluster.utf16.count
                let caret = layout.caret(at: offset)
                guard abs(caret.minX - CGFloat(index + 1) * first.advance) < 0.02,
                    abs(caret.minY - origin.minY) < 0.01
                else {
                    return nil
                }
            }
        }
        return first.advance
    }

    /// 业务作用：确认所有相邻组合使用同一实际字形，视口从任一完整字形开始也保留其上下文几何。
    /// 参数说明:
    /// - samples: 按原顺序排列的完整独立表情样本。
    /// - original: 同一顺序中已经测得的字形与步距。
    /// - font: 来源视图同一实际基础字体。
    /// 返回：所有相邻组合的实际字形、原位置和推进均相符时为真。
    private static func provesAdjacentGlyphs(_ samples: [String], original: [Glyph], font: NSFont) -> Bool {
        for (index, first) in samples.enumerated() {
            // CoreText 在过长的测量行中可能拆开肤色组合。逐组确认相邻字形，避免跨越测量行预算。
            for start in stride(from: 0, to: samples.count, by: 40) {
                let chunk = samples[start..<min(samples.count, start + 40)]
                let paired = chunk.flatMap { [first, $0] }
                guard let contextual = glyphs(in: paired, font: font) else {
                    return false
                }
                for (offset, second) in chunk.indices.enumerated() {
                    if contextual[offset * 2] != original[index]
                        || contextual[offset * 2 + 1] != original[second]
                    {
                        return false
                    }
                }
            }
        }
        return true
    }

    /// 业务作用：系统级联必须为每个完整表情生成一个独立的真实彩色字形。
    /// 参数说明:
    /// - clusters: 按原顺序排列的完整字形测量样本。
    /// - font: 当前视图同一实际基础字体。
    /// 返回：按原 UTF-16 顺序排列的完整字形证据；空字形、内部断点或其它字体返回空。
    private static func glyphs(in clusters: [String], font: NSFont) -> [Glyph]? {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .ligature: 0, .kern: 0]
        let text = NSAttributedString(string: clusters.joined(), attributes: attributes)
        let line = CTLineCreateWithAttributedString(text)
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], !runs.isEmpty else {
            return nil
        }
        var output: [Glyph] = []
        var expectedX: CGFloat = 0
        var expectedOffset = 0
        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let effective = attributes[kCTFontAttributeName] as? NSFont else {
                return nil
            }
            let name = effective.fontName
            guard name == "AppleColorEmoji" || name == ".AppleColorEmojiUI" else {
                return nil
            }
            let count = CTRunGetGlyphCount(run)
            var offsets = [CFIndex](repeating: 0, count: count)
            var ids = [CGGlyph](repeating: 0, count: count)
            var sizes = [CGSize](repeating: .zero, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetStringIndices(run, CFRange(), &offsets)
            CTRunGetGlyphs(run, CFRange(), &ids)
            CTRunGetAdvances(run, CFRange(), &sizes)
            CTRunGetPositions(run, CFRange(), &positions)
            for index in 0..<count {
                let advance = sizes[index].width
                guard output.count < clusters.count, offsets[index] == expectedOffset, ids[index] != 0,
                    advance.isFinite, advance > 0, sizes[index].height == 0,
                    abs(positions[index].x - expectedX) < 0.02, positions[index].y == 0
                else {
                    return nil
                }
                expectedOffset += clusters[output.count].utf16.count
                output.append(Glyph(font: name, id: ids[index], advance: advance))
                expectedX += advance
            }
        }
        return output.count == clusters.count ? output : nil
    }
}
