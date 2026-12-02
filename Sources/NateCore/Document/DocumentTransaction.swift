import Foundation

public struct PreparedTransaction: Sendable {
    let documentID: UUID
    let revision: UInt64
    let before: PieceTree
    let after: PieceTree
    let edits: [TextEdit]
    let changes: [PositionChange]
    let positions: PositionMap
    let selections: [TextSelection]?
    let format: DocumentFormat?
    let name: String
    var bookmarkUpdate: PreparedBookmarkUpdate?
    var markUpdate: PreparedMarkRelocation?
    var reversePositions: PositionMap?
    var selectionUpdate: PreparedSelectionUpdate?

    /// 业务作用：为关联行元数据提供已构建的结果正文，避免后台重复执行同一批编辑。
    /// 参数说明: 无。
    /// 返回：共享存储的不可变结果树，尚未发布到文档。
    public var resultingText: PieceTree {
        after
    }

    /// 业务作用：需要实际正文修改的动作在发布前辨认等值结果，保留原历史与末次编辑元数据。
    /// 参数说明: 无。
    /// 返回：准备出的正文存在实际字节修改时为真。
    public var hasTextEdits: Bool {
        !edits.isEmpty
    }

    /// 业务作用：在后台完成批量修改的范围校验和正文构建，主线程只发布完整结果。
    /// 参数说明:
    /// - snapshot: 修改前的不可变文档证据。
    /// - edits: 全部基于同一快照的修改意图。
    /// - selectionsAfter: 可选的最终选区。
    /// - selectionStateAfter: 可选的完整结果身份、主项和形态。
    /// - formatAfter: 可选的最终编码和换行规则。
    /// - name: 撤销动作名称。
    /// - retainingSelectedBoundaries: 原范围仍需覆盖转换后的文字时，选区端点保留原替换边界。
    /// - permit: 整个准备过程仍有权限与时间，为假时停止且不返回部分正文。
    /// 返回：未发布的完整事务；交叠、非法边界或取消时不改变任何文档。
    public init(
        snapshot: DocumentSnapshot,
        edits: [TextEdit],
        selectionsAfter: [TextSelection]? = nil,
        selectionStateAfter: SelectionState? = nil,
        formatAfter: DocumentFormat? = nil,
        name: String = "编辑",
        retainingSelectedBoundaries: Bool = false,
        permit: @escaping @Sendable () -> Bool = {
            true
        }
    ) throws {
        // 排序和正文构建都属于准备工作，调用方失权时不能先分配完整编辑索引再退出。
        try Task.checkCancellation()
        guard permit() else {
            throw CancellationError()
        }
        let ordered = edits.sorted {
            $0.range.lower == $1.range.lower
                ? $0.range.upper < $1.range.upper : $0.range.lower < $1.range.lower
        }
        var unique: [TextEdit] = []
        for (index, edit) in ordered.enumerated() {
            if index % 256 == 0 {
                try Task.checkCancellation()
                guard permit() else {
                    throw CancellationError()
                }
            }
            guard edit.range.lower <= edit.range.upper, snapshot.text.isBoundary(edit.range.lower),
                snapshot.text.isBoundary(edit.range.upper)
            else {
                throw NateError.invalidRange
            }
            if let previous = unique.last {
                if edit.range == previous.range && edit.text.utf8.elementsEqual(previous.text.utf8) {
                    continue
                }
                guard previous.range.upper <= edit.range.lower,
                    !(previous.range.isEmpty && previous.range == edit.range)
                else {
                    throw NateError.overlappingEdits
                }
            }
            // 字节数不同已足以证明内容变化，删除巨型范围时不能只为比较空字符串而展开原正文。
            if edit.range.count != edit.text.utf8.count
                || !snapshot.text.bytes(in: edit.range).elementsEqual(edit.text.utf8)
            {
                unique.append(edit)
            }
        }
        var prepared = snapshot.text
        for (index, edit) in unique.reversed().enumerated() {
            if index % 256 == 0 {
                try Task.checkCancellation()
                guard permit() else {
                    throw CancellationError()
                }
            }
            prepared = try prepared.replacing(edit.range, with: edit.text)
        }
        if let selectionsAfter {
            guard
                selectionsAfter.allSatisfy({
                    prepared.isBoundary($0.anchor) && prepared.isBoundary($0.head)
                })
            else {
                throw NateError.invalidRange
            }
        }
        documentID = snapshot.id
        revision = snapshot.revision
        before = snapshot.text
        after = prepared
        self.edits = unique
        changes = unique.map {
            PositionChange(range: $0.range, insertedByteCount: $0.text.utf8.count)
        }
        positions = PositionMap(validatedChanges: changes)
        selections = selectionsAfter
        format = formatAfter
        self.name = name
        try prepareSelectionUpdate(
            snapshot: snapshot,
            explicitState: selectionStateAfter,
            retainingSelectedBoundaries: retainingSelectedBoundaries,
            permit: permit
        )
        try Task.checkCancellation()
        guard permit() else {
            throw CancellationError()
        }
    }

