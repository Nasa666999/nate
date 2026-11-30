import NateCore

extension ApplicationController {
    /// 业务作用：菜单与宏在原实际焦点中安装明确文字方向，普通回放按目标方向解释后续操作。
    /// 参数说明:
    /// - command: 原菜单产生或宏保存的目标段落方向。
    /// 返回：当前有效视图已处于目标方向时为真；失焦、输入法候选或保护态保留原布局并为假。
    @discardableResult
    func setDocumentWritingDirection(_ command: WritingDirectionCommand) -> Bool {
        // 候选或旧视图的坐标仍由其原布局解释，只有实际编辑焦点能更换方向。
        guard let (_, _, editor) = quickFindContext(allowingStaleRectangle: true) else {
            return false
        }
        let rightToLeft = command == .rightToLeft
        guard editor.rtl != rightToLeft else {
            return true
        }
        // 方向切换先撤销旧几何的剪贴板资格，再刷新当前选区的原字节映射。
        editor.rtl = rightToLeft
        editor.refresh()
        appendRecordedMacroAction(.command(command.rawValue))
        scheduleWorkspaceWindowLayout()
        return true
    }
}
