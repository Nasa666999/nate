import AppKit
import NateCore
import NateSyntax

@MainActor
final class LineLayout {
    private(set) var manager: NSTextLayoutManager
    private(set) var content: EditorContentManager
    let range: ByteRange
    let originUTF16: Int
    var fragments: [NSTextLayoutFragment] = []
    var height: CGFloat = 20
    var width: CGFloat = 0
    let wideLine: (any LongLineProjection)?
    private let horizontallyOrderedASCII: Bool
    private(set) var unavailableReason: String?
    private(set) var nativeLines: [NativeLineGeometry] = []
    private(set) var orderedPositions = true
    private(set) var orderedHeights = true
    private(set) var horizontalShift: CGFloat = 0
    private let virtualFont: NSFont
    private let appearance: NSAppearance
    private var foregroundVariant: LineForegroundVariant?
    private var hasTrailingArabicTabs = false
    private lazy var trailingArabicSelectionBands: [NativeArabicDirectionBand]? = {
        guard hasTrailingArabicTabs, isSingleVisualLine, let row = nativeLines.first else {
            return nil
        }
        return NativeArabicDirectionBand.measure(in: self, row: row)
    }()
    var syntaxBackgrounds: [(range: ByteRange, color: NSColor, fillsLineEnd: Bool)] = []

    var renderedRange: ByteRange {
        wideLine?.renderedRange ?? content.projection
    }
    var characterCount: Int {
        wideLine?.characterCount ?? content.rendered.length
    }

    /// 业务作用：长行窗口在接收原生像素证据前确认底层排版确实只有一个视觉行。
    /// 参数说明: 无。
    /// 返回：已成功排出一个视觉行时为真。
    var isSingleVisualLine: Bool {
        nativeLines.count == 1 && unavailableReason == nil
    }

