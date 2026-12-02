import AppKit
import NateCore
import NateUI

private struct ComparisonRevisions: Equatable {
    let original: UInt64
    let revised: UInt64
}

private struct PreparedLiveComparison: Sendable {
    let changes: TextComparison
    let removed: PreparedTextHighlights
    let added: PreparedTextHighlights
    let removedDetail: PreparedTextHighlights?
    let addedDetail: PreparedTextHighlights?
    let coversAllPairedLines: Bool
}

@MainActor
final class LiveDocumentComparison {
    weak var window: EditorWindow?
    weak var original: WorkspaceDocument?
    weak var revised: WorkspaceDocument?
    let sidebar = LiveComparisonSidebar()
    var onPairEdited: (() -> Void)?
    var task: Task<Void, Never>?
    private var requested: ComparisonRevisions?
    private var published: ComparisonRevisions?
    private var generation = UUID()
    private var comparison: TextComparison?

    /// 业务作用：关联两个已经由普通编辑窗口接管的正文，比较只持有视图的差异权威。
    /// 参数说明:
    /// - window: 实际双栏编辑窗口。
    /// - original: 左侧共享工作区文档。
    /// - revised: 右侧共享工作区文档。
    /// 返回：可观察任一侧修订的独立比较会话。
    init(window: EditorWindow, original: WorkspaceDocument, revised: WorkspaceDocument) {
        self.window = window
        self.original = original
        self.revised = revised
        sidebar.onChangeSelected = { [weak self] index in
            self?.reveal(index)
        }
    }

    /// 业务作用：对照挂载的真实左右正文，标签切换、关闭或重新分屏后立即撤回原比较。
    /// 参数说明: 无。
    /// 返回：实际两侧身份与本会话仍完全一致时为真。
    var displaysOriginalPair: Bool {
        guard let original, let revised, let views = window?.visibleEditorViews, views.count == 2,
            !original.closing, !revised.closing
        else {
            return false
        }
        return views[0].document === original.buffer && views[1].document === revised.buffer
    }

    /// 业务作用：正文或元数据改变后同步状态，在两个已提交修订上有界准备差异。
    /// 参数说明:
    /// - io: 独立且有界的比较后台读取通道。
    /// 返回：现有编辑继续，旧导航立即失权，完整新结果在两个原编辑视图中一次发布。
    func update(using io: IOExecutor) {
        guard let original, let revised, displaysOriginalPair else {
            return
        }
        sidebar.setSources(left: sourceStatus(original), right: sourceStatus(revised))
        let revisions = ComparisonRevisions(
            original: original.buffer.revision,
            revised: revised.buffer.revision
        )
        guard requested != revisions else {
            return
        }
        if requested != nil {
            onPairEdited?()
        }
        // 原偏移不能再用于晚到的差异跳转。先撤回旧高亮及导航，再延迟准备当前两份正文。
        invalidate()
        sidebar.display(nil, message: "正在计算当前差异…")
        requested = revisions
        let request = generation
        let left = original.buffer.snapshot
        let right = revised.buffer.snapshot
        task = Task { [weak self] in
            defer {
                if self?.generation == request {
                    self?.task = nil
                }
            }
            do {
                try await Task.sleep(for: .milliseconds(150))
                let prepared = try await io.readCancellable { token in
                    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                    let permit: @Sendable () -> Bool = {
                        !token.isCancelled && .now < deadline
                    }
                    let difference = try TextComparison(
                        original: left.text,
                        revised: right.text,
                        deadline: deadline,
                        permit: permit
                    )
                    let removed = try PreparedTextHighlights(
                        snapshot: left,
                        ranges: difference.hunks.map(\.originalRange),
                        permit: permit
                    )
                    let added = try PreparedTextHighlights(
                        snapshot: right,
                        ranges: difference.hunks.map(\.revisedRange),
                        permit: permit
                    )
                    let details = try difference.inlineRanges(
                        original: left.text,
                        revised: right.text,
                        deadline: min(
                            .now.advanced(by: .milliseconds(650)),
                            deadline.advanced(by: .milliseconds(-650))
                        ),
                        permit: permit
                    )
                    let removedDetail =
                        details.original.isEmpty
                        ? nil
                        : try PreparedTextHighlights(snapshot: left, ranges: details.original, permit: permit)
                    let addedDetail =
                        details.revised.isEmpty
                        ? nil
                        : try PreparedTextHighlights(snapshot: right, ranges: details.revised, permit: permit)
                    guard .now < deadline else {
                        throw NateError.message("差异与高亮计算超过五秒。")
                    }
                    return PreparedLiveComparison(
                        changes: difference,
                        removed: removed,
                        added: added,
                        removedDetail: removedDetail,
                        addedDetail: addedDetail,
                        coversAllPairedLines: details.includesEveryPairedLine
                    )
                }
                // 计算结束不授予发布权；两侧修订、实际标签和当前比较请求全部仍匹配才呈现。
                guard let self, self.generation == request, !Task.isCancelled, self.matches(revisions),
                    let views = self.window?.visibleEditorViews
                else {
                    return
                }
                views[0].setTextHighlights(prepared.removed, for: .comparisonRemoved)
                views[1].setTextHighlights(prepared.added, for: .comparisonAdded)
                views[0].setTextHighlights(prepared.removedDetail, for: .comparisonRemovedDetail)
                views[1].setTextHighlights(prepared.addedDetail, for: .comparisonAddedDetail)
                self.comparison = prepared.changes
                self.published = revisions
                let count = prepared.changes.hunks.count
                let identical = left.format == right.format ? "两侧文本相同" : "两侧文本相同 · 文件格式有差异"
                let lineOnly = prepared.coversAllPairedLines ? "" : " · 部分改动按整行标注"
                let message =
                    count == 0
                    ? identical
                    : "\(count) 处差异 · −\(prepared.changes.removedLineCount) 行  +\(prepared.changes.insertedLineCount) 行"
                        + lineOnly
                self.sidebar.display(prepared.changes, message: message)
            }
            catch {
                guard let self, self.generation == request, !Task.isCancelled, self.matches(revisions) else {
                    return
                }
                self.sidebar.display(nil, message: "差异未完成：" + error.localizedDescription)
            }
        }
    }

