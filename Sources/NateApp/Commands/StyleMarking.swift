import AppKit
import NateCore
import NateUI

extension ApplicationController {
    /// 业务作用：五组样式共用明确的增添、导航、清除与复制语义，普通查找颜色保持独立。
    /// 参数说明:
    /// - style: 用户指定的持久颜色组。
    /// - action: 本次明确的样式操作。
    /// 返回：进入对应实际动作，不改写查找表达式或历史。
    func routeStyleMark(_ style: DocumentMarkStyle, action: StyleMarkAction) {
        switch action {
        case .all: applyDocumentStyle(style, allOccurrences: true)
        case .selection: applyDocumentStyle(style, allOccurrences: false)
        case .next: navigateDocumentMarks(style, backwards: false)
        case .previous: navigateDocumentMarks(style, backwards: true)
        case .clear: clearDocumentStyles(.group(style))
        case .copy: copyDocumentMarks(.group(style))
        }
    }

    /// 业务作用：样式添加绑定真实文档与实际视图选区，后台匹配不能在光标往返或配置往返后覆盖新颜色。
    /// 参数说明:
    /// - style: 本次增添的独立颜色组。
    /// - allOccurrences: 是否标记全文的所有字面匹配，而非仅当前实际选区。
    /// - onPublication: 宏等待的实际标记结果及其正文、视图与当前样式配置证据。
    /// 返回：当前完整后台计划，可等待实际标记；无可用来源时为空。
    @discardableResult
    func applyDocumentStyle(
        _ style: DocumentMarkStyle,
        allOccurrences: Bool,
        onPublication: (@MainActor (MacroPlaybackProof, UUID, UUID) -> Void)? = nil
    ) -> Task<Void, Never>? {
        guard let command = DocumentStyleMarkCommand(style: style, allOccurrences: allOccurrences),
            let context = currentMarkEditor(modifying: true)
        else {
            markFeedback("请先完成当前输入或等待文档保护结束，再添加颜色样式。")
            return nil
        }
        let playback = onPublication.map { _ in
            MacroPlaybackProof(
                document: context.document,
                window: context.window,
                editor: context.editor,
                trackingMarks: true
            )
        }
        // 宏启动的样式计划必须固定原有焦点和颜色，不能将别处的选择收编成宏来源。
        guard playback?.matches(self) != false else {
            return nil
        }
        let recording = macroRecording && !macroPlaying ? macroRecordingGeneration : nil
        cancelDocumentMarkCopy()
        // 新样式动作先收回旧任务身份，再取消后台计算；同一执行域内不留旧请求的发布窗口。
        queryGeneration = UUID()
        let generation = queryGeneration
        searchTask?.cancel()
        searchTask = nil
        markSearchGeneration = generation
        styleMarks.pending = generation
        let preferences = styleMarkPreferences
        let configuration = styleMarks.generation
        let snapshot = context.document.buffer.markSnapshot
        let selections = context.editor.viewSelections
        let wordRules = context.editor.wordBoundaries
        let wordGeneration = context.editor.wordBoundaryGeneration
        let movement = searchNavigationGeneration
        let input = SearchRequestInput(findWindow)
        let authority = SearchDocumentAuthority(context.document)
        let window = context.window
        let current: @MainActor () -> Bool = {
            [weak self, weak window, weak editor = context.editor] in
            // 真实视图、正文修订、颜色身份与选择纪元必须共同成立，不能沿旧克隆或旧选区重新发布。
            guard let self, let window, !self.closing, !Task.isCancelled,
                self.mainWindow === window, self.queryGeneration == generation,
                self.styleMarks.generation == configuration, self.styleMarkPreferences == preferences,
                input.matches(self.findWindow), self.findWindow?.isEditingInput != true,
                !window.hasMarkedEditorInput, window.editor === editor, editor?.viewSelections == selections,
                editor?.wordBoundaryGeneration == wordGeneration,
                self.searchNavigationGeneration == movement, let document = authority.document,
                self.active === document,
                self.documents.contains(where: {
                    $0 === document
                }),
                authority.matches(document), editor?.document === document.buffer,
                !document.buffer.isEditingSuspended, document.buffer.markGeneration == snapshot.generation,
                playback?.matches(self) != false
            else {
                return false
            }
            return true
        }
        markFeedback("正在添加样式 \(style.rawValue)。")
        let task = Task {
            [weak self] in
            guard let self else {
                return
            }
            defer {
                if self.queryGeneration == generation {
                    self.searchTask = nil
                }
                if self.markSearchGeneration == generation {
                    self.markSearchGeneration = nil
                }
                if self.styleMarks.pending == generation {
                    self.styleMarks.pending = nil
                }
            }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try StyleMarkPlanning.prepare(
                        snapshot: snapshot,
                        selections: selections,
                        style: style,
                        all: allOccurrences,
                        preferences: preferences,
                        wordBoundaries: wordRules,
                        permit: {
                            !Task.isCancelled
                        }
                    )
                }
                let result = try await withTaskCancellationHandler(
                    operation: {
                        try await worker.value
                    },
                    onCancel: {
                        worker.cancel()
                    }
                )
                guard current(), let document = authority.document else {
                    if !self.closing, self.queryGeneration == generation, input.matches(self.findWindow) {
                        self.markFeedback("正文、标记或选区已改变，未继续添加旧样式。")
                    }
                    return
                }
                let count = try document.buffer.commitMarks(result.plan)
                let changed = document.buffer.marks != snapshot.marks
                if changed, let recording, self.macroRecording, !self.macroPlaying,
                    self.macroRecordingGeneration == recording
                {
                    self.appendRecordedMacroAction(.command(command.rawValue))
                }
                self.mainWindow?.refreshEditors()
                self.refreshUI()
                self.markFeedback(
                    "样式 \(style.rawValue) · 本次 \(result.matched) 处 · 保留 \(count) 项。"
                        + (result.unmapped > 0 ? "\(result.unmapped) 个 UTF-16 命中无法无损标记。" : "")
                )
                if changed {
                    onPublication?(
                        MacroPlaybackProof(
                            document: document,
                            window: context.window,
                            editor: context.editor,
                            trackingMarks: true
                        ),
                        generation,
                        configuration
                    )
                }
            }
            catch {
                if !self.closing, self.queryGeneration == generation, input.matches(self.findWindow) {
                    self.markFeedback(
                        error is CancellationError || Task.isCancelled
                            ? "样式添加已取消，原颜色保留。" : error.localizedDescription
                    )
                }
            }
        }
        searchTask = task
        return task
    }

    /// 业务作用：仅清除用户指定的颜色组，组外查找标记、其它样式和书签保持原状态。
    /// 参数说明:
    /// - command: 用户明确要求清除的单色、五组样式或全部颜色。
    /// 返回：至少一个实际标记已清除时为真；保护或空范围不录制，也不改变正文历史。
    @discardableResult
    func clearDocumentStyles(_ command: DocumentMarkClearCommand) -> Bool {
        guard let context = currentMarkEditor(modifying: true) else {
            return false
        }
        // 后台旧搜索和颜色复制先失去权限，已清除的标记不能被旧回调重新写入。
        cancelSearchMarking()
        cancelDocumentMarkCopy()
        let styles = command.includedStyles
        let count = styles.reduce(0) {
            $0 + context.document.buffer.clearMarks($1)
        }
        if count > 0, macroRecording, !macroPlaying {
            appendRecordedMacroAction(.command(command.rawValue))
        }
        context.window.refreshEditors()
        refreshUI()
        if styles == [.search] {
            markFeedback("已清除 \(count) 个查找标记，书签和其他样式保留。")
        }
        else {
            markFeedback("已清除 \(count) 个指定颜色标记，正文和书签保留。")
        }
        return count > 0
    }

    /// 业务作用：搜索菜单打开共享标记页，已有输入候选和完整草稿仍由原输入上下文持有。
    /// 参数说明: 无。
    /// 返回：合法上下文显示标记页，未确认输入或缺少文档时不切换页面与焦点。
    func presentMarkPage() {
        guard currentMarkEditor(modifying: false) != nil else {
            return
        }
        presentFind(replacing: false)
        findWindow?.present(selection: nil, page: .mark)
    }
}
