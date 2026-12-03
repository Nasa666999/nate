import AppKit
import NateCore
import NateSearch
import NateStorage
import NateUI

private struct WorkspaceDirectoryRecord {
    let url: URL
    let root: URL
    let isRoot: Bool
    var stamp: DirectoryStamp?
}

private struct WorkspaceDirectoryRead {
    let id: UUID
    let task: Task<Void, Never>
    var automatic: Bool
}

@MainActor
final class DirectoryWorkspaceController {
    static let maximumRoots = SidebarDirectorySnapshot.maximumRoots
    weak var application: ApplicationController?
    weak var window: EditorWindow?
    private let io = IOExecutor(
        name: "nate.directory.workspace",
        concurrency: 1,
        maximumStalled: 0
    )
    private(set) var roots: [URL] = []

    /// 业务作用：原单根入口和有序多根工作区共享首个根的查询语义。
    /// 参数说明: 无。
    /// 返回：工作区的首个根，无目录工作区时为空。
    var root: URL? {
        roots.first
    }
    private var generation = UUID()
    private var records: [Data: WorkspaceDirectoryRecord] = [:]
    private var requests: [Data: WorkspaceDirectoryRead] = [:]
    private var refreshTask: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var automaticMonitoring: Bool
    private(set) var openTask: Task<Void, Never>?
    private var openGeneration = UUID()
    private var restoredTree: SidebarDirectorySnapshot?
    private var awaitingConnection = false

    /// 业务作用：目录根往返或暂停后拥有新恢复身份，同路径不能重新授予旧侧栏读取发布权。
    /// 参数说明: 无。
    /// 返回：当前实际根和读取周期的唯一身份。
    var sidebarGeneration: UUID {
        generation
    }

    /// 业务作用：保存目录显示意图，尚未连接时保留原展开快照，不用空占位覆盖记忆状态。
    /// 参数说明: 无。
    /// 返回：当前根的纯数据状态，没有目录根时为空，不执行任何磁盘读取。
    var sidebarSnapshot: SidebarDirectorySnapshot? {
        if let restoredTree {
            return restoredTree
        }
        guard let root, let window else {
            return nil
        }
        return SidebarDirectorySnapshot(
            root: root.path,
            additionalRoots: roots.count > 1 ? roots.dropFirst().map(\.path) : nil,
            expanded: window.directoryPanel.expandedDirectories.filter {
                records[Data($0.utf8)] != nil
            },
            selected: window.directoryPanel.selectedPath
        )
    }

    /// 业务作用：目录工作区单独持有读取任务和观察状态，不与会话、虚拟项目或结果面板共用列表。
    /// 参数说明:
    /// - application: 统一文件打开与退出权威。
    /// - window: 当前目录侧栏所属窗口。
    /// 返回：尚未取得任何目录读取权限的协调器。
    init(application: ApplicationController, window: EditorWindow) {
        self.application = application
        self.window = window
        automaticMonitoring = application.directoryMonitoringEnabled()
        window.directoryPanel.onLoad = {
            [weak self] path in self?.load(path)
        }
        window.directoryPanel.onOpen = {
            [weak self] path in self?.open(path)
        }
        window.directoryPanel.onRefresh = {
            [weak self] in self?.refresh()
        }
        window.directoryPanel.onClose = {
            [weak self] in self?.stop()
        }
        window.directoryPanel.onUserInteraction = {
            [weak self] in
            guard let self, !self.awaitingConnection else {
                return
            }
            // 首次展开只取得继续读取原树的意图；之后新的鼠标或键盘动作优先于未完成的恢复选择。
            self.restoredTree = nil
        }
    }

    /// 业务作用：启动只还原目录根的待连接展示，原归档不授予后台枚举或观察权限。
    /// 参数说明:
    /// - snapshot: 已完整校验的原目录树意图。
    /// 返回：根与原展开状态在内存恢复，刷新或首次展开前不访问路径。
    func restoreSidebar(_ snapshot: SidebarDirectorySnapshot) throws {
        try snapshot.validate()
        guard application?.closing == false, let window else {
            return
        }
        pause()
        records.removeAll()
        roots = snapshot.roots.map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        restoredTree = snapshot
        awaitingConnection = true
        window.directoryPanel.setRoots(snapshot.roots, restored: true)
        window.setDirectoryVisible(true, selecting: false)
    }

