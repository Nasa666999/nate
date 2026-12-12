import AppKit
import NateCore
import NatePlatform
import NateStorage

extension ApplicationController {
    /// 业务作用：真实候选替换发布后仅记录前缀及用户所选原文，后续播放不需要访问候选来源。
    /// 参数说明:
    /// - command: 实际正文视图已经执行成功的完整补全动作。
    /// 返回：当前录制且来自真实正文焦点时追加一次，播放中不追加。
    func recordCompletionInput(_ command: CompletionInputCommand) {
        guard macroRecording, !macroPlaying, quickFindContext() != nil else {
            return
        }
        appendRecordedMacroAction(.completion(command))
    }

    /// 业务作用：实际配对和闭合越过成功后只记录一个完整语义动作，不把生成文字重复录入普通输入。
    /// 参数说明:
    /// - command: 来源正文视图已执行成功的完整配对定义和真实字符。
    /// 返回：仅实际正文焦点的当前录制追加，播放或其它焦点不追加。
    func recordPairInput(_ command: PairInputCommand) {
        guard macroRecording, !macroPlaying, quickFindContext() != nil else {
            return
        }
        appendRecordedMacroAction(.pairInput(command))
    }

    /// 业务作用：复制与剪切只在系统剪贴板及关联正文事务成功后记录当前选择语义，不保存原光标坐标。
    /// 参数说明:
    /// - cutting: 本次是否在复制成功后删除正文。
    /// - copyLine: 本次无选区时是否使用主光标整行。
    /// 返回：仅同一录制代次追加一项动作；失败、取消或旧录制的迟到回调不追加。
    func recordClipboardCopy(cutting: Bool, copyLine: Bool) {
        guard macroRecording, !macroPlaying, clipboardRecordingGeneration == macroRecordingGeneration,
            quickFindContext() != nil
        else {
            return
        }
        appendRecordedMacroAction(.clipboardCopy(cutting: cutting, copyLineWithoutSelection: copyLine))
    }

    /// 业务作用：成功书签动作记录相对播放位置的语义，后台动作不能跨到新录制。
    /// 参数说明:
    /// - action: 已完成的书签动作。
    /// - generation: 动作开始时拥有的录制代次。
    /// 返回：原录制仍有效且动作受支持时追加一次。
    func recordBookmarkAction(_ action: BookmarkAction, generation: UUID?) {
        guard macroRecording, !macroPlaying, let generation, generation == macroRecordingGeneration,
            action.macroTitle != nil, quickFindContext() != nil
        else {
            return
        }
        appendRecordedMacroAction(.command(action.rawValue))
    }

    /// 业务作用：真实括号菜单沿当前正文视图执行，实际导航或选择发布后才录制语义。
    /// 参数说明:
    /// - action: 当前菜单选择的括号导航范围。
    /// 返回：直接或异步更新原视图；取消、失权或旧录制不追加动作。
    func navigateEditorBrackets(_ action: NateCore.BracketNavigation) {
        guard let editor = mainWindow?.editor else {
            return
        }
        guard macroRecording, !macroPlaying else {
            editor.navigateBracket(action)
            return
        }
        let generation = macroRecordingGeneration
        editor.navigateBracket(
            action,
            onSuccess: { [weak self, weak editor] in
                guard let self, let editor, self.macroRecording, !self.macroPlaying,
                    self.macroRecordingGeneration == generation, self.quickFindContext()?.2 === editor
                else {
                    return
                }
                self.appendRecordedMacroAction(.command(action.rawValue))
            }
        )
    }

    /// 业务作用：方向、选择和删除按成功的语义记录，不把光标绝对位置或删除结果当作输入文字。
    /// 参数说明:
    /// - command: 实际正文视图完整执行成功的编辑意图。
    /// 返回：录制中追加一次动作；播放、保护或其它焦点不追加。
    func recordEditorCommand(_ command: EditorCommand) {
        guard macroRecording, !macroPlaying, quickFindContext() != nil else {
            return
        }
        appendRecordedMacroAction(.editor(command))
    }

