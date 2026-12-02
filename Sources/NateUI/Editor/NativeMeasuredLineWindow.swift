import AppKit
import NateCore

@MainActor
final class NativeMeasuredLineWindow: VisualLineProjection {
    enum Source {
        case unwrapped(ArabicLineIndex)
        case wrapped(NativeSoftWrapIndex)

        /// 业务作用：测量与视口排版始终采用同一原生段落方向。
        /// 参数说明: 无。
        /// 返回：从右向左的阿拉伯文单行或软换行时为真。
        var rightToLeft: Bool {
            switch self {
            case .unwrapped: true
            case .wrapped(let index): index.rightToLeft
            }
        }

        /// 业务作用：让光标和命中与软换行测量使用同一份完整肤色字形边界。
        /// 参数说明: 无。
        /// 返回：允许多个 UTF-16 单元共用同一字形的混排索引，其它来源为空。
        var emoticonClusters: NativeSoftWrapIndex.EmoticonClusters? {
            if case .wrapped(let index) = self {
                return index.emoticonClusters
            }
            return nil
        }
    }

    @MainActor
    private struct Window {
        let native: LineLayout
        let sections: ClosedRange<Int>
        let offset: CGPoint
        var directionBands: [NativeArabicDirectionBand]? = nil
        var confirmedUpperByte: Int? = nil
        var confirmedHeight: CGFloat? = nil
        var usesDirectionBandsForSelection = false

        /// 业务作用：可见字符扫描只读取通过当前断点复验的原生行。
        /// 参数说明: 无。
        /// 返回：确认可用的视觉行范围，保留语境的末行留在排版输入中。
        var visibleLines: ArraySlice<NativeLineGeometry> {
            confirmedHeight == nil ? native.nativeLines[...] : native.nativeLines.prefix(sections.count)
        }
    }

    private let snapshot: DocumentSnapshot
    private let source: Source
    private let containerWidth: CGFloat
    private let font: NSFont
    private let appearance: NSAppearance
    private let theme: EditorThemeDefinition?
    private let language: String?
    private let tabWidth: Int
    private let fontZoomAdjustment: CGFloat
    private let originUTF16: Int
    private let empty: LineLayout
    private let leftEdge: CGFloat
    private let sectionCount: Int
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
    let characterCount: Int
    var rowCount: Int {
        switch source {
        case .unwrapped: 1
        case .wrapped(let index): index.rows.count
        }
    }

    /// 业务作用：以完整原文的距离或断点建立视口，保留来源对应的实际字形和软换行。
    /// 参数说明:
    /// - snapshot: 当前编辑器中的完整不可变正文。
    /// - range: 不含原行结束符的完整范围。
    /// - source: 使用同一方向、字体及原文得到的真实字宽或断点。
    /// - font: 原主题尚未应用的基础字体。
    /// - appearance: 实际视图使用的外观。
    /// - theme: 当前语言和文档关联的主题。
    /// - language: 当前语言的身份。
    /// - fontZoomAdjustment: 当前视图的实际点数增量。
    /// - rightEdge: 当前编辑器正文的真实右边缘。
    /// - containerWidth: 原生软换行采用的当前正文宽度。
    /// - tabWidth: 当前语言采用的实际制表间距。
    /// 返回：首个 TextKit 片段也能确认当前度量时提供完整逻辑行的投影。
    init?(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        source: Source,
        font: NSFont,
        appearance: NSAppearance,
        theme: EditorThemeDefinition?,
        language: String?,
        fontZoomAdjustment: CGFloat,
        rightEdge: CGFloat,
        containerWidth: CGFloat,
        tabWidth: Int = 4
    ) {
        guard let origin = snapshot.text.utf16Offset(byte: range.lower) else {
            return nil
        }
        switch source {
        case .unwrapped(let index):
            guard range == index.range, index.matches(snapshot.text), let end = index.anchors.last else {
                return nil
            }
            width = max(rightEdge, CGFloat(end.distance))
            leftEdge = width - CGFloat(end.distance)
            characterCount = index.characterCount
            sectionCount = index.anchors.count - 1
        case .wrapped(let index):
            guard range == index.range, containerWidth == index.containerWidth, index.matches(snapshot.text),
                index.tabWidth == nil || index.tabWidth == tabWidth
            else {
                return nil
            }
            width = index.width
            leftEdge = 0
            height = index.height
            characterCount = index.characterCount
            sectionCount = index.rows.count
        }
        self.snapshot = snapshot
        self.source = source
        self.containerWidth = containerWidth
        self.font = font
        self.appearance = appearance
        self.theme = theme
        self.language = language
        self.tabWidth = tabWidth
        self.fontZoomAdjustment = fontZoomAdjustment
        originUTF16 = origin
        empty = LineLayout(
            snapshot: snapshot,
            range: ByteRange(range.lower, range.lower),
            font: font,
            fontZoomAdjustment: fontZoomAdjustment,
            width: 1,
            tokens: [],
            rtl: source.rightToLeft,
            appearance: appearance,
            theme: theme,
            language: language
        )
        // 实际 TextKit 片段先确认距离或断点，随后才允许完整行进入像素导航。
        guard let first = makeWindow(for: 0...0) else {
            return nil
        }
        if case .unwrapped = source {
            height = first.native.height
        }
        window = first
    }