    /// 业务作用：目录文件激活绑定原树、实际正文视图和光标，等待中的旧读取不能覆盖新输入意图。
    /// 参数说明:
    /// - path: 用户刚激活的当前树内文件路径。
    /// 返回：登记一个当前打开任务，所有证据仍有效时才激活目标，旧读取和错误不改变新界面。
    private func open(_ path: String) {
        cancelOpen()
        application?.cancelProjectOpen()
        // 当前树、所属窗口和正文必须完整存在，候选或全文草稿仍持有输入上下文时不交接焦点。
        guard root != nil, let application, !application.closing, let window,
            application.mainWindow === window, window.directoryPanel.containsPath(path),
            !window.directoryPanel.containsDirectory(path), !window.hasMarkedEditorInput,
            application.findWindow?.isEditingInput != true
        else {
            return
        }
        let editor = window.editor
        let buffer = editor.document
        guard application.active?.buffer === buffer else {
            return
        }
        let revision = buffer.revision
        let selections = editor.viewSelections
        let documentSelections = buffer.selections
        let movement = application.searchNavigationGeneration
        let query = application.findWindow?.inputIdentities
        let rootGeneration = generation
        let request = openGeneration
        let panel = window.directoryPanel.window
        let responder = panel?.firstResponder
        let keyWindow = NSApp.keyWindow
        let modalWindow = NSApp.modalWindow
        openTask = Task {
            [
                weak self, weak application, weak window, weak editor, weak buffer, weak responder,
                weak panel, weak keyWindow, weak modalWindow
            ] in
            guard let self, let application, let window else {
                return
            }
            defer {
                if self.openGeneration == request {
                    self.openTask = nil
                }
            }
            let permitted: @MainActor () -> Bool = {
                [
                    weak self, weak application, weak window, weak editor, weak buffer, weak responder,
                    weak panel, weak keyWindow, weak modalWindow
                ] in
                guard let self, let application, let window, let editor, let buffer,
                    !application.closing, !Task.isCancelled,
                    self.generation == rootGeneration, self.openGeneration == request,
                    self.root != nil, application.mainWindow === window,
                    window.directoryPanel.containsPath(path), !window.directoryPanel.isHidden,
                    window.editor === editor, editor.document === buffer,
                    application.active?.buffer === buffer, buffer.revision == revision,
                    editor.viewSelections == selections, buffer.selections == documentSelections,
                    application.searchNavigationGeneration == movement,
                    application.findWindow?.inputIdentities == query,
                    application.findWindow?.isEditingInput != true,
                    NSApp.keyWindow === keyWindow, NSApp.modalWindow === modalWindow,
                    !window.hasMarkedEditorInput, window.directoryPanel.window === panel,
                    panel?.firstResponder === responder
                else {
                    return false
                }
                return true
            }
            let url = URL(
                fileURLWithPath: path,
                isDirectory: false
            )
            // 读取只取得后台正文，直到完整复验原输入证据之后才在同一执行域内发布焦点。
            guard permitted(),
                let opened = await application.openFile(url, activateOnOpen: false, permit: permitted),
                permitted()
            else {
                return
            }
            application.activate(opened.buffer.id)
            window.window?.makeFirstResponder(window.editor)
        }
    }

    /// 业务作用：新目录激活或输入意图开始时撤销旧文件打开，旧任务不能清除新句柄或迟到夺取焦点。
    /// 参数说明: 无。
    /// 返回：请求身份先失效，随后取消等待并收回当前打开任务。
    func cancelOpen() {
        // 完成计算不等于仍有发布权，先换身份才能封住等待主执行域的旧结果。
        openGeneration = UUID()
        openTask?.cancel()
        openTask = nil
    }

    /// 业务作用：用户选择新根后先撤销原树发布权，再建立独立根节点并读取首层。
    /// 参数说明:
    /// - url: 用户明确选择的原始目录 URL。
    /// 返回：合法 URL 成为新根，实际读取失败单独显示；非法 URL 不改变原树。
    func start(_ url: URL) throws {
        try start([url])
    }

