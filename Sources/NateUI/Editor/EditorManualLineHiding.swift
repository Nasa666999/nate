import AppKit
import NateCore

@MainActor
struct EditorManualLineHiding {
    private var revision: UInt64?
    private var anchors: [TextSelection] = []
    private(set) var rows = HiddenLineRanges()

    /// 业务作用：只通过同一视图的连续正文修订定位此前隐藏的范围。
    /// 参数说明:
    /// - document: 当前视图当前文档及它已经确认的位置变更链。
    /// 返回：沿原字节锚点重建实际物理行，源证据不足时撤回过期的隐藏范围。
    mutating func synchronize(_ document: DocumentBuffer) {
        guard let revision, revision != document.revision else {
            return
        }
        // 缺失修订链或原区间已删除时恢复对应行，旧行号不能继续盖住另一份正文。
        guard let mapped = document.mapSelections(anchors, from: revision) else {
            self = Self()
            return
        }
        let tree = document.text
        let ranges = mapped.compactMap { selection -> Range<Int>? in
            guard selection.anchor < selection.head, tree.isBoundary(selection.anchor),
                tree.isBoundary(selection.head)
            else {
                return nil
            }
            return tree.lineNumber(at: selection.anchor)..<(tree.lineNumber(at: selection.head - 1) + 1)
        }
        replace(with: ranges, document: document)
    }

    /// 业务作用：合并同一视图手动隐藏的真实行，首尾保留可定位的边栏和还原入口。
    /// 参数说明:
    /// - ranges: 已映射至当前真实正文的候选半开行范围。
    /// - document: 保存原始行边界及当前修订的实际文档。
    /// 返回：提交合并区间及可用于后续修订的原字节锚点，正文不参与视图状态写入。
    mutating func replace(with ranges: [Range<Int>], document: DocumentBuffer) {
        let tree = document.text
        let last = max(1, tree.lineCount - 1)
        rows = HiddenLineRanges(
            ranges.map {
                min(last, max(1, $0.lowerBound))..<min(last, max(1, $0.upperBound))
            }
        )
        anchors = rows.ranges.map {
            TextSelection(anchor: tree.lineStart($0.lowerBound), head: tree.lineStart($0.upperBound))
        }
        revision = anchors.isEmpty ? nil : document.revision
    }
}

extension EditorView {
    /// 业务作用：菜单仅在当前视图存在可隐藏的物理行时开放命令。
    /// 参数说明: 无。
    /// 返回：存在真实可隐藏的非边界行并且可以安全变更视图时为真。
    public var canHideSelectedLines: Bool {
        composition == nil && !document.isEditingSuspended && viewSelectionState != nil
            && !selectedInteriorLines.isEmpty
    }

    /// 业务作用：恢复命令只向当前视图已经手动隐藏的实际范围开放。
    /// 参数说明: 无。
    /// 返回：当前视图可恢复手动隐藏状态时为真。
    public var hasManuallyHiddenLines: Bool {
        composition == nil && !document.isEditingSuspended && !manualLineHiding.rows.isEmpty
    }

    /// 业务作用：从当前稳定选择取得完整物理行，首尾作为固定恢复入口保留。
    /// 参数说明: 无。
    /// 返回：当前文档所选的内部物理行，软换行及虚拟列不扩展范围。
    private var selectedInteriorLines: [Range<Int>] {
        let tree = document.text
        let last = tree.lineCount - 1
        guard last > 1 else {
            return []
        }
        return viewSelections.compactMap { selection in
            let start = max(1, tree.lineNumber(at: selection.range.lower))
            let end = min(last, tree.lineNumber(at: selection.range.upper) + 1)
            return start < end ? start..<end : nil
        }
    }

