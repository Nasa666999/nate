import AppKit

@main
struct NateMain {
    /// 业务作用：使用正式参数边界识别帮助，其它启动请求进入原生应用事件循环。
    /// 参数说明: 无。
    /// 返回：帮助请求输出用法后退出，其它请求由 macOS 管理应用生命周期。
    @MainActor
    static func main() {
        do {
            _ = try CLIArguments(Array(CommandLine.arguments.dropFirst()))
        }
        catch CLIControl.help {
            print(CLIArguments.help)
            return
        }
        catch {
            // 参数错误由正常启动流程显示，主入口只处理无需打开应用的帮助。
        }
        let application = NSApplication.shared
        let controller = ApplicationController()
        application.delegate = controller
        application.setActivationPolicy(.regular)
        withExtendedLifetime(controller) {
            application.run()
        }
    }
}
