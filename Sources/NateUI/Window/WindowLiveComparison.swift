import AppKit
import NateCore

extension EditorWindow {
    /// 业务作用：将编辑窗口的第二分屏交给已登记工作区的另一正文，保留标准编辑与文件路由。
    /// 参数说明:
    /// - revised: 比较右侧的唯一共享缓冲区。
    /// 返回：真实左右编辑器可用时为真，未确认输入保护任一现有正文不被替换。
    public func showComparisonPair(revised: DocumentBuffer) -> Bool {
        // 这里只配置新比较窗口；有其它活动分屏时不能借比较把它们重定向到新文件。
        guard visibleEditorViews.count == 1, !hasMarkedEditorInput else {
            return false
        }
        let original = editor
        preservingWorkspaceViewports {
            splitEditor(vertical: true)
        }
        guard let right = visibleEditorViews.last, right !== original else {
            return false
        }
        bindDocument(revised, in: right)
        editor = original
        window?.makeFirstResponder(original)
        return true
    }

    /// 业务作用：比较列表拥有独立的布局区域，侧栏出现或释放时保留两个编辑视图位置。
    /// 参数说明:
    /// - sidebar: 当前比较会话实际提供的原生导航控件；空值释放比较布局。
    /// 返回：正文分屏与普通工作区面板保持原对象，导航栏位置可调整。
    public func setComparisonSidebar(_ sidebar: NSView?) {
        guard comparisonSidebar !== sidebar else {
            return
        }
        preservingWorkspaceViewports {
            if comparisonSidebar == nil, sidebar != nil {
                // 独立保留增删符号所需空间，避免原行号、书签或折叠栏在多位行号上被遮盖。
                for editor in visibleEditorViews {
                    comparisonGutterWidths[ObjectIdentifier(editor)] = editor.gutterWidth
                    editor.gutterWidth += 18
                }
            }
            else if sidebar == nil {
                // 比较过程中新增的分屏没有获得原侧栏空间，结束时只恢复原来实际扩大过的视图。
                for editor in visibleEditorViews {
                    if let width = comparisonGutterWidths[ObjectIdentifier(editor)] {
                        editor.gutterWidth = width
                    }
                }
                comparisonGutterWidths.removeAll()
            }
            if let previous = comparisonSidebar {
                comparisonDock.removeArrangedSubview(previous)
                previous.removeFromSuperview()
            }
            comparisonSidebar = sidebar
            if let sidebar {
                comparisonDock.insertArrangedSubview(sidebar, at: 0)
                comparisonDock.setHoldingPriority(.init(260), forSubviewAt: 0)
            }
            window?.contentView?.layoutSubtreeIfNeeded()
            if sidebar != nil, comparisonDock.bounds.width > 0 {
                comparisonDock.setPosition(
                    min(300, comparisonDock.bounds.width * 0.36),
                    ofDividerAt: 0
                )
            }
        }
    }

    /// 业务作用：同时定位差异的两侧，为候选与正在编辑的实际选区保留自己的权威。
    /// 参数说明:
    /// - hunk: 两个当前修订共同计算出的实际差异。
    /// 返回：滚动到两侧的差异锚点，保持键盘焦点、光标和已选文本。
    public func revealComparisonHunk(_ hunk: TextComparisonHunk) {
        let views = visibleEditorViews
        // 差异导航不能以提交候选为副作用，也不能把导航范围设成下次输入的替换范围。
        guard views.count == 2, !hasMarkedEditorInput else {
            return
        }
        scrollSynchronization.preserveIndependentViewports {
            for (editor, range) in zip(views, [hunk.originalRange, hunk.revisedRange]) {
                editor.revealSelection(TextSelection(anchor: range.lower, head: range.lower))
            }
        }
    }
}
