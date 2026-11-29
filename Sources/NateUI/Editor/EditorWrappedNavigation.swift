import AppKit
import NateCore

struct WrappedCaretColumn {
    let x: CGFloat
    let downstream: Bool
}

struct EditorWrappedCaretRun {
    let documentID: UUID
    let revision: UInt64
    let selection: UUID
    let layout: UUID
    let columns: [UUID: WrappedCaretColumn]
    let downstreamHeads: Set<Int>
}

extension EditorView {
    /// 业务作用：绘制、焦点揭示和系统候选使用同一视觉行的活动端亲和性。
    /// 参数说明:
    /// - head: 当前视图提交正文中的活动端原字节。
    /// 返回：当前实测键盘移动在共享断点选择后继视觉行时为真。
    func prefersWrappedCaretDownstream(at head: Int) -> Bool {
        currentWrappedCaretRun?.downstreamHeads.contains(head) == true
    }

    /// 业务作用：只在同一文档、选择和视觉规则中保留纵向按键的原横坐标。
    /// 参数说明: 无。
    /// 返回：当前真实视图可继续使用的纵向导航来源。
    private var currentWrappedCaretRun: EditorWrappedCaretRun? {
        guard composition == nil, let wrappedCaretRun, wrappedCaretRun.documentID == document.id,
            wrappedCaretRun.revision == document.revision, wrappedCaretRun.selection == selectionGeneration,
            wrappedCaretRun.layout == wideTabLayout.geometryGeneration
        else {
            return nil
        }
        return wrappedCaretRun
    }

    /// 业务作用：普通分页、页边和矩形分页共用当前视口的实际可见跨度。
    /// 参数说明: 无。
    /// 返回：可用视口及一页的真实视觉行数与纵向距离，没有实际编辑视口时为空。
    func pageNavigationGeometry() -> (viewport: NSRect, rows: Int, distance: CGFloat)? {
        guard let viewport = enclosingScrollView?.contentView.bounds,
            viewport.height.isFinite, viewport.height > 0, lineHeight.isFinite, lineHeight > 0
        else {
            return nil
        }
        let rows = Int(min(4096, max(1, (viewport.height / lineHeight).rounded(.down) - 1)))
        return (viewport, rows, CGFloat(rows) * lineHeight)
    }

