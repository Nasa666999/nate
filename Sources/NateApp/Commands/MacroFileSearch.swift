import Foundation
import NateCore
import NateSearch

extension ApplicationController {
    /// 业务作用：只录制已经完整执行的目录或项目范围，取消及部分完成不成为自动重放的动作。
    /// 参数说明:
    /// - scope: 本次真实使用的目录、项目及过滤原文。
    /// - options: 实际规范化后的全文搜索选项。
    /// - replacing: 是否实际执行替换流程。
    /// - generation: 启动时固定的宏录制代次。
    /// 返回：仍在同一次录制时追加有界可校验的语义动作。
    func recordFileSearch(
        _ scope: MacroFileSearchScope,
        options: SearchOptions,
        replacing: Bool,
        generation: UUID
    ) {
        guard macroRecording, !macroPlaying, macroRecordingGeneration == generation else {
            return
        }
        let command: MacroSearchCommand =
            if scope.directory != nil {
                replacing ? .replaceFiles : .files
            }
            else {
                replacing ? .replaceProjects : .projects
            }
        do {
            let action = try MacroSearchAction(
                command: command,
                options: options,
                stayAfterReplace: true,
                fileScope: scope
            )
            appendRecordedMacroAction(.search(action))
        }
        catch {
            mainWindow?.status.stringValue = "文件搜索未录入宏：" + error.localizedDescription
        }
    }

    /// 业务作用：播放按归档的范围取得当前真实项目或目录，经过正常文件搜索、确认与逐文件写入保护。
    /// 参数说明:
    /// - action: 宏保存的完整搜索及替换选项。
    /// - scope: 经过格式校验的目录、项目和过滤原文。
    /// - proof: 当前宏活动文档及控制代次。
    /// 返回：完整且仍有效的结果或替换结束为真。拒绝、取消和部分完成停止后续动作。
    func playFileSearchMacro(
        _ action: MacroSearchAction,
        scope: MacroFileSearchScope,
        proof: inout MacroPlaybackProof
    )
        async -> Bool
    {
        guard proof.matches(self), findWindow?.isEditingInput != true else {
            return false
        }
        let panels = scope.projects.map(\.index)
        let generations = panels.map { projectPanelStates[$0].generation }
        let source: FileSearchSource
        if let directory = scope.directory {
            source = .directory(URL(fileURLWithPath: directory, isDirectory: true))
        }
        else {
            let captures = scope.projects.compactMap { project -> ProjectSearchPanelCapture? in
                let state = projectPanelStates[project.index]
                guard state.operation == nil, let workspace = state.workspace else {
                    return nil
                }
                let path = state.url?.path
                // 旧面板编号可能已经用于不同工作区，只有明确的原路径或尚存的未命名定义才有资格。
                if let original = project.path {
                    guard path?.utf8.elementsEqual(original.utf8) == true else {
                        return nil
                    }
                }
                else if path != nil || state.generation != project.unsavedIdentity {
                    return nil
                }
                return ProjectSearchPanelCapture(
                    index: project.index,
                    workspace: workspace,
                    definitionPath: path,
                    selectedPaths: state.selectedPaths
                )
            }
            guard captures.count == scope.projects.count else {
                proof.window.status.stringValue = "宏已停止：请在原项目面板载入对应工作区。"
                return false
            }
            source = .projectReferences(captures)
        }
        _ = ensureFindWindow()
        suspendSearchForInput()
        let generation = macroPlayback.generation
        let request = queryGeneration
        let inputs = SearchRequestInput(findWindow)
        var expected = proof
        var completed = false
        let currentRequest: @MainActor () -> Bool = { [weak self] in
            guard let self else {
                return false
            }
            return !self.closing && self.macroPlaying && self.macroPlayback.generation == generation
                && self.queryGeneration == request && inputs.matches(self.findWindow)
                && zip(panels, generations).allSatisfy { index, identity in
                    self.projectPanelStates[index].generation == identity
                        && self.projectPanelStates[index].operation == nil
                }
        }
        searchFiles(
            source: source,
            filters: scope.filters,
            options: action.options,
            replacing: action.command == .replaceFiles || action.command == .replaceProjects,
            didEdit: { document in
                if document === expected.document {
                    // 正文事务已经发布，先同步同一视图的原选区投影再记录允许继续的代次。
                    expected.editor.refresh()
                    expected.advance()
                }
            },
            acceptConfirmation: {
                currentRequest() && expected.acceptSearchConfirmation(self)
            },
            completion: { success in
                completed = success && currentRequest() && expected.acceptFileSearchPresentation(self)
            },
            current: {
                currentRequest() && expected.matches(self)
            }
        )
        guard let task = searchTask else {
            return false
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard completed, currentRequest(), expected.matches(self)
        else {
            proof.window.status.stringValue = "宏已停止：文件搜索或替换未完整执行，请查看搜索结果与文件任务。"
            return false
        }
        proof = expected
        return true
    }
}
