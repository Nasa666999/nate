import AppKit
import CoreText
import NateCore

@MainActor
struct NativeHanLineFont {
    enum Script: Hashable, Sendable {
        case han
        case hangul
        case halfwidthKana
        case fullwidthKana
    }

    private struct Proof: Hashable {
        let base: NSFont
        let script: Script
    }

    private struct KanaGlyph {
        let font: NSFont
        let glyph: CGGlyph
        let advance: CGFloat
    }

    private enum KanaProfile {
        case accepted(FullwidthKanaMetrics, NSFont)
        case unavailable
    }

    let font: NSFont
    let advance: CGFloat
    let permitsExtensionA: Bool
    private let script: Script
    private static var measured: [Proof: Self] = [:]
    private static var rejected: Set<Proof> = []
    private static var kanaProfiles: [NSFont: KanaProfile] = [:]

    /// 业务作用：按文字类别确认真实级联字体的固定步距，并单独保留扩展 A 的字体资格。
    /// 参数说明:
    /// - base: 当前主题、语言与缩放实际使用的基础字体。
    /// - script: 当前原文完整行已经确认的文字类别。
    /// 返回：提供对应文字的固定步距与适用范围，字形或步距不完整时为空。
    static func resolve(from base: NSFont, script: Script = .han) -> Self? {
        let key = Proof(base: base, script: script)
        if let value = measured[key] {
            return value
        }
        guard !rejected.contains(key) else {
            return nil
        }
        let result: Self?
        switch script {
        case .han:
            result = measureHan(from: base)
        case .hangul:
            result = measureUniformScript(from: base, script: script, characters: Array(0xAC00...0xD7A3))
        case .halfwidthKana:
            result = measureUniformScript(from: base, script: script, characters: Array(0xFF66...0xFF9D))
        case .fullwidthKana:
            if case .accepted(let metrics, let actual) = fullwidthKanaProfile(from: base), metrics.isUniform {
                result = Self(font: actual, advance: metrics.primaryAdvance, permitsExtensionA: false, script: script)
            }
            else {
                result = nil
            }
        }
        guard let result else {
            if rejected.count >= 32 {
                rejected.removeAll()
            }
            rejected.insert(key)
            return nil
        }
        if measured.count >= 32 {
            measured.removeAll()
        }
        measured[key] = result
        return result
    }

    /// 业务作用：为统一汉字和明确全角标点取得真实字体度量，独立确认扩展 A 能否共用。
    /// 参数说明:
    /// - base: 当前原生编辑视图的实际基础字体。
    /// 返回：基本字形完整等宽时提供度量，并标识扩展 A 是否使用同一实际步距。
    private static func measureHan(from base: NSFont) -> Self? {
        let characters = Array(UInt16(0x4E00)...UInt16(0x9FFF)) + PlainHanLine.fullwidthPunctuation
        let fallback = CTFontCreateForString(base as CTFont, "中" as CFString, CFRange(location: 0, length: 1))
        guard let advance = uniformAdvance(of: characters, font: fallback) else {
            return nil
        }
        // 扩展 A 使用不同级联或步距时仍保留基本汉字原有资格，不能用一套坐标解释两种字体。
        let extended = CTFontCreateForString(base as CTFont, "㐀" as CFString, CFRange(location: 0, length: 1))
        let permitsExtensionA =
            CFEqual(fallback, extended)
            && uniformAdvance(of: Array(UInt16(0x3400)...UInt16(0x4DBF)), font: fallback) == advance
        return Self(
            font: fallback as NSFont,
            advance: advance,
            permitsExtensionA: permitsExtensionA,
            script: .han
        )
    }

