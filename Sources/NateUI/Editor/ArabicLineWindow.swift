import AppKit
import NateCore

@MainActor
final class ArabicLineWindow: LongLineProjection {
    private struct Window {
        let native: LineLayout
        let sections: ClosedRange<Int>
        let offset: CGFloat
    }

    private let snapshot: DocumentSnapshot
    private let index: ArabicLineIndex
    private let font: NSFont
    private let appearance: NSAppearance
    private let theme: EditorThemeDefinition?
    private let language: String?
    private let fontZoomAdjustment: CGFloat
    private let originUTF16: Int
    private let empty: LineLayout
    private let leftEdge: CGFloat
    private var window: Window?
    private(set) var unavailableReason: String?
    private(set) var height: CGFloat = 20
    let width: CGFloat
    var content: EditorContentManager {
        window?.native.content ?? empty.content
    }
    var manager: NSTextLayoutManager {
        window?.native.manager ?? empty.manager
    }
    var renderedRange: ByteRange {
        window?.native.range ?? empty.range
    }
    var characterCount: Int {
        index.characterCount
    }

    /// 业务作用：以完整阿拉伯文物理行的原生字形距离建立按需视口，保留默认连写和附标。
    /// 参数说明:
    /// - snapshot: 当前编辑器中的完整不可变正文。
    /// - range: 不含原行结束符的完整范围。
    /// - index: 使用同一方向、字体及原文得到的后台度量。
    /// - font: 原主题尚未应用的基础字体。
    /// - appearance: 实际视图使用的外观。
    /// - theme: 当前语言和文档关联的主题。
    /// - language: 当前语言的身份。
    /// - fontZoomAdjustment: 当前视图的实际点数增量。
    /// - rightEdge: 当前编辑器正文的真实右边缘。
    /// 返回：首个 TextKit 片段也能确认后台度量时提供完整逻辑行的投影。
    init?(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        index: ArabicLineIndex,
        font: NSFont,
        appearance: NSAppearance,
        theme: EditorThemeDefinition?,
        language: String?,
        fontZoomAdjustment: CGFloat,
        rightEdge: CGFloat
    ) {
        guard range == index.range, index.matches(snapshot.text),
            let origin = snapshot.text.utf16Offset(byte: range.lower),
            let end = index.anchors.last
        else {
            return nil
        }
        self.snapshot = snapshot
        self.index = index
        self.font = font
        self.appearance = appearance
        self.theme = theme
        self.language = language
        self.fontZoomAdjustment = fontZoomAdjustment
        originUTF16 = origin
        width = max(rightEdge, CGFloat(end.distance))
        leftEdge = width - CGFloat(end.distance)
        empty = LineLayout(
            snapshot: snapshot,
            range: ByteRange(range.lower, range.lower),
            font: font,
            fontZoomAdjustment: fontZoomAdjustment,
            width: 1,
            tokens: [],
            rtl: true,
            appearance: appearance,
            theme: theme,
            language: language
        )
        // 实际 TextKit 片段先确认后台距离及行高，随后才允许完整行进入像素导航。
        guard let first = makeWindow(for: 0...0) else {
            return nil
        }
        height = first.native.height
        window = first
    }

    /// 业务作用：以完整行的右侧坐标选择实际可见的原文段。
    /// 参数说明:
    /// - viewport: 完整物理行坐标中的可见区域。
    /// 返回：当前原生片段替换为覆盖有效视口的有界片段。
    func updateViewport(_ viewport: NSRect) {
        guard viewport.minX.isFinite, viewport.maxX.isFinite else {
            return
        }
        let first = index.section(atDistance: Double(width - viewport.maxX))
        let last = index.section(atDistance: Double(width - viewport.minX))
        project(first...last)
    }

    /// 业务作用：从完整行像素找到真正接收鼠标的原生字形和原文位置。
    /// 参数说明:
    /// - point: 相对完整逻辑行的真实像素位置。
    /// 返回：字形对应的行内 UTF-16，范围之外采用方向相应端点。
    func character(at point: NSPoint) -> Int {
        guard point.x.isFinite, point.y.isFinite else {
            return 0
        }
        if point.x <= leftEdge {
            return characterCount
        }
        if point.x >= width {
            return 0
        }
        let section = index.section(atDistance: Double(width - point.x))
        project(section...section)
        guard let window else {
            return 0
        }
        let local = window.native.character(at: NSPoint(x: point.x - window.offset, y: point.y))
        return window.native.originUTF16 - originUTF16 + local
    }

    /// 业务作用：把远端附标、原生连字及普通字形的插入点放回完整行的真实坐标。
    /// 参数说明:
    /// - local: 当前物理行内的 UTF-16 位置。
    /// - downstream: 调用方指定的视觉亲和性。
    /// 返回：原生光标矩形；未能复验当前窗口时为空矩形。
    func caret(at local: Int, downstream: Bool) -> NSRect {
        let position = min(characterCount, max(0, local))
        let section = index.section(containing: position)
        project(section...section)
        guard let window else {
            return .zero
        }
        let relative = position - (window.native.originUTF16 - originUTF16)
        return window.native.caret(at: relative, downstream: downstream).offsetBy(dx: window.offset, dy: 0)
    }