    /// 业务作用：以完整行的横向距离或原生视觉行选择实际可见的原文段。
    /// 参数说明:
    /// - viewport: 完整物理行坐标中的可见区域。
    /// 返回：当前原生片段替换为覆盖有效视口的有界片段。
    func updateViewport(_ viewport: NSRect) {
        guard viewport.minX.isFinite, viewport.maxX.isFinite, viewport.minY.isFinite, viewport.maxY.isFinite
        else {
            return
        }
        switch source {
        case .unwrapped(let index):
            let gridRight = width + CGFloat(index.rightOverhang)
            let first = index.section(atDistance: Double(gridRight - viewport.maxX))
            let last = index.section(atDistance: Double(gridRight - viewport.minX))
            project(first...last)
        case .wrapped(let index):
            project(index.row(at: viewport.minY)...index.row(at: viewport.maxY))
        }
    }

    /// 业务作用：从完整行像素找到真正接收鼠标的原生字形和原文位置。
    /// 参数说明:
    /// - point: 相对完整逻辑行的真实像素位置。
    /// 返回：字形对应的行内 UTF-16，范围之外采用方向相应端点。
    func character(at point: NSPoint) -> Int {
        guard point.x.isFinite, point.y.isFinite else {
            return 0
        }
        let section: Int
        switch source {
        case .unwrapped(let index):
            if !index.hasMixedDirection {
                if point.x <= leftEdge {
                    return characterCount
                }
                if point.x >= width {
                    return 0
                }
            }
            section = index.section(atDistance: Double(width - point.x) + index.rightOverhang)
        case .wrapped(let index):
            section = index.row(at: point.y)
        }
        project(section...section)
        guard let window else {
            return 0
        }
        let local = window.native.character(
            at: NSPoint(x: point.x - window.offset.x, y: point.y - window.offset.y)
        )
        if !source.rightToLeft {
            let row = window.native.nativeLines[section - window.sections.lowerBound]
            let position = scalarHit(local, in: row, origin: window.native.originUTF16, x: point.x)
            return window.native.originUTF16 - originUTF16 + position
        }
        return window.native.originUTF16 - originUTF16 + local
    }

    /// 业务作用：把远端附标、原生连字及普通字形的插入点放回完整行的真实坐标。
    /// 参数说明:
    /// - local: 当前物理行内的 UTF-16 位置。
    /// - downstream: 调用方指定的视觉亲和性。
    /// 返回：原生光标矩形；未能复验当前窗口时为空矩形。
    func caret(at local: Int, downstream: Bool) -> NSRect {
        let position = min(characterCount, max(0, local))
        if let clusters = source.emoticonClusters, clusters.byte(at: position) == nil {
            return .zero
        }
        guard source.rightToLeft || snapshot.text.byteOffset(utf16: originUTF16 + position) != nil else {
            return .zero
        }
        let section: Int
        switch source {
        case .unwrapped(let index):
            section = index.section(containing: position)
        case .wrapped(let index):
            section = index.row(containing: position, downstream: downstream)
        }
        project(section...section)
        guard let window else {
            return .zero
        }
        let relative = position - (window.native.originUTF16 - originUTF16)
        // 正文末端只有一个真实停靠位置，即便调用方请求后继亲和性也须沿实际末行定位。
        return window.native.caret(at: relative, downstream: downstream && position < characterCount)
            .offsetBy(
                dx: window.offset.x,
                dy: window.offset.y
            )
    }

