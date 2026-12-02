import AppKit
import NateStorage
import NateUI

extension ApplicationController {
    /// 业务作用：只从活动窗口内仍有稳定磁盘关联的正文取得系统打开目标。
    /// 参数说明: 无。
    /// 返回：当前原生窗口、已绑定文档以及校验过的原文件 URL；无稳定目标时为空。
    func activeSystemFile() -> (EditorWindow, WorkspaceDocument, URL)? {
        // 关闭和路径切换期间不能把临时文件名、旧关联或另一窗口的文档交给外部应用。
        guard !closing, let window = mainWindow, isWorkspaceWindowAvailable(window),
            let document = active, window.editor.document === document.buffer,
            !document.closing, !document.bindingChange, let url = document.url,
            (try? FileStorage.validateFileURL(url)) != nil
        else {
            return nil
        }
        return (window, document, url)
    }

    /// 业务作用：通过 macOS 打开已关联文件或其所在目录，保留正文、输入和保存通道的现有状态。
    /// 参数说明:
    /// - command: 打开原文件或在 Terminal 打开父目录的明确命令。
    /// 返回：系统接收原生文件 URL；缺少处理应用或打开失败时，在发起窗口显示原因。
    func openDocumentWithSystem(_ command: String) {
        guard let (window, document, url) = activeSystemFile() else {
            return
        }
        let workspace = NSWorkspace.shared
        switch command {
        case "openInDefaultApplication":
            if !workspace.open(url) {
                window.status.stringValue = "无法用默认应用打开“\(document.name)”"
            }
        case "openParentInTerminal":
            guard let terminal = workspace.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
            else {
                window.status.stringValue = "macOS 未找到 Terminal 应用"
                return
            }
            let generation = document.targetGeneration
            let reportFailure: @MainActor @Sendable (String) -> Void = {
                [weak self, weak window, weak document] message in
                // 系统返回时焦点或磁盘关联可能已变，旧错误不能覆盖后来文档的状态。
                guard let self, let window, let document,
                    let (owner, current, _) = self.activeSystemFile(),
                    owner === window, current === document, document.targetGeneration == generation
                else {
                    return
                }
                window.status.stringValue = "无法在终端打开所在目录：\(message)"
            }
            // 目录作为文件 URL 交给 Terminal，空格、换行及命令字符只属于路径本身。
            workspace.open(
                [url.deletingLastPathComponent()],
                withApplicationAt: terminal,
                configuration: NSWorkspace.OpenConfiguration()
            ) {
                _,
                error in
                guard let error else {
                    return
                }
                let message = error.localizedDescription
                Task { @MainActor in
                    reportFailure(message)
                }
            }
        default:
            break
        }
    }
}
