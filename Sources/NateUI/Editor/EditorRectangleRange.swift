import NateCore

public struct RectangleCaretAnchor: Sendable {
    fileprivate let virtualColumn: Int
    fileprivate let visualEdge: (x: Double, layout: RectangleLayoutContext)?
}

extension EditorView {
    /// 业务作用：固定主光标的矩形边缘，已存在的矩形可保留真实 Tab 内的横坐标。
    /// 参数说明: 无。
    /// 返回：映射原字节时所需的虚拟列；已验证矩形另保留完整原生布局及活动边缘。
    public func captureRectangleCaret() throws -> RectangleCaretAnchor {
        guard let state = viewSelectionState else {
            throw NateError.invalidRange
        }
        let source = state.primary.selection
        if case .rectangle(let shape) = state.shape {
            try requireCurrentRectangleLayout()
            guard let layout = shape.layoutContext else {
                throw NateError.invalidRange
            }
            return RectangleCaretAnchor(
                virtualColumn: source.virtualColumn,
                visualEdge: (shape.headX, layout)
            )
        }
        _ = try rectangleRangeCaretX(at: source.head, virtual: source.virtualColumn)
        return RectangleCaretAnchor(virtualColumn: source.virtualColumn, visualEdge: nil)
    }

    /// 业务作用：使用已映射起点与当前主光标建立完整矩形，并沿用现有 Tab、折叠和虚拟列投影。
    /// 参数说明:
    /// - position: 经完整修订链确认的固定字节。
    /// - anchor: 固定端被确认时的虚拟列或真实 Tab 内边缘。
    /// - sourceRevision: 原精确像素所属正文修订。
    /// 返回：完整选择发布为真；同一列位和行视作取消；证据缺失或范围非法时失败。
    public func completeRectangleRange(
        from position: Int,
        anchor: RectangleCaretAnchor,
        sourceRevision: UInt64
    ) throws -> Bool {
        guard let head = primarySelection?.head else {
            throw NateError.invalidRange
        }
        let current = try captureRectangleCaret()
        let startRow = document.text.lineNumber(at: position)
        let headRow = document.text.lineNumber(at: head)
        // 固定端在隐藏范围内时无法交付完整轴向，不能换成旁边的可见行。
        guard !hiddenLines.contains(startRow), !hiddenLines.contains(headRow) else {
            throw NateError.message("矩形端点所在物理行已隐藏，请先显示该行。")
        }
        let startX: Double
        if let edge = anchor.visualEdge {
            // 已存在矩形的 Tab 内像素依赖原文和真实布局，旧边缘无法安全映射到另一份几何。
            guard sourceRevision == document.revision, edge.layout == currentRectangleLayoutContext else {
                throw NateError.message("原矩形边缘的正文或布局已改变，请重新标记起点。")
            }
            startX = edge.x
        }
        else {
            startX = try rectangleRangeCaretX(at: position, virtual: anchor.virtualColumn)
        }
        let headX =
            try current.visualEdge?.x ?? rectangleRangeCaretX(at: head, virtual: current.virtualColumn)
        guard startRow != headRow || abs(startX - headX) >= 0.5 else {
            return false
        }
        guard setVisualRectangle(anchorRow: startRow, headRow: headRow, anchorX: startX, headX: headX) else {
            throw NateError.message("当前端点无法准备完整矩形选区。")
        }
        refresh(reveal: true)
        onSelection?()
        return true
    }

    /// 业务作用：普通字节端点必须能在其物理行的矩形参考基线上取得真实列位。
    /// 参数说明:
    /// - position: 当前正文的原字节端点。
    /// - virtual: 行尾之后的虚拟空格数。
    /// 返回：可交给现有矩形投影的真实横坐标；无法映回端点、跨软换行片段或虚拟列失效时失败。
    private func rectangleRangeCaretX(at position: Int, virtual: Int) throws -> Double {
        let row = document.text.lineNumber(at: position)
        let body = document.text.lineRange(row, includeEnding: false)
        guard body.lower <= position, position <= body.upper, virtual == 0 || position == body.upper else {
            throw NateError.invalidRange
        }
        let x = try rectangleCaretX(at: position, virtual: virtual)
        // 软换行后不同视觉片段可有相同横坐标，只有能回到原字节的列能成为固定或活动端点。
        guard try rectangleHit(row: row, x: x) == position else {
            throw NateError.message("当前光标所在视觉片段无法确定同一矩形列，请重新选择端点。")
        }
        return x
    }
}