    /// 业务作用：分页和页边确认鼠标所在的真实视觉行。
    /// 参数说明:
    /// - y: 相对完整逻辑行的实际纵坐标。
    /// 返回：已索引的视觉行；关闭软换行时使用同一单行。
    func row(at y: CGFloat) -> Int {
        switch source {
        case .unwrapped: 0
        case .wrapped(let index): index.row(at: y)
        }
    }

    /// 业务作用：按显示亲和性确定当前光标属于哪一侧的实际软换行。
    /// 参数说明:
    /// - offset: 当前完整逻辑行中的 UTF-16 位置。
    /// - downstream: 共享原文端点采用后继视觉行时为真。
    /// 返回：当前可用的原生视觉行，范围外为空。
    func visualRow(containing offset: Int, downstream: Bool) -> Int? {
        if let clusters = source.emoticonClusters, clusters.byte(at: offset) == nil {
            return nil
        }
        guard (0...characterCount).contains(offset),
            source.rightToLeft || snapshot.text.byteOffset(utf16: originUTF16 + offset) != nil
        else {
            return nil
        }
        switch source {
        case .unwrapped: return 0
        case .wrapped(let index): return index.row(containing: offset, downstream: downstream)
        }
    }

    /// 业务作用：在相同原生视口内确认视觉行的逻辑首尾。
    /// 参数说明:
    /// - row: 正文中的实际视觉行位置。
    /// - atStart: 返回逻辑起点为真，返回逻辑结束点为假。
    /// 返回：经当前原生片段确认的 UTF-16 停靠位置。
    func visualBoundary(in row: Int, atStart: Bool) -> Int? {
        guard (0..<rowCount).contains(row) else {
            return nil
        }
        switch source {
        case .unwrapped:
            return atStart ? 0 : characterCount
        case .wrapped(let index):
            project(row...row)
            guard window != nil else {
                return nil
            }
            let positions = index.units(for: row...row)
            return atStart ? positions.lowerBound : positions.upperBound
        }
    }

    /// 业务作用：上下方向键沿目标实际视觉行定位，并保留原始逻辑插入点。
    /// 参数说明:
    /// - row: 目标视觉行的位置。
    /// - x: 编辑器实际横向停靠位置。
    /// 返回：有效的原文端点及共享视觉边界的前沿身份。
    func visualCaret(in row: Int, x: CGFloat) -> LineVisualCaret? {
        guard (0..<rowCount).contains(row), x.isFinite else {
            return nil
        }
        switch source {
        case .unwrapped:
            let unit = character(at: NSPoint(x: x, y: height / 2))
            return unavailableReason == nil ? LineVisualCaret(offset: unit, atLeadingEdge: unit == 0) : nil
        case .wrapped:
            project(row...row)
            guard let window else {
                return nil
            }
            let local = window.native.nativeLines[row - window.sections.lowerBound]
            let hit = local.character(at: NSPoint(x: x, y: local.bounds.midY))
            let limited = scalarHit(hit, in: local, origin: window.native.originUTF16, x: x)
            let unit = window.native.originUTF16 - originUTF16 + limited
            return LineVisualCaret(offset: unit, atLeadingEdge: limited == local.lower)
        }
    }

