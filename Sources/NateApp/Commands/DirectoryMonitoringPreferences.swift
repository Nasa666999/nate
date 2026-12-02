import AppKit
import CoreFoundation

enum DirectoryMonitoringPreference {
    static let key = "directoryAutoMonitoring"
}

extension ApplicationController {
    /// 业务作用：统一菜单、配置与目录树采用的自动观察偏好，旧设置仍按原默认周期运行。
    /// 参数说明: 无。
    /// 返回：有效布尔设置，否则使用启用默认值，读取不写入偏好。
    func directoryMonitoringEnabled() -> Bool {
        guard
            let value = configurationDefaults().object(forKey: DirectoryMonitoringPreference.key)
                as? NSNumber,
            CFGetTypeID(value) == CFBooleanGetTypeID()
        else {
            return true
        }
        return value.boolValue
    }

    /// 业务作用：关闭周期观察只撤销自动读取，用户明确展开、刷新或打开继续使用原目录权限。
    /// 参数说明: 无。
    /// 返回：保存新偏好并立即作用于当前目录窗口；已进入退出保护时保留原状态。
    func toggleDirectoryMonitoring() {
        guard !closing else {
            return
        }
        let enabled = !directoryMonitoringEnabled()
        configurationDefaults().set(enabled, forKey: DirectoryMonitoringPreference.key)
        directoryWorkspace?.setAutomaticMonitoring(enabled)
        mainWindow?.status.stringValue =
            enabled ? "已开启目录自动监视。" : "已暂停目录自动监视，可手动刷新目录。"
    }
}
