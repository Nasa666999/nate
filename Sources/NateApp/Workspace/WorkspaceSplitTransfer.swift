import NateUI

extension ApplicationController {
    /// 业务作用：只有原窗口仍拥有该标签且能安全交接输入，才能将正文换到另一分屏。
    /// 参数说明:
    /// - document: 菜单实际指定的工作区文档。
    /// - window: 当前持有该标签的原窗口。
    /// 返回：目标文档有效且需要时有可用伴随标签或新文档容量则为真。
    func canMoveWorkspaceTabToOtherPane(_ document: WorkspaceDocument, in window: EditorWindow) -> Bool {
        !closing && !document.closing && mainWindow === window && isWorkspaceWindowAvailable(window)
            && workspaceTabIDs(in: window).contains(document.buffer.id) && window.canMoveDocumentToOtherPane
            && (!window.needsCompanionForPaneMove(document.buffer) || documents.count < 1024
                || workspaceTabDocuments(in: window).contains { $0 !== document && !$0.closing })
    }

    /// 业务作用：移动可见或后台标签到另一分屏，内容及保存身份继续由工作区唯一登记。
    /// 参数说明:
    /// - document: 用户从视图菜单或标签右键明确选择的正文。
    /// - window: 发起动作的实际编辑窗口。
    /// 返回：成功后激活同一正文；未确认的候选及无效来源不改变窗口布局和标签登记。
    func moveWorkspaceTabToOtherPane(_ document: WorkspaceDocument, in window: EditorWindow) {
        // 建立临时伴随标签前先复验原窗口的输入与容量，拒绝时不增添恢复记录。
        guard canMoveWorkspaceTabToOtherPane(document, in: window) else {
            return
        }
        var companion: WorkspaceDocument?
        var created: WorkspaceDocument?
        if window.needsCompanionForPaneMove(document.buffer) {
            companion = workspaceTabDocuments(in: window).first { $0 !== document && !$0.closing }
            if companion == nil {
                created = newDocument(activateOnCreate: false)
                companion = created
            }
        }
        guard window.moveDocumentToOtherPane(document.buffer, companion: companion?.buffer) else {
            // 未装入视图的临时伴随标签不取得工作区归属，不进入持久化索引。
            if let created {
                documents.removeAll { $0 === created }
            }
            return
        }
        if let created {
            attachWorkspaceTab(created.buffer.id, to: window)
        }
        activate(document.buffer.id, in: window)
    }
}
