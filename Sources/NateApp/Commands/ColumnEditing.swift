import AppKit
import NateCore
import NateUI

typealias ColumnInsertionResult = (proof: MacroPlaybackProof, generation: UUID)

@MainActor
final class ColumnEditingRuntime {
    var generation = UUID()
    var task: Task<ColumnInsertionResult?, Never>?
    var lastValue: ColumnInsertionValue?

    /// 业务作用：列编辑保留独立取消身份和上次明确参数，表单本身不授予正文发布权。
    /// 参数说明: 无。
    /// 返回：尚无正文发布权的初始运行状态。
    init() {}
}

extension ApplicationController {
    /// 业务作用：显示实际范围和完整数字格式，模态选择不能沿原光标的旧正文直接提交。
    /// 参数说明: 无。
    /// 返回：用户确认且原文档和选区仍有效后启动完整列编辑，取消保留正文与历史。
    func columnEditor() {
        guard columnEditing.task == nil, let (document, window, editor) = quickFindContext(),
            !document.buffer.isReadOnly
        else {
            return
        }
        let original = editor.viewSelections, selection = editor.selectionGeneration
        let tabGeneration = editor.tabSettingsGeneration
        let editing = document.buffer.editingAuthorityGeneration
        let authority = SearchDocumentAuthority(document)
        let input = SearchRequestInput(findWindow)
        let scope: String
        if original.count == 1, let selected = original.first, selected.range.isEmpty {
            let first = document.buffer.text.lineNumber(at: selected.head)
            scope =
                "范围：第 \(first + 1) 行当前字素列至末行，共 \(document.buffer.text.lineCount - first) 行。"
                + "\n每个完整字形簇计一列，Tab 按 \(editor.tabSettings.width) 列停靠；短行补空格，Tab 内部按原停靠宽度拆分。"
        }
        else {
            scope = "范围：\(original.count) 个明确选区，按文档从上到下替换；交叠目标归并，虚拟列仅在插入时补空白。"
        }
        guard let value = ColumnEditorDialog.choose(scope: scope, initial: columnEditing.lastValue) else {
            return
        }
        // 原表单确认只属于原实例与原选区，期间的编辑或查找条件往返不能沿同名标签继续提交。
        guard let (current, currentWindow, currentEditor) = quickFindContext(),
            current === document, currentWindow === window, currentEditor === editor,
            authority.matches(document), document.buffer.editingAuthorityGeneration == editing,
            editor.selectionGeneration == selection,
            editor.tabSettingsGeneration == tabGeneration,
            editor.viewSelections == original, input.matches(findWindow)
        else {
            window.status.stringValue = "表单等待期间正文、选区、Tab 规则或输入已改变，请重新打开列编辑器。"
            return
        }
        performColumnInsertion(value)
    }

    /// 业务作用：撤销尚未发布的列事务，新光标和退出保护不能被迟到的数字计划覆盖。
    /// 参数说明: 无。
    /// 返回：先收回请求身份再取消准备；原正文、选区和历史保持原状。
    func cancelColumnInsertion() {
        columnEditing.generation = UUID()
        columnEditing.task?.cancel()
        columnEditing.task = nil
    }

    /// 业务作用：宏使用归档中的列编辑参数和当前选区，完整事务发布后才继续。
    /// 参数说明:
    /// - value: 固定文字或全部数字生成参数。
    /// 返回：正文或选区实际更新且发布证据仍有效时为真，取消、失权或没有进展时为假。
    func playColumnInsertion(_ value: ColumnInsertionValue) async -> Bool {
        guard !Task.isCancelled, let pending = performColumnInsertion(value, rememberFormValue: false) else {
            return false
        }
        // 停止宏只撤销它自己的计划，后来由用户明确启动的列编辑仍有独立任务。
        let result = await withTaskCancellationHandler(
            operation: {
                await pending.value
            },
            onCancel: {
                pending.cancel()
            }
        )
        // 文本提交到宏接续之间仍可能发生新操作，下一项只能使用本次列编辑发布的证据。
        guard let result, columnEditing.generation == result.generation else {
            return false
        }
        return result.proof.matches(self)
    }

