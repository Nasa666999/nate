import AppKit
import NateCore
import NateUI

@MainActor
final class DocumentComparisonRuntime {
    let io = IOExecutor(name: "io.github.nate.comparison", concurrency: 1, maximumStalled: 2)
    var task: Task<Void, Never>?
    var generation = UUID()
    var conflictRequest: UUID?
    var conflictTask: Task<Void, Never>?
    var failure: String?
    var live: [ObjectIdentifier: LiveDocumentComparison] = [:]

    /// 业务作用：比较拥有独立读取通道和各窗口的即时差异证据，计算失效时不影响文件保存。
    /// 参数说明: 无。
    /// 返回：未装载比较来源的独立状态。
    init() {}
}

private enum ComparisonSource {
    case document(WorkspaceDocument)
    case file(URL)
}

extension ApplicationController {
    /// 业务作用：当前正文作为左侧，用户确认另一文件后沿同一工作区打开。
    /// 参数说明: 无。
    /// 返回：原窗口和实际正文仍可接管比较时开始读取，取消选择不更换视图。
    func compareDocuments() {
        guard !closing, documentComparison.task == nil, let document = active, let window = mainWindow,
            !window.hasMarkedEditorInput,
            let url = chooseComparisonFile("选择右侧文件，左侧使用当前文档。", directory: fileDialogDirectory()),
            mainWindow === window, active === document
        else {
            return
        }
        beginDocumentComparison(with: url)
    }

    /// 业务作用：两次明确选择分别授予左右磁盘读取权，比较发起前保留原窗口及候选状态。
    /// 参数说明: 无。
    /// 返回：两侧文件均经选择才建立比较请求。
    func compareFiles() {
        guard !closing, documentComparison.task == nil, let window = mainWindow, !window.hasMarkedEditorInput,
            let left = chooseComparisonFile("选择要比较的左侧文件。", directory: fileDialogDirectory()),
            mainWindow === window, !closing,
            let right = chooseComparisonFile("选择要比较的右侧文件。", directory: left.deletingLastPathComponent()),
            mainWindow === window
        else {
            return
        }
        beginFileComparison(left: left, right: right, in: window)
    }

    /// 业务作用：选择单个文件的系统来源，保留对话框原有位置并接受用户的真实明确意图。
    /// 参数说明:
    /// - message: 告知当前选择对应哪一侧。
    /// - directory: 对话框的起始目录。
    /// 返回：明确确认的一个文件 URL，取消或未选择为空。
    private func chooseComparisonFile(_ message: String, directory: URL?) -> URL? {
        let chooser = NSOpenPanel()
        chooser.canChooseDirectories = false
        chooser.allowsMultipleSelection = false
        chooser.message = message
        chooser.directoryURL = directory
        return chooser.runModal() == .OK ? chooser.url : nil
    }

    /// 业务作用：从当前文本进入双侧比较，保留已提交但尚未写盘的正文。
    /// 参数说明:
    /// - url: 用户明确选择的右侧文件。
    /// 返回：原活动文档保持真实共享身份，并在读取后建立可编辑双栏。
    func beginDocumentComparison(with url: URL) {
        guard let (_, window, _) = quickFindContext(), let active else {
            return
        }
        beginLiveComparison(.document(active), .file(url), in: window)
    }

    /// 业务作用：将明确选择的两个路径交给同一个工作区身份与保存通道。
    /// 参数说明:
    /// - left: 左侧用户选定的文件。
    /// - right: 右侧用户选定的文件。
    /// - window: 发起本次明确选择的原生窗口。
    /// 返回：实际文件通过普通打开流程后，在独立可编辑窗口展示同一正文。
    func beginFileComparison(left: URL, right: URL, in window: EditorWindow) {
        beginLiveComparison(.file(left), .file(right), in: window)
    }

    /// 业务作用：比较沿用已有文件读取、去重和保存流程，使任何一侧都不会建立第二个写入者。
    /// 参数说明:
    /// - left: 左侧的当前正文或真实路径。
    /// - right: 右侧的当前正文或真实路径。
    /// - origin: 用户发起操作的实际窗口。
    /// 返回：所选两份真实正文都已就绪时建立比较窗口，失权、取消或读取失败不接管键盘焦点。
    private func beginLiveComparison(
        _ left: ComparisonSource,
        _ right: ComparisonSource,
        in origin: EditorWindow
    ) {
        let runtime = documentComparison
        // 当前窗口没有安全输入权时不得启动会切换焦点的文件打开。
        guard !closing, runtime.task == nil, mainWindow === origin, !origin.hasMarkedEditorInput else {
            return
        }
        let request = UUID()
        runtime.generation = request
        runtime.failure = nil
        runtime.task = Task { [weak self, weak origin] in
            defer {
                runtime.task = nil
                self?.refreshUI()
            }
            guard let self, let origin else {
                return
            }
            let permitted: @MainActor () -> Bool = {
                !Task.isCancelled && !self.closing && runtime.generation == request
                    && self.mainWindow === origin && self.isWorkspaceWindowAvailable(origin)
                    && !origin.hasMarkedEditorInput
            }
            // 左右来源各有正常打开证据，任一返回仍须复验原窗口和新请求代次。
            guard let original = await self.resolveComparisonSource(left, in: origin, permit: permitted),
                permitted(),
                let revised = await self.resolveComparisonSource(right, in: origin, permit: permitted),
                permitted()
            else {
                if permitted() {
                    runtime.failure = "未能取得两侧可编辑文本。请检查路径、内容编码与文件权限。"
                }
                return
            }
            self.openLiveComparison(original: original, revised: revised)
        }
        origin.status.stringValue = "正在读取两侧文件，可在工具菜单取消。"
    }

    /// 业务作用：复用已登记的原正文，磁盘路径则按普通规则探测身份并附加真实工作区标签。
    /// 参数说明:
    /// - source: 比较要使用的一个来源。
    /// - window: 原窗口，后台打开不能抢占焦点。
    /// - permit: 仍可读取和登记本次所选文件的权限。
    /// 返回：唯一可编辑来源，缺失、关闭或过期时为空。
    private func resolveComparisonSource(
        _ source: ComparisonSource,
        in window: EditorWindow,
        permit: @MainActor () -> Bool
    ) async -> WorkspaceDocument? {
        switch source {
        case .document(let document):
            return permit() && !document.closing && documents.contains(where: { $0 === document })
                ? document : nil
        case .file(let url):
            return await openFile(url, in: window, activateOnOpen: false, permit: permit)
        }
    }

    /// 业务作用：取消先收回比较结果的呈现资格，系统读取即使晚到也无法更新窗格。
    /// 参数说明: 无。
    /// 返回：停止新窗口打开和各侧正在准备的差异；已编辑的正文及已确认的差异保持。
    func cancelDocumentComparison() {
        let runtime = documentComparison
        guard
            runtime.task != nil || runtime.conflictTask != nil
                || runtime.live.values.contains(where: { $0.task != nil })
        else {
            return
        }
        // 失效代次先于取消，底层读取晚到后不能重新打开已取消的比较窗口。
        runtime.generation = UUID()
        runtime.task?.cancel()
        runtime.conflictTask?.cancel()
        for comparison in runtime.live.values where comparison.task != nil {
            comparison.cancelPending()
        }
        runtime.failure = "已请求取消文件比较。"
        refreshUI()
    }
}
