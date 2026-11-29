import AppKit
import NateCore

@MainActor
protocol LongLineProjection: AnyObject {
    var content: EditorContentManager { get }
    var manager: NSTextLayoutManager { get }
    var renderedRange: ByteRange { get }
    var unavailableReason: String? { get }
    var characterCount: Int { get }
    var width: CGFloat { get }
    var height: CGFloat { get }

    /// 业务作用：按当前可见区域准备实际原生窗口。
    /// 参数说明:
    /// - viewport: 完整逻辑行坐标中的正文视口。
    /// 返回：对应的有界片段与当前来源的几何证据。
    func updateViewport(_ viewport: NSRect)

    /// 业务作用：将真实原生字形命中映射到完整逻辑行的字符位置。
    /// 参数说明:
    /// - point: 完整逻辑行坐标中的实际命中点。
    /// 返回：原行 UTF-16 位置；无有效几何时暂停映射。
    func character(at point: NSPoint) -> Int

    /// 业务作用：以实际字形边缘定位编辑光标和操作面板。
    /// 参数说明:
    /// - local: 完整逻辑行内的 UTF-16 位置。
    /// - downstream: 是否使用软换行后相邻视觉行的边缘。
    /// 返回：完整行坐标中的原生光标矩形。
    func caret(at local: Int, downstream: Bool) -> NSRect

    /// 业务作用：使用当前原生窗口确定显示范围，全文选择仍由内核保留。
    /// 参数说明:
    /// - selection: 完整原文的实际字节范围。
    /// 返回：该范围在活动窗口中的可见原生片段。
    func selectionRects(_ selection: ByteRange) -> [NSRect]

    /// 业务作用：为屏幕标记和辅助读取提供真实可见原文。
    /// 参数说明:
    /// - viewport: 完整逻辑行坐标中的请求范围。
    /// 返回：可见原生片段的合法原始字节范围。
    func visibleByteRanges(in viewport: NSRect) -> [ByteRange]

    /// 业务作用：在完整逻辑行坐标中呈现当前有界原生内容。
    /// 参数说明:
    /// - origin: 当前逻辑行在编辑器中的实际坐标。
    /// - context: 真实绘制上下文。
    /// 返回：只呈现实际可见字形，正文由内核继续管理。
    func draw(at origin: NSPoint, in context: CGContext)

    /// 业务作用：让可见选择前景与同一原生字形对齐。
    /// 参数说明:
    /// - origin: 当前逻辑行实际绘制起点。
    /// - color: 主题的明确选择前景。
    /// - context: 已裁剪为实际选择的绘制上下文。
    /// 返回：对应原始选择的屏幕前景，无正文副作用。
    func drawForeground(at origin: NSPoint, color: NSColor, in context: CGContext)
}

@MainActor
protocol VisualLineProjection: LongLineProjection {
    var rowCount: Int { get }

    /// 业务作用：导航按完整逻辑行的原生纵坐标确定当前视觉行。
    /// 参数说明:
    /// - y: 相对逻辑行的实际纵坐标。
    /// 返回：该点所在的原生视觉行索引。
    func row(at y: CGFloat) -> Int

    /// 业务作用：从原字节投影对应的 UTF-16 停靠确定目标视觉行。
    /// 参数说明:
    /// - offset: 完整逻辑行的相对 UTF-16 位置。
    /// - downstream: 共享断点取实际后继视觉行为真。
    /// 返回：已确认的视觉行索引，位置无效时为空。
    func visualRow(containing offset: Int, downstream: Bool) -> Int?

    /// 业务作用：视觉 Home 和 End 使用有界段落的真实端点。
    /// 参数说明:
    /// - row: 当前完整逻辑行的视觉行索引。
    /// - atStart: 沿正文顺序取视觉行首为真。
    /// 返回：同一来源中的实际 UTF-16 位置，无证据时为空。
    func visualBoundary(in row: Int, atStart: Bool) -> Int?

    /// 业务作用：上下移动使用目标视觉行的真实原生命中。
    /// 参数说明:
    /// - row: 目标实际视觉行。
    /// - x: 完整逻辑行坐标中的像素横点。
    /// 返回：原文的插入点及上下游身份，无有效窗口时为空。
    func visualCaret(in row: Int, x: CGFloat) -> LineVisualCaret?
}
