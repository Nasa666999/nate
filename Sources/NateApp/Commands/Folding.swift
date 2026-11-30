import NateCore
import NateUI

extension ApplicationController {
    /// 业务作用：菜单、快捷键和命令路由使用同一折叠动作映射，不各自猜测当前作用范围。
    /// 参数说明:
    /// - command: 稳定界面命令标识符。
    /// 返回：已定义的折叠动作；其它业务命令为空。
    func foldAction(for command: String) -> FoldAction? {
        if command == "foldToggle" {
            return .toggle
        }
        return DocumentFoldCommand(rawValue: command).map(foldAction(for:))
    }

    /// 业务作用：归档中的结构范围由当前视图执行，与原生菜单共享投影。
    /// 参数说明:
    /// - command: 已确认的稳定折叠语义。
    /// 返回：对应的当前块、全部或指定层级视图动作。
    func foldAction(for command: DocumentFoldCommand) -> FoldAction {
        switch command {
        case .collapse: return .collapse
        case .expand: return .expand
        case .collapseAll: return .collapseAll
        case .expandAll: return .expandAll
        case .level(let level): return .level(level.rawValue)
        case .expandLevel(let level): return .expandLevel(level.rawValue)
        }
    }

    /// 业务作用：折叠菜单成功更新原视图后才录制范围，后台动作不能加入后来开始的录制。
    /// 参数说明:
    /// - action: 原生菜单实际请求的结构投影。
    /// - command: 原生菜单的稳定标识，只有明确折叠范围支持录制。
    /// 返回：无可发布范围、失焦或录制已变化时没有宏动作。
    func foldEditor(_ action: FoldAction, command: String) {
        guard let editor = mainWindow?.editor else {
            return
        }
        guard macroRecording, !macroPlaying, let command = DocumentFoldCommand(rawValue: command) else {
            editor.performFold(action)
            return
        }
        let generation = macroRecordingGeneration
        editor.performFold(action) { [weak self, weak editor] in
            // 已结束的录制或新的正文焦点不能接收旧视图的迟到折叠。
            guard let self, let editor, self.macroRecordingGeneration == generation,
                self.quickFindContext()?.2 === editor
            else {
                return
            }
            self.appendRecordedMacroAction(.command(command.rawValue))
        }
    }
}
