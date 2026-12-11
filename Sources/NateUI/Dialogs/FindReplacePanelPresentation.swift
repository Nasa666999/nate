import AppKit
import NateSearch

extension FindReplaceWindow {
    /// 业务作用：按归档的窗口偏好显示查找界面，旧归档使用既有默认行为。
    /// 参数说明: 无。
    /// 返回：当前生效的完整窗口偏好。
    var panelPresentation: SearchPanelPresentation {
        presentationPreferences.panel ?? SearchPanelPresentation()
    }

    /// 业务作用：紧凑切换只调整窗口的空间分配，输入、条件、候选及结果继续属于原页签。
    /// 参数说明: 无。
    /// 返回：更新窗口密度、方向按钮、失焦样式和原生最小尺寸。
    func applyPanelPresentation() {
        guard let window else {
            return
        }
        let compact = panelPresentation.compact
        if compact, expandedPanelHeight == nil {
            expandedPanelHeight = window.frame.height
        }
        layoutStack.spacing = compact ? 4 : 12
        layoutStack.edgeInsets = NSEdgeInsets(
            top: compact ? 8 : 16,
            left: 18,
            bottom: compact ? 8 : 16,
            right: 18
        )
        compactToggle.title = compact ? "展开" : "收起"
        updateDirectionButtons()
        updatePanelOpacity()
        updateInputMinimumSize()
        if !compact, let previous = expandedPanelHeight {
            setPanelHeight(max(window.minSize.height, previous))
            expandedPanelHeight = nil
        }
    }

    /// 业务作用：单按钮模式显示实际查找方向，正则模式继续按现有方向权限执行。
    /// 参数说明: 无。
    /// 返回：仅改变按钮个数与名称，保留方向条件、键盘入口和当前查询。
    func updateDirectionButtons() {
        let single = panelPresentation.singleDirection
        previousButton?.isHidden = single
        nextButton?.title = single ? (backwards.state == .on ? "查找上一个" : "查找下一个") : "下一个"
    }

    /// 业务作用：收起或展开原查找窗口，当前页签仍可使用全部搜索选项。
    /// 参数说明: 无。
    /// 返回：明确选择进入现有搜索偏好保存入口。
    @objc func toggleCompactPanel() {
        var panel = panelPresentation
        panel.compact.toggle()
        presentationPreferences.panel = panel
        stateChanged()
    }

    /// 业务作用：窗口改变高度时保持原顶部坐标，用户可继续操作原位置附近的控件。
    /// 参数说明:
    /// - height: 保持可见输入和操作所需的窗口高度。
    /// 返回：实际尺寸变化时更新窗口框架。
    func setPanelHeight(_ height: CGFloat) {
        guard let window, abs(window.frame.height - height) > 0.5 else {
            return
        }
        var frame = window.frame
        frame.origin.y = frame.maxY - height
        frame.size.height = height
        window.setFrame(frame, display: true)
    }

    /// 业务作用：只有可见的同页签重复调用才重新居中，避免从正文重新填入表达式。
    /// 参数说明:
    /// - page: 用户通过菜单或快捷键请求的搜索页签。
    /// 返回：已经定位到同页签的窗口时为真，当前草稿保持原样。
    public func recenterIfVisible(_ page: FindReplacePage) -> Bool {
        guard let window, window.isVisible, !isEditingInput, self.page == page else {
            return false
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        return true
    }

    /// 业务作用：查找窗口失焦时按已确认的用户偏好适度降低不透明度。
    /// 参数说明: 无。
    /// 返回：窗口获得焦点或未选择淡化时保持完全不透明。
    func updatePanelOpacity() {
        guard let window else {
            return
        }
        window.alphaValue = panelPresentation.dimUnfocused && !window.isKeyWindow ? 0.72 : 1
    }

    /// 业务作用：查找窗口获得焦点后立即恢复正常阅读与输入对比度。
    /// 参数说明:
    /// - notification: 当前查找窗口的原生焦点通知。
    /// 返回：更新窗口自身不透明度。
    public func windowDidBecomeKey(_ notification: Notification) {
        updatePanelOpacity()
    }

    /// 业务作用：正文取回焦点时允许按用户偏好淡化可见查找窗口。
    /// 参数说明:
    /// - notification: 当前查找窗口的原生失焦通知。
    /// 返回：更新窗口自身不透明度，不改变窗口和正文焦点。
    public func windowDidResignKey(_ notification: Notification) {
        updatePanelOpacity()
    }

    /// 业务作用：成功发布结果后可收起查找窗口，避免取消、失败或晚到的结果打断输入。
    /// 参数说明: 无。
    /// 返回：符合关闭偏好且无候选草稿时隐藏窗口，保留输入和已发布结果。
    public func dismissAfterResults() {
        guard let window, window.isVisible, !panelPresentation.keepAfterResults, !isEditingInput else {
            return
        }
        if window.isKeyWindow {
            cancelFromInput()
        }
        else {
            window.orderOut(nil)
        }
    }
}
