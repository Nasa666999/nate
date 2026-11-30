import AppKit
import NateCore
import NateSyntax
import os

public enum FoldAction: Sendable, Equatable {
    case toggle
    case collapse
    case expand
    case collapseAll
    case expandAll
    case level(Int)
    case expandLevel(Int)

    /// 业务作用：按层级执行前统一核对结构深度，避免无效层级取得折叠或展开资格。
    /// 参数说明: 无。
    /// 返回：层级动作带明确深度，其它范围没有层级参数。
    fileprivate var targetLevel: Int? {
        switch self {
        case .level(let level), .expandLevel(let level): return level
        default: return nil
        }
    }
}

struct FoldRequest {
    let id: UUID
    let context: BracketContext
    let selectionGeneration: UUID
    let focusGeneration: UUID
    let editingGeneration: UUID
    let action: FoldAction
    let line: Int
    let wasKeyWindow: Bool
    let wasApplicationActive: Bool
    let cancellation: OSAllocatedUnfairLock<Bool>?
    let mayPublish: (@MainActor () -> Bool)?
    let onSuccess: (@MainActor () -> Void)?
}

struct EditorStructureResult: Sendable {
    let brackets: BracketIndex
    let folds: FoldIndex?
    let foldFailure: String?
}

@MainActor
final class FoldViewState {
    var context: BracketContext?
    var index: FoldIndex?
    var collapsed: Set<ByteRange> = [] {
        didSet {
            if oldValue != collapsed {
                generation = UUID()
            }
        }
    }
    var generation = UUID()
    var pending: FoldRequest?
    var failure: String?
}

extension EditorView {
    /// 业务作用：报告本视图当前折叠数量，克隆视图不共享显示状态。
    /// 参数说明: 无。
    /// 返回：当前完整结构证据下已收起的区域数量。
    public var foldedRegionCount: Int {
        foldedRegions.count
    }

    /// 业务作用：比较本视图真实收起的范围，宏循环能够区分数量相同的不同折叠。
    /// 参数说明: 无。
    /// 返回：有完整结构证据时返回已收起的原字节范围，否则为空。
    public var foldedRegions: Set<ByteRange> {
        synchronizeBracketContext()
        return folds.index == nil ? [] : folds.collapsed
    }

    /// 业务作用：识别折叠视图变化和结构规则失效，外部收起并展开的往返也会撤销旧宏资格。
    /// 参数说明: 无。
    /// 返回：当前视图的折叠控制代次。
    public var foldingGeneration: UUID {
        synchronizeBracketContext()
        return folds.generation
    }

    /// 业务作用：将结构计算的等待或预算边界保留在状态栏，正文保持可访问。
    /// 参数说明: 无。
    /// 返回：当前语言需要折叠分析时的进度或原因，其它情况为空。
    public var foldingAnalysisStatus: String? {
        synchronizeBracketContext()
        guard FoldIndex.supports(language: language, udl: userLanguage), composition == nil else {
            return nil
        }
        if let failure = folds.failure ?? brackets.failure {
            return failure
        }
        return folds.index == nil && brackets.task != nil ? "正在解析折叠结构" : nil
    }

    /// 业务作用：正文变化后先解除旧隐藏投影，再凭完整修订链映射用户收起的端点。
    /// 参数说明:
    /// - context: 当前文档、修订和资源身份。
    /// 返回：仅保留可追踪的折叠意图；新结构确认前全部行可见。
    func synchronizeFoldContext(_ context: BracketContext) {
        guard folds.context != context else {
            return
        }
        if let previous = folds.context, previous.documentID == context.documentID,
            previous.resource == context.resource,
            // 折叠端点必须保持完整 UTF-8 边界，末尾多字节字符的续字节不能充当位置锚点。
            let mapped = document.mapSelections(
                folds.collapsed.map {
                    TextSelection(anchor: $0.lower, head: $0.upper)
                },
                from: previous.revision
            )
        {
            folds.collapsed = Set(
                mapped.filter {
                    $0.anchor < $0.head && document.text.isBoundary($0.anchor)
                        && document.text.isBoundary($0.head)
                }.map {
                    ByteRange($0.anchor, $0.head)
                }
            )
        }
        else {
            // 文档重绑、规则变化或修订链缺席时，不猜测旧折叠属于当前的哪个代码块。
            folds.collapsed.removeAll()
        }
        folds.context = context
        folds.index = nil
        folds.pending = nil
        folds.failure = nil
        rebuildFoldVisibility()
    }

