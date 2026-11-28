import AppKit
import NateCore

@MainActor
final class HebrewLineWindow: LongLineProjection {
    enum Source {
        case plain(PlainHebrewLine)
        case tabbed(HanTabColumns)
        case mixed(MixedHebrewLine, tabGrid: HanTabColumns? = nil)

        var range: ByteRange {
            switch self {
            case .plain(let line): line.range
            case .tabbed(let line): line.range
            case .mixed(let line, _): line.range
            }
        }
        var characterCount: Int {
            switch self {
            case .plain(let line): line.characterCount
            case .tabbed(let line): line.characterCount
            case .mixed(let line, _): line.characterCount
            }
        }

        /// 业务作用：为实际字体准备当前原文出现的基字母与第一附标组合。
        /// 参数说明: 无。
        /// 返回：需要额外原生字体验证的组合，未使用附标时为空。
        var markedPairs: [UInt32] {
            switch self {
            case .plain(let line):
                return line.markedPairs
            case .tabbed(let line):
                return line.hebrewMarkedPairs
            case .mixed(let line, _):
                return line.markedPairs
            }
        }

        /// 业务作用：保留当前正文出现的基字母与两个连续附标的完整组合。
        /// 参数说明: 无。
        /// 返回：完整双附标组合，当前来源无此字形时为空。
        var markedDoubles: [UInt64] {
            switch self {
            case .plain(let line):
                return line.markedDoubles
            case .tabbed(let line):
                return line.hebrewMarkedDoubles
            case .mixed(let line, _):
                return line.markedDoubles
            }
        }

        /// 业务作用：局部 TextKit 窗口只能从完整字形簇或已确认的从左到右词串边界开始和结束。
        /// 参数说明:
        /// - unit: 完整逻辑行中的 UTF-16 候选端点。
        /// - roundingUp: 向组合尾端扩张为真，向组合首端扩张为假。
        /// 返回：不会将附标从基字母拆开的实际原文端点。
        func clusterBoundary(at unit: Int, roundingUp: Bool) -> Int? {
            switch self {
            case .plain(let line):
                return line.clusterBoundary(at: unit, roundingUp: roundingUp)
            case .tabbed(let line):
                return line.hebrewClusterBoundary(at: unit, roundingUp: roundingUp)
            case .mixed(let line, _):
                guard let boundary = line.clusterBoundary(at: unit, roundingUp: roundingUp) else {
                    return nil
                }
                let member = roundingUp ? boundary - 1 : boundary
                guard let run = line.leftToRightRun(containing: member) else {
                    return boundary
                }
                return roundingUp ? run.upperBound : run.lowerBound
            }
        }

        /// 业务作用：只为已确认的混排制表片段补上相邻强方向，未验证的附加原文只参与排版。
        /// 参数说明:
        /// - required: 本次需要完整显示或命中的原始 UTF-16 范围。
        /// - capacity: 当前原生窗口可以排版的最多原始单位。
        /// 返回：可用范围和其实际排版范围。缺少真实强字符或超过预算时为空。
        func mixedTabWindow(
            around required: Range<Int>,
            capacity: Int
        ) -> (checked: Range<Int>, native: Range<Int>)? {
            guard case .mixed(let line, let tabGrid) = self, tabGrid != nil,
                let lower = clusterBoundary(at: required.lowerBound, roundingUp: false),
                let upper = clusterBoundary(at: required.upperBound, roundingUp: true),
                let context = line.tabContext(for: lower..<upper, capacity: capacity),
                let start = clusterBoundary(at: context.lowerBound, roundingUp: false),
                let end = clusterBoundary(at: context.upperBound, roundingUp: true),
                end - start <= capacity
            else {
                return nil
            }
            return (lower..<upper, start..<end)
        }

        /// 业务作用：只接纳属于当前原文和实际字体及制表设置的完整右到左索引。
        /// 参数说明:
        /// - text: 当前编辑视图的原文树。
        /// - tabWidth: 当前语言的 Tab 列数。
        /// - advances: 实际原生字体已确认的两种步距。
        /// 返回：正文与有效几何设置均匹配时为真。
        func matches(_ text: PieceTree, tabWidth: Int, advances: HebrewAdvances) -> Bool {
            switch self {
            case .plain(let line):
                return line.matches(text)
            case .tabbed(let line):
                return line.matches(text, tabWidth: tabWidth) && line.containsTab
                    && Double(advances.letter) == line.metrics.hanAdvance
                    && Double(advances.space) == line.metrics.asciiAdvance
            case .mixed(let line, let tabGrid):
                guard line.matches(text), line.containsTab == (tabGrid != nil) else {
                    return false
                }
                guard let tabGrid else {
                    return true
                }
                return tabGrid.range == line.range && tabGrid.containsTab
                    && tabGrid.matches(text, tabWidth: tabWidth)
                    && Double(advances.letter) == tabGrid.metrics.hanAdvance
                    && Double(advances.space) == tabGrid.metrics.asciiAdvance
            }
        }