    /// 业务作用：只记录已提交的语义输入，预编辑和磁盘保存不进入宏。
    /// 参数说明:
    /// - value: 用户实际确认的文字，不含虚拟列补齐空白。
    /// 返回：追加可在新光标位置重放的输入动作。
    func recordTextInput(_ value: String) {
        guard macroRecording, !macroPlaying, quickFindContext() != nil else {
            return
        }
        appendRecordedMacroAction(.input(value))
    }

    /// 业务作用：粘贴宏记录实际载荷与明确换行选项，目标 Tab 保留或定位空白不会变成输入内容。
    /// 参数说明:
    /// - payload: 本次实际成功粘贴的完整内容与形态。
    /// - adapting: 本次明确采用的插入换行适配。
    /// 返回：仅同一录制控制代次内的成功动作追加一次。
    func recordClipboardPaste(_ payload: ClipboardPayload, adapting: Bool) {
        guard macroRecording, !macroPlaying, clipboardRecordingGeneration == macroRecordingGeneration,
            quickFindContext() != nil
        else {
            return
        }
        appendRecordedMacroAction(.clipboard(payload, adaptLineEndings: adapting))
    }

    /// 业务作用：按有界次数播放语义动作，循环间让出主事件循环。
    /// 参数说明:
    /// - repetitions: 用户指定次数。
    /// - selectedActions: 命名宏或文件预览明确选择的动作，省略时使用当前临时录制。
    /// - untilDocumentEnd: 每轮完整动作之间按主光标检查文末，不采用固定次数。
    /// 返回：动作失败、取消、失权或整轮无净进展时停止，文末模式另有预算。
    func playMacro(repetitions: Int, selectedActions: [MacroAction]? = nil, untilDocumentEnd: Bool = false)
        async
    {
        let actions = selectedActions ?? macroActions
        guard (1...10_000).contains(repetitions), actions.count <= 10_000,
            !macroRecording, !macroPlaying, !actions.isEmpty,
            let active
        else {
            return
        }
        let generation = macroPlayback.generation
        do {
            for (index, action) in actions.enumerated() {
                try action.validateSupport(isFinalAction: index == actions.count - 1)
            }
        }
        catch {
            mainWindow?.status.stringValue = "宏已停止：" + error.localizedDescription
            return
        }
        // 未知动作已经整份拒绝后才允许确认原候选，非法宏不能以输入法确认的副作用改变正文。
        guard mainWindow?.editor.finishComposition() != false, self.active === active,
            macroPlayback.generation == generation,
            let (document, window, editor) = quickFindContext(), document === active
        else {
            return
        }
        // 明确播放接管新的编辑意图，旧查询必须先失去发布权，不能迟到移动宏正在使用的光标。
        suspendSearchForInput()
        let trackingMarks = actions.contains { action in
            if case .search(let search) = action {
                return search.command == .highlight
            }
            guard case .command(let name) = action else {
                return false
            }
            return DocumentMarkClearCommand(rawValue: name) != nil
                || DocumentMarkNavigationCommand(rawValue: name) != nil
                || DocumentStyleMarkCommand(rawValue: name) != nil
        }
        let trackingFolds = actions.contains { action in
            guard case .command(let name) = action else {
                return false
            }
            return DocumentFoldCommand(rawValue: name) != nil
        }
        let trackingScrollSynchronization = actions.contains { action in
            guard case .command(let name) = action else {
                return false
            }
            return ScrollSynchronizationCommand(rawValue: name) != nil
        }
        let trackingTabOrder = actions.contains { action in
            guard case .command(let name) = action else {
                return false
            }
            return ActiveTabMoveCommand(rawValue: name) != nil || TabNavigationCommand(rawValue: name) != nil
        }
        var proof = MacroPlaybackProof(
            document: document,
            window: window,
            editor: editor,
            trackingMarks: trackingMarks,
            trackingFolds: trackingFolds,
            trackingScrollSynchronization: trackingScrollSynchronization,
            trackingTabOrder: trackingTabOrder
        )
        macroPlaying = true
        defer {
            macroPlaying = false
            refreshMacroLibraryPresentation()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(300))
        var completedActions = 0
        var searchContinuation: MacroSearchContinuation?
        for iteration in 0..<(untilDocumentEnd ? 1_000_000 : repetitions) {
            guard macroPlayback.generation == generation, proof.matches(self)
            else {
                break
            }
            let revision = active.buffer.revision
            let originalSelection = editor.viewSelectionState
            let originalBookmarks = active.buffer.bookmarks
            let originalMarks = active.buffer.marks
            let originalFolds = trackingFolds ? editor.foldedRegions : []
            let originalDirection = editor.rtl
            let originalWrapping = editor.wrapLines
            let originalScroll = (window.verticalScrollSynchronized, window.horizontalScrollSynchronized)
            let originalTabs = trackingTabOrder ? workspaceTabIDs(in: window) : []
            let originalContinuation = searchContinuation
            var replacedOpenDocuments = false
            var publishedBatchSearch = false
            var rangeAnchor: RangeSelectionAnchor?
            if untilDocumentEnd, editor.primarySelection?.head == active.buffer.text.byteCount {
                mainWindow?.status.stringValue = "宏已到达文档末尾。"
                return
            }
            for action in actions {
                // 文末模式可能遇到持续增大正文的宏；独立总预算确保这种循环仍能明确停止。
                if untilDocumentEnd, completedActions >= 10_000_000 || ContinuousClock.now >= deadline {
                    mainWindow?.status.stringValue = "宏已停止：文末循环达到一千万项动作或五分钟预算，已完成步骤保留。"
                    return
                }
                completedActions += 1
                // 每个后台动作返回后重新取得原实例与实际焦点，宏不能沿后续同名标签继续编辑。
                guard macroPlayback.generation == generation, proof.matches(self)
                else {
                    return
                }
                switch action {
                case .jump(let destination):
                    searchContinuation = nil
                    guard performDocumentJump(destination, in: editor) else {
                        return
                    }
                case .completion(let command):
                    searchContinuation = nil
                    guard editor.submitCompletion(command) else {
                        return
                    }
                case .pairInput(let command):
                    searchContinuation = nil
                    guard editor.submitPairInput(command) else {
                        return
                    }
                case .clipboardCopy(let cutting, let line):
                    searchContinuation = nil
                    guard await editor.copySelection(cutting: cutting, copyLineWithoutSelection: line) else {
                        return
                    }
                case .search(let search):
                    if let scope = search.fileScope {
                        searchContinuation = nil
                        guard await playFileSearchMacro(search, scope: scope, proof: &proof) else {
                            return
                        }
                    }
                    else if [.count, .all, .open, .highlight, .replaceOpen].contains(search.command) {
                        searchContinuation = nil
                        guard await playBatchSearchMacro(search, proof: &proof) else {
                            return
                        }
                        replacedOpenDocuments = replacedOpenDocuments || search.command == .replaceOpen
                        publishedBatchSearch = true
                    }
                    else if !(await playMacroSearch(search, continuation: &searchContinuation)) {
                        return
                    }
                case .editor(let command):
                    searchContinuation = nil
                    guard editor.performEditorCommand(command) else {
                        return
                    }
                case .input(let text):
                    searchContinuation = nil
                    guard insert(text) else {
                        return
                    }
                case .command(let name):
                    searchContinuation = nil
                    // 旧行命令也必须先进入物理行提交入口，动作失败后不能授权下一步。
                    if let command = LineEditCommand(archiveName: name) {
                        guard lineCommand(command) else {
                            return
                        }
                    }
                    else if let command = TextCommand(rawValue: name) {
                        if let options = command.lineSortOptions {
                            guard await playLineSort(options) else {
                                return
                            }
                        }
                        else if command.requiresTextPreparation {
                            guard await playTextConversion(command) else {
                                return
                            }
                        }
                        else {
                            guard edit(command) else {
                                return
                            }
                        }
                    }
                    else if let command = CommentEditCommand(rawValue: name) {
                        guard comment(command) else {
                            return
                        }
                    }
                    else if let bookmark = BookmarkAction(rawValue: name), bookmark.macroTitle != nil {
                        guard await playBookmarkAction(bookmark) else {
                            return
                        }
                    }
                    else if let copy = DocumentMarkCopyCommand(rawValue: name) {
                        guard await playDocumentMarkCopy(copy) else {
                            return
                        }
                    }
                    else if let location = DocumentLocationCopyCommand(rawValue: name) {
                        guard copyDocumentLocation(location) else {
                            return
                        }
                    }
                    else if let direction = WritingDirectionCommand(rawValue: name) {
                        guard setDocumentWritingDirection(direction) else {
                            return
                        }
                    }
                    else if let wrapping = SoftWrappingCommand(rawValue: name) {
                        guard setEditorSoftWrapping(wrapping) else {
                            return
                        }
                    }
                    else if let range = RangeSelectionCommand(rawValue: name) {
                        guard playRangeSelection(range, in: editor, anchor: &rangeAnchor) else {
                            return
                        }
                    }
                    else if let scroll = ScrollSynchronizationCommand(rawValue: name) {
                        guard setScrollSynchronization(scroll) else {
                            return
                        }
                        proof.acceptScrollSynchronization()
                    }
                    else if let move = ActiveTabMoveCommand(rawValue: name) {
                        // 后续动作继续使用同一正文，但只能沿宏自己刚发布的标签顺序。
                        guard moveActiveTab(move) else {
                            return
                        }
                        proof.acceptTabOrder()
                    }
                    else if let navigation = TabNavigationCommand(rawValue: name) {
                        // 实际浏览交回原文档的编辑权限，禁止推进证明或开始下一轮。
                        if navigateTab(navigation) {
                            window.status.stringValue = "宏已完成：已切换标签。"
                        }
                        else {
                            window.status.stringValue = "宏已停止：当前窗口没有可切换的目标标签。"
                        }
                        return
                    }
                    else if let clear = DocumentMarkClearCommand(rawValue: name) {
                        guard clearDocumentStyles(clear) else {
                            return
                        }
                    }
                    else if let navigation = DocumentMarkNavigationCommand(rawValue: name) {
                        guard navigateDocumentMarks(navigation.style, backwards: navigation.backwards) else {
                            return
                        }
                    }
                    else if let styling = DocumentStyleMarkCommand(rawValue: name) {
                        guard await playDocumentStyleMark(styling) else {
                            return
                        }
                    }
                    else if let fold = DocumentFoldCommand(rawValue: name) {
                        let source = proof
                        guard
                            await editor.performMacroFold(
                                foldAction(for: fold),
                                mayPublish: { [weak self] in
                                    guard let self, self.macroPlayback.generation == generation else {
                                        return false
                                    }
                                    return source.matches(self)
                                }
                            )
                        else {
                            return
                        }
                    }
                    else if let navigation = NateCore.BracketNavigation(rawValue: name) {
                        guard await editor.performBracketNavigation(navigation) else {
                            return
                        }
                    }
                    else if let quickFind = QuickFindAction(rawValue: name) {
                        guard await playQuickFind(quickFind) else {
                            return
                        }
                    }
                    else if let command = MatchSelectionCommand(rawValue: name) {
                        guard await playMatchSelection(command) else {
                            return
                        }
                    }
                    else if let modification = ModificationNavigation(rawValue: name) {
                        guard await playModificationNavigation(modification) else {
                            return
                        }
                    }
                    else if let direction = EditLocationDirection(rawValue: name) {
                        guard editor.navigateEditLocation(direction) else {
                            return
                        }
                    }
                    else {
                        mainWindow?.status.stringValue = "宏已停止：无法识别的编辑动作“" + name + "”。"
                        return
                    }
                case .lineSort(let options):
                    searchContinuation = nil
                    guard await playLineSort(options) else {
                        return
                    }
                case .columnInsertion(let value):
                    searchContinuation = nil
                    guard await playColumnInsertion(value) else {
                        return
                    }
                case .clipboard(let payload, let adapt):
                    searchContinuation = nil
                    guard let editor = quickFindContext()?.2,
                        await editor.pastePayload(payload, adaptLineEndings: adapt)
                    else {
                        return
                    }
                }
                // 成功结果先成为下一项的明确来源，再让用户事件进入；让出后发生的外来编辑不能被收编。
                guard macroPlayback.generation == generation, proof.matchesAuthority(self),
                    proof.hasCurrentScrollSynchronization, proof.hasCurrentTabOrder
                else {
                    return
                }
                proof.advance()
                await Task.yield()
            }
            let currentScroll = (window.verticalScrollSynchronized, window.horizontalScrollSynchronized)
            if !replacedOpenDocuments,
                active.buffer.revision == revision && editor.viewSelectionState == originalSelection
                    && active.buffer.bookmarks == originalBookmarks
                    && active.buffer.marks == originalMarks
                    && (!trackingFolds || editor.foldedRegions == originalFolds)
                    && editor.rtl == originalDirection
                    && editor.wrapLines == originalWrapping
                    && (!trackingScrollSynchronization || originalScroll == currentScroll)
                    && (!trackingTabOrder || originalTabs == workspaceTabIDs(in: window))
                    && searchContinuation == originalContinuation
            {
                if untilDocumentEnd || !publishedBatchSearch || iteration + 1 < repetitions {
                    mainWindow?.status.stringValue = "宏已停止：完整一轮的正文与编辑器状态均没有净进展。"
                }
                return
            }
        }
        if untilDocumentEnd {
            mainWindow?.status.stringValue = "宏已停止：文末循环达到一百万轮预算，已完成步骤保留。"
        }
    }

