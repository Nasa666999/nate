import NateCore
import NatePlatform

extension WorkspaceDocument {
    /// 业务作用：复制当前已绑定的文件位置，不访问磁盘、不把临时名称误当成路径。
    /// 参数说明:
    /// - command: 用户明确请求的文件名、路径或所在目录。
    /// 返回：稳定绑定的原字段或临时文档显示名称；绑定变化、关闭或缺少对应字段时为空。
    func copyableLocation(_ command: DocumentLocationCopyCommand) -> String? {
        // 正在交接路径或关闭的文档尚未确认最终绑定，旧路径不能发布为当前来源。
        guard !closing, !bindingChange else {
            return nil
        }
        let file = url.flatMap { candidate in
            candidate.isFileURL ? candidate : nil
        }
        let value: String?
        switch command {
        case .name: value = file?.lastPathComponent ?? name
        case .path: value = file?.path
        case .directory: value = file?.deletingLastPathComponent().path
        }
        guard let value, !value.isEmpty else {
            return nil
        }
        return value
    }
}

extension ApplicationController {
    /// 业务作用：原生菜单和回放按当前文档取明确位置字段，标签上下文继续沿右击文档处理。
    /// 参数说明:
    /// - command: 用户选择或宏明确记录的字段。
    /// - source: 右击标签时已取得的文档，省略时使用当前正文焦点。
    /// 返回：系统接受完整文本时为真；缺少字段或来源失效不触碰系统剪贴板。
    @discardableResult
    func copyDocumentLocation(_ command: DocumentLocationCopyCommand, from source: WorkspaceDocument? = nil)
        -> Bool
    {
        guard !closing, let document = source ?? quickFindContext(allowingStaleRectangle: true)?.0 else {
            return false
        }
        // 没有确认过的字段不能清空系统剪贴板或撤销原有复制请求。
        guard let text = document.copyableLocation(command) else {
            mainWindow?.status.stringValue = "当前文档没有可复制的文件位置。"
            return false
        }
        // 新复制收回编辑器旧剪贴板请求，系统变化计数会使尚未发布的相关书签和颜色请求失效。
        mainWindow?.editor.cancelClipboardOperation()
        guard SystemIntegration.publishPlainText(text) else {
            mainWindow?.status.stringValue = "系统未接受文档位置。"
            return false
        }
        if source == nil {
            appendRecordedMacroAction(.command(command.rawValue))
        }
        mainWindow?.status.stringValue = command.title + "成功。"
        return true
    }
}
