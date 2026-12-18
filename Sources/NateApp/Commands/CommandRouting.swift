import AppKit
import NateCore
import NatePlatform
import NateSearch
import NateStorage
import NateUI

extension ApplicationController {
    /// 业务作用：为所有 UI 入口提供唯一语义路由，正文写入统一使用内核事务。
    /// 参数说明:
    /// - id: 稳定动作标识及必要的资源标识。
    /// - keyboardEvent: 应用本地事件循环传入的真实按键，用于保持同一次标签遍历。
    /// 返回：执行动作或明确反馈实际失败。
    func route(_ id: String, keyboardEvent: NSEvent? = nil) {
        // 退出已固定保护集合，期间只允许观察和撤销，不再增加正文或路径副作用。
        guard
            !closing
                || ["fileTasks", "cancelReads", "cancelExternalCommand", "lastExternalOutput"].contains(id)
        else {
            return
        }
        if let mode = MarkdownPreviewMode(command: id) {
            if let active, let mainWindow {
                setMarkdownPreviewMode(mode, for: active, in: mainWindow)
            }
            return
        }
        if id == "markdownScrollSynchronization" {
            if let active, let mainWindow, active.supportsMarkdownPreview,
                active.markdownPreviewMode == .split
            {
                active.markdownScrollSynchronization.toggle()
                if active.markdownScrollSynchronization {
                    markdownTabPreviews[ObjectIdentifier(mainWindow)]?.sourceScrolled(force: true)
                }
                else {
                    // 停用同步同时撤销所有共享该文档视图中尚未执行的滚动意图。
                    for preview in markdownTabPreviews.values where preview.document === active {
                        preview.sourceScrolled()
                    }
                }
            }
            return
        }
        if let command = EditorCommand(rawValue: id),
            command.isRectangleExtension || command.wrappedLineEdge != nil
        {
            if let (_, _, editor) = quickFindContext() {
                editor.performEditorCommand(command)
            }
            return
        }
        if id.hasPrefix("paragraph:") || id.hasPrefix("subword:") || id.hasPrefix("pageEdge:") {
            let fields = id.split(separator: ":", maxSplits: 1)
            let commands: [EditorCommand]
            switch fields[0] {
            case "paragraph":
                commands = [
                    .paragraphPrevious, .paragraphNext, .extendParagraphPrevious, .extendParagraphNext,
                ]
            case "subword":
                commands = [.subwordLeft, .subwordRight, .extendSubwordLeft, .extendSubwordRight]
            default:
                commands = [.pageEdgeUp, .pageEdgeDown, .extendPageEdgeUp, .extendPageEdgeDown]
            }
            if fields.count == 2, let command = EditorCommand(rawValue: String(fields[1])),
                commands.contains(command),
                let (_, _, editor) = quickFindContext()
            {
                editor.performEditorCommand(command)
            }
            return
        }
        noteUnrecordedMacroCommand(id)
        if let command = LineEditCommand(rawValue: id) {
            lineCommand(command)
            return
        }
        if let command = CommentEditCommand(rawValue: id) {
            comment(command)
            return
        }
        if let command = MatchSelectionCommand(rawValue: id) {
            selectMatches(command)
            return
        }
        if let command = DocumentLocationCopyCommand(rawValue: id) {
            copyDocumentLocation(command)
            return
        }
        if let command = ActiveTabMoveCommand(rawValue: id) {
            moveActiveTab(command)
            return
        }
        if let command = TabNavigationCommand(rawValue: id) {
            navigateTab(command, event: keyboardEvent)
            return
        }
        if id.hasPrefix("workspacePanelPlacement:") {
            applyWorkspacePanelCommand(id)
            return
        }
        if id.hasPrefix("tabSwitchOrder:") {
            chooseWorkspaceTabSwitchOrder(id)
            return
        }
        if id.hasPrefix("tabLayout:"),
            let mode = DocumentTabLayout(rawValue: String(id.dropFirst("tabLayout:".count)))
        {
            chooseDocumentTabLayout(mode)
            return
        }
        if id.hasPrefix("digest:") {
            routeDigest(id)
            return
        }
        if id == "unrecordedEditorCommand" {
            if macroRecording, !macroPlaying {
                macroRecorder.noteSkipped(id, title: "当前原生按键动作")
                refreshUI()
                refreshMacroLibraryPresentation()
            }
            return
        }
        if id.hasPrefix("sort:") {
            let fields = id.split(separator: ":")
            if fields.count == 3, let kind = LineSortKind(rawValue: String(fields[1])),
                fields[2] == "asc" || fields[2] == "desc"
            {
                performLineSort(LineSortOptions(kind: kind, descending: fields[2] == "desc"))
            }
            return
        }
        if id.hasPrefix("edit:"), let command = TextCommand(rawValue: String(id.dropFirst(5))) {
            edit(command)
            return
        }
        if id.hasPrefix("savedMacro:"), let value = UUID(uuidString: String(id.dropFirst(11))) {
            playNamedMacro(value)
            return
        }
        if id.hasPrefix("savedRun:"), let value = UUID(uuidString: String(id.dropFirst(9))) {
            prepareNamedRunCommand(value)
            return
        }
        if id.hasPrefix("markStyle:"), let command = styleMarkAction(for: id) {
            routeStyleMark(command.style, action: command.action)
            return
        }
        if id.hasPrefix("smartHighlight"), toggleSelectedTextHighlightOption(id) {
            return
        }
        if let action = QuickFindAction(rawValue: id) {
            quickFind(action)
            return
        }
        if let command = FunctionListAssociationCommand(rawValue: id) {
            manageFunctionListAssociations(command)
            return
        }
        if let command = LanguageXMLOverrideCommand.named(id) {
            manageLanguageXML(command)
            return
        }
        if id.hasPrefix("language:"), let active {
            active.language = String(id.dropFirst(9))
            active.languageExplicit = true
            mainWindow?.editor.refresh()
            refreshUI()
            return
        }
        if id.hasPrefix("projectPanel:"), let index = Int(id.dropFirst("projectPanel:".count)) {
            showProjectPanel(index)
            return
        }
        if let (action, encoding) = ANSIEncodingMenuCommand.resolve(id) {
            guard let active else {
                return
            }
            Task {
                switch action {
                case .convert:
                    await convertEncoding(encoding, in: active)
                case .reinterpret:
                    await reload(active, encoding: encoding)
                }
            }
            return
        }
        if id.hasPrefix("encoding:"), let index = Int(id.dropFirst(9)),
            TextEncoding.available.indices.contains(index), let active
        {
            let encoding = TextEncoding.available[index]
            Task {
                await convertEncoding(encoding, in: active)
            }
            return
        }
        if id.hasPrefix("reinterpret:"), let index = Int(id.dropFirst(12)),
            TextEncoding.available.indices.contains(index), let active
        {
            Task {
                await reload(active, encoding: TextEncoding.available[index])
            }
            return
        }
        if id.hasPrefix("recent:") {
            Task {
                await openFile(URL(fileURLWithPath: String(id.dropFirst(7))))
            }
            return
        }
        if id.hasPrefix("activate:"), let uuid = UUID(uuidString: String(id.dropFirst(9))) {
            activate(uuid)
            return
        }
        if id.hasPrefix("tool:") {
            runTextTool(String(id.dropFirst(5)))
            return
        }
        if let action = foldAction(for: id) {
            foldEditor(action, command: id)
            return
        }
        if let navigation = NateCore.BracketNavigation(rawValue: id) {
            navigateEditorBrackets(navigation)
            return
        }
        switch id {
        case "documentList":
            mainWindow?.showDocumentList(target: self, action: #selector(menuAction(_:)))
        case "documentListSearch":
            searchOpenDocuments()
        case "cancelQuickFind":
            cancelQuickFind()
            mainWindow?.status.stringValue = "快捷查找已取消。"
        case "newWindow": openWorkspaceWindow()
        case "cloneToWindow": openActiveDocumentWindow()
        case "moveTabToWindow":
            if let activeID {
                chooseWorkspaceTabDestination(activeID)
            }
        case "new":
            // 候选尚未安全进入正文时，后续动作会丢失输入或沿旧坐标操作，确认失败必须原地停止。
            guard mainWindow?.editor.finishComposition() != false else {
                return
            }
            _ = newDocument()
            buildMenus()
        case "open":
            let urls = SystemIntegration.chooseFiles(directory: fileDialogDirectory())
            if let first = urls.first {
                rememberSelectedFileDirectory(first)
            }
            Task {
                for url in urls {
                    await openFile(url)
                }
            }
        case "save":
            // 候选尚未安全进入正文时，后续动作会丢失输入或沿旧坐标操作，确认失败必须原地停止。
            guard mainWindow?.editor.finishComposition() != false else {
                return
            }
            guard let active else {
                return
            }
            Task {
                if active.url == nil {
                    await saveAs(active)
                }
                else {
                    _ = await flush(active)
                }
            }
        case "saveAs", "saveCopy":
            if let active {
                Task {
                    await saveAs(active, copy: id == "saveCopy")
                }
            }
        case "saveAll":
            // 全部手动保存也必须包含当前最终输入，不能以旧正文保存成功掩盖仍未确认的候选。
            guard mainWindow?.finishCompositions() != false else {
                return
            }
            Task {
                for document in documents where document.url != nil {
                    _ = await flush(document)
                }
                _ = await flushRecovery()
            }
        case "resolveSaveState":
            Task {
                await resolveSaveState()
            }
        case "pausedWorkspaces":
            showPausedWorkspaces()
        case "cancelPausedWorkspaceImport": cancelPausedWorkspaceImport()
        case "reload":
            if let active {
                Task {
                    await reload(active)
                }
            }
        case "close":
            if let activeID, let window = mainWindow {
                Task {
                    await closeWorkspaceTab(activeID, in: window)
                }
            }
        case "closeAll", "closeOthers", "closeClean", "closeUnpinned": closeGroup(id)
        case "openInDefaultApplication", "openParentInTerminal":
            openDocumentWithSystem(id)
        case "reopenClosed":
            Task {
                await reopenClosed()
            }
        case "recoveryArchive":
            Task {
                await showRecoveryArchive()
            }
        case "undo", "redo":
            if let input = NSApp.keyWindow?.firstResponder as? NSTextView {
                if id == "undo" {
                    input.undoManager?.undo()
                }
                else {
                    input.undoManager?.redo()
                }
            }
            else {
                // 候选尚未安全进入正文时，后续动作会丢失输入或沿旧坐标操作，确认失败必须原地停止。
                guard mainWindow?.editor.finishComposition() != false else {
                    return
                }
                performHistoryAction(backwards: id == "undo")
            }
        case "cancelHistoryAction":
            cancelHistoryAction()
            refreshUI()
            mainWindow?.status.stringValue = "历史动作准备已取消，正文与历史保留。"
        case "historyRetention":
            showHistoryRetention()
        case "lineSort": chooseLineSort()
        case "cancelLineSort":
            cancelLineSort()
            refreshUI()
            mainWindow?.status.stringValue = "排序准备已取消，正文与历史保留。"
        case "find", "replace", "findFiles", "findProjects":
            presentFind(
                replacing: id == "replace",
                inFiles: id == "findFiles",
                inProjects: id == "findProjects"
            )
        case "incrementalSearch": showIncrementalSearch()
        case "findMark": presentMarkPage()
        case "nextSearchMark", "previousSearchMark":
            navigateDocumentMarks(.search, backwards: id == "previousSearchMark")
        case "clearSearchMarks": clearSearchMarks()
        case "copySearchMarks": copyDocumentMarks(.group(.search))
        case "clearStyleMarks": clearDocumentStyles(.styles)
        case "clearAllMarks": clearDocumentStyles(.all)
        case "copyStyleMarks": copyDocumentMarks(.styles)
        case "copyAllMarks": copyDocumentMarks(.all)
        case "styleMatchCase", "styleWholeWord": toggleStyleMarkPreference(id)
        case "showSearchResults": mainWindow?.showSearchResultHistory()
        case "showToolOutput": mainWindow?.showToolOutput()
        case "hideResults": mainWindow?.setResultsVisible(false)
        case "closeIncrementalSearch": closeIncrementalSearch()
        case "incrementalNext", "incrementalPrevious":
            if let window = mainWindow, window.isIncrementalSearchVisible {
                window.incrementalSearch.publishQuery()
                searchIncrementally(
                    window.incrementalSearch.query,
                    options: window.incrementalSearch.options,
                    previous: id == "incrementalPrevious"
                )
            }
        case "findNext", "findPrevious":
            if let window = mainWindow, let nativeWindow = window.window, window.isIncrementalSearchVisible,
                NSApp.keyWindow === nativeWindow
                    || (nativeWindow.attachedSheet != nil && nativeWindow.attachedSheet === NSApp.keyWindow)
            {
                // 增量栏及其全文草稿拥有当前输入；草稿未确认时不借全局匹配命令执行另一份查询。
                guard !window.incrementalSearch.isEditingInput else {
                    return
                }
                window.incrementalSearch.publishQuery()
                searchIncrementally(
                    window.incrementalSearch.query,
                    options: window.incrementalSearch.options,
                    previous: id == "findPrevious"
                )
                return
            }
            if findWindow == nil {
                presentFind(replacing: false)
            }
            if let options = findWindow?.options {
                search(id == "findNext" ? "next" : "previous", options: options, directory: "", filters: "")
            }
        case "compositionBegan":
            // 系统候选接管键盘时先撤销补全，结束或取消组合不能复活旧候选。
            cancelCompletion()
            cancelTextTool()
            cancelRunCommandPreparation()
            suspendSearchForInput()
            mainWindow?.refreshSelectedTextHighlights()
        case "compositionEnded":
            refreshVisibleIncrementalHighlights()
            mainWindow?.refreshSelectedTextHighlights()
        case "selectionChanged":
            cancelTextTool()
            cancelRunCommandPreparation()
            cancelLineSort()
            cancelHistoryAction()
            cancelMultipleSelection()
            cancelColumnInsertion()
            // 用户位置和克隆焦点属于新的导航意图，等待中的旧增量结果不得再选择原位置。
            if incrementalTask != nil {
                cancelIncrementalSearch(resetOrigin: true)
                mainWindow?.incrementalSearch.feedback.stringValue = "光标或视图已改变，请继续查找。"
            }
            searchNavigationEvidence = nil
            searchNavigationGeneration = UUID()
            cancelCompletion()
            activeID = mainWindow?.editor.document.id
            refreshVisibleIncrementalHighlights()
            if findWindow?.page != .files {
                _ = refreshSearchPresentation()
            }
            refreshUI()
        case "complete", "completeWords", "completeLanguage", "signature": requestCompletion(id)
        case "typingAssistance": requestCompletion(automatic: true)
        case "completePath": requestPathCompletion()
        case "cancelReads": readIO.cancelReads()
        case "cancelTextTool":
            let preparing = textTools.task != nil
            cancelTextTool()
            cancelDigest()
            if preparing {
                mainWindow?.status.stringValue = "已取消待提交的文本转换。"
            }
        case "cancelExternalCommand": externalCommandTask?.cancel()
        case "nativePlugins": showNativePluginManager()
        case "fileTasks": showFileTasks()
        case "lastExternalOutput":
            if let output = lastExternalOutput {
                mainWindow?.showResults(output)
            }
        case "assistancePreferences": showAssistancePreferences()
        case "tabPreferences": showTabPreferences()
        case "indentationPreferences": showIndentationPreferences()
        case "pairPreferences": showPairPreferences()
        case "wordBoundaryPreferences": showWordBoundaryPreferences()
        case "delimiterSelectionPreferences": showDelimiterSelectionPreferences()
        case "dateTimePreferences": showDateTimePreferences()
        case "fileOpeningPreferences": showFileOpeningPreferences()
        case "largeDocumentSettings": showLargeDocumentSettings()
        case "webSearchPreferences": showWebSearchPreferences()
        case "searchOnInternet": searchOnInternet()
        case "importUserConfiguration": chooseUserConfigurationImport()
        case "exportUserConfiguration": chooseUserConfigurationExport()
        case "cancelUserConfiguration": cancelUserConfigurationOperation()
        case "selectConfiguredDelimiters":
            if let (_, _, editor) = quickFindContext(), let position = editor.primarySelection?.head {
                editor.selectInsideConfiguredDelimiters(at: position)
            }
        case "wrap":
            if let editor = mainWindow?.editor {
                setEditorSoftWrapping(editor.wrapLines ? .disable : .enable)
            }
        case "hideSelectedLines", "showManuallyHiddenLines":
            if let (_, _, editor) = quickFindContext(allowingStaleRectangle: true) {
                if id == "hideSelectedLines" {
                    editor.hideSelectedLines()
                }
                else {
                    editor.showManuallyHiddenLines()
                }
            }
        case "symbols":
            mainWindow?.editor.showSymbols.toggle()
            mainWindow?.editor.needsDisplay = true
        case "indentGuides", "longLineGuide":
            toggleReferenceGuide(id)
        case "modificationHistory":
            toggleModificationHistory()
        case "previousModification": navigateModification(.previous)
        case "nextModification": navigateModification(.next)
        case "zoomIn", "zoomOut", "zoomReset":
            mainWindow?.editor.zoomFont(by: id == "zoomReset" ? nil : (id == "zoomIn" ? 1 : -1))
        case "themeLight":
            chooseEditorAppearance(.light)
        case "themeDark":
            chooseEditorAppearance(.dark)
        case "themeSystem":
            chooseEditorAppearance(.system)
        case "fullscreen": mainWindow?.window?.toggleFullScreen(nil)
        case "overwrite":
            mainWindow?.editor.overwrite.toggle()
            refreshUI()
        case "rtl":
            if let editor = mainWindow?.editor {
                setDocumentWritingDirection(editor.rtl ? .leftToRight : .rightToLeft)
            }
        case "pin":
            active?.pinned.toggle()
            refreshUI()
        case "readOnly":
            if let active {
                setReadOnly(active, value: !active.buffer.isReadOnly)
            }
        case "beginEndSelection": markOrCompleteRangeSelection()
        case "beginEndRectangleSelection": markOrCompleteRangeSelection(rectangular: true)
        case "goto": gotoLine()
        case "importUDL": importUDL()
        case "exportUDL": exportUDL()
        case "newUDL": editUDL(creating: true)
        case "editUDL": editUDL(creating: false)
        case "duplicateUDL": duplicateUDL()
        case "deleteUDL":
            Task {
                await deleteUDL()
            }
        case "openSelection", "revealSelection", "openURL": openSelection(id)
        case "bookmark", "nextBookmark", "previousBookmark", "clearBookmarks", "invertBookmarks",
            "copyBookmarks", "deleteBookmarks", "deleteUnbookmarked", "cutBookmarks", "replaceBookmarks",
            "cancelBookmarkAction":
            bookmarkCommand(id)
        case "cancelMultipleSelection":
            cancelMultipleSelection()
            refreshUI()
        case "multipleSelectionCase", "multipleSelectionWord": toggleMultipleSelectionOption(id)
        case "dateTime": insertDateTime(.custom)
        case "dateTimeShort": insertDateTime(.short)
        case "dateTimeLong": insertDateTime(.long)
        case "columnEditor": columnEditor()
        case "cancelColumnEditor":
            cancelColumnInsertion()
            refreshUI()
        case "statistics": statistics()
        case "clipboardBegan":
            cancelLineSort()
            cancelColumnInsertion()
            cancelMultipleSelection()
            cancelHistoryAction()
            cancelQuickFind()
            clipboardRecordingGeneration = macroRecording && !macroPlaying ? macroRecordingGeneration : nil
        case "clipboardHistory": showClipboardHistory()
        case "clearClipboardHistory": clearClipboardHistory()
        case "clipboardCopyLine", "clipboardAdaptEndings": toggleClipboardOption(id)
        case "copyStyledHTML", "copyStyledRTF": copyStyledDocument(html: id == "copyStyledHTML")
        case "pasteAsPlainText": quickFindContext()?.2.pasteAsPlainText(nil)
        case "pasteHTMLSource": quickFindContext()?.2.pasteSpecial(.htmlSource)
        case "pasteRTFSource": quickFindContext()?.2.pasteSpecial(.rtfSource)
        case "pasteBinary": quickFindContext()?.2.pasteSpecial(.binary)
        case "copyBinary": quickFindContext()?.2.copy(nil)
        case "cutBinary": quickFindContext()?.2.cut(nil)
        case "cancelClipboard": mainWindow?.editor.cancelClipboardOperation()
        case "recordMacro":
            guard !macroPlaying, macroPlayback.task == nil else {
                return
            }
            guard macroRecording || quickFindContext() != nil else {
                return
            }
            macroRecording.toggle()
            if macroRecording {
                macroRecorder.reset()
                macroActions = []
            }
            refreshUI()
            refreshMacroLibraryPresentation()
        case "playMacro":
            startMacro(repetitions: 1)
        case "macroUntilEnd":
            startMacro(repetitions: 1, untilDocumentEnd: true)
        case "cancelMacro": cancelMacro()
        case "repeatMacro":
            if let value = SystemIntegration.prompt("重复宏", "输入执行次数（1–10000）", initial: "10"),
                let count = Int(value)
            {
                startMacro(repetitions: max(1, min(10000, count)))
            }
        case "saveMacro": saveMacro()
        case "loadMacro": loadMacro()
        case "macroLibrary": showMacroLibrary()
        case "keyboardMap": showKeyboardMap()
        case "saveNamedMacro": saveRecordingToLibrary()
        case "previewMacro": showTemporaryMacroPreview()
        case "run": configureRun()
        case "runCommands": showRunCommands()
        case "saveSession":
            Task {
                await saveSession()
            }
        case "openSession":
            if let url = SystemIntegration.chooseFiles().first {
                Task {
                    await loadSession(url)
                }
            }
        case "openAllRecent":
            Task {
                for path in recentFiles {
                    await openFile(URL(fileURLWithPath: path))
                }
            }
        case "clearRecent":
            recentFiles = []
            buildMenus()
        case "folder": chooseFolder()
        case "refreshFolder": directoryWorkspace?.refresh()
        case "directoryAutoMonitoring": toggleDirectoryMonitoring()
        case "closeFolder": directoryWorkspace?.stop()
        case "monitor":
            Task {
                await toggleMonitoring()
            }
        case "rename":
            Task {
                await renameDocument()
            }
        case "trash":
            Task {
                await trashDocument()
            }
        case "splitVertical", "splitHorizontal": mainWindow?.splitEditor(vertical: id == "splitVertical")
        case "moveDocumentToOtherPane":
            if let window = mainWindow, let active {
                moveWorkspaceTabToOtherPane(active, in: window)
            }
        case "focusOtherEditorPane":
            if let window = mainWindow, window.focusOtherEditorPane() {
                finishWorkspaceTabCycle()
                rememberWorkspaceTab(window.editor.document.id, in: window)
            }
        case "workspaceToolbar":
            if let window = mainWindow {
                window.setWorkspaceToolbarVisible(!window.isWorkspaceToolbarVisible)
            }
        case "workspaceFocusMode":
            if let window = mainWindow {
                window.setWorkspaceFocusMode(!window.isWorkspaceFocusMode)
            }
        case "workspaceWindowOnTop":
            if let window = mainWindow {
                window.setWorkspaceWindowOnTop(!window.isWorkspaceWindowOnTop)
            }
        case "unsplit": mainWindow?.removeSplit()
        case "syncVerticalScroll": toggleScrollSynchronization(vertical: true)
        case "syncHorizontalScroll": toggleScrollSynchronization(vertical: false)
        case "symbolsList": showSymbols()
        case "documentMap":
            if let window = mainWindow {
                window.setWorkspacePanelVisible(.documentMap, !window.isDocumentMapVisible)
                scheduleWorkspaceWindowLayout()
            }
        case "refreshStructure": requestStructure(force: true)
        case "closeStructure": closeStructure()
        case "previousEditLocation", "nextEditLocation":
            if let direction = EditLocationDirection(rawValue: id),
                let (_, _, editor) = quickFindContext(allowingStaleRectangle: true)
            {
                cancelQuickFind()
                let recording = macroRecording && !macroPlaying ? macroRecordingGeneration : nil
                if editor.navigateEditLocation(direction), let recording,
                    recording == macroRecordingGeneration
                {
                    appendRecordedMacroAction(.command(direction.rawValue))
                }
            }
        case "editLanguageKeywords": editLanguageKeywords()
        case "languageCapabilityReport": showLanguageCapabilityReport()
        case "detectLanguage":
            if let active {
                active.language =
                    registry?.detect(
                        filename: active.url?.lastPathComponent ?? active.name,
                        text: active.buffer.text
                    ) ?? "normal"
                active.languageExplicit = false
                mainWindow?.editor.refresh()
                refreshUI()
            }
        case "print": printDocument()
        case "printSelection": printDocument(selectionOnly: true)
        case "printImmediately": printDocument(immediately: true)
        case "printSettings": showPrintSettings()
        case "pageSetup": showPageSetup()
        case "exportHTML", "exportRTF": exportDocument(html: id == "exportHTML")
        case "markdownPreview": previewMarkdown()
        case "delimitedPreview": previewDelimitedText()
        case "compare": compareDocuments()
        case "compareFiles": compareFiles()
        case "compareDirectories": compareDirectories()
        case "cancelDocumentComparison": cancelDocumentComparison()
        case "characterConverter": characterConverter()
        case "hexConversionSettings": showHexConversionSettings()
        case "preferences": showPreferences()
        case "themePreferences": showThemePreferences()
        case "saveBackupPreferences": showSaveBackupPreferences()
        case "recoveryStoragePreferences": showRecoveryStoragePreferences()
        case "savedBackups": showSavedBackups()
        case "resetSidebarRecovery": resetSidebarRecovery()
        case "about":
            var details = [
                "macOS 文本与代码编辑器",
                "每秒自动保存、本机草稿恢复、Markdown 并排预览和多窗口编辑。",
            ]
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                details.append("版本 \(version)")
            }
            details.append("GPL-3.0-or-later")
            SystemIntegration.alert("关于 Nate", details.joined(separator: "\n"))
        case "help":
            SystemIntegration.alert(
                "使用 Nate",
                "⌘N 新建，⌘O 打开，⌘S 立即保存。\nCtrl+H 或 ⌘⇧H 打开替换。\n默认每秒自动保存已修改文件；临时文档写入独立恢复目录。\nOption 拖动建立列选，⌘ 单击添加光标。\n编码菜单区分重新解释与转换；外部冲突时暂停覆盖。"
            )
        case "quit": NSApp.terminate(nil)
        default: break
        }
    }
}