    /// 业务作用：后台完整生成目标、数字、空白和正文，全部证据仍有效时一次发布列编辑。
    /// 参数说明:
    /// - value: 用户明确确认的完整固定文字或数字格式。
    /// - rememberFormValue: 原生表单确认后更新默认值；宏使用归档参数而不改默认值。
    /// 返回：追踪完整事务及实际选区的任务；取消、过期、只读或容量不足不提交部分目标。
    @discardableResult
    func performColumnInsertion(
        _ value: ColumnInsertionValue,
        rememberFormValue: Bool = true
    ) -> Task<ColumnInsertionResult?, Never>? {
        guard let (document, window, editor) = quickFindContext(), !document.buffer.isReadOnly else {
            return nil
        }
        cancelColumnInsertion()
        cancelMultipleSelection()
        cancelHistoryAction()
        cancelLineSort()
        cancelQuickFind()
        let runtime = columnEditing
        if rememberFormValue {
            runtime.lastValue = value
        }
        let recording = macroRecording && !macroPlaying ? macroRecordingGeneration : nil
        let request = runtime.generation
        let snapshot = document.buffer.snapshot, selections = editor.viewSelections
        let original = editor.viewSelectionState
        let selection = editor.selectionGeneration, focus = editor.focusGeneration
        let tabWidth = editor.tabSettings.width, tabGeneration = editor.tabSettingsGeneration
        let movement = searchNavigationGeneration, query = queryGeneration
        let input = SearchRequestInput(findWindow)
        let authority = SearchDocumentAuthority(document)
        let editing = document.buffer.editingAuthorityGeneration
        let current: @MainActor () -> Bool = {
            [weak self, weak window, weak editor] in
            guard let self, let window, let editor, !Task.isCancelled,
                self.columnEditing.generation == request,
                let (source, currentWindow, currentEditor) = self.quickFindContext(),
                source === document, currentWindow === window, currentEditor === editor,
                authority.matches(source), !source.buffer.isReadOnly,
                source.buffer.editingAuthorityGeneration == editing,
                editor.selectionGeneration == selection, editor.viewSelections == selections,
                editor.tabSettingsGeneration == tabGeneration,
                editor.focusGeneration == focus, self.searchNavigationGeneration == movement,
                self.queryGeneration == query, input.matches(self.findWindow)
            else {
                return false
            }
            return true
        }
        let task = Task { () -> ColumnInsertionResult? in
            defer {
                if runtime.generation == request {
                    runtime.task = nil
                }
            }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try PreparedColumnInsertion(
                        snapshot: snapshot,
                        selections: selections,
                        value: value,
                        tabWidth: tabWidth
                    )
                }
                let plan = try await withTaskCancellationHandler(
                    operation: {
                        try await worker.value
                    },
                    onCancel: {
                        worker.cancel()
                    }
                )
                // 只在完整计划和原调用上下文同时成立后发布，不能先写前几行再复验剩余目标。
                guard current() else {
                    return nil
                }
                let changed = try document.buffer.commit(plan.transaction)
                editor.refresh()
                if changed {
                    // 已提交的计划先退出准备状态，再撤销其它使用旧修订的任务。
                    runtime.task = nil
                    self.didEdit()
                }
                guard changed || editor.viewSelectionState != original else {
                    window.status.stringValue = "列编辑未改变正文或选区。"
                    return nil
                }
                // 迟到的实际操作只能属于它启动时的录制，已结束的录制不能重新取得动作。
                if let recording, self.macroRecordingGeneration == recording {
                    self.appendRecordedMacroAction(.columnInsertion(value))
                }
                window.status.stringValue = "列编辑已完成，共 \(plan.count) 个目标。"
                return (
                    proof: MacroPlaybackProof(document: document, window: window, editor: editor),
                    generation: runtime.generation
                )
            }
            catch {
                if current() {
                    window.status.stringValue = error.localizedDescription
                }
                return nil
            }
        }
        runtime.task = task
        window.status.stringValue = "正在准备完整列编辑，可从编辑菜单取消…"
        return task
    }
}
