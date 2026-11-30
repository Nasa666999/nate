import AppKit
import NateCore
import NateUI

@MainActor
struct DocumentMarkCopyPublication {
    let proof: MacroPlaybackProof
    let request: UUID
    let marks: UUID
    let pasteboard: Int

    /// 业务作用：宏从实际颜色复制恢复时复验剪贴板、标记和原视图，晚到的外来动作不能接续旧宏。
    /// 参数说明:
    /// - application: 当前持有颜色复制和窗口状态的应用。
    /// 返回：仍由同一次完整复制取得后继宏动作权限时为真。
    func matches(_ application: ApplicationController) -> Bool {
        application.markCopyGeneration == request && proof.matches(application)
            && proof.document.buffer.markGeneration == marks && NSPasteboard.general.changeCount == pasteboard
    }
}

extension ApplicationController {
    /// 业务作用：新的标记、清除、编辑或退出撤销旧标记文本复制，迟到输出不能覆盖系统剪贴板。
    /// 参数说明: 无。
    /// 返回：复制身份先失效，再取消后台任务并收回句柄。
    func cancelDocumentMarkCopy() {
        let pending = markCopyTask != nil
        markCopyGeneration = UUID()
        markCopyTask?.cancel()
        markCopyTask = nil
        if pending, !closing {
            markFeedback("标记文本复制已取消，剪贴板保留。")
        }
    }

    /// 业务作用：复制当前真实编辑视图所属文档的一个或多个颜色组，不改变查找输入、书签或正文。
    /// 参数说明:
    /// - command: 指定单色、五组样式或全部颜色的已验证命令。
    /// - playingMacro: 播放中还要在发布前复验当前宏的文档控制权和实际焦点。
    /// 返回：可等待的完整剪贴板发布。失效、取消或超限时保留剪贴板，结果为空。
    @discardableResult
    func copyDocumentMarks(
        _ command: DocumentMarkCopyCommand,
        playingMacro: Bool = false
    ) -> Task<DocumentMarkCopyPublication?, Never>? {
        cancelDocumentMarkCopy()
        guard let context = currentMarkEditor(modifying: false) else {
            return nil
        }
        let document = context.document
        let playback =
            playingMacro
            ? MacroPlaybackProof(document: document, window: context.window, editor: context.editor)
            : nil
        guard playback?.matches(self) != false else {
            return nil
        }
        let recording = macroRecording && !macroPlaying ? macroRecordingGeneration : nil
        let authority = SearchDocumentAuthority(document)
        let snapshot = document.buffer.markSnapshot
        let groups = command.includedStyles.map {
            snapshot.marks.ranges(for: $0)
        }
        let request = markCopyGeneration
        let clipboard = NSPasteboard.general.changeCount
        let current: @MainActor () -> Bool = {
            [weak self] in
            // 标记清除、正文修订与真实文档生命周期共同约束复制，稳定 UUID 不能复活旧正文。
            guard let self, !self.closing, !Task.isCancelled, self.markCopyGeneration == request,
                let document = authority.document,
                self.documents.contains(where: {
                    $0 === document
                }),
                authority.matches(document), document.buffer.markGeneration == snapshot.generation,
                playback?.matches(self) != false
            else {
                return false
            }
            return true
        }
        markFeedback("正在准备完整标记文本。")
        let task = Task<DocumentMarkCopyPublication?, Never> {
            [weak self] in
            guard let self else {
                return nil
            }
            defer {
                if self.markCopyGeneration == request {
                    self.markCopyTask = nil
                }
            }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try MarkedTextExport.prepare(
                        groups,
                        tree: snapshot.document.text,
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
                // 全文成功且三类权限仍成立后才更新剪贴板，新复制内容属于更新的用户意图。
                guard current() else {
                    if !self.closing, self.markCopyGeneration == request {
                        self.markFeedback("正文或标记已改变，未复制旧标记文本；剪贴板保留。")
                    }
                    return nil
                }
                let item = NSPasteboardItem()
                guard item.setString(result.text, forType: .string) else {
                    throw NateError.message("无法准备完整标记文本，剪贴板保留。")
                }
                let board = NSPasteboard.general
                guard board.changeCount == clipboard else {
                    self.markFeedback("剪贴板已改变，未覆盖新内容；可重新复制标记文本。")
                    return nil
                }
                board.clearContents()
                guard board.writeObjects([item]) else {
                    throw NateError.message("系统未接受标记文本，宏停止。")
                }
                if let recording, self.macroRecording, !self.macroPlaying,
                    self.macroRecordingGeneration == recording
                {
                    self.appendRecordedMacroAction(.command(command.rawValue))
                }
                self.markFeedback(
                    "已复制 \(result.fragments) 个标记片段。"
                        + (result.empty > 0 ? "\(result.empty) 个空匹配没有正文，未复制。" : "")
                )
                return DocumentMarkCopyPublication(
                    proof: MacroPlaybackProof(
                        document: document,
                        window: context.window,
                        editor: context.editor
                    ),
                    request: request,
                    marks: snapshot.generation,
                    pasteboard: board.changeCount
                )
            }
            catch {
                if current(), !(error is CancellationError) {
                    self.markFeedback(error.localizedDescription)
                }
                else if !self.closing, self.markCopyGeneration == request {
                    self.markFeedback("标记文本复制已停止，剪贴板保留。")
                }
                return nil
            }
        }
        markCopyTask = task
        return task
    }
}