    /// 业务作用：一次发布完整有序目录工作区，各根分别读取，单项失败仍保留其余根。
    /// 参数说明:
    /// - urls: 用户同批明确请求并按实际身份去重的目录路径。
    /// 返回：有效请求建立全部根，个别读盘失败由各节点反馈。
    func start(_ urls: [URL]) throws {
        guard (1...Self.maximumRoots).contains(urls.count) else {
            throw NateError.message("目录工作区一次支持 1 至 \(Self.maximumRoots) 个根目录。")
        }
        var paths: Set<Data> = []
        let roots = try urls.compactMap { url -> URL? in
            try FileStorage.validateFileURL(url)
            let fixed = url.standardizedFileURL
            return paths.insert(Data(fixed.path.utf8)).inserted ? fixed : nil
        }
        guard application?.closing == false, let window else {
            return
        }
        // 原根的队列和观察先失权，随后才装配新根，迟到清单不能覆盖新目录。
        pause()
        records.removeAll()
        restoredTree = nil
        awaitingConnection = false
        self.roots = roots
        window.directoryPanel.setRoots(roots.map(\.path))
        window.setDirectoryVisible(true)
        for root in roots {
            load(root.path)
        }
        beginMonitoring()
    }

    /// 业务作用：每条路径只沿请求中最具体的根获得读取边界，重叠根按各自授权独立读取。
    /// 参数说明:
    /// - path: 当前树内的目录路径。
    /// 返回：匹配的最长原字节根，根之外的路径没有读取资格。
    private func root(for path: String) -> URL? {
        roots.filter { root in
            let rootPath = root.path
            return path.utf8.elementsEqual(rootPath.utf8)
                || path.utf8.starts(with: (rootPath == "/" ? rootPath : rootPath + "/").utf8)
        }.max {
            $0.path.utf8.count < $1.path.utf8.count
        }
    }

    /// 业务作用：同一目录只保留一个当前读取请求，后台完整清单在复验根、节点和请求后整体发布。
    /// 参数说明:
    /// - path: 当前树内用户展开或观察到变化的目录。
    /// - automatic: 是否来自周期观察，停用观察时只收回这一类读取。
    /// 返回：合法当前节点进入有界队列，旧请求、被移除节点和退出状态不更新树。
    func load(_ path: String, automatic: Bool = false) {
        if awaitingConnection {
            connectRestoredSidebar()
            return
        }
        // 目录节点、原根和活动窗口必须仍然存在，移出的路径不能重新排队获取展示权。
        guard let root = root(for: path), let window, application?.closing == false,
            window.directoryPanel.containsDirectory(path)
        else {
            return
        }
        let key = Data(path.utf8)
        guard !automatic || automaticMonitoring else {
            return
        }
        if requests[key] != nil {
            // 明确刷新可承接同一读取，后续停用观察时仍保留用户已经发出的手动意图。
            if !automatic {
                requests[key]?.automatic = false
            }
            return
        }
        let isRoot = path.utf8.elementsEqual(root.path.utf8)
        // 根的首层读取与下级展开各有额度，全部根已连接时仍可浏览子树。
        guard
            isRoot || records[key] != nil
                || records.values.lazy.filter({ !$0.isRoot }).count
                    < SidebarDirectorySnapshot.maximumDescendants
        else {
            window.directoryPanel.fail(path, message: "最多同时读取并观察 64 个下级目录，请重新选择较小目录范围。")
            return
        }
        let url = URL(
            fileURLWithPath: path,
            isDirectory: true
        )
        records[key] =
            records[key]
            ?? WorkspaceDirectoryRecord(
                url: url,
                root: root,
                isRoot: isRoot,
                stamp: nil
            )
        let generation = generation
        let request = UUID()
        let io = io
        let task = Task {
            [weak self, weak window] in
            guard let self, let window else {
                return
            }
            defer {
                if self.requests[key]?.id == request {
                    self.requests.removeValue(forKey: key)
                }
            }
            do {
                let (stamp, entries) = try await io.readCancellable {
                    token in
                    let contents = try DirectoryContents.read(
                        root: root,
                        directory: url,
                        permit: {
                            !token.isCancelled
                        }
                    )
                    return (
                        contents.stamp,
                        contents.entries.map {
                            DirectoryTreeEntry(
                                path: $0.url.path,
                                isDirectory: $0.isDirectory
                            )
                        }
                    )
                }
                // 相同路径也可能已属于另一根或另一轮读取；退出、关闭和节点移除都撤销原发布资格。
                guard !Task.isCancelled, self.generation == generation,
                    self.requests[key]?.id == request, self.application?.closing == false,
                    self.window === window, window.directoryPanel.containsDirectory(path)
                else {
                    return
                }
                if window.directoryPanel.present(path, entries: entries) {
                    self.records[key]?.stamp = stamp
                    self.pruneRemovedDirectories()
                    if let restored = self.restoredTree,
                        window.directoryPanel.restoreTreeState(
                            expanded: restored.expanded,
                            selected: restored.selected
                        )
                    {
                        self.restoredTree = nil
                    }
                }
            }
            catch {
                // 失败反馈也属于原请求，迟到错误不能清空新根或新一轮的节点。
                guard !Task.isCancelled, self.generation == generation,
                    self.requests[key]?.id == request, self.application?.closing == false
                else {
                    return
                }
                self.records[key]?.stamp = nil
                window.directoryPanel.fail(path, message: error.localizedDescription)
                self.pruneRemovedDirectories()
            }
        }
        requests[key] = WorkspaceDirectoryRead(id: request, task: task, automatic: automatic)
    }