    /// 业务作用：只有完整选择已经发布才推进当前正文视口，保留实际横向位置。
    /// 参数说明:
    /// - distance: 用当前真实排版确认的带方向分页距离。
    /// 返回：在有效可滚动高度内沿纵向推进，原有横向滚动保持。
    func advancePageViewport(by distance: CGFloat) {
        guard distance.isFinite, let scroll = enclosingScrollView else {
            return
        }
        let clip = scroll.contentView
        let next = min(max(0, frame.height - clip.bounds.height), max(0, clip.bounds.minY + distance))
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: next))
        scroll.reflectScrolledClipView(clip)
    }

    /// 业务作用：分页从当前实际视口求步长，软换行及折叠使用当前相同视觉投影。
    /// 参数说明:
    /// - direction: 上一页为负，下一页为正。
    /// - extend: 为真时保留各原选择的固定端。
    /// - stoppingAtEdge: 主光标未到本屏边界时先移到当前页边为真。
    /// 返回：页面和全部选择成功移动时为真，缺少真实窗口或字形证据时原位停止。
    func movePage(direction: Int, extend: Bool, stoppingAtEdge: Bool = false) -> Bool {
        guard let page = pageNavigationGeometry()
        else {
            onStatus?("当前编辑视口还没有可用于分页的高度。")
            return false
        }
        if stoppingAtEdge {
            let edge = direction < 0 ? page.viewport.minY + 1 : page.viewport.minY + page.distance
            do {
                if let destination = try pageEdge(at: edge, direction: direction) {
                    return moveWrappedVertical(direction: direction, extend: extend, destination: destination)
                }
            }
            catch {
                onStatus?(error.localizedDescription)
                return false
            }
        }
        return moveWrappedVertical(
            direction: direction,
            extend: extend,
            steps: page.rows,
            pageDistance: page.distance
        )
    }

    /// 业务作用：先确认页边和主光标所在的真实视觉行，页边已经到达时允许连续翻页。
    /// 参数说明:
    /// - y: 当前视口实际页边的纵坐标。
    /// - direction: 向上页边为负，向下页边为正。
    /// 返回：本屏仍可到达的页边行；已在该方向的边缘时为空，缺少原生证据时抛错。
    private func pageEdge(at y: CGFloat, direction: Int) throws -> (line: Int, row: Int)? {
        let text = document.text
        guard let primary = primarySelection, let units = text.utf16Offset(byte: primary.head) else {
            throw NateError.invalidRange
        }
        let line = text.lineNumber(at: primary.head)
        let current = layoutLine(line)
        let local = min(current.characterCount, units - current.originUTF16)
        let edgeLine = projection.line(at: max(0, y - 8))
        let edge = layoutLine(edgeLine)
        // 页边必须具有完整可见几何，不能在占位行上重放导航或意外翻过当前范围。
        guard
            let activeRow = current.visualRow(
                containing: local,
                downstream: prefersWrappedCaretDownstream(at: primary.head)
            ), let edgeRow = edge.visualRow(at: y - projection.y(of: edgeLine) - 8)
        else {
            throw NateError.message(current.unavailableReason ?? edge.unavailableReason ?? "当前页边缺少真实排版。")
        }
        if direction < 0 ? (edgeLine, edgeRow) < (line, activeRow) : (edgeLine, edgeRow) > (line, activeRow) {
            return (edgeLine, edgeRow)
        }
        return nil
    }

    /// 业务作用：纵向导航先移动实际视觉行，再跨越当前折叠投影中的逻辑行。
    /// 参数说明:
    /// - direction: 上移为负，下移为正。
    /// - extend: 键盘选择扩展时保留所有原固定端。
    /// - steps: 本次请求的可见视觉行数。
    /// - pageDistance: 需要随正文视口滚动时提供已测页距。
    /// - destination: 先移动到当前页边时提供已证实的绝对视觉行。
    /// 返回：完整选择和亲和性一起发布；任一目标缺少排版或选择资格时保留所有原位置。
    func moveWrappedVertical(
        direction: Int,
        extend: Bool,
        steps: Int = 1,
        pageDistance: CGFloat? = nil,
        destination: (line: Int, row: Int)? = nil
    ) -> Bool {
        guard direction == -1 || direction == 1, (1...4096).contains(steps), let state = viewSelectionState,
            selectionStateRevision == document.revision
        else {
            return false
        }
        // 分页必须预留整组光标的视觉行证据，不能在途中耗尽预算并只发表部分选择。
        guard pageDistance == nil || state.entries.count <= 65_536 / steps else {
            onStatus?("分页的共同视觉行预算不足，原选择和视口保持不变。")
            return false
        }
        do {
            let snapshot = document.snapshot
            let preceding = currentWrappedCaretRun
            var selections: [TextSelection] = []
            var columns: [UUID: WrappedCaretColumn] = [:]
            var downstream: Set<Int> = []
            for entry in state.entries {
                let original = entry.selection
                let target = try wrappedCaretTarget(
                    from: original.head,
                    direction: direction,
                    steps: steps,
                    destination: destination,
                    preferred: preceding?.columns[entry.id],
                    text: snapshot.text
                )
                selections.append(
                    TextSelection(anchor: extend ? original.anchor : target.head, head: target.head)
                )
                columns[entry.id] = target.column
                if target.column.downstream {
                    downstream.insert(target.head)
                }
            }
            // 先确认整批几何及当前选区的合法性，失败时保留原选择和原活动端。
            let prepared = try state.acceptingGeometries(selections)
            try setSelectionState(prepared)
            wrappedCaretRun = EditorWrappedCaretRun(
                documentID: snapshot.id,
                revision: snapshot.revision,
                selection: selectionGeneration,
                layout: wideTabLayout.geometryGeneration,
                columns: columns,
                downstreamHeads: downstream
            )
            needsDisplay = true
            if let pageDistance {
                advancePageViewport(by: CGFloat(direction) * pageDistance)
            }
            revealSelection()
            onSelection?()
            return true
        }
        catch {
            onStatus?(error.localizedDescription)
            return false
        }
    }

    /// 业务作用：让短视觉行上的临时收束保留目标横坐标，后继较宽视觉行恢复真实列。
    /// 参数说明:
    /// - head: 当前选择活动端的原 UTF-8 字节。
    /// - direction: 已确认的纵向方向。
    /// - steps: 当前视图确认的视觉行步长。
    /// - destination: 当前页内移动时的原生绝对目标。
    /// - preferred: 前一次同来源移动的实际横坐标与亲和性。
    /// - text: 本轮全部光标共用的已提交正文。
    /// 返回：当前实际目标原字节及视觉端点；未确认时抛错并禁止发布部分选择。
    private func wrappedCaretTarget(
        from head: Int,
        direction: Int,
        steps: Int,
        destination: (line: Int, row: Int)?,
        preferred: WrappedCaretColumn?,
        text: PieceTree
    ) throws -> (head: Int, column: WrappedCaretColumn) {
        let physical = text.lineNumber(at: head)
        let current = layoutLine(physical)
        guard let units = text.utf16Offset(byte: head) else {
            throw NateError.invalidRange
        }
        let local = min(current.characterCount, units - current.originUTF16)
        let downstream = preferred?.downstream ?? false
        guard let visual = current.visualRow(containing: local, downstream: downstream) else {
            throw NateError.message(current.unavailableReason ?? "当前段落缺少实际视觉行。")
        }
        let x = preferred?.x ?? current.caret(at: local, downstream: downstream).minX
        if let reason = current.unavailableReason {
            throw NateError.message(reason)
        }
        var targetLine = destination?.line ?? physical
        var layout = targetLine == physical ? current : layoutLine(targetLine)
        var row = destination?.row ?? visual
        var remaining = destination == nil ? steps : 0
        while remaining > 0 {
            if let reason = layout.unavailableReason {
                throw NateError.message(reason)
            }
            let available = direction < 0 ? row : layout.visualRowCount - 1 - row
            if remaining <= available {
                row += direction * remaining
                break
            }
            let adjacent = projection.adjacentLine(to: targetLine, direction: direction)
            if adjacent == targetLine {
                if targetLine == physical, available == 0 {
                    return (head, WrappedCaretColumn(x: x, downstream: downstream))
                }
                row += direction * available
                break
            }
            remaining -= available + 1
            targetLine = adjacent
            layout = layoutLine(targetLine)
            row = direction < 0 ? layout.visualRowCount - 1 : 0
        }
        guard let target = layout.visualCaret(in: row, x: x) else {
            throw NateError.message(layout.unavailableReason ?? "相邻视觉行缺少实际插入位置。")
        }
        var targetUnits = layout.originUTF16 + target.offset
        while targetUnits > layout.originUTF16, text.byteOffset(utf16: targetUnits) == nil {
            targetUnits -= 1
        }
        guard let byte = text.byteOffset(utf16: targetUnits),
            layout.range.lower <= byte, byte <= layout.range.upper
        else {
            throw NateError.invalidRange
        }
        return (byte, WrappedCaretColumn(x: x, downstream: target.atLeadingEdge && byte < layout.range.upper))
    }
}
