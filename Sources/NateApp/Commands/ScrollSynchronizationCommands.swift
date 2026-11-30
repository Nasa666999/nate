import AppKit
import NateCore

extension ApplicationController {
    /// 业务作用：当前双视图的同步方向独立切换，菜单动作本身不移动光标或确认候选。
    /// 参数说明:
    /// - vertical: 当前明确切换垂直方向，为假时切换水平方向。
    /// 返回：真实双视图采用新开关，旧菜单在分屏已关闭时不改变任何状态。
    func toggleScrollSynchronization(vertical: Bool) {
        guard let window = mainWindow else {
            return
        }
        let enabled = vertical ? window.verticalScrollSynchronized : window.horizontalScrollSynchronized
        setScrollSynchronization(ScrollSynchronizationCommand(vertical: vertical, enabled: !enabled))
    }

    /// 业务作用：菜单与宏按明确方向启停当前窗口的实际同步轴，保存确定结果供回放。
    /// 参数说明:
    /// - command: 本次明确的滚动轴与目标状态。
    /// 返回：当前双视图接受结果或已是目标状态时为真，单视图或关闭时为假。
    @discardableResult
    func setScrollSynchronization(_ command: ScrollSynchronizationCommand) -> Bool {
        // 菜单展开或宏让出执行后可能已移除克隆，旧容器不能取得新的同步资格。
        guard !closing, let window = mainWindow, window.hasDualEditorViews else {
            if macroPlaying {
                mainWindow?.status.stringValue = "宏已停止：同步滚动需要当前窗口有两个编辑视图。"
            }
            return false
        }
        let current =
            command.vertical ? window.verticalScrollSynchronized : window.horizontalScrollSynchronized
        if current != command.enabled {
            window.setScrollSynchronization(
                vertical: command.vertical ? command.enabled : nil,
                horizontal: command.vertical ? nil : command.enabled
            )
            appendRecordedMacroAction(.command(command.rawValue))
        }
        return true
    }

    /// 业务作用：同步菜单直接反映当前窗口的两个独立开关，仅真实双视图可以执行。
    /// 参数说明:
    /// - item: 当前原生菜单项，用于显示实际开关。
    /// - id: 原生菜单的稳定同步命令身份。
    /// 返回：同步入口的实际可用性，其它命令交还既有规则。
    func validateScrollSynchronizationMenu(_ item: NSMenuItem, id: String) -> Bool? {
        guard id == "syncVerticalScroll" || id == "syncHorizontalScroll" else {
            return nil
        }
        let enabled =
            id == "syncVerticalScroll"
            ? mainWindow?.verticalScrollSynchronized : mainWindow?.horizontalScrollSynchronized
        item.state = enabled == true ? .on : .off
        return !closing && mainWindow?.hasDualEditorViews == true
    }
}