        /// 业务作用：用实际原文坐标取得完整显示端点，窗口不拆开两字节的基本字母。
        /// 参数说明:
        /// - unit: 整个物理行相对的 UTF-16 位置。
        /// 返回：绝对原始 UTF-8 边界，行外为空。
        func byte(at unit: Int) -> Int? {
            switch self {
            case .plain(let line): line.byte(at: unit)
            case .tabbed(let line): line.byte(at: unit)
            case .mixed(let line, _): line.byte(at: unit)
            }
        }

        /// 业务作用：取相对整行右缘的已证像素坐标与实际制表起点在一个停靠间距内的偏量。
        /// 参数说明:
        /// - unit: 原文的相对 UTF-16 端点。
        /// - advances: 无 Tab 行的真实两类步距。
        /// 返回：实际距离与制表偏量。行外为空。
        @MainActor
        func geometry(at unit: Int, advances: HebrewAdvances) -> (distance: CGFloat, phase: CGFloat)? {
            switch self {
            case .plain(let line):
                return advances.distance(in: line, through: unit).map { ($0, 0) }
            case .tabbed(let line):
                return line.geometry(at: unit).map { (CGFloat($0.distance), CGFloat($0.phase)) }
            case .mixed(let line, let tabGrid):
                if let tabGrid {
                    return tabGrid.geometry(at: unit).map { (CGFloat($0.distance), CGFloat($0.phase)) }
                }
                return line.counts(before: unit).map { counts in
                    let distance =
                        CGFloat(counts.hebrew) * advances.letter + CGFloat(counts.ascii) * advances.space
                    return (distance, 0)
                }
            }
        }

        /// 业务作用：计算局部右端之后第一个完整行停靠位置，防止首行缩进平移整个制表网格。
        /// 参数说明:
        /// - phase: 窗口右端在完整行里的实际制表偏量。
        /// 返回：需要显式停靠时返回局部距离；已位于停靠点或无 Tab 时使用原生默认布局。
        func firstTabStop(after phase: CGFloat) -> CGFloat? {
            guard phase > 0 else {
                return nil
            }
            switch self {
            case .tabbed(let line), .mixed(_, tabGrid: let line?):
                return CGFloat(line.metrics.interval) - phase
            default:
                return nil
            }
        }
    }

    private let snapshot: DocumentSnapshot
    private let source: Source
    private let font: NSFont
    private let appearance: NSAppearance
    private let theme: EditorThemeDefinition?
    private let language: String?
    private let fontZoomAdjustment: CGFloat
    private let tabWidth: Int
    private let metrics: HebrewAdvances
    private var native: LineLayout
    private var units: Range<Int>
    private var tabWindowUnits: Range<Int>?
    private var offsetX: CGFloat
    private(set) var unavailableReason: String?
    let width: CGFloat

    var height: CGFloat {
        native.height
    }
    var renderedRange: ByteRange {
        if let tabWindowUnits, let first = source.byte(at: tabWindowUnits.lowerBound),
            let last = source.byte(at: tabWindowUnits.upperBound)
        {
            return ByteRange(first, last)
        }
        return native.range
    }
    var content: EditorContentManager {
        native.content
    }
    var manager: NSTextLayoutManager {
        native.manager
    }
    var characterCount: Int {
        source.characterCount
    }

