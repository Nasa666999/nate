import AppKit

@MainActor
final class DocumentSidebarDivider: NSView {
    static let thickness: CGFloat = 7
    var onResize: ((CGFloat) -> Void)?
    private var grabOffset: CGFloat?
    private var didDrag = false

    /// 业务作用：在窄分隔线两侧保留鼠标可拖动的范围。
    /// 参数说明:
    /// - dirtyRect: 系统需要重画的区域。
    /// 返回：按当前外观绘制居中的分隔线。
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: floor(bounds.midX), y: bounds.minY, width: 1, height: bounds.height).fill()
    }

    /// 业务作用：在分隔区域提示可水平调整左右两栏。
    /// 参数说明: 无。
    /// 返回：注册本视图可见区域的拖动光标。
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(visibleRect, cursor: .resizeLeftRight)
    }

    /// 业务作用：记住用户按住分隔线的位置，拖动开始时栏宽保持连续。
    /// 参数说明:
    /// - event: 分隔线收到的主键按下事件。
    /// 返回：记录命中偏移，保留编辑器当前输入。
    override func mouseDown(with event: NSEvent) {
        grabOffset = convert(event.locationInWindow, from: nil).x
        didDrag = false
    }

    /// 业务作用：按指针在工作区的位置实时同步左右两栏的宽度。
    /// 参数说明:
    /// - event: 此次按下对应的拖动事件。
    /// 返回：请求采用新的栏宽，隐藏或脱离窗口的分隔线不改变偏好。
    override func mouseDragged(with event: NSEvent) {
        didDrag = true
        updateWidth(at: event)
    }

    /// 业务作用：拖动和松手沿用同一按下偏移及工作区坐标。
    /// 参数说明:
    /// - event: 当前拖动或释放事件。
    /// 返回：分隔线仍可见且属于该窗口时交付目标宽度。
    private func updateWidth(at event: NSEvent) {
        guard let grabOffset, let root = superview, !isHidden, event.windowNumber == window?.windowNumber
        else {
            return
        }
        onResize?(root.convert(event.locationInWindow, from: nil).x - root.bounds.minX - grabOffset)
    }

    /// 业务作用：释放指针后结束当前栏宽调整。
    /// 参数说明:
    /// - event: 拖动所属的主键释放事件。
    /// 返回：已拖动时采用实际松手位置，单击保留原宽度。
    override func mouseUp(with event: NSEvent) {
        if didDrag {
            updateWidth(at: event)
        }
        didDrag = false
        grabOffset = nil
    }

    /// 业务作用：展示方式变化后丢弃原分隔线坐标。
    /// 参数说明: 无。
    /// 返回：旧拖动失去调整布局的资格。
    override func viewDidHide() {
        super.viewDidHide()
        didDrag = false
        grabOffset = nil
    }
}
