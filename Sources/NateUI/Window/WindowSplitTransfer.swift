import AppKit
import NateCore

extension EditorWindow {
    /// 业务作用：分屏移动仅接受可立即交接焦点的正常窗口。
    /// 参数说明: 无。
    /// 返回：窗口和编辑视图齐备，且没有未确认输入或模态交互时为真。
    public var canMoveDocumentToOtherPane: Bool {
        window != nil && window?.attachedSheet == nil && NSApp.modalWindow == nil
            && !searchResults.isEditingInput && !hasMarkedEditorInput
            && visibleEditorViews.contains { $0 === editor }
    }

    /// 业务作用：识别源侧需要补入另一正文的情况，避免把一次移动变成两个相同视图。
    /// 参数说明:
    /// - document: 当前请求移动的共享正文。
    /// 返回：所有现有视图均展示目标正文时需要补入伴随文档。
    public func needsCompanionForPaneMove(_ document: DocumentBuffer) -> Bool {
        visibleEditorViews.allSatisfy { $0.document === document }
    }

    /// 业务作用：在同一窗口内把指定正文迁往另一分屏，现有视图随正文迁移。
    /// 参数说明:
    /// - document: 原标签绑定的共享正文。
    /// - companion: 源侧没有其它可见正文时使用的另一个工作区文档。
    /// 返回：实际移动或把后台标签显示到另一侧后为真；候选和模态交互保留原视图并为假。
    public func moveDocumentToOtherPane(_ document: DocumentBuffer, companion: DocumentBuffer?) -> Bool {
        // 换位不能利用重排抵消其它视图尚未确认的输入，也不能让单一正文在源侧继续出现。
        guard canMoveDocumentToOtherPane,
            !needsCompanionForPaneMove(document) || companion.map({ $0 !== document }) == true
        else {
            return false
        }
        let originalActive = editor
        let origin =
            originalActive.document === document
            ? originalActive : visibleEditorViews.first { $0.document === document }
        if !hasDualEditorViews {
            preservingWorkspaceViewports {
                splitEditor(vertical: true)
            }
        }
        guard let other = visibleEditorViews.first(where: { $0 !== (origin ?? originalActive) }) else {
            return false
        }
        if let origin {
            if other.document === document, let companion {
                scrollSynchronization.preserveIndependentViewports {
                    bindDocument(companion, in: other)
                }
            }
            exchangeEditorPanes()
            editor = origin
        }
        else {
            scrollSynchronization.preserveIndependentViewports {
                bindDocument(document, in: other)
            }
            editor = other
        }
        window?.makeFirstResponder(editor)
        restoreEditorFocusFromFloatingPanel()
        documentMap.update(for: editor)
        return true
    }

    /// 业务作用：整块交换两个滚动容器，给原编辑器保留选区、折叠及自身滚动状态。
    /// 参数说明: 无。
    /// 返回：两个原视图换位并重新取得自身滚动资格，分屏方向和分隔线位置保留。
    func exchangeEditorPanes() {
        guard editorSplit.arrangedSubviews.count == 2,
            let secondary = editorSplit.arrangedSubviews.last as? NSScrollView
        else {
            return
        }
        let primary = scroll
        let divider = editorSplit.isVertical ? primary.frame.maxX : primary.frame.maxY
        preservingWorkspaceViewports {
            // 原同步关系先失效，重排中的原生尺寸通知不能推动另一视图。
            scrollSynchronization.disconnect()
            editorSplit.removeArrangedSubview(primary)
            editorSplit.addArrangedSubview(primary)
            scroll = secondary
            editorSplit.adjustSubviews()
            editorSplit.setPosition(divider, ofDividerAt: 0)
            scrollSynchronization.connect(primary: secondary, secondary: primary)
        }
    }
}
