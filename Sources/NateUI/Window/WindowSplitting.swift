import AppKit
import NateCore

final class EditorPaneScrollView: NSScrollView {
    /// 业务作用：系统切换滚动条样式时同步并排编辑器的可用宽度。
    /// 参数说明: 无。
    /// 返回：滚动条开始或停止占用横向空间时，按当前字号和行号重新计算分栏预留。
    override var scrollerStyle: NSScroller.Style {
        didSet {
            (documentView as? EditorView)?.updateSplitPaneMinimumWidth()
        }
    }

    /// 业务作用：分隔线或滚动条改变可用宽度时，同步正文和行号的绘制及点击坐标。
    /// 参数说明: 无。
    /// 返回：先读取系统分配给正文的实际可用宽度，再在行号宽度变化时重建编辑器排版。
    override func tile() {
        super.tile()
        if let editor = documentView as? EditorView {
            editor.refreshPaneGutter()
        }
    }
}

extension EditorWindow {
    /// 业务作用：命令与会话采用当前原生分屏实际存在的正文编辑器。
    /// 参数说明: 无。
    /// 返回：按屏幕分栏顺序排列的可见编辑器。
    public var visibleEditorViews: [EditorView] {
        editorSplit.arrangedSubviews.compactMap {
            ($0 as? NSScrollView)?.documentView as? EditorView
        }
    }

    /// 业务作用：关闭文档时释放它的全部克隆视图，避免已移出工作区的正文继续接受输入。
    /// 参数说明:
    /// - id: 已完成持久化并移出工作区的文档身份。
    /// 返回：克隆被释放，主视图等待工作区绑定下一文档。
    public func retireDocument(_ id: UUID) {
        let views = visibleEditorViews
        if views.count == 2, views[0].document.id == id, views[1].document.id != id {
            // 把仍登记的正文提升为主视图，待关闭正文才是需要移除的分屏。
            exchangeEditorPanes()
        }
        if visibleEditorViews.dropFirst().contains(where: { $0.document.id == id }) {
            guard removeSplit() else {
                return
            }
        }
        if let primary = scroll.documentView as? EditorView, primary.document.id == id {
            editor = primary
            window?.makeFirstResponder(primary)
        }
        tabViewPositions.removeValue(forKey: id)
    }

    /// 业务作用：克隆视图共享正文，排版、滚动容器和输入法状态分别持有。
    /// 参数说明:
    /// - vertical: 左右分屏为真，上下分屏为假。
    /// 返回：建立继承当前字体缩放的第二个编辑视图，不创建第二个磁盘写入者。
    public func splitEditor(vertical: Bool) {
        let document = editor.document
        guard removeSplit() else {
            return
        }
        bindDocument(document, in: editor)
        editorSplit.isVertical = vertical
        let clone = EditorView(document: editor.document)
        clone.applyLargeDocumentPolicy(editor.largeDocumentPolicy)
        clone.selectedTextHighlightContext = {
            [weak self, weak clone] in
            guard let self, let clone else {
                return nil
            }
            return self.selectedTextContext(for: clone)
        }
        clone.font = editor.font
        clone.copyFontZoom(from: editor)
        clone.setWordBoundaries(editor.wordBoundaries)
        clone.setDelimiterSelectionSettings(editor.delimiterSelectionSettings)
        clone.tabSettings = editor.tabSettings
        clone.indentationSettings = editor.indentationSettings
        clone.pairInsertionSettings = editor.pairInsertionSettings
        clone.language = editor.language
        clone.userLanguage = editor.userLanguage
        clone.editorTheme = editor.editorTheme
        clone.showIndentGuides = editor.showIndentGuides
        clone.showModificationHistory = editor.showModificationHistory
        clone.textLinkSettings = editor.textLinkSettings
        clone.onOpenTextLink = editor.onOpenTextLink
        clone.longLineColumn = editor.longLineColumn
        clone.onStatus = {
            [weak self] message in self?.status.stringValue = message
        }
        clone.onOpenURLs = {
            [weak self] urls in self?.onOpenURLs?(urls)
        }
        clone.showSymbols = editor.showSymbols
        clone.wrapLines = editor.wrapLines
        clone.usesDefaultKeyboardRoutes = editor.usesDefaultKeyboardRoutes
        clone.copyLineWithoutSelection = editor.copyLineWithoutSelection
        clone.adaptClipboardLineEndings = editor.adaptClipboardLineEndings
        clone.clipboardMarkupDecoder = editor.clipboardMarkupDecoder
        clone.onClipboardCapture = {
            [weak self] in self?.onClipboardCapture?($0)
        }
        clone.onClipboardPaste = {
            [weak self] in self?.onClipboardPaste?($0, $1)
        }
        clone.onClipboardCopy = {
            [weak self, weak clone] cutting, line in
            guard let self, let clone else {
                return
            }
            self.editor = clone
            self.onClipboardCopy?(cutting, line)
        }
        clone.onChange = {
            [weak self, weak clone] in
            guard let self, let clone else {
                return
            }
            self.editor = clone
            self.onEdit?()
            self.visibleEditorViews.first(where: { $0 !== clone })?.refresh()
        }
        clone.onSelection = {
            [weak self, weak clone] in
            guard let self, let clone else {
                return
            }
            self.editor = clone
            self.onCommand?("selectionChanged")
        }
        clone.onTextInput = {
            [weak self, weak clone] text in
            guard let self, let clone else {
                return
            }
            self.editor = clone
            self.onTextInput?(text)
        }
        clone.onPairInput = {
            [weak self, weak clone] command in
            guard let self, let clone else {
                return
            }
            self.editor = clone
            self.onPairInput?(command)
        }
        clone.onCompletionInput = {
            [weak self, weak clone] command in
            guard let self, let clone else {
                return
            }
            self.editor = clone
            self.onCompletionInput?(command)
        }
        clone.onEditorCommand = {
            [weak self, weak clone] command in
            guard let self, let clone else {
                return
            }
            self.editor = clone
            self.onEditorCommand?(command)
        }
        clone.onCommand = {
            [weak self] in self?.onCommand?($0)
        }
        clone.onFocus = {
            [weak self, weak clone] in
            guard let self, let clone else {
                return
            }
            self.editor = clone
            self.onCommand?("selectionChanged")
        }
        let container = EditorPaneScrollView(frame: editorSplit.bounds)
        container.hasVerticalScroller = true
        container.hasHorizontalScroller = true
        container.documentView = clone
        editorSplit.addArrangedSubview(container)
        updateEditorPaneReservations()
        window?.contentView?.layoutSubtreeIfNeeded()
        editorSplit.adjustSubviews()
        let extent = vertical ? editorSplit.bounds.width : editorSplit.bounds.height
        editorSplit.setPosition(max(1, extent / 2), ofDividerAt: 0)
        clone.refresh()
        if let primary = editorSplit.arrangedSubviews.first as? NSScrollView {
            scrollSynchronization.connect(primary: primary, secondary: container)
        }
    }