    /// 业务作用：父目录更新后释放已经移出树的后代观察和请求，旧路径不能继续后台访问。
    /// 参数说明: 无。
    /// 返回：记录和队列只保留当前目录树仍有的节点。
    private func pruneRemovedDirectories() {
        guard let window else {
            return
        }
        for (key, record) in records where !window.directoryPanel.containsDirectory(record.url.path) {
            requests.removeValue(forKey: key)?.task.cancel()
            records.removeValue(forKey: key)
        }
    }

    /// 业务作用：复验已读取目录，手动刷新还会在名额释放后重试仍展开的节点。
    /// 参数说明:
    /// - retryExpanded: 用户明确刷新时允许重试已展开但尚未获得读取名额的目录。
    /// 返回：现有节点分别排队复验，当次展开意图可在容量内继续，未展开的新节点不读取。
    func refresh(retryExpanded: Bool = true) {
        if awaitingConnection {
            connectRestoredSidebar()
            return
        }
        guard let window, application?.closing == false else {
            return
        }
        refreshTask?.cancel()
        refreshTask = nil
        for record in Array(records.values) {
            load(record.url.path)
        }
        guard retryExpanded else {
            return
        }
        let pending = window.directoryPanel.expandedDirectories.filter {
            records[Data($0.utf8)] == nil && window.directoryPanel.isVisibleExpandedDirectory($0)
        }
        guard !pending.isEmpty else {
            return
        }
        let reads = requests.values.map(\.task)
        let generation = generation
        refreshTask = Task { [weak self, weak window] in
            // 让本轮原目录先更新并释放已移出的记录，再用释放的名额响应同次手动刷新。
            for read in reads {
                await read.value
                guard !Task.isCancelled else {
                    return
                }
            }
            // 换根、关闭或收起节点会撤回原展开意图，等待结束后只重试两次都处于展开状态的节点。
            guard !Task.isCancelled, let self, let window, self.generation == generation,
                self.application?.closing == false
            else {
                return
            }
            self.refreshTask = nil
            let available =
                SidebarDirectorySnapshot.maximumDescendants
                - self.records.values.lazy.filter({ !$0.isRoot }).count
            let retry = pending.lazy.filter {
                self.records[Data($0.utf8)] == nil && window.directoryPanel.isVisibleExpandedDirectory($0)
            }
            for path in Array(retry.prefix(available)) {
                self.load(path)
            }
        }
    }

    /// 业务作用：用户刷新或首次展开展示根后才取得新目录读取权，原恢复快照本身不启动观察。
    /// 参数说明: 无。
    /// 返回：仍有效的根进入首层读取并建立新观察，退出或缺席窗口时保持待连接状态。
    private func connectRestoredSidebar() {
        guard awaitingConnection, !roots.isEmpty, application?.closing == false, window != nil else {
            return
        }
        // 继续读取是新的显式用户动作，不能恢复此前已撤销任务的发布身份。
        awaitingConnection = false
        for root in roots {
            load(root.path)
        }
        beginMonitoring()
    }

