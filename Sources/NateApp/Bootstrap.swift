import AppKit
import NateCore
import NatePlatform
import NateSearch
import NateStorage
import NateSyntax
import NateUI

@MainActor
final class ApplicationController: NSObject, NSApplicationDelegate {
    nonisolated let fileAccess = CoordinatedFileAccess(coordinator: WorkspaceFileCoordinator())
    nonisolated let fileOperations = FileOperationLedger()
    var documents: [WorkspaceDocument] = []
    var activeID: UUID?
    var active: WorkspaceDocument? {
        documents.first {
            $0.buffer.id == activeID
        }
    }
    var mainWindow: EditorWindow?
    var workspaceWindows: [EditorWindow] = []
    var windowTabGroups: [ObjectIdentifier: [UUID]] = [:]
    let workspaceTabSwitching = WorkspaceTabSwitching()
    var registry: LanguageRegistry?
    var bundledKeywordRegistry: LanguageRegistry?
    var keywordDefaults: UserDefaults?
    var completionCatalog: CompletionCatalog?
    let completionOverrides = CompletionOverridesRuntime(kind: .completion, label: "补全") { xml, permit in
        guard permit() else {
            throw CancellationError()
        }
        return try CompletionDefinition(importing: xml)
    }
    var functionListCatalog: FunctionListCatalog?
    let functionListAssociations = FunctionListAssociationRuntime()
    let functionListOverrides = LanguageXMLOverrides<PreparedFunctionList>(kind: .functionList, label: "函数列表")
    {
        xml,
        permit in
        try PreparedFunctionList(FunctionListDefinition(data: xml), permit: permit)
    }
    var structureTask: Task<Void, Never>?
    var directoryWorkspace: DirectoryWorkspaceController?
    var directoryWorkspaceRequest = UUID()
    let sidebarRecovery = SidebarRecoveryRuntime()
    let pausedWorkspace = PausedWorkspaceRuntime()
    let multipleSelection = MultipleSelectionRuntime()
    let columnEditing = ColumnEditingRuntime()
    let historyAction = HistoryActionRuntime()
    let lineSorting = LineSortingRuntime()
    let displayPreferences = EditorDisplayPreferencesRuntime()
    let themePreferences = ThemePreferencesRuntime()
    let wordPreferences = WordBoundaryRuntime()
    let delimiterPreferences = DelimiterSelectionRuntime()
    let dateTimePreferences = DateTimePreferencesRuntime()
    let fileOpeningPreferences = FileOpeningPreferencesRuntime()
    let webSearch = WebSearchRuntime()
    let userConfiguration = UserConfigurationRuntime()
    let documentComparison = DocumentComparisonRuntime()
    var markdownTabPreviews: [ObjectIdentifier: MarkdownTabPreview] = [:]
    let directoryComparison = DirectoryComparisonRuntime()
    let projectPanelStates = [
        ProjectPanelState(),
        ProjectPanelState(),
        ProjectPanelState(),
    ]
    var projectOpenTask: Task<Void, Never>?
    var projectOpenGeneration = UUID()
    var structureGeneration = UUID()
    var structureRequestKey: String?
    var completionTask: Task<Void, Never>?
    var completionGeneration = UUID()
    var codecs: LegacyCodecCatalog?
    var userLanguages: [String: UDLDefinition] = [:]
    var userLanguageSources: [String: URL] = [:]
    var userLanguageBaselines: [String: DiskBaseline] = [:]
    var publishingResources = false
    var findWindow: FindReplaceWindow?
    let searchSettingsIO = IOExecutor(
        name: "nate.search.settings",
        concurrency: 1,
        maximumStalled: 0
    )
    var searchSettingsURL: URL?
    var searchSettingsState = SearchWindowState()
    var searchSettingsBaseline: DiskBaseline?
    var searchSettingsReady = false
    var searchSettingsError: String?
    var pendingSearchSettings: SearchWindowState?
    var searchSettingsTask: Task<Void, Never>?
    var fileTasksWindow: FileTasksWindow?
    var savedBackupsWindow: SavedBackupsWindow?
    var savedBackupRecords: [SavedFileBackup] = []
    var backupBrowserTask: Task<Void, Never>?
    var backupBrowserGeneration = UUID()
    let fileIO = IOExecutor(name: "nate.files", concurrency: 2)
    let readIO = IOExecutor(name: "nate.reads", concurrency: 2)
    let recoveryIO = IOExecutor(name: "nate.recovery", concurrency: 1, maximumStalled: 0)
    let commandIO = IOExecutor(name: "nate.commands", concurrency: 1, maximumStalled: 0)
    var externalCommandTask: Task<Void, Never>?
    var lastExternalOutput: String?
    let nativePlugins = NatePluginRuntime()
    var recovery: RecoveryStore?
    let recoveryStorage = RecoveryStorageRuntime()
    let windowRecovery = WorkspaceWindowRecovery()
    let editorFramePersistence = WorkspaceEditorFramePersistence()
    let recoveryProgress = RecoveryProgressLedger()
    var saveBackupStore: SaveBackupStore?
    var saveBackupPolicy = SaveBackupPolicy()
    var saveBackupSettingsError: String?
    var recoveryReady = false
    var instanceLease: InstanceLease?
    var instanceInbox: InstanceInbox?
    var processingInstanceRequests = false
    var instanceRequestTask: Task<Void, Never>?
    var startupArguments: CLIArguments?
    var applicationSupport: URL?
    var autosaveTask: Task<Void, Never>?
    var recoveryTask: Task<Bool, Never>?
    var lastRecoverySucceeded = false
    var nextRecoveryRetry = ContinuousClock.now
    var recoveryFailureCount = 0
    var nextRecoveryCollection = ContinuousClock.now
    var initialRecoveryConfirmation = true
    var publishedRecoveryWorkspace: RecoveryWorkspaceState?
    var searchTask: Task<Void, Never>?
    var incrementalTask: Task<Void, Never>?
    var incrementalOrigin: IncrementalSearchOrigin?
    var incrementalGeneration = UUID()
    var incrementalOptions = IncrementalSearchOptions()
    var incrementalDefaults: UserDefaults?
    let incrementalHighlights = IncrementalHighlightRuntime()
    let selectedTextPreferences = SelectedTextHighlightPreferencesRuntime()
    var searchNavigationEvidence: SearchNavigationEvidence?
    var searchNavigationGeneration = UUID()
    var externalObservationTask: Task<Void, Never>?
    var externalObservationNeedsDigest = false
    var fileWakeObserver: NSObjectProtocol?
    var externalStamps: [UUID: FileStamp] = [:]
    var targetReservations: [Data: WorkspaceFileReservation] = [:]
    var queryGeneration = UUID()
    var quickFindGeneration: UUID?
    var closing = false
    var closingDocumentIDs: Set<UUID> = []
    var initialized = false
    var pendingFinderURLs: [[URL]] = []
    var finderOpenTask: Task<Void, Never>?
    var recentClosed: [ClosedTab] = []
    var clipboardHistory: [ClipboardHistoryRecord] = []
    let historyPersistence = ClipboardHistoryRuntime()
    var clipboardDefaults: UserDefaults?
    var copyLineWithoutSelection = true
    var adaptClipboardLineEndings = false
    var clipboardRecordingGeneration: UUID?
    var autosaveEnabled = true
    var macroRecording = false {
        didSet {
            if oldValue != macroRecording {
                macroRecordingGeneration = UUID()
            }
        }
    }
    var macroRecordingGeneration = UUID()
    var macroActionsGeneration = UUID()
    var macroActions: [MacroAction] = [] {
        didSet {
            macroActionsGeneration = UUID()
            if !macroRecording {
                macroRecorder.reset()
            }
        }
    }
    var macroPlaying = false
    var rangeSelectionAnchor: RangeSelectionAnchor?
    let macroPlayback = MacroPlaybackRuntime()
    let macroRecorder = MacroRecordingRuntime()
    let macroLibrary = MacroLibraryRuntime()
    let keyboardMap = KeyboardMapRuntime()
    let runCommands = RunCommandRuntime()
    let textTools = TextToolRuntime()
    let digests = DigestRuntime()
    let printing = PrintRuntime()
    var choosingDocumentExport = false
    let tabPreferences = TabPreferencesRuntime()
    let indentationPreferences = IndentationPreferencesRuntime()
    let pairPreferences = PairPreferencesRuntime()
    var retainedWindows: [NSWindowController] = []
    var resultNavigation: [ResultNavigation] = []
    var resultBatches: [SearchResultBatchState] = []
    var projectSearchScope: (generation: UUID, panels: Set<Int>)?
    var resultNavigationTask: Task<Void, Never>?
    var resultNavigationGeneration = UUID()
    var resultExportTask: Task<Void, Never>?
    var resultExportGeneration = UUID()
    var resultPathOpenTask: Task<Void, Never>?
    var resultPathOpenGeneration = UUID()
    var markCopyTask: Task<DocumentMarkCopyPublication?, Never>?
    var markCopyGeneration = UUID()
    var markSearchGeneration: UUID?
    let styleMarks = StyleMarkRuntime()
    let bookmarkActions = BookmarkActionRuntime()

