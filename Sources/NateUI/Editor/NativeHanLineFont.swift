import AppKit
import CoreText
import NateCore

@MainActor
struct NativeHanLineFont {
    let font: NSFont
    let advance: CGFloat
    let permitsExtensionA: Bool
    private static var measured: [NSFont: Self] = [:]
    private static var rejected: Set<NSFont> = []

    /// 业务作用：确认基本汉字及全角标点使用固定步距，另行验证同一字体是否完整覆盖扩展 A。
    /// 参数说明:
    /// - base: 当前主题、语言与缩放实际使用的基础字体。
    /// 返回：提供基本汉字的固定步距以及可选扩展字形资格，基本字形度量失效时为空。
    static func resolve(from base: NSFont) -> Self? {
        if let value = measured[base] {
            return value
        }
        guard !rejected.contains(base) else {
            return nil
        }
        let characters = Array(UInt16(0x4E00)...UInt16(0x9FFF)) + PlainHanLine.fullwidthPunctuation
        let sample = "中" as CFString
        let fallback = CTFontCreateForString(base as CTFont, sample, CFRange(location: 0, length: 1))
        guard let advance = uniformAdvance(of: characters, font: fallback) else {
            if rejected.count >= 32 {
                rejected.removeAll()
            }
            rejected.insert(base)
            return nil
        }
        // 扩展 A 使用不同级联或步距时仍保留基本汉字原有资格，不能用一套坐标解释两种字体。
        let extended = CTFontCreateForString(base as CTFont, "㐀" as CFString, CFRange(location: 0, length: 1))
        let permitsExtensionA =
            CFEqual(fallback, extended)
            && uniformAdvance(of: Array(UInt16(0x3400)...UInt16(0x4DBF)), font: fallback) == advance
        let result = Self(font: fallback as NSFont, advance: advance, permitsExtensionA: permitsExtensionA)
        if measured.count >= 32 {
            measured.removeAll()
        }
        measured[base] = result
        return result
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

    /// 业务作用：有界原生窗口中的已确认汉字固定采用实际级联字体，避免窗口边界改变回退字体。
    /// 参数说明:
    /// - value: 已读取的单个有界窗口属性字符串，其 UTF-16 坐标对应完整原字节。
    /// 返回：仅改变连续全角字形的字体属性，字符串与其余样式保持。
    func apply(to value: NSMutableAttributedString) {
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