    /// 业务作用：仅在真实右到左段落、原文及字形步距都得到确认时发布有界希伯来文窗口。
    /// 参数说明:
    /// - snapshot: 当前编辑视图的固定源正文。
    /// - range: 请求的完整物理行范围。
    /// - source: 同一行原始希伯来字母、空格及实际制表的完整证据。
    /// - font: 当前编辑视图的字体。
    /// - appearance: 当前视图的真实外观。
    /// - theme: 来源完整主题，可以为空。
    /// - language: 当前来源语言标识。
    /// - fontZoomAdjustment: 该视图的实际字号变化。
    /// - tabWidth: 当前语言真实 Tab 的逻辑列数。
    /// 返回：真实原文、字体及首个窗口均验证后可定位远处坐标，有任一差异时为空。
    init?(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        source: Source,
        font: NSFont,
        appearance: NSAppearance,
        theme: EditorThemeDefinition?,
        language: String?,
        fontZoomAdjustment: CGFloat,
        tabWidth: Int
    ) {
        let actual = EditorThemePresentation.baseFont(
            font,
            theme: theme,
            language: language,
            adjustment: fontZoomAdjustment
        )
        let sampleLimit = min(128, source.characterCount)
        let tabSample: (checked: Range<Int>, native: Range<Int>)?
        if case .mixed(_, let grid) = source, grid != nil {
            // 初始原生样本也要保留真实前后强方向，否则不能据其坐标放行整个制表窗口。
            guard
                let measured = source.mixedTabWindow(
                    around: 0..<sampleLimit,
                    capacity: EditorNativeLayoutPolicy.maximumWindowCharacters
                )
            else {
                return nil
            }
            tabSample = measured
        }
        else {
            tabSample = nil
        }
        guard source.range == range,
            range.count > EditorNativeLayoutPolicy.maximumParagraphBytes,
            snapshot.text.byteCount <= EditorNativeLayoutPolicy.maximumDocumentBytes,
            let metrics = HebrewAdvances(font: actual, appearance: appearance),
            source.matches(snapshot.text, tabWidth: tabWidth, advances: metrics),
            metrics.proves(
                source.markedPairs,
                doubles: source.markedDoubles,
                font: actual,
                appearance: appearance
            ),
            let total = source.geometry(at: source.characterCount, advances: metrics),
            let sampleCount = tabSample?.native.upperBound
                ?? source.clusterBoundary(at: sampleLimit, roundingUp: true),
            let sample = source.byte(at: sampleCount),
            let sampleEnd = source.geometry(at: sampleCount, advances: metrics)
        else {
            return nil
        }
        if case .mixed(let line, _) = source,
            !metrics.provesLeftToRightText(
                usesDigits: line.hasASCIIDigits,
                font: actual,
                appearance: appearance
            )
        {
            // 同一原生字体必须确认拉丁字母与数字的步距，远处不能用希伯来宽度猜测视觉边缘。
            return nil
        }
        let native = LineLayout(
            snapshot: snapshot,
            range: ByteRange(range.lower, sample),
            font: font,
            fontZoomAdjustment: fontZoomAdjustment,
            width: 1_000_000,
            tokens: [],
            rtl: true,
            appearance: appearance,
            tabWidth: tabWidth,
            theme: theme,
            language: language
        )
        guard
            let right = Self.nativeRightEdge(
                native,
                source: source,
                advances: metrics,
                start: 0,
                end: sampleCount,
                first: 0,
                distance: sampleEnd.distance,
                checked: tabSample?.checked
            ),
            Self.sensitivePositionsMatch(native, source: source, advances: metrics, start: 0, distance: 0)
        else {
            return nil
        }
        self.snapshot = snapshot
        self.source = source
        self.font = font
        self.appearance = appearance
        self.theme = theme
        self.language = language
        self.fontZoomAdjustment = fontZoomAdjustment
        self.tabWidth = tabWidth
        self.metrics = metrics
        tabWindowUnits = tabSample?.checked
        width = total.distance
        self.native = native
        units = 0..<sampleCount
        offsetX = total.distance - right
    }

    /// 业务作用：以完整行右边缘为原点确定视口中的连续原文，从右向左保持真实阅读顺序。
    /// 参数说明:
    /// - viewport: 当前逻辑行中的真实可见正文范围。
    /// 返回：对应的原生片段更新。坐标或几何失效时暂停呈现。
    func updateViewport(_ viewport: NSRect) {
        guard viewport.minX.isFinite, viewport.maxX.isFinite else {
            return
        }
        project(covering: position(at: viewport.maxX)...min(characterCount, position(at: viewport.minX) + 1))
    }

    /// 业务作用：实际像素命中经原生字形返回完整右到左逻辑行的 UTF-16 坐标。
    /// 参数说明:
    /// - point: 完整行的实际点击位置。
    /// 返回：有效行内边界。超过左右边缘时采用对应的原文端点。
    func character(at point: NSPoint) -> Int {
        guard point.x.isFinite, point.y.isFinite else {
            return 0
        }
        let unit = position(at: point.x)
        project(covering: unit...min(characterCount, unit + 1))
        guard unavailableReason == nil else {
            return 0
        }
        if point.x <= 0 || point.x >= width {
            return unit
        }
        return units.lowerBound + native.character(at: CGPoint(x: point.x - offsetX, y: point.y))
    }