    /// 业务作用：菜单、边栏和快捷命令共用同一动作资格，未定义的语言不显示伪造折叠。
    /// 参数说明:
    /// - action: 当前块、全部或指定层级动作。
    /// 返回：当前文档允许导航且动作具有可用范围时为真；尚在解析时允许用户发出明确意图。
    public func foldingAvailable(_ action: FoldAction) -> Bool {
        synchronizeBracketContext()
        if let level = action.targetLevel, !(1...65_536).contains(level) {
            return false
        }
        guard !document.isEditingSuspended, FoldIndex.supports(language: language, udl: userLanguage),
            let selection = primarySelection
        else {
            return false
        }
        guard let index = folds.index else {
            if case .expandLevel = action {
                return !folds.collapsed.isEmpty
            }
            return action != .expandAll
        }
        switch action {
        case .expandAll: return !folds.collapsed.isEmpty
        case .collapseAll:
            return index.regions.contains {
                !folds.collapsed.contains($0.range)
            }
        case .level(let level):
            return index.regions.contains {
                $0.level == level && !folds.collapsed.contains($0.range)
            }
        case .expandLevel(let level):
            return index.regions.contains {
                $0.level == level && folds.collapsed.contains($0.range)
            }
        case .toggle, .collapse, .expand:
            guard let region = index.region(at: document.text.lineNumber(at: selection.head)) else {
                return false
            }
            return action == .toggle || (action == .expand) == folds.collapsed.contains(region.range)
        }
    }

    /// 业务作用：固定用户选择和焦点发出折叠请求，后台解析完成后再次复验原意图。
    /// 参数说明:
    /// - action: 要执行的折叠或展开动作。
    /// - line: 边栏点击的真实行；为空时使用当前光标行。
    /// 返回：仅改变本视图投影；保护态、失效上下文或无完整结构时保留原正文。
    public func performFold(_ action: FoldAction, line: Int? = nil) {
        requestFold(action, line: line, onSuccess: nil)
    }

    /// 业务作用：菜单录制依实际折叠发布追加语义，等待结构计算不产生宏动作。
    /// 参数说明:
    /// - action: 当前菜单的结构折叠意图。
    /// - onSuccess: 完整折叠投影及选择发布后通知菜单录制。
    /// 返回：无变化、保护态或失效时没有成功通知。
    public func performFold(_ action: FoldAction, onSuccess: @escaping @MainActor () -> Void) {
        requestFold(action, onSuccess: onSuccess)
    }

