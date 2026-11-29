import Foundation
import NateCore

struct EditLocationTraversal {
    let location: EditLocation
    let source: ObjectIdentifier
    let revision: UInt64
    let selection: UUID
}

extension EditorView {
    /// 业务作用：在当前视图独立回退或前进，只有完成一次真实光标发布才移动历史游标。
    /// 参数说明:
    /// - direction: 更早或更新的已提交编辑位置。
    /// 返回：实际光标发布后为真，无目标或来源失效时为假并保留原选择和正文。
    @discardableResult
    public func navigateEditLocation(_ direction: EditLocationDirection) -> Bool {
        // 任何明确选区变化或正文编辑都会结束这次历史遍历，同一正文的克隆仍有独立游标。
        guard composition == nil, !document.isEditingSuspended, let primarySelection else {
            return false
        }
        let source = document
        let identity = ObjectIdentifier(source)
        let revision = source.revision
        let visit = editLocationTraversal.flatMap { traversal in
            traversal.source == identity && traversal.revision == revision
                && traversal.selection == selectionGeneration
                ? traversal.location : nil
        }
        do {
            guard
                let target = try source.editLocation(direction, after: visit, current: primarySelection.head)
            else {
                onStatus?(direction == .earlier ? "没有更早的编辑位置。" : "没有更新的编辑位置。")
                return false
            }
            setCaret(target.offset)
            guard document === source, source.revision == revision,
                self.primarySelection?.head == target.offset, self.primarySelection?.anchor == target.offset
            else {
                return false
            }
            editLocationTraversal = EditLocationTraversal(
                location: target,
                source: identity,
                revision: revision,
                selection: selectionGeneration
            )
            return true
        }
        catch {
            onStatus?(error.localizedDescription)
            return false
        }
    }
}
