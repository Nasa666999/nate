import AppKit
import NateCore
import NateSearch
import NateUI

@MainActor
final class MultipleSelectionRuntime {
    var generation = UUID()
    var task: Task<MultipleSelectionSession?, Never>?
    var options = MultipleSelectionOptions()
    var defaults: UserDefaults?
    var failure: String?
    var session: MultipleSelectionSession?

    /// 业务作用：匹配多选使用独立请求和偏好，不占用完整查找的查询或历史。
    /// 参数说明: 无。
    /// 返回：默认条件与尚未取得原文序列的初始运行状态。
    init() {}
}

@MainActor
final class MultipleSelectionSession {
    private weak var document: WorkspaceDocument?
    private weak var editor: EditorView?
    private let revision: UInt64
    private let documentSelection: UUID
    private let selection: UUID
    private let focus: UUID
    let query: String
    let publication: UUID

    /// 业务作用：连续追加保留最初完整表达式，Unicode 折叠后不同长度的命中不会改写下一轮查询。
    /// 参数说明:
    /// - document: 本次多选所属的真实文档。
    /// - editor: 持有这些选区的实际视图。
    /// - query: 最初完整选词或选中文本。
    /// - publication: 本次完成选区通知后的多选请求代次。
    /// 返回：不持有正文树的轻量序列证据。
    init(document: WorkspaceDocument, editor: EditorView, query: String, publication: UUID) {
        self.document = document
        self.editor = editor
        revision = document.buffer.revision
        documentSelection = document.buffer.selectionGeneration
        selection = editor.selectionGeneration
        focus = editor.focusGeneration
        self.query = query
        self.publication = publication
    }

    /// 业务作用：用户改选、换视图、离开焦点或修改正文后，旧表达式不再自动解释新选择。
    /// 参数说明:
    /// - candidate: 当前实际文档。
    /// - view: 当前实际编辑视图。
    /// 返回：真实实例、正文修订、选区和焦点身份均未改变时为真。
    func matches(_ candidate: WorkspaceDocument, view: EditorView) -> Bool {
        candidate === document && view === editor && candidate.buffer.revision == revision
            && candidate.buffer.selectionGeneration == documentSelection
            && view.selectionGeneration == selection && view.focusGeneration == focus
    }
}

extension ApplicationController {
    /// 业务作用：撤销匹配多选的发布资格，用户新光标不能被后台旧选择覆盖。
    /// 参数说明:
    /// - clearSession: 是否同时结束连续多选原文序列，新的同序列请求可保留它。
    /// 返回：先撤销身份再取消计算；取消不会更改正文、查找条件或现有选区。
    func cancelMultipleSelection(clearSession: Bool = true) {
        multipleSelection.generation = UUID()
        multipleSelection.task?.cancel()
        multipleSelection.task = nil
        if clearSession {
            multipleSelection.session = nil
        }
    }

    /// 业务作用：从原生菜单执行匹配多选，实际改变选区后才记录对应的宏动作。
    /// 参数说明:
    /// - command: 用户明确发出的全部、追加、跳过或撤回动作。
    /// 返回：撤回同步更新；匹配在后台准备，不改正文或查找历史。
    func selectMatches(_ command: MatchSelectionCommand) {
        if command == .removeLast {
            if removeLastMatchSelection() {
                appendRecordedMacroAction(.command(command.rawValue))
            }
            return
        }
        _ = requestMatchSelection(command)
    }

    /// 业务作用：宏沿原生多选命令使用当前正文和匹配条件，实际选区改变后才允许后续动作。
    /// 参数说明:
    /// - command: 归档中的稳定多选动作。
    /// 返回：实际改变选区时为真，无变化、取消、过期或准备失败时为假。
    func playMatchSelection(_ command: MatchSelectionCommand) async -> Bool {
        guard !Task.isCancelled else {
            return false
        }
        if command == .removeLast {
            return removeLastMatchSelection()
        }
        guard let pending = requestMatchSelection(command) else {
            return false
        }
        // 取消播放只撤销同一请求，随后接管选区的菜单动作继续持有自己的任务。
        let published = await withTaskCancellationHandler(
            operation: {
                await pending.value
            },
            onCancel: {
                pending.cancel()
            }
        )
        // 唤回宏之前可能又发生用户选择，下一步只接受这次实际发布的选区。
        guard let published, !Task.isCancelled, multipleSelection.generation == published.publication,
            multipleSelection.session === published,
            let (document, _, editor) = quickFindContext()
        else {
            return false
        }
        return published.matches(document, view: editor)
    }

