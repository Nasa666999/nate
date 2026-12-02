import AppKit
import NateCore
import NateStorage

@MainActor
final class NatePluginWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    let plugins = NSPopUpButton()
    let commands = NSPopUpButton()
    let details = NSTextField(wrappingLabelWithString: "")
    let status = NSTextField(wrappingLabelWithString: "")
    let result = NSTextView()
    let install = NSButton()
    let uninstall = NSButton()
    let refresh = NSButton()
    let run = NSButton()
    let cancel = NSButton()
    let apply = NSButton()
    var onInstall: (() -> Void)?
    var onUninstall: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onRun: (() -> Void)?
    var onCancel: (() -> Void)?
    var onApply: (() -> Void)?
    var onClose: (() -> Void)?
    var onSelectionChange: (() -> Void)?
    private var installed: [NateInstalledPlugin] = []
    private var busy = false
    private var canApply = false

    /// 业务作用：为人工安装和逐命令运行提供独立原生窗口，并在同一界面呈现替换前的完整正文。
    /// 参数说明: 无。
    /// 返回：无已安装选择、无正文编辑权限的管理窗口。
    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 630, height: 470),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.title = "插件管理"
        window.minSize = NSSize(width: 490, height: 380)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        plugins.setAccessibilityLabel("已安装插件")
        plugins.target = self
        plugins.action = #selector(pluginChanged)
        commands.setAccessibilityLabel("插件命令")
        commands.target = self
        commands.action = #selector(commandChanged)
        result.isEditable = false
        result.isRichText = false
        result.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        result.setAccessibilityLabel("插件结果预览")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = result
        result.autoresizingMask = .width
        result.isVerticallyResizable = true
        result.textContainer?.widthTracksTextView = true
        let controls: [(NSButton, String, Selector)] = [
            (install, "从文件安装或更新…", #selector(requestInstall)),
            (uninstall, "卸载…", #selector(requestUninstall)),
            (refresh, "刷新", #selector(requestRefresh)),
            (run, "运行…", #selector(requestRun)),
            (cancel, "取消运行", #selector(requestCancel)),
            (apply, "应用替换", #selector(requestApply)),
        ]
        for (button, title, action) in controls {
            button.title = title
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
        }
        let maintenance = NSStackView(views: [install, uninstall, refresh])
        let execution = NSStackView(views: [run, cancel, apply])
        let root = NSStackView(views: [plugins, maintenance, commands, details, scroll, execution, status])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window.contentView else {
            return
        }
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            scroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            status.widthAnchor.constraint(equalTo: root.widthAnchor),
            details.widthAnchor.constraint(equalTo: root.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90),
        ])
        show([], message: "尚未安装插件。")
    }

    /// 业务作用：只以窗口当前选中的完整登记作为安装和命令交互的来源。
    /// 参数说明: 无。
    /// 返回：当前显示的实际安装，未选择时为空。
    var selected: NateInstalledPlugin? {
        let index = plugins.indexOfSelectedItem
        return installed.indices.contains(index) ? installed[index] : nil
    }

    /// 业务作用：命令必须来自当前安装，不从菜单显示标题重新猜测权限。
    /// 参数说明: 无。
    /// 返回：当前安装中被真正选中的命令，未选择时为空。
    var selectedCommand: NatePluginCommand? {
        guard let selected, selected.manifest.commands.indices.contains(commands.indexOfSelectedItem) else {
            return nil
        }
        return selected.manifest.commands[commands.indexOfSelectedItem]
    }

    /// 业务作用：用确切库存重建两个选择器，保留同一插件标识的当前选择。
    /// 参数说明:
    /// - installed: 已通过持久化验证的当前安装。
    /// - message: 当前浏览或操作的实际状态。
    /// 返回：刷新真实入口与结果，原已预览替换失去选择权。
    func show(_ installed: [NateInstalledPlugin], message: String) {
        let previous = selected?.manifest.id
        self.installed = installed
        plugins.removeAllItems()
        for plugin in installed {
            plugins.addItem(
                withTitle: "\(plugin.manifest.name)  \(plugin.manifest.version)  —  \(plugin.manifest.id)"
            )
        }
        if let previous,
            let index = installed.firstIndex(where: {
                $0.manifest.id == previous
            })
        {
            plugins.selectItem(at: index)
        }
        status.stringValue = message
        pluginChanged()
    }

    /// 业务作用：真实任务执行时关闭冲突的管理和运行入口，取消只作用于已运行的命令。
    /// 参数说明:
    /// - busy: 当前有未结束的读写或运行。
    /// - running: 任务是可取消的插件运行。
    /// 返回：同步更新按钮是否可操作。
    func setBusy(_ busy: Bool, running: Bool = false) {
        self.busy = busy
        install.isEnabled = !busy
        refresh.isEnabled = !busy
        plugins.isEnabled = !busy && !installed.isEmpty
        commands.isEnabled = !busy && selected != nil
        uninstall.isEnabled = !busy && selected != nil
        run.isEnabled = !busy && selectedCommand != nil
        cancel.isEnabled = busy && running
        apply.isEnabled = !busy && canApply
    }

    /// 业务作用：展示当前任务完整输出，只有取得原范围替换证据时提供应用动作。
    /// 参数说明:
    /// - text: 取得发布资格的完整正文结果。
    /// - replacement: 是否已有可人工确认的原范围事务。
    /// 返回：更新只读结果并反映真实应用权限。
    func showResult(_ text: String, replacement: Bool) {
        canApply = replacement
        result.string = text
        result.scrollRangeToVisible(NSRange(location: 0, length: 0))
        apply.isEnabled = !busy && canApply
    }

    /// 业务作用：用户关闭管理窗口时撤销它拥有的预览和后续呈现。
    /// 参数说明:
    /// - notification: AppKit 关闭事件。
    /// 返回：通知工作区收回正在处理的请求。
    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    /// 业务作用：更换插件后重建命令选项，并撤回旧结果的替换资格。
    /// 参数说明: 无。
    /// 返回：同步真实命令能力与选择对应的状态。
    @objc private func pluginChanged() {
        commands.removeAllItems()
        for command in selected?.manifest.commands ?? [] {
            commands.addItem(withTitle: "\(command.title)  —  \(command.id)")
        }
        commandChanged()
        setBusy(busy)
    }

    /// 业务作用：向用户说明将送入程序的正文范围与返回权限，不沿用另一命令的输出。
    /// 参数说明: 无。
    /// 返回：更新信息和运行控制，清空原预览。
    @objc private func commandChanged() {
        details.stringValue =
            selectedCommand.map { command in
                "输入：\(command.input.displayName)    输出：\(command.output == .replace ? "预览后可替换" : "只读预览")"
            } ?? "请选择已安装的插件。"
        showResult("", replacement: false)
        onSelectionChange?()
        run.isEnabled = !busy && selectedCommand != nil
    }

    /// 业务作用：启动本机包选择，由工作区继续验证签名和安装资格。
    /// 参数说明: 无。
    /// 返回：仅发布用户明确发出的请求。
    @objc private func requestInstall() {
        onInstall?()
    }

    /// 业务作用：让工作区确认所选实际记录的卸载。
    /// 参数说明: 无。
    /// 返回：仅发布卸载请求。
    @objc private func requestUninstall() {
        onUninstall?()
    }

    /// 业务作用：请求重新读取已安装定义，包括外部状态变化。
    /// 参数说明: 无。
    /// 返回：当前窗口不直接读取磁盘。
    @objc private func requestRefresh() {
        onRefresh?()
    }

    /// 业务作用：请求为当前命令和当前实际文档准备明确的运行确认。
    /// 参数说明: 无。
    /// 返回：工作区负责启动与发布资格。
    @objc private func requestRun() {
        onRun?()
    }

    /// 业务作用：取消当前插件运行，撤回未发布的正文结果。
    /// 参数说明: 无。
    /// 返回：工作区发出进程组取消请求。
    @objc private func requestCancel() {
        onCancel?()
    }

    /// 业务作用：用户明确采用当前预览，工作区须再次核对原范围编辑权。
    /// 参数说明: 无。
    /// 返回：仅发布应用当前结果的请求。
    @objc private func requestApply() {
        onApply?()
    }
}

extension NatePluginInput {
    /// 业务作用：将插件实际正文读取范围显示给用户确认。
    /// 参数说明: 无。
    /// 返回：表示当前正文权限的名称。
    var displayName: String {
        switch self {
        case .none: "无正文"
        case .selection: "当前连续选区"
        case .document: "当前文档全文"
        }
    }
}