    /// 业务作用：将左到右表情的代理项或肤色内部命中收束到最近的完整原生插入点。
    /// 参数说明:
    /// - hit: TextKit 报告的局部 UTF-16 位置。
    /// - row: 命中所在的实际原生视觉行。
    /// - origin: 当前段落在原文中的 UTF-16 起点。
    /// - x: 当前左到右原生视觉行内的实际横坐标。
    /// 返回：夹在当前视觉行内的有效插入点；右到左布局保留原有命中职责。
    private func scalarHit(_ hit: Int, in row: NativeLineGeometry, origin: Int, x: CGFloat) -> Int {
        let limited = min(row.upper, max(row.lower, hit))
        if let clusters = source.emoticonClusters {
            let start = origin - originUTF16
            let character = start + limited
            guard let before = clusters.boundary(at: character - 1, forward: false),
                let after = clusters.boundary(at: character + 1, forward: true)
            else {
                return row.lower
            }
            let previous = max(row.lower, before - start)
            let next = min(row.upper, after - start)
            if clusters.byte(at: character) != nil {
                let insertion = row.caret(at: limited).minX
                let units = x < insertion ? limited - previous : next - limited
                // 普通字符和真实 Tab 沿用 TextKit 的命中。只在整簇内部按两侧实际字形比较。
                if units != 4 {
                    return limited
                }
            }
            // TextKit 可能报告原簇内部的标量位置，只按两侧真实插入点的像素距离判定。
            var closest = previous
            var distance = abs(x - row.caret(at: previous).minX)
            for candidate in [limited, next] where clusters.byte(at: start + candidate) != nil {
                let nextDistance = abs(x - row.caret(at: candidate).minX)
                if nextDistance < distance {
                    closest = candidate
                    distance = nextDistance
                }
            }
            return closest
        }
        guard !source.rightToLeft, limited > row.lower, limited < row.upper,
            snapshot.text.byteOffset(utf16: origin + limited) == nil
        else {
            return limited
        }
        let before = row.caret(at: limited - 1).minX
        let after = row.caret(at: limited + 1).minX
        return abs(x - before) <= abs(after - x) ? limited - 1 : limited + 1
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
        let end = min(selection.upper, window.confirmedUpperByte ?? window.native.range.upper)
        guard start < end else {
            return []
        }
        let rects: [NSRect]
        if window.usesDirectionBandsForSelection, let bands = window.directionBands,
            let row = window.native.nativeLines.first,
            let lower = snapshot.text.utf16Offset(byte: start),
            let upper = snapshot.text.utf16Offset(byte: end)
        {
            let origin = window.native.originUTF16
            rects = NativeArabicDirectionBand.selectionRects(
                (lower - origin)..<(upper - origin),
                bands: bands,
                row: row
            )
        }
        else {
            rects = window.native.selectionRects(ByteRange(start, end))
        }
        return rects.map {
            $0.offsetBy(dx: window.offset.x, dy: window.offset.y)
        }
    }

    /// 业务作用：向标记和屏幕阅读提供实际视口中的完整字形簇和原字节。
    /// 参数说明:
    /// - viewport: 对应当前原生片段的正文视口。
    /// 返回：按原文排序的可见字节范围，无有效视口时为空。
    func visibleByteRanges(in viewport: NSRect) -> [ByteRange] {
        guard let window else {
            return []
        }
        let local = viewport.offsetBy(dx: -window.offset.x, dy: -window.offset.y)
        let text = window.native.content.rendered.string as NSString
        let joiningControls = CharacterSet(charactersIn: "\u{200C}\u{200D}")
        let fixedClusters = text.rangeOfCharacter(from: joiningControls).location != NSNotFound
        let origin = window.native.originUTF16
        if case .wrapped(let index) = source, index.hasMixedDirection {
            return visibleMixedRows(in: local, window: window, text: text, fixedClusters: fixedClusters)
        }
        if let bands = window.directionBands, let row = window.native.nativeLines.first {
            guard local.intersects(row.bounds) else {
                return []
            }
            let visible = bands.filter { $0.left < local.maxX && local.minX < $0.right }
                .map(\.units).sorted { $0.location < $1.location }
            let original = visible.compactMap { units in
                let composed = fixedClusters ? units : text.rangeOfComposedCharacterSequences(for: units)
                return visibleGlyphBytes(composed, origin: origin, fixedClusters: fixedClusters)
            }
            var ranges: [ByteRange] = []
            for piece in original {
                if let last = ranges.last, last.upper >= piece.lower {
                    ranges[ranges.count - 1] = ByteRange(last.lower, max(last.upper, piece.upper))
                }
                else {
                    ranges.append(piece)
                }
            }
            return ranges
        }
        return window.visibleLines.compactMap { row in
            guard local.intersects(row.bounds) else {
                return nil
            }
            let visible = row.visibleOrderedCharacters(in: local)
            guard visible.length > 0 else {
                return nil
            }
            let composed = fixedClusters ? visible : text.rangeOfComposedCharacterSequences(for: visible)
            return visibleGlyphBytes(composed, origin: origin, fixedClusters: fixedClusters)
        }
    }

