import AppKit
import NateCore

extension EditorWindow {
    /// 业务作用：从实际窗口和分屏控件固定各自的正文、选择、视口及布局，而不取得写入原文件的权限。
    /// 参数说明:
    /// - tabs: 此窗口按顺序登记的共享正文，用于复验隐藏标签的修订与位置。
    /// 返回：原生窗口和主编辑视图齐备时的窗口快照，尚未创建完整控件时为空。
    public func windowSession(tabs: [DocumentBuffer]) -> WindowSession? {
        guard let geometry = currentEditorFrame(), let primary = scroll.documentView as? EditorView else {
            return nil
        }
        let secondary =
            (editorSplit.arrangedSubviews.dropFirst().first as? NSScrollView)?.documentView as? EditorView
        let vertical = editorSplit.isVertical
        let extent = vertical ? editorSplit.bounds.width : editorSplit.bounds.height
        let primaryExtent = vertical ? scroll.frame.width : scroll.frame.height
        let available = max(1, extent - editorSplit.dividerThickness)
        let visible = Set([primary.document.id, secondary?.document.id].compactMap { $0 })
        let inactive = tabs.compactMap {
            document -> WindowSessionView? in
            guard !visible.contains(document.id),
                let saved = tabViewPositions[document.id]?.rebased(for: document)
            else {
                return nil
            }
            tabViewPositions[document.id] = saved
            return saved
        }
        return WindowSession(
            tabs: tabs.map(\.id),
            frame: geometry.frame,
            primary: primary.sessionView(),
            secondary: secondary?.sessionView(),
            verticalSplit: vertical,
            splitFraction: min(1, max(0, primaryExtent / available)),
            secondaryFocused: editor === secondary,
            inactiveViews: inactive.isEmpty ? nil : inactive,
            panels: panelDock.session(),
            display: geometry.display
        )
    }

    /// 业务作用：在窗口仍由启动流程持有时安装已通过身份核验的分屏及各自的位置。
    /// 参数说明:
    /// - session: 此窗口的原几何、分割比例和视图状态。
    /// - secondaryDocument: 第二视图对应的现有共享正文，单视图时为空。
    /// - previousDisplay: 已与此会话几何匹配的原显示器可见区域，未知时为空。
    /// 返回：当前窗口建立原视图排列，失效修订的位置仍沿用该正文的当前合法状态。
    public func restoreWindowSession(
        _ session: WindowSession,
        secondaryDocument: DocumentBuffer?,
        previousDisplay: WindowSessionFrame? = nil
    ) {
        guard let window, let primary = scroll.documentView as? EditorView,
            primary.document.id == session.primary.documentID
        else {
            return
        }
        restoreEditorFrame(session.frame, previousDisplay: session.display ?? previousDisplay)
        window.contentView?.layoutSubtreeIfNeeded()
        if let panels = session.panels {
            panelDock.restore(panels)
        }
        if let secondary = session.secondary, let secondaryDocument,
            secondary.documentID == secondaryDocument.id
        {
            splitEditor(vertical: session.verticalSplit)
            if let container = editorSplit.arrangedSubviews.last as? NSScrollView,
                let clone = container.documentView as? EditorView, clone !== primary
            {
                clone.document = secondaryDocument
                let extent = session.verticalSplit ? editorSplit.bounds.width : editorSplit.bounds.height
                let available = max(1, extent - editorSplit.dividerThickness)
                editorSplit.setPosition(available * session.splitFraction, ofDividerAt: 0)
                clone.restoreSessionView(secondary)
                if session.secondaryFocused {
                    editor = clone
                }
            }
        }
        primary.restoreSessionView(session.primary)
        tabViewPositions = Dictionary(
            (session.inactiveViews ?? []).map { ($0.documentID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        window.initialFirstResponder = editor
    }
}

extension EditorView {
    /// 业务作用：会话捕获此视图独立的完整选择与真实行锚点，预编辑文本不进入恢复数据。
    /// 参数说明: 无。
    /// 返回：属于实际提交修订的视图状态，组合输入期间不记录临时像素位置。
    func sessionView() -> WindowSessionView {
        synchronizeViewSelectionRevision()
        let anchor = hasComposition ? nil : viewportAnchor()
        return WindowSessionView(
            documentID: document.id,
            revision: document.revision,
            selection: viewSelectionState,
            viewport: anchor.map {
                WindowSessionViewport(
                    line: $0.line,
                    offset: $0.offset,
                    x: $0.x,
                    byteOffset: document.text.lineStart($0.line)
                )
            },
            wrapLines: wrapLines,
            rightToLeft: rtl,
            zoomPoints: fontZoomAdjustment
        )
    }

    /// 业务作用：只有同一已提交修订能接管原坐标，恢复的视图设置不授予旧像素或字符的写入权限。
    /// 参数说明:
    /// - state: 所属原分屏的已验证视图记录。
    /// 返回：应用显示设置和仍可复验的独立位置；原正文、历史与保存点保持。
    fileprivate func restoreSessionView(_ state: WindowSessionView) {
        wrapLines = state.wrapLines
        rtl = state.rightToLeft
        zoomFont(by: state.zoomPoints - fontZoomAdjustment)
        refresh()
        restoreSessionPosition(state)
    }

    /// 业务作用：显示已验证的视图或隐藏标签位置，保持当前窗口的呈现选项。
    /// 参数说明:
    /// - state: 已属于本次实际正文的快照或已完成映射的状态。
    /// 返回：合法坐标更新独立选择与滚动位置，其余状态继续沿用当前正文。
    func restoreSessionPosition(_ state: WindowSessionView) {
        // 恢复可能选用了更早的正文记录，只有完全相同的修订才允许使用原坐标。
        guard state.documentID == document.id, state.revision == document.revision else {
            return
        }
        if let selection = state.selection, let valid = try? selection.validated(in: document.text) {
            adoptViewSelectionState(valid)
        }
        if let viewport = state.viewport {
            restoreViewportAnchor(
                EditorViewportAnchor(line: viewport.line, offset: viewport.offset, x: viewport.x)
            )
        }
    }
}