    /// 业务作用：宏等待真实折叠结果，撤销播放资格时只取消当前请求持有的意图。
    /// 参数说明:
    /// - action: 当前宏的结构折叠语义。
    /// - mayPublish: 视图之外的宏控制证据在实际发布前的复验。
    /// 返回：本视图的折叠范围实际改变且没有取消时为真。
    public func performMacroFold(
        _ action: FoldAction,
        mayPublish: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let id = UUID()
        let cancellation = OSAllocatedUnfairLock(initialState: false)
        let revoke: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.folds.pending?.id == id else {
                return
            }
            self.folds.pending = nil
            self.brackets.task?.cancel()
        }
        return await withTaskCancellationHandler(
            operation: {
                guard !Task.isCancelled else {
                    return false
                }
                var applied = false
                requestFold(action, id: id, cancellation: cancellation, mayPublish: mayPublish) {
                    applied = true
                }
                while !applied, folds.pending?.id == id, let task = brackets.task, !Task.isCancelled {
                    await task.value
                }
                if folds.pending?.id == id {
                    folds.pending = nil
                }
                return applied && !Task.isCancelled
            },
            onCancel: {
                // 立即撤销后台结果的发布资格，清理时只处理仍属于该宏的请求。
                cancellation.withLock {
                    $0 = true
                }
                Task { @MainActor in
                    revoke()
                }
            }
        )
    }

    /// 业务作用：普通菜单、边栏和宏共用同一份折叠位置及结构证据。
    /// 参数说明:
    /// - action: 本次折叠语义。
    /// - line: 边栏的实际行；空值以主光标取行。
    /// - id: 本次请求身份。
    /// - cancellation: 播放取消时立即失效的共享发布权限。
    /// - mayPublish: 发布前验证宏控制代次的回调。
    /// - onSuccess: 实际更新本视图后发出的完成通知。
    /// 返回：有完整索引时直接发布，否则固定请求并等待原结构计算。
    private func requestFold(
        _ action: FoldAction,
        line: Int? = nil,
        id: UUID = UUID(),
        cancellation: OSAllocatedUnfairLock<Bool>? = nil,
        mayPublish: (@MainActor () -> Bool)? = nil,
        onSuccess: (@MainActor () -> Void)?
    ) {
        if let level = action.targetLevel, !(1...65_536).contains(level) {
            return
        }
        // 暂停期间的视图必须保留关闭或外部变更确认时的投影。
        guard window?.firstResponder === self, !document.isEditingSuspended,
            FoldIndex.supports(language: language, udl: userLanguage)
        else {
            return
        }
        // 候选尚未安全进入正文时，后续动作会丢失输入或沿旧坐标操作，确认失败必须原地停止。
        guard finishComposition() else {
            return
        }
        synchronizeBracketContext()
        brackets.pending = nil
        folds.pending = nil
        guard let context = brackets.context, let selection = primarySelection else {
            return
        }
        let line = line ?? document.text.lineNumber(at: selection.head)
        guard line >= 0, line < document.text.lineCount else {
            return
        }
        let request = FoldRequest(
            id: id,
            context: context,
            selectionGeneration: selectionGeneration,
            focusGeneration: focusGeneration,
            editingGeneration: document.editingAuthorityGeneration,
            action: action,
            line: line,
            wasKeyWindow: window?.isKeyWindow == true,
            wasApplicationActive: NSApp?.isActive == true,
            cancellation: cancellation,
            mayPublish: mayPublish,
            onSuccess: onSuccess
        )
        if let index = folds.index {
            applyFold(request, index: index)
            return
        }
        folds.pending = request
        if brackets.task == nil {
            brackets.attempted = false
            brackets.index = nil
        }
        prepareBracketAnalysis()
        onStatus?("正在解析折叠结构，正文与选区保持可用。")
    }

    /// 业务作用：发布与当前快照一致的折叠结构，只有端点仍完整匹配的收起状态可以恢复。
    /// 参数说明:
    /// - index: 后台确认的完整折叠索引，为空时没有可用规则。
    /// - failure: 本次折叠整理的明确失败原因。
    /// 返回：更新视图结构及有效隐藏区间，失败不隐藏任何正文。
    func publishFolds(_ index: FoldIndex?, failure: String?) {
        folds.index = index
        folds.failure = failure
        if let index {
            folds.collapsed.formIntersection(Set(index.regions.map(\.range)))
        }
        else {
            folds.collapsed.removeAll()
        }
        rebuildFoldVisibility()
        refresh()
        unfoldSelection()
        if let request = folds.pending {
            folds.pending = nil
            if let index {
                applyFold(request, index: index)
            }
        }
    }

    /// 业务作用：只在动作发起时的正文、选区和焦点仍有效时收起或展开范围。
    /// 参数说明:
    /// - request: 原始折叠动作与控制证据。
    /// - index: 当前完整结构索引。
    /// 返回：更新视图并将被隐藏的光标移到可见标题；迟到请求不改变用户新选择。
    func applyFold(_ request: FoldRequest, index: FoldIndex) {
        // 关闭保护、失焦、资源切换或用户已移动光标后，旧动作不能再隐藏当前工作区域。
        guard window?.firstResponder === self, composition == nil, !document.isEditingSuspended,
            request.context == brackets.context, folds.context == request.context,
            document.id == index.documentID, document.revision == index.revision,
            selectionGeneration == request.selectionGeneration, focusGeneration == request.focusGeneration,
            document.editingAuthorityGeneration == request.editingGeneration,
            (window?.isKeyWindow == true) == request.wasKeyWindow,
            (NSApp?.isActive == true) == request.wasApplicationActive,
            request.mayPublish?() != false,
            request.cancellation?.withLock({ $0 }) != true
        else {
            return
        }
        let anchor = viewportAnchor()
        let previousGeneration = folds.generation
        switch request.action {
        case .expandAll: folds.collapsed.removeAll()
        case .collapseAll: folds.collapsed = Set(index.regions.map(\.range))
        case .level(let level):
            folds.collapsed.formUnion(
                index.regions.filter {
                    $0.level == level
                }.map(\.range)
            )
        case .expandLevel(let level):
            // 展开精确层级，对于同一结构下更深的收起意图继续保留原范围。
            folds.collapsed.subtract(
                index.regions.lazy.filter {
                    $0.level == level
                }.map(\.range)
            )
        case .toggle, .collapse, .expand:
            guard let region = index.region(at: request.line) else {
                onStatus?("当前行没有完整的多行折叠结构。")
                return
            }
            if request.action == .expand
                || (request.action == .toggle && folds.collapsed.contains(region.range))
            {
                folds.collapsed.remove(region.range)
            }
            else {
                folds.collapsed.insert(region.range)
            }
        }
        // 相同范围不产生新投影，也不能让后续宏把空动作当成成功。
        guard previousGeneration != folds.generation else {
            return
        }
        rebuildFoldVisibility()
        viewSelections = viewSelections.map {
            let line = document.text.lineNumber(at: $0.head)
            guard hiddenLines.contains(line) else {
                return $0
            }
            let head = document.text.lineStart(hiddenLines.visibleBeforeOrAt(line))
            return TextSelection(anchor: head, head: head)
        }
        refresh()
        restoreViewportAnchor(anchor)
        onSelection?()
        request.onSuccess?()
    }
}