    /// 业务作用：宏等待实际样式发布；颜色无变化、查找或配置发生后续变化时结束后继动作。
    /// 参数说明:
    /// - command: 宏归档明确指定的颜色与搜索范围。
    /// 返回：同一次完整样式更新已经发布且来源仍有效时为真。
    private func playDocumentStyleMark(_ command: DocumentStyleMarkCommand) async -> Bool {
        var published: (proof: MacroPlaybackProof, request: UUID, configuration: UUID)?
        guard
            let task = applyDocumentStyle(
                command.style,
                allOccurrences: command.allOccurrences,
                onPublication: { proof, request, configuration in
                    published = (proof, request, configuration)
                }
            )
        else {
            return false
        }
        await withTaskCancellationHandler(
            operation: {
                await task.value
            },
            onCancel: {
                task.cancel()
            }
        )
        guard let published, queryGeneration == published.request,
            styleMarks.generation == published.configuration
        else {
            return false
        }
        return published.proof.matches(self)
    }

    /// 业务作用：宏等待颜色复制完整写入系统剪贴板，旧标记、取消和后继复制都不能授权继续。
    /// 参数说明:
    /// - command: 宏归档已确认的颜色复制范围。
    /// 返回：实际完整复制仍拥有原文、视图、标记与剪贴板时为真。
    private func playDocumentMarkCopy(_ command: DocumentMarkCopyCommand) async -> Bool {
        guard let task = copyDocumentMarks(command, playingMacro: true) else {
            return false
        }
        let result = await withTaskCancellationHandler(
            operation: {
                await task.value
            },
            onCancel: {
                task.cancel()
            }
        )
        return result?.matches(self) == true
    }

