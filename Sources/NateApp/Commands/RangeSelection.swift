import Foundation
import NateCore
import NateUI

@MainActor
struct RangeSelectionAnchor {
    let documentID: UUID
    let revision: UInt64
    let focus: UUID
    let editing: UUID
    let position: Int

    /// 业务作用：将当前主光标固定为普通流选择的原字节起点，只持有身份及坐标。
    /// 参数说明:
    /// - editor: 发起命令的实际正文视图。
    /// 返回：完整起点和原文权限；缺少主光标或字节位置非法时拒绝。
    init(editor: EditorView) throws {
        guard let carets = editor.primarySelection else {
            throw NateError.invalidRange
        }
        position = try DocumentJump.byteOffset(carets.head).offset(in: editor.document.text)
        documentID = editor.document.id
        revision = editor.document.revision
        focus = editor.focusGeneration
        editing = editor.document.editingAuthorityGeneration
    }

    /// 业务作用：起点只属于原文档和一次连续焦点，切换、保护往返或重新绑定不能复活旧起点。
    /// 参数说明:
    /// - editor: 请求完成选择的实际视图。
    /// 返回：文档身份和两类控制代次仍完全一致时为真。
    func matches(_ editor: EditorView) -> Bool {
        editor.document.id == documentID && editor.focusGeneration == focus
            && editor.document.editingAuthorityGeneration == editing
    }

    /// 业务作用：经过实际正文变动时按完整修订链计算原起点，保留原字节和行尾边界。
    /// 参数说明:
    /// - editor: 仍持有起点的原编辑器。
    /// 返回：当前正文的实际起点；权限失效、映射过期或边界变化时失败。
    func mappedPosition(in editor: EditorView) throws -> Int {
        // 缺少完整修订链时，按旧数值猜测会把另一段文字当作用户原起点。
        guard matches(editor),
            let mapped = editor.document.mapSelections(
                [TextSelection(anchor: position, head: position)],
                from: revision
            )?.first
        else {
            throw NateError.message("选区起点已无法完整追踪，请重新标记。")
        }
        return try DocumentJump.byteOffset(mapped.head).offset(in: editor.document.text)
    }
}

extension ApplicationController {
    /// 业务作用：第一次固定主光标，第二次根据实际移动后的主光标提交完整普通选择。
    /// 参数说明: 无。
    /// 返回：只更新当前焦点视图的真实选区；已失效的起点不参与新的字节范围。
    func markOrCompleteRangeSelection() {
        // 输入候选及保护阶段仍持有原选择，新起点或终点都必须等正常正文焦点。
        guard let (_, window, editor) = quickFindContext(allowingStaleRectangle: true) else {
            return
        }
        let previous = rangeSelectionAnchor
        rangeSelectionAnchor = nil
        do {
            if let previous, previous.matches(editor) {
                if try completeRangeSelection(from: previous, in: editor) {
                    return
                }
                window.status.stringValue = "已取消当前选区起点。"
            }
            else {
                rangeSelectionAnchor = try RangeSelectionAnchor(editor: editor)
                window.status.stringValue = "已标记选区起点。移动光标后再次选择此命令。"
            }
        }
        catch {
            window.status.stringValue = error.localizedDescription
        }
    }

    /// 业务作用：只在原起点和当前主光标都可复验时发布一项带方向的普通流选择。
    /// 参数说明:
    /// - anchor: 原视图固定且仍可映射的选区起点。
    /// - editor: 当前接收完整结果的实际编辑视图。
    /// 返回：真实范围发布时为真；两点相同取消选择意图，失效或保护阶段不更新选区。
    func completeRangeSelection(from anchor: RangeSelectionAnchor, in editor: EditorView) throws -> Bool {
        let start = try anchor.mappedPosition(in: editor)
        guard let primary = editor.viewSelectionState?.primary else {
            throw NateError.invalidRange
        }
        let end = try DocumentJump.byteOffset(primary.selection.head).offset(in: editor.document.text)
        guard start != end else {
            return false
        }
        let selection = TextSelection(anchor: start, head: end)
        let state = try SelectionState(entries: [SelectionEntry(id: primary.id, selection: selection)])
        try editor.setSelectionState(state)
        editor.revealSelection(selection)
        editor.onSelection?()
        return true
    }
}
