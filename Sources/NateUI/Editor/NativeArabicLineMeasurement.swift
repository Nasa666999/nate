import AppKit
import CoreText
import NateCore

struct NativeArabicLineMeasurement: @unchecked Sendable {
    private let font: CTFont
    private let paragraph: CTParagraphStyle

    /// 业务作用：固定编辑器实际字体与右到左基础方向，供后台整形同一来源的原文。
    /// 参数说明:
    /// - font: 已应用主题、语言和缩放的实际基础字体。
    /// 返回：只共享不可变 Core Text 对象的测量来源。
    init(font: NSFont) {
        self.font = font as CTFont
        var direction = CTWritingDirection.rightToLeft
        paragraph = withUnsafePointer(to: &direction) { value in
            var setting = CTParagraphStyleSetting(
                spec: .baseWritingDirection,
                valueSize: MemoryLayout<CTWritingDirection>.size,
                value: UnsafeRawPointer(value)
            )
            return CTParagraphStyleCreate(&setting, 1)
        }
    }

    /// 业务作用：用默认连字、字距及实际级联字体取得完整词的原生方向距离。
    /// 参数说明:
    /// - text: 从原文空格处分隔出的实际正文。
    /// - boundary: 需要复验时，连接处在该段中的 UTF-16 位置。
    /// 返回：实际字宽与垂直度量；缺少有序的右到左端点时为空。
    func measure(_ text: String, at boundary: Int?) -> ArabicLineIndex.Measurement? {
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
            ]
        )
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let trailing = CTLineGetTrailingWhitespaceWidth(line)
        let physicalRight = width - trailing
        let start = CTLineGetOffsetForStringIndex(line, 0, nil)
        let end = CTLineGetOffsetForStringIndex(line, attributed.length, nil)
        // Core Text 的右到左尾随空格向零点左侧延伸，拉丁段首也可能在右边缘内侧。沿真实物理范围检查停靠点。
        guard width.isFinite, width > 0, start.isFinite, end.isFinite,
            ascent.isFinite, descent.isFinite, leading.isFinite,
            trailing.isFinite, trailing >= 0, physicalRight >= 0,
            Double(start) >= -trailing - 0.01, Double(end) >= -trailing - 0.01,
            Double(start) <= physicalRight + 0.01, Double(end) <= physicalRight + 0.01
        else {
            return nil
        }
        var offset: Double?
        if let boundary {
            var secondary: CGFloat = 0
            let primary = CTLineGetOffsetForStringIndex(line, boundary, &secondary)
            // 双向交界可以存在两个不同插入点，只有原文空格和强阿拉伯字母形成同一个停靠点才能拆分。
            guard primary.isFinite, secondary.isFinite, abs(primary - secondary) < 0.01 else {
                return nil
            }
            offset = physicalRight - Double(primary)
        }
        return ArabicLineIndex.Measurement(
            width: width,
            vertical: .init(ascent: Double(ascent), descent: Double(descent), leading: Double(leading)),
            distanceToBoundary: offset
        )
    }
}