    /// 业务作用：只为当前可见段落建立原生字形、双向排版和命中映射。
    /// 参数说明:
    /// - snapshot: 正文快照。
    /// - range: 完整逻辑行范围。
    /// - font: 当前视图字体。
    /// - fontZoomAdjustment: 来源视图的实际点数差值，资源字号与继承字号分别采用同一缩放意图。
    /// - virtualSpaceFont: 空的文件末行没有词法字节时使用的来源默认样式字体。
    /// - width: 排版宽度。
    /// - tokens: 当前快照语法呈现。
    /// - rtl: 段落基础方向。
    /// - appearance: 所属视图的实际外观，布局可能发生在绘制回调之外。
    /// - viewport: 真实可见正文矩形，省略时保留完整原生段落流程。
    /// - softWrapping: 当前视图使用真实软换行时为真。
    /// - unwrappedRightEdge: 关闭软换行时右到左段落使用的可见正文右边缘，独立原生测量可省略。
    /// - nativeASCII: 已确认完整字形边界的有界内部段落，关闭上下文连字与字距调整。
    /// - nativeHanFont: 已验证全角正文窗口采用的对应级联字体。
    /// - tabWidth: 当前语言的合法 Tab 停靠间距。
    /// - nativeTabPhase: 原文片段起点相对最近真实制表位的已验证偏量。
    /// - rtlFirstTabStop: 右到左片段从局部右端到完整行下一个真实停靠位的距离。
    /// - showSequences: 是否显示 ANSI 控制范围的原始占位与参数文字。
    /// - theme: 当前来源视图的完整固定主题。
    /// - language: 来源语言身份，用于隔离逐语言样式。
    /// - wideTabs: 同一逻辑行当前请求的制表或汉字证据与准备状态。
    /// 返回：只读 TextKit 2 布局缓存，控制字符只在呈现副本中使用等长占位，原文与坐标保持一致。
    init(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        font: NSFont,
        fontZoomAdjustment: CGFloat = 0,
        virtualSpaceFont: NSFont? = nil,
        width: CGFloat,
        tokens: [SyntaxToken],
        rtl: Bool,
        appearance: NSAppearance,
        viewport: NSRect? = nil,
        softWrapping: Bool = false,
        unwrappedRightEdge: CGFloat? = nil,
        nativeASCII: Bool = false,
        nativeHanFont: NativeHanLineFont? = nil,
        tabWidth: Int = 4,
        nativeTabPhase: CGFloat = 0,
        rtlFirstTabStop: CGFloat? = nil,
        showSequences: Bool = false,
        theme: EditorThemeDefinition? = nil,
        language: String? = nil,
        wideTabs: EditorWideTabLayout.Entry? = nil
    ) {
        self.range = range
        self.appearance = appearance
        let baseFont = EditorThemePresentation.baseFont(
            font,
            theme: theme,
            language: language,
            adjustment: fontZoomAdjustment
        )
        let ending = range.isEmpty ? range.lower : range.upper - 1
        if let token = tokens.first(where: {
            $0.range.lower <= ending && $0.range.upper > ending
        }) {
            virtualFont =
                SyntaxPresentation.attributes(
                    token: token,
                    font: font,
                    appearance: appearance,
                    fontZoomAdjustment: fontZoomAdjustment,
                    theme: theme,
                    language: language
                )[.font] as? NSFont ?? baseFont
        }
        else {
            virtualFont = virtualSpaceFont ?? baseFont
        }
        horizontallyOrderedASCII = !rtl && snapshot.text.isPrintableASCII(in: range)
        let origin = snapshot.text.utf16Offset(byte: range.lower) ?? 0
        originUTF16 = origin
        let mustWrap = softWrapping && wideTabs?.singleVisualLine != true
        let measuredSource =
            mustWrap
            ? wideTabs?.nativeWrap.map(NativeMeasuredLineWindow.Source.wrapped)
            : wideTabs?.arabic.map(NativeMeasuredLineWindow.Source.unwrapped)
        let hebrewSource =
            wideTabs?.mixedHebrew.map { HebrewLineWindow.Source.mixed($0, tabGrid: wideTabs?.hebrewTabs) }
            ?? wideTabs?.hebrewTabs.map(HebrewLineWindow.Source.tabbed)
            ?? wideTabs?.hebrew.map(HebrewLineWindow.Source.plain)
        if !nativeASCII, tokens.isEmpty, viewport != nil, let measuredSource,
            measuredSource.rightToLeft == rtl
        {
            // 已确认的原文接缝和原生断点才用于长行投影，TextKit 保留默认连写与字距。
            wideLine = NativeMeasuredLineWindow(
                snapshot: snapshot,
                range: range,
                source: measuredSource,
                font: font,
                appearance: appearance,
                theme: theme,
                language: language,
                fontZoomAdjustment: fontZoomAdjustment,
                rightEdge: unwrappedRightEdge ?? 0,
                containerWidth: width,
                tabWidth: tabWidth
            )
        }
        else if !nativeASCII, rtl, !mustWrap, tokens.isEmpty, viewport != nil, let hebrewSource {
            wideLine = HebrewLineWindow(
                snapshot: snapshot,
                range: range,
                source: hebrewSource,
                font: font,
                appearance: appearance,
                theme: theme,
                language: language,
                fontZoomAdjustment: fontZoomAdjustment,
                tabWidth: tabWidth
            )
        }
        else if !nativeASCII, tokens.isEmpty, viewport != nil, mustWrap,
            !rtl || wideTabs?.wordWrap?.hebrewMetrics != nil
        {
            wideLine = WrappedASCIIWindow(
                snapshot: snapshot,
                range: range,
                font: font,
                appearance: appearance,
                containerWidth: width,
                theme: theme,
                language: language,
                fontZoomAdjustment: fontZoomAdjustment,
                tabWidth: tabWidth,
                wordIndex: wideTabs?.wordWrap,
                ideographs: wideTabs?.han
            )
        }
        else if !nativeASCII, !rtl, tokens.isEmpty, viewport != nil {
            wideLine = LongLineWindow(
                snapshot: snapshot,
                range: range,
                font: font,
                appearance: appearance,
                theme: theme,
                language: language,
                fontZoomAdjustment: fontZoomAdjustment,
                tabWidth: tabWidth,
                tabs: wideTabs?.columns,
                hanLine: wideTabs?.han,
                hanTabLine: wideTabs?.hanTabs,
                narrowLine: wideTabs?.narrow,
                combiningLine: wideTabs?.combining
            )
        }
        else {
            wideLine = nil
        }
        if let wideLine, let viewport {
            wideLine.updateViewport(viewport)
            content = wideLine.content
            manager = wideLine.manager
            height = wideLine.height
            self.width = wideLine.width
            unavailableReason = wideLine.unavailableReason
            return
        }
        // 原生引擎会排完整个段落，缺少安全窗口证据时必须在复制原文之前关闭超预算排版。
        guard range.count <= EditorNativeLayoutPolicy.maximumParagraphBytes else {
            unavailableReason =
                wideTabs?.status
                ?? "此逻辑行超过 1 MiB 原生段落预算，当前字形呈现已暂停；完整正文、历史和保存内容保持原状。"
            content = EditorContentManager(
                snapshot: snapshot,
                projection: ByteRange(range.lower, range.lower),
                rendered: NSAttributedString(string: "")
            )
            manager = NSTextLayoutManager()
            content.addTextLayoutManager(manager)
            return
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
        paragraph.defaultTabInterval =
            max(1, NSAttributedString(string: " ", attributes: [.font: baseFont]).size().width)
            * CGFloat(tabWidth)
        paragraph.tabStops = []
        if rtl, let rtlFirstTabStop, rtlFirstTabStop.isFinite,
            rtlFirstTabStop > 0, rtlFirstTabStop <= paragraph.defaultTabInterval
        {
            // 右到左首行缩进会移动整个栅格。显式右对齐停靠保留原段落相位，后续间距仍用当前语言值。
            paragraph.tabStops = [NSTextTab(textAlignment: .right, location: rtlFirstTabStop, options: [:])]
        }
        if nativeASCII, nativeTabPhase.isFinite, nativeTabPhase >= 0,
            nativeTabPhase < paragraph.defaultTabInterval
        {
            // 首行缩进只恢复局部的实际制表网格，不向内核正文插入用于对齐的伪字符。
            paragraph.firstLineHeadIndent = nativeTabPhase
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: EditorThemePresentation.color(
                .foreground,
                fallback: .textColor,
                theme: theme,
                appearance: appearance,
                language: language
            ),
            .paragraphStyle: paragraph,
        ]
        if let theme {
            let defaults = SyntaxThemeSelection.defaults(theme: theme, language: language)
            attributes[.underlineStyle] =
                (defaults.fontStyle ?? 0) & 4 != 0 ? NSUnderlineStyle.single.rawValue : 0
        }
        if nativeASCII {
            attributes[.ligature] = 0
            attributes[.kern] = 0
        }
        let hidden: [NSRange] =
            showSequences
            ? []
            : tokens.compactMap {
                token in
                guard ["ansi:171", "ansi:172", "error:23", "error:24"].contains(token.lexicalStyle),
                    token.range.lower < range.upper, token.range.upper > range.lower,
                    let native = snapshot.text.nsRange(
                        ByteRange(max(range.lower, token.range.lower), min(range.upper, token.range.upper))
                    )
                else {
                    return nil
                }
                return NSRange(location: native.location - origin, length: native.length)
            }
        let value = NSMutableAttributedString(
            string: LineControlPresentation.hidingSequences(
                LineControlPresentation.render(snapshot.text.text(in: range)),
                ranges: hidden
            ),
            attributes: attributes
        )
        nativeHanFont?.apply(to: value)
        for token in tokens where token.range.lower < range.upper && token.range.upper > range.lower {
            let clipped = ByteRange(max(range.lower, token.range.lower), min(range.upper, token.range.upper))
            if let ns = snapshot.text.nsRange(clipped) {
                var attributes = SyntaxPresentation.attributes(
                    token: token,
                    font: font,
                    appearance: appearance,
                    fontZoomAdjustment: fontZoomAdjustment,
                    theme: theme,
                    language: language
                )
                if let color = attributes.removeValue(forKey: .backgroundColor) as? NSColor {
                    syntaxBackgrounds.append(
                        (
                            range: clipped,
                            color: color,
                            fillsLineEnd: token.lexicalStyle == "props:2" || token.lexicalStyle == "baanc:9"
                        )
                    )
                }
                // 背景使用同一原生字形矩形先行绘制，不能让段落背景覆盖相邻行或稍后绘制的选择。
                value.addAttributes(
                    attributes,
                    range: NSRange(
                        location: ns.location - originUTF16,
                        length: ns.length
                    )
                )
            }
        }
        hasTrailingArabicTabs =
            rtl && !softWrapping && value.string.utf8.reversed().first { $0 != 32 } == 9
            && value.string.utf16.contains(where: ArabicLineIndex.isStrongArabicLetter)
        content = EditorContentManager(snapshot: snapshot, projection: range, rendered: value)
        manager = NSTextLayoutManager()
        content.addTextLayoutManager(manager)
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.textContainer = container
        // 光标导航也会提前建立布局，不能依赖 drawRect 才自动设置的线程绘制外观。
        appearance.performAsCurrentDrawingAppearance {
            manager.ensureLayout(for: content.documentRange)
            manager.enumerateTextLayoutFragments(
                from: content.documentRange.location,
                options: [.ensuresLayout]
            ) {
                fragment in
                self.fragments.append(fragment)
                self.height = max(self.height, fragment.layoutFragmentFrame.maxY)
                self.width = max(self.width, fragment.layoutFragmentFrame.maxX)
                return false
            }
        }
        if rtl, !softWrapping, let unwrappedRightEdge, unwrappedRightEdge.isFinite, unwrappedRightEdge > 0 {
            if value.length == 0, fragments.isEmpty {
                horizontalShift = unwrappedRightEdge
                self.width = unwrappedRightEdge
            }
            else if fragments.count == 1, let fragment = fragments.first,
                fragment.textLineFragments.count == 1, let visual = fragment.textLineFragments.first
            {
                let bounds = visual.typographicBounds
                let right = fragment.layoutFragmentFrame.minX + bounds.maxX
                if right.isFinite, bounds.width.isFinite, bounds.width >= 0 {
                    // 原生容器只负责容纳无换行正文。真实视图右缘与整段字形宽度共同决定平移量，鼠标与绘制共用该坐标。
                    let edge = max(unwrappedRightEdge, bounds.width)
                    horizontalShift = edge - right
                    self.width = max(edge, self.width + horizontalShift)
                }
            }
        }
        for fragment in fragments {
            indexLines(in: fragment)
        }
    }

    /// 业务作用：行末虚拟空间采用最后正文字形的字体，空行采用其结束符或文件末默认样式。
    /// 参数说明: 无。
    /// 返回：当前行至少一个像素的原生空格宽度，不从基础编辑器字体猜测资源字号。
    var virtualColumnWidth: Double {
        max(1, Double((" " as NSString).size(withAttributes: [.font: virtualFont]).width))
    }

    /// 业务作用：部分 Tab 的空格列数采用该 Tab 的实际字体，不能以另一行或基础字号展开其像素范围。
    /// 参数说明:
    /// - local: 当前完整逻辑行内的 UTF-16 位置。
    /// 返回：该位置原生字体的空格宽度；安全 ASCII 窗口及行尾采用已固定的行末字体。
    func columnWidth(at local: Int) -> Double {
        let actual: NSFont
        if wideLine == nil, local >= 0, local < content.rendered.length,
            let font = content.rendered.attribute(.font, at: local, effectiveRange: nil) as? NSFont
        {
            actual = font
        }
        else {
            actual = virtualFont
        }
        return max(1, Double((" " as NSString).size(withAttributes: [.font: actual]).width))
    }

    /// 业务作用：通过原生字形映射像素到 UTF-16，避免按字符宽度猜测中文和 Emoji。
    /// 参数说明:
    /// - point: 段落内像素位置。
    /// 返回：段落内合法 UTF-16 位置；系统未命中时按最近真实端点处理，不把系统哨兵用于正文偏移。
    func character(at point: NSPoint) -> Int {
        if let wideLine {
            let result = wideLine.character(at: point)
            synchronizeWideProjection()
            return result
        }
        return visualLine(at: point.y)?.character(at: point) ?? content.rendered.length
    }

    /// 业务作用：通过 TextKit 选区片段查询光标与候选框位置。
    /// 参数说明:
    /// - local: 段落内 UTF-16 位置。
    /// - downstream: 字符标记取软换行后的实际所属行，光标默认保留上游亲和性。
    /// 返回：段落内光标矩形。
    func caret(at local: Int, downstream: Bool = false) -> NSRect {
        if let wideLine {
            let result = wideLine.caret(at: local, downstream: downstream)
            synchronizeWideProjection()
            return result
        }
        let result =
            nativeVisualRow(containing: local, downstream: downstream).map {
                nativeLines[$0].caret(at: local)
            }
            ?? NSRect(x: horizontalShift, y: 0, width: 1.5, height: height)
        // 尾随空格的真实插入点可能超过原生容器，保留已证明的边缘以免重绘收回可见光标。
        width = max(width, result.maxX)
        return result
    }

    /// 业务作用：原生视觉行一次建立索引，只有实际范围与高度均有序时才允许二分查询。
    /// 参数说明:
    /// - fragment: 已完成排版的当前逻辑段落片段。
    /// 返回：保留原生顺序及坐标；异常范围整体暂停呈现，不发布部分索引。
    private func indexLines(in fragment: NSTextLayoutFragment) {
        let frame = fragment.layoutFragmentFrame
        let origin = NSPoint(x: frame.minX + horizontalShift, y: frame.minY)
        for line in fragment.textLineFragments {
            guard
                let item = NativeLineGeometry(
                    line: line,
                    origin: origin,
                    sourceLength: content.rendered.length
                )
            else {
                unavailableReason = "原生视觉行缺少完整范围或像素证据，当前呈现已暂停；原正文保持不变。"
                nativeLines.removeAll()
                return
            }
            if let prior = nativeLines.last {
                orderedPositions = orderedPositions && prior.lower <= item.lower && prior.upper <= item.upper
                orderedHeights = orderedHeights && prior.bounds.maxY <= item.bounds.maxY
            }
            nativeLines.append(item)
        }
    }

    /// 业务作用：按原生视觉行的真实下边缘定位命中行，不逐次扫描长段落的全部软换行。
    /// 参数说明:
    /// - y: 相对当前逻辑段落的纵坐标。
    /// 返回：首个实际覆盖该高度的原生行，段落尾部之外为空。
    private func visualLine(at y: CGFloat) -> NativeLineGeometry? {
        guard orderedHeights else {
            return nativeLines.first {
                y < $0.bounds.maxY
            }
        }
        var lower = 0, upper = nativeLines.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if y < nativeLines[middle].bounds.maxY {
                upper = middle
            }
            else {
                lower = middle + 1
            }
        }
        return nativeLines.indices.contains(lower) ? nativeLines[lower] : nil
    }