    /// 业务作用：视口可见字节与编辑、辅助功能采用相同的零宽连接控制附着范围。
    /// 参数说明:
    /// - units: 由原生字形矩形取得的局部 UTF-16 范围。
    /// - origin: 该段落在完整正文中的 UTF-16 起点。
    /// - fixedClusters: 当前段落含零宽连接控制，范围需按固定 Unicode 字形边界补齐。
    /// 返回：覆盖完整可见原字形的字节范围，不能确认原字节或边界时为空。
    private func visibleGlyphBytes(_ units: NSRange, origin: Int, fixedClusters: Bool) -> ByteRange? {
        guard
            let bytes = snapshot.text.byteRange(
                NSRange(location: origin + units.location, length: units.length)
            )
        else {
            return nil
        }
        guard fixedClusters, !bytes.isEmpty else {
            return bytes
        }
        // 矩形证明字形的可见位置，零宽控制的附着范围沿固定原文规则确认。
        guard var navigation = try? GraphemeNavigation(text: snapshot.text),
            let first = try? navigation.range(at: bytes.lower, forward: true),
            let last = try? navigation.range(at: bytes.upper, forward: false)
        else {
            return nil
        }
        return ByteRange(first.lower, last.upper)
    }

    /// 业务作用：从混排软换行取得真实可见字节，部分横向裁剪时以 TextKit 字形矩形确认。
    /// 参数说明:
    /// - viewport: 平移至当前原生窗口后的可见矩形。
    /// - window: 已验证同一原文、断点及方向的局部段落。
    /// - text: 局部段落的实际 UTF-16 视图。
    /// - fixedClusters: 当前段落含连接控制，按固定字形边界逐项比较原生矩形。
    /// 返回：按原文排序的可见字节，保留完整附标和选择范围。
    private func visibleMixedRows(
        in viewport: NSRect,
        window: Window,
        text: NSString,
        fixedClusters: Bool
    ) -> [ByteRange] {
        var result: [ByteRange] = []
        let origin = window.native.originUTF16
        for row in window.visibleLines where viewport.intersects(row.bounds) {
            let length = row.upper - row.lower
            if viewport.minX <= row.bounds.minX, viewport.maxX >= row.bounds.maxX,
                let span = visibleGlyphBytes(
                    NSRange(location: row.lower, length: length),
                    origin: origin,
                    fixedClusters: fixedClusters
                )
            {
                result.append(span)
                continue
            }
            // 双向视觉行被边栏或容器裁去一部分时，两端命中可能跨越不可见字串。直接读取实际选择片段。
            var local = row.lower
            var navigation = fixedClusters ? try? GraphemeNavigation(text: snapshot.text) : nil
            while local < row.upper {
                let bytes: ByteRange?
                if fixedClusters {
                    // 原生连写组合可能覆盖相邻字母。逐个原字形比对矩形，不能把其它视觉行的字母带入。
                    guard let start = snapshot.text.byteOffset(utf16: origin + local),
                        let cluster = try? navigation?.range(at: start, forward: true),
                        let end = snapshot.text.utf16Offset(byte: cluster.upper), end > origin + local
                    else {
                        break
                    }
                    local = end - origin
                    bytes = cluster
                }
                else {
                    let cluster = text.rangeOfComposedCharacterSequence(at: local)
                    local = NSMaxRange(cluster)
                    bytes = visibleGlyphBytes(cluster, origin: origin, fixedClusters: false)
                }
                guard let bytes,
                    window.native.selectionRects(bytes).contains(where: { viewport.intersects($0) })
                else {
                    continue
                }
                if let last = result.last, last.upper >= bytes.lower {
                    result[result.count - 1] = ByteRange(last.lower, max(last.upper, bytes.upper))
                }
                else {
                    result.append(bytes)
                }
            }
        }
        return result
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
        drawConfirmed(window, at: origin, in: context) { point in
            window.native.draw(at: point, in: context)
        }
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
        drawConfirmed(window, at: origin, in: context) { point in
            window.native.drawForeground(at: point, color: color, in: context)
        }
    }

