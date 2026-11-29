import AppKit
import NateCore

extension EditorView {
    /// 业务作用：菜单按真实编辑视图的完整选择启用矩形扩展，只读仍可选择，候选和保护期间不改变目标。
    /// 参数说明: 无。
    /// 返回：当前单选择或明确矩形可扩展时为真，普通多选不猜测成矩形。
    public var canExtendRectangle: Bool {
        guard composition == nil, !document.isEditingSuspended,
            selectionStateRevision == document.revision, let viewSelectionState
        else {
            return false
        }
        if case .rectangle = viewSelectionState.shape {
            return true
        }
        return viewSelectionState.entries.count == 1
    }

    /// 业务作用：沿当前视图的真实列、可见物理行或视口分页延伸矩形，保留原有固定轴。
    /// 参数说明:
    /// - horizontal: 向左为负，向右为正；一次仅允许一个单位。
    /// - vertical: 向上为负，向下为正；与横向不能同时指定。
    /// - byPage: 垂直模式按当前实际视口求目标物理行时为真。
    /// 返回：完整选择交付为真。正文与撤销历史保持；失败时保留原选择和视口。
    @discardableResult
    public func extendRectangle(horizontal: Int = 0, vertical: Int = 0, byPage: Bool = false) -> Bool {
        guard canExtendRectangle, (-1...1).contains(horizontal), (-1...1).contains(vertical),
            abs(horizontal) + abs(vertical) == 1, !byPage || vertical != 0,
            let state = viewSelectionState
        else {
            onStatus?("矩形扩展需要单选择或现存矩形，并先结束候选与编辑保护。")
            return false
        }
        let pageDistance = byPage ? pageNavigationGeometry()?.distance : nil
        guard !byPage || pageDistance != nil else {
            onStatus?("当前编辑视口还没有可用于矩形分页的高度。")
            return false
        }
        completionPanel?.hide()
        let fixed: SelectionEntry
        let active: SelectionEntry
        let fixedX: Double
        var activeX: Double
        if case .rectangle(let shape) = state.shape {
            let byID = Dictionary(
                uniqueKeysWithValues: state.entries.map {
                    ($0.id, $0)
                }
            )
            let fallback =
                state.primaryID == state.entries.first?.id
                ? state.entries.last ?? state.primary : state.entries.first ?? state.primary
            fixed =
                shape.anchorID.flatMap {
                    byID[$0]
                } ?? fallback
            active =
                shape.headID.flatMap {
                    byID[$0]
                } ?? state.primary
            fixedX = shape.anchorX
            activeX = shape.headX
        }
        else {
            fixed = state.primary
            active = state.primary
            do {
                fixedX = try rectangleCaretX(
                    at: fixed.selection.anchor,
                    virtual: fixed.selection.virtualColumn
                )
                activeX = try rectangleCaretX(
                    at: active.selection.head,
                    virtual: active.selection.virtualColumn
                )
            }
            catch {
                onStatus?(error.localizedDescription)
                return false
            }
        }
        let anchorRow = document.text.lineNumber(at: fixed.selection.anchor)
        var headRow = document.text.lineNumber(at: active.selection.head)
        if let pageDistance {
            let layout = layoutLine(headRow)
            guard let units = document.text.utf16Offset(byte: active.selection.head) else {
                return false
            }
            let local = min(layout.characterCount, units - layout.originUTF16)
            let caret = layout.caret(
                at: local,
                downstream: prefersWrappedCaretDownstream(at: active.selection.head)
            )
            // 用真实光标与当前页距定位物理行，软换行内部的位置不能冒充新物理行。
            if let reason = layout.unavailableReason {
                onStatus?(reason)
                return false
            }
            let y = projection.y(of: headRow) + caret.midY + CGFloat(vertical) * pageDistance
            headRow = projection.line(at: max(0, y))
        }
        else if vertical != 0 {
            headRow = projection.adjacentLine(to: headRow, direction: vertical)
        }
        else {
            activeX = max(
                0,
                activeX + Double(horizontal) * rectangleColumnWidth(at: active.selection.head)
            )
        }
        guard setVisualRectangle(anchorRow: anchorRow, headRow: headRow, anchorX: fixedX, headX: activeX)
        else {
            return false
        }
        if let pageDistance {
            advancePageViewport(by: CGFloat(vertical) * pageDistance)
        }
        refresh(reveal: true)
        onSelection?()
        return true
    }
}
