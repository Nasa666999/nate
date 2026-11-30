import AppKit
import CoreText
import NateCore
import os

struct NativeArabicLineMeasurement: @unchecked Sendable {
    private let font: CTFont
    private let paragraph: CTParagraphStyle
    let tabInterval: Double

    /// 业务作用：固定编辑器实际字体与右到左基础方向，供后台整形同一来源的原文。
    /// 参数说明:
    /// - font: 已应用主题、语言和缩放的实际基础字体。
    /// - tabWidth: 当前语言采用的实际制表列数。
    /// 返回：只共享不可变 Core Text 对象的测量来源。
    init(font: NSFont, tabWidth: Int = 4) {
        self.font = font as CTFont
        tabInterval =
            max(1, NSAttributedString(string: " ", attributes: [.font: font]).size().width) * Double(tabWidth)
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
        guard let shaped = measure(directionalText(text), boundaries: boundary.map { [$0] } ?? []) else {
            return nil
        }
        return ArabicLineIndex.Measurement(
            width: shaped.width,
            vertical: shaped.vertical,
            distanceToBoundary: shaped.distances.first
        )
    }

    /// 业务作用：按 TextKit 的右对齐制表样式恢复实际原文片段在完整逻辑行中的停靠。
    /// 参数说明:
    /// - text: 原始 UTF-8 对应的正文，非终止片段保留后继原词。
    /// - boundaries: 在需要复验处使用的局部 UTF-16 原文位置。
    /// - firstStop: 相对片段实际右端的第一个整行停靠距离。
    /// 返回：字体、方向与制表相位对应的整形数据。
    func measureTabbed(_ text: String, at boundaries: [Int], firstStop: Double?) -> ArabicLineIndex
        .TabMeasurement?
    {
        if firstStop == nil, !text.utf8.contains(9) {
            // 无实际 Tab 的方向片段复用同一不可变段落样式，以原字体和全部原字节验证接缝。
            return measure(directionalText(text), boundaries: boundaries)
        }
        let style = NSMutableParagraphStyle()
        style.baseWritingDirection = .rightToLeft
        style.defaultTabInterval = tabInterval
        style.tabStops =
            firstStop.map { [NSTextTab(textAlignment: .right, location: $0, options: [:])] } ?? []
        let attributed = NSAttributedString(
            string: text,
            attributes: [.font: font, .paragraphStyle: style]
        )
        let hasTrailingTabs = text.utf8.reversed().first { $0 != 32 } == 9
        if hasTrailingTabs {
            // 实际强阿拉伯段首的插入点对应制表网格右端，弱字串或前置 Tab 无法提供此证据。
            guard let first = text.utf16.first, ArabicLineIndex.isStrongArabicLetter(first) else {
                return nil
            }
        }
        return measure(attributed, boundaries: boundaries, hasTrailingTabs: hasTrailingTabs)
    }

    /// 业务作用：在同一实际字体下并行取得无制表相位依赖的原文度量。
    /// 参数说明:
    /// - requests: 同一逻辑行中需要复验的有限原文片段及其原插入点。
    /// 返回：按原请求顺序交付原生度量，任一片段缺少证据时相应位置为空。
    func measureDirectionalContexts(_ requests: [ArabicLineIndex.ContextRequest]) -> [ArabicLineIndex
        .TabMeasurement?]
    {
        let shapes = OSAllocatedUnfairLock(
            initialState: [ArabicLineIndex.TabMeasurement?](repeating: nil, count: requests.count)
        )
        // 每个片段独立创建属性文本和布局行，线程之间只共用不可变字体与段落样式。
        DispatchQueue.concurrentPerform(iterations: requests.count) { index in
            let request = requests[index]
            let shape = autoreleasepool {
                measure(directionalText(request.text), boundaries: request.positions)
            }
            shapes.withLock {
                $0[index] = shape
            }
        }
        return shapes.withLock { $0 }
    }

    /// 业务作用：复用实际字体和段落基本方向整形不含真实 Tab 的原文。
    /// 参数说明:
    /// - text: 原字节按原顺序解码的实际正文。
    /// 返回：用于核对真实连写和隔离位置的原生文本。
    private func directionalText(_ text: String) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
            ]
        )
    }

    /// 业务作用：从实际形态提取可用于完整原文坐标的字宽、行高和接缝位置。
    /// 参数说明:
    /// - attributed: 已固定实际字体、方向及制表属性的原文。
    /// - boundaries: 需要确认的原文 UTF-16 位置。
    /// - hasTrailingTabs: 段末真实制表符会使原生边界和网格右端不同。
    /// 返回：原生度量与接缝方向一致时交付证据，否则为空。
    private func measure(
        _ attributed: NSAttributedString,
        boundaries: [Int],
        hasTrailingTabs: Bool = false
    ) -> ArabicLineIndex.TabMeasurement? {
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let trailing = CTLineGetTrailingWhitespaceWidth(line)
        let physicalRight = width - trailing
        let start = CTLineGetOffsetForStringIndex(line, 0, nil)
        let end = CTLineGetOffsetForStringIndex(line, attributed.length, nil)
        let overhang = hasTrailingTabs ? max(0, Double(start) - physicalRight) : 0
        let gridRight = physicalRight + overhang
        // Core Text 的右到左尾随空格向零点左侧延伸，拉丁段首也可能在右边缘内侧。沿真实物理范围检查停靠点。
        guard width.isFinite, width > 0, start.isFinite, end.isFinite,
            ascent.isFinite, descent.isFinite, leading.isFinite,
            trailing.isFinite, trailing >= 0, physicalRight >= 0,
            Double(start) >= -trailing - 0.01, Double(end) >= -trailing - 0.01,
            Double(start) <= gridRight + 0.01, Double(end) <= gridRight + 0.01
        else {
            return nil
        }
        var offsets: [Double] = []
        offsets.reserveCapacity(boundaries.count)
        for boundary in boundaries {
            guard (0...attributed.length).contains(boundary) else {
                return nil
            }
            var secondary: CGFloat = 0
            let primary = CTLineGetOffsetForStringIndex(line, boundary, &secondary)
            // 双向交界可以存在两个不同插入点，只有原文空格和强阿拉伯字母形成同一个停靠点才能拆分。
            guard primary.isFinite, secondary.isFinite, abs(primary - secondary) < 0.01 else {
                return nil
            }
            offsets.append(gridRight - Double(primary))
        }
        return ArabicLineIndex.TabMeasurement(
            width: width,
            vertical: .init(ascent: Double(ascent), descent: Double(descent), leading: Double(leading)),
            distances: offsets,
            rightOverhang: overhang
        )
    }
}