    /// 业务作用：用当前基础字体实际整形整个许可区间，保证裁剪后的独立字形采用已验证的步距。
    /// 参数说明:
    /// - base: 当前原生编辑视图的实际基础字体。
    /// - script: 实际已限定为独立标量的文字类别。
    /// - characters: 覆盖当前模式所需的 BMP 标量和整形上下文。
    /// 返回：全部字形使用同一实际字体、独立字形和固定步距时提供度量，否则为空。
    private static func measureUniformScript(from base: NSFont, script: Script, characters: [UInt16]) -> Self? {
        let value = String(decoding: characters, as: UTF16.self)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: [.font: base]))
        // 整形后使用实际字形片段中的字体，短样本查询的级联配置可与真实片段不同。
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], let first = runs.first,
            let fallback = (CTRunGetAttributes(first) as NSDictionary)[kCTFontAttributeName] as? NSFont,
            let advance = uniformAdvance(of: characters, font: fallback as CTFont)
        else {
            return nil
        }
        var covered = 0
        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let count = CTRunGetGlyphCount(run)
            let range = CTRunGetStringRange(run)
            guard let actual = attributes[kCTFontAttributeName], CFEqual(actual as CFTypeRef, fallback),
                count > 0, range.location == covered, range.length == count,
                CTRunGetStatus(run).intersection([.rightToLeft, .nonMonotonic]).isEmpty
            else {
                return nil
            }
            var advances = [CGSize](repeating: .zero, count: count)
            CTRunGetAdvances(run, CFRange(location: 0, length: 0), &advances)
            guard
                advances.allSatisfy({
                    abs($0.width - advance) < 0.000_001 && $0.height == 0
                })
            else {
                return nil
            }
            covered += count
        }
        guard covered == characters.count else {
            return nil
        }
        return Self(font: fallback, advance: advance, permitsExtensionA: false, script: script)
    }

    /// 业务作用：为相同原生基础字体复用完整假名字形步距，后台只接收已验证的宽度数据。
    /// 参数说明:
    /// - base: 当前主题和缩放所用的实际字体。
    /// 返回：完整字形集合的真实横向步距，证据不完整时为空。
    static func fullwidthKanaMetrics(from base: NSFont) -> FullwidthKanaMetrics? {
        if case .accepted(let metrics, _) = fullwidthKanaProfile(from: base) {
            return metrics
        }
        return nil
    }

    /// 业务作用：字体级联确认只对当前字体度量有效，缓存不随任意正文规模增长。
    /// 参数说明:
    /// - base: 当前实际基础字体。
    /// 返回：同一字体的完整测量结果或资格拒绝。
    private static func fullwidthKanaProfile(from base: NSFont) -> KanaProfile {
        if let cached = kanaProfiles[base] {
            return cached
        }
        let profile = measureFullwidthKana(from: base)
        if kanaProfiles.count >= 32 {
            kanaProfiles.removeAll()
        }
        kanaProfiles[base] = profile
        return profile
    }

    /// 业务作用：确认完整全角假名集合的独立字形与步距，允许按原生级联使用各自字体。
    /// 参数说明:
    /// - base: 当前原生编辑视图的实际基础字体。
    /// 返回：每个标量在上下文和孤立位置使用相同字形、字距与字体时提供完整步距，否则拒绝。
    private static func measureFullwidthKana(from base: NSFont) -> KanaProfile {
        let sample = fullwidthKanaProofText()
        guard let contextual = kanaGlyphs(sample, from: base), let first = contextual.first else {
            return .unavailable
        }
        var independent: [UInt16: KanaGlyph] = [:]
        for scalar in PlainHanLine.fullwidthKanaScalars {
            guard let glyph = kanaGlyphs([scalar], from: base)?.first else {
                return .unavailable
            }
            independent[scalar] = glyph
        }
        for (scalar, shape) in zip(sample, contextual) {
            // 原生级联可能使用不同字体。只有同一标量在完整行和裁剪边缘使用同一字形时才可共享坐标。
            guard let original = independent[scalar],
                original.glyph == shape.glyph, original.advance == shape.advance,
                CFEqual(original.font, shape.font)
            else {
                return .unavailable
            }
        }
        let advances = independent.mapValues { glyph in
            Double(glyph.advance)
        }
        guard let metrics = FullwidthKanaMetrics(advances: advances) else {
            return .unavailable
        }
        return .accepted(metrics, first.font)
    }

    /// 业务作用：读取实际有界视口设置下的独立假名字形及各自级联字体。
    /// 参数说明:
    /// - characters: 当前需要证明的完整 BMP 标量序列。
    /// - base: 将实际传给 TextKit 视口的基础字体。
    /// 返回：与原标量逐一对应的已整形数据；缺字、组合或纵向推进时为空。
    private static func kanaGlyphs(_ characters: [UInt16], from base: NSFont) -> [KanaGlyph]? {
        // 测量使用与实际有界视口相同的连字和字距设置，默认字距不能作为固定宽度证据。
        let text = NSAttributedString(
            string: String(decoding: characters, as: UTF16.self),
            attributes: [.font: base, .ligature: 0, .kern: 0]
        )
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
                result.append(KanaGlyph(font: font, glyph: glyphs[index], advance: advance.width))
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

    /// 业务作用：对完整字形集合复验可见字形、水平等宽和实际有效步距。
    /// 参数说明:
    /// - characters: 当前字形资格要求的完整 UTF-16 字符集合。
    /// - font: 视图实际级联中的字体。
    /// 返回：全部字形存在、同宽且无垂直位移时提供步距，否则为空。
    private static func uniformAdvance(of characters: [UInt16], font: CTFont) -> CGFloat? {
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        var advances = [CGSize](repeating: .zero, count: characters.count)
        guard !characters.isEmpty, CTFontGetGlyphsForCharacters(font, characters, &glyphs, characters.count),
            glyphs.allSatisfy({
                $0 != 0
            })
        else {
            return nil
        }
        _ = CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
        let advance = advances[0].width
        guard advance.isFinite, advance > 0, advance <= 4096,
            advances.allSatisfy({
                $0.width == advance && $0.height == 0
            })
        else {
            return nil
        }
        return advance
    }

    /// 业务作用：取得与当前字体资格对应的真实换行测量样本。
    /// 参数说明: 无。
    /// 返回：当前文字在原生容器中参与实际断行的独立音节或字形。
    var wrapSample: String {
        switch script {
        case .han: "中"
        case .hangul: "가"
        case .halfwidthKana: "ｶ"
        case .fullwidthKana: "あ"
        }
    }

    /// 业务作用：为有界窗口固定需要显式级联的汉字字体，独立韩文与假名保留原生级联。
    /// 参数说明:
    /// - value: 已读取的单个有界窗口属性字符串，其 UTF-16 坐标对应完整原字节。
    /// 返回：为连续汉字及已确认标点指定字体，其它合格文字保留基础字体带来的原生段落行高。
    func apply(to value: NSMutableAttributedString) {
        if script != .han {
            // 级联字距已由实际字形片段确认，显式替换基础字体会去掉原生段落的行高下限。
            return
        }
        var start: Int?
        for (index, scalar) in value.string.utf16.enumerated() {
            if PlainHanLine.usesHanFont(scalar),
                permitsExtensionA || !(0x3400...0x4DBF).contains(scalar)
            {
                start = start ?? index
            }
            else if let lower = start {
                value.addAttribute(.font, value: font, range: NSRange(location: lower, length: index - lower))
                start = nil
            }
        }
        if let start {
            value.addAttribute(
                .font,
                value: font,
                range: NSRange(location: start, length: value.length - start)
            )
        }
    }
}
