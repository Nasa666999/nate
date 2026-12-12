import AppKit
import NateCore
import NateUI

@MainActor
final class MacroPlaybackRuntime {
    var generation = UUID()
    var taskID: UUID?
    var task: Task<Void, Never>?

    /// 业务作用：宏播放持有独立取消代次和实际任务，停止等待不冒充后台动作已经结束。
    /// 参数说明: 无。
    /// 返回：没有活动播放的初始状态。
    init() {}
}

@MainActor
struct MacroPlaybackProof {
    let document: WorkspaceDocument
    let window: EditorWindow
    let editor: EditorView
    private(set) var focus: UUID
    let editing: UUID
    let target: UInt64
    var revision: UInt64
    var documentSelection: UUID
    var viewSelection: UUID
    var clipboard: UUID
    var bookmarks: UUID
    private var marks: UUID?
    private var folding: UUID?
    private var scrollSynchronization: UUID?
    private var tabOrder: UUID?

    /// 业务作用：固定宏真实作用的文档实例、视图和控制代次，不能沿往返焦点或后来选择继续执行。
    /// 参数说明:
    /// - document: 原活动文档实例。
    /// - window: 原工作区窗口。
    /// - editor: 原实际正文焦点视图。
    /// - trackingMarks: 当前宏含颜色动作，外部标记变化会使后续动作失去资格。
    /// - trackingFolds: 当前宏含折叠动作，外部投影及结构变化会使旧宏失去资格。
    /// - trackingScrollSynchronization: 当前宏含同步滚动，并持续核对原双视图与同步轴。
    /// - trackingTabOrder: 当前宏含标签重排，并持续核对原窗口的标签顺序。
    /// 返回：输入法确认完成后的完整播放依据。
    init(
        document: WorkspaceDocument,
        window: EditorWindow,
        editor: EditorView,
        trackingMarks: Bool = false,
        trackingFolds: Bool = false,
        trackingScrollSynchronization: Bool = false,
        trackingTabOrder: Bool = false
    ) {
        self.document = document
        self.window = window
        self.editor = editor
        focus = editor.focusGeneration
        editing = document.buffer.editingAuthorityGeneration
        target = document.targetGeneration
        revision = document.buffer.revision
        documentSelection = document.buffer.selectionGeneration
        viewSelection = editor.selectionGeneration
        clipboard = editor.clipboardOperationGeneration
        bookmarks = document.buffer.bookmarkGeneration
        marks = trackingMarks ? document.buffer.markGeneration : nil
        folding = trackingFolds ? editor.foldingGeneration : nil
        scrollSynchronization = trackingScrollSynchronization ? window.scrollSynchronizationGeneration : nil
        tabOrder = trackingTabOrder ? window.tabOrderIdentity : nil
    }

    /// 业务作用：宏自己的事务可以推进正文，但窗口、焦点和编辑权限必须一直属于原实例。
    /// 参数说明:
    /// - application: 当前工作区和真实焦点的唯一来源。
    /// 返回：全部控制证据未变化时为真，角色或焦点往返也失去资格。
    func matchesAuthority(_ application: ApplicationController) -> Bool {
        guard !Task.isCancelled, let (current, currentWindow, currentEditor) = application.quickFindContext()
        else {
            return false
        }
        return current === document && currentWindow === window && currentEditor === editor
            && editor.focusGeneration == focus && document.targetGeneration == target
            && document.buffer.editingAuthorityGeneration == editing && !document.buffer.isReadOnly
    }

    /// 业务作用：让出事件循环后复验上项真实结果，外来输入、选择和书签变化不能成为旧宏的新起点。
    /// 参数说明:
    /// - application: 当前活动工作区。
    /// 返回：原控制证据及上一项发布的正文和选择均未变化时为真。
    func matches(_ application: ApplicationController) -> Bool {
        matchesAuthority(application) && document.buffer.revision == revision
            && document.buffer.selectionGeneration == documentSelection
            && editor.selectionGeneration == viewSelection
            && editor.clipboardOperationGeneration == clipboard
            && document.buffer.bookmarkGeneration == bookmarks
            && marks.map { document.buffer.markGeneration == $0 } != false
            && folding.map { editor.foldingGeneration == $0 } != false
            && hasCurrentScrollSynchronization
            && hasCurrentTabOrder
    }