    /// 业务作用：空白标记只读取当前视口覆盖的真实视觉行，不因一个逻辑行很长就展开全部正文。
    /// 参数说明:
    /// - viewport: 相对逻辑段落起点的实际视口。
    /// - clipsOrderedText: 已确认窗口字形保持同一方向时为真，组合调用方须继续确认簇边界。
    /// 返回：完整 UTF-8 可见范围列表，不改变逻辑行或原选择。
    func visibleByteRanges(in viewport: NSRect, clipsOrderedText: Bool = false) -> [ByteRange] {
        guard unavailableReason == nil else {
            return []
        }
        if let wideLine {
            return wideLine.visibleByteRanges(in: viewport)
        }
        var ranges: [ByteRange] = []
        for row in nativeLines where row.bounds.maxY > viewport.minY && row.bounds.minY < viewport.maxY {
            let visible =
                horizontallyOrderedASCII || clipsOrderedText
                ? row.visibleOrderedCharacters(in: viewport)
                : NSRange(location: row.lower, length: row.upper - row.lower)
            if let range = content.snapshot.text.byteRange(
                NSRange(location: originUTF16 + visible.location, length: visible.length)
            ), !range.isEmpty {
                ranges.append(range)
            }
        }
        return ranges
    }

    /// 业务作用：让软换行与双向文字选区按原生字形片段绘制。
    /// 参数说明:
    /// - range: 本段落内的真实字节选区。
    /// 返回：可能包含多个方向和视觉行的呈现矩形。
    func selectionRects(_ range: ByteRange) -> [NSRect] {
        guard unavailableReason == nil else {
            return []
        }
        if let wideLine {
            return wideLine.selectionRects(range)
        }
        guard !range.isEmpty, range.lower >= self.range.lower, range.upper <= self.range.upper,
            let a = content.snapshot.text.utf16Offset(byte: range.lower),
            let b = content.snapshot.text.utf16Offset(byte: range.upper)
        else {
            return []
        }
        // 未换行的尾随 Tab 可以让原生选区偏离已绘制的字形。只在同一原生行的字形位置已核对时替换选区。
        if let bands = trailingArabicSelectionBands, let row = nativeLines.first {
            return NativeArabicDirectionBand.selectionRects(
                (a - originUTF16)..<(b - originUTF16),
                bands: bands,
                row: row
            )
        }
        guard
            let selected = NSTextRange(
                location: EditorTextLocation(
                    documentID: content.snapshot.id,
                    revision: content.snapshot.revision,
                    offset: a
                ),
                end: EditorTextLocation(
                    documentID: content.snapshot.id,
                    revision: content.snapshot.revision,
                    offset: b
                )
            )
        else {
            return []
        }
        var result: [NSRect] = []
        manager.enumerateTextSegments(in: selected, type: .selection, options: [.rangeNotRequired]) {
            _,
            rect,
            _,
            _ in
            result.append(rect.offsetBy(dx: horizontalShift, dy: 0))
            return true
        }
        return result
    }

