import AppKit
import NateCore

extension EditorView {
    /// 业务作用：根据当前软换行投影移动到视觉行边缘，连续动作可继续到同一逻辑行端点。
    /// 参数说明:
    /// - atStart: 沿正文顺序取当前行起点时为真。
    /// - extend: 为真时保留所有原选择固定端。
    /// - continuesToLogicalEdge: 已在视觉边缘时继续到逻辑行端点。
    /// 返回：整批选择、活动端及其当前视觉亲和性一起发布；布局或边界无法确认时保留原位置。
    func moveWrappedLineEdge(atStart: Bool, extend: Bool, continuesToLogicalEdge: Bool) -> Bool {
        guard let state = viewSelectionState, selectionStateRevision == document.revision else {
            return false
        }
        if !wrapLines {
            return move(edge: atStart ? -1 : 1, extend: extend)
        }
        let snapshot = document.snapshot
        let preceding = currentWrappedCaretRun
        var selections: [TextSelection] = []
        var columns: [UUID: WrappedCaretColumn] = [:]
        var downstreamHeads: Set<Int> = []
        do {
            var graphemes = try GraphemeNavigation(text: snapshot.text)
            for entry in state.entries {
                let selection = entry.selection
                let line = snapshot.text.lineNumber(at: selection.head)
                let layout = layoutLine(line)
                let range = snapshot.text.lineRange(line, includeEnding: false)
                // 每个目标都必须落在当前原生行与完整字形内，任一证据失效时不发布其余选择。
                guard let units = snapshot.text.utf16Offset(byte: selection.head),
                    let row = layout.visualRow(
                        containing: units - layout.originUTF16,
                        downstream: preceding?.columns[entry.id]?.downstream ?? false
                    ),
                    let boundary = layout.visualBoundary(in: row, atStart: atStart),
                    let byte = snapshot.text.byteOffset(utf16: layout.originUTF16 + boundary),
                    range.lower <= byte, byte <= range.upper,
                    try graphemes.isBoundary(at: byte)
                else {
                    throw NateError.message(layout.unavailableReason ?? "当前视觉行缺少完整字形边缘。")
                }
                let useLogicalEdge = continuesToLogicalEdge && selection.head == byte
                let head = useLogicalEdge ? (atStart ? range.lower : range.upper) : byte
                let downstream = atStart && !useLogicalEdge && row > 0 && byte < range.upper
                guard let headUnits = snapshot.text.utf16Offset(byte: head) else {
                    throw NateError.invalidRange
                }
                let x = layout.caret(at: headUnits - layout.originUTF16, downstream: downstream).minX
                guard x.isFinite, layout.unavailableReason == nil else {
                    throw NateError.message(layout.unavailableReason ?? "当前视觉边缘缺少真实光标坐标。")
                }
                selections.append(TextSelection(anchor: extend ? selection.anchor : head, head: head))
                columns[entry.id] = WrappedCaretColumn(x: x, downstream: downstream)
                if downstream {
                    downstreamHeads.insert(head)
                }
            }
            let prepared = try state.usingShape(.stream).acceptingGeometries(selections)
            try setSelectionState(prepared)
            wrappedCaretRun = EditorWrappedCaretRun(
                documentID: snapshot.id,
                revision: snapshot.revision,
                selection: selectionGeneration,
                layout: wideTabLayout.geometryGeneration,
                columns: columns,
                downstreamHeads: downstreamHeads
            )
            return true
        }
        catch {
            onStatus?(error.localizedDescription)
            return false
        }
    }
}