    /// 业务作用：固定实际正文与视图证据，在后台准备完整匹配并一次发布同一选区计划。
    /// 参数说明:
    /// - command: 选择全部、追加或跳过的明确语义；撤回由实际视图直接处理。
    /// 返回：追踪这一次发布结果的任务，来源无效或命令无需匹配时为空。
    private func requestMatchSelection(_ command: MatchSelectionCommand) -> Task<
        MultipleSelectionSession?, Never
    >? {
        let action: MultipleSelectionAction
        switch command {
        case .all: action = .all
        case .next: action = .next
        case .skip: action = .skip
        case .removeLast: return nil
        }
        guard let (document, window, editor) = quickFindContext() else {
            return nil
        }
        let recording = macroRecording && !macroPlaying ? macroRecordingGeneration : nil
        let runtime = multipleSelection
        let original = editor.viewSelections
        let query = runtime.session?.matches(document, view: editor) == true ? runtime.session?.query : nil
        cancelMultipleSelection(clearSession: false)
        cancelQuickFind()
        cancelIncrementalSearch()
        cancelProjectOpen()
        directoryWorkspace?.cancelOpen()
        resultNavigationGeneration = UUID()
        resultNavigationTask?.cancel()
        cancelCompletion()
        // 多选明确接管当前位置，已在等待中的其它搜索不能随后沿旧导航意图选中另一处正文。
        queryGeneration = UUID()
        searchTask?.cancel()
        searchTask = nil
        searchNavigationGeneration = UUID()
        searchNavigationEvidence = nil
        let request = runtime.generation
        let revision = document.buffer.revision, selections = editor.selectionGeneration
        let focus = editor.focusGeneration, movement = searchNavigationGeneration,
            queryIdentity = queryGeneration
        let input = SearchRequestInput(findWindow)
        let authority = SearchDocumentAuthority(document)
        let snapshot = document.buffer.snapshot, options = runtime.options
        let wordRules = editor.wordBoundaries
        let wordGeneration = editor.wordBoundaryGeneration
        let editing = document.buffer.editingAuthorityGeneration
        let current: @MainActor () -> Bool = {
            [weak self, weak window, weak editor] in
            guard let self, let window, let editor, !Task.isCancelled,
                self.multipleSelection.generation == request,
                let (source, currentWindow, currentEditor) = self.quickFindContext(),
                source === document, currentWindow === window, currentEditor === editor,
                authority.matches(source), source.buffer.revision == revision,
                source.buffer.editingAuthorityGeneration == editing,
                editor.selectionGeneration == selections, editor.viewSelections == original,
                editor.wordBoundaryGeneration == wordGeneration,
                editor.focusGeneration == focus,
                self.searchNavigationGeneration == movement, self.queryGeneration == queryIdentity,
                input.matches(self.findWindow)
            else {
                return false
            }
            return true
        }
        let task = Task { () -> MultipleSelectionSession? in
            defer {
                if runtime.generation == request {
                    runtime.task = nil
                }
            }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try PreparedMultipleSelection(
                        snapshot: snapshot,
                        selections: original,
                        query: query,
                        action: action,
                        options: options,
                        wordBoundaries: wordRules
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
                // 已提交正文、真实视图、完整输入和导航身份共同约束选区发布，往返变化不恢复旧资格。
                guard current() else {
                    return nil
                }
                document.buffer.selections = plan.selections
                editor.refresh()
                if action != .all {
                    editor.revealSelection(plan.selections.last)
                }
                // 完成的请求先退出准备状态，选区通知只撤销其它仍在等待的动作。
                runtime.task = nil
                editor.onSelection?()
                let published = MultipleSelectionSession(
                    document: document,
                    editor: editor,
                    query: plan.query,
                    publication: runtime.generation
                )
                runtime.session = published
                let changed = editor.viewSelections != original
                // 录制停止或重新开始后，晚到的可用选择不能进入另一份宏。
                if changed, let recording, self.macroRecordingGeneration == recording {
                    self.appendRecordedMacroAction(.command(command.rawValue))
                }
                self.refreshUI()
                window.status.stringValue =
                    changed ? "已选择 \(editor.viewSelections.count) 处。" : "没有其它未选匹配，原选区保留。"
                return changed ? published : nil
            }
            catch {
                if current() {
                    window.status.stringValue = error.localizedDescription
                }
                return nil
            }
        }
        runtime.task = task
        window.status.stringValue = "正在准备匹配多选…"
        return task
    }

    /// 业务作用：撤回真实视图中最近建立的一项选择，至少保留一个光标且不产生正文撤销历史。
    /// 参数说明: 无。
    /// 返回：实际移除最后选区时为真，原文序列有效时保留完整查询；没有可撤回的选择时为假。
    private func removeLastMatchSelection() -> Bool {
        guard let (document, window, editor) = quickFindContext() else {
            return false
        }
        guard editor.viewSelections.count > 1 else {
            if macroPlaying {
                window.status.stringValue = "宏已停止：没有可撤回的选区。"
            }
            return false
        }
        let runtime = multipleSelection
        let query = runtime.session?.matches(document, view: editor) == true ? runtime.session?.query : nil
        cancelMultipleSelection()
        document.buffer.selections = Array(editor.viewSelections.dropLast())
        editor.refresh()
        editor.revealSelection(document.buffer.selections.last)
        editor.onSelection?()
        if let query {
            runtime.session = MultipleSelectionSession(
                document: document,
                editor: editor,
                query: query,
                publication: runtime.generation
            )
        }
        refreshUI()
        return true
    }
}
