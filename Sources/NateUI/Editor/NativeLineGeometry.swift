import AppKit
import NateCore

@MainActor
struct NativeLineGeometry {
    let line: NSTextLineFragment
    let bounds: NSRect
    let lower: Int
    let upper: Int
    let sourceLength: Int

    /// 业务作用：缓存原生视觉行的真实范围与位置，重复光标查询不重新桥接整份行片段数组。
    /// 参数说明:
    /// - line: 已经完成排版的原生视觉行。
    /// - origin: 所属布局片段在逻辑段落中的起点。
    /// - sourceLength: 当前呈现段落完整 UTF-16 长度。
    /// 返回：原生范围及矩形均完整有效时建立证据，否则拒绝虚构坐标。
    init?(line: NSTextLineFragment, origin: NSPoint, sourceLength: Int) {
        let range = line.characterRange
        let bounds = line.typographicBounds.offsetBy(dx: origin.x, dy: origin.y)
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
            range.location <= sourceLength, range.length <= sourceLength - range.location,
            bounds.minX.isFinite, bounds.minY.isFinite, bounds.width.isFinite, bounds.height.isFinite,
            bounds.width >= 0, bounds.height >= 0
        else {
            return nil
        }
        self.line = line
        self.bounds = bounds
        lower = range.location
        upper = range.location + range.length
        self.sourceLength = sourceLength
    }

    /// 业务作用：命中继续由原生字形决定，系统哨兵只能按同一真实行的原生端点收束。
    /// 参数说明:
    /// - point: 相对逻辑段落的真实像素位置。
    /// 返回：段落内合法 UTF-16 位置，不把系统哨兵叠加到文档起点。
    func character(at point: NSPoint) -> Int {
        let local = NSPoint(
            x: point.x - bounds.minX,
            y: point.y - bounds.minY
        )
        let index = line.characterIndex(for: local)
        if index != NSNotFound, index >= 0, index <= sourceLength {
            return index
        }
        let first = line.locationForCharacter(at: lower)
        let last = line.locationForCharacter(at: upper)
        return abs(local.x - first.x) <= abs(local.x - last.x) ? lower : upper
    }

    /// 业务作用：光标位置使用已索引视觉行的原生字符边缘，保留软换行的上游亲和性。
    /// 参数说明:
    /// - local: 属于本视觉行的段落 UTF-16 位置。
    /// 返回：逻辑段落坐标中的真实原生光标矩形。
    func caret(at local: Int) -> NSRect {
        let point = line.locationForCharacter(at: local)
        return NSRect(
            x: point.x + bounds.minX,
            y: bounds.minY,
            width: 1.5,
            height: bounds.height
        )
    }

    /// 业务作用：用每个完整半角假名字形的原生插入点确认已知步距，组合内部保留 TextKit 的本地语境。
    /// 参数说明:
    /// - units: 当前视觉行未经规范化的完整 UTF-16 原文。
    /// - advance: 实际半角标量的已确认步距。
    /// 返回：每个合法字形端点与实测步距吻合时为真。
    func provesHalfwidthKanaCarets(in units: ArraySlice<UInt16>, advance: CGFloat) -> Bool {
        guard upper - lower == units.count else {
            return false
        }
        let origin = caret(at: lower).minX
        for (offset, scalar) in units.enumerated() where scalar != 0xFF9E && scalar != 0xFF9F {
            if abs(caret(at: lower + offset).minX - origin - CGFloat(offset) * advance) >= 0.04 {
                return false
            }
        }
        return abs(caret(at: upper).minX - origin - CGFloat(units.count) * advance) < 0.04
    }

    /// 业务作用：在同一原文上复验每个全角分解组合的端点，单独附标不提供光标位置。
    /// 参数说明:
    /// - units: 当前原生视觉行未经规范化的完整 UTF-16 原文。
    /// - metrics: 物理段首及实际字体确认的完整组合宽度。
    /// - startingAt: 当前原文片段从前段继承的真实假名级联。
    /// 返回：全部合法端点吻合时为实际行宽，任何几何或原文失配时为空。
    func fullwidthKanaWidth(
        in units: String.UTF16View,
        metrics: FullwidthKanaMetrics,
        startingAt: EastAsianGlyphMetrics.KanaContext = .ordinary
    ) -> CGFloat? {
        var context = startingAt
        return fullwidthKanaWidth(in: units, metrics: metrics, advancingContext: &context)
    }

    /// 业务作用：检查当前原生视觉行后向下一行交付同一连续假名段的真实状态。
    /// 参数说明:
    /// - units: 当前视觉行未经规范化的完整原始 UTF-16。
    /// - metrics: 该物理行实际字体确认的全角分解字形度量。
    /// - advancingContext: 当前真实行首的原文级联，仅在全部光标通过复验后推进。
    /// 返回：成功时为当前实际原生视觉行宽度，否则为空。
    func fullwidthKanaWidth(
        in units: String.UTF16View,
        metrics: FullwidthKanaMetrics,
        advancingContext: inout EastAsianGlyphMetrics.KanaContext
    ) -> CGFloat? {
        var context = advancingContext
        guard let positions = metrics.markedCaretPositions(in: units, advancingContext: &context),
            positions.count == upper - lower + 1
        else {
            return nil
        }
        let origin = caret(at: lower).minX
        for (offset, position) in positions.enumerated() {
            if let position, abs(caret(at: lower + offset).minX - origin - position) >= 0.04 {
                return nil
            }
        }
        advancingContext = context
        return caret(at: upper).minX - origin
    }

    /// 业务作用：以同一方向的原生行裁剪视口，尾随空格保持在真实可见范围内。
    /// 参数说明:
    /// - viewport: 已包含标记宽度余量的逻辑段落视口。
    /// 返回：本行连续 UTF-16 范围；调用方先确认字形顺序，并对含组合的结果扩展簇边界。
    func visibleOrderedCharacters(in viewport: NSRect) -> NSRange {
        guard viewport.minX.isFinite, viewport.maxX.isFinite else {
            return NSRange(location: lower, length: 0)
        }
        let first = character(at: NSPoint(x: viewport.minX, y: bounds.midY))
        let last = character(at: NSPoint(x: viewport.maxX, y: bounds.midY))
        let start = max(lower, min(upper, min(first, last)) - 1)
        let end = min(upper, max(lower, max(first, last)) + 1)
        return NSRange(location: start, length: max(0, end - start))
    }
}