    /// 业务作用：需要原文尾部恢复方向时，只绘制已经复验的视觉行。
    /// 参数说明:
    /// - window: 当前原生片段及已确认的正文高度。
    /// - origin: 完整逻辑行的编辑器绘制起点。
    /// - context: 真实绘制上下文。
    /// - paint: 在转换后的原生位置绘制正文或选择前景。
    /// 返回：尾部字形仅作为方向语境，不产生未验证的可见内容。
    private func drawConfirmed(
        _ window: Window,
        at origin: NSPoint,
        in context: CGContext,
        paint: (NSPoint) -> Void
    ) {
        let point = NSPoint(x: origin.x + window.offset.x, y: origin.y + window.offset.y)
        guard let height = window.confirmedHeight else {
            paint(point)
            return
        }
        let clip = context.boundingBoxOfClipPath
        context.saveGState()
        // 原生段末行仍可给前面的数字提供方向证据，但其自身只在完整断点复验后才能呈现。
        context.clip(to: NSRect(x: clip.minX, y: point.y, width: clip.width, height: height))
        paint(point)
        context.restoreGState()
    }

    /// 业务作用：只有覆盖新请求的 TextKit 窗口通过裁剪证据时才能重新开放绘制和输入返回。
    /// 参数说明:
    /// - sections: 新屏幕或光标请求的全部连续整形段。
    /// 返回：确认成功时原子替换内容和原生坐标，证据不足时清空过期窗口。
    private func project(_ sections: ClosedRange<Int>) {
        let padding: Int
        let singleLine: Bool
        switch source {
        case .unwrapped:
            padding = 1
            singleLine = true
        case .wrapped:
            padding = 4
            singleLine = false
        }
        let first = max(0, sections.lowerBound - padding)
        let last = min(sectionCount - 1, sections.upperBound + padding)
        if let window, window.sections.contains(first), window.sections.contains(last) {
            return
        }
        // 字形或视口超过预算时撤回旧内容，避免文本服务将过期位置用于当前输入。
        guard let candidate = makeWindow(for: first...last),
            !singleLine || abs(candidate.native.height - height) < 0.03
        else {
            window = nil
            unavailableReason = "当前长行视口缺少有界原生排版证据，完整原文仍可保存。"
            return
        }
        window = candidate
        unavailableReason = nil
    }

    /// 业务作用：使用真实空格或已确认的视觉断点恢复当前 TextKit 原文。
    /// 参数说明:
    /// - sections: 请求的连续原文字形段。
    /// 返回：原文的有界原生投影及其实际平移；违反预算或任何接缝不符时为空。
    private func makeWindow(for sections: ClosedRange<Int>) -> Window? {
        switch source {
        case .unwrapped(let index):
            return makeUnwrappedWindow(for: sections, index: index)
        case .wrapped(let index):
            return makeWrappedWindow(for: sections, index: index)
        }
    }

