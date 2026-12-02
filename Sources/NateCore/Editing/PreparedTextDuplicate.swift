import Foundation

extension SelectionState {
    /// 业务作用：线性正文复制只接受真实普通选择，矩形和虚拟空白不能授权整字节复制。
    /// 参数说明: 无。
    /// 返回：全部选择都属于可按原字节处理的普通流时为真。
    public var supportsLinearDuplication: Bool {
        guard case .stream = shape else {
            return false
        }
        return entries.allSatisfy { $0.selection.virtualColumn == 0 }
    }
}

extension PreparedTransaction {
    /// 业务作用：在实际选区之后插入原字节副本，只有全部光标为空时才分别复制所属物理行。
    /// 参数说明:
    /// - snapshot: 原正文、文档行尾与所有当前普通光标。
    /// 返回：完整复制结果及原选择的保留位置；范围、容量或物理行尾证明失败时没有部分事务。
    init(duplicatingTextIn snapshot: DocumentSnapshot) throws {
        // 矩形边缘和虚拟空白不具备完整字节授权，不能把它们改为复制所属行。
        guard let state = snapshot.selectionState, state.supportsLinearDuplication else {
            throw NateError.message("复制行或选区需要真实的普通正文选择。")
        }
        let budget = SelectionPreparationBudget(permit: { true })
        let deadline = budget.deadline
        let text = snapshot.text
        let selections = try state.normalized(in: text) {
            ContinuousClock.now < deadline
        }
        let selected = selections.selections.map(\.range).filter { !$0.isEmpty }
        let source: [(range: ByteRange, prefix: String)]
        let linesMode = selected.isEmpty
        if linesMode {
            let rows = Set(selections.selections.map { text.lineNumber(at: $0.head) }).sorted()
            source = rows.map { row in
                let full = text.lineRange(row)
                let body = text.lineRange(row, includeEnding: false)
                // 已有终止符属于原字节副本。只有没有结束符的文件末行需要当前文档换行。
                return (full, full.upper == body.upper ? snapshot.format.lineEnding.text : "")
            }
        }
        else {
            source = selected.map { ($0, "") }
        }
        let maximumOutput = min(256 * 1024 * 1024, 1024 * 1024 * 1024 - text.byteCount)
        var outputBytes = 0
        var edits: [TextEdit] = []
        for item in source {
            try budget.check()
            let bytes = item.range.count + item.prefix.utf8.count
            // 全部源范围使用同一输出预算，不能只复制已完成准备的部分光标。
            guard bytes <= 64 * 1024 * 1024, bytes <= maximumOutput - outputBytes else {
                throw NateError.message("复制内容超过单段或文档容量，未插入任何副本。")
            }
            outputBytes += bytes
            let offset = item.range.upper
            let insertion = ByteRange(offset, offset)
            let copy = item.prefix + text.text(in: item.range)
            if let prior = edits.last, prior.range == insertion {
                // 有原终止符的末物理行与其后空行可共用 EOF 插入点，按原行顺序合为一份插入。
                edits[edits.count - 1] = TextEdit(insertion, prior.text + copy)
            }
            else {
                edits.append(TextEdit(insertion, copy))
            }
        }
        let mapped = try Self.duplicatedSelections(selections, edits: edits, budget: budget)
        try self.init(snapshot: snapshot, edits: edits, selectionStateAfter: mapped, name: "复制行或选区") {
            ContinuousClock.now < deadline
        }
        // 原独立 CR 与新插入的 LF 不能合成一个结束符后误报为复制了整行。
        guard !linesMode || resultingText.lineCount == text.lineCount + source.count else {
            throw NateError.message("原换行边界会合并，未插入任何物理行副本。")
        }
    }

    /// 业务作用：继续选择原文，副本留在选择之外且不侵入紧邻的其它原选区。
    /// 参数说明:
    /// - selections: 归并重叠后仍持有实际身份的原选择。
    /// - edits: 全部已准备的原字节插入。
    /// - budget: 原文读取及事务建构共享的截止。
    /// 返回：真实结果坐标和原主项，范围或资格失效时不返回部分选择。
    private static func duplicatedSelections(
        _ selections: SelectionState,
        edits: [TextEdit],
        budget: SelectionPreparationBudget
    ) throws -> SelectionState {
        let map = try PositionMap(edits: edits)
        let entries = try selections.entries.map { entry in
            try budget.check()
            let raw = entry.selection
            let range = raw.range
            let lower = try map.checkedMap(range.lower, affinity: .after)
            let upper = range.isEmpty ? lower : try map.checkedMap(range.upper, affinity: .before)
            // 相邻选择起点跨过前一副本，末端停在本副本之前，仍只覆盖原选择的正文。
            let result =
                raw.anchor <= raw.head
                ? TextSelection(anchor: lower, head: upper)
                : TextSelection(anchor: upper, head: lower)
            return SelectionEntry(id: entry.id, selection: result)
        }
        return try SelectionState(entries: entries, primaryID: selections.primaryID)
    }
}
