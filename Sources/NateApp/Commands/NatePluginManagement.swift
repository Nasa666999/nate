import AppKit
import NateCore
import NatePlatform
import NateStorage
import UniformTypeIdentifiers

@MainActor
final class NatePluginRuntime {
    let io = IOExecutor(name: "nate.plugins", concurrency: 1, maximumStalled: 0)
    var panel: NatePluginWindow?
    var task: Task<Void, Never>?
    var pending: NatePluginReplacement?
    var approval = UUID()
}

extension ApplicationController {
    /// 业务作用：打开原生插件管理，全量库存从用户支持目录异步加载。
    /// 参数说明: 无。
    /// 返回：复用管理窗口或创建新窗口；打开窗口不会启动程序。
    func showNativePluginManager() {
        guard !closing else {
            return
        }
        if let panel = nativePlugins.panel {
            panel.window.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NatePluginWindow()
        nativePlugins.panel = panel
        panel.onInstall = { [weak self] in
            self?.chooseNativePluginPackage()
        }
        panel.onUninstall = { [weak self] in
            self?.requestNativePluginUninstall()
        }
        panel.onRefresh = { [weak self] in
            self?.refreshNativePlugins()
        }
        panel.onRun = { [weak self] in
            self?.requestNativePluginRun()
        }
        panel.onCancel = { [weak self] in
            self?.cancelNativePluginWork()
        }
        panel.onApply = { [weak self] in
            self?.applyNativePluginReplacement()
        }
        panel.onSelectionChange = { [weak self] in
            self?.nativePlugins.pending = nil
        }
        panel.onClose = { [weak self, weak panel] in
            guard let self, self.nativePlugins.panel === panel else {
                return
            }
            self.cancelNativePluginWork()
            self.nativePlugins.panel = nil
        }
        panel.window.makeKeyAndOrderFront(nil)
        if nativePlugins.task == nil {
            refreshNativePlugins()
        }
        else {
            panel.setBusy(true)
            panel.status.stringValue = "正在等待上一项插件操作退出。"
        }
    }

    /// 业务作用：关闭窗口、取消命令或退出先收回旧输出和替换资格。
    /// 参数说明: 无。
    /// 返回：已请求真实任务取消，直到执行通道返回之前不开放新的操作。
    func cancelNativePluginWork() {
        // 确认窗口没有原任务代次时，即使取消退出回到原界面也不能重新获得写入或执行权。
        nativePlugins.approval = UUID()
        nativePlugins.pending = nil
        nativePlugins.panel?.showResult("", replacement: false)
        nativePlugins.task?.cancel()
    }

    /// 业务作用：按当前应用支持目录构造私有插件仓库，缺席时在界面反馈。
    /// 参数说明:
    /// - panel: 发起当前管理操作的窗口。
    /// 返回：当前固定仓库或空值，缺席时不尝试使用其它目录。
    func nativePluginStore(in panel: NatePluginWindow) -> NatePluginStore? {
        guard let applicationSupport else {
            panel.status.stringValue = "应用支持目录不可用，无法访问插件。"
            return nil
        }
        return NatePluginStore(applicationSupport: applicationSupport)
    }

    /// 业务作用：在同一个管理窗口内串行处理验证、持久化和程序运行，实际退出前不释放通道。
    /// 参数说明:
    /// - panel: 完整任务最终可发布到的原窗口。
    /// - message: 忙碌状态及失败上下文。
    /// - running: 是否开放当前程序的取消键。
    /// - work: 接受令牌的同步后台工作。
    /// - done: 真正结束后在原窗口使用完整结果的续接。
    /// 返回：任务有权时安排后台动作，取消、关窗、退出和失败不能发布结果。
    func performNativePluginWork<T: Sendable>(
        in panel: NatePluginWindow,
        message: String,
        running: Bool = false,
        work: @escaping @Sendable (CancellationToken) throws -> T,
        done: @escaping @MainActor (T) -> Void
    ) {
        let runtime = nativePlugins
        guard !closing, runtime.panel === panel, runtime.task == nil else {
            return
        }
        panel.setBusy(true, running: running)
        panel.status.stringValue = message
        let executor = runtime.io
        runtime.task = Task { [weak self, weak panel, weak runtime] in
            let completion: Result<T, Error>
            do {
                completion = .success(try await executor.runCancellable(work))
            }
            catch {
                completion = .failure(error)
            }
            guard let runtime else {
                return
            }
            // 底层操作实际结束后才交还运行权；关闭过的窗口不继承旧结果。
            runtime.task = nil
            guard let self, !self.closing, let panel, runtime.panel === panel else {
                if let self, !self.closing, runtime.panel != nil {
                    self.refreshNativePlugins()
                }
                return
            }
            panel.setBusy(false)
            if Task.isCancelled {
                panel.status.stringValue = "已取消当前插件操作。"
                return
            }
            switch completion {
            case .success(let value): done(value)
            case .failure(let error): panel.status.stringValue = message + " " + error.localizedDescription
            }
        }
    }

    /// 业务作用：以磁盘为准刷新可运行库存，读取未完成时提供继续入口并保留已有完整清单。
    /// 参数说明:
    /// - completed: 已经确认完成的管理动作，刷新失败时仍保留该状态。
    /// 返回：显示完整库存或本轮回收进展，旧预览失效，超时后的既有选择仍须通过原运行复验。
    func refreshNativePlugins(completed: String? = nil) {
        guard let panel = nativePlugins.panel, let store = nativePluginStore(in: panel) else {
            return
        }
        nativePlugins.pending = nil
        panel.showResult("", replacement: false)
        performNativePluginWork(
            in: panel,
            message: [completed, "正在读取已安装插件。"].compactMap(\.self).joined(separator: " "),
            work: { token -> Result<NatePluginInventory, NatePluginInventoryTimeout> in
                do {
                    return .success(try store.inventory { !token.isCancelled })
                }
                catch let timeout as NatePluginInventoryTimeout {
                    return .failure(timeout)
                }
            }
        ) { result in
            switch result {
            case .success(let value):
                let summary = value.plugins.isEmpty ? "尚未安装插件。" : "已安装 \(value.plugins.count) 个插件。"
                var messages = [completed ?? summary]
                if value.reclaimedHistory > 0 {
                    messages.append("已清理 \(value.reclaimedHistory) 条旧卸载记录。")
                }
                panel.show(value.plugins, message: (messages + value.warnings).joined(separator: "\n"))
            case .failure(let timeout):
                // 超时只报告已经完成的维护，原列表和运行入口保留，实际执行仍须重新核对磁盘证据。
                panel.status.stringValue = [completed, timeout.localizedDescription].compactMap(\.self)
                    .joined(separator: " ")
            }
        }
    }

    /// 业务作用：由本机文件面板明确决定导入来源，没有远端目录或模糊路径搜索。
    /// 参数说明: 无。
    /// 返回：只读取用户选定的插件包，取消不写入。
    private func chooseNativePluginPackage() {
        guard !closing, nativePlugins.task == nil, let panel = nativePlugins.panel,
            panel.window.attachedSheet == nil
        else {
            return
        }
        let approval = UUID()
        nativePlugins.approval = approval
        let selection = NSOpenPanel()
        selection.message = "选择要安装或更新的本机 Nate 插件包。"
        selection.allowsMultipleSelection = false
        selection.canChooseDirectories = false
        if let type = UTType(filenameExtension: "nateplugin") {
            selection.allowedContentTypes = [type]
        }
        selection.beginSheetModal(for: panel.window) { [weak self, weak panel] response in
            guard response == .OK, let source = selection.url, let self, !self.closing, let panel,
                self.nativePlugins.panel === panel, self.nativePlugins.approval == approval
            else {
                return
            }
            self.prepareNativePluginInstall(from: source, in: panel)
        }
    }

    /// 业务作用：先验证包及实际签名，再把确切原包和覆盖对象一并交给用户确认。
    /// 参数说明:
    /// - source: 用户实际选取的本机包文件。
    /// - panel: 本次确认所属的管理窗口。
    /// 返回：成功后显示可核对的全部身份和权限；重复或未通过验证的文件不进入安装。
    func prepareNativePluginInstall(from source: URL, in panel: NatePluginWindow) {
        guard source.pathExtension.lowercased() == "nateplugin", let store = nativePluginStore(in: panel)
        else {
            panel.status.stringValue = "请选择 .nateplugin 文件。"
            return
        }
        nativePlugins.pending = nil
        panel.showResult("", replacement: false)
        performNativePluginWork(in: panel, message: "正在验证插件包及代码签名。") { token in
            let selected = try NatePluginStore.inspect(source) {
                !token.isCancelled
            }
            try token.check()
            try NatePluginExecutable.validate(selected.package.executable)
            let target = try store.installation(selected.package.manifest.id) {
                !token.isCancelled
            }
            guard target.installed?.digest != selected.digest else {
                throw NateError.message("已安装同一原包。")
            }
            return (selected, target)
        } done: { [weak self] pair in
            let (selected, target) = pair
            let prior = target.installed
            let manifest = selected.package.manifest
            let verb = prior == nil ? "安装" : "更新"
            let versions = prior.map { $0.manifest.version + " → " + manifest.version } ?? manifest.version
            let information = """
                \(manifest.id) · \(versions)
                文件：\(selected.source.lastPathComponent)
                SHA-256：\(selected.digest)
                命令数量：\(manifest.commands.count)

                运行时，程序拥有当前 macOS 账户的权限。仅接受你信任来源的程序。
                """
            panel.status.stringValue = "已验证完整包和代码签名，等待\(verb)确认。"
            self?.confirmNativePlugin(
                in: panel,
                title: "\(verb)“\(manifest.name)”？",
                details: information,
                button: verb
            ) {
                [weak self] in
                self?.publishNativePlugin(selected, approved: target, in: panel)
            }
        }
    }

    /// 业务作用：将已确认的原字节原子发布，后续刷新失败不能掩盖真实写盘状态。
    /// 参数说明:
    /// - selected: 已固定和验证的完整原包。
    /// - target: 用户确认时固定的原目标，包括空位置的证据。
    /// - panel: 用户确认所属的窗口。
    /// 返回：成功后重新读取真实库存，失败保持可行动的说明。
    func publishNativePlugin(
        _ selected: NatePluginImport,
        approved target: NatePluginInstallation,
        in panel: NatePluginWindow
    ) {
        guard let store = nativePluginStore(in: panel) else {
            return
        }
        performNativePluginWork(in: panel, message: "正在保存已确认的插件包。") { token in
            try store.install(selected, approved: target) {
                !token.isCancelled
            }
        } done: { [weak self] installed in
            self?.refreshNativePlugins(
                completed: "已保存“\(installed.manifest.name)” \(installed.manifest.version)。"
            )
        }
    }

    /// 业务作用：卸载只接受用户明确看见并选定的原安装。
    /// 参数说明: 无。
    /// 返回：按原证据卸载并刷新，取消或记录变化保留当前盘面。
    private func requestNativePluginUninstall() {
        guard nativePlugins.task == nil, let panel = nativePlugins.panel, let selected = panel.selected,
            let store = nativePluginStore(in: panel)
        else {
            return
        }
        confirmNativePlugin(
            in: panel,
            title: "卸载“\(selected.manifest.name)”？",
            details: selected.manifest.id,
            button: "卸载"
        ) {
            [weak self] in
            guard let self else {
                return
            }
            self.nativePlugins.pending = nil
            panel.showResult("", replacement: false)
            self.performNativePluginWork(in: panel, message: "正在卸载已确认的插件。") { token in
                try store.uninstall(selected) {
                    !token.isCancelled
                }
            } done: {
                self.refreshNativePlugins(completed: "已卸载“\(selected.manifest.name)”。")
            }
        }
    }

    /// 业务作用：安装、卸载和运行的明确确认只对原窗口和原任务有效。
    /// 参数说明:
    /// - panel: 发起操作的管理窗口。
    /// - title: 要确认的实际动作与名称。
    /// - details: 需要用户核对的文件、权限或文档范围。
    /// - button: 实际批准动作的按钮名称。
    /// - approved: 只有活跃窗口取得肯定答复时执行的闭包。
    /// 返回：关闭窗口、退出、取消或已有确认时无需任何副作用。
    func confirmNativePlugin(
        in panel: NatePluginWindow,
        title: String,
        details: String,
        button: String,
        approved: @escaping @MainActor () -> Void
    ) {
        guard !closing, nativePlugins.panel === panel, panel.window.attachedSheet == nil else {
            return
        }
        let alert = NSAlert()
        let approval = UUID()
        nativePlugins.approval = approval
        alert.messageText = title
        alert.informativeText = details
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: panel.window) { [weak self, weak panel] response in
            guard response == .alertFirstButtonReturn, let self, !self.closing,
                let panel, self.nativePlugins.panel === panel, self.nativePlugins.task == nil,
                self.nativePlugins.approval == approval
            else {
                return
            }
            approved()
        }
    }
}