    /// 业务作用：文件宏允许正常确认面板暂时持有焦点，原编辑对象、路径、权限、选区与输入仍须持续有效。
    /// 参数说明:
    /// - application: 当前实际文件搜索的工作区。
    /// 返回：原文档及视图仍与本次文件动作相符时可继续逐文件执行。
    func matchesFileSearch(_ application: ApplicationController) -> Bool {
        application.active === document && application.mainWindow === window && window.editor === editor
            && !window.hasMarkedEditorInput && !document.buffer.isReadOnly
            && document.targetGeneration == target && document.buffer.editingAuthorityGeneration == editing
            && document.buffer.revision == revision
            && document.buffer.selectionGeneration == documentSelection
            && editor.selectionGeneration == viewSelection && document.buffer.bookmarkGeneration == bookmarks
            && editor.clipboardOperationGeneration == clipboard
    }

    /// 业务作用：由批量替换自身的原生确认窗口返回正文时重新确认实际键盘路径。
    /// 参数说明:
    /// - application: 持有原工作区及正文焦点的应用。
    /// 返回：原文档、选择和被跟踪的状态都保持后，记录确认窗口交还的正文焦点。
    mutating func acceptSearchConfirmation(_ application: ApplicationController) -> Bool {
        guard !Task.isCancelled, matchesFileSearch(application),
            marks.map({ document.buffer.markGeneration == $0 }) != false,
            folding.map({ editor.foldingGeneration == $0 }) != false,
            hasCurrentScrollSynchronization, hasCurrentTabOrder,
            let (current, currentWindow, currentEditor) = application.quickFindContext(),
            current === document, currentWindow === window, currentEditor === editor
        else {
            return false
        }
        // 确认结束只承接自身对话框导致的焦点代次变化，原正文和选择已经重新取得同一证据。
        focus = editor.focusGeneration
        return true
    }

    /// 业务作用：承接同一文件搜索同步展示结果时造成的排版变化，保持原宏正文和焦点资格。
    /// 参数说明:
    /// - application: 持有原编辑器及真实键盘焦点的应用。
    /// 返回：只在原选择、正文与跟踪状态仍一致时登记排版撤销的剪贴板代次。
    mutating func acceptFileSearchPresentation(_ application: ApplicationController) -> Bool {
        var published = self
        // 结果停靠可能改变可用宽度并取消该视图的剪贴板操作，只有同步呈现期间能承接这次变化。
        published.clipboard = editor.clipboardOperationGeneration
        guard published.matches(application) else {
            return false
        }
        self = published
        return true
    }

    /// 业务作用：检验原分屏及同步开关在其它异步步骤执行期间仍有当前权限。
    /// 参数说明: 无。
    /// 返回：正在跟踪的窗口同步代次仍然一致，或当前宏无需同步证据时为真。
    var hasCurrentScrollSynchronization: Bool {
        scrollSynchronization.map { window.scrollSynchronizationGeneration == $0 } != false
    }

    /// 业务作用：只有明确的同步动作可以把实际新开关登记为宏自己的后继来源。
    /// 参数说明: 无。
    /// 返回：原窗口同步结果成为下一项的当前代次。
    mutating func acceptScrollSynchronization() {
        scrollSynchronization = window.scrollSynchronizationGeneration
    }

    /// 业务作用：异步步骤返回时复验原标签集合和顺序，用户往返重排也会使旧结果失权。
    /// 参数说明: 无。
    /// 返回：不跟踪标签或当前顺序仍属于宏时为真。
    var hasCurrentTabOrder: Bool {
        tabOrder.map { window.tabOrderIdentity == $0 } != false
    }

    /// 业务作用：宏自己的重排确认后才能接管已发布的新顺序。
    /// 参数说明: 无。
    /// 返回：原窗口当前顺序代次进入后继动作证据。
    mutating func acceptTabOrder() {
        tabOrder = window.tabOrderIdentity
    }

