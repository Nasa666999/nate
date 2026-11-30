import Foundation
import NateCore
import NatePlatform
import NateUI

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
        case .name, .allNames: value = file?.lastPathComponent ?? name
        case .path, .allPaths: value = file?.path
        case .directory: value = file?.deletingLastPathComponent().path
        }
        guard let value, !value.isEmpty else {
            return nil
        }
        return value
    }
}

extension ApplicationController {
    /// 业务作用：确定当前文档或窗口的完整位置清单，供菜单资格及实际发布共同使用。
    /// 参数说明:
    /// - command: 用户选择或宏明确记录的范围与字段。
    /// - document: 当前文档或右击标签的实际来源。
    /// - window: 原发出命令的工作区窗口。
    /// 返回：按实际标签顺序去重的完整字段；路径未确认、空结果或超量时拒绝整份。
    func documentLocationValues(
        _ command: DocumentLocationCopyCommand,
        document: WorkspaceDocument,
        in window: EditorWindow
    ) throws -> [String] {
        guard command.isWindowList else {
            guard let value = document.copyableLocation(command) else {
                throw NateError.message("当前文档没有可复制的文件位置。")
            }
            return [value]
        }
        // 已分组时必须证实本窗口自己的标签集合，缺少分组不能退回其它窗口的文件。
        guard windowTabGroups.isEmpty || windowTabGroups[ObjectIdentifier(window)] != nil else {
            throw NateError.message("当前窗口的标签范围已失效。")
        }
        var seen: Set<UUID> = []
        var values: [String] = []
        var bytes = 0
        for tab in workspaceTabDocuments(in: window) where seen.insert(tab.buffer.id).inserted {
            // 任一有效标签正在关闭或交接路径时拒绝整份，避免向剪贴板发布残缺或已过时的清单。
            guard !tab.closing, !tab.bindingChange else {
                throw NateError.message("当前窗口有文档正在关闭或变更文件关联，请稍后重试。")
            }
            if command == .allPaths, tab.url == nil {
                continue
            }
            guard let value = tab.copyableLocation(command) else {
                throw NateError.message("当前窗口的文件位置清单不完整。")
            }
            let required = value.utf8.count + (values.isEmpty ? 0 : 1)
            guard required <= ClipboardLimits.contentBytes - bytes else {
                throw NateError.message("当前窗口的文件位置清单超过剪贴板容量。")
            }
            values.append(value)
            bytes += required
        }
        guard !values.isEmpty else {
            throw NateError.message("当前窗口没有可复制的文件位置。")
        }
        return values
    }

    /// 业务作用：原生菜单和回放按当前文档或窗口取值，标签上下文继续沿右击文档处理。
    /// 参数说明:
    /// - command: 用户选择或宏明确记录的字段。
    /// - source: 右击标签时已取得的文档，省略时使用当前正文焦点。
    /// 返回：系统接受完整文本时为真；缺少字段或来源失效不触碰系统剪贴板。
    @discardableResult
    func copyDocumentLocation(_ command: DocumentLocationCopyCommand, from source: WorkspaceDocument? = nil)
        -> Bool
    {
        guard !closing, let window = mainWindow,
            let document = source ?? quickFindContext(allowingStaleRectangle: true)?.0,
            source == nil || !command.isWindowList
        else {
            return false
        }
        let text: String
        do {
            let values = try documentLocationValues(command, document: document, in: window)
            text = values.joined(separator: "\n")
        }
        catch {
            // 没有确认过的完整字段不能清空系统剪贴板或撤销原有复制请求。
            window.status.stringValue = error.localizedDescription
            return false
        }
        // 新复制收回编辑器旧剪贴板请求，系统变化计数会使尚未发布的相关书签和颜色请求失效。
        window.editor.cancelClipboardOperation()
        guard SystemIntegration.publishPlainText(text) else {
            window.status.stringValue = "系统未接受文档位置。"
            return false
        }
        if source == nil {
            appendRecordedMacroAction(.command(command.rawValue))
        }
        window.status.stringValue = command.title + "成功。"
        return true
    }
}
