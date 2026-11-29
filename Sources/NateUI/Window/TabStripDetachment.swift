import AppKit
import CoreGraphics

extension TabStrip {
    /// 业务作用：明显拖离标签栏后，可在来源正文上方或可用桌面拆分标签。
    /// 参数说明:
    /// - point: 本次鼠标事件的真实屏幕落点。
    /// 返回：原正文或可用桌面允许拆分，附近标签条、其它窗口和系统控件不接收拆分。
    func canDetachTab(at point: NSPoint) -> Bool {
        guard let owner = windowOwner, owner.onTabDetach != nil, let window, window.attachedSheet == nil,
            NSApp.modalWindow == nil,
            NSScreen.screens.contains(where: { $0.visibleFrame.contains(point) })
        else {
            return false
        }
        let front = frontWindowNumberForTabDrop(at: point)
        if front == window.windowNumber {
            let pane = owner.editorSplit
            let body = window.convertToScreen(pane.convert(pane.bounds, to: nil))
            let strip = window.convertToScreen(convert(bounds, to: nil)).insetBy(dx: -28, dy: -28)
            // 桌面被窗口铺满时仍可把标签明确拖入原正文完成拆分，靠近原栏时继续保留排序手势。
            return body.contains(point) && !strip.contains(point)
        }
        guard !window.frame.insetBy(dx: -12, dy: -12).contains(point) else {
            return false
        }
        if front <= 0 {
            return true
        }
        guard let id = CGWindowID(exactly: front),
            let description = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?
                .first,
            let layer = description[kCGWindowLayer as String] as? Int
        else {
            return false
        }
        return layer <= Int(CGWindowLevelForKey(.desktopIconWindow))
    }

    /// 业务作用：临时跟随反馈本身没有投放资格，屏幕命中结果继续由真实窗口决定。
    /// 参数说明:
    /// - point: 鼠标当前屏幕坐标。
    /// 返回：除本次非交互提示外该落点最前方的窗口号。
    func frontWindowNumberForTabDrop(at point: NSPoint) -> Int {
        let front = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        if let preview = detachedTabPreview, front == preview.windowNumber {
            return NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: front)
        }
        return front
    }

    /// 业务作用：让拖出的标签跟随指针，只有放手确认后才实际建立或移动编辑窗口。
    /// 参数说明:
    /// - point: 当前鼠标屏幕位置。
    /// 返回：显示已标记源标题的非交互反馈，不切换键盘焦点。
    func showDetachedTabPreview(at point: NSPoint) {
        guard let source = dragSource else {
            return
        }
        let preview: NSPanel
        if let existing = detachedTabPreview {
            preview = existing
        }
        else {
            let width = min(260, max(108, source.bounds.width + 30))
            let frame = NSRect(x: 0, y: 0, width: width, height: 34)
            preview = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            preview.isReleasedWhenClosed = false
            preview.ignoresMouseEvents = true
            preview.level = .floating
            preview.appearance = effectiveAppearance
            preview.backgroundColor = .controlBackgroundColor
            preview.hasShadow = true
            preview.alphaValue = 0.92
            preview.setAccessibilityElement(false)
            let title = NSTextField(labelWithString: source.title)
            title.font = .systemFont(ofSize: 12, weight: .semibold)
            title.lineBreakMode = .byTruncatingMiddle
            title.frame = frame.insetBy(dx: 12, dy: 9)
            preview.contentView?.addSubview(title)
            detachedTabPreview = preview
        }
        preview.setFrameTopLeftPoint(NSPoint(x: point.x + 12, y: point.y - 12))
        if !preview.isVisible {
            preview.orderFrontRegardless()
        }
    }

    /// 业务作用：回到标签栏、碰到不可投放窗口或取消时撤销桌面提示。
    /// 参数说明: 无。
    /// 返回：收回临时窗口，原标签和工作区成员保持原状。
    func clearDetachedTabPreview() {
        detachedTabPreview?.close()
        detachedTabPreview = nil
    }
}
