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
        case hanAndKana
        case hangulAndKana
    }

    private struct Proof: Hashable {
        let base: NSFont
        let script: Script
    }

    let font: NSFont
    let advance: CGFloat
    let permitsExtensionA: Bool
    private let script: Script
    private var kana: NativeFullwidthKanaFont? = nil
    private var hanKana: NativeHanKanaFont? = nil
    private var kanaContext: EastAsianGlyphMetrics.KanaContext = .ordinary
    private var keepsFullwidthKanaClusters = false
    private static var measured: [Proof: Self] = [:]
    private static var rejected: Set<Proof> = []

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
            result = measureUniformScript(
                from: base,
                script: script,
                characters: PlainHanLine.precomposedHangulScalars
            )
        case .halfwidthKana:
            result = measureUniformScript(from: base, script: script, characters: Array(0xFF66...0xFF9D))
        case .fullwidthKana:
            let measured = fullwidthKana(from: base, first: 0x3041)
            result = measured?.kanaMetrics?.isUniform == true ? measured : nil
        case .hanAndKana, .hangulAndKana:
            result = nil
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

    /// 业务作用：以物理行的首个实际标量选择可复现的原生假名字体级联。
    /// 参数说明:
    /// - base: 当前主题与缩放后的实际基础字体。
    /// - first: 物理行的首个真实全角假名。
    /// 返回：实际段首上下文可复现时提供字体映射及步距，未知组合时为空。
    static func fullwidthKana(from base: NSFont, first: UInt16) -> Self? {
        guard let kana = NativeFullwidthKanaFont.resolve(from: base, first: first) else {
            return nil
        }
        return Self(
            font: kana.firstFont,
            advance: kana.metrics.primaryAdvance,
            permitsExtensionA: false,
            script: .fullwidthKana,
            kana: kana
        )
    }

    /// 业务作用：保留基本汉字和全角假名混排行实际段首的级联选择。
    /// 参数说明:
    /// - base: 当前编辑器实际基础字体。
    /// - first: 该物理行的首个完整原标量。
    /// 返回：两种文字都能以实际步距和稳定级联字形重排时提供字体证据，否则为空。
    static func hanAndKana(from base: NSFont, first: UInt16) -> Self? {
        mixedKana(from: base, first: first, companion: .han)
    }

    /// 业务作用：复用已经按原物理段首确认的全角假名混排级联。
    /// 参数说明:
    /// - base: 当前编辑器实际基础字体。
    /// - first: 该物理行的首个完整原标量。
    /// - companion: 假名相邻的基本汉字或预组韩文。
    /// 返回：保留全体实际字形、字距及段首字体的混排配置，未知级联时为空。
    static func mixedKana(from base: NSFont, first: UInt16, companion: PlainHanLine.KanaCompanion) -> Self? {
        guard let proof = NativeHanKanaFont.resolve(from: base, first: first, companion: companion) else {
            return nil
        }
        return Self(
            font: proof.firstFont,
            advance: proof.metrics.primaryAdvance,
            permitsExtensionA: false,
            script: companion == .han ? .hanAndKana : .hangulAndKana,
            hanKana: proof
        )
    }

    /// 业务作用：向后台横向索引传递实际混排步距，原生字体对象留在主线程。
    /// 参数说明: 无。
    /// 返回：按当前真实段首证明的混排字宽，其它脚本为空。
    var hanKanaMetrics: EastAsianGlyphMetrics? {
        hanKana?.metrics
    }

    /// 业务作用：从逻辑行内部裁剪时继承真实假名段的级联。
    /// 参数说明:
    /// - context: 当前原字节窗口前的原文假名状态。
    /// 返回：同一字体度量及从当前原文状态开始的属性选择。
    func startingKanaContext(_ context: EastAsianGlyphMetrics.KanaContext) -> Self {
        var current = self
        current.kanaContext = context
        return current
    }

    /// 业务作用：以完整物理段首的级联重现全角假名，同时保留原始基字与附标的共同字形属性。
    /// 参数说明: 无。
    /// 返回：适用于已确认分解写法的同一原生字体配置。
    func keepingFullwidthKanaClusters() -> Self {
        var current = self
        current.keepsFullwidthKanaClusters = true
        return current
    }

    /// 业务作用：后台只使用当前物理行的真实假名字宽，不传递 AppKit 字体对象。
    /// 参数说明: 无。
    /// 返回：该行经原生级联确认的全角假名字宽。
    var kanaMetrics: FullwidthKanaMetrics? {
        kana?.metrics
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
        case .hanAndKana: "中"
        case .hangulAndKana: "가"
        }
    }

    /// 业务作用：为有界窗口复现完整行的原生汉字或全角假名字体级联。
    /// 参数说明:
    /// - value: 已读取的单个有界窗口属性字符串，其 UTF-16 坐标对应完整原字节。
    /// 返回：在原字节对应的显示范围设置已证实的级联，保留其它文字的原生字体属性。
    func apply(to value: NSMutableAttributedString) {
        if let kana {
            kana.rendering.apply(to: value, keepsFullwidthKanaClusters: keepsFullwidthKanaClusters)
            return
        }
        if let hanKana {
            var context = kanaContext
            if let alternate = hanKana.alternateRendering {
                hanKana.rendering.apply(
                    to: value,
                    alternate: alternate,
                    keepsFullwidthKanaClusters: keepsFullwidthKanaClusters
                ) { scalar in
                    hanKana.metrics.usesAlternateKana(scalar, context: &context)
                }
            }
            else {
                hanKana.rendering.apply(to: value, keepsFullwidthKanaClusters: keepsFullwidthKanaClusters)
            }
            return
        }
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
