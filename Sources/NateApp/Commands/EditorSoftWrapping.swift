import NateCore

extension ApplicationController {
    /// 业务作用：菜单与宏按当前焦点应用明确的自动换行状态，回放沿已完成的视图排版继续。
    /// 参数说明:
    /// - command: 当前菜单或宏要求的目标自动换行状态。
    /// 返回：当前视图已处于目标状态时为真；输入候选、失焦或保护态持有原视图时为假。
    @discardableResult
    func setEditorSoftWrapping(_ command: SoftWrappingCommand) -> Bool {
        // 候选内容使用原几何发布，在有效编辑焦点重新取得控制前不能重排其所在位置。
        guard let (_, _, editor) = quickFindContext(allowingStaleRectangle: true) else {
            return false
        }
        if editor.setSoftWrapping(command == .enable) {
            appendRecordedMacroAction(.command(command.rawValue))
            scheduleWorkspaceWindowLayout()
        }
        return true
    }
}
