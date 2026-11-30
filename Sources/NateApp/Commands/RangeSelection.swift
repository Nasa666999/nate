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
    let recording: UUID?
    let rectangle: RectangleCaretAnchor?

    /// 业务作用：固定当前主光标的原字节并按所选模式保留矩形边缘证据。
    /// 参数说明:
    /// - editor: 发起命令的实际正文视图。
    /// - recording: 原生起点所属的临时录制代次，普通使用及播放时为空。
    /// - rectangular: 是否取当前视图的精确视觉列证据。
    /// 返回：完整起点和原文权限；缺少主光标或字节位置非法时拒绝。
    init(editor: EditorView, recording: UUID? = nil, rectangular: Bool = false) throws {
        guard let carets = editor.primarySelection else {
            throw NateError.invalidRange
        }
        position = try DocumentJump.byteOffset(carets.head).offset(in: editor.document.text)
        documentID = editor.document.id
        revision = editor.document.revision
        focus = editor.focusGeneration
        editing = editor.document.editingAuthorityGeneration
        self.recording = recording
        rectangle = rectangular ? try editor.captureRectangleCaret() : nil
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
    /// 业务作用：第一次固定主光标，第二次根据实际移动后的主光标提交所选模式的完整范围。
    /// 参数说明:
    /// - rectangular: 按原生横坐标建立矩形时为真。
    /// 返回：只更新当前焦点视图的真实选区；已失效的起点不参与新的字节范围。
    func markOrCompleteRangeSelection(rectangular: Bool = false) {
        // 输入候选及保护阶段仍持有原选择，新起点或终点都必须等正常正文焦点。
        guard let (_, window, editor) = quickFindContext(allowingStaleRectangle: !rectangular) else {
            return
        }
        let previous = rangeSelectionAnchor
        rangeSelectionAnchor = nil
        do {
            if let previous, previous.matches(editor), (previous.rectangle != nil) == rectangular {
                let completed = try completeRangeSelection(from: previous, in: editor)
                let command = RangeSelectionCommand(
                    phase: completed ? .complete : .cancel,
                    rectangular: rectangular
                )
                recordRangeSelection(command, anchor: previous)
                if !completed {
                    window.status.stringValue = "已取消当前选区起点。"
                }
            }
            else {
                let recording = macroRecording && !macroPlaying ? macroRecordingGeneration : nil
                rangeSelectionAnchor = try RangeSelectionAnchor(
                    editor: editor,
                    recording: recording,
                    rectangular: rectangular
                )
                let command = RangeSelectionCommand(phase: .mark, rectangular: rectangular)
                appendRecordedMacroAction(.command(command.rawValue))
                window.status.stringValue =
                    rectangular
                    ? "已标记矩形起点。移动光标后再次选择此命令。"
                    : "已标记选区起点。移动光标后再次选择此命令。"
            }
        }
        catch {
            window.status.stringValue = error.localizedDescription
        }
    }

    /// 业务作用：只有本次录制已建立的起点能生成完成或取消动作，旧手动位置不能进入归档。
    /// 参数说明:
    /// - command: 实际完成的选择或取消动作。
    /// - anchor: 原生菜单本次实际消费的起点。
    /// 返回：同一录制追加真实动作；使用早于录制的起点时提示该动作未录制。
    private func recordRangeSelection(_ command: RangeSelectionCommand, anchor: RangeSelectionAnchor) {
        guard macroRecording, !macroPlaying else {
            return
        }
        // 归档没有旧起点的建立证据，补录当前终点不能替代用户实际选择。
        guard anchor.recording == macroRecordingGeneration else {
            let id = command.rectangular ? "beginEndRectangleSelection" : "beginEndSelection"
            let title = command.rectangular ? "使用录制前的矩形起点" : "使用录制前的选区起点"
            macroRecorder.noteSkipped(id, title: title)
            refreshUI()
            refreshMacroLibraryPresentation()
            return
        }
        appendRecordedMacroAction(.command(command.rawValue))
    }

    /// 业务作用：一轮宏使用自己的起点，真实菜单正在保留的手动起点不进入播放过程。
    /// 参数说明:
    /// - command: 归档顺序中的固定、完成或取消意图。
    /// - editor: 持有当前宏上下文的原实际编辑焦点。
    /// - anchor: 本轮宏自己的临时起点，使用后释放。
    /// 返回：实际标记、完成或取消时为真；空范围、缺失起点、失效或映射失败时停止后续宏。
    func playRangeSelection(
        _ command: RangeSelectionCommand,
        in editor: EditorView,
        anchor: inout RangeSelectionAnchor?
    ) -> Bool {
        do {
            if command.phase == .mark {
                anchor = try RangeSelectionAnchor(editor: editor, rectangular: command.rectangular)
                return true
            }
            // 完成和取消只消耗这一轮实际建立的同模式起点，普通字节不能授权矩形边缘。
            guard let previous = anchor, previous.matches(editor),
                (previous.rectangle != nil) == command.rectangular
            else {
                throw NateError.message("当前宏没有可用的选区起点。")
            }
            anchor = nil
            if command.phase == .complete, try !completeRangeSelection(from: previous, in: editor) {
                throw NateError.message("选区起点与终点重合。")
            }
            return true
        }
        catch {
            mainWindow?.status.stringValue = "宏已停止：" + error.localizedDescription
            return false
        }
    }

    /// 业务作用：按起点模式发布带方向的普通选择或完整矩形，原起点与当前主光标都必须可复验。
    /// 参数说明:
    /// - anchor: 原视图固定且仍可映射的选区起点。
    /// - editor: 当前接收完整结果的实际编辑视图。
    /// 返回：真实范围发布时为真；两点相同取消选择意图，失效或保护阶段不更新选区。
    func completeRangeSelection(from anchor: RangeSelectionAnchor, in editor: EditorView) throws -> Bool {
        let start = try anchor.mappedPosition(in: editor)
        if let rectangle = anchor.rectangle {
            return try editor.completeRectangleRange(
                from: start,
                anchor: rectangle,
                sourceRevision: anchor.revision
            )
        }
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