    /// 业务作用：对远端逻辑位置先取得安全原生片段，再返回实际希伯来字形边缘。
    /// 参数说明:
    /// - local: 完整逻辑行内的 UTF-16 位置。
    /// - downstream: 原生调用方采用的视觉亲和性。
    /// 返回：当前已确认的光标矩形，几何证据失效时为空矩形。
    func caret(at local: Int, downstream: Bool) -> NSRect {
        let unit = min(characterCount, max(0, local))
        var tail = unit
        if case .mixed(let line, _) = source,
            let boundary = line.clusterBoundary(at: unit, roundingUp: true)
        {
            // TextKit 在附标内部沿用后继字形的视觉插入点。把后继字形放进切片，才能保留真实的方向交界。
            tail = boundary
        }
        project(covering: unit...min(characterCount, tail + 1))
        guard unavailableReason == nil else {
            return .zero
        }
        return native.caret(at: unit - units.lowerBound, downstream: downstream).offsetBy(dx: offsetX, dy: 0)
    }

    /// 业务作用：仅将当前原生片段内的真实选区绘制在完整右到左行坐标中。
    /// 参数说明:
    /// - selection: 原文的 UTF-8 选择范围。
    /// 返回：与现有窗口相交的已确认选择矩形。
    func selectionRects(_ selection: ByteRange) -> [NSRect] {
        let first = max(selection.lower, renderedRange.lower)
        let last = min(selection.upper, renderedRange.upper)
        guard unavailableReason == nil, last > first else {
            return []
        }
        if case .mixed(let line, let tabGrid?) = source,
            let origin = snapshot.text.utf16Offset(byte: line.range.lower),
            let lower = snapshot.text.utf16Offset(byte: first),
            let upper = snapshot.text.utf16Offset(byte: last),
            let bounds = native.nativeLines.first?.bounds
        {
            // TextKit 会将混排末尾真实 Tab 的矩形延展到不属于选区的方向字串，选区按已复验的字形及实际栅格取界。
            return line.visualUnitRanges((lower - origin)..<(upper - origin)).compactMap { units in
                guard let start = tabGrid.geometry(at: units.lowerBound),
                    let end = tabGrid.geometry(at: units.upperBound),
                    end.distance > start.distance
                else {
                    return nil
                }
                return NSRect(
                    x: width - CGFloat(end.distance),
                    y: bounds.minY,
                    width: CGFloat(end.distance - start.distance),
                    height: bounds.height
                )
            }
        }
        return native.selectionRects(ByteRange(first, last)).map { $0.offsetBy(dx: offsetX, dy: 0) }
    }

    /// 业务作用：可见字符读取限制在当前原生窗口，保留真实的右到左定位和原字节。
    /// 参数说明:
    /// - viewport: 完整逻辑行内的可见矩形。
    /// 返回：当前屏幕所覆盖的真实原字节范围；无交集或缺少几何证据时为空。
    func visibleByteRanges(in viewport: NSRect) -> [ByteRange] {
        guard unavailableReason == nil, viewport.minX.isFinite, viewport.maxX.isFinite,
            viewport.maxX > 0, viewport.minX < width, viewport.maxY > 0, viewport.minY < height
        else {
            return []
        }
        if case .mixed(let line, _) = source {
            let confirmed = tabWindowUnits ?? units
            let first = max(confirmed.lowerBound, position(at: viewport.maxX))
            let last = min(confirmed.upperBound, position(at: viewport.minX) + 1)
            guard first < last else {
                return []
            }
            return line.visibleByteRanges(first..<last)
        }
        guard
            let first = source.clusterBoundary(
                at: max(units.lowerBound, position(at: viewport.maxX)),
                roundingUp: false
            ),
            let last = source.clusterBoundary(
                at: min(units.upperBound, position(at: viewport.minX) + 1),
                roundingUp: true
            ), first < last, let lower = source.byte(at: first), let upper = source.byte(at: last)
        else {
            return []
        }
        return [ByteRange(lower, upper)]
    }

    /// 业务作用：原生窗口沿固定右到左位置绘制真实字形，不重排行内原文。
    /// 参数说明:
    /// - origin: 当前逻辑行在编辑器中的屏幕原点。
    /// - context: 实际的原生绘制上下文。
    /// 返回：仅绘制已经验证可见的原生正文。
    func draw(at origin: NSPoint, in context: CGContext) {
        drawConfirmed(at: origin, in: context) { translated in
            native.draw(at: translated, in: context)
        }
    }

    /// 业务作用：选区前景复用与正文相同的实际字形、方向及平移量。
    /// 参数说明:
    /// - origin: 当前逻辑行在编辑视图中的原点。
    /// - color: 来源主题的实际选择前景色。
    /// - context: 已裁剪为原选区字形矩形的绘制上下文。
    /// 返回：只调整选区前景，不改变编码或字形映射。
    func drawForeground(at origin: NSPoint, color: NSColor, in context: CGContext) {
        drawConfirmed(at: origin, in: context) { translated in
            native.drawForeground(at: translated, color: color, in: context)
        }
    }