    /// 业务作用：在真实空格处分隔连续原文，复验整条单行的原生字宽。
    /// 参数说明:
    /// - sections: 当前可见的连续原整形段。
    /// - index: 完整物理行的真实横向距离。
    /// 返回：通过所有接缝校验的有界原生正文；当前行高或字宽不符时为空。
    private func makeUnwrappedWindow(for sections: ClosedRange<Int>, index: ArabicLineIndex) -> Window? {
        let anchors = index.anchors
        let first = sections.lowerBound
        let last = sections.upperBound
        let start = anchors[first]
        let end = anchors[last + 1]
        let bytes = ByteRange(start.byte, end.contextEndByte ?? end.byte)
        // 两侧保留实际原文。只有逐个接缝也与完整行一致，片段才能用于全行坐标。
        guard let upper = snapshot.text.utf16Offset(byte: bytes.upper),
            upper - originUTF16 - start.character <= EditorNativeLayoutPolicy.maximumWindowCharacters,
            bytes.count <= EditorNativeLayoutPolicy.maximumParagraphBytes
        else {
            return nil
        }
        let native = nativeLayout(
            bytes,
            width: max(1_000_000, 2 * CGFloat(end.distance - start.distance)),
            wraps: false,
            firstTabStop: index.firstTabStop(after: start.distance)
        )
        guard native.isSingleVisualLine, let row = native.nativeLines.first, row.lower == 0,
            row.upper == upper - originUTF16 - start.character
        else {
            return nil
        }
        let terminalOverhang = end.character == index.characterCount ? CGFloat(index.rightOverhang) : 0
        let right =
            index.hasMixedDirection && !(index.isTabbed && first > 0)
            ? row.bounds.maxX + terminalOverhang : native.caret(at: 0).minX
        // 尾部窗口必须从实际字形重新确认网格右端，避免原空白使选区和光标沿不同的横坐标发布。
        guard right.isFinite,
            !index.isTabbed || abs(right - row.bounds.maxX - terminalOverhang) < 0.03
        else {
            return nil
        }
        for anchor in anchors[(first + 1)...(last + 1)] {
            let position: CGFloat
            if index.hasMixedDirection, anchor.character == end.character, end.contextEndByte == nil {
                position = row.bounds.minX
            }
            else {
                position = native.caret(at: anchor.character - start.character).minX
            }
            let correction = anchor.character == index.characterCount ? terminalOverhang : 0
            guard abs(right - position - CGFloat(anchor.distance - start.distance) - correction) < 0.03 else {
                return nil
            }
        }
        let bands: [NativeArabicDirectionBand]?
        if index.hasMixedDirection {
            // 拉丁字与数字的视觉顺序不能靠完整行两端推断；先核对实际方向字串的命中再开放视口。
            guard
                let measured = NativeArabicDirectionBand.measure(
                    in: native,
                    row: row,
                    retainsDirectionalControls: index.includesDirectionalIsolates
                        || index.includesDirectionalEmbeddings
                        || index.includesDirectionalMarks
                )
            else {
                return nil
            }
            bands = measured
        }
        else {
            bands = nil
        }
        return Window(
            native: native,
            sections: sections,
            offset: CGPoint(x: width + CGFloat(index.rightOverhang - start.distance) - right, y: 0),
            directionBands: bands,
            // 尾随 Tab 改变 TextKit 的选择投影，末尾窗口沿已经核实的实际字形确认屏幕选区。
            usesDirectionBandsForSelection: terminalOverhang > 0
        )
    }

    /// 业务作用：以实际软换行断点排版视口，保留每个视觉行的原文及上下游位置。
    /// 参数说明:
    /// - requested: 当前视口和相邻上下文所需的原视觉行。
    /// - index: 同一容器下的完整原生断点索引。
    /// 返回：断点、行高和真实横向端点一致时交付局部 TextKit 正文。
    private func makeWrappedWindow(for requested: ClosedRange<Int>, index: NativeSoftWrapIndex) -> Window? {
        if !index.rightToLeft {
            let lower = max(0, requested.lowerBound - 1)
            let upper = min(index.rows.count - 1, requested.upperBound + 1)
            // 默认断行仍需相邻真实原文，切片边缘变化时回到已由测量核对的完整片段。
            if let window = verifyWrappedWindow(for: lower...upper, index: index) {
                return window
            }
            let context = index.measuredContext(for: requested)
            return verifyWrappedWindow(for: context.rows, index: index, original: context.bytes)
        }
        var lowerRow = requested.lowerBound
        var upperRow = requested.upperBound
        let original = index.measuredContext(for: requested)
        // 视觉行可能落在连写词、括号或隔离范围内部。让实际连写与镜像继续使用完整原文的方向。
        while lowerRow > original.rows.lowerBound,
            index.rows[lowerRow - 1].openScopeAfter
                || !NativeSoftWrapIndex.hasStableStart(
                    in: snapshot.text,
                    at: originUTF16 + index.rows[lowerRow - 1].upper,
                    mixed: index.hasMixedDirection
                )
        {
            lowerRow -= 1
        }
        while upperRow < index.rows.count - 1,
            index.rows[upperRow].openScopeAfter
                || !NativeSoftWrapIndex.followsWordSeparator(
                    in: snapshot.text,
                    at: originUTF16 + index.rows[upperRow].upper
                )
        {
            upperRow += 1
        }
        let rows = lowerRow...upperRow
        if let result = verifyWrappedWindow(for: rows, index: index) {
            return result
        }
        // 局部截断的前后均可能改变数字标点。恢复索引测过的完整输入，仍须复验实际视觉行。
        return verifyWrappedWindow(for: original.rows, index: index, original: original.bytes)
    }

