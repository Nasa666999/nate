import AppKit
import NateStorage
import NateUI

@MainActor
final class DirectoryComparisonRuntime {
    let io = IOExecutor(name: "io.github.nate.directory-compare", concurrency: 1, maximumStalled: 1)
    var sessions: [ObjectIdentifier: DirectoryComparisonSession] = [:]

    /// 业务作用：目录扫描拥有独立通道，磁盘读取等候不能占用普通编辑保存的发布位置。
    /// 参数说明: 无。
    /// 返回：没有目录比较任务的运行状态。
    init() {}
}

@MainActor
final class DirectoryComparisonSession {
    let original: URL
    let revised: URL
    let controller: DirectoryComparisonWindow
    private(set) var epoch = UUID()
    private(set) var task: Task<Void, Never>?

    /// 业务作用：两侧原根和原生结果窗口使用同一生命周期。
    /// 参数说明:
    /// - original: 明确选定的左根。
    /// - revised: 明确选定的右根。
    /// 返回：尚未经后台读取的会话。
    init(original: URL, revised: URL) {
        self.original = original
        self.revised = revised
        controller = DirectoryComparisonWindow(original: original, revised: revised)
    }

    /// 业务作用：从两个明确的根重启独立扫描，旧目录清单先失去打开权。
    /// 参数说明:
    /// - io: 此类读取的有界执行通道。
    /// 返回：当前完整结果或失败只发布到仍匹配的结果窗口。
    func scan(using io: IOExecutor) {
        // 新代次先于取消，前一次后台请求不能借相同路径发布或继续旧详情。
        epoch = UUID()
        task?.cancel()
        let request = epoch
        let left = original
        let right = revised
        controller.beginScanning()
        task = Task { [weak self] in
            defer {
                if self?.epoch == request {
                    self?.task = nil
                }
            }
            do {
                let comparison = try await io.readCancellable { token in
                    try DirectoryComparison(original: left, revised: right, permit: { !token.isCancelled })
                }
                // 磁盘读取返回后，仍需证明原窗口、请求代次及现有取消状态允许提交结果。
                guard let self, !Task.isCancelled, self.epoch == request,
                    self.controller.window?.isVisible == true
                else {
                    return
                }
                let uncertain = comparison.rows.contains { $0.status == .unconfirmed }
                self.controller.finishScanning(
                    comparison,
                    status: uncertain ? "已扫描完毕，部分条目无法确认。" : "两个目录均已完成比较。"
                )
            }
            catch {
                guard let self, !Task.isCancelled, self.epoch == request else {
                    return
                }
                self.controller.finishScanning(nil, status: "文件夹比较未完成：" + error.localizedDescription)
            }
        }
    }

    /// 业务作用：先解除原扫描与详情资格，再请求停止底层读取。
    /// 参数说明:
    /// - showStatus: 用户留在窗口时同步显示取消，关闭窗口时无须改动布局。
    /// 返回：任何先前结果都不能在失效后发布。
    func cancel(showStatus: Bool) {
        epoch = UUID()
        task?.cancel()
        task = nil
        if showStatus {
            controller.finishScanning(nil, status: "已取消目录比较。")
        }
    }
}

extension ApplicationController {
    /// 业务作用：收集明确的左右目录，避免通过当前文件夹或历史记录隐式授予第二侧读取权。
    /// 参数说明: 无。
    /// 返回：两侧均确认后打开独立目录比较；取消保留原界面与工作区。
    func compareDirectories() {
        guard !closing, let origin = mainWindow, !origin.hasMarkedEditorInput,
            let original = chooseComparisonDirectory("选择左侧文件夹。", parent: fileDialogDirectory()),
            !closing, mainWindow === origin,
            let revised = chooseComparisonDirectory("选择右侧文件夹。", parent: original.deletingLastPathComponent()),
            mainWindow === origin
        else {
            return
        }
        beginDirectoryComparison(original: original, revised: revised)
    }

    /// 业务作用：由系统面板取得一个目录位置，明确该选择属于当前比较的哪一侧。
    /// 参数说明:
    /// - message: 当前要选择左根或右根的可见说明。
    /// - parent: 仅用于初始化系统面板位置的目录。
    /// 返回：用户确认的实际目录，没有明确选择时为空。
    private func chooseComparisonDirectory(_ message: String, parent: URL?) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = parent
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// 业务作用：目录结果独立持有扫描与浏览状态，进入文件编辑时可回到原选中位置。
    /// 参数说明:
    /// - original: 明确选定的左侧目录。
    /// - revised: 明确选定的右侧目录。
    /// 返回：打开真实结果窗口并开始扫描；超过窗口容量或正在退出时保持工作区。
    @discardableResult
    func beginDirectoryComparison(original: URL, revised: URL) -> DirectoryComparisonSession? {
        let runtime = directoryComparison
        guard !closing, runtime.sessions.count < 8 else {
            mainWindow?.status.stringValue = "请先关闭一个文件夹比较窗口。"
            return nil
        }
        let session = DirectoryComparisonSession(original: original, revised: revised)
        let key = ObjectIdentifier(session)
        runtime.sessions[key] = session
        session.controller.onOpen = { [weak self, weak session] row in
            guard let self, let session else {
                return
            }
            self.openDirectoryComparisonRow(row, from: session)
        }
        session.controller.onRefresh = { [weak self, weak session] in
            guard let self, let session, !self.closing else {
                return
            }
            session.scan(using: self.directoryComparison.io)
        }
        session.controller.onCancel = { [weak session] in
            session?.cancel(showStatus: true)
        }
        session.controller.onClose = { [weak self, weak session] in
            session?.cancel(showStatus: false)
            self?.directoryComparison.sessions.removeValue(forKey: key)
        }
        session.controller.showWindow(nil)
        session.scan(using: runtime.io)
        return session
    }

    /// 业务作用：文件夹结果仅能打开原选择下经过证明的普通文件对；离开或换行后旧读取不能夺走焦点。
    /// 参数说明:
    /// - row: 当前结果已选中的两侧证据。
    /// - session: 持有原快照和选择状态的目录比较窗口。
    /// 返回：仍可确认的文件进入双侧编辑，页面保留原选择及失败原因。
    private func openDirectoryComparisonRow(
        _ row: DirectoryComparisonRow,
        from session: DirectoryComparisonSession
    ) {
        guard !closing, let origin = mainWindow,
            let left = row.originalFile, let right = row.revisedFile
        else {
            return
        }
        let epoch = session.epoch
        let selection = session.controller.selectionGeneration
        let permitted: @MainActor () -> Bool = { [weak session] in
            session?.epoch == epoch && session?.controller.selectionGeneration == selection
                && session?.controller.window?.isVisible == true
        }
        session.controller.setMessage("正在复验并打开：" + row.relativePath)
        beginDirectoryFileComparison(left: left, right: right, in: origin, permit: permitted) {
            [weak self, weak session] window, error in
            guard let self, let session, permitted() else {
                return
            }
            if let error {
                session.controller.setMessage(error)
            }
            else if let window {
                session.controller.setMessage("已打开双侧比较 · " + row.relativePath)
                self.documentComparison.live[ObjectIdentifier(window)]?.onPairEdited = { [weak session] in
                    guard let session, session.epoch == epoch else {
                        return
                    }
                    session.controller.setMessage("比较中的文件已变化。保存后可重新比较目录。")
                }
            }
            else {
                session.controller.setMessage("已打开原始字节比较 · " + row.relativePath)
            }
        }
    }
}