    /// 业务作用：回放使用当前文档书签和主光标，批量结果及完整剪贴板发布后才继续下一项。
    /// 参数说明:
    /// - action: 宏归档中已经明确支持的书签动作。
    /// 返回：同步语义完成或后台发布成功时为真；取消、失权和失败时停止后续动作。
    private func playBookmarkAction(_ action: BookmarkAction) async -> Bool {
        var publication: (proof: MacroPlaybackProof, generation: UUID, pasteboard: Int?)?
        let result = bookmarkCommand(action.rawValue) { proof, generation in
            let usesPasteboard = action.changesClipboard || action == .replace
            publication = (proof, generation, usesPasteboard ? NSPasteboard.general.changeCount : nil)
        }
        switch result {
        case .unavailable:
            return false
        case .completed:
            return true
        case .pending(let task):
            // 取消播放只回收同一次批量动作，已发布的正文和书签仍可沿原事务撤销。
            let applied = await withTaskCancellationHandler(
                operation: {
                    await task.value
                },
                onCancel: {
                    task.cancel()
                }
            )
            // 恢复宏前仍需确认本次书签行发布的正文、选择和剪贴板，外来复制不能取得续步权限。
            guard applied, let publication, bookmarkActions.generation == publication.generation,
                publication.pasteboard.map({ NSPasteboard.general.changeCount == $0 }) != false
            else {
                return false
            }
            return publication.proof.matches(self)
        }
    }

