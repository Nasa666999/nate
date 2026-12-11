import AppKit
import NateCore
import NatePlatform
import NateSyntax
import NateUI

extension ApplicationController {
    /// 业务作用：将实际文档与保存通道状态显示到标签、标题和状态栏。
    /// 参数说明: 无。
    /// 返回：不更改焦点、选区或视口。
    func refreshUI() {
        refreshLiveComparisons()
        directoryWorkspace?.setAutomaticMonitoring(directoryMonitoringEnabled())
        guard let active, let window = mainWindow else {
            return
        }
        let words = currentWordBoundaries()
        let wordRulesChanged = window.editor.wordBoundaries != words
        if wordRulesChanged {
            // 外部偏好更改与显式设置具有相同发布边界，旧规则计算不能在新规则下继续导航。
            cancelQuickFind()
            cancelMultipleSelection()
            cancelIncrementalSearch(resetOrigin: true)
        }
        window.setWordBoundaries(words)
        window.setDelimiterSelectionSettings(currentDelimiterSelectionSettings())
        findWindow?.setWordBoundaries(words)
        if wordRulesChanged {
            refreshVisibleIncrementalHighlights()
        }
        window.refreshSelectedTextHighlights()
        renderWorkspaceTabs()
        window.window?.title = active.name + " — Nate"
        window.window?.representedURL = active.url
        applyCurrentTabSettings()
        window.setIndentationSettings(currentIndentationSettings())
        window.setPairInsertionSettings(currentPairSettings())
        let head = active.buffer.primarySelection?.head ?? 0
        let line = active.buffer.text.lineNumber(at: head)
        let lineStart = active.buffer.text.lineStart(line)
        let column: String
        if head - lineStart > 1_048_576 {
            // 超长行状态更新不能在每次输入时复制整段前缀，单位在界面中明确标出。
            column =
                "\((active.buffer.text.utf16Offset(byte: head) ?? 0) - (active.buffer.text.utf16Offset(byte: lineStart) ?? 0) + 1) UTF-16"
        }
        else {
            column = String(active.buffer.text.text(in: ByteRange(lineStart, head)).count + 1)
        }
        let selectionCount = active.buffer.selections.reduce(0) {
            $0 + $1.range.count
        }
        let state: String
        if let recoveryError = active.recoveryError {
            state =
                "⚠ 恢复保存失败：" + recoveryError
                + (active.failure.map {
                    "；原文件：" + $0
                } ?? "")
        }
        else if let operation = active.saveOperation?.snapshot, operation.finished == nil {
            state = fileTaskStatus(operation) + " · " + fileTaskStage(operation.stage)
        }
        else if let failure = active.failure {
            state = (active.recoveryRevision == active.buffer.revision ? "恢复副本已保存；原文件：" : "⚠ 原文件：") + failure
        }
        else {
            state = active.isDirty ? "待保存" : active.state
        }
        let protection = !recoveryReady ? "⚠ 恢复保护不可用 · " : !autosaveEnabled ? "自动保存已暂停 · " : ""
        let suspension =
            active.editingSuspensionStatus.map {
                $0 + " │ "
            } ?? ""
        let recoveryState =
            active.url != nil && recoveryReady && active.recoveryError == nil
            ? " · " + (active.recoveryRevision == active.buffer.revision ? "恢复正文已保存" : "恢复正文待保存") : ""
        let structureState: String
        if window.editor.document.id == active.buffer.id {
            let editor = window.editor
            let structure: String? =
                editor.layoutAnalysisStatus ?? editor.rectangleLayoutStatus ?? editor.bracketAnalysisStatus
                ?? editor.foldingAnalysisStatus
            let syntax: String? = structure ?? editor.syntaxAnalysisStatus
            let marks: String? = syntax ?? editor.markDisplayStatus
            let temporary: String? = marks ?? editor.textHighlightDisplayStatus
            let selected: String? =
                temporary ?? editor.selectedTextHighlightStatus ?? editor.referenceGuideStatus
                ?? editor.modificationDisplayStatus ?? editor.textLinkStatus
                ?? active.buffer.modificationStatus
            let preferences: String? =
                selected ?? selectedTextPreferences.failure ?? tabPreferences.warning ?? tabPreferences
                .layoutWarning
                ?? indentationPreferences.warning
                ?? pairPreferences.warning
            let files: String? =
                preferences ?? fileOpeningPreferences.warning ?? fileOpeningPreferences.recentWarning
            let configuration: String? =
                files ?? documentComparison.failure ?? userConfiguration.failure
                ?? userConfiguration.searchWarning
            let sidebar: String? = configuration ?? sidebarRecovery.failure ?? windowRecovery.failure
            let importing: String? = pausedWorkspace.task != nil ? "正在导入保留工作区…" : nil
            let matching: String? = sidebar ?? multipleSelection.failure
            let status: String? = matching ?? pausedWorkspace.failure ?? importing
            structureState =
                status.map {
                    " · " + $0
                } ?? ""
        }
        else {
            structureState = ""
        }
        let folded = window.editor.foldedRegionCount
        let foldState = folded > 0 ? " · 已收起 \(folded) 处" : ""
        let lineEnding = active.buffer.format.lineEnding.rawValue.uppercased()
        let readOnly = active.buffer.isReadOnly ? "只读" : "可编辑"
        let inputMode = window.editor.overwrite ? "OVR" : "INS"
        let pausedOptions = window.editor.largeDocumentSuspensions
        let featureNames: [(LargeDocumentSuspensions, String)] = [
            (.highlights, "高亮"),
            (.automaticCompletion, "自动补全"),
            (.documentMap, "文档地图"),
            (.bracketMatching, "自动括号匹配"),
            (.textLinks, "链接识别"),
        ]
        let paused =
            pausedOptions.isEmpty
            ? ""
            : " · 大文件模式暂停"
                + featureNames.filter { pausedOptions.contains($0.0) }.map(\.1).joined(separator: "、")
        window.documentFormatStatus.stringValue = "\(active.encoding.name) · 新行 \(lineEnding) · \(readOnly)"
        window.documentFormatStatus.toolTip = window.documentFormatStatus.stringValue
        window.status.stringValue =
            "  \(suspension)\(registry?.language(active.language)?.name ?? active.language)  │  Ln \(line + 1), Col \(column)  ·  选区 \(selectionCount) B / \(active.buffer.selections.count)  │  \(active.buffer.text.lineCount) 行 · \(active.buffer.text.byteCount) B  │  \(inputMode)  │  \(protection)\(state)\(recoveryState)\(structureState)\(foldState)\(paused)"
            + (macroRecorder.notice.map {
                " │ " + $0
            } ?? "")
        window.status.toolTip = window.status.stringValue + "\n单击处理保存状态、重试或外部冲突。"
        if window.isStructureVisible {
            requestStructure()
        }
    }

