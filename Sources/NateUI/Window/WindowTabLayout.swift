import AppKit
import NateCore

extension EditorWindow {
    nonisolated public static let defaultDocumentSidebarWidth: CGFloat = 240
    nonisolated public static let documentSidebarWidthRange: ClosedRange<CGFloat> = 120...65_536
    private static let preferredDocumentAreaWidth: CGFloat = 240
    private static let minimumDocumentAreaWidth: CGFloat = 120

    /// 业务作用：提供当前真实标签布局供菜单和偏好呈现，不以正文语言推断窗口布局。
    /// 参数说明: 无。
    /// 返回：当前窗口实际采用的标签排列方式。
    public var documentTabLayout: DocumentTabLayout {
        tabs.layoutMode
    }

    /// 业务作用：在原生主窗口创建时接入可切换标签区域，正文和候选继续使用原视图。
    /// 参数说明:
    /// - root: 当前窗口唯一布局根视图。
    /// 返回：安装默认多行约束和有限高度回调，不建立另一个正文实例。
    func configureTabLayout(in root: NSView) {
        tabLayoutRoot = root
        sidebarDivider.translatesAutoresizingMaskIntoConstraints = false
        sidebarDivider.setAccessibilityLabel("调整文档列表宽度")
        sidebarDivider.toolTip = "左右拖动以调整文档列表宽度"
        root.addSubview(sidebarDivider)
        sidebarDivider.onResize = { [weak self, weak root] requested in
            guard let self, let root, self.documentTabLayout == .vertical, !self.isWorkspaceFocusMode else {
                return
            }
            let available =
                root.bounds.width - self.sidebarDivider.frame.width - Self.preferredDocumentAreaWidth
            let width = max(
                Self.documentSidebarWidthRange.lowerBound,
                min(requested.rounded(), available, Self.documentSidebarWidthRange.upperBound)
            )
            if width != self.tabs.frame.width, let constraint = self.tabWidth {
                // 展开的工具面板可能进一步限制正文宽度，手动拖动只记住窗口中实际到达的位置。
                constraint.constant = width
                root.layoutSubtreeIfNeeded()
                self.onDocumentSidebarResize?(self.tabs.frame.width)
                constraint.constant = self.preferredSidebarWidth
            }
        }
        tabHeight = tabs.heightAnchor.constraint(equalToConstant: 33)
        tabs.onRequiredHeight = {
            [weak self] height in
            guard let self, !self.isWorkspaceFocusMode, self.tabs.layoutMode != .vertical,
                self.tabHeight?.constant != height
            else {
                return
            }
            self.tabHeight?.constant = height
        }
        setDocumentTabLayout(.multiline)
    }

    /// 业务作用：用户选择布局后仅重新约束标签和正文区域，保留活动实例、视口、候选及克隆关系。
    /// 参数说明:
    /// - mode: 完整验证后的窗口标签布局。
    /// - sidebarWidth: 保存的左栏宽度，未提供时沿用本窗口的选择。
    /// 返回：水平与有限多行位于上方，垂直位于左侧；相同布局不会重置手势或滚动。
    public func setDocumentTabLayout(_ mode: DocumentTabLayout, sidebarWidth: CGFloat? = nil) {
        if let sidebarWidth, Self.documentSidebarWidthRange.contains(sidebarWidth),
            preferredSidebarWidth != sidebarWidth
        {
            preferredSidebarWidth = sidebarWidth
            tabWidth?.constant = isWorkspaceFocusMode ? 0 : sidebarWidth
            if mode == .vertical && mode == tabs.layoutMode {
                tabLayoutRoot?.layoutSubtreeIfNeeded()
            }
        }
        guard let root = tabLayoutRoot, mode != tabs.layoutMode || tabLayoutConstraints.isEmpty else {
            return
        }
        // 先撤销旧几何约束与手势，再发布完整新区域，旧坐标不能继续移动另一个标签。
        NSLayoutConstraint.deactivate(tabLayoutConstraints)
        tabs.setLayout(mode)
        sidebarDivider.isHidden = mode != .vertical || isWorkspaceFocusMode
        if mode == .vertical {
            let width = tabs.widthAnchor.constraint(
                equalToConstant: isWorkspaceFocusMode ? 0 : preferredSidebarWidth
            )
            // 停靠面板按原生分隔线保持宽度，左栏先让出空间，窗口变宽时仍采用保存的宽度。
            width.priority = NSLayoutConstraint.Priority(255)
            tabWidth = width
            // 两侧都有工具组时，文档列表也必须保留可点击的行；专注模式主动收起列表。
            let minimumWidth = tabs.widthAnchor.constraint(
                greaterThanOrEqualToConstant: isWorkspaceFocusMode
                    ? 0 : Self.documentSidebarWidthRange.lowerBound
            )
            tabMinimumWidth = minimumWidth
            // 通常留出完整阅读宽度；两侧工具都达到最小宽度时，先压缩正文到仍能输入的范围，再扩大窗口。
            let readingWidth = documentPreviewSplit.widthAnchor.constraint(
                greaterThanOrEqualToConstant: Self.preferredDocumentAreaWidth
            )
            readingWidth.priority = NSLayoutConstraint.Priority(495)
            // 隐藏的查找栏仍有输入框的固有宽度，不能因此扩大窗口或挤占正文。
            let searchLeading = incrementalSearch.leadingAnchor.constraint(
                equalTo: sidebarDivider.trailingAnchor
            )
            searchLeading.priority = isIncrementalSearchVisible ? .defaultHigh : .defaultLow
            sidebarSearchLeading = searchLeading
            let divider = sidebarDivider.widthAnchor.constraint(
                equalToConstant: isWorkspaceFocusMode ? 0 : DocumentSidebarDivider.thickness
            )
            dividerWidth = divider
            tabLayoutConstraints = [
                tabs.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                width,
                minimumWidth,
                readingWidth,
                // 目录和比较面板都在正文容器之外，不能消耗留给编辑或阅读的宽度。
                documentPreviewSplit.widthAnchor.constraint(
                    greaterThanOrEqualToConstant: Self.minimumDocumentAreaWidth
                ),
                tabs.bottomAnchor.constraint(equalTo: status.topAnchor),
                sidebarDivider.leadingAnchor.constraint(equalTo: tabs.trailingAnchor),
                sidebarDivider.topAnchor.constraint(equalTo: tabs.topAnchor),
                sidebarDivider.bottomAnchor.constraint(equalTo: tabs.bottomAnchor),
                divider,
                incrementalSearch.topAnchor.constraint(equalTo: toolbarContainer.bottomAnchor),
                searchLeading,
                split.leadingAnchor.constraint(equalTo: sidebarDivider.trailingAnchor),
            ]
        }
        else {
            tabWidth = nil
            tabMinimumWidth = nil
            dividerWidth = nil
            sidebarSearchLeading = nil
            tabLayoutConstraints = [
                tabs.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                tabs.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                incrementalSearch.topAnchor.constraint(equalTo: tabs.bottomAnchor),
                incrementalSearch.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                split.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            ]
            if let tabHeight {
                tabLayoutConstraints.append(tabHeight)
            }
        }
        NSLayoutConstraint.activate(tabLayoutConstraints)
        root.layoutSubtreeIfNeeded()
        tabs.layoutTabs()
        tabs.revealSelectedTab()
    }
}
