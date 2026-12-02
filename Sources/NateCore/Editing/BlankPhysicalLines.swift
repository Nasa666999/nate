import Foundation

extension PreparedTransaction {
    /// 业务作用：只移除当前范围内符合条件的物理行及其书签，保留其它行对应的原字节。
    /// 参数说明:
    /// - snapshot: 选择和原正文共同所属的快照。
    /// - command: 删除空正文或删除只含 ASCII 空格与 Tab 的行。
    /// - bookmarks: 当前原正文的书签及其控制代次。
    /// 返回：空光标处理全文，连续选择处理覆盖行；失权、超限或原换行拼合时整次拒绝。
    init(
        removingBlankLinesIn snapshot: DocumentSnapshot,
        command: TextCommand,
        bookmarks: DocumentBookmarkSnapshot
    ) throws {
        let text = snapshot.text
        // 单光标的全文权限不能扩展到多项、矩形或虚拟选择。
        guard let selection = snapshot.selectionState?.singleStreamRange,
            text.isBoundary(selection.lower), text.isBoundary(selection.upper)
        else {
            throw NateError.message("删除空白行需要单个普通光标或连续选区。")
        }
        let rows =
            selection.isEmpty
            ? 0...(text.lineCount - 1) : LineIndentationEdits.rows(for: selection, in: text)
        let budget = SelectionPreparationBudget(permit: { true })
        var remainingBytes = 64 * 1024 * 1024
        var removals: [ClosedRange<Int>] = []
        for row in rows {
            try budget.check()
            let body = text.lineRange(row, includeEnding: false)
            // 文件末尾零字节的光标位置没有可删除的物理行。
            guard body.lower < text.byteCount else {
                break
            }
            let matches =
                command == .removeEmpty
                ? body.isEmpty
                : try text.isASCIIHorizontalBlank(
                    in: body,
                    remainingBytes: &remainingBytes,
                    exhausted: "删除空白行超过 64 MiB 扫描容量，未删除任何行。",
                    checkpoint: budget.check
                )
            guard matches else {
                continue
            }
            if let last = removals.last, last.upperBound + 1 == row {
                removals[removals.count - 1] = last.lowerBound...row
            }
            else {
                // 超出范围容量时不发布已经识别的任何删除。
                guard removals.count < 100_000 else {
                    throw NateError.message("删除空白行超过十万个范围，未删除任何行。")
                }
                removals.append(row...row)
            }
        }
        try self.init(
            removingPhysicalRows: removals,
            from: snapshot,
            bookmarks: bookmarks,
            name: command.rawValue,
            budget: budget
        )
    }
}

extension PieceTree {
    /// 业务作用：按原字节辨认 ASCII 空格和 Tab，供段落导航和空白行处理共用。
    /// 参数说明:
    /// - range: 已确认的单行正文范围，不含原结束符。
    /// - remainingBytes: 本轮调用者可继续验证的原字节额度。
    /// - exhausted: 额度不足时用于说明本次操作的消息。
    /// - checkpoint: 分块读取仍具备当前执行资格时正常返回。
    /// 返回：空正文或全为 ASCII 空格与 Tab 时为真；取消或无法证明完整空白时失败。
    func isASCIIHorizontalBlank(
        in range: ByteRange,
        remainingBytes: inout Int,
        exhausted: String,
        checkpoint: () throws -> Void
    ) throws -> Bool {
        var offset = range.lower
        while offset < range.upper {
            try checkpoint()
            guard remainingBytes > 0 else {
                throw NateError.message(exhausted)
            }
            // 普通正文通常在行首即可排除，先读取短前缀以避免展开长行。
            let page = offset == range.lower ? 64 : 4096
            let end = min(range.upper, offset + min(page, remainingBytes))
            let prefix = bytes(in: ByteRange(offset, end))
            if let index = prefix.firstIndex(where: { $0 != 9 && $0 != 32 }) {
                remainingBytes -= index + 1
                return false
            }
            remainingBytes -= prefix.count
            offset = end
        }
        return true
    }
}