    /// 业务作用：使用原生排版的真实字形绘制，并排除仅用于恢复双向语境的额外原文。
    /// 参数说明:
    /// - origin: 当前逻辑行在实际绘制坐标中的起点。
    /// - context: 本次原生绘制上下文。
    /// - body: 接收平移后坐标的原生正文或选区绘制。
    /// 返回：只开放方向与制表均核对过的实际区域；证据缺失时不绘制。
    private func drawConfirmed(at origin: NSPoint, in context: CGContext, body: (NSPoint) -> Void) {
        let translated = NSPoint(x: origin.x + offsetX, y: origin.y)
        guard let tabWindowUnits else {
            body(translated)
            return
        }
        guard let start = source.geometry(at: tabWindowUnits.lowerBound, advances: metrics),
            let end = source.geometry(at: tabWindowUnits.upperBound, advances: metrics)
        else {
            return
        }
        // 上下文可以含未用于实际视口的方向片段，只对已经证明的整个字串范围开放绘制。
        let clip = context.boundingBoxOfClipPath
        context.saveGState()
        defer {
            context.restoreGState()
        }
        context.clip(
            to: NSRect(
                x: origin.x + width - end.distance,
                y: clip.minY,
                width: end.distance - start.distance,
                height: clip.height
            )
        )
        body(translated)
    }

    /// 业务作用：二分查找从逻辑右端到所给物理 x 不超过的完整原文字符数。
    /// 参数说明:
    /// - x: 已确认有限的完整逻辑行横坐标。
    /// 返回：同一原文索引内、按右到左计算的 UTF-16 位置。
    private func position(at x: CGFloat) -> Int {
        let distance = min(width, max(0, width - x))
        if case .tabbed(let line) = source {
            return line.character(atOrBefore: Double(distance)) ?? 0
        }
        var first = 0
        var last = characterCount
        while first < last {
            let middle = first + (last - first + 1) / 2
            if let prefix = source.geometry(at: middle, advances: metrics), prefix.distance <= distance {
                first = middle
            }
            else {
                last = middle - 1
            }
        }
        return first
    }

    /// 业务作用：仅排版覆盖本次命中或显示所需的连续原文，切片必须重现完整行的实际字形间距。
    /// 参数说明:
    /// - requested: 必须完整覆盖的逻辑 UTF-16 端点范围。
    /// 返回：更新安全的原生窗口。原文、几何或容量不符时保留旧数据并撤回坐标权限。
    private func project(covering requested: ClosedRange<Int>) {
        let checked = tabWindowUnits ?? units
        if requested.lowerBound >= checked.lowerBound, requested.upperBound <= checked.upperBound {
            unavailableReason = nil
            return
        }
        let maximum = EditorNativeLayoutPolicy.maximumWindowCharacters
        let needed = requested.upperBound - requested.lowerBound
        guard needed <= maximum else {
            unavailableReason = "超长希伯来文行的视口超过原生窗口容量。"
            return
        }
        let count = min(characterCount, min(maximum, max(4096, needed + 1024)))
        let nominalStart = min(characterCount - count, max(0, requested.lowerBound - (count - needed) / 2))
        let nativeUnits: Range<Int>
        let verified: Range<Int>?
        if case .mixed(_, let grid) = source, grid != nil {
            let first = min(requested.lowerBound, characterCount - 1)
            let required = first..<max(first + 1, requested.upperBound)
            // 优先保留相邻编辑所需的正常窗口，超量时只查本次实际请求需要的真实双向上下文。
            guard
                let window = source.mixedTabWindow(
                    around: nominalStart..<(nominalStart + count),
                    capacity: maximum
                )
                    ?? source.mixedTabWindow(around: required, capacity: maximum)
            else {
                unavailableReason = "超长制表混排行缺少有界的实际方向上下文。"
                return
            }
            nativeUnits = window.native
            verified = window.checked
        }
        else {
            guard let start = source.clusterBoundary(at: nominalStart, roundingUp: false),
                let proposedEnd = source.clusterBoundary(at: nominalStart + count, roundingUp: true),
                let end = proposedEnd - start <= maximum
                    ? proposedEnd
                    : source.clusterBoundary(at: start + maximum, roundingUp: false)
            else {
                unavailableReason = "超长希伯来文行缺少有效的原字节边界。"
                return
            }
            nativeUnits = start..<end
            verified = nil
        }
        let start = nativeUnits.lowerBound
        let end = nativeUnits.upperBound
        guard
            end >= requested.upperBound,
            let lower = source.byte(at: start), let upper = source.byte(at: end),
            let first = source.geometry(at: start, advances: metrics),
            let last = source.geometry(at: end, advances: metrics)
        else {
            unavailableReason = "超长希伯来文行缺少有效的原字节边界。"
            return
        }
        let next = LineLayout(
            snapshot: snapshot,
            range: ByteRange(lower, upper),
            font: font,
            fontZoomAdjustment: fontZoomAdjustment,
            width: last.distance - first.distance + 32,
            tokens: [],
            rtl: true,
            appearance: appearance,
            tabWidth: tabWidth,
            rtlFirstTabStop: source.firstTabStop(after: first.phase),
            theme: theme,
            language: language
        )
        // 实际片段必须仍是单行且含完整终点，失败不能用原来的局部片段解释新位置。
        guard
            let right = Self.nativeRightEdge(
                next,
                source: source,
                advances: metrics,
                start: start,
                end: end,
                first: first.distance,
                distance: last.distance - first.distance,
                checked: verified
            ),
            abs(next.height - native.height) < 0.04,
            Self.sensitivePositionsMatch(
                next,
                source: source,
                advances: metrics,
                start: start,
                distance: first.distance
            )
        else {
            unavailableReason = "超长希伯来文行无法确认当前窗口的原生坐标。"
            return
        }
        units = nativeUnits
        tabWindowUnits = verified
        offsetX = width - first.distance - right
        native = next
        unavailableReason = nil
    }