    /// 业务作用：只在本项真实成功且控制证据仍有效后登记下一项来源，不接受让出事件循环期间的外来变更。
    /// 参数说明: 无。
    /// 返回：下一项使用刚完成动作的正文、选择及书签代次。
    mutating func advance() {
        revision = document.buffer.revision
        documentSelection = document.buffer.selectionGeneration
        viewSelection = editor.selectionGeneration
        clipboard = editor.clipboardOperationGeneration
        bookmarks = document.buffer.bookmarkGeneration
        if marks != nil {
            marks = document.buffer.markGeneration
        }
        if folding != nil {
            folding = editor.foldingGeneration
        }
    }
}

extension ApplicationController {
    /// 业务作用：菜单启动的宏保留实际任务，重复点击不会创建并发播放。
    /// 参数说明:
    /// - repetitions: 本次完整播放次数，必须为一至一万。
    /// - actions: 命名定义或预览的完整动作，省略时固定当前临时录制。
    /// - untilDocumentEnd: 每轮完整动作之间按主光标检查文末。
    /// 返回：合法且空闲时启动一项可取消播放；忙碌或范围无效时不替换现有任务。
    func startMacro(repetitions: Int, actions: [MacroAction]? = nil, untilDocumentEnd: Bool = false) {
        let selected = actions ?? macroActions
        guard (1...10_000).contains(repetitions), macroPlayback.task == nil, !macroPlaying,
            !macroRecording, !selected.isEmpty
        else {
            return
        }
        let runtime = macroPlayback
        let request = UUID()
        runtime.generation = request
        runtime.taskID = request
        runtime.task = Task {
            [weak self] in
            defer {
                if runtime.taskID == request {
                    runtime.task = nil
                    runtime.taskID = nil
                    self?.refreshMacroLibraryPresentation()
                }
            }
            guard let self, runtime.generation == request else {
                return
            }
            await self.playMacro(
                repetitions: repetitions,
                selectedActions: selected,
                untilDocumentEnd: untilDocumentEnd
            )
        }
        refreshMacroLibraryPresentation()
    }

    /// 业务作用：明确停止先收回后续动作权限，再取消正在等待的计算，已提交步骤仍保留并可撤销。
    /// 参数说明: 无。
    /// 返回：旧播放不能取得下一项权限，实际任务返回前仍保持忙碌状态。
    func cancelMacro() {
        macroPlayback.generation = UUID()
        macroPlayback.task?.cancel()
        refreshMacroLibraryPresentation()
    }

    /// 业务作用：宏菜单与实际录制、播放任务共用启用状态，不能在播放间隙替换动作列表。
    /// 参数说明:
    /// - item: 需要更新录制勾选状态的菜单项。
    /// - id: 统一命令标识。
    /// 返回：属于宏菜单时提供明确状态，其它命令为空。
    func validateMacroMenu(_ item: NSMenuItem, id: String) -> Bool? {
        let busy = macroPlaying || macroPlayback.task != nil
        if id.hasPrefix("savedMacro:") {
            guard let value = UUID(uuidString: String(id.dropFirst(11))) else {
                return false
            }
            return !closing && !busy && !macroRecording && macroLibrary.ready && macroLibrary.task == nil
                && macroLibrary.definitions.contains(where: {
                    $0.id == value
                })
                && quickFindContext() != nil && active?.buffer.isReadOnly == false
        }
        switch id {
        case "macroLibrary":
            return !closing && applicationSupport != nil
        case "saveNamedMacro":
            return canChangeMacroLibrary() && !macroActions.isEmpty
        case "previewMacro":
            return !closing && !busy && macroLibrary.previewDefinition != nil
        case "recordMacro":
            item.state = macroRecording ? .on : .off
            return !closing && !busy && (macroRecording || quickFindContext() != nil)
        case "playMacro", "repeatMacro", "macroUntilEnd":
            return !closing && !busy && !macroRecording && !macroActions.isEmpty
                && quickFindContext() != nil && active?.buffer.isReadOnly == false
        case "cancelMacro":
            return busy
        case "saveMacro":
            return !closing && !busy && !macroRecording && !macroActions.isEmpty
        case "loadMacro":
            return !closing && !busy && !macroRecording
        default:
            return nil
        }
    }
}
