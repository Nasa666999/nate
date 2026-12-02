import Foundation

extension DocumentSnapshot {
    /// 业务作用：批量筛选行共享同一范围规则，只有一个真实普通光标才能授权全文。
    /// 参数说明: 无。
    /// 返回：当前选择涉及的实际物理行，文件末尾零字节的位置排除在范围之外。
    func physicalLineRemovalScope() throws -> Range<Int> {
        // 多个光标、矩形边缘及虚拟列不能取得普通选择的全文权限。
        guard let selection = selectionState?.singleStreamRange,
            text.isBoundary(selection.lower), text.isBoundary(selection.upper)
        else {
            throw NateError.message("批量删除物理行需要单个普通光标或连续选区。")
        }
        let last = text.lineCount - 1
        let physicalEnd = text.lineStart(last) == text.byteCount ? last : text.lineCount
        if selection.isEmpty {
            return 0..<physicalEnd
        }
        let rows = LineIndentationEdits.rows(for: selection, in: text)
        return min(rows.lowerBound, physicalEnd)..<min(rows.upperBound + 1, physicalEnd)
    }
}

struct PhysicalLineRemovalGroups {
    private(set) var rows: [ClosedRange<Int>] = []

    /// 业务作用：顺序登记满足条件的原物理行，相邻行共用一个删除片段。
    /// 参数说明:
    /// - row: 已经确认删除资格且按原文顺序抵达的物理行号。
    /// 返回：归并后的范围仍在容量内时登记成功；超量时整次操作保持原文。
    mutating func append(_ row: Int) throws {
        if let last = rows.last, last.upperBound + 1 == row {
            rows[rows.count - 1] = last.lowerBound...row
        }
        else {
            // 超出范围容量时不能发布已经识别的任何删除。
            guard rows.count < 100_000 else {
                throw NateError.message("批量删除物理行超过十万个范围，未删除任何行。")
            }
            rows.append(row...row)
        }
    }
}

extension PreparedTransaction {
    /// 业务作用：删除实际选择涉及的源物理行及其书签，在新正文合并同一位置的光标。
    /// 参数说明:
    /// - snapshot: 真实普通选择和其所属的原正文。
    /// - bookmarks: 与同一正文和修订匹配的书签。
    /// 返回：完整的原字节删除事务，空末行无正文操作，非法或未授权的边界整批拒绝。
    public init(deletingPhysicalLinesIn snapshot: DocumentSnapshot, bookmarks: DocumentBookmarkSnapshot)
        throws
    {
        // 矩形边缘和虚拟列不能借普通物理行命令扩大为字节删除。
        guard let state = snapshot.selectionState, state.hasOrdinaryByteSelections else {
            throw NateError.message("删除行需要真实的普通正文选择。")
        }
        let budget = SelectionPreparationBudget(permit: { true })
        let deadline = budget.deadline
        _ = try state.validated(in: snapshot.text) {
            ContinuousClock.now < deadline
        }
        let rows = state.selections.map {
            LineIndentationEdits.rows(for: $0.range, in: snapshot.text)
        }
        try self.init(
            removingPhysicalRows: rows,
            from: snapshot,
            bookmarks: bookmarks,
            name: "删除行",
            budget: budget
        )
    }

    /// 业务作用：按已明确授权的物理行集合移除原字节，全部幸存的物理行和其书签一起映射。
    /// 参数说明:
    /// - rows: 本次动作明确授权的源逻辑行范围，允许重叠。
    /// - snapshot: 所有原行坐标绑定的不可变正文。
    /// - bookmarks: 原正文和书签代次的完整证据。
    /// - name: 当前操作在撤销和状态中的名称。
    /// - budget: 行范围、正文和书签检查共用的执行资格。
    /// 返回：全部有效原字节一次准备，失权、越界或导致其它行拼合时没有部分结果。
    init(
        removingPhysicalRows rows: [ClosedRange<Int>],
        from snapshot: DocumentSnapshot,
        bookmarks: DocumentBookmarkSnapshot,
        name: String,
        budget: SelectionPreparationBudget
    ) throws {
        let deadline = budget.deadline
        let text = snapshot.text
        var merged: [ClosedRange<Int>] = []
        let last = text.lineCount - 1
        // 文件结尾没有字节的光标位置不会产生正文删除，也不移除其仍存在的书签。
        let lastPhysical = text.lineStart(last) == text.byteCount ? last - 1 : last
        for group in rows.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            try budget.check()
            guard group.lowerBound >= 0, group.upperBound <= last else {
                throw NateError.invalidRange
            }
            guard group.lowerBound <= lastPhysical else {
                continue
            }
            let range = group.lowerBound...min(group.upperBound, lastPhysical)
            if let prior = merged.last, range.lowerBound <= prior.upperBound + 1 {
                merged[merged.count - 1] = prior.lowerBound...max(prior.upperBound, range.upperBound)
            }
            else {
                merged.append(range)
            }
        }
        var removedEndings = 0
        var edits: [TextEdit] = []
        for rows in merged {
            try budget.check()
            let fullLast = text.lineRange(rows.upperBound)
            let bodyLast = text.lineRange(rows.upperBound, includeEnding: false)
            removedEndings += rows.count - (fullLast.upper == bodyLast.upper ? 1 : 0)
            edits.append(TextEdit(ByteRange(text.lineStart(rows.lowerBound), fullLast.upper), ""))
        }
        try self.init(snapshot: snapshot, edits: edits, name: name) {
            ContinuousClock.now < deadline
        }
        guard hasTextEdits else {
            return
        }
        // 只扣除实际删去的结束符。相邻原 CR 与 LF 不得因删除其间行而额外吞并幸存空行。
        guard resultingText.lineCount == text.lineCount - removedEndings else {
            throw NateError.message("删除范围两侧的原换行会合并，未删除任何行。")
        }
        guard bookmarks.document.id == snapshot.id, bookmarks.document.revision == snapshot.revision,
            bookmarks.lines.count <= 100_000,
            try bookmarks.document.text.byteEqual(to: text, permit: { ContinuousClock.now < deadline })
        else {
            throw NateError.staleRevision
        }
        if let update = selectionUpdate {
            let combined = try update.after.normalized(in: resultingText) {
                ContinuousClock.now < deadline
            }
            selectionUpdate = PreparedSelectionUpdate(
                generation: update.generation,
                before: update.before,
                after: combined
            )
        }
        var index = 0
        var remaining: Set<Int> = []
        for row in bookmarks.lines.sorted() {
            try budget.check()
            guard (0..<text.lineCount).contains(row) else {
                throw NateError.invalidRange
            }
            while index < merged.count, merged[index].upperBound < row {
                index += 1
            }
            if index < merged.count, merged[index].contains(row) {
                continue
            }
            let anchor = positions.map(text.lineStart(row), affinity: .before)
            remaining.insert(resultingText.lineNumber(at: anchor))
        }
        // 原书签代次与实际正文同一提交，其他视图更新书签后旧删除不得挪用后来位置。
        self = try assigningBookmarks(remaining, expectedGeneration: bookmarks.generation)
    }
}