    /// 业务作用：宏等待正文转换确认，达到目标的明确行尾设置允许继续，其它选区转换需要实际写入。
    /// 参数说明:
    /// - command: 已验证的行尾、制表、空白、词句大小写转换或正文行操作。
    /// 返回：同一次转换达到目标时为真；不能启动、取消、过期或失败时为假。
    private func playTextConversion(_ command: TextCommand) async -> Bool {
        guard let request = performTextConversion(command), let task = textTools.task else {
            return false
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return !Task.isCancelled && textTools.succeeded == request
    }

    /// 业务作用：宏等待同一排序身份的实际成功，失败或取消不能先执行下一项语义输入。
    /// 参数说明:
    /// - options: 宏明确记录的完整排序参数。
    /// 返回：原动作真实完成时为真，无法启动、取消、过期或失败时为假。
    private func playLineSort(_ options: LineSortOptions) async -> Bool {
        guard let request = performLineSort(options), let pending = lineSorting.task else {
            return false
        }
        await withTaskCancellationHandler(
            operation: {
                await pending.value
            },
            onCancel: {
                pending.cancel()
            }
        )
        return !Task.isCancelled && lineSorting.succeeded == request
    }

    /// 业务作用：将宏作为独立配置安全保存，载入不会自动执行动作。
    /// 参数说明: 无。
    /// 返回：持久化当前语义动作列表。
    func saveMacro() {
        guard !macroPlaying, macroPlayback.task == nil, !macroRecording,
            !macroActions.isEmpty, let url = SystemIntegration.chooseSave(name: "Macro.natemacro")
        else {
            return
        }
        let actions = macroActions
        Task {
            do {
                try await fileIO.run {
                    let data = try MacroArchive.encode(actions)
                    let expected =
                        FileManager.default.fileExists(atPath: url.path)
                        ? try self.fileAccess.baseline(url) : nil
                    _ = try self.fileOperations.save(
                        using: self.fileAccess,
                        data,
                        to: url,
                        expected: expected,
                        replacing: true
                    )
                }
            }
            catch {
                SystemIntegration.alert("宏保存失败", error.localizedDescription)
            }
        }
    }

    /// 业务作用：载入经过规模和动作校验的宏，执行仍需用户主动选择。
    /// 参数说明: 无。
    /// 返回：保留旧宏直到新配置完整解码成功。
    func loadMacro() {
        guard !macroPlaying, macroPlayback.task == nil, !macroRecording,
            mainWindow?.finishCompositions() != false,
            let url = SystemIntegration.chooseFiles().first
        else {
            return
        }
        macroLibrary.importTask?.cancel()
        let request = UUID()
        macroLibrary.importTaskID = request
        macroLibrary.importTask = Task {
            [weak self] in
            defer {
                if self?.macroLibrary.importTaskID == request {
                    self?.macroLibrary.importTask = nil
                    self?.macroLibrary.importTaskID = nil
                }
            }
            await self?.importTemporaryMacro(url)
        }
    }
}