    /// 业务作用：剪贴板选项在同一窗口的独立克隆之间一致生效，不能留下旧视图的隐式换行规则。
    /// 参数说明:
    /// - copyLine: 无普通选区是否复制和剪切主光标所在行。
    /// - adaptEndings: 粘贴时是否明确适配插入内容的换行。
    /// 返回：所有当前编辑视图采用新规则，等待旧规则的动作先失权。
    public func setClipboardOptions(copyLine: Bool, adaptEndings: Bool) {
        for view in editorSplit.arrangedSubviews {
            guard let editor = (view as? NSScrollView)?.documentView as? EditorView else {
                continue
            }
            editor.cancelClipboardOperation()
            editor.copyLineWithoutSelection = copyLine
            editor.adaptClipboardLineEndings = adaptEndings
        }
    }

    /// 业务作用：完整自定义路由取得按键身份后关闭旧兼容入口，删除绑定不能留下隐藏执行路径。
    /// 参数说明:
    /// - active: 当前是否仍由编辑器内置兼容规则分发。
    /// 返回：同一窗口所有克隆采用一致规则，新克隆继承当前状态。
    public func setDefaultKeyboardRoutes(active: Bool) {
        for view in editorSplit.arrangedSubviews {
            if let editor = (view as? NSScrollView)?.documentView as? EditorView {
                editor.usesDefaultKeyboardRoutes = active
            }
        }
    }