    /// 业务作用：核对当前视口从真实原文得到的每条视觉行。
    /// 参数说明:
    /// - rows: 需要复验的实际视觉行范围及原文语境。
    /// - index: 同一容器下的完整断点与原生坐标。
    /// - original: 独立局部不足时采用已经测量的完整原字节范围。
    /// 返回：断点、高度与方向停靠均相符时交付实际窗口。
    private func verifyWrappedWindow(
        for rows: ClosedRange<Int>,
        index: NativeSoftWrapIndex,
        original: ByteRange? = nil
    ) -> Window? {
        let units = index.units(for: rows)
        guard units.count <= EditorNativeLayoutPolicy.maximumWindowCharacters,
            let lower = snapshot.text.byteOffset(utf16: originUTF16 + units.lowerBound),
            let upper = snapshot.text.byteOffset(utf16: originUTF16 + units.upperBound),
            upper - lower <= EditorNativeLayoutPolicy.maximumParagraphBytes
        else {
            return nil
        }
        let bytes = original ?? ByteRange(lower, upper)
        guard bytes.lower == lower, bytes.upper >= upper,
            bytes.count <= EditorNativeLayoutPolicy.maximumParagraphBytes,
            let end = snapshot.text.utf16Offset(byte: bytes.upper),
            end - originUTF16 - units.lowerBound <= EditorNativeLayoutPolicy.maximumWindowCharacters
        else {
            return nil
        }
        let native = nativeLayout(bytes, width: containerWidth, wraps: true)
        guard native.unavailableReason == nil, native.nativeLines.count >= rows.count,
            native.nativeLines.count <= rows.count + (original == nil ? 0 : 1),
            let first = native.nativeLines.first
        else {
            return nil
        }
        let dy = index.y(of: rows.lowerBound) - first.bounds.minY
        var expectedLower = units.lowerBound
        for (number, local) in zip(rows, native.nativeLines) {
            let expected = index.rows[number]
            // 裁剪后原生引擎必须复现整行的源断点和左右边缘，旧视口不能替代未经验证的行。
            guard local.lower + units.lowerBound == expectedLower,
                local.upper + units.lowerBound == expected.upper,
                abs(local.bounds.minY + dy - index.y(of: number)) < 0.03,
                abs(local.bounds.height - index.rowHeight) < 0.03,
                abs(local.caret(at: local.lower).minX - expected.leading) < 0.03,
                abs(local.caret(at: local.upper).minX - expected.trailing) < 0.03
            else {
                return nil
            }
            expectedLower = expected.upper
        }
        let retainsContext = native.nativeLines.count > rows.count
        return Window(
            native: native,
            sections: rows,
            offset: CGPoint(x: 0, y: dy),
            confirmedUpperByte: retainsContext ? upper : nil,
            confirmedHeight: retainsContext ? native.nativeLines[rows.count - 1].bounds.maxY : nil
        )
    }

    /// 业务作用：使用同一实际字体、方向和默认整形参数创建有界原生段落。
    /// 参数说明:
    /// - bytes: 已验证的原文窗口。
    /// - width: 当前段落采用的真实原生容器宽度。
    /// - wraps: 是否使用实际软换行。
    /// - firstTabStop: 关闭软换行时局部右端之后的首个整行停靠距离。
    /// 返回：局部 TextKit 布局，候选视口尚须通过原文验证。
    private func nativeLayout(
        _ bytes: ByteRange,
        width: CGFloat,
        wraps: Bool,
        firstTabStop: Double? = nil
    ) -> LineLayout {
        LineLayout(
            snapshot: snapshot,
            range: bytes,
            font: font,
            fontZoomAdjustment: fontZoomAdjustment,
            width: width,
            tokens: [],
            rtl: source.rightToLeft,
            appearance: appearance,
            softWrapping: wraps,
            tabWidth: tabWidth,
            rtlFirstTabStop: firstTabStop.map { CGFloat($0) },
            theme: theme,
            language: language
        )
    }
}