    /// 业务作用：完整载入的正文直接共享后台构建的树，不为重新载入再复制一次全文。
    /// 参数说明:
    /// - snapshot: 替换前的固定文档。
    /// - text: 后台已经完成校验和构建的正文。
    /// - selectionsAfter: 明确的结果选区；为空时按当前选区与实际差异映射。
    /// - selectionStateAfter: 可选的明确完整结果形态。
    /// - formatAfter: 新正文的编码与换行规则。
    /// - name: 用户可理解的撤销动作。
    /// - permit: 正文差异与结果选择仍属于当前动作的执行资格。
    /// 返回：接管完整目标正文、仅按实际差异更新位置关系的事务。
    public init(
        replacing snapshot: DocumentSnapshot,
        with text: PieceTree,
        selectionsAfter: [TextSelection]? = nil,
        selectionStateAfter: SelectionState? = nil,
        formatAfter: DocumentFormat,
        name: String,
        permit: @escaping @Sendable () -> Bool = {
            true
        }
    ) throws {
        try Task.checkCancellation()
        if let selectionsAfter {
            guard
                selectionsAfter.allSatisfy({
                    text.isBoundary($0.anchor) && text.isBoundary($0.head)
                })
            else {
                throw NateError.invalidRange
            }
        }
        documentID = snapshot.id
        revision = snapshot.revision
        before = snapshot.text
        after = text
        edits = []
        // 共同前后缀不属于删除范围，追加日志不能把既有书签和克隆光标移到末尾。
        changes =
            try snapshot.text.differenceBounds(to: text).map {
                [PositionChange(range: $0.originalRange, insertedByteCount: $0.replacementRange.count)]
            } ?? []
        positions = PositionMap(validatedChanges: changes)
        selections = selectionsAfter
        format = formatAfter
        self.name = name
        try prepareSelectionUpdate(snapshot: snapshot, explicitState: selectionStateAfter, permit: permit)
        try Task.checkCancellation()
    }

    /// 业务作用：物理行尾与新输入采用的格式一起提交，选择和元数据沿行内原位置双向移动。
    /// 参数说明:
    /// - snapshot: 转换前的完整正文与选择。
    /// - target: 本次统一的物理行尾；代码页及 BOM 仍由原快照提供。
    /// - name: 可撤销转换的动作名称。
    /// 返回：完整单次事务；取消或选择证据无效时不产生部分结果。
    public init(convertingLineEndingsIn snapshot: DocumentSnapshot, to target: LineEnding, name: String)
        throws
    {
        let conversion = try LineEndingConversion(original: snapshot.text, target: target)
        var formatAfter = snapshot.format
        formatAfter.lineEnding = target
        documentID = snapshot.id
        revision = snapshot.revision
        before = snapshot.text
        after = conversion.text
        edits = []
        changes = conversion.changes
        positions = PositionMap(lineEndings: conversion.positions)
        reversePositions = PositionMap(lineEndings: conversion.positions.reversed())
        selections = nil
        format = formatAfter
        self.name = name
        try prepareSelectionUpdate(snapshot: snapshot)
    }
}