    /// 业务作用：关闭克隆只释放该视图，原文档与保存任务继续有效。
    /// 参数说明: 无。
    /// 返回：全部候选完成后恢复单视图时为真；任一失败保留原全部视图并为假。
    @discardableResult
    public func removeSplit() -> Bool {
        // 先完整检查所有待移除视图，不能移除第一项之后才发现另一候选无法提交。
        for view in editorSplit.arrangedSubviews.dropFirst() {
            if let editor = (view as? NSScrollView)?.documentView as? EditorView,
                !editor.finishComposition()
            {
                return false
            }
        }
        // 所有候选已经安全完成，先撤销旧克隆的滚动资格，再移除其原生视图。
        scrollSynchronization.disconnect()
        for view in visibleEditorViews {
            view.releaseSplitPaneWidth()
        }
        for view in editorSplit.arrangedSubviews.dropFirst() {
            if let other = (view as? NSScrollView)?.documentView as? EditorView,
                let primary = scroll.documentView as? EditorView, other.document !== primary.document
            {
                tabViewPositions[other.document.id] = other.sessionView()
            }
            editorSplit.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        if let primary = scroll.documentView as? EditorView {
            editor = primary
            window?.makeFirstResponder(primary)
        }
        updateEditorPaneReservations()
        return true
    }

    /// 业务作用：按当前可见的分栏决定哪些编辑视口与其他源码或阅读区共享宽度。
    /// 参数说明: 无。
    /// 返回：为每个并排的源码视口预留正文，退出并排或隐藏源码时解除预留。
    func updateEditorPaneReservations() {
        let views = visibleEditorViews
        let shared =
            !editorSplit.isHidden && (documentPreview != nil || (editorSplit.isVertical && views.count > 1))
        for view in views {
            if shared {
                view.reserveSplitPaneWidth()
            }
            else {
                view.releaseSplitPaneWidth()
            }
        }
    }

    /// 业务作用：关闭、保护和保存固定目标文档在全部可见克隆中的最后候选，不能只检查活动视图。
    /// 参数说明:
    /// - documentID: 明确目标文档，省略时检查全部当前视图。
    /// 返回：全部相关候选确认成功或不存在时为真；任一失败保留相关视图并为假。
    public func finishCompositions(documentID: UUID? = nil) -> Bool {
        for view in editorSplit.arrangedSubviews {
            guard let editor = (view as? NSScrollView)?.documentView as? EditorView,
                documentID == nil || editor.document.id == documentID
            else {
                continue
            }
            // 候选尚未安全进入正文时，后续动作会丢失输入或沿旧坐标操作，确认失败必须原地停止。
            guard editor.finishComposition() else {
                return false
            }
        }
        return true
    }
}

extension EditorView {
    /// 业务作用：源码与预览或另一份源码并排时，为当前编辑器预留可操作的正文宽度。
    /// 参数说明: 无。
    /// 返回：视图接入滚动容器后预留正文及完整行号宽度，重复调用保留当前分隔位置。
    fileprivate func reserveSplitPaneWidth() {
        guard splitPaneMinimumWidth == nil, let viewport = enclosingScrollView else {
            return
        }
        let minimum = viewport.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
        let preferred = viewport.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
        // 源码正文优先获得可编辑空间，完整字号的行号区在阅读区恢复后再争取剩余空间。
        minimum.priority = NSLayoutConstraint.Priority(499)
        preferred.priority = NSLayoutConstraint.Priority(498)
        splitPaneMinimumWidth = minimum
        splitPanePreferredWidth = preferred
        updateSplitPaneMinimumWidth()
        NSLayoutConstraint.activate([minimum, preferred])
        refreshPaneGutter()
    }

    /// 业务作用：退出共享布局时释放原分栏预留，使用正常行号宽度。
    /// 参数说明: 无。
    /// 返回：当前视口不再按并排空间压缩行号。
    fileprivate func releaseSplitPaneWidth() {
        splitPaneMinimumWidth?.isActive = false
        splitPaneMinimumWidth = nil
        splitPanePreferredWidth?.isActive = false
        splitPanePreferredWidth = nil
        refreshPaneGutter()
    }

    /// 业务作用：按当前字号、行号和滚动条分别计算正文预留与完整行号的理想宽度。
    /// 参数说明: 无。
    /// 返回：仅在左右分栏的宽度需求变化时更新约束，保留用户已调整的分隔位置。
    func updateSplitPaneMinimumWidth() {
        guard let minimum = splitPaneMinimumWidth, let preferred = splitPanePreferredWidth,
            let viewport = enclosingScrollView
        else {
            return
        }
        let borderAndScrollerWidth = NSScrollView.frameSize(
            forContentSize: .zero,
            horizontalScrollerClass: nil,
            verticalScrollerClass: viewport.hasVerticalScroller ? NSScroller.self : nil,
            borderType: viewport.borderType,
            controlSize: viewport.verticalScroller?.controlSize ?? .regular,
            scrollerStyle: viewport.scrollerStyle
        ).width
        let bodyWidth = max(32, font.pointSize * 2)
        let minimumWidth =
            ceil(min(preferredGutterWidth, compactGutterWidth) + bodyWidth) + borderAndScrollerWidth
        let preferredWidth = ceil(preferredGutterWidth + bodyWidth) + borderAndScrollerWidth
        if minimum.constant != minimumWidth {
            minimum.constant = minimumWidth
        }
        if preferred.constant != preferredWidth {
            preferred.constant = preferredWidth
        }
    }
}
