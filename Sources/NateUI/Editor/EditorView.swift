import AppKit
import NateCore
import NateSyntax

@MainActor
public final class EditorView: NSView, @preconcurrency NSTextInputClient {
    public var document: DocumentBuffer {
        didSet {
            if oldValue !== document {
                // 切换标签可以复用同一首响应者，正文往返仍须撤销原视图等待中的操作资格。
                focusGeneration = UUID()
                clipboard.cancel()
                boundaries.cancelDelimiterSelection()
                // 文档生命周期改变后，旧候选和拖选不能沿用相同修订号写入另一个正文。
                composition = nil
                inputContext?.discardMarkedText()
                dismissCompletion()
                dragAnchor = nil
                dragColumn = nil
                dragRevision = nil
                dragSelectionID = nil
                dragAppending = false
                dropIntent = nil
                layouts.removeAll()
                wideTabLayout.reset()
                manualLineHiding = EditorManualLineHiding()
                hiddenLines.removeAll()
                syntaxTask?.cancel()
                syntaxGeneration = UUID()
                syntaxDocument = nil
                syntaxCache = [:]
                syntaxCheckpoints = [:]
                syntaxFailure = nil
                syntaxFailedLines = nil
                invalidateBracketAnalysis()
                markDisplayStatus = nil
                textHighlights.removeAll()
                textHighlightDisplayStatus = nil
                referenceGuideStatus = nil
                modificationDisplayStatus = nil
                textLinks.reset()
                toolTip = nil
                cancelSelectedTextHighlights()
            }
            if let state = document.selectionState {
                adoptViewSelectionState(state)
            }
            else {
                viewSelections = document.selections
            }
            observedRevision = document.revision
            projection.measured.removeAll()
            refresh()
            if oldValue !== document, window != nil {
                NSAccessibility.post(element: self, notification: .valueChanged)
            }
        }
    }
    public var viewSelections = [TextSelection(anchor: 0, head: 0)] {
        didSet {
            if !publishingViewSelectionState {
                if oldValue != viewSelections {
                    synchronizeLegacyViewSelectionState()
                }
                if window?.isKeyWindow == true, window?.firstResponder === self {
                    synchronizeDocumentSelectionState()
                }
            }
        }
    }
    public var onFocus: (() -> Void)?
    public var usesDefaultKeyboardRoutes = true
    var largeDocumentPolicy = LargeDocumentPresentationPolicy.disabled
    var observedHighlightPause = false
    var comparisonGutterReservation: CGFloat = 0
    let boundaries = EditorBoundaryRuntime()
    public internal(set) var selectionGeneration = UUID()
    var editLocationTraversal: EditLocationTraversal?
    public internal(set) var viewSelectionState: SelectionState?
    var selectionStateRevision: UInt64 = 0
    var publishingViewSelectionState = false
    public internal(set) var focusGeneration = UUID()
    public var selectedTextHighlightContext: (() -> SelectedTextHighlightContext?)?
    let selectedTextHighlights = SelectedTextHighlightRuntime()
    let textLinks = EditorTextLinkRuntime()
    /// 业务作用：链接设置只改变派生页面及呈现，配置往返也撤销旧任务的点击资格。
    /// 参数说明: 无。
    /// 返回：完整设置改变时清除旧页并重新安排绘制，正文、输入法、选择及排版保持。
    public var textLinkSettings = TextLinkSettings() {
        didSet {
            if oldValue != textLinkSettings {
                textLinks.reset()
                toolTip = nil
                updateTrackingAreas()
                window?.invalidateCursorRects(for: self)
                needsDisplay = true
            }
        }
    }
    /// 业务作用：工作区只读取当前视图的链接能力说明，不用其它克隆的失败掩盖本视口状态。
    /// 参数说明: 无。
    /// 返回：当前链接识别或绘制的说明，为空表示没有需要反馈的链接状态。
    public var textLinkStatus: String? {
        recognizesTextLinks ? textLinks.status : nil
    }
    var observedRevision: UInt64 = 0
    public internal(set) var isAdjustingViewportAutomatically = false
    var projection = VisualLineMap()
    var layoutMetrics: EditorLayoutMetrics?
    let wideTabLayout = EditorWideTabLayout()
    var wrappedCaretRun: EditorWrappedCaretRun?
    public var language: LanguageDefinition? {
        didSet {
            if oldValue?.id != language?.id {
                // 分语言主题可能改变实际基准字体，必须先撤销后台制表网格的原像素资格。
                wideTabLayout.reset()
                layouts.removeAll()
            }
            updateLanguageResource()
        }
    }
    var languageResource: Data? {
        didSet {
            if oldValue != languageResource {
                updateRectangleStyleIdentity()
            }
        }
    }
    var rectangleStyleIdentity = ""
    var rectangleProjectionGeneration: UUID?
    var rectangleProjectionCache: [UUID: RectangleEditProjection] = [:]
    var completionPresentation = UUID()
    let brackets = BracketViewState()
    let folds = FoldViewState()
    public var bracketLimits = BracketAnalysisLimits() {
        didSet {
            invalidateBracketAnalysis()
        }
    }
    public var userLanguage: UDLDefinition? {
        didSet {
            if oldValue?.generation != userLanguage?.generation {
                // 同一 XML 的运行时规则或样式也可能改变，旧状态与视觉目标不能沿原名称继续取得权限。
                updateRectangleStyleIdentity()
                projection.measured.removeAll()
                invalidateSyntax()
            }
        }
    }
    public var onStatus: ((String) -> Void)?
    var syntaxTask: Task<Void, Never>?
    var syntaxTaskID: UUID?
    var syntaxGeneration = UUID()
    var syntaxDocument: UUID?
    var syntaxLanguage = ""
    var syntaxRevision: UInt64 = 0
    var syntaxCache: [Int: [SyntaxToken]] = [:]
    var syntaxCheckpoints: [Int: LexicalState] = [:]
    var syntaxFailure: String?
    var syntaxFailedLines: Range<Int>?
    public var onChange: (() -> Void)?
    public var onTextInput: ((String) -> Void)?
    public var onPairInput: ((PairInputCommand) -> Void)?
    public var onCompletionInput: ((CompletionInputCommand) -> Void)?
    public var onEditorCommand: ((EditorCommand) -> Void)?
    public var onClipboardCapture: ((ClipboardPayload) -> Void)?
    public var onClipboardPaste: ((ClipboardPayload, Bool) -> Void)?
    public var onClipboardCopy: ((Bool, Bool) -> Void)?
    public var copyLineWithoutSelection = true
    public var adaptClipboardLineEndings = false
    public var clipboardMarkupDecoder:
        (@Sendable (Data, ClipboardMarkupFormat, ContinuousClock.Instant) throws -> String)?
    {
        didSet {
            // 编码来源改变后旧解码不再拥有正文发布权，即使后来恢复相同资源也不能继续原粘贴。
            clipboard.cancel()
        }
    }
    let clipboard = ClipboardRuntime()
    /// 业务作用：复合编辑持有剪贴板动作身份，外来的复制、剪切或粘贴会撤销旧步骤的继续资格。
    /// 参数说明: 无。
    /// 返回：当前视图独立的剪贴板控制代次，不读取系统剪贴板内容。
    public var clipboardOperationGeneration: UUID {
        clipboard.generation
    }
    public var onSelection: (() -> Void)?
    public var onCommand: ((String) -> Void)?
    public var onOpenURLs: (([URL]) -> Void)?
    public var onOpenTextLink: ((EditorView, DocumentTextLink, DocumentTextLinkPage) -> Void)?
    public var font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) {
        didSet {
            if oldValue != font {
                clipboard.cancel()
                // 制表网格绑定实际字体和字号，切换后先撤销旧窗口的坐标能力。
                wideTabLayout.reset()
                layouts.removeAll()
            }
        }
    }
    public var showSymbols = false {
        didSet {
            if oldValue != showSymbols {
                // 控制序列显隐会改变实际字形宽度和软换行，统一撤销旧排版及依赖几何的操作资格。
                refresh(reveal: false)
            }
        }
    }
    public var editorTheme: EditorThemeSnapshot? {
        didSet {
            if oldValue?.identity != editorTheme?.identity {
                editorThemeDidChange()
            }
        }
    }
    public internal(set) var showIndentGuides = true
    public internal(set) var longLineColumn: Int?
    public internal(set) var referenceGuideStatus: String?
    public var showModificationHistory = true
    public internal(set) var modificationDisplayStatus: String?
    public var indentationSettings = IndentationSettings()
    public var pairInsertionSettings = PairInsertionSettings()
    public var tabSettings = TabSettings() {
        didSet {
            if oldValue != tabSettings {
                tabSettingsDidChange()
            }
        }
    }
    public internal(set) var tabSettingsGeneration = UUID()
    public var wrapLines = false {
        didSet {
            if oldValue != wrapLines {
                clipboard.cancel()
                wideTabLayout.reset()
                layouts.removeAll()
            }
        }
    }

    /// 业务作用：重排视图时尽量保留可见逻辑行，使切换软换行后用户仍能认出同一段正文。
    /// 参数说明:
    /// - enabled: 当前视图明确要求的自动换行状态。
    /// 返回：实际更新和恢复逻辑滚动位置时为真；已是目标状态时保留当前视图并为假。
    public func setSoftWrapping(_ enabled: Bool) -> Bool {
        guard wrapLines != enabled else {
            return false
        }
        let anchor = viewportAnchor()
        // 更新字形投影前撤销旧几何参与的复制与布局，逻辑锚点只交给新的视觉映射。
        wrapLines = enabled
        refresh()
        restoreViewportAnchor(anchor)
        return true
    }

    public var rtl = false {
        didSet {
            if oldValue != rtl {
                clipboard.cancel()
                wideTabLayout.reset()
                layouts.removeAll()
            }
        }
    }
    public var overwrite = false
    public var newline: String {
        document.format.lineEnding.text
    }
    public var gutterWidth: CGFloat = 62
    var preferredGutterWidth: CGFloat = 62
    var gutterDigitCount = 1
    static let gutterControlsWidth: CGFloat = 42
    weak var splitPaneMinimumWidth: NSLayoutConstraint?
    weak var splitPanePreferredWidth: NSLayoutConstraint?
    var layouts: [Int: LineLayout] = [:]
    var composition: CompositionSession?
    var confirmingComposition = false
    var dragAnchor: Int?
    var dragColumn: CGFloat?
    var dragRevision: UInt64?
    var dragSelectionID: UUID?
    var dragAppending = false
    var dropIntent: EditorDropIntent?
    var blinkTimer: Timer?
    var caretVisible = true
    public internal(set) var markDisplayStatus: String?
    var textHighlights: [TextHighlightLayer: PreparedTextHighlights] = [:]
    public internal(set) var textHighlightDisplayStatus: String?
    var completionPanel: CompletionPanel?
    var hiddenLines = HiddenLineRanges()
    var manualLineHiding = EditorManualLineHiding()
    var lineHeight: CGFloat {
        fontMetrics.height(
            font: font,
            definition: userLanguage,
            theme: editorTheme,
            language: language?.id
        )
    }
    let fontMetrics = UDLFontMetrics()
    var geometryLayoutWidth: CGFloat?
    public override var isFlipped: Bool {
        true
    }
    public override var acceptsFirstResponder: Bool {
        true
    }
    public var hasComposition: Bool {
        composition != nil
    }

    /// 业务作用：建立共享文档上的独立编辑视图及输入上下文。
    /// 参数说明:
    /// - document: 唯一正文与历史。
    /// 返回：可放入滚动容器的自定义原生编辑区域。
    public init(document: DocumentBuffer) {
        self.document = document
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        updateRectangleStyleIdentity()
        if let state = document.selectionState {
            adoptViewSelectionState(state)
        }
        else {
            viewSelections = document.selections
        }
        observedRevision = document.revision
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Nate 文本编辑区")
        registerForDraggedTypes([.fileURL, .string])
    }

    /// 业务作用：正文视图只由工作区建立，不从归档产生独立缓冲区。
    /// 参数说明:
    /// - coder: 系统归档。
    /// 返回：不支持归档初始化。
    required init?(coder: NSCoder) {
        return nil
    }

    /// 业务作用：使文档高度随逻辑行增长，布局缓存有界且不生成全文字形。
    /// 参数说明:
    /// - reveal: 是否显示当前光标；后台更新不抢视口。
    /// 返回：刷新呈现并向系统报告真实正文变化，不制造编辑或保存状态。
    public func refresh(reveal: Bool = false) {
        let committedTextChanged = observedRevision != document.revision
        let previousAdjustment = isAdjustingViewportAutomatically
        // 展示新修订时对齐光标、裁剪范围和重排仅属于该源码视口，不代表用户定位另一阅读区。
        isAdjustingViewportAutomatically = previousAdjustment || committedTextChanged || !reveal
        defer {
            isAdjustingViewportAutomatically = previousAdjustment
        }
        synchronizeLargeDocumentPresentation()
        synchronizeBracketContext()
        if reveal || (window?.isKeyWindow == true && window?.firstResponder === self) {
            if let state = document.selectionState {
                adoptViewSelectionState(state)
            }
            else {
                viewSelections = document.selections
            }
        }
        else {
            synchronizeViewSelectionRevision()
        }
        if committedTextChanged {
            // 临时匹配仅属于原正文，不按普通锚点移动后冒充重新搜索的结果。
            textHighlights.removeAll()
            projection.measured.removeAll()
            wideTabLayout.reset()
        }
        observedRevision = document.revision
        if let composition, composition.revision != document.revision {
            // 先通知输入上下文撤销旧组合；同步解除回调仍可看到失效修订并拒绝提交。
            inputContext?.discardMarkedText()
            self.composition = nil
        }
        layouts.removeAll()
        projection.count = displayTree.lineCount
        projection.defaultHeight = lineHeight
        rebuildFoldVisibility()
        gutterDigitCount = String(displayTree.lineCount).count
        preferredGutterWidth =
            max(62, Self.gutterControlsWidth + CGFloat(gutterDigitCount) * max(6, font.pointSize * 0.65))
            + comparisonGutterReservation
        updateSplitPaneMinimumWidth()
        let viewport = enclosingScrollView?.contentSize ?? NSSize(width: 900, height: 600)
        gutterWidth = effectiveGutterWidth(forViewport: viewport.width)
        let metrics = EditorLayoutMetrics(
            font: font,
            width: viewport.width,
            gutter: gutterWidth,
            wrapping: wrapLines,
            rightToLeft: rtl,
            tabWidth: tabSettings.width,
            showSequences: showSymbols,
            themeIdentity: editorTheme?.identity
        )
        if !wrapLines || metrics != layoutMetrics {
            projection.measured.removeAll()
        }
        if wrapLines && layoutMetrics?.width != metrics.width {
            // 软换行索引属于原容器宽度，窗口伸缩后不得交付旧断点或继续旧导航。
            wideTabLayout.reset()
        }
        if metrics != layoutMetrics {
            clipboard.cancel()
        }
        layoutMetrics = metrics
        setFrameSize(
            NSSize(
                width: max(
                    virtualRectangleWidth,
                    wrapLines ? viewport.width : max(viewport.width, frame.width)
                ),
                height: max(viewport.height, projection.y(of: displayTree.lineCount) + 60)
            )
        )
        needsDisplay = true
        if reveal {
            revealSelection()
        }
        inputContext?.invalidateCharacterCoordinates()
        window?.invalidateCursorRects(for: self)
        if committedTextChanged, window != nil {
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }

    /// 业务作用：按可见逻辑行建立原生布局，限制缓存占用。
    /// 参数说明:
    /// - line: 真实逻辑行号。
    /// 返回：本视图私有的 TextKit 2 段落缓存。
    /// 业务作用：为当前可见物理行缓存原生绘制和命中证据，软换行时同步更新视口行高。
    /// 参数说明:
    /// - line: 当前展示树中的实际逻辑行。
    /// 返回：同一视口和正文的原生行布局。
    func layoutLine(_ line: Int) -> LineLayout {
        let viewport = visibleRect.offsetBy(dx: -gutterWidth, dy: -projection.y(of: line) - 8)
        if let cached = layouts[line] {
            cached.updateViewport(viewport)
            return cached
        }
        let tree = displayTree
        let range = tree.lineRange(line, includeEnding: false)
        let tokens = presentationSyntaxTokens(for: line)
        let snapshot = DocumentSnapshot(id: document.id, revision: document.revision, text: tree)
        let wideTabs = tokens.isEmpty ? wideTabPreparation(snapshot: snapshot, range: range) : nil
        let layout = makeNativeParagraphLayout(
            snapshot: snapshot,
            range: range,
            width: nativeBodyLayoutWidth,
            tokens: tokens,
            wrapping: wrapLines,
            viewport: viewport,
            wideTabs: wideTabs
        )
        // 原生段落的字符与字形都占用缓存，不能仅按行数允许大量长段落同时保留。
        if layouts.count >= EditorNativeLayoutPolicy.maximumCachedLines
            || layouts.values.reduce(
                0,
                {
                    $0 + $1.content.rendered.length
                }
            ) > EditorNativeLayoutPolicy.maximumCachedCharacters - layout.content.rendered.length
        {
            layouts.removeAll()
        }
        layouts[line] = layout
        if wrapLines {
            projection.measure(line, height: layout.height + 5)
        }
        return layout
    }

    /// 业务作用：真实视口与显式拆行沿同一文字方向、语法样式、字体和制表规则测量物理段落。
    /// 参数说明:
    /// - snapshot: 已确认的原始正文或只用于展示的组合投影。
    /// - range: 当前单个物理段落的原字节范围。
    /// - width: 调用方已有证据的原生容器宽度。
    /// - tokens: 同一当前物理行的语法样式。
    /// - wrapping: 需要原生视觉断行时为真。
    /// - viewport: 仅视口布局传入的可见矩形。
    /// - wideTabs: 视口允许复用的同源宽行证据。
    /// 返回：完整原生段落或带明确不可布局原因的只读结果。
    func makeNativeParagraphLayout(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        width: CGFloat,
        tokens: [SyntaxToken],
        wrapping: Bool,
        viewport: NSRect? = nil,
        wideTabs: EditorWideTabLayout.Entry? = nil
    ) -> LineLayout {
        LineLayout(
            snapshot: snapshot,
            range: range,
            font: font,
            fontZoomAdjustment: fontZoomAdjustment,
            virtualSpaceFont: defaultVirtualSpaceFont,
            width: width,
            tokens: tokens,
            rtl: rtl,
            appearance: effectiveAppearance,
            viewport: viewport,
            softWrapping: wrapping,
            unwrappedRightEdge: rtl && !wrapping ? nativeBodyViewportWidth : nil,
            tabWidth: tabSettings.width,
            showSequences: showSymbols,
            theme: editorTheme?.definition,
            language: language?.id,
            wideTabs: wideTabs
        )
    }

    /// 业务作用：显示当前选区，显式导航与编辑后自动露出光标具有不同的滚动联动权限。
    /// 参数说明:
    /// - selection: 明确需要显示的真实选区，为空时显示当前主选区。
    /// - asNavigation: 本次定位是否来自用户导航而非正文呈现。
    /// 返回：有效目标展开遮挡范围并滚动视口，不移动正文光标；非法字节位置保持原视口。
    public func revealSelection(_ selection: TextSelection? = nil, asNavigation: Bool = true) {
        guard let selection = selection ?? primarySelection,
            document.text.isBoundary(selection.anchor), document.text.isBoundary(selection.head)
        else {
            return
        }
        let previousAdjustment = isAdjustingViewportAutomatically
        isAdjustingViewportAutomatically = previousAdjustment || !asNavigation
        defer {
            isAdjustingViewportAutomatically = previousAdjustment
        }
        unfoldSelection(selection)
        let line = document.text.lineNumber(at: selection.head)
        let layout = layoutLine(line)
        if layout.unavailableReason == EditorWideTabLayout.measuring, selection == primarySelection {
            // 待测量的行没有足够几何证据，先记住所请求的真实光标，避免滚到伪造的位置。
            wideTabLayout.pendingReveal = EditorWideTabLayout.Reveal(
                key: wideTabKey(layout.range),
                selection: selectionGeneration,
                focus: focusGeneration,
                viewport: visibleRect.origin,
                asNavigation: !isAdjustingViewportAutomatically
            )
            return
        }
        let units = document.text.utf16Offset(byte: selection.head) ?? layout.originUTF16
        var rect = layout.caret(
            at: units - layout.originUTF16,
            downstream: prefersWrappedCaretDownstream(at: selection.head)
        )
        if let reason = layout.unavailableReason {
            // 跳到更远窗口会触发新的原生测量，失败时不能滚到占位坐标。
            onStatus?(reason)
            return
        }
        rect.origin.x += gutterWidth + selectionCaretOffset(for: selection)
        rect.origin.y += projection.y(of: line) + 8
        rect.size.height = lineHeight
        let measuredHeight = wrapLines ? projection.y(of: displayTree.lineCount) + 60 : frame.height
        if rect.maxX + 20 > frame.width || measuredHeight > frame.height {
            // 导航可能比下一次绘制更早取得完整行高，先更新滚动范围才能显示远处的真实光标。
            setFrameSize(
                NSSize(width: max(frame.width, rect.maxX + 20), height: max(frame.height, measuredHeight))
            )
        }
        // 行号栏固定在视口左侧。向左滚动时同时保留行号栏宽度，避免实际光标显示在遮挡区。
        var reveal = rect.insetBy(dx: -20, dy: -20)
        reveal.origin.x -= gutterWidth
        reveal.size.width += gutterWidth
        scrollToVisible(reveal)
    }

    /// 业务作用：焦点切换只发布该视图的选区，克隆视图保持自己的光标。
    /// 参数说明: 无。
    /// 返回：成为系统文本输入目标并通知窗口。
    public override func becomeFirstResponder() -> Bool {
        focusGeneration = UUID()
        synchronizeViewSelectionRevision()
        guard synchronizeDocumentSelectionState() else {
            return false
        }
        onFocus?()
        needsDisplay = true
        return true
    }

    /// 业务作用：焦点离开前收束有效输入法组合，候选窗口不能继续修改后台视图。
    /// 参数说明: 无。
    /// 返回：候选成功确认后交接焦点；失败返回假并保留原输入视图，已确认内容只进入一次事务。
    public override func resignFirstResponder() -> Bool {
        // 交出焦点即收回等待中的导航权，后续候选收束和焦点返回不能复活旧请求。
        focusGeneration = UUID()
        boundaries.cancelDelimiterSelection()
        clipboard.cancel()
        // 候选尚未安全进入正文时，后续动作会丢失输入或沿旧坐标操作，确认失败必须原地停止。
        guard finishComposition() else {
            return false
        }
        dismissCompletion()
        // 焦点即使稍后返回同一光标，也不能重新执行此前尚未确认的导航意图。
        brackets.pending = nil
        folds.pending = nil
        needsDisplay = true
        return super.resignFirstResponder()
    }

    /// 业务作用：最后视图移出窗口时主动收回布局解析与浮层资源。
    /// 参数说明: 无。
    /// 返回：不再有解析任务或候选面板持有已关闭视图。
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        updateTrackingAreas()
        observeBracketFocus()
        if window == nil {
            textLinks.reset()
            toolTip = nil
            boundaries.cancelDelimiterSelection()
            clipboard.cancel()
            cancelSelectedTextHighlights()
            brackets.pending = nil
            folds.pending = nil
            brackets.task?.cancel()
            syntaxTask?.cancel()
            dismissCompletion()
        }
    }

    /// 业务作用：深浅外观变化后舍弃已解析颜色的段落缓存，各克隆视图分别响应。
    /// 参数说明: 无。
    /// 返回：重绘使用当前窗口外观，正文与选区保持原状态。
    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }
}
