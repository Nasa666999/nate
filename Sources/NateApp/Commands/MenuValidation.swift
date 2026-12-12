import AppKit
import NateCore
import NateUI

extension ApplicationController {
    /// 业务作用：菜单启用与选中状态反映当前焦点和编辑权限。
    /// 参数说明:
    /// - menuItem: 待验证项目。
    /// 返回：只读文档不能执行正文写入，查找框撤销保持自身上下文。
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let id = menuItem.representedObject as? String else {
            return true
        }
        if id == "openInDefaultApplication" || id == "openParentInTerminal" {
            return activeSystemFile() != nil
        }
        if id == "moveDocumentToOtherPane" {
            guard let window = mainWindow, let active else {
                return false
            }
            return canMoveWorkspaceTabToOtherPane(active, in: window)
        }
        if id.hasPrefix("paragraph:") || id.hasPrefix("subword:") || id.hasPrefix("pageEdge:")
            || EditorCommand(rawValue: id)?.wrappedLineEdge != nil
        {
            return quickFindContext() != nil
        }
        if id == "previousEditLocation" || id == "nextEditLocation" {
            return quickFindContext(allowingStaleRectangle: true) != nil
        }
        let legacyLineCommand = id.hasPrefix("edit:") ? TextCommand(rawValue: String(id.dropFirst(5))) : nil
        if let command = LineEditCommand(archiveName: legacyLineCommand?.rawValue ?? id) {
            guard let (source, _, _) = quickFindContext(), !source.buffer.isReadOnly else {
                return false
            }
            switch command {
            case .splitPhysicalLines:
                return source.buffer.selectionState?.selectedPhysicalRows(in: source.buffer.text) != nil
            case .moveLineUp, .moveLineDown:
                return PreparedPhysicalLineMove.isAvailable(command, in: source.buffer.snapshot)
            case .blankAbove, .blankBelow:
                return true
            }
        }
        if CommentEditCommand(rawValue: id) != nil {
            return quickFindContext()?.0.buffer.isReadOnly == false
        }
        if let command = ActiveTabMoveCommand(rawValue: id) {
            return canMoveActiveTab(command)
        }
        if case .position(let position) = TabNavigationCommand(rawValue: id) {
            return positionalTabDestination(position) != nil
        }
        if id == "hideSelectedLines" || id == "showManuallyHiddenLines" {
            guard let (_, _, editor) = quickFindContext(allowingStaleRectangle: true) else {
                return false
            }
            return id == "hideSelectedLines" ? editor.canHideSelectedLines : editor.hasManuallyHiddenLines
        }
        if let command = FunctionListAssociationCommand(rawValue: id) {
            return canManageFunctionListAssociations(command)
        }
        if let command = LanguageXMLOverrideCommand.named(id) {
            return canManageLanguageXML(command)
        }
        if id == "editLanguageKeywords" {
            return canEditLanguageKeywords
        }
        if id == "languageCapabilityReport" {
            return registry != nil && !closing
        }
        if let (action, encoding) = ANSIEncodingMenuCommand.resolve(id) {
            guard !closing, let active, !active.closing, !active.bindingChange,
                !active.buffer.isEditingSuspended, mainWindow?.hasMarkedEditorInput != true
            else {
                return false
            }
            menuItem.state = active.encoding == encoding ? .on : .off
            return action == .convert ? !active.buffer.isReadOnly : active.url != nil
        }
        if id.hasPrefix("activate:") {
            let fields =
                menuItem.identifier?.rawValue.split(separator: ".", omittingEmptySubsequences: false) ?? []
            guard let documentID = UUID(uuidString: String(id.dropFirst("activate:".count))),
                fields.count == 2, let source = UUID(uuidString: String(fields[0])),
                UUID(uuidString: String(fields[1])) == documentID,
                source == mainWindow?.tabOrderIdentity,
                workspaceTabIDs(in: mainWindow).contains(documentID),
                documents.contains(where: {
                    $0.buffer.id == documentID
                })
            else {
                return false
            }
            menuItem.state = documentID == activeID ? .on : .off
            return !closing
        }
        if id.hasPrefix("documentListOrder:") {
            guard !closing, let window = mainWindow, !documents.isEmpty,
                menuItem.identifier?.rawValue == window.tabOrderIdentity.uuidString,
                let order = DocumentListOrder(rawValue: String(id.dropFirst("documentListOrder:".count)))
            else {
                return false
            }
            menuItem.state = window.documentListOrder == order ? .on : .off
            return true
        }
        if id == "documentList" {
            return !closing && mainWindow != nil && !documents.isEmpty
        }
        if id == "workspaceFocusMode" {
            guard !closing, let window = mainWindow else {
                return false
            }
            menuItem.state = window.isWorkspaceFocusMode ? .on : .off
            return window.canChangeWorkspaceFocusMode
        }
        if id == "directoryAutoMonitoring" {
            menuItem.state = directoryMonitoringEnabled() ? .on : .off
            return !closing
        }
        if id == "workspaceToolbar" || id == "workspaceWindowOnTop" {
            guard !closing, let window = mainWindow else {
                return false
            }
            let enabled =
                id == "workspaceToolbar" ? window.isWorkspaceToolbarVisible : window.isWorkspaceWindowOnTop
            menuItem.state = enabled ? .on : .off
            return id != "workspaceToolbar" || !window.isWorkspaceFocusMode
        }
        if id == "focusOtherEditorPane" {
            return !closing && mainWindow?.window?.attachedSheet == nil
                && mainWindow?.hasDualEditorViews == true
                && mainWindow?.searchResults.isEditingInput == false
        }
        if id == "documentMap" {
            guard !closing, let window = mainWindow else {
                return false
            }
            menuItem.state = window.isDocumentMapVisible ? .on : .off
            return true
        }
        if id == "documentListSearch" {
            guard !closing, let window = mainWindow, window.window?.attachedSheet == nil,
                !workspaceTabIDs(in: window).isEmpty
            else {
                return false
            }
            let source = menuItem.identifier?.rawValue ?? ""
            let prefix = "nate.documentListSearch."
            return !source.hasPrefix(prefix) || source == prefix + window.tabOrderIdentity.uuidString
        }
        if id.hasPrefix("tabSwitchOrder:") {
            guard !closing, mainWindow != nil,
                let order = WorkspaceTabSwitchOrder(rawValue: String(id.dropFirst("tabSwitchOrder:".count)))
            else {
                return false
            }
            menuItem.state = workspaceTabSwitchOrder == order ? .on : .off
            return true
        }
        if id == "newWindow" || id == "cloneToWindow" {
            return !closing && editorWindows.count < 32
                && (id == "newWindow" ? documents.count < 1024 : active?.closing == false)
        }
        if id == "moveTabToWindow" {
            return !closing && editorWindows.count > 1 && active?.closing == false
        }
        if id.hasPrefix("workspacePanelPlacement:") {
            guard !closing, let window = mainWindow,
                let (panel, placement) = workspacePanelPlacementCommand(id)
            else {
                return false
            }
            menuItem.state = window.workspacePanelPlacement(panel) == placement ? .on : .off
            return panel != .results || !window.searchResults.isEditingInput
        }
        if id.hasPrefix("tabLayout:") {
            guard !closing, mainWindow != nil,
                let mode = DocumentTabLayout(rawValue: String(id.dropFirst("tabLayout:".count)))
            else {
                return false
            }
            menuItem.state = currentDocumentTabLayoutPreference().isSelected(mode) ? .on : .off
            return true
        }
        if id.hasPrefix("savedRun:") {
            return !closing && runCommands.ready && runCommands.task == nil
                && runCommands.prepareTask == nil && runCommands.importTask == nil
                && externalCommandTask == nil && active != nil
                && runCommands.library.commands.contains(where: {
                    "savedRun:" + $0.id.uuidString == id
                })
        }
        if let enabled = validateClipboardMenu(menuItem, id: id) {
            return enabled
        }
        if let location = DocumentLocationCopyCommand(rawValue: id) {
            guard let (document, window, _) = quickFindContext(allowingStaleRectangle: true) else {
                return false
            }
            return (try? documentLocationValues(location, document: document, in: window)) != nil
        }
        if id == "cancelTextTool" {
            return textTools.task != nil || digests.task != nil
        }
        if id == "delimitedPreview" || id == "statistics" {
            return quickFindContext(allowingStaleRectangle: true) != nil
        }
        if id == "copyStyledHTML" || id == "copyStyledRTF" {
            return canCopyStyledDocument
        }
        if id == "characterConverter" || id == "hexConversionSettings" {
            return !closing && mainWindow?.hasMarkedEditorInput != true
        }
        if id.hasPrefix("digest:") {
            guard !closing, mainWindow?.hasMarkedEditorInput != true else {
                return false
            }
            if id.hasSuffix(":selection") {
                guard textTools.task == nil, let (_, _, editor) = quickFindContext(),
                    let state = editor.viewSelectionState, state.entries.count == 1,
                    case .stream = state.shape, let entry = state.entries.first,
                    !entry.selection.range.isEmpty, entry.selection.virtualColumn == 0
                else {
                    return false
                }
                return true
            }
            return digests.task == nil
        }
        if ["print", "printImmediately", "printSelection", "printSettings", "pageSetup"].contains(id) {
            guard !closing, !printing.busy, let document = active, !document.closing,
                !document.buffer.isEditingSuspended, mainWindow?.hasMarkedEditorInput == false
            else {
                return false
            }
            if id == "printSelection" {
                guard let (_, _, editor) = quickFindContext(), let state = editor.viewSelectionState,
                    state.entries.count == 1, case .stream = state.shape,
                    let entry = state.entries.first, !entry.selection.range.isEmpty,
                    entry.selection.virtualColumn == 0
                else {
                    return false
                }
            }
            return true
        }
        if id.hasPrefix("tool:") {
            let digest = ["tool:md5", "tool:sha1", "tool:sha256", "tool:sha512"].contains(id)
            guard textTools.task == nil, let (document, _, editor) = quickFindContext(),
                digest || !document.buffer.isReadOnly,
                let state = editor.viewSelectionState, state.entries.count == 1,
                case .stream = state.shape, state.entries.first?.selection.virtualColumn == 0
            else {
                return false
            }
            return true
        }
        if let enabled = validateMacroMenu(menuItem, id: id) {
            return enabled
        }
        if id == "resetSidebarRecovery" {
            return !closing && recovery != nil && !sidebarRecovery.loading && sidebarRecovery.task == nil
        }
        if id == "pausedWorkspaces" {
            return !closing && applicationSupport != nil && pausedWorkspace.task == nil
        }
        if id == "cancelPausedWorkspaceImport" {
            return !closing && pausedWorkspace.task != nil && !pausedWorkspace.published
        }
        if id == "columnEditor" {
            return !closing && columnEditing.task == nil && quickFindContext() != nil
                && active?.buffer.isReadOnly == false
        }
        if EditorCommand(rawValue: id)?.isRectangleExtension == true {
            return !closing && quickFindContext()?.2.canExtendRectangle == true
        }
        if id == "cancelColumnEditor" {
            return columnEditing.task != nil
        }
        if id == "cancelLineSort" {
            return lineSorting.task != nil
        }
        if id == "lineSort" || id.hasPrefix("sort:") {
            return lineSorting.task == nil && quickFindContext() != nil && active?.buffer.isReadOnly == false
        }
        if id == "cancelHistoryAction" {
            return historyAction.task != nil
        }
        if let enabled = validateStyleMarkMenu(menuItem, id: id) {
            return enabled
        }
        if let enabled = validateBookmarkMenu(id) {
            return enabled
        }
        if let enabled = validateSelectedTextHighlightMenu(menuItem, id: id) {
            return enabled
        }
        if let enabled = validateQuickFindMenu(id) {
            return enabled
        }
        if id == "searchOnInternet" {
            return webSearchAvailable()
        }
        if let enabled = validateConfigurationAndComparisonMenu(id) {
            return enabled
        }
        if let mode = MarkdownPreviewMode(command: id) {
            menuItem.state = active?.markdownPreviewMode == mode ? .on : .off
            guard !closing, let active, active.supportsMarkdownPreview, let mainWindow else {
                return false
            }
            return markdownModePreservesInput(mode, for: active, in: mainWindow)
        }
        if id == "markdownScrollSynchronization" {
            menuItem.state = active?.markdownScrollSynchronization == true ? .on : .off
            return !closing && active?.supportsMarkdownPreview == true
                && active?.markdownPreviewMode == .split
        }
        if let enabled = validateScrollSynchronizationMenu(menuItem, id: id) {
            return enabled
        }
        if let enabled = validateMultipleSelectionMenu(menuItem, id: id) {
            return enabled
        }
        if id == "beginEndSelection" || id == "beginEndRectangleSelection" {
            let rectangular = id == "beginEndRectangleSelection"
            guard let (_, _, editor) = quickFindContext(allowingStaleRectangle: !rectangular) else {
                menuItem.state = .off
                return false
            }
            let marked =
                rangeSelectionAnchor.map {
                    $0.matches(editor) && ($0.rectangle != nil) == rectangular
                } == true
            menuItem.state = marked ? .on : .off
            return true
        }
        if let action = foldAction(for: id) {
            guard !closing, let window = mainWindow, NSApp.keyWindow === window.window,
                let editor = NSApp.keyWindow?.firstResponder as? EditorView, editor === window.editor
            else {
                return false
            }
            return editor.foldingAvailable(action)
        }
        if ["matchingBracket", "selectBracketPair", "selectInsideBracket"].contains(id) {
            guard !closing, let window = mainWindow, NSApp.keyWindow === window.window,
                let editor = NSApp.keyWindow?.firstResponder as? EditorView, editor === window.editor,
                !editor.document.isEditingSuspended
            else {
                return false
            }
            switch id {
            case "matchingBracket": return editor.bracketNavigationAvailable(.jump)
            case "selectBracketPair": return editor.bracketNavigationAvailable(.selectPair)
            default: return editor.bracketNavigationAvailable(.selectInside)
            }
        }
        if id.hasPrefix("language:") {
            menuItem.state = active?.language == String(id.dropFirst(9)) ? .on : .off
        }
        if id == "readOnly" {
            menuItem.state = active?.buffer.isReadOnly == true ? .on : .off
        }
        if id == "wrap" {
            menuItem.state = mainWindow?.editor.wrapLines == true ? .on : .off
            return quickFindContext(allowingStaleRectangle: true) != nil
        }
        if id == "rtl" {
            menuItem.state = mainWindow?.editor.rtl == true ? .on : .off
            return quickFindContext(allowingStaleRectangle: true) != nil
        }
        if id == "indentGuides" || id == "longLineGuide" {
            let selected =
                id == "indentGuides"
                ? mainWindow?.editor.showIndentGuides == true : mainWindow?.editor.longLineColumn != nil
            menuItem.state = selected ? .on : .off
            return !closing && mainWindow != nil
        }
        if id == "modificationHistory" {
            menuItem.state = mainWindow?.editor.showModificationHistory == true ? .on : .off
            return !closing && mainWindow != nil
        }
        if ModificationNavigation(rawValue: id) != nil {
            return quickFindContext(allowingStaleRectangle: true) != nil
                && active?.buffer.modificationSnapshot != nil
        }
        if id == "symbols" {
            menuItem.state = mainWindow?.editor.showSymbols == true ? .on : .off
        }
        if id == "symbolsList" {
            menuItem.state = mainWindow?.isStructureVisible == true ? .on : .off
        }
        if id == "cancelExternalCommand" {
            return externalCommandTask != nil
        }
        if id == "nativePlugins" {
            return !closing
        }
        if id == "lastExternalOutput" {
            return lastExternalOutput != nil
        }
        if id == "undo" {
            return (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager?.canUndo
                ?? (historyAction.task == nil && quickFindContext() != nil && active?.buffer.canUndo == true)
        }
        if id == "redo" {
            return (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager?.canRedo
                ?? (historyAction.task == nil && quickFindContext() != nil && active?.buffer.canRedo == true)
        }
        if id.hasPrefix("edit:"), let command = TextCommand(rawValue: String(id.dropFirst(5))) {
            if command.lineEndingTarget != nil {
                return textTools.task == nil && active?.buffer.isReadOnly == false
            }
            // 当前正文自己的输入法候选可以先确认，再按新产生的实际选择执行普通大小写。
            if command.isBasicCaseConversion, textTools.task == nil, let editor = mainWindow?.editor,
                editor.hasMarkedText(), NSApp.keyWindow?.firstResponder === editor,
                active?.buffer.isReadOnly == false
            {
                return true
            }
            if command.requiresTextPreparation {
                guard textTools.task == nil, let (document, _, _) = quickFindContext(),
                    !document.buffer.isReadOnly
                else {
                    return false
                }
                if command.isBasicCaseConversion || command.isWordSentenceCase {
                    if command.isBasicCaseConversion, document.buffer.selectionState?.singleStreamRange != nil
                    {
                        return true
                    }
                    return document.buffer.selections.contains { !$0.range.isEmpty }
                }
                if command == .duplicate || command == .deleteLines {
                    return document.buffer.selectionState?.hasOrdinaryByteSelections == true
                }
                if command == .joinLines {
                    return document.buffer.selectionState?.selectedLineJoinRange(in: document.buffer.text)
                        != nil
                }
                return document.buffer.selectionState?.singleStreamRange != nil
            }
            if command.isSelectionMask {
                guard let (document, _, _) = quickFindContext(), !document.buffer.isReadOnly else {
                    return false
                }
                return document.buffer.selections.contains { !$0.range.isEmpty }
            }
        }
        if id.hasPrefix("edit:") || id == "columnEditor" {
            return active?.buffer.isReadOnly == false
        }
        if ["trash", "rename", "reload", "monitor"].contains(id) {
            return active?.url != nil
        }
        return true
    }
}