    /// 业务作用：分别通过原生单向端点或混排的真实词串边缘确认局部片段的物理右端。
    /// 参数说明:
    /// - layout: 当前完整且有界的原生片段。
    /// - source: 整行固定方向与原字节索引。
    /// - advances: 由当前字体取得的两种稳定步距。
    /// - start: 片段的整行相对 UTF-16 起点。
    /// - end: 片段的整行相对 UTF-16 末端。
    /// - first: 整行右边缘到该片段物理右边缘的距离。
    /// - distance: 此片段的完整像素宽度。
    /// - checked: 允许参与坐标核对并向编辑器公开的整行相对范围，空值表示核对整个片段。
    /// 返回：通过所有端点验证时取得局部物理右边缘，否则为空。
    private static func nativeRightEdge(
        _ layout: LineLayout,
        source: Source,
        advances: HebrewAdvances,
        start: Int,
        end: Int,
        first: CGFloat,
        distance: CGFloat,
        checked: Range<Int>?
    ) -> CGFloat? {
        let count = end - start
        guard count > 0, layout.isSingleVisualLine, layout.characterCount == count else {
            return nil
        }
        let left = layout.caret(at: count).minX
        guard case .mixed(let line, let tabGrid) = source else {
            let right = layout.caret(at: 0).minX
            return abs(right - left - distance) < 0.04 ? right : nil
        }
        let right = left + distance
        // 边侧强方向字形只为已确认的窗口恢复顺序，它们自己的插入点可能受下一段上下文影响。
        let lower = (checked?.lowerBound ?? start) - start
        let upper = (checked?.upperBound ?? end) - start
        let checkedCount = upper - lower
        guard checkedCount > 0, lower >= 0, upper <= count else {
            return nil
        }
        var probes = [lower, min(lower + 1, upper - 1), lower + checkedCount / 4,
            lower + checkedCount / 2, upper - checkedCount / 4 - 1, upper - 1]
        let rendered = layout.content.rendered.string.utf16
        let firstUnit = rendered.index(rendered.startIndex, offsetBy: lower)
        let endUnit = rendered.index(firstUnit, offsetBy: checkedCount)
        let measured = rendered[firstUnit..<endUnit]
        if tabGrid != nil {
            if let tab = measured.firstIndex(of: 9) {
                let offset = rendered.distance(from: rendered.startIndex, to: tab)
                probes += [offset, min(offset + 1, upper - 1)]
            }
        }
        if !line.markedPairs.isEmpty {
            if let mark = measured.firstIndex(where: { (0x05B0...0x05C7).contains($0) }) {
                let offset = rendered.distance(from: rendered.startIndex, to: mark)
                probes += [offset, min(offset + 1, upper - 1)]
            }
        }
        for local in probes {
            guard let unit = line.clusterBoundary(at: start + local, roundingUp: true) else {
                return nil
            }
            let expected: CGFloat
            if unit == end {
                expected = left
            }
            else if let run = line.leftToRightRun(containing: unit),
                let bound = source.geometry(at: run.upperBound, advances: advances)
            {
                expected = right - (bound.distance - first) + CGFloat(unit - run.lowerBound) * advances.space
            }
            else if let bound = source.geometry(at: unit, advances: advances) {
                expected = right - (bound.distance - first)
            }
            else {
                return nil
            }
            guard abs(layout.caret(at: local).minX - expected) < 0.04 else {
                return nil
            }
        }
        return right
    }

