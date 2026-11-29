import AppKit
import NateCore

extension EditorWindow {
    /// 业务作用：读取正常编辑窗口的屏幕几何，系统全屏或缩到 Dock 时沿用此前的普通位置。
    /// 参数说明: 无。
    /// 返回：合法普通窗边界及显示器的可见区域，系统临时状态下使用最近的普通几何。
    public func currentEditorFrame() -> (frame: WindowSessionFrame, display: WindowSessionFrame?)? {
        guard let window, !preservesOrdinaryEditorFrame,
            !window.isMiniaturized, !window.styleMask.contains(.fullScreen)
        else {
            return ordinaryEditorFrame
        }
        let frame = WindowSessionFrame(rect: window.frame)
        guard frame.isValid else {
            return nil
        }
        let display = window.screen.map { WindowSessionFrame(rect: $0.visibleFrame) }
        let snapshot = (frame, display?.isValid == true ? display : nil)
        ordinaryEditorFrame = snapshot
        return snapshot
    }

    /// 业务作用：进入系统全屏前保留最近的普通窗口边界，动画中的几何不能覆盖它。
    /// 参数说明:
    /// - notification: 系统窗口进入全屏前的通知。
    /// 返回：记录原边界并在整段全屏期间暂停更新普通窗口几何。
    public func windowWillEnterFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === window else {
            return
        }
        _ = currentEditorFrame()
        preservesOrdinaryEditorFrame = true
    }

    /// 业务作用：系统完整退出全屏后恢复普通窗口记录资格，防止截取一半动画尺寸。
    /// 参数说明:
    /// - notification: 系统窗口完成退出全屏的通知。
    /// 返回：实际普通窗口再次可保存，其它窗口通知保持原状态。
    public func windowDidExitFullScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === window else {
            return
        }
        preservesOrdinaryEditorFrame = false
        windowDidMove(notification)
    }

    /// 业务作用：系统拒绝进入全屏后解除对普通窗口几何更新的保留。
    /// 参数说明:
    /// - sender: 进入全屏失败的原生编辑窗口。
    /// 返回：所属窗口回到可记录状态，其它窗口不会影响本窗口。
    public func windowDidFailToEnterFullScreen(_ sender: NSWindow) {
        if sender === window {
            preservesOrdinaryEditorFrame = false
        }
    }

    /// 业务作用：在当前显示环境中恢复已验证窗口边界。
    /// 参数说明:
    /// - frame: 原普通窗口的实际边界。
    /// - previousDisplay: 记录时所在显示器的可见区域。
    /// 返回：显示器可用时保留原几何，否则使窗口能在实际显示器上操作。
    public func restoreEditorFrame(_ frame: WindowSessionFrame, previousDisplay: WindowSessionFrame? = nil) {
        guard frame.isValid, let window else {
            return
        }
        window.setFrame(
            visibleRecoveryFrame(frame.rect, previousDisplay: previousDisplay?.rect),
            display: false
        )
        _ = currentEditorFrame()
    }

    /// 业务作用：编辑窗口及其浮动工具根据当前实际显示环境限位。
    /// 参数说明:
    /// - frame: 已验证的窗口原始几何。
    /// - previousDisplay: 已确认的原显示器可见区域。
    /// 返回：在当前已连接显示器上可用的原生几何。
    func visibleRecoveryFrame(_ frame: NSRect, previousDisplay: NSRect? = nil) -> NSRect {
        Self.visibleEditorFrame(
            frame,
            displays: NSScreen.screens.map(\.visibleFrame),
            main: NSScreen.main?.visibleFrame,
            previous: previousDisplay
        )
    }

    /// 业务作用：下次打开时仅对已证实不可达的窗口或变动的显示环境进行限位。
    /// 参数说明:
    /// - frame: 已验证的窗口几何。
    /// - displays: 当前各显示器的可见区域。
    /// - main: 无法与原屏幕相交时的主显示器。
    /// - previous: 原显示器的可见区域。
    /// 返回：显示环境未变时保留可拖动的原位置，否则对最相关屏幕进行尺寸和坐标限位。
    static func visibleEditorFrame(
        _ frame: NSRect,
        displays: [NSRect],
        main: NSRect?,
        previous: NSRect?
    ) -> NSRect {
        if displays.contains(where: { $0.contains(frame) }) {
            return frame
        }
        if let previous, displays.contains(previous) {
            let height = min(28, frame.height)
            let title = NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
            let accessible = title.intersection(previous)
            // 同一屏幕上用户可以主动留出部分窗口。只有仍可抓到足够标题栏时才保留这种摆放。
            if !accessible.isNull, accessible.width >= min(80, frame.width),
                accessible.height >= min(18, height)
            {
                return frame
            }
        }
        let intersections = displays.map { display in
            let overlap = display.intersection(frame)
            return (display, overlap.isNull ? 0 : overlap.width * overlap.height)
        }
        let nearest = intersections.max { $0.1 < $1.1 }
        let preferred = nearest.flatMap { $0.1 > 0 ? $0.0 : nil }
        guard let display = preferred ?? main ?? displays.first else {
            return frame
        }
        let width = min(frame.width, display.width)
        let height = min(frame.height, display.height)
        return NSRect(
            x: max(display.minX, min(frame.minX, display.maxX - width)),
            y: max(display.minY, min(frame.minY, display.maxY - height)),
            width: width,
            height: height
        )
    }
}

private extension WindowSessionFrame {
    /// 业务作用：把 AppKit 真实屏幕边界转换为可验证归档。
    /// 参数说明:
    /// - rect: 窗口或显示器的实际原生坐标。
    /// 返回：不含布局状态的独立几何值。
    init(rect: NSRect) {
        self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }

    /// 业务作用：把已经核实的归档坐标交回 AppKit。
    /// 参数说明: 无。
    /// 返回：原生屏幕坐标下的同一矩形。
    var rect: NSRect {
        NSRect(x: x, y: y, width: width, height: height)
    }
}