    /// 业务作用：启动单个周期观察任务，目录变化只更新树，不抢正文焦点或覆盖搜索结果。
    /// 参数说明: 无。
    /// 返回：每两秒检查已读取目录，退出或失权后停止。
    private func beginMonitoring() {
        monitor?.cancel()
        guard automaticMonitoring, root != nil, !awaitingConnection, application?.closing == false else {
            monitor = nil
            return
        }
        let generation = generation
        monitor = Task {
            [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                }
                catch {
                    return
                }
                guard let self, self.generation == generation, self.automaticMonitoring,
                    self.application?.closing == false, !Task.isCancelled
                else {
                    return
                }
                await self.observe(generation: generation)
            }
        }
    }

    /// 业务作用：在保留树、手动请求和原恢复连接状态的同时切换周期观察。
    /// 参数说明:
    /// - enabled: 当前偏好明确启用或关闭观察。
    /// 返回：只有已连接且运行中的原目录才取得新的定时观察。
    func setAutomaticMonitoring(_ enabled: Bool) {
        guard automaticMonitoring != enabled else {
            return
        }
        // 先撤销观察授权再取消任务。原手动读取仍归调用者持有，不与观察共用取消动作。
        automaticMonitoring = enabled
        if !enabled {
            for (key, request) in requests where request.automatic {
                requests.removeValue(forKey: key)
                request.task.cancel()
            }
        }
        beginMonitoring()
    }

    /// 业务作用：先比较轻量目录状态，只有变化或上次读取失败时才重新枚举首层。
    /// 参数说明:
    /// - generation: 观察启动时的根请求身份。
    /// 返回：仍有效的变化节点进入读取，迟到观察不重建已关闭目录。
    private func observe(generation: UUID) async {
        for (key, record) in Array(records) {
            // 观察跨越了等待边界，退出、换根或取消后不能继续为旧树发起读取。
            guard !Task.isCancelled, automaticMonitoring, self.generation == generation,
                application?.closing == false
            else {
                return
            }
            if requests[key] != nil {
                continue
            }
            guard let previous = record.stamp else {
                load(record.url.path, automatic: true)
                continue
            }
            do {
                let stamp = try await io.readCancellable {
                    token in
                    try DirectoryContents.observe(
                        root: record.root,
                        directory: record.url,
                        permit: {
                            !token.isCancelled
                        }
                    )
                }
                guard !Task.isCancelled, automaticMonitoring, self.generation == generation,
                    application?.closing == false
                else {
                    return
                }
                if stamp != previous {
                    load(record.url.path, automatic: true)
                }
            }
            catch {
                // 旧观察的失败不属于当前树，不能用它撤下已经重新读取的目录。
                guard self.generation == generation, automaticMonitoring, application?.closing == false,
                    !Task.isCancelled
                else {
                    return
                }
                records[key]?.stamp = nil
                window?.directoryPanel.fail(record.url.path, message: error.localizedDescription)
                pruneRemovedDirectories()
            }
        }
    }

    /// 业务作用：退出或更换根前先撤销目录发布资格，取消等待及观察，保留可恢复的已有展示。
    /// 参数说明: 无。
    /// 返回：旧请求即使已经返回也不能修改树，原根和清单仍可用于取消退出后的重读。
    func pause() {
        // 请求身份先失效，随后才取消线程等待，已返回但等待主执行域的清单同样不能发布。
        generation = UUID()
        cancelOpen()
        refreshTask?.cancel()
        refreshTask = nil
        monitor?.cancel()
        monitor = nil
        for request in requests.values {
            request.task.cancel()
        }
        requests.removeAll()
        io.cancelReads()
    }

    /// 业务作用：取消退出后重新取得独立目录观察资格，不恢复旧任务的发布权。
    /// 参数说明: 无。
    /// 返回：已开启自动监视且明确连接的目录重新读取并启动观察。
    func resume() {
        // 只有仍存在且已解除退出状态的根能重新取得读取入口，空根不自动选择任何磁盘路径。
        guard automaticMonitoring, root != nil, !awaitingConnection, application?.closing == false else {
            return
        }
        refresh(retryExpanded: false)
        beginMonitoring()
    }

    /// 业务作用：关闭目录工作区先停止读取和观察，再隐藏侧栏，文件和正文均保持原状。
    /// 参数说明: 无。
    /// 返回：根与观察记录释放，目录侧栏收起。
    func stop() {
        // 先撤销所有发布资格，再释放根与行对象，关闭后的异步返回不能重建不可见侧栏。
        pause()
        roots.removeAll()
        restoredTree = nil
        awaitingConnection = false
        records.removeAll()
        window?.directoryPanel.clear()
        window?.setDirectoryVisible(false)
    }
}