    /// 业务作用：局部原生段落必须重现首个实际 Tab 或附标组合的关键边缘，防止整体宽度偶然一致。
    /// 参数说明:
    /// - layout: 当前已经完成 TextKit 排版的有界片段。
    /// - source: 完整逻辑行的原生几何证据。
    /// - advances: 当前真实字体的字形距离。
    /// - start: 片段在完整逻辑行内的 UTF-16 起点。
    /// - distance: 完整行右端到片段右端的距离。
    /// 返回：首个特殊字形的原生端点一致，或当前片段无此类字形时为真。
    private static func sensitivePositionsMatch(
        _ layout: LineLayout,
        source: Source,
        advances: HebrewAdvances,
        start: Int,
        distance: CGFloat
    ) -> Bool {
        let units = layout.content.rendered.string.utf16
        let offsets: ClosedRange<Int>
        if case .tabbed = source {
            guard let tab = units.firstIndex(of: 9) else {
                return true
            }
            let index = units.distance(from: units.startIndex, to: tab)
            offsets = index...index + 1
        }
        else if !source.markedPairs.isEmpty {
            if case .mixed = source {
                // 混排的附标位置已在物理边缘确认时按后继字形方向核对。
                return true
            }
            guard let mark = units.firstIndex(where: { $0 != 32 && !(0x05D0...0x05EA).contains($0) }) else {
                return true
            }
            let index = units.distance(from: units.startIndex, to: mark)
            guard index > 0 else {
                return false
            }
            offsets = index - 1...index + 1
        }
        else {
            return true
        }
        let right = layout.caret(at: 0).minX
        return offsets.allSatisfy { unit in
            guard let expected = source.geometry(at: start + unit, advances: advances) else {
                return false
            }
            return abs(right - layout.caret(at: unit).minX - (expected.distance - distance)) < 0.04
        }
    }
}

@MainActor
struct HebrewAdvances {
    let letter: CGFloat
    let space: CGFloat
    private let height: CGFloat

    /// 业务作用：用同一原生字体确认全部基本希伯来字母相邻语境及空格的插入点，避免把字体级联差异放大到远处。
    /// 参数说明:
    /// - font: 已按当前主题和缩放解析的实际编辑字体。
    /// - appearance: 当前编辑视图的真实外观。
    /// 返回：所有字形语境都符合两种稳定步距时提供度量，否则为空。
    init?(font: NSFont, appearance: NSAppearance) {
        let letters = (0x05D0...0x05EA).compactMap { UnicodeScalar($0).map(String.init) } + [" "]
        let pairs = letters.flatMap { first in letters.map { second in first + second } }
        let sample = "א א " + pairs.joined() + "  " + pairs.reversed().joined() + " "
        let text = PieceTree(sample)
        let layout = LineLayout(
            snapshot: DocumentSnapshot(id: UUID(), revision: 0, text: text),
            range: ByteRange(0, text.byteCount),
            font: font,
            width: 1_000_000,
            tokens: [],
            rtl: true,
            appearance: appearance
        )
        guard layout.isSingleVisualLine, layout.characterCount == text.utf16Count else {
            return nil
        }
        let right = layout.caret(at: 0).minX
        let next = layout.caret(at: 1).minX
        let letter = right - next
        let space = next - layout.caret(at: 2).minX
        guard letter.isFinite, space.isFinite, letter > 0, space > 0 else {
            return nil
        }
        var x = right
        for (index, unit) in sample.utf16.enumerated() {
            x -= unit == 32 ? space : letter
            guard abs(layout.caret(at: index + 1).minX - x) < 0.025 else {
                return nil
            }
        }
        self.letter = letter
        self.space = space
        height = layout.height
    }