    /// 业务作用：取消只停止比较计算，两侧已经写入编辑缓冲区的更改仍受工作区保护。
    /// 参数说明: 无。
    /// 返回：旧任务不能发布，后续正文变化可发起新比较。
    func cancelPending() {
        invalidate()
        sidebar.display(nil, message: "已取消。编辑文本后将重新比较。")
    }

    /// 业务作用：解除比较导航和临时图层，不清除文档书签、查找颜色或其它独立呈现。
    /// 参数说明: 无。
    /// 返回：关闭侧栏后继续作为普通编辑窗口使用。
    func detach() {
        invalidate()
        window?.setComparisonSidebar(nil)
    }

    /// 业务作用：当前差异仅允许匹配的两侧编辑器导航，不借调度中的旧字节定位当前文档。
    /// 参数说明:
    /// - revisions: 计算时固定的两个正文修订。
    /// 返回：两个编辑器及修订仍匹配为真。
    private func matches(_ revisions: ComparisonRevisions) -> Bool {
        displaysOriginalPair && original?.buffer.revision == revisions.original
            && revised?.buffer.revision == revisions.revised
    }

    /// 业务作用：比较身份失效先于取消，排队或系统读取中的旧任务不能更新已关闭窗口。
    /// 参数说明: 无。
    /// 返回：旧差异证据释放，文档的用户标记及选择仍由编辑视图管理。
    private func invalidate() {
        generation = UUID()
        task?.cancel()
        task = nil
        published = nil
        comparison = nil
        for view in window?.visibleEditorViews ?? [] {
            view.setTextHighlights(nil, for: .comparisonRemoved)
            view.setTextHighlights(nil, for: .comparisonAdded)
            view.setTextHighlights(nil, for: .comparisonRemovedDetail)
            view.setTextHighlights(nil, for: .comparisonAddedDetail)
        }
    }

    /// 业务作用：位置跳转只滚动到当前差异，保留用户的选择、输入候选及真实编辑焦点。
    /// 参数说明:
    /// - index: 当前结果列表中用户明确选定的差异。
    /// 返回：匹配本次已发布的双侧修订时定位到实际差异。
    private func reveal(_ index: Int) {
        guard let comparison, let published, matches(published), comparison.hunks.indices.contains(index)
        else {
            return
        }
        window?.revealComparisonHunk(comparison.hunks[index])
    }

    /// 业务作用：各侧明确自己的路径、编辑权限与保存状态，避免对一侧的操作归因到对面文件。
    /// 参数说明:
    /// - document: 对应侧实际编辑的共享文档。
    /// 返回：包含完整来源和当前状态的可见说明。
    private func sourceStatus(_ document: WorkspaceDocument) -> String {
        let title = document.url?.path ?? document.name
        let editing = document.buffer.isReadOnly ? "只读" : "可编辑"
        let saving = document.failure ?? document.recoveryError ?? (document.isDirty ? "待保存" : document.state)
        let format = document.buffer.format
        let bom = format.bom ? "有 BOM" : "无 BOM"
        return
            "\(title) · \(editing) · \(document.encoding.name) · \(bom) · 新行 \(format.lineEnding.rawValue.uppercased()) · \(saving)"
    }
}

extension ApplicationController {
    /// 业务作用：使用真正的工作区编辑窗口展示两个缓冲区，系统粘贴、撤销、保存和恢复从同一入口生效。
    /// 参数说明:
    /// - original: 左侧已经受工作区保护的文档。
    /// - revised: 右侧已经受工作区保护的文档。
    /// 返回：成功时登记比较并返回实际编辑窗口；关闭或输入保护期间不建立窗口。
    @discardableResult
    func openLiveComparison(original: WorkspaceDocument, revised: WorkspaceDocument) -> EditorWindow? {
        // 不让已开始关闭的文档通过比较窗口取得新的编辑入口。
        guard !closing, !original.closing, !revised.closing,
            documents.contains(where: { $0 === original }), documents.contains(where: { $0 === revised }),
            let window = openWorkspaceWindow(document: original)
        else {
            return nil
        }
        guard window.showComparisonPair(revised: revised.buffer) else {
            closeWorkspaceWindow(window)
            return nil
        }
        attachWorkspaceTab(revised.buffer.id, to: window)
        let view = LiveDocumentComparison(window: window, original: original, revised: revised)
        documentComparison.live[ObjectIdentifier(window)] = view
        window.setComparisonSidebar(view.sidebar)
        window.setScrollSynchronization(vertical: true)
        refreshUI()
        return window
    }

    /// 业务作用：从普通工作区呈现和保存状态变化获得最新比较输入，移除不再拥有原窗口权限的会话。
    /// 参数说明: 无。
    /// 返回：原生会话同步已提交修订，失效会话和迟到任务不再持有任何导航权。
    func refreshLiveComparisons() {
        // 退出保护可能被取消，停止新计算即可，仍存在的原比较窗口和导航无需先拆除。
        guard !closing else {
            return
        }
        let runtime = documentComparison
        for (key, session) in Array(runtime.live) {
            if let window = session.window, isWorkspaceWindowAvailable(window),
                session.displaysOriginalPair
            {
                session.update(using: runtime.io)
            }
            else {
                runtime.live.removeValue(forKey: key)
                session.detach()
            }
        }
    }
}