    /// 业务作用：完成资源与恢复装配后显示可输入窗口，冷启动打开事件先排队。
    /// 参数说明:
    /// - notification: 系统启动完成通知。
    /// 返回：异步装配，主事件循环保持可响应。
    func applicationDidFinishLaunching(_ notification: Notification) {
        connectConfigurationDefaults(.standard)
        NSApp.registerServicesMenuSendTypes([.string], returnTypes: [.string])
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(receiveInstanceRequest(_:)),
            name: InstanceInbox.notification,
            object: nil
        )
        Task {
            await bootstrap()
        }
    }

    /// 业务作用：固定应用数据目录并恢复可靠索引，冲突内容不自动覆盖原路径。
    /// 参数说明: 无。
    /// 返回：窗口、命令与每秒调度全部启动。
    func bootstrap() async {
        do {
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            ).appendingPathComponent("Nate", isDirectory: true)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            applicationSupport = support
            let arguments = try CLIArguments(Array(CommandLine.arguments.dropFirst()))
            startupArguments = arguments
            let inbox = try await fileIO.run {
                try InstanceInbox(directory: support.appendingPathComponent("Requests", isDirectory: true))
            }
            instanceInbox = inbox
            guard let lease = InstanceLease(path: support.appendingPathComponent("workspace.lock").path)
            else {
                let payload = try JSONEncoder().encode(arguments)
                _ = try await fileIO.run {
                    try inbox.enqueue(payload)
                }
                DistributedNotificationCenter.default().postNotificationName(
                    InstanceInbox.notification,
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                let existing = NSRunningApplication.runningApplications(
                    withBundleIdentifier: "io.github.Nasa666999.nate"
                )
                .first {
                    $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                }
                existing?.activate(options: [])
                NSApp.terminate(nil)
                return
            }
            instanceLease = lease
            saveBackupStore = SaveBackupStore(directory: support.appendingPathComponent("SavedBackups"))
            loadSaveBackupPolicy()
            loadIncrementalOptions(from: .standard)
            loadSelectedTextHighlightOptions(from: .standard)
            loadMultipleSelectionOptions(from: .standard)
            loadClipboardOptions(from: .standard)
            configureClipboardHistory()
            configureMacroLibrary()
            configureKeyboardMap()
            configureRunCommands()
            await loadSearchSettings()
            if arguments.noRestore {
                // 跳过恢复时先保留整个旧工作区，不能用空索引覆盖其唯一正文引用。
                try await recoveryIO.run {
                    let old = support.appendingPathComponent("Recovery", isDirectory: true)
                    if FileManager.default.fileExists(atPath: old.path) {
                        try FileManager.default.moveItem(
                            at: old,
                            to: support.appendingPathComponent(
                                "Recovery-paused-" + UUID().uuidString,
                                isDirectory: true
                            )
                        )
                    }
                }
            }
            let store = RecoveryStore(
                directory: support.appendingPathComponent("Recovery", isDirectory: true)
            )
            recovery = store
            loadRecoveryStoragePolicy()
            codecs = try LegacyCodecCatalog(
                directory: SystemIntegration.resourceDirectory().appendingPathComponent("encodings")
            )
            registry = try LanguageRegistry(
                directory: SystemIntegration.resourceDirectory().appendingPathComponent("languages")
            )
            configureKeywordAdditions()
            await configureEditorThemes(
                directory: SystemIntegration.resourceDirectory().appendingPathComponent("themes")
            )
            let restored = try await recoveryIO.read {
                let result = try store.restoreSnapshots()
                return (
                    documents: result.documents.map {
                        (record: $0.metadata, tree: $0.text, reference: $0.reference)
                    }, active: result.active
                )
            }
            recoveryReady = true
            do {
                let directory = SystemIntegration.resourceDirectory().appendingPathComponent("completion")
                completionCatalog = try await fileIO.run {
                    try CompletionCatalog(directory: directory)
                }
            }
            catch {
                SystemIntegration.alert("补全资源未载入", error.localizedDescription)
            }
            do {
                let directory = SystemIntegration.resourceDirectory().appendingPathComponent("function-list")
                functionListCatalog = try await fileIO.run {
                    try FunctionListCatalog(directory: directory)
                }
            }
            catch {
                SystemIntegration.alert("函数列表资源未载入", error.localizedDescription)
            }
            await loadUserLanguages()
            await loadCompletionOverrides()
            await loadLanguageXMLOverrides(functionListOverrides)
            await loadFunctionListAssociations()
            for (record, tree, reference) in restored.documents {
                let document = WorkspaceDocument(
                    name: record.name,
                    text: record.text,
                    textTree: tree,
                    id: record.id,
                    encoding: record.encoding,
                    lineEnding: record.lineEnding ?? .lf,
                    revision: record.revision
                )
                document.savedEncoding = record.encoding
                document.language = record.language
                document.pinned = record.pinned ?? false
                try document.restoreSelections(from: record)
                document.buffer.bookmarks = record.bookmarks
                document.buffer.isReadOnly = record.readOnly
                document.recoveryReference = reference
                document.recoveryRevision = record.revision
                document.state = "恢复正文已载入 · 尚未选择原文件"
                if let path = record.path {
                    // 恢复正文先显示，原路径核验完成前不授予自动写入权。
                    document.pendingOriginalPath = path
                    document.pendingOriginalBaseline = record.baseline
                    document.state = "恢复内容已载入 · 原路径正在核验"
                }
                // 完整状态已从同一正文恢复，运行代次用于后续轻量比较；旧记录留待下一周期写入完整身份。
                document.lastRecoveryMetadata =
                    record.selectionState == nil ? "" : document.recoveryMetadataKey
                documents.append(document)
            }
            activeID = restored.active
            publishedRecoveryWorkspace = RecoveryWorkspaceState(
                documentIDs: documents.map {
                    $0.buffer.id
                },
                activeID: restored.active
            )
        }
        catch {
            SystemIntegration.alert("启动信息", error.localizedDescription)
            // 未取得进程级写入权时不得退化成另一个可自动写盘的工作区。
            if instanceLease == nil {
                NSApp.terminate(nil)
                return
            }
        }
        if documents.isEmpty {
            _ = newDocument()
        }
        if active == nil {
            activeID = documents.first?.buffer.id
        }
        guard let active else {
            return
        }
        let layout = await loadWorkspaceWindowLayout()
        let window = makeRestoredWorkspaceWindows(from: layout, fallback: active)
        await loadSidebarRecovery()
        buildMenus()
        refreshUI()
        for restored in editorWindows where restored !== window {
            restored.window?.orderFront(nil)
        }
        window.showWindow(nil)
        window.window?.makeKeyAndOrderFront(nil)
        window.window?.makeFirstResponder(window.editor)
        NSApp.activate(ignoringOtherApps: true)
        initialized = true
        startAutosave()
        for document in documents where document.pendingOriginalPath != nil {
            verifyRecoveryBinding(document)
        }
        startFinderOpenRequests()
        await finderOpenTask?.value
        await handleCLI(startupArguments)
        await drainInstanceRequests()
    }

    /// 业务作用：所有界面入口统一委派给应用命令与文件协调。
    /// 参数说明:
    /// - window: 待连接的编辑窗口。
    /// 返回：窗口只发出意图，不执行磁盘访问。
    func connect(_ window: EditorWindow) {
        connectClipboardSource(window)
        window.editor.onOpenTextLink = {
            [weak self] editor, link, page in
            self?.openTextLink(link, page: page, from: editor)
        }
        window.projectPanels.onAction = {
            [weak self] index, action, node in
            self?.routeProjectAction(action, panel: index, node: node)
        }
        window.projectPanels.onOpen = {
            [weak self] index, node in self?.openProjectNode(node, panel: index)
        }
        window.projectPanels.onSelectionChange = {
            [weak self] _ in self?.cancelProjectOpen()
        }
        window.projectPanels.onHide = {
            [weak self, weak window] in
            self?.cancelProjectOpen()
            window?.setProjectsVisible(false)
        }
        window.onIncrementalQuery = {
            [weak self] query, options in self?.searchIncrementally(query, options: options)
        }
        window.selectedTextHighlightSettings = {
            [weak self, weak window] target in
            guard let self, let window else {
                return nil
            }
            return self.selectedTextHighlightSettings(for: target, in: window)
        }
        window.onIncrementalOptions = {
            [weak self] options in self?.saveIncrementalOptions(options)
        }
        window.incrementalSearch.onHighlightChange = {
            [weak self] query, options in self?.refreshIncrementalHighlights(query, options: options)
        }
        window.onIncrementalSuspend = {
            [weak self] in
            guard let self else {
                return false
            }
            let pending = self.incrementalTask != nil || self.incrementalHighlights.key != nil
            self.cancelIncrementalSearch()
            self.cancelIncrementalHighlights()
            return pending
        }
        window.onCommand = {
            [weak self, weak window] command in
            guard let self, self.mainWindow === window else {
                return
            }
            self.route(command, keyboardEvent: NSApp.currentEvent)
        }
        connectWorkspaceTabs(window)
        window.onEdit = {
            [weak self, weak window] in
            if let window {
                self?.workspaceWindowDidEdit(window)
            }
        }
        window.onTextInput = {
            [weak self] in self?.recordTextInput($0)
        }
        window.onPairInput = {
            [weak self] in self?.recordPairInput($0)
        }
        window.onCompletionInput = {
            [weak self] in self?.recordCompletionInput($0)
        }
        window.onEditorCommand = {
            [weak self] in self?.recordEditorCommand($0)
        }
        window.onClipboardCapture = {
            [weak self] in self?.rememberClipboard($0)
        }
        window.onClipboardPaste = {
            [weak self] in self?.recordClipboardPaste($0, adapting: $1)
        }
        window.onClipboardCopy = {
            [weak self] in self?.recordClipboardCopy(cutting: $0, copyLine: $1)
        }
        window.setClipboardOptions(
            copyLine: copyLineWithoutSelection,
            adaptEndings: adaptClipboardLineEndings
        )
        window.onWindowClose = {
            [weak self, weak window] in
            if let window {
                self?.closeWorkspaceWindow(window)
            }
        }
        window.onWindowFrameChange = {
            [weak self, weak window] in
            if let window {
                self?.schedulePreferredEditorFrame(from: window)
            }
        }
        window.onWindowFrameClose = {
            [weak self, weak window] in self?.flushPreferredEditorFrame(from: window)
        }
        window.onWorkspaceFocus = {
            [weak self, weak window] in
            if let window {
                self?.selectWorkspaceWindow(window)
            }
        }
        window.onOpenURLs = {
            [weak self, weak window] urls in
            guard let window else {
                return
            }
            Task {
                for url in urls {
                    await self?.openFile(url, in: window)
                }
            }
        }
        window.onResult = {
            [weak self] index in self?.navigateResult(index)
        }
        window.searchResults.onActivate = {
            [weak self, weak window] batch, hit in
            guard let self, self.mainWindow === window else {
                return
            }
            self.navigateSearchResult(batch: batch, hit: hit)
        }
        window.searchResults.onRemoveBatches = {
            [weak self, weak window] ids in
            guard let self, self.mainWindow === window else {
                return
            }
            self.removeSearchResultBatches(ids)
        }
        window.searchResults.onRemove = {
            [weak self, weak window] requests in
            guard let self, self.mainWindow === window else {
                return
            }
            self.removeSearchResults(requests)
        }
        connectSearchResultSources(window)
        window.searchResults.setPreferences(searchSettingsState.results)
        window.searchResults.onPreferencesChange = {
            [weak self, weak window] preferences in
            guard let self, self.mainWindow === window else {
                return
            }
            self.setSearchResultPreferences(preferences)
        }
    }

    /// 业务作用：激活既有文档并同步当前语言和保存状态。
    /// 参数说明:
    /// - id: 稳定文档身份。
    /// - targetWindow: 需要显示正文的原窗口，省略时使用当前编辑窗口。
    /// - recordTabVisit: 正常激活更新窗口访问顺序，持续 Control 浏览等手势结束再确认。
    /// 返回：正文成功显示时为真；退出、旧窗口或未确认输入拒绝切换。
    @discardableResult
    func activate(_ id: UUID, in targetWindow: EditorWindow? = nil, recordTabVisit: Bool = true) -> Bool {
        let window = targetWindow ?? mainWindow
        // 退出已经固定工作区保护集合，标签选择不能在最终索引发布期间改变活动身份。
        guard !closing, isWorkspaceWindowAvailable(window),
            let document = documents.first(where: { $0.buffer.id == id })
        else {
            return false
        }
        let isCurrent = window === mainWindow
        if isCurrent {
            // 切换标签结束原视图的增量会话，旧计算不能沿稳定 UUID 导航到新活动正文。
            cancelIncrementalSearch(resetOrigin: true)
            cancelCompletion()
            cancelTextTool()
        }
        // 候选尚未安全进入正文时保留原窗口与活动文档，不能发布指向未显示正文的命令身份。
        guard window?.showDocument(document.buffer, focus: isCurrent) != false else {
            return false
        }
        attachWorkspaceTab(id, to: window)
        if recordTabVisit, let window {
            if workspaceTabSwitching.cycle?.window === window {
                finishWorkspaceTabCycle()
            }
            rememberWorkspaceTab(id, in: window)
        }
        if isCurrent {
            activeID = id
            window?.restoreEditorFocusFromFloatingPanel()
            if window?.isIncrementalSearchVisible == true {
                window?.incrementalSearch.feedback.stringValue = "文档已切换，可继续查找。"
            }
        }
        refreshUI()
        return true
    }
}