    /// 业务作用：确认嵌入的拉丁字母、数字和空格在实际混排样式下共用固定步距。
    /// 参数说明:
    /// - usesDigits: 当前固定原文是否包含 ASCII 数字。
    /// - font: 应用主题和当前缩放后的实际编辑字体。
    /// - appearance: 当前视图的明确外观。
    /// 返回：各类相邻字形、空格和常见连字语境的插入点与行高稳定时为真。
    func provesLeftToRightText(usesDigits: Bool, font: NSFont, appearance: NSAppearance) -> Bool {
        let digits = usesDigits ? "0123456789" : ""
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" + digits + " ")
        let pairs = letters.flatMap { first in
            letters.map { second in String(first) + String(second) }
        }
        let latin = "A" + pairs.joined() + " office affine fluffs efficient ff ffi ffl ct st TT AV A"
        let independent = usesDigits ? digits + String(digits.reversed()) + digits : ""
        let text = PieceTree("א" + latin + "ת" + independent + "א")
        let native = LineLayout(
            snapshot: DocumentSnapshot(id: UUID(), revision: 0, text: text),
            range: ByteRange(0, text.byteCount),
            font: font,
            width: 1_000_000,
            tokens: [],
            rtl: true,
            appearance: appearance
        )
        guard native.isSingleVisualLine, native.characterCount == text.utf16Count,
            abs(native.height - height) < 0.04
        else {
            return false
        }
        for (start, count) in [(1, latin.utf16.count), (2 + latin.utf16.count, independent.utf16.count)] {
            let first = native.caret(at: start).minX
            for unit in 0..<count {
                guard abs(native.caret(at: start + unit).minX - first - CGFloat(unit) * space) < 0.04 else {
                    return false
                }
            }
        }
        return true
    }

    /// 业务作用：复验实际字体的附标组合，字形簇内部与末端必须使用同一像素坐标和相同字形步距。
    /// 参数说明:
    /// - pairs: 正文已确认出现的全部基字母与单附标组合。
    /// - doubles: 正文已确认出现的全部基字母与两个附标的组合。
    /// - font: 已经应用实际主题与缩放的原生字体。
    /// - appearance: 当前编辑视图的真实外观。
    /// 返回：全部组合在相邻字母及空格语境中保留原生插入点时为真。
    func proves(_ pairs: [UInt32], doubles: [UInt64] = [], font: NSFont, appearance: NSAppearance) -> Bool {
        let groups = pairs.map { UInt64($0) << 16 } + doubles
        var sample = ""
        for (index, group) in groups.enumerated() {
            guard let base = UnicodeScalar(UInt32(group >> 32)),
                let first = UnicodeScalar(UInt32((group >> 16) & 0xFFFF))
            else {
                return false
            }
            var cluster = String(base) + String(first)
            if group & 0xFFFF != 0 {
                guard let second = UnicodeScalar(UInt32(group & 0xFFFF)) else {
                    return false
                }
                cluster.unicodeScalars.append(second)
            }
            sample += "ב" + cluster + "ג ב " + cluster + " ג "
            if (index + 1).isMultiple(of: 256) {
                guard agrees(sample, font: font, appearance: appearance, checksHeight: !doubles.isEmpty)
                else {
                    return false
                }
                sample.removeAll(keepingCapacity: true)
            }
        }
        return sample.isEmpty
            || agrees(sample, font: font, appearance: appearance, checksHeight: !doubles.isEmpty)
    }

    /// 业务作用：在有界 TextKit 段落中逐端点确认已知字形，附标不会移动窗口或改变逻辑编辑列。
    /// 参数说明:
    /// - sample: 含相邻基字母及空格的原生组合样本。
    /// - font: 当前实际编辑字体。
    /// - appearance: 当前实际外观。
    /// - checksHeight: 需要确认双附标同样保持原始行高时为真。
    /// 返回：完整原生像素及行高一致时为真。
    private func agrees(_ sample: String, font: NSFont, appearance: NSAppearance, checksHeight: Bool) -> Bool
    {
        let text = PieceTree(sample)
        let layout = LineLayout(
            snapshot: DocumentSnapshot(id: UUID(), revision: 0, text: text),
            range: ByteRange(0, text.byteCount),
            font: font,
            width: 1_000_000,
            tokens: [],
            rtl: true,
            appearance: appearance
        )
        guard layout.isSingleVisualLine, layout.characterCount == text.utf16Count,
            !checksHeight || abs(layout.height - height) < 0.04
        else {
            return false
        }
        var x = layout.caret(at: 0).minX
        for (index, unit) in sample.utf16.enumerated() {
            if unit == 32 {
                x -= space
            }
            else if (0x05D0...0x05EA).contains(unit) {
                x -= letter
            }
            guard abs(layout.caret(at: index + 1).minX - x) < 0.025 else {
                return false
            }
        }
        return true
    }

    /// 业务作用：按实际两种字形步距计算距逻辑右端的像素位置，不扫描或调换原文。
    /// 参数说明:
    /// - source: 当前完整右到左原文证据。
    /// - unit: 要测量的逻辑 UTF-16 端点。
    /// 返回：实际累计像素距离，缺少原边界时为空。
    func distance(in source: PlainHebrewLine, through unit: Int) -> CGFloat? {
        source.counts(before: unit).map { CGFloat($0.letters) * letter + CGFloat($0.spaces) * space }
    }
}
