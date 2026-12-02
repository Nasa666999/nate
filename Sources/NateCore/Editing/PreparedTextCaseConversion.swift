import Foundation

extension PreparedTransaction {
    /// 业务作用：统一大小写变更的选择、容量与撤销语义，只登记实际发生变化的原字素。
    /// 参数说明:
    /// - snapshot: 持有原正文及完整选区身份的固定快照。
    /// - usesSingleCaretWholeDocument: 普通转换允许单个真实空光标授权全文。
    /// - name: 当前可辨认的稳定编辑标识。
    /// - visit: 顺序枚举一个原范围的实际字素和转换语义。
    /// 返回：全部改动共用一个事务；范围、预算或权限不足时不提交部分结果。
    init(
        convertingCaseIn snapshot: DocumentSnapshot,
        usesSingleCaretWholeDocument: Bool,
        name: String,
        visit: (String, (Substring, String?) throws -> Void) throws -> Void
    ) throws {
        let budget = SelectionPreparationBudget(permit: { true })
        let deadline = budget.deadline
        guard let original = snapshot.selectionState else {
            throw NateError.message("大小写转换需要完整的原选择。")
        }
        let normalized = try original.normalized(in: snapshot.text) {
            ContinuousClock.now < deadline
        }
        var ranges = normalized.selections.map(\.range).filter { !$0.isEmpty }
        // 全文权限只来自明确的单个普通空光标；多个空项或虚拟列没有正文范围。
        if ranges.isEmpty, usesSingleCaretWholeDocument, original.singleStreamRange?.isEmpty == true {
            ranges = [ByteRange(0, snapshot.text.byteCount)]
        }
        var edits: [TextEdit] = []
        var readBytes = 0
        var byteDelta = 0
        for range in ranges {
            try budget.check()
            // 输入容量先于 Unicode 映射分配，后续选区拒绝会保留源正文。
            guard range.count <= 64 * 1024 * 1024 - readBytes else {
                throw NateError.message("大小写转换输入超过 64 MiB，未提交任何修改。")
            }
            readBytes += range.count
            let source = snapshot.text.text(in: range)
            var offset = range.lower
            var checkpoint = offset
            try visit(source) { raw, replacement in
                if offset >= checkpoint {
                    try budget.check()
                    checkpoint = offset + 4096
                }
                let next = offset + raw.utf8.count
                if let replacement, !raw.utf8.elementsEqual(replacement.utf8) {
                    // 只登记完整原字素的变更，未修改的字节和物理行尾继续由原索引承载。
                    guard edits.count < 100_000 else {
                        throw NateError.message("大小写转换超过十万个字素，未提交任何修改。")
                    }
                    edits.append(TextEdit(ByteRange(offset, next), replacement))
                    byteDelta += replacement.utf8.count - (next - offset)
                }
                offset = next
            }
        }
        // Unicode 大小写可能扩展成多个字素，在准备所有选择之前检查最终正文容量。
        guard byteDelta <= 1024 * 1024 * 1024 - snapshot.text.byteCount else {
            throw NateError.message("大小写转换超过文档容量，未提交任何修改。")
        }
        try self.init(snapshot: snapshot, edits: edits, name: name, retainingSelectedBoundaries: true) {
            ContinuousClock.now < deadline
        }
    }
}