    /// 业务作用：滚动保留完整行坐标，只替换已有原生字形证据的视口片段。
    /// 参数说明:
    /// - viewport: 当前实际可见正文区域。
    /// 返回：普通段落保持原布局，已验证的长行同步有界投影。
    func updateViewport(_ viewport: NSRect) {
        wideLine?.updateViewport(viewport)
        synchronizeWideProjection()
    }

    /// 业务作用：文本服务投影与当前实际原生片段保持一致，不借旧窗口表示新视口。
    /// 参数说明: 无。
    /// 返回：窗口改变时重建只读内容适配，完整正文、行范围和字节位置不变。
    func synchronizeWideProjection() {
        guard let wideLine else {
            return
        }
        unavailableReason = wideLine.unavailableReason
        let projected = wideLine.content
        // 混排可以为可用坐标读取额外原文，文本服务需要与实际原生管理器同步同一段落。
        if content !== projected {
            content = projected
            manager = wideLine.manager
        }
    }

    /// 业务作用：所有字形仍由 TextKit 2 绘制，安全长行只平移当前原生单行片段。
    /// 参数说明:
    /// - origin: 完整逻辑行在编辑视图中的起点。
    /// - context: 当前实际绘制上下文。
    /// 返回：完整原生段落或有界原生窗口完成呈现，不修改内核文本。
    func draw(at origin: NSPoint, in context: CGContext) {
        if let unavailableReason {
            NSAttributedString(
                string: unavailableReason,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: NSColor.systemOrange,
                ]
            ).draw(at: origin)
            return
        }
        if let wideLine {
            wideLine.draw(at: origin, in: context)
            return
        }
        for fragment in fragments {
            context.saveGState()
            fragment.draw(
                at: NSPoint(
                    x: origin.x + fragment.layoutFragmentFrame.minX + horizontalShift,
                    y: origin.y + fragment.layoutFragmentFrame.minY
                ),
                in: context
            )
            context.restoreGState()
        }
    }

    /// 业务作用：明确选择前景沿原行字体和容器绘制，长 ASCII 行仍只处理原生窗口。
    /// 参数说明:
    /// - origin: 原行实际绘制原点。
    /// - color: 来源主题的明确选择前景。
    /// - context: 调用方已按原选择字形裁剪的上下文。
    /// 返回：仅改变选中区域文字颜色，不修改原布局、正文或历史。
    func drawForeground(at origin: NSPoint, color: NSColor, in context: CGContext) {
        guard unavailableReason == nil else {
            return
        }
        if let wideLine {
            wideLine.drawForeground(at: origin, color: color, in: context)
            return
        }
        if foregroundVariant?.color != color {
            foregroundVariant = LineForegroundVariant(
                source: content,
                color: color,
                width: manager.textContainer?.size.width ?? width,
                appearance: appearance
            )
        }
        foregroundVariant?.draw(at: NSPoint(x: origin.x + horizontalShift, y: origin.y), in: context)
    }
}