    /// 业务作用：各窗口按自己的标签顺序呈现，标签状态来自唯一登记的共享文档。
    /// 参数说明: 无。
    /// 返回：同步标签及窗口标题，后台窗口仍保留自身编辑视图与焦点。
    private func renderWorkspaceTabs() {
        let presentations = documents.map {
            TabPresentation(
                id: $0.buffer.id,
                title: $0.name,
                path: $0.url?.path,
                selected: false,
                pinned: $0.pinned,
                dirty: $0.isDirty,
                failed: $0.failure != nil || $0.recoveryError != nil,
                readOnly: $0.buffer.isReadOnly,
                markdownMode: $0.supportsMarkdownPreview ? $0.markdownPreviewMode : nil
            )
        }
        let byID = Dictionary(uniqueKeysWithValues: presentations.map { ($0.id, $0) })
        let documentsByID = Dictionary(uniqueKeysWithValues: documents.map { ($0.buffer.id, $0) })
        let windows = editorWindows
        let performance = currentLargeDocumentSettings().presentation
        for window in windows {
            window.applyLargeDocumentPolicy(performance)
            let id = window === mainWindow ? activeID : window.editor.document.id
            refreshMarkdownTabPreview(in: window, document: id.flatMap { documentsByID[$0] })
            window.setTabTransferAvailable(windows.count > 1)
            window.updateTabs(
                workspaceTabIDs(in: window).compactMap {
                    guard var tab = byID[$0] else {
                        return nil
                    }
                    tab.selected = $0 == id
                    return tab
                }
            )
            if window !== mainWindow, let id, let document = documentsByID[id] {
                window.window?.title = document.name + " — Nate"
                window.window?.representedURL = document.url
            }
            for editor in window.visibleEditorViews {
                if let document = documentsByID[editor.document.id] {
                    applyLanguagePresentation(for: document, in: editor)
                }
            }
        }
    }

    /// 业务作用：按每个实际分屏的正文绑定语言，另一分屏的不同文档使用自己的词法和主题。
    /// 参数说明:
    /// - document: 已绑定到窗口的实际文档。
    /// - editor: 显示该正文的具体分屏。
    /// 返回：当前视图采用相应原生词法或用户定义语言，保留独立选择和焦点。
    private func applyLanguagePresentation(for document: WorkspaceDocument, in editor: EditorView) {
        editor.language = registry?.language(document.language)
        if document.language == "markdown" {
            let dark = editor.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            editor.userLanguage =
                userLanguages[dark ? "udl:Markdown (preinstalled dark mode)" : "udl:Markdown (preinstalled)"]
        }
        else {
            editor.userLanguage = userLanguages[document.language]
        }
    }
}