    /// 业务作用：手动隐藏所选内部物理行，将被遮住的输入光标移至最近可见行。
    /// 参数说明: 无。
    /// 返回：隐藏范围和完整选择准备后一起发布，失败时保留原范围、选择和正文。
    public func hideSelectedLines() {
        guard canHideSelectedLines, let original = viewSelectionState,
            selectionStateRevision == document.revision
        else {
            return
        }
        var next = manualLineHiding
        next.synchronize(document)
        next.replace(with: next.rows.ranges + selectedInteriorLines, document: document)
        // 手动范围与当前折叠均可能遮住邻行，先确认所有新光标有一个实际可见位置。
        let hidden = HiddenLineRanges(hiddenLines.ranges + next.rows.ranges)
        let tree = document.text
        let selections = original.selections.map { selection in
            let line = tree.lineNumber(at: selection.head)
            if hidden.contains(line)
                || hidden.contains(tree.lineNumber(at: selection.anchor))
                || !selection.range.isEmpty
                    && next.rows.count(before: tree.lineNumber(at: selection.range.upper) + 1)
                        > next.rows.count(before: tree.lineNumber(at: selection.range.lower))
            {
                let visible = hidden.visibleAfterOrAt(line, count: tree.lineCount)
                let at = tree.lineStart(visible)
                return TextSelection(anchor: at, head: at)
            }
            return selection
        }
        do {
            try setSelectionState(original.acceptingGeometries(selections))
            manualLineHiding = next
            let anchor = viewportAnchor()
            refresh()
            restoreViewportAnchor(anchor)
            onSelection?()
        }
        catch {
            onStatus?(error.localizedDescription)
        }
    }

    /// 业务作用：清除当前视图的手动隐藏范围，既有语言折叠继续参与真实视觉投影。
    /// 参数说明: 无。
    /// 返回：恢复可见物理行和原视口锚点，不改变正文、撤销历史或其它克隆。
    public func showManuallyHiddenLines() {
        guard hasManuallyHiddenLines else {
            return
        }
        let anchor = viewportAnchor()
        manualLineHiding = EditorManualLineHiding()
        refresh()
        restoreViewportAnchor(anchor)
    }

    /// 业务作用：从真实边栏标记恢复相邻的手动隐藏范围。
    /// 参数说明:
    /// - line: 点击标记所在的可见行。
    /// 返回：实际恢复一段时为真；没有对应范围或处于保护期间时不移交隐藏状态。
    func showManuallyHiddenLines(adjacentTo line: Int) -> Bool {
        guard hasManuallyHiddenLines, let range = manualLineHiding.rows.adjacentRange(to: line) else {
            return false
        }
        let anchor = viewportAnchor()
        let remaining = manualLineHiding.rows.ranges.filter { $0 != range }
        manualLineHiding.replace(with: remaining, document: document)
        refresh()
        restoreViewportAnchor(anchor)
        return true
    }

    /// 业务作用：手动隐藏范围在相邻可见行提供独立恢复标记。
    /// 参数说明:
    /// - line: 当前正在呈现的可见逻辑行。
    /// 返回：有可恢复范围时绘制实际边栏图形；输入法候选期间暂不显示。
    func drawManualLineHidingMarker(line: Int) {
        guard composition == nil, manualLineHiding.rows.adjacentRange(to: line) != nil else {
            return
        }
        let x = visibleRect.minX + 12
        let y = projection.y(of: line) + 14
        themeColor(.foldMarker, fallback: .secondaryLabelColor).setStroke()
        let marker = NSBezierPath()
        marker.move(to: NSPoint(x: x, y: y))
        marker.line(to: NSPoint(x: x + 5, y: y))
        marker.move(to: NSPoint(x: x, y: y + 3))
        marker.line(to: NSPoint(x: x + 5, y: y + 3))
        marker.stroke()
    }

    /// 业务作用：跳转及真实搜索命中可以恢复挡住所选原文的手动隐藏区。
    /// 参数说明:
    /// - selection: 当前明确导航所要呈现的完整选择。
    /// 返回：实际恢复相交的手动区间时为真，其它手动区间和全部语法折叠不变。
    func revealManuallyHiddenLines(for selection: TextSelection) -> Bool {
        manualLineHiding.synchronize(document)
        let previous = manualLineHiding.rows.ranges
        guard !previous.isEmpty else {
            return false
        }
        let tree = document.text
        let first = tree.lineNumber(at: selection.range.lower)
        let last = tree.lineNumber(at: selection.range.upper)
        let remaining = previous.filter { $0.upperBound <= first || $0.lowerBound > last }
        guard remaining.count != previous.count else {
            return false
        }
        manualLineHiding.replace(with: remaining, document: document)
        return true
    }
}