    /// 业务作用：完整选择仅针对现有屏幕片段向 TextKit 请求形状。
    /// 参数说明:
    /// - selection: 完整来源中的原始字节选区。
    /// 返回：已验证片段中与该选择相交的原生矩形。
    func selectionRects(_ selection: ByteRange) -> [NSRect] {
        guard let window else {
            return []
        }
        let start = max(selection.lower, window.native.range.lower)
        let end = min(selection.upper, window.native.range.upper)
        guard start < end else {
            return []
        }
        return window.native.selectionRects(ByteRange(start, end)).map {
            $0.offsetBy(dx: window.offset, dy: 0)
        }
    }

    /// 业务作用：向标记和屏幕阅读提供实际视口中的完整字形簇和原字节。
    /// 参数说明:
    /// - viewport: 对应当前原生片段的正文视口。
    /// 返回：按原文排序的可见字节范围，无有效视口时为空。
    func visibleByteRanges(in viewport: NSRect) -> [ByteRange] {
        guard let window, let row = window.native.nativeLines.first,
            viewport.maxX > leftEdge, viewport.minX < width,
            viewport.maxY > row.bounds.minY, viewport.minY < row.bounds.maxY
        else {
            return []
        }
        let local = viewport.offsetBy(dx: -window.offset, dy: 0)
        guard local.intersects(row.bounds) else {
            return []
        }
        let visible = row.visibleOrderedCharacters(in: local)
        guard visible.length > 0 else {
            return []
        }
        let text = window.native.content.rendered.string as NSString
        let composed = text.rangeOfComposedCharacterSequences(for: visible)
        guard
            let range = snapshot.text.byteRange(
                NSRange(location: window.native.originUTF16 + composed.location, length: composed.length)
            )
        else {
            return []
        }
        return [range]
    }

    /// 业务作用：在完整行坐标中绘制实际原生整形的正文。
    /// 参数说明:
    /// - origin: 完整行在实际编辑视图中的起点。
    /// - context: 真实的屏幕绘制上下文。
    /// 返回：原始视口字形的原生绘制，无正文副作用。
    func draw(at origin: NSPoint, in context: CGContext) {
        guard let window else {
            return
        }
        window.native.draw(at: NSPoint(x: origin.x + window.offset, y: origin.y), in: context)
    }

    /// 业务作用：选区绘制复用与普通正文相同的连写、附标和视口平移。
    /// 参数说明:
    /// - origin: 完整行在实际视图中的起点。
    /// - color: 当前主题的选区前景。
    /// - context: 已裁剪到原文选区的绘制上下文。
    /// 返回：真实原生字形的高亮前景，无正文副作用。
    func drawForeground(at origin: NSPoint, color: NSColor, in context: CGContext) {
        guard let window else {
            return
        }
        window.native.drawForeground(
            at: NSPoint(x: origin.x + window.offset, y: origin.y),
            color: color,
            in: context
        )
    }

    /// 业务作用：只有覆盖新请求的 TextKit 窗口通过裁剪证据时才能重新开放绘制和输入返回。
    /// 参数说明:
    /// - sections: 新屏幕或光标请求的全部连续整形段。
    /// 返回：确认成功时原子替换内容和原生坐标，证据不足时清空过期窗口。
    private func project(_ sections: ClosedRange<Int>) {
        let first = max(0, sections.lowerBound - 1)
        let last = min(index.anchors.count - 2, sections.upperBound + 1)
        if let window, window.sections.contains(first), window.sections.contains(last) {
            return
        }
        // 字形或视口超过预算时撤回旧内容，避免文本服务将过期位置用于当前输入。
        guard let candidate = makeWindow(for: first...last), abs(candidate.native.height - height) < 0.03
        else {
            window = nil
            unavailableReason = "当前阿拉伯文视口缺少有界原生整形证据，完整原文仍可保存。"
            return
        }
        window = candidate
        unavailableReason = nil
    }

    /// 业务作用：在真实物理空格处分隔原文，并比较每个接缝的 TextKit 与后台距离。
    /// 参数说明:
    /// - sections: 请求的连续阿拉伯文字形段。
    /// 返回：原文的有界原生投影及其实际平移；违反预算或任何接缝不符时为空。
    private func makeWindow(for sections: ClosedRange<Int>) -> Window? {
        let anchors = index.anchors
        let first = sections.lowerBound
        let last = sections.upperBound
        let start = anchors[first]
        let end = anchors[last + 1]
        let count = end.character - start.character
        let bytes = ByteRange(start.byte, end.byte)
        // 两侧保留实际原文。只有逐个接缝也与完整行一致，片段才能用于全行坐标。
        guard count <= EditorNativeLayoutPolicy.maximumWindowCharacters,
            bytes.count <= EditorNativeLayoutPolicy.maximumParagraphBytes
        else {
            return nil
        }
        let native = LineLayout(
            snapshot: snapshot,
            range: bytes,
            font: font,
            fontZoomAdjustment: fontZoomAdjustment,
            width: max(1_000_000, 2 * CGFloat(end.distance - start.distance)),
            tokens: [],
            rtl: true,
            appearance: appearance,
            theme: theme,
            language: language
        )
        guard native.isSingleVisualLine, let row = native.nativeLines.first, row.lower == 0,
            row.upper == count
        else {
            return nil
        }
        let right = native.caret(at: 0).minX
        guard right.isFinite else {
            return nil
        }
        for anchor in anchors[(first + 1)...(last + 1)] {
            let position = native.caret(at: anchor.character - start.character).minX
            guard abs(right - position - CGFloat(anchor.distance - start.distance)) < 0.03 else {
                return nil
            }
        }
        return Window(native: native, sections: first...last, offset: width - CGFloat(start.distance) - right)
    }
}
